#!/usr/bin/env bash
# R23-04/05/22/31. 실제 모듈에서 사전 검사와 트랜잭션만 추출해 대역으로 실행한다.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d "${TMPDIR:-/tmp}/host-safety.XXXXXX")"
trap 'rm -rf -- "$work"' EXIT
fail() { echo "FAIL: $*" >&2; if [[ -f "$work/log" ]]; then tail -12 "$work/log" >&2; fi; exit 1; }
refused() { if ( "$@" ) >"$work/log" 2>&1; then fail "$* unexpectedly succeeded"; fi; }
py="$(type -P python3 || true)"
if [[ -z "$py" || "$py" == */WindowsApps/* ]]; then py="$(type -P python)"; fi
python3() { "$py" "$@" | tr -d '\r'; }

# 02의 마지막 부팅 설정 호출까지만 실행 가능하게 만든다.
SCRIPT_DIR="$work"
mkdir "$work/lib"
tr -d '\r' <lib/resource-checks.sh | sed 's|/sys/devices/system/cpu/online|"$work/online"|g' >"$work/lib/resource-checks.sh"
echo 0-19 >"$work/online"
tr -d '\r' <lib/common.sh | sed 's|local grub=/etc/default/grub |local grub="$work/grub" |' >"$work/common.sh"
# Windows 파일명에서는 콜론을 사용할 수 없어 대역 디렉터리 이름만 변환한다.
tr -d '\r' <modules/02-iommu-vfio.sh | sed -n '/^check_vfio_devices()/,/^    apply_grub_params /p' \
    | sed 's|/sys/bus/pci/devices|"$work/pci"|g; s|/proc/cpuinfo|"$work/cpuinfo"|g
           s|pci = root / addr$|pci = root / addr.replace(":", "_")|; s|{p.name for p in|{p.name.replace("_", ":") for p in|' >"$work/preflight.sh"
echo '}' >>"$work/preflight.sh"
grep -qF 'local grub="$work/grub"' "$work/common.sh" || fail "fixture did not redirect GRUB"
grep -qF 'python3 -I - "$work/pci"' "$work/preflight.sh" || fail "fixture did not redirect PCI"
source "$work/common.sh"
source "$work/preflight.sh"
require_root() { :; }
detect_distro() { DISTRO=debian; }
detect_cpu() { CPU_TYPE=intel; }
flock() { [[ "$*" == "-n 9" ]]; }
update-grub() {
    echo attempt >>"$work/updates"
    if [[ -e "$work/update-fail" ]]; then rm "$work/update-fail"; return 1; fi
}
cp() {
    if [[ "${!#}" == "$work/grub.stealthvm.bak."* ]]; then
        if [[ -e "$work/backup-fail" ]]; then return 1; fi
        if [[ -e "$work/concurrent" ]]; then echo '# admin' >>"$work/grub"; fi
    fi
    command cp "$@"
}
sudo() { fail "unexpected sudo"; }
refused bind_vfio '0000:01:00.0'
grep -q 'bind_vfio' "$work/log" || fail "legacy binding did not explicitly refuse"
printf '%s\n' '# iommu=pt' "GRUB_CMDLINE_LINUX='quiet'" >"$work/original"
cp "$work/original" "$work/grub"
GPU_PCI=01:00.0 GPU_VENDOR_ID=1234 GPU_DEVICE_ID= GPU_AUDIO_PCI= GPU_AUDIO_DEVICE_ID=
NVME_PCI= NIC_PCI= USB_PCI= ISOLATE_CPUS=false HUGEPAGE_SIZE=2M
unset STEALTHVM_GRUB_KEY
refused main
GPU_DEVICE_ID=5678
for addr in 0000_01_00.0 0000_02_00.0; do
    dev="$work/pci/$addr"
    mkdir -p "$dev/iommu_group/devices/$addr"
    echo 0x1234 >"$dev/vendor"; echo 0x5678 >"$dev/device"; echo 1 >"$dev/boot_vga"
done
refused main
gpu="$work/pci/0000_01_00.0"
echo 0 >"$gpu/boot_vga"
mkdir "$gpu/iommu_group/devices/0000_02_00.0"
refused main
rmdir "$gpu/iommu_group/devices/0000_02_00.0"
GPU_AUDIO_DEVICE_ID=6666 refused main
GPU_DEVICE_ID=abcd refused main
NVME_PCI=0000:01:00.0 refused main
ISOLATE_CPUS=true GUEST_CPUS=0-15 HOST_CPUS=0-3 VM_VCPUS=16 refused main
HUGEPAGE_SIZE=4M refused main
echo no-support >"$work/cpuinfo"
HUGEPAGE_SIZE=1G refused main
echo pdpe1gb >"$work/cpuinfo"
HUGEPAGE_SIZE=1G HUGEPAGE_COUNT=8 VM_RAM=16 refused main
DISTRO=debian refused apply_grub_params intel_iommu=on 'iommu=pt bad'
touch "$work/backup-fail"
refused main
rm "$work/backup-fail"
cmp "$work/original" "$work/grub"
[[ ! -e "$work/updates" ]] && ! compgen -G "$work/grub.stealthvm.bak.*" >/dev/null || fail "preflight wrote GRUB"
touch "$work/concurrent"
refused main
grep -qxF '# admin' "$work/grub"
rm "$work/concurrent"
cp "$work/original" "$work/grub"
echo 'GRUB_CMDLINE_LINUX_DEFAULT="vfio-pci.ids=1234:5678"' >>"$work/grub"
refused main
grep -qF 'vfio-pci.ids=1234:5678' "$work/grub"
cp "$work/original" "$work/grub"
touch "$work/update-fail"
refused main
cmp "$work/original" "$work/grub"
[[ "$(wc -l <"$work/updates")" == 2 ]] || fail "expected update and rollback regeneration"
main
main
[[ "$(wc -l <"$work/updates")" == 3 ]] || fail "rerun must be idempotent"
grep -qxF "GRUB_CMDLINE_LINUX='quiet intel_iommu=on iommu=pt'" "$work/grub"
for bak in "$work"/grub.stealthvm.bak.*; do cmp "$work/original" "$bak"; done
if grep -qF 'vfio-pci.ids=' "$work/grub"; then fail "global ID binding"; fi
ISOLATE_CPUS=true GUEST_CPUS=4-19 HOST_CPUS=0-3 VM_VCPUS=16 HUGEPAGE_SIZE=1G HUGEPAGE_COUNT=16 VM_RAM=16 main
grep -qF 'isolcpus=4-19 nohz_full=4-19 rcu_nocbs=4-19 hugepagesz=1G hugepages=16 default_hugepagesz=1G' "$work/grub"
echo "ok: GPU/PCI, CPU and hugepage preflight, GRUB rollback, unique backup and idempotence"

# 수동 훅은 이벤트 기록 외의 작업을 하지 않는다.
if grep -Eq 'cpupower|smp_affinity|pkill|pgrep|start-swtpm|systemd-run' templates/hooks/qemu; then
    fail "manual hook mutates host state"
fi
tr -d '\r' <modules/05-performance.sh | sed -n '/^cpuset_to_affinity_mask()/,/^}/p; /^setup_irq_affinity()/,/^}/p' >"$work/irq.sh"
source "$work/irq.sh"
STEALTHVM_PREFIX="$work" HOST_CPUS=0-1 STEALTHVM_PERF_HOST_TUNING=false
setup_irq_affinity
echo "ok: manual hook and default IRQ policy"
STEALTHVM_PERF_HOST_TUNING=true
echo boot-A >"$work/boot"
for n in 7 8; do
    mkdir -p "$work/proc/$n" "$work/dev/$n"
    echo 0000000f >"$work/proc/$n/smp_affinity"
    for attr in chip_name hwirq actions; do echo "$attr-$n" >"$work/dev/$n/$attr"; done
done
sudo() {
    [[ "$1" == python3 && "$2" == - && "$4" == "$work/perf-restore" && "$5" == /proc/irq ]] || fail "unexpected sudo"
    # Python의 경로를 대역으로 고정한 후 쓰기 실패와 IRQ 번호 재사용을 주입한다.
    cat >"$work/irq.py" <<'PY'
from pathlib import Path
import os, sys
fault = os.environ.get("FAULT")
write_text, fsync = Path.write_text, os.fsync
def inject_write(path, data, *args, **kwargs):
    if fault in ("write", "restore") and path.parent.name == "8":
        raise OSError("IRQ read-only")
    if fault == "refuse" and path.parent.name == "8":
        raise OSError(5, "Input/output error")
    if fault == "restore" and data.strip() == "0000000f":
        raise OSError("rollback denied")
    return write_text(path, data, *args, **kwargs)
def inject_sync(fd):
    fsync(fd)
    if fault == "reuse":
        (Path(sys.argv[4]) / "8/actions").write_text("replacement")
    if fault == "disk":
        raise OSError("disk full")
Path.write_text, os.fsync = inject_write, inject_sync
PY
    cat >>"$work/irq.py"
    python3 "$work/irq.py" "$3" "$4" "$work/proc" "$work/dev" "$work/boot"
}
affinity() { tr -d '\r\n' <"$work/proc/$1/smp_affinity"; }
for fault in disk reuse write; do
    FAULT="$fault" refused setup_irq_affinity
    [[ "$(affinity 7)" == 0000000f && "$(affinity 8)" == 0000000f ]] || fail "$fault lost original"
done
FAULT=restore refused setup_irq_affinity
grep -q 'IRQ 7 rollback unconfirmed' "$work/log"
echo 0000000f >"$work/proc/7/smp_affinity"
echo boot-B >"$work/boot"
echo invalid >"$work/proc/8/smp_affinity"
setup_irq_affinity
[[ "$(affinity 7)" == 00000003 && "$(affinity 8)" == invalid ]] || fail "IRQ partial update"
grep -q '"boot_id": "boot-B"' "$work/perf-restore"/irq-affinity.*.json || fail "no current boot backup"
echo "ok: IRQ snapshot failure, reuse, rollback, restore failure and invalid mask"

# M-11: 끝난 뒤의 재실행은 바꿀 것이 없어도 성공이다. 동작이 없는 IRQ 는 건너뛸 뿐이다.
backups() { compgen -G "$work/perf-restore/irq-affinity.*.json" | wc -l; }
echo 0000000f >"$work/proc/8/smp_affinity"; : >"$work/dev/8/actions"
before="$(backups)"
setup_irq_affinity 2>"$work/log" || fail "rerun with nothing to change"
grep -q 'applied=0 refused=0 skipped=1' "$work/log" || fail "rerun summary"
[[ "$(backups)" == "$before" ]] || fail "rerun without changes wrote a backup"
# 커널이 옮기지 못하게 하는 IRQ 는 기록하고 나머지를 바꾼다. 값이 그대로일 때만 그렇게 본다.
echo eth0 >"$work/dev/8/actions"; echo 0000000f >"$work/proc/7/smp_affinity"
FAULT=refuse setup_irq_affinity 2>"$work/log" || fail "an IRQ refused by the kernel"
[[ "$(affinity 7)" == 00000003 && "$(affinity 8)" == 0000000f ]] || fail "refused IRQ handling"
grep -q 'applied=1 refused=1 skipped=0' "$work/log" || fail "refused IRQ was not recorded"
echo "ok: IRQ rerun and refused IRQ"
