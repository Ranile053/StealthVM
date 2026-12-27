#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════
#  모듈 06: 안티디텍트 libvirt XML 생성기 (핵심 모듈)
#  모든 VM 탐지 벡터를 차단하는 완전한 도메인 XML 생성
#
#  R4 통합:
#   • D1-smbios-full    : /opt/stealthvm/smbios-overrides.env + smbios-extra-args.xml
#   • D2-cpuid-deep     : 11-cpuid-hardening preflight + <cpu> + qemu:commandline
#   • D3-mac-virtio     : /opt/stealthvm/nic-hardening.conf + virtio 블랙리스트
#   • D4-tpm-timing     : TPM PCR banks (SHA1+SHA256+SHA384) + overcommit cpu-pm=on
# ═══════════════════════════════════════════════════════════════
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$SCRIPT_DIR/lib/common.sh"
load_config "$SCRIPT_DIR/stealthvm.conf"

# ── R6 D1: TSC/ARAT/HPET env (모듈 16 산출물) ───────────────
# NOTE: must come AFTER lib/common.sh so die/log_warn exist
TSC_ENV_FILE="${TSC_ENV_FILE:-/opt/stealthvm/tsc-env}"
if [[ -r "$TSC_ENV_FILE" ]]; then
    # shellcheck disable=SC1090
    source "$TSC_ENV_FILE"
    log_info "TSC env 로드: HOST_TSC_HZ=${HOST_TSC_HZ:-?}, ARAT_PRESENT=${ARAT_PRESENT:-?}, HPET_PRESENT=${HPET_PRESENT:-?}"
else
    log_warn "TSC env 없음 — 16-timing-hardening.sh 를 먼저 실행하세요"
fi
: "${HOST_TSC_HZ:=${CPUID_TSC_FREQ:-2304000000}}"
: "${ARAT_PRESENT:=1}"
: "${HPET_PRESENT:=no}"

# ── R6 D3: IOMMU env (모듈 18 산출물) ───────────────────────
IOMMU_ENV_FILE="${IOMMU_ENV_FILE:-/opt/stealthvm/iommu-env}"
if [[ -r "$IOMMU_ENV_FILE" ]]; then
    # shellcheck disable=SC1090
    source "$IOMMU_ENV_FILE"
    log_info "IOMMU env 로드: STEALTHVM_IOMMU_VENDOR=${STEALTHVM_IOMMU_VENDOR:-?}"
else
    log_warn "IOMMU env 없음 — 18-iommu-acpi.sh 를 먼저 실행하세요 (IOMMU 기능 생략)"
fi

# ── R7 D2: PCI topology env (모듈 20 산출물) ────────────────
PCI_TOPO_ENV_FILE="${PCI_TOPO_ENV_FILE:-/opt/stealthvm/pci-topology-env}"
if [[ -r "$PCI_TOPO_ENV_FILE" ]]; then
    # shellcheck disable=SC1090
    source "$PCI_TOPO_ENV_FILE"
    log_info "PCI topology env 로드: XHCI_SLOT=${STEALTHVM_PCI_XHCI_SLOT:-?}, IGPU_SLOT=${STEALTHVM_PCI_IGPU_SLOT:-?}"
fi
: "${STEALTHVM_PCI_XHCI_SLOT:=}"
: "${STEALTHVM_PCI_XHCI_FUNC:=0x0}"
: "${STEALTHVM_PCI_IGPU_SLOT:=}"
: "${STEALTHVM_PCI_IGPU_FUNC:=0x0}"
: "${STEALTHVM_DSDT_IOMMU_HID:=}"
: "${STEALTHVM_DSDT_IOMMU_SEGMENT:=0}"
: "${STEALTHVM_IOMMU_MODEL:=}"
: "${STEALTHVM_IOMMU_VENDOR:=}"
: "${STEALTHVM_IOMMU_IOAPIC_DRIVER:=kvm}"
: "${STEALTHVM_IOMMU_INTREMAP:=off}"
: "${STEALTHVM_IOMMU_CACHING_MODE:=off}"
: "${STEALTHVM_IOMMU_EIM:=off}"
: "${STEALTHVM_IOMMU_DEV_IOTLB:=off}"
: "${STEALTHVM_RMRR_RANGES:=}"

# ── R4 D1: SMBIOS overrides (모듈 10 산출물) ────────────────
SMBIOS_ENV="/opt/stealthvm/smbios-overrides.env"
SMBIOS_EXTRA_ARGS="/opt/stealthvm/smbios-extra-args.xml"
if [[ -r "$SMBIOS_ENV" ]]; then
    # shellcheck disable=SC1090
    source "$SMBIOS_ENV"
    log_info "SMBIOS overrides 로드: ${SMBIOS_PROFILE_ACTIVE:-?}"
else
    log_warn "SMBIOS overrides 없음 — 10-smbios-hardening.sh 를 먼저 실행하세요"
fi

# ── R4 D3: NIC hardening overrides (모듈 12 산출물) ─────────
NIC_HARDENING_CONF="/opt/stealthvm/nic-hardening.conf"
if [[ -f "$NIC_HARDENING_CONF" ]]; then
    # shellcheck disable=SC1090
    source "$NIC_HARDENING_CONF"
fi

OUTPUT_XML="/opt/stealthvm/${VM_NAME}.xml"

# SV-030: escape the five XML predefined entities so operator-controlled
# free-text values (VM name, SMBIOS manufacturer/product/serial strings that
# can legitimately contain '&', e.g. "AT&T") cannot break the document or
# inject elements. Applied ONLY to leaf text values below — never to the
# pre-assembled XML fragments (cpupin_xml / devices_xml / smbios_extra /
# vendor_feature_frag / the iommu heredoc), which are already markup.
xml_escape() {
    # NOTE: a pure-bash ${s//&/&amp;} chain is NOT safe here -- bash 5.2+
    # enables patsub_replacement, so an unescaped '&' in the replacement
    # expands to the matched text ("<" -> "<lt;" instead of "&lt;"), which
    # would emit invalid XML. sed has deterministic semantics across bash
    # versions (& escaped as \& in the replacement; '&' rule applied first
    # so the entities it introduces are not re-escaped).
    printf '%s' "${1-}" | sed -e 's/&/\&amp;/g' \
                              -e 's/</\&lt;/g'  \
                              -e 's/>/\&gt;/g'  \
                              -e 's/"/\&quot;/g' \
                              -e "s/'/\\&apos;/g"
}

generate_xml() {
    log_step "안티디텍트 libvirt XML 생성"

    # ── R4 D2: CPUID preflight (벤더/토폴로지/brand 교차검증) ─
    if [[ -x "$SCRIPT_DIR/modules/11-cpuid-hardening.sh" ]]; then
        bash "$SCRIPT_DIR/modules/11-cpuid-hardening.sh" || die "11-cpuid-hardening preflight 실패"
    else
        log_warn "11-cpuid-hardening.sh 없음 — vendor/topology 교차검증 생략 (권장 X)"
        detect_cpu
    fi

    local ovmf_code="${OVMF_CODE:-/usr/share/OVMF/OVMF_CODE.fd}"
    local ovmf_vars="${OVMF_VARS:-/var/lib/libvirt/qemu/nvram/${VM_NAME}_VARS.fd}"
    # SV-029: the per-VM varstore (ovmf_vars) is *initialized from* the
    # pristine OVMF_VARS template, so <nvram template=...> must point at VARS,
    # not CODE. Discover the VARS template once (operator override wins).
    local ovmf_vars_template="${OVMF_VARS_TEMPLATE:-}"
    if [[ -z "$ovmf_vars_template" ]]; then
        local _vt
        for _vt in /opt/stealthvm/ovmf/OVMF_VARS.fd \
                   /usr/share/OVMF/OVMF_VARS.fd \
                   /usr/share/edk2/ovmf/OVMF_VARS.fd; do
            [[ -f "$_vt" ]] && { ovmf_vars_template="$_vt"; break; }
        done
    fi
    local tpm_dir="${TPM_DIR:-/var/lib/swtpm/$VM_NAME}"
    local vm_uuid
    vm_uuid="${SMBIOS_SYS_UUID:-$(gen_uuid)}"

    # OVMF VARS 복사 (존재하지 않으면)
    if [[ ! -f "$ovmf_vars" ]]; then
        if [[ -n "$ovmf_vars_template" ]]; then
            sudo mkdir -p "$(dirname "$ovmf_vars")"
            sudo cp "$ovmf_vars_template" "$ovmf_vars"
            log_ok "OVMF VARS 복사: $ovmf_vars_template -> $ovmf_vars"
        else
            log_warn "OVMF_VARS 템플릿을 찾을 수 없음 — nvram 초기화 실패 가능 (OVMF_VARS_TEMPLATE 로 지정)"
        fi
    fi

    # ── CPU 핀닝 XML ───────────────────────────────────────
    local cpupin_xml=""
    if [[ -n "${GUEST_CPUS:-}" ]]; then
        local start end
        start="${GUEST_CPUS%%-*}"
        end="${GUEST_CPUS##*-}"
        local vcpu_idx=0
        for ((core=start; core<=end; core++)); do
            cpupin_xml+="    <vcpupin vcpu='${vcpu_idx}' cpuset='${core}'/>"$'\n'
            # SV-006: '((vcpu_idx++))' returns the pre-increment value, so the
            # first iteration (vcpu_idx==0) yields exit status 1 and `set -e`
            # aborts generate_xml before any domain XML is produced -> module
            # 07 deploy has nothing to define. Use the assignment form.
            vcpu_idx=$((vcpu_idx + 1))
        done
        if [[ -n "${HOST_CPUS:-}" ]]; then
            cpupin_xml+="    <emulatorpin cpuset='${HOST_CPUS}'/>"$'\n'
            cpupin_xml+="    <iothreadpin iothread='1' cpuset='${HOST_CPUS}'/>"$'\n'
        fi
    fi

    # ── R4 D2: 벤더 종속 feature fragment (AMD topoext 전용) ─
    local vendor_feature_frag=""
    if [[ -r "/opt/stealthvm/cpuid/topoext-feature.xml" ]]; then
        vendor_feature_frag="$(cat /opt/stealthvm/cpuid/topoext-feature.xml)"
    fi

    # ── R4 D1: SMBIOS extra qemu:arg 라인 (Types 0/1/2/3/4/11/17/22) ─
    local smbios_extra=""
    if [[ -r "$SMBIOS_EXTRA_ARGS" ]]; then
        smbios_extra="$(cat "$SMBIOS_EXTRA_ARGS")"
    fi

    # ── Passthrough 디바이스 XML ─────────────────────────────
    local devices_xml=""

    # GPU
    if [[ -n "${GPU_PCI:-}" ]]; then
        local gpu_bus gpu_slot gpu_func
        IFS=':.' read -r gpu_bus gpu_slot gpu_func <<< "${GPU_PCI}"
        devices_xml+="
    <!-- GPU Passthrough -->
    <hostdev mode='subsystem' type='pci' managed='yes'>
      <source>
        <address domain='0x0000' bus='0x${gpu_bus}' slot='0x${gpu_slot}' function='0x${gpu_func}'/>
      </source>
      <rom ${GPU_VBIOS:+file=\'$GPU_VBIOS\' }bar='on'/>
      <address type='pci' domain='0x0000' bus='0x00' slot='0x05' function='0x0'/>
    </hostdev>"

        if [[ -n "${GPU_AUDIO_PCI:-}" ]]; then
            IFS=':.' read -r gpu_bus gpu_slot gpu_func <<< "${GPU_AUDIO_PCI}"
            devices_xml+="
    <hostdev mode='subsystem' type='pci' managed='yes'>
      <source>
        <address domain='0x0000' bus='0x${gpu_bus}' slot='0x${gpu_slot}' function='0x${gpu_func}'/>
      </source>
      <address type='pci' domain='0x0000' bus='0x00' slot='0x05' function='0x1'/>
    </hostdev>"
        fi
    fi

    # NVMe
    if [[ -n "${NVME_PCI:-}" ]]; then
        local nvme_bus nvme_slot nvme_func
        IFS=':.' read -r nvme_bus nvme_slot nvme_func <<< "${NVME_PCI}"
        devices_xml+="
    <!-- NVMe Passthrough -->
    <hostdev mode='subsystem' type='pci' managed='yes'>
      <source>
        <address domain='0x0000' bus='0x${nvme_bus}' slot='0x${nvme_slot}' function='0x${nvme_func}'/>
      </source>
    </hostdev>"
    fi

    # NIC — R4 D3: OUI 풀 MAC + macvtap passthrough / e1000e 폴백
    if [[ -n "${NIC_PCI:-}" ]]; then
        local nic_bus nic_slot nic_func
        IFS=':.' read -r nic_bus nic_slot nic_func <<< "${NIC_PCI}"
        devices_xml+="
    <!-- NIC Passthrough -->
    <hostdev mode='subsystem' type='pci' managed='yes'>
      <source>
        <address domain='0x0000' bus='0x${nic_bus}' slot='0x${nic_slot}' function='0x${nic_func}'/>
      </source>
    </hostdev>"
    else
        local mac="${NIC_HARDENING_MAC:-}"
        local net_model="${NIC_HARDENING_MODEL:-${NET_MODEL:-e1000e}}"
        local nic_mode="${NIC_HARDENING_MODE:-network}"
        local nic_dev="${NIC_HARDENING_DEV:-}"

        case "$net_model" in
            virtio|virtio-net|virtio-net-pci|virtio-net-device)
                log_warn "NET_MODEL='${net_model}' (virtio) 차단 — e1000e 강제"
                net_model="e1000e"
                ;;
        esac

        if [[ -z "$mac" ]]; then
            mac=$(gen_mac "${NIC_MAC_OUI:-E8:9A:8F}")
        fi

        if [[ "$nic_mode" == "direct" && -n "$nic_dev" ]]; then
            devices_xml+="
    <!-- macvtap passthrough NIC (host dev=${nic_dev}, OUI 풀 MAC) -->
    <interface type='direct'>
      <mac address='${mac}'/>
      <source dev='${nic_dev}' mode='passthrough'/>
      <model type='${net_model}'/>
    </interface>"
        else
            devices_xml+="
    <!-- 에뮬레이션 NIC (virtio 금지 / ${net_model} / OUI 풀 MAC) -->
    <interface type='network'>
      <mac address='${mac}'/>
      <source network='default'/>
      <model type='${net_model}'/>
    </interface>"
        fi
    fi

    # USB 컨트롤러
    if [[ -n "${USB_PCI:-}" ]]; then
        local usb_bus usb_slot usb_func
        IFS=':.' read -r usb_bus usb_slot usb_func <<< "${USB_PCI}"
        devices_xml+="
    <!-- USB Controller Passthrough -->
    <hostdev mode='subsystem' type='pci' managed='yes'>
      <source>
        <address domain='0x0000' bus='0x${usb_bus}' slot='0x${usb_slot}' function='0x${usb_func}'/>
      </source>
    </hostdev>"
    else
        for usb_dev in "${USB_DEVICES[@]}"; do
            [[ -n "$usb_dev" ]] || continue
            local vid pid
            vid=$(echo "$usb_dev" | grep -oP 'vendorid=\K[^,]+')
            pid=$(echo "$usb_dev" | grep -oP 'productid=\K[^,]+')
            [[ -n "$vid" && -n "$pid" ]] || continue
            devices_xml+="
    <hostdev mode='subsystem' type='usb' managed='yes'>
      <source>
        <vendor id='${vid}'/>
        <product id='${pid}'/>
      </source>
    </hostdev>"
        done
    fi

    # Looking Glass IVSHMEM
    if [[ "${LOOKING_GLASS:-false}" == "true" ]]; then
        devices_xml+="
    <!-- Looking Glass IVSHMEM -->
    <shmem name='looking-glass'>
      <model type='ivshmem-plain'/>
      <size unit='M'>${LG_SHMEM_SIZE:-128}</size>
    </shmem>"
    fi

    # SV-028: libvirt's <page> wants a numeric size plus a KiB/MiB/GiB unit.
    # The old form emitted size='1G' unit='G' (both invalid) and the unit's
    # `${HUGEPAGE_SIZE: -1}` substring had no default, so it aborted under
    # set -u when HUGEPAGE_SIZE was unset. Parse number + suffix robustly.
    local hp_raw hp_num hp_letter hp_unit
    hp_raw="${HUGEPAGE_SIZE:-1G}"
    hp_num="${hp_raw//[^0-9]/}"      # digits only
    hp_letter="${hp_raw//[0-9]/}"    # non-digits only
    case "${hp_letter^^}" in
        GI*|G*) hp_unit="GiB" ;;
        MI*|M*) hp_unit="MiB" ;;
        KI*|K*) hp_unit="KiB" ;;
        "")     hp_unit="KiB" ;;     # bare number -> KiB (libvirt default)
        *)      hp_unit="GiB" ;;
    esac
    hp_num="${hp_num:-1}"

    # SV-029: emit <nvram template=VARS> only when a template was found;
    # otherwise emit a bare <nvram> so libvirt (firmware='efi') can resolve it
    # instead of being pointed at a non-existent / wrong (CODE) template.
    local nvram_xml
    if [[ -n "$ovmf_vars_template" ]]; then
        nvram_xml="<nvram template='$(xml_escape "$ovmf_vars_template")'>$(xml_escape "$ovmf_vars")</nvram>"
    else
        nvram_xml="<nvram>$(xml_escape "$ovmf_vars")</nvram>"
    fi

    # ── 최종 XML 조립 ───────────────────────────────────────
    sudo mkdir -p /opt/stealthvm

    cat <<XMLEOF | sudo tee "$OUTPUT_XML" >/dev/null
<domain type='kvm' xmlns:qemu='http://libvirt.org/schemas/domain/qemu/1.0'>
  <name>$(xml_escape "${VM_NAME}")</name>
  <uuid>${vm_uuid}</uuid>
  <metadata>
    <stealthvm:config xmlns:stealthvm="http://stealthvm.local/">
      <stealthvm:version>1.0</stealthvm:version>
      <stealthvm:r4>D1+D2+D3+D4</stealthvm:r4>
    </stealthvm:config>
  </metadata>

  <memory unit='GiB'>${VM_RAM:-16}</memory>
  <currentMemory unit='GiB'>${VM_RAM:-16}</currentMemory>

  <memoryBacking>
    <hugepages>
      <page size='${hp_num}' unit='${hp_unit}'/>
    </hugepages>
    <locked/>
    <nosharepages/>
  </memoryBacking>

  <vcpu placement='static'>${VM_VCPUS:-16}</vcpu>
  <iothreads>2</iothreads>

  <cputune>
${cpupin_xml}  </cputune>

  <os firmware='efi'>
    <type arch='x86_64' machine='pc-q35-8.2'>hvm</type>
    <firmware>
      <feature enabled='yes' name='secure-boot'/>
      <feature enabled='yes' name='enrolled-keys'/>
    </firmware>
    <loader readonly='yes' secure='yes' type='pflash'>${ovmf_code}</loader>
    ${nvram_xml}
    <boot dev='hd'/>
    <smbios mode='sysinfo'/>
  </os>

  <!-- ═══ SMBIOS 위조 (R4 D1: libvirt sysinfo + qemu:arg 보완) ═══ -->
  <sysinfo type='smbios'>
    <bios>
      <entry name='vendor'>$(xml_escape "${SMBIOS_BIOS_VENDOR:-Dell Inc.}")</entry>
      <entry name='version'>$(xml_escape "${SMBIOS_BIOS_VERSION:-1.26.0}")</entry>
      <entry name='date'>$(xml_escape "${SMBIOS_BIOS_DATE:-09/14/2024}")</entry>
    </bios>
    <system>
      <entry name='manufacturer'>$(xml_escape "${SMBIOS_SYS_MANUFACTURER:-Dell Inc.}")</entry>
      <entry name='product'>$(xml_escape "${SMBIOS_SYS_PRODUCT:-XPS 15 9510}")</entry>
      <entry name='version'>$(xml_escape "${SMBIOS_SYS_VERSION:-1.0.0}")</entry>
      <entry name='serial'>$(xml_escape "${SMBIOS_SYS_SERIAL:-UNKNOWN}")</entry>
      <entry name='uuid'>${vm_uuid}</entry>
      <entry name='family'>$(xml_escape "${SMBIOS_SYS_FAMILY:-XPS}")</entry>
      <entry name='sku'>$(xml_escape "${SMBIOS_SYS_SKU:-0A62}")</entry>
    </system>
    <baseBoard>
      <entry name='manufacturer'>$(xml_escape "${SMBIOS_BOARD_MANUFACTURER:-Dell Inc.}")</entry>
      <entry name='product'>$(xml_escape "${SMBIOS_BOARD_PRODUCT:-0DXP1F}")</entry>
      <entry name='version'>$(xml_escape "${SMBIOS_BOARD_VERSION:-A00}")</entry>
      <entry name='serial'>$(xml_escape "${SMBIOS_BOARD_SERIAL:-UNKNOWN}")</entry>
      <entry name='asset'>$(xml_escape "${SMBIOS_BOARD_ASSET:-Not Specified}")</entry>
      <entry name='location'>$(xml_escape "${SMBIOS_BOARD_LOCATION:-Part Component}")</entry>
    </baseBoard>
    <chassis>
      <entry name='manufacturer'>$(xml_escape "${SMBIOS_CHASSIS_MANUFACTURER:-Dell Inc.}")</entry>
      <entry name='version'>$(xml_escape "${SMBIOS_CHASSIS_VERSION:-Not Specified}")</entry>
      <entry name='serial'>$(xml_escape "${SMBIOS_CHASSIS_SERIAL:-UNKNOWN}")</entry>
      <entry name='asset'>$(xml_escape "${SMBIOS_CHASSIS_ASSET:-Not Specified}")</entry>
      <entry name='sku'>$(xml_escape "${SMBIOS_SYS_SKU:-0A62}")</entry>
    </chassis>
  </sysinfo>

  <!-- ═══ CPU (R4 D2-cpuid-deep) + Hyper-V Enlightenment + KVM 숨김 ═══ -->
  <cpu mode='host-passthrough' check='partial' migratable='off'>
    <topology sockets='${VM_SOCKETS:-1}' dies='1' cores='${VM_CORES:-8}' threads='${VM_THREADS:-2}'/>
    <cache mode='passthrough'/>
    <vendor>${CPUID_VENDOR:-GenuineIntel}</vendor>
    <feature policy='disable' name='hypervisor'/>
    <feature policy='require' name='invtsc'/>
    <feature policy='require' name='x2apic'/>
    <feature policy='$( [[ "${ARAT_PRESENT:-1}" == "1" ]] && echo require || echo disable )' name='arat'/>
${vendor_feature_frag}
  </cpu>

  <features>
    <acpi/>
    <apic/>
    <hyperv mode='custom'>
      <relaxed state='${HV_RELAXED:-on}'/>
      <vapic state='${HV_VAPIC:-on}'/>
      <spinlocks state='${HV_SPINLOCKS:-on}' retries='${HV_SPINLOCK_RETRIES:-8191}'/>
      <vpindex state='${HV_VPINDEX:-on}'/>
      <runtime state='${HV_RUNTIME:-on}'/>
      <synic state='${HV_SYNIC:-on}'/>
      <stimer state='${HV_STIMER:-on}'>
        <direct state='${HV_STIMER_DIRECT:-on}'/>
      </stimer>
      <reset state='${HV_RESET:-on}'/>
      <vendor_id state='on' value='${HV_VENDOR_ID:-GenuineIntel}'/>
      <frequencies state='${HV_FREQUENCIES:-on}'/>
      <reenlightenment state='${HV_REENLIGHTENMENT:-on}'/>
      <tlbflush state='${HV_TLBFLUSH:-on}'/>
      <ipi state='${HV_IPI:-on}'/>
      <evmcs state='${HV_EVMCS:-on}'/>
      <no-nonarch-coresharing state='${HV_NO_NONARCH_CORESHARING:-on}'/>
    </hyperv>
    <kvm>
      <hidden state='on'/>
      <hint-dedicated state='on'/>
      <poll-control state='on'/>
    </kvm>
    <vmport state='off'/>
    <smm state='on'/>
    <ioapic driver='${STEALTHVM_IOMMU_IOAPIC_DRIVER:-kvm}'/>
    <pmu state='on'/>
$( if [[ -n "${STEALTHVM_IOMMU_MODEL}" ]]; then
cat <<IOMMU
    <iommu model='${STEALTHVM_IOMMU_MODEL}'>
      <driver intremap='${STEALTHVM_IOMMU_INTREMAP}' caching_mode='${STEALTHVM_IOMMU_CACHING_MODE}' eim='${STEALTHVM_IOMMU_EIM}' iotlb='${STEALTHVM_IOMMU_DEV_IOTLB}'/>
    </iommu>
IOMMU
fi )
  </features>

  <clock offset='localtime'>
    <timer name='rtc' tickpolicy='catchup'/>
    <timer name='pit' tickpolicy='delay'/>
    <timer name='hpet' present='${HPET_PRESENT:-no}'/>
    <timer name='hypervclock' present='yes'/>
    <timer name='tsc' present='yes' mode='native' frequency='${HOST_TSC_HZ}'/>
    <timer name='kvmclock' present='no'/>
  </clock>

  <on_poweroff>destroy</on_poweroff>
  <on_reboot>restart</on_reboot>
  <on_crash>destroy</on_crash>

  <pm>
    <suspend-to-mem enabled='no'/>
    <suspend-to-disk enabled='no'/>
  </pm>

  <devices>
    <emulator>/usr/bin/qemu-system-x86_64</emulator>

    <!-- ═══ 디스크 (NVMe passthrough 미사용 시) ═══ -->
$(if [[ -z "${NVME_PCI:-}" ]]; then
cat <<DISK
    <disk type='file' device='disk'>
      <driver name='qemu' type='qcow2' cache='writeback' io='threads' discard='unmap' iothread='1'/>
      <source file='/var/lib/libvirt/images/${VM_NAME}.qcow2'/>
      <target dev='sda' bus='sata'/>
    </disk>
DISK
fi)

    <!-- ═══ TPM 2.0 (R4 D4: SHA1+SHA256+SHA384 뱅크) ═══ -->
$(if [[ "${TPM_TYPE:-swtpm}" == "swtpm" ]]; then
cat <<TPM
    <tpm model='tpm-tis'>
      <backend type='emulator' version='2.0'>
        <active_pcr_banks>
          <sha1/>
          <sha256/>
          <sha384/>
        </active_pcr_banks>
      </backend>
    </tpm>
TPM
elif [[ "${TPM_TYPE:-}" == "passthrough" ]]; then
cat <<TPM
    <tpm model='tpm-tis'>
      <backend type='passthrough'>
        <device path='/dev/tpm0'/>
      </backend>
    </tpm>
TPM
fi)

    <!-- ═══ Passthrough 디바이스 ═══ -->
${devices_xml}

    <!-- ═══ 최소 에뮬레이션 디바이스 (탐지 벡터 최소화) ═══ -->
    <controller type='usb' index='0' model='qemu-xhci'>
      <address type='pci' domain='0x0000' bus='0x02' slot='0x00' function='0x0'/>
    </controller>
    <controller type='sata' index='0'>
      <address type='pci' domain='0x0000' bus='0x00' slot='0x1f' function='0x2'/>
    </controller>
    <controller type='pci' index='0' model='pcie-root'/>
    <controller type='pci' index='1' model='pcie-root-port'>
      <model name='pcie-root-port'/>
      <target chassis='1' port='0x10'/>
    </controller>

    <input type='mouse' bus='ps2'/>
    <input type='keyboard' bus='ps2'/>

    <!-- virtio 디바이스 완전 금지 (R4 D3 블랙리스트에서 재확인) -->
    <memballoon model='none'/>

    <!-- 직렬/병렬 포트 비활성 -->
    <serial type='none'/>
    <console type='none'/>

  </devices>

  <!-- ═══ QEMU 커맨드라인 추가 인자 (R4 D2 + D4) ═══ -->
  <qemu:commandline>
    <!-- 에뮬레이션 디바이스 최소화 -->
    <qemu:arg value='-nodefaults'/>

    <!-- ═══ R4 D2-cpuid-deep: CPU 심화 은닉 ═══
         libvirt 는 이미 -cpu host,<hv features>,kvm=off 를 생성.
         QEMU cpu opts 는 merge_lists=true 이므로 추가 -cpu 는 property 를 병합.
          • enforce=on                 : 광고되지 않은 feature 요청 시 #UD
          • kvm-pv-enforce-cpuid=on    : 광고되지 않은 KVM PV MSR 접근 시 #GP
          • host-cache-info=on         : L1/L2/L3 cache CPUID 호스트 값
          • model-id=<brand>           : CPUID 0x80000002..4 brand string
          • tsc-frequency=<hz>         : CPUID 0x15/0x16 + invtsc
          • -kvmclock,-kvm-asyncpf,
            -kvm-steal-time,-kvm-pv-eoi,
            -kvm-pv-unhalt,-kvm-pv-tlb-flush,
            -kvm-pv-ipi,-kvm-poll-control
                                       : 각 KVM PV feature 를 CPUID 에서 삭제 -->
    <qemu:arg value='-cpu'/>
    <qemu:arg value='host,enforce=on,host-cache-info=on,kvm-pv-enforce-cpuid=on,model-id=${CPUID_BRAND:-Intel(R) Core(TM) i7-11800H @ 2.30GHz},tsc-frequency=${CPUID_TSC_FREQ:-2304000000},-kvmclock,-kvm-asyncpf,-kvm-steal-time,-kvm-pv-eoi,-kvm-pv-unhalt,-kvm-pv-tlb-flush,-kvm-pv-ipi,-kvm-poll-control'/>

    <!-- R4 D2+D4: CPU power management passthrough.
         KVM_X86_DISABLE_EXITS_APERFMPERF + HLT + MWAIT + PAUSE 를 한 번에 활성화.
         RDTSC;CPUID;RDTSC 지터 ~1000 cycle -> ~100-300 cycle.
         APERF/MPERF 읽기를 호스트 카운터로 직통. -->
    <qemu:arg value='-overcommit'/>
    <qemu:arg value='cpu-pm=on'/>

    <!-- R4 D4: KVM halt-poll 축소 — 핀닝된 vCPU 가 즉시 반응 -->
    <qemu:arg value='-global'/>
    <qemu:arg value='kvm.halt-poll-ns=200000'/>

    <!-- RTC 안정화 -->
    <qemu:arg value='-rtc'/>
    <qemu:arg value='base=localtime,clock=host,driftfix=slew'/>

    <!-- HPET 비활성 (별도 R4 그룹이 ACPI HPET 테이블로 보완 예정) -->
    <qemu:arg value='-no-hpet'/>

    <!-- ═══ R4 D1: SMBIOS 추가 (모듈 10 산출물 — Types 0/1/2/3/4/11/17/22) ═══ -->
${smbios_extra}

    <!-- PIT lost-tick 정책 (원본의 mis-labeled 줄 분리) -->
    <qemu:arg value='-global'/>
    <qemu:arg value='kvm-pit.lost_tick_policy=delay'/>

  </qemu:commandline>

</domain>
XMLEOF

    # SV-006: fail loudly if generation produced nothing usable instead of
    # letting module 07 try to `virsh define` an empty/garbage file.
    if [[ ! -s "$OUTPUT_XML" ]] || ! grep -q '<domain' "$OUTPUT_XML"; then
        die "XML 생성 실패: $OUTPUT_XML 가 비었거나 <domain> 루트가 없음"
    fi

    log_ok "XML 생성 완료: $OUTPUT_XML"
    log_info "XML 크기: $(wc -c < "$OUTPUT_XML") bytes"
}

validate_xml() {
    log_step "XML 검증"
    if command -v virt-xml-validate &>/dev/null; then
        if virt-xml-validate "$OUTPUT_XML" domain 2>/dev/null; then
            log_ok "libvirt XML 유효성 검증 통과"
        else
            log_warn "XML 유효성 경고 — qemu:commandline 네임스페이스 때문일 수 있음 (정상)"
        fi
    else
        log_info "virt-xml-validate 미설치 — 검증 건너뜀"
    fi

    # ── R4 D3: virtio-* 디바이스 블랙리스트 (XML 전수 검사) ─
    local virtio_hits
    virtio_hits=$(grep -oE "(model[[:space:]]+type='virtio[^']*'|type='virtio[^']*'|model[[:space:]]+name='virtio[^']*')" "$OUTPUT_XML" || true)
    if [[ -n "$virtio_hits" ]]; then
        log_warn "virtio 디바이스 감지 — 매치: ${virtio_hits//$'\n'/ | }"
        echo "[FAIL] virtio 블랙리스트 위반 — $OUTPUT_XML 폐기" >&2
        sudo rm -f "$OUTPUT_XML"
        exit 1
    fi
    log_ok "virtio 블랙리스트 통과 (e1000e / ich9-ahci / qemu-xhci / nvme-passthrough 만 사용)"
}

main() {
    generate_xml
    validate_xml

    log_step "완료"
    echo ""
    log_info "VM 정의:   sudo virsh define $OUTPUT_XML"
    log_info "VM 시작:   sudo virsh start $VM_NAME"
    log_info "VM 콘솔:   sudo virsh console $VM_NAME"
    echo ""
    log_info "다음 단계: 07-deploy.sh 또는 직접 virsh 명령 사용"
}

main "$@"
