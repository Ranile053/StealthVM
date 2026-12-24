#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# modules/38-amd-rapl.sh -- StealthVM R20 F4 dedicated AMD RAPL operator overrides.
#
# PURPOSE
#   AMD RAPL emulation (patches/kvm/amd-rapl.patch +
#   patches/kvm/00-stealthvm-params-def.patch) exposes three operator-time
#   knobs under /sys/module/kvm/parameters/ once the patched kvm.ko is
#   loaded:
#
#     stealthvm_amd_rapl_tdp_uw   uint  0644   package TDP in microwatts
#                                              (feeds the RAPL energy
#                                              accumulator; see
#                                              patches/kvm/amd-rapl.patch
#                                              STEALTHVM_PROFILE_TDP_UW_DEFAULT
#                                              = 360000000 = Genoa 9654).
#     amd_rapl_taskspec            bool  0644   per-task AMD RAPL energy
#                                              accounting toggle.
#     amd_rapl_canonical           bool  0644   canonical AMD Milan RAPL
#                                              UNIT toggle (0 = host
#                                              passthrough, 1 = canonical).
#
#   modules/36-amd-platform.sh writes the initial values to
#   /etc/modprobe.d/stealthvm-amd.conf so kvm.ko picks them up at insmod,
#   with the per-profile STEALTHVM_PROFILE_TDP_UW from templates/
#   profile-corpus.sh seeding the TDP line (R19 F6 wired that corpus
#   plumbing + m36 printf line). The modprobe.d path only takes effect on
#   module load, so an operator that wants to flip canonical/taskspec at
#   runtime, or pin a non-corpus TDP without reloading kvm.ko, previously
#   had to echo to sysfs by hand. R20 F4 ships this as a first-class
#   module so the values are logged and the knobs are reachable from
#   `install.sh --module 38-amd-rapl.sh` with the same gate shape as the
#   rest of the AMD stack (profile gate + shared vendor_rewrite gate
#   from lib/profile-env.sh).
#
#   The modprobe.d writer in m36 stays authoritative for first-boot /
#   post-reload semantics; m38 layers the live sysfs push on top. The two
#   paths never contradict -- an operator that clears STEALTHVM_AMD_RAPL_
#   TDP_UW here leaves the m36 modprobe default in effect (because an
#   empty var is a no-op write), and an operator that pins a value here
#   wins only until the next kvm.ko reload, at which point the m36
#   default is reinstated (and m38 can be rerun to re-pin).
#
# OPERATOR CONTRACT
#   STEALTHVM_AMD_RAPL_TDP_UW    empty by default. When set (e.g.
#                                400000000 = 400 W), the value is written
#                                verbatim to /sys/module/kvm/parameters/
#                                stealthvm_amd_rapl_tdp_uw and takes
#                                effect on the next guest MSR read
#                                against 0xC001029A / 0xC001029B. Empty
#                                means "leave the kvm.ko default alone"
#                                (that default is in turn seeded by m36
#                                from the per-profile corpus; see
#                                templates/profile-corpus.sh
#                                STEALTHVM_PROFILE_TDP_UW rows).
#   STEALTHVM_AMD_RAPL_TASKSPEC  default 0. Writes "1"/"0" to
#                                /sys/module/kvm/parameters/amd_rapl_
#                                taskspec so per-task AMD RAPL energy
#                                accounting can be flipped live for
#                                debugging without rebuilding kvm.ko.
#   STEALTHVM_AMD_RAPL_CANONICAL default 1. Writes "1"/"0" to
#                                /sys/module/kvm/parameters/amd_rapl_
#                                canonical so the canonical AMD Milan
#                                RAPL UNIT (vs host passthrough) can be
#                                toggled live.
#
# PROFILE GATE
#   Short-circuits with exit 0 when STEALTHVM_PROFILE_NAME is not an AMD
#   base-family profile (genoa / bergamo / siena / turin, incl. SKU
#   suffixes). Also uses the shared vendor_rewrite gate
#   stealthvm_require_vendor_rewrite_active -- the same helper that
#   modules 32 / 33 / 35 / 36 / 37 adopted in R16 F8 -- so m38 can never
#   run on a profile where R3 vendor rewrite has not been opted in.
#
# PREREQUISITES
#   * root (sysfs nodes under /sys/module/kvm/parameters/ are root-only
#     for 0644 writes).
#   * Patched kvm.ko loaded. On a system where kvm.ko is not patched or
#     is not loaded yet (STEALTHVM_* knobs absent from sysfs), each
#     write-site is skipped with a warning rather than exiting non-zero;
#     this matches the module 19 / 24 / 28 best-effort pattern so
#     `install.sh --full` can run m38 before the operator has rebuilt
#     kvm.ko (the subsequent m08 run + reboot picks the values back up
#     through the m36 modprobe.d entries).
#
# IDEMPOTENCY
#   Writing the same value twice is a no-op (bool and uint module params
#   simply overwrite their backing C storage; there is no snapshot/
#   restore to clean up afterwards and no sentinel file is written).
#
# NON-GOALS
#   * Reading the current sysfs value back for verification (the kernel's
#     own module_param write+read is race-free at the sysfs layer, and a
#     post-write readback would just mirror what we just wrote).
#   * Writing the modprobe.d entries -- that's modules/36-amd-platform.sh's
#     job, and it must persist across kvm.ko reloads whether m38 has ever
#     run or not. R20 F4 keeps that separation: m36 owns modprobe.d (boot
#     + reload bootstrap), m38 owns the live sysfs push (operator-time).

set -Eeuo pipefail

if [[ -z "${STEALTHVM_ROOT:-}" ]]; then
    _self="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
    if [[ -r "${_self}/lib/common.sh" ]]; then
        STEALTHVM_ROOT="${_self}"
    else
        STEALTHVM_ROOT="/opt/stealthvm"
    fi
    unset _self
fi
# shellcheck source=../lib/common.sh
source "${STEALTHVM_ROOT}/lib/common.sh"
# lib/common.sh sources lib/profile-env.sh (R14 M24) so
# stealthvm_require_vendor_rewrite_active is already in scope; source it
# again defensively for minimal bundles that strip the profile-env hook
# out of common.sh. Matches modules/37-amd-ibs-shaping.sh:93-99.
# shellcheck source=../lib/profile-env.sh
source "${STEALTHVM_ROOT}/lib/profile-env.sh"

MODULE_NAME="38-amd-rapl"
log_info "${MODULE_NAME}: starting"

# ── Profile gate ───────────────────────────────────────────────
# Matches the gate shape modules/37-amd-ibs-shaping.sh uses: require the
# profile to be an AMD base family (genoa/bergamo/siena/turin, with or
# without a SKU suffix). Intel profiles short-circuit with exit 0; an
# unset STEALTHVM_PROFILE_NAME is a module-11 ordering bug and fails
# loudly so the operator is pointed at the right step.
: "${STEALTHVM_PROFILE_NAME:?${MODULE_NAME}: STEALTHVM_PROFILE_NAME unset (run modules/11-cpuid-hardening.sh first)}"

case "${STEALTHVM_PROFILE_NAME}" in
    genoa*|bergamo*|siena*|turin*)
        ;;
    *)
        log_info "${MODULE_NAME}: profile '${STEALTHVM_PROFILE_NAME}' is not AMD; nothing to do"
        exit 0
        ;;
esac

# ── Shared vendor_rewrite gate (modules 32/33/35/36/37 use the same helper) ──
# lib/profile-env.sh::stealthvm_require_vendor_rewrite_active refuses
# unless STEALTHVM_VENDOR_REWRITE=1 is in profile-env; templates/
# profile-corpus.sh::profile_lookup_amd exports that scalar for AMD
# rows only, so Intel profiles that somehow slip past the case match
# above (operator-forced env, cross-vendor misconfig) still get stopped
# here.
if ! stealthvm_require_vendor_rewrite_active "${MODULE_NAME}"; then
    log_info "${MODULE_NAME}: vendor_rewrite gate closed; skipping AMD RAPL overrides"
    exit 0
fi

# ── Operator switches ──────────────────────────────────────────
# All three knobs back a module_param_named() entry in
# patches/kvm/amd-rapl.patch (TDP_UW) or patches/kvm/00-stealthvm-
# params-def.patch (taskspec, canonical). Default 0 for TASKSPEC,
# 1 for CANONICAL mirrors conf/stealthvm.conf.d/30-r11-amd.conf (R11
# shipped those as the install-time defaults); TDP_UW is empty by
# default so the kvm.ko default (= per-profile STEALTHVM_PROFILE_TDP_UW
# that m36 baked into /etc/modprobe.d/stealthvm-amd.conf) stays in
# effect unless the operator explicitly overrides.
: "${STEALTHVM_AMD_RAPL_TDP_UW:=}"
: "${STEALTHVM_AMD_RAPL_TASKSPEC:=0}"
: "${STEALTHVM_AMD_RAPL_CANONICAL:=1}"

# ── Sysfs paths ────────────────────────────────────────────────
# NB: TDP_UW keeps the full stealthvm_ prefix because the module_param_
# named() in patches/kvm/amd-rapl.patch declares it that way
# (`module_param_named(stealthvm_amd_rapl_tdp_uw, ..., uint, 0644)`);
# the taskspec/canonical bool params drop the prefix at the userspace
# layer per the R12.1 B9-N validator namespace carve-out documented in
# patches/kvm/00-stealthvm-params-def.patch (module_param_named(amd_
# rapl_taskspec, stealthvm_amd_rapl_taskspec, bool, 0644)). These three
# sysfs names are the first arg of each module_param_named() and MUST
# NOT be abbreviated (modprobe / sysfs silently ignore a write to a
# non-existent attribute, which would mask a real breakage).
SYSFS_TDP_UW="/sys/module/kvm/parameters/stealthvm_amd_rapl_tdp_uw"
SYSFS_TASKSPEC="/sys/module/kvm/parameters/amd_rapl_taskspec"
SYSFS_CANONICAL="/sys/module/kvm/parameters/amd_rapl_canonical"

# ── Preflight ──────────────────────────────────────────────────
# A non-root invocation is a configuration bug, not a sysfs-absence
# condition, so fail loudly (exit 65 = EX_DATAERR equivalent used by
# m37 for "operator error with actionable fix").
if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
    log_err "${MODULE_NAME}: must run as root to write /sys/module/kvm/parameters/* (try: sudo ./install.sh --module 38-amd-rapl.sh)"
    exit 65
fi

# ── Apply overrides ────────────────────────────────────────────
# apply_sysfs writes a single parameter if the path exists and is
# writable, logging each outcome. Missing-path and failed-write cases
# are warn-only so a run on an unpatched / unloaded kvm.ko surfaces
# the problem without aborting a multi-knob push half-way through --
# matches modules/19-rdtsc-shaping.sh:201-218 and
# modules/28-sidechan-msrs.sh:202-214 best-effort live-push shape.
apply_sysfs() {
    local path="$1" value="$2" label="$3"
    if [[ ! -e "${path}" ]]; then
        log_warn "${MODULE_NAME}: ${path} absent (patched kvm.ko not loaded or amd-rapl.patch not applied); skipping ${label} push"
        return 0
    fi
    if [[ ! -w "${path}" ]]; then
        log_warn "${MODULE_NAME}: ${path} not writable; skipping ${label} push"
        return 0
    fi
    if ! printf '%s' "${value}" > "${path}" 2>/dev/null; then
        log_warn "${MODULE_NAME}: write '${value}' -> ${path} failed; ${label} unchanged"
        return 0
    fi
    log_info "${MODULE_NAME}: ${label}=${value} -> ${path}"
}

# TDP_UW: empty default means "leave the kvm.ko default alone". We
# explicitly log the no-op case so an operator who expected an override
# can see from the module output that the var was unset.
if [[ -n "${STEALTHVM_AMD_RAPL_TDP_UW}" ]]; then
    apply_sysfs "${SYSFS_TDP_UW}" "${STEALTHVM_AMD_RAPL_TDP_UW}" "amd_rapl_tdp_uw"
else
    log_info "${MODULE_NAME}: STEALTHVM_AMD_RAPL_TDP_UW unset; leaving kvm.ko default in effect (seeded by modules/36-amd-platform.sh modprobe.d from STEALTHVM_PROFILE_TDP_UW)"
fi

# Bool toggles: always write because they have operator-time defaults.
# The kvm module_param backing is bool, so writing "0" or "1" (or "Y"/
# "N") is accepted; "1"/"0" matches the value we stored in the var and
# round-trips cleanly through a `cat /sys/module/kvm/parameters/...`
# readback (which yields "Y"/"N" per bool semantics -- a well-known
# idempotent asymmetry the operator can rely on).
apply_sysfs "${SYSFS_TASKSPEC}" "${STEALTHVM_AMD_RAPL_TASKSPEC}" "amd_rapl_taskspec"
apply_sysfs "${SYSFS_CANONICAL}" "${STEALTHVM_AMD_RAPL_CANONICAL}" "amd_rapl_canonical"

log_info "${MODULE_NAME}: done (profile=${STEALTHVM_PROFILE_NAME})"
exit 0
