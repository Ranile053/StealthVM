#!/usr/bin/env bash
# Install only rdmsr/wrmsr from the official Arch msr-tools package into
# /usr/local/bin. Module 16 needs the AUR cpuid package, while the official
# msr-tools package also ships /usr/bin/cpuid; installing this helper avoids
# that file conflict for module 21.
set -Eeuo pipefail

usage() {
    cat <<'EOF'
Usage: sudo bash scripts/install-msr-tools-rdmsr.sh

Download the official Arch msr-tools package and install only rdmsr and wrmsr
into /usr/local/bin. The msr kernel module is enabled through
/etc/modules-load.d/stealthvm-msr.conf. This does not install /usr/bin/cpuid
and does not remove the AUR cpuid package required by module 16.
EOF
}

case "${1:-}" in
    -h|--help) usage; exit 0 ;;
    '') ;;
    *) printf 'unknown option: %s\n' "$1" >&2; exit 2 ;;
esac

if [[ "$(id -u)" -ne 0 ]]; then
    printf 'install-msr-tools-rdmsr: root 권한이 필요합니다 (sudo).\n' >&2
    exit 1
fi

for cmd in pacman bsdtar install modprobe; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        printf 'install-msr-tools-rdmsr: missing %s\n' "$cmd" >&2
        exit 1
    fi
done

if ! command -v cpuid >/dev/null 2>&1; then
    printf 'warning: module 16용 cpuid가 없습니다. Arch AUR cpuid 패키지를 먼저 설치하세요 (yay -S --needed cpuid).\n' >&2
fi
if pacman -Q msr-tools >/dev/null 2>&1; then
    printf 'warning: msr-tools 패키지가 설치되어 있습니다. 모듈 16의 AUR cpuid와 공존할 수 없습니다.\n' >&2
fi

printf 'msr-tools 패키지를 다운로드합니다 (설치하지 않음)...\n'
pacman -Sw --noconfirm msr-tools

pkg="$(ls -1t /var/cache/pacman/pkg/msr-tools-[0-9]*.pkg.tar.zst 2>/dev/null | head -n 1 || true)"
if [[ -z "$pkg" || ! -r "$pkg" ]]; then
    printf 'install-msr-tools-rdmsr: downloaded msr-tools package not found in /var/cache/pacman/pkg\n' >&2
    exit 1
fi
printf 'using package: %s\n' "$pkg"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/stealthvm-msr-tools.XXXXXX")"
trap 'rm -rf -- "$tmp"' EXIT
bsdtar -xf "$pkg" -C "$tmp" usr/bin/rdmsr usr/bin/wrmsr
install -Dm755 "$tmp/usr/bin/rdmsr" /usr/local/bin/rdmsr
install -Dm755 "$tmp/usr/bin/wrmsr" /usr/local/bin/wrmsr

printf '%s\n' msr > "$tmp/stealthvm-msr.conf"
install -Dm644 "$tmp/stealthvm-msr.conf" /etc/modules-load.d/stealthvm-msr.conf
if modprobe msr; then
    printf 'msr 커널 모듈을 적재했습니다.\n'
else
    printf 'warning: modprobe msr 실패; 재부팅 후 /etc/modules-load.d/stealthvm-msr.conf 로 다시 시도됩니다.\n' >&2
fi

if ! command -v rdmsr >/dev/null 2>&1 || ! command -v wrmsr >/dev/null 2>&1; then
    printf 'install-msr-tools-rdmsr: rdmsr/wrmsr not found in PATH\n' >&2
    exit 1
fi
printf 'installed: %s, %s\n' "$(command -v rdmsr)" "$(command -v wrmsr)"
printf 'module 21을 쓰려면 stealthvm.conf의 STEALTHVM_PREEMPT_TIMER_ENABLE을 활성화한 뒤 모듈 21을 실행하세요.\n'
