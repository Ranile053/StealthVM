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
