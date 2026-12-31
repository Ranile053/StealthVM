#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# modules/34-amd-msr-shaping.sh — AMD Zen4/Zen5 MSR shaping orchestrator (R11 D3).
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
source "${STEALTHVM_ROOT}/lib/common.sh"

SYSFS=/sys/kernel/stealthvm
MODULE_NAME="34-amd-msr-shaping"
: "${STEALTHVM_PREFIX:=/opt/stealthvm}"
# H2: two-pass build/apply request sentinel. Pass-1 (patched kvm.ko not loaded)
# records this so modules 08/09 pick up amd-msr-corpus.patch on the next
# rebuild; pass-2 (sysfs present) performs the live MSR apply.
MSR_APPLY_SENTINEL="${STEALTHVM_PREFIX}/.amd-msr-apply"
log_info "${MODULE_NAME}: starting"

# L1: profile-env is written by modules/00-profile-env.sh, not module 11.
: "${STEALTHVM_PROFILE_NAME:?${MODULE_NAME}: STEALTHVM_PROFILE_NAME unset (run modules/00-profile-env.sh first)}"

case "${STEALTHVM_PROFILE_NAME}" in
  genoa*|bergamo*|siena*|turin*) ;;
  *)
    log_info "${MODULE_NAME}: profile '${STEALTHVM_PROFILE_NAME}' is not AMD; nothing to do"
    exit 0
    ;;
esac

if [[ ! -d "${SYSFS}" ]]; then
  # H2: break the m34<->m36 chicken-and-egg. /sys/kernel/stealthvm only exists
  # once the amd-msr-corpus.patch'd kvm.ko is BUILT + LOADED, but on a first
  # install that kernel does not exist yet -- and the build is triggered later
  # (module 08, keyed off sentinels that modules 34/36 write). The pre-fix code
  # hard-died here with exit 65, which under install.sh's `set -e` aborted the
  # whole AMD bundle BEFORE module 36 could request the rebuild, so the kernel
  # that would create this sysfs could never be produced. Instead, treat the
  # absence as "pass-1 / patched kvm.ko not loaded yet": stage a build+apply
  # request and defer the MSR writes to a second pass (after m08 rebuild+reload).
  # Without the request file module 08 builds a kernel without the patch, so a
  # request that could not be written is an error, not a deferred step.
  if ! { install -d -m 0755 "${STEALTHVM_PREFIX}" && : > "${MSR_APPLY_SENTINEL}" && chmod 0644 "${MSR_APPLY_SENTINEL}"; }; then
    log_err "${MODULE_NAME}: could not write the build/apply request ${MSR_APPLY_SENTINEL}; nothing is staged"
    exit 73
  fi
  log_warn "${MODULE_NAME}: ${SYSFS} absent (patched kvm.ko not loaded yet) — pass-1: staged build/apply request at ${MSR_APPLY_SENTINEL}, deferring MSR shaping"
  log_info "${MODULE_NAME}: re-run module 34 after module 08 rebuilds + reloads kvm.ko (amd-msr-corpus.patch) to apply the shaping (pass-2)"
  exit 0
fi

for knob in amd_persona amd_patch_level amd_rapl_tdp_w intel_msr_ignore; do
  if [[ ! -w "${SYSFS}/${knob}" ]]; then
    log_err "${MODULE_NAME}: required sysfs knob ${SYSFS}/${knob} missing"
    exit 65
  fi
done

if [[ "$(cat "${SYSFS}/vendor_rewrite" 2>/dev/null || echo 0)" != "1" ]]; then
  # R16 F7 C: honour STEALTHVM_ALLOW_CROSS_VENDOR as an operator-attested
  # bypass. Semantics per conf/stealthvm.conf.d/30-r11-amd.conf: Intel host
  # running AMD persona (full R13 MSR shim not yet shipped). When set, this
  # downgrades the hard refusal to a warning so the operator can drive the
  # remainder of the AMD stack at their own risk.
  if [[ "${STEALTHVM_ALLOW_CROSS_VENDOR:-0}" == "1" ]]; then
    log_warn "${MODULE_NAME}: R3 vendor rewrite not active, but STEALTHVM_ALLOW_CROSS_VENDOR=1 -- continuing on operator attestation (R13 MSR shim still deferred)"
  else
    log_err "${MODULE_NAME}: R3 vendor rewrite not active; AMD persona would be incoherent"
    exit 65
  fi
fi

# R17: STEALTHVM_AMD_IBS_SHADOW_RESET is now owned by the dedicated AMD
# IBS shaping module at modules/37-amd-ibs-shaping.sh (R17 landed the
# shaping proper). This read-only breadcrumb stays here so an operator
# running m34 in isolation still gets a log line telling them where the
# shaping lives; the actual MSR writes happen in m37, which install.sh's
# R11 bundle runs after m36.
if [[ "${STEALTHVM_AMD_IBS_SHADOW_RESET:-0}" == "1" ]]; then
  log_info "${MODULE_NAME}: STEALTHVM_AMD_IBS_SHADOW_RESET=1 noted; IBS MSR zero-write pass runs in modules/37-amd-ibs-shaping.sh (R17)"
fi

AMD_CORPUS="${STEALTHVM_ROOT}/templates/profile-corpus.d/amd-msr/${STEALTHVM_PROFILE_NAME}.env"
if [[ ! -r "${AMD_CORPUS}" ]]; then
  log_err "${MODULE_NAME}: no corpus for '${STEALTHVM_PROFILE_NAME}' at ${AMD_CORPUS}"
  log_err "${MODULE_NAME}: refusing to boot — no silent fallback"
  exit 66
fi

source "${AMD_CORPUS}"

: "${STEALTHVM_PROFILE_PATCH_LEVEL:?${MODULE_NAME}: ${AMD_CORPUS} missing STEALTHVM_PROFILE_PATCH_LEVEL}"
: "${STEALTHVM_PROFILE_RAPL_TDP:?${MODULE_NAME}: ${AMD_CORPUS} missing STEALTHVM_PROFILE_RAPL_TDP}"

log_info "${MODULE_NAME}: profile=${STEALTHVM_PROFILE_NAME} patch_level=${STEALTHVM_PROFILE_PATCH_LEVEL} rapl_tdp_w=${STEALTHVM_PROFILE_RAPL_TDP}"

echo "${STEALTHVM_PROFILE_PATCH_LEVEL}" > "${SYSFS}/amd_patch_level"
echo "${STEALTHVM_PROFILE_RAPL_TDP}"    > "${SYSFS}/amd_rapl_tdp_w"
echo 1                                   > "${SYSFS}/amd_persona"
echo 1                                   > "${SYSFS}/intel_msr_ignore"

actual_amd_persona=$(tr -d '\n' < "${SYSFS}/amd_persona")
actual_intel_ignore=$(tr -d '\n' < "${SYSFS}/intel_msr_ignore")
actual_patch_level=$(tr -d '\n' < "${SYSFS}/amd_patch_level")

if [[ "${actual_amd_persona}" != "1" || "${actual_intel_ignore}" != "1" ]]; then
  log_err "${MODULE_NAME}: sysfs readback mismatch"
  exit 67
fi

log_info "${MODULE_NAME}: active; patch_level readback=${actual_patch_level}"
exit 0
