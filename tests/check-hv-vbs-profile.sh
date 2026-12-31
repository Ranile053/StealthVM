#!/usr/bin/env bash
# tests/check-hv-vbs-profile.sh -- StealthVM R23 follow-up C (WP5)
#
# Static + model gate for the Hyper-V enlightenment/ABI completion presented to
# a VBS-enabled Windows guest: the synthetic CPUID leaves (0x40000000..0x40000006
# and 0x40000080..0x4000008A) and the HV MSRs (0x40000000..0x400000FF).
#
# Three layers, none of which build or boot a kernel:
#
#   A. CONSTANT co-presence -- the values the behavioural model asserts
#      (tests/hv-vbs-model.py) must also appear verbatim in the patches that
#      implement them, so the model and the C cannot silently drift.
#   B. KNOB 1:1 -- every stealthvm_hv_* param modules/17 writes onto the
#      `options kvm` modprobe line must be registered by some patch
#      (module_param_named); an orphan would be silently dropped by modprobe.
#      The two R23 knobs (vp_assist_full, guest_os_id_vendor_check) must be
#      wired end to end: conf -> module 17 -> modprobe -> module_param_named.
#   C. MODEL -- run tests/hv-vbs-model.py (truth tables), if python is present.
#
# Exit: 0 pass, 1 one or more failures, 2 missing prerequisite, 77 no python: the
# model did not run (NOT a pass, even if the static checks are clean).
#
# NOT exercised (needs a real kvm.ko + a VBS guest): that a compiled module
# emits these CPUID/MSR values, that Windows securekernel accepts the interface,
# or that the guest-mapped VP_ASSIST page observes the byte layout.

set -u

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
KDIR="${REPO_ROOT}/patches/kvm"
MODEL="${SCRIPT_DIR}/hv-vbs-model.py"
PERSONA="${KDIR}/hv-persona-full.patch"
CPUID56="${KDIR}/hv-cpuid-40000005-6.patch"
MSRSHAPE="${KDIR}/hv-msr-shape.patch"
MOD17="${REPO_ROOT}/modules/17-hv-msr-hardening.sh"
CONF="${REPO_ROOT}/stealthvm.conf.example"

fail=0
err() { printf 'FAIL: %s\n' "$*" >&2; fail=$(( fail + 1 )); }
ok()  { printf 'ok  : %s\n' "$*"; }

for f in "$MODEL" "$PERSONA" "$CPUID56" "$MSRSHAPE" "$MOD17" "$CONF"; do
    [[ -r "$f" ]] || { printf 'FAIL: missing %s\n' "$f" >&2; exit 2; }
done

# co(): literal must be present in BOTH the model and a given patch file.
co() {
    local desc="$1" lit_model="$2" patch="$3" lit_patch="$4"
    if ! grep -qF -- "$lit_model" "$MODEL"; then
        err "$desc: model is missing the constant '$lit_model'"
    elif ! grep -qF -- "$lit_patch" "$patch"; then
        err "$desc: $(basename "$patch") is missing '$lit_patch'"
    else
        ok "$desc"
    fi
}

echo ""
echo "R23 Hyper-V VBS profile gate (CPUID 0x4000000x/0x4000008x + MSRs 0x4000xxxx)"
echo ""

# =====================================================================
# A. CONSTANT co-presence (model <-> patch)
# =====================================================================
co "0x40000000 vendor 'Microsoft Hv' signature (EBX 'Micr')" \
   "0x7263694D" "$PERSONA" "0x7263694D"
co "0x40000006.EAX reference bitmap 0x533" \
   "0x533" "$CPUID56" "0x533"
co "0x40000006.EAX bit decomposition macro" \
   "(1 << 0) | (1 << 1) | (1 << 4) | (1 << 5) | (1 << 8) | (1 << 10)" \
   "$CPUID56" "(1u<<0) | (1u<<1) | (1u<<4) | (1u<<5) | (1u<<8) | (1u<<10)"
co "0x40000080 v8 EAX=0xF (replace-in-place)" \
   "0x40000080: 0xF" "$PERSONA" "case 0x40000080: e->eax = 0xFU;"
co "0x40000082 v8 EAX=0x3 (replace-in-place)" \
   "0x40000082: 0x3" "$PERSONA" "case 0x40000082: e->eax = 0x3U;"

# 0x40000005/6 knobs registered in the cpuid patch
grep -q 'module_param_named(stealthvm_hv_cpuid_40000005,' "$CPUID56" \
    || err "hv-cpuid-40000005-6.patch does not register stealthvm_hv_cpuid_40000005"
grep -q 'module_param_named(stealthvm_hv_cpuid_40000006,' "$CPUID56" \
    || err "hv-cpuid-40000005-6.patch does not register stealthvm_hv_cpuid_40000006"
grep -q 'e->eax = (u32)(online - 1)' "$CPUID56" \
    || err "hv-cpuid-40000005-6.patch: 0x40000005.EAX is not MaxVpIndex (online-1)"

# =====================================================================
# A'. VP_ASSIST (v9) byte-ownership offsets (persona static_asserts <-> model)
# =====================================================================
# KVM-owned (reset) and guest-owned (preserved) offsets must be pinned in the C
# and reflected in the model. nested_control==32(0x20), enlighten_vmentry==40(0x28),
# current_nested_vmcs==48(0x30) are the preserved trio.
ap0=$fail
for a in \
    "apic_assist) == 0x00" \
    "vtl_entry_reason) == 0x08" \
    "synthetic_time_unhalted_timer_expired) == 0x38" \
    "nested_control) == 32" \
    "enlighten_vmentry) == 40" \
    "current_nested_vmcs) == 48" ; do
    grep -qF -- "$a" "$PERSONA" \
        || err "hv-persona-full.patch: missing VP_ASSIST layout pin 'static_assert(...$a)'"
done
# model must carry the same offsets for the preserved trio
for off in "0x20" "0x28" "0x30" "0x08" "0x38"; do
    grep -qF -- "$off" "$MODEL" \
        || err "hv-vbs-model.py: missing VP_ASSIST offset $off"
done
(( fail == ap0 )) && ok "VP_ASSIST v9 offsets pinned in C and mirrored in the model"

# =====================================================================
# A''. HYPERCALL page stub bytes (WP3) -- canonical opcodes, model <-> C
# =====================================================================
as0=$fail
# hv-msr-shape.patch builds the stub; the opcodes must be canonical.
grep -qF 'vmcall[3]  = { 0x0F, 0x01, 0xC1 }' "$MSRSHAPE" \
    || err "hv-msr-shape.patch: Intel hypercall opcode is not canonical VMCALL (0F 01 C1)"
grep -qF 'vmmcall[3] = { 0x0F, 0x01, 0xD9 }' "$MSRSHAPE" \
    || err "hv-msr-shape.patch: AMD hypercall opcode is not canonical VMMCALL (0F 01 D9)"
grep -qF '0xC3; /* retq */' "$MSRSHAPE" \
    || err "hv-msr-shape.patch: hypercall stub does not terminate with RETQ (0xC3)"
grep -qF '0x0F, 0x01, 0xC1' "$MODEL" \
    || err "hv-vbs-model.py: missing canonical VMCALL opcode"
(( fail == as0 )) && ok "WP3 hypercall stub opcodes canonical (VMCALL/VMMCALL/RETQ) in C and model"

# =====================================================================
# B. KNOB 1:1 -- module-17-written params are all registered
# =====================================================================
b0=$fail
opts_line="$(grep -E '^options kvm ' "$MOD17" | head -n1)"
[[ -n "$opts_line" ]] || err "modules/17: no 'options kvm ...' modprobe line found"

written="$(printf '%s\n' "$opts_line" | grep -oE 'stealthvm_hv_[a-z0-9_]+=' | sed 's/=$//' | sort -u)"
registered="$(grep -rhoE 'module_param_named\(stealthvm_hv_[a-z0-9_]+' "$KDIR"/*.patch \
              | sed 's/module_param_named(//' | sort -u)"

orphans=""
while IFS= read -r p; do
    [[ -n "$p" ]] || continue
    printf '%s\n' "$registered" | grep -qx -- "$p" || orphans="$orphans $p"
done <<EOF
$written
EOF
if [[ -n "$orphans" ]]; then
    err "modules/17 writes unregistered kvm param(s):$orphans"
else
    ok "knob 1:1: every stealthvm_hv_* param module 17 writes is registered by a patch"
fi

# The two R23 knobs end to end.
for knob in vp_assist_full guest_os_id_vendor_check; do
    grep -q "module_param_named(stealthvm_hv_${knob}," "$PERSONA" \
        || err "hv-persona-full.patch does not register stealthvm_hv_${knob}"
    grep -q "stealthvm_hv_${knob}=\${${knob}}" "$MOD17" \
        || err "modules/17 does not emit stealthvm_hv_${knob} on the modprobe line"
done
grep -q 'STEALTHVM_HV_VP_ASSIST_FULL' "$CONF" \
    || err "stealthvm.conf.example lacks STEALTHVM_HV_VP_ASSIST_FULL"
grep -q 'STEALTHVM_HV_GUEST_OS_ID_VENDOR_CHECK' "$CONF" \
    || err "stealthvm.conf.example lacks STEALTHVM_HV_GUEST_OS_ID_VENDOR_CHECK"
(( fail == b0 )) && ok "R23 knobs vp_assist_full + guest_os_id_vendor_check wired conf->m17->param"

# =====================================================================
# C. MODEL (truth tables)
# =====================================================================
PY=""
skipped=0
for cand in python python3; do
    command -v "$cand" >/dev/null 2>&1 && { PY="$cand"; break; }
done
if [[ -n "$PY" ]]; then
    echo ""
    if "$PY" -I "$MODEL"; then
        ok "behavioural model (hv-vbs-model.py) passed"
    else
        err "behavioural model (hv-vbs-model.py) reported a mismatch"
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
    ok "R23 Hyper-V VBS profile gate PASS (static + model; kvm.ko build/boot NOT exercised)"
    exit 0
fi
printf 'FAIL: %d check(s) failed\n' "$fail" >&2
exit 1

