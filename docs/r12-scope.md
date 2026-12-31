# R12 scope (Hyper-V TLFS v9 nested enlightenments, deferred from R11)

R11 attempted to land Hyper-V nested enlightenment work as "D1" (nested
hypercalls, DirectVpSynic, evmcs v2, VP-assist nested ctrl). During R11.1
adversarial validation and v6.6 upstream re-verification we discovered three
facts that make the R11 D1 patches incorrect or no-ops against the v6.6
baseline. R11 therefore ships without D1, and D1 is rewritten against the
actual upstream in R12.

## v6.6 KVM already implements the "nested hypercalls" R11 D1 wanted to add

`arch/x86/kvm/hyperv.c` at the v6.6 tag (SHA-pinned at
`torvalds/linux/arch/x86/kvm/hyperv.c@v6.6`) already handles:

- `HVCALL_FLUSH_VIRTUAL_ADDRESS_LIST` (0x0003)
- `HVCALL_FLUSH_VIRTUAL_ADDRESS_LIST_EX` (0x0014)
- `HVCALL_FLUSH_VIRTUAL_ADDRESS_SPACE` (0x0002)
- `HVCALL_FLUSH_VIRTUAL_ADDRESS_SPACE_EX` (0x0013)
- `HVCALL_SEND_IPI` (0x000B)
- `HVCALL_SEND_IPI_EX` (0x0015)

Both FLUSH variants route to `static u64 kvm_hv_flush_tlb(struct kvm_vcpu
*vcpu, struct kvm_hv_hcall *hc)`; IPI variants route to `static u64
kvm_hv_send_ipi(...)`. Both return `u64`, use `HV_STATUS_*` values in
`[15:0]`, pack `reps_done` at bit offset 32 via
`HV_HYPERCALL_REP_COMP_OFFSET`, and reuse an existing sparse-VP-set walker.

The R11 D1 `hv-nested-hypercalls.patch` reinvents these functions and
returns a negative `int` — it would either be a duplicate of what's already
upstream or, worse, shadow the correct upstream handler with a broken one.

R12 D1a: instead of adding new handlers, R12 only **extends** the switch
cases to account for the `fast=1` pathway where XMM-based input is used by
Windows Server 2022 guests, and adds a single
`stealthvm_hv_flush_tlb_trace()` counter ride-along for fingerprinting
visibility. No new hypercall codes are introduced.

## TLFS v9 does NOT add new evmcs clean_fields

`arch/x86/include/asm/hyperv-tlfs.h` at v6.6 defines
`HV_VMX_ENLIGHTENED_CLEAN_FIELD_*` as BIT(0)..BIT(15), and
`HV_VMX_ENLIGHTENED_CLEAN_FIELD_ALL == 0xFFFF`. The R11 D1 claim that
`CURRENT_EVMCS_VERSION` needs to bump to 2 with new bits
`POSTED_INTR_DESC`, `VMX_CONTROL_1`, `HOST_GRP4` has no corresponding
upstream header entry. The `evmcs.c`/`evmcs.h` files that would hold such a
definition **do not exist in v6.6** at the paths R11 D1 assumed (they were
split out later, in post-v6.10, into `vmx/hyperv_evmcs.{c,h}`).

In v6.6 the evmcs logic lives in `arch/x86/kvm/vmx/hyperv.c`, with
`KVM_EVMCS_VERSION 1` defined in `arch/x86/kvm/vmx/hyperv.h`. The VMCS
version reported through CPUID `0x4000000A.EAX` is
`(KVM_EVMCS_VERSION << 8) | 1`.

R12 D1b: R12 adds no new clean_field bits. Instead it adds a
hypervisor-facing `stealthvm_hv_evmcs_dirty_trace` counter under
`HV_VMX_ENLIGHTENED_CLEAN_FIELD_ENLIGHTENMENTSCONTROL` (bit 15), to detect
nested-VMX host software that over-cleans (writes all 16 bits every
VMENTER regardless of what changed — a known fingerprint for VMware Tools
inside a nested VMware Workstation guest on a KVM L0).

## Direct VP Synic bit position needs TLFS v9 §2.4.4 re-verification

R11 D1 cited `HYPERV_CPUID_NESTED_FEATURES.EDX` bit 19 as DirectVpSynic.
`arch/x86/include/asm/hyperv-tlfs.h` at v6.6 maps `HYPERV_CPUID_NESTED_FEATURES` (0x4000000A)
`.EAX` bits as "Nested features" and reserves `.EBX` as "Nested features
#2" — but does **not** define any `.EDX` bit named DirectVpSynic in v6.6.
The bit position is likely in TLFS v9 §2.4.4 but the v6.6 kernel does not
yet expose it as a named symbol.

R12 D1c: either (a) wait for a newer kernel tag that names the symbol, and
backport the `#define` to our KVM patch; or (b) cite the TLFS v9 PDF
section directly in the patch commit message and gate the whole feature
behind `STEALTHVM_HV_DIRECT_VP_SYNIC=0` by default until the symbol lands
upstream.

## R12 work items

- D1a: extend v6.6 `kvm_hv_hypercall` fast-path XMM handling (NO new codes)
- D1b: evmcs trace counter at bit 15 (ENLIGHTENMENTSCONTROL)
- D1c: DirectVpSynic as off-by-default feature, fully commented with TLFS §
- D1d: NestedEnlightenmentsControl at VP_ASSIST_PAGE offset — needs
  `arch/x86/include/asm/hyperv-tlfs.h` struct definition read in full

Rate-limit note: `raw.githubusercontent.com` returned repeated HTTP 429 for
`arch/x86/kvm/hyperv.c` during R11.1. The authenticated path
`gh api /repos/torvalds/linux/contents/<path>?ref=v6.6 -H "Accept:
application/vnd.github.v3.raw"` bypasses that; R12 corpus fetch MUST use
`gh api`, never `raw.githubusercontent.com`.
