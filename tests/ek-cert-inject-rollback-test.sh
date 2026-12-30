#!/usr/bin/env bash
# tests/ek-cert-inject-rollback-test.sh -- StealthVM R23 Astra2 (AR-60)
#
# Regression harness for templates/tpm/ek-cert-inject.sh's transactional NV cert
# writer. It stubs the tpm2_* commands over a fake NV store, sources the injector
# in its LIB_ONLY mode (no real swtpm/TPM) and injects one failure per case.
# Every case checks the exit code, the NV content AND attributes, and the backup.
#
# Exit: 0 all pass, 1 any assertion failed, 2 injector missing.
set -u

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INJECTOR="$REPO_ROOT/templates/tpm/ek-cert-inject.sh"
[[ -f "$INJECTOR" ]] || { echo "FAIL: injector not found: $INJECTOR" >&2; exit 2; }

WORK="$(mktemp -d)" || exit 2
trap 'rm -rf -- "${WORK:?}"' EXIT
NVSTORE="$WORK/nvstore" TPM_DIR="$WORK/tpmstate" TMPDIR="$WORK/tmp" CALLS="$WORK/calls"
mkdir -p "$NVSTORE" "$TPM_DIR" "$TMPDIR"

pass=0; fail=0
IDX="0x01C00002"
OLD_ATTRS=0x22060002   # ownerwrite|ownerread|authread|no_da|written, not the attributes of a new index

# --- tpm2 stubs (functions take precedence over PATH at call time) ----------
# FAIL is a list of words; a stub fails when its word is in the list:
#   readpublic getcap read write-new write-old define-new define-old undefine sync
_fails() { [[ " ${FAIL:-} " == *" $1 "* ]]; }
_arg() { local want="$1"; shift; while (( $# )); do [[ "$1" == "$want" ]] && { echo "$2"; return 0; }; shift; done; }
_kind() { [[ "$1" == "${#OLD}" ]] && echo old || echo new; }   # by size: the certificates differ in length
tpm2_nvreadpublic() {
    ! _fails readpublic && [[ -f "$NVSTORE/$1.der" ]] || return 1
    printf '%s:\n  name: 000b\n  hash algorithm:\n    friendly: sha256\n    value: 0xB\n  attributes:\n    friendly: x\n    value: %s\n  size: %s\n' \
        "$1" "$(cat "$NVSTORE/$1.attrs")" "$(cat "$NVSTORE/$1.size")"
    [[ -z "${POLICY:-}" ]] || printf '  authorization policy: %s\n' "$POLICY"
}
tpm2_getcap() {
    [[ "$1" == handles-nv-index ]] && ! _fails getcap || return 1
    [[ -z "${GETCAP_OUT:-}" ]] || { echo "$GETCAP_OUT"; return 0; }
    printf -- '- 0x1500015\n'
    [[ ! -f "$NVSTORE/$IDX.der" ]] || printf -- '- 0x%X\n' "$((IDX))"
}
tpm2_nvread() {
    local out; out="$(_arg -o "$@")"
    ! _fails read && [[ -f "$NVSTORE/$1.der" ]] || return 1
    cp "$NVSTORE/$1.der" "$out"
    if _fails read-short; then printf 'OLD' >"$out"; fi
    if _fails read-changes; then   # every read returns other data of the right size
        echo x >>"$WORK/reads"
        printf '%0*d' "$(cat "$NVSTORE/$1.size")" "$(wc -l <"$WORK/reads")" >"$out"
    fi
}
tpm2_nvdefine() {
    local size attrs; size="$(_arg -s "$@")" attrs="$(_arg -a "$@")"
    echo "define $(_kind "$size") $attrs" >>"$CALLS"
    if [[ "${KILL_AT:-}" == define ]]; then kill -KILL "$BASHPID"; fi
    ! _fails "define-$(_kind "$size")" && [[ ! -f "$NVSTORE/$1.der" ]] || return 1
    [[ "$attrs" == 0x* ]] || attrs=0x42060001
    : >"$NVSTORE/$1.der"; echo "$size" >"$NVSTORE/$1.size"; echo "$attrs" >"$NVSTORE/$1.attrs"
}
tpm2_nvwrite() {
    local in; in="$(_arg -i "$@")"
    ! _fails "write-$(_kind "$(stat -c%s "$in")")" && [[ -f "$NVSTORE/$1.der" ]] || return 1
    cp "$in" "$NVSTORE/$1.der"
    printf '0x%X\n' "$(( $(cat "$NVSTORE/$1.attrs") | 0x20000000 ))" >"$NVSTORE/$1.attrs"
}
tpm2_nvundefine() {
    local index="${1:?}"
    echo "undefine" >>"$CALLS"
    ! _fails undefine && [[ -f "$NVSTORE/$index.der" ]] || return 1
    rm -f -- "${NVSTORE:?}/${index:?}.der" "${NVSTORE:?}/${index:?}.size" "${NVSTORE:?}/${index:?}.attrs"
}

sync() { ! _fails sync; }   # flushing one file does not work on every test host

# load the injector's functions only (no swtpm / real TPM)
# shellcheck disable=SC1090
STEALTHVM_EK_INJECT_LIB_ONLY=1 . "$INJECTOR"
set +e +o pipefail

OLD="OLD-CERT" NEW="NEW-CERTIFICATE"
absent() {
    rm -rf -- "${NVSTORE:?}" "${TPM_DIR:?}" "${WORK:?}/reads"
    mkdir -p "$NVSTORE" "$TPM_DIR"; : >"$CALLS"
}
present() { absent; printf '%s' "$OLD" >"$NVSTORE/$IDX.der"; echo "${#OLD}" >"$NVSTORE/$IDX.size"; echo "$OLD_ATTRS" >"$NVSTORE/$IDX.attrs"; }
inject() {   # CERT [VAR=value...]: runs the injector in a subshell, because die exits
    printf '%s' "$1" >"$WORK/new.der"; shift
    rc=0
    ( (( $# == 0 )) || declare -g "$@"
      set -euo pipefail
      inject_nv_cert "$IDX" "$WORK/new.der" "$(stat -c%s "$WORK/new.der")" TEST ) >"$WORK/out" 2>&1 || rc=$?
}
holds() { [[ -f "$NVSTORE/$IDX.der" && "$(cat "$NVSTORE/$IDX.der")" == "$1" ]]; }
original() { holds "$OLD" && (( $(cat "$NVSTORE/$IDX.attrs") == OLD_ATTRS )); }
untouched() { original && [[ ! -s "$CALLS" ]]; }
no_backup() { [[ -z "$(ls -A "$TPM_DIR" 2>/dev/null)" ]]; }
# kept_backup [quiet]: the original is on disk and, unless quiet, the output names the file
kept_backup() {
    local b; b="$(ls "$TPM_DIR"/ek-nv-backup-*.der)" || return 1
    [[ "$(cat "$b")" == "$OLD" ]] && grep -q "value: $OLD_ATTRS" "$b.public" && { [[ -n "${1:-}" ]] || grep -qF "$b" "$WORK/out"; }
}
expect() {   # LABEL CONDITION
    if eval "$2"; then echo "PASS: $1"; pass=$((pass+1)); return; fi
    echo "FAIL: $1 (rc=$rc, nv=$(cat "$NVSTORE/$IDX.der" 2>/dev/null || echo '<none>'), attrs=$(cat "$NVSTORE/$IDX.attrs" 2>/dev/null))" >&2
    sed 's/^/      /' "$WORK/out" "$CALLS" >&2
    fail=$((fail+1))
}

absent;  inject "$NEW";                      expect "new index is written" '(( rc == 0 )) && holds "$NEW" && no_backup'
present; inject "$OLD";                      expect "identical certificate: nothing is rewritten" '(( rc == 0 )) && untouched && no_backup'
present; inject "$NEW";                      expect "other certificate: replaced, backup removed" '(( rc == 0 )) && holds "$NEW" && no_backup'
for word in define-new write-new; do
    present; inject "$NEW" FAIL="$word";     expect "$word fails: certificate and attributes restored" '(( rc != 0 )) && original && no_backup'
    absent;  inject "$NEW" FAIL="$word";     expect "$word fails on a new index: index is gone again" '(( rc != 0 )) && [[ ! -e "$NVSTORE/$IDX.der" ]]'
done

# A failed lookup is not absence: no change at all.
present; inject "$NEW" FAIL="readpublic";    expect "index listed but unreadable: refused" '(( rc != 0 )) && untouched'
present; inject "$NEW" FAIL="readpublic getcap"; expect "lookup and index list fail: refused" '(( rc != 0 )) && untouched'
present; inject "$NEW" FAIL="readpublic" GETCAP_OUT="WARN: retry"; expect "index list not understood: refused" '(( rc != 0 )) && untouched'
absent;  inject "$NEW" FAIL="getcap";        expect "absence cannot be confirmed: refused" '(( rc != 0 )) && [[ ! -s "$CALLS" ]]'

# No verified backup, no removal.
for word in read read-short read-changes sync; do
    present; inject "$NEW" FAIL="$word";     expect "$word: refused, original untouched" '(( rc != 0 )) && untouched && no_backup'
done
present; rmdir "$TPM_DIR"; inject "$NEW";    expect "no place for the backup: refused" '(( rc != 0 )) && untouched'
present; inject "$NEW" POLICY=ABCDEF;        expect "index with a policy cannot be restored: refused" '(( rc != 0 )) && untouched && no_backup'
present; echo 0x22060000 >"$NVSTORE/$IDX.attrs"
inject "$NEW";                               expect "index without write permission: refused" '(( rc != 0 )) && holds "$OLD" && [[ ! -s "$CALLS" ]]'

# The backup stays until the replacement or the restored original is verified.
present; inject "$NEW" FAIL="undefine";      expect "removal refused: original stays, no new definition" '(( rc != 0 )) && original && no_backup && ! grep -q "^define" "$CALLS"'
present; inject "$NEW" FAIL="define-new define-old"; expect "restore fails at define: backup kept and named" '(( rc != 0 )) && kept_backup'
present; inject "$NEW" FAIL="write-new write-old";   expect "restore fails at write: backup kept and named" '(( rc != 0 )) && kept_backup'
present; inject "$NEW" KILL_AT=define;       expect "killed after removal: backup is on disk" '(( rc != 0 )) && kept_backup quiet'

echo "------------------------------------------------------------"
echo "ek-cert-inject rollback: PASS=$pass FAIL=$fail"
(( fail == 0 )) || exit 1
