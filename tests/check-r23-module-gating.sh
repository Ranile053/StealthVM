#!/usr/bin/env bash
# tests/check-r23-module-gating.sh -- StealthVM R23 remediation (Item 3/4)
#
# Static (pre-apply) regression checks for the R23 module-gating fixes:
#   mod15  stock 'options kvm ignore_msrs=...' stays unconditional; the
#          patch-only stealthvm_* block is gated on KVM_PATCH (as module 19).
#   mod17  hv_write_modprobe_conf early-returns when KVM_PATCH!=true; the
#          top-level TLFS-v8 drop-in is additionally gated on KVM_PATCH.
#   mod24  fastpath_shape_enabled param lives in kvm_intel (vmx.c), so the
#          live write targets /sys/module/kvm_intel/...; fp_profile_to_int
#          accepts spr/SPR/4.
#   mod30  the five 0444 TLFS-v9 params can only be set at kvm load via
#          /etc/modprobe.d -- not by writing read-only sysfs. Module 30 now
#          emits the two correctly-named cpuid params (40000005/6) through a
#          KVM_PATCH-gated drop-in; the misspelled v9_cpuid_ext / v9_crash_ctl
#          names and the read-only sysfs push are gone.
#   mod06  invalid '-no-hpet' qemu:arg removed (QEMU 9.0+; pinned 11.0.3).
#   ps1    guest/cleanup.ps1 defers Win32_Product enumeration (MSI self-heal
#          side effect) to the -Apply branch; the default path is read-only.
#
# Exit: 0 pass / 1 fail / 2 could-not-verify (a required anchor not found).
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"

fail=0
err() { printf 'FAIL: %s\n' "$*" >&2; fail=$(( fail + 1 )); }
ok()  { printf 'ok  : %s\n' "$*"; }

M15="${REPO_ROOT}/modules/15-pmu-lbr-hardening.sh"
M17="${REPO_ROOT}/modules/17-hv-msr-hardening.sh"
M24="${REPO_ROOT}/modules/24-fastpath-nested.sh"
M29="${REPO_ROOT}/modules/29-profile-coherence.sh"
M30="${REPO_ROOT}/modules/30-hv-v9-persona.sh"
M06="${REPO_ROOT}/modules/06-xml-generate.sh"
PS1="${REPO_ROOT}/guest/cleanup.ps1"
for f in "$M15" "$M17" "$M24" "$M29" "$M30" "$M06" "$PS1"; do
    [[ -r "$f" ]] || { echo "FAIL: missing $f" >&2; exit 2; }
done

# First matching line number (fixed string), empty if none. set -e / pipefail safe.
lno() { local n; n="$(grep -m1 -nF -- "$2" "$1" 2>/dev/null | cut -d: -f1)" || true; printf '%s' "$n"; }

# ---- mod15: stock line unconditional, stealthvm_* gated on KVM_PATCH --------
s15=$(lno "$M15" "options kvm ignore_msrs=1 report_ignored_msrs=0 enable_pmu=1")
g15=$(lno "$M15" 'if [[ "${KVM_PATCH:-false}" == "true" ]]; then')
m15=$(lno "$M15" "stealthvm_mtrr_vcnt=")
if [[ -z "$s15" || -z "$g15" || -z "$m15" ]]; then
    err "mod15: missing anchor (stock=$s15 gate=$g15 mtrr=$m15)"
elif (( s15 < g15 && g15 < m15 )); then
    ok "mod15: stock 'options kvm' line unconditional; stealthvm_* block gated on KVM_PATCH"
else
    err "mod15: expected stock($s15) < KVM_PATCH gate($g15) < stealthvm_mtrr($m15)"
fi

# ---- mod17: early-return guard before the stealthvm_hv_* options line -------
g17=$(lno "$M17" 'if [[ "${KVM_PATCH}" != "true" ]]; then')
o17=$(lno "$M17" "options kvm stealthvm_hv_enable=1")
if [[ -z "$g17" || -z "$o17" ]]; then
    err "mod17: missing anchor (guard=$g17 options=$o17)"
elif (( g17 < o17 )); then
    ok "mod17: hv_write_modprobe_conf early-returns on KVM_PATCH!=true before writing stealthvm_hv_* options"
else
    err "mod17: KVM_PATCH guard($g17) must precede stealthvm_hv_enable options line($o17)"
fi
if [[ -n "$(lno "$M17" 'if [[ "$STEALTHVM_HV_TLFS_V8" == "1" && "${KVM_PATCH}" == "true" ]]; then')" ]]; then
    ok "mod17: TLFS-v8 drop-in additionally gated on KVM_PATCH"
else
    err "mod17: TLFS-v8 block not gated on KVM_PATCH (patch-only stealthvm_hv_tlfs_v8)"
fi

# ---- mod24: kvm_intel param path + spr/4 profile ---------------------------
if [[ -n "$(lno "$M24" '/sys/module/kvm_intel/parameters/stealthvm_fastpath_shape_enabled')" ]]; then
    ok "mod24: fastpath_shape_enabled live write targets kvm_intel"
else
    err "mod24: fastpath_shape_enabled write does not target /sys/module/kvm_intel/parameters"
fi
if [[ -n "$(lno "$M24" '/sys/module/kvm/parameters/stealthvm_fastpath_shape_enabled')" ]]; then
    err "mod24: stale /sys/module/kvm/parameters/stealthvm_fastpath_shape_enabled path still present"
else
    ok "mod24: no stale kvm (non-intel) path for fastpath_shape_enabled"
fi
if [[ -n "$(lno "$M24" 'spr|SPR|4)')" ]]; then
    ok "mod24: fp_profile_to_int accepts spr/SPR/4"
else
    err "mod24: fp_profile_to_int missing spr/SPR/4 case"
fi

# ---- mod29: c741 -> spr family ---------------------------------------------
if [[ -n "$(lno "$M29" "[c741]='spr'")" && -z "$(lno "$M29" "[c741]='icx'")" ]]; then
    ok "mod29: c741 chipset maps to spr (not icx)"
else
    err "mod29: c741 must map to 'spr' and not 'icx'"
fi

# ---- mod30: correct 0444 cpuid names via KVM_PATCH-gated drop-in -----------
if grep -Eq "options kvm .*stealthvm_hv_cpuid_40000005=.*stealthvm_hv_cpuid_40000006=" "$M30"; then
    ok "mod30: emits correctly-named cpuid 0x40000005/6 params in an 'options kvm' line"
else
    err "mod30: missing 'options kvm ... stealthvm_hv_cpuid_40000005= ... stealthvm_hv_cpuid_40000006=' line"
fi
# Misspelled names may appear only in explanatory comments, never in code.
# Strip full-line comments (first non-space char is '#') before matching.
if grep -vE '^[[:space:]]*#' "$M30" | grep -Eq 'stealthvm_hv_v9_(cpuid_ext|crash_ctl)'; then
    err "mod30: misspelled param name (v9_cpuid_ext / v9_crash_ctl) used in code"
else
    ok "mod30: no misspelled v9_cpuid_ext / v9_crash_ctl names in code"
fi
if [[ -n "$(lno "$M30" 'if [[ "${KVM_PATCH}" != "true" ]]; then')" ]]; then
    ok "mod30: cpuid drop-in gated on KVM_PATCH"
else
    err "mod30: cpuid drop-in not gated on KVM_PATCH"
fi
# The read-only sysfs push + its false success log must be gone (comments ok).
if grep -vE '^[[:space:]]*#' "$M30" | grep -Fq '/sys/module/kvm/parameters'; then
    err "mod30: still writes read-only /sys/module/kvm/parameters in code"
else
    ok "mod30: no live /sys/module/kvm/parameters writes remain"
fi

# ---- mod06: invalid -no-hpet qemu:arg removed ------------------------------
if grep -Fq "qemu:arg value='-no-hpet'" "$M06"; then
    err "mod06: invalid '-no-hpet' qemu:arg still emitted (removed in QEMU 9.0; pinned 11.0.3)"
else
    ok "mod06: no '-no-hpet' qemu:arg (HPET off via <timer> element)"
fi

# ---- cleanup.ps1: Win32_Product deferred to -Apply -------------------------
if grep -Fq 'CurrentVersion\Uninstall' "$PS1"; then
    ok "cleanup.ps1: read-only Uninstall-registry detection present"
else
    err "cleanup.ps1: missing read-only Uninstall-registry detection"
fi
a_ps=$(lno "$PS1" '$agents = @(')
w_ps=$(lno "$PS1" 'Get-WmiObject Win32_Product')
if [[ -z "$a_ps" || -z "$w_ps" ]]; then
    err "cleanup.ps1: missing anchor (agents=$a_ps win32=$w_ps)"
else
    verdict=$(awk -v a="$a_ps" -v w="$w_ps" '
        NR>a && NR<w {
            if (index($0,"if (-not $Apply)")>0) guard=NR
            if (index($0,"continue")>0 && guard>0 && cont==0) cont=NR
        }
        END { if (guard>0 && cont>0 && guard<cont) print "OK"; else print "BAD:guard="guard":cont="cont }
    ' "$PS1")
    if [[ "$verdict" == "OK" ]]; then
        ok "cleanup.ps1: default path short-circuits (-not \$Apply -> continue) before Win32_Product enumeration"
    else
        err "cleanup.ps1: Win32_Product enumeration not deferred behind -Apply ($verdict)"
    fi
fi

if (( fail == 0 )); then
    ok "r23 module-gating gate: all Item 3/4 invariants hold"
    exit 0
fi
printf 'FAIL: check-r23-module-gating: %d issue(s)\n' "${fail}" >&2
exit 1
