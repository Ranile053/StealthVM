# shellcheck shell=bash
# 모듈 15-40 회귀 테스트의 공용 도우미. source 해서 쓴다. sandbox.sh 를 읽고 아래를 더한다.
#
#   install_module FILE...   install_copy 가 바꾸지 않는 host 경로와 root 확인까지 바꾼 사본.
#                            바뀌지 않은 host 경로가 하나라도 남으면 시험을 시작하지 않는다.
#   run_installed FILE [ARG...]  모듈이 $H 에 설치한 스크립트를 깨끗한 환경에서 실행한다.
#   snap DIR...              파일 목록과 내용 해시. 변경 여부를 비교할 때 쓴다.
#   link TARGET LINK         심볼릭 링크를 만든다. Git Bash 의 ln -s 는 기본 설정에서 사본을 만든다.
#
# host 를 바꿀 수 있는 명령은 모두 대역이다. 대역이 아닌 명령은 $H 안의 파일만 다룬다.
. "$(dirname -- "${BASH_SOURCE[0]}")/sandbox.sh"
# Modules 08/09/14/17/... invoke the standard `patch` tool on copies under $R/$H.
# It is not a host-changing service command, so allow it inside the strict PATH;
# every argument is still confined by the module's own source-tree checks.
allow_tool patch || setup_error "cannot add patch to the sandbox allowlist"

install_module() {
    local file left
    for file in "$@"; do
        # 고치기 전 커밋(VMTEST_REV)에 없는 새 라이브러리는 건너뛴다.
        if [[ -n "${VMTEST_REV:-}" ]] && ! git -C "$ROOT" cat-file -e "$VMTEST_REV:$file" 2>/dev/null; then continue; fi
        install_copy "$file"
        # $H 자체가 /run 이나 /var 아래일 수 있으므로 먼저 @H@ 로 바꿔 둔다.
        sed -i -E "s#$H#@H@#g
                   s#(^|[^A-Za-z0-9_./}@-])/(usr/local|usr/src|run|var/log|var/run|dev/cpu)(/|\\b)#\\1@H@/\\2\\3#g
                   s/\\$\\{EUID:-\\$\\(id -u\\)\\}/0/g; s/\\\$EUID\\b/0/g" "$R/$file"
        # 해가 없는 경로를 지우고도 남는 절대 경로가 있으면 멈춘다.
        left="$(sed -E 's#/usr/bin/env|/bin/(ba)?sh|/dev/(null|stdin|stdout|stderr|fd|tty)##g; /^[[:space:]]*(\#|\*|--)/d' "$R/$file" |
            grep -nE '(^|[^A-Za-z0-9_./}*?$@-])/(etc|sys|proc|boot|var|lib|opt|usr|run|dev|root|srv)(/|\b)' | head -n 3)"
        sed -i "s#@H@#$H#g" "$R/$file"
        [[ -z "$left" ]] || setup_error "$file 사본에 host 경로가 남아 있음: $left"
    done
}

# The MMIO tools run as the test user. Start the copy's absolute path walk
# at the synthetic host root so TMPDIR's ancestors are never trusted inputs.
install_mmio_tools() {
    local dir="$R/scripts/host"
    mkdir -p "$dir"
    source_of scripts/host/mmio_emulation_ctl.py >"$dir/mmio_emulation_ctl.py" || setup_error "missing MMIO ctl"
    source_of scripts/host/mmio_emulation_applier.py |
        sed "s#^PATH_ROOT = \"/\"#PATH_ROOT = \"$H\"#" >"$dir/mmio_emulation_applier.py" || setup_error "missing MMIO applier"
    grep -qF "PATH_ROOT = \"$H\"" "$dir/mmio_emulation_applier.py" || setup_error "MMIO applier root was not redirected"
}

run_installed() {
    local copy="installed/${1##*/}"
    mkdir -p "$R/installed"
    cp -- "$H$1" "$R/$copy" 2>/dev/null || { echo "설치되지 않음: $1" >"$S/out"; rc=127; return 0; }
    run "$copy" "${@:2}"
}

snap() { find "$@" -type f 2>/dev/null | LC_ALL=C sort | while IFS= read -r f; do printf '%s ' "$(stat -c %a -- "$f")"; sha256sum -- "$f"; done; }

link() { MSYS=winsymlinks:sys ln -s -- "$1" "$2" && [[ -L "$2" ]] || setup_error "심볼릭 링크를 만들 수 없음: $2"; }

# 소유자만 빼고 진짜 install 을 부른다. 폴더는 직접 만든다. Git Bash 의 install 은 0700 을 주지 못한다.
INSTALL_STUB='args=() mode=755 dir=""
while (($#)); do case "$1" in -o|-g) shift 2;; -m) mode="$2"; shift 2;; -d) dir=1; shift;; *) args+=("$1"); shift;; esac; done
if [[ -n "$dir" ]]; then mkdir -p -- "${args[@]}" && chmod "$mode" -- "${args[@]}"; exit; fi
exec "$(type -P -a install | tail -n 1)" -m "$mode" "${args[@]}"'
stub install "$INSTALL_STUB"
for name in chown modprobe rmmod depmod wrmsr rdmsr systemd-tmpfiles virsh make lsmod update-initramfs dracut; do stub "$name"; done
unset name
mkdir -p "$H/usr/local/sbin" "$H/etc/systemd/system" "$H/etc/modprobe.d" "$H/run" "$H/var/lib"
