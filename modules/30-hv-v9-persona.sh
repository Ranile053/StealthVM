#!/usr/bin/env bash
# modules/30-hv-v9-persona.sh -- StealthVM R10 D3
# Hyper-V TLFS v9 persona: reference-TSC page, STIMER defaults, SYNIC
# SIMP/SIEFP placement, CPUID 0x40000005/6, CRASH_CTL trap.
set -Eeuo pipefail
STEALTHVM_ROOT="${STEALTHVM_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
# shellcheck source=../lib/common.sh
. "${STEALTHVM_ROOT}/lib/common.sh"
MODULE_NAME="30-hv-v9-persona"
MODULE_TAG="[hv-v9]"
log()   { printf '%s %s %s\n'       "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*"; }
warn()  { printf '%s %s WARN  %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*" >&2; }
die_m() { printf '%s %s FATAL %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*" >&2; exit "${2:-1}"; }
: "${STEALTHVM_PREFIX:=/opt/stealthvm}"
: "${STEALTHVM_RUN_DIR:=/var/lib/stealthvm/run}"
# M6: default ENABLE=1 (matches stealthvm.conf.example) but hv_write_modprobe_conf
# is a strict NO-OP unless KVM_PATCH=true (stock kvm.ko lacks the v9 params), so
# the effective surface is gated by KVM_PATCH. Set STEALTHVM_HV_V9_ENABLE=0 to
# fully opt out (preflight then logs "disabled" and exits 0). README/
# stealthvm.conf.example describe this accurately (no "default OFF" claim).
: "${STEALTHVM_HV_V9_ENABLE:=1}"
: "${STEALTHVM_HV_V9_REFERENCE_TSC:=1}"
: "${STEALTHVM_HV_V9_STIMER_DEFAULTS:=1}"
: "${STEALTHVM_HV_V9_SYNIC_SIMP_SIEFP:=1}"
: "${STEALTHVM_HV_V9_CPUID_40000005_6:=1}"
: "${STEALTHVM_HV_V9_CRASH_CTL:=1}"
: "${STEALTHVM_HV_V9_SIMP_GPA:=0x0}"
: "${STEALTHVM_HV_V9_SIEFP_GPA:=0x0}"
: "${KVM_PATCH:=false}"
ENV_FILE="${STEALTHVM_PREFIX}/hv-v9-env"
SUMMARY_FILE="${STEALTHVM_RUN_DIR}/${MODULE_NAME}.summary"
REFTSC_CORPUS="${STEALTHVM_ROOT}/templates/hv-v9/reference-tsc-corpus.sh"
STIMER_CORPUS="${STEALTHVM_ROOT}/templates/hv-v9/stimer-corpus.sh"
HV_V9_MODPROBE_CONF="/etc/modprobe.d/kvm-stealthvm-hv-v9.conf"
mkdir -p "${STEALTHVM_RUN_DIR}"
hv_preflight() {
    [[ "${STEALTHVM_HV_V9_ENABLE}" == "1" ]] || { log "disabled"; exit 0; }
    [[ ${EUID:-$(id -u)} -eq 0 ]] || die_m "must run as root"
    # L1: profile-env is produced by modules/00-profile-env.sh (not module 11).
    stealthvm_profile_env_resolve || die_m "cannot tell which profile-env to read"
    [[ -r "${PROFILE_ENV_FILE}" ]] || die_m "${PROFILE_ENV_FILE} missing; run modules/00-profile-env.sh first"
    # shellcheck disable=SC1090
    source "${PROFILE_ENV_FILE}"
    : "${STEALTHVM_PROFILE_NAME:?missing STEALTHVM_PROFILE_NAME}"
    [[ -r "${REFTSC_CORPUS}" ]] || warn "reference-tsc corpus missing"
    [[ -r "${STIMER_CORPUS}" ]] || warn "stimer corpus missing"
    log "profile=${STEALTHVM_PROFILE_NAME}"
}
hv_resolve_gpas() {
    # M7: SIMP/SIEFP/REF_TSC are guest-RAM pages the GUEST kernel allocates
    # (Hyper-V TLFS 11/12/7.8.4), so templates/hv-v9/reference-tsc-corpus.sh
    # intentionally returns 0x0 ("accept any guest-allocated RAM GPA; do not
    # pin") for every profile -- pinning a GPA here would collide with the x86
    # MMIO hole or fight the guest allocator (a stronger fingerprint). These
    # knobs are therefore an ENV/summary record only; the real KVM parameters
    # live in module 17. STEALTHVM_HV_V9_SIMP_GPA/_SIEFP_GPA non-zero is an
    # advanced override that the shipped corpus deliberately leaves at 0x0.
    local base_profile="${STEALTHVM_PROFILE_NAME%%-*}"
    if [[ "${STEALTHVM_HV_V9_SIMP_GPA}" == "0x0" && -r "${REFTSC_CORPUS}" ]]; then
        STEALTHVM_HV_V9_SIMP_GPA=$(bash "${REFTSC_CORPUS}" simp "${base_profile}" 2>/dev/null || echo "0x0")
    fi
    if [[ "${STEALTHVM_HV_V9_SIEFP_GPA}" == "0x0" && -r "${REFTSC_CORPUS}" ]]; then
        STEALTHVM_HV_V9_SIEFP_GPA=$(bash "${REFTSC_CORPUS}" siefp "${base_profile}" 2>/dev/null || echo "0x0")
    fi
    log "SIMP_GPA=${STEALTHVM_HV_V9_SIMP_GPA} SIEFP_GPA=${STEALTHVM_HV_V9_SIEFP_GPA}"
}
hv_write_modprobe_conf() {
    # SV-R23: the five TLFS v9 persona knobs are module_param_named(..., 0444)
    # in patches/kvm/hv-*.patch -- read-only sysfs, settable ONLY at kvm load
    # via /etc/modprobe.d, never by writing /sys/module/kvm/parameters/* live.
    # The old hv_push_sysfs() wrote those 0444 nodes (always refused by its
    # [[ -w ]] guard) and still logged "sysfs push ok"; it also used two names
    # that no patch defines (stealthvm_hv_v9_cpuid_ext / _v9_crash_ctl) and
    # mapped the enable-flag STEALTHVM_HV_V9_STIMER_DEFAULTS onto the uint ENUM
    # stealthvm_hv_stimer_persona (0=reference, 1=strict). Persist via modprobe.
    #
    # Ownership: stealthvm_hv_{ref_tsc_v9,stimer_persona,synic_simp_v9,
    # crash_v9_passthrough} are written canonically by module 17
    # (/etc/modprobe.d/kvm-stealthvm.conf) from its own operator-tunable
    # STEALTHVM_HV_* knobs (stimer_persona defaults to 0 there). To avoid two
    # drop-ins setting the same `options kvm` key -- whose resolution would
    # depend on modprobe.d filename sort order -- module 30 owns ONLY the two
    # CPUID params module 17 does not emit: stealthvm_hv_cpuid_40000005/6
    # (both gated by STEALTHVM_HV_V9_CPUID_40000005_6).
    if [[ "${KVM_PATCH}" != "true" ]]; then
        log "KVM_PATCH=${KVM_PATCH}: skipping ${HV_V9_MODPROBE_CONF} (stock kvm.ko lacks stealthvm_hv_cpuid_4000000{5,6}; 0444 params apply at kvm load only)"
        return 0
    fi
    local cpuid56 tmp
    cpuid56="${STEALTHVM_HV_V9_CPUID_40000005_6}"
    tmp=$(mktemp); chmod 0600 "${tmp}"
    cat > "${tmp}" <<EOF
# StealthVM R10 D3 (module 30) -- Hyper-V TLFS v9 CPUID leaf 0x40000005/6 gate.
# Managed file -- regenerated each run; do not hand-edit.
# 0444 kvm module params: applied at kvm load, NOT via live sysfs.
# ref_tsc_v9/stimer_persona/synic_simp_v9/crash_v9_passthrough are owned by
# module 17 (kvm-stealthvm.conf); not re-emitted here to avoid a conflicting
# duplicate 'options kvm' key across drop-ins.
options kvm stealthvm_hv_cpuid_40000005=${cpuid56} stealthvm_hv_cpuid_40000006=${cpuid56}
EOF
    install -m 0600 -o root -g root "${tmp}" "${HV_V9_MODPROBE_CONF}"
    rm -f "${tmp}"
    log "wrote ${HV_V9_MODPROBE_CONF} (0600; cpuid 0x40000005/6 gate=${cpuid56}; applies at next kvm load)"
}
hv_write_env() {
    local tmp
    install -d -m 0755 -o root -g root "$(dirname "${ENV_FILE}")"
    tmp=$(mktemp "${ENV_FILE}.XXXXXX")
    cat > "${tmp}" <<EOF
# Generated by modules/30-hv-v9-persona.sh @ $(date -u +%Y-%m-%dT%H:%M:%SZ)
STEALTHVM_HV_V9_ENABLE=${STEALTHVM_HV_V9_ENABLE}
STEALTHVM_HV_V9_REFERENCE_TSC=${STEALTHVM_HV_V9_REFERENCE_TSC}
STEALTHVM_HV_V9_STIMER_DEFAULTS=${STEALTHVM_HV_V9_STIMER_DEFAULTS}
STEALTHVM_HV_V9_SYNIC_SIMP_SIEFP=${STEALTHVM_HV_V9_SYNIC_SIMP_SIEFP}
STEALTHVM_HV_V9_CPUID_40000005_6=${STEALTHVM_HV_V9_CPUID_40000005_6}
STEALTHVM_HV_V9_CRASH_CTL=${STEALTHVM_HV_V9_CRASH_CTL}
STEALTHVM_HV_V9_SIMP_GPA=${STEALTHVM_HV_V9_SIMP_GPA}
STEALTHVM_HV_V9_SIEFP_GPA=${STEALTHVM_HV_V9_SIEFP_GPA}
STEALTHVM_HV_V9_PROFILE=${STEALTHVM_PROFILE_NAME}
EOF
    install -m 0600 -o root -g root "${tmp}" "${ENV_FILE}"; rm -f "${tmp}"
    log "wrote ${ENV_FILE} (0600)"
}
hv_summary() {
    { printf 'module: %s\n' "${MODULE_NAME}"
      printf 'timestamp: %s\n' "$(date -Iseconds)"
      printf 'profile=%s\n' "${STEALTHVM_PROFILE_NAME}"
      printf 'ref_tsc=%s stimer=%s synic=%s cpuid5_6=%s crash_ctl=%s\n' \
        "${STEALTHVM_HV_V9_REFERENCE_TSC}" "${STEALTHVM_HV_V9_STIMER_DEFAULTS}" \
        "${STEALTHVM_HV_V9_SYNIC_SIMP_SIEFP}" "${STEALTHVM_HV_V9_CPUID_40000005_6}" \
        "${STEALTHVM_HV_V9_CRASH_CTL}"
      printf 'KVM_PATCH=%s\n' "${KVM_PATCH}"
    } > "${SUMMARY_FILE}"
    chmod 0600 "${SUMMARY_FILE}"
}
main() {
    log "begin"
    hv_preflight
    hv_resolve_gpas
    hv_write_modprobe_conf
    hv_write_env
    hv_summary
    log "done"
}
main "$@"
