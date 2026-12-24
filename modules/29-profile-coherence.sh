#!/usr/bin/env bash
# modules/29-profile-coherence.sh -- StealthVM R10 D2
# Cross-module profile coherence gate. Runs after 24/28, before 30/31/06.
set -Eeuo pipefail
STEALTHVM_ROOT="${STEALTHVM_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
# shellcheck source=../lib/common.sh
. "${STEALTHVM_ROOT}/lib/common.sh"
MODULE_NAME="29-profile-coherence"
MODULE_TAG="[coherence]"
log()   { printf '%s %s %s\n'       "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*"; }
warn()  { printf '%s %s WARN  %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*" >&2; }
die_m() { printf '%s %s FATAL %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*" >&2; exit "${2:-1}"; }
: "${STEALTHVM_PREFIX:=/opt/stealthvm}"
: "${STEALTHVM_RUN_DIR:=/var/lib/stealthvm/run}"
: "${STEALTHVM_COHERENCE_ENABLE:=1}"
PROFILE_ENV_FILE="${STEALTHVM_PREFIX}/profile-env"
FASTPATH_ENV_FILE="${STEALTHVM_PREFIX}/fastpath-env"
SIDECHAN_ENV_FILE="${STEALTHVM_PREFIX}/sidechan-env"
SMBIOS_ENV_FILE="${STEALTHVM_PREFIX}/smbios-env"
COHERENCE_ENV_FILE="${STEALTHVM_PREFIX}/coherence-env"
PROFILE_CORPUS="${STEALTHVM_ROOT}/templates/sidechan/profile-corpus.sh"
PROCBASED_CORPUS="${STEALTHVM_ROOT}/templates/sidechan/procbased-ctls2-corpus.sh"
SIDECHAN_PATCH="${STEALTHVM_ROOT}/patches/kvm/sidechan-msrs.patch"
NESTED_PATCH="${STEALTHVM_ROOT}/patches/kvm/nested-vmx-msr-mask.patch"
NESTED_SPR_PATCH="${STEALTHVM_ROOT}/patches/kvm/nested-vmx-msr-mask-spr.patch"
SUMMARY_FILE="${STEALTHVM_RUN_DIR}/${MODULE_NAME}.summary"
declare -A CHIPSET_OK=(
    [z690]='adl' [z790]='adl' [b760]='adl' [q670]='adl' [w680]='adl' [h670]='adl'
    [c621]='skx' [c622]='skx' [c741]='icx' [c621a]='icx' [w790]='spr'
)
STEALTHVM_PROFILE_NAME=""; STEALTHVM_PROFILE_INT=0
mkdir -p "${STEALTHVM_RUN_DIR}"
co_preflight() {
    [[ "${STEALTHVM_COHERENCE_ENABLE}" == "1" ]] || { log "disabled"; exit 0; }
    [[ ${EUID:-$(id -u)} -eq 0 ]] || die_m "must run as root"
    [[ -r "${PROFILE_ENV_FILE}" ]] || die_m "${PROFILE_ENV_FILE} missing; run modules/11-cpuid-hardening.sh first"
    chmod 0600 "${PROFILE_ENV_FILE}" 2>/dev/null || true
    # shellcheck disable=SC1090
    source "${PROFILE_ENV_FILE}"
    : "${STEALTHVM_PROFILE_NAME:?missing STEALTHVM_PROFILE_NAME}"
    : "${STEALTHVM_PROFILE_INT:?missing STEALTHVM_PROFILE_INT}"
    case "${STEALTHVM_PROFILE_NAME}:${STEALTHVM_PROFILE_INT}" in
        adl:1|adl-p:1|rpl:1|rpl-s:1|skx:2|skx-sp:2|clx:2|clx-sp:2|icx:3|icx-sp:3|spr:4|spr-sp:4) ;;
        off:0) log "profile=off; coherence gate is a no-op"; exit 0 ;;
        *) die_m "profile-env name/int mismatch: ${STEALTHVM_PROFILE_NAME}/${STEALTHVM_PROFILE_INT}" ;;
    esac
    log "source of truth: profile=${STEALTHVM_PROFILE_NAME} int=${STEALTHVM_PROFILE_INT}"
}
co_check_fastpath_env() {
    [[ -r "${FASTPATH_ENV_FILE}" ]] || die_m "${FASTPATH_ENV_FILE} missing; run modules/24-fastpath-nested.sh first"
    local nested
    nested=$(set +u; . "${FASTPATH_ENV_FILE}" >/dev/null 2>&1 || true; printf '%s' "${STEALTHVM_NESTED_VMX_MASK_PROFILE:-}")
    [[ "${nested}" =~ ^[0-9]+$ ]] || die_m "nested_vmx_mask_profile='${nested}' not numeric"
    if (( nested != STEALTHVM_PROFILE_INT )); then die_m "m24 int=${nested} != m11 int=${STEALTHVM_PROFILE_INT}"; fi
    log "m24 nested_vmx_mask_profile=${nested} ok"
}
co_check_sidechan_env() {
    [[ -r "${SIDECHAN_ENV_FILE}" ]] || die_m "${SIDECHAN_ENV_FILE} missing; run modules/28-sidechan-msrs.sh first"
    local sc
    sc=$(set +u; . "${SIDECHAN_ENV_FILE}" >/dev/null 2>&1 || true; printf '%s' "${STEALTHVM_SIDECHAN_PROFILE_INT:-}")
    [[ "${sc}" =~ ^[0-9]+$ ]] || die_m "sidechan_profile_int='${sc}' not numeric"
    if (( sc != STEALTHVM_PROFILE_INT )); then die_m "m28 int=${sc} != m11 int=${STEALTHVM_PROFILE_INT}"; fi
    log "m28 sidechan_profile_int=${sc} ok"
}
co_check_smbios_chipset() {
    [[ -r "${SMBIOS_ENV_FILE}" ]] || { warn "${SMBIOS_ENV_FILE} missing; chipset check skipped"; return 0; }
    local chipset base_profile
    chipset=$(set +u; . "${SMBIOS_ENV_FILE}" >/dev/null 2>&1 || true; printf '%s' "${STEALTHVM_SMBIOS_CHIPSET:-}")
    [[ -n "${chipset}" ]] || { warn "STEALTHVM_SMBIOS_CHIPSET empty; skipped"; return 0; }
    local allow="${CHIPSET_OK[${chipset,,}]:-}"
    [[ -z "${allow}" ]] && { warn "unknown chipset='${chipset}'; override accepted"; return 0; }
    base_profile="${STEALTHVM_PROFILE_NAME%%-*}"
    if [[ ",${allow}" != *",${base_profile}"* ]]; then
        die_m "chipset='${chipset}' (allows [${allow}]) incompatible with profile='${STEALTHVM_PROFILE_NAME}'"
    fi
    log "m10 chipset='${chipset}' ok for profile='${STEALTHVM_PROFILE_NAME}'"
}
co_check_corpora() {
    [[ -r "${PROFILE_CORPUS}" ]] || die_m "missing ${PROFILE_CORPUS}"
    [[ -r "${PROCBASED_CORPUS}" ]] || die_m "missing ${PROCBASED_CORPUS}"
    [[ -r "${SIDECHAN_PATCH}" ]] || die_m "missing ${SIDECHAN_PATCH}"
    [[ -r "${NESTED_PATCH}" ]] || die_m "missing ${NESTED_PATCH}"
    local prof_u="${STEALTHVM_PROFILE_NAME^^}"; prof_u="${prof_u%%-*}"
    grep -Eq "STEALTHVM_ARCH_CAP_${prof_u}\\b" "${SIDECHAN_PATCH}" || die_m "${SIDECHAN_PATCH} missing STEALTHVM_ARCH_CAP_${prof_u}"
    if (( STEALTHVM_PROFILE_INT == 4 )); then
        if ! grep -Eq "STEALTHVM_NESTED_PROFILE_SPR\\b" "${NESTED_PATCH}" ; then
            [[ -r "${NESTED_SPR_PATCH}" ]] || die_m "profile=spr but no SPR patch"
            grep -Eq "STEALTHVM_NESTED_PROFILE_SPR\\b" "${NESTED_SPR_PATCH}" || die_m "${NESTED_SPR_PATCH} does not define SPR"
        fi
    else
        grep -Eq "STEALTHVM_NESTED_PROFILE_${prof_u}\\b" "${NESTED_PATCH}" || die_m "${NESTED_PATCH} missing STEALTHVM_NESTED_PROFILE_${prof_u}"
    fi
    log "corpora ok for profile=${STEALTHVM_PROFILE_NAME}"
}
co_check_sysfs_live() {
    local base_kvm='/sys/module/kvm/parameters'
    local base_vmx='/sys/module/kvm_intel/parameters'
    [[ -r "${base_kvm}/stealthvm_sidechan_msrs_profile" ]] && {
        local v; v=$(cat "${base_kvm}/stealthvm_sidechan_msrs_profile" 2>/dev/null || true)
        [[ "${v}" == "${STEALTHVM_PROFILE_INT}" ]] || warn "sysfs kvm.sidechan_profile=${v} != ${STEALTHVM_PROFILE_INT}; reboot"
    }
    [[ -r "${base_vmx}/stealthvm_nested_vmx_mask_profile" ]] && {
        local v; v=$(cat "${base_vmx}/stealthvm_nested_vmx_mask_profile" 2>/dev/null || true)
        [[ "${v}" == "${STEALTHVM_PROFILE_INT}" ]] || warn "sysfs kvm_intel.nested_profile=${v} != ${STEALTHVM_PROFILE_INT}; reboot"
    }
}
co_write_env() {
    local tmp
    install -d -m 0755 -o root -g root "$(dirname "${COHERENCE_ENV_FILE}")"
    tmp=$(mktemp "${COHERENCE_ENV_FILE}.XXXXXX")
    chmod 0600 "${tmp}"; chown root:root "${tmp}" 2>/dev/null || true
    cat > "${tmp}" <<EOF
# Generated by modules/29-profile-coherence.sh @ $(date -u +%Y-%m-%dT%H:%M:%SZ)
STEALTHVM_COHERENCE_OK=1
STEALTHVM_COHERENCE_PROFILE=${STEALTHVM_PROFILE_NAME}
STEALTHVM_COHERENCE_PROFILE_INT=${STEALTHVM_PROFILE_INT}
EOF
    install -m 0600 -o root -g root "${tmp}" "${COHERENCE_ENV_FILE}"; rm -f "${tmp}"
    log "wrote ${COHERENCE_ENV_FILE} (0600 root:root)"
}
co_summary() {
    { printf 'module: %s\n' "${MODULE_NAME}"
      printf 'timestamp: %s\n' "$(date -Iseconds)"
      printf 'profile=%s (int=%s)\n' "${STEALTHVM_PROFILE_NAME}" "${STEALTHVM_PROFILE_INT}"
      printf 'result: ok\n'
    } > "${SUMMARY_FILE}"
    chmod 0600 "${SUMMARY_FILE}"
}
main() {
    log "begin"
    co_preflight
    co_check_fastpath_env
    co_check_sidechan_env
    co_check_smbios_chipset
    co_check_corpora
    co_check_sysfs_live
    co_write_env
    co_summary
    log "done"
}
main "$@"
