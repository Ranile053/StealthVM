#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════
#  모듈 14: KVM/QEMU 메모리 레이아웃 하드닝 (R5.1 D1 + D3)
#
#  R5 → R5.1:
#   • ECAM base 풀을 호스트 CPU 벤더(Intel/AMD) 로 분리
#   • pci-hole64-size 를 power-of-2 (32/64/128 GiB) 로 한정
#   • STEALTHVM_MEMLAYOUT_NO_RESMEM_END tri-state (on|off|auto)
#   • apply_qemu_patches: log_err→log_warn (스타일 통일)
# ═══════════════════════════════════════════════════════════════
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"
load_config "$SCRIPT_DIR/stealthvm.conf"

QEMU_VERSION="${QEMU_ACPI_VERSION:-11.0.3}"
BUILD_DIR="/opt/stealthvm/build/qemu-acpi"
QEMU_DIR="$BUILD_DIR/qemu-${QEMU_VERSION}"
OUTPUT_DIR="/opt/stealthvm/qemu-acpi"
PATCH_DIR="$SCRIPT_DIR/patches/qemu-memory"
ENV_FILE="/opt/stealthvm/memlayout.env"
STAMP_FILE="${QEMU_DIR}/.stealthvm-memlayout-applied"
SYSTEMD_OVERLAY="/etc/systemd/system/libvirtd.service.d/50-stealthvm-memlayout.conf"

# Legacy pool — roll_memlayout 이 벤더 매칭 풀을 런타임에 계산.
ECAM_BASE_POOL=( 0x60000000 0x70000000 0x80000000 0x90000000 0xA0000000 0xC0000000 0xD0000000 )
ECAM_SIZE_POOL=( 0x10000000 0x08000000 0x04000000 )

check_prerequisites() {
    log_step "R5 메모리 레이아웃 전제 조건 확인"
    if [[ "${QEMU_ACPI_BUILD:-false}" != "true" ]]; then
        log_warn "QEMU_ACPI_BUILD=false — 시스템 QEMU 사용 중"
        log_warn "R5 메모리 레이아웃은 커스텀 QEMU 바이너리에서만 작동"
        log_info "env 파일은 생성하되 패치 적용은 생략 (-global 경로만 활성)"
    fi
    [[ -d "$PATCH_DIR" ]] || die "patches/qemu-memory/ 디렉토리 누락"
    [[ -f "${PATCH_DIR}/e820-normalize.patch" ]] || die "e820-normalize.patch 누락"
    [[ -f "${PATCH_DIR}/pci-hole-randomize.patch" ]] || die "pci-hole-randomize.patch 누락"
    log_ok "전제 조건 OK"
}

_derive_seed() {
    local src
    if [[ -n "${STEALTHVM_MEMLAYOUT_SEED:-}" ]]; then
        src="$STEALTHVM_MEMLAYOUT_SEED"
    else
        local salt; salt="$(cat /etc/machine-id 2>/dev/null || hostname)"
        src="${VM_NAME:-unnamed}|memlayout|${salt}|$(date -u +%Y%m)"
    fi
    printf '%s' "$src" | sha256sum | awk '{print $1}'
}

_seed_pick() {
    local seed="$1" idx="$2" mod="$3"
    local word="${seed:$((idx*8)):8}"
    printf '%d' $(( 0x${word} % mod ))
}

reuse_existing() {
    [[ "${STEALTHVM_MEMLAYOUT_REROLL:-false}" == "true" ]] && return 1
    [[ -r "$ENV_FILE" ]] || return 1
    # source 하지 않고 월만 읽는다. 이 파일의 STEALTHVM_* 는 파생된 출력이라, 셸에
    # 남으면 roll_memlayout 이 운영자 입력으로 받아 지난달 시드·레이아웃을 재사용한다.
    local env_month cur
    env_month="$(sed -n 's/^MEMLAYOUT_MONTH=//p' "$ENV_FILE" | head -n1 | tr -d '"')"
    cur="$(date -u +%Y%m)"
    [[ "$env_month" == "$cur" ]] || return 1
    log_ok "기존 memlayout.env 재사용 (월=${env_month})"
    return 0
}

roll_memlayout() {
    log_step "R5.1 D1+D3 메모리 레이아웃 롤"
    sudo mkdir -p "$(dirname "$ENV_FILE")"
    local seed; seed="$(_derive_seed)"
    log_info "시드(trunc8): ${seed:0:8}..."

    # ── 호스트 CPU 벤더 감지 (ECAM 풀 선택용) ──────────────
    local host_vendor
    if [[ -n "${STEALTHVM_HOST_VENDOR:-}" ]]; then
        host_vendor="${STEALTHVM_HOST_VENDOR}"
    else
        local vid
        vid="$(awk -F: '/^vendor_id/{gsub(/[[:space:]]/,"",$2); print $2; exit}' /proc/cpuinfo 2>/dev/null)"
        case "$vid" in
            AuthenticAMD) host_vendor="AMD"   ;;
            GenuineIntel) host_vendor="Intel" ;;
            *)            host_vendor="Intel" ;;
        esac
    fi
    log_info "호스트 CPU 벤더: ${host_vendor}"

    # ── 벤더별 ECAM base 풀 (R5.1 N4) ─────────────────────
    local -a ecam_pool
    if [[ "$host_vendor" == "AMD" ]]; then
        ecam_pool=( 0xE0000000 0xF0000000 )
    else
        ecam_pool=( 0xB0000000 0xC0000000 0xE0000000 0xF0000000 )
    fi

    local e820_seed="${seed:32:16}"
    [[ "$e820_seed" == "0000000000000000" ]] && e820_seed="deadbeefcafefeed"
    e820_seed="0x${e820_seed}"

    local ecam_base ecam_size
    if [[ -n "${STEALTHVM_ECAM_BASE:-}" ]]; then
        ecam_base="${STEALTHVM_ECAM_BASE}"
    else
        ecam_base="${ecam_pool[$(_seed_pick "$seed" 0 ${#ecam_pool[@]})]}"
    fi
    if [[ -n "${STEALTHVM_ECAM_SIZE:-}" ]]; then
        ecam_size="${STEALTHVM_ECAM_SIZE}"
    else
        ecam_size="${ECAM_SIZE_POOL[$(_seed_pick "$seed" 1 ${#ECAM_SIZE_POOL[@]})]}"
    fi

    # 두 풀을 따로 뽑으면 0xF0000000 + 256 MiB 가 나올 수 있고, 아래 가드에서 항상
    # die 한다. 자동 선택한 쪽만 맞는 값으로 바꾸고 운영자 지정값은 유지한다.
    if (( ecam_base + ecam_size > 0xFEC00000 )); then
        if [[ -z "${STEALTHVM_ECAM_SIZE:-}" ]]; then
            ecam_size="0x08000000"
        elif [[ -z "${STEALTHVM_ECAM_BASE:-}" ]]; then
            ecam_base="0xE0000000"
        fi
    fi

    local ecam_end=$(( ecam_base + ecam_size ))
    (( ecam_end <= 0xFEC00000 )) || die "ECAM 창 충돌 (base=${ecam_base} size=${ecam_size})"

    local mrb4g
    if [[ -n "${STEALTHVM_MAX_RAM_BELOW_4G:-}" ]]; then
        mrb4g="${STEALTHVM_MAX_RAM_BELOW_4G}"
    else
        local jitter_mib
        jitter_mib=$(( $(_seed_pick "$seed" 2 8) * 16 ))
        mrb4g=$(printf '0x%X' $(( ecam_base - 0x10000000 - (jitter_mib * 0x100000) )))
    fi
    (( $(printf '%d' "$mrb4g") < $(printf '%d' "$ecam_base") )) || die "max-ram-below-4g (${mrb4g}) >= ECAM_BASE (${ecam_base})"
    (( $(printf '%d' "$mrb4g") >= 0x40000000 )) || die "max-ram-below-4g (${mrb4g}) < 1 GiB"

    # ── D3: 64-bit hole (R5.1 N4 power-of-2 풀) ────────────
    local hole64_size
    if [[ -n "${STEALTHVM_PCI_HOLE64_SIZE:-}" ]]; then
        hole64_size="${STEALTHVM_PCI_HOLE64_SIZE}"
    else
        local -a hole64_gib_pool=( 32 64 128 )
        local gib="${hole64_gib_pool[$(_seed_pick "$seed" 3 ${#hole64_gib_pool[@]})]}"
        hole64_size=$(printf '0x%X' $(( gib * 0x40000000 )))
    fi

    # ── D1: etc/reserved-memory-end 억제 정책 (R5.1 N7) ────
    #   auto (기본) — pc.c 패치의 stealthvm_resmem_end_suppressed() 가 "on"
    #                 만 force-suppress 로 해석 → "auto" 는 스톡 그대로 (res_mem_end != 0
    #                 일 때만 fw_cfg 노출). 결과: reserved 가 없으면 자연스레 생략.
    #   on   — 항상 억제 (지문 위험, opt-in)
    #   off  — 스톡 동작 (명시)
    local no_resmem_end="${STEALTHVM_MEMLAYOUT_NO_RESMEM_END:-auto}"
    case "$no_resmem_end" in
        on|off|auto) ;;
        *) die "STEALTHVM_MEMLAYOUT_NO_RESMEM_END 는 on|off|auto (받음: ${no_resmem_end})" ;;
    esac
    if [[ "$no_resmem_end" == "on" ]]; then
        log_warn "STEALTHVM_MEMLAYOUT_NO_RESMEM_END=on — reserved 있어도 fw_cfg 억제."
        log_warn "  스톡 q35+reserved 와 불일치 → 지문 위험. 'auto' 권장."
    fi

    sudo tee "$ENV_FILE" >/dev/null <<EOF
# StealthVM R5.1 메모리 레이아웃 — 14-memory-layout-hardening.sh
# seed(trunc8)=${seed:0:8}  month=$(date -u +%Y%m)  host_vendor=${host_vendor}
# DO NOT COMMIT.
MEMLAYOUT_MONTH="$(date -u +%Y%m)"
MEMLAYOUT_SEED_PREFIX="${seed:0:8}"
MEMLAYOUT_HOST_VENDOR="${host_vendor}"

# ── D1 E820 overlay ──
STEALTHVM_MEMLAYOUT_SEED="${e820_seed}"
STEALTHVM_MEMLAYOUT_CSM="${STEALTHVM_MEMLAYOUT_CSM:-off}"
# 패치가 소비: on|off|auto. auto/off → 스톡; on → 강제 억제
STEALTHVM_MEMLAYOUT_NO_RESMEM_END="${no_resmem_end}"

# ── D3 MCFG/ECAM ──
STEALTHVM_ECAM_BASE="${ecam_base}"
STEALTHVM_ECAM_SIZE="${ecam_size}"

# ── D3 pc.c pcms->max_ram_below_4g / pci_hole64_size ──
STEALTHVM_MAX_RAM_BELOW_4G="${mrb4g}"
STEALTHVM_PCI_HOLE64_SIZE="${hole64_size}"
EOF
    sudo chmod 0644 "$ENV_FILE"

    log_ok "memlayout.env 생성: $ENV_FILE"
    log_info "  호스트 벤더     : ${host_vendor}"
    log_info "  ECAM            : ${ecam_base} (size=${ecam_size})"
    log_info "  max-ram-below-4g: ${mrb4g}"
    log_info "  pci-hole64-size : ${hole64_size}"
    log_info "  no-resmem-end   : ${no_resmem_end}"
}

apply_qemu_patches() {
    log_step "QEMU 메모리 레이아웃 패치 적용"
    if [[ "${QEMU_ACPI_BUILD:-false}" != "true" ]]; then
        log_info "QEMU_ACPI_BUILD=false — 패치 생략 (-global 경로만 활성)"
        return 0
    fi
    [[ -d "$QEMU_DIR" ]] || die "QEMU 소스 없음: $QEMU_DIR — 09 를 먼저 실행"
    [[ -f "$QEMU_DIR/hw/i386/pc.c" ]] || die "pc.c 없음"
    [[ -f "$QEMU_DIR/hw/pci-host/q35.c" ]] || die "q35.c 없음"
    if [[ -f "$STAMP_FILE" ]]; then
        log_info "이미 적용됨 — skip"
        return 0
    fi
    local patch_errors=0
    for p in "${PATCH_DIR}/e820-normalize.patch" "${PATCH_DIR}/pci-hole-randomize.patch"; do
        log_info "적용: $(basename "$p")"
        if ! (cd "$QEMU_DIR" && patch -p1 --dry-run --forward --fuzz=3 < "$p" >/dev/null 2>&1); then
            log_warn "dry-run 실패: $p — 소스 트리 비호환"
            patch_errors=$((patch_errors+1))
            continue
        fi
        if ! (cd "$QEMU_DIR" && patch -p1 --forward --fuzz=3 < "$p" >/dev/null 2>&1); then
            log_warn "적용 실패: $p"
            patch_errors=$((patch_errors+1))
            continue
        fi
        log_ok "  적용 OK: $(basename "$p")"
    done
    if (( patch_errors > 0 )); then
        log_warn "QEMU 메모리 패치 실패 ($patch_errors 건) — -global 폴백 활성"
        return 1
    fi
    touch "$STAMP_FILE"
    log_ok "QEMU 메모리 레이아웃 패치 완료"
}

install_systemd_overlay() {
    log_step "libvirtd QEMU 환경변수 overlay"
    sudo mkdir -p "$(dirname "$SYSTEMD_OVERLAY")"
    sudo tee "$SYSTEMD_OVERLAY" >/dev/null <<SYSD
# R5.1 메모리 레이아웃 — 14-memory-layout-hardening.sh
[Service]
EnvironmentFile=-${ENV_FILE}
SYSD
    sudo systemctl daemon-reload
    sudo systemctl try-restart libvirtd 2>/dev/null || log_warn "libvirtd 재시작 실패 — 수동 재시작 필요"
    log_ok "systemd overlay 설치: $SYSTEMD_OVERLAY"
}

rebuild_qemu_if_needed() {
    [[ "${QEMU_ACPI_BUILD:-false}" == "true" ]] || return 0
    log_step "QEMU 재빌드 필요성 확인"
    local bin="${OUTPUT_DIR}/bin/qemu-system-x86_64"
    local build="${QEMU_DIR}/build"
    if [[ ! -d "$build" ]]; then
        log_info "빌드 디렉토리 없음 — 09 가 처음 빌드 시 R5 패치 반영"
        return 0
    fi
    if [[ -f "$bin" && "$bin" -nt "$STAMP_FILE" ]]; then
        log_info "기존 바이너리 최신 — 재빌드 불필요"
        return 0
    fi
    (cd "$build" && make -j"$(nproc)") 2>&1 | tee "$BUILD_DIR/r5-memlayout-rebuild.log" || \
        die "QEMU 재빌드 실패"
    sudo make -C "$build" install
    log_ok "QEMU 재빌드 완료 → $bin"
}

verify() {
    log_step "R5.1 메모리 레이아웃 검증"
    if [[ -r "$ENV_FILE" ]]; then
        log_ok "env 파일 OK:"
        sed -n 's/^/   /p' "$ENV_FILE"
    else
        die "env 파일 누락: $ENV_FILE"
    fi
    if [[ "${QEMU_ACPI_BUILD:-false}" == "true" && -f "$QEMU_DIR/hw/i386/pc.c" ]]; then
        grep -q 'stealthvm_e820_apply' "$QEMU_DIR/hw/i386/pc.c" && log_ok "E820 심볼 확인" || log_warn "E820 심볼 미확인"
        grep -q 'stealthvm_apply_q35_env' "$QEMU_DIR/hw/pci-host/q35.c" && log_ok "q35 심볼 확인" || log_warn "q35 심볼 미확인"
    fi
}

main() {
    if [[ "${MEMLAYOUT_HARDENING:-false}" != "true" ]]; then
        log_info "R5 메모리 레이아웃 하드닝 비활성 (MEMLAYOUT_HARDENING=true)"
        return 0
    fi
    check_prerequisites
    if ! reuse_existing; then
        roll_memlayout
    fi
    apply_qemu_patches || true
    install_systemd_overlay
    rebuild_qemu_if_needed
    verify
    log_step "완료"
    log_info "다음 단계: 06-xml-generate.sh (XML 재생성 → virsh define)"
}

main "$@"
