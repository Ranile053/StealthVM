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
