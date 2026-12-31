#!/usr/bin/env bash
# 모듈 26 을 임시 루트에서 실행한다. 정책이 거부되거나 마커가 깨졌을 때 관련 파일이 모두
# 원래대로 남는지, 재로드 실패가 오류로 끝나는지, 정책이 STEALTHVM_PREFIX 를 따르는지 확인한다.
# 실제 AppArmor 는 부르지 않는다.
# 종료 코드: 0 통과, 1 실패, 2 준비 오류
. "$(dirname -- "${BASH_SOURCE[0]}")/sandbox.sh"

[[ -n "${VMTEST_REV:-}" ]] || install_copy lib/file-txn.sh
install_copy lib/common.sh modules/26-apparmor.sh templates/apparmor/abstractions/stealthvm-kvm
D="$H/etc/apparmor.d" RUNDIR="$H/var/lib/stealthvm/run"
LOCAL="$D/local/libvirt-qemu" VENDOR="$D/libvirt/libvirt-qemu" ABS="$D/abstractions/stealthvm-kvm"
SRC="$R/templates/apparmor/abstractions/stealthvm-kvm"

# 소유자를 바꾸는 부분만 건너뛰고 나머지는 실제 명령을 쓴다.
stub chown
stub install 'args=(); while (($#)); do case "$1" in -o|-g) shift 2;; *) args+=("$1"); shift;; esac; done; exec "$(type -P -a install | tail -n 1)" "${args[@]}"'
# 파서는 reject 파일에 적힌 문구가 정책 어디에든 있으면 거부한다. 적용한 정책은 loaded 에 남는다.
stub apparmor_parser 'policy="$(cat "$H"/etc/apparmor.d/{abstractions/stealthvm-kvm,local/libvirt-qemu,libvirt/libvirt-qemu} 2>/dev/null)"
if [[ -s "$S/reject" ]] && grep -qF -f "$S/reject" <<<"$policy"; then exit 1; fi
[[ ! -e "$S/reject-all" ]] || exit 1
printf "%s\n" "$policy" >"$S/loaded"'
stub systemctl '[[ "$1" != reload || ! -e "$S/reload-fails" ]]'

BLOCK=$'# STEALTHVM_APPARMOR_INCLUDE_MARKER_V1\n#include <abstractions/stealthvm-kvm>\n# end STEALTHVM_APPARMOR_INCLUDE_MARKER_V1'
reset() {   # 인자: local 파일 내용 (없으면 파일을 만들지 않는다)
    rm -rf -- "${D:?}" "${RUNDIR:?}" "${S:?}/reject" "${S:?}/reject-all" "${S:?}/reload-fails" "${S:?}/loaded"
    mkdir -p "$D/libvirt" "$D/local" "$D/abstractions"
    printf 'profile qemu {\n}\n' >"$VENDOR"
    printf 'old abstraction\n' >"$ABS"
    if (($#)); then printf '%s\n' "$1" >"$LOCAL"; fi
    RUN_ENV=()
    snap >"$S/before"
}
snap() { (cd "$D" && find . -type f | LC_ALL=C sort | xargs sha256sum); }
unchanged() { diff "$S/before" <(snap) >>"$S/out" 2>&1; }
clean() { [[ -z "$(ls -A "$RUNDIR" | grep -v summary)" ]]; }
uninstall() { RUN_ENV=(STEALTHVM_APPARMOR_UNINSTALL=1); run modules/26-apparmor.sh; }

reset 'admin rule,'
run modules/26-apparmor.sh
is "설치: 관리자 규칙 뒤에 블록을 더하고 재로드한다" '(( rc == 0 )) && [[ "$(cat "$LOCAL")" == "admin rule,"$'"'\n\n'"'"$BLOCK" ]] && cmp -s "$SRC" "$ABS" && logged "^apparmor_parser -r" && clean'
snap >"$S/installed"
run modules/26-apparmor.sh
is "다시 설치해도 바뀌지 않는다" '(( rc == 0 )) && diff "$S/installed" <(snap)'
uninstall
is "제거: 관리자 규칙만 원래대로 남는다" '(( rc == 0 )) && [[ "$(cat "$LOCAL")" == "admin rule," && ! -e "$ABS" ]] && clean'
uninstall
is "설치되어 있지 않으면 아무것도 하지 않는다" '(( rc == 0 )) && ! logged "^apparmor_parser"'

reset; RUN_ENV=(STEALTHVM_PREFIX="$H/srv/vmc/"); run modules/26-apparmor.sh
is "바꾼 설치 위치를 읽는 규칙 두 줄만 더한다" '(( rc == 0 )) && [[ "$(grep -F "$H/srv/vmc" "$ABS")" == "  $H/srv/vmc/ r,"$'"'\n'"'"  $H/srv/vmc/** r," ]] && cmp -s "$SRC" <(grep -vF "$H/srv/vmc" "$ABS")'
run modules/26-apparmor.sh
is "같은 위치로 다시 실행하면 바꾸지 않는다" '(( rc == 0 )) && said "abstraction already current"'
RUN_ENV=(); run modules/26-apparmor.sh
is "기본 위치로 돌아오면 더한 규칙을 뺀다" '(( rc == 0 )) && cmp -s "$SRC" "$ABS"'
for prefix in / /srv "$H/srv/../etc" "$H/srv/with space" "$H/srv/*" srv/vmc; do
    reset 'admin rule,'; RUN_ENV=(STEALTHVM_PREFIX="$prefix"); run modules/26-apparmor.sh
    is "정책에 적을 수 없는 위치를 거부한다: ${prefix#"$H"}" '(( rc != 0 )) && unchanged && said "cannot be used in the AppArmor policy" && ! logged "^apparmor_parser"'
done

for old in 'admin rule,' "admin rule,"$'\n\n'"$BLOCK"; do
    reset "$old"; printf '/dev/kvm rwk,\n' >"$S/reject"   # 새 공용 조각에만 있는 줄
    run modules/26-apparmor.sh
    is "새 정책이 거부되면 공용 조각까지 되돌리고 실패한다 (블록 $([[ "$old" == *MARKER* ]] && echo 있음 || echo 없음))" \
        '(( rc != 0 )) && unchanged && grep -q "old abstraction" "$S/loaded" && clean'
done
reset; printf '/dev/kvm rwk,\n' >"$S/reject"; run modules/26-apparmor.sh
is "없던 local 파일은 실패 뒤에도 남지 않는다" '(( rc != 0 )) && unchanged'
reset 'admin rule,'; : >"$S/reload-fails"; run modules/26-apparmor.sh
is "서비스 재로드 실패도 오류이고 되돌린다" '(( rc != 0 )) && unchanged'
reset "$BLOCK"$'\nadmin rule,'; : >"$S/reject-all"; uninstall
is "제거 뒤 재로드가 실패하면 되돌리고 실패한다" '(( rc != 0 )) && unchanged && said "reloading them failed too"'

n=0
for broken in \
    $'# STEALTHVM_APPARMOR_INCLUDE_MARKER_V1\n#include <abstractions/stealthvm-kvm>\nadmin rule,' \
    $'admin rule,\n# end STEALTHVM_APPARMOR_INCLUDE_MARKER_V1' \
    $'# STEALTHVM_APPARMOR_INCLUDE_MARKER_V1\nadmin rule,\n#include <abstractions/stealthvm-kvm>\n# end STEALTHVM_APPARMOR_INCLUDE_MARKER_V1' \
    $'# STEALTHVM_APPARMOR_INCLUDE_MARKER_V1\n# end STEALTHVM_APPARMOR_INCLUDE_MARKER_V1\nadmin rule,' \
    "$BLOCK"$'\nadmin rule,\n'"$BLOCK"; do
    n=$((n + 1))
    reset "$broken"; run modules/26-apparmor.sh
    is "깨진 마커 $n: 설치를 거부한다" '(( rc != 0 )) && unchanged && ! logged "^apparmor_parser"'
    reset "$broken"; uninstall
    is "깨진 마커 $n: 제거를 거부한다" '(( rc != 0 )) && unchanged && ! logged "^apparmor_parser"'
done

# 복원까지 실패하면 백업을 남긴다. 첫 두 번의 교체만 성공시킨다.
reset 'admin rule,'; printf '/dev/kvm rwk,\n' >"$S/reject"
stub mv 'n=$(( $(cat "$S/mv-count" 2>/dev/null || echo 0) + 1 )); echo "$n" >"$S/mv-count"; (( n <= 2 )) || exit 1; exec "$(type -P -a mv | tail -n 1)" "$@"'
run modules/26-apparmor.sh
is "복원에 실패하면 원본 백업을 남긴다" '(( rc != 0 )) && grep -rqx "admin rule," "$RUNDIR" && grep -rqx "old abstraction" "$RUNDIR" && said "백업을 보존"'
finish
