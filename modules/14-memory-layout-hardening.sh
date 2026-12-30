#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════
#  모듈 14: KVM/QEMU 메모리 레이아웃 하드닝 (R5.1 D1 + D3)
#
#  R5 → R5.1:
#   • ECAM base 풀을 호스트 CPU 벤더(Intel/AMD) 로 분리
#   • pci-hole64-size 를 power-of-2 (32/64/128 GiB) 로 한정
#   • STEALTHVM_MEMLAYOUT_NO_RESMEM_END tri-state (on|off|auto)
#
#  순서: env → QEMU 패치 → 재빌드·설치 → 설치 기록 → libvirtd overlay.
#  앞 단계가 실패하면 뒤 단계로 가지 않고, 바꾼 것을 모두 실행 전으로 되돌린다.
#  회귀 테스트: tests/check-qemu-memory-rebuild.sh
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
SYSTEMD_OVERLAY="/etc/systemd/system/libvirtd.service.d/50-stealthvm-memlayout.conf"
QEMU_BIN="$OUTPUT_DIR/bin/qemu-system-x86_64"

# 모듈 09 도 이 두 패치를 같은 순서와 fuzz 로 적용한다. *.rej/*.orig 는 남기지 않는다.
MEMORY_PATCHES=( "$PATCH_DIR/e820-normalize.patch" "$PATCH_DIR/pci-hole-randomize.patch" )
PATCH_FLAGS=( -p1 --fuzz=3 -r - --no-backup-if-mismatch )
PATCHED_FILES=()   # 두 패치가 고치는 파일 (QEMU_DIR 기준). apply_qemu_patches 가 채운다

# ── 롤백 상태 ────────────────────────────────────────────────
# env 파일, overlay, 설치된 QEMU 와 그 기록은 서로 맞아야 한다. begin_undo 와
# commit_undo 사이에서는 어떻게 끝나든 실행 전 상태로 되돌린다.
# errexit 뒤의 EXIT 트랩은 실패한 함수의 지역 변수를 볼 수 없어 전역에 둔다.
UNDO_DIR=""              # 사본 위치. 원래 경로를 그대로 이어 붙인 이름으로 저장한다
UNDO_PATHS=()            # 저장한 경로 (저장 순서)
declare -A UNDO_HAD=()   # 경로 → 1 사본 있음, 0 원래 없던 경로
LIBVIRTD_ACTIVE=0        # 실행 전에 libvirtd 가 떠 있었는지
SYSTEMD_TOUCHED=0        # overlay 를 반영하려고 systemd 를 호출했는지

# Legacy pool — roll_memlayout 이 벤더 매칭 풀을 런타임에 계산.
ECAM_BASE_POOL=( 0x60000000 0x70000000 0x80000000 0x90000000 0xA0000000 0xC0000000 0xD0000000 )
ECAM_SIZE_POOL=( 0x10000000 0x08000000 0x04000000 )

begin_undo() {
    local state_dir="${ENV_FILE%/*}"
    sudo mkdir -p "$state_dir"
    UNDO_DIR="$(sudo mktemp -d "$state_dir/memlayout-undo.XXXXXX")" \
        || die "백업 디렉토리 생성 실패: $state_dir"
    log_info "변경 전 사본: $UNDO_DIR (끝나면 삭제. 강제 종료나 정전 시 여기서 수동 복구)"
    if sudo systemctl is-active --quiet libvirtd 2>/dev/null; then LIBVIRTD_ACTIVE=1; fi
    # 시그널도 잡으면 bash 는 실행 중인 make 나 install 이 끝난 뒤에 종료한다. 그
    # 명령이 아직 읽고 쓰는 파일을 롤백이 건드리지 않는다. Ctrl-C 는 그 명령에도
    # 전달되므로 바로 멈춘다.
    trap 'undo_all || true' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
}

# 바꾸기 전에 파일이나 디렉토리를 저장한다. 롤백은 "없던 경로"를 지우므로, 없다는
# 것은 조회 실패로 짐작하지 않고 따로 확인한다.
save_for_undo() {
    local path="$1" copy="$UNDO_DIR$1"
    if sudo test -e "$path"; then
        sudo mkdir -p "${copy%/*}" || die "백업 실패: $path"
        if sudo test -d "$path"; then
            sudo cp -a --reflink=auto -- "$path/." "$copy"
        else
            sudo cp -aL -- "$path" "$copy"
        fi || die "백업 실패: $path"
        UNDO_HAD["$path"]=1
    elif sudo test ! -e "$path" && sudo test ! -L "$path"; then
        UNDO_HAD["$path"]=0
    else
        die "상태 확인 실패: $path"
    fi
    UNDO_PATHS+=("$path")
}

undo_path() {
    local path="$1" copy="$UNDO_DIR$1"
    if [[ "${UNDO_HAD["$path"]}" == 0 ]]; then
        sudo rm -rf -- "${path:?}"
    elif sudo test -d "$copy"; then
        # 새로 생긴 파일도 없앤다. 실행 중인 VM 은 열어 둔 파일을 계속 쓴다.
        sudo find "$path/" -mindepth 1 -delete && sudo cp -a -- "$copy/." "$path/"
    elif [[ "$path" != "$QEMU_DIR"/* ]]; then
        sudo cp -a -- "$copy" "$path"
    elif ! sudo cmp -s -- "$copy" "$path"; then
        # 패치된 소스로 만든 .o 는 원래 소스보다 새것이다. 시각을 갱신하지 않으면
        # 다음 빌드가 그 .o 를 그대로 링크한다.
        sudo cp -a -- "$copy" "$path" && sudo touch -- "$path"
    fi
}

undo_all() {
    trap '' HUP INT TERM
    local i path failed=0
    log_err "모듈 14 중단 — 바꾼 파일과 서비스 설정 롤백 시작"
    for (( i = ${#UNDO_PATHS[@]} - 1; i >= 0; i-- )); do
        path="${UNDO_PATHS[i]}"
        if undo_path "$path"; then
            log_info "  복원 확인: $path"
        else
            log_err "  복원 실패: $path"
            failed=1
        fi
    done
    if (( SYSTEMD_TOUCHED )); then
        if ! sudo systemctl daemon-reload; then
            log_err "  systemd daemon-reload 실패 — 수동 실행 필요"
            failed=1
        elif (( LIBVIRTD_ACTIVE )) && ! sudo systemctl restart libvirtd; then
            log_err "  이전 설정으로 libvirtd 재시작 실패 — 수동 확인 필요"
            failed=1
        fi
    fi
    if (( failed )); then
        log_err "롤백 불완전 — 위 항목 수동 확인 필요. 사본: $UNDO_DIR"
        return 1
    fi
    sudo rm -rf -- "${UNDO_DIR:?}" || log_warn "  사본 정리 실패: $UNDO_DIR"
    log_warn "롤백 완료 — env, overlay, QEMU 설치본이 실행 전과 같음"
}

commit_undo() {
    trap - EXIT HUP INT TERM
    sudo rm -rf -- "${UNDO_DIR:?}" || log_warn "사본 정리 실패: $UNDO_DIR"
}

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
    save_for_undo "$ENV_FILE"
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

# 패치가 고치는 파일을 -p1 기준 경로로 출력한다. CRLF 패치도 읽는다.
patch_targets() {
    awk '{ sub(/\r$/, "") }
         /^(---|\+\+\+) / && $2 != "/dev/null" { sub(/^[^\/]+\//, "", $2); if (!seen[$2]++) print $2 }' "$@"
}

# $2 이후의 패치(적용 순서) 중 소스 트리 $1 에 이미 있는 것의 이름을 출력한다.
# 정방향 dry-run 은 fuzz 3 에서 삽입 전용 hunk 를 두 번 받아들일 수 있어 근거가 되지
# 못한다. 대상 파일의 사본에서, 뒤에 쌓인 패치부터 거꾸로 벗겨지는지를 본다.
applied_patches() (
    tree="$1"
    shift
    series=("$@")
    scratch="$(mktemp -d "${TMPDIR:-/tmp}/memlayout-probe.XXXXXX")" || exit 1
    trap 'rm -rf -- "$scratch"' EXIT
    for f in "${PATCHED_FILES[@]}"; do
        [[ -e "$tree/$f" ]] || continue
        mkdir -p "$scratch/$(dirname "$f")" && cp "$tree/$f" "$scratch/$f" || exit 1
    done
    for (( i = ${#series[@]} - 1; i >= 0; i-- )); do
        if patch -d "$scratch" "${PATCH_FLAGS[@]}" -R -f --dry-run < "${series[i]}" >/dev/null 2>&1 \
            && patch -d "$scratch" "${PATCH_FLAGS[@]}" -R -f < "${series[i]}" >/dev/null 2>&1; then
            printf '%s\n' "${series[i]##*/}"
        fi
    done
)

# 맞지 않는 패치는 오류다. 건너뛰고 계속하면 패치 없는 QEMU 에 맞지 않는 설정이 남는다.
apply_qemu_patches() {
    log_step "QEMU 메모리 레이아웃 패치 적용"
    [[ -d "$QEMU_DIR" ]] || die "QEMU 소스 없음: $QEMU_DIR — 09 를 먼저 실행"
    [[ -f "$QEMU_DIR/hw/i386/pc.c" ]] || die "pc.c 없음"
    [[ -f "$QEMU_DIR/hw/pci-host/q35.c" ]] || die "q35.c 없음"

    local p f in_tree out
    mapfile -t PATCHED_FILES < <(patch_targets "${MEMORY_PATCHES[@]}")
    (( ${#PATCHED_FILES[@]} > 0 )) || die "패치 대상 파일을 읽을 수 없음: $PATCH_DIR"
    in_tree="$(applied_patches "$QEMU_DIR" "${MEMORY_PATCHES[@]}")" \
        || die "패치 적용 여부 확인 실패: $QEMU_DIR"
    for f in "${PATCHED_FILES[@]}"; do
        save_for_undo "$QEMU_DIR/$f"
    done
    for p in "${MEMORY_PATCHES[@]}"; do
        if grep -qxF -- "${p##*/}" <<<"$in_tree"; then
            log_info "  이미 적용됨 (모듈 09 또는 이전 실행): ${p##*/}"
            continue
        fi
        if ! out="$(patch -d "$QEMU_DIR" "${PATCH_FLAGS[@]}" --forward --dry-run < "$p" 2>&1 \
                && patch -d "$QEMU_DIR" "${PATCH_FLAGS[@]}" --forward < "$p" 2>&1)"; then
            printf '%s\n' "$out" >&2
            die "QEMU 메모리 패치 적용 실패: ${p##*/} (위 patch 출력 참조). 소스가 QEMU ${QEMU_VERSION} 과 다르거나 이전 판의 패치가 들어 있으면 소스를 새로 풀고 09 부터 실행. 패치 없이 -global 경로만 쓰려면 QEMU_ACPI_BUILD=false"
        fi
        log_ok "  적용 OK: ${p##*/}"
    done
    log_ok "QEMU 메모리 레이아웃 패치 완료"
}

# AR-39: the record that the deploy step compares path and hash with. "invalid" as
# $1 matches no binary: it stands there while an install replaces files, so one that
# is interrupted leaves no record that still looks valid.
# Modules 09 and 14 install to the same place and carry the same copy of this
# function (compared by tests/check-qemu-memory-rebuild.sh).
write_qemu_manifest() {
    {
        printf 'qemu_acpi_binary=%s\n'  "$OUTPUT_DIR/bin/qemu-system-x86_64"
        printf 'qemu_acpi_sha256=%s\n'  "$1"
        printf 'qemu_acpi_version=%s\n' "$QEMU_VERSION"
        printf 'recorded_at=%s\n'       "$(date -Iseconds)"
    } | sudo tee "$OUTPUT_DIR/.qemu-acpi-manifest" >/dev/null \
        || die "QEMU 설치 기록 작성 실패: $OUTPUT_DIR/.qemu-acpi-manifest"
    sudo chmod 0644 "$OUTPUT_DIR/.qemu-acpi-manifest" 2>/dev/null || true
}

# 설치된 바이너리가 지금의 소스로 만든 것이고, 기록도 그 바이너리를 가리키는가.
installed_qemu_is_current() {
    local record="$OUTPUT_DIR/.qemu-acpi-manifest" f hash
    [[ -x "$QEMU_BIN" && -r "$record" ]] || return 1
    for f in "${PATCHED_FILES[@]}"; do
        [[ "$QEMU_BIN" -nt "$QEMU_DIR/$f" ]] || return 1
    done
    hash="$(sha256sum "$QEMU_BIN" | awk '{print $1}')" || return 1
    grep -qxF -- "qemu_acpi_binary=$QEMU_BIN" "$record" \
        && grep -qxF -- "qemu_acpi_sha256=$hash" "$record"
}

rebuild_qemu_if_needed() {
    log_step "QEMU 재빌드 필요성 확인"
    local build="${QEMU_DIR}/build" hash
    if [[ ! -d "$build" ]]; then
        log_info "빌드 디렉토리 없음 — 09 가 처음 빌드 시 R5 패치 반영"
        return 0
    fi
    if installed_qemu_is_current; then
        log_info "기존 바이너리 최신, 설치 기록 일치 — 재빌드 불필요"
        return 0
    fi
    # 09 가 도중에 실패한 소스를 빌드하면 패치가 빠진 QEMU 가 정상으로 기록된다.
    [[ -e "$QEMU_DIR/.stealthvm-ready" ]] \
        || die "모듈 09 가 끝까지 준비한 소스가 아님: $QEMU_DIR — 09 를 성공할 때까지 실행한 뒤 다시 실행"
    (cd "$build" && make -j"$(nproc)") 2>&1 | tee "$BUILD_DIR/r5-memlayout-rebuild.log" || \
        die "QEMU 재빌드 실패 (로그: $BUILD_DIR/r5-memlayout-rebuild.log)"

    # make install 은 펌웨어까지 모두 다시 쓴다. 기록을 포함해 통째로 저장한다.
    save_for_undo "$OUTPUT_DIR"
    sudo mkdir -p "$OUTPUT_DIR"
    write_qemu_manifest invalid
    sudo make -C "$build" install || die "QEMU 설치 실패"
    [[ -x "$QEMU_BIN" ]] || die "QEMU 빌드 산출물 없음/비실행: $QEMU_BIN"
    hash="$(sha256sum "$QEMU_BIN" | awk '{print $1}')" || die "QEMU 해시 계산 실패: $QEMU_BIN"
    write_qemu_manifest "$hash"
    log_ok "QEMU 재빌드 완료 → $QEMU_BIN (sha256=${hash:0:16}…, 설치 기록 갱신)"
}

install_systemd_overlay() {
    log_step "libvirtd QEMU 환경변수 overlay"
    save_for_undo "$SYSTEMD_OVERLAY"
    sudo mkdir -p "$(dirname "$SYSTEMD_OVERLAY")"
    sudo tee "$SYSTEMD_OVERLAY" >/dev/null <<SYSD
# R5.1 메모리 레이아웃 — 14-memory-layout-hardening.sh
[Service]
EnvironmentFile=-${ENV_FILE}
SYSD
    SYSTEMD_TOUCHED=1
    sudo systemctl daemon-reload || die "systemd daemon-reload 실패"
    if (( LIBVIRTD_ACTIVE )); then
        sudo systemctl try-restart libvirtd || die "libvirtd 재시작 실패 — overlay 를 되돌리고 이전 설정으로 다시 시작"
    else
        log_warn "libvirtd 가 실행 중이 아님 — overlay 는 다음 시작 때 적용됨"
    fi
    log_ok "systemd overlay 설치: $SYSTEMD_OVERLAY"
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
    begin_undo
    if ! reuse_existing; then
        roll_memlayout
    fi
    if [[ "${QEMU_ACPI_BUILD:-false}" == "true" ]]; then
        apply_qemu_patches
        rebuild_qemu_if_needed
    else
        log_info "QEMU_ACPI_BUILD=false — 패치와 재빌드 생략 (-global 경로만 활성)"
    fi
    # 마지막에 적용: 실행 중인 서비스는 앞 단계가 모두 성공한 뒤에만 건드린다.
    install_systemd_overlay
    verify
    commit_undo
    log_step "완료"
    log_info "다음 단계: 06-xml-generate.sh (XML 재생성 → virsh define)"
}

main "$@"
