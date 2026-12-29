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

# M2(b): remove ONLY the files this module manages (rule-*.json + manifest.json)
# from an interface dir, leaving any operator-placed file untouched. Used on the
# disable path and as the base of a reset. No-op when the dir is absent.
mmio_clean_managed() {
    local dir="$1" removed=0 f
    [[ -d "$dir" ]] || return 0
    for f in "$dir"/rule-*.json "$dir/manifest.json"; do
        [[ -e "$f" ]] || continue
        rm -f "$f" && removed=$(( removed + 1 ))
    done
    printf '%s' "$removed"
}

main() {
    local iface="${HOST_MMIO_EMULATION_INTERFACE_DIR:-/run/stealthvm/mmio-emu}"

    if [[ "${HOST_MMIO_EMULATION:-false}" != "true" ]]; then
        log_info "호스트 MMIO 판독 에뮬레이션 비활성 (HOST_MMIO_EMULATION=false 기본값) — 스테이징 생략"
        log_info "활성화하려면 stealthvm.conf 에서 HOST_MMIO_EMULATION=true 및 HOST_MMIO_EMULATION_RULES 설정"
        # M2(b): clean managed rules + manifest so an applier cannot pick up
        # stale rules left by a previous enabled run. Managed files only.
        local _rm; _rm="$(mmio_clean_managed "$iface")"
        [[ "${_rm:-0}" != "0" ]] && log_info "비활성화: 관리 규칙/매니페스트 ${_rm}개 정리 ($iface)"
        return 0
    fi

    log_step "호스트 MMIO 판독 에뮬레이션 규칙 스테이징 (QA)"

    local py
    py="$(pick_python)" || die "python 인터프리터를 찾을 수 없음 — $CTL 실행 불가"
    [[ -r "$CTL" ]] || die "제어 도구 없음: $CTL"

    mkdir -p "$iface" || die "interface 디렉터리 생성 실패: $iface (권한 확인; /run 하위는 root 필요)"
    log_ok "interface 디렉터리: $iface"

    # M2(a)(c): stage + validate ALL new rules in a temp dir on the SAME
    # filesystem BEFORE touching the live rule set, then publish. If any rule is
    # rejected (overlap/cap/checksum/…), the live rules + manifest are left
    # exactly as they were — the pre-fix code removed the active rules first and
    # could die mid-way, stranding a partial rule set + stale manifest for the
    # applier. HOST_MMIO_EMULATION_RESET=true (default) replaces the managed set;
    # =false appends (the tool rejects duplicate/overlapping ranges).
    local stage
    stage="$(mktemp -d "$iface/.stage.XXXXXX")" \
        || die "스테이징 디렉터리 생성 실패: $iface (권한 확인; /run 하위는 root 필요)"
    # On ANY failure past this point (incl. a tool `die`), drop the staging dir
    # and leave the live set intact.
    trap 'rm -rf -- "$stage" 2>/dev/null || true' EXIT

    if [[ "${HOST_MMIO_EMULATION_RESET:-true}" != "true" ]]; then
        # Append mode: seed the staging dir with the current managed rules so the
        # tool sees them for overlap detection and handle numbering.
        local cur
        for cur in "$iface"/rule-*.json; do
            [[ -e "$cur" ]] || continue
            cp -p "$cur" "$stage/" || die "기존 규칙 복사 실패(append 모드): $cur"
        done
        log_info "  append 모드: 기존 규칙을 스테이징에 반영 (HOST_MMIO_EMULATION_RESET=false)"
    else
        log_info "  reset 모드: 관리 규칙 집합을 새로 구성 (HOST_MMIO_EMULATION_RESET=true)"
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

        # Stage into $stage (NOT the live $iface) so validation never disturbs
        # the active rule set.
        local -a args=(--interface-dir "$stage" register --gpa "$gpa" --size "$size" --blob "$blob")
        [[ -n "$flags" ]]      && args+=(--flags "$flags")
        [[ -n "$vfio_fd" ]]    && args+=(--vfio-fd "$vfio_fd")
        [[ -n "$bdf" ]]        && args+=(--bdf "$bdf")
        [[ -n "$bar" ]]        && args+=(--bar "$bar")
        [[ -n "$bar_offset" ]] && args+=(--bar-offset "$bar_offset")
        [[ -n "$sha256" ]]     && args+=(--sha256 "$sha256")
        [[ -n "$blob_len" ]]   && args+=(--blob-len "$blob_len")

        # fail-closed: 도구가 거부하면(겹침/정렬/캡/체크섬 등) 모듈도 중단
        # (스테이징 디렉터리만 폐기, 활성 규칙은 그대로).
        "$py" -I "$CTL" "${args[@]}" >&2 \
            || die "규칙 스테이징 실패(도구가 거부): $spec — 위 오류 확인"
        staged=$(( staged + 1 ))
    done

    # 매니페스트를 스테이징 디렉터리에서 생성 (아직 publish 전).
    "$py" -I "$CTL" --interface-dir "$stage" manifest --out "$stage/manifest.json" \
        || die "매니페스트 생성 실패: $stage/manifest.json"

    # M2(c): publish. Validation already succeeded, so now swap atomically-ish:
    # remove the applier's ENTRY POINT (manifest.json) FIRST so it never
    # references a half-swapped rule set, replace the managed rule files, then
    # move the validated manifest in LAST. During the swap window the dir has no
    # manifest, so the applier treats it as "nothing to apply" rather than acting
    # on an inconsistent set.
    rm -f "$iface/manifest.json"
    rm -f "$iface"/rule-*.json
    local f
    for f in "$stage"/rule-*.json; do
        [[ -e "$f" ]] || continue
        mv -f "$f" "$iface/" || die "규칙 publish 실패: $f"
    done
    mv -f "$stage/manifest.json" "$iface/manifest.json" || die "매니페스트 publish 실패"

    rm -rf -- "$stage"; trap - EXIT

    log_ok "스테이징 완료: 규칙 ${staged}개 → $iface (매니페스트: $iface/manifest.json)"
    log_warn "커널 적용은 이 모듈이 수행하지 않음 — VM fd 를 쥔 특권 applier 가"
    log_warn "  KVM_REGISTER_MMIO_READ_EMU ioctl 로 적용 (patches/host-mmio/ 참고)."
    log_warn "  전제: CONFIG_KVM_VFIO_MMIO_EMU=y 로 빌드된 커널, 대상 구간이 KVM 으로"
    log_warn "  트랩되는 MMIO (예: vfio-pci 의 x-no-mmap=on). 상세: docs/r23-host-mmio-emulation.md"
}

main "$@"

