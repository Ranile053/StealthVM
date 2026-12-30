#!/usr/bin/env bash
# M1/M-26, L2, R24 C1: 설치기(check_config)와 모듈(load_config)은 conf/stealthvm.conf.d 를 똑같이 읽는다.
# 같은 입력을 두 진입점에 주고 성공 여부와 값을 비교한다. 구현은 lib/common.sh 한 곳에만 있다.
source "$(dirname "$0")/sandbox.sh"
install_copy install.sh lib/common.sh lib/identity.sh lib/profile-env.sh lib/resource-checks.sh \
    conf/stealthvm.conf.d/30-r11-amd.conf conf/stealthvm.conf.d/32-hv-nested.conf
fragments="$R/conf/stealthvm.conf.d"

# 인자로 받은 변수의 값과 셸 옵션을 출력한다. 설치기에서는 자식이 상속받은 값도 출력한다.
cat >"$R/show.sh" <<'SH'
for name; do printf 'value %s=%s\n' "$name" "${!name-<unset>}"; done
[[ $- == *e*u* && "$(set -o | grep pipefail)" == *on ]] && echo "value strict"
SH
cat >"$R/module.sh" <<'SH'
source "$(dirname "$0")/lib/common.sh"
load_config "$(dirname "$0")/stealthvm.conf"
source "$(dirname "$0")/show.sh"
SH
cat >"$R/installer.sh" <<'SH'
here="$(cd "$(dirname "$0")" && pwd)"
STEALTHVM_INSTALL_SH_LIB=1 names=("$@")
set --
source "$here/install.sh"
check_config
set -- "${names[@]}"
source "$here/show.sh"
for name; do
    printf 'child %s=%s\n' "$name" "$(name="$name" bash -c 'printf %s "${!name-<unset>}"')"
done
echo "second load"
bash "$here/module.sh" "$@"
SH
config() { printf '%s\n' VM_NAME=vm "$@" >"$R/stealthvm.conf"; }
fragment() { printf '%s\n' "${@:2}" >"$fragments/$1"; }
drop() { local name; for name; do rm -f -- "${fragments:?}/$name"; done; }
# both NAME...: 두 진입점을 실행한다. 결과는 module_rc, installer_rc 와 $S/{module,installer} 에 남는다.
both() {
    run installer.sh "$@"; installer_rc=$rc; cp "$S/out" "$S/installer"
    run module.sh "$@"; module_rc=$rc; cp "$S/out" "$S/module"
}
values() { sed -n '/^second load$/q; /^value /p' "$1"; }
agree() { [[ "$(values "$S/module")" == "$(values "$S/installer")" && $((module_rc == 0)) == $((installer_rc == 0)) ]]; }
shows() { grep -qxF -- "value $1" "$S/module"; }
child() { grep -qxF -- "child $1" "$S/installer"; }
loaded() { agree && [[ $module_rc == 0 ]] && shows strict; }
# 두 진입점 모두 파일 이름을 알리고 중단했으며, 값을 쓰는 단계까지 가지 않았다.
stopped() {
    agree && [[ $module_rc != 0 && -z "$(values "$S/module")" ]] &&
        grep -qF -- "$1" "$S/module" && grep -qF -- "$1" "$S/installer"
}

loader='^[[:space:]]*(function )?stealthvm_load_conf_d( |\()'
is "the loader is defined once, in lib/common.sh" \
    '[[ "$(cd "$ROOT" && grep -lE "$loader" install.sh lib/*.sh modules/*.sh)" == lib/common.sh ]]'

# ── 순서와 전달 ──────────────────────────────────────────────
config ORDER=main LATER=main ONLY=main
for name in 10-a 9-z B _c a; do fragment "$name.conf" "ORDER=\$ORDER,$name" "LATER=$name"; done
fragment 60-x.conf.bak ORDER=ignored; fragment .05-hidden.conf ORDER=ignored
RUN_ENV=(LC_ALL=en_US.UTF-8)
both ORDER LATER ONLY
RUN_ENV=()
is "fragments are read after stealthvm.conf in C order, whatever the locale, and only *.conf" \
    'loaded && shows ORDER=main,10-a,9-z,B,_c,a && shows LATER=a && shows ONLY=main'
is "the installer exports the values" 'child ORDER=main,10-a,9-z,B,_c,a && child ONLY=main'
is "a module that the installer starts reads them again with the same result" \
    '[[ "$(sed "1,/^second load\$/d" "$S/installer" | grep "^value ")" == "$(values "$S/module")" ]]'
drop {10-a,9-z,B,_c,a}.conf

fragment 10-options.conf 'set +eu +a +o pipefail' FIRST=1
fragment 20-next.conf SECOND=2
both FIRST SECOND
is "an option that a fragment changes ends with the fragment" 'loaded && shows FIRST=1 && child SECOND=2'
drop {10-options,20-next}.conf

# ── 읽지 못하거나 실패하는 조각 ──────────────────────────────
fragment 60-after.conf AFTER=1
broken() {   # 인자: 설명, 조각의 줄...
    fragment 50-broken.conf BEFORE=1 "${@:2}"
    both BEFORE AFTER
    is "$1 stops both, naming the file" 'stopped 50-broken.conf'
}
broken "a syntax error" 'GPU_PCI=('
broken "a command that fails half-way" false AFTER_FAILURE=1
broken "a failing last command" 'AFTER_FAILURE=1' '[[ -e /no/such/file ]]'
broken "a reference to an undefined variable" 'GPU_PCI=$NO_SUCH_VARIABLE'
broken "exit 0" 'exit 0'
drop 50-broken.conf; mkdir "$fragments/50-broken.conf"
both AFTER
is "a fragment that cannot be read stops both, naming the file" 'stopped 50-broken.conf'
rmdir "$fragments/50-broken.conf"
fragment 50-return.conf 'return 0' 'AFTER=never'
both AFTER
is "return is the way to leave a fragment early" 'loaded && shows AFTER=1'
mv "$fragments" "$S/fragments"; : >"$fragments"
both AFTER
is "a conf.d that is not a readable directory stops both" 'stopped conf/stealthvm.conf.d'
rm -f -- "${fragments:?}"
both AFTER
is "no conf.d is fine" 'loaded && shows "AFTER=<unset>"'
mv "$S/fragments" "$fragments"; drop {50-return,60-after}.conf

# ── 함께 배포하는 조각 (L2, C1) ──────────────────────────────
knobs=($(cat "$fragments"/*.conf | sed -nE 's/^[[:space:]]*(: "\$\{)?([A-Z][A-Z0-9_]*)=.*/\2/p' | sort -u))
is "the shipped fragments set knobs" '(( ${#knobs[@]} >= 15 ))'
for profile in genoa adl-p; do
    config "STEALTHVM_PROFILE=$profile" "${knobs[@]/%/=kept}"
    both "${knobs[@]}"
    is "$profile: none of them replaces a value of stealthvm.conf" \
        'loaded && [[ $(grep -c "^value .*=kept$" "$S/module") == ${#knobs[@]} ]]'
done
config STEALTHVM_PROFILE=genoa
both STEALTHVM_AMD_IBS_SHADOW_RESET STEALTHVM_AMD_PSP STEALTHVM_AMD_PSP_BDF STEALTHVM_PROFILE_NAME STEALTHVM_IVHD_TYPE
is "genoa: the defaults apply, with the knobs that change the host off (M5/H3)" \
    'loaded && shows STEALTHVM_IVHD_TYPE=0x11 && shows STEALTHVM_AMD_IBS_SHADOW_RESET=0 && shows STEALTHVM_AMD_PSP=0 && shows "STEALTHVM_AMD_PSP_BDF=<unset>"'
is "... and no persona is selected (C1)" 'shows "STEALTHVM_PROFILE_NAME=<unset>"'
config STEALTHVM_PROFILE=adl-p
both STEALTHVM_PROFILE_NAME STEALTHVM_IVHD_TYPE
is "adl-p: nothing of the AMD fragment applies" \
    'loaded && shows "STEALTHVM_PROFILE_NAME=<unset>" && shows "STEALTHVM_IVHD_TYPE=<unset>"'
finish
