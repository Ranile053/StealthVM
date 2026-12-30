#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════
#  모듈 39: 호스트 MMIO 판독 에뮬레이션 규칙 스테이징 (opt-in, QA)
#
#  VFIO 로 할당한 테스트 디바이스의 게스트 MMIO 판독을 결정적으로
#  재현하기 위한 in-kernel 규칙(patches/host-mmio/, CONFIG_KVM_VFIO_MMIO_EMU)
#  을 준비한다. 이 모듈은 커널 ioctl 을 직접 발행하지 않는다 — 실제
#  KVM_REGISTER_MMIO_READ_EMU 는 VM fd 를 쥔 특권 applier(VMM 훅)가
#  수행한다. 이 모듈은 scripts/host/mmio_emulation_ctl.py 를 불러 설정된 규칙
#  (blob 파일 + GPA 구간)을 모두 검증한 다음, 규칙 파일과 applier 가 소비할
#  JSON 매니페스트를 interface 디렉터리에 한 묶음으로 게시한다. 하나라도 잘못되면
#  이전 파일 집합이 그대로 남는다. 백업, 복원, 잠금은 도구가 맡는다.
#  기본값 OFF. HOST_MMIO_EMULATION="true" 일 때만 게시하고, 아니면 이 모듈이 게시한
#  파일을 치운다. 다른 곳에서 등록한 rule-*.json 은 지우거나 바꾸지 않는다.
# ═══════════════════════════════════════════════════════════════
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"
# Honor STEALTHVM_CONF so a direct `--module` run (and the regression test) can
# point at an alternate config, mirroring modules/40-edid-profile.sh.
load_config "${STEALTHVM_CONF:-$SCRIPT_DIR/stealthvm.conf}"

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
    local iface="${HOST_MMIO_EMULATION_INTERFACE_DIR:-/run/stealthvm/mmio-emu}" py

    if [[ "${HOST_MMIO_EMULATION:-false}" != "true" ]]; then
        log_info "호스트 MMIO 판독 에뮬레이션 비활성 (HOST_MMIO_EMULATION=false 기본값) — 스테이징 생략"
        log_info "활성화하려면 stealthvm.conf 에서 HOST_MMIO_EMULATION=true 및 HOST_MMIO_EMULATION_RULES 설정"
        [[ -d "$iface" ]] || return 0
        # 이전에 게시한 규칙이 남아 있으면 applier 가 계속 적용한다.
        py="$(pick_python)" || die "python 이 없어 이전 규칙을 정리하지 못함: $iface"
        "$py" -I "$CTL" --interface-dir "$iface" clean \
            || die "이전 규칙을 정리하지 못함 (위 오류 참고). applier 가 아직 적용할 수 있음: $iface"
        return 0
    fi

    log_step "호스트 MMIO 판독 에뮬레이션 규칙 스테이징 (QA)"
    py="$(pick_python)" || die "python 인터프리터를 찾을 수 없음 — $CTL 실행 불가"
    [[ -r "$CTL" ]] || die "제어 도구 없음: $CTL"

    # 규칙 배열 (미정의 허용). 각 원소는 key=value 토큰의 공백 구분 문자열:
    #   "gpa=0x.. size=.. blob=/path [flags=repeat,write-passthrough]
    #    [vfio_fd=N] [bdf=0000:01:00.0] [bar=N] [bar_offset=N] [sha256=HEX]
    #    [blob_len=N]"
    # 해석은 도구가 한다. 여기서 나누면 셸이 *, ? 를 파일 이름으로 확장한다.
    # HOST_MMIO_EMULATION_RESET=true(기본)는 이 모듈이 게시한 집합을 바꾸고, false 는 더한다.
    local -a args=(--interface-dir "$iface" apply --base "$SCRIPT_DIR")
    local spec
    [[ "${HOST_MMIO_EMULATION_RESET:-true}" == "true" ]] || args+=(--append)
    if declare -p HOST_MMIO_EMULATION_RULES >/dev/null 2>&1; then
        for spec in ${HOST_MMIO_EMULATION_RULES[@]+"${HOST_MMIO_EMULATION_RULES[@]}"}; do
            [[ -z "$spec" ]] || args+=("--rule=$spec")
        done
    fi
    "$py" -I "$CTL" "${args[@]}" \
        || die "규칙을 게시하지 못함 (위 오류 참고). 이전 규칙과 매니페스트는 그대로임: $iface"

    log_ok "스테이징 완료: $iface/manifest.json"
    log_warn "커널 적용은 이 모듈이 수행하지 않음 — VM fd 를 쥔 특권 applier 가"
    log_warn "  KVM_REGISTER_MMIO_READ_EMU ioctl 로 적용 (patches/host-mmio/ 참고)."
    log_warn "  전제: CONFIG_KVM_VFIO_MMIO_EMU=y 로 빌드된 커널, 대상 구간이 KVM 으로"
    log_warn "  트랩되는 MMIO (예: vfio-pci 의 x-no-mmap=on). 상세: docs/r23-host-mmio-emulation.md"
}

main "$@"

