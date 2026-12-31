#!/usr/bin/env bash
# tests/check-kvm-cpuid16-forward.sh -- StealthVM R23 CPUID16 regression gate.
#
# Verifies the host CPUID timing-info (0x15/0x16) forwarding feature end to
# end at the static + source level (no kernel build / VM boot needed):
#
#   W. WIRING   -- the patch exists, is listed in the module 08 priority
#                  array AND the patches/kvm/README.md apply order, the
#                  kvm.ko param is declared in the header, modules/08 writes
#                  the modprobe.d activation, and stealthvm.conf.example
#                  carries the CPUID_TIMING_PASSTHROUGH knob.
#   O. ORDER    -- modules/08 writes the modprobe.d fragment only after
#                  build_kvm_module && install_and_reload succeeded under
#                  STEALTHVM_KVM_BUILD=1, invalidates it before the build, and
#                  removes it up front when CPUID_TIMING_PASSTHROUGH!=true.  A
#                  stock kvm.ko does not have the parameter.  All of that is one
#                  host swap, so a failed run restores the old fragment together
#                  with the old modules.  Checked on the parsed function
#                  definitions; none of them is called.
#   A. APPLY    -- against a PRISTINE Linux tree, apply
#                  00-stealthvm-params-def.patch then
#                  cpuid-timing-passthrough.patch with the project's exact
#                  tool/flags (patch -p1 -F3 -N, the modules/08 method).
#                  Both must apply; the resulting cpuid.c/stealthvm_params.c
#                  must contain the forwarding logic.
#   L. LOGIC    -- the applied cpuid.c encodes: gated by
#                  stealthvm_cpuid_timing_passthrough + !exact_only, only for
#                  0x15/0x16; max-basic-leaf guard (function > best->eax);
#                  host-support guard (cpuid_eax(0) < function); no-fabricate
#                  guard (!(h_eax|h_ebx|h_ecx|h_edx)); and that the explicit
#                  entry lookup still precedes the else-branch.
#   M. MODEL    -- tests/cpuid16-forward-model.py (algorithmic spec of the
#                  four contracted behaviours) passes.
#
# NOT verified here (needs real kernel build + VM boot): that the compiled
# kvm.ko emits these exact register values to a running guest.  The report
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
PATCH="${KDIR}/cpuid-timing-passthrough.patch"
PARAMS="${KDIR}/00-stealthvm-params-def.patch"
MOD08="${REPO_ROOT}/modules/08-kvm-patch.sh"
README="${KDIR}/README.md"
HDR="${REPO_ROOT}/include/linux/stealthvm-params.h"
CONF="${REPO_ROOT}/stealthvm.conf.example"
MODEL="${SCRIPT_DIR}/cpuid16-forward-model.py"
REL="arch/x86/kvm/cpuid.c"

fail=0
err() { printf 'FAIL: %s\n' "$*" >&2; fail=$(( fail + 1 )); }
ok()  { printf 'ok  : %s\n' "$*"; }

command -v patch >/dev/null 2>&1 || { printf 'FAIL: patch(1) not found\n' >&2; exit 2; }
for f in "$PATCH" "$PARAMS" "$MOD08" "$README" "$HDR" "$CONF"; do
    [[ -r "$f" ]] || { printf 'FAIL: missing %s\n' "$f" >&2; exit 2; }
done

echo ""
echo "R23 CPUID16 forwarding gate"
echo ""

# ---------------------------------------------------------------------
# W. WIRING (pure static -- never skips)
# ---------------------------------------------------------------------
grep -q 'patches/kvm/cpuid-timing-passthrough.patch' "$MOD08" \
    || err "modules/08 priority array does not list cpuid-timing-passthrough.patch"
grep -q 'write_cpuid16_modprobe' "$MOD08" \
    || err "modules/08 lacks write_cpuid16_modprobe (modprobe.d activation)"
grep -q 'options kvm cpuid_timing_passthrough=1' "$MOD08" \
    || err "modules/08 does not write 'options kvm cpuid_timing_passthrough=1'"
grep -q 'cpuid-timing-passthrough' "$README" \
    || err "patches/kvm/README.md apply order does not mention cpuid-timing-passthrough"
grep -q 'stealthvm_cpuid_timing_passthrough' "$HDR" \
    || err "header does not declare stealthvm_cpuid_timing_passthrough"
grep -q 'CPUID_TIMING_PASSTHROUGH' "$CONF" \
    || err "stealthvm.conf.example lacks the CPUID_TIMING_PASSTHROUGH knob"
# patch self-contains storage + export + param (S3/S4/S6 are the symbol gate's
# job; here we just assert the pieces are present in this one patch).
grep -q '^+module_param_named(cpuid_timing_passthrough,' "$PATCH" \
    || err "patch does not register module_param_named(cpuid_timing_passthrough, ...)"
grep -q '^+EXPORT_SYMBOL_FOR_KVM_INTERNAL(stealthvm_cpuid_timing_passthrough);' "$PATCH" \
    || err "patch does not EXPORT_SYMBOL_FOR_KVM_INTERNAL(stealthvm_cpuid_timing_passthrough)"
(( fail == 0 )) && ok "wiring: priority array, modprobe.d, README, header, conf, patch param"

# ---------------------------------------------------------------------
# O. ORDER (pure static -- never skips, calls no module function)
# ---------------------------------------------------------------------
# Body of modules/08 function $1 as bash re-prints it (declare -f): one command
# per line, comments dropped, so neither a commented-out call nor a reflow can
# fool the checks. The throwaway shell only defines the function.
fn_body() {
    local def
    def="$(tr -d '\r' <"$MOD08" | awk -v start="$1() {" '
        $0 == start { on = 1 }
        on          { print }
        /^}/        { on = 0 }')"
    bash --noprofile --norc -c 'eval "$1"; declare -f "$2"' _ "$def" "$1" | sed '1,2d;$d'
}
# Prefix each command of a fn_body listing with the if/else arms enclosing it:
#   <condition> > <condition> > <command>     (else arm: "else <condition>")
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
option_line='options kvm cpuid_timing_passthrough=1'
main_cmds="$(fn_body main | guarded)"                     || err "modules/08: cannot parse main()"
prune_cmds="$(fn_body prune_cpuid16_modprobe | guarded)"  || err "modules/08: cannot parse prune_cpuid16_modprobe()"
write_cmds="$(fn_body write_cpuid16_modprobe | guarded)"  || err "modules/08: cannot parse write_cpuid16_modprobe()"
build_cmds="$(fn_body build_kvm_module | guarded)"        || err "modules/08: cannot parse build_kvm_module()"

# O1. One writer, called from one place: after build and install in the build arm.
code="$(tr -d '\r' <"$MOD08" | grep -v '^[[:space:]]*#')"
count() { grep -cE -- "$1" <<<"$code" || true; }
[[ "$(count '/etc/modprobe\.d/kvm-stealthvm-cpuid16\.conf')" == 1 \
   && "$(count 'tee .*CPUID16_MODPROBE_CONF')" == 1 \
   && "$NL$write_cmds$NL" == *"$NL$option_line$NL"* ]] \
    || err "modules/08: the fragment must be written by write_cpuid16_modprobe() only"
[[ "$(count 'write_cpuid16_modprobe')" == 2 ]] \
    || err "modules/08: write_cpuid16_modprobe must have exactly one definition and one call"
write_ln="$(grep -nF '> write_cpuid16_modprobe' <<<"$main_cmds" | cut -d: -f1 || true)"
install_ln="$(grep -nF '> install_and_reload' <<<"$main_cmds" | cut -d: -f1 || true)"
build_ln="$(grep -nF '> build_kvm_module || die ' <<<"$main_cmds" | cut -d: -f1 || true)"
if [[ -z "$write_ln" || -z "$install_ln" || -z "$build_ln" ]] \
   || (( write_ln <= install_ln || install_ln <= build_ln )); then
    err "main() must call write_cpuid16_modprobe only after STEALTHVM_KVM_BUILD=1 build and install succeed"
fi

# O2. The build arm is one host swap. It opens with begin_host_swap, which saves the
#     fragment and arms its restore, and then invalidates the fragment: a failed or
#     interrupted build/install never leaves a new one behind, nor loses the old.
#     commit_host_swap comes last, after every writer.
#     (tests/check-kvm-source-tree.sh runs these failures in a sandbox.)
arm_cmds="$(awk -v arm="$build_arm > " 'index($0, arm) == 1 { print substr($0, length(arm) + 1) }' <<<"$main_cmds")"
[[ "$arm_cmds" == "begin_host_swap${NL}remove_cpuid16_modprobe "* ]] \
    || err "main() must open the build arm with begin_host_swap, then remove_cpuid16_modprobe, before build_kvm_module"
[[ "$arm_cmds" == *"${NL}commit_host_swap" && "$(grep -cF 'commit_host_swap' <<<"$arm_cmds" || true)" == 1 ]] \
    || err "main() must call commit_host_swap once, as the last step of the build arm"

# O3. Failures stop the build arm before the writer. AR-29/AR-31 make build
#     and install fail closed (die or explicit return), so the writer is not
#     reached on an unsuccessful install.
[[ "$build_cmds" == *" > return 1"* ]] \
    || err "build_kvm_module() must return 1 when make fails"
[[ "$main_cmds" == *"$build_arm > build_kvm_module || die "* ]] \
    || err "main() must stop on build_kvm_module failure before install/write"
install_body="$(fn_body install_and_reload)" || err "modules/08: cannot parse install_and_reload()"
grep -q 'die ' <<<"$install_body" \
    || err "install_and_reload() must fail closed (die) before the writer can run"
remove_steps="$(fn_body remove_cpuid16_modprobe | guarded | grep '^sudo ' || true)"
[[ "$remove_steps" == *" || die "* ]] \
    || err "remove_cpuid16_modprobe(): sudo rm step needs '|| die'"

# O4. The patch-only arm tells the operator when the option will be activated.
patch_only="$(grep -F "else $build_arm > " <<<"$main_cmds" || true)"
grep -q '> log_info .*\$CPUID16_MODPROBE_CONF' <<<"$patch_only" \
    || err "patch-only path must log that the fragment is written after build + install"

# O5. Knob off: removed before the KVM_PATCH gate and any step that can die,
#     and refused by the writer. The writer also refuses a kvm.ko without the
#     parameter (e.g. the legacy-sed path, which skips the patch).
[[ "${main_cmds%%"$NL"*}" == "prune_cpuid16_modprobe" ]] \
    || err "main() must start with an unconditional prune_cpuid16_modprobe"
[[ "$NL$prune_cmds" == *"$NL"'[[ "${CPUID_TIMING_PASSTHROUGH:-true}" != "true" ]] > remove_cpuid16_modprobe '* ]] \
    || err "prune_cpuid16_modprobe() must remove the fragment when CPUID_TIMING_PASSTHROUGH!=true"
before_write="$NL${write_cmds%%sudo tee *}"
[[ "$before_write" == *"$NL"'[[ "${CPUID_TIMING_PASSTHROUGH:-true}" == "true" ]] || return 0'"$NL"* ]] \
    || err "write_cpuid16_modprobe() must return before writing when CPUID_TIMING_PASSTHROUGH!=true"
[[ "$before_write" == *"$NL"'! cpuid16_param_supported > return 0'"$NL"* ]] \
    || err "write_cpuid16_modprobe() must return before writing when the installed kvm.ko lacks the parameter"
(( fail == order_base )) && ok "order: fragment removed up front, written only after build && install succeed"

# ---------------------------------------------------------------------
# Resolve a pristine Linux tree (needs arch/x86/kvm/cpuid.c).
# ---------------------------------------------------------------------
TREE="${1:-${STEALTHVM_PRISTINE_LINUX:-${KVM_TREE:-}}}"
if [[ -z "$TREE" ]]; then
    for cand in "${REPO_ROOT}/.cache/linux-7.3.11" "${REPO_ROOT}/reference/linux"; do
        [[ -r "${cand}/${REL}" ]] && { TREE="$cand"; break; }
    done
fi
if [[ -z "$TREE" || ! -r "${TREE}/${REL}" ]]; then
    cat >&2 <<EOF
SKIP: R23 CPUID16 apply gate could NOT verify -- no pristine Linux tree with
      ${REL}. Provide: \$1, STEALTHVM_PRISTINE_LINUX=/path, KVM_TREE=/path,
      .cache/linux-7.3.11, or reference/linux.
      (exit 77 = prerequisite unavailable, NOT a pass.)
EOF
    # Wiring already checked; honour its result but mark overall un-verified.
    (( fail > 0 )) && exit 1
    exit 77
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/cpuid16-forward.XXXXXX")"
trap 'rm -rf -- "$WORK"' EXIT
mkdir -p "$WORK/arch/x86/kvm"
cp -- "${TREE}/${REL}" "$WORK/$REL"

printf '  tree  : %s\n' "$TREE"
printf '  order : 00-stealthvm-params-def.patch -> cpuid-timing-passthrough.patch\n'
echo ""

# ---------------------------------------------------------------------
# A. APPLY (modules/08 method: patch -p1 -F3 -N)
# ---------------------------------------------------------------------
if patch -p1 -F3 -N -d "$WORK" --dry-run <"$PARAMS" >/dev/null 2>&1; then
    patch -p1 -F3 -N -d "$WORK" --silent <"$PARAMS" >/dev/null 2>&1 \
        || err "00-stealthvm-params-def.patch failed to apply (real)"
else
    err "00-stealthvm-params-def.patch dry-run failed against pristine tree"
fi

# Strict zero-fuzz reference check via git apply, run on the baseline BEFORE
# patch -F3 mutates the tree (informational: patch -F3 below is the
# authoritative modules/08 production path; git apply's zero-fuzz outcome
# depends on the platform's CR handling of the baseline, so a non-clean
# result here is NOT a failure).
if command -v git >/dev/null 2>&1; then
    if git -C "$WORK" apply -p1 --check "$PATCH" >/dev/null 2>&1; then
        ok "git apply --check (zero-fuzz) clean on baseline"
    else
        printf 'note: git apply --check not zero-fuzz here; patch -F3 (below) is authoritative\n'
    fi
fi

if patch -p1 -F3 -N -d "$WORK" --dry-run <"$PATCH" >/dev/null 2>&1; then
    ok "cpuid-timing-passthrough.patch dry-run applies (patch -F3 -N)"
    patch -p1 -F3 -N -d "$WORK" --silent <"$PATCH" >/dev/null 2>&1 \
        || err "cpuid-timing-passthrough.patch failed to apply (real)"
else
    err "cpuid-timing-passthrough.patch dry-run FAILED against pristine+params tree"
fi

CPUID_APPLIED="$WORK/arch/x86/kvm/cpuid.c"
VP_APPLIED="$WORK/arch/x86/kvm/stealthvm_params.c"

# ---------------------------------------------------------------------
# L. LOGIC (assert the applied source encodes the contract)
# ---------------------------------------------------------------------
if [[ -r "$CPUID_APPLIED" ]]; then
    grep -q 'stealthvm_cpuid_forward_timing_leaf' "$CPUID_APPLIED" \
        || err "applied cpuid.c lacks stealthvm_cpuid_forward_timing_leaf()"
    grep -Eq 'else if \(!exact_only &&' "$CPUID_APPLIED" \
        || err "forwarding else-if is not gated on !exact_only"
    grep -q 'READ_ONCE(stealthvm_cpuid_timing_passthrough)' "$CPUID_APPLIED" \
        || err "forwarding else-if is not gated on stealthvm_cpuid_timing_passthrough"
    grep -q 'function == 0x15 || function == 0x16' "$CPUID_APPLIED" \
        || err "forwarding else-if does not target exactly 0x15/0x16"
    grep -q 'function > best->eax' "$CPUID_APPLIED" \
        || err "helper lacks the guest max-basic-leaf guard (function > best->eax)"
    grep -q 'cpuid_eax(0) < function' "$CPUID_APPLIED" \
        || err "helper lacks the host-support guard (cpuid_eax(0) < function)"
    grep -q 'h_eax | h_ebx | h_ecx | h_edx' "$CPUID_APPLIED" \
        || err "helper lacks the no-fabricate guard (!(h_eax|h_ebx|h_ecx|h_edx))"
    # explicit-entry-first: the pristine lookup must still precede our branch.
    grep -q 'entry = kvm_find_cpuid_entry_index(vcpu, function, index);' "$CPUID_APPLIED" \
        || err "explicit-entry lookup (kvm_find_cpuid_entry_index) missing before else-branch"
    (( fail == 0 )) && ok "applied cpuid.c encodes: gate + 0x15/0x16 + maxleaf + host + no-fabricate + explicit-first"
else
    err "applied cpuid.c not found at $CPUID_APPLIED"
fi

if [[ -r "$VP_APPLIED" ]]; then
    grep -q 'bool stealthvm_cpuid_timing_passthrough __read_mostly;' "$VP_APPLIED" \
        || err "applied stealthvm_params.c lacks the storage definition"
    grep -q 'module_param_named(cpuid_timing_passthrough,' "$VP_APPLIED" \
        || err "applied stealthvm_params.c lacks the module_param registration"
    ok "applied stealthvm_params.c defines storage + module_param"
else
    err "applied stealthvm_params.c not found (00 patch did not create it?)"
fi

# ---------------------------------------------------------------------
# M. MODEL (algorithmic behavioural spec)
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
        err "behavioural model (cpuid16-forward-model.py) reported a mismatch"
    fi
else
    printf 'SKIP: required behavioural model unavailable (python=%s, model=%s)\n' "${PY:-missing}" "$MODEL" >&2
    (( fail > 0 )) && exit 1
    exit 77
fi

echo ""
if (( fail == 0 )); then
    ok "R23 CPUID16 gate PASS (static + source + model; kvm.ko build/boot NOT exercised)"
    exit 0
fi
printf 'FAIL: R23 CPUID16 gate: %d issue(s)\n' "$fail" >&2
exit 1
