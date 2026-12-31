#!/usr/bin/env bash
# tests/check-qemu-apply-order.sh -- StealthVM R24 F4
#
# Collation-robustness gate for patches/qemu-acpi/*.patch.
#
# Compare all v*.patch files, including the helper, in two scratch trees.
# Each run tries the local base first and reports its status separately.
# Only the failure counts for v*.patch enter the verdict. An equal number
# of failures in both orders still fails the gate.
#
# Tree lookup: $1, STEALTHVM_PRISTINE_QEMU, QEMU_ACPI_TREE, then
# ${REPO_ROOT}/.cache/r19-qemu-11.0.3-tree-wide.snapshot.
#
# Exit codes
#   0 -- zero failures in both orders
#   1 -- at least one ordering has failures
#   2 -- missing patch tool, patch directory or v*.patch inputs
#  77 -- no usable pristine tree (not verified)
#
# Overrides
#   QEMU_ACPI_PATCH_DIR=/path       override patches/qemu-acpi
#   STEALTHVM_PRISTINE_QEMU=/path   pristine tree (same name the R23
#                                   pristine-symbols gate uses)
#   QEMU_ACPI_TREE=/path            alt env name (chain.sh)
#
# Scheduled unconditionally by install.sh --self-check. A 77 makes the
# aggregate INCOMPLETE (2) in the absence of failures.

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
PATCH_DIR="${QEMU_ACPI_PATCH_DIR:-${REPO_ROOT}/patches/qemu-acpi}"

info() { printf 'info: %s\n' "$*"; }
note() { printf 'note: %s\n' "$*"; }
warn() { printf 'warn: %s\n' "$*" >&2; }
err()  { printf 'FAIL: %s\n' "$*" >&2; }

# ---------------------------------------------------------------------
# Tree resolution.
# ---------------------------------------------------------------------
TREE="${1:-${STEALTHVM_PRISTINE_QEMU:-${QEMU_ACPI_TREE:-}}}"
if [[ -z "$TREE" ]]; then
    # SV-042: do not embed a specific developer's Temp snapshot path (an
    # environment leak that only ever existed on the author's box). Honor
    # explicit overrides ($1 / STEALTHVM_PRISTINE_QEMU / QEMU_ACPI_TREE) and a
    # repo-relative .cache snapshot only.
    for cand in "${REPO_ROOT}/.cache/r19-qemu-11.0.3-tree-wide.snapshot" ; do
        if [[ -d "$cand" ]]; then
            TREE="$cand"
            break
        fi
    done
fi

if [[ -z "$TREE" || ! -d "$TREE" ]]; then
    # SV-042/SV-010: a missing pristine QEMU tree means this gate verified
    # NOTHING. Exit 77 ("prerequisite unavailable / could not verify") rather
    # than 0, so neither a CI runner nor install.sh --self-check can mistake an
    # un-run gate for a passing one. 77 is distinct from the hard-fail code 2.
    cat >&2 <<'EOF'
SKIP: R24 F4 apply-order gate could NOT verify -- no pristine QEMU 11.0.3 tree.
      Provide one via: $1, STEALTHVM_PRISTINE_QEMU=/path, QEMU_ACPI_TREE=/path,
      or drop the r19 tree-wide snapshot under .cache/.
      (exit 77 = prerequisite unavailable, this is NOT a pass.)
EOF
    exit 77
fi

if [[ ! -d "$PATCH_DIR" ]]; then
    err "patches dir missing: $PATCH_DIR"
    exit 2
fi
command -v patch >/dev/null 2>&1 || { err "patch(1) not found in PATH"; exit 2; }

shopt -s nullglob
vpatches=( "$PATCH_DIR"/v*.patch )
shopt -u nullglob
if (( ${#vpatches[@]} == 0 )); then
    err "no v*.patch files under $PATCH_DIR"
    exit 2
fi

BASE_PATCH=""
if [[ -r "$PATCH_DIR/autovirt-base.patch" ]]; then
    BASE_PATCH="$PATCH_DIR/autovirt-base.patch"
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/qemu-apply-order.XXXXXX")"
trap 'rm -rf -- "$WORK"' EXIT

# ---------------------------------------------------------------------
# apply_one <tree> <patchfile>
#   A reverse/already-applied marker gives "idem" on nonzero exit.
#   Unlike the chain smoke this classifier has no mixed-reject check.
apply_one() {
    local tree="$1" pf="$2" out rc=0
    out="$(patch -p1 -F3 --forward --no-backup-if-mismatch \
                 --reject-file=/dev/null -i "$pf" -d "$tree" 2>&1 </dev/null)" || rc=$?
    if (( rc == 0 )); then
        printf 'pass'
    elif grep -qiE 'Reversed \(or previously applied\)|already applied' <<<"$out"; then
        # Genuine idempotent: patch saw its own +lines already in the
        # tree (base absorbed them, or we applied twice).  We deliberately
        # do NOT treat a bare "Skipping patch" as idempotent, because
        # GNU patch(1) also prints that line after a "File to patch:"
        # prompt that was dismissed when the target file is missing --
        # i.e. the exact ordering-failure signal this gate exists to
        # catch.  check-qemu-acpi-chain.sh uses the looser rule because
        # its focus is a "how many /15 applied?" threshold where idem
        # and pass are equivalent; here we must distinguish them.
        printf 'idem'
    else
        printf 'fail'
    fi
}

# ---------------------------------------------------------------------
# run_order <label> <collation_cmd>
#   Copies the tree, applies autovirt-base (if present), then every
#   v*.patch in the collation produced by `collation_cmd` (fed the
#   v*.patch paths on stdin, emitting them in the desired order on
#   stdout).  Prints "<label>: pass=N idem=M fail=K  fails: <list>".
#   Returns the fail count via the global FAIL_<LABEL> variable.
# ---------------------------------------------------------------------
run_order() {
    local label="$1" collation="$2"
    local tree="$WORK/tree-$label"
    cp -a -- "$TREE" "$tree" 2>/dev/null || cp -R -- "$TREE" "$tree"

    local base_status="absent"
    if [[ -n "$BASE_PATCH" ]]; then
        local r
        r="$(apply_one "$tree" "$BASE_PATCH")"
        case "$r" in
            pass|idem) base_status="applied" ;;
            *)         base_status="FAILED" ;;
        esac
    fi

    # Produce the collation.
    local ordered
    ordered="$(printf '%s\n' "${vpatches[@]}" | eval "$collation")"

    local pass=0 idem=0 fail=0
    local failed_list=""
    local pf r
    while IFS= read -r pf; do
        [[ -z "$pf" ]] && continue
        r="$(apply_one "$tree" "$pf")"
        case "$r" in
            pass) pass=$((pass + 1)) ;;
            idem) idem=$((idem + 1)) ;;
            fail) fail=$((fail + 1))
                  failed_list="$failed_list $(basename "$pf")" ;;
        esac
    done <<<"$ordered"

    printf '%-14s base=%s  pass=%d idem=%d fail=%d%s\n' \
        "$label" "$base_status" "$pass" "$idem" "$fail" \
        "${failed_list:+  fails:${failed_list}}"
    # Export via a global so caller can decide on RC.
    eval "FAIL_${label//-/_}=$fail"
}

echo ""
echo "R24 F4 apply-order gate -- patches/qemu-acpi/*.patch"
printf '  tree           : %s\n' "$TREE"
printf '  autovirt-base  : %s\n' "${BASE_PATCH:-absent}"
printf '  v*.patch count : %d\n' "${#vpatches[@]}"
echo ""

FAIL_sort=0
FAIL_sortV=0
run_order "sort"   "sort"
run_order "sortV"  "sort -V"

echo ""
if (( FAIL_sort == 0 && FAIL_sortV == 0 )); then
    info "ok  : both collations (sort, sort -V) apply cleanly against pristine"
    exit 0
fi

err "apply-order gate: sort=$FAIL_sort fails, sort -V=$FAIL_sortV fails"
if (( FAIL_sort != FAIL_sortV )); then
    err "collations DIVERGE -- a patch's apply outcome depends on filename order,"
    err "which is a latent portability bug.  Rename the offending patch so both"
    err "collations agree (R24 F1 renamed v12.5 -> v12a for exactly this reason)."
fi
exit 1
