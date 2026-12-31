#!/usr/bin/env bash
# tests/check-vmcall-fallback-ud.sh -- StealthVM R23 VMCALL-UD regression gate.
#
# Verifies the "unrecognized VMCALL/VMMCALL -> #UD when no hypercall backend is
# advertised" fidelity fix end to end at the static + source level (no kernel
# build / VM boot needed):
#
#   W. WIRING   -- the patch exists, is listed in the module 08 priority array
#                  AND the patches/kvm/README.md apply order; modules/08 has the
#                  modprobe.d writer and writes 'options kvm
#                  stealthvm_vmcall_fallback_ud=1'; stealthvm.conf.example carries
#                  the STEALTHVM_VMCALL_FALLBACK_UD knob; the patch registers the
#                  module_param + DESC and keeps the param file-static (no
#                  EXPORT_SYMBOL).
#   C. CONTRACT -- the modprobe fragment sets ONLY stealthvm_vmcall_fallback_ud
#                  (no ignore_msrs / cpuid16 / rdtsc key), in its own distinct
#                  file, so it cannot perturb any existing kvm-stealthvm*.conf
#                  merge-order contract.
#   O. ORDER    -- modules/08 writes the fragment only after build_kvm_module &&
#                  install_and_reload succeeded under STEALTHVM_KVM_BUILD=1,
#                  invalidates it before the build, removes it up front when
#                  STEALTHVM_VMCALL_FALLBACK_UD!=true, and the writer refuses a
#                  kvm.ko without the parameter.  Checked on the parsed function
#                  definitions; none is called.
#   A. APPLY    -- against a PRISTINE Linux tree, apply vmcall-fallback-ud.patch
#                  with the project's exact tool/flags (patch -p1 -F3 -N, the
#                  modules/08 method).  Must apply; the result must carry the
#                  param + helper + #UD branch.
#   L. LOGIC    -- the applied x86.c encodes: file-static param; the
#                  stealthvm_hypercall_backend_hidden() predicate (kvm_cpuid.base
#                  == 0); the #UD branch gated on ret==-KVM_ENOSYS +
#                  READ_ONCE(param) + the predicate; delivery via
#                  kvm_queue_exception(UD_VECTOR)+return 1 with NO
#                  kvm_skip_emulated_instruction on that path; and that the Xen
#                  and Hyper-V early returns are still present, before the
#                  fallback (unchanged).
#   V. VENDOR   -- in the pristine tree, BOTH EXIT_REASON_VMCALL (vmx.c) and
#                  SVM_EXIT_VMMCALL (svm.c) dispatch to the common
#                  kvm_emulate_hypercall, so the single-file fix is vendor-neutral.
#   M. MODEL    -- tests/vmcall-fallback-ud-model.py (algorithmic truth table of
#                  the disabled-no-op + scoped-#UD contracts) passes.
#
# NOT verified here (needs real kernel build + VM boot): that the compiled
# kvm.ko injects an architectural #UD the guest IDT actually takes.  The report
# records that boundary honestly.
#
# Exit: 0 pass | 1 fail | 2 setup error | 77 missing tree, Python or model.
#
# Tree resolution (first match wins):
#   $1  $STEALTHVM_PRISTINE_LINUX  $KVM_TREE  .cache/linux-7.3.11  reference/linux
# reference/linux ships in this repo, so the gate runs in-tree by default.

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
KDIR="${REPO_ROOT}/patches/kvm"
PATCH="${KDIR}/vmcall-fallback-ud.patch"
MOD08="${REPO_ROOT}/modules/08-kvm-patch.sh"
README="${KDIR}/README.md"
CONF="${REPO_ROOT}/stealthvm.conf.example"
MODEL="${SCRIPT_DIR}/vmcall-fallback-ud-model.py"
REL="arch/x86/kvm/x86.c"
VMX_REL="arch/x86/kvm/vmx/vmx.c"
SVM_REL="arch/x86/kvm/svm/svm.c"

fail=0
err() { printf 'FAIL: %s\n' "$*" >&2; fail=$(( fail + 1 )); }
ok()  { printf 'ok  : %s\n' "$*"; }

command -v patch >/dev/null 2>&1 || { printf 'FAIL: patch(1) not found\n' >&2; exit 2; }
for f in "$PATCH" "$MOD08" "$README" "$CONF"; do
    [[ -r "$f" ]] || { printf 'FAIL: missing %s\n' "$f" >&2; exit 2; }
done

echo ""
echo "R23 VMCALL-UD fallback-#UD gate"
echo ""

# ---------------------------------------------------------------------
# W. WIRING (pure static -- never skips)
# ---------------------------------------------------------------------
grep -q 'patches/kvm/vmcall-fallback-ud.patch' "$MOD08" \
    || err "modules/08 priority array does not list vmcall-fallback-ud.patch"
grep -q 'write_vmcall_ud_modprobe' "$MOD08" \
    || err "modules/08 lacks write_vmcall_ud_modprobe (modprobe.d activation)"
grep -q 'options kvm stealthvm_vmcall_fallback_ud=1' "$MOD08" \
    || err "modules/08 does not write 'options kvm stealthvm_vmcall_fallback_ud=1'"
grep -q 'vmcall-fallback-ud' "$README" \
    || err "patches/kvm/README.md apply order does not mention vmcall-fallback-ud"
grep -q 'STEALTHVM_VMCALL_FALLBACK_UD' "$CONF" \
    || err "stealthvm.conf.example lacks the STEALTHVM_VMCALL_FALLBACK_UD knob"
grep -q '^+module_param_named(stealthvm_vmcall_fallback_ud,' "$PATCH" \
    || err "patch does not register module_param_named(stealthvm_vmcall_fallback_ud, ...)"
grep -q '^+MODULE_PARM_DESC(stealthvm_vmcall_fallback_ud,' "$PATCH" \
    || err "patch does not add MODULE_PARM_DESC(stealthvm_vmcall_fallback_ud, ...)"
grep -q '^+static bool stealthvm_vmcall_fallback_ud __read_mostly;' "$PATCH" \
    || err "patch does not keep stealthvm_vmcall_fallback_ud file-static (__read_mostly)"
if grep -q 'EXPORT_SYMBOL.*stealthvm_vmcall_fallback_ud' "$PATCH"; then
    err "patch EXPORT_SYMBOLs stealthvm_vmcall_fallback_ud (must stay file-static)"
fi
(( fail == 0 )) && ok "wiring: priority array, modprobe.d, README, conf, file-static param + DESC"

# ---------------------------------------------------------------------
# C. CONTRACT -- fragment sets ONLY this param, in its own file.
# ---------------------------------------------------------------------
contract_base=$fail
# The single options line written by the fragment, trimmed.
opt_line="$(grep -E '^options kvm ' "$MOD08" | grep 'stealthvm_vmcall_fallback_ud' || true)"
[[ "$(printf '%s\n' "$opt_line" | sed 's/[[:space:]]*$//')" == 'options kvm stealthvm_vmcall_fallback_ud=1' ]] \
    || err "the vmcall fragment's options line must be exactly 'options kvm stealthvm_vmcall_fallback_ud=1' (got: ${opt_line:-<none>})"
# It must not co-set a key owned by another fragment (merge-order safety).
for key in ignore_msrs report_ignored_msrs cpuid_timing_passthrough stealthvm_rdtsc stealthvm_cache_fidelity enable_pmu; do
    if printf '%s\n' "$opt_line" | grep -q "$key"; then
        err "vmcall fragment also sets '$key' -- would perturb another fragment's merge order"
    fi
done
# Distinct fragment filename (not reusing cpuid16 / r7 / base files).
grep -q '/etc/modprobe.d/kvm-stealthvm-vmcall.conf' "$MOD08" \
    || err "modules/08 does not use the distinct /etc/modprobe.d/kvm-stealthvm-vmcall.conf"
for other in kvm-stealthvm.conf kvm-stealthvm-cpuid16.conf kvm-stealthvm-r7.conf; do
    if grep -q "VMCALL_UD_MODPROBE_CONF=\"/etc/modprobe.d/${other}\"" "$MOD08"; then
        err "vmcall fragment reuses an existing fragment file ($other)"
    fi
done
(( fail == contract_base )) && ok "contract: own file, single param, no shared key -> no merge-order impact"

# ---------------------------------------------------------------------
# O. ORDER (pure static -- never skips, calls no module function)
# ---------------------------------------------------------------------
# Re-print a function body as bash normalises it (one command per line, comments
# dropped), so neither a commented-out call nor a reflow can fool the checks.
fn_body() {
    local def
    def="$(tr -d '\r' <"$MOD08" | awk -v start="$1() {" '
        $0 == start { on = 1 }
        on          { print }
        /^}/        { on = 0 }')"
    bash --noprofile --norc -c 'eval "$1"; declare -f "$2"' _ "$def" "$1" | sed '1,2d;$d'
}
# Prefix each command with its enclosing if/else arm conditions.
guarded() {
    awk '
        { sub(/^[[:space:]]+/, ""); sub(/;$/, "") }
        /^if .*; then$/ { sub(/^if /, ""); sub(/; then$/, ""); arm[++depth] = $0; next }
        $0 == "else"    { arm[depth] = "else " arm[depth]; next }
        $0 == "fi"      { depth--; next }
        { path = ""; for (i = 1; i <= depth; i++) path = path arm[i] " > "; print path $0 }'
}

NL=$'\n'
order_base=$fail
build_arm='[[ "${STEALTHVM_KVM_BUILD:-0}" == "1" ]]'
option_line='options kvm stealthvm_vmcall_fallback_ud=1'
main_cmds="$(fn_body main | guarded)"                       || err "modules/08: cannot parse main()"
prune_cmds="$(fn_body prune_vmcall_ud_modprobe | guarded)"  || err "modules/08: cannot parse prune_vmcall_ud_modprobe()"
write_cmds="$(fn_body write_vmcall_ud_modprobe | guarded)"  || err "modules/08: cannot parse write_vmcall_ud_modprobe()"
build_cmds="$(fn_body build_kvm_module | guarded)"          || err "modules/08: cannot parse build_kvm_module()"

# O1. One writer, called once; the option line lives in the writer body only.
code="$(tr -d '\r' <"$MOD08" | grep -v '^[[:space:]]*#')"
count() { grep -cE -- "$1" <<<"$code" || true; }
[[ "$(count '/etc/modprobe\.d/kvm-stealthvm-vmcall\.conf')" == 1 \
   && "$(count 'tee .*VMCALL_UD_MODPROBE_CONF')" == 1 \
   && "$NL$write_cmds$NL" == *"$NL$option_line$NL"* ]] \
    || err "modules/08: the fragment must be written by write_vmcall_ud_modprobe() only"
[[ "$(count 'write_vmcall_ud_modprobe')" == 2 ]] \
    || err "modules/08: write_vmcall_ud_modprobe must have exactly one definition and one call"

# O2. main() order: prune (pre-gate) ... build || die ... install ... write.
# guarded() gives depth-0 commands no "> " arm prefix, so prune/check_prerequisites
# (top-level in main) are matched as bare names; build-arm calls keep the prefix.
line_of() { grep -nF "$1" <<<"$main_cmds" | head -1 | cut -d: -f1 || true; }
prune_ln="$(line_of 'prune_vmcall_ud_modprobe')"
prereq_ln="$(line_of 'check_prerequisites')"
remove_ln="$(line_of "$build_arm > remove_vmcall_ud_modprobe")"
build_ln="$(line_of "$build_arm > build_kvm_module || die ")"
install_ln="$(line_of '> install_and_reload')"
write_ln="$(line_of '> write_vmcall_ud_modprobe')"
if [[ -z "$prune_ln" || -z "$prereq_ln" ]] || (( prune_ln >= prereq_ln )); then
    err "main() must call prune_vmcall_ud_modprobe before check_prerequisites (pre-gate cleanup)"
fi
if [[ -z "$remove_ln" || -z "$build_ln" ]] || (( remove_ln >= build_ln )); then
    err "main() must call remove_vmcall_ud_modprobe before build_kvm_module in the build arm"
fi
if [[ -z "$write_ln" || -z "$install_ln" || -z "$build_ln" ]] \
   || (( write_ln <= install_ln || install_ln <= build_ln )); then
    err "main() must call write_vmcall_ud_modprobe only after STEALTHVM_KVM_BUILD=1 build and install succeed"
fi

# O3. Build/install fail closed before the writer is reached.
[[ "$build_cmds" == *" > return 1"* ]] \
    || err "build_kvm_module() must return 1 when make fails"
[[ "$main_cmds" == *"$build_arm > build_kvm_module || die "* ]] \
    || err "main() must stop on build_kvm_module failure before install/write"
install_body="$(fn_body install_and_reload)" || err "modules/08: cannot parse install_and_reload()"
grep -q 'die ' <<<"$install_body" \
    || err "install_and_reload() must fail closed (die) before the writer can run"
remove_steps="$(fn_body remove_vmcall_ud_modprobe | guarded | grep '^sudo ' || true)"
[[ "$remove_steps" == *" || die "* ]] \
    || err "remove_vmcall_ud_modprobe(): sudo rm step needs '|| die'"

# O4. Knob off: removed by prune; writer refuses when off or when the loaded
#     kvm.ko lacks the parameter (stock / legacy-sed path).
[[ "$NL$prune_cmds" == *"$NL"'[[ "${STEALTHVM_VMCALL_FALLBACK_UD:-true}" != "true" ]] > remove_vmcall_ud_modprobe '* ]] \
    || err "prune_vmcall_ud_modprobe() must remove the fragment when STEALTHVM_VMCALL_FALLBACK_UD!=true"
before_write="$NL${write_cmds%%sudo tee *}"
[[ "$before_write" == *"$NL"'[[ "${STEALTHVM_VMCALL_FALLBACK_UD:-true}" == "true" ]] || return 0'"$NL"* ]] \
    || err "write_vmcall_ud_modprobe() must return before writing when STEALTHVM_VMCALL_FALLBACK_UD!=true"
[[ "$before_write" == *"$NL"'! vmcall_ud_param_supported > return 0'"$NL"* ]] \
    || err "write_vmcall_ud_modprobe() must return before writing when the installed kvm.ko lacks the parameter"

# O5. Patch-only arm tells the operator when the option will be activated.
patch_only="$(grep -F "else $build_arm > " <<<"$main_cmds" || true)"
grep -q '> log_info .*\$VMCALL_UD_MODPROBE_CONF' <<<"$patch_only" \
    || err "patch-only path must log that the fragment is written after build + install"
(( fail == order_base )) && ok "order: pre-gate prune, invalidate-before-build, write only after build && install"

# ---------------------------------------------------------------------
# Resolve a pristine Linux tree (needs arch/x86/kvm/x86.c).
# ---------------------------------------------------------------------
TREE="${1:-${STEALTHVM_PRISTINE_LINUX:-${KVM_TREE:-}}}"
if [[ -z "$TREE" ]]; then
    for cand in "${REPO_ROOT}/.cache/linux-7.3.11" "${REPO_ROOT}/reference/linux"; do
        [[ -r "${cand}/${REL}" ]] && { TREE="$cand"; break; }
    done
fi
if [[ -z "$TREE" || ! -r "${TREE}/${REL}" ]]; then
    cat >&2 <<EOF
SKIP: R23 VMCALL-UD apply gate could NOT verify -- no pristine Linux tree with
      ${REL}. Provide: \$1, STEALTHVM_PRISTINE_LINUX=/path, KVM_TREE=/path,
      .cache/linux-7.3.11, or reference/linux.
      (exit 77 = prerequisite unavailable, NOT a pass.)
EOF
    (( fail > 0 )) && exit 1
    exit 77
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/vmcall-ud.XXXXXX")"
trap 'rm -rf -- "$WORK"' EXIT
mkdir -p "$WORK/arch/x86/kvm"
cp -- "${TREE}/${REL}" "$WORK/$REL"

printf '  tree  : %s\n' "$TREE"
echo ""

# ---------------------------------------------------------------------
# A. APPLY (modules/08 method: patch -p1 -F3 -N; no 00-params -- file-static)
# ---------------------------------------------------------------------
if command -v git >/dev/null 2>&1; then
    if git -C "$WORK" apply -p1 --check "$PATCH" >/dev/null 2>&1; then
        ok "git apply --check (zero-fuzz) clean on baseline"
    else
        printf 'note: git apply --check not zero-fuzz here; patch -F3 (below) is authoritative\n'
    fi
fi
if patch -p1 -F3 -N -d "$WORK" --dry-run <"$PATCH" >/dev/null 2>&1; then
    ok "vmcall-fallback-ud.patch dry-run applies (patch -F3 -N)"
    patch -p1 -F3 -N -d "$WORK" --silent <"$PATCH" >/dev/null 2>&1 \
        || err "vmcall-fallback-ud.patch failed to apply (real)"
else
    err "vmcall-fallback-ud.patch dry-run FAILED against pristine tree"
fi

APPLIED="$WORK/$REL"

# ---------------------------------------------------------------------
# L. LOGIC (assert the applied source encodes the contract)
# ---------------------------------------------------------------------
if [[ -r "$APPLIED" ]]; then
    grep -q 'static bool stealthvm_vmcall_fallback_ud __read_mostly;' "$APPLIED" \
        || err "applied x86.c lacks the file-static param definition"
    grep -q 'module_param_named(stealthvm_vmcall_fallback_ud,' "$APPLIED" \
        || err "applied x86.c lacks the module_param registration"
    grep -q 'stealthvm_hypercall_backend_hidden' "$APPLIED" \
        || err "applied x86.c lacks the stealthvm_hypercall_backend_hidden() predicate"
    grep -Eq 'return vcpu->arch\.kvm_cpuid\.base == 0;' "$APPLIED" \
        || err "predicate is not kvm_cpuid.base == 0 (no-KVM-PV-signature test)"
    grep -q 'vcpu->run->hypercall.ret == (u64)-KVM_ENOSYS &&' "$APPLIED" \
        || err "#UD branch is not scoped to the ret==-KVM_ENOSYS fallback"
    grep -q 'READ_ONCE(stealthvm_vmcall_fallback_ud)' "$APPLIED" \
        || err "#UD branch is not gated on READ_ONCE(stealthvm_vmcall_fallback_ud)"
    grep -q 'stealthvm_hypercall_backend_hidden(vcpu)' "$APPLIED" \
        || err "#UD branch does not call the hidden-backend predicate"

    # The #UD must be delivered as a fault: kvm_queue_exception(UD_VECTOR) then
    # return 1, with NO kvm_skip_emulated_instruction between the guard and that
    # return (no RIP advance, not counted as a hypercall).
    ud_block="$(awk '
        /if \(ret == 1 &&/ { grab = 1 }
        grab { print }
        grab && /^\t\}/ { exit }
    ' "$APPLIED")"
    [[ "$ud_block" == *"kvm_queue_exception(vcpu, UD_VECTOR);"* ]] \
        || err "#UD branch does not call kvm_queue_exception(vcpu, UD_VECTOR)"
    [[ "$ud_block" == *"return 1;"* ]] \
        || err "#UD branch does not 'return 1' (fault delivered, guest re-entered)"
    if grep -q 'kvm_skip_emulated_instruction' <<<"$ud_block"; then
        err "#UD branch must NOT skip the instruction (a #UD fault keeps RIP)"
    fi

    # Xen / Hyper-V early returns still present and BEFORE the out: fallback.
    xen_ln="$(grep -n 'kvm_xen_hypercall_enabled(vcpu->kvm)' "$APPLIED" | head -1 | cut -d: -f1 || true)"
    hv_ln="$(grep -n 'kvm_hv_hypercall_enabled(vcpu->kvm)' "$APPLIED" | head -1 | cut -d: -f1 || true)"
    ud_ln="$(grep -n 'READ_ONCE(stealthvm_vmcall_fallback_ud)' "$APPLIED" | head -1 | cut -d: -f1 || true)"
    if [[ -z "$xen_ln" || -z "$hv_ln" || -z "$ud_ln" ]] \
       || (( xen_ln >= ud_ln || hv_ln >= ud_ln )); then
        err "Xen/Hyper-V early returns must remain before the #UD fallback (unchanged)"
    fi
    (( fail == 0 )) && ok "applied x86.c encodes: file-static param + base==0 predicate + scoped #UD (no skip), Xen/HV intact"
else
    err "applied x86.c not found at $APPLIED"
fi

# ---------------------------------------------------------------------
# V. VENDOR-NEUTRAL (both exit paths route to the common handler)
# ---------------------------------------------------------------------
vendor_base=$fail
if [[ -r "${TREE}/${VMX_REL}" ]]; then
    grep -Eq '\[EXIT_REASON_VMCALL\][[:space:]]*=[[:space:]]*kvm_emulate_hypercall' "${TREE}/${VMX_REL}" \
        || err "vmx.c EXIT_REASON_VMCALL does not dispatch to kvm_emulate_hypercall"
else
    err "pristine ${VMX_REL} not found -- cannot confirm Intel path"
fi
if [[ -r "${TREE}/${SVM_REL}" ]]; then
    # Linux 7.3.11 routes SVM_EXIT_VMMCALL through vmmcall_interception(), which
    # performs the nested #UD check before calling the common handler.  Verify
    # both halves instead of requiring the old direct table assignment.
    awk '/^static int vmmcall_interception\(struct kvm_vcpu \*vcpu\)/{f=1} f{print} f&&/^}/{exit}' \
        "${TREE}/${SVM_REL}" | grep -q 'return kvm_emulate_hypercall(vcpu);' \
        || err "svm.c vmmcall_interception does not return kvm_emulate_hypercall"
    grep -Eq '\[SVM_EXIT_VMMCALL\][[:space:]]*=[[:space:]]*vmmcall_interception' "${TREE}/${SVM_REL}" \
        || err "svm.c SVM_EXIT_VMMCALL does not dispatch to vmmcall_interception"
else
    err "pristine ${SVM_REL} not found -- cannot confirm AMD path"
fi
# The patch itself touches ONLY x86.c (the common handler), not vmx/svm.
if grep -Eq '^\+\+\+ b/arch/x86/kvm/(vmx|svm)/' "$PATCH"; then
    err "patch edits vmx/ or svm/ -- the fix should stay in the common handler"
fi
(( fail == vendor_base )) && ok "vendor-neutral: VMCALL (vmx) + VMMCALL (svm) both use kvm_emulate_hypercall; patch is x86.c-only"

# ---------------------------------------------------------------------
# M. MODEL (algorithmic truth table: disabled no-op + scoped #UD)
# ---------------------------------------------------------------------
PY=""
for cand in python python3; do
    command -v "$cand" >/dev/null 2>&1 && { PY="$cand"; break; }
done
if [[ -n "$PY" && -f "$MODEL" && -s "$MODEL" && -r "$MODEL" ]]; then
    echo ""
    if "$PY" -I "$MODEL"; then
        ok "behavioural model passed"
    else
        err "behavioural model (vmcall-fallback-ud-model.py) reported a mismatch"
    fi
else
    printf 'SKIP: required behavioural model unavailable (python=%s, model=%s)\n' "${PY:-missing}" "$MODEL" >&2
    (( fail > 0 )) && exit 1
    exit 77
fi

echo ""
if (( fail == 0 )); then
    ok "R23 VMCALL-UD gate PASS (static + source + model; kvm.ko build/boot NOT exercised)"
    exit 0
fi
printf 'FAIL: R23 VMCALL-UD gate: %d issue(s)\n' "$fail" >&2
exit 1
