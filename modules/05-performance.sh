#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════
#  모듈 05: 성능 최적화 (CPU 핀닝, hugepages, 타이밍 안정화)
#
#    05-performance.sh           아래 셋을 차례로 실행 (all)
#    05-performance.sh boot      부팅 설정만: 커널 매개변수 (재부팅 후 적용)
#    05-performance.sh runtime   지금 적용할 것만: hugepage 확인, libvirt, 거버너, IRQ
#    05-performance.sh verify    실행 중인 VM 의 핀닝 점검만
#
#  부팅 설정이 hugepage 확인보다 먼저다 (M-12). 그래야 예약하지 않은 host 에서도
#  재부팅 후 다시 실행하면 끝난다.
#
#  R4-D4:
#    - cpuset_to_affinity_mask(): /proc/irq/N/smp_affinity 다중-word 포맷 (CPU >= 64 안전)
#    - setup_kernel_cmdline(): KERNEL_CMDLINE_PATCH=true 시 GRUB 에
#      tsc=reliable / clocksource=tsc / nowatchdog / kvm.tdp_mmu=Y /
#      isolcpus / nohz_full / rcu_nocbs / hugepages 삽입
#    - verify_emulator_pinning(): VM 시작 후 핀닝 상태 점검
# ═══════════════════════════════════════════════════════════════
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$SCRIPT_DIR/lib/common.sh"
load_config "$SCRIPT_DIR/stealthvm.conf"

# ─────────────────────────────────────────────────────────────
#  R4-D4: IRQ 다중-word 비트마스크 (CPU idx >= 64 안전)
# ─────────────────────────────────────────────────────────────
cpuset_to_affinity_mask() {
    local range="$1"  # "0-3" or "0-3,8-11"
    python3 - "$range" <<'PY' 2>/dev/null
import sys
rng = sys.argv[1]
bits = 0
for part in rng.split(','):
    a, _, b = part.partition('-')
    a = int(a); b = int(b) if b else a
    for i in range(a, b + 1):
        bits |= (1 << i)
words = []
while bits or not words:
    words.append(f"{bits & 0xffffffff:08x}")
    bits >>= 32
print(",".join(reversed(words)))
PY
}

setup_hugepages() {
    log_step "Hugepages 설정"

    local size="${HUGEPAGE_SIZE:-1G}" rc=0 shortage
    check_page_size
    if [[ "$size" == 1G ]]; then
        grep -qw pdpe1gb /proc/cpuinfo || die "1G hugepages 미지원 — 자동 폴백 없음"
    fi
    shortage="$(hugepage_shortage /sys/kernel/mm/hugepages)" || rc=$?
    case "$rc" in
        0) ;;
        1)  log_err "$size 미예약 hugepages 부족: $shortage"
            if [[ "$size" == 1G ]]; then
                die "1G 페이지는 부팅할 때 예약됩니다: 모듈 02 를 실행하고 재부팅한 뒤 다시 실행하세요"
            fi
            die "2M 페이지 예약 방법: KERNEL_CMDLINE_PATCH=true 와 HUGEPAGE_COUNT=$(hugepages_needed) 이상을 지정해 '$0 boot' 실행 후 재부팅, 또는 직접 sysctl vm.nr_hugepages 설정" ;;
        *) die "hugepages 여유량 조회 실패: $size" ;;
    esac
    log_info "${size} hugepages 미예약분 확인 — 전역 풀 유지"

    if ! mountpoint -q /dev/hugepages 2>/dev/null; then
        sudo mkdir -p /dev/hugepages
        sudo mount -t hugetlbfs hugetlbfs /dev/hugepages
    fi
}

# M-14: 읽기와 쓰기를 같은 권한으로 한다. qemu.conf 는 root 만 읽을 수 있는 배포판이
# 있어, 일반 권한으로 확인하면 실행할 때마다 같은 줄을 덧붙이게 된다.
setup_libvirt_hugetlbfs() {
    log_step "libvirt hugetlbfs 설정"
    local conf=/etc/libvirt/qemu.conf backup="" rc=0
    backup="$(sudo bash -s -- "$conf" <<'SH'
set -euo pipefail
conf="$1" tmp="" backup="" rc=0
[[ -e "$conf" || -L "$conf" ]] || exit 11
[[ -f "$conf" && ! -L "$conf" ]] || { echo "일반 파일이 아님: $conf" >&2; exit 1; }
grep -Eq '^[[:space:]]*hugetlbfs_mount[[:space:]]*=' "$conf" || rc=$?
case "$rc" in 0) exit 10 ;; 1) ;; *) exit 1 ;; esac
trap 'rm -f -- ${tmp:+"$tmp"} ${backup:+"$backup"}' EXIT
backup="$(mktemp "$conf.stealthvm.bak.XXXXXX")"
tmp="$(mktemp "$conf.candidate.XXXXXX")"
cp -p -- "$conf" "$backup"
cp -p -- "$backup" "$tmp"
if [[ -s "$tmp" && -n "$(tail -c1 -- "$tmp")" ]]; then echo >>"$tmp"; fi
echo 'hugetlbfs_mount = "/dev/hugepages"' >>"$tmp"
cmp -s -- "$conf" "$backup" || { echo "수정 중에 다른 프로그램이 바꿈: $conf" >&2; exit 1; }
mv -fT -- "$tmp" "$conf"
printf '%s' "$backup"
backup=""
SH
)" || rc=$?
    case "$rc" in
        0) ;;
        10) log_info "hugetlbfs_mount 이미 설정됨 — 변경 없음"; return 0 ;;
        11) log_warn "$conf 없음 — libvirt hugetlbfs 설정 생략"; return 0 ;;
        *) die "$conf 수정 실패 — 원본 유지" ;;
    esac
    if ! sudo systemctl restart libvirtd; then
        sudo cp -p -- "$backup" "$conf" || die "$conf 복원 실패 — 백업: $backup"
        sudo systemctl restart libvirtd || true
        die "libvirtd 재시작 실패 — $conf 를 원래대로 되돌림"
    fi
    log_ok "libvirt hugetlbfs 설정 완료 (백업: $backup)"
}

setup_cpu_governor() {
    log_step "CPU 거버너 -> performance"

    # AR-68: setting every CPU's governor is a GLOBAL host change with no
    # per-VM scope. Do it ONLY when the operator explicitly opts in, and back up
    # each CPU's prior governor first so it can be restored. The default install
    # makes NO global governor change.
    if [[ "${STEALTHVM_PERF_HOST_TUNING:-false}" != "true" ]]; then
        log_warn "CPU 거버너 변경 건너뜀 (기본값) — 전역 호스트 변경입니다."
        log_info "  적용하려면 stealthvm.conf 에서 STEALTHVM_PERF_HOST_TUNING=true 로 설정하세요."
        return 0
    fi

    local restore_dir="${STEALTHVM_PREFIX:-/opt/stealthvm}/perf-restore"
    local gov_bak="${restore_dir}/cpu-governor.bak" file before="" now
    local -a files=() failed=()
    for file in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
        [[ -r "$file" ]] || continue
        now="$(<"$file")" || die "거버너 조회 실패: $file"
        files+=("$file")
        before+="$file $now"$'\n'
    done
    if (( ${#files[@]} == 0 )); then
        log_warn "이 host 에는 cpufreq 거버너가 없음 — 변경 없음"
        return 0
    fi
    # 되돌릴 수 없으면 바꾸지 않는다. 첫 실행 때의 값이 원래 값이므로 덮어쓰지 않는다.
    sudo mkdir -p "$restore_dir" || die "거버너 백업 디렉터리 생성 실패 — 변경하지 않음"
    if ! sudo test -s "$gov_bak"; then
        printf '%s' "$before" | sudo tee "$gov_bak" >/dev/null || die "거버너 백업 실패 — 변경하지 않음"
        log_info "이전 거버너 백업: $gov_bak (복원 참고용)"
    fi

    if command -v cpupower &>/dev/null; then
        sudo cpupower frequency-set -g performance >/dev/null 2>&1 || true
    fi
    # L-03: 바뀐 값을 확인하고, 남은 CPU 는 sysfs 로 직접 바꾼다.
    for file in "${files[@]}"; do
        [[ "$(cat "$file" 2>/dev/null)" == performance ]] && continue
        echo performance | sudo tee "$file" >/dev/null 2>&1 || true
        [[ "$(cat "$file" 2>/dev/null)" == performance ]] || failed+=("$file")
    done
    if (( ${#failed[@]} > 0 )); then
        log_warn "거버너를 바꾸지 못한 CPU ${#failed[@]}/${#files[@]}개: ${failed[*]}"
        return 0
    fi
    log_ok "CPU ${#files[@]}개: performance 거버너 확인"
}

show_cpu_topology() {
    log_step "CPU 토폴로지 (핀닝 참고용)"
    echo ""
    echo "  Core   Thread  Online  NUMA"
    echo "  ----   ------  ------  ----"
    lscpu -e=CPU,CORE,ONLINE,NODE 2>/dev/null || lscpu -p 2>/dev/null
    echo ""
    log_info "설정 파일의 GUEST_CPUS / HOST_CPUS 를 위 토폴로지에 맞게 조정"
    log_info "현재: GUEST_CPUS=${GUEST_CPUS:-미설정}, HOST_CPUS=${HOST_CPUS:-미설정}"
}

setup_irq_affinity() {
    log_step "IRQ 어피니티 최적화"

    # AR-68: rewriting every /proc/irq/*/smp_affinity is a GLOBAL host change.
    # Gate it behind explicit opt-in (default: no change) and snapshot every
    # IRQ's prior mask first so the change is reversible.
    if [[ "${STEALTHVM_PERF_HOST_TUNING:-false}" != "true" ]]; then
        log_warn "IRQ 어피니티 변경 건너뜀 (기본값) — 전역 호스트 변경입니다."
        log_info "  적용하려면 stealthvm.conf 에서 STEALTHVM_PERF_HOST_TUNING=true 로 설정하세요."
        return 0
    fi

    [[ -n "${HOST_CPUS:-}" ]] || { log_warn "HOST_CPUS 미설정 — IRQ 조정 건너뜀"; return 0; }
    local host_mask
    host_mask="$(cpuset_to_affinity_mask "$HOST_CPUS")" || die "HOST_CPUS 마스크 변환 실패"

    # IRQ 번호는 재사용된다. 매번 새 사본을 만들고, 쓰기·복원 직전에 세대와
    # 장치 정보를 다시 대조한다. 옛 irq-affinity.bak 행은 재사용하지 않는다.
    sudo python3 - "$host_mask" "${STEALTHVM_PREFIX:-/opt/stealthvm}/perf-restore" \
        /proc/irq /sys/kernel/irq /proc/sys/kernel/random/boot_id <<'PY' || die "IRQ 변경 실패 — 복원 로그 확인"
from pathlib import Path
import errno, json, os, re, sys, tempfile

target, directory, proc, devices, boot_path = sys.argv[1:]
directory, proc, devices, boot_path = map(Path, (directory, proc, devices, boot_path))
boot = boot_path.read_text().strip()

def mask(value):
    if not re.fullmatch(r"[0-9a-fA-F]{1,8}(,[0-9a-fA-F]{8})*", value):
        raise ValueError(f"invalid affinity: {value!r}")
    return int(value.replace(",", ""), 16)

def identity(n):
    irq = devices / n
    fields = [(irq / k).read_text().strip() for k in ("chip_name", "hwirq", "actions")]
    if not all(fields) or boot_path.read_text().strip() != boot:
        raise ValueError(f"unknown IRQ identity: {n}")
    return fields + [irq.stat().st_ino]

if not boot or not mask(target):
    sys.exit("empty boot ID or host mask")
records = {}
skipped = 0
for entry in sorted(proc.iterdir()):
    if not entry.name.isdecimal():
        continue
    try:
        ident = identity(entry.name)
        old = (entry / "smp_affinity").read_text().strip()
        if not mask(old):
            raise ValueError("empty affinity mask")
        if mask(old) == mask(target):
            continue
        records[entry.name] = {"identity": ident, "mask": old}
    except (OSError, ValueError) as exc:
        print(f"IRQ {entry.name} skipped: {exc}", file=sys.stderr)
        skipped += 1

if not records:  # 재실행이면 바꿀 것이 없는 것이 정상이다
    print(f"IRQ applied=0 refused=0 skipped={skipped}", file=sys.stderr)
    sys.exit(0)
directory.mkdir(parents=True, exist_ok=True)
snapshot = {"boot_id": boot, "target": target, "irqs": records}
with tempfile.NamedTemporaryFile("w", dir=directory, prefix="irq-affinity.", suffix=".json", delete=False) as f:
    json.dump(snapshot, f)
    f.flush()
    os.fsync(f.fileno())
if json.loads(Path(f.name).read_text()) != snapshot:
    sys.exit("IRQ backup verification failed")
print(f"IRQ backup: {f.name}", file=sys.stderr)

attempted, refused = [], []
# 커널이 옮기지 못하게 하는 IRQ(타이머, 관리형 인터럽트 등)는 이 오류로 거절한다.
# 값은 그대로이므로 기록만 하고 나머지를 계속한다. 다른 오류는 전체를 되돌린다.
REFUSED = {errno.EPERM, errno.EACCES, errno.EIO, errno.EBUSY, errno.ENOSPC}

def apply(n, expected, replacement, restoring=False):
    path = proc / n / "smp_affinity"
    if identity(n) != records[n]["identity"]:
        raise ValueError(f"IRQ {n} identity changed")
    current = mask(path.read_text().strip())
    if restoring and current == mask(replacement):
        return
    if current != mask(expected):
        raise ValueError(f"IRQ {n} affinity changed")
    if not restoring:
        attempted.append(n)
    try:
        path.write_text(replacement + "\n")
    except OSError as error:
        if restoring or error.errno not in REFUSED or mask(path.read_text().strip()) != current:
            raise
        attempted.remove(n)
        refused.append(n)
        print(f"IRQ {n} refused by the kernel: {error.strerror}", file=sys.stderr)
        return
    if mask(path.read_text().strip()) != mask(replacement):
        raise ValueError(f"IRQ {n} write verification failed")

try:
    for n, record in records.items():
        apply(n, record["mask"], target)
except (OSError, ValueError, KeyboardInterrupt) as exc:
    for n in reversed(attempted):
        try:
            apply(n, target, records[n]["mask"], restoring=True)
        except (OSError, ValueError) as error:
            print(f"IRQ {n} rollback unconfirmed: {error}", file=sys.stderr)
    sys.exit(f"IRQ update aborted: {exc}")
print(f"IRQ applied={len(attempted)} refused={len(refused)} skipped={skipped}", file=sys.stderr)
PY
}

# M-15: 이전 버전이 만들던 stealthvm.slice 는 도메인 XML 이 쓰지 않았고, VM 을 넣으면
# AllowedCPUs 에 HOST_CPUS 가 없어 emulator 핀 설정과 충돌했다. 핀은 06 의 XML 이 맡는다.
# 이 도구가 만든 내용 그대로이고 쓰이지 않을 때만 지운다.
remove_unused_slice() {
    local unit=/etc/systemd/system/stealthvm.slice text
    local ours=$'[Unit]\nDescription=StealthVM CPU Isolation Slice\nBefore=slices.target\n\n[Slice]\nAllowedCPUs=\nAllowedMemoryNodes='
    if ! sudo test -f "$unit"; then return 0; fi
    text="$(sudo cat -- "$unit")" || die "$unit 읽기 실패"
    text="$(sed -E 's/^(AllowedCPUs|AllowedMemoryNodes)=[0-9,-]+$/\1=/' <<<"$text")"
    if [[ "$text" != "$ours" ]]; then
        log_warn "$unit 이 이 도구가 만든 내용과 달라 남겨 둠"
    elif sudo systemctl is-active --quiet stealthvm.slice; then
        log_warn "stealthvm.slice 가 사용 중이라 남겨 둠 — VM 을 끈 뒤 05 를 다시 실행하면 정리됩니다"
    else
        sudo rm -f -- "$unit" && sudo systemctl daemon-reload || die "$unit 정리 실패"
        log_info "쓰이지 않던 stealthvm.slice 를 정리함"
    fi
}

# ─────────────────────────────────────────────────────────────
#  R4-D4: 커널 커맨드라인 패치 (TSC 안정화 + isolcpus + kvm.tdp_mmu)
# ─────────────────────────────────────────────────────────────
# M-13/D-01: 편집은 02 와 같은 apply_grub_params 가 맡는다. 같은 키를 쓰고 소유자를
# 나눠 기록하므로 02 가 이미 넣은 값은 두 번 들어가지 않고, 노브를 끄면 05 가 넣은 값만
# 사라진다.
setup_kernel_cmdline() {
    log_step "커널 커맨드라인 — TSC 안정화 / isolcpus / kvm.tdp_mmu"

    local grub=/etc/default/grub size="${HUGEPAGE_SIZE:-1G}" rc=0
    local -a params=() extra=()
    if [[ "${KERNEL_CMDLINE_PATCH:-false}" == "true" ]]; then
        params=(tsc=reliable clocksource=tsc nowatchdog kvm.tdp_mmu=Y)
        if [[ "${ISOLATE_CPUS:-false}" == "true" ]]; then
            params+=("isolcpus=$GUEST_CPUS" "nohz_full=$GUEST_CPUS" "rcu_nocbs=$GUEST_CPUS")
        fi
        check_hugepage_count
        params+=("hugepagesz=$size" "hugepages=${HUGEPAGE_COUNT:-16}" "default_hugepagesz=$size")
        read -ra extra <<<"${KERNEL_CMDLINE_EXTRA:-}"
        params+=(${extra[@]+"${extra[@]}"})
    else
        # 끈 상태에서는 이전 실행이 넣은 값이 있을 때만 파일을 연다.
        sudo grep -qsE '^# (stealthvm-managed perf |>>> stealthvm cmdline \(D4\) >>>)' "$grub" || rc=$?
        if (( rc != 0 )); then
            log_info "KERNEL_CMDLINE_PATCH=false — 커널 매개변수를 추가하지 않음 (IOMMU·격리·1G hugepage 는 모듈 02 가 맡음)"
            log_info "  수동 적용 예시: tsc=reliable clocksource=tsc nowatchdog kvm.tdp_mmu=Y"
            return 0
        fi
        log_info "KERNEL_CMDLINE_PATCH=false — 이전에 05 가 넣은 커널 매개변수를 제거"
    fi

    detect_distro
    if (( EUID == 0 )); then
        STEALTHVM_GRUB_OWNER=perf apply_grub_params ${params[@]+"${params[@]}"} || die "GRUB 설정 실패"
    else
        sudo env STEALTHVM_GRUB_OWNER=perf STEALTHVM_GRUB_KEY="${STEALTHVM_GRUB_KEY:-GRUB_CMDLINE_LINUX}" DISTRO="$DISTRO" \
            bash -c 'source "$1/lib/common.sh"; shift; apply_grub_params "$@"' bash "$SCRIPT_DIR" \
            ${params[@]+"${params[@]}"} || die "GRUB 설정 실패"
    fi
    log_info "바뀐 커널 매개변수는 재부팅 후 적용됩니다"
}

# ─────────────────────────────────────────────────────────────
#  R4-D4: VM 시작 후 에뮬레이터 스레드 핀닝 검증
# ─────────────────────────────────────────────────────────────
vm_is_running() {
    local state
    command -v virsh >/dev/null 2>&1 || return 1
    state="$(sudo env LC_ALL=C virsh domstate "${VM_NAME:-}" 2>/dev/null)" || return 1
    [[ "$state" == running* || "$state" == paused* ]]
}

# 0 = HOST_CPUS 와 일치, 1 = 불일치, 2 = 점검하지 못함
verify_emulator_pinning() {
    log_step "에뮬레이터/IOthread 핀닝 검증"
    local vm="${VM_NAME:-}" emu io vcpus l
    if ! vm_is_running; then
        log_info "실행 중인 VM 이 없음 ($vm) — VM 을 시작한 뒤 '$0 verify' 로 점검하세요"
        return 2
    fi

    # emulatorpin 의 값은 "       *: 0-3" 줄에 있다. 첫 줄은 표 머리글이다.
    emu="$(sudo env LC_ALL=C virsh emulatorpin "$vm" 2>/dev/null | awk '$1 == "*:" {print $2}')" || emu=""
    io="$(sudo env LC_ALL=C virsh iothreadinfo "$vm" 2>/dev/null | awk '/^[[:space:]]*[0-9]+/{print $0}')" || io=""
    vcpus="$(sudo env LC_ALL=C virsh vcpupin "$vm" 2>/dev/null | awk '/^[[:space:]]*[0-9]+/{print $0}')" || vcpus=""

    log_info "emulator 핀: ${emu:-<unpinned>}"
    log_info "iothread 핀:"
    while IFS= read -r l; do if [[ -n "$l" ]]; then log_info "  $l"; fi; done <<<"$io"
    log_info "vCPU 핀:"
    while IFS= read -r l; do if [[ -n "$l" ]]; then log_info "  $l"; fi; done <<<"$vcpus"

    if [[ -z "$emu" || -z "${HOST_CPUS:-}" ]]; then
        log_warn "에뮬레이터 핀이나 HOST_CPUS 가 없어 비교하지 못함"
        return 2
    fi
    # "0-1,2-3" 과 "0-3" 은 같은 집합이다.
    if [[ "$(cpuset_to_affinity_mask "$emu")" != "$(cpuset_to_affinity_mask "$HOST_CPUS")" ]]; then
        log_warn "에뮬레이터 핀($emu)이 HOST_CPUS($HOST_CPUS)와 불일치 — XML 재정의 필요"
        return 1
    fi
    log_ok "에뮬레이터 핀이 HOST_CPUS 와 일치"
}

main() {
    local action="${1:-all}"
    case "$action" in
        all|boot|runtime|verify) ;;
        *) die "사용법: $0 [all|boot|runtime|verify]" ;;
    esac
    source "$SCRIPT_DIR/lib/resource-checks.sh"
    [[ -n "${GUEST_CPUS:-}" ]] || die "05 실행에는 명시적인 GUEST_CPUS 필요"
    if [[ "$action" == verify ]]; then
        verify_emulator_pinning
        return
    fi
    check_cpu_placement
    check_page_size
    if [[ "$action" != runtime ]]; then
        setup_kernel_cmdline
        remove_unused_slice
    fi
    if [[ "$action" != boot ]]; then
        show_cpu_topology
        # 실행 중인 VM 은 자기 페이지를 이미 쓰고 있으므로 여유량이 모자란 것이 정상이다.
        if vm_is_running; then
            log_info "VM 실행 중 ($VM_NAME) — hugepage 와 libvirt 설정은 건너뜀"
        else
            setup_hugepages
            setup_libvirt_hugetlbfs
        fi
        setup_cpu_governor
        setup_irq_affinity
        verify_emulator_pinning || true   # 안내용이다. 결과가 필요하면 verify 를 쓴다
    fi

    log_step "완료"
    log_info "다음 단계: 06-xml-generate.sh"
}

main "$@"
