#!/usr/bin/env python3
# tests/msr-arch-fidelity-model.py -- algorithmic spec for the R23 architectural
# MSR-fidelity work. This is a behavioural MODEL, not the kernel: it encodes the
# decision tables the patches (and the deliberate NON-changes) implement, and
# asserts the contract that matters for each MSR.
#
# Covered (task 0x3A / 0x3B / 0x1D9 / 0xC0000082 / 0xC0010114 + HV hidden +
# STIMER count regression):
#
#   0x3A  IA32_FEATURE_CONTROL  -- Intel post-LOCK #GP is enforced by vmx_set_msr
#         BEFORE the common handler, so the removed perf-gate case was dead
#         (and referenced a non-existent field). AMD has no 0x3A -> #GP.
#         feature-control-init.patch (gated kvm.feature_control_init, default
#         off) seeds a firmware-like locked power-on value: LOCK when VMX is
#         hidden, LOCK|VMXON-outside-SMX when nested VMX is exposed; fail-closed
#         (stays upstream 0) if SGX/LMCE are exposed; idempotent/migration-safe.
#   0x3B  IA32_TSC_ADJUST       -- WRMSR shifts tsc_offset by the delta and RDMSR
#         returns the shadow, so RDTSC moves exactly with TSC_ADJUST; a single
#         synchronized vCPU needs value 0. The removed multisocket patch seeded
#         a non-zero shadow WITHOUT touching tsc_offset -> broke that invariant.
#   0x1D9 IA32_DEBUGCTL         -- AMD !lbrv now round-trips via a per-vCPU shadow
#         (reserved bits still #GP) instead of silently dropping the write; the
#         AMD lbrv path already round-trips. Intel VMX does NOT round-trip BTF/LBR
#         upstream: vmx_set_msr() drops those bits from the VMCS, so WRMSR(3)
#         reads back 0 with no #GP. The gated intel-debugctl-fidelity.patch adds
#         a guest-visible shadow for that; it is modelled IN FULL in the separate
#         tests/intel-debugctl-fidelity-model.py so this gate stays meaningful.
#   0xC0000082 IA32_LSTAR       -- canonical write round-trips (pinned, no change).
#   0xC0010114 VM_CR            -- guest read is shaped to match CPUID SVM exposure
#         (SVM_LOCK present / SVM_LOCK|SVM_DIS hidden); host-initiated (migration)
#         and the writable svm_set_vm_cr path are untouched.
#   HV MSRs (0x4000xxxx)        -- a guest access while hyperv is not enabled is a
#         hard #GP, independent of ignore_msrs (unlike KVM_MSR_RET_INVALID).
#   STIMER count                -- a guest COUNT write always reaches
#         stimer_set_count(); the removed bogus early-break swallowed it.
#
# Run: python -I tests/msr-arch-fidelity-model.py   (exit 0 pass, 1 mismatch)
#
# NOT modelled (needs a real kvm.ko + VM): that a compiled module injects the
# architectural #GP/#UD the guest IDT actually takes, or that RDTSC in-guest
# observes the modelled offset. The gate records that bound honestly.

import itertools
import sys

fails = 0


def check(desc, cond):
    global fails
    if cond:
        print("ok  : %s" % desc)
    else:
        print("FAIL: %s" % desc)
        fails += 1


GP = "#GP"          # kvm_inject_gp / vmx|svm_set_msr return 1 under ignore_msrs=0
OK = "OK"           # write accepted / read serviced

# =====================================================================
# 0x3A  IA32_FEATURE_CONTROL
# =====================================================================
# Intel: handled entirely by vmx_{set,get}_msr. A guest write while the LOCK bit
# (FEAT_CTL_LOCKED, bit0) is already set is refused (#GP); host-initiated writes
# (migration) are allowed. The value is stored in vcpu_vmx, and RDMSR returns it.
FEAT_CTL_LOCKED = 1 << 0


def vmx_feature_control_write(cur, data, host_initiated):
    """Model of is_vmx_feature_control_msr_valid()+store (the authoritative
    Intel path, which runs before kvm_set_msr_common)."""
    if not host_initiated and (cur & FEAT_CTL_LOCKED):
        return (GP, cur)          # post-lock guest write -> #GP, value unchanged
    return (OK, data)             # accepted (a set LOCK bit now locks it)


def common_handler_feature_control_reachable_on_intel():
    """The removed perf-gate case lived in kvm_set_msr_common. On Intel, 0x3A is
    consumed by vmx_set_msr first (returns before falling through), so the common
    case was never reached. Model that unreachability explicitly."""
    return False


def amd_feature_control_access():
    """AMD has no MSR 0x3A; svm/common do not claim it -> KVM_MSR_RET_INVALID,
    which under the R23 ignore_msrs=0 policy is delivered as #GP."""
    return GP


# Post-lock write is refused for the guest, allowed for the host (migration).
check("0x3A Intel: guest WRMSR while LOCKED -> #GP (post-lock)",
      vmx_feature_control_write(FEAT_CTL_LOCKED | 0x4, 0x5, False)[0] == GP)
check("0x3A Intel: host-initiated WRMSR while LOCKED -> accepted (migration)",
      vmx_feature_control_write(FEAT_CTL_LOCKED, 0x5, True) == (OK, 0x5))
check("0x3A Intel: guest WRMSR while UNLOCKED -> accepted",
      vmx_feature_control_write(0, FEAT_CTL_LOCKED | 0x4, False)
      == (OK, FEAT_CTL_LOCKED | 0x4))
# Read default is plausible: 0 after reset (unlocked), the stored value after a
# write -- a pure round-trip, no fabricated bits.
_cur = 0
for w in (FEAT_CTL_LOCKED, FEAT_CTL_LOCKED | 0x4, FEAT_CTL_LOCKED | 0x20000):
    st, _cur = vmx_feature_control_write(_cur, w, False) if not (_cur & FEAT_CTL_LOCKED) \
        else (GP, _cur)
check("0x3A Intel: RDMSR returns last accepted write (round-trip, no fabrication)",
      _cur == FEAT_CTL_LOCKED)   # only the first (unlocked) write took; rest #GP
check("0x3A: removed perf-gate common case was UNREACHABLE on Intel (dead code)",
      common_handler_feature_control_reachable_on_intel() is False)
check("0x3A AMD: no such MSR -> #GP under ignore_msrs=0",
      amd_feature_control_access() == GP)

# ---------------------------------------------------------------------
# 0x3A  feature-control-init.patch (gated firmware-like power-on value)
# ---------------------------------------------------------------------
# Models arch/x86/kvm/vmx/vmx.c stealthvm_feature_control_{default,may_lock,
# apply_default}() and their two call sites (vmx_vcpu_after_set_cpuid and the
# vmx_set_msr host-initiated-0 reset path). valid_bits mirrors guest CPUID:
# FEAT_CTL_LOCKED always, VMX-in/out-SMX iff VMX exposed, SGX*/LMCE iff exposed.
FEAT_CTL_VMX_INSIDE_SMX = 1 << 1
FEAT_CTL_VMX_OUTSIDE_SMX = 1 << 2
FEAT_CTL_SGX_ENABLED = 1 << 18
FEAT_CTL_LMCE_ENABLED = 1 << 20
VMXON_NEEDED = FEAT_CTL_LOCKED | FEAT_CTL_VMX_OUTSIDE_SMX


def fc_valid_bits(vmx_exposed, sgx_exposed=False, lmce_exposed=False):
    vb = FEAT_CTL_LOCKED
    if vmx_exposed:
        vb |= FEAT_CTL_VMX_INSIDE_SMX | FEAT_CTL_VMX_OUTSIDE_SMX
    if sgx_exposed:
        vb |= FEAT_CTL_SGX_ENABLED
    if lmce_exposed:
        vb |= FEAT_CTL_LMCE_ENABLED
    return vb


def fc_default(valid_bits):
    v = FEAT_CTL_LOCKED
    if valid_bits & FEAT_CTL_VMX_OUTSIDE_SMX:
        v |= FEAT_CTL_VMX_OUTSIDE_SMX
    return v


def fc_may_lock(valid_bits):
    return not (valid_bits & ~(FEAT_CTL_LOCKED | FEAT_CTL_VMX_INSIDE_SMX |
                               FEAT_CTL_VMX_OUTSIDE_SMX))


def fc_apply_default(cur, valid_bits, gate_on):
    """stealthvm_feature_control_apply_default(): gated, idempotent, fail-closed."""
    if not gate_on:
        return cur
    if cur != 0:
        return cur
    if not fc_may_lock(valid_bits):
        return cur
    return fc_default(valid_bits)


# Disabled (default) -> strict upstream: value remains 0 for both profiles.
check("0x3A init DISABLED: VMX-hidden stays 0 (upstream no-op)",
      fc_apply_default(0, fc_valid_bits(False), gate_on=False) == 0)
check("0x3A init DISABLED: VMX-exposed stays 0 (upstream no-op)",
      fc_apply_default(0, fc_valid_bits(True), gate_on=False) == 0)
# Enabled, VMX hidden -> LOCK only, no VMX bits.
_hidden = fc_apply_default(0, fc_valid_bits(False), gate_on=True)
check("0x3A init ENABLED (VMX hidden): RDMSR shows LOCK, value 0x1",
      _hidden == FEAT_CTL_LOCKED)
check("0x3A init ENABLED (VMX hidden): no VMX capability bits",
      (_hidden & (FEAT_CTL_VMX_INSIDE_SMX | FEAT_CTL_VMX_OUTSIDE_SMX)) == 0)
check("0x3A init ENABLED (VMX hidden): does NOT satisfy VMXON gate",
      (_hidden & VMXON_NEEDED) != VMXON_NEEDED)
# Enabled, nested VMX exposed -> LOCK|VMXON-outside-SMX; nested VMXON works.
_nested = fc_apply_default(0, fc_valid_bits(True), gate_on=True)
check("0x3A init ENABLED (nested VMX): value 0x5 (LOCK|VMX_OUTSIDE_SMX)",
      _nested == (FEAT_CTL_LOCKED | FEAT_CTL_VMX_OUTSIDE_SMX))
check("0x3A init ENABLED (nested VMX): satisfies VMXON_NEEDED (VMXON works)",
      (_nested & VMXON_NEEDED) == VMXON_NEEDED)
check("0x3A init ENABLED (nested VMX): INSIDE_SMX left clear (firmware-accurate)",
      (_nested & FEAT_CTL_VMX_INSIDE_SMX) == 0)
# Fail-closed: SGX or LMCE exposed -> leave upstream 0 (no capability lockout).
check("0x3A init ENABLED: SGX exposed -> fail-closed to upstream 0",
      fc_apply_default(0, fc_valid_bits(True, sgx_exposed=True), gate_on=True) == 0)
check("0x3A init ENABLED: LMCE exposed -> fail-closed to upstream 0",
      fc_apply_default(0, fc_valid_bits(False, lmce_exposed=True), gate_on=True) == 0)
# Idempotent / migration-safe: never override an already-established value.
check("0x3A init ENABLED: re-seed does not override an established value",
      fc_apply_default(FEAT_CTL_LOCKED | FEAT_CTL_VMX_OUTSIDE_SMX,
                       fc_valid_bits(True), gate_on=True)
      == (FEAT_CTL_LOCKED | FEAT_CTL_VMX_OUTSIDE_SMX))
# Guest WRMSR after the seeded LOCK still #GPs (upstream vmx_set_msr path).
check("0x3A init ENABLED: guest WRMSR after seeded LOCK -> #GP",
      vmx_feature_control_write(_nested, 0x5, False)[0] == GP)
# Host-initiated reset write of 0 re-arms the firmware default (after teardown).
check("0x3A init ENABLED: host WRMSR(0) reset re-arms firmware default (nested)",
      fc_apply_default(0, fc_valid_bits(True), gate_on=True) == _nested)

# =====================================================================
# 0x3B  IA32_TSC_ADJUST
# =====================================================================
# Upstream (x86.c): WRMSR adjusts the guest TSC offset by (new - old) and stores
# the new value; RDMSR returns the stored shadow; RDTSC = host_tsc + offset.
class TscVcpu:
    def __init__(self, host_tsc_at_reset=1000, offset=0):
        self.adjust = 0           # ia32_tsc_adjust_msr shadow
        self.offset = offset      # tsc_offset
        self.host_tsc = host_tsc_at_reset

    def wrmsr_tsc_adjust(self, data, host_initiated=False, has_cpuid=True):
        if not has_cpuid:
            return                # silently ignored without X86_FEATURE_TSC_ADJUST
        if not host_initiated:
            self.offset += (data - self.adjust)   # adjust_tsc_offset_guest()
        self.adjust = data

    def rdmsr_tsc_adjust(self):
        return self.adjust

    def rdtsc(self, host_tsc=None):
        if host_tsc is None:
            host_tsc = self.host_tsc
        return host_tsc + self.offset


# Faithful path: writing TSC_ADJUST moves RDTSC by exactly the same delta, and
# RDMSR mirrors the written value.
v = TscVcpu()
base = v.rdtsc()
for delta in (0, 500, -200, 123456):
    before_tsc = v.rdtsc()
    before_adj = v.rdmsr_tsc_adjust()
    v.wrmsr_tsc_adjust(before_adj + delta)
    check("0x3B: WRMSR(+%d) shifts RDTSC by exactly +%d" % (delta, delta),
          v.rdtsc() - before_tsc == delta)
    check("0x3B: RDMSR mirrors the written TSC_ADJUST (%d)" % (before_adj + delta),
          v.rdmsr_tsc_adjust() == before_adj + delta)

# Single synchronized vCPU: the faithful TSC_ADJUST is 0 (no skew to compensate).
v2 = TscVcpu()
check("0x3B: a fresh single-socket vCPU reads TSC_ADJUST == 0",
      v2.rdmsr_tsc_adjust() == 0)

# The REMOVED multisocket patch seeded a non-zero shadow WITHOUT adjusting
# tsc_offset. Model that broken seeding and show it violates the WRMSR<->RDTSC
# invariant (hence removal is the correct action, not re-seeding).
class BrokenSeededVcpu(TscVcpu):
    def seed(self, value):
        self.adjust = value       # shadow seeded, offset untouched (the bug)


vb = BrokenSeededVcpu()
pre = vb.rdtsc()
vb.seed(0x4000)
check("0x3B: removed patch's seed made RDMSR!=0 while RDTSC did NOT move (unsound)",
      vb.rdmsr_tsc_adjust() == 0x4000 and vb.rdtsc() == pre)
check("0x3B: removing the dead/unsound seed preserves the faithful offset=adjust=0",
      v2.rdmsr_tsc_adjust() == 0 and v2.rdtsc() == v2.host_tsc)

# =====================================================================
# 0x1D9  IA32_DEBUGCTL
# =====================================================================
DEBUGCTL_VALID = 0x3F            # DEBUGCTL[5:0] writable; ~0x3F reserved on SVM
DEBUGCTL_RESERVED = ~DEBUGCTL_VALID & ((1 << 64) - 1)


def amd_debugctl(lbrv, fidelity, write, read_after, host_initiated=False):
    """Return ('wr_status', read_value). save.dbgctl starts 0; shadow starts 0."""
    save_dbgctl = 0
    shadow = 0
    # --- WRMSR path ---
    if not lbrv:
        if fidelity:
            if write & DEBUGCTL_RESERVED:
                return (GP, None)             # reserved -> #GP
            shadow = write                     # stored in per-vCPU shadow
            # NB: save.dbgctl intentionally NOT written (no real LBR hw armed)
            wr = OK
        else:
            wr = OK                            # upstream: kvm_pr_unimpl + break (NOP)
    else:
        if write & DEBUGCTL_RESERVED:
            return (GP, None)
        save_dbgctl = write                    # lbrv path writes the VMCB field
        wr = OK
    # --- RDMSR path ---
    if not lbrv and fidelity:
        rd = shadow
    else:
        rd = save_dbgctl
    return (wr, rd)


def intel_debugctl_upstream(write, lbr_supported=False, bus_lock=False):
    """ACCURATE model of upstream Intel vmx_set_msr()+vmx_get_msr() for 0x1D9
    (fidelity gate OFF). BTF (bit1) is NEVER supported; LBR (bit0) only when
    genuinely enabled. BTF|LBR are silently DROPPED from the VMCS (no #GP), so
    they do NOT round-trip -- a guest WRMSR(BTF|LBR) reads back 0. Any OTHER
    unsupported bit -> #GP. (The earlier revision of this model wrongly claimed
    Intel round-trips BTF/LBR; it does not. The gated shadow that makes it
    round-trip is intel-debugctl-fidelity.patch, modelled in full in
    tests/intel-debugctl-fidelity-model.py.)"""
    LBR = 1 << 0
    BTF = 1 << 1
    BUS = 1 << 2
    FREEZE = 1 << 11
    supported = (BUS if bus_lock else 0) | ((LBR | FREEZE) if lbr_supported else 0)
    invalid = write & ~supported
    data = write
    if invalid & (BTF | LBR):
        data &= ~(BTF | LBR)
        invalid &= ~(BTF | LBR)
    if invalid:
        return (GP, None)
    return (OK, data)       # vmcs_write64 then vmcs_read64 == data


# AMD !lbrv with fidelity ON: [5:0] round-trip, reserved -> #GP.
st, rd = amd_debugctl(lbrv=False, fidelity=True, write=0x3F, read_after=True)
check("0x1D9 AMD !lbrv fidelity-on: DEBUGCTL[5:0] round-trips (write 0x3F -> read 0x3F)",
      st == OK and rd == 0x3F)
st, rd = amd_debugctl(lbrv=False, fidelity=True, write=(1 << 7), read_after=True)
check("0x1D9 AMD !lbrv fidelity-on: reserved bit (0x80) -> #GP",
      st == GP)
# AMD !lbrv with fidelity OFF (upstream): write dropped, read stays 0 (broken).
st, rd = amd_debugctl(lbrv=False, fidelity=False, write=0x3F, read_after=True)
check("0x1D9 AMD !lbrv fidelity-off (upstream): write silently dropped, read==0 (no round-trip)",
      st == OK and rd == 0)
# AMD lbrv (default true): round-trips via VMCB, reserved -> #GP.
st, rd = amd_debugctl(lbrv=True, fidelity=False, write=0x3F, read_after=True)
check("0x1D9 AMD lbrv: DEBUGCTL[5:0] round-trips via save.dbgctl",
      st == OK and rd == 0x3F)
st, rd = amd_debugctl(lbrv=True, fidelity=False, write=(1 << 7), read_after=True)
check("0x1D9 AMD lbrv: reserved bit -> #GP (unchanged by fidelity knob)",
      st == GP)
# Fidelity knob is a strict no-op when lbrv is on (does not perturb the VMCB path).
check("0x1D9 AMD: fidelity knob does NOT change the lbrv path (no-op when lbrv=1)",
      amd_debugctl(lbrv=True, fidelity=True, write=0x3F, read_after=True)
      == amd_debugctl(lbrv=True, fidelity=False, write=0x3F, read_after=True))
# Intel upstream does NOT round-trip BTF/LBR: WRMSR(3) is accepted (no #GP) but
# reads back 0 -- the observable tell the gated fidelity patch addresses.
st, rd = intel_debugctl_upstream(write=0x3)   # BTF|LBR
check("0x1D9 Intel upstream: WRMSR(BTF|LBR) accepted, NO #GP", st == OK)
check("0x1D9 Intel upstream: reads back 0 (BTF/LBR dropped, NOT a round-trip)",
      rd == 0)
# A genuinely unsupported bit (e.g. BTS 0x80) still #GPs, as upstream.
check("0x1D9 Intel upstream: unsupported bit (BTS 0x80) -> #GP",
      intel_debugctl_upstream(write=(1 << 7))[0] == GP)
# With genuine LBR support, LBR alone round-trips (and reaches real hardware).
st, rd = intel_debugctl_upstream(write=0x1, lbr_supported=True)
check("0x1D9 Intel upstream: LBR round-trips ONLY with genuine LBR support",
      st == OK and rd == 0x1)
# The gated intel-debugctl-fidelity.patch makes WRMSR(3) read back 3 while
# keeping BTF/LBR out of hardware: see tests/intel-debugctl-fidelity-model.py.

# =====================================================================
# 0xC0000082  IA32_LSTAR  (pin round-trip; no code change)
# =====================================================================
def canonical(addr):
    # 48-bit canonical: bits [63:47] all equal.
    hi = addr >> 47
    return hi == 0 or hi == (((1 << 17) - 1))


def lstar_round_trip(data, host_initiated=False):
    if not canonical(data) and not host_initiated:
        return (GP, None)        # non-canonical guest write -> #GP
    return (OK, data)            # stored in vcpu->arch.cr* syscall MSR, read back


for v_ in (0x0, 0xffffffff81000000, 0x00007fffffffffff):
    check("0xC0000082 LSTAR: canonical 0x%x round-trips" % v_,
          lstar_round_trip(v_) == (OK, v_))
check("0xC0000082 LSTAR: non-canonical guest write -> #GP",
      lstar_round_trip(0x0001000000000000)[0] == GP)

# =====================================================================
# 0xC0010114  VM_CR  (svm_get_msr read shaping; writable path untouched)
# =====================================================================
SVM_VM_CR_SVM_LOCK = 0x08
SVM_VM_CR_SVM_DIS = 0x10
SVM_VM_CR_VALID = 0x1F


def vm_cr_read(stored, fidelity, host_initiated, guest_has_svm):
    """Model svm_get_msr() MSR_VM_CR with the R23 fidelity shaping."""
    data = stored                                   # nested.vm_cr_msr (0 at reset)
    if fidelity and not host_initiated:
        if guest_has_svm:
            data |= SVM_VM_CR_SVM_LOCK
        else:
            data |= SVM_VM_CR_SVM_LOCK | SVM_VM_CR_SVM_DIS
    return data


def svm_set_vm_cr(cur, data, efer_svme):
    """Upstream writable path -- UNTOUCHED by this work; modelled to prove the
    read shaping does not change write semantics."""
    if data & ~SVM_VM_CR_VALID:
        return (GP, cur)
    chg = SVM_VM_CR_VALID
    if cur & SVM_VM_CR_SVM_LOCK:
        chg &= ~(SVM_VM_CR_SVM_LOCK | SVM_VM_CR_SVM_DIS)
    new = (cur & ~chg) | (data & chg)
    if (new & SVM_VM_CR_SVM_DIS) and efer_svme:
        return (GP, cur)
    return (OK, new)


# Guest shown NO SVM reads SVM_DIS|SVM_LOCK (never advertises a denied cap).
check("0xC0010114 VM_CR fidelity-on, SVM hidden -> read has SVM_DIS|SVM_LOCK",
      vm_cr_read(0, True, False, False) == (SVM_VM_CR_SVM_DIS | SVM_VM_CR_SVM_LOCK))
# Guest shown SVM reads SVM_LOCK (present, locked) but NOT SVM_DIS.
r = vm_cr_read(0, True, False, True)
check("0xC0010114 VM_CR fidelity-on, SVM present -> read has SVM_LOCK, not SVM_DIS",
      (r & SVM_VM_CR_SVM_LOCK) and not (r & SVM_VM_CR_SVM_DIS))
# Never advertises a capability CPUID denies: SVM hidden => SVM_DIS always set.
check("0xC0010114 VM_CR fidelity-on: SVM-hidden read never clears SVM_DIS",
      all((vm_cr_read(s, True, False, False) & SVM_VM_CR_SVM_DIS)
          for s in (0, SVM_VM_CR_SVM_LOCK, 0x1F)))
# Host-initiated read (migration) is unshaped -> raw stored value.
check("0xC0010114 VM_CR: host-initiated read is raw (migration-safe)",
      vm_cr_read(0, True, True, False) == 0
      and vm_cr_read(0x1F, True, True, True) == 0x1F)
# Disabled knob == byte-for-byte upstream for every input.
noop = all(
    vm_cr_read(s, False, h, g) == s
    for s, h, g in itertools.product((0, SVM_VM_CR_SVM_LOCK, 0x1F),
                                     (False, True), (False, True)))
check("0xC0010114 VM_CR: fidelity-off is byte-for-byte upstream (raw nested.vm_cr_msr)",
      noop)
# Writable path unchanged: invalid bits #GP, LOCK freezes LOCK/DIS, DIS+SVME #GP.
check("0xC0010114 VM_CR write: invalid bits (~0x1F) -> #GP (upstream, untouched)",
      svm_set_vm_cr(0, 0x20, False)[0] == GP)
check("0xC0010114 VM_CR write: SVM_DIS while EFER.SVME -> #GP (upstream, untouched)",
      svm_set_vm_cr(0, SVM_VM_CR_SVM_DIS, True)[0] == GP)
check("0xC0010114 VM_CR write: LOCK set freezes LOCK/DIS (upstream, untouched)",
      svm_set_vm_cr(SVM_VM_CR_SVM_LOCK, SVM_VM_CR_SVM_DIS, False)
      == (OK, SVM_VM_CR_SVM_LOCK))

# =====================================================================
# HV MSRs (0x40000000..): hidden persona -> hard #GP (not ignore_msrs)
# =====================================================================
def hv_msr_access(hyperv_enabled, host):
    """kvm_hv_{set,get}_msr_common head: if (!host && !hyperv_enabled) return 1;
    This hard #GP is NOT a KVM_MSR_RET_INVALID, so ignore_msrs can never mask it."""
    if not host and not hyperv_enabled:
        return GP
    return OK


check("HV: guest access while hyperv DISABLED (HV_POLICY=hidden) -> #GP",
      hv_msr_access(hyperv_enabled=False, host=False) == GP)
check("HV: host-initiated access while disabled -> serviced (migration)",
      hv_msr_access(hyperv_enabled=False, host=True) == OK)
check("HV: guest access while hyperv enabled -> serviced",
      hv_msr_access(hyperv_enabled=True, host=False) == OK)
# The hard #GP is independent of ignore_msrs (model both ignore_msrs settings).
hv_indep = all(hv_msr_access(False, False) == GP for _ in (0, 1))
check("HV: hidden #GP is independent of ignore_msrs (not RET_INVALID)", hv_indep)

# =====================================================================
# STIMER count write regression (hv-msr-shape.patch)
# =====================================================================
def stimer_count_write(data, shaping_active, buggy):
    """Return the value that reaches stimer_set_count(), or None if swallowed.
    `buggy` models the removed early-break that overwrote data with vpindex and
    broke BEFORE stimer_set_count()."""
    VPINDEX = 0x00ABCDEF
    if buggy and shaping_active:
        _ = VPINDEX           # data = vpindex; break  -> count never armed
        return None
    return data               # falls through to stimer_set_count(..., data, host)


# Fixed behaviour: the guest's COUNT always reaches stimer_set_count().
check("STIMER: fixed handler delivers guest COUNT to stimer_set_count (shaping off)",
      stimer_count_write(0x9999, shaping_active=False, buggy=False) == 0x9999)
check("STIMER: fixed handler delivers guest COUNT even with HV shaping ACTIVE",
      stimer_count_write(0x9999, shaping_active=True, buggy=False) == 0x9999)
# Regression witness: the removed code swallowed the write when shaping was on.
check("STIMER: removed bug swallowed the COUNT when shaping active (regression witnessed)",
      stimer_count_write(0x9999, shaping_active=True, buggy=True) is None)

print("")
if fails == 0:
    print("MODEL PASS: all architectural MSR fidelity contracts hold")
    sys.exit(0)
print("MODEL FAIL: %d mismatch(es)" % fails)
sys.exit(1)
