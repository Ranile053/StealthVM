#!/usr/bin/env bash
# tests/check-intel-debugctl-fidelity.sh -- StealthVM R23 Intel VMX IA32_DEBUGCTL
# (0x1D9) read-back fidelity gate.
#
# Pins the gated Intel-side DEBUGCTL fidelity work end to end at the static +
# source + model level (no kernel build / module load / VM boot is possible in
# this environment -- that boundary is stated in the report):
#
#   W. WIRING   intel-debugctl-fidelity.patch is listed in the module 08
#               priority array AND the patches/kvm/README apply order; module 08
#               has the kvm_intel modprobe.d writer and writes 'options kvm_intel
#               debugctl_fidelity=1'; stealthvm.conf.example carries
#               STEALTHVM_INTEL_DEBUGCTL_FIDELITY; the patch registers
#               module_param_named(debugctl_fidelity,...) + DESC and keeps the
#               knob file-static (no EXPORT, no stealthvm_params.c/header symbol).
#   C. CONTRACT the fragment sets ONLY that one kvm_intel key, in its own
#               distinct file -> cannot perturb another fragment's merge order.
#   O. ORDER    module 08 prunes pre-gate, invalidates before the build, and
#               writes only after build && install succeed; writer fail-closed.
#   A. APPLY    against a PRISTINE linux-6.6 tree the patch applies with the
#               project's tool/flags (patch -p1 -F3 -N).
#   L. LOGIC    the applied vmx.c/vmx.h/nested.c/pmu_intel.c encode: the per-vCPU
#               shadow, the gated read/write helpers (gate-off == upstream
#               vmcs_read64/vmcs_write64), the set_msr fidelity branch (BTF|LBR
#               accepted, other reserved -> #GP, hw-subset only), the reset seed,
#               and the nested + pmu LBR-freeze routing. AMD/x86 core untouched.
#   M. MODEL    tests/intel-debugctl-fidelity-model.py passes AND the C model
#               tests/intel-debugctl-fidelity-model.c compiles and passes.
#
# NOT verified here (needs a real kvm-intel.ko + VM boot): that a compiled module
# injects the architectural #GP the guest IDT takes, that in-guest RDMSR(0x1D9)
# observes the shadow, that real LBR records still flow, or that sysfs exposes
# /sys/module/kvm_intel/parameters/debugctl_fidelity.
#
# Exit: 0 pass | 1 fail | 2 setup error | 77 prerequisite (no pristine tree, C
#       compiler or python, so a tier did not run).
#
# Tree resolution (first match wins):
#   $1  $STEALTHVM_PRISTINE_LINUX  $KVM_TREE  .cache/linux-6.6  reference/linux

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
KDIR="${REPO_ROOT}/patches/kvm"
PATCH="${KDIR}/intel-debugctl-fidelity.patch"
MOD08="${REPO_ROOT}/modules/08-kvm-patch.sh"
README="${KDIR}/README.md"
CONF="${REPO_ROOT}/stealthvm.conf.example"
PYMODEL="${SCRIPT_DIR}/intel-debugctl-fidelity-model.py"
CMODEL="${SCRIPT_DIR}/intel-debugctl-fidelity-model.c"
VMX_C="arch/x86/kvm/vmx/vmx.c"
VMX_H="arch/x86/kvm/vmx/vmx.h"
NESTED_C="arch/x86/kvm/vmx/nested.c"
PMU_C="arch/x86/kvm/vmx/pmu_intel.c"
HDR="${REPO_ROOT}/include/linux/stealthvm-params.h"

fail=0
err() { printf 'FAIL: %s\n' "$*" >&2; fail=$(( fail + 1 )); }
ok()  { printf 'ok  : %s\n' "$*"; }

command -v patch >/dev/null 2>&1 || { printf 'FAIL: patch(1) not found\n' >&2; exit 2; }
for f in "$PATCH" "$MOD08" "$README" "$CONF" "$PYMODEL" "$CMODEL"; do
    [[ -r "$f" ]] || { printf 'FAIL: missing %s\n' "$f" >&2; exit 2; }
done

echo ""
echo "R23 Intel VMX IA32_DEBUGCTL (0x1D9) read-back fidelity gate"
echo ""

# =====================================================================
# W. WIRING -- pure static, never skips
# =====================================================================
w0=$fail
grep -q 'patches/kvm/intel-debugctl-fidelity.patch' "$MOD08" \
    || err "modules/08 priority array does not list intel-debugctl-fidelity.patch"
grep -q 'write_intel_debugctl_modprobe' "$MOD08" \
    || err "modules/08 lacks write_intel_debugctl_modprobe (modprobe.d activation)"
grep -q 'options kvm_intel debugctl_fidelity=1' "$MOD08" \
    || err "modules/08 does not write 'options kvm_intel debugctl_fidelity=1'"
grep -q 'intel-debugctl-fidelity' "$README" \
    || err "patches/kvm/README.md does not mention intel-debugctl-fidelity"
grep -q 'STEALTHVM_INTEL_DEBUGCTL_FIDELITY' "$CONF" \
    || err "stealthvm.conf.example lacks the STEALTHVM_INTEL_DEBUGCTL_FIDELITY knob"
grep -q '^+module_param_named(debugctl_fidelity, stealthvm_vmx_debugctl_fidelity,' "$PATCH" \
    || err "patch does not register module_param_named(debugctl_fidelity, stealthvm_vmx_debugctl_fidelity, ...)"
grep -q '^+MODULE_PARM_DESC(debugctl_fidelity,' "$PATCH" \
    || err "patch does not add MODULE_PARM_DESC(debugctl_fidelity, ...)"
grep -q '^+static bool stealthvm_vmx_debugctl_fidelity;' "$PATCH" \
    || err "patch does not keep stealthvm_vmx_debugctl_fidelity file-static"
if grep -Eq 'EXPORT_SYMBOL.*stealthvm_vmx_debugctl_fidelity' "$PATCH"; then
    err "patch EXPORT_SYMBOLs the knob (must stay file-static, single-TU)"
fi
# single source of truth: the knob must NOT leak into the shared header. Only its
# code counts: a comment there names the knob as an example of the naming policy.
[[ -r "$HDR" ]] || err "missing $HDR"
if awk '{ gsub(/\/\*([^*]|\*+[^*\/])*\*+\//, ""); print }' RS='\001' "$HDR" | grep -q 'debugctl'; then
    err "include/linux/stealthvm-params.h references debugctl (knob must stay kvm_intel-local)"
fi
# AMD/core must be untouched by THIS patch
if grep -Eq '^\+\+\+ b/arch/x86/kvm/(svm/|x86\.c|stealthvm_params\.c)' "$PATCH"; then
    err "patch touches AMD/core files (must be Intel vmx/* only)"
fi
(( fail == w0 )) && ok "wiring: priority array, kvm_intel modprobe.d, README, conf, file-static param + DESC, header clean, AMD/core untouched"

# =====================================================================
# C. CONTRACT -- fragment sets ONLY the one key, in its own file.
# =====================================================================
c0=$fail
opt_line="$(grep -E '^options kvm_intel ' "$MOD08" | grep 'debugctl_fidelity' || true)"
[[ "$(printf '%s\n' "$opt_line" | sed 's/[[:space:]]*$//')" \
   == 'options kvm_intel debugctl_fidelity=1' ]] \
    || err "the Intel fragment options line must be exactly 'options kvm_intel debugctl_fidelity=1' (got: ${opt_line:-<none>})"
for key in enable_lbrv nested ept vpid emulate_invalid_guest_state \
           stealthvm_hide_ds_without_lbr stealthvm_pmu_fixed_counters; do
    if printf '%s\n' "$opt_line" | grep -qw "$key"; then
        err "Intel fragment also sets '$key' -- would perturb another fragment's merge order"
    fi
done
grep -q '/etc/modprobe.d/kvm-stealthvm-intel-debugctl.conf' "$MOD08" \
    || err "modules/08 does not use the distinct /etc/modprobe.d/kvm-stealthvm-intel-debugctl.conf"
for other in kvm-stealthvm.conf kvm-stealthvm-cpuid16.conf kvm-stealthvm-vmcall.conf \
             kvm-stealthvm-svm-msr.conf kvm-stealthvm-feature-control.conf kvm-stealthvm-r5.conf; do
    if grep -q "INTEL_DEBUGCTL_MODPROBE_CONF=\"/etc/modprobe.d/${other}\"" "$MOD08"; then
        err "Intel fragment reuses an existing fragment file ($other)"
    fi
done
(( fail == c0 )) && ok "contract: own file, one kvm_intel key only, no shared key -> no merge-order impact"

# =====================================================================
# O. ORDER -- prune pre-gate, remove before build, write after install.
# =====================================================================
o0=$fail
main_body="$(awk '/^main\(\) \{/{on=1} on{print} on&&/^}/{exit}' "$MOD08")"
line_in_main() { grep -nF "$1" <<<"$main_body" | head -1 | cut -d: -f1 || true; }
prune_ln="$(line_in_main 'prune_intel_debugctl_modprobe')"
prereq_ln="$(line_in_main 'check_prerequisites')"
remove_ln="$(line_in_main 'remove_intel_debugctl_modprobe')"
build_ln="$(line_in_main 'build_kvm_module || die')"
install_ln="$(line_in_main 'install_and_reload')"
write_ln="$(line_in_main 'write_intel_debugctl_modprobe')"
[[ -n "$prune_ln" && -n "$prereq_ln" ]] && (( prune_ln < prereq_ln )) \
    || err "main() must call prune_intel_debugctl_modprobe before check_prerequisites"
[[ -n "$remove_ln" && -n "$build_ln" ]] && (( remove_ln < build_ln )) \
    || err "main() must remove the Intel fragment before build_kvm_module"
[[ -n "$write_ln" && -n "$install_ln" && -n "$build_ln" ]] \
    && (( write_ln > install_ln && install_ln > build_ln )) \
    || err "main() must write the Intel fragment only after build && install succeed"
writer_body="$(awk '/^write_intel_debugctl_modprobe\(\) \{/{on=1} on{print} on&&/^}/{exit}' "$MOD08")"
grep -q '\[\[ "\${STEALTHVM_INTEL_DEBUGCTL_FIDELITY:-true}" == "true" \]\] || return 0' <<<"$writer_body" \
    || err "write_intel_debugctl_modprobe must return early when STEALTHVM_INTEL_DEBUGCTL_FIDELITY!=true"
grep -q 'intel_debugctl_param_supported' <<<"$writer_body" \
    || err "write_intel_debugctl_modprobe must refuse a kvm_intel.ko without the param"
probe_body="$(awk '/^intel_debugctl_param_supported\(\) \{/{on=1} on{print} on&&/^}/{exit}' "$MOD08")"
grep -q "modinfo -k \"\$KERNEL_VERSION\" -F parm kvm_intel" <<<"$probe_body" \
    || err "intel_debugctl_param_supported must probe kvm_intel (not kvm / kvm_amd)"
grep -q "grep -q '\^debugctl_fidelity:'" <<<"$probe_body" \
    || err "intel_debugctl_param_supported must require the debugctl_fidelity param"
(( fail == o0 )) && ok "order: pre-gate prune, invalidate-before-build, write only after build && install; writer fail-closed"

# =====================================================================
# Resolve a pristine Linux tree for the APPLY / LOGIC sections.
# =====================================================================
TREE="${1:-${STEALTHVM_PRISTINE_LINUX:-${KVM_TREE:-}}}"
if [[ -z "$TREE" ]]; then
    for cand in "${REPO_ROOT}/.cache/linux-6.6" "${REPO_ROOT}/reference/linux"; do
        [[ -r "${cand}/${VMX_C}" ]] && { TREE="$cand"; break; }
    done
fi
if [[ -z "$TREE" || ! -r "${TREE}/${VMX_C}" ]]; then
    cat >&2 <<EOF
SKIP: apply/logic sections could NOT verify -- no pristine Linux tree with
      ${VMX_C}. Provide \$1, STEALTHVM_PRISTINE_LINUX=/path, KVM_TREE=/path,
      .cache/linux-6.6 or reference/linux. (exit 77 = prerequisite, NOT a pass.)
EOF
    # still run the models below before exiting on prerequisite
    PY=""
    for cand in python python3; do command -v "$cand" >/dev/null 2>&1 && { PY="$cand"; break; }; done
    [[ -n "$PY" ]] && { "$PY" -I "$PYMODEL" >/dev/null 2>&1 && ok "python model passed (tree-independent)" || err "python model failed"; }
    (( fail > 0 )) && exit 1
    exit 77
fi
printf '  tree  : %s\n' "$TREE"
echo ""

WORK="$(mktemp -d "${TMPDIR:-/tmp}/intel-dbgctl.XXXXXX")"
trap 'rm -rf -- "$WORK"' EXIT

# =====================================================================
# A. APPLY against pristine (patch -p1 -F3 -N)
# =====================================================================
a0=$fail
d="$WORK/tree"
mkdir -p "$d"
for rel in "$VMX_C" "$VMX_H" "$NESTED_C" "$PMU_C"; do
    mkdir -p "$d/$(dirname "$rel")"
    [[ -r "$TREE/$rel" ]] || { err "pristine $rel not found under $TREE"; }
    cp -- "$TREE/$rel" "$d/$rel"
done
applied=0
if patch -p1 -F3 -N -d "$d" --dry-run <"$PATCH" >/dev/null 2>&1; then
    if patch -p1 -F3 -N -d "$d" --silent <"$PATCH" >/dev/null 2>&1; then
        applied=1; ok "intel-debugctl-fidelity.patch applies against pristine (patch -F3 -N)"
    else
        err "intel-debugctl-fidelity.patch failed to apply (real) against pristine"
    fi
else
    err "intel-debugctl-fidelity.patch dry-run FAILED against pristine"
fi

# =====================================================================
# L. LOGIC -- the applied sources encode the contract.
# =====================================================================
if (( applied == 1 )); then
    l0=$fail
    vc="$d/$VMX_C"; vh="$d/$VMX_H"; nc="$d/$NESTED_C"; pc="$d/$PMU_C"

    # shadow field + knob + helpers present
    grep -q 'u64 stealthvm_debugctl_shadow;' "$vh" \
        || err "applied vmx.h lacks the per-vCPU stealthvm_debugctl_shadow field"
    grep -q 'void vmx_guest_debugctl_write(struct kvm_vcpu \*vcpu, u64 val);' "$vh" \
        || err "applied vmx.h lacks the vmx_guest_debugctl_write prototype"
    grep -q 'u64 vmx_guest_debugctl_read(struct kvm_vcpu \*vcpu);' "$vh" \
        || err "applied vmx.h lacks the vmx_guest_debugctl_read prototype"
    grep -q 'static bool stealthvm_vmx_debugctl_fidelity;' "$vc" \
        || err "applied vmx.c lacks file-static stealthvm_vmx_debugctl_fidelity"
    grep -q 'static u64 vmx_debugctl_shadow_only_bits(struct kvm_vcpu \*vcpu)' "$vc" \
        || err "applied vmx.c lacks vmx_debugctl_shadow_only_bits()"

    # write helper: gate-off byte-for-byte upstream; gate-on shadow + hw subset
    wr="$(awk '/^void vmx_guest_debugctl_write\(/{g=1} g{print} g&&/^}/{exit}' "$vc")"
    [[ "$wr" == *"if (!stealthvm_vmx_debugctl_fidelity) {"*"vmcs_write64(GUEST_IA32_DEBUGCTL, val);"* ]] \
        || err "write helper gate-off path is not the upstream vmcs_write64(GUEST_IA32_DEBUGCTL, val)"
    [[ "$wr" == *"to_vmx(vcpu)->stealthvm_debugctl_shadow = val;"* ]] \
        || err "write helper does not store the guest-visible shadow"
    [[ "$wr" == *"val & ~vmx_debugctl_shadow_only_bits(vcpu)"* ]] \
        || err "write helper does not mask the VMCS to the hw-supported subset"

    # read helper: gate-off upstream vmcs_read64; gate-on shadow
    rd="$(awk '/^u64 vmx_guest_debugctl_read\(/{g=1} g{print} g&&/^}/{exit}' "$vc")"
    [[ "$rd" == *"if (!stealthvm_vmx_debugctl_fidelity)"*"return vmcs_read64(GUEST_IA32_DEBUGCTL);"* ]] \
        || err "read helper gate-off path is not the upstream vmcs_read64(GUEST_IA32_DEBUGCTL)"
    [[ "$rd" == *"return to_vmx(vcpu)->stealthvm_debugctl_shadow;"* ]] \
        || err "read helper gate-on path does not return the shadow"

    # shadow-only bits: always BTF; LBR/FREEZE only when NOT genuinely enabled
    so="$(awk '/^static u64 vmx_debugctl_shadow_only_bits\(/{g=1} g{print} g&&/^}/{exit}' "$vc")"
    [[ "$so" == *"u64 bits = DEBUGCTLMSR_BTF;"* ]] \
        || err "shadow_only_bits does not always exclude BTF from hardware"
    [[ "$so" == *"PMU_CAP_LBR_FMT"*"intel_pmu_lbr_is_enabled(vcpu)"*"DEBUGCTLMSR_LBR | DEBUGCTLMSR_FREEZE_LBRS_ON_PMI"* ]] \
        || err "shadow_only_bits does not gate LBR-to-hardware on genuine LBR support"

    # get_msr returns the guest-visible value
    grep -q 'msr_info->data = vmx_guest_debugctl_read(vcpu);' "$vc" \
        || err "applied vmx_get_msr does not return vmx_guest_debugctl_read(vcpu)"

    # set_msr fidelity branch
    sm="$(awk '/case MSR_IA32_DEBUGCTLMSR: \{/{g=1} g{print} g&&/^\tcase MSR_IA32_BNDCFGS:/{exit}' "$vc")"
    [[ "$sm" == *"if (stealthvm_vmx_debugctl_fidelity) {"* ]] \
        || err "applied vmx_set_msr lacks the gated fidelity branch"
    [[ "$sm" == *"if (invalid & ~(DEBUGCTLMSR_BTF | DEBUGCTLMSR_LBR))"*"return 1;"* ]] \
        || err "fidelity write does not #GP on reserved bits OTHER than BTF|LBR"
    [[ "$sm" == *"vmx_guest_debugctl_write(vcpu, data);"* ]] \
        || err "fidelity write does not go through vmx_guest_debugctl_write()"
    [[ "$sm" == *"kvm_pr_unimpl_wrmsr(vcpu, msr_index, data);"* ]] \
        || err "applied vmx_set_msr lost the upstream (gate-off) DEBUGCTL tail"
    # the fidelity branch must NOT itself clear BTF|LBR from the guest value (that
    # would defeat the shadow round-trip); the coarse clear stays in the OFF tail.
    fidbranch="$(awk '/if \(stealthvm_vmx_debugctl_fidelity\) \{/{g=1} g{print} g&&/return 0;/{exit}' <<<"$sm")"
    if grep -q 'data &= ~(DEBUGCTLMSR_BTF' <<<"$fidbranch"; then
        err "fidelity branch clears BTF|LBR from the guest-visible value (breaks read-back)"
    fi

    # reset seed through the helper
    grep -q 'vmx_guest_debugctl_write(&vmx->vcpu, 0);' "$vc" \
        || err "applied init_vmcs does not seed the shadow via vmx_guest_debugctl_write(&vmx->vcpu, 0)"

    # nested routing (4 helper call sites) + pmu freeze routing (2)
    n_nested="$(grep -c 'vmx_guest_debugctl_\(write\|read\)(vcpu' "$nc" || true)"
    (( n_nested == 4 )) || err "applied nested.c should route 4 DEBUGCTL sites through the helpers (got $n_nested)"
    grep -q 'vmx->nested.pre_vmenter_debugctl = vmx_guest_debugctl_read(vcpu);' "$nc" \
        || err "applied nested.c pre_vmenter save does not use the read helper"
    grep -q 'u64 data = vmx_guest_debugctl_read(vcpu);' "$pc" \
        || err "applied pmu_intel.c legacy LBR-freeze does not read via the helper"
    grep -q 'vmx_guest_debugctl_write(vcpu, data);' "$pc" \
        || err "applied pmu_intel.c legacy LBR-freeze does not write via the helper"
    # LBR passthrough management must keep reading the REAL VMCS (not the shadow)
    grep -q 'if (vmcs_read64(GUEST_IA32_DEBUGCTL) & DEBUGCTLMSR_LBR)' "$pc" \
        || err "applied pmu_intel.c LBR passthrough no longer reads the real VMCS DEBUGCTL"

    (( fail == l0 )) && ok "applied vmx.c/vmx.h/nested.c/pmu_intel.c encode shadow + gated helpers + set_msr + reset + nested/pmu routing (gate-off == upstream)"
fi

# =====================================================================
# M. MODEL (python + compiled C)
# =====================================================================
echo ""
PY=""
skipped=""
for cand in python python3; do command -v "$cand" >/dev/null 2>&1 && { PY="$cand"; break; }; done
if [[ -n "$PY" ]]; then
    if "$PY" -I "$PYMODEL"; then ok "python behavioural model passed"; else err "python model reported a mismatch"; fi
else
    skipped="python model"
    printf 'note: python not found -- skipped python model\n'
fi
CC=""
for cand in cc gcc clang; do command -v "$cand" >/dev/null 2>&1 && { CC="$cand"; break; }; done
if [[ -n "$CC" ]]; then
    if "$CC" -std=c11 -Wall -Wextra -O2 -o "$WORK/cmodel" "$CMODEL" >/dev/null 2>&1 && "$WORK/cmodel" >/dev/null 2>&1; then
        ok "C model compiled (-Wall -Wextra) and passed"
    else
        err "C model (intel-debugctl-fidelity-model.c) failed to compile or run"
    fi
else
    skipped="${skipped:+$skipped, }C model"
    printf 'note: no C compiler -- skipped C model\n'
fi

echo ""
if (( fail == 0 )) && [[ -n "$skipped" ]]; then
    printf 'SKIP: not run: %s (exit 77 = not verified, NOT a pass)\n' "$skipped" >&2
    exit 77
fi
if (( fail == 0 )); then
    ok "R23 Intel DEBUGCTL fidelity gate PASS (static + source + model; kvm build/boot NOT exercised)"
    exit 0
fi
printf 'FAIL: R23 Intel DEBUGCTL fidelity gate: %d issue(s)\n' "$fail" >&2
exit 1
