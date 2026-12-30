#!/usr/bin/env bash
# tests/check-hv-tsc-consistency.sh -- StealthVM R23 follow-up C (WP6)
#
# Static + model gate for Ring 3 / Ring 0 TSC consistency as seen by a VBS guest.
# Guards the reference-TSC sequence-semantics fix and the single-timeline contract.
#
#   A. SEQUENCE SEMANTICS (static, hv-reference-tsc.patch) -- the writer must use
#      seq == 0 as the "updating / invalid" marker (TLFS 7.8.4 / upstream
#      kvm_hv_setup_tsc_page), publish a NON-ZERO sequence via seq++, and skip 0
#      and 0xFFFFFFFF. The pre-fix scheme (0xFFFFFFFF-as-invalid, even-only
#      publish) MUST be gone -- it let a VBS guest accept a torn scale.
#   B. CORPUS invariants -- templates/hv-v9/tsc-consistency-corpus.sh publishes
#      REF_TSC_SEQ_INVALID=0 and the CPL-independence predicate.
#   C. MODEL -- tests/hv-tsc-consistency-model.py (truth tables), if python runs.
#
# Exit: 0 pass, 1 failure(s), 2 missing prerequisite, 77 no python: the model did
# not run (NOT a pass, even if the static checks are clean).
#
# NOT exercised (needs real HW / a KVM VBS guest): actual RDTSC values, CR4.TSD
# behaviour, or that securekernel accepts the timeline. The corpus carries the
# real-HW sampling recipe (reusing probe/x86-state); it has NOT been run here.

set -u

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
REFTSC="${REPO_ROOT}/patches/kvm/hv-reference-tsc.patch"
CORPUS="${REPO_ROOT}/templates/hv-v9/tsc-consistency-corpus.sh"
MODEL="${SCRIPT_DIR}/hv-tsc-consistency-model.py"

fail=0
err() { printf 'FAIL: %s\n' "$*" >&2; fail=$(( fail + 1 )); }
ok()  { printf 'ok  : %s\n' "$*"; }

for f in "$REFTSC" "$CORPUS" "$MODEL"; do
    [[ -r "$f" ]] || { printf 'FAIL: missing %s\n' "$f" >&2; exit 2; }
done

echo ""
echo "R23 Ring3/Ring0 TSC consistency gate (reference-TSC sequence + single timeline)"
echo ""

# =====================================================================
# A. reference-TSC sequence semantics (the fix)
# =====================================================================
a0=$fail
# Writer marks the update window with seq 0 (two phase writes).
n_zero=$(grep -cE '^\+[[:space:]]*page\.tsc_sequence = 0u;' "$REFTSC")
if [[ "$n_zero" -ge 2 ]]; then
    ok "writer marks seq=0 during the update window (>=2 phase writes)"
else
    err "hv-reference-tsc.patch: expected >=2 'page.tsc_sequence = 0u;' phase writes, found $n_zero"
fi
# Published sequence is bumped by seq++ ...
grep -qE '^\+[[:space:]]*seq\+\+;' "$REFTSC" \
    || err "hv-reference-tsc.patch: published sequence is not bumped with seq++"
# ... and skips 0 and 0xFFFFFFFF (upstream parity).
grep -qE 'seq == 0u \|\| seq == STEALTHVM_HV_REF_TSC_SEQ_INVALID' "$REFTSC" \
    || err "hv-reference-tsc.patch: published sequence does not skip 0 and 0xFFFFFFFF"
# The pre-fix even-only / 0xFFFFFFFF-as-updating-marker scheme must be GONE.
if grep -qE '\? 2u|seq \+ 2u|publish next even|publish INVALID' "$REFTSC"; then
    err "hv-reference-tsc.patch: pre-fix even-only / 0xFFFFFFFF-invalid scheme still present"
fi
# No phase write stamps the reserved 0xFFFFFFFF as the updating marker.
if grep -qE '^\+[[:space:]]*page\.tsc_sequence = STEALTHVM_HV_REF_TSC_SEQ_INVALID;' "$REFTSC"; then
    err "hv-reference-tsc.patch: still stamps 0xFFFFFFFF as the update-window marker"
fi
(( fail == a0 )) && ok "reference-TSC sequence semantics match TLFS 7.8.4 / upstream (0=invalid)"

# =====================================================================
# B. corpus invariants
# =====================================================================
b0=$fail
corpus_out="$(bash "$CORPUS" invariants 2>/dev/null)"
printf '%s\n' "$corpus_out" | grep -qx 'REF_TSC_SEQ_INVALID=0' \
    || err "corpus does not publish REF_TSC_SEQ_INVALID=0"
printf '%s\n' "$corpus_out" | grep -qx 'RDTSC_CPL_INDEPENDENT=1' \
    || err "corpus does not publish RDTSC_CPL_INDEPENDENT=1"
printf '%s\n' "$corpus_out" | grep -qx 'SINGLE_TIMELINE_VTL=1' \
    || err "corpus does not publish SINGLE_TIMELINE_VTL=1"
(( fail == b0 )) && ok "corpus publishes the Ring3/Ring0 consistency invariants"

# =====================================================================
# C. model
# =====================================================================
PY=""
skipped=0
for cand in python python3; do
    command -v "$cand" >/dev/null 2>&1 && { PY="$cand"; break; }
done
if [[ -n "$PY" ]]; then
    echo ""
    if "$PY" -I "$MODEL"; then
        ok "behavioural model (hv-tsc-consistency-model.py) passed"
    else
        err "behavioural model (hv-tsc-consistency-model.py) reported a mismatch"
    fi
else
    skipped=1
    printf 'note: python not found -- skipped behavioural model (static checks still ran)\n'
fi

echo ""
if (( fail == 0 && skipped )); then
    printf 'SKIP: behavioural model not run (exit 77 = not verified, NOT a pass)\n' >&2
    exit 77
fi
if (( fail == 0 )); then
    ok "R23 Ring3/Ring0 TSC consistency gate PASS (static + model; real HW NOT exercised)"
    exit 0
fi
printf 'FAIL: %d check(s) failed\n' "$fail" >&2
exit 1

