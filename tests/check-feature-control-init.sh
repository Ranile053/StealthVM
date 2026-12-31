#!/usr/bin/env bash
# tests/check-feature-control-init.sh -- StealthVM R23 feature-control-init gate.
#
# Pins the firmware-like Intel IA32_FEATURE_CONTROL (MSR 0x3A) init work end to
# end at the static + source + model level (no kernel build / module load / VM
# boot is possible in this environment -- that boundary is stated in the report):
#
#   W. WIRING     feature-control-init.patch is listed in the module 08 priority
#                 array AND the patches/kvm/README apply order; module 08 has the
#                 kvm modprobe.d writer and writes 'options kvm feature_control_init=1';
#                 stealthvm.conf.example carries FEATURE_CONTROL_INIT; the patch
#                 registers module_param_named + DESC + EXPORT_SYMBOL for the gate
#                 and vmx.c declares the extern; the header declares it too.
#   C. CONTRACT   the fragment sets ONLY that one kvm key, in its own distinct
#                 file -> cannot perturb another fragment's merge order.
#   O. ORDER      module 08 prunes pre-gate, invalidates before the build, and
#                 writes only after build && install succeed; the writer refuses
#                 when off or when the installed kvm.ko lacks the param.
#   A. APPLY      against a PRISTINE tree, 00-stealthvm-params-def + cpuid-timing-
#                 passthrough + feature-control-init apply with the project's
#                 tool/flags (patch -p1 -F3 -N), and the patch reverse-applies
#                 (module-08 idempotent "already applied" detection).
#   L. LOGIC      the applied vmx.c encodes the firmware default (LOCK; +VMXON-
#                 outside-SMX iff VMX exposed), the fail-closed SGX/LMCE guard,
#                 the idempotent/gated apply, and both call sites
#                 (vmx_vcpu_after_set_cpuid + the host-initiated reset-0 path);
#                 the applied stealthvm_params.c owns the gate storage. Everything
#                 is behind READ_ONCE(stealthvm_feature_control_init) (default off).
#   X. C-MODEL    the three patched helpers are extracted VERBATIM from the
#                 applied vmx.c, compiled (gcc -Wall -Werror) with kernel-type
#                 stubs + faithful vmx_set_msr/after_set_cpuid/handle_vmxon
#                 drivers, and asserted: disabled no-op, init (hidden LOCK /
#                 nested 0x5), write-after-lock #GP, host-initiated migration
#                 write, nested-VMXON gate, fail-closed, idempotence.
#   M. MODEL      tests/msr-arch-fidelity-model.py (0x3A truth tables) passes.
#
# NOT verified here (needs real kernel build + VM boot): that a compiled kvm.ko
# injects the #GP a guest IDT takes on a post-lock WRMSR, that an in-guest early
# RDMSR(0x3A) observes the seeded value, or that sysfs exposes the new param.
#
# Exit: 0 pass | 1 fail | 2 setup error | 77 prerequisite (no pristine tree, C
#       compiler or python, so a tier did not run).
# Tree resolution (first match wins):
#   $1  $STEALTHVM_PRISTINE_LINUX  $KVM_TREE  .cache/linux-7.3.11  reference/linux
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
KDIR="${REPO_ROOT}/patches/kvm"
FC_PATCH="${KDIR}/feature-control-init.patch"
PARAMS_PATCH="${KDIR}/00-stealthvm-params-def.patch"
CPUID16_PATCH="${KDIR}/cpuid-timing-passthrough.patch"
MOD08="${REPO_ROOT}/modules/08-kvm-patch.sh"
README="${KDIR}/README.md"
CONF="${REPO_ROOT}/stealthvm.conf.example"
HEADER="${REPO_ROOT}/include/linux/stealthvm-params.h"
MODEL="${SCRIPT_DIR}/msr-arch-fidelity-model.py"
VMX_C="arch/x86/kvm/vmx/vmx.c"
CPUID_C="arch/x86/kvm/cpuid.c"
PARAMS_C="arch/x86/kvm/stealthvm_params.c"

fail=0
err() { printf 'FAIL: %s\n' "$*" >&2; fail=$(( fail + 1 )); }
ok()  { printf 'ok  : %s\n' "$*"; }

command -v patch >/dev/null 2>&1 || { printf 'FAIL: patch(1) not found\n' >&2; exit 2; }
for f in "$FC_PATCH" "$PARAMS_PATCH" "$CPUID16_PATCH" "$MOD08" "$README" "$CONF" "$HEADER"; do
    [[ -r "$f" ]] || { printf 'FAIL: missing %s\n' "$f" >&2; exit 2; }
done

echo ""
echo "R23 feature-control-init gate (Intel IA32_FEATURE_CONTROL 0x3A firmware-like)"
echo ""

# =====================================================================
# W. WIRING  -- pure static, never skips
# =====================================================================
w0=$fail
grep -q 'patches/kvm/feature-control-init.patch' "$MOD08" \
    || err "modules/08 priority array does not list feature-control-init.patch"
grep -q 'write_featctl_modprobe'  "$MOD08" || err "modules/08 lacks write_featctl_modprobe"
grep -q 'prune_featctl_modprobe'  "$MOD08" || err "modules/08 lacks prune_featctl_modprobe"
grep -q 'remove_featctl_modprobe' "$MOD08" || err "modules/08 lacks remove_featctl_modprobe"
grep -q 'options kvm feature_control_init=1' "$MOD08" \
    || err "modules/08 does not write 'options kvm feature_control_init=1'"
grep -q 'feature_control_init:' "$MOD08" \
    || err "modules/08 featctl_param_supported does not probe the modinfo param"
grep -q '^FEATURE_CONTROL_INIT=' "$CONF" \
    || err "stealthvm.conf.example lacks FEATURE_CONTROL_INIT"
grep -q 'feature-control-init' "$README" \
    || err "patches/kvm/README.md does not mention feature-control-init"
# patch registers the gate exactly once, with a matching DESC + export + consumer extern.
grep -Eq '^\+module_param_named\(feature_control_init,' "$FC_PATCH" \
    || err "patch does not module_param_named(feature_control_init, ...)"
grep -Eq '^\+MODULE_PARM_DESC\(feature_control_init,' "$FC_PATCH" \
    || err "patch does not MODULE_PARM_DESC(feature_control_init, ...)"
grep -Eq '^\+EXPORT_SYMBOL_FOR_KVM_INTERNAL\(stealthvm_feature_control_init\)' "$FC_PATCH" \
    || err "patch does not EXPORT_SYMBOL_FOR_KVM_INTERNAL(stealthvm_feature_control_init)"
grep -Eq '^\+extern bool stealthvm_feature_control_init;' "$FC_PATCH" \
    || err "patch vmx.c consumer does not declare 'extern bool stealthvm_feature_control_init;'"
grep -q 'stealthvm_feature_control_init' "$HEADER" \
    || err "include/linux/stealthvm-params.h does not declare stealthvm_feature_control_init"
(( fail == w0 )) && ok "wiring: patch listed+gated in module 08, README, conf, header; one param+DESC+export"

# =====================================================================
# C. CONTRACT  -- the fragment carries ONLY the one kvm key, own file
# =====================================================================
c0=$fail
frag="$(awk '/tee .*FEATCTL_MODPROBE_CONF/{g=1} g{print} g&&/^MODPROBE$/{exit}' "$MOD08")"
[[ "$frag" == *"options kvm feature_control_init=1"* ]] \
    || err "feature-control fragment heredoc missing the options line"
if printf '%s\n' "$frag" | grep -E '^options ' | grep -qv 'feature_control_init=1'; then
    err "feature-control fragment sets a key other than feature_control_init"
fi
grep -q 'kvm-stealthvm-feature-control.conf' "$MOD08" \
    || err "modules/08 does not use a distinct kvm-stealthvm-feature-control.conf file"
(( fail == c0 )) && ok "contract: fragment sets only 'options kvm feature_control_init=1' in its own file"

# =====================================================================
# O. ORDER  -- prune pre-gate, invalidate before build, write after install
# =====================================================================
o0=$fail
awk '/^main\(\) \{/{m=1} m&&/prune_featctl_modprobe/{p=NR} m&&/STEALTHVM_KVM_BUILD:-0.*==.*1/{b=NR}
     m&&/remove_featctl_modprobe/{r=NR} m&&/write_featctl_modprobe/{w=NR}
     END{ if(!(p&&b&&r&&w&&p<b&&b<r&&r<w)) exit 1 }' "$MOD08" \
    || err "modules/08 main() order wrong (want prune < build-gate < remove < write)"
grep -q 'build_kvm_module || die' "$MOD08" \
    || err "modules/08 does not fail-closed on build failure before install/write"
(( fail == o0 )) && ok "order: prune(top) -> invalidate-before-build -> write only after build+install"

# =====================================================================
# Resolve a pristine Linux tree for APPLY / LOGIC / C-MODEL.
# =====================================================================
TREE="${1:-${STEALTHVM_PRISTINE_LINUX:-${KVM_TREE:-}}}"
if [[ -z "$TREE" ]]; then
    for cand in "${REPO_ROOT}/.cache/linux-7.3.11" "${REPO_ROOT}/reference/linux"; do
        [[ -r "${cand}/${VMX_C}" ]] && { TREE="$cand"; break; }
    done
fi
if [[ -z "$TREE" || ! -r "${TREE}/${VMX_C}" ]]; then
    cat >&2 <<EOF
SKIP: apply/logic/c-model could NOT verify -- no pristine Linux tree with
      ${VMX_C}. Provide \$1, STEALTHVM_PRISTINE_LINUX=/path, KVM_TREE=/path,
      .cache/linux-7.3.11 or reference/linux. (exit 77 = prerequisite, NOT a pass.)
EOF
    (( fail > 0 )) && exit 1
    exit 77
fi
printf '  tree  : %s\n' "$TREE"
echo ""

WORK="$(mktemp -d "${TMPDIR:-/tmp}/featctl.XXXXXX")"
trap 'rm -rf -- "$WORK"' EXIT
D="$WORK/tree"
mkdir -p "$D/arch/x86/kvm/vmx"
cp -- "$TREE/$VMX_C" "$D/$VMX_C"
cp -- "$TREE/$CPUID_C" "$D/$CPUID_C"

# =====================================================================
# A. APPLY (in-series: params-def -> cpuid16 -> feature-control-init)
# =====================================================================
a0=$fail
apply1() {  # <patch>
    patch -p1 -F3 -N -d "$D" --dry-run <"$1" >/dev/null 2>&1 \
        && patch -p1 -F3 -N -d "$D" --silent <"$1" >/dev/null 2>&1
}
if apply1 "$PARAMS_PATCH" && apply1 "$CPUID16_PATCH" && apply1 "$FC_PATCH"; then
    ok "apply: params-def + cpuid-timing + feature-control-init apply clean (patch -F3 -N)"
    if patch -p1 -F3 -R --dry-run -d "$D" <"$FC_PATCH" >/dev/null 2>&1; then
        ok "apply: feature-control-init reverse-applies (module-08 idempotent detection)"
    else
        err "feature-control-init does not reverse-apply cleanly (idempotent detect would miss)"
    fi
else
    err "in-series apply FAILED against pristine ($TREE)"
fi

# =====================================================================
# L. LOGIC  -- applied sources encode the contract
# =====================================================================
l0=$fail
vmxc="$D/$VMX_C"; paramsc="$D/$PARAMS_C"
if [[ -r "$vmxc" && -r "$paramsc" ]]; then
    grep -q 'static u64 stealthvm_feature_control_default' "$vmxc" \
        || err "applied vmx.c lacks stealthvm_feature_control_default()"
    grep -q 'val |= FEAT_CTL_VMX_ENABLED_OUTSIDE_SMX;' "$vmxc" \
        || err "applied default does not add VMXON-outside-SMX when VMX exposed"
    # fail-closed guard mentions the three VMX bits it allows (SGX/LMCE excluded).
    grep -q 'static bool stealthvm_feature_control_may_lock' "$vmxc" \
        || err "applied vmx.c lacks the fail-closed stealthvm_feature_control_may_lock()"
    # gated + idempotent apply.
    appl="$(awk '/static void stealthvm_feature_control_apply_default/{f=1} f{print} f&&/^}/{exit}' "$vmxc")"
    [[ "$appl" == *"READ_ONCE(stealthvm_feature_control_init)"* ]] \
        || err "applied apply_default is not gated on READ_ONCE(stealthvm_feature_control_init)"
    [[ "$appl" == *"msr_ia32_feature_control != 0"* ]] \
        || err "applied apply_default is not idempotent (missing value==0 guard)"
    [[ "$appl" == *"stealthvm_feature_control_may_lock(vmx)"* ]] \
        || err "applied apply_default does not consult the fail-closed guard"
    # call site 1: after_set_cpuid (value seeded once CPUID known).
    awk '/^void vmx_vcpu_after_set_cpuid/{f=1} f{print} f&&/^}/{exit}' "$vmxc" \
        | grep -q 'stealthvm_feature_control_apply_default(vmx);' \
        || err "applied vmx_vcpu_after_set_cpuid does not call apply_default"
    # call site 2: host-initiated reset-0 path, AFTER vmx_leave_nested.
    hw="$(awk '/case MSR_IA32_FEAT_CTL:/{f=1} f{print} f&&/vmx_write_encls_bitmap/{exit}' "$vmxc")"
    [[ "$hw" == *"host_initiated && data == 0"* && "$hw" == *"vmx_leave_nested(vcpu);"* \
       && "$hw" == *"stealthvm_feature_control_apply_default(vmx);"* ]] \
        || err "applied vmx_set_msr 0x3A path lacks the post-leave_nested re-arm"
    # host-write-0 still tears down nested BEFORE re-arming (ordering).
    if [[ "$hw" == *"stealthvm_feature_control_apply_default"*"vmx_leave_nested"* ]]; then
        err "applied re-arm runs BEFORE vmx_leave_nested (reset teardown would be skipped)"
    fi
    # gate storage/export/param in the params TU.
    grep -q 'bool stealthvm_feature_control_init __read_mostly;' "$paramsc" \
        || err "applied stealthvm_params.c lacks the gate storage"
    grep -q 'EXPORT_SYMBOL_FOR_KVM_INTERNAL(stealthvm_feature_control_init);' "$paramsc" \
        || err "applied stealthvm_params.c does not export the gate"
    grep -q 'module_param_named(feature_control_init,' "$paramsc" \
        || err "applied stealthvm_params.c does not register the module param"
    (( fail == l0 )) && ok "logic: applied vmx.c + stealthvm_params.c encode gated/idempotent/fail-closed firmware seed at both call sites"
fi

# =====================================================================
# X. C-MODEL  -- compile the VERBATIM patched helpers and assert behaviour
# =====================================================================
CC=""
skipped=""
for cand in gcc cc clang; do command -v "$cand" >/dev/null 2>&1 && { CC="$cand"; break; }; done
if [[ -n "$CC" && -r "$vmxc" ]]; then
    x0=$fail
    cm="$WORK/cmodel"; mkdir -p "$cm"; src="$cm/m.c"
    awk '/^static inline bool is_vmx_feature_control_msr_valid/{f=1} f{print} f&&/^}/{exit}' "$vmxc" > "$cm/f_valid.c"
    awk '/^static u64 stealthvm_feature_control_default/{f=1} f{print} f&&/^}/{exit}' "$vmxc" > "$cm/f_def.c"
    awk '/^static bool stealthvm_feature_control_may_lock/{f=1} f{print} f&&/^}/{exit}' "$vmxc" > "$cm/f_lock.c"
    awk '/^static void stealthvm_feature_control_apply_default/{f=1} f{print} f&&/^}/{exit}' "$vmxc" > "$cm/f_apply.c"
    cat > "$src" <<'PRO'
#include <stdio.h>
#include <stdbool.h>
#include <stdint.h>
typedef unsigned long long u64;
#define BIT(n) (1ULL << (n))
#define FEAT_CTL_LOCKED                  BIT(0)
#define FEAT_CTL_VMX_ENABLED_INSIDE_SMX  BIT(1)
#define FEAT_CTL_VMX_ENABLED_OUTSIDE_SMX BIT(2)
#define FEAT_CTL_SGX_LC_ENABLED          BIT(17)
#define FEAT_CTL_SGX_ENABLED             BIT(18)
#define FEAT_CTL_LMCE_ENABLED            BIT(20)
#define VMXON_NEEDED_FEATURES (FEAT_CTL_LOCKED | FEAT_CTL_VMX_ENABLED_OUTSIDE_SMX)
#define READ_ONCE(x)    (x)
#define WARN_ON_ONCE(c) ((void)(c))
struct vcpu_vmx { u64 msr_ia32_feature_control; u64 msr_ia32_feature_control_valid_bits; };
struct msr_data { unsigned int index; u64 data; bool host_initiated; };
bool stealthvm_feature_control_init;
#define KVM_SUPPORTED_FEATURE_CONTROL  (FEAT_CTL_LOCKED | \
    FEAT_CTL_VMX_ENABLED_INSIDE_SMX | FEAT_CTL_VMX_ENABLED_OUTSIDE_SMX | \
    FEAT_CTL_SGX_LC_ENABLED | FEAT_CTL_SGX_ENABLED | FEAT_CTL_LMCE_ENABLED)
PRO
    cat "$cm/f_valid.c" "$cm/f_def.c" "$cm/f_lock.c" "$cm/f_apply.c" >> "$src"
    cat >> "$src" <<'EPI'
static int sim_set(struct vcpu_vmx *v, u64 data, bool host){
    struct msr_data m={.index=0x3a,.data=data,.host_initiated=host};
    if(!is_vmx_feature_control_msr_valid(v,&m)) return 1;
    v->msr_ia32_feature_control=data;
    if(m.host_initiated&&data==0){ /*vmx_leave_nested*/ stealthvm_feature_control_apply_default(v);} return 0;}
static void sim_cpuid(struct vcpu_vmx *v,bool vmx,bool sgx,bool lmce){
    v->msr_ia32_feature_control_valid_bits=FEAT_CTL_LOCKED;
    if(vmx) v->msr_ia32_feature_control_valid_bits|=FEAT_CTL_VMX_ENABLED_INSIDE_SMX|FEAT_CTL_VMX_ENABLED_OUTSIDE_SMX;
    if(sgx) v->msr_ia32_feature_control_valid_bits|=FEAT_CTL_SGX_ENABLED|FEAT_CTL_SGX_LC_ENABLED;
    if(lmce) v->msr_ia32_feature_control_valid_bits|=FEAT_CTL_LMCE_ENABLED;
    stealthvm_feature_control_apply_default(v);}
static bool vmxon_ok(u64 v){return (v&VMXON_NEEDED_FEATURES)==VMXON_NEEDED_FEATURES;}
static int fails; static void ck(const char*d,int c){printf("    %s: %s\n",c?"ok ":"NO ",d);if(!c)fails++;}
int main(void){ struct vcpu_vmx v;
    stealthvm_feature_control_init=false;
    v=(struct vcpu_vmx){0}; sim_cpuid(&v,false,false,false); ck("disabled hidden stays 0",v.msr_ia32_feature_control==0);
    v=(struct vcpu_vmx){0}; sim_cpuid(&v,true,false,false);  ck("disabled nested stays 0",v.msr_ia32_feature_control==0);
    stealthvm_feature_control_init=true;
    v=(struct vcpu_vmx){0}; sim_cpuid(&v,false,false,false); ck("init hidden == 0x1 (LOCK, no VMX)",v.msr_ia32_feature_control==FEAT_CTL_LOCKED);
    v=(struct vcpu_vmx){0}; sim_cpuid(&v,true,false,false);  ck("init nested == 0x5",v.msr_ia32_feature_control==(FEAT_CTL_LOCKED|FEAT_CTL_VMX_ENABLED_OUTSIDE_SMX));
    ck("nested 0x5 satisfies VMXON gate",vmxon_ok(FEAT_CTL_LOCKED|FEAT_CTL_VMX_ENABLED_OUTSIDE_SMX));
    ck("hidden 0x1 fails VMXON gate",!vmxon_ok(FEAT_CTL_LOCKED));
    v=(struct vcpu_vmx){0}; sim_cpuid(&v,true,false,false);  ck("guest WRMSR after lock -> #GP",sim_set(&v,0x5,false)==1 && v.msr_ia32_feature_control==0x5);
    v=(struct vcpu_vmx){0}; sim_cpuid(&v,true,false,false);  ck("host WRMSR(0x5) while locked accepted",sim_set(&v,0x5,true)==0);
    v=(struct vcpu_vmx){0}; sim_cpuid(&v,true,false,false);  ck("host WRMSR(0) reset re-arms 0x5",sim_set(&v,0,true)==0 && v.msr_ia32_feature_control==0x5);
    v=(struct vcpu_vmx){0}; sim_cpuid(&v,true,true,false);   ck("fail-closed SGX -> stays 0",v.msr_ia32_feature_control==0);
    v=(struct vcpu_vmx){0}; sim_cpuid(&v,false,false,true);  ck("fail-closed LMCE -> stays 0",v.msr_ia32_feature_control==0);
    v=(struct vcpu_vmx){0}; v.msr_ia32_feature_control_valid_bits=FEAT_CTL_LOCKED|FEAT_CTL_VMX_ENABLED_INSIDE_SMX|FEAT_CTL_VMX_ENABLED_OUTSIDE_SMX;
    v.msr_ia32_feature_control=0x5; stealthvm_feature_control_apply_default(&v); ck("idempotent: established value kept",v.msr_ia32_feature_control==0x5);
    return fails?1:0; }
EPI
    if "$CC" -std=gnu11 -Wall -Werror -O2 -o "$cm/m" "$src" 2>"$cm/cc.log"; then
        if "$cm/m"; then ok "c-model: patched helpers compile (-Wall -Werror) and all behaviour assertions pass"
        else err "c-model: a behaviour assertion FAILED (see NO: lines above)"; fi
    else
        err "c-model: compile of the extracted patched helpers FAILED"; sed 's/^/    /' "$cm/cc.log" >&2
    fi
    (( fail == x0 )) || true
else
    skipped="c-model"
    printf 'note: no C compiler -- skipped the compiled c-model\n'
fi

# =====================================================================
# M. MODEL (python truth tables)
# =====================================================================
PY=""
for cand in python python3; do command -v "$cand" >/dev/null 2>&1 && { PY="$cand"; break; }; done
if [[ -n "$PY" && -r "$MODEL" ]]; then
    echo ""
    if "$PY" -I "$MODEL" >/dev/null 2>&1; then ok "behavioural model (msr-arch-fidelity-model.py) passes (incl. 0x3A init table)"
    else err "behavioural model reported a mismatch"; fi
else
    skipped="${skipped:+$skipped, }behavioural model"
    printf 'note: python not found or model missing -- skipped behavioural model\n'
fi

echo ""
if (( fail == 0 )) && [[ -n "$skipped" ]]; then
    printf 'SKIP: not run: %s (exit 77 = not verified, NOT a pass)\n' "$skipped" >&2
    exit 77
fi
if (( fail == 0 )); then
    ok "R23 feature-control-init gate PASS (static + source + compiled model; kvm build/boot NOT exercised)"
    exit 0
fi
printf 'FAIL: R23 feature-control-init gate: %d issue(s)\n' "$fail" >&2
exit 1
