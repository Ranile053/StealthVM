#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════
#  모듈 39: 호스트 MMIO 판독 에뮬레이션 규칙 스테이징 + applier/훅 설치 (opt-in, QA)
#
#  VFIO 로 할당한 테스트 디바이스의 게스트 MMIO 판독을 결정적으로
#  재현하기 위한 규칙을 준비한다. 모듈 08이 patches/kvm/host-mmio-read-emulation.patch 를
#  적용한다(Linux 7.3.11 x86_64, CONFIG_KVM_VFIO_MMIO_EMU=y).
#  VM ioctl 번호는 REGISTER 0xf0 / UNREGISTER 0xf1 / GET 0xf2 이다.
#
#  HOST_MMIO_EMULATION="true" 일 때:
#    1) 경로와 소유권을 확인하고 특권 applier, 훅 설정, libvirt QEMU 훅을 설치한다
#         /usr/local/sbin/stealthvm-mmio-applier           (0755)
#         /opt/stealthvm/mmio-applier-env                  (0600: VM_NAME, 경로, 실패 정책)
#         /etc/libvirt/hooks/qemu.d/90-stealthvm-mmio.sh   (0755)
#    2) scripts/host/mmio_emulation_ctl.py 로 설정된 규칙(blob 파일 + GPA 구간)을 모두
#       검증한 다음, 규칙 파일과 매니페스트를 interface 디렉터리에 한 묶음으로 게시한다.
#       하나라도 잘못되면 이전 파일 집합이 그대로 남고, 1) 도 되돌린다.
#    3) 게시한 결과를 applier 의 검사(check)로 다시 확인한다. 매니페스트와 규칙은 0600이다.
#       managed 에 있는 파일만 이 모듈이 관리한다. HOST_MMIO_EMULATION_RESET=false 로
#       추가하면 다른 규칙도 적용한다.
#  기본값 OFF. 비활성화하면 이 모듈이 설치하고 게시한 파일을 치운다. 다른 곳에서 등록한
#  rule-*.json 과 다른 훅 파일은 지우거나 바꾸지 않는다.
#
#  이 모듈은 실행 중인 게스트를 건드리지 않는다. 커널 ioctl 은 VM_NAME 게스트가 시작할 때
#  (started/begin) 또는 libvirt 데몬이 다시 연결할 때(reconnect/begin) 훅이 부르는 applier 가
#  요청한다. kvm_vm_ioctl 의 mm 검사 때문에 복제한 VM fd 만으로는 부족하다. applier 는
#  ptrace 권한으로 QEMU 의 주소 공간에서 호출한다. vfio_fd 는 항상 -1 이다.
#  /run/stealthvm/mmio-applier/vm-PID.json (0600) 에 부팅 ID, 시작 시각, 커널 핸들을 남긴다.
#  release/end 에는 종료한 프로세스의 상태만 정리한다. 재연결과 종료 훅은 항상 성공으로 끝난다.
#  mmap 된 BAR 에는 적용되지 않으며 VFIO 장치를 닫아도 규칙은 남는다. 자세한 절차와 제약은
#  docs/r23-host-mmio-emulation.md 를 참고한다.
#    HOST_MMIO_EMULATION_HOOK_POLICY   fail-safe(기본)  적용 실패를 기록하고 게스트는 계속 실행
#                                      fail-closed      시작할 때 실패하면 libvirt 에 오류 반환
# ═══════════════════════════════════════════════════════════════
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"
# shellcheck source=../lib/file-txn.sh
source "$SCRIPT_DIR/lib/file-txn.sh"
# Honor STEALTHVM_CONF so a direct `--module` run (and the regression test) can
# point at an alternate config, mirroring modules/40-edid-profile.sh.
load_config "${STEALTHVM_CONF:-$SCRIPT_DIR/stealthvm.conf}"
# applier 는 root 외에 누군가 쓸 수 있는 디렉터리의 규칙을 거부한다.
umask 022

CTL="$SCRIPT_DIR/scripts/host/mmio_emulation_ctl.py"
APPLIER_SRC="$SCRIPT_DIR/scripts/host/mmio_emulation_applier.py"
HOOK_SRC="$SCRIPT_DIR/templates/libvirt-hooks/qemu.d/90-stealthvm-mmio.sh"
APPLIER="/usr/local/sbin/stealthvm-mmio-applier"
HOOK="/etc/libvirt/hooks/qemu.d/90-stealthvm-mmio.sh"
HOOK_ENV="/opt/stealthvm/mmio-applier-env"
STATE_DIR="/run/stealthvm/mmio-applier"
MARK="StealthVM R23 ws2b"
ENV_HEADER="# $MARK: written by modules/39-host-mmio-emulation.sh"

# 설치할 실행 파일의 shebang 과 같은 Python 3 표준 라이브러리를 사용한다.
pick_python() {
    local cand
    for cand in python3 python; do
        if command -v "$cand" >/dev/null 2>&1 && "$cand" -I -c 'import sys; sys.exit(sys.version_info < (3, 8))' >/dev/null 2>&1; then
            printf '%s' "$cand"; return 0
        fi
    done
    return 1
}

exists() { [[ -e "$1" || -L "$1" ]]; }
is_ours() {
    local file="$1" header
    [[ -f "$file" && ! -L "$file" ]] || return 1
    if [[ "$file" != "$APPLIER_SRC" && "$file" != "$HOOK_SRC" ]]; then
        [[ -O "$file" && "$(stat -c %h -- "$file")" == 1 ]] || return 1
    fi
    case "$file" in
        "$HOOK_ENV") [[ "$(head -n 1 -- "$file")" == "$ENV_HEADER" ]]; return ;;
        "$APPLIER"|"$APPLIER_SRC") header="# scripts/host/mmio_emulation_applier.py -- $MARK" ;;
        "$HOOK"|"$HOOK_SRC") header="# templates/libvirt-hooks/qemu.d/90-stealthvm-mmio.sh -- $MARK" ;;
        *) return 1 ;;
    esac
    [[ "$(sed -n '2p' -- "$file")" == "$header" ]]
}

# ctl 과 file-txn 이 파일을 만들기 전에 설치 대상의 기존 경로를 전부 확인한다.
check_paths() {
    local py="$1" iface="$2"
    shift 2
    "$py" -I "$APPLIER_SRC" check-paths "$@" -- "$iface" "${APPLIER%/*}" "${HOOK_ENV%/*}" \
        "${HOOK%/*}" "$STATE_DIR" "${STEALTHVM_RUN_DIR:-/var/lib/stealthvm/run}" \
        || die "설치 또는 스테이징 경로 검사 실패"
}

# put MODE SRC DST: DST 를 한 번에 바꾼다. 이미 같으면 건드리지 않는다. libvirt 는 qemu.d 의 실행
# 가능한 파일을 모두 부르므로 임시 파일에는 실행 권한을 주지 않는다.
put() {
    local mode="$1" src="$2" dst="$3" dir tmp
    dir="$(dirname -- "$dst")"
    [[ -d "$dir" ]] || install -d -m 0755 -o root -g root "$dir" || return 1
    if [[ -f "$dst" && -O "$dst" && -G "$dst" && "$(stat -c %a -- "$dst")" == "$mode" ]] && cmp -s -- "$src" "$dst"; then return 0; fi
    tmp="$(mktemp "$dir/.stealthvm-mmio.XXXXXX")" || return 1
    if install -m 0600 -o root -g root "$src" "$tmp" && mv -fT -- "$tmp" "$dst" && chmod "$mode" -- "$dst"; then return 0; fi
    rm -f -- "$tmp"
    return 1
}

install_applier() {   # INTERFACE_DIR POLICY
    local file env_new
    for file in "$APPLIER_SRC" "$HOOK_SRC"; do
        is_ours "$file" || die "설치할 파일이 없거나 이 모듈의 파일이 아님: $file"
    done
    for file in "$APPLIER" "$HOOK" "$HOOK_ENV"; do
        if exists "$file" && ! is_ours "$file"; then
            die "이 모듈이 설치하지 않은 파일이라 덮어쓰지 않음: $file (옮긴 뒤 다시 실행하세요)"
        fi
    done
    txn_begin host-mmio
    txn_track "$APPLIER" "$HOOK_ENV" "$HOOK"
    env_new="$TXN_DIR/env"
    {   # 훅은 이 파일을 source 하지 않고 KEY= 뒤의 줄 전체를 값으로 읽는다
        printf '%s\n' "$ENV_HEADER"
        printf 'VM_NAME=%s\nINTERFACE_DIR=%s\nPOLICY=%s\n' "$VM_NAME" "$1" "$2"
    } >"$env_new" || die "훅 설정을 만들지 못함: $env_new"
    # 훅은 마지막이다. 부를 applier 와 설정이 먼저 있어야 한다.
    put 755 "$APPLIER_SRC" "$APPLIER" || die "applier 설치 실패: $APPLIER"
    "$APPLIER" abi >/dev/null || die "설치한 applier 를 실행할 수 없음: $APPLIER"
    put 600 "$env_new" "$HOOK_ENV" || die "훅 설정 설치 실패: $HOOK_ENV"
    put 755 "$HOOK_SRC" "$HOOK" || die "libvirt 훅 설치 실패: $HOOK"
}

remove_applier() {
    local file
    for file in "$HOOK" "$HOOK_ENV" "$APPLIER"; do      # 훅이 먼저 없어져야 새로 적용하지 않는다
        exists "$file" || continue
        if ! is_ours "$file"; then
            log_warn "이 모듈이 설치하지 않은 파일이라 그대로 둠: $file"
            continue
        fi
        require_root
        rm -f -- "$file" || die "제거 실패: $file"
        log_info "제거: $file"
    done
    # 상태 파일이 있으면 적용한 게스트가 있었다. 여기서 규칙을 빼면 실행 중인 드라이버가 갑자기 실제
    # 장치를 읽게 되므로 운영자가 정한다.
    if compgen -G "$STATE_DIR/vm-*.json" >/dev/null; then
        log_warn "이미 적용한 규칙은 해당 게스트가 종료할 때까지 남습니다. 지금 빼려면:"
        log_warn "  sudo python3 -I $APPLIER_SRC remove --domain <게스트>"
    fi
}

main() {
    local iface="${HOST_MMIO_EMULATION_INTERFACE_DIR:-/run/stealthvm/mmio-emu}" py
    local policy="${HOST_MMIO_EMULATION_HOOK_POLICY:-fail-safe}" new_hook=1

    if [[ "${HOST_MMIO_EMULATION:-false}" != "true" ]]; then
        log_info "호스트 MMIO 판독 에뮬레이션 비활성 (HOST_MMIO_EMULATION=false 기본값) — 스테이징 생략"
        log_info "활성화하려면 stealthvm.conf 에서 HOST_MMIO_EMULATION=true 및 HOST_MMIO_EMULATION_RULES 설정"
        if ! exists "$HOOK" && ! exists "$HOOK_ENV" && ! exists "$APPLIER" && ! exists "$iface"; then
            return 0
        fi
        require_root
        py="$(pick_python)" || die "python 이 없어 이전 규칙을 정리하지 못함: $iface"
        check_paths "$py" "$iface"
        remove_applier
        [[ -d "$iface" ]] || return 0
        "$py" -I "$CTL" --interface-dir "$iface" clean \
            || die "이전 규칙을 정리하지 못함 (위 오류 참고). applier 가 아직 적용할 수 있음: $iface"
        return 0
    fi

    log_step "호스트 MMIO 판독 에뮬레이션 규칙 스테이징 (QA)"
    require_root
    py="$(pick_python)" || die "python 인터프리터를 찾을 수 없음 — $CTL 실행 불가"
    [[ -r "$CTL" ]] || die "제어 도구 없음: $CTL"
    # 훅은 이 이름의 게스트에만 작용한다. 이름이 없으면 다른 게스트와 구별할 수 없다.
    case "${VM_NAME:-}" in
        "" | */* | . | .. | *[[:cntrl:]]*) die "VM_NAME='${VM_NAME:-}' 은 훅이 쓸 수 있는 게스트 이름이 아님" ;;
    esac
    case "$iface" in
        /*) [[ "$iface" != *[[:cntrl:]]* ]] || die "HOST_MMIO_EMULATION_INTERFACE_DIR 에 제어 문자가 있음" ;;
        *) die "HOST_MMIO_EMULATION_INTERFACE_DIR='$iface' 은 절대 경로여야 함 (훅은 다른 디렉터리에서 실행됨)" ;;
    esac
    case "$policy" in
        fail-safe | fail-closed) ;;
        *) die "HOST_MMIO_EMULATION_HOOK_POLICY='$policy' 는 fail-safe 또는 fail-closed 여야 함" ;;
    esac
    check_paths "$py" "$iface" "--domain=$VM_NAME"
    if exists "$HOOK"; then new_hook=0; fi

    # 아래에서 실패하면 (die) file-txn.sh 가 설치한 파일을 되돌린다.
    install_applier "$iface" "$policy"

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
    "$APPLIER" --interface-dir "$iface" check \
        || die "게시한 규칙을 applier 가 거부함 (위 오류 참고). 원인을 고친 뒤 다시 실행하세요: $iface"
    txn_commit

    log_ok "스테이징 완료: $iface/manifest.json"
    log_ok "applier 와 libvirt 훅 설치됨: 게스트 '$VM_NAME', 실패 정책 $policy"
    if (( new_hook )); then
        log_warn "libvirt 는 데몬이 시작할 때 훅이 있는지 확인합니다. 이 호스트의 첫 QEMU 훅이면"
        log_warn "  libvirtd (또는 virtqemud) 를 다시 시작하세요. 실행 중인 게스트는 유지됩니다."
    fi
    log_info "규칙은 다음 게스트 시작부터 적용됩니다. 실행 중이면: sudo $APPLIER --interface-dir $(printf '%q' "$iface") apply --domain=$(printf '%q' "$VM_NAME")"
    log_warn "전제: CONFIG_KVM_VFIO_MMIO_EMU=y 로 빌드된 7.3.11 커널, 대상 구간이 KVM 으로"
    log_warn "  트랩되는 MMIO (예: vfio-pci 의 x-no-mmap=on). 상세: docs/r23-host-mmio-emulation.md"
    [[ "$iface" != /run/* ]] || log_warn "$iface 는 재부팅하면 비워집니다. 재부팅 뒤 이 모듈을 다시 실행하세요."
}

main "$@"
