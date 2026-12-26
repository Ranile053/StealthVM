#!/usr/bin/env bash
# tests/check-qemu-patch-apply-idempotent.sh -- StealthVM R25 F4
#
# Double-apply-safety gate for patches/qemu-acpi/*.patch.
#
# Rationale
# ---------
# Module 09 applies qemu-acpi patches with
#   patch -p1 --forward --fuzz=3
# If a sentinel-logic bug causes the same patch to be applied twice,
# fuzz=3 can mask the second application by re-anchoring against a
# "nearby" context match that happens to be a different occurrence of
# the pre-image inside the same file.  The tree then silently carries
# the patch twice (duplicated struct members, doubled table entries,
# malformed ACPI).
#
# This gate exercises re-application at EXACTLY the production fuzz
# level (--fuzz=3) so every silent-re-apply class fuzz=3 would allow in
# module 09 also trips here.  Testing at a stricter fuzz=0 would be a
# SUBSET: fuzz=0 requires exact context match and therefore misses the
# "slop match elsewhere" hazard that fuzz=3 enables.  A DOUBLE_APPLY
# verdict from this gate means production could silently double-apply
# the same hunks.
#
# Phase 1 at fuzz=3 also matches apply-order.sh (R24 F4), so the
# baseline "chain applies" count is consistent across both gates.
#
# Baseline exceptions
# -------------------
# Six existing patches (v5-dsdt-iommu, v6-pcihp-cleanup, v12b-mcfg-base,
# v13-amd-srat-ccd, v15-amd-pptt, v17-amd-mcfg-ivrs) each have at least
# one hunk whose pre-image context is repeated elsewhere in the target
# file closely enough that --fuzz=3 re-anchors against the duplicate on
# re-apply.  These are tracked in BASELINE_DOUBLE_APPLY below.  The
# production hazard they would otherwise create is mitigated at the
# invocation layer: module 09's qemu_apply_acpi_patches() is gated by a
# $QEMU_DIR/.autovirt-applied regular-file sentinel (added R25 F5), so
# the function short-circuits on any re-invocation and the chain is
# never applied twice.  Any NEW DOUBLE_APPLY outside the baseline fails
# this gate -- the baseline is a baked-in allowlist, not a knob.  A new
# "is this a legitimate addition?" exception must be explicit.
#
# Approach
# --------
# Phase 1 -- apply the full chain, NOT dry-run:
#   Copy the pristine tree to a scratch dir.  Apply autovirt-base.patch
#   (if present, uncounted, matches chain.sh / apply-order.sh), then
#   every v*.patch in `sort -V` order.  Use --fuzz=3 (production parity).
#   Classify each outcome:
#     rc=0 AND no reversed markers        -> pass  (clean apply)
#     rc=0 AND reversed markers present   -> idem  (mixed hunks)
#     rc!=0 AND reversed markers present  -> idem  (base-absorbed)
#     rc!=0 otherwise                     -> fail  (not eligible)
#   Only pass/idem patches are eligible for Phase 2 re-apply tests.
#
# Phase 2 -- re-apply each eligible patch against the Phase-1 tree,
#            with --dry-run so the baseline is never mutated and a
#            DOUBLE_APPLY cannot contaminate subsequent re-apply tests:
#     rc=0 AND reversed markers present   -> IDEM_CLEAN
#     rc=0 AND no reversed markers        -> DOUBLE_APPLY  (bug!)
#     rc!=0 AND reversed markers present  -> IDEM_CLEAN
#     rc!=0 AND rejected markers (no rev) -> REJECT_CLEAN
#     rc!=0 AND neither                   -> REJECT_CLEAN  (conservative)
#
# Tree resolution (first non-empty wins; mirrors apply-order.sh /
# pristine-symbols.sh):
#   $1                              positional argument
#   $STEALTHVM_PRISTINE_QEMU
#   $QEMU_ACPI_TREE                 (chain.sh's env var)
#   fallback dir list:
#     C:/Users/.../r19-qemu-11.0.3-tree-wide.snapshot
#     /tmp/claude/s/015540522568/scratchpad/r19-qemu-11.0.3-tree-wide.snapshot
#     ${REPO_ROOT}/.cache/r19-qemu-11.0.3-tree-wide.snapshot
#
# Exit codes
#   0 -- every eligible patch is IDEM_CLEAN or REJECT_CLEAN on re-apply,
#        OR no pristine tree reachable (CI-safe skip, task rule #5).
#   1 -- any DOUBLE_APPLY detected.
#   2 -- setup error (patch(1) missing, patches dir missing, no
#        v*.patch files, explicit $1 is not a directory).
#
# Overrides
#   QEMU_ACPI_PATCH_DIR=/path       override patches/qemu-acpi (adversarial
#                                   plumbing + module-09 parity)
#   STEALTHVM_PRISTINE_QEMU=/path   pristine tree (same name R23 pristine-
#                                   symbols gate uses)
#   QEMU_ACPI_TREE=/path            alt env name (chain.sh parity)
#
# Intended wiring: static --self-check tier of install.sh, after the
# R24 F4 apply-order gate.  Self-skips with RC=0 when no tree is
# reachable, so CI without a QEMU checkout remains green.

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
PATCH_DIR="${QEMU_ACPI_PATCH_DIR:-${REPO_ROOT}/patches/qemu-acpi}"

# Baseline DOUBLE_APPLY allowlist (see header comment for rationale).
# Each entry re-anchors elsewhere in its target file under --fuzz=3 on
# re-apply.  All mitigated in production by the module 09 entry-level
# .autovirt-applied sentinel (R25 F5).
BASELINE_DOUBLE_APPLY=(
    v5-dsdt-iommu.patch
    v6-pcihp-cleanup.patch
    v12b-mcfg-base.patch
    v13-amd-srat-ccd.patch
    v15-amd-pptt.patch
    v17-amd-mcfg-ivrs.patch
)
is_baseline_double_apply() {
    local name="$1" b
    for b in "${BASELINE_DOUBLE_APPLY[@]}"; do
        [[ "$name" == "$b" ]] && return 0
    done
    return 1
}

info() { printf 'info: %s\n' "$*"; }
note() { printf 'note: %s\n' "$*"; }
warn() { printf 'warn: %s\n' "$*" >&2; }
err()  { printf 'FAIL: %s\n' "$*" >&2; }

# ---------------------------------------------------------------------
# Tree resolution.  Matches apply-order.sh and pristine-symbols.sh.
# ---------------------------------------------------------------------
# An explicit $1 that is not a directory is a hard setup error (operator
# typo); only the ENV-fed path is silently skipped when absent.  Captured
# before the empty-check so we don't collapse "$1 given, wrong" into the
# CI-safe skip path.
EXPLICIT_ARG="${1:-}"
if [[ -n "$EXPLICIT_ARG" && ! -d "$EXPLICIT_ARG" ]]; then
    err "explicit tree arg is not a directory: $EXPLICIT_ARG"
    exit 2
fi

TREE="${EXPLICIT_ARG:-${STEALTHVM_PRISTINE_QEMU:-${QEMU_ACPI_TREE:-}}}"
if [[ -z "$TREE" ]]; then
    for cand in \
        "C:/Users/ER/AppData/Local/Temp/claude/s/015540522568/scratchpad/r19-qemu-11.0.3-tree-wide.snapshot" \
        "/tmp/claude/s/015540522568/scratchpad/r19-qemu-11.0.3-tree-wide.snapshot" \
        "${REPO_ROOT}/.cache/r19-qemu-11.0.3-tree-wide.snapshot" ; do
        if [[ -d "$cand" ]]; then
            TREE="$cand"
            break
        fi
    done
fi

if [[ -z "$TREE" || ! -d "$TREE" ]]; then
    cat <<'EOF'
info: R25 F4 patch-apply-idempotent gate: no QEMU source tree reachable
      (set STEALTHVM_PRISTINE_QEMU=/path/to/qemu-11.0.3, QEMU_ACPI_TREE=/path,
       pass the path as $1, or drop the r19 tree-wide snapshot under
       .cache/ to enable) -- skipping (CI-safe).
EOF
    exit 0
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

# sort -V (version-numeric); task-mandated.  After R24 F1's
# v12.5 -> v12a rename this is identical to the module-09 glob order.
ordered_v=()
while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    ordered_v+=( "$line" )
done < <(printf '%s\n' "${vpatches[@]}" | sort -V)

WORK="$(mktemp -d "${TMPDIR:-/tmp}/qemu-idempotent.XXXXXX")"
trap 'rm -rf -- "$WORK"' EXIT

TREEWORK="$WORK/tree"
cp -a -- "$TREE" "$TREEWORK" 2>/dev/null || cp -R -- "$TREE" "$TREEWORK"

echo ""
echo "R25 F4 patch-apply-idempotent gate -- patches/qemu-acpi/*.patch"
printf '  tree           : %s\n' "$TREE"
printf '  autovirt-base  : %s\n' "${BASE_PATCH:-absent}"
printf '  v*.patch count : %d\n' "${#vpatches[@]}"
echo ""

# ---------------------------------------------------------------------
# apply_patch_fuzz3 <patchfile>
#   Echoes "pass"|"idem"|"fail" on stdout.  Applies $pf to $TREEWORK
#   (NOT dry-run) with --fuzz=3 matching (production parity, same as
#   module 09 and apply-order.sh).  Never exits non-zero -- rc from
#   patch(1) is captured and classified via reversed-marker scan.
# ---------------------------------------------------------------------
apply_patch_fuzz3() {
    local pf="$1" out rc=0
    out="$(patch -p1 --fuzz=3 --forward --no-backup-if-mismatch \
                 --reject-file=/dev/null -i "$pf" -d "$TREEWORK" 2>&1 </dev/null)" || rc=$?
    local has_reversed=0
    if grep -qiE 'Reversed \(or previously applied\)|already applied' <<<"$out"; then
        has_reversed=1
    fi
    if (( rc == 0 )); then
        if (( has_reversed == 1 )); then
            printf 'idem'
        else
            printf 'pass'
        fi
    else
        if (( has_reversed == 1 )); then
            # base-absorbed (chain.sh semantics): tree ended in patched state.
            printf 'idem'
        else
            printf 'fail'
        fi
    fi
}

# ---------------------------------------------------------------------
# reapply_test <patchfile>
#   Echoes "IDEM_CLEAN"|"REJECT_CLEAN"|"DOUBLE_APPLY".  Uses --dry-run
#   so $TREEWORK is NOT mutated -- a DOUBLE_APPLY cannot contaminate
#   subsequent re-apply tests in the same loop.
#
#   Bare "Skipping patch" is deliberately EXCLUDED from the reversed-
#   marker set: GNU patch(1) also prints that after a dismissed
#   "File to patch:" prompt, which routes a reject into REJECT_CLEAN
#   (still a PASS state for the gate), not IDEM_CLEAN.  Only the
#   explicit "Reversed (or previously applied)" / "already applied"
#   strings count as the idempotent-detected signal -- same strict
#   rule as apply-order.sh.
# ---------------------------------------------------------------------
reapply_test() {
    local pf="$1" out rc=0
    out="$(patch -p1 --dry-run --fuzz=3 --forward --no-backup-if-mismatch \
                 --reject-file=/dev/null -i "$pf" -d "$TREEWORK" 2>&1 </dev/null)" || rc=$?
    local has_reversed=0 has_rejected=0
    if grep -qiE 'Reversed \(or previously applied\)|already applied' <<<"$out"; then
        has_reversed=1
    fi
    if grep -qiE 'FAILED at (hunk|Hunk)|rejected|can.?t find file|No such file|malformed|Only garbage|Skipping patch' <<<"$out"; then
        has_rejected=1
    fi
    if (( rc == 0 )); then
        if (( has_reversed == 1 )); then
            printf 'IDEM_CLEAN'
        else
            # Silent success: patch(1) applied again at --fuzz=3 with no
            # reversed-detected marker -- the exact production hazard
            # this gate exists to catch (module 09 also runs at fuzz=3).
            printf 'DOUBLE_APPLY'
        fi
    else
        if (( has_reversed == 1 )); then
            printf 'IDEM_CLEAN'
        elif (( has_rejected == 1 )); then
            printf 'REJECT_CLEAN'
        else
            # Conservative: any non-zero rc without a reversed marker
            # is non-silent, so it is safe to call REJECT_CLEAN.
            printf 'REJECT_CLEAN'
        fi
    fi
}

# =====================================================================
# Phase 1 -- apply the full chain, counted per patch.
# =====================================================================
echo "phase 1 : applying chain at --fuzz=3 (sort -V order, production parity)"
BASE_STATUS="absent"
if [[ -n "$BASE_PATCH" ]]; then
    r="$(apply_patch_fuzz3 "$BASE_PATCH")"
    case "$r" in
        pass|idem) BASE_STATUS="applied" ;;
        *)         BASE_STATUS="FAILED" ;;
    esac
    printf '  %-40s  %s\n' "$(basename "$BASE_PATCH")" "$r"
fi

phase1_pass=0
phase1_idem=0
phase1_fail=0
eligible=()
phase1_fail_list=""
for pf in "${ordered_v[@]}"; do
    r="$(apply_patch_fuzz3 "$pf")"
    case "$r" in
        pass)
            phase1_pass=$((phase1_pass + 1))
            eligible+=( "$pf" )
            ;;
        idem)
            phase1_idem=$((phase1_idem + 1))
            eligible+=( "$pf" )
            ;;
        fail)
            phase1_fail=$((phase1_fail + 1))
            phase1_fail_list="$phase1_fail_list $(basename "$pf")"
            ;;
    esac
    printf '  %-40s  %s\n' "$(basename "$pf")" "$r"
done

echo ""
printf 'phase 1 : base=%s  pass=%d idem=%d fail=%d  (eligible=%d)\n' \
    "$BASE_STATUS" "$phase1_pass" "$phase1_idem" "$phase1_fail" "${#eligible[@]}"
if (( phase1_fail > 0 )); then
    note "phase-1 fails (expected for AutoVirt-dependent patches when base absent):${phase1_fail_list}"
fi

# =====================================================================
# Phase 2 -- re-apply each eligible patch at --fuzz=3 --dry-run.
# =====================================================================
echo ""
echo "phase 2 : re-apply test at --fuzz=3 --dry-run (DOUBLE_APPLY = silent re-apply)"

idem_clean=0
reject_clean=0
double_apply_baseline=0
double_apply_new=0
double_apply_new_list=""
double_apply_baseline_list=""
for pf in "${eligible[@]}"; do
    r="$(reapply_test "$pf")"
    name="$(basename "$pf")"
    case "$r" in
        IDEM_CLEAN)
            idem_clean=$((idem_clean + 1))
            ;;
        REJECT_CLEAN)
            reject_clean=$((reject_clean + 1))
            ;;
        DOUBLE_APPLY)
            if is_baseline_double_apply "$name"; then
                double_apply_baseline=$((double_apply_baseline + 1))
                double_apply_baseline_list="$double_apply_baseline_list $name"
                r="DOUBLE_APPLY (baseline, mitigated by m09 sentinel)"
            else
                double_apply_new=$((double_apply_new + 1))
                double_apply_new_list="$double_apply_new_list $name"
            fi
            ;;
    esac
    printf '  %-40s  %s\n' "$name" "$r"
done

echo ""
printf 'phase 2 : IDEM_CLEAN=%d REJECT_CLEAN=%d DOUBLE_APPLY(baseline)=%d DOUBLE_APPLY(new)=%d\n' \
    "$idem_clean" "$reject_clean" "$double_apply_baseline" "$double_apply_new"
echo ""

# =====================================================================
# Verdict.
# =====================================================================
if (( double_apply_new == 0 )); then
    if (( double_apply_baseline > 0 )); then
        info "ok  : no NEW DOUBLE_APPLY candidates -- baseline allowlist matches${double_apply_baseline_list}"
        info "       (production parity: module 09 applies with --fuzz=3, same setting as this"
        info "        gate.  Baseline patches are mitigated by m09 entry-level .autovirt-applied"
        info "        sentinel (R25 F5): qemu_apply_acpi_patches() short-circuits on re-invocation."
    else
        info "ok  : no DOUBLE_APPLY candidates -- re-application is always non-silent at fuzz=3"
        info "       (production parity: module 09 applies with --fuzz=3, same setting as this"
        info "        gate.  Every silent-re-apply class production could hit also trips here.)"
    fi
    exit 0
fi

err "NEW DOUBLE_APPLY detected (silent re-apply at --fuzz=3, outside baseline):${double_apply_new_list}"
err "  Module 09 applies qemu-acpi patches with --fuzz=3, the same setting as this"
err "  gate.  A silent re-apply here would also go silent in production if module 09's"
err "  entry-level .autovirt-applied sentinel is bypassed, so a sentinel-logic bug or"
err "  duplicated-chain invocation would doubly land the same hunks (duplicated struct"
err "  members, doubled table entries, malformed ACPI)."
err "  Remediation (pick one):"
err "    (a) rework the offending patch's context so the pre-image anchor is unique"
err "        in the target file (prefer this -- defense in depth);"
err "    (b) add the patch to BASELINE_DOUBLE_APPLY in this script with a comment"
err "        citing the specific m09 sentinel that mitigates it and the rationale."
exit 1
