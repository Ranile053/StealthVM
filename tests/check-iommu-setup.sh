#!/usr/bin/env bash
# M-16..M-20, M-22, L-03, L-12, H2, M4, M5, M7, L4: 모듈 01 과 02 를 가짜 PCI 트리와 GRUB 파일로 실행한다.
# mkinitcpio·links·endeavouros: Arch 계열(EndeavourOS)의 initramfs 생성기 설정 (mkinitcpio drop-in, dracut).
# 모듈은 그룹이 쓸 수 있는 생성기 설정을 거부한다. 시험 host 의 권한이 실행하는 사람의 umask(002 등)에
# 따라 달라지지 않도록 sandbox.sh 가 host 디렉터리를 만들기 전에 정한다.
umask 022
source "$(dirname "$0")/sandbox.sh"
sections initramfs devices grub base mkinitcpio links endeavouros
install_copy lib/common.sh lib/identity.sh lib/resource-checks.sh lib/file-txn.sh modules/01-base-setup.sh \
    modules/02-iommu-vfio.sh modules/05-performance.sh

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

# ── Arch 계열 (EndeavourOS) 의 initramfs 생성기 ─────────────
# endeavouros 는 mkinitcpio 패키지와 같은 배치로 돌린다: 일반 파일 /etc/mkinitcpio.conf, 빈
# /etc/mkinitcpio.conf.d, ALL_config 가 없는 preset. 생성기는 대역이라 호출만 기록한다. GRUB 도 처음
# 상태로 돌리므로, 성공한 실행은 GRUB 을 바꾸고 사전 검사에서 멈춘 실행은 아무것도 바꾸지 않는다.
mk="$H/etc/mkinitcpio.conf" presets="$H/etc/mkinitcpio.d" factory="$H/usr/share/factory/etc"
own="$H/etc/mkinitcpio.conf.d/vfio-stealthvm.conf" dracut_own="$H/etc/dracut.conf.d/vfio-stealthvm.conf"
txns="$H/var/lib/stealthvm/run" REAL_STAT="$(type -P stat)" other_uid=$(( EUID == 4242 ? 4243 : 4242 ))
endeavouros() {
    rm -rf -- "$mk" "$mk".* "$H"/etc/mkinitcpio-* "$presets" "$H/etc/dracut.conf.d" "$H/usr" "$H/home" "$H/tmp" \
        "$S/outside" "$txns" "$H"/lib/modules/* "$H"/boot/* "$S/fake-stat" "$S/bin/stat"
    mkdir -p "$mk.d" "$presets" "$factory"
    printf 'ID=endeavouros\nPRETTY_NAME="EndeavourOS"\n' >"$H/etc/os-release"
    printf '%s\n' '# vim:set ft=sh' 'MODULES=()' 'BINARIES=()' 'FILES=()' \
        'HOOKS=(base udev autodetect microcode modconf kms keyboard keymap consolefont block filesystems fsck)' >"$mk"
    cp "$mk" "$S/mk.orig"
    new_preset; fresh_grub; config
    stub mkinitcpio; unstub dracut dracut-rebuild lsinitrd lsinitcpio
}
new_preset() { printf '%s\n' "ALL_kver='/boot/vmlinuz-linux'" "PRESETS=('default')" "default_image='/boot/initramfs-linux.img'" >"$presets/linux.preset"; }
# 예전 mkinitcpio 가 만든 preset 은 기본 설정을 -c 로 넘겨(ALL_config) drop-in 을 끈다.
old_preset() {
    printf '%s\n' "ALL_config='$mk'" "ALL_kver='/boot/vmlinuz-linux'" "PRESETS=('default' 'fallback')" \
        "default_image='/boot/initramfs-linux.img'" "fallback_image='/boot/initramfs-linux-fallback.img'" >"$presets/linux.preset"
}
# Windows 에서도 사본이 아닌 심볼릭 링크를 만든다.
link() { MSYS=winsymlinks:sys ln -sfn -- "$1" "$2" && [[ -L "$2" ]] || setup_error "심볼릭 링크를 만들 수 없음: $2"; }
# modules_of / hooks_of FILE...: mkinitcpio 42 처럼 파일을 이어 붙여 한 번에 읽은 값. 문자열 MODULES 는 배열로
# 바꾼다. 파일이 없거나, 공백이 든 원소("amdgpu nvidia" 하나)가 있으면 mkinitcpio 가 모듈을 찾지 못하므로 실패한다.
modules_of() {
    bash -c 'config="$(cat -- "$@")" || exit 1; . <(printf "%s\n" "$config") || exit 1
        [[ ${MODULES@a} == *a* ]] || IFS=" " read -r -a MODULES <<<"${MODULES-}"
        for m in "${MODULES[@]}"; do [[ $m != *[[:space:]]* ]] || { echo "one element with blanks: [$m]"; exit 1; }; done
        echo "${MODULES[*]}"' bash "$@"
}
hooks_of() { bash -c 'config="$(cat -- "$@")" || exit 1; . <(printf "%s\n" "$config") || exit 1; echo "${HOOKS[*]}"' bash "$@"; }
# fake_stat PATH UID MODE: 모듈의 `stat -c '%u %a %F'` 가 PATH 를 UID 소유, 권한 MODE 로 보게 한다. Windows 에서는
# 소유자와 권한을 바꿀 수 없어 대역으로 흉내 낸다. 다른 호출(lib/file-txn.sh 의 대조 등)은 그대로 넘긴다.
fake_stat() {
    printf '%s\t%s %s\n' "$1" "$2" "$3" >>"$S/fake-stat"
    cat >"$S/bin/stat" <<SH
#!$REAL_BASH
if [[ \$# == 4 && "\$1 \$2 \$3" == "-c %u %a %F --" ]]; then
    while IFS=\$'\\t' read -r path fake; do
        if [[ "\$path" == "\$4" ]]; then kind="\$("$REAL_STAT" -c %F -- "\$4")" && echo "\$fake \$kind"; exit; fi
    done <"$S/fake-stat"
fi
exec "$REAL_STAT" "\$@"
SH
    chmod +x "$S/bin/stat"
}
# host 의 etc·boot 아래 모든 항목(종류, 링크 대상, 내용)과 남은 백업 폴더. keep 으로 적어 두고 untouched 로 비교한다.
state() { (cd "$H" && find etc boot -printf '%p %y %l\n' | sort && find etc boot -type f -exec cksum {} + | sort && ls -A "$txns" 2>/dev/null); }
keep() { state >"$S/state"; }
untouched() { [[ "$(state)" == "$(cat "$S/state")" ]] && ! logged '^(sudo tee|mkinitcpio|dracut|grub-mkconfig)'; }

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

# dracut 으로 바꾼 Debian 계열도 dracut drop-in 을 받는다. 링크는 따라가지 않고 GRUB 보다 먼저 거부한다.
stub dracut
iommu
is "Debian with dracut: the dracut drop-in is written as well" '[[ $rc == 0 && -f "$dracut_own" && ! -L "$dracut_own" ]] && grep -q "force_drivers+=" "$dracut_own"'
mkdir -p "$H/usr/share"; mv "$dracut_own" "$H/usr/share/dracut.conf"; link "$H/usr/share/dracut.conf" "$dracut_own"
fresh_grub; keep
iommu
is "... a link in its place is not followed, and nothing is written" '[[ $rc != 0 ]] && said "심볼릭 링크가 있어 따라가지 않음" && untouched'
rm -f "$dracut_own"; unstub dracut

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

if in_section mkinitcpio; then
# ── (a) 일반 파일: 배포판의 기본 설정은 그대로 두고 drop-in 에 적는다 (M-18) ──
endeavouros
printf '%s\n' '# MODULES=(vfio_pci vfio vfio_iommu_type1)' 'MODULES=(' '    amdgpu' ')' 'HOOKS=(base udev)' >"$mk"; cp "$mk" "$S/mk.orig"
iommu
is "mkinitcpio: a comment or a multi-line array does not hide the missing modules, which go first, in a drop-in" \
    '[[ $rc == 0 && -f "$own" && ! -L "$own" && "$(modules_of "$mk" "$own")" == "vfio_pci vfio vfio_iommu_type1 amdgpu" ]] && logged "^mkinitcpio -P"'
is "... /etc/mkinitcpio.conf (a pacman backup file) is not changed and nothing is left beside it" \
    'cmp -s "$mk" "$S/mk.orig" && ! compgen -G "$mk.stealthvm.bak.*" >/dev/null && ! compgen -G "$H/etc/*.candidate.*" >/dev/null && ! compgen -G "$mk.d/*.candidate.*" >/dev/null'
is "... the drop-in is 0644 and the change is committed" \
    '[[ "$(stat -c %a "$own")" == 644 ]] && ! compgen -G "$txns/02-iommu-vfio.txn.*" >/dev/null && said "initramfs 생성기: mkinitcpio"'
cp "$own" "$S/own"
iommu
is "mkinitcpio: a rerun rebuilds without another edit" \
    '[[ $rc == 0 ]] && cmp -s "$own" "$S/own" && cmp -s "$mk" "$S/mk.orig" && said "변경 없음: .*vfio-stealthvm.conf" && logged "^mkinitcpio -P"'

endeavouros
printf '%s\n%s' 'MODULES="amdgpu nvidia"' 'HOOKS=(base udev)' >"$mk"
iommu
is "mkinitcpio: a MODULES string and a last line without a newline still read as mkinitcpio reads them" \
    '[[ $rc == 0 && "$(modules_of "$mk" "$own")" == "vfio_pci vfio vfio_iommu_type1 amdgpu nvidia" && "$(hooks_of "$mk" "$own")" == "base udev" ]]'

endeavouros
echo 'MODULES=(nvidia)' >"$mk.d/nvidia.conf"
iommu
is "mkinitcpio: a drop-in read earlier may set MODULES, the VFIO modules go in front of it" \
    '[[ $rc == 0 && "$(modules_of "$mk" "$mk.d/nvidia.conf" "$own")" == "vfio_pci vfio vfio_iommu_type1 nvidia" ]]'
echo 'MODULES=(nvidia)' >"$mk.d/zz-nvidia.conf"; rm "$own"; fresh_grub; keep
iommu
is "mkinitcpio: a drop-in read later that sets MODULES again is named before anything is written" \
    '[[ $rc != 0 ]] && said "zz-nvidia.conf" && said "MODULES\+=" && untouched'
echo 'MODULES+=(nvidia)' >"$mk.d/zz-nvidia.conf"; rm "$mk.d/nvidia.conf"
iommu
is "... MODULES+=(...) there keeps them" '[[ $rc == 0 && "$(modules_of "$mk" "$own" "$mk.d/zz-nvidia.conf")" == "vfio_pci vfio vfio_iommu_type1 nvidia" ]]'

endeavouros
printf '\n%s\n%s\n' '# StealthVM — VFIO 모듈을 다른 드라이버보다 먼저 적재' 'MODULES=(vfio_pci vfio vfio_iommu_type1 "${MODULES[@]}")' >>"$mk"
cp "$mk" "$S/mk.orig"
iommu
is "mkinitcpio: a main file that an earlier version edited is left as it is" '[[ $rc == 0 && -f "$own" ]] && cmp -s "$mk" "$S/mk.orig"'
endeavouros; rm -r "$mk.d"
iommu
is "mkinitcpio: a missing drop-in directory is created" '[[ $rc == 0 && -d "$mk.d" && ! -L "$mk.d" && -f "$own" ]]'

# ── preset 이 drop-in 을 끄면 (ALL_config) ─────────────────
endeavouros; old_preset
iommu
is "mkinitcpio: with a preset that passes the main file with -c, the module edits it, keeps a verified backup and says why" \
    '[[ $rc == 0 && ! -e "$own" && "$(modules_of "$mk")" == "vfio_pci vfio vfio_iommu_type1" ]] && cmp -s "$S/mk.orig" "$mk".stealthvm.bak.* && said "ALL_config" && logged "^mkinitcpio -P"'
cp "$mk" "$S/mk.edited"
iommu
is "... a rerun does not edit it again" '[[ $rc == 0 && $(compgen -G "$mk.stealthvm.bak.*" | wc -l) == 1 ]] && cmp -s "$mk" "$S/mk.edited"'
endeavouros; echo "default_config='$H/etc/mkinitcpio-custom.conf'" >>"$presets/linux.preset"; cp "$mk" "$H/etc/mkinitcpio-custom.conf"; keep
iommu
is "mkinitcpio: a preset that reads another file with -c is refused before anything is written" \
    '[[ $rc != 0 ]] && said "mkinitcpio-custom.conf" && untouched'
endeavouros; rm "$presets/linux.preset"; keep
iommu
is "mkinitcpio: without a preset nothing is written" '[[ $rc != 0 ]] && said "preset 이 없음" && untouched'
endeavouros; printf '%s\n' "PRESETS=('default')" "default_image='/boot/initramfs-linux.img'" >"$presets/linux.preset"; keep
iommu
is "mkinitcpio: a preset without a kernel builds nothing, so nothing is written" '[[ $rc != 0 ]] && said "만들 이미지가 없음" && untouched'

# ── 실패하면 되돌린다 (lib/file-txn.sh) ─────────────────────
endeavouros; stub mkinitcpio 'exit 1'
iommu
is "mkinitcpio: when the build fails the new drop-in is removed again" \
    '[[ $rc != 0 && ! -e "$own" ]] && cmp -s "$mk" "$S/mk.orig" && said "이전 파일로 복원했습니다" && ! compgen -G "$txns/02-iommu-vfio.txn.*" >/dev/null'
printf '%s\n' '# older text' 'MODULES=(vfio_pci vfio vfio_iommu_type1 "${MODULES[@]}")' >"$own"; cp "$own" "$S/own"
iommu
is "... a drop-in of an earlier run is put back as it was" '[[ $rc != 0 ]] && cmp -s "$own" "$S/own" && said "이전 파일로 복원했습니다"'
endeavouros; old_preset; stub mkinitcpio 'exit 1'
iommu
is "... and so is the main file that the preset made the module edit" '[[ $rc != 0 ]] && cmp -s "$mk" "$S/mk.orig"'
endeavouros; mkdir -p "$H/lib/modules/6.18.2-arch1-1/kernel"; echo linux >"$H/lib/modules/6.18.2-arch1-1/pkgbase"
: >"$H/boot/initramfs-linux.img"
stub lsinitcpio 'echo usr/lib/modules/6.18.2-arch1-1/kernel/drivers/net/dummy.ko'
iommu
is "mkinitcpio: an initramfs without vfio-pci fails the module and the drop-in is removed" \
    '[[ $rc != 0 && ! -e "$own" ]] && cmp -s "$mk" "$S/mk.orig" && said "initramfs-linux.img" && said "이전 파일로 복원했습니다" && logged "^lsinitcpio "'
stub lsinitcpio 'echo usr/lib/modules/6.18.2-arch1-1/kernel/drivers/vfio/pci/vfio-pci.ko.zst'
iommu
is "... with vfio-pci in it the change stays" '[[ $rc == 0 && -f "$own" ]] && said "OK.*initramfs 확인"'
finish
fi

if in_section links; then
# ── (b) 배포판·관리 도구가 만든 정상 링크: 따라가서 읽고, 링크는 건드리지 않는다 ──
endeavouros; mv "$mk" "$factory/mkinitcpio.conf"; link "$factory/mkinitcpio.conf" "$mk"
iommu
is "a main file that is an absolute link to a root-owned file is read, and the link is left alone" \
    '[[ $rc == 0 && -L "$mk" && "$(readlink "$mk")" == "$factory/mkinitcpio.conf" && "$(modules_of "$mk" "$own")" == "vfio_pci vfio vfio_iommu_type1" ]] &&
     cmp -s "$factory/mkinitcpio.conf" "$S/mk.orig" && logged "^mkinitcpio -P" && ! said "일반 파일이 아님"'
endeavouros; mv "$mk" "$factory/mkinitcpio.conf"; link ../usr/share/factory/etc/mkinitcpio.conf "$mk"
iommu
is "... so is a relative link" '[[ $rc == 0 && -L "$mk" && -f "$own" ]] && cmp -s "$factory/mkinitcpio.conf" "$S/mk.orig"'
endeavouros; mkdir -p "$H/usr/share/factory/mkinitcpio.conf.d"
echo 'MODULES+=(nvidia)' >"$H/usr/share/factory/mkinitcpio.conf.d/zz-nvidia.conf"
link "$H/usr/share/factory/mkinitcpio.conf.d/zz-nvidia.conf" "$mk.d/zz-nvidia.conf"
iommu
is "a drop-in that links to a root-owned file is read as mkinitcpio reads it" \
    '[[ $rc == 0 && "$(modules_of "$mk" "$own" "$mk.d/zz-nvidia.conf")" == "vfio_pci vfio vfio_iommu_type1 nvidia" ]]'
echo 'MODULES=(nvidia)' >"$H/usr/share/factory/mkinitcpio.conf.d/zz-nvidia.conf"; rm "$own"; fresh_grub; keep
iommu
is "... and its MODULES=(...) is noticed through the link" '[[ $rc != 0 ]] && said "zz-nvidia.conf" && untouched'

# ── (c) 믿을 수 없는 대상: 아무것도 바꾸기 전에(GRUB 포함) 거부한다 ──
refused() { [[ $rc != 0 && $rc != 3 ]] && said "$1" && untouched; }
endeavouros; mkdir -p "$S/outside"; mv "$mk" "$S/outside/mkinitcpio.conf"; link "$S/outside/mkinitcpio.conf" "$mk"; keep
iommu
is "a link that leaves the host root is refused" 'refused "host 루트 밖을 가리키는 링크"'
endeavouros; rm "$mk"; link ../../mkinitcpio.conf "$mk"; keep
iommu
is "a relative link that climbs above the host root is refused" 'refused "host 루트 위"'
endeavouros; mkdir -p "$H/home/user"; mv "$mk" "$H/home/user/mkinitcpio.conf"; link "$H/home/user/mkinitcpio.conf" "$mk"
fake_stat "$H/home/user" "$other_uid" 755; keep
iommu
is "a link into the directory of an ordinary user is refused" 'refused "uid $other_uid"'
endeavouros; fake_stat "$mk" 0 664; keep
iommu
is "a main file that its group can write is refused" 'refused "권한 664"'
endeavouros; mkdir -p "$H/tmp"; mv "$mk" "$H/tmp/mkinitcpio.conf"; link "$H/tmp/mkinitcpio.conf" "$mk"; fake_stat "$H/tmp" 0 1777; keep
iommu
is "a link into a world-writable directory is refused, sticky bit or not" 'refused "권한 1777"'
endeavouros; rm "$mk"; link "$factory/missing.conf" "$mk"; keep
iommu
is "a broken link is refused" 'refused "깨진 링크"'
endeavouros; rm "$mk"; link "$H/etc/mkinitcpio-loop.conf" "$mk"; link "$mk" "$H/etc/mkinitcpio-loop.conf"; keep
iommu
is "a link loop is refused" 'refused "8단계"'
endeavouros; rm "$mk"; mkdir "$mk"; keep
iommu
is "a directory in place of the main file is refused" 'refused "디렉터리임"'
endeavouros; rm "$mk"; keep
iommu
is "a missing main file while mkinitcpio is installed is refused, with how to restore it" 'refused "pacman -S mkinitcpio"'
endeavouros; mv "$mk.d" "$H/etc/mkinitcpio-dropins"; link mkinitcpio-dropins "$mk.d"; keep
iommu
is "a drop-in directory that is a link is refused, mkinitcpio would not look inside" 'refused "drop-in 디렉터리가 심볼릭 링크"'
endeavouros; fake_stat "$mk.d" 0 777; keep
iommu
is "a drop-in directory that anyone can write is refused" 'refused "권한 777"'
endeavouros; echo 'MODULES=(x)' >"$factory/vfio.conf"; cp "$factory/vfio.conf" "$S/target"; link "$factory/vfio.conf" "$own"; keep
iommu
is "a link in place of the drop-in of the module is not followed" 'refused "심볼릭 링크가 있어 따라가지 않음" && cmp -s "$factory/vfio.conf" "$S/target"'
endeavouros; echo 'MODULES+=(x)' >"$mk.d/50-user.conf"; fake_stat "$mk.d/50-user.conf" "$other_uid" 644; keep
iommu
is "a drop-in owned by another user is refused" 'refused "50-user.conf"'
endeavouros; fake_stat "$presets/linux.preset" "$other_uid" 644; keep
iommu
is "a preset owned by another user is refused" 'refused "linux.preset"'
endeavouros; old_preset; mv "$mk" "$factory/mkinitcpio.conf"; link "$factory/mkinitcpio.conf" "$mk"; keep
iommu
is "a main file to be edited because of the preset is not written through a link" 'refused "ALL_config" && [[ -L "$mk" ]]'
finish
fi

if in_section endeavouros; then
# ── EndeavourOS 기본: dracut 과 eos-dracut(dracut-rebuild), mkinitcpio 없음 ──
kernel="$H/lib/modules/6.18.2-arch1-1"
dracut_host() {
    endeavouros
    unstub mkinitcpio; rm -rf -- "$mk" "$mk".* "$presets"
    stub dracut; stub dracut-rebuild; mkdir -p "$H/etc/dracut.conf.d" "$kernel/kernel"
    echo linux >"$kernel/pkgbase"; : >"$H/boot/initramfs-linux.img"
    stub lsinitrd "echo usr/lib/modules/${kernel##*/}/kernel/drivers/vfio/pci/vfio-pci.ko.zst"
}
dracut_host
iommu
is "EndeavourOS with dracut needs no /etc/mkinitcpio.conf: the modules go into a dracut drop-in" \
    '[[ $rc == 0 && ! -e "$mk" ]] && grep -qx "force_drivers+=\" vfio vfio_iommu_type1 vfio_pci \"" "$dracut_own" && ! said "mkinitcpio 설정이 일반 파일이 아님"'
is "... dracut-rebuild rebuilds the images and mkinitcpio is not called" 'logged "^dracut-rebuild" && ! logged "^mkinitcpio"'
is "... the image is checked with lsinitrd and the change is committed" \
    'logged "^lsinitrd .*initramfs-linux.img" && said "OK.*initramfs 확인" && ! compgen -G "$txns/02-iommu-vfio.txn.*" >/dev/null'
cp "$dracut_own" "$S/dracut"
iommu
is "... a rerun rebuilds without rewriting the drop-in" '[[ $rc == 0 ]] && cmp -s "$dracut_own" "$S/dracut" && said "변경 없음" && logged "^dracut-rebuild"'
dracut_host; stub dracut-rebuild 'exit 1'
iommu
is "... a failed dracut-rebuild removes the new drop-in again" '[[ $rc != 0 && ! -e "$dracut_own" ]] && said "이전 파일로 복원했습니다"'
dracut_host; stub lsinitrd 'echo usr/lib/modules/x/kernel/drivers/net/dummy.ko'
iommu
is "... so does an initramfs without vfio-pci" '[[ $rc != 0 && ! -e "$dracut_own" ]] && said "initramfs 에 vfio-pci 가 없음"'
dracut_host; mkdir -p "$H/usr/share"; echo x >"$H/usr/share/dracut.conf"; link "$H/usr/share/dracut.conf" "$dracut_own"; keep
iommu
is "... a link in place of the dracut drop-in is refused before anything is written" '[[ $rc != 0 ]] && said "심볼릭 링크가 있어 따라가지 않음" && untouched'
dracut_host; unstub dracut-rebuild; keep
iommu
is "dracut without dracut-rebuild and without mkinitcpio is refused before anything is written" '[[ $rc != 0 ]] && said "dracut-rebuild" && untouched'
dracut_host; unstub dracut dracut-rebuild; keep
iommu
is "without any initramfs generator nothing is written" '[[ $rc != 0 ]] && said "initramfs 생성기를 찾지 못함" && untouched'

# ── 둘 다 설치된 host ───────────────────────────────────────
endeavouros; stub dracut; stub dracut-rebuild
iommu
is "with mkinitcpio and dracut both installed, both get the modules" '[[ $rc == 0 && -f "$own" && -f "$dracut_own" ]]'
is "... and they rebuild in the order of their pacman hooks, mkinitcpio last" \
    '[[ "$(grep -oE "^(dracut-rebuild|mkinitcpio -P)" "$S/log" | tr "\n" " ")" == "dracut-rebuild mkinitcpio -P " ]]'
endeavouros; stub dracut; stub dracut-rebuild; rm "$mk"
iommu
is "... a leftover mkinitcpio without its main file is skipped while dracut is in use" \
    '[[ $rc == 0 && -f "$dracut_own" && ! -e "$own" ]] && said "건너뜁니다" && ! logged "^mkinitcpio"'
finish
fi
