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
log_info "${MODULE_NAME}: starting"

: "${STEALTHVM_PROFILE_NAME:?${MODULE_NAME}: STEALTHVM_PROFILE_NAME unset}"

case "${STEALTHVM_PROFILE_NAME}" in
  genoa*|bergamo*|siena*|turin*) ;;
  *)
    log_info "${MODULE_NAME}: profile '${STEALTHVM_PROFILE_NAME}' is not AMD; nothing to do"
    exit 0
    ;;
esac

if [[ ! -d "${SYSFS}" ]]; then
  log_err "${MODULE_NAME}: ${SYSFS} missing — amd-msr-corpus.patch not applied?"
  exit 65
fi

for knob in amd_persona amd_patch_level amd_rapl_tdp_w intel_msr_ignore; do
  if [[ ! -w "${SYSFS}/${knob}" ]]; then
    log_err "${MODULE_NAME}: required sysfs knob ${SYSFS}/${knob} missing"
    exit 65
  fi
done

if [[ "$(cat "${SYSFS}/vendor_rewrite" 2>/dev/null || echo 0)" != "1" ]]; then
  log_err "${MODULE_NAME}: R3 vendor rewrite not active; AMD persona would be incoherent"
  exit 65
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
