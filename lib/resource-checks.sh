#!/usr/bin/env bash
# 호스트 설정을 바꾸기 전에 잘못된 배치와 지원하지 않는 페이지 크기를 거부한다.
check_cpu_placement() {
    [[ -n "${GUEST_CPUS:-}" ]] || return 0
    local online
    online="$(cat /sys/devices/system/cpu/online)" || die "온라인 CPU 목록 조회 실패"
    python3 -I - "$GUEST_CPUS" "${HOST_CPUS:-}" "${VM_VCPUS:-16}" "$online" <<'PY' || die "CPU 배치 오류"
import re, sys
guest, host, count, online = sys.argv[1:]
def cpus(spec):
    result = set()
    for part in spec.split(","):
        if not re.fullmatch(r"(0|[1-9][0-9]*)(-(0|[1-9][0-9]*))?", part):
            sys.exit("invalid CPU range")
        ends = [int(v) for v in part.split("-")]
        if ends[0] > ends[-1] or ends[-1] >= 1048576:
            sys.exit("invalid CPU bounds")
        block = set(range(ends[0], ends[-1] + 1))
        if block & result:
            sys.exit("duplicate CPU")
        result.update(block)
    return result
g, h = cpus(guest), cpus(host) if host else set()
if "," in guest or len(g) != int(count) or g & h or not (g | h) <= cpus(online):
    sys.exit("GUEST_CPUS must be one online range of VM_VCPUS CPUs disjoint from HOST_CPUS")
PY
}

check_page_size() {
    case "${HUGEPAGE_SIZE:-1G}" in
        1G|2M) ;;
        *) die "HUGEPAGE_SIZE는 1G 또는 2M만 허용" ;;
    esac
}

# VM_RAM(GiB)을 담는 데 필요한 HUGEPAGE_SIZE 페이지 수를 출력한다 (D-07: 02·05 공용).
hugepages_needed() {
    local ram="${VM_RAM:-16}"
    check_page_size
    [[ "$ram" =~ ^[1-9][0-9]{0,6}$ ]] || die "잘못된 VM_RAM: $ram"
    if [[ "${HUGEPAGE_SIZE:-1G}" == 2M ]]; then ram=$((ram * 512)); fi
    printf '%s' "$ram"
}

# 부팅할 때 예약할 HUGEPAGE_COUNT 가 VM 하나를 담는지 확인한다.
check_hugepage_count() {
    local count="${HUGEPAGE_COUNT:-16}" needed
    needed="$(hugepages_needed)" || exit 1
    [[ "$count" =~ ^[1-9][0-9]{0,9}$ ]] && (( count >= needed )) ||
        die "HUGEPAGE_COUNT=$count 부족 — VM_RAM=${VM_RAM:-16}, HUGEPAGE_SIZE=${HUGEPAGE_SIZE:-1G} 이면 $needed 이상이어야 합니다"
}

# M4: 02 와 05 가 함께 요청하는 부팅 매개변수. 두 모듈이 같은 값을 넣도록 여기서만 만든다.
# 결과는 호출한 함수의 배열 params 에 더한다.
add_isolation_params() {
    [[ "${ISOLATE_CPUS:-false}" == "true" ]] || return 0
    [[ -n "${GUEST_CPUS:-}" ]] || die "CPU 격리에는 명시적인 GUEST_CPUS 필요"
    check_cpu_placement
    params+=("isolcpus=$GUEST_CPUS" "nohz_full=$GUEST_CPUS" "rcu_nocbs=$GUEST_CPUS")
}
add_hugepage_params() {
    local size="${HUGEPAGE_SIZE:-1G}"
    check_hugepage_count
    [[ "$size" != 1G ]] || grep -qw pdpe1gb /proc/cpuinfo || die "1G hugepages 미지원 — 자동 폴백 없음"
    params+=("hugepagesz=$size" "hugepages=${HUGEPAGE_COUNT:-16}" "default_hugepagesz=$size")
}

# 지금 남은 hugepage 로 VM 을 시작할 수 있는지 본다. 풀을 바꾸지 않는다.
# 인자: /sys/kernel/mm/hugepages. 0 = 충분, 1 = 부족(수량 출력), 2 = 조회 실패
hugepage_shortage() {
    local kb=1048576 needed free reserved
    needed="$(hugepages_needed)" || return 2
    if [[ "${HUGEPAGE_SIZE:-1G}" == 2M ]]; then kb=2048; fi
    free="$(cat "$1/hugepages-${kb}kB/free_hugepages" 2>/dev/null)" || return 2
    reserved="$(cat "$1/hugepages-${kb}kB/resv_hugepages" 2>/dev/null)" || return 2
    [[ "$free" =~ ^[0-9]{1,12}$ && "$reserved" =~ ^[0-9]{1,12}$ ]] || return 2
    if (( free - reserved < needed )); then
        printf 'free=%s reserved=%s need=%s' "$free" "$reserved" "$needed"
        return 1
    fi
}

# 현재 부팅·같은 설정의 24시간 이내 CPUID.15 자료만 읽고 셸 코드로 실행하지 않는다.
read_tsc_record() {
    local file="$1" boot now key value delta
    local -A fields=()
    [[ -r "$file" ]] || return 1
    boot="$(cat /proc/sys/kernel/random/boot_id)" || return 1
    now="$(date +%s)" || return 1
    while IFS='=' read -r key value || [[ -n "$key" ]]; do
        [[ -z "$key" || "$key" == '#'* ]] && continue
        [[ "$key" =~ ^[A-Z_0-9]+$ && ! -v "fields[$key]" ]] || return 1
        fields[$key]="$value"
    done <"$file"
    local hz="${fields[HOST_TSC_HZ]:-}" at="${fields[TSC_RECORDED_AT]:-}"
    local cfg="${CPUID_TSC_FREQ:-}" tol="${TSC_TOLERANCE_PPM:-10}"
    [[ -n "$boot" && "${fields[TSC_BOOT_ID]:-}" == "$boot" &&
       "${fields[TSC_SOURCE]:-}" == cpuid15 && "$at" =~ ^[1-9][0-9]{0,10}$ &&
       "$cfg" =~ ^[1-9][0-9]{0,11}$ && "${fields[TSC_CONFIG_HZ]:-}" == "$cfg" &&
       "$tol" =~ ^(0|[1-9][0-9]{0,8})$ && "${fields[TSC_LIMIT_PPM]:-}" == "$tol" &&
       "$hz" =~ ^[1-9][0-9]{0,11}$ && "${fields[ARAT_PRESENT]:-}" =~ ^[01]$ &&
       "${fields[HPET_PRESENT]:-}" =~ ^(yes|no)$ ]] || return 1
    delta=$((hz - cfg))
    (( at <= now && now - at <= 86400 && (${delta#-} * 1000000 + hz - 1) / hz <= tol )) || return 1
    HOST_TSC_HZ="$hz"
    ARAT_PRESENT="${fields[ARAT_PRESENT]}"
    HPET_PRESENT="${fields[HPET_PRESENT]}"
}

# passthrough 할 장치를 host 에서 떼어 내도 되는지 확인한다. 02 의 apply·check 와 07 의 define·start 가
# 함께 쓴다 (H2). 설정한 주소에 더해 인자로 받은 주소(07 이 시작할 정의에서 읽은 것)도 본다.
#   GPU·오디오     ID, 부팅 GPU 여부. 모델 ID 는 같은 모델의 다른 카드까지 묶으므로 주소로 확인한다
#   NVMe·NIC·USB   장치 종류. NVME_PCI 는 NVMe SSD 만 받는다 (M7). SATA 컨트롤러에는 host 의 다른
#                  디스크도 달려 있을 수 있다
#   모든 장치      host 가 쓰는 디스크나 기본 경로인지, IOMMU 그룹의 나머지도 넘기거나 vfio-pci·pci-stub 에
#                  묶어 두었는지 (PCI 브리지는 예외)
# 조회에 실패하면 거부한다. PPPoE·터널·Open vSwitch 처럼 sysfs 에 상위 인터페이스로 나타나지 않는 경로와
# 디스크를 배타적으로 열지 않는 프로그램은 찾지 못한다. STEALTHVM_HOST_ROOT 는 시험용이다.
# 0 = 통과, 3 = IOMMU 가 꺼져 있어 그룹만 확인하지 못함, 그 밖 = 거부.
check_vfio_devices() {
    sudo python3 -I - "${STEALTHVM_HOST_ROOT:-/}" "${GPU_PCI:-}" "${GPU_VENDOR_ID:-}" "${GPU_DEVICE_ID:-}" \
        "${GPU_AUDIO_PCI:-}" "${GPU_AUDIO_DEVICE_ID:-}" "${NVME_PCI:-}" "${NIC_PCI:-}" "${USB_PCI:-}" "$@" <<'PY'
from pathlib import Path
import errno, os, re, sys

fs, gpu, vendor, device, audio, audio_id, nvme, nic, usb, *extra = sys.argv[1:]
fs = Path(fs)
root = fs / "sys/bus/pci/devices"
KINDS = {"NVME_PCI": ("0x010802", "an NVMe controller"), "NIC_PCI": ("0x02", "a network controller"),
         "USB_PCI": ("0x0c03", "a USB controller")}

def bdf(addr):
    m = re.fullmatch(r"(?:([\da-f]{1,4}):)?([\da-f]{1,2}):([\da-f]{1,2})\.([0-7])", addr.lower(), re.ASCII)
    if not m or int(m[3], 16) > 31:
        sys.exit(f"invalid PCI address: {addr}")
    return f"{(m[1] or '0'):0>4}:{m[2]:0>2}:{m[3]:0>2}.{m[4]}"

def lookup(addr):
    pci = root / addr
    if not pci.is_dir():
        sys.exit(f"no such PCI device: {requested.get(addr, 'group member')}={addr}")
    return pci

def driver_of(pci):
    uevent = pci / "uevent"
    lines = uevent.read_text().splitlines() if uevent.exists() else []
    return next((line[7:] for line in lines if line.startswith("DRIVER=")), "")

def staying(addr):
    """The other members of the IOMMU group that the host would keep, except PCI bridges.

    A member that the administrator bound to vfio-pci or pci-stub has been set aside for guests."""
    group = {p.name for p in (lookup(addr) / "iommu_group/devices").iterdir()}
    if addr not in group:
        sys.exit(f"unconfirmed IOMMU group ownership: {addr}")
    kept = []
    for member in sorted(group - requested.keys()):
        pci, driver = lookup(member), driver_of(lookup(member))
        if not (pci / "class").read_text().startswith("0x0604") and driver not in ("vfio-pci", "pci-stub"):
            kept.append(f"{member} ({driver})" if driver else member)
    return kept

def disk_use(name):
    """A mounted, swapped-on, RAID or LVM member disk refuses an exclusive open, whichever partition is used."""
    try:
        os.close(os.open(fs / "dev" / name.replace("!", "/"), os.O_RDONLY | os.O_EXCL))
    except OSError as error:
        if error.errno == errno.EBUSY:
            return f"/dev/{name} is mounted or held by the host"
        if error.errno not in (errno.ENXIO, getattr(errno, "ENOMEDIUM", 123)):
            return f"/dev/{name} could not be checked ({error.strerror})"

def default_routes():
    names = set()
    for line in (fs / "proc/net/route").read_text().splitlines()[1:]:
        field = line.split()
        if len(field) > 7 and field[1] == field[7] == "00000000" and int(field[3], 16) & 1:
            names.add(field[0])
    ipv6 = fs / "proc/net/ipv6_route"
    for line in ipv6.read_text().splitlines() if ipv6.exists() else []:
        field = line.split()
        if len(field) == 10 and field[1] == "00" and not int(field[8], 16) & 0x200 and field[9] != "lo":
            names.add(field[9])
    return names

def refuse(error):
    raise error  # os.walk skips what it cannot read unless told otherwise

def host_use(pci):
    """Say how the host uses the disks and network interfaces below a PCI device, or return None."""
    disks, nics, controllers = set(), set(), set()
    for path, dirs, files in os.walk(pci, onerror=refuse):
        here = Path(path)
        if "queue" in dirs and "dev" in files:
            disks.add(here.name)
        if here.name == "net":
            nics.update(dirs)
        if here.parent.name == "nvme":
            controllers.add(here.name)
    subsystems = fs / "sys/class/nvme-subsystem"  # NVMe multipath keeps its disks here
    for subsystem in subsystems.iterdir() if subsystems.exists() else []:
        names = os.listdir(subsystem)
        if controllers.intersection(names):
            disks.update(name for name in names if re.fullmatch(r"nvme\d+n\d+", name))
    for name in sorted(disks):
        if use := disk_use(name):
            return use
    routes = default_routes() if nics else set()
    for name in sorted(nics):
        seen, pending = set(), [name]
        while pending:  # a VLAN, bond or bridge above the interface can own the route
            current = pending.pop()
            if current in routes:
                return f"the default route uses {name}" + (f" through {current}" if current != name else "")
            if current not in seen:
                seen.add(current)
                pending += [e[6:] for e in os.listdir(fs / "sys/class/net" / current) if e.startswith("upper_")]

requested = {}
for name, addr in (("GPU_PCI", gpu), ("GPU_AUDIO_PCI", audio), ("NVME_PCI", nvme), ("NIC_PCI", nic), ("USB_PCI", usb)):
    if addr and requested.setdefault(bdf(addr), name) != name:
        sys.exit("duplicate PCI assignment")
for addr in extra:
    requested.setdefault(bdf(addr), "hostdev")
if not gpu and (vendor or device or audio or audio_id):
    sys.exit("GPU_PCI missing for GPU ID or audio configuration")
if not requested:
    sys.exit(0)
if bool(audio) != bool(audio_id):
    sys.exit("GPU_AUDIO_PCI and GPU_AUDIO_DEVICE_ID must be set together")
try:
    iommu = any((entry / "iommu_group").exists() for entry in root.iterdir())
    for addr, name in requested.items():
        pci = lookup(addr)
        if name in ("GPU_PCI", "GPU_AUDIO_PCI"):
            dev_id = device if name == "GPU_PCI" else audio_id
            if not re.fullmatch(r"[\da-fA-F]{4}:[\da-fA-F]{4}", f"{vendor}:{dev_id}", re.ASCII):
                sys.exit(f"missing or invalid GPU vendor/device ID: {addr}")
            ids = [(pci / field).read_text().strip().lower() for field in ("vendor", "device")]
            if ids != ["0x" + vendor.lower(), "0x" + dev_id.lower()]:
                sys.exit(f"GPU ID mismatch: {addr}")
            if (name == "GPU_PCI" or (pci / "boot_vga").exists()) and (pci / "boot_vga").read_text().strip() != "0":
                sys.exit(f"refusing host boot GPU: {addr}")
        elif name in KINDS:
            (prefix, kind), found = KINDS[name], (pci / "class").read_text().strip().lower()
            if not found.startswith(prefix):
                sys.exit(f"{name}={addr} is not {kind} (class {found})")
        if use := host_use(pci):
            sys.exit(f"{name}={addr} is in use: {use}")
        if iommu and (others := staying(addr)):
            sys.exit(f"{name}={addr} shares its IOMMU group with {', '.join(others)}")
except (OSError, ValueError) as error:
    sys.exit(f"cannot check the PCI devices: {error}")
sys.exit(0 if iommu else 3)
PY
}
