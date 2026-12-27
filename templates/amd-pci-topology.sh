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
#   amd_<family>_emit_libvirt_fragment -> per-persona <qemu:commandline>
#                                         override consumed by m33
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

# ---------------------------------------------------------------------
# Per-persona libvirt <qemu:commandline> override fragments (m33).
# One table-driven emitter, four family wrappers.  The row supplies every
# BDF/ID; nothing below hardcodes a Genoa-only layout.
# ---------------------------------------------------------------------

# Convert a corpus PSP label (00:60.5, i.e. the shifted ECAM devfn byte)
# or a conventional BDF into QEMU's `addr=<slot>.<function>` form.
_amd_libvirt_psp_addr() {
    local bdf="${1:?psp bdf required}" bus dev fn dev_num
    IFS=':.' read -r bus dev fn <<<"${bdf}"
    [[ -n "${bus}" && -n "${dev}" && -n "${fn}" ]] || return 1
    dev_num=$(( 16#${dev} ))
    # 0x60 in the OEM label is the devfn byte for slot 0x0c; the PCI slot
    # field itself is only five bits.  Conventional slots pass through.
    if (( dev_num > 0x1f )); then
        dev_num=$(( dev_num >> 3 ))
    fi
    printf '0x%02x.0x%x' "${dev_num}" $(( 16#${fn} ))
}

_amd_emit_libvirt_fragment_for_profile() {
    local want="${1:?profile required}" row prof socket host_bdf host_id
    local iommu_bdf iommu_id psp_bdf psp_id root_ports df_fns
    local rp rp_slot rp_dev rp_fn idx=0 net_idx="" psp_addr
    local -a rp_arr=()

    row="$(_amd_topology_lookup "${want}")" \
        || { printf 'amd-pci-topology: unknown profile %q\n' "${want}" >&2; return 1; }
    read -r prof socket host_bdf host_id iommu_bdf iommu_id psp_bdf psp_id root_ports df_fns <<<"${row}"
    psp_addr="$(_amd_libvirt_psp_addr "${psp_bdf}")" \
        || { printf 'amd-pci-topology: bad PSP BDF %q for %s\n' "${psp_bdf}" "${prof}" >&2; return 1; }

    IFS=',' read -r -a rp_arr <<<"${root_ports}"
    for rp in "${rp_arr[@]}"; do
        rp_slot="${rp#*:}"          # e.g. 01.1 (slot.function)
        rp_dev="${rp_slot%%.*}"
        rp_fn="${rp_slot#*.}"
        if [[ "${rp_dev}" == "03" && -z "${net_idx}" ]]; then
            net_idx="${idx}"
        fi
        idx=$(( idx + 1 ))
    done
    if [[ -z "${net_idx}" ]]; then
        printf 'amd-pci-topology: %s has no slot-3 root port for virtio-net\n' "${prof}" >&2
        return 1
    fi

    printf '%s\n' '<qemu:commandline xmlns:qemu='"'"'http://libvirt.org/schemas/domain/qemu/1.0'"'"'>'
    printf '  <!-- StealthVM AMD topology: profile=%s socket=%s host=%s/%s iommu=%s/%s psp=%s/%s -->\n' \
        "${prof}" "${socket}" "${host_bdf}" "${host_id}" "${iommu_bdf}" "${iommu_id}" \
        "${psp_bdf}" "${psp_id}"

    idx=0
    for rp in "${rp_arr[@]}"; do
        rp_slot="${rp#*:}"
        rp_dev="${rp_slot%%.*}"
        rp_fn="${rp_slot#*.}"
        printf "  <qemu:arg value='-device'/>\n"
        printf "  <qemu:arg value='pcie-root-port,bus=pcie.0,addr=0x%s.0x%s,chassis=%d,id=amd_gpp_bridge_%d,port=0x%x,x-speed=16,x-width=16'/>\n" \
            "${rp_dev}" "${rp_fn}" "${idx}" "${idx}" "${idx}"
        idx=$(( idx + 1 ))
    done

    printf "  <qemu:arg value='-netdev'/>\n"
    printf "  <qemu:arg value='user,id=svnet0'/>\n"
    printf "  <qemu:arg value='-device'/>\n"
    printf "  <qemu:arg value='virtio-net-pci,netdev=svnet0,bus=amd_gpp_bridge_%s,addr=0x00.0x0,id=amd_virtio_net0'/>\n" \
        "${net_idx}"
    printf "  <qemu:arg value='-device'/>\n"
    printf "  <qemu:arg value='amd-psp,bus=pcie.0,addr=%s,bar0-base=0x80000000,bar0-size=0x100000,id=amd_psp0'/>\n" \
        "${psp_addr}"
    printf '%s\n' '</qemu:commandline>'
}

amd_genoa_emit_libvirt_fragment() {
    local prof="${STEALTHVM_PROFILE_NAME:-genoa-9654}"
    case "${prof}" in
        genoa-9654|genoa-9354) ;;
        *) prof="genoa-9654" ;;
    esac
    _amd_emit_libvirt_fragment_for_profile "${prof}"
}

amd_bergamo_emit_libvirt_fragment() {
    _amd_emit_libvirt_fragment_for_profile bergamo-9754
}

amd_siena_emit_libvirt_fragment() {
    _amd_emit_libvirt_fragment_for_profile siena-8534pn
}

amd_turin_emit_libvirt_fragment() {
    _amd_emit_libvirt_fragment_for_profile turin-9755
}

# m33 sources this file with STEALTHVM_LIB=1 to consume the fragments in
# the caller's shell; export the helpers for nested subshell consumers too.
if [[ "${STEALTHVM_LIB:-0}" == "1" ]]; then
    export -f amd_topology_list amd_topology_resolve amd_topology_qemu_args \
        _amd_topology_lookup _amd_libvirt_psp_addr \
        _amd_emit_libvirt_fragment_for_profile \
        amd_genoa_emit_libvirt_fragment amd_bergamo_emit_libvirt_fragment \
        amd_siena_emit_libvirt_fragment amd_turin_emit_libvirt_fragment
fi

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
