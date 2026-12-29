#!/usr/bin/env bash
# M-16..M-20, M-22, L-03, L-12: 모듈 01 과 02 를 가짜 PCI 트리와 GRUB 파일로 실행한다.
source "$(dirname "$0")/sandbox.sh"
install_copy lib/common.sh lib/identity.sh lib/resource-checks.sh modules/01-base-setup.sh modules/02-iommu-vfio.sh
# Windows 파일 이름에는 콜론을 쓸 수 없어 대역 장치 디렉터리는 0000_01_00.0 형식이다.
sed -i -E "s# / \"\\$\{GPU_PCI# $H \"\${GPU_PCI#; s#root / addr\$#root / addr.replace(\":\", \"_\")#; s#\{p\.name for p in#{p.name.replace(\"_\", \":\") for p in#" \
    "$R/modules/02-iommu-vfio.sh"

grub="$H/etc/default/grub" pci="$H/sys/bus/pci/devices"
mkdir -p "$pci" "$H/etc/initramfs-tools" "$H/etc/modprobe.d" "$H/etc/modules-load.d" "$H/lib/modules" "$H/boot" \
    "$H/proc/net" "$H/dev" "$H/sys/devices/system/cpu" "$H/sys/class/net"
echo 0-31 >"$H/sys/devices/system/cpu/online"
echo 'BOOT_IMAGE=/vmlinuz quiet' >"$H/proc/cmdline"
for tool in update-grub grub-mkconfig update-initramfs mkinitcpio lspci; do stub "$tool"; done
stub grub-mkconfig 'exit 0'
# host 가 쓰는 디스크는 배타적으로 열 수 없다. 내용이 busy 인 파일로 흉내 낸다.
cat >"$S/prelude.py" <<'PY'
import errno, os
_open = os.open
def _exclusive(path, flags, *args, **kwargs):
    if flags & os.O_EXCL and open(path).read().strip() == "busy":
        raise OSError(errno.EBUSY, "Device or resource busy")
    return _open(path, flags & ~os.O_EXCL, *args, **kwargs)
os.open = _exclusive
PY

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
fresh_grub; cp "$grub" "$S/grub.orig"

# ── IOMMU 를 켜는 순서 (M-16) ────────────────────────────────
GROUP=off gpu
config "${GPU[@]}"
run modules/02-iommu-vfio.sh
is "with the IOMMU off the kernel parameters are added and exit code 3 asks for a reboot" \
    '[[ $rc == 3 && "$(cmdline)" == "quiet intel_iommu=on iommu=pt" ]] && ! logged "^update-initramfs"'
run modules/02-iommu-vfio.sh check
is "check reports the same state without writing" '[[ $rc == 3 ]] && ! logged "^(update-|sudo tee)"'
echo 'quiet intel_iommu=on iommu=pt' >"$H/proc/cmdline"
run modules/02-iommu-vfio.sh
is "if the parameters are active and it is still off, the firmware is named" '[[ $rc != 0 && $rc != 3 ]] && said "BIOS"'
fresh_grub
config "${GPU[@]}" GPU_DEVICE_ID=9999
run modules/02-iommu-vfio.sh
is "a wrong device ID is refused before GRUB even with the IOMMU off" '[[ $rc != 0 && $rc != 3 ]] && unchanged'
rm -rf "${pci:?}"/*; gpu
config "${GPU[@]}"
run modules/02-iommu-vfio.sh
is "after the reboot the module finishes" '[[ $rc == 0 ]] && logged "^update-initramfs"'

# ── initramfs (M-18, M-19) ───────────────────────────────────
is "every installed kernel is rebuilt" 'logged "^update-initramfs -u -k all"'
is "the VFIO modules are registered" 'grep -qx vfio_pci "$H/etc/initramfs-tools/modules"'
echo admin >"$H/etc/modules-load.d/vfio.conf"
run modules/02-iommu-vfio.sh
is "a rerun rebuilds, because the previous build may have failed" '[[ $rc == 0 ]] && logged "^update-initramfs"'
is "registering twice adds nothing" '[[ $(grep -c "^vfio_pci$" "$H/etc/initramfs-tools/modules") == 1 ]]'
is "an administrator's modules-load.d/vfio.conf is kept" '[[ "$(<"$H/etc/modules-load.d/vfio.conf")" == admin ]]'
stub update-initramfs 'exit 1'
run modules/02-iommu-vfio.sh
is "a failed rebuild fails the module" '[[ $rc != 0 ]]'
stub update-initramfs
mkdir -p "$H/lib/modules/6.1.0/kernel"; : >"$H/boot/initrd.img-6.1.0"
stub lsinitramfs 'echo usr/lib/modules/6.1.0/kernel/drivers/net/dummy.ko'
run modules/02-iommu-vfio.sh
is "an initramfs without vfio-pci is noticed" '[[ $rc != 0 ]] && said "initrd.img-6.1.0"'
stub lsinitramfs 'echo usr/lib/modules/6.1.0/kernel/drivers/vfio/pci/vfio-pci.ko.zst'
run modules/02-iommu-vfio.sh
is "an initramfs with vfio-pci passes" '[[ $rc == 0 ]] && said "OK.*initramfs"'
rm -rf "${H:?}/lib/modules/6.1.0"

echo 'ID=arch' >"$H/etc/os-release"
mk="$H/etc/mkinitcpio.conf"
modules_of() { bash -c 'MODULES=(); for f in "$@"; do . "$f"; done; echo "${MODULES[*]}"' bash "$@"; }
printf '%s\n' '# MODULES=(vfio_pci vfio vfio_iommu_type1)' 'MODULES=(' '    amdgpu' ')' 'HOOKS=(base udev)' >"$mk"
run modules/02-iommu-vfio.sh
is "mkinitcpio: a comment or a multi-line array does not hide the missing modules" \
    '[[ $rc == 0 && "$(modules_of "$mk")" == "vfio_pci vfio vfio_iommu_type1 amdgpu" ]] && logged "^mkinitcpio -P"'
cp "$mk" "$S/mk"
run modules/02-iommu-vfio.sh
is "mkinitcpio: a rerun rebuilds without another edit" '[[ $rc == 0 ]] && cmp -s "$mk" "$S/mk" && logged "^mkinitcpio -P"'
mkdir -p "$mk.d"; echo 'MODULES=(nvidia)' >"$mk.d/nvidia.conf"
run modules/02-iommu-vfio.sh
is "mkinitcpio: a drop-in that discards the modules is reported" '[[ $rc != 0 ]] && said "MODULES\+="'
rm -r "${mk:?}.d"

# ── GPU 외 장치 (M-20) ───────────────────────────────────────
printf 'ID=debian\n' >"$H/etc/os-release"
rm -rf "${pci:?}"/*
printf 'Iface\tDestination\tGateway\tFlags\tRefCnt\tUse\tMetric\tMask\nbr0\t00000000\t0101A8C0\t0003\t0\t0\t0\t00000000\n' >"$H/proc/net/route"
device 0000:02:00.0 0x010802; device 0000:03:00.0 0x020000; device 0000:04:00.0 0x0c0330
nvme="$pci/0000_02_00.0/nvme/nvme0/nvme0n1"
mkdir -p "$nvme/queue" "$pci/0000_03_00.0/net/eth0"; echo 259:0 >"$nvme/dev"; echo free >"$H/dev/nvme0n1"
device_check() { config "$@"; cp "$grub" "$S/grub.orig"; run modules/02-iommu-vfio.sh check; }
device_check NVME_PCI=02:00.0 NIC_PCI=03:00.0 USB_PCI=0000:04:00.0
is "unused devices of the right kind pass" '[[ $rc == 0 ]] && unchanged'
device_check NVME_PCI=03:00.0
is "a network card is not accepted as NVME_PCI" '[[ $rc != 0 ]] && said "NVME_PCI.*not a storage controller"'
device_check NIC_PCI=09:00.0
is "a missing device is named" '[[ $rc != 0 ]] && said "no such PCI device: NIC_PCI"'
echo busy >"$H/dev/nvme0n1"
device_check NVME_PCI=02:00.0
is "a disk that the host uses is refused" '[[ $rc != 0 ]] && said "/dev/nvme0n1 is mounted or held"'
run modules/02-iommu-vfio.sh
is "... before anything is written" '[[ $rc != 0 ]] && unchanged'
echo free >"$H/dev/nvme0n1"
mkdir -p "$H/sys/class/net/eth0/upper_br0"
device_check NIC_PCI=03:00.0
is "the card below the bridge of the default route is refused" '[[ $rc != 0 ]] && said "default route uses eth0 through br0"'
rm -r "${H:?}/sys/class/net/eth0"
rm -rf "${pci:?}/0000_02_00.0/iommu_group"; device 0000:02:00.0 0x010802 0000:04:00.0 0000:00:01.0; device 0000:00:01.0 0x060400
device_check NVME_PCI=02:00.0
is "a group member that stays on the host is refused" '[[ $rc != 0 ]] && said "shares its IOMMU group with 0000:04:00.0"'
device_check NVME_PCI=02:00.0 USB_PCI=04:00.0
is "a group passed as a whole is accepted, bridges aside" '[[ $rc == 0 ]]'
device_check NVME_PCI=02:00.0 USB_PCI=02:00.0
is "one address in two roles is refused" '[[ $rc != 0 ]]'

# ── 설정을 바꾼 뒤의 재실행 (M-17) ───────────────────────────
fresh_grub
config ISOLATE_CPUS=true GUEST_CPUS=4-19 HOST_CPUS=0-3 HUGEPAGE_SIZE=1G HUGEPAGE_COUNT=16
run modules/02-iommu-vfio.sh
is "isolation and hugepages are added" '[[ $rc == 0 && "$(cmdline)" == *" isolcpus=4-19 "*" hugepages=16 "* ]]'
config ISOLATE_CPUS=true GUEST_CPUS=8-23 HOST_CPUS=0-3 HUGEPAGE_SIZE=1G HUGEPAGE_COUNT=20
run modules/02-iommu-vfio.sh
is "changed values replace the old ones" \
    '[[ $rc == 0 && "$(cmdline)" == *" isolcpus=8-23 nohz_full=8-23 rcu_nocbs=8-23 hugepagesz=1G hugepages=20 "* && "$(cmdline)" != *4-19* ]]'
config
run modules/02-iommu-vfio.sh
is "parameters that are no longer wanted are removed" '[[ $rc == 0 && "$(cmdline)" == "quiet intel_iommu=on iommu=pt" ]]'
printf '%s\n' 'GRUB_CMDLINE_LINUX="quiet isolcpus=2-3"' >"$grub"; cp "$grub" "$S/grub.orig"
config ISOLATE_CPUS=true GUEST_CPUS=4-19 HOST_CPUS=0-3
run modules/02-iommu-vfio.sh
is "a value the tool did not add is not replaced, and the message says how to go on" \
    '[[ $rc != 0 ]] && cmp -s "$grub" "$S/grub.orig" && said "Remove the old one"'

# ── 모듈 01 (M-22, L-03, L-12) ───────────────────────────────
for tool in apt-get zypper usermod; do stub "$tool"; done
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
is "keep leaves the host setting alone" '[[ $rc == 0 ]] && ! grep -q "nested=" "$kvm" && grep -qx "options kvm ignore_msrs=0" "$kvm"'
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
