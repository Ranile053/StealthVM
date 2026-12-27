#!/usr/bin/env python3
# tests/cpuid16-forward-model.py -- StealthVM R23 CPUID16 behavioural model.
#
# This is an EXECUTABLE SPECIFICATION of the decision logic added by
# patches/kvm/cpuid-timing-passthrough.patch to arch/x86/kvm/cpuid.c
# (kvm_cpuid() else-branch + stealthvm_cpuid_forward_timing_leaf()).
#
# It is NOT a kernel execution: it cannot prove the compiled kvm.ko
# behaves identically (that needs a real kernel build + VM boot, which
# this environment cannot do -- see the handoff report).  What it DOES
# pin, re-runnably and deterministically, is that the *algorithm* the
# patch encodes satisfies the four contracted behaviours:
#
#   1. 0x15/0x16 forwarding  -- with the knob on and no explicit guest
#      entry, a host-passthrough guest observes the host leaf values.
#   2. explicit entry wins   -- an explicit guest CPUID entry is returned
#      verbatim; the forwarding path is never reached.
#   3. max-basic-leaf bound  -- a leaf past the guest's CPUID.0:EAX is
#      never exposed (Intel out-of-range redirect, or helper guard).
#   4. disabled == no-op     -- knob off (or exact_only) == upstream zero.
#
# Run: python -I tests/cpuid16-forward-model.py
# Exit 0 = all model cases pass, 1 = at least one mismatch.

import sys

NOT_SIG = 0  # single-index leaves: index 0

# GenuineIntel vendor regs in CPUID.0 EBX/ECX/EDX.
INTEL = (0x756e6547, 0x6c65746e, 0x49656e69)


class Guest:
    def __init__(self, max_basic_leaf, vendor="intel", explicit=None, leaf0=True):
        self.vendor = vendor
        self.max_basic_leaf = max_basic_leaf
        self.explicit = dict(explicit or {})
        if leaf0:
            self.explicit.setdefault((0, 0), (max_basic_leaf,) + INTEL)


class Host:
    def __init__(self, max_basic_leaf, leaves=None):
        self.max_basic_leaf = max_basic_leaf
        self.leaves = dict(leaves or {})


def get_out_of_range(guest, func, index):
    """Model of KVM get_out_of_range_cpuid_entry() for the basic class."""
    basic = guest.explicit.get((0, 0))
    if basic is None:
        return None
    if guest.vendor in ("amd", "hygon"):
        return None            # AMD returns all-zero for undefined leaves
    if func >= 0x40000000:
        return None            # model only the basic class here
    cls_eax = basic[0]         # CPUID.0:EAX == guest max basic leaf
    if func <= cls_eax:
        return None            # in range but undefined -> caller zeroes
    # out of range: redirect to the max basic leaf entry (Intel semantics)
    return guest.explicit.get((cls_eax, index), None)


def forward_timing(guest, host, func, index):
    """Model of stealthvm_cpuid_forward_timing_leaf()."""
    best = guest.explicit.get((0, 0))
    if best is None or func > best[0]:         # guard 1: guest max basic leaf
        return None
    if host.max_basic_leaf < func:             # guard 2: host implements it
        return None
    h = host.leaves.get((func, index), (0, 0, 0, 0))
    if (h[0] | h[1] | h[2] | h[3]) == 0:       # guard 3: never fabricate
        return None
    return h


def kvm_cpuid(guest, host, flag, func, index=0, exact_only=False):
    """Model of the patched kvm_cpuid(). Returns (eax,ebx,ecx,edx,exact)."""
    entry = guest.explicit.get((func, index))
    exact = entry is not None
    if entry is None and not exact_only:
        entry = get_out_of_range(guest, func, index)
    if entry is not None:
        eax, ebx, ecx, edx = entry
    else:
        eax = ebx = ecx = edx = 0
        # (0xb/0x1f x2APIC special-case omitted -- irrelevant to 0x15/0x16)
        if (not exact_only) and flag and func in (0x15, 0x16):
            r = forward_timing(guest, host, func, index)
            if r is not None:
                eax, ebx, ecx, edx = r
    return (eax, ebx, ecx, edx, exact)


# Host timing leaves used across cases.
H16 = (2300, 4700, 100, 0)        # 0x16: base/max/bus MHz
H15 = (2, 250, 38400000, 0)       # 0x15: denom/numer/crystal-hz
HOST = Host(0x1b, {(0x16, 0): H16, (0x15, 0): H15})

fails = 0


def check(name, got, want):
    global fails
    ok = (got == want)
    print(("ok  : " if ok else "FAIL: ") + name)
    if not ok:
        print("        got =%r" % (got,))
        print("        want=%r" % (want,))
        fails += 1


# 1. forward 0x16 (knob on, no explicit entry, host supports).
g = Guest(0x1b)
check("0x16 forwarded from host when enabled",
      kvm_cpuid(g, HOST, 1, 0x16), H16 + (False,))

# 2. forward 0x15 symmetrically.
check("0x15 forwarded from host when enabled",
      kvm_cpuid(g, HOST, 1, 0x15), H15 + (False,))

# 3. explicit guest entry wins (forwarding never runs).
g_expl = Guest(0x1b, explicit={(0x16, 0): (1111, 2222, 3333, 0)})
check("explicit 0x16 entry wins over host",
      kvm_cpuid(g_expl, HOST, 1, 0x16), (1111, 2222, 3333, 0, True))

# 4. knob disabled -> strict upstream zero.
check("disabled knob is a no-op (0x16 reads 0)",
      kvm_cpuid(g, HOST, 0, 0x16), (0, 0, 0, 0, False))

# 5. max-basic-leaf: out-of-range redirect returns max-basic entry, not host.
g_oor = Guest(0x10, explicit={(0x10, 0): (0x10, 0xAAAA, 0xBBBB, 0xCCCC)})
check("0x16 past guest max-basic-leaf -> Intel redirect, not host",
      kvm_cpuid(g_oor, HOST, 1, 0x16), (0x10, 0xAAAA, 0xBBBB, 0xCCCC, False))

# 6. max-basic-leaf: helper guard (no max-basic entry) -> stays zero.
g_noentry = Guest(0x10)  # leaf0 present, but no (0x10,0) entry to redirect to
check("0x16 past guest max-basic-leaf + no redirect entry -> zero (no fabricate)",
      kvm_cpuid(g_noentry, HOST, 1, 0x16), (0, 0, 0, 0, False))

# 7. host max basic leaf below func -> no forwarding.
host_old = Host(0x10, {})
check("host without 0x16 support -> no fabrication",
      kvm_cpuid(g, host_old, 1, 0x16), (0, 0, 0, 0, False))

# 8. host reports leaf present-but-zero -> no forwarding.
host_zero = Host(0x1b, {(0x16, 0): (0, 0, 0, 0)})
check("host 0x16 all-zero -> no fabrication",
      kvm_cpuid(g, host_zero, 1, 0x16), (0, 0, 0, 0, False))

# 9. non-target leaf is untouched by the else-if.
check("0x17 is not a timing leaf -> unaffected",
      kvm_cpuid(g, HOST, 1, 0x17), (0, 0, 0, 0, False))

# 10. exact_only callers never get synthesized values.
check("exact_only query is a no-op even with knob on",
      kvm_cpuid(g, HOST, 1, 0x16, exact_only=True), (0, 0, 0, 0, False))

# 11. AMD guest: undefined 0x16 stays zero (guards + AMD semantics).
g_amd = Guest(0x10, vendor="amd")
check("AMD host-passthrough guest 0x16 stays zero",
      kvm_cpuid(g_amd, Host(0x10, {}), 1, 0x16), (0, 0, 0, 0, False))

print("")
if fails:
    print("MODEL FAIL: %d case(s) mismatched" % fails)
    sys.exit(1)
print("MODEL PASS: all CPUID16 forwarding behaviours hold")
sys.exit(0)
