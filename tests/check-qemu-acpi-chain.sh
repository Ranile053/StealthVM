#!/usr/bin/env bash
# tests/check-qemu-acpi-chain.sh -- StealthVM R21 (F6 chain-smoke)
#
# Full-chain *apply* smoke test for patches/qemu-acpi/.
#
# The R20 F6 static gate (tests/check-qemu-patch-counts.sh) only validates
# that each hunk header's "@@ -A,B +C,D @@" counts match its body; it never
# touches a source tree. This script is the complementary dynamic gate: it
# copies a real QEMU 11.0.3 source tree and actually runs `patch -F3` for
# the whole v2..v17 chain in module-09 order, then reports how many of the
# 16 scored ACPI patches apply cleanly.
#
# It is deliberately CI-safe: with no QEMU tree available it prints a skip
# line and exits 0, so it can sit in the same pre-build tier as the static
# checkers without forcing a multi-hundred-MB QEMU checkout into CI.
#
# ---------------------------------------------------------------------
# Usage
#   tests/check-qemu-acpi-chain.sh [QEMU_SRC_TREE]
#   QEMU_ACPI_TREE=/path/to/qemu-11.0.3 tests/check-qemu-acpi-chain.sh
#
# Tree selection (first non-empty wins):
#   1. $1                  positional arg
#   2. $QEMU_ACPI_TREE     environment
#   (neither set -> skip, exit 0)
#
# AutoVirt base (applied FIRST, uncounted; see patches/qemu-acpi/README.md
# and autovirt-requirements.md). Discovery mirrors module 09:
#   1. $ACPI_AUTOVIRT_BASE_PATCH          environment (path to a patch)
#   2. patches/qemu-acpi/autovirt-base.patch   repo-local drop-in
#   (neither present -> skipped with a note; after R22 F1 the AutoVirt-
#    dependent remnant is v3/v4/v7/v8/v12/v15 and is then expected to FAIL
#    -- v2 was deleted in R22 F1 and is no longer part of this set.  See
#    patches/qemu-acpi/autovirt-requirements.md's Fail-Mode table for the
#    per-patch rationale.)
#
# ---------------------------------------------------------------------
# Apply order
#   == module 09's order == bash glob of v*.patch (alphanumeric filename
#   order).  After R22 F1 removed v2-cumulative.patch and R24 F1 renamed
#   v12.5-env-helpers.patch to v12a-env-helpers.patch the glob expands to:
#     v10 v11 v12 v12a v13 v14 v15 v16 v17 v3 v4 v5 v6 v7 v8 v9
#   (15 scored patches + 1 helper, down from 16 + 1 pre-R22).  This
#   mirrors modules/09-qemu-acpi-hardening.sh (which iterates
#   "$pdir"/*.patch) and patches/qemu-acpi/README.md's manual repro block.
#
#   The order is load-bearing: v12a-env-helpers.patch CREATES
#   hw/acpi/stealthvm.c, and it sorts BEFORE v9/v17 (which patch that new
#   file) in both alphanumeric and `sort -V` order after the R24 F1 rename
#   (pre-R24 the v12.5 spelling sorted correctly only under glob and would
#   place v9 before the helper under `sort -V`).  The rename neutralized
#   the collation hazard; the glob order below is still what the script
#   uses so that it mirrors module 09 exactly.
#
# R22 F2/F3 note (v9-mcfg-base + v17-amd-mcfg-ivrs chain-order fix):
#   The R22 scope review considered three remediation options:
#     (A) keep the harness in glob order so the helper sorts before v9/v17
#         (zero patch-body edits).
#     (B) rename the helper to a name that sorts earlier in every collation
#         (e.g. v12a-env-helpers.patch) -- chosen in R24 F1.
#     (C) inline the helper's stealthvm.c creation into v9's body -- rejected.
#   R22 F2/F3 initially settled on option (A).  R24 F1 additionally applied
#   option (B) by renaming v12.5-env-helpers.patch to v12a-env-helpers.patch,
#   so both the glob order and `sort -V` now place the helper before v9/v17
#   and the hw/acpi/stealthvm.c-touching hunks of v9/v17 always anchor
#   against the file the helper has already created.
#
# Scored set (the "/15" after R22 F1)
#   The integer-numbered table-shaping patches v3..v17 (15 of them after
#   v2's deletion).  Interstitial helper patches -- the v12a-env-helpers
#   patch (pre-R24 F1 it was v12.5-env-helpers), or any *env-helpers*
#   patch -- are applied in-sequence but are NOT part of the /15: they
#   add new translation units, not spoofed ACPI tables, and are tallied
#   on a separate "helper" line.  This matches module 09's gate_for map,
#   which lists exactly 15 qemu-acpi entries post-R22 (v12a is not among
#   them).
#
# ---------------------------------------------------------------------
# Exit
#   0 - no tree configured (CI-safe skip), OR all REQUIRED steps succeeded AND
#       scored_pass >= threshold
#   1 - a required step FAILED: scored_pass < threshold (QEMU_ACPI_MIN_PASS,
#       default 15), a scored patch rejected (including a mixed idem+reject --
#       see AR-53 in apply_one), or a PRESENT AutoVirt base patch failed to
#       apply (AR-53: a failed required base is no longer a warn-and-continue)
#   2 - could-not-verify / incomplete: setup error (tree arg is not a dir,
#       patch(1) missing, patches/qemu-acpi/ missing, or no v*.patch files), OR
#       the required scored set is incomplete -- the threshold exceeds the
#       number of scored patches present (e.g. some v*.patch files are missing),
#       so the full required set was never evaluated (AR-53)
#
# Overrides
#   QEMU_ACPI_MIN_PASS=N              scored passes required (default 15 --
#                                     R24 F2 raised the floor from 12 to 15
#                                     after R23 brought all 15 scored patches
#                                     to PASS against pristine 11.0.3 +
#                                     autovirt-base; any new breakage now
#                                     trips the script instead of silently
#                                     slipping past CI.)
#   ACPI_AUTOVIRT_BASE_PATCH=/path    AutoVirt base (see above)
#   QEMU_ACPI_PATCH_DIR=/path         override patches/qemu-acpi location
#
# Intended wiring: optional dynamic tier of install.sh --self-check, run
# only when QEMU_ACPI_VERIFY_TREE is exported (see install.sh self_check()).

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
PATCH_DIR="${QEMU_ACPI_PATCH_DIR:-${REPO_ROOT}/patches/qemu-acpi}"
MIN_PASS="${QEMU_ACPI_MIN_PASS:-15}"

info() { printf 'ok  : %s\n' "$*"; }
note() { printf 'note: %s\n' "$*"; }
warn() { printf 'warn: %s\n' "$*" >&2; }
err()  { printf 'FAIL: %s\n' "$*" >&2; }

# ---------------------------------------------------------------------
# Tree selection -- skip (exit 0) when nothing is configured.
# ---------------------------------------------------------------------
TREE="${1:-${QEMU_ACPI_TREE:-}}"
if [[ -z "$TREE" ]]; then
    cat <<'EOF'
SKIP: no QEMU source tree configured.
      tests/check-qemu-acpi-chain.sh is a full-chain apply smoke test; it
      needs a QEMU 11.0.3 source tree to patch. Provide one via:
        tests/check-qemu-acpi-chain.sh /path/to/qemu-11.0.3
        QEMU_ACPI_TREE=/path/to/qemu-11.0.3 tests/check-qemu-acpi-chain.sh
      Exiting 0 (CI-safe skip -- no tree is not a failure).
EOF
    exit 0
fi

if [[ ! -d "$TREE" ]]; then
    err "QEMU tree is not a directory: $TREE"
    exit 2
fi
command -v patch >/dev/null 2>&1 || { err "patch(1) not found in PATH"; exit 2; }
[[ -d "$PATCH_DIR" ]] || { err "patches dir missing: $PATCH_DIR"; exit 2; }

# ---------------------------------------------------------------------
# Scratch copy -- never patch the caller's tree in place.
# ---------------------------------------------------------------------
WORK="$(mktemp -d "${TMPDIR:-/tmp}/qemu-acpi-chain.XXXXXX")"
cleanup() { rm -rf -- "$WORK"; }
trap cleanup EXIT
TREEWORK="$WORK/tree"
cp -a -- "$TREE" "$TREEWORK" 2>/dev/null || cp -R -- "$TREE" "$TREEWORK"
[[ -d "$TREEWORK/hw" ]] || \
    warn "copied tree has no hw/ dir -- is '$TREE' really a QEMU source tree?"

# ---------------------------------------------------------------------
# apply_one <patchfile>
#   Runs `patch -p1 -F3 --forward` against the scratch tree, discarding
#   rejects and backups. Prints "<kind>|<diag>" and ALWAYS returns 0, where
#   <kind> is one of:
#     pass  - every hunk applied (possibly with fuzz); patch(1) rc == 0
#     idem  - rc != 0, patch(1) says the content is already present
#             ("Reversed (or previously applied) ... Skipping patch"), AND no
#             hunk rejected. The tree still ends in the intended state -- e.g.
#             the AutoVirt base folded in v2/v3's groundwork, so v2/v3
#             reverse-detect. Counts as covered, matching module 09's fail-open
#             idempotent[] bucket so the smoke test and the real installer
#             agree on what "applied" means.
#     fail  - a genuine reject / missing file / malformed hunk. AR-53: this now
#             INCLUDES a "mixed" patch whose output carries BOTH reject and
#             already-applied markers -- reject wins, so a residual .rej can no
#             longer hide behind an idem verdict and be scored as a pass.
#   <diag> is the first diagnostic line (empty for pass).
#   stdin is /dev/null so a "File to patch:" prompt can never hang CI.
# ---------------------------------------------------------------------
apply_one() {
    local pf="$1" out rc=0 kind diag=""
    out="$(patch -p1 -F3 --forward --no-backup-if-mismatch \
                 --reject-file=/dev/null -i "$pf" -d "$TREEWORK" 2>&1 </dev/null)" || rc=$?
    if (( rc == 0 )); then
        kind="pass"
    elif grep -qiE 'FAILED|rejected|No such file|malformed|can.t find|Only garbage' <<<"$out"; then
        # AR-53: a genuine reject / missing file / malformed hunk is a FAILURE,
        # even when OTHER hunks of the same patch reverse-detect as already-
        # applied. Pre-AR-53 the idempotent check ran FIRST, so a mixed
        # "idem + reject" was labelled idem and counted as a pass -- hiding a
        # residual .rej behind an "already applied" verdict. Reject markers now
        # win over idempotent markers: FAILURE is separated from SKIP, and a
        # bad marker combination can no longer read as covered.
        kind="fail"
    elif grep -qiE 'Reversed \(or previously applied\)|already applied|Skipping patch' <<<"$out"; then
        kind="idem"
    else
        kind="fail"
    fi
    if [[ "$kind" == "idem" ]]; then
        # Reaching here means rc != 0, reverse/already-applied markers present,
        # and NO reject markers (those were caught above) -- a clean idempotent.
        diag="$(printf '%s\n' "$out" \
            | grep -m1 -iE 'Reversed \(or previously applied\)|already applied|Skipping patch' \
            || true)"
    elif [[ "$kind" == "fail" ]]; then
        diag="$(printf '%s\n' "$out" \
            | grep -m1 -iE 'FAILED|rejected|No such file|malformed|can.t find|Only garbage' \
            || true)"
        # AR-53: if the failure co-occurs with reverse/already-applied markers,
        # annotate it so the table shows this was a mixed idem+reject, not a
        # plain reject -- but the verdict stays FAIL.
        if grep -qiE 'Reversed \(or previously applied\)|already applied|Skipping patch' <<<"$out"; then
            diag="$diag [mixed: reject + already-applied hunks]"
        fi
    fi
    printf '%s|%s' "$kind" "$diag"
}

# ---------------------------------------------------------------------
# AutoVirt base (uncounted) -- applied first if present.
# ---------------------------------------------------------------------
BASE_STATUS="absent"
base_patch=""
if [[ -n "${ACPI_AUTOVIRT_BASE_PATCH:-}" ]]; then
    if [[ -r "$ACPI_AUTOVIRT_BASE_PATCH" ]]; then
        base_patch="$ACPI_AUTOVIRT_BASE_PATCH"
    else
        warn "ACPI_AUTOVIRT_BASE_PATCH set but unreadable: $ACPI_AUTOVIRT_BASE_PATCH"
    fi
elif [[ -r "$PATCH_DIR/autovirt-base.patch" ]]; then
    base_patch="$PATCH_DIR/autovirt-base.patch"
fi

# AR-53: a PRESENT-but-failed AutoVirt base is a required-step failure, not a
# warn-and-continue. base_failed is consulted at verdict time so a broken base
# fails the gate (exit 1) even if the scored tally would otherwise clear the
# threshold. (base absent is still a legitimate skip -- see BASE_STATUS=absent.)
base_failed=0
if [[ -n "$base_patch" ]]; then
    base_line="$(apply_one "$base_patch")"
    case "${base_line%%|*}" in
        pass|idem) BASE_STATUS="applied" ;;
        *)         BASE_STATUS="FAILED"
                   base_failed=1
                   warn "AutoVirt base patch did not apply cleanly: $base_patch" ;;
    esac
fi

# ---------------------------------------------------------------------
# Ordered chain: glob = module-09 order.
# ---------------------------------------------------------------------
shopt -s nullglob
chain=( "$PATCH_DIR"/v*.patch )
shopt -u nullglob
(( ${#chain[@]} > 0 )) || { err "no v*.patch files under $PATCH_DIR"; exit 2; }

# A patch is an (uncounted) helper if its basename carries the
# *env-helpers* name (e.g. v12a-env-helpers.patch after R24 F1; was
# v12.5-env-helpers.patch pre-R24) or is a fractional version
# (v<N>.<M>-*) -- infrastructure, not a scored ACPI table.  The
# fractional-version branch is retained as a safety net for any future
# interstitial helper spelled with a dotted version; after R24 F1 no
# shipping patch matches it.
is_helper() {
    local b; b="$(basename "$1")"
    [[ "$b" == *env-helpers* ]] && return 0
    [[ "$b" =~ ^v[0-9]+\.[0-9]+- ]] && return 0
    return 1
}

declare -a rows=()
scored_total=0
scored_pass=0
scored_idem=0
helper_total=0
helper_pass=0

for pf in "${chain[@]}"; do
    b="$(basename "$pf")"
    line="$(apply_one "$pf")"
    kind="${line%%|*}"; diag="${line#*|}"
    case "$kind" in
        pass) res="PASS" ;;
        idem) res="IDEM" ;;
        *)    res="FAIL" ;;
    esac
    if is_helper "$pf"; then
        helper_total=$((helper_total + 1))
        if [[ "$res" != FAIL ]]; then helper_pass=$((helper_pass + 1)); fi
        rows+=("$(printf '%-34s %-4s [helper]%s' "$b" "$res" "${diag:+  -- $diag}")")
    else
        scored_total=$((scored_total + 1))
        if [[ "$res" != FAIL ]]; then scored_pass=$((scored_pass + 1)); fi
        if [[ "$res" == IDEM ]]; then scored_idem=$((scored_idem + 1)); fi
        rows+=("$(printf '%-34s %-4s%s' "$b" "$res" "${diag:+  -- $diag}")")
    fi
done

# ---------------------------------------------------------------------
# Summary table (rows in apply order).
# ---------------------------------------------------------------------
echo
echo "QEMU ACPI chain apply smoke -- module-09 order, patch -F3 --forward"
printf '  tree          : %s\n' "$TREE"
printf '  autovirt-base : %s%s\n' "$BASE_STATUS" "${base_patch:+ ($base_patch)}"
echo "----------------------------------- ------"
printf '%-34s %s\n' "patch (apply order)" "result"
echo "----------------------------------- ------"
for r in "${rows[@]}"; do printf '%s\n' "$r"; done
echo "----------------------------------- ------"
printf 'scored : %d/%d passed (%d idempotent/base-absorbed)    helper : %d/%d    threshold : %d\n' \
    "$scored_pass" "$scored_total" "$scored_idem" "$helper_pass" "$helper_total" "$MIN_PASS"

echo

# AR-53: a present-but-failed AutoVirt base is a REQUIRED-step failure. The base
# lays the groundwork the scored chain anchors against, so if it was found but
# did not apply cleanly the run is untrustworthy regardless of the scored tally.
# Fail closed BEFORE the threshold comparison.
if (( base_failed )); then
    err "chain smoke: AutoVirt base present but did NOT apply (${base_patch}) -- required step did not succeed"
    exit 1
fi

# AR-53: separate INCOMPLETE from FAIL. If the threshold (the required number of
# scored passes) exceeds the scored patches actually present, the required set
# is incomplete -- e.g. some scored v*.patch files are missing from the tree, so
# the full required set was never evaluated. That is "could not verify", not
# "verified and below bar": report INCOMPLETE (exit 2) rather than letting a
# shrunken scored_total be compared against the bar, and never pass.
if (( MIN_PASS > scored_total )); then
    # AR-53: print with an INCOMPLETE prefix (not err()'s "FAIL:") so the human
    # label matches the exit-2 (could-not-verify) semantics.
    printf 'INCOMPLETE: chain smoke: threshold %d exceeds scored patches present (%d) -- required scored set is incomplete (missing v*.patch files?); the full required set was never evaluated\n' \
        "$MIN_PASS" "$scored_total" >&2
    if [[ "$BASE_STATUS" == "absent" ]]; then
        warn "no AutoVirt base applied -- set ACPI_AUTOVIRT_BASE_PATCH=<path> or drop patches/qemu-acpi/autovirt-base.patch."
    fi
    exit 2
fi

if (( scored_pass >= MIN_PASS )); then
    info "chain smoke PASS ($scored_pass/$scored_total scored patches applied >= threshold $MIN_PASS)"
    exit 0
else
    err "chain smoke: only $scored_pass/$scored_total scored patches applied (threshold $MIN_PASS)"
    if [[ "$BASE_STATUS" == "absent" ]]; then
        warn "no AutoVirt base applied -- v3/v4/v7/v8/v12/v15 are AutoVirt-dependent and expected to fail (R22 F1: v2 was deleted from the tree)."
        warn "set ACPI_AUTOVIRT_BASE_PATCH=<path> (or drop patches/qemu-acpi/autovirt-base.patch) to raise coverage,"
        warn "or lower the bar with QEMU_ACPI_MIN_PASS=<n> for a pristine-only (no-base) smoke."
    fi
    exit 1
fi
