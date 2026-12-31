#!/usr/bin/env bash
# modules/18-iommu-acpi.sh
# StealthVM R6.1 D3-iommu-acpi orchestrator.
#
# R6.1 reshape fixes merged over R6:
#   RESHAPE 1 : hardcoded-rmrr - RMRR base/size per seed via iommu_rmrr_pick;
#               vendor-aware BDFs via iommu_select_bdf (Intel xHCI=00:14.0,
#               iGPU=00:02.0; AMD xHCI seeded between 00:08.1 and 04:00.3;
#               AMD iGPU suppressed unless operator overrides).
#   RESHAPE 2 : dmar-flags-constant - DMAR Flags via dmar_compose_flags,
#               brand-conditioned distribution (ADL/RPL, SKX/CLX, ICX, AMD).
#               STEALTHVM_DMAR_FLAGS exported to iommu-env; module 06 forwards
#               it to QEMU via <qemu:env/>; patches/qemu-acpi/v4-iommu.patch
#               reads it at build_dmar_q35 time.

set -Eeuo pipefail

STEALTHVM_ROOT="${STEALTHVM_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
# shellcheck source=../lib/common.sh
. "${STEALTHVM_ROOT}/lib/common.sh"

MODULE_NAME="18-iommu-acpi"
MODULE_TAG="[iommu]"

# AR-16: diagnostics go to STDERR, never stdout. Several value-producing
# helpers run inside command substitution (e.g. dmar_flags=$(dmar_compose_flags),
# bdf=$(iommu_select_bdf ...)); if log() wrote to stdout its text would be
# captured INTO the value and then serialised into the sourced env file,
# corrupting it. Data is emitted only via the helpers' own echo/printf.
log()  { printf '%s %s %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*" >&2; }
warn() { printf '%s %s WARN %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*" >&2; }
# Note: die() is inherited from lib/common.sh (sourced above). The previous
# local redefinition shadowed common.sh's die() and diverged on error format +
# exit-code semantics. Callers below no longer pass a trailing integer exit
# code; common die() always exits 1, which is correct for these fatal paths.
have() { local _c; for _c in "$@"; do command -v "$_c" >/dev/null 2>&1 || return 1; done; }

: "${STEALTHVM_PREFIX:=/opt/stealthvm}"
: "${IOMMU_ENV_FILE:=${STEALTHVM_PREFIX}/iommu-env}"
: "${IOMMU_MODPROBE_CONF:=/etc/modprobe.d/stealthvm-iommu.conf}"
: "${STEALTHVM_RUN_DIR:=/var/lib/stealthvm/run}"
: "${STEALTHVM_IOMMU_VENDOR:=auto}"
: "${STEALTHVM_IOMMU_INTREMAP:=on}"
: "${STEALTHVM_IOMMU_X2APIC_OPTOUT:=off}"
: "${STEALTHVM_IOMMU_CACHING_MODE:=on}"
: "${STEALTHVM_IOMMU_EIM:=on}"
: "${STEALTHVM_IOMMU_DEV_IOTLB:=on}"
: "${STEALTHVM_IOMMU_IOAPIC_DRIVER:=qemu}"
: "${STEALTHVM_RMRR_USB:=1}"
: "${STEALTHVM_RMRR_USB_BDF:=auto}"     # R6.1: per-vendor select
: "${STEALTHVM_RMRR_IGPU:=1}"
: "${STEALTHVM_RMRR_IGPU_BDF:=auto}"    # R6.1: per-vendor select
: "${STEALTHVM_QEMU_BIN:=/opt/stealthvm/qemu/bin/qemu-system-x86_64}"
: "${STEALTHVM_SEED:?STEALTHVM_SEED must be set in stealthvm.conf (operator-provided; no module auto-generates it) -- AR-15}"

mkdir -p "${STEALTHVM_RUN_DIR}"
SUMMARY_FILE="${STEALTHVM_RUN_DIR}/${MODULE_NAME}.summary"

log_module_start "${MODULE_NAME}" "IOMMU + ACPI DMAR/IVRS hardening"

# ---------------------------------------------------------------------------
# vendor detect
# ---------------------------------------------------------------------------
detect_vendor() {
    if [[ "${STEALTHVM_IOMMU_VENDOR}" != "auto" ]]; then
        echo "${STEALTHVM_IOMMU_VENDOR}"
        return 0
    fi
    local v
    v=$(awk -F: '/^vendor_id/{gsub(/[[:space:]]/,"",$2); print $2; exit}' /proc/cpuinfo)
    case "${v}" in
        GenuineIntel) echo "intel" ;;
        AuthenticAMD) echo "amd"   ;;
        *) die "cannot detect IOMMU vendor (vendor_id='${v}')" ;;
    esac
}

# ---------------------------------------------------------------------------
# OEM/Creator seeding
# ---------------------------------------------------------------------------
iommu_derive_salt() {
    local vendor="$1" hex
    hex=$(printf '%s|iommu_acpi|%s' "${STEALTHVM_SEED}" "${vendor}" | sha256sum | awk '{print $1}')
    echo "${hex}"
}

iommu_seed_oem_ids() {
    local vendor="$1" h
    h=$(iommu_derive_salt "${vendor}")
    if [[ "${vendor}" == "intel" ]]; then
        : "${STEALTHVM_OEM_ID:=INTEL }"
        : "${STEALTHVM_OEM_TABLE_ID:=EDK2    }"
        : "${STEALTHVM_CREATOR_ID:=INTL}"
    else
        : "${STEALTHVM_OEM_ID:=AMD   }"
        : "${STEALTHVM_OEM_TABLE_ID:=AMDIOMMU}"
        : "${STEALTHVM_CREATOR_ID:=AMD }"
    fi
    : "${STEALTHVM_CREATOR_REV:=0x${h:0:8}}"
    export STEALTHVM_OEM_ID STEALTHVM_OEM_TABLE_ID STEALTHVM_CREATOR_ID STEALTHVM_CREATOR_REV
}

# ---------------------------------------------------------------------------
# host ACPI mining (informational)
# ---------------------------------------------------------------------------
mine_host_acpi() {
    local vendor="$1" sig outdir f
    have acpidump || { warn "acpidump missing; skipping host ACPI mining"; return 0; }
    outdir=$(mktemp -d)
    ( cd "${outdir}" && acpidump -b >/dev/null 2>&1 ) || true
    if [[ "${vendor}" == "intel" ]]; then sig="dmar"; else sig="ivrs"; fi
    f=$(ls "${outdir}"/${sig}*.dat 2>/dev/null | head -n1 || true)
    if [[ -n "${f}" && -r "${f}" ]]; then
        local oem_id oem_tid
        oem_id=$(dd if="${f}" bs=1 skip=10 count=6 2>/dev/null | tr -d '\0' | tr -d '\r')
        oem_tid=$(dd if="${f}" bs=1 skip=16 count=8 2>/dev/null | tr -d '\0' | tr -d '\r')
        log "mined host ${sig^^}: OEMID='${oem_id}' OEMTableID='${oem_tid}'"
        export STEALTHVM_HOST_OEM_ID="${oem_id}"
        export STEALTHVM_HOST_OEM_TABLE_ID="${oem_tid}"
    fi
    rm -rf "${outdir}"
}

# ---------------------------------------------------------------------------
# BDF validation + per-vendor selection (R6.1 RESHAPE 1)
# ---------------------------------------------------------------------------
validate_bdf() {
    local bdf="$1"
    [[ "${bdf}" =~ ^[0-9a-fA-F]{2}:[0-9a-fA-F]{2}\.[0-7]$ ]] \
        || die "invalid BDF '${bdf}' (expected BB:DD.F)"
}

iommu_select_bdf() {
    local vendor="$1" role="$2" hex idx
    case "${vendor}:${role}" in
        intel:usb)  echo "00:14.0" ;;
        intel:igpu) echo "00:02.0" ;;
        amd:usb)
            hex=$(printf '%s|rmrr|amd_xhci' "${STEALTHVM_SEED}" | sha256sum | awk '{print $1}')
            idx=$(( 16#${hex:0:7} % 2 ))
            if (( idx == 0 )); then echo "00:08.1"; else echo "04:00.3"; fi
            ;;
        amd:igpu) echo "" ;;  # suppressed; operator must override explicitly
        *) die "iommu_select_bdf: unsupported vendor/role '${vendor}/${role}'" ;;
    esac
}

# ---------------------------------------------------------------------------
# RMRR range pick (per-seed, per-role, from real-BIOS corpus) - R6.1 RESHAPE 1
# ---------------------------------------------------------------------------
iommu_rmrr_pick() {
    local tag="$1" hex idx_b idx_s
    local -a bases sizes

    hex=$(printf '%s|rmrr|%s' "${STEALTHVM_SEED}" "${tag}" | sha256sum | awk '{print $1}')
    idx_b=$(( 16#${hex:0:7} ))
    idx_s=$(( 16#${hex:8:7} ))

    case "${tag}" in
        usb)
            bases=(0x9B000000 0x9D800000 0xA0000000 0xA2000000)
            sizes=( $((24 * 1024 * 1024)) $((32 * 1024 * 1024)) $((40 * 1024 * 1024)) )
            ;;
        igpu)
            bases=(0x79000000 0x7B000000 0x7D000000 0x7F000000)
            sizes=( $((60 * 1024 * 1024)) $((70 * 1024 * 1024)) $((80 * 1024 * 1024)) )
            ;;
        *) die "iommu_rmrr_pick: unknown tag '${tag}'" ;;
    esac

    printf '%s %d\n' \
        "${bases[$(( idx_b % ${#bases[@]} ))]}" \
        "${sizes[$(( idx_s % ${#sizes[@]} ))]}"
}

iommu_rmrr_limit_hex() {
    local base="$1" size="$2"
    printf '0x%08X' $(( base + size - 1 ))
}

iommu_compose_rmrr() {
    local vendor="${1:-intel}"
    local acc="" bdf pair base size limit

    if [[ "${STEALTHVM_RMRR_USB}" == "1" ]]; then
        if [[ "${STEALTHVM_RMRR_USB_BDF}" == "auto" ]]; then
            bdf=$(iommu_select_bdf "${vendor}" usb)
        else
            bdf="${STEALTHVM_RMRR_USB_BDF}"
        fi
        if [[ -n "${bdf}" ]]; then
            validate_bdf "${bdf}"
            pair=$(iommu_rmrr_pick usb)
            base="${pair%% *}"; size="${pair##* }"
            limit=$(iommu_rmrr_limit_hex "${base}" "${size}")
            acc+="${base}-${limit}:${bdf}"
        else
            warn "no USB xHCI BDF for vendor='${vendor}'; skipping USB RMRR"
        fi
    fi

    if [[ "${STEALTHVM_RMRR_IGPU}" == "1" ]]; then
        if [[ "${STEALTHVM_RMRR_IGPU_BDF}" == "auto" ]]; then
            bdf=$(iommu_select_bdf "${vendor}" igpu)
        else
            bdf="${STEALTHVM_RMRR_IGPU_BDF}"
        fi
        if [[ -n "${bdf}" ]]; then
            validate_bdf "${bdf}"
            [[ -n "${acc}" ]] && acc+=";"
            pair=$(iommu_rmrr_pick igpu)
            base="${pair%% *}"; size="${pair##* }"
            limit=$(iommu_rmrr_limit_hex "${base}" "${size}")
            acc+="${base}-${limit}:${bdf}"
        else
            warn "no iGPU BDF for vendor='${vendor}'; skipping iGPU RMRR (set STEALTHVM_RMRR_IGPU=0 or override STEALTHVM_RMRR_IGPU_BDF)"
        fi
    fi

    echo "${acc}"
}

# ---------------------------------------------------------------------------
# DMAR Flags composer (R6.1 RESHAPE 2)
# ---------------------------------------------------------------------------
dmar_compose_flags() {
    local brand="${CPUID_BRAND:-}"
    local h roll_x2apic roll_platform family
    local bit_intr_remap=1 bit_x2apic_optout=0 bit_platform_opt_in=0

    h=$(printf '%s|dmar_flags|%s' "${STEALTHVM_SEED}" "${brand}" | sha256sum | awk '{print $1}')
    roll_x2apic=$(( 16#${h:0:2} ))
    roll_platform=$(( 16#${h:2:2} ))

    case "${brand}" in
        *"Xeon(R) Platinum 83"*|*"Xeon(R) Gold 63"*|*"Xeon(R) Silver 43"*) family="icx" ;;
        *"Xeon(R) Gold 61"*|*"Xeon(R) Gold 62"*|\
        *"Xeon(R) W-21"*|*"Xeon(R) W-22"*|*"Xeon(R) Silver 42"*) family="skx" ;;
        *"Core(TM) i"[3579]"-12"*|*"Core(TM) i"[3579]"-13"*|*"Core(TM) i"[3579]"-14"*) family="adl" ;;
        *"EPYC"*|*"Ryzen"*|*"AMD "*) family="amd" ;;
        *)
            warn "dmar_compose_flags: unrecognised CPUID_BRAND='${brand}', defaulting to ADL"
            family="adl" ;;
    esac

    case "${family}" in
        adl)
            (( roll_platform < 76 ))  && bit_platform_opt_in=1 ;;
        skx)
            (( roll_x2apic   < 102 )) && bit_x2apic_optout=1
            (( roll_platform < 26 ))  && bit_platform_opt_in=1 ;;
        icx)
            (( roll_x2apic   < 51 ))  && bit_x2apic_optout=1
            (( roll_platform < 204 )) && bit_platform_opt_in=1 ;;
        amd|*)
            bit_intr_remap=0; bit_x2apic_optout=0; bit_platform_opt_in=0 ;;
    esac

    local flags=$(( (bit_intr_remap << 0) | (bit_x2apic_optout << 1) | (bit_platform_opt_in << 2) ))
    log "dmar_compose_flags brand='${brand}' family=${family} -> 0x$(printf '%02x' "${flags}")"
    printf '0x%02x\n' "${flags}"
}

# ---------------------------------------------------------------------------
# QEMU support probe
# ---------------------------------------------------------------------------
validate_qemu_support() {
    local vendor="$1" wanted
    if [[ ! -x "${STEALTHVM_QEMU_BIN}" ]]; then
        warn "${STEALTHVM_QEMU_BIN} missing; skipping QEMU probe"
        return 0
    fi
    if [[ "${vendor}" == "intel" ]]; then wanted="intel-iommu"; else wanted="amd-iommu"; fi
    "${STEALTHVM_QEMU_BIN}" -device help 2>&1 | grep -Eq "(^|\")${wanted}(\"|$| )" \
        || die "QEMU at ${STEALTHVM_QEMU_BIN} does not advertise ${wanted}"
    log "QEMU supports ${wanted}"
}

# ---------------------------------------------------------------------------
# Writers
# ---------------------------------------------------------------------------
write_modprobe_conf() {
    local vendor="$1" tmp existing=""
    install -d -m 0755 "$(dirname "${IOMMU_MODPROBE_CONF}")"
    if [[ -r "${IOMMU_MODPROBE_CONF}" ]]; then
        existing=$(grep -vE '^(options (kvm|intel_iommu|amd_iommu)\b)' "${IOMMU_MODPROBE_CONF}" || true)
    fi
    tmp=$(mktemp "${IOMMU_MODPROBE_CONF}.XXXXXX")
    {
        [[ -n "${existing}" ]] && printf '%s\n' "${existing}"
        cat <<EOF
# Generated by modules/18-iommu-acpi.sh - StealthVM R6.1 D3.
options kvm nx_huge_pages=force
EOF
        if [[ "${vendor}" == "intel" ]]; then
            cat <<'EOF'
options intel_iommu igfx_off=0 intremap=on
EOF
        else
            cat <<'EOF'
options amd_iommu fullflush=0
EOF
        fi
    } > "${tmp}"
    chmod 0644 "${tmp}"
    mv "${tmp}" "${IOMMU_MODPROBE_CONF}"
    log "wrote ${IOMMU_MODPROBE_CONF}"
}

# AR-16: emit one KEY='VALUE' line as DATA, never as shell. The value is
# single-quoted and any embedded single quote is escaped ('\'') so delimiters
# (';'), spaces and multiple ranges survive a `source` intact instead of being
# split into commands. Modules 06 and 20 source this file, so the quoting is
# transparent to the variable they read.
emit_env_kv() {
    local key="$1" val="$2" esc
    esc=${val//\'/\'\\\'\'}
    printf "%s='%s'\n" "${key}" "${esc}"
}

# AR-16: re-read the file we just wrote in a clean subshell exactly as modules
# 06/20 will (source), and confirm the delimiter-bearing values round-trip
# intact. A value that the shell tries to interpret (the old unquoted
# "RANGES=a;b") makes the subshell fail under set -e and is rejected before the
# file is published.
verify_env_roundtrip() {
    local file="$1" want_rmrr="$2" want_dmar="$3" got_rmrr got_dmar
    if ! got_rmrr=$( set -euo pipefail; . "${file}"; printf '%s' "${STEALTHVM_RMRR_RANGES-}" ); then
        die "iommu-env failed to source cleanly (a value was interpreted as shell): ${file}"
    fi
    got_dmar=$( set -euo pipefail; . "${file}"; printf '%s' "${STEALTHVM_DMAR_FLAGS-}" )
    [[ "${got_rmrr}" == "${want_rmrr}" ]] \
        || die "iommu-env round-trip mismatch STEALTHVM_RMRR_RANGES: wrote [${want_rmrr}] read [${got_rmrr}]"
    [[ "${got_dmar}" == "${want_dmar}" ]] \
        || die "iommu-env round-trip mismatch STEALTHVM_DMAR_FLAGS: wrote [${want_dmar}] read [${got_dmar}]"
}

write_env_file() {
    local vendor="$1" rmrr dmar_flags tmp
    rmrr=$(iommu_compose_rmrr "${vendor}")
    if [[ "${vendor}" == "intel" ]]; then
        dmar_flags=$(dmar_compose_flags)
    else
        dmar_flags="0x00"
    fi
    export STEALTHVM_DMAR_FLAGS="${dmar_flags}"

    # R7.1 D2: derive DSDT IOMMU HID from vendor
    local dsdt_hid=""
    case "${vendor}" in
        intel) dsdt_hid="ACPI0030" ;;
        amd)   dsdt_hid="AMDI0030" ;;
    esac

    install -d -m 0755 "$(dirname "${IOMMU_ENV_FILE}")"
    tmp=$(mktemp "${IOMMU_ENV_FILE}.XXXXXX")
    {
        printf '# Generated by modules/18-iommu-acpi.sh @ %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        emit_env_kv STEALTHVM_IOMMU_VENDOR        "${vendor}"
        emit_env_kv STEALTHVM_IOMMU_MODEL         "${vendor}"
        emit_env_kv STEALTHVM_IOMMU_INTREMAP      "${STEALTHVM_IOMMU_INTREMAP}"
        emit_env_kv STEALTHVM_IOMMU_X2APIC_OPTOUT "${STEALTHVM_IOMMU_X2APIC_OPTOUT}"
        emit_env_kv STEALTHVM_IOMMU_CACHING_MODE  "${STEALTHVM_IOMMU_CACHING_MODE}"
        emit_env_kv STEALTHVM_IOMMU_EIM           "${STEALTHVM_IOMMU_EIM}"
        emit_env_kv STEALTHVM_IOMMU_DEV_IOTLB     "${STEALTHVM_IOMMU_DEV_IOTLB}"
        emit_env_kv STEALTHVM_IOMMU_IOAPIC_DRIVER "${STEALTHVM_IOMMU_IOAPIC_DRIVER}"
        emit_env_kv STEALTHVM_RMRR_RANGES         "${rmrr}"
        emit_env_kv STEALTHVM_DMAR_FLAGS          "${dmar_flags}"
        emit_env_kv STEALTHVM_OEM_ID              "${STEALTHVM_OEM_ID}"
        emit_env_kv STEALTHVM_OEM_TABLE_ID        "${STEALTHVM_OEM_TABLE_ID}"
        emit_env_kv STEALTHVM_CREATOR_ID          "${STEALTHVM_CREATOR_ID}"
        emit_env_kv STEALTHVM_CREATOR_REV         "${STEALTHVM_CREATOR_REV}"
        printf '# R7.1 D2: DSDT ACPI0030/AMDI0030 HID (consumed by module 06 + patches/qemu-acpi/v5-dsdt-iommu.patch)\n'
        emit_env_kv STEALTHVM_DSDT_IOMMU_HID      "${dsdt_hid}"
        emit_env_kv STEALTHVM_DSDT_IOMMU_SEGMENT  "${STEALTHVM_DSDT_IOMMU_SEGMENT:-0}"
        emit_env_kv STEALTHVM_ENV_VM               "${VM_NAME:-}"
    } >"${tmp}"
    chmod 0644 "${tmp}"

    # AR-16: reject a file that does not source cleanly / loses values.
    verify_env_roundtrip "${tmp}" "${rmrr}" "${dmar_flags}"

    mv "${tmp}" "${IOMMU_ENV_FILE}"
    log "wrote ${IOMMU_ENV_FILE}"
}

write_summary() {
    local vendor="$1"
    {
        printf 'module: %s\n' "${MODULE_NAME}"
        printf 'timestamp: %s\n' "$(date -Iseconds)"
        printf 'vendor: %s\n' "${vendor}"
        printf 'rmrr: %s\n' "$(iommu_compose_rmrr "${vendor}")"
        printf 'dmar_flags: %s\n' "${STEALTHVM_DMAR_FLAGS:-0x00}"
        printf 'oem_id: %s\n' "${STEALTHVM_OEM_ID}"
        printf 'oem_table_id: %s\n' "${STEALTHVM_OEM_TABLE_ID}"
        printf 'creator_id: %s\n' "${STEALTHVM_CREATOR_ID}"
        printf 'creator_rev: %s\n' "${STEALTHVM_CREATOR_REV}"
        printf 'host_oem_id: %s\n' "${STEALTHVM_HOST_OEM_ID:-<not-mined>}"
        printf 'host_oem_table_id: %s\n' "${STEALTHVM_HOST_OEM_TABLE_ID:-<not-mined>}"
    } > "${SUMMARY_FILE}"
    log "summary at ${SUMMARY_FILE}"
}

if [[ "${STEALTHVM_LIB:-0}" == "1" ]]; then
    STEALTHVM_IOMMU_ACPI_LIB=1
    export STEALTHVM_IOMMU_ACPI_LIB
    export -f iommu_derive_salt iommu_seed_oem_ids iommu_compose_rmrr \
              iommu_rmrr_pick iommu_rmrr_limit_hex iommu_select_bdf \
              dmar_compose_flags validate_bdf
    return 0 2>/dev/null || exit 0
fi

main() {
    local vendor
    vendor=$(detect_vendor)
    log "IOMMU vendor: ${vendor}"
    mine_host_acpi "${vendor}"
    iommu_seed_oem_ids "${vendor}"
    validate_qemu_support "${vendor}"
    write_modprobe_conf "${vendor}"
    write_env_file "${vendor}"
    write_summary "${vendor}"
    log "done"
}

main "$@"

log_module_end "${MODULE_NAME}"
