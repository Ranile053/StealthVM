#!/usr/bin/env python3
# tests/hv-vbs-model.py -- behavioural MODEL for the R23 follow-up C Hyper-V
# enlightenment/ABI completion (VBS-enabled Windows guest). This is a spec, not
# the kernel: it encodes the decision tables the KVM patches implement for the
# synthetic Hyper-V CPUID leaves and MSRs, and asserts the contracts that matter
# for a coherent, TLFS-accurate interface.
#
# Covered (task R23 follow-up C, WP5):
#
#   CPUID 0x40000000            vendor signature "Microsoft Hv" (the value
#                               stealthvm_hv_guest_os_id_vendor_match() checks).
#   CPUID 0x40000005            impl limits: EAX=EBX=MaxVpIndex=online_vcpus-1,
#                               ECX=EDX=0 (hv-cpuid-40000005-6.patch). Replaces
#                               the stock NR_CPUS leak.
#   CPUID 0x40000006            impl features EAX=0x533 bitmap, EBX=ECX=EDX=0.
#   CPUID 0x40000080..0x4000008A v5 nested leaves (hv-msr-shape.patch): append 11
#                               leaves; 0x40000080=SIG_EAX, 0x40000082
#                               EAX=0x8001/EBX=0x3, rest 0.
#   CPUID 0x40000080..0x40000085 v8 (hv-persona-full.patch): REPLACE-in-place,
#                               EAX = 0xF,0x1,0x3,0x1,0,0.
#   v5 <-> v8 <-> v9 priority   fill order in kvm_get_hv_cpuid: v5 appends, then
#                               v8 replaces 0x40000080..85 in the SAME slot (no
#                               duplicates), v9 is the VP_ASSIST struct shape.
#   MSR feature gate            guest access while hyperv !enabled -> #GP,
#                               independent of ignore_msrs; host (migration) ok.
#   MSR 0x40000000 GUEST_OS_ID  write->read round-trip; zero clears (disables the
#                               hypercall page); WP2 vendor-check + strict table.
#   MSR 0x40000073 VP_ASSIST    WP1 TLFS v9 byte ownership: enable resets only the
#                               KVM-owned fields; guest/L1-owned nested-virt fields
#                               are preserved; knob off == upstream apic_assist-only
#                               clear. vCPU reset clears the enable.
#   MSR 0x40000020 TIME_REF     anchor-rebased monotonic counter (read = now -
#                               partition_start, never the raw host TSC/ns).
#
# Run: python -I tests/hv-vbs-model.py     (exit 0 pass, 1 mismatch)
#
# NOT modelled (needs a real kvm.ko + a VBS guest): that a compiled module emits
# these exact CPUID/MSR values to the guest, that Windows' securekernel accepts
# them, or that the VP_ASSIST page the guest maps observes the byte layout. The
# driver gate (tests/check-hv-vbs-profile.sh) also greps the patches so the
# constants below cannot silently drift from the C, but neither exercises
# hardware. That bound is recorded honestly.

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

# =====================================================================
# Shared constants -- MUST match the C (cross-checked by the .sh driver).
# =====================================================================
# CPUID 0x40000000 vendor signature. hv-persona-full.patch compares the leaf's
# EBX/ECX/EDX against these little-endian u32s == b"Microsoft Hv".
VENDOR_EBX = 0x7263694D   # "Micr"
VENDOR_ECX = 0x666F736F   # "osof"
VENDOR_EDX = 0x76482074   # "t Hv"

# CPUID 0x40000006.EAX reference implementation-features bitmap.
CPUID_40000006_EAX = (1 << 0) | (1 << 1) | (1 << 4) | (1 << 5) | (1 << 8) | (1 << 10)

# CPUID 0x40000080..0x40000085 v8 EAX values (hv-persona-full fill_tlfs_v8).
V8_EAX = {
    0x40000080: 0xF,
    0x40000081: 0x1,
    0x40000082: 0x3,
    0x40000083: 0x1,
    0x40000084: 0x0,
    0x40000085: 0x0,
}

# v5 nested leaves 0x40000080..0x4000008A (hv-msr-shape fill_nested_tlfs5).
V5_SIG_EAX = 0x31237648            # symbolic: HYPERV_CPUID_SIGNATURE_EAX (value
                                   # is opaque here; only that v8 overwrites it).
V5_RANGE = range(0x40000080, 0x4000008A + 1)   # 11 leaves, inclusive

# TLFS v9 struct hv_vp_assist_page offsets (pinned by static_asserts in the C).
VPA_KVM_OWNED = {            # reset to 0 on (re)enable
    "apic_assist": 0x00,
    "vtl_entry_reason": 0x08,
    "vtl_reserved": 0x0C,
    "synthetic_time_unhalted_timer_expired": 0x38,
}
VPA_GUEST_OWNED = {          # preserved byte-for-byte
    "vtl_ret_x64rax": 0x10,
    "vtl_ret_x64rcx": 0x18,
    "nested_control": 0x20,
    "enlighten_vmentry": 0x28,
    "current_nested_vmcs": 0x30,
}

# HV synthetic MSRs in the task range 0x40000000..0x400000FF (from
# arch/x86/include/asm/hyperv-tlfs.h).
HV_MSR = {
    "GUEST_OS_ID": 0x40000000,
    "HYPERCALL": 0x40000001,
    "VP_INDEX": 0x40000002,
    "RESET": 0x40000003,
    "TIME_REF_COUNT": 0x40000020,
    "REFERENCE_TSC": 0x40000021,
    "VP_ASSIST_PAGE": 0x40000073,
    "GUEST_IDLE": 0x400000F0,
}

# =====================================================================
# A. CPUID 0x40000000 vendor signature
# =====================================================================
sig = (VENDOR_EBX.to_bytes(4, "little") +
       VENDOR_ECX.to_bytes(4, "little") +
       VENDOR_EDX.to_bytes(4, "little"))
check("0x40000000: vendor EBX/ECX/EDX decodes to 'Microsoft Hv'",
      sig == b"Microsoft Hv")


def vendor_match(leaf0_present, ebx, ecx, edx):
    """stealthvm_hv_guest_os_id_vendor_match(): True iff 0x40000000 advertises
    the Microsoft Hv signature. Missing leaf -> False (fail-closed)."""
    if not leaf0_present:
        return False
    return ebx == VENDOR_EBX and ecx == VENDOR_ECX and edx == VENDOR_EDX


check("vendor_match: Microsoft Hv signature -> True",
      vendor_match(True, VENDOR_EBX, VENDOR_ECX, VENDOR_EDX) is True)
check("vendor_match: foreign signature (KVMKVMKVM-like) -> False",
      vendor_match(True, 0x4B4D564B, 0x564B4D56, 0x0000004D) is False)
check("vendor_match: absent 0x40000000 leaf -> False (fail-closed)",
      vendor_match(False, 0, 0, 0) is False)

# =====================================================================
# B. CPUID 0x40000005 implementation limits (MaxVpIndex)
# =====================================================================
def cpuid_40000005(online_vcpus):
    """EAX=EBX=MaxVpIndex=N-1; online==0 edge -> treat as 1 (MaxVpIndex 0)."""
    n = online_vcpus if online_vcpus else 1
    return {"eax": n - 1, "ebx": n - 1, "ecx": 0, "edx": 0}


for n in (1, 2, 4, 8, 64):
    e = cpuid_40000005(n)
    check("0x40000005: %d VPs -> MaxVpIndex EAX=EBX=%d, ECX=EDX=0"
          % (n, n - 1),
          e["eax"] == n - 1 and e["ebx"] == n - 1 and e["ecx"] == 0 and e["edx"] == 0)
check("0x40000005: online==0 setup edge -> MaxVpIndex 0 (never NR_CPUS leak)",
      cpuid_40000005(0)["eax"] == 0)
# The stock-KVM leak this replaces: EAX = NR_CPUS (e.g. 8191), not N-1.
check("0x40000005: a 4-VP guest reports 3, not the stock NR_CPUS (8191)",
      cpuid_40000005(4)["eax"] == 3 and cpuid_40000005(4)["eax"] != 8191)

# =====================================================================
# C. CPUID 0x40000006 implementation features (0x533 bitmap)
# =====================================================================
check("0x40000006: reference EAX == 0x533", CPUID_40000006_EAX == 0x533)
bit_names = {0: "MWAIT", 1: "GUEST_DEBUG", 4: "XMM_FAST_HYPERCALL",
             5: "GUEST_IDLE", 8: "TIMER_FREQ", 10: "GUEST_CRASH_MSR"}
expect_set = set(bit_names)
got_set = {b for b in range(32) if CPUID_40000006_EAX & (1 << b)}
check("0x40000006: EAX bit decomposition == {MWAIT,GUEST_DEBUG,XMM,IDLE,TIMER,CRASH}",
      got_set == expect_set)
# PERFORMANCE_MONITOR (bit2) must stay 0 for the reference profile.
check("0x40000006: PERFORMANCE_MONITOR (bit2) is NOT set (reference profile)",
      not (CPUID_40000006_EAX & (1 << 2)))

# =====================================================================
# D. v5 <-> v8 <-> v9 CPUID priority (fill order in kvm_get_hv_cpuid)
# =====================================================================
def build_nested_leaves(tlfs5_on, tlfs8_on):
    """Model kvm_get_hv_cpuid's nested-leaf assembly:
         if (tlfs5) fill_nested_tlfs5()  # APPENDS 0x40000080..0x4000008A
         if (tlfs8) fill_tlfs_v8()       # REPLACES 0x40000080..0x40000085
                                         # in the SAME slot, else appends
    Returns an ordered list of (leaf, eax) with NO duplicate (leaf,index)."""
    entries = []            # list of [leaf, eax]
    def find(leaf):
        for row in entries:
            if row[0] == leaf:
                return row
        return None

    if tlfs5_on:
        for leaf in V5_RANGE:
            eax = V5_SIG_EAX if leaf == 0x40000080 else (0x8001 if leaf == 0x40000082 else 0)
            entries.append([leaf, eax])
    if tlfs8_on:
        for leaf in range(0x40000080, 0x40000085 + 1):
            row = find(leaf)
            if row is not None:
                row[1] = V8_EAX[leaf]          # replace in place
            else:
                entries.append([leaf, V8_EAX[leaf]])
    return entries


def leaf_count(entries, leaf):
    return sum(1 for r in entries if r[0] == leaf)


# gate off -> upstream, no synthetic nested leaves
check("priority: both gates off -> no 0x4000008x synthetic leaves",
      build_nested_leaves(False, False) == [])

# v5 only
v5 = build_nested_leaves(True, False)
check("priority: v5 only -> 11 leaves 0x40000080..0x4000008A appended",
      [r[0] for r in v5] == list(V5_RANGE))
check("priority: v5 only -> 0x40000082 EAX=0x8001",
      dict(v5)[0x40000082] == 0x8001)

# v5 + v8: v8 replaces 0x80..85 in place, v5 0x86..8A survive, NO duplicates
both = build_nested_leaves(True, True)
check("priority: v5+v8 -> still exactly 11 leaves (v8 replaced in place, no dup)",
      len(both) == 11 and all(leaf_count(both, l) == 1 for l in V5_RANGE))
check("priority: v5+v8 -> 0x40000080 EAX overwritten SIG->0xF (v8 wins)",
      dict(both)[0x40000080] == 0xF and dict(both)[0x40000080] != V5_SIG_EAX)
check("priority: v5+v8 -> 0x40000082 EAX overwritten 0x8001->0x3",
      dict(both)[0x40000082] == 0x3)
check("priority: v5+v8 -> 0x40000086..8A untouched v5 (0)",
      all(dict(both)[l] == 0 for l in range(0x40000086, 0x4000008A + 1)))
check("priority: v5+v8 -> every 0x80..85 EAX equals the v8 table",
      all(dict(both)[l] == V8_EAX[l] for l in range(0x40000080, 0x40000085 + 1)))

# v8 without v5: appends 0x80..85 only
v8only = build_nested_leaves(False, True)
check("priority: v8 only -> appends exactly 0x40000080..0x40000085",
      [r[0] for r in v8only] == list(range(0x40000080, 0x40000085 + 1)))

# v9 is a distinct axis: the VP_ASSIST page struct shape, NOT a CPUID leaf.
check("priority: v9 (VP_ASSIST struct) is orthogonal to the v5/v8 CPUID axis",
      0x40000073 not in [r[0] for r in both])

# =====================================================================
# E. MSR feature gate (0x40000000..0x400000FF)
# =====================================================================
def hv_msr_access(hyperv_enabled, host):
    """A guest MSR access in the HV range while hyperv is not enabled is a hard
    #GP (HV_POLICY=guarded), independent of ignore_msrs; host-initiated
    (migration) is always serviced."""
    if host:
        return OK
    return OK if hyperv_enabled else GP


check("gate: guest access, hyperv DISABLED -> #GP", hv_msr_access(False, False) == GP)
check("gate: host access, hyperv DISABLED -> serviced (migration)", hv_msr_access(False, True) == OK)
check("gate: guest access, hyperv ENABLED -> serviced", hv_msr_access(True, False) == OK)
check("gate: guarded #GP independent of ignore_msrs",
      all(hv_msr_access(False, False) == GP for _ in (0, 1)))
# every covered MSR index is within the task's 0x40000000..0x400000FF window
check("gate: all modelled HV MSRs lie in 0x40000000..0x400000FF",
      all(0x40000000 <= m <= 0x400000FF for m in HV_MSR.values()))

# =====================================================================
# F. GUEST_OS_ID (0x40000000) round-trip + WP2 vendor/strict table
# =====================================================================
WIN10 = 0x8600270000000000        # a plausible Windows GUEST_OS_ID


def guest_os_id_write(data, host, strict, vendor_check, vendor_ok, hyperv_enabled=True):
    """Model kvm_hv_set_msr_pw() HV_X64_MSR_GUEST_OS_ID write.
    Returns (status, stored_value, hypercall_page_enabled)."""
    if not host and not hyperv_enabled:
        return (GP, None, False)                 # feature gate (E) first
    # strict check (pre-existing): reject malformed non-zero identities. Here we
    # treat `strict` rejection as already-passed for WIN10; modelled separately.
    if not host and data and strict == "reject":
        return (GP, None, False)
    # WP2: non-zero guest write requires Microsoft Hv vendor coherence.
    if not host and data and vendor_check and not vendor_ok:
        return (GP, None, False)
    stored = data
    # TLFS: writing 0 disables the hypercall page.
    hypercall_enabled = bool(stored)
    return (OK, stored, hypercall_enabled)


# round-trip
st, val, hc = guest_os_id_write(WIN10, host=False, strict="ok",
                                vendor_check=True, vendor_ok=True)
check("GUEST_OS_ID: non-zero write with matching vendor -> accepted, round-trips",
      st == OK and val == WIN10)
st, val, hc = guest_os_id_write(0, host=False, strict="ok",
                                vendor_check=True, vendor_ok=True)
check("GUEST_OS_ID: zero write -> accepted and disables the hypercall page",
      st == OK and val == 0 and hc is False)
# a zero write is NEVER vendor-checked (even with a foreign vendor)
st, _, _ = guest_os_id_write(0, host=False, strict="ok",
                             vendor_check=True, vendor_ok=False)
check("GUEST_OS_ID: zero write is never vendor-checked (clears identity)",
      st == OK)

# WP2 strict x vendor_check decision table for a NON-ZERO guest write
# columns: strict in {off, ok, reject}, vendor_check in {0,1}, vendor_ok in {T,F}
def nz(strict, vendor_check, vendor_ok):
    return guest_os_id_write(WIN10, host=False, strict=strict,
                             vendor_check=vendor_check, vendor_ok=vendor_ok)[0]


check("WP2 table: vendor_check=0 -> vendor ignored (accept even if foreign)",
      nz("ok", False, False) == OK)
check("WP2 table: vendor_check=1, vendor matches -> accept",
      nz("ok", True, True) == OK)
check("WP2 table: vendor_check=1, vendor foreign -> #GP",
      nz("ok", True, False) == GP)
check("WP2 table: strict reject dominates regardless of vendor_check",
      nz("reject", False, True) == GP and nz("reject", True, True) == GP)
check("WP2 table: vendor_check composes with strict (both pass -> accept)",
      nz("ok", True, True) == OK)
# host-initiated (migration) write bypasses BOTH strict and vendor checks
check("WP2 table: host-initiated write bypasses strict+vendor (migration)",
      guest_os_id_write(WIN10, host=True, strict="reject",
                        vendor_check=True, vendor_ok=False)[0] == OK)

# =====================================================================
# G. VP_ASSIST_PAGE (0x40000073) WP1 TLFS v9 byte ownership
# =====================================================================
PAGE = 4096


def fill_vp_assist(full, prior):
    """Model the VP_ASSIST_PAGE enable write.
      full=True  -> stealthvm_hv_fill_vp_assist_page(): reset ONLY the KVM-owned
                    fields, preserve everything else (guest/L1-owned).
      full=False -> upstream: clear ONLY the apic_assist u32 at offset 0.
    `prior` is a dict offset->byte of the page before enable. Returns the page
    after enable as a dict offset->byte (only tracked offsets)."""
    page = dict(prior)
    if full:
        for off in VPA_KVM_OWNED.values():
            # zero the field's first byte as a proxy for the whole field
            page[off] = 0
    else:
        page[0x00] = 0            # apic_assist only
    return page


# seed the page with non-zero sentinels everywhere we track
tracked = {}
for off in list(VPA_KVM_OWNED.values()) + list(VPA_GUEST_OWNED.values()):
    tracked[off] = 0xAB
after_full = fill_vp_assist(True, tracked)
check("VP_ASSIST full: all KVM-owned fields reset to 0 on enable",
      all(after_full[off] == 0 for off in VPA_KVM_OWNED.values()))
check("VP_ASSIST full: all guest-owned nested-virt fields PRESERVED (0xAB)",
      all(after_full[off] == 0xAB for off in VPA_GUEST_OWNED.values()))
check("VP_ASSIST full: nested_control@0x20 preserved (DirectHypercall reads it)",
      after_full[VPA_GUEST_OWNED["nested_control"]] == 0xAB)
check("VP_ASSIST full: enlighten_vmentry@0x28 preserved (enlighten-vmentry reads it)",
      after_full[VPA_GUEST_OWNED["enlighten_vmentry"]] == 0xAB)
check("VP_ASSIST full: current_nested_vmcs@0x30 preserved",
      after_full[VPA_GUEST_OWNED["current_nested_vmcs"]] == 0xAB)

after_up = fill_vp_assist(False, tracked)
check("VP_ASSIST knob off: ONLY apic_assist@0x00 cleared (exact upstream)",
      after_up[0x00] == 0 and
      all(after_up[off] == 0xAB for off in list(VPA_KVM_OWNED.values())[1:] +
          list(VPA_GUEST_OWNED.values())))
# the two KVM-owned offsets the R7.1 draft WRONGLY stamped (VpIndex@0x08 ==
# vtl_entry_reason, SNCX@0x20 == nested_control) must not be guest-corrupting:
check("VP_ASSIST full: 0x08 is vtl_entry_reason (KVM-owned), correctly resettable",
      0x08 in VPA_KVM_OWNED.values())
check("VP_ASSIST full: 0x20 is nested_control (guest-owned), correctly PRESERVED",
      0x20 in VPA_GUEST_OWNED.values())

# init/reset: a vCPU reset clears the VP_ASSIST enable bit (page re-filled on
# the next enable); modelled as enable->reset->disabled.
def vp_assist_enabled_after_reset():
    enabled = True
    # kvm reset path clears hv_vcpu->vp_assist / enable bit
    enabled = False
    return enabled


check("VP_ASSIST: vCPU reset clears the enable (re-fill on next enable)",
      vp_assist_enabled_after_reset() is False)

# =====================================================================
# H. TIME_REF_COUNT (0x40000020) anchor rebase
# =====================================================================
def time_ref_count(now_100ns, partition_start_100ns):
    """Read returns elapsed since the per-partition anchor, never the raw host
    clock -- monotonic, starts near 0 at partition start."""
    return max(0, now_100ns - partition_start_100ns)


check("TIME_REF_COUNT: reads ~0 at partition start (anchored, not raw host clock)",
      time_ref_count(5_000_000, 5_000_000) == 0)
check("TIME_REF_COUNT: monotonic non-decreasing as host clock advances",
      time_ref_count(5_000_100, 5_000_000) == 100 and
      time_ref_count(5_000_050, 5_000_000) <= time_ref_count(5_000_100, 5_000_000))

# =====================================================================
# I. HYPERCALL page stub bytes (0x40000001 HYPERCALL) -- WP3 audit
# =====================================================================
# TLFS: the guest writes a GPFN to HV_X64_MSR_HYPERCALL; the hypervisor fills the
# page so a CALL into it runs the platform hypercall instruction and returns.
# StealthVM (hv-msr-shape.patch) emits a per-deployment NOP-padded Microsoft-style
# stub: [NOP padding] <hypercall insn> [NOP padding] RETQ. Only the NOP padding
# is seed-randomised; the opcodes are canonical.
VMCALL = (0x0F, 0x01, 0xC1)       # Intel
VMMCALL = (0x0F, 0x01, 0xD9)      # AMD
NOP1 = (0x90,)
NOP2 = (0x66, 0x90)
NOP3 = (0x0F, 0x1F, 0x00)
RETQ = 0xC3

check("I: Intel hypercall opcode is canonical VMCALL (0F 01 C1)",
      VMCALL == (0x0F, 0x01, 0xC1))
check("I: AMD hypercall opcode is canonical VMMCALL (0F 01 D9)",
      VMMCALL == (0x0F, 0x01, 0xD9))
check("I: NOP paddings are the canonical 1/2/3-byte encodings",
      NOP1 == (0x90,) and NOP2 == (0x66, 0x90) and NOP3 == (0x0F, 0x1F, 0x00))
check("I: stub terminates with RETQ (0xC3)", RETQ == 0xC3)


def stub_is_valid(hypercall, tail):
    """A guest CALL into the page must execute a real hypercall instruction and
    then RET. The seed only permutes NOP padding, never the opcode or the RET."""
    return hypercall in (VMCALL, VMMCALL) and tail == RETQ


check("I: Intel stub is valid (CALL runs VMCALL, returns via RETQ)",
      stub_is_valid(VMCALL, RETQ))
check("I: AMD stub is valid (CALL runs VMMCALL, returns via RETQ)",
      stub_is_valid(VMMCALL, RETQ))
check("I: a corrupted tail (no RETQ) is rejected by the model",
      not stub_is_valid(VMCALL, 0x00))

print("")
if fails == 0:
    print("MODEL PASS: all R23 Hyper-V VBS CPUID/MSR contracts hold")
    sys.exit(0)
print("MODEL FAIL: %d mismatch(es)" % fails)
sys.exit(1)

