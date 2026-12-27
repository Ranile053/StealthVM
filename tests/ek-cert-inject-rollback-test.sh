#!/usr/bin/env bash
# tests/ek-cert-inject-rollback-test.sh -- StealthVM R23 Astra2 (AR-60)
#
# Regression harness for templates/tpm/ek-cert-inject.sh's transactional NV
# cert writer. The Astra2 gate_gap noted that nothing "injected per-command
# failures in a mock NV store or checked original preservation". This test does
# exactly that: it stubs the tpm2_nv* commands over a fake NV store, sources the
# injector in its LIB_ONLY mode (no real swtpm/TPM), and asserts that:
#   A. a fresh index is written;
#   B. re-injecting an identical cert is idempotent (no destroy/rewrite);
#   C. replacing a differing cert succeeds;
#   D. a FAILED replace ROLLS BACK -- the original cert is preserved (the AR-60
#      data-loss case);
#   E. a failed write to a previously-undefined index removes the partial
#      (returns to the pre-run undefined state);
#   F. an unsnapshot-able existing index is refused WITHOUT being destroyed.
#
# Exit: 0 all pass, 1 any assertion failed.
set -u

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INJECTOR="$REPO_ROOT/templates/tpm/ek-cert-inject.sh"
[[ -f "$INJECTOR" ]] || { echo "FAIL: injector not found: $INJECTOR" >&2; exit 1; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
export NVSTORE="$WORK/nvstore"; mkdir -p "$NVSTORE"
export TMPDIR="$WORK/tmp"; mkdir -p "$TMPDIR"

pass=0; fail=0
ok()   { echo "PASS: $*"; pass=$((pass+1)); }
bad()  { echo "FAIL: $*" >&2; fail=$((fail+1)); }

# --- fake NV store helpers --------------------------------------------------
nvstore_put()   { printf '%s' "$2" > "$NVSTORE/$1.der"; printf '%s' "${#2}" > "$NVSTORE/$1.size"; }
nvstore_has()   { [[ -f "$NVSTORE/$1.size" ]]; }
nvstore_der()   { [[ -f "$NVSTORE/$1.der" ]] && cat "$NVSTORE/$1.der" || printf '<none>'; }
nvstore_reset() { rm -rf "$NVSTORE"; mkdir -p "$NVSTORE"; }

# --- tpm2 stubs (functions take precedence over PATH at call time) ----------
# Failure injection via env:
#   FAIL_NVWRITE_MATCH  : nvwrite returns 1 when the input file contains this text
#   FAIL_NVREAD         : =1 makes nvread (snapshot/verify) fail
#   FAIL_NVDEFINE_MATCH : nvdefine returns 1 when -s size equals this
_argval() { # $1=flag, rest=args -> echoes the value after the flag
    local want="$1"; shift
    while [[ $# -gt 0 ]]; do [[ "$1" == "$want" ]] && { echo "$2"; return 0; }; shift; done
}
tpm2_nvreadpublic() { local i="$1"; nvstore_has "$i" || return 1; echo "  size: $(cat "$NVSTORE/$i.size")"; }
tpm2_nvread() {
    local i="$1"; shift; local out; out="$(_argval -o "$@")"
    [[ "${FAIL_NVREAD:-0}" == "1" ]] && return 1
    nvstore_has "$i" || return 1
    cp "$NVSTORE/$i.der" "$out"
}
tpm2_nvdefine() {
    local i="$1"; shift; local s; s="$(_argval -s "$@")"
    [[ -n "${FAIL_NVDEFINE_MATCH:-}" && "$s" == "${FAIL_NVDEFINE_MATCH}" ]] && return 1
    printf '%s' "$s" > "$NVSTORE/$i.size"; : > "$NVSTORE/$i.der"
}
tpm2_nvwrite() {
    local i="$1"; shift; local in; in="$(_argval -i "$@")"
    if [[ -n "${FAIL_NVWRITE_MATCH:-}" ]] && grep -q "${FAIL_NVWRITE_MATCH}" "$in" 2>/dev/null; then return 1; fi
    nvstore_has "$i" || return 1
    cp "$in" "$NVSTORE/$i.der"
}
tpm2_nvundefine() { local i="$1"; rm -f "$NVSTORE/$i.size" "$NVSTORE/$i.der"; return 0; }
export -f tpm2_nvreadpublic tpm2_nvread tpm2_nvdefine tpm2_nvwrite tpm2_nvundefine _argval nvstore_has 2>/dev/null || true

# load the injector's functions only (no swtpm / real TPM)
# shellcheck disable=SC1090
STEALTHVM_EK_INJECT_LIB_ONLY=1 . "$INJECTOR"

IDX="0x01C00002"
der_file() { printf '%s' "$1" > "$WORK/new.der"; echo "$WORK/new.der"; }
run_inject() { # content size -> runs inject in a SUBSHELL (die exits); echoes rc
    local c="$1" s="$2" f; f="$(der_file "$c")"
    ( inject_nv_cert "$IDX" "$f" "$s" "TEST" ) >/dev/null 2>&1; echo $?
}

echo "=== A: fresh index + success ==="
nvstore_reset
rc=$(run_inject "CERT-A" 6)
{ [[ "$rc" == "0" ]] && [[ "$(nvstore_der "$IDX")" == "CERT-A" ]]; } \
    && ok "fresh write (rc=$rc, store=CERT-A)" || bad "fresh write rc=$rc store=$(nvstore_der "$IDX")"

echo "=== B: idempotent re-inject of identical cert ==="
nvstore_reset; nvstore_put "$IDX" "CERT-A"
cp="$NVSTORE/$IDX.der"; before="$(cat "$cp")"
rc=$(run_inject "CERT-A" 6)
{ [[ "$rc" == "0" ]] && [[ "$(nvstore_der "$IDX")" == "CERT-A" ]]; } \
    && ok "idempotent (rc=$rc, unchanged)" || bad "idempotent rc=$rc store=$(nvstore_der "$IDX")"

echo "=== C: replace differing cert, success ==="
nvstore_reset; nvstore_put "$IDX" "CERT-A"
rc=$(run_inject "CERT-B" 6)
{ [[ "$rc" == "0" ]] && [[ "$(nvstore_der "$IDX")" == "CERT-B" ]]; } \
    && ok "replace ok (rc=$rc, store=CERT-B)" || bad "replace rc=$rc store=$(nvstore_der "$IDX")"

echo "=== D: replace FAILS mid-write -> rollback preserves original (AR-60 core) ==="
nvstore_reset; nvstore_put "$IDX" "CERT-A"
rc=$(FAIL_NVWRITE_MATCH="CERT-B" run_inject "CERT-B" 6)
{ [[ "$rc" != "0" ]] && [[ "$(nvstore_der "$IDX")" == "CERT-A" ]]; } \
    && ok "failed replace rolled back (rc=$rc, original CERT-A preserved)" \
    || bad "rollback: rc=$rc store=$(nvstore_der "$IDX") (expected non-zero + CERT-A)"

echo "=== E: fresh index + write fails -> partial removed (back to undefined) ==="
nvstore_reset
rc=$(FAIL_NVWRITE_MATCH="CERT-B" run_inject "CERT-B" 6)
{ [[ "$rc" != "0" ]] && ! nvstore_has "$IDX"; } \
    && ok "partial cleaned (rc=$rc, index undefined)" \
    || bad "partial: rc=$rc defined=$(nvstore_has "$IDX" && echo yes || echo no)"

echo "=== F: existing index unsnapshot-able -> refuse without destroying ==="
nvstore_reset; nvstore_put "$IDX" "CERT-A"
rc=$(FAIL_NVREAD=1 run_inject "CERT-B" 6)
{ [[ "$rc" != "0" ]] && [[ "$(nvstore_der "$IDX")" == "CERT-A" ]]; } \
    && ok "refused unsnapshot-able replace (rc=$rc, CERT-A intact)" \
    || bad "refuse: rc=$rc store=$(nvstore_der "$IDX")"

echo "------------------------------------------------------------"
echo "ek-cert-inject rollback: PASS=$pass FAIL=$fail"
[[ "$fail" -eq 0 ]] || exit 1
