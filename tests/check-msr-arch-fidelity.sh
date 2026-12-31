#!/usr/bin/env bash
# tests/check-msr-arch-fidelity.sh -- StealthVM R23 architectural-MSR fidelity gate.
#
# Pins the R23 "architectural MSR state consistency" work end to end at the
# static + source + model level (no kernel build / module load / VM boot is
# possible in this environment -- that boundary is stated in the report):
#
#   W. WIRING (SVM)   svm-msr-fidelity.patch is listed in the module 08 priority
#                     array AND the patches/kvm/README apply order; module 08 has
#                     the kvm_amd modprobe.d writer and writes 'options kvm_amd
#                     vm_cr_fidelity=1 debugctl_fidelity=1'; stealthvm.conf.example
#                     carries STEALTHVM_SVM_MSR_FIDELITY; the patch registers both
#                     module_param_named + DESCs and keeps them file-static.
#   C. CONTRACT (SVM) the fragment sets ONLY those two kvm_amd keys, in its own
#                     distinct file -> cannot perturb another fragment's merge.
#   O. ORDER (SVM)    module 08 prunes pre-gate, invalidates before the build, and
#                     writes only after build && install succeed; writer refuses
#                     when off or when the kvm_amd.ko lacks the params.
#   R. REMOVAL (0x3B) tsc-adjust-multisocket.patch is gone (dead + unsound): not a
#                     file, not in the priority array, not in the README apply
#                     order (REMOVED note only), no live knob in conf, no producer
#                     left in modules 16/21.
#   P. PERF (0x3A)    perf-msrs-gp-shaping.patch no longer carries the dead,
#                     non-compiling MSR_IA32_FEATURE_CONTROL case (it referenced a
#                     field that does not exist and was unreachable on Intel).
#   S. STIMER         hv-msr-shape.patch no longer swallows STIMER COUNT writes:
#                     the applied hyperv.c COUNT case reaches stimer_set_count()
#                     with no stealthvm_hv_vpindex()/data= rewrite before it.
#   H. HONESTY        R23 follow-up C WIRED the two formerly-dormant knobs
#                     (vp_assist_full, guest_os_id_vendor_check): hv-persona-full
#                     .patch gives both helpers a live call site, their
#                     MODULE_PARM_DESCs describe real behaviour (no stale
#                     RESERVED/NO-OP claim), and module 17 + conf say the same.
#   A. APPLY / L. LOGIC
#                     against a PRISTINE tree, svm-msr-fidelity.patch applies with
#                     the project's tool/flags (patch -p1 -F3 -N) and the applied
#                     svm.c/svm.h encode the VM_CR + DEBUGCTL contracts; perf and
#                     hv-msr-shape apply and the applied x86.c/hyperv.c carry the
#                     removal + STIMER fix.
#   M. MODEL          tests/msr-arch-fidelity-model.py (truth tables for 0x3A /
#                     0x3B / 0x1D9 / 0xC0000082 / 0xC0010114 / HV-hidden / STIMER)
#                     passes.
#
# NOT verified here (needs real kernel build + VM boot): that a compiled kvm.ko /
# kvm_amd.ko injects the architectural #GP a guest IDT takes, that in-guest RDTSC
# observes the modelled offset, or that sysfs actually exposes the new params.
#
# Exit: 0 pass | 1 fail | 2 setup error | 77 missing tree, Python or model.
#
# Tree resolution (first match wins):
#   $1  $STEALTHVM_PRISTINE_LINUX  $KVM_TREE  .cache/linux-7.3.11  reference/linux

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
KDIR="${REPO_ROOT}/patches/kvm"
SVM_PATCH="${KDIR}/svm-msr-fidelity.patch"
PERF_PATCH="${KDIR}/perf-msrs-gp-shaping.patch"
HV_PATCH="${KDIR}/hv-msr-shape.patch"
PERSONA_PATCH="${KDIR}/hv-persona-full.patch"
TSC_PATCH="${KDIR}/tsc-adjust-multisocket.patch"
MOD08="${REPO_ROOT}/modules/08-kvm-patch.sh"
MOD16="${REPO_ROOT}/modules/16-timing-hardening.sh"
MOD17="${REPO_ROOT}/modules/17-hv-msr-hardening.sh"
MOD21="${REPO_ROOT}/modules/21-preempt-timer-latency.sh"
README="${KDIR}/README.md"
CONF="${REPO_ROOT}/stealthvm.conf.example"
MODEL="${SCRIPT_DIR}/msr-arch-fidelity-model.py"
SVM_C="arch/x86/kvm/svm/svm.c"
SVM_H="arch/x86/kvm/svm/svm.h"
X86_C="arch/x86/kvm/x86.c"
X86_H="arch/x86/kvm/x86.h"
HV_C="arch/x86/kvm/hyperv.c"
TRACE_H="arch/x86/kvm/trace.h"
KCONFIG="arch/x86/kvm/Kconfig"

fail=0
err() { printf 'FAIL: %s\n' "$*" >&2; fail=$(( fail + 1 )); }
ok()  { printf 'ok  : %s\n' "$*"; }

command -v patch >/dev/null 2>&1 || { printf 'FAIL: patch(1) not found\n' >&2; exit 2; }
for f in "$SVM_PATCH" "$PERF_PATCH" "$HV_PATCH" "$PERSONA_PATCH" \
         "$MOD08" "$MOD16" "$MOD17" "$MOD21" "$README" "$CONF"; do
    [[ -r "$f" ]] || { printf 'FAIL: missing %s\n' "$f" >&2; exit 2; }
done

echo ""
echo "R23 architectural-MSR fidelity gate (0x3A/0x3B/0x1D9/0xC0000082/0xC0010114 + HV)"
echo ""

# =====================================================================
# W. WIRING (SVM VM_CR + DEBUGCTL)  -- pure static, never skips
# =====================================================================
w0=$fail
grep -q 'patches/kvm/svm-msr-fidelity.patch' "$MOD08" \
    || err "modules/08 priority array does not list svm-msr-fidelity.patch"
grep -q 'write_svm_msr_fidelity_modprobe' "$MOD08" \
    || err "modules/08 lacks write_svm_msr_fidelity_modprobe (modprobe.d activation)"
grep -q 'options kvm_amd vm_cr_fidelity=1 debugctl_fidelity=1' "$MOD08" \
    || err "modules/08 does not write 'options kvm_amd vm_cr_fidelity=1 debugctl_fidelity=1'"
grep -q 'svm-msr-fidelity' "$README" \
    || err "patches/kvm/README.md does not mention svm-msr-fidelity"
grep -q 'STEALTHVM_SVM_MSR_FIDELITY' "$CONF" \
    || err "stealthvm.conf.example lacks the STEALTHVM_SVM_MSR_FIDELITY knob"
grep -q '^+module_param_named(vm_cr_fidelity, stealthvm_vm_cr_fidelity,' "$SVM_PATCH" \
    || err "patch does not register module_param_named(vm_cr_fidelity, ...)"
grep -q '^+module_param_named(debugctl_fidelity, stealthvm_debugctl_fidelity,' "$SVM_PATCH" \
    || err "patch does not register module_param_named(debugctl_fidelity, ...)"
grep -q '^+MODULE_PARM_DESC(vm_cr_fidelity,' "$SVM_PATCH" \
    || err "patch does not add MODULE_PARM_DESC(vm_cr_fidelity, ...)"
grep -q '^+MODULE_PARM_DESC(debugctl_fidelity,' "$SVM_PATCH" \
    || err "patch does not add MODULE_PARM_DESC(debugctl_fidelity, ...)"
grep -q '^+static bool stealthvm_vm_cr_fidelity;' "$SVM_PATCH" \
    || err "patch does not keep stealthvm_vm_cr_fidelity file-static"
grep -q '^+static bool stealthvm_debugctl_fidelity;' "$SVM_PATCH" \
    || err "patch does not keep stealthvm_debugctl_fidelity file-static"
if grep -Eq 'EXPORT_SYMBOL.*stealthvm_(vm_cr|debugctl)_fidelity' "$SVM_PATCH"; then
    err "patch EXPORT_SYMBOLs a fidelity knob (must stay file-static, single-TU)"
fi
(( fail == w0 )) && ok "wiring: priority array, kvm_amd modprobe.d, README, conf, file-static params + DESCs"

# =====================================================================
# C. CONTRACT -- fragment sets ONLY the two keys, in its own file.
# =====================================================================
c0=$fail
opt_line="$(grep -E '^options kvm_amd ' "$MOD08" | grep 'vm_cr_fidelity' || true)"
[[ "$(printf '%s\n' "$opt_line" | sed 's/[[:space:]]*$//')" \
   == 'options kvm_amd vm_cr_fidelity=1 debugctl_fidelity=1' ]] \
    || err "the SVM fragment options line must be exactly 'options kvm_amd vm_cr_fidelity=1 debugctl_fidelity=1' (got: ${opt_line:-<none>})"
# Must not co-set a key owned by another fragment (merge-order safety).
for key in ignore_msrs report_ignored_msrs cpuid_timing_passthrough \
           stealthvm_vmcall_fallback_ud stealthvm_rdtsc nested enable_lbrv; do
    if printf '%s\n' "$opt_line" | grep -qw "$key"; then
        err "SVM fragment also sets '$key' -- would perturb another fragment's merge order"
    fi
done
grep -q '/etc/modprobe.d/kvm-stealthvm-svm-msr.conf' "$MOD08" \
    || err "modules/08 does not use the distinct /etc/modprobe.d/kvm-stealthvm-svm-msr.conf"
for other in kvm-stealthvm.conf kvm-stealthvm-cpuid16.conf kvm-stealthvm-vmcall.conf; do
    if grep -q "SVM_MSR_FIDELITY_MODPROBE_CONF=\"/etc/modprobe.d/${other}\"" "$MOD08"; then
        err "SVM fragment reuses an existing fragment file ($other)"
    fi
done
(( fail == c0 )) && ok "contract: own file, two kvm_amd keys only, no shared key -> no merge-order impact"

# =====================================================================
# O. ORDER -- prune pre-gate, remove before build, write after install.
# =====================================================================
o0=$fail
main_body="$(awk '/^main\(\) \{/{on=1} on{print} on&&/^}/{exit}' "$MOD08")"
line_in_main() { grep -nF "$1" <<<"$main_body" | head -1 | cut -d: -f1 || true; }
prune_ln="$(line_in_main 'prune_svm_msr_fidelity_modprobe')"
prereq_ln="$(line_in_main 'check_prerequisites')"
remove_ln="$(line_in_main 'remove_svm_msr_fidelity_modprobe')"
build_ln="$(line_in_main 'build_kvm_module || die')"
install_ln="$(line_in_main 'install_and_reload')"
write_ln="$(line_in_main 'write_svm_msr_fidelity_modprobe')"
[[ -n "$prune_ln" && -n "$prereq_ln" ]] && (( prune_ln < prereq_ln )) \
    || err "main() must call prune_svm_msr_fidelity_modprobe before check_prerequisites"
[[ -n "$remove_ln" && -n "$build_ln" ]] && (( remove_ln < build_ln )) \
    || err "main() must remove the SVM fragment before build_kvm_module"
[[ -n "$write_ln" && -n "$install_ln" && -n "$build_ln" ]] \
    && (( write_ln > install_ln && install_ln > build_ln )) \
    || err "main() must write the SVM fragment only after build && install succeed"
# writer refuses when the knob is off or the kvm_amd.ko lacks the params
writer_body="$(awk '/^write_svm_msr_fidelity_modprobe\(\) \{/{on=1} on{print} on&&/^}/{exit}' "$MOD08")"
grep -q '\[\[ "\${STEALTHVM_SVM_MSR_FIDELITY:-true}" == "true" \]\] || return 0' <<<"$writer_body" \
    || err "write_svm_msr_fidelity_modprobe must return early when STEALTHVM_SVM_MSR_FIDELITY!=true"
grep -q 'svm_msr_fidelity_param_supported' <<<"$writer_body" \
    || err "write_svm_msr_fidelity_modprobe must refuse a kvm_amd.ko without the params"
# param probe requires BOTH params present
probe_body="$(awk '/^svm_msr_fidelity_param_supported\(\) \{/{on=1} on{print} on&&/^}/{exit}' "$MOD08")"
grep -q "grep -q '\^vm_cr_fidelity:'" <<<"$probe_body" \
    && grep -q "grep -q '\^debugctl_fidelity:'" <<<"$probe_body" \
    || err "svm_msr_fidelity_param_supported must require BOTH vm_cr_fidelity and debugctl_fidelity"
(( fail == o0 )) && ok "order: pre-gate prune, invalidate-before-build, write only after build && install; writer fail-closed"

# =====================================================================
# R. REMOVAL (0x3B tsc-adjust-multisocket -- dead + unsound)
# =====================================================================
r0=$fail
[[ ! -e "$TSC_PATCH" ]] \
    || err "patches/kvm/tsc-adjust-multisocket.patch still exists (should be removed)"
# Not referenced as a live patch in the module 08 priority array.
if grep -q 'tsc-adjust-multisocket' "$MOD08"; then
    err "modules/08 still references tsc-adjust-multisocket"
fi
# README may mention it ONLY as a REMOVED note, never as an active apply step.
if grep -E 'tsc-adjust-multisocket' "$README" | grep -vqi 'removed'; then
    err "patches/kvm/README.md references tsc-adjust-multisocket outside a REMOVED note"
fi
# No live producer left in modules 16 / 21 (only removal-documenting comments).
if grep -nE '^[[:space:]]*(TSC_ADJUST_ENV_FILE|tsc_adjust_seed)' "$MOD16"; then
    err "modules/16 still has the dead tsc-adjust.env producer (code, not comment)"
fi
if grep -E 'tsc-adjust' "$MOD21" | grep -vq '#'; then
    err "modules/21 still references tsc-adjust outside a comment"
fi
# No LIVE conf knob (assignment); removal-documenting comments are allowed.
if grep -E '^[[:space:]]*(export[[:space:]]+)?STEALTHVM_TSC_ADJUST_(APPLY|MAX_SOCKETS)=' "$CONF"; then
    err "stealthvm.conf.example still defines a live STEALTHVM_TSC_ADJUST_* knob"
fi
(( fail == r0 )) && ok "removal: tsc-adjust-multisocket gone (file, array, README, modules 16/21, conf) -- documented"

# =====================================================================
# P. PERF (0x3A FEATURE_CONTROL dead-case removal)
# =====================================================================
p0=$fail
# The dead case referenced a non-existent field; it must be gone from the diff
# body (header prose that *explains* the removal is allowed).
if grep -E '^\+' "$PERF_PATCH" | grep -q 'MSR_IA32_FEATURE_CONTROL'; then
    err "perf patch still ADDS an MSR_IA32_FEATURE_CONTROL case (dead code)"
fi
if grep -E '^\+' "$PERF_PATCH" | grep -q 'vcpu->arch.msr_ia32_feature_control'; then
    err "perf patch still references the non-existent vcpu->arch.msr_ia32_feature_control field"
fi
(( fail == p0 )) && ok "perf(0x3A): dead/non-compiling FEATURE_CONTROL case removed from the diff body"

# =====================================================================
# S. STIMER (hv-msr-shape swallow removed) -- patch-body check
# =====================================================================
s0=$fail
# The removed bug set data=stealthvm_hv_vpindex(...) and broke before
# stimer_set_count(). That exact swallow must not be ADDED by the patch body.
if grep -E '^\+' "$HV_PATCH" | grep -q 'stealthvm_hv_vpindex(vcpu->kvm, vcpu->vcpu_idx)'; then
    err "hv-msr-shape.patch still ADDS the STIMER vpindex swallow"
fi
if grep -E '^\+' "$HV_PATCH" | grep -qE 'HV_X64_MSR_STIMER[0-9]_COUNT'; then
    err "hv-msr-shape.patch still ADDS a STIMER COUNT hunk (should fall through to upstream)"
fi
(( fail == s0 )) && ok "stimer: no STIMER-COUNT swallow hunk in hv-msr-shape.patch body"

# =====================================================================
# H. HONESTY (hv-persona-full WP1/WP2 knobs wired; no stale NO-OP claims)
# =====================================================================
h0=$fail
# R23 follow-up C wired both knobs; their MODULE_PARM_DESCs must now describe
# real behaviour and must NOT carry a stale RESERVED/NO-OP claim.
for knob in stealthvm_hv_vp_assist_full stealthvm_hv_guest_os_id_vendor_check; do
    desc="$(awk -v k="MODULE_PARM_DESC($knob," 'index($0,k){grab=1} grab{print} grab&&/\);/{exit}' "$PERSONA_PATCH")"
    if printf '%s\n' "$desc" | grep -Eqi 'no-?op|not wired|reserved'; then
        err "hv-persona-full.patch MODULE_PARM_DESC($knob) still claims RESERVED/NO-OP after wiring"
    fi
done
# vp_assist_full is WIRED: the fill helper is called from the VP_ASSIST_PAGE
# enable path, and guest_os_id_vendor_check from the GUEST_OS_ID write path.
grep -q 'stealthvm_hv_fill_vp_assist_page(vcpu, gfn_to_gpa(gfn))' "$PERSONA_PATCH" \
    || err "hv-persona-full.patch: vp_assist_full not wired (no stealthvm_hv_fill_vp_assist_page call site)"
grep -q '!stealthvm_hv_guest_os_id_vendor_match(vcpu)' "$PERSONA_PATCH" \
    || err "hv-persona-full.patch: guest_os_id_vendor_check not wired (no stealthvm_hv_guest_os_id_vendor_match call site)"
# module 17 must NOT still call these kernel params NO-OP.
if grep -q 'NO-OP kernel params' "$MOD17"; then
    err "modules/17 still describes vp_assist_full / guest_os_id_vendor_check as NO-OP kernel params"
fi
# conf carries both knobs, and must no longer claim they are "currently a NO-OP".
for knob in STEALTHVM_HV_VP_ASSIST_FULL STEALTHVM_HV_GUEST_OS_ID_VENDOR_CHECK; do
    grep -q "$knob" "$CONF" || err "stealthvm.conf.example lacks $knob"
done
if grep -q 'currently a NO-OP' "$CONF"; then
    err "stealthvm.conf.example still marks an HV profile knob as 'currently a NO-OP'"
fi
(( fail == h0 )) && ok "honesty: both HV knobs WIRED; patch descs/module 17/conf carry no stale NO-OP claim"

# =====================================================================
# Resolve a pristine Linux tree for the APPLY / LOGIC sections.
# =====================================================================
TREE="${1:-${STEALTHVM_PRISTINE_LINUX:-${KVM_TREE:-}}}"
if [[ -z "$TREE" ]]; then
    for cand in "${REPO_ROOT}/.cache/linux-7.3.11" "${REPO_ROOT}/reference/linux"; do
        [[ -r "${cand}/${SVM_C}" ]] && { TREE="$cand"; break; }
    done
fi
if [[ -z "$TREE" || ! -r "${TREE}/${SVM_C}" ]]; then
    cat >&2 <<EOF
SKIP: apply/logic sections could NOT verify -- no pristine Linux tree with
      ${SVM_C}. Provide \$1, STEALTHVM_PRISTINE_LINUX=/path, KVM_TREE=/path,
      .cache/linux-7.3.11 or reference/linux. (exit 77 = prerequisite, NOT a pass.)
EOF
    (( fail > 0 )) && exit 1
    exit 77
fi
printf '  tree  : %s\n' "$TREE"
echo ""

WORK="$(mktemp -d "${TMPDIR:-/tmp}/msr-fid.XXXXXX")"
trap 'rm -rf -- "$WORK"' EXIT

# apply_into <subdir> <patch> <rel-file...> : copy the rel files fresh, dry-run
# then really apply with the module-08 method (patch -p1 -F3 -N). Echoes the
# applied subtree path on success; non-zero (and err) on failure.
apply_into() {
    local sub="$1" patch="$2"; shift 2
    local d="$WORK/$sub" rel
    mkdir -p "$d"
    for rel in "$@"; do
        mkdir -p "$d/$(dirname "$rel")"
        [[ -r "$TREE/$rel" ]] || { err "pristine $rel not found under $TREE"; return 1; }
        cp -- "$TREE/$rel" "$d/$rel"
    done
    if patch -p1 -F3 -N -d "$d" --dry-run <"$patch" >/dev/null 2>&1; then
        patch -p1 -F3 -N -d "$d" --silent <"$patch" >/dev/null 2>&1 \
            || { err "$(basename "$patch") failed to apply (real) against pristine"; return 1; }
        printf '%s\n' "$d"
        return 0
    fi
    err "$(basename "$patch") dry-run FAILED against pristine ($*)"
    return 1
}

# ---------------------------------------------------------------------
# A/L. SVM VM_CR + DEBUGCTL
# ---------------------------------------------------------------------
a0=$fail
if SVMDIR="$(apply_into svm "$SVM_PATCH" "$SVM_C" "$SVM_H")"; then
    ok "svm-msr-fidelity.patch applies against pristine (patch -F3 -N)"
    sc="$SVMDIR/$SVM_C"; sh="$SVMDIR/$SVM_H"
    # struct + params present
    grep -q 'u64 stealthvm_dbgctl_shadow;' "$sh" \
        || err "applied svm.h lacks the per-vCPU stealthvm_dbgctl_shadow field"
    grep -q 'static bool stealthvm_vm_cr_fidelity;' "$sc" \
        || err "applied svm.c lacks file-static stealthvm_vm_cr_fidelity"
    grep -q 'static bool stealthvm_debugctl_fidelity;' "$sc" \
        || err "applied svm.c lacks file-static stealthvm_debugctl_fidelity"

    # DEBUGCTL read: shadow returned only when fidelity && !lbrv.
    dbg_get="$(awk '/case MSR_IA32_DEBUGCTLMSR:/{n++} n==1{print} n==1&&/save\.dbgctl;/{exit}' "$sc")"
    [[ "$dbg_get" == *"if (stealthvm_debugctl_fidelity && !lbrv)"* \
       && "$dbg_get" == *"msr_info->data = svm->stealthvm_dbgctl_shadow;"* ]] \
        || err "applied svm_get_msr DEBUGCTL does not return the shadow under (fidelity && !lbrv)"

    # VM_CR read: OR lock/dis, gated on fidelity && !host_initiated + CPUID SVM.
    vmcr_get="$(awk '/case MSR_VM_CR:/{n++} n==1{print} n==1&&/^\t\tbreak;/{c++} c==1{exit}' "$sc")"
    [[ "$vmcr_get" == *"msr_info->data = svm->nested.vm_cr_msr;"* ]] \
        || err "applied svm_get_msr VM_CR lost the upstream nested.vm_cr_msr base read"
    [[ "$vmcr_get" == *"if (stealthvm_vm_cr_fidelity && !msr_info->host_initiated)"* ]] \
        || err "applied VM_CR shaping is not gated on (fidelity && !host_initiated) (migration-safe)"
    [[ "$vmcr_get" == *"guest_cpu_cap_has(vcpu, X86_FEATURE_SVM)"* ]] \
        || err "applied VM_CR shaping does not branch on guest CPUID SVM exposure"
    [[ "$vmcr_get" == *"SVM_VM_CR_SVM_LOCK_MASK |"*"SVM_VM_CR_SVM_DIS_MASK"* ]] \
        || err "applied VM_CR shaping does not OR SVM_LOCK|SVM_DIS when SVM is hidden"

    # DEBUGCTL write: !lbrv fidelity path validates reserved (#GP) + stores
    # shadow + break, and must NOT write save.dbgctl on that path.
    dbg_set="$(awk '/case MSR_IA32_DEBUGCTLMSR:/{n++} n==2{print} n==2&&/svm_update_lbrv\(vcpu\);/{exit}' "$sc")"
    fid_set="$(awk '/if \(stealthvm_debugctl_fidelity\) \{/{g=1} g{print} g&&/^\t\t\t\}/{exit}' <<<"$dbg_set")"
    [[ -n "$fid_set" ]] \
        || err "applied svm_set_msr DEBUGCTL lacks the !lbrv fidelity block"
    [[ "$fid_set" == *"if (data & DEBUGCTL_RESERVED_BITS)"*"return 1;"* ]] \
        || err "applied DEBUGCTL fidelity write does not #GP (return 1) on reserved bits"
    [[ "$fid_set" == *"svm->stealthvm_dbgctl_shadow = data;"* && "$fid_set" == *"break;"* ]] \
        || err "applied DEBUGCTL fidelity write does not store the shadow and break"
    if grep -q 'save.dbgctl' <<<"$fid_set"; then
        err "applied DEBUGCTL fidelity write touches save.dbgctl (must NOT arm real LBR hw)"
    fi
    (( fail == a0 )) && ok "applied svm.c/svm.h encode VM_CR CPUID-consistent read + DEBUGCTL shadow round-trip (migration-safe, no LBR hw)"
fi

# ---------------------------------------------------------------------
# A/L. PERF (0x3A): applied x86.c carries no dead FEATURE_CONTROL case.
# ---------------------------------------------------------------------
pa0=$fail
if PERFDIR="$(apply_into perf "$PERF_PATCH" "$X86_C" "$X86_H" "arch/x86/kvm/msrs.c")"; then
    ok "perf-msrs-gp-shaping.patch applies against pristine"
    grep -q 'vcpu->arch.msr_ia32_feature_control' "$PERFDIR/$X86_C" \
        && err "applied x86.c still references the non-existent msr_ia32_feature_control field" \
        || true
    # the pre-dispatch gate function exists but owns no 0x3A case
    if awk '/bool stealthvm_perf_msr_write_gp/{g=1} g{print} g&&/^}/{exit}' "$PERFDIR/$X86_C" \
         | grep -q 'MSR_IA32_FEATURE_CONTROL'; then
        err "applied perf #GP gate still contains an MSR_IA32_FEATURE_CONTROL case"
    fi
    (( fail == pa0 )) && ok "applied x86.c perf gate has no FEATURE_CONTROL case / phantom field"
fi

# ---------------------------------------------------------------------
# A/L. STIMER: applied hyperv.c COUNT case reaches stimer_set_count with
# no vpindex/data= swallow before it.
# ---------------------------------------------------------------------
sa0=$fail
if HVDIR="$(apply_into hv "$HV_PATCH" "$HV_C" "$TRACE_H" "$KCONFIG")"; then
    ok "hv-msr-shape.patch applies against pristine"
    hv_c="$HVDIR/$HV_C"
    # Isolate the WRMSR COUNT case body (the one that returns stimer_set_count).
    count_case="$(awk '
        /case HV_X64_MSR_STIMER0_COUNT:/ { n++ }
        n>=1 && /stimer_set_count\(/ { want=1 }
        n>=1 { buf = buf $0 "\n" }
        want && /host\);/ { print buf; exit }
    ' "$hv_c")"
    [[ "$count_case" == *"stimer_set_count(to_hv_stimer(vcpu, timer_index),"* ]] \
        || err "applied hyperv.c STIMER COUNT case no longer reaches stimer_set_count()"
    if grep -q 'stealthvm_hv_vpindex' <<<"$count_case"; then
        err "applied hyperv.c STIMER COUNT case still calls stealthvm_hv_vpindex (swallow regressed)"
    fi
    if grep -qE '^[[:space:]]*data = ' <<<"$count_case"; then
        err "applied hyperv.c STIMER COUNT case rewrites data before stimer_set_count (swallow)"
    fi
    (( fail == sa0 )) && ok "applied hyperv.c STIMER COUNT write falls through to stimer_set_count (no swallow)"
fi

# =====================================================================
# M. MODEL (truth tables)
# =====================================================================
PY=""
for cand in python python3; do
    command -v "$cand" >/dev/null 2>&1 && { PY="$cand"; break; }
done
if [[ -n "$PY" && -f "$MODEL" && -s "$MODEL" && -r "$MODEL" ]]; then
    echo ""
    if "$PY" -I "$MODEL"; then
        ok "behavioural model passed"
    else
        err "behavioural model (msr-arch-fidelity-model.py) reported a mismatch"
    fi
else
    printf 'SKIP: required behavioural model unavailable (python=%s, model=%s)\n' "${PY:-missing}" "$MODEL" >&2
    (( fail > 0 )) && exit 1
    exit 77
fi

echo ""
if (( fail == 0 )); then
    ok "R23 MSR-arch-fidelity gate PASS (static + source + model; kvm build/boot NOT exercised)"
    exit 0
fi
printf 'FAIL: R23 MSR-arch-fidelity gate: %d issue(s)\n' "$fail" >&2
exit 1
