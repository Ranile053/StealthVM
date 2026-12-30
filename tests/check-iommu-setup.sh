#!/usr/bin/env bash
# M-16..M-20, M-22, L-03, L-12, H2, M4, M5, M7, L4: 모듈 01 과 02 를 가짜 PCI 트리와 GRUB 파일로 실행한다.
source "$(dirname "$0")/sandbox.sh"
sections initramfs devices grub base
install_copy lib/common.sh lib/identity.sh lib/resource-checks.sh modules/01-base-setup.sh modules/02-iommu-vfio.sh \
    modules/05-performance.sh

grub="$H/etc/default/grub" pci="$H/sys/bus/pci/devices"
mkdir -p "$pci" "$H/etc/initramfs-tools" "$H/etc/modprobe.d" "$H/etc/modules-load.d" "$H/lib/modules" "$H/boot" \
    "$H/proc/net" "$H/dev" "$H/sys/devices/system/cpu" "$H"/sys/class/net/{eth0,br0}
echo 0-31 >"$H/sys/devices/system/cpu/online"
for tool in update-grub grub-mkconfig update-initramfs mkinitcpio lspci; do stub "$tool"; done
stub grub-mkconfig 'exit 0'
fake_device_errors >"$S/prelude.py"

fresh_grub() { printf '%s\n' '# admin comment' 'GRUB_CMDLINE_LINUX="quiet"' >"$grub"; }
cmdline() { sed -n 's/^GRUB_CMDLINE_LINUX="\(.*\)"$/\1/p' "$grub"; }
config() { printf '%s\n' VM_NAME=vm VM_RAM=16 VM_VCPUS=16 ISOLATE_CPUS=false HUGEPAGE_SIZE=2M "$@" >"$R/stealthvm.conf"; }
# device ADDR CLASS [GROUP_MEMBER...]: IOMMU 그룹이 있는 장치. GROUP=off 면 그룹이 없다.
device() {
    local dir="$pci/${1//:/_}" member
    mkdir -p "$dir"; echo "$2" >"$dir/class"
    if [[ "${GROUP:-on}" == on ]]; then
        for member in "$1" "${@:3}"; do mkdir -p "$dir/iommu_group/devices/${member//:/_}"; done
    fi
}
gpu() { device 0000:01:00.0 0x030000 "$@"; echo 0x10de >"$pci/0000_01_00.0/vendor"; echo 0x2204 >"$pci/0000_01_00.0/device"; echo 0 >"$pci/0000_01_00.0/boot_vga"; }
GPU=(GPU_PCI=01:00.0 GPU_VENDOR_ID=10de GPU_DEVICE_ID=2204)
unchanged() { cmp -s "$grub" "$S/grub.orig" && ! logged '^(update-|mkinitcpio|sudo tee)'; }
iommu() { run modules/02-iommu-vfio.sh "$@"; }
fresh_grub; cp "$grub" "$S/grub.orig"

if in_section initramfs; then

# ── IOMMU 를 켜는 순서 (M-16) ────────────────────────────────
GROUP=off gpu
config "${GPU[@]}"
iommu
is "with the IOMMU off the kernel parameters are added and exit code 3 asks for a reboot" \
    '[[ $rc == 3 && "$(cmdline)" == "quiet intel_iommu=on iommu=pt" ]] && ! logged "^update-initramfs"'
iommu check
is "check reports the same state without writing" '[[ $rc == 3 ]] && ! logged "^(update-|sudo tee)"'
echo 'quiet intel_iommu=on iommu=pt' >"$H/proc/cmdline"
iommu
is "if the parameters are active and it is still off, the firmware is named" '[[ $rc != 0 && $rc != 3 ]] && said "BIOS"'
fresh_grub
config "${GPU[@]}" GPU_DEVICE_ID=9999
iommu
is "a wrong device ID is refused before GRUB even with the IOMMU off" '[[ $rc != 0 && $rc != 3 ]] && unchanged'
rm -rf "${pci:?}"/*; gpu
config "${GPU[@]}"
iommu
is "after the reboot the module finishes" '[[ $rc == 0 ]] && logged "^update-initramfs"'

# ── initramfs (M-18, M-19) ───────────────────────────────────
is "every installed kernel is rebuilt" 'logged "^update-initramfs -u -k all"'
is "the VFIO modules are registered" 'grep -qx vfio_pci "$H/etc/initramfs-tools/modules"'
echo admin >"$H/etc/modules-load.d/vfio.conf"
iommu
is "a rerun rebuilds, because the previous build may have failed" '[[ $rc == 0 ]] && logged "^update-initramfs"'
is "registering twice adds nothing" '[[ $(grep -c "^vfio_pci$" "$H/etc/initramfs-tools/modules") == 1 ]]'
is "an administrator's modules-load.d/vfio.conf is kept" '[[ "$(<"$H/etc/modules-load.d/vfio.conf")" == admin ]]'
stub update-initramfs 'exit 1'
iommu
is "a failed rebuild fails the module" '[[ $rc != 0 ]]'
stub update-initramfs
mkdir -p "$H/lib/modules/6.1.0/kernel"; : >"$H/boot/initrd.img-6.1.0"
stub lsinitramfs 'echo usr/lib/modules/6.1.0/kernel/drivers/net/dummy.ko'
iommu
is "an initramfs without vfio-pci is noticed" '[[ $rc != 0 ]] && said "initrd.img-6.1.0"'
stub lsinitramfs 'echo usr/lib/modules/6.1.0/kernel/drivers/vfio/pci/vfio-pci.ko.zst'
iommu
is "an initramfs with vfio-pci passes" '[[ $rc == 0 ]] && said "OK.*initramfs"'
rm -rf "${H:?}/lib/modules/6.1.0"

echo 'ID=arch' >"$H/etc/os-release"
mk="$H/etc/mkinitcpio.conf"
modules_of() { bash -c 'MODULES=(); for f in "$@"; do . "$f"; done; echo "${MODULES[*]}"' bash "$@"; }
printf '%s\n' '# MODULES=(vfio_pci vfio vfio_iommu_type1)' 'MODULES=(' '    amdgpu' ')' 'HOOKS=(base udev)' >"$mk"
iommu
is "mkinitcpio: a comment or a multi-line array does not hide the missing modules" \
    '[[ $rc == 0 && "$(modules_of "$mk")" == "vfio_pci vfio vfio_iommu_type1 amdgpu" ]] && logged "^mkinitcpio -P"'
cp "$mk" "$S/mk"
iommu
is "mkinitcpio: a rerun rebuilds without another edit" '[[ $rc == 0 ]] && cmp -s "$mk" "$S/mk" && logged "^mkinitcpio -P"'
mkdir -p "$mk.d"; echo 'MODULES=(nvidia)' >"$mk.d/nvidia.conf"
iommu
is "mkinitcpio: a drop-in that discards the modules is reported" '[[ $rc != 0 ]] && said "MODULES\+="'
rm -r "${mk:?}.d"

finish
fi

if in_section devices; then
# ── GPU 외 장치 (M-20) ───────────────────────────────────────
printf 'Iface\tDestination\tGateway\tFlags\tRefCnt\tUse\tMetric\tMask\nbr0\t00000000\t0101A8C0\t0003\t0\t0\t0\t00000000\n' >"$H/proc/net/route"
device 0000:02:00.0 0x010802; device 0000:03:00.0 0x020000; device 0000:04:00.0 0x0c0330
nvme="$pci/0000_02_00.0/nvme/nvme0/nvme0n1"
mkdir -p "$nvme/queue" "$pci/0000_03_00.0/net/eth0"; echo 259:0 >"$nvme/dev"; echo free >"$H/dev/nvme0n1"
device_check() { config "$@"; cp "$grub" "$S/grub.orig"; iommu check; }
device_check NVME_PCI=02:00.0 NIC_PCI=03:00.0 USB_PCI=0000:04:00.0
is "unused devices of the right kind pass" '[[ $rc == 0 ]] && unchanged'
device_check NVME_PCI=03:00.0
is "a network card is not accepted as NVME_PCI" '[[ $rc != 0 ]] && said "NVME_PCI.*not an NVMe controller"'
for class in 0x010601:AHCI 0x010400:RAID 0x010801:NVMHCI; do   # M7: 같은 상위 클래스의 다른 컨트롤러
    device 0000:05:00.0 "${class%:*}"
    device_check NVME_PCI=05:00.0
    is "... nor is another storage controller (${class#*:})" '[[ $rc != 0 ]] && said "not an NVMe controller .class ${class%:*}"'
done
device_check NIC_PCI=09:00.0
is "a missing device is named" '[[ $rc != 0 ]] && said "no such PCI device: NIC_PCI"'
echo busy >"$H/dev/nvme0n1"
device_check NVME_PCI=02:00.0
is "a disk that the host uses is refused" '[[ $rc != 0 ]] && said "/dev/nvme0n1 is mounted or held"'
mv "$nvme" "$S/nvme0n1"; mkdir -p "$H/sys/class/nvme-subsystem/nvme-subsys0"/{nvme0,nvme0n1}
device_check NVME_PCI=02:00.0
is "... behind native NVMe multipath too" '[[ $rc != 0 ]] && said "/dev/nvme0n1 is mounted or held"'
rm -r "${H:?}/sys/class/nvme-subsystem"; mv "$S/nvme0n1" "$nvme"
iommu
is "... before anything is written" '[[ $rc != 0 ]] && unchanged'
echo free >"$H/dev/nvme0n1"
# H2: 기본 경로는 br0 에 있고 카드는 여러 단계 아래에 있다. 커널은 상위 인터페이스마다 upper_* 를 만든다.
above() { mkdir -p "$H/sys/class/net/$1/upper_$2" "$H/sys/class/net/$2"; }
for path in "br0" "bond0 br0" "bond0 bond0.10 br0" "team0 vlan7 br0"; do
    rm -rf "${H:?}"/sys/class/net/*; mkdir -p "$H/sys/class/net/eth0"; below=eth0
    for name in $path; do above "$below" "$name"; below=$name; done
    device_check NIC_PCI=03:00.0
    is "the card below the default route ($path) is refused" '[[ $rc != 0 ]] && said "default route uses eth0 through br0"'
done
rm -rf "${H:?}"/sys/class/net/*; above eth0 bond0; above bond0 virbr1
device_check NIC_PCI=03:00.0
is "a card below a bridge without the default route passes" '[[ $rc == 0 ]] && unchanged'
for place in "$pci/0000_03_00.0/net" "$H/sys/class/net/bond0" "$pci/0000_03_00.0/iommu_group/devices"; do
    : >"$place/unreadable"
    device_check NIC_PCI=03:00.0
    is "a directory that cannot be read (${place#"$H"/sys/}) is not taken for an unused card" \
        '[[ $rc != 0 && $rc != 3 ]] && said "cannot check the PCI devices"'
    rm "$place/unreadable"
done

rm -rf "${pci:?}/0000_02_00.0/iommu_group"; device 0000:02:00.0 0x010802 0000:04:00.0 0000:00:01.0; device 0000:00:01.0 0x060400
device_check NVME_PCI=02:00.0
is "a group member that stays on the host is refused" '[[ $rc != 0 ]] && said "shares its IOMMU group with 0000:04:00.0"'
echo DRIVER=xhci_hcd >"$pci/0000_04_00.0/uevent"
device_check NVME_PCI=02:00.0
is "... with the name of the driver that uses it" '[[ $rc != 0 ]] && said "with 0000:04:00.0 .xhci_hcd"'
echo DRIVER=vfio-pci >"$pci/0000_04_00.0/uevent"
device_check NVME_PCI=02:00.0
is "a member that the administrator bound to vfio-pci is accepted" '[[ $rc == 0 ]]'
rm "$pci/0000_04_00.0/uevent"
device_check NVME_PCI=02:00.0 USB_PCI=04:00.0
is "a group passed as a whole is accepted, bridges aside" '[[ $rc == 0 ]]'
device_check NVME_PCI=02:00.0 USB_PCI=02:00.0
is "one address in two roles is refused" '[[ $rc != 0 ]]'
finish
fi

if in_section grub; then
# ── 설정을 바꾼 뒤의 재실행 (M-17) ───────────────────────────
config ISOLATE_CPUS=true GUEST_CPUS=4-19 HOST_CPUS=0-3 HUGEPAGE_SIZE=1G HUGEPAGE_COUNT=16
iommu
is "isolation and hugepages are added" '[[ $rc == 0 && "$(cmdline)" == *" isolcpus=4-19 "*" hugepages=16 "* ]]'
config ISOLATE_CPUS=true GUEST_CPUS=8-23 HOST_CPUS=0-3 HUGEPAGE_SIZE=1G HUGEPAGE_COUNT=20
iommu
is "changed values replace the old ones" \
    '[[ $rc == 0 && "$(cmdline)" == *" isolcpus=8-23 nohz_full=8-23 rcu_nocbs=8-23 hugepagesz=1G hugepages=20 "* && "$(cmdline)" != *4-19* ]]'
config
iommu
is "parameters that are no longer wanted are removed" '[[ $rc == 0 && "$(cmdline)" == "quiet intel_iommu=on iommu=pt" ]]'
printf '%s\n' 'GRUB_CMDLINE_LINUX="quiet isolcpus=2-3"' >"$grub"; cp "$grub" "$S/grub.orig"
config ISOLATE_CPUS=true GUEST_CPUS=4-19 HOST_CPUS=0-3
iommu
is "a value the tool did not add is not replaced, and the message says how to go on" \
    '[[ $rc != 0 ]] && cmp -s "$grub" "$S/grub.orig" && said "Remove the old one"'

# ── 쓰지 않는 키에 있는 값 (M5) ──────────────────────────────
isolate=(ISOLATE_CPUS=true GUEST_CPUS=4-19 HOST_CPUS=0-3)
default_line() { sed -n 's/^GRUB_CMDLINE_LINUX_DEFAULT=//p' "$grub"; }
for line in '"quiet isolcpus=2-3"' "'isolcpus=2-3'" 'isolcpus=2-3'; do
    printf '%s\n' "GRUB_CMDLINE_LINUX_DEFAULT=$line" 'GRUB_CMDLINE_LINUX=""' >"$grub"; cp "$grub" "$S/grub.orig"
    config "${isolate[@]}"
    iommu
    is "the administrator's isolcpus in the other key ($line) is a conflict" \
        '[[ $rc != 0 ]] && unchanged && said "GRUB_CMDLINE_LINUX_DEFAULT has isolcpus=2-3"'
done
printf '%s\n' 'GRUB_CMDLINE_LINUX_DEFAULT="quiet isolcpus=4-19"' 'GRUB_CMDLINE_LINUX=""' >"$grub"
iommu
is "the same value there is neither repeated nor claimed" \
    '[[ $rc == 0 && "$(default_line)" == "\"quiet isolcpus=4-19\"" && "$(cmdline)" != *isolcpus* ]] &&
     ! grep "^# stealthvm-managed" "$grub" | grep -q isolcpus='
config
iommu
is "... so it stays when the isolation is turned off" '[[ $rc == 0 && "$(default_line)" == "\"quiet isolcpus=4-19\"" ]]'

printf '%s\n' 'GRUB_CMDLINE_LINUX_DEFAULT="quiet"' 'GRUB_CMDLINE_LINUX=""' >"$grub"
config "${isolate[@]}"; iommu
config ISOLATE_CPUS=true GUEST_CPUS=8-23 HOST_CPUS=0-3 KERNEL_CMDLINE_PATCH=true HUGEPAGE_COUNT=8192 STEALTHVM_GRUB_KEY=GRUB_CMDLINE_LINUX_DEFAULT
run modules/05-performance.sh boot
is "an outdated value of the other module in the other key does not remain beside the new one" \
    '[[ $rc == 0 && "$(grep -v "^#" "$grub" | grep -o "isolcpus=[0-9-]*" | sort -u)" == isolcpus=8-23 ]]'

# ── 지운 값이 실행 중인 커널에 남아 있다 (M5) ────────────────
fresh_grub; config "${isolate[@]}"; iommu
echo "quiet $(cmdline) hugepages=0" >"$H/proc/cmdline"
config; iommu
is "removed parameters that are still running are recorded for the reboot check" \
    '[[ $rc == 0 ]] && grep -qx "# stealthvm-removed 11111111-1111-4111-8111-111111111111: isolcpus=4-19 nohz_full=4-19 rcu_nocbs=4-19" "$grub"'
cp "$grub" "$S/grub.orig"; iommu
is "a rerun keeps the record" '[[ $rc == 0 ]] && cmp -s "$grub" "$S/grub.orig"'
config "${isolate[@]}"; iommu
is "a value that is wanted again leaves the record" '[[ $rc == 0 && "$(cmdline)" == *isolcpus=4-19* ]] && ! grep -q "stealthvm-removed" "$grub"'

# ── HUGEPAGE_SIZE 를 정하지 않으면 1G (M4) ───────────────────
reserved="hugepagesz=1G hugepages=16 default_hugepagesz=1G"
unsized() { config "$@"; sed -i /HUGEPAGE_SIZE/d "$R/stealthvm.conf"; }
fresh_grub; unsized
iommu
is "02 reserves 1G pages when HUGEPAGE_SIZE is not set" '[[ $rc == 0 && "$(cmdline)" == "quiet intel_iommu=on iommu=pt $reserved" ]]'
cpus=(GUEST_CPUS=4-19 HOST_CPUS=0-3)
unsized KERNEL_CMDLINE_PATCH=true "${cpus[@]}"
run modules/05-performance.sh boot
is "05 wants the same reservation and does not repeat it" '[[ $rc == 0 && "$(cmdline)" == *"$reserved"* && "$(cmdline | grep -o hugepages= | wc -l)" == 1 ]]'
unsized "${cpus[@]}"
run modules/05-performance.sh boot; first=$rc; iommu
is "turning 05 off again leaves the reservation of 02" '[[ $first == 0 && $rc == 0 && "$(cmdline)" == "quiet intel_iommu=on iommu=pt $reserved" ]]'
finish
fi

if in_section base; then
# ── 모듈 01 (M-22, L-03, L-12) ───────────────────────────────
for tool in apt-get zypper usermod lsmod modprobe; do stub "$tool"; done
stub id 'case "$*" in "-nG "*) cat "$S/groups" ;; *) exec '"$(type -P id)"' "$@" ;; esac'
echo 'tester libvirt kvm' >"$S/groups"
kvm="$H/etc/modprobe.d/kvm-stealthvm.conf"
config
run modules/01-base-setup.sh
is "nested virtualisation is off by default, and the host-wide effect is announced" \
    '[[ $rc == 0 ]] && grep -qx "options kvm_intel nested=0" "$kvm" && said "WARN.*STEALTHVM_KVM_NESTED"'
config STEALTHVM_KVM_NESTED=1
run modules/01-base-setup.sh
is "STEALTHVM_KVM_NESTED=1 turns it on" '[[ $rc == 0 ]] && grep -qx "options kvm_amd nested=1" "$kvm" && ! grep -q "nested=0" "$kvm"'
config STEALTHVM_KVM_NESTED=keep
run modules/01-base-setup.sh
is "keep withdraws the nested= line of the tool and says so (L4)" \
    '[[ $rc == 0 ]] && ! grep -q "nested=" "$kvm" && grep -qx "options kvm ignore_msrs=0" "$kvm" && said "WARN.*nested= 를 지움"'
echo 'options kvm_intel nested=1' >"$H/etc/modprobe.d/admin.conf"
run modules/01-base-setup.sh
is "... and leaves the files of the administrator alone" '[[ $rc == 0 && "$(<"$H/etc/modprobe.d/admin.conf")" == "options kvm_intel nested=1" ]]'
rm "$H/etc/modprobe.d/admin.conf"
rm "$kvm"; config STEALTHVM_KVM_NESTED=maybe
run modules/01-base-setup.sh
is "another value is refused before any change" '[[ $rc != 0 && ! -e "$kvm" ]] && ! logged "apt-get"'
echo tester >"$S/groups"; stub usermod 'exit 6'
config
run modules/01-base-setup.sh
is "a failed group change is not reported as done" 'said "WARN.*(libvirt|kvm)" && ! said "OK.*그룹"'
printf 'ID=opensuse-leap\n' >"$H/etc/os-release"
run modules/01-base-setup.sh
is "SUSE is refused before packages are installed, as in module 02" '[[ $rc != 0 ]] && ! logged "zypper"'
finish
fi
