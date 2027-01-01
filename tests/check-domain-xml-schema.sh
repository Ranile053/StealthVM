#!/usr/bin/env bash
# tests/check-domain-xml-schema.sh -- modules/06 must generate domain XML that
# libvirt accepts: with the shipped stealthvm.conf.example, and with every
# optional feature turned on. Bad settings must be refused with a message that
# names the setting, and the previous XML must survive.
#
# The real module 06 runs in the sandbox of tests/domain-sandbox.sh. The XML is
# checked by
#   1. tests/domain_xml_model.py: the part of libvirt's schema the modules use,
#      and combinations libvirt refuses although its schema allows them
#   2. a real validator, if there is one: virt-xml-validate, xmllint with
#      STEALTHVM_LIBVIRT_RNG (default /usr/share/libvirt/schemas/domain.rng), or
#      the command in STEALTHVM_XML_VALIDATOR, called with one file name.
#      Without any of them this part is reported as skipped.
# libvirt and QEMU do not run: this does not prove that a VM starts.
#
# Usage: tests/check-domain-xml-schema.sh [module 06 to test]
# Exit codes:  0 clean | 1 violation | 2 setup error | 77 no usable python (skip)

# shellcheck source=domain-sandbox.sh
. "$(dirname -- "${BASH_SOURCE[0]}")/domain-sandbox.sh"
load_module "${1:-$ROOT/modules/06-xml-generate.sh}" 06-xml-generate.sh
mkdir "$SB/xml"
printf 'previous\n' > "$T/opt/qa-xml.xml"

rng="${STEALTHVM_LIBVIRT_RNG:-/usr/share/libvirt/schemas/domain.rng}"
real=()
if [[ -n "${STEALTHVM_XML_VALIDATOR:-}" ]]; then
    read -r -a real <<< "$STEALTHVM_XML_VALIDATOR"
elif command -v virt-xml-validate >/dev/null 2>&1; then
    real=("$(command -v virt-xml-validate)")
elif command -v xmllint >/dev/null 2>&1 && [[ -r "$rng" ]]; then
    real=(xmllint --noout --relaxng "$rng")
fi

# run NAME [CONF LINE...]: module 06 with the shipped configuration and the given
# lines. Uses the root of NAME if fixture has already created it.
run() {
    if [[ -d "$SB/run/$1" ]]; then R="$SB/run/$1"; else fixture "$1"; fi
    conf "${@:2}"
    start_module "$1" 06-xml-generate.sh
}
profile_env() { bash "$ROOT/templates/profile-corpus.sh" env "$1" > "$R/opt/profile-env"; }

# ── runs ───────────────────────────────────────────────────────────────────
run default
run maxphysaddr GUEST_PHYS_BITS_LIMIT=41
run features HV_POLICY=features
fixture passthrough
mkdir -p "$R/opt/vbios"
run passthrough GPU_PCI=01:00.0 GPU_AUDIO_PCI=0000:01:00.1 "GPU_VBIOS=\"/opt/vbios/O'Neil & Co.rom\"" \
    NVME_PCI=0001:02:00.0 NIC_PCI=03:00.0 USB_PCI=04:00.0
run gpu GPU_PCI=01:00.0
fixture iommu
printf 'STEALTHVM_IOMMU_VENDOR=intel\nSTEALTHVM_IOMMU_MODEL=intel\n' > "$R/opt/iommu-env"
run iommu HV_POLICY=features
# A virtual IOMMU gives every PCIe function an address space of its own, VFIO allows one for
# each host IOMMU group. viommu NAME MODEL GROUP...: a host group is a list of PCI addresses.
viommu() {
    local group addr n=0
    fixture "$1"
    printf 'STEALTHVM_IOMMU_VENDOR=%s\nSTEALTHVM_IOMMU_MODEL=%s\n' "$2" "$2" > "$R/opt/iommu-env"
    for group in "${@:3}"; do
        mkdir -p "$R/host/sys/kernel/iommu_groups/$n"
        for addr in $group; do
            mkdir -p "$R/host/sys/bus/pci/devices/$addr"
            MSYS=winsymlinks:sys ln -s "../../../../kernel/iommu_groups/$n" \
                "$R/host/sys/bus/pci/devices/$addr/iommu_group"
        done
        n=$((n + 1))
    done
}
gpu_audio=(GPU_PCI=01:00.0 GPU_AUDIO_PCI=0000:01:00.1 NVME_PCI=02:00.0)
for m in intel amd; do
    viommu "gpu-shared-$m" "$m" "0000:01:00.0 0000:01:00.1" 0000:02:00.0; run "gpu-shared-$m" "${gpu_audio[@]}"
done
viommu gpu-apart intel 0000:01:00.0 0000:01:00.1 0000:02:00.0; run gpu-apart "${gpu_audio[@]}"
viommu gpu-unknown intel 0000:01:00.1; mkdir "$R/host/sys/bus/pci/devices/0000:01:00.0"
run gpu-unknown "${gpu_audio[@]}"
viommu audio-unknown intel 0000:01:00.0; run audio-unknown "${gpu_audio[@]}"
viommu gpu-alone intel; run gpu-alone GPU_PCI=01:00.0
viommu bad-audio intel; run bad-audio GPU_PCI=01:00.0 GPU_AUDIO_PCI=01:00
run usb "USB_DEVICES=('vendorid=0x046d,productid=0xc08b' 'productid=C339,vendorid=46d')"
run glass LOOKING_GLASS=true
run glass-number LOOKING_GLASS=true LG_SHMEM_SIZE=64
run glass-gib LOOKING_GLASS=true LG_SHMEM_SIZE=1G
fixture ovmf-system
mkdir -p "$R/usr/share/OVMF"
for f in OVMF_CODE_4M.fd OVMF_VARS_4M.fd OVMF_CODE_4M.secboot.fd OVMF_CODE_4M.ms.fd OVMF_VARS_4M.ms.fd; do
    echo "$f" > "$R/usr/share/OVMF/$f"
done
run ovmf-system OVMF_BUILD_CUSTOM=false
fixture ovmf-explicit
mkdir "$R/fw"
for f in OVMF_CODE_4M.secboot.fd OVMF_VARS_4M.fd OVMF_VARS.fd; do echo "$f" > "$R/fw/$f"; done
run ovmf-explicit OVMF_BUILD_CUSTOM=false 'OVMF_CODE="$T_ROOT/fw/OVMF_CODE_4M.secboot.fd"'
# M8: a pair that the operator names is used wherever it is. check-ovmf-build.sh asks
# module 03 the same question.
run ovmf-own-build OVMF_BUILD_CUSTOM=false 'OVMF_CODE="$T_ROOT/opt/ovmf/OVMF_CODE.fd"' \
    'OVMF_VARS_TEMPLATE="$T_ROOT/opt/ovmf/OVMF_VARS.fd"'
fixture ovmf-lab
mkdir "$R/opt/ovmf/lab"
for f in CODE.fd VARS.fd; do echo "$f" > "$R/opt/ovmf/lab/$f"; done
run ovmf-lab OVMF_BUILD_CUSTOM=false 'OVMF_CODE="$T_ROOT/opt/ovmf/lab/CODE.fd"'
# M9: the hashes that module 03 publishes with the pair
hashes() { (cd "$R/opt/ovmf" && sha256sum OVMF_CODE.fd OVMF_VARS.fd > OVMF.sha256); }
fixture ovmf-hashes; hashes; run ovmf-hashes
fixture ovmf-keys; hashes; echo keys >> "$R/opt/ovmf/OVMF_VARS.fd"; run ovmf-keys
fixture bad-ovmf-mixed; hashes; echo other > "$R/opt/ovmf/OVMF_CODE.fd"; run bad-ovmf-mixed
# M11: without a UUID in the settings, module 06 makes one and stores it
new_uuid=(SMBIOS_SYS_UUID= 'sed -i "/^SMBIOS_SYS_UUID=/d" "$STEALTHVM_IDENTITY_FILE"')
run uuid-new "${new_uuid[@]}"
run tpm-host TPM_TYPE=passthrough
run tpm-external STEALTHVM_TPM_EXTERNAL=1
run small HUGEPAGE_SIZE=2M NET_MODEL=rtl8139 OVERCOMMIT_CPU_PM=off 'GUEST_CPUS=""' HV_POLICY=features \
    VM_RAM=8 VM_VCPUS=4 VM_CORES=2
run virtio-nic NET_MODEL=virtio
fixture machine-alias
sed -i '/^pc-q35-8.2/d' "$R/machines"
run machine-alias
run machine-knob STEALTHVM_MACHINE_TYPE=pc-q35-9.0
fixture machine-unknown
rm "$R/usr/bin/qemu-system-x86_64"
run machine-unknown
fixture edid
mkdir -p "$R/opt/edid"
echo '{}' > "$R/opt/edid/qa-xml.manifest.json"
run edid EDID_PROFILE_ENABLE=true
fixture env-files
profile_env adl-p
printf 'STEALTHVM_ENV_VM="qa-xml"\nSTEALTHVM_ACPI_WAET_MODE=keep\n' > "$R/opt/acpi-waet-env"
printf 'STEALTHVM_ACPI_DMAR_MODE=keep\nSTEALTHVM_ACPI_IVRS_MODE=keep\n' > "$R/opt/acpi-iommu-env"
printf 'STEALTHVM_PCI_XHCI_SLOT=0x14\n' > "$R/opt/pci-topology-env"
run env-files STEALTHVM_PROFILE=adl
fixture sgx
profile_env icx-sp
S="$R/sgx"
mkdir -p "$S"/{proc/sys/kernel,boot,dev,sys/module/kvm_intel/parameters,sys/devices/system/node/node0/x86}
sed 's/fpu vmx/fpu vmx sgx sgx_lc/' "$T/proc/cpuinfo" > "$S/proc/cpuinfo"
echo test > "$S/proc/sys/kernel/osrelease"
echo CONFIG_X86_SGX_KVM=y > "$S/boot/config-test"
echo Y > "$S/sys/module/kvm_intel/parameters/sgx"
echo 268435456 > "$S/sys/devices/system/node/node0/x86/sgx_total_bytes"
: > "$S/dev/sgx_vepc"
: > "$S/dev/sgx_provision"
run sgx SGX_MODE=passthrough STEALTHVM_PROFILE=icx-sp 'STEALTHVM_SGX_SYSROOT="$T_ROOT/sgx"' \
    'CPUID_BRAND="Intel(R) Xeon(R) Platinum 8380 CPU @ 2.30GHz"'

run bad-vbios GPU_PCI=01:00.0 GPU_VBIOS=card.rom
run bad-usb "USB_DEVICES=('vendorid=0x046d,productid=0xc08b' '046d:c08b')"
run bad-usb-id "USB_DEVICES=('vendorid=0x1046d,productid=0xc08b')"
run bad-glass LOOKING_GLASS=true LG_SHMEM_SIZE=100M
run bad-glass-text LOOKING_GLASS=true LG_SHMEM_SIZE=big
fixture bad-ovmf-build
rm "$R/opt/ovmf/OVMF_VARS.fd"
run bad-ovmf-build
run bad-ovmf-system OVMF_BUILD_CUSTOM=false
for f in ioapic:STEALTHVM_IOMMU_IOAPIC_DRIVER=kvm eim:STEALTHVM_IOMMU_INTREMAP=off model:STEALTHVM_IOMMU_MODEL=virtio; do
    fixture "bad-iommu-${f%%:*}"
    printf 'STEALTHVM_IOMMU_MODEL=intel\n%s\n' "${f#*:}" > "$R/opt/iommu-env"
    run "bad-iommu-${f%%:*}"
done
run bad-machine STEALTHVM_MACHINE_TYPE=pc-q35-99.0
run bad-machine-i440 STEALTHVM_MACHINE_TYPE=pc-i440fx-9.0
run bad-nic NET_MODEL=ne2k_pci
run bad-cpu-pm OVERCOMMIT_CPU_PM=maybe
run bad-maxphysaddr GUEST_PHYS_BITS_LIMIT=35
run bad-oui NIC_MAC_OUI=E9:9A:8F
for f in profile-env iommu-env acpi-waet-env acpi-iommu-env ich9-profile-env tsc-env smbios-overrides.env nic-hardening.conf; do
    fixture "unreadable-$f"
    # A directory is present but cannot be read as a file, for root as well.
    mkdir "$R/opt/$f"
    run "unreadable-$f"
done
for f in profile-env iommu-env acpi-waet-env acpi-iommu-env ich9-profile-env; do
    fixture "foreign-$f"
    printf 'STEALTHVM_ENV_VM="other"\n' > "$R/opt/$f"
    run "foreign-$f"
done
fixture stale-profile
profile_env adl-p
run stale-profile STEALTHVM_PROFILE=skx-sp
run no-profile STEALTHVM_PROFILE=skx-sp
fixture no-store
: > "$R/file"
run no-store VM_NAME=qa-xml 'STEALTHVM_IDENTITY_FILE="$T_ROOT/file/store"' \
    SMBIOS_SYS_UUID=11111111-2222-4333-8444-555555555555
fixture no-store-uuid
: > "$R/file"
run no-store-uuid VM_NAME=qa-xml 'STEALTHVM_IDENTITY_FILE="$T_ROOT/file/store"' SMBIOS_SYS_UUID=
fixture bad-mac
mac_key="NIC_MAC_$(printf 'qa-xml E8:9A:8F' | sha256sum | cut -c1-12)"
echo "$mac_key=E8:9A" >> "$R/identity.env"
run bad-mac
run bad-uuid SMBIOS_SYS_UUID=1234
# M12: libvirt refuses a vCPU count that is not sockets * cores * threads
run bad-topology VM_VCPUS=16 VM_SOCKETS=2
run bad-topology-value VM_THREADS=two
wait

# ── results ────────────────────────────────────────────────────────────────
"$PY" -I "$MODEL" selftest > "$SB/selftest" || fail "model self-test: $(grep -A1 FAIL "$SB/selftest")"
pass "model self-test: $(grep -c '^ok' "$SB/selftest") samples"

accepted=()
# accept NAME LABEL [VM]: the run succeeded; its XML is checked below
accept() {
    if [[ "$(rc_of "$1")" == 0 ]] && cp "$SB/run/$1/opt/${3:-qa-xml}.xml" "$SB/xml/$1.xml"; then
        accepted+=("$SB/xml/$1.xml")
        pass "$2: generated"
    else
        fail "$2: module 06 failed"
        log_tail "$1"
    fi
}
# refused NAME TEXT: the run failed, its log contains TEXT, the old XML is intact
# and no temporary file is left
refused() {
    local dir="$SB/run/$1"
    if [[ "$(rc_of "$1")" == 0 ]]; then
        fail "$1: accepted, must be refused"
    elif ! grep -qF -- "$2" "$dir/log"; then
        fail "$1: the message does not contain: $2"
        log_tail "$1"
    elif [[ "$(<"$dir/opt/qa-xml.xml")" != previous ]] || compgen -G "$dir/tmp/*" >/dev/null \
        || compgen -G "$dir/opt/qa-xml.xml.*" >/dev/null; then
        fail "$1: refused, but the old XML changed or a temporary file is left"
    else
        pass "$1: refused ($2)"
    fi
}
# value NAME PATH[@ATTRIBUTE] WANT: every match, joined with a space
value() {
    local got
    got="$(get "$SB/xml/$1.xml" "$2" | tr '\n' ' ')"
    if [[ "${got% }" == "$3" ]]; then pass "$1: $2 = ${3:-(none)}"
    else fail "$1: $2 = '${got% }', want '$3'"; fi
}
# says NAME TEXT: the log contains TEXT
says() {
    if grep -qF -- "$2" "$SB/run/$1/log"; then pass "$1: log says: $2"
    else fail "$1: the log does not say: $2"; fi
}

echo "── generated XML ──────────────────────────────────────────────"
accept default "shipped configuration"
accept maxphysaddr "guest physical address width limit"
accept features "HV_POLICY=features"
accept passthrough "GPU with VBIOS, NVMe, NIC and USB controller passthrough"
accept gpu "GPU without VBIOS"
accept iommu "virtual IOMMU"
accept gpu-shared-intel "virtual IOMMU, GPU and audio in one IOMMU group"
accept gpu-apart "virtual IOMMU, GPU and audio in different IOMMU groups"
accept gpu-unknown "virtual IOMMU, GPU has no IOMMU group"
accept audio-unknown "virtual IOMMU, audio function not found"
accept gpu-alone "virtual IOMMU, GPU without audio"
accept usb "USB_DEVICES"
accept glass "Looking Glass with the default size"
accept glass-number "Looking Glass, plain number"
accept glass-gib "Looking Glass, 1G"
accept ovmf-system "OVMF_BUILD_CUSTOM=false"
accept ovmf-explicit "OVMF_CODE set by the operator"
accept ovmf-own-build "the pair of module 03, named by the operator"
accept ovmf-lab "a pair below the output directory of module 03"
accept ovmf-hashes "a pair with the hashes of module 03"
accept ovmf-keys "a pair with keys added to its VARS file"
accept uuid-new "no UUID in the settings"
accept tpm-host "TPM_TYPE=passthrough"
accept tpm-external "external TPM"
accept small "2M pages, rtl8139, no cpu-pm, no pinning"
accept virtio-nic "NET_MODEL=virtio falls back"
accept machine-alias "QEMU without pc-q35-8.2"
accept machine-knob "STEALTHVM_MACHINE_TYPE"
accept machine-unknown "QEMU not installed yet"
accept edid "EDID metadata"
accept env-files "env files of modules 00, 09 and 20"
accept sgx "SGX_MODE=passthrough"

# Phase 2 needs results of phase 1: a second run, and another VM with the same store
if [[ -r "$SB/xml/default.xml" ]]; then
    cp -r "$SB/run/default" "$SB/run/renamed"
    run default
    run renamed VM_NAME=qa-other
    run uuid-new SMBIOS_SYS_UUID=
    wait
    first="$(get "$SB/xml/uuid-new.xml" uuid)"
    if [[ "$first" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$ && "$first" != "$UUID" ]] &&
        [[ "$(rc_of uuid-new)" == 0 && "$(get "$SB/run/uuid-new/opt/qa-xml.xml" uuid)" == "$first" ]] &&
        grep -qx "SMBIOS_SYS_UUID=$first" "$SB/run/uuid-new/identity.env"; then
        pass "a generated UUID is stored and used again"
    else
        fail "a generated UUID is not kept: $first"
    fi
    if [[ "$(rc_of default)" == 0 ]] && cmp -s "$SB/xml/default.xml" "$SB/run/default/opt/qa-xml.xml"; then
        pass "running module 06 again gives the same XML, including the MAC address"
    else
        fail "running module 06 again changes the XML: $(diff "$SB/xml/default.xml" "$SB/run/default/opt/qa-xml.xml" | head -4)"
    fi
    accept renamed "second VM with the same identity store" qa-other
    mac=devices/interface/mac@address
    if [[ "$(get "$SB/xml/default.xml" "$mac")" == "$(get "$SB/xml/renamed.xml" "$mac")" ]]; then fail "two VMs share one MAC address"
    else pass "a second VM gets its own MAC address"; fi
fi

if (( ${#accepted[@]} > 0 )); then
    if out="$("$PY" -I "$MODEL" check "${accepted[@]}")"; then
        pass "model: ${#accepted[@]} documents, schema and define-time rules"
    else
        fail "model: $out"
    fi
fi
if (( ${#accepted[@]} == 0 || ${#real[@]} == 0 )); then
    echo "skip: no real libvirt schema or validator here, only the model was used"
else
    bad=0
    for f in "${accepted[@]}"; do
        out="$("${real[@]}" "$f" 2>&1)" || { bad=1; fail "${real[*]##*/}: ${f##*/}: $(tail -3 <<< "$out")"; }
    done
    (( bad )) || pass "real validator (${real[*]##*/}): ${#accepted[@]} documents"
fi

if [[ -r "$SB/xml/default.xml" ]]; then
    echo "── contents ───────────────────────────────────────────────────"
    value default os@firmware ""
    value default os/loader "$SB/run/default/opt/ovmf/OVMF_CODE.fd"
    value default os/nvram@template "$SB/run/default/opt/ovmf/OVMF_VARS.fd"
    value default os/type@machine pc-q35-8.2
    value default cputune/emulatorpin@cpuset 0-3
fi
if [[ -r "$SB/xml/passthrough.xml" ]]; then
    value passthrough devices/hostdev/rom@file "/opt/vbios/O'Neil & Co.rom"
    value passthrough devices/disk ""
fi
if (( failed == 0 )); then
    value gpu devices/hostdev/rom@file ""
    value iommu devices/iommu@model intel
    for f in passthrough gpu-apart; do
        value "$f" devices/hostdev/address@bus "0x00 0x00"
        value "$f" devices/hostdev/address@slot "0x05 0x05"
        value "$f" "devices/controller[@type='pci']@index" "0 1"
    done
    value gpu-alone devices/hostdev/address@bus 0x00
    value gpu-alone "devices/controller[@type='pci']@index" "0 1"
    # Not through accept: the schema of libvirt before 11.5 does not know <iommu model='amd'>.
    cp "$SB/run/gpu-shared-amd/opt/qa-xml.xml" "$SB/xml/gpu-shared-amd.xml"
    value gpu-shared-amd devices/iommu@model amd
    for f in gpu-shared-intel gpu-shared-amd gpu-unknown audio-unknown; do
        value "$f" "devices/controller[@model='dmi-to-pci-bridge']@index" 4
        value "$f" devices/hostdev/address@bus "0x04 0x04"
        value "$f" devices/hostdev/address@slot "0x01 0x01"
        value "$f" devices/hostdev/address@function "0x0 0x1"
    done
    value usb devices/hostdev/source/vendor@id "0x046d 0x046d"
    value usb devices/hostdev/source/product@id "0xc08b 0xc339"
    value glass devices/shmem/size 128
    value glass-gib devices/shmem/size 1024
    value ovmf-system os/loader "$SB/run/ovmf-system/usr/share/OVMF/OVMF_CODE_4M.ms.fd"
    value ovmf-system os/nvram@template "$SB/run/ovmf-system/usr/share/OVMF/OVMF_VARS_4M.ms.fd"
    value ovmf-explicit os/nvram@template "$SB/run/ovmf-explicit/fw/OVMF_VARS_4M.fd"
    value ovmf-own-build os/loader "$SB/run/ovmf-own-build/opt/ovmf/OVMF_CODE.fd"
    value ovmf-own-build os/nvram@template "$SB/run/ovmf-own-build/opt/ovmf/OVMF_VARS.fd"
    value ovmf-lab os/loader "$SB/run/ovmf-lab/opt/ovmf/lab/CODE.fd"
    value ovmf-lab os/nvram@template "$SB/run/ovmf-lab/opt/ovmf/lab/VARS.fd"
    says default "OVMF.sha256 이 없어"
    says ovmf-keys "Secure Boot 키를 직접 등록했다면 정상"
    if grep -qF OVMF.sha256 "$SB/run/ovmf-hashes/log"; then fail "ovmf-hashes: a matching pair is not accepted silently"
    else pass "ovmf-hashes: no remark about a matching pair"; fi
    value small memoryBacking/hugepages/page@size 2
    value small devices/interface/model@type rtl8139
    if grep -qF cpu-pm "$SB/xml/small.xml"; then fail "OVERCOMMIT_CPU_PM=off still passes cpu-pm"
    else pass "OVERCOMMIT_CPU_PM=off leaves cpu-pm out"; fi
    value virtio-nic devices/interface/model@type e1000e
    value machine-alias os/type@machine pc-q35-9.0
    says machine-alias "STEALTHVM_MACHINE_TYPE"
    value machine-knob os/type@machine pc-q35-9.0
    says machine-unknown "확인하지 못했습니다"
    value env-files "qemu:commandline/qemu:env@name" \
        "STEALTHVM_ACPI_WAET_MODE STEALTHVM_ACPI_DMAR_MODE STEALTHVM_ACPI_IVRS_MODE"
    says env-files "pci-topology-env"
    value sgx devices/memory@model sgx-epc
    value maxphysaddr "cpu/maxphysaddr@mode" passthrough
    value maxphysaddr "cpu/maxphysaddr@limit" 41
    if grep -qF maxphysaddr "$SB/xml/default.xml"; then
        fail "default: maxphysaddr appears although GUEST_PHYS_BITS_LIMIT is empty"
    else
        pass "default: no maxphysaddr when GUEST_PHYS_BITS_LIMIT is empty"
    fi
fi

echo "── refused settings ───────────────────────────────────────────"
refused bad-vbios "GPU_VBIOS='card.rom'"
refused bad-audio "GPU_AUDIO_PCI 주소 오류: 01:00"
refused bad-usb "USB_DEVICES[1]='046d:c08b'"
refused bad-usb-id "USB_DEVICES[0]="
refused bad-glass "LG_SHMEM_SIZE='100M'"
refused bad-glass-text "LG_SHMEM_SIZE='big'"
refused bad-ovmf-build "OVMF_VARS.fd"
refused bad-ovmf-system "OVMF_CODE"
refused bad-iommu-ioapic "STEALTHVM_IOMMU_IOAPIC_DRIVER"
refused bad-iommu-eim "STEALTHVM_IOMMU_EIM"
refused bad-iommu-model "STEALTHVM_IOMMU_MODEL='virtio'"
refused bad-machine "STEALTHVM_MACHINE_TYPE='pc-q35-99.0'"
refused bad-machine-i440 "STEALTHVM_MACHINE_TYPE='pc-i440fx-9.0'"
refused bad-nic "NET_MODEL='ne2k_pci'"
refused bad-cpu-pm "OVERCOMMIT_CPU_PM='maybe'"
refused bad-maxphysaddr "GUEST_PHYS_BITS_LIMIT='35'"
refused bad-oui "NIC_MAC_OUI='E9:9A:8F'"
for f in profile-env iommu-env acpi-waet-env acpi-iommu-env ich9-profile-env tsc-env smbios-overrides.env nic-hardening.conf; do
    refused "unreadable-$f" "읽을 수 없습니다"
done
for f in profile-env iommu-env acpi-waet-env acpi-iommu-env ich9-profile-env; do
    refused "foreign-$f" "다른 VM('other')"
done
refused stale-profile "00-profile-env.sh"
refused no-profile "00-profile-env.sh"
refused bad-ovmf-mixed "OVMF_CODE.fd 이 03 의 기록(OVMF.sha256)과 다릅니다"
refused no-store "MAC 주소를 저장할 수 없습니다: $SB/run/no-store/file/store"
refused no-store-uuid "SMBIOS_SYS_UUID 을 저장할 수 없음: $SB/run/no-store-uuid/file/store"
refused bad-mac "저장된 MAC 주소가 올바르지 않습니다: $mac_key='E8:9A'"
refused bad-uuid "SMBIOS_SYS_UUID='1234'"
refused bad-topology "VM_VCPUS=16 가 VM_SOCKETS*VM_CORES*VM_THREADS=2*8*2=32"
refused bad-topology-value "VM_THREADS='two'"
for f in no-store no-store-uuid bad-mac; do   # L3: at the first write, not in a later check of the XML
    if grep -qE "스키마|virt-xml-validate" "$SB/run/$f/log"; then fail "$f: only the check of the finished XML noticed it"
    else pass "$f: refused before there is any XML"; fi
done

finish "domain XML gate"
