#!/usr/bin/env python3
# tests/intel-debugctl-fidelity-model.py -- behavioural MODEL (not the kernel)
# for the gated Intel VMX IA32_DEBUGCTL (0x1D9) read-back fidelity added by
# patches/kvm/intel-debugctl-fidelity.patch.
#
# It encodes the exact decision tables of the patched helpers in
# arch/x86/kvm/vmx/{vmx.c,nested.c,pmu_intel.c}:
#   vmx_get_supported_debugctl()      (unchanged upstream helper)
#   vmx_debugctl_shadow_only_bits()   (new: bits that must never hit hw)
#   vmx_guest_debugctl_write()/_read()(new: shadow + hw-subset / shadow read)
#   the vmx_set_msr() 0x1D9 case      (gated fidelity branch + upstream tail)
#
# Contract asserted (task requirements):
#   * gate OFF  == byte-for-byte upstream: WRMSR(3)->RDMSR 0, reserved -> #GP,
#     supported bits round-trip, LBR round-trips with real LBR support.
#   * gate ON   : WRMSR(3)->RDMSR 3 (shadow); VMCS clears BTF (and LBR when
#     unsupported); BTF-only / unsupported-LBR writes do NOT #GP and arm NO LBR
#     event; reserved bits OTHER than BTF|LBR keep the upstream #GP.
#   * real LBR support: LBR reaches the VMCS/hardware and the LBR perf event is
#     armed (no regression); BTF never reaches hardware.
#   * host-initiated (migration) get/set round-trips through the shadow.
#   * reset shadow 0; nested vmcs12/pre_vmenter path stays coherent.
#
# Run: python -I tests/intel-debugctl-fidelity-model.py   (exit 0 pass, 1 fail)
#
# NOT modelled (needs a real kvm-intel.ko + VM boot, stated in the report):
# that a compiled module injects the #GP the guest IDT takes, that real LBR
# records flow, or that /sys/module/kvm_intel/parameters/debugctl_fidelity
# exists.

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
OK = "OK"

LBR = 1 << 0
BTF = 1 << 1
BUS_LOCK = 1 << 2
BTS = 1 << 7                      # an unsupported bit (upstream #GPs it)
FREEZE_LBRS_ON_PMI = 1 << 11
FREEZE_PERFMON_ON_PMI = 1 << 12   # unsupported


class Caps:
    def __init__(self, host_bus_lock=False, guest_bus_lock=False,
                 lbr_fmt=False, lbr_enabled=False):
        self.host_bus_lock = host_bus_lock
        self.guest_bus_lock = guest_bus_lock
        self.lbr_fmt = lbr_fmt
        self.lbr_enabled = lbr_enabled


def supported_debugctl(c, host_initiated):
    """Mirror of vmx_get_supported_debugctl() (unchanged upstream helper)."""
    d = 0
    if c.host_bus_lock and (host_initiated or c.guest_bus_lock):
        d |= BUS_LOCK
    if c.lbr_fmt and (host_initiated or c.lbr_enabled):
        d |= LBR | FREEZE_LBRS_ON_PMI
    return d


def shadow_only_bits(c):
    """Mirror of vmx_debugctl_shadow_only_bits(): never-to-hardware bits."""
    bits = BTF
    if not (c.lbr_fmt and c.lbr_enabled):
        bits |= LBR | FREEZE_LBRS_ON_PMI
    return bits


class Vcpu:
    def __init__(self):
        self.vmcs = 0          # GUEST_IA32_DEBUGCTL (hardware-visible)
        self.shadow = 0        # stealthvm_debugctl_shadow (guest-visible)
        self.lbr_event = False


def guest_debugctl_write(v, c, gate, val):
    """Mirror of vmx_guest_debugctl_write()."""
    if not gate:
        v.vmcs = val
        return
    v.shadow = val
    v.vmcs = val & ~shadow_only_bits(c)


def guest_debugctl_read(v, gate):
    """Mirror of vmx_guest_debugctl_read()."""
    return v.shadow if gate else v.vmcs


def set_debugctl(v, c, gate, data, host_initiated=False):
    """Mirror of the vmx_set_msr() MSR_IA32_DEBUGCTLMSR case (both branches)."""
    invalid = data & ~supported_debugctl(c, host_initiated)

    if gate:
        if invalid & ~(BTF | LBR):
            return GP
        guest_debugctl_write(v, c, True, data)
        if c.lbr_enabled and not v.lbr_event and (data & LBR):
            v.lbr_event = True
        return OK

    # upstream tail (verbatim)
    if invalid & (BTF | LBR):
        data &= ~(BTF | LBR)
        invalid &= ~(BTF | LBR)
    if invalid:
        return GP
    guest_debugctl_write(v, c, False, data)
    if c.lbr_enabled and not v.lbr_event and (data & LBR):
        v.lbr_event = True
    return OK


NOLBR = Caps(lbr_fmt=False, lbr_enabled=False)   # ordinary guest, no LBR hw
WITHLBR = Caps(lbr_fmt=True, lbr_enabled=True)    # genuine LBR support

# --- reset ---
v = Vcpu()
guest_debugctl_write(v, NOLBR, True, 0)
check("reset: shadow initialised to 0", v.shadow == 0 and v.vmcs == 0)

# --- probe old=0; WRMSR(3); new=RDMSR ---
# gate OFF == upstream: write 3 dropped, read 0
v = Vcpu()
st = set_debugctl(v, NOLBR, False, 3)
check("disabled==upstream: WRMSR(3) no #GP", st == OK)
check("disabled==upstream: RDMSR reads back 0 (BTF|LBR dropped by upstream)",
      guest_debugctl_read(v, False) == 0)

# gate ON: write 3, read 3; VMCS clears BTF and LBR
v = Vcpu()
st = set_debugctl(v, NOLBR, True, 3)
check("fidelity: WRMSR(3) no #GP", st == OK)
check("fidelity: RDMSR reads back 3 via shadow", guest_debugctl_read(v, True) == 3)
check("fidelity: VMCS clears BTF", not (v.vmcs & BTF))
check("fidelity: VMCS clears LBR (unsupported)", not (v.vmcs & LBR))
check("fidelity: VMCS == 0 for this write", v.vmcs == 0)
check("fidelity: no LBR perf event for unsupported-LBR write", not v.lbr_event)

# BTF-only
v = Vcpu()
st = set_debugctl(v, NOLBR, True, BTF)
check("fidelity: BTF-only no #GP", st == OK)
check("fidelity: BTF-only reads back via shadow", guest_debugctl_read(v, True) == BTF)
check("fidelity: BTF-only never programs BTF into hw", v.vmcs == 0)
check("fidelity: BTF-only arms NO LBR event", not v.lbr_event)

# reserved / unsupported (non-BTF/LBR) -> #GP, like upstream
for name, bit in (("BTS(0x80)", BTS),
                  ("FREEZE_PERFMON_ON_PMI", FREEZE_PERFMON_ON_PMI),
                  ("high reserved bit34", 1 << 34)):
    v = Vcpu()
    check("fidelity: unsupported %s -> #GP" % name,
          set_debugctl(v, NOLBR, True, bit) == GP)
v = Vcpu()
check("fidelity: BTF + reserved still #GP (reserved decides)",
      set_debugctl(v, NOLBR, True, BTF | BTS) == GP)

# --- real LBR support: keep LBR hardware, never BTF ---
v = Vcpu()
st = set_debugctl(v, WITHLBR, True, LBR)
check("fidelity+LBR: WRMSR(LBR) no #GP", st == OK)
check("fidelity+LBR: LBR reaches real VMCS/hardware", (v.vmcs & LBR) != 0)
check("fidelity+LBR: LBR perf event armed (no regression)", v.lbr_event)
check("fidelity+LBR: RDMSR reads back LBR", guest_debugctl_read(v, True) == LBR)

v = Vcpu()
st = set_debugctl(v, WITHLBR, True, LBR | BTF)
check("fidelity+LBR: BTF|LBR no #GP", st == OK)
check("fidelity+LBR: LBR in hw, BTF NOT in hw",
      (v.vmcs & LBR) and not (v.vmcs & BTF))
check("fidelity+LBR: shadow keeps BTF|LBR for read-back",
      guest_debugctl_read(v, True) == (LBR | BTF))
check("fidelity+LBR: LBR event armed", v.lbr_event)

# gate OFF with real LBR must be exactly upstream (LBR alone round-trips)
v = Vcpu()
st = set_debugctl(v, WITHLBR, False, LBR)
check("disabled+LBR==upstream: LBR round-trips via VMCS + event",
      st == OK and guest_debugctl_read(v, False) == LBR and v.lbr_event)

# --- host-initiated (migration) get/set ---
v = Vcpu()
st = set_debugctl(v, NOLBR, True, 3, host_initiated=True)
check("fidelity: host-initiated WRMSR(3) no #GP", st == OK)
check("fidelity: host-initiated read returns guest-visible shadow (3)",
      guest_debugctl_read(v, True) == 3)
check("fidelity: host-initiated write keeps hw safe (no BTF/LBR)", v.vmcs == 0)

# --- nested coherence (single shadow swapped by entry/exit helpers) ---
v = Vcpu()
set_debugctl(v, NOLBR, True, BTF)                      # L1 WRMSR(BTF)
pre_vmenter = guest_debugctl_read(v, True)             # nested save (full value)
check("nested: pre_vmenter save captures L1 guest-visible value", pre_vmenter == BTF)
guest_debugctl_write(v, NOLBR, True, LBR | BTF)        # enter L2 (prepare_vmcs02)
check("nested: L2 reads its own guest-visible debugctl",
      guest_debugctl_read(v, True) == (LBR | BTF))
check("nested: L2 hw has neither BTF nor unsupported LBR", v.vmcs == 0)
guest_debugctl_write(v, NOLBR, True, 0)                # L2->L1 exit clears (VM-exit)
check("nested: after L2->L1 exit guest-visible DEBUGCTL is 0",
      guest_debugctl_read(v, True) == 0)
guest_debugctl_write(v, NOLBR, True, pre_vmenter)      # non-load re-entry restores L1
check("nested: non-load re-entry restores L1 saved value", guest_debugctl_read(v, True) == BTF)

# --- gate OFF is byte-for-byte upstream across a sweep of inputs ---
noop = True
for data in (0, 1, 2, 3, BUS_LOCK, BTS, LBR | BTF, 0x4000, (1 << 34)):
    for hi in (False, True):
        up = Vcpu(); fi = Vcpu()
        s_up = set_debugctl(up, NOLBR, False, data, hi)
        # recompute an independent upstream reference
        ref = Vcpu()
        inv = data & ~supported_debugctl(NOLBR, hi)
        d2 = data
        if inv & (BTF | LBR):
            d2 &= ~(BTF | LBR); inv &= ~(BTF | LBR)
        s_ref = GP if inv else OK
        if s_ref == OK:
            ref.vmcs = d2
        if s_up != s_ref or guest_debugctl_read(up, False) != guest_debugctl_read(ref, False):
            noop = False
check("disabled path == upstream reference over input sweep", noop)

print("")
if fails == 0:
    print("MODEL PASS: Intel DEBUGCTL fidelity contracts hold")
    sys.exit(0)
print("MODEL FAIL: %d mismatch(es)" % fails)
sys.exit(1)
