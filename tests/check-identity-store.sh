#!/usr/bin/env bash
# H-07: VM 이름·UUID·시리얼은 한 번만 만들어진다. 저장할 수 없으면 새 값을 돌려주지 않고
# 실패해야 한다. 그러지 않으면 모듈마다 다른 VM 을 다루게 된다.
source "$(dirname "$0")/sandbox.sh"
install_copy lib/common.sh lib/identity.sh
store="$R/.stealthvm-identity.env"

# 모듈처럼 설정을 읽고 이름을 출력하는 스크립트. 설정에는 실제 예제와 같은 줄을 쓴다.
cat >"$R/module.sh" <<'SH'
source "$(dirname "$0")/lib/common.sh"
load_config "$(dirname "$0")/stealthvm.conf"
echo "NAME=$VM_NAME UUID=$SMBIOS_SYS_UUID"
SH
source_of stealthvm.conf.example | grep -E '^(VM_NAME|SMBIOS_[A-Z_]+)="\$\(sv_persist_id' >"$R/stealthvm.conf"
is "the example config persists the name, the UUID and four serials" '[[ $(wc -l <"$R/stealthvm.conf") == 6 ]]'
identity() { grep -o 'NAME=.*' "$S/out"; }

run module.sh; first="$(identity)"
is "a first run creates a name and a version 4 UUID" \
    '[[ $rc == 0 && "$first" =~ ^NAME=DESKTOP-[0-9A-F]{8}\ UUID=[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$ ]]'
run module.sh
is "a second process sees the same identity" '[[ $rc == 0 && "$(identity)" == "$first" ]]'

# 같은 첫 실행이 겹쳐도 한 값으로 모인다.
rm -f "$store"
for n in 1 2 3 4 5 6; do
    PATH="$S/bin:$PATH" bash "$R/module.sh" >"$S/race.$n" 2>/dev/null &
done
wait
is "concurrent first runs agree on one identity" \
    '[[ $(cat "$S"/race.? | grep -c NAME=) == 6 && $(cat "$S"/race.? | grep NAME= | sort -u | wc -l) == 1 ]]'

# 저장소 위치에 파일을 만들 수 없는 경우. 상위 경로가 일반 파일이면 root 도 쓰지 못한다.
: >"$S/blocker"
RUN_ENV=(STEALTHVM_IDENTITY_FILE="$S/blocker/identity.env")
run module.sh
is "an unwritable store stops the module" '[[ $rc != 0 ]] && ! said "NAME="'
is "the error names the store" 'said "blocker/identity.env"'

# 파일은 있는데 읽을 수 없는 경우. root 와 Windows 에서는 chmod 로 막을 수 없어 함께 흉내 낸다.
RUN_ENV=()
run module.sh; first="$(identity)"
cp "$store" "$S/saved"
cp "$R/lib/identity.sh" "$S/identity.sh"
echo '_sv_identity_lookup() { return 2; }' >>"$R/lib/identity.sh"
chmod 000 "$store"
run module.sh
chmod 600 "$store"
cp "$S/identity.sh" "$R/lib/identity.sh"
is "an unreadable store stops the module" '[[ $rc != 0 ]] && ! said "NAME="'
is "the unreadable store is left alone" 'cmp -s "$store" "$S/saved"'
RUN_ENV=(STEALTHVM_IDENTITY_FILE="$S/bin")
run module.sh
is "a store that is not a regular file stops the module" '[[ $rc != 0 ]] && ! said "NAME="'
RUN_ENV=()

# 손으로 고친 저장소: CR 과 마지막 줄바꿈이 없는 파일.
printf 'VM_NAME=EDITED\r\nSMBIOS_SYS_SERIAL=ABC' >"$store"
run module.sh; second="$(identity)"
is "hand-edited lines are kept and new ones do not run into them" \
    '[[ $rc == 0 && "$second" == NAME=EDITED\ UUID=* ]] && grep -qx "SMBIOS_SYS_SERIAL=ABC" "$store"'

# 생성기가 실패하면 빈 값이나 기본값으로 진행하지 않는다.
echo 'VM_NAME="$(sv_persist_id OTHER_NAME false)"' >"$R/stealthvm.conf"
run module.sh
is "a failing generator stops the module" '[[ $rc != 0 ]] && ! said "NAME=" && ! grep -q OTHER_NAME "$store"'

# sudo 로 처음 실행해도 저장소 디렉터리의 주인이 다음 실행에서 읽을 수 있어야 한다.
rm -f "$store"
echo 'VM_NAME="$(sv_persist_id VM_NAME sv_gen_vmname)" SMBIOS_SYS_UUID=x' >"$R/stealthvm.conf"
echo '_sv_identity_is_root() { return 0; }' >>"$R/lib/identity.sh"
stub chown
run module.sh
is "a store created by root is handed to the owner of its directory" \
    '[[ $rc == 0 ]] && logged "^chown -h --reference=$R -- $store\$"'
if [[ "$(uname -s)" == Linux ]]; then
    is "the store is private" '[[ $(stat -c %a "$store") == 600 ]]'
fi
finish
