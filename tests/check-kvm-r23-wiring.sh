#!/usr/bin/env bash
# tests/check-kvm-r23-wiring.sh -- StealthVM R23 SV-044 regression gate.
#
# The UUID queue / salt helpers in patches/kvm/stealthvm-uuid-ioctl.patch
# were dead code.  This gate pins the call sites that make them live:
#   kvm_create_vm(): stealthvm_pending_apply(kvm) before VM publication
#   stealthvm_hv_vpindex(): stealthvm_get_vp_index_salt(kvm)
#   stealthvm_hv_init_partition_anchor(): stealthvm_derive_salt(...,"partition-anchor-v1")
# and verifies the helpers are defined exactly once.
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
KDIR="${REPO_ROOT}/patches/kvm"
UUIDP="${KDIR}/stealthvm-uuid-ioctl.patch"
HVMSR="${KDIR}/hv-msr-shape.patch"
HVPERSONA="${KDIR}/hv-persona-full.patch"
HDR="${REPO_ROOT}/include/linux/stealthvm-params.h"

fail=0
err() { printf 'FAIL: %s\n' "$*" >&2; fail=$(( fail + 1 )); }
ok()  { printf 'ok  : %s\n' "$*"; }

for f in "${UUIDP}" "${HVMSR}" "${HVPERSONA}" "${HDR}"; do
    [[ -r "${f}" ]] || { echo "FAIL: missing ${f}" >&2; exit 2; }
done

# 1. pending apply call exists in kvm_create_vm, before the VM is published.
#    Linux 7.3.11 removed kvm_arch_post_init_vm(); the call now directly
#    precedes the vm_list publication under kvm_lock.
if ! awk '
    /^diff --git a\/virt\/kvm\/kvm_main\.c / { in_file = 1 }
    in_file && /^diff --git / && $0 !~ /virt\/kvm\/kvm_main\.c/ { in_file = 0 }
    in_file && /^\+[[:space:]]*stealthvm_pending_apply\(kvm\);/ { seen_call = NR }
    in_file && seen_call && /mutex_lock\(&kvm_lock\);/ { seen_lock = NR; seen_call = 0 }
    END { exit !seen_lock }
' "${UUIDP}"; then
    err "kvm_create_vm() does not call stealthvm_pending_apply(kvm) before publishing the VM"
fi
grep -q '^+void stealthvm_pending_apply(struct kvm \*kvm);' "${UUIDP}" \
    || err "kvm_main.c lacks the forward declaration for stealthvm_pending_apply()"
grep -q '^+void stealthvm_pending_apply(struct kvm \*kvm)$' "${UUIDP}" \
    || err "stealthvm_pending_apply() definition missing"

# 2. Salt consumers.
grep -q '^+[[:space:]]*salt = stealthvm_get_vp_index_salt(kvm);' "${HVMSR}" \
    || err "hv-msr-shape.patch: stealthvm_hv_vpindex() does not call stealthvm_get_vp_index_salt(kvm)"
grep -q '^+[[:space:]]*seed_offset = stealthvm_derive_salt(kvm, "partition-anchor-v1");' "${HVPERSONA}" \
    || err "hv-persona-full.patch: partition anchor does not call stealthvm_derive_salt(kvm, \"partition-anchor-v1\")"
grep -q 'stealthvm_hv_vpindex(struct kvm \*kvm, u32 vcpu_idx)' "${HVMSR}" \
    || err "stealthvm_hv_vpindex() signature was not updated to take struct kvm *"
if grep -R -n 'stealthvm_hv_vpindex(u32 vcpu_idx)' "${KDIR}" >/dev/null 2>&1; then
    err "stale stealthvm_hv_vpindex(u32 vcpu_idx) signature remains in patches/kvm"
fi
grep -q 'stealthvm_hv_vpindex(kvm, (u32)target->vcpu_idx)' "${HVPERSONA}" \
    || err "hv-persona-full.patch: HvCallGetVpIndexFromApicId call site not updated"

# R23 WP1: the vp_assist_full knob is now WIRED. The R7.1 draft shaped a
# VpIndex into VP_ASSIST_PAGE offset 0x08 (stealthvm_hv_vpindex(vcpu->kvm,...)),
# which is vtl_entry_reason, and stamped "SNCX" over nested_control (0x20) -- a
# guest-owned field. WP1 removes those spec-violating writes and routes the
# apic_assist clear through stealthvm_hv_fill_vp_assist_page(), so the old
# call site MUST be gone and the enable-path wiring MUST be present.
if grep -q 'stealthvm_hv_vpindex(vcpu->kvm, (u32)vcpu->vcpu_idx)' "${HVPERSONA}"; then
    err "hv-persona-full.patch: stale VP_ASSIST_PAGE VpIndex@0x08 shaping remains (WP1 should remove it)"
fi
grep -q '^+[[:space:]]*if (stealthvm_hv_fill_vp_assist_page(vcpu, gfn_to_gpa(gfn)))' "${HVPERSONA}" \
    || err "hv-persona-full.patch: stealthvm_hv_fill_vp_assist_page() not wired into the VP_ASSIST_PAGE enable path (WP1)"
grep -q '^+[[:space:]]*vp = map.hva;' "${HVPERSONA}" \
    || err "hv-persona-full.patch: vp_assist helper does not use a kvm_vcpu_map() mapping (WP1)"

# R23 WP2: the guest_os_id_vendor_check knob is now WIRED into the
# HV_X64_MSR_GUEST_OS_ID write path.
grep -q '^+[[:space:]]*!stealthvm_hv_guest_os_id_vendor_match(vcpu)) {' "${HVPERSONA}" \
    || err "hv-persona-full.patch: stealthvm_hv_guest_os_id_vendor_match() not wired into GUEST_OS_ID write (WP2)"

# R23 WP4: HvGetVpIndexFromApicId is a rep hypercall -- the success status must
# encode reps-completed in HV_HYPERCALL_REP_COMP_OFFSET, and the APIC-id
# accessor must be the in-tree kvm_xapic_id() (kvm_apic_id() does not exist).
grep -q 'HV_HYPERCALL_REP_COMP_OFFSET' "${HVPERSONA}" \
    || err "hv-persona-full.patch: GetVpIndexFromApicId does not encode reps-completed (WP4)"
if grep -q 'kvm_apic_id(target->arch.apic)' "${HVPERSONA}"; then
    err "hv-persona-full.patch: GetVpIndexFromApicId still calls non-existent kvm_apic_id() (WP4)"
fi

# 3. Prototypes are visible to hyperv.c (unconditional include in hv-msr-shape).
grep -q '^+#include <linux/stealthvm-params.h>' "${HVMSR}" \
    || err "hv-msr-shape.patch does not include stealthvm-params.h unconditionally"
grep -q '^u64 stealthvm_derive_salt(const struct kvm \*kvm, const char \*info_tag);' "${HDR}" \
    || err "stealthvm-params.h missing stealthvm_derive_salt prototype"
grep -q '^u64 stealthvm_get_vp_index_salt(struct kvm \*kvm);' "${HDR}" \
    || err "stealthvm-params.h missing stealthvm_get_vp_index_salt prototype"

# 4. Definitions exist exactly once across the KVM patch set.
defs_derive="$(grep -h '^+u64 stealthvm_derive_salt(const struct kvm \*kvm, const char \*info_tag)$' "${KDIR}"/*.patch | wc -l | tr -d ' ')"
defs_vp="$(grep -h '^+u64 stealthvm_get_vp_index_salt(struct kvm \*kvm)$' "${KDIR}"/*.patch | wc -l | tr -d ' ')"
(( defs_derive == 1 )) || err "expected exactly 1 stealthvm_derive_salt definition, found ${defs_derive}"
(( defs_vp == 1 )) || err "expected exactly 1 stealthvm_get_vp_index_salt definition, found ${defs_vp}"

# 5. The partition anchor must refuse to derive from an unset UUID.
grep -q '^+[[:space:]]*if (!READ_ONCE(kvm->arch.stealthvm_vm_uuid_set))' "${HVPERSONA}" \
    || err "partition anchor no longer defers when vm_uuid_set is false"

if (( fail == 0 )); then
    ok "SV-044 wiring: pending_apply called in kvm_create_vm; both salt helpers consumed"
    exit 0
fi
printf 'FAIL: kvm-r23-wiring gate: %d issue(s)\n' "${fail}" >&2
exit 1
