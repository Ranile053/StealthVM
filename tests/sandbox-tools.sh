# shellcheck shell=bash
# 시험 대상 모듈이 host 명령에 닿지 않게 하는 PATH 를 만든다. sandbox.sh, domain-sandbox.sh 와
# 모듈을 직접 실행하는 테스트가 source 해서 쓴다.
#
# 원래 PATH 를 뒤에 붙이면 대역을 빠뜨린 명령(cpupower, modprobe, systemctl 등)이 host 에서
# 실행된다. 권한 있는 CI 에서는 실제 거버너나 커널 모듈이 바뀐다 (H3). 그래서 PATH 에는
# 대역 디렉터리와 아래 허용 목록만 넣는다.
#
#   strict_tools DIR   DIR/tools 와 DIR/bash_env 를 만든다. 대역은 DIR/bin 에 두고, 모듈은 다음
#                      환경에서 실행한다:  PATH="DIR/bin:DIR/tools" BASH_ENV="DIR/bash_env"
#   allow_tool NAME    host 를 바꾸지 않는 명령을 더 허용한다. host 에 없으면 1.
#   DIR/unregistered   대역도 허용 목록도 아닌 명령과 DIR 밖을 고치려던 호출의 기록.
#                      테스트는 이 파일이 있으면 실패해야 한다 (strict_violations).
#
# `command -v` 로 찾기만 하는 명령은 "설치되지 않음" 으로 보이고 기록되지 않는다.
#
# 모듈이 어떤 명령을 쓰는지 미리 정할 수 없는 테스트는 deny_host_tools 를 쓴다. 허용 목록보다 약하다.

# 읽기만 하거나 표준 출력에 쓰는 명령
_STRICT_READ=(awk base64 basename bash cat cksum cmp comm cut cygpath date diff dirname echo egrep env expr
    false find fold gawk git grep head id join ls mawk md5sum nproc od paste printf pwd readlink realpath
    seq sh sha256sum sleep sort stat tac tail test timeout tr true uname uniq wc xargs)
# 파일을 고치는 명령. DIR 밖의 절대 경로나 `..` 를 받으면 실행하지 않는다.
_STRICT_WRITE=(chmod cp dd install ln mkdir mkfifo mktemp mv rm rmdir sed tee touch truncate)

# Windows 의 심볼릭 링크는 사본이 되고 사본은 DLL 을 찾지 못한다. 그래서 감싸는 스크립트를 쓴다.
# bash 가 직접 부를 때는 bash_env 의 hash 표가 원래 파일을 바로 가리켜 그 비용이 없다.
_strict_link() {
    local real path=""
    real="$(type -P "$1")" || return 1
    if [[ "$OSTYPE" == msys* || "$OSTYPE" == cygwin* ]]; then
        # Windows 용 git 은 자식을 띄울 때 PATH 에서 sh.exe 와 git-upload-pack 을 찾는다.
        if [[ "$1" == git ]]; then path="PATH=\"${real%/*}:/usr/bin:\$PATH\" "; fi
        printf '#!/bin/sh\n%sexec "%s" "$@"\n' "$path" "$real" >"$_STRICT_DIR/tools/$1" &&
            chmod +x "$_STRICT_DIR/tools/$1" || return 1
    else
        ln -s -- "$real" "$_STRICT_DIR/tools/$1" || return 1
    fi
    [[ -n "$path" ]] || printf 'hash -p %q %q\n' "$real" "$1" >>"$_STRICT_DIR/bash_env"
}

_strict_guard() {
    local real
    real="$(type -P "$1")" || return 1
    { printf '#!/bin/sh\nroot="%s" name="%s" real="%s"\n' "$_STRICT_DIR" "$1" "$real"; cat <<'SH'; } >"$_STRICT_DIR/tools/$1"
refuse() {
    printf '%s\n' "$name $*" >>"$root/unregistered"
    printf 'sandbox: refused: %s\n' "$name $*" >&2
    exit 126
}
# sed 의 스크립트도 / 로 시작할 수 있다. 제자리 편집에서 실제로 있는 파일만 본다.
if [ "$name" = sed ]; then
    case " $* " in *" -i"*|*" --in-place"*|*" -Ei"*|*" -ni"*) ;; *) exec "$real" "$@" ;; esac
fi
for arg in "$@"; do
    path="$arg"
    case "$arg" in [!/]*=/*) path="${arg#*=}" ;; esac
    if [ "$name" = sed ] && [ ! -e "$path" ]; then continue; fi
    case "$path" in
        ..|../*|*/..|*/../*) refuse "$@" ;;
        "$root"|"$root"/*|/dev/null|/dev/zero|/dev/urandom|/dev/std*|/dev/fd/*) ;;
        /*) refuse "$@" ;;
    esac
done
exec "$real" "$@"
SH
    chmod +x "$_STRICT_DIR/tools/$1"
}

allow_tool() {
    _strict_link "$1" && printf 'source %q\n' "$_STRICT_DIR/bash_env.stubs" >>"$_STRICT_DIR/bash_env"
}

strict_tools() {
    local tool
    _STRICT_DIR="$1"
    mkdir -p "$_STRICT_DIR/tools" "$_STRICT_DIR/bin" || return 1
    # bash 는 PATH 에서 명령을 찾지 못하면 command_not_found_handle 을 부른다. 모듈이
    # `2>/dev/null || true` 로 감춘 호출도 여기서 남는다. strict_exec 는 sudo 대역이 쓴다:
    # 옵션과 env 의 대입을 건너뛴 실제 명령을 확인하고 DIR 밖의 절대 경로를 거부한다.
    { printf '_strict_root=%q\n' "$_STRICT_DIR"; cat <<'SH'; } >"$_STRICT_DIR/bash_env"
command_not_found_handle() {
    printf '%s\n' "$*" >>"$_strict_root/unregistered"
    printf 'sandbox: %s: not a stub and not on the allowlist\n' "$1" >&2
    return 127
}
strict_exec() {
    local arg command=""
    for arg in "$@"; do
        case "$arg" in
            /dev/null|"$_strict_root"|"$_strict_root"/*) ;;
            /*) printf 'sudo %s\n' "$*" >>"$_strict_root/unregistered"
                printf 'sandbox: refused: sudo %s\n' "$*" >&2
                exit 99 ;;
        esac
    done
    for arg in "$@"; do
        case "$arg" in env|-*|*=*) ;; *) command="$arg"; break ;; esac
    done
    if [[ -z "$command" ]] || ! type -P -- "$command" >/dev/null; then
        command_not_found_handle "sudo $*"
        exit 127
    fi
    exec "$@"
}
SH
    for tool in "${_STRICT_READ[@]}"; do _strict_link "$tool" || true; done
    for tool in "${_STRICT_WRITE[@]}"; do _strict_guard "$tool" || true; done
    # 대역이 있는 이름은 hash 표에서 뺀다. 표는 PATH 보다 먼저 쓰인다.
    { printf 'for _strict_name in %q/bin/*; do hash -d "${_strict_name##*/}" 2>/dev/null || :; done\n' "$_STRICT_DIR"
      printf 'unset _strict_name\n'; } >"$_STRICT_DIR/bash_env.stubs"
    printf 'source %q\n' "$_STRICT_DIR/bash_env.stubs" >>"$_STRICT_DIR/bash_env"
}

# deny_host_tools DIR: host 를 바꾸는 명령을 거부하는 대역을 DIR 에 만들어 PATH 맨 앞에 둔다. 테스트의
# 대역은 이 뒤에 만들어 그 앞에 붙인다. host 에 있는 명령만 만들므로, 없는 명령은 그대로 "설치되지
# 않음" 으로 보인다. sudo 는 권한을 올리지 않고 같은 PATH 로 실행한다. 거부한 호출은 표준 오류와
# DIR/refused 에 남는다. 절대 경로로 부르는 명령과 sandbox 밖의 파일 쓰기는 막지 못한다.
_STRICT_DENY=(aa-complain aa-disable aa-enforce apparmor_parser apt apt-get bootctl chcon cpupower depmod dkms dnf
    dpkg dracut driverctl ethtool firewall-cmd groupadd grub-mkconfig grub2-mkconfig grubby halt hwclock insmod ip
    iptables irqbalance kexec kmod ldconfig losetup mkinitcpio modprobe mount nft nmcli pacman pkexec poweroff
    qemu-img reboot renice restorecon rmmod rpm semanage service setenforce setpci shutdown swapoff swapon swtpm
    swtpm_setup sysctl systemctl timedatectl tpm2_clear tpm2_nvdefine tpm2_nvwrite tuned-adm udevadm umount
    update-grub update-initramfs useradd usermod virsh virt-install wrmsr yum zypper chown chgrp)
deny_host_tools() {
    local name
    mkdir -p "$1" || return 1
    for name in "${_STRICT_DENY[@]}"; do
        type -P "$name" >/dev/null || continue
        printf '#!/bin/sh\necho "%s $*" >>"%s/refused"\necho "sandbox: refused: %s $*" >&2\nexit 126\n' \
            "$name" "$1" "$name" >"$1/$name" && chmod +x "$1/$name" || return 1
    done
    if type -P sudo >/dev/null; then
        cat >"$1/sudo" <<'SH' && chmod +x "$1/sudo" || return 1
#!/bin/sh
while [ $# -gt 0 ]; do
    case "$1" in -u|-g|-p) shift 2 ;; --) shift; break ;; -*) shift ;; *) break ;; esac
done
[ $# -eq 0 ] || exec env "$@"
SH
    fi
    PATH="$1:$PATH"
}

# ── 가짜 PCI 트리 (lib/resource-checks.sh 의 check_vfio_devices) ─────────
# Windows 파일 이름에는 콜론을 쓸 수 없어 장치 디렉터리는 0000_01_00.0 형식으로 만든다. 그 이름을
# 읽도록 사본을 고친다. 인자: lib/resource-checks.sh 의 사본
fake_pci_names() {
    sed -i -e 's#pci = root / addr$#pci = root / addr.replace(":", "_")#' \
        -e 's#{p\.name for p in#{p.name.replace("_", ":") for p in#' \
        -e 's#/devices / "\${GPU_PCI#/devices "$STEALTHVM_HOST_ROOT" "${GPU_PCI#' "$1" &&   # 예전 모듈 02
        grep -qF 'root / addr.replace(' "$1" && grep -qF '{p.name.replace(' "$1"
}
# 디렉터리로 흉내 낼 수 없는 오류를 넣는 Python. 검사 프로그램 앞에 붙인다. 내용이 busy 인 파일은
# host 가 쓰는 디스크라 배타적으로 열리지 않고, unreadable 이라는 파일이 든 디렉터리는 읽을 수 없다.
fake_device_errors() {
    cat <<'PY'
import errno, os
def _exclusive(path, flags, *args, _open=os.open, **kwargs):
    if flags & os.O_EXCL and not flags & os.O_CREAT:
        with open(path) as disk:
            if disk.read().strip() == "busy":
                raise OSError(errno.EBUSY, "Device or resource busy")
        flags &= ~os.O_EXCL
    return _open(path, flags, *args, **kwargs)
def _listing(real):
    def listing(path="."):
        if os.path.exists(os.path.join(path, "unreadable")):
            raise PermissionError(errno.EACCES, "Permission denied", str(path))
        return real(path)
    return listing
os.open, os.listdir, os.scandir = _exclusive, _listing(os.listdir), _listing(os.scandir)
PY
}

# 허용하지 않은 호출이 있었으면 출력하고 0, 없었으면 1.
strict_violations() {
    [[ -s "$_STRICT_DIR/unregistered" ]] || return 1
    sort -u "$_STRICT_DIR/unregistered" | head -n 5
}
