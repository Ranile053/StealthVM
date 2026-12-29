#!/usr/bin/env bash
# templates/hv-v9/tsc-consistency-corpus.sh -- StealthVM R23 follow-up C (WP6)
#
# Ring 3 / Ring 0 TSC consistency corpus for a VBS-enabled Windows guest.
#
# ----------------------------------------------------------------------
# WHY
# ----------------------------------------------------------------------
# A VBS/HVCI guest reads time at several privilege levels that must agree on
# ONE monotonic timeline:
#   - RDTSC / RDTSCP at CPL0 (kernel / securekernel) and CPL3 (user),
#   - the Hyper-V reference-TSC page (enlightened read), and
#   - HV_X64_MSR_TIME_REF_COUNT (fallback while the page is updating).
# A per-CPL offset, a non-monotonic step across a ring transition, or a torn
# reference-TSC read makes securekernel (VTL1) distrust the hypervisor.
#
# This corpus publishes (a) the consistency INVARIANTS the kernel patches must
# satisfy and (b) a real-hardware SAMPLING RECIPE that reuses the existing
# probe/x86-state tool. It pins NO cycle values -- those are hardware/runtime.
#
# ----------------------------------------------------------------------
# NOT RUN HERE
# ----------------------------------------------------------------------
# No KVM host or VBS guest was available. The invariants are checked
# algorithmically by tests/hv-tsc-consistency-model.py (runs anywhere). The
# sampling recipe below has NOT been executed; it is the first thing to run on
# a real KVM VBS guest. See probe/x86-state/README.md "Validation status".
#
# ----------------------------------------------------------------------
# USAGE
#   tsc-consistency-corpus.sh invariants     KEY=VALUE consistency predicate
#   tsc-consistency-corpus.sh recipe         real-HW ring3/ring0 sampling steps
#   tsc-consistency-corpus.sh list|--list    both
# ----------------------------------------------------------------------
set -u

invariants() {
    cat <<'EOF'
# Ring3/Ring0 TSC consistency invariants (VBS guest). Predicate names match the
# checks in tests/hv-tsc-consistency-model.py.
#
# RDTSC_CPL_INDEPENDENT=1    RDTSC returns the same counter at CPL0 and CPL3;
#                           no per-CPL offset. If CR4.TSD is set, CPL3 RDTSC
#                           MUST fault #GP, never return a divergent value.
RDTSC_CPL_INDEPENDENT=1
# RDTSCP_AUX_STABLE=1        RDTSCP IA32_TSC_AUX identical at CPL0/CPL3 per CPU.
RDTSCP_AUX_STABLE=1
# MONOTONIC_ACROSS_CPL=1     ring3->ring0->ring3 samples never decrease.
MONOTONIC_ACROSS_CPL=1
# REF_TSC_AFFINE=1           reference-TSC enlightened read is an affine map of
#                           the virtual TSC with CPL-independent scale/offset;
#                           ReferenceTime(100ns) = ((vtsc*scale)>>64)+offset,
#                           scale = (10^7 << 64)/tsc_freq_hz  (100ns units).
REF_TSC_AFFINE=1
# REF_TSC_SEQ_INVALID=0      sequence value the guest treats as "updating /
#                           invalid" and falls back to TIME_REF_COUNT. This is
#                           0, per TLFS 7.8.4 and upstream kvm_hv_setup_tsc_page
#                           -- NOT 0xFFFFFFFF, and there is no even/odd rule.
REF_TSC_SEQ_INVALID=0
# REF_TSC_SEQ_PUBLISH_NONZERO=1  the writer marks seq=0 during the update, then
#                           publishes a NON-ZERO sequence (increment by 1,
#                           skipping 0 and the reserved 0xFFFFFFFF).
REF_TSC_SEQ_PUBLISH_NONZERO=1
# SINGLE_TIMELINE_VTL=1      VTL0, VTL1 and CPL3 observe one reference time.
SINGLE_TIMELINE_VTL=1
EOF
}

recipe() {
    cat <<'EOF'
# Real-HW / KVM sampling recipe (NOT run here). In the VBS guest, as root:
#
#   # 1. Ring3 (CPL3) + Ring0 (CPL0) architectural state, incl. CR4.TSD:
#   bash probe/x86-state/tools/run-x86-state-probe.sh --output tsc.jsonl
#
#   # 2. Ring3/Ring0 RDTSC+RDTSCP interleave (extend the probe, or minimal C):
#   #    for i in 1..N: read ring3 rdtscp; read ring0 rdtscp (via the module's
#   #    /proc file); record (cpl, tsc, aux, cr4.tsd).
#   #    Assert, offline:
#   #      - tsc non-decreasing across the interleave        (MONOTONIC_ACROSS_CPL)
#   #      - aux identical for a fixed cpu across cpl         (RDTSCP_AUX_STABLE)
#   #      - no fixed ring0-ring3 delta beyond sampling gap   (RDTSC_CPL_INDEPENDENT)
#   #      - if cr4.tsd: ring3 rdtsc faulted #GP              (RDTSC_CPL_INDEPENDENT)
#   #
#   # 3. Reference-TSC page coherence (Windows or a Linux enlightened guest):
#   #    read tsc_sequence; if 0 -> fell back (expected during a writer update);
#   #    else read scale/offset, re-read tsc_sequence (must be equal & non-zero);
#   #    compare ((rdtsc*scale)>>64)+offset against a second clock.      (REF_TSC_*)
#
# Verifiable WITHOUT hardware (run anywhere):
#   python -I tests/hv-tsc-consistency-model.py
#   bash   tests/check-hv-tsc-consistency.sh
EOF
}

case "${1:-list}" in
    invariants) invariants ;;
    recipe)     recipe ;;
    list|--list)
        printf '=== invariants ===\n'; invariants; printf '\n'
        printf '=== recipe ===\n';     recipe
        ;;
    *)
        echo "usage: $0 {invariants|recipe|list}" >&2
        exit 2
        ;;
esac

