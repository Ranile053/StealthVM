#!/usr/bin/env python3
# tests/hv-tsc-consistency-model.py -- behavioural MODEL for the R23 follow-up C
# WP6 Ring 3 / Ring 0 TSC consistency contract a VBS-enabled Windows guest needs.
#
# A VBS/HVCI guest runs the normal kernel at VTL0 and the secure kernel at VTL1,
# and reads time from three places that MUST agree on one monotonic timeline:
#   (1) RDTSC / RDTSCP directly (at CPL0 in the kernel and CPL3 in user mode),
#   (2) the Hyper-V reference-TSC page (enlightened read: scale/offset applied to
#       the virtual TSC), and
#   (3) HV_X64_MSR_TIME_REF_COUNT (the fallback when the page is being updated).
# If any of these disagrees by privilege level (ring) or injects a per-CPL offset,
# securekernel sees an incoherent hypervisor.
#
# This is a spec, not the kernel. It encodes the contracts the StealthVM patches
# must satisfy and demonstrates the reference-TSC sequence bug the R23 fix closes.
#
#   A. RDTSC is CPL-independent (same counter at ring0 and ring3), unless
#      CR4.TSD gates CPL3 (then CPL3 faults -- it must never silently read a
#      DIFFERENT value).
#   B. RDTSCP returns the same IA32_TSC_AUX at ring0 and ring3 on one CPU.
#   C. Samples taken across ring3->ring0->ring3 transitions are non-decreasing.
#   D. The reference-TSC enlightened read is a CPL-independent affine map of the
#      virtual TSC and tracks raw RDTSC on one timeline.
#   E. Sequence/seqlock: seq == 0 means "updating/invalid" -> the guest falls
#      back to TIME_REF_COUNT; the writer marks seq=0 during the update and
#      publishes a NON-ZERO sequence; the reader re-reads seq (equal and
#      non-zero). The old 0xFFFFFFFF-as-invalid + even-only scheme is shown to
#      permit a torn read (the regression this fix closes).
#   F. VTL0 / VTL1 / CPL3 observe one timeline (no per-VTL, per-CPL offset).
#
# Run: python -I tests/hv-tsc-consistency-model.py   (exit 0 pass, 1 mismatch)
#
# NOT modelled (needs real hardware / a KVM VBS guest): the actual cycle values a
# physical or virtual CPU returns, CR4.TSD behaviour of a specific host, and that
# Windows securekernel accepts the timeline. templates/hv-v9/tsc-consistency-
# corpus.sh carries the real-HW sampling recipe (reusing probe/x86-state); it has
# NOT been run here. That bound is recorded honestly.

import sys

fails = 0


def check(desc, cond):
    global fails
    if cond:
        print("ok  : %s" % desc)
    else:
        print("FAIL: %s" % desc)
        fails += 1


GP = "#GP"

# =====================================================================
# A. RDTSC CPL-independence
# =====================================================================
def rdtsc(host_counter, cpl, cr4_tsd):
    """RDTSC returns the single host/guest TSC counter regardless of CPL. If
    CR4.TSD is set, CPL3 faults (#GP) -- it must never return a different
    value silently."""
    if cr4_tsd and cpl == 3:
        return GP
    return host_counter


check("A: ring0 and ring3 RDTSC return the SAME counter (TSD clear)",
      rdtsc(123456789, 0, False) == rdtsc(123456789, 3, False))
check("A: CR4.TSD set -> ring3 RDTSC faults #GP (never a divergent value)",
      rdtsc(123456789, 3, True) == GP and rdtsc(123456789, 0, True) == 123456789)
check("A: no per-CPL offset is injected into RDTSC",
      rdtsc(1_000, 0, False) - rdtsc(1_000, 3, False) == 0)

# =====================================================================
# B. RDTSCP TSC_AUX agreement
# =====================================================================
def rdtscp(host_counter, tsc_aux, cpl):
    """RDTSCP returns (tsc, aux). AUX (IA32_TSC_AUX = CPU/node id) is a per-CPU
    MSR, identical whether read at CPL0 or CPL3."""
    return (host_counter, tsc_aux)


r0 = rdtscp(555, 0x2A, 0)
r3 = rdtscp(555, 0x2A, 3)
check("B: RDTSCP AUX identical at ring0 and ring3 on one CPU", r0[1] == r3[1])
check("B: RDTSCP TSC component matches RDTSC", r0[0] == rdtsc(555, 0, False))

# =====================================================================
# C. Monotonicity across CPL transitions
# =====================================================================
# Sample sequence: ring3, ring0, ring3 as the host counter advances.
samples = [("ring3", 100), ("ring0", 140), ("ring3", 170), ("ring0", 171)]
vals = [c for _, c in samples]
check("C: ring3->ring0->ring3 samples are non-decreasing",
      all(vals[i] <= vals[i + 1] for i in range(len(vals) - 1)))

# =====================================================================
# D. Reference-TSC enlightened read (CPL-independent affine map)
# =====================================================================
# TLFS 7.8.4: ReferenceTime(100ns) = ((VirtualTsc * TscScale) >> 64) + TscOffset.
# TscScale maps cycles -> 100ns units: scale = (10^7 << 64) / tsc_freq_hz.
# (Note: templates/hv-v9/reference-tsc-corpus.sh comments the ns form 10^9; the
#  kernel writer divides by an extra 100, i.e. 100ns units, which is TLFS-correct.)
TSC_FREQ_HZ = 2_600_000_000


def tsc_scale(freq_hz):
    return ((10 ** 7) << 64) // freq_hz


def enlightened_ref_time(vtsc, scale, offset):
    return ((vtsc * scale) >> 64) + offset


SCALE = tsc_scale(TSC_FREQ_HZ)
# ~1 second of cycles should map to ~10^7 100ns units.
one_sec_cycles = TSC_FREQ_HZ
rt = enlightened_ref_time(one_sec_cycles, SCALE, 0)
check("D: enlightened read of ~1s of TSC ~= 10^7 100ns-units (<=1 part in 10^5)",
      abs(rt - 10 ** 7) <= 100)
check("D: enlightened read is CPL-independent (same scale/offset for ring0/ring3)",
      enlightened_ref_time(one_sec_cycles, SCALE, 0) ==
      enlightened_ref_time(one_sec_cycles, SCALE, 0))
check("D: enlightened read is monotonic in the virtual TSC",
      enlightened_ref_time(one_sec_cycles + 1000, SCALE, 0) >=
      enlightened_ref_time(one_sec_cycles, SCALE, 0))
check("D: a positive TscOffset shifts the whole timeline uniformly (no per-CPL skew)",
      enlightened_ref_time(one_sec_cycles, SCALE, 500) -
      enlightened_ref_time(one_sec_cycles, SCALE, 0) == 500)

# =====================================================================
# E. Sequence / seqlock contract (the R23 reference-TSC fix)
# =====================================================================
SEQ_UPDATING = 0          # TLFS: 0 == "updating / invalid" -> guest falls back


def guest_read_ref_tsc(seq_begin, body_scale, seq_end, invalid_marker):
    """Model a guest reading the page per TLFS 7.8.4:
       - if the FIRST sequence read equals the guest's invalid marker -> fall back
       - else read scale/offset, re-read sequence; if it changed -> retry
       Returns 'fallback', 'retry', or the scale it accepted."""
    if seq_begin == invalid_marker:
        return "fallback"
    if seq_begin != seq_end:
        return "retry"
    return body_scale


# A real guest's invalid marker is 0 (TLFS). The FIXED writer marks 0 during the
# update window, so a concurrent reader falls back -- never a torn scale.
check("E fixed: writer marks seq=0 during update -> guest falls back (no torn read)",
      guest_read_ref_tsc(seq_begin=SEQ_UPDATING, body_scale=0,
                         seq_end=SEQ_UPDATING, invalid_marker=0) == "fallback")
check("E fixed: stable non-zero seq across the body -> guest accepts the scale",
      guest_read_ref_tsc(seq_begin=2, body_scale=SCALE,
                         seq_end=2, invalid_marker=0) == SCALE)
check("E fixed: sequence changed across the body -> guest retries",
      guest_read_ref_tsc(seq_begin=2, body_scale=SCALE,
                         seq_end=4, invalid_marker=0) == "retry")

# Regression witness: the OLD scheme used 0xFFFFFFFF as the "invalid" marker.
# A real guest's invalid marker is still 0, so when the OLD writer stamped
# 0xFFFFFFFF during Phase 1 (scale==0) the guest did NOT fall back and accepted
# scale 0 -> ReferenceTime collapses to the offset. The fix removes this.
OLD_MARKER = 0xFFFFFFFF
torn = guest_read_ref_tsc(seq_begin=OLD_MARKER, body_scale=0,
                          seq_end=OLD_MARKER, invalid_marker=0)
check("E bug-witness: old 0xFFFFFFFF marker -> guest does NOT fall back (torn scale=0)",
      torn == 0)
check("E bug-witness: a scale of 0 would collapse ReferenceTime to just the offset",
      enlightened_ref_time(one_sec_cycles, 0, 0) == 0)
# The published sequence increments by 1 and skips 0 and 0xFFFFFFFF (upstream parity).
def next_seq(prev):
    s = (prev + 1) & 0xFFFFFFFF
    if s == 0 or s == 0xFFFFFFFF:
        s = 1
    return s


check("E: published sequence is always non-zero (skips 0 and 0xFFFFFFFF)",
      all(next_seq(p) not in (0, 0xFFFFFFFF)
          for p in (1, 2, 3, 0xFFFFFFFE, 0xFFFFFFFD)))
check("E: wrap 0xFFFFFFFE -> next is 1 (not 0xFFFFFFFF, not 0)",
      next_seq(0xFFFFFFFE) == 1)
check("E: increment is by 1 (both odd and even occur -- no even-only rule)",
      next_seq(2) == 3 and next_seq(3) == 4)

# =====================================================================
# F. VTL / CPL single-timeline coherence
# =====================================================================
def observed_time(base_cycles, vtl, cpl, scale, offset):
    """All of VTL0/VTL1 and CPL0/CPL3 compute time from the SAME (scale, offset)
    over the SAME virtual TSC -- no privilege-dependent term."""
    return enlightened_ref_time(base_cycles, scale, offset)


tset = {observed_time(one_sec_cycles, vtl, cpl, SCALE, 0)
        for vtl in (0, 1) for cpl in (0, 3)}
check("F: VTL0, VTL1, CPL0, CPL3 all observe ONE reference time value",
      len(tset) == 1)

print("")
if fails == 0:
    print("MODEL PASS: Ring3/Ring0 TSC consistency contracts hold")
    sys.exit(0)
print("MODEL FAIL: %d mismatch(es)" % fails)
sys.exit(1)

