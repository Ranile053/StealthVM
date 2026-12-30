#!/usr/bin/env bash
# modules/35-amd-acpi-deep.sh -- StealthVM R11 D4
#
# Orchestrates patches/qemu-acpi/v13..v17 (AMD SRAT per-CCD, HMAT+SLIT,
# Zen4 PPTT, IVRS IVHD-11h + EFR + DTE, SP5/SP6 MCFG + canonical BDFs).
#
# Reads /opt/stealthvm/profile-env (single source of truth from m00) and
# /opt/stealthvm/iommu-env (from m18) to discover profile and OEM triad,
# then resolves the AMD CPU persona from STEALTHVM_AMD_PROFILE through
# an internal corpus (_ad_amd_resolve_profile), writes a merged
# /opt/stealthvm/amd-acpi-env (0600) consumed by build_srat / amdvi_init
# at QEMU ACPI build time, drops the module 09 sentinel .amd-acpi-apply.

set -Eeuo pipefail

STEALTHVM_ROOT="${STEALTHVM_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
# shellcheck source=../lib/common.sh
. "${STEALTHVM_ROOT}/lib/common.sh"
# shellcheck source=../lib/profile-env.sh
# R16 F8: audit-nit vendor_rewrite gate uses stealthvm_require_vendor_rewrite_active.
. "${STEALTHVM_ROOT}/lib/profile-env.sh"

MODULE_NAME="35-amd-acpi-deep"
MODULE_TAG="[amd-acpi]"
log()   { printf '%s %s %s\n'       "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*"; }
warn()  { printf '%s %s WARN  %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*" >&2; }
die_m() { printf '%s %s FATAL %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*" >&2; exit "${2:-1}"; }
have() { local _c; for _c in "$@"; do command -v "$_c" >/dev/null 2>&1 || return 1; done; }

: "${STEALTHVM_PREFIX:=/opt/stealthvm}"
: "${STEALTHVM_RUN_DIR:=/var/lib/stealthvm/run}"
: "${IOMMU_ENV_FILE:=${STEALTHVM_PREFIX}/iommu-env}"
: "${AMD_ACPI_ENV_FILE:=${STEALTHVM_PREFIX}/amd-acpi-env}"
: "${LIBVIRT_SNIPPET:=/etc/libvirt/qemu/stealthvm-amd-acpi.xml.inc}"
: "${APPLY_SENTINEL:=${STEALTHVM_PREFIX}/.amd-acpi-apply}"
: "${STEALTHVM_AMD_ACPI_ENABLE:=0}"
: "${STEALTHVM_AMD_ACPI_UNINSTALL:=0}"
: "${QEMU_PATCH:=true}"
: "${MACHINE_TYPE:=q35}"
: "${VM_VCPUS:=16}"
: "${VM_SOCKETS:=1}"
: "${VM_CORES:=16}"
: "${VM_THREADS:=2}"

SUMMARY_FILE="${STEALTHVM_RUN_DIR}/${MODULE_NAME}.summary"
mkdir -p "${STEALTHVM_RUN_DIR}"

ad_uninstall() {
    # AR-48: remove only the files this module creates, and report an explicit,
    # verified result (even on the disabled path -- main() runs this before the
    # enable gate). A residual module-owned file is a hard failure.
    local f removed=0 missing=0 failed=0
    for f in "${AMD_ACPI_ENV_FILE}" "${LIBVIRT_SNIPPET}" "${APPLY_SENTINEL}"; do
        if [[ -e "$f" || -L "$f" ]]; then
            if rm -f "$f"; then log "  removed ${f}"; removed=$((removed+1))
            else warn "  FAILED to remove ${f}"; failed=$((failed+1)); fi
        else
            missing=$((missing+1))
        fi
    done
    log "uninstall result: removed=${removed} already-absent=${missing} failed=${failed}"
    (( failed == 0 )) || die_m "uninstall incomplete: ${failed} module-owned path(s) could not be removed"
    exit 0
}

ad_load_profile() {
    # L1: profile-env is written by modules/00-profile-env.sh, not module 11.
    stealthvm_profile_env_resolve || die_m "cannot tell which profile-env to read"
    [[ -r "${PROFILE_ENV_FILE}" ]] \
        || die_m "profile env ${PROFILE_ENV_FILE} missing; run modules/00-profile-env.sh first"
    chmod 0600 "${PROFILE_ENV_FILE}" 2>/dev/null || true
    # shellcheck disable=SC1090
    source "${PROFILE_ENV_FILE}"
    # C2: STEALTHVM_AMD_PROFILE follows the single profile authority. When the
    # operator has not pinned it, derive it from STEALTHVM_PROFILE_NAME (the SKU
    # name genoa-9654/… is exactly what _ad_amd_resolve_profile expects); a bare
    # base family maps to its flagship SKU. This removes the old hard die on an
    # unset third selector.
    : "${STEALTHVM_AMD_PROFILE:=${STEALTHVM_PROFILE_NAME:-}}"
    case "${STEALTHVM_AMD_PROFILE}" in
        genoa)   STEALTHVM_AMD_PROFILE="genoa-9654"   ;;
        bergamo) STEALTHVM_AMD_PROFILE="bergamo-9754" ;;
        siena)   STEALTHVM_AMD_PROFILE="siena-8534pn" ;;
        turin)   STEALTHVM_AMD_PROFILE="turin-9755"   ;;
    esac
    log "profile=${STEALTHVM_PROFILE_NAME:-<unset>} amd_profile=${STEALTHVM_AMD_PROFILE:-<unset>}"
}

ad_load_iommu_oem() {
    if [[ -r "${IOMMU_ENV_FILE}" ]]; then
        # shellcheck disable=SC1090
        source "${IOMMU_ENV_FILE}"
    fi
    : "${STEALTHVM_OEM_ID:=AMD    }"
    : "${STEALTHVM_OEM_TABLE_ID:=AMDGENOA}"
    : "${STEALTHVM_CREATOR_ID:=AMD }"
    : "${STEALTHVM_CREATOR_REV:=0x00000001}"
    log "oem=${STEALTHVM_OEM_ID}/${STEALTHVM_OEM_TABLE_ID}"
}

# AMD CPU persona corpus.
_ad_amd_resolve_profile() {
    local prof="$1"
    case "${prof}" in
        genoa-9654)
            STEALTHVM_AMD_CCD_COUNT=12; STEALTHVM_AMD_CORES_PER_CCD=8
            STEALTHVM_AMD_CCX_PER_CCD=1; STEALTHVM_AMD_L3_PER_CCX=$((32*1024*1024))
            STEALTHVM_AMD_DIMM_CHANNELS=12; STEALTHVM_AMD_SOCKET="SP5"
            STEALTHVM_IVRS_IVINFO="0x00F04080" ;;
        genoa-9354)
            STEALTHVM_AMD_CCD_COUNT=8; STEALTHVM_AMD_CORES_PER_CCD=4
            STEALTHVM_AMD_CCX_PER_CCD=1; STEALTHVM_AMD_L3_PER_CCX=$((32*1024*1024))
            STEALTHVM_AMD_DIMM_CHANNELS=12; STEALTHVM_AMD_SOCKET="SP5"
            STEALTHVM_IVRS_IVINFO="0x00F04080" ;;
        bergamo-9754)
            STEALTHVM_AMD_CCD_COUNT=8; STEALTHVM_AMD_CORES_PER_CCD=16
            STEALTHVM_AMD_CCX_PER_CCD=2; STEALTHVM_AMD_L3_PER_CCX=$((16*1024*1024))
            STEALTHVM_AMD_DIMM_CHANNELS=12; STEALTHVM_AMD_SOCKET="SP5"
            STEALTHVM_IVRS_IVINFO="0x00F04080" ;;
        siena-8534pn)
            STEALTHVM_AMD_CCD_COUNT=4; STEALTHVM_AMD_CORES_PER_CCD=16
            STEALTHVM_AMD_CCX_PER_CCD=1; STEALTHVM_AMD_L3_PER_CCX=$((32*1024*1024))
            STEALTHVM_AMD_DIMM_CHANNELS=6; STEALTHVM_AMD_SOCKET="SP6"
            STEALTHVM_IVRS_IVINFO="0x00F04080" ;;
        turin-9755)
            STEALTHVM_AMD_CCD_COUNT=16; STEALTHVM_AMD_CORES_PER_CCD=8
            STEALTHVM_AMD_CCX_PER_CCD=1; STEALTHVM_AMD_L3_PER_CCX=$((32*1024*1024))
            STEALTHVM_AMD_DIMM_CHANNELS=12; STEALTHVM_AMD_SOCKET="SP5"
            STEALTHVM_IVRS_IVINFO="0x00F04080" ;;
        *) die_m "unknown STEALTHVM_AMD_PROFILE='${prof}' (known: genoa-9654|genoa-9354|bergamo-9754|siena-8534pn|turin-9755)" ;;
    esac
}

ad_pick_mcfg_base() {
    case "${STEALTHVM_AMD_SOCKET}" in
        SP5) STEALTHVM_MCFG_BASE="0xE0000000" ;;
        SP6) STEALTHVM_MCFG_BASE="0xC0000000" ;;
        *)   die_m "unknown socket '${STEALTHVM_AMD_SOCKET}'" ;;
    esac
}

ad_pick_dimm_map() {
    local ch=0 acc="" base len
    for (( ch=0; ch<STEALTHVM_AMD_DIMM_CHANNELS; ch++ )); do
        base=$(printf '0x%x' $(( 0x100000000 + ch * 0x800000000 )) )
        len=$(printf '0x%x' 0x800000000 )
        [[ -n "${acc}" ]] && acc+=";"
        acc+="${ch}:${base}:${len}"
    done
    STEALTHVM_AMD_DIMM_MAP="${acc}"
}

ad_pick_ivrs() {
    STEALTHVM_IVHD_TYPE="${STEALTHVM_IVHD_TYPE:-0x11}"
    STEALTHVM_IVRS_EFR_ZEN4="${STEALTHVM_IVRS_EFR_ZEN4:-1}"
    STEALTHVM_AMDVI_EVT_SID_MASK="${STEALTHVM_AMDVI_EVT_SID_MASK:-0xFF00}"
}

ad_pick_hmat() {
    # Cross-module contract (dedup table): AMD HMAT uses its OWN namespace
    # STEALTHVM_AMD_HMAT_* (per-CCD/socket latency+bandwidth for the AMD SRAT/HMAT
    # QEMU patches v13/v14), distinct from the generic R14 STEALTHVM_HMAT switch.
    # They are deliberately separate knobs (different table generators); m35 does
    # not emit STEALTHVM_HMAT, and an operator wanting AMD HMAT sets
    # STEALTHVM_AMD_HMAT_ENABLE, not STEALTHVM_HMAT.
    STEALTHVM_AMD_HMAT_ENABLE="${STEALTHVM_AMD_HMAT_ENABLE:-1}"
    STEALTHVM_AMD_HMAT_LOCAL_RD_NS="${STEALTHVM_AMD_HMAT_LOCAL_RD_NS:-12}"
    STEALTHVM_AMD_HMAT_LOCAL_WR_NS="${STEALTHVM_AMD_HMAT_LOCAL_WR_NS:-14}"
    STEALTHVM_AMD_HMAT_CROSS_CCD_RD_NS="${STEALTHVM_AMD_HMAT_CROSS_CCD_RD_NS:-85}"
    STEALTHVM_AMD_HMAT_CROSS_CCD_WR_NS="${STEALTHVM_AMD_HMAT_CROSS_CCD_WR_NS:-90}"
    STEALTHVM_AMD_HMAT_CROSS_SOCKET_RD_NS="${STEALTHVM_AMD_HMAT_CROSS_SOCKET_RD_NS:-145}"
    STEALTHVM_AMD_HMAT_CROSS_SOCKET_WR_NS="${STEALTHVM_AMD_HMAT_CROSS_SOCKET_WR_NS:-155}"
    STEALTHVM_AMD_HMAT_CROSS_BOTH_RD_NS="${STEALTHVM_AMD_HMAT_CROSS_BOTH_RD_NS:-160}"
    STEALTHVM_AMD_HMAT_CROSS_BOTH_WR_NS="${STEALTHVM_AMD_HMAT_CROSS_BOTH_WR_NS:-170}"
    STEALTHVM_AMD_HMAT_LOCAL_BW_MBS="${STEALTHVM_AMD_HMAT_LOCAL_BW_MBS:-460800}"
    STEALTHVM_AMD_HMAT_CROSS_SOCKET_BW_MBS="${STEALTHVM_AMD_HMAT_CROSS_SOCKET_BW_MBS:-76800}"
}

ad_pick_pptt() {
    STEALTHVM_AMD_PPTT_ENABLE="${STEALTHVM_AMD_PPTT_ENABLE:-1}"
    STEALTHVM_AMD_PPTT_L1D_BYTES="${STEALTHVM_AMD_PPTT_L1D_BYTES:-$((32*1024))}"
    STEALTHVM_AMD_PPTT_L1I_BYTES="${STEALTHVM_AMD_PPTT_L1I_BYTES:-$((32*1024))}"
    STEALTHVM_AMD_PPTT_L2_BYTES="${STEALTHVM_AMD_PPTT_L2_BYTES:-$((1024*1024))}"
}

ad_validate_invariants() {
    case "${STEALTHVM_PROFILE_NAME:-}" in
        adl|rpl|skx|icx|spr)
            die_m "cross-vendor mutex: STEALTHVM_PROFILE_NAME='${STEALTHVM_PROFILE_NAME}' is Intel; unset or leave STEALTHVM_AMD_PROFILE blank" ;;
    esac
    local per_ccd_total=$(( STEALTHVM_AMD_CORES_PER_CCD * VM_THREADS ))
    if (( VM_VCPUS % per_ccd_total != 0 )); then
        die_m "VM_VCPUS=${VM_VCPUS} not a multiple of cores_per_ccd x threads (${STEALTHVM_AMD_CORES_PER_CCD}x${VM_THREADS}=${per_ccd_total})"
    fi
    # H1: SRAT x2APIC forcing is a PROPERTY of the AMD Zen4/Zen5 EPYC persona
    # (these high-core-count server parts always enumerate x2APIC in SRAT), so
    # it is DERIVED here (default 1 on the AMD ACPI path) rather than requiring
    # an unproduced STEALTHVM_SRAT_X2APIC_FORCE and an impossible "run modules/31
    # before modules/35" ordering (module 31 is in bundle k, not the AMD bundle
    # l, and never emitted this variable anyway). If modules/31 left an
    # acpi-deep-env, honor its SRAT decision; an explicit operator value still
    # wins. Setting it to 0 is a deliberate opt-out (warned, not fatal).
    ad_resolve_srat_x2apic
    [[ "${MACHINE_TYPE}" == "q35" ]] || die_m "MACHINE_TYPE='${MACHINE_TYPE}' not q35 (amd_iommu is q35-only)"
}

ad_resolve_srat_x2apic() {
    # Pick up module 31's acpi-deep-env if it ran (optional, not in bundle l).
    local deep_env="${STEALTHVM_PREFIX}/acpi-deep-env"
    if [[ -z "${STEALTHVM_SRAT_X2APIC_FORCE:-}" && -r "${deep_env}" ]]; then
        # shellcheck disable=SC1090
        local _v; _v="$(. "${deep_env}" 2>/dev/null; printf '%s' "${STEALTHVM_ACPI_DEEP_SRAT_X2APIC:-}")"
        [[ -n "${_v}" ]] && STEALTHVM_SRAT_X2APIC_FORCE="${_v}"
    fi
    : "${STEALTHVM_SRAT_X2APIC_FORCE:=1}"
    case "${STEALTHVM_SRAT_X2APIC_FORCE}" in
        1) log "SRAT x2APIC force=1 (derived from AMD persona ${STEALTHVM_AMD_PROFILE})" ;;
        0) warn "STEALTHVM_SRAT_X2APIC_FORCE=0 (operator opt-out); Zen4/Zen5 SRAT normally forces x2APIC affinity entries" ;;
        *) die_m "STEALTHVM_SRAT_X2APIC_FORCE='${STEALTHVM_SRAT_X2APIC_FORCE}' invalid (expected 0 or 1)" ;;
    esac
    export STEALTHVM_SRAT_X2APIC_FORCE
}

ad_write_env() {
    local tmp
    install -d -m 0755 -o root -g root "$(dirname "${AMD_ACPI_ENV_FILE}")"
    tmp=$(mktemp "${AMD_ACPI_ENV_FILE}.XXXXXX")
    chmod 0600 "${tmp}"; chown root:root "${tmp}" 2>/dev/null || true
    {
        printf '# Generated by modules/35-amd-acpi-deep.sh @ %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        local k v
        for k in STEALTHVM_AMD_PROFILE STEALTHVM_AMD_SOCKET \
                 STEALTHVM_AMD_CCD_COUNT STEALTHVM_AMD_CORES_PER_CCD \
                 STEALTHVM_AMD_CCX_PER_CCD STEALTHVM_AMD_L3_PER_CCX \
                 STEALTHVM_AMD_DIMM_CHANNELS STEALTHVM_AMD_DIMM_MAP \
                 STEALTHVM_AMD_HMAT_ENABLE \
                 STEALTHVM_AMD_HMAT_LOCAL_RD_NS STEALTHVM_AMD_HMAT_LOCAL_WR_NS \
                 STEALTHVM_AMD_HMAT_CROSS_CCD_RD_NS STEALTHVM_AMD_HMAT_CROSS_CCD_WR_NS \
                 STEALTHVM_AMD_HMAT_CROSS_SOCKET_RD_NS STEALTHVM_AMD_HMAT_CROSS_SOCKET_WR_NS \
                 STEALTHVM_AMD_HMAT_CROSS_BOTH_RD_NS STEALTHVM_AMD_HMAT_CROSS_BOTH_WR_NS \
                 STEALTHVM_AMD_HMAT_LOCAL_BW_MBS STEALTHVM_AMD_HMAT_CROSS_SOCKET_BW_MBS \
                 STEALTHVM_AMD_PPTT_ENABLE STEALTHVM_AMD_PPTT_L1D_BYTES \
                 STEALTHVM_AMD_PPTT_L1I_BYTES STEALTHVM_AMD_PPTT_L2_BYTES \
                 STEALTHVM_IVHD_TYPE STEALTHVM_IVRS_EFR_ZEN4 STEALTHVM_IVRS_IVINFO \
                 STEALTHVM_AMDVI_EVT_SID_MASK STEALTHVM_MCFG_BASE \
                 STEALTHVM_SRAT_X2APIC_FORCE; do
            v="${!k:-}"
            [[ -n "${v}" ]] || continue
            printf '%s=%s\n' "${k}" "${v}"
        done
    } > "${tmp}"
    install -m 0600 -o root -g root "${tmp}" "${AMD_ACPI_ENV_FILE}"
    rm -f "${tmp}"
    log "wrote ${AMD_ACPI_ENV_FILE} (0600)"
}

ad_write_libvirt_snippet() {
    local tmp
    install -d -m 0755 -o root -g root "$(dirname "${LIBVIRT_SNIPPET}")"
    tmp=$(mktemp "${LIBVIRT_SNIPPET}.XXXXXX")
    {
        printf '<!-- modules/35-amd-acpi-deep.sh @ %s -->\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf '<qemu:commandline xmlns:qemu="http://libvirt.org/schemas/domain/qemu/1.0">\n'
        local k v
        for k in STEALTHVM_AMD_PROFILE STEALTHVM_AMD_SOCKET \
                 STEALTHVM_AMD_CCD_COUNT STEALTHVM_AMD_CORES_PER_CCD \
                 STEALTHVM_AMD_CCX_PER_CCD STEALTHVM_AMD_L3_PER_CCX \
                 STEALTHVM_AMD_DIMM_CHANNELS STEALTHVM_AMD_DIMM_MAP \
                 STEALTHVM_AMD_HMAT_ENABLE \
                 STEALTHVM_AMD_HMAT_LOCAL_RD_NS STEALTHVM_AMD_HMAT_LOCAL_WR_NS \
                 STEALTHVM_AMD_HMAT_CROSS_CCD_RD_NS STEALTHVM_AMD_HMAT_CROSS_CCD_WR_NS \
                 STEALTHVM_AMD_HMAT_CROSS_SOCKET_RD_NS STEALTHVM_AMD_HMAT_CROSS_SOCKET_WR_NS \
                 STEALTHVM_AMD_HMAT_CROSS_BOTH_RD_NS STEALTHVM_AMD_HMAT_CROSS_BOTH_WR_NS \
                 STEALTHVM_AMD_HMAT_LOCAL_BW_MBS STEALTHVM_AMD_HMAT_CROSS_SOCKET_BW_MBS \
                 STEALTHVM_AMD_PPTT_ENABLE STEALTHVM_AMD_PPTT_L1D_BYTES \
                 STEALTHVM_AMD_PPTT_L1I_BYTES STEALTHVM_AMD_PPTT_L2_BYTES \
                 STEALTHVM_IVHD_TYPE STEALTHVM_IVRS_EFR_ZEN4 STEALTHVM_IVRS_IVINFO \
                 STEALTHVM_AMDVI_EVT_SID_MASK STEALTHVM_MCFG_BASE \
                 STEALTHVM_SRAT_X2APIC_FORCE; do
            v="${!k:-}"
            [[ -n "${v}" ]] || continue
            printf '  <qemu:env name="%s" value="%s"/>\n' "${k}" "${v}"
        done
        printf '</qemu:commandline>\n'
    } > "${tmp}"
    install -m 0644 -o root -g root "${tmp}" "${LIBVIRT_SNIPPET}"
    rm -f "${tmp}"
    log "wrote ${LIBVIRT_SNIPPET}"
}

ad_sentinel() {
    if [[ "${QEMU_PATCH}" == "true" ]]; then
        install -d -m 0755 "${STEALTHVM_PREFIX}"
        : > "${APPLY_SENTINEL}"
        chmod 0644 "${APPLY_SENTINEL}"
        log "sentinel at ${APPLY_SENTINEL}; next m09 run applies v13..v17"
    else
        log "QEMU_PATCH=false - XML/env path only (m06 picks up ${LIBVIRT_SNIPPET})"
    fi
}

ad_summary() {
    {
        printf 'module: %s\n' "${MODULE_NAME}"
        printf 'timestamp: %s\n' "$(date -Iseconds)"
        printf 'amd_profile=%s socket=%s ccds=%s cores_per_ccd=%s ccx_per_ccd=%s\n' \
               "${STEALTHVM_AMD_PROFILE}" "${STEALTHVM_AMD_SOCKET}" \
               "${STEALTHVM_AMD_CCD_COUNT}" "${STEALTHVM_AMD_CORES_PER_CCD}" \
               "${STEALTHVM_AMD_CCX_PER_CCD}"
        printf 'l3_per_ccx=%s dimm_channels=%s mcfg_base=%s\n' \
               "${STEALTHVM_AMD_L3_PER_CCX}" "${STEALTHVM_AMD_DIMM_CHANNELS}" \
               "${STEALTHVM_MCFG_BASE}"
        printf 'ivhd_type=%s efr_zen4=%s ivinfo=%s sid_mask=%s\n' \
               "${STEALTHVM_IVHD_TYPE}" "${STEALTHVM_IVRS_EFR_ZEN4}" \
               "${STEALTHVM_IVRS_IVINFO}" "${STEALTHVM_AMDVI_EVT_SID_MASK}"
        printf 'env=%s snippet=%s sentinel=%s QEMU_PATCH=%s\n' \
               "${AMD_ACPI_ENV_FILE}" "${LIBVIRT_SNIPPET}" \
               "${APPLY_SENTINEL}" "${QEMU_PATCH}"
    } > "${SUMMARY_FILE}"
    chmod 0600 "${SUMMARY_FILE}"
}

main() {
    log "begin"
    [[ ${EUID:-$(id -u)} -eq 0 ]] || die_m "must run as root"
    # AR-48: honor uninstall BEFORE the enable gate so "disable + remove"
    # (STEALTHVM_AMD_ACPI_ENABLE=0 + STEALTHVM_AMD_ACPI_UNINSTALL=1) actually
    # removes the artifacts and reports a verified result, instead of exiting
    # success at the disable check with apply markers left behind.
    [[ "${STEALTHVM_AMD_ACPI_UNINSTALL}" == "1" ]] && ad_uninstall
    [[ "${STEALTHVM_AMD_ACPI_ENABLE}" == "1" ]] || { log "disabled (STEALTHVM_AMD_ACPI_ENABLE=0)"; exit 0; }
    have install mktemp || die_m "need install/mktemp"
    [[ "${VM_VCPUS}" =~ ^[0-9]+$ ]] || die_m "VM_VCPUS='${VM_VCPUS}' not numeric"

    ad_load_profile
    # R16 F8: audit-nit vendor_rewrite gate (shared helper from lib/profile-env.sh).
    # STEALTHVM_VENDOR_REWRITE=1 is set in profile-env when the resolved profile
    # is AMD base-family; the gate refuses to plant AMD ACPI tables otherwise.
    if ! stealthvm_require_vendor_rewrite_active "${MODULE_NAME}"; then
        log "vendor_rewrite gate closed; skipping AMD ACPI step"
        exit 0
    fi
    ad_load_iommu_oem
    # C2: STEALTHVM_AMD_PROFILE is derived from STEALTHVM_PROFILE_NAME in
    # ad_load_profile when the operator did not pin it; it is only empty here if
    # the profile itself is empty, which is a genuine mis-install.
    [[ -n "${STEALTHVM_AMD_PROFILE:-}" ]] \
        || die_m "STEALTHVM_AMD_PROFILE could not be derived (STEALTHVM_PROFILE_NAME empty in ${PROFILE_ENV_FILE}); rerun modules/00-profile-env.sh"
    _ad_amd_resolve_profile "${STEALTHVM_AMD_PROFILE}"
    ad_pick_mcfg_base
    ad_pick_dimm_map
    ad_pick_ivrs
    ad_pick_hmat
    ad_pick_pptt
    ad_validate_invariants
    ad_write_env
    ad_write_libvirt_snippet
    ad_sentinel
    ad_summary
    log "done"
}

main "$@"
