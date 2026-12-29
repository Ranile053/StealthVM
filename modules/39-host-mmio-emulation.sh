#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════
#  모듈 39: 호스트 MMIO 판독 에뮬레이션 규칙 스테이징 (opt-in, QA)
#
#  VFIO 로 할당한 테스트 디바이스의 게스트 MMIO 판독을 결정적으로
#  재현하기 위한 in-kernel 규칙(patches/host-mmio/, CONFIG_KVM_VFIO_MMIO_EMU)
#  을 준비한다. 이 모듈은 커널 ioctl 을 직접 발행하지 않는다 — 실제
#  KVM_REGISTER_MMIO_READ_EMU 는 VM fd 를 쥔 특권 applier(VMM 훅)가
#  수행한다. 이 모듈의 역할은 다음 두 가지로 한정된다:
#    1) 설정된 규칙(blob 파일 + GPA 구간)을 scripts/host/mmio_emulation_ctl.py
#       로 커널과 동일하게 검증(fail-closed)하고 interface 디렉터리에 스테이징
#    2) applier 가 소비할 JSON 매니페스트를 생성
#  기본값 OFF. HOST_MMIO_EMULATION="true" 일 때만 동작한다.
# ═══════════════════════════════════════════════════════════════
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"
load_config "$SCRIPT_DIR/stealthvm.conf"

CTL="$SCRIPT_DIR/scripts/host/mmio_emulation_ctl.py"

# 커널과 1:1 로 맞춘 interpreter 선택 (python → python3 순).
pick_python() {
    local cand
    for cand in python python3; do
        if command -v "$cand" >/dev/null 2>&1 && "$cand" -I -c 'import sys' >/dev/null 2>&1; then
            printf '%s' "$cand"; return 0
        fi
    done
    return 1
}

main() {
    if [[ "${HOST_MMIO_EMULATION:-false}" != "true" ]]; then
        log_info "호스트 MMIO 판독 에뮬레이션 비활성 (HOST_MMIO_EMULATION=false 기본값) — 스테이징 생략"
        log_info "활성화하려면 stealthvm.conf 에서 HOST_MMIO_EMULATION=true 및 HOST_MMIO_EMULATION_RULES 설정"
        return 0
    fi

    log_step "호스트 MMIO 판독 에뮬레이션 규칙 스테이징 (QA)"

    local py
    py="$(pick_python)" || die "python 인터프리터를 찾을 수 없음 — $CTL 실행 불가"
    [[ -r "$CTL" ]] || die "제어 도구 없음: $CTL"

    local iface="${HOST_MMIO_EMULATION_INTERFACE_DIR:-/run/stealthvm/mmio-emu}"
    mkdir -p "$iface" || die "interface 디렉터리 생성 실패: $iface (권한 확인; /run 하위는 root 필요)"
    log_ok "interface 디렉터리: $iface"

    # 재실행 멱등성: 이 모듈이 관리하는 규칙 파일만, 설정된 디렉터리 안에서만
    # 정리한 뒤 설정 전체를 다시 스테이징한다 (기본 true). 끄면 append 되어
    # 중복 구간은 도구가 overlap 으로 거부한다.
    if [[ "${HOST_MMIO_EMULATION_RESET:-true}" == "true" ]]; then
        local old
        for old in "$iface"/rule-*.json; do
            [[ -e "$old" ]] || continue
            rm -f "$old" || die "기존 규칙 파일 정리 실패: $old"
        done
        log_info "  기존 rule-*.json 정리 완료 (HOST_MMIO_EMULATION_RESET=true)"
    fi

    # 규칙 배열 (미정의 허용). 각 원소는 key=value 토큰의 공백 구분 문자열:
    #   "gpa=0x.. size=.. blob=/path [flags=repeat,write-passthrough]
    #    [vfio_fd=N] [bdf=0000:01:00.0] [bar=N] [bar_offset=N] [sha256=HEX]
    #    [blob_len=N]"
    local -a rules=()
    if declare -p HOST_MMIO_EMULATION_RULES >/dev/null 2>&1; then
        rules=("${HOST_MMIO_EMULATION_RULES[@]}")
    fi

    local staged=0 spec tok key val
    local gpa size blob flags vfio_fd bdf bar bar_offset sha256 blob_len
    for spec in "${rules[@]}"; do
        [[ -n "$spec" ]] || continue
        gpa=""; size=""; blob=""; flags=""; vfio_fd=""; bdf=""
        bar=""; bar_offset=""; sha256=""; blob_len=""
        for tok in $spec; do
            key="${tok%%=*}"; val="${tok#*=}"
            case "$key" in
                gpa)        gpa="$val" ;;
                size)       size="$val" ;;
                blob)       blob="$val" ;;
                flags)      flags="$val" ;;
                vfio_fd)    vfio_fd="$val" ;;
                bdf)        bdf="$val" ;;
                bar)        bar="$val" ;;
                bar_offset) bar_offset="$val" ;;
                sha256)     sha256="$val" ;;
                blob_len)   blob_len="$val" ;;
                *)          die "규칙 토큰 미인식: '$tok' (spec: $spec)" ;;
            esac
        done
        [[ -n "$gpa" && -n "$size" && -n "$blob" ]] \
            || die "규칙에 gpa/size/blob 필수: $spec"
        # blob 경로는 리포 루트 기준 상대 경로도 허용.
        [[ "$blob" == /* ]] || blob="$SCRIPT_DIR/$blob"

        local -a args=(--interface-dir "$iface" register --gpa "$gpa" --size "$size" --blob "$blob")
        [[ -n "$flags" ]]      && args+=(--flags "$flags")
        [[ -n "$vfio_fd" ]]    && args+=(--vfio-fd "$vfio_fd")
        [[ -n "$bdf" ]]        && args+=(--bdf "$bdf")
        [[ -n "$bar" ]]        && args+=(--bar "$bar")
        [[ -n "$bar_offset" ]] && args+=(--bar-offset "$bar_offset")
        [[ -n "$sha256" ]]     && args+=(--sha256 "$sha256")
        [[ -n "$blob_len" ]]   && args+=(--blob-len "$blob_len")

        # fail-closed: 도구가 거부하면(겹침/정렬/캡/체크섬 등) 모듈도 중단.
        "$py" -I "$CTL" "${args[@]}" >&2 \
            || die "규칙 스테이징 실패(도구가 거부): $spec — 위 오류 확인"
        staged=$(( staged + 1 ))
    done

    # 매니페스트 생성 (applier 가 소비).
    local manifest="$iface/manifest.json"
    "$py" -I "$CTL" --interface-dir "$iface" manifest --out "$manifest" \
        || die "매니페스트 생성 실패: $manifest"

    log_ok "스테이징 완료: 규칙 ${staged}개 → $iface (매니페스트: $manifest)"
    log_warn "커널 적용은 이 모듈이 수행하지 않음 — VM fd 를 쥔 특권 applier 가"
    log_warn "  KVM_REGISTER_MMIO_READ_EMU ioctl 로 적용 (patches/host-mmio/ 참고)."
    log_warn "  전제: CONFIG_KVM_VFIO_MMIO_EMU=y 로 빌드된 커널, 대상 구간이 KVM 으로"
    log_warn "  트랩되는 MMIO (예: vfio-pci 의 x-no-mmap=on). 상세: docs/r23-host-mmio-emulation.md"
}

main "$@"

