#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════
#  모듈 05: 성능 최적화 (CPU 핀닝, hugepages, 타이밍 안정화)
#
#  R4-D4:
#    - cpuset_to_affinity_mask(): /proc/irq/N/smp_affinity 다중-word 포맷 (CPU >= 64 안전)
#    - setup_kernel_cmdline(): KERNEL_CMDLINE_PATCH=true 시 GRUB 에
#      tsc=reliable / clocksource=tsc / nowatchdog / kvm.tdp_mmu=Y /
#      isolcpus / nohz_full / rcu_nocbs / hugepages 삽입
#    - derive_mem_nodes(): numactl 기반 AllowedMemoryNodes 자동 도출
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

    check_page_size
    local size="${HUGEPAGE_SIZE:-1G}" ram="${VM_RAM:-16}" kb needed pool free reserved
    [[ "$ram" =~ ^[1-9][0-9]{0,6}$ ]] || die "잘못된 VM_RAM"
    if [[ "$size" == 1G ]]; then
        grep -qw pdpe1gb /proc/cpuinfo || die "1G hugepages 미지원 — 자동 폴백 없음"
        kb=1048576
    else
        kb=2048
    fi
    needed=$((ram * 1048576 / kb))
    pool="/sys/kernel/mm/hugepages/hugepages-${kb}kB"
    free="$(cat "$pool/free_hugepages")" || die "hugepages 여유량 조회 실패"
    reserved="$(cat "$pool/resv_hugepages")" || die "hugepages 예약량 조회 실패"
    [[ "$free" =~ ^[0-9]+$ && "$reserved" =~ ^[0-9]+$ ]] || die "hugepages 카운터 오류"
    (( free - reserved >= needed )) || die "$size 미예약 hugepages 부족: free=$free reserved=$reserved need=$needed"
    if [[ "${KERNEL_CMDLINE_PATCH:-false}" == true ]]; then
        [[ "${HUGEPAGE_COUNT:-16}" =~ ^[1-9][0-9]{0,9}$ ]] &&
            (( ${HUGEPAGE_COUNT:-16} >= needed )) || die "부팅 시 HUGEPAGE_COUNT 부족"
    fi
    log_info "${size} hugepages 미예약분 확인 — 전역 풀 유지"

    if ! mountpoint -q /dev/hugepages 2>/dev/null; then
        sudo mkdir -p /dev/hugepages
        sudo mount -t hugetlbfs hugetlbfs /dev/hugepages
    fi

    if [[ -f /etc/libvirt/qemu.conf ]]; then
        if ! grep -q '^hugetlbfs_mount' /etc/libvirt/qemu.conf; then
            echo 'hugetlbfs_mount = "/dev/hugepages"' | sudo tee -a /etc/libvirt/qemu.conf >/dev/null
            sudo systemctl restart libvirtd
            log_ok "libvirt hugetlbfs 설정 완료"
        fi
    fi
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
    local gov_bak="${restore_dir}/cpu-governor.bak"
    sudo mkdir -p "$restore_dir"
    if [[ ! -e "$gov_bak" ]]; then
        local cdir
        for cdir in /sys/devices/system/cpu/cpu*/cpufreq/; do
            [[ -r "${cdir}scaling_governor" ]] || continue
            printf '%s %s\n' "${cdir}scaling_governor" "$(cat "${cdir}scaling_governor" 2>/dev/null)"
        done | sudo tee "$gov_bak" >/dev/null || true
        log_info "이전 거버너 백업: $gov_bak (복원 참고용)"
    fi

    if command -v cpupower &>/dev/null; then
        sudo cpupower frequency-set -g performance 2>/dev/null || true
        log_ok "cpupower: performance 거버너 설정"
    else
        for cpu_dir in /sys/devices/system/cpu/cpu*/cpufreq/; do
            [[ -d "$cpu_dir" ]] || continue
            echo "performance" | sudo tee "${cpu_dir}/scaling_governor" >/dev/null 2>&1 || true
        done
        log_ok "sysfs: performance 거버너 설정"
    fi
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
import json, os, re, sys, tempfile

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

if not records:
    print(f"IRQ applied=0 skipped={skipped}", file=sys.stderr)
    sys.exit(1 if skipped else 0)
directory.mkdir(parents=True, exist_ok=True)
snapshot = {"boot_id": boot, "target": target, "irqs": records}
with tempfile.NamedTemporaryFile("w", dir=directory, prefix="irq-affinity.", suffix=".json", delete=False) as f:
    json.dump(snapshot, f)
    f.flush()
    os.fsync(f.fileno())
if json.loads(Path(f.name).read_text()) != snapshot:
    sys.exit("IRQ backup verification failed")
print(f"IRQ backup: {f.name}", file=sys.stderr)

attempted = []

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
    path.write_text(replacement + "\n")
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
print(f"IRQ applied={len(attempted)} skipped={skipped}", file=sys.stderr)
PY
}

# ─────────────────────────────────────────────────────────────
#  R4-D4: NUMA 노드 자동 도출 (AllowedMemoryNodes)
# ─────────────────────────────────────────────────────────────
derive_mem_nodes() {
    local cpus="${GUEST_CPUS:-4-11}"
    if ! command -v numactl >/dev/null 2>&1; then
        echo "0"
        return
    fi
    local first_cpu="${cpus%%-*}"
    local node
    node="$(numactl --hardware 2>/dev/null | awk -v c="$first_cpu" '
        /^node [0-9]+ cpus:/{
            sub(/^node /,"");
            n=$1;
            sub(/^[0-9]+ cpus:[[:space:]]*/,"");
            for (i=1; i<=NF; i++) if ($i==c) { print n; exit }
        }')"
    echo "${node:-0}"
}

create_cgroup_slice() {
    log_step "systemd cgroup 슬라이스 (VM 프로세스 격리)"

    local mem_nodes; mem_nodes="$(derive_mem_nodes)"

    cat <<SLICE | sudo tee /etc/systemd/system/stealthvm.slice >/dev/null
[Unit]
Description=StealthVM CPU Isolation Slice
Before=slices.target

[Slice]
AllowedCPUs=${GUEST_CPUS:-4-11}
AllowedMemoryNodes=${mem_nodes}
SLICE

    sudo systemctl daemon-reload
    log_ok "cgroup 슬라이스 생성: stealthvm.slice (CPUs=${GUEST_CPUS:-4-11}, MemNodes=${mem_nodes})"
    log_info "VM 프로세스를 이 슬라이스에 배치하면 CPU 격리 강화"
}

# ─────────────────────────────────────────────────────────────
#  R4-D4: 커널 커맨드라인 패치 (TSC 안정화 + isolcpus + kvm.tdp_mmu)
# ─────────────────────────────────────────────────────────────
setup_kernel_cmdline() {
    log_step "커널 커맨드라인 — TSC 안정화 / isolcpus / kvm.tdp_mmu"

    if [[ "${KERNEL_CMDLINE_PATCH:-false}" != "true" ]]; then
        log_warn "KERNEL_CMDLINE_PATCH=false — 커맨드라인 수정 건너뜀"
        log_info "  수동 적용 예시 (GRUB_CMDLINE_LINUX_DEFAULT 에 추가):"
        log_info "    tsc=reliable clocksource=tsc nowatchdog kvm.tdp_mmu=Y"
        log_info "    isolcpus=${GUEST_CPUS:-4-11} nohz_full=${GUEST_CPUS:-4-11} rcu_nocbs=${GUEST_CPUS:-4-11}"
        log_info "    default_hugepagesz=${HUGEPAGE_SIZE:-1G} hugepagesz=${HUGEPAGE_SIZE:-1G} hugepages=${HUGEPAGE_COUNT:-16}"
        return 0
    fi

    local grub_cfg="/etc/default/grub"
    [[ -f "$grub_cfg" ]] || { log_warn "$grub_cfg 없음 — systemd-boot/기타 부트로더 수동 설정 필요"; return 0; }

    # 백업 (1회)
    local bak="${grub_cfg}.stealthvm.$(date +%s).bak"
    sudo cp -n "$grub_cfg" "$bak"
    log_info "GRUB 백업: $bak"

    local anchor_begin="# >>> stealthvm cmdline (D4) >>>"
    local anchor_end="# <<< stealthvm cmdline (D4) <<<"
    local sv_cmdline
    sv_cmdline="tsc=reliable clocksource=tsc nowatchdog kvm.tdp_mmu=Y"
    sv_cmdline+=" isolcpus=${GUEST_CPUS:-4-11} nohz_full=${GUEST_CPUS:-4-11} rcu_nocbs=${GUEST_CPUS:-4-11}"
    sv_cmdline+=" default_hugepagesz=${HUGEPAGE_SIZE:-1G} hugepagesz=${HUGEPAGE_SIZE:-1G} hugepages=${HUGEPAGE_COUNT:-16}"
    [[ -n "${KERNEL_CMDLINE_EXTRA:-}" ]] && sv_cmdline+=" ${KERNEL_CMDLINE_EXTRA}"

    # 기존 anchor 블록 제거 후 새로 삽입
    sudo sed -i "/${anchor_begin}/,/${anchor_end}/d" "$grub_cfg"

    sudo tee -a "$grub_cfg" >/dev/null <<EOF
${anchor_begin}
# R4-D4 추가 커널 파라미터 — tsc/clocksource/isolcpus/hugepages/kvm.tdp_mmu
GRUB_CMDLINE_LINUX_DEFAULT="\${GRUB_CMDLINE_LINUX_DEFAULT} ${sv_cmdline}"
${anchor_end}
EOF

    if command -v update-grub >/dev/null 2>&1; then
        sudo update-grub
    elif command -v grub2-mkconfig >/dev/null 2>&1; then
        sudo grub2-mkconfig -o /boot/grub2/grub.cfg
    else
        log_warn "GRUB 재생성 도구 미발견 — 수동 실행 필요"
    fi

    log_ok "GRUB 커맨드라인 갱신 — 재부팅 후 적용"
    log_info "  추가 파라미터: ${sv_cmdline}"
}

# ─────────────────────────────────────────────────────────────
#  R4-D4: VM 시작 후 에뮬레이터 스레드 핀닝 검증
# ─────────────────────────────────────────────────────────────
verify_emulator_pinning() {
    log_step "에뮬레이터/IOthread 핀닝 검증"
    if ! command -v virsh >/dev/null 2>&1; then
        log_warn "virsh 미설치 — 검증 건너뜀"
        return 0
    fi
    local vm="${VM_NAME:?}"
    if ! sudo virsh domstate "$vm" 2>/dev/null | grep -q running; then
        log_info "VM 미실행 ($vm) — 검증 건너뜀 (VM 시작 후 재실행)"
        return 0
    fi

    local emu io vcpus
    emu="$(sudo virsh emulatorpin "$vm" 2>/dev/null | awk '/emulator:/{print $NF}')"
    io="$(sudo virsh iothreadinfo "$vm" 2>/dev/null | awk '/^[[:space:]]*[0-9]+/{print $0}')"
    vcpus="$(sudo virsh vcpupin "$vm" 2>/dev/null | awk '/^[[:space:]]*[0-9]+/{print $0}')"

    log_info "emulator 핀: ${emu:-<unpinned>}"
    log_info "iothread 핀:"
    while IFS= read -r l; do [[ -n "$l" ]] && log_info "  $l"; done <<<"$io"
    log_info "vCPU 핀:"
    while IFS= read -r l; do [[ -n "$l" ]] && log_info "  $l"; done <<<"$vcpus"

    [[ -n "$emu" && "$emu" == "${HOST_CPUS:-}" ]] || log_warn "에뮬레이터 핀이 HOST_CPUS 와 불일치 — XML 재정의 필요"
}

main() {
    source "$SCRIPT_DIR/lib/resource-checks.sh"
    [[ -n "${GUEST_CPUS:-}" ]] || die "05 실행에는 명시적인 GUEST_CPUS 필요"
    check_cpu_placement
    show_cpu_topology
    setup_hugepages
    setup_cpu_governor
    setup_irq_affinity
    create_cgroup_slice
    setup_kernel_cmdline
    verify_emulator_pinning

    log_step "완료"
    log_info "다음 단계: 06-xml-generate.sh"
}

main "$@"
