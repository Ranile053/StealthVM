#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# modules/38-amd-rapl.sh -- StealthVM R20 F4 dedicated AMD RAPL operator overrides.
#
# PURPOSE
#   Pushes one value, the package TDP in microwatts, into a running patched
#   kvm.ko:
#
#     /sys/module/kvm/parameters/stealthvm_amd_rapl_tdp_uw   uint 0644
#         feeds the RAPL energy accumulator (patches/kvm/amd-rapl.patch;
#         built-in default 360000000 = Genoa 9654).
#
#   The amd_rapl_taskspec and amd_rapl_canonical toggles that this module once
#   wrote are gone from the KVM patches. Nothing here reads
#   STEALTHVM_AMD_RAPL_TASKSPEC or STEALTHVM_AMD_RAPL_CANONICAL any more.
#
#   modules/36-amd-platform.sh owns the boot value: with STEALTHVM_AMD_RAPL=1 it
#   writes /etc/modprobe.d/stealthvm-amd.conf from the profile's
#   STEALTHVM_PROFILE_TDP_UW, and kvm.ko reads that when it loads. A value pushed
#   here lasts until the next kvm.ko load; run this module again to set it again.
#
# OPERATOR CONTRACT
#   STEALTHVM_AMD_RAPL_TDP_UW    empty by default: leave the kvm.ko value alone.
#                                When set (e.g. 400000000 = 400 W) it is written
#                                as is and takes effect on the next guest read of
#                                MSR 0xC001029A / 0xC001029B.
#
# RESULT
#   The last line says what happened, because a push that is not possible yet is
#   not an error:
#     result=applied        the value was written                      exit 0
#     result=not-requested  STEALTHVM_AMD_RAPL_TDP_UW is empty          exit 0
#     result=deferred       kvm.ko without this parameter, no change   exit 0
#     result=failed         the parameter exists but refused the value exit 74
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
#   * Patched kvm.ko loaded. Without it the parameter does not exist and the
#     push is deferred with a warning, so the AMD bundle can run before the
#     operator has rebuilt kvm.ko.
#
# IDEMPOTENCY
#   Writing the same value twice changes nothing, and no other file is written.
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
# unset STEALTHVM_PROFILE_NAME means module 00 has not run, and fails
# loudly so the operator is pointed at the right step.
: "${STEALTHVM_PROFILE_NAME:?${MODULE_NAME}: STEALTHVM_PROFILE_NAME unset (run modules/00-profile-env.sh first)}"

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

# ── Operator switch ────────────────────────────────────────────
: "${STEALTHVM_AMD_RAPL_TDP_UW:=}"

# The name must equal the first argument of module_param_named() in
# patches/kvm/amd-rapl.patch.
SYSFS_TDP_UW="/sys/module/kvm/parameters/stealthvm_amd_rapl_tdp_uw"

# ── Preflight ──────────────────────────────────────────────────
# A non-root invocation is a configuration bug, not a sysfs-absence
# condition, so fail loudly (exit 65 = EX_DATAERR equivalent used by
# m37 for "operator error with actionable fix").
if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
    log_err "${MODULE_NAME}: must run as root to write /sys/module/kvm/parameters/* (try: sudo ./install.sh --module 38-amd-rapl.sh)"
    exit 65
fi

# ── Apply the override ─────────────────────────────────────────
if [[ -z "${STEALTHVM_AMD_RAPL_TDP_UW}" ]]; then
    result=not-requested
    log_info "${MODULE_NAME}: STEALTHVM_AMD_RAPL_TDP_UW unset; leaving kvm.ko default in effect (seeded by modules/36-amd-platform.sh modprobe.d from STEALTHVM_PROFILE_TDP_UW)"
elif [[ ! -e "${SYSFS_TDP_UW}" ]]; then
    result=deferred
    log_warn "${MODULE_NAME}: ${SYSFS_TDP_UW} absent (patched kvm.ko not loaded or amd-rapl.patch not applied); nothing was written"
elif printf '%s' "${STEALTHVM_AMD_RAPL_TDP_UW}" > "${SYSFS_TDP_UW}"; then
    result=applied
    log_info "${MODULE_NAME}: amd_rapl_tdp_uw=${STEALTHVM_AMD_RAPL_TDP_UW} -> ${SYSFS_TDP_UW}"
else
    log_err "${MODULE_NAME}: result=failed; '${STEALTHVM_AMD_RAPL_TDP_UW}' was not written to ${SYSFS_TDP_UW}"
    exit 74
fi

log_info "${MODULE_NAME}: done result=${result} (profile=${STEALTHVM_PROFILE_NAME})"
exit 0
