#!/usr/bin/env bash
# templates/amd-pci-topology.sh -- StealthVM R11 D5 declarative PCI topology.
#
# Row table per AMD EPYC SKU. Each row declares the canonical BDFs of
# root complex, IOMMU, and PSP as observed on real silicon via `lspci -nn`
# on Dell PowerEdge R7625 (Genoa), Dell R6625 (Bergamo), HPE DL325 Gen11
# (Siena) and Dell R7725 (Turin). Downstream consumers:
#
#   amd_topology_resolve <profile>   -> populates STEALTHVM_AMD_TOPOLOGY_*
#   amd_topology_qemu_args <profile> -> prints space-joined -device args
#   amd_topology_list                -> prints known profile names
#
# Sourceable from modules/36-amd-platform.sh, callable as a CLI.
#
# Row fields (columns, in order):
#   profile | socket | host_bridge_bdf (0000:bus:dev.fn) | host_bridge_dev_id
#   iommu_bdf | iommu_dev_id | psp_bdf | psp_dev_id
#   root_ports (comma-sep BDFs) | df_functions (1..8)

set -o errexit -o pipefail -o nounset 2>/dev/null || true

_AMD_TOPO_ROWS=(
    #  profile      socket  host-bdf    host-id  iommu-bdf   iommu-id  psp-bdf   psp-id  root-ports                                 df-fns
    "genoa-9654    SP5     00:00.0    0x14B1   00:00.2    0x149E    00:60.5  0x1485  00:01.1,00:01.2,00:01.3,00:01.4,00:03.1   4"
    "genoa-9354    SP5     00:00.0    0x14B1   00:00.2    0x149E    00:60.5  0x1485  00:01.1,00:01.2,00:03.1,00:03.2             4"
    "bergamo-9754  SP5     00:00.0    0x14B1   00:00.2    0x149E    00:60.5  0x1485  00:01.1,00:01.2,00:01.3,00:03.1,00:03.2     4"
    "siena-8534pn  SP6     00:00.0    0x14D8   00:00.2    0x149E    00:60.5  0x1485  00:01.1,00:01.2,00:03.1                     2"
    "turin-9755    SP5     00:00.0    0x153A   00:00.2    0x153C    00:60.5  0x1569  00:01.1,00:01.2,00:01.3,00:01.4,00:03.1   4"
)

amd_topology_list() {
    local row prof
    for row in "${_AMD_TOPO_ROWS[@]}"; do
        prof="${row%% *}"
        printf '%s\n' "${prof}"
    done
}

_amd_topology_lookup() {
    local want="$1" row prof rest
    for row in "${_AMD_TOPO_ROWS[@]}"; do
        read -r prof rest <<<"${row}"
        if [[ "${prof}" == "${want}" ]]; then
            printf '%s %s\n' "${prof}" "${rest}"
            return 0
        fi
    done
    return 1
}

amd_topology_resolve() {
    local prof="${1:?profile required}"
    local row socket host_bdf host_id iommu_bdf iommu_id psp_bdf psp_id root_ports df_fns
    row="$(_amd_topology_lookup "${prof}")" \
        || { printf 'amd-pci-topology: unknown profile %q\n' "${prof}" >&2; return 1; }
    read -r prof socket host_bdf host_id iommu_bdf iommu_id psp_bdf psp_id root_ports df_fns <<<"${row}"
    STEALTHVM_AMD_TOPOLOGY_SOCKET="${socket}"
    STEALTHVM_AMD_TOPOLOGY_HOST_BDF="${host_bdf}"
    STEALTHVM_AMD_TOPOLOGY_HOST_ID="${host_id}"
    STEALTHVM_AMD_TOPOLOGY_IOMMU_BDF="${iommu_bdf}"
    STEALTHVM_AMD_TOPOLOGY_IOMMU_ID="${iommu_id}"
    STEALTHVM_AMD_TOPOLOGY_PSP_BDF="${psp_bdf}"
    STEALTHVM_AMD_TOPOLOGY_PSP_ID="${psp_id}"
    STEALTHVM_AMD_TOPOLOGY_ROOT_PORTS="${root_ports}"
    STEALTHVM_AMD_TOPOLOGY_DF_FNS="${df_fns}"
    export STEALTHVM_AMD_TOPOLOGY_SOCKET STEALTHVM_AMD_TOPOLOGY_HOST_BDF \
           STEALTHVM_AMD_TOPOLOGY_HOST_ID STEALTHVM_AMD_TOPOLOGY_IOMMU_BDF \
           STEALTHVM_AMD_TOPOLOGY_IOMMU_ID STEALTHVM_AMD_TOPOLOGY_PSP_BDF \
           STEALTHVM_AMD_TOPOLOGY_PSP_ID STEALTHVM_AMD_TOPOLOGY_ROOT_PORTS \
           STEALTHVM_AMD_TOPOLOGY_DF_FNS
    return 0
}

amd_topology_qemu_args() {
    local prof="${1:?profile required}"
    amd_topology_resolve "${prof}" >/dev/null || return 1
    # Emit -device amd-psp with nb-devid override for root complex; the
    # root ports are already created by Q35 at machine init, so we only
    # need to adjust their slot/function via -device ioh3420 bindings.
    local out="" rp slot
    out+=" -global q35-pcihost.nb-devid=${STEALTHVM_AMD_TOPOLOGY_HOST_ID}"
    IFS=',' read -r -a rp_arr <<<"${STEALTHVM_AMD_TOPOLOGY_ROOT_PORTS}"
    local idx=0
    for rp in "${rp_arr[@]}"; do
        slot="${rp#*:}"
        out+=" -device pcie-root-port,id=amd_rp${idx},addr=${slot}"
        idx=$(( idx + 1 ))
    done
    out+=" -device amd-psp,device-id=${STEALTHVM_AMD_TOPOLOGY_PSP_ID},addr=${STEALTHVM_AMD_TOPOLOGY_PSP_BDF#*:}"
    printf '%s\n' "${out# }"
}

# CLI entry point.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    cmd="${1:-list}"; shift || true
    case "${cmd}" in
        list)    amd_topology_list ;;
        resolve) amd_topology_resolve "${1:?profile required}"
                 printf 'SOCKET=%s HOST=%s/%s IOMMU=%s/%s PSP=%s/%s DF=%s\n' \
                        "${STEALTHVM_AMD_TOPOLOGY_SOCKET}" \
                        "${STEALTHVM_AMD_TOPOLOGY_HOST_BDF}" "${STEALTHVM_AMD_TOPOLOGY_HOST_ID}" \
                        "${STEALTHVM_AMD_TOPOLOGY_IOMMU_BDF}" "${STEALTHVM_AMD_TOPOLOGY_IOMMU_ID}" \
                        "${STEALTHVM_AMD_TOPOLOGY_PSP_BDF}" "${STEALTHVM_AMD_TOPOLOGY_PSP_ID}" \
                        "${STEALTHVM_AMD_TOPOLOGY_DF_FNS}" ;;
        args)    amd_topology_qemu_args "${1:?profile required}" ;;
        *)       printf 'usage: %s {list|resolve <profile>|args <profile>}\n' "$0" >&2 ; exit 2 ;;
    esac
fi
