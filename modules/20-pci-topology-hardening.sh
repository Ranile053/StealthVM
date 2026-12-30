#!/usr/bin/env bash
# modules/20-pci-topology-hardening.sh
# StealthVM R7 D2 — PCI topology <-> RMRR BDF coherence emitter.
#
# Prereq: modules/18-iommu-acpi.sh must have written ${IOMMU_ENV_FILE} with
#         STEALTHVM_RMRR_RANGES in the form 0x%x-0x%x:%x:%x.%x[;0x%x-0x%x:%x:%x.%x...]
#         AND STEALTHVM_DSDT_IOMMU_HID (module 18 owns this variable;
#         module 20 ONLY consumes it — never writes it back).
# Order:  install this AFTER module 18 and BEFORE module 06.
#
# Produces (scoped strictly to PCI-topology concerns, no cross-group writes),
# both files or neither:
#   ${STEALTHVM_PREFIX}/xml-snippets/20-pci-topology.xml
#   ${STEALTHVM_PREFIX}/pci-topology-env     — PCI_* variables only
#
# Env-file ownership (R7):
#   /opt/stealthvm/iommu-env          <- module 18 (STEALTHVM_DSDT_IOMMU_HID,
#                                       STEALTHVM_RMRR_RANGES, STEALTHVM_DMAR_*)
#   /opt/stealthvm/pci-topology-env   <- module 20 (STEALTHVM_PCI_XHCI_SLOT,
#                                       STEALTHVM_PCI_IGPU_SLOT,
#                                       STEALTHVM_PCI_XHCI_BDF,
#                                       STEALTHVM_PCI_IGPU_BDF,
#                                       STEALTHVM_PCIHP_HID,
#                                       STEALTHVM_PCI_TOPO_SNIPPET,
#                                       STEALTHVM_RMRR_BDF_LIST)
#   /opt/stealthvm/rdtsc-env          <- module 19 (RDTSC_*, TSC_DEADLINE_*)
#
# Module 06 sources iommu-env first, then pci-topology-env, so there is no
# order-of-source hazard: module 20 cannot stomp module 18's HID because
# module 20 does not write that variable at all.

set -Eeuo pipefail

STEALTHVM_ROOT="${STEALTHVM_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
# shellcheck source=../lib/common.sh
. "${STEALTHVM_ROOT}/lib/common.sh"
# shellcheck source=../lib/file-txn.sh
. "${STEALTHVM_ROOT}/lib/file-txn.sh"

MODULE_NAME="20-pci-topology"
MODULE_TAG="[pci-topo]"

log()  { printf '%s %s %s\n'       "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*"; }
warn() { printf '%s %s WARN  %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*" >&2; }
die()  { printf '%s %s FATAL %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*" >&2; exit "${2:-1}"; }
have() { local _c; for _c in "$@"; do command -v "$_c" >/dev/null 2>&1 || return 1; done; }

: "${STEALTHVM_PREFIX:=/opt/stealthvm}"
: "${STEALTHVM_RUN_DIR:=/var/lib/stealthvm/run}"
: "${IOMMU_ENV_FILE:=${STEALTHVM_PREFIX}/iommu-env}"
: "${PCI_TOPO_ENV_FILE:=${STEALTHVM_PREFIX}/pci-topology-env}"
: "${XML_SNIPPETS_DIR:=${STEALTHVM_PREFIX}/xml-snippets}"
: "${PCI_TOPO_SNIPPET:=${XML_SNIPPETS_DIR}/20-pci-topology.xml}"
: "${STEALTHVM_PCI_TOPO_ENABLE:=1}"
: "${GPU_PASSTHROUGH_MODE:=}"
: "${STEALTHVM_SEED:?STEALTHVM_SEED must be set in stealthvm.conf (operator-provided; no module auto-generates it) -- AR-15}"

SUMMARY_FILE="${STEALTHVM_RUN_DIR}/${MODULE_NAME}.summary"
mkdir -p "${STEALTHVM_RUN_DIR}"

# ---------------------------------------------------------------------------
# Preflight — consume (never mutate) iommu-env.
# ---------------------------------------------------------------------------
topo_preflight() {
    log "preflight"
    [[ "${STEALTHVM_PCI_TOPO_ENABLE}" == "1" ]] \
        || { log "disabled (STEALTHVM_PCI_TOPO_ENABLE=0), skipping"; exit 0; }
    have install || die "'install' missing"
    have mktemp  || die "'mktemp' missing"
    have awk     || die "'awk' missing"
    have grep    || die "'grep' missing"
    [[ -r "${IOMMU_ENV_FILE}" ]] \
        || die "${IOMMU_ENV_FILE} missing - run modules/18-iommu-acpi.sh before module 20"

    # shellcheck source=/dev/null
    source "${IOMMU_ENV_FILE}"

    [[ -n "${STEALTHVM_RMRR_RANGES:-}" ]] \
        || die "STEALTHVM_RMRR_RANGES empty in ${IOMMU_ENV_FILE}"
    [[ -n "${STEALTHVM_DSDT_IOMMU_HID:-}" ]] \
        || die "STEALTHVM_DSDT_IOMMU_HID missing from ${IOMMU_ENV_FILE} — module 18 must emit it (module 20 does not derive or write this variable)"

    log "consuming from ${IOMMU_ENV_FILE}: STEALTHVM_DSDT_IOMMU_HID=${STEALTHVM_DSDT_IOMMU_HID}"
}

# ---------------------------------------------------------------------------
# Parse semicolon-separated STEALTHVM_RMRR_RANGES into TOPO_RMRR_BDFS array
# and TOPO_RMRR_BASE["BB:DD.F"] -> 0x<base> associative map.
# Entry grammar from module 18: 0x%08X-0x%08X:BB:DD.F
# ---------------------------------------------------------------------------
declare -ga TOPO_RMRR_BDFS=()
declare -gA TOPO_RMRR_BASE=()

topo_parse_rmrr() {
    local ranges="${STEALTHVM_RMRR_RANGES}"
    local entry
    TOPO_RMRR_BDFS=()
    TOPO_RMRR_BASE=()
    IFS=';' read -ra _entries <<< "${ranges}"
    for entry in "${_entries[@]}"; do
        [[ -z "${entry}" ]] && continue
        if [[ "${entry}" =~ ^(0x[0-9a-fA-F]+)-(0x[0-9a-fA-F]+):([0-9a-fA-F]{2}):([0-9a-fA-F]{2})\.([0-7])$ ]]; then
            local base="${BASH_REMATCH[1]}"
            local bus="${BASH_REMATCH[3]}"
            local dev="${BASH_REMATCH[4]}"
            local fun="${BASH_REMATCH[5]}"
            local bdf
            bdf="$(printf '%s:%s.%s' "${bus,,}" "${dev,,}" "${fun}")"
            TOPO_RMRR_BDFS+=("${bdf}")
            TOPO_RMRR_BASE["${bdf}"]="${base}"
        else
            die "malformed RMRR entry '${entry}' (expected 0x%x-0x%x:BB:DD.F)"
        fi
    done
    (( ${#TOPO_RMRR_BDFS[@]} > 0 )) \
        || die "no BDFs parsed from STEALTHVM_RMRR_RANGES='${STEALTHVM_RMRR_RANGES}'"
    log "parsed ${#TOPO_RMRR_BDFS[@]} RMRR BDF(s): ${TOPO_RMRR_BDFS[*]}"
}

# ---------------------------------------------------------------------------
# Emit the XML snippet that module 06 splices into the generated domain.
# One qemu-xhci at the first USB RMRR BDF (00:14.0 preferred, then 00:08.1,
# 04:00.3 as extra indices); iGPU emulation or stub at 00:02.0 when the
# RMRR declares it; generic pci-bridge stub for any other BDF so that
# /sys/bus/pci/devices/<bdf>/iommu_group resolves inside the guest.
#
# Side effect: populates PCI_XHCI_* and PCI_IGPU_* globals for the subsequent
# pci-topology-env write (replaces the old env-mirror of STEALTHVM_DSDT_IOMMU_HID).
# ---------------------------------------------------------------------------
PCI_XHCI_SLOT=""
PCI_XHCI_BDF=""
PCI_IGPU_SLOT=""
PCI_IGPU_BDF=""

topo_emit_snippet() {
    install -d -m 0755 "${XML_SNIPPETS_DIR}"
    local tmp="${TXN_DIR}/snippet"

    local have_xhci=0 extra_idx=1
    local bdf bus_hex dev_hex fun_hex bus_x slot_x fun_x rest
    for bdf in "${TOPO_RMRR_BDFS[@]}"; do
        bus_hex="${bdf%%:*}"
        rest="${bdf#*:}"
        dev_hex="${rest%%.*}"
        fun_hex="${rest##*.}"
        bus_x="0x${bus_hex}"
        slot_x="0x${dev_hex}"
        fun_x="0x${fun_hex}"

        case "${bdf}" in
            00:14.0|00:08.1|04:00.3)
                if (( have_xhci == 0 )); then
                    cat >> "${tmp}" <<EOF
<controller type='usb' model='qemu-xhci' index='0'>
  <address type='pci' domain='0x0000' bus='${bus_x}' slot='${slot_x}' function='${fun_x}'/>
</controller>
EOF
                    have_xhci=1
                    PCI_XHCI_SLOT="${slot_x}"
                    PCI_XHCI_BDF="${bdf}"
                else
                    cat >> "${tmp}" <<EOF
<controller type='usb' model='qemu-xhci' index='${extra_idx}'>
  <address type='pci' domain='0x0000' bus='${bus_x}' slot='${slot_x}' function='${fun_x}'/>
</controller>
EOF
                    extra_idx=$(( extra_idx + 1 ))
                fi
                ;;
            00:02.0)
                PCI_IGPU_SLOT="${slot_x}"
                PCI_IGPU_BDF="${bdf}"
                case "${GPU_PASSTHROUGH_MODE}" in
                    emulated-iommu-group)
                        cat >> "${tmp}" <<EOF
<qemu:commandline xmlns:qemu='http://libvirt.org/schemas/domain/qemu/1.0'>
  <qemu:arg value='-device'/>
  <qemu:arg value='vfio-pci,host=0000:00:02.0,bus=pcie.0,addr=0x02.0x0,x-vga=on,id=hostdev-igpu-rmrr'/>
</qemu:commandline>
EOF
                        ;;
                    *)
                        cat >> "${tmp}" <<EOF
<qemu:commandline xmlns:qemu='http://libvirt.org/schemas/domain/qemu/1.0'>
  <qemu:arg value='-device'/>
  <qemu:arg value='pci-bridge,bus=pcie.0,addr=0x02.0x0,chassis_nr=255,id=rmrr-igpu-stub'/>
</qemu:commandline>
EOF
                        ;;
                esac
                ;;
            *)
                warn "unmapped RMRR BDF ${bdf}; emitting generic pci-bridge stub"
                cat >> "${tmp}" <<EOF
<qemu:commandline xmlns:qemu='http://libvirt.org/schemas/domain/qemu/1.0'>
  <qemu:arg value='-device'/>
  <qemu:arg value='pci-bridge,bus=pcie.0,addr=${slot_x}.${fun_x},chassis_nr=$((16#${dev_hex} + 16#${fun_hex} + 128)),id=rmrr-stub-${bus_hex}_${dev_hex}_${fun_hex}'/>
</qemu:commandline>
EOF
                ;;
        esac
    done

    install -m 0644 -o root -g root "${tmp}" "${PCI_TOPO_SNIPPET}"
    log "wrote ${PCI_TOPO_SNIPPET}"
    log "topology slots: xhci=${PCI_XHCI_SLOT:-<none>} (${PCI_XHCI_BDF:-<none>}) igpu=${PCI_IGPU_SLOT:-<none>} (${PCI_IGPU_BDF:-<none>})"
}

# ---------------------------------------------------------------------------
# Write ${PCI_TOPO_ENV_FILE} — PCI-topology-scoped variables ONLY.
# Module 20 never writes STEALTHVM_DSDT_IOMMU_HID or STEALTHVM_DSDT_IOMMU_SEGMENT;
# those belong to module 18 / iommu-env and are consumed from there.
# ---------------------------------------------------------------------------
topo_write_env() {
    local csv=""
    local bdf
    for bdf in "${TOPO_RMRR_BDFS[@]}"; do
        [[ -n "${csv}" ]] && csv+=","
        csv+="${bdf}"
    done

    local tmp="${TXN_DIR}/env"
    cat > "${tmp}" <<EOF
# Generated by modules/20-pci-topology-hardening.sh @ $(date -u +%Y-%m-%dT%H:%M:%SZ)
# Scope: PCI topology only. STEALTHVM_DSDT_IOMMU_HID / _SEGMENT are owned by
# module 18 and live in \${IOMMU_ENV_FILE}; module 20 never writes them here.
# Source order in module 06: iommu-env first, then this file.
STEALTHVM_PCI_TOPO_SNIPPET=${PCI_TOPO_SNIPPET}
STEALTHVM_RMRR_BDF_LIST=${csv}
STEALTHVM_PCI_XHCI_SLOT=${PCI_XHCI_SLOT}
STEALTHVM_PCI_XHCI_BDF=${PCI_XHCI_BDF}
STEALTHVM_PCI_IGPU_SLOT=${PCI_IGPU_SLOT}
STEALTHVM_PCI_IGPU_BDF=${PCI_IGPU_BDF}
STEALTHVM_PCIHP_HID=ACPI0033
EOF
    install -m 0644 -o root -g root "${tmp}" "${PCI_TOPO_ENV_FILE}"
    log "wrote ${PCI_TOPO_ENV_FILE}"
}

# ---------------------------------------------------------------------------
# Cross-validate against ${STEALTHVM_PREFIX}/<VM_NAME>.xml if already present.
# ---------------------------------------------------------------------------
topo_validate_existing_xml() {
    local xml
    for xml in "${STEALTHVM_PREFIX}"/*.xml; do
        [[ -r "${xml}" ]] || continue
        local missing=0 bdf bus_hex dev_hex fun_hex rest
        for bdf in "${TOPO_RMRR_BDFS[@]}"; do
            bus_hex="${bdf%%:*}"
            rest="${bdf#*:}"
            dev_hex="${rest%%.*}"
            fun_hex="${rest##*.}"
            if ! grep -qE "bus='0x${bus_hex}'[[:space:]]+slot='0x${dev_hex}'[[:space:]]+function='0x${fun_hex}'" "${xml}" \
               && ! grep -qE "addr=0x${dev_hex}\.0x${fun_hex}" "${xml}" \
               && ! grep -qE "addr=${dev_hex}\.${fun_hex}" "${xml}"; then
                warn "${xml}: RMRR BDF ${bdf} has no backing device (module 06 will refresh)"
                missing=$(( missing + 1 ))
            fi
        done
        if (( missing == 0 )); then
            log "${xml} PCI topology satisfies all RMRR BDF anchors"
        fi
    done
}

topo_summary() {
    {
        printf 'module: %s\n' "${MODULE_NAME}"
        printf 'timestamp: %s\n' "$(date -Iseconds)"
        # Informational only — module 20 CONSUMES these from module 18:
        printf 'consumed_STEALTHVM_DSDT_IOMMU_HID=%s (from %s)\n' \
            "${STEALTHVM_DSDT_IOMMU_HID}" "${IOMMU_ENV_FILE}"
        # Written by module 20:
        printf 'STEALTHVM_PCIHP_HID=%s\n' "ACPI0033"
        printf 'STEALTHVM_PCI_TOPO_SNIPPET=%s\n' "${PCI_TOPO_SNIPPET}"
        printf 'STEALTHVM_PCI_XHCI_SLOT=%s (bdf=%s)\n' "${PCI_XHCI_SLOT}" "${PCI_XHCI_BDF}"
        printf 'STEALTHVM_PCI_IGPU_SLOT=%s (bdf=%s)\n' "${PCI_IGPU_SLOT}" "${PCI_IGPU_BDF}"
        printf 'rmrr_bdfs=%s\n' "${TOPO_RMRR_BDFS[*]}"
    } > "${SUMMARY_FILE}"
    log "summary at ${SUMMARY_FILE}"
}

# Library mode: callers can source to pull the parsed arrays.
if [[ "${STEALTHVM_LIB:-0}" == "1" ]]; then
    STEALTHVM_PCI_TOPO_LIB=1
    export STEALTHVM_PCI_TOPO_LIB
    export -f topo_parse_rmrr
    return 0 2>/dev/null || exit 0
fi

main() {
    log "begin"
    topo_preflight
    topo_parse_rmrr
    log "DSDT IOMMU HID (read-only from module 18): ${STEALTHVM_DSDT_IOMMU_HID}"
    txn_begin "${MODULE_NAME}"
    txn_track "${PCI_TOPO_SNIPPET}" "${PCI_TOPO_ENV_FILE}"
    topo_emit_snippet
    topo_write_env
    txn_commit
    topo_validate_existing_xml
    topo_summary
    log "done"
}

main "$@"
