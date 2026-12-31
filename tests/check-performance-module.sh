#!/usr/bin/env bash
# M-11..M-15/D-01/L-03: 모듈 05 를 사본에서 실행해 순서, 재실행, 되돌리기를 확인한다.
# IRQ 기록·복원의 세부는 check-host-write-safety.sh 가 맡는다.
source "$(dirname "$0")/sandbox.sh"
sections runtime boot host
install_copy lib/common.sh lib/identity.sh lib/resource-checks.sh modules/05-performance.sh

grub="$H/etc/default/grub" qemu="$H/etc/libvirt/qemu.conf" slice="$H/etc/systemd/system/stealthvm.slice"
gov="$H/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor"
mkdir -p "$H/etc/libvirt" "$H/etc/systemd/system" "$H/sys/devices/system/cpu" "${gov%/*}" "$H/dev/hugepages" \
    "$H/proc/irq" "$H/sys/kernel/irq" "$H/proc/sys/kernel/random"
echo 0-19 >"$H/sys/devices/system/cpu/online"
echo boot-1 >"$H/proc/sys/kernel/random/boot_id"
stub update-grub
stub lscpu
stub mountpoint
stub virsh 'case "$1" in
    domstate) cat "$S/domstate" 2>/dev/null ;;
    emulatorpin) printf "emulator: CPU Affinity\n----------------------------------\n       *: %s\n\n" "$(<"$S/pin")" ;;
esac'
# slice-state 가 비어 있으면 버스에 연결하지 못한 systemctl 이다. 상태를 출력하지 않고 실패한다.
echo inactive >"$S/slice-state"
stub systemctl 'if [[ "$1" == is-active ]]; then
    if [[ ! -s "$S/slice-state" ]]; then echo "Failed to connect to bus" >&2; exit 1; fi
    cat "$S/slice-state"; grep -qx active "$S/slice-state"; exit
fi
if [[ "$1" == restart && -e "$S/restart-fails" ]]; then rm "$S/restart-fails"; exit 1; fi'
pages() {   # 인자: 크기(kB) 여유 페이지 수
    mkdir -p "$H/sys/kernel/mm/hugepages/hugepages-$1kB"
    echo "$2" >"$H/sys/kernel/mm/hugepages/hugepages-$1kB/free_hugepages"
    echo 0 >"$H/sys/kernel/mm/hugepages/hugepages-$1kB/resv_hugepages"
}
fresh_grub() { printf '%s\n' '# admin comment' 'GRUB_CMDLINE_LINUX_DEFAULT="quiet"' 'GRUB_CMDLINE_LINUX="rd.luks=1"' >"$grub"; }
config() {
    printf '%s\n' VM_NAME=vm VM_RAM=16 VM_VCPUS=16 GUEST_CPUS=4-19 HOST_CPUS=0-3 HUGEPAGE_SIZE=1G HUGEPAGE_COUNT=16 \
        ISOLATE_CPUS=true "$@" >"$R/stealthvm.conf"
}
cmdline() { sed -n 's/^GRUB_CMDLINE_LINUX="\(.*\)"$/\1/p' "$grub"; }
fresh_grub
echo 'user = "root"' >"$qemu"
pages 1048576 16

if in_section runtime; then
# ── 기본 설정과 재실행 (M-14) ────────────────────────────────
config
cp "$grub" "$S/grub.orig"; cp "$qemu" "$S/qemu.orig"
run modules/05-performance.sh
is "the default run succeeds and leaves GRUB alone" '[[ $rc == 0 ]] && cmp -s "$grub" "$S/grub.orig"'
is "qemu.conf gets one line and a verified backup" \
    '[[ $(grep -c "^hugetlbfs_mount" "$qemu") == 1 ]] && cmp -s "$S/qemu.orig" "$H"/etc/libvirt/qemu.conf.stealthvm.bak.*'
is "libvirtd is restarted once" '[[ $(grep -c "^systemctl restart libvirtd" "$S/log") == 1 ]]'
run modules/05-performance.sh
is "a rerun changes nothing and does not restart libvirtd" \
    '[[ $rc == 0 && $(grep -c "^hugetlbfs_mount" "$qemu") == 1 ]] && ! logged "systemctl restart"'

printf 'user = "root"' >"$qemu"   # 마지막 줄바꿈이 없는 파일
cp "$qemu" "$S/qemu.orig"; rm -f "$H"/etc/libvirt/*.bak.*
: >"$S/restart-fails"
run modules/05-performance.sh
is "qemu.conf is restored if libvirtd does not come back" '[[ $rc != 0 ]] && cmp -s "$qemu" "$S/qemu.orig"'
run modules/05-performance.sh
is "a last line without a newline stays intact" '[[ $rc == 0 ]] && grep -qx "user = \"root\"" "$qemu"'

# 일반 권한으로는 내용을 읽을 수 없는 qemu.conf: 모듈은 빈 $S/view 를 보고 sudo 만 실제 파일을 연다.
mkdir "$S/view"; : >"$S/view/qemu.conf"
echo 'hugetlbfs_mount = "/dev/hugepages"' >"$qemu"
cp "$R/modules/05-performance.sh" "$S/module05"
sed -i "s#$H/etc/libvirt#$S/view#g" "$R/modules/05-performance.sh"
stub sudo 'args=(); for arg in "$@"; do args+=("${arg//$S\/view/$H/etc/libvirt}"); done
if [[ "$*" == "tee -a "* ]]; then exec tee -a "${args[2]}"; fi
exec "${args[@]}"'
run modules/05-performance.sh
is "a qemu.conf that only root can read is not appended to again" \
    '[[ $rc == 0 && $(grep -c "^hugetlbfs_mount" "$qemu") == 1 ]] && ! logged "systemctl restart"'
finish
fi

if in_section boot; then
# ── 부팅 설정이 hugepage 확인보다 먼저 (M-12) ────────────────
fresh_grub
pages 2048 0
config HUGEPAGE_SIZE=2M HUGEPAGE_COUNT=8192 KERNEL_CMDLINE_PATCH=true
run modules/05-performance.sh
is "without reserved pages the run fails, but the boot configuration is already written" \
    '[[ $rc != 0 && " $(cmdline) " == *" hugepagesz=2M hugepages=8192 default_hugepagesz=2M "* ]]'
is "the message says what to do" 'said "HUGEPAGE_COUNT=8192"'
is "libvirt is not touched before that check" '! logged "systemctl restart"'
fresh_grub
run modules/05-performance.sh boot
is "the boot action needs no reserved pages" '[[ $rc == 0 && "$(cmdline)" == "rd.luks=1 "*hugepages=8192* ]]'
config HUGEPAGE_SIZE=2M HUGEPAGE_COUNT=16 KERNEL_CMDLINE_PATCH=true
cp "$grub" "$S/grub.orig"
run modules/05-performance.sh boot
is "a HUGEPAGE_COUNT too small for VM_RAM is refused" '[[ $rc != 0 ]] && cmp -s "$grub" "$S/grub.orig"'

# ── GRUB 소유권 (M-13, D-01) ─────────────────────────────────
fresh_grub
config KERNEL_CMDLINE_PATCH=true KERNEL_CMDLINE_EXTRA='"mitigations=auto audit=0"'
run modules/05-performance.sh boot
is "the knob adds its parameters after the administrator's" \
    '[[ $rc == 0 && "$(cmdline)" == "rd.luks=1 tsc=reliable clocksource=tsc nowatchdog kvm.tdp_mmu=Y isolcpus=4-19 "*" mitigations=auto audit=0" ]]'
is "the file still parses and the bootloader is regenerated" 'bash -n "$grub" && logged "^update-grub"'
run modules/05-performance.sh boot
is "a rerun does not regenerate" '[[ $rc == 0 ]] && ! logged "^update-grub"'
config KERNEL_CMDLINE_PATCH=true ISOLATE_CPUS=false
run modules/05-performance.sh boot
is "ISOLATE_CPUS=false removes the isolation parameters" \
    '[[ $rc == 0 && "$(cmdline)" == *tsc=reliable* && "$(cmdline)" != *isolcpus* && "$(cmdline)" != *audit=0* ]]'
config
run modules/05-performance.sh boot
is "turning the knob off restores the administrator's command line" '[[ $rc == 0 && "$(cmdline)" == "rd.luks=1" ]]'
is "... and leaves no marker" '! grep -q stealthvm-managed "$grub"'
fresh_grub
cat >>"$grub" <<'OLD'
# >>> stealthvm cmdline (D4) >>>
GRUB_CMDLINE_LINUX_DEFAULT="${GRUB_CMDLINE_LINUX_DEFAULT:-} tsc=reliable isolcpus=4-19"
# <<< stealthvm cmdline (D4) <<<
OLD
echo 'quiet rd.luks=1 tsc=reliable' >"$H/proc/cmdline"
run modules/05-performance.sh boot
is "the block of older versions is removed when the knob is off" '[[ $rc == 0 ]] && ! grep -q "(D4)\|^[^#].*tsc=reliable" "$grub"'
is "... and what the running kernel still has of it is recorded for the reboot check" \
    '[[ "$(sed -n "s/^# stealthvm-removed boot-1: //p" "$grub")" == tsc=reliable ]]'
printf '%s\n' 'GRUB_CMDLINE_LINUX="isolcpus=2-3"' >"$grub"; cp "$grub" "$S/grub.orig"
config KERNEL_CMDLINE_PATCH=true
run modules/05-performance.sh boot
is "a conflicting parameter of the administrator stops the module unchanged" \
    '[[ $rc != 0 ]] && cmp -s "$grub" "$S/grub.orig" && said "isolcpus=2-3"'
finish
fi

if in_section host; then
# ── 거버너 (L-03) ────────────────────────────────────────────
echo powersave >"$gov"
config STEALTHVM_PERF_HOST_TUNING=true
echo 'hugetlbfs_mount = "/dev/hugepages"' >"$qemu"
run modules/05-performance.sh runtime
is "the governor is changed, checked and backed up" \
    '[[ $rc == 0 && "$(<"$gov")" == performance ]] && grep -q powersave "$H/opt/stealthvm/perf-restore/cpu-governor.bak" && said "OK.*performance"'
echo powersave >"$gov"
stub cpupower 'echo performance >"$H/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor"'
run modules/05-performance.sh runtime
is "cpupower is used if it is installed" '[[ $rc == 0 && "$(<"$gov")" == performance ]] && logged "^cpupower frequency-set -g performance"'
echo powersave >"$gov"
config
run modules/05-performance.sh runtime
is "without the opt-in the governor stays, with cpupower too" '[[ $rc == 0 && "$(<"$gov")" == powersave ]] && ! logged "^cpupower"'
unstub cpupower
config STEALTHVM_PERF_HOST_TUNING=true
stub tee 'if [[ "$*" == *scaling_governor* ]]; then exit 1; fi
exec '"$(type -P tee)"' "$@"'
run modules/05-performance.sh runtime
is "a refused governor change is not reported as done" '[[ $rc == 0 ]] && said "WARN.*scaling_governor" && ! said "OK.*performance"'
unstub tee
rm -rf "${H:?}/opt/stealthvm/perf-restore"; : >"$H/opt/stealthvm/perf-restore"
run modules/05-performance.sh runtime
is "without a backup the governor is not changed" '[[ $rc != 0 && "$(<"$gov")" == powersave ]]'
rm -f "$H/opt/stealthvm/perf-restore"

# ── 쓰이지 않는 슬라이스 (M-15) ──────────────────────────────
config
run modules/05-performance.sh
is "no slice is created" '[[ $rc == 0 && ! -e "$slice" ]]'
old_slice() { printf '%s\n' '[Unit]' 'Description=StealthVM CPU Isolation Slice' 'Before=slices.target' '' '[Slice]' 'AllowedCPUs=4-19' 'AllowedMemoryNodes=0' "$@" >"$slice"; }
old_slice
run modules/05-performance.sh boot
is "the slice of older versions is removed" '[[ $rc == 0 && ! -e "$slice" ]] && logged "systemctl daemon-reload"'
old_slice MemoryMax=8G
run modules/05-performance.sh boot
is "an edited slice is kept" '[[ $rc == 0 && -e "$slice" ]]'
for state in active ''; do   # M6: 확인하지 못한 것은 inactive 가 아니다
    old_slice; echo -n "$state" >"$S/slice-state"
    run modules/05-performance.sh boot
    is "a slice whose state is '${state:-unknown, the bus does not answer}' is kept" \
        '[[ $rc == 0 && -e "$slice" ]] && ! logged "daemon-reload" && said "WARN.*stealthvm.slice"'
done
echo inactive >"$S/slice-state"
for edit in AllowedCPUs=4-19/AllowedCPUs=4-11 AllowedMemoryNodes=0/AllowedMemoryNodes=1; do
    old_slice; sed -i "s/^${edit%/*}\$/${edit#*/}/" "$slice"
    run modules/05-performance.sh boot
    is "a slice with ${edit#*/} was not written by the tool for this configuration and is kept" \
        '[[ $rc == 0 ]] && grep -qx "${edit#*/}" "$slice" && said "WARN.*남겨 둠"'
done
rm -f "$slice"

# ── 핀 점검은 실행 중인 VM 에서도 된다 (M-12) ────────────────
run modules/05-performance.sh verify
is "verify says when no VM is running" '[[ $rc == 2 ]]'
echo running >"$S/domstate"; echo 0-1,2-3 >"$S/pin"
run modules/05-performance.sh verify
is "verify accepts the same CPU set in another notation" '[[ $rc == 0 ]]'
echo 0-7 >"$S/pin"
run modules/05-performance.sh verify
is "verify fails on another CPU set" '[[ $rc == 1 ]]'
echo 0-3 >"$S/pin"; pages 1048576 0
run modules/05-performance.sh
is "a running VM that holds the pages does not fail the module" '[[ $rc == 0 ]] && ! logged "systemctl restart"'
run modules/05-performance.sh sideways
is "an unknown action is refused" '[[ $rc != 0 ]]'
finish
fi
