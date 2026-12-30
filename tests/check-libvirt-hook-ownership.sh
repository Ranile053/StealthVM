#!/usr/bin/env bash
# M7: 모듈 23 은 소유자를 알 수 없는 libvirt 훅을 바꾸지 않아야 한다. 다른 훅은 보존하고, 설치하지
# 못하면 되돌리며, qemu.d 를 스스로 실행하는 libvirt (6.5.0 부터) 에서는 자기 디스패처를 치워야 한다.
# 종료 코드: 0 통과, 1 실패, 2 준비 오류
. "$(dirname -- "${BASH_SOURCE[0]}")/module-sandbox.sh"

install_module lib/common.sh lib/file-txn.sh lib/kvm-patch.sh modules/23-vm-uuid-plumbing.sh \
    templates/libvirt-hooks/qemu.d/80-stealthvm-vm-uuid.sh
echo 'int main(void) { return 0; }' >"$R/templates/stealthvm-set-vm-uuid.c"
HOOKS="$H/etc/libvirt/hooks" TOP="$H/etc/libvirt/hooks/qemu" BACKUP="$H/etc/libvirt/hooks/qemu.backup"
SCRIPT="$HOOKS/qemu.d/80-stealthvm-vm-uuid.sh" HELPER="$H/usr/local/sbin/stealthvm-set-vm-uuid" RUNDIR="$H/var/lib/stealthvm/run"
stub gcc 'while (($#)); do [[ "$1" != -o ]] || printf helper >"$2"; shift; done'
stub virtqemud 'exit 1'
libvirt() { if [[ -n "$1" ]]; then stub libvirtd "echo 'libvirtd (libvirt) $1'"; stub virsh "echo $1"; else stub libvirtd 'exit 1'; stub virsh 'exit 1'; fi; }

# 인자: libvirt 버전, 원래 상위 훅의 내용 (비우면 없음)
fresh() {
    rm -rf -- "${HOOKS:?}" "${RUNDIR:?}" "${HELPER:?}"; mkdir -p "$HOOKS"
    [[ -z "${2:-}" ]] || { printf '%s\n' '#!/usr/bin/env bash' "$2" >"$TOP"; chmod 755 "$TOP"; }
    libvirt "$1"; RUN_ENV=(); before="$(state)"
}
state() { snap "$HOOKS" "$H/usr/local"; }
install_23() { RUN_ENV=(); run modules/23-vm-uuid-plumbing.sh; }
uninstall_23() { RUN_ENV=(STEALTHVM_VM_UUID_UNINSTALL=1); run modules/23-vm-uuid-plumbing.sh; }
ours() { grep -q STEALTHVM_HOOK_DISPATCHER_MARKER "$TOP" 2>/dev/null; }
unchanged() { [[ "$(state)" == "$before" ]] && ! compgen -G "$RUNDIR/*.txn.*" >/dev/null; }
ADMIN='echo "admin $*" >>"$S/events"'

# ── 오래된 libvirt: 디스패처가 필요하다 ──
fresh 6.0.0 "$ADMIN"; cp -p "$TOP" "$S/admin"; install_23
is "6.0: 다른 훅을 보존하고 디스패처를 설치한다" '(( rc == 0 )) && ours && cmp -s "$S/admin" "$BACKUP" && [[ -s "$SCRIPT" && -s "$HELPER" ]]'
install_23
is "6.0: 다시 실행해도 보존한 훅을 덮어쓰지 않는다" '(( rc == 0 )) && ours && cmp -s "$S/admin" "$BACKUP"'
uninstall_23
is "6.0: 제거하면 원래 훅이 돌아온다" '(( rc == 0 )) && cmp -s "$S/admin" "$TOP" && [[ ! -e "$BACKUP" && ! -e "$SCRIPT" ]]'
fresh 6.0.0; install_23; uninstall_23
is "6.0: 원래 훅이 없었으면 제거한 뒤에도 없다" '(( rc == 0 )) && [[ ! -e "$TOP" && ! -e "$SCRIPT" ]]'

# ── 소유자를 알 수 없으면 아무것도 바꾸지 않는다 ──
fresh 6.0.0; mkdir "$TOP"; before="$(state)"; install_23
is "6.0: 일반 파일이 아니면 거부한다" '(( rc != 0 )) && said "owner is unclear" && unchanged && [[ -d "$TOP" ]] && ! logged "^gcc|^systemctl"'
fresh 6.0.0; link "$S/admin" "$TOP"; before="$(state)"; install_23
is "6.0: 심볼릭 링크를 바꾸지 않는다" '(( rc != 0 )) && said "owner is unclear" && unchanged && [[ -L "$TOP" ]]'
fresh 6.0.0 "$ADMIN"; stub grep '[[ "${!#}" != */hooks/qemu ]] || exit 2; exec "$(type -P -a grep | tail -n 1)" "$@"'; install_23; rm -f -- "$S/bin/grep"
is "6.0: 훅을 읽지 못해도 거부한다" '(( rc != 0 )) && said "owner is unclear" && unchanged'
fresh 6.0.0 "$ADMIN"; echo stale >"$BACKUP"; before="$(state)"; install_23
is "6.0: 이미 있는 qemu.backup 을 덮어쓰거나 실행하게 하지 않는다" '(( rc != 0 )) && said "already exists" && unchanged'
rm "$TOP"; before="$(state)"; install_23
is "6.0: 상위 훅이 없고 qemu.backup 만 있어도 거부한다" '(( rc != 0 )) && said "already exists" && unchanged'
fresh "" "$ADMIN"; install_23
is "버전을 모르면 상위 훅을 그대로 둔다" '(( rc == 0 )) && said "version undetectable" && [[ "$(tail -n 1 "$TOP")" == "$ADMIN" && ! -e "$BACKUP" && -s "$SCRIPT" ]]'

# ── 실패하면 되돌린다 ──
fresh 6.0.0 "$ADMIN"; stub mv '[[ "${!#}" != */hooks/qemu ]] || exit 1; exec "$(type -P -a mv | tail -n 1)" "$@"'; install_23
is "6.0: 디스패처를 설치하지 못하면 원래 훅과 나머지를 모두 되돌린다" '(( rc != 0 )) && unchanged && ! ls "$HOOKS"/qemu.?????? >/dev/null 2>&1'
rm -f -- "$S/bin/mv"
fresh 6.0.0 "$ADMIN"; install_23; before="$(state)"
stub mv '[[ "${!#}" != */hooks/qemu ]] || exit 1; exec "$(type -P -a mv | tail -n 1)" "$@"'; uninstall_23
is "제거 중에 실패하면 실패로 끝나고 설치된 상태가 유지된다" '(( rc != 0 )) && ours && unchanged && ! said "uninstalled"'
rm -f -- "$S/bin/mv"

# ── qemu.d 를 스스로 실행하는 libvirt ──
for version in 6.5.0 10.0.0; do
    fresh $version "$ADMIN"; install_23
    is "$version: 상위 훅은 그대로 두고 디스패처를 설치하지 않는다" '(( rc == 0 )) && [[ "$(tail -n 1 "$TOP")" == "$ADMIN" && ! -e "$BACKUP" && -s "$SCRIPT" ]]'
done
fresh 6.0.0 "$ADMIN"; install_23; libvirt 8.0.0; install_23
is "업그레이드한 뒤 다시 실행하면 디스패처를 치우고 원래 훅을 돌려놓는다" '(( rc == 0 )) && cmp -s "$S/admin" "$TOP" && [[ ! -e "$BACKUP" && -s "$SCRIPT" ]]'

# ── 설치된 디스패처의 동작: 이벤트마다 한 번 ──
fresh 6.0.0 "$ADMIN"; install_23
printf '#!/usr/bin/env bash\necho "child $*" >>%q\n' "$S/events" >"$SCRIPT"; chmod 755 "$SCRIPT"
sed -i "s#\"\$S/events\"#$S/events#" "$BACKUP"
: >"$S/events"; run_installed /etc/libvirt/hooks/qemu vm1 prepare begin -
is "6.0: 디스패처가 원래 훅과 qemu.d 를 한 번씩 실행한다" '(( rc == 0 )) && [[ "$(cat "$S/events")" == "$(printf "admin vm1 prepare begin -\nchild vm1 prepare begin -")" ]]'
libvirt 6.5.0; : >"$S/events"; run_installed /etc/libvirt/hooks/qemu vm1 prepare begin -
is "libvirt 만 업그레이드되어도 qemu.d 를 두 번 실행하지 않는다" '(( rc == 0 )) && [[ "$(cat "$S/events")" == "admin vm1 prepare begin -" ]]'
finish
