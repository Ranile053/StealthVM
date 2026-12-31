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
v4='[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}'   # 버전 비트 0100, variant 비트 10
is "a first run creates a name and a version 4 UUID" '[[ $rc == 0 && "$first" =~ ^NAME=DESKTOP-[0-9A-F]{8}\ UUID=$v4$ ]]'
run module.sh
is "a second process sees the same identity" '[[ $rc == 0 && "$(identity)" == "$first" ]]'

# UUID 는 커널, uuidgen, 난수 순으로 얻는다. 샌드박스에는 앞의 둘이 없으므로 위의 값은 난수로 만들었다.
cat >"$R/uuids.sh" <<'SH'
source "$(dirname "$0")/lib/identity.sh"
for (( n = 0; n < $1; n++ )); do sv_gen_uuid; echo; done
SH
run uuids.sh 24
is "every UUID made from random bytes has the version and variant bits (24 samples)" \
    '[[ $rc == 0 && $(grep -cxE "$v4" "$S/out") == 24 && $(sort -u "$S/out" | wc -l) == 24 ]]'
stub uuidgen 'echo 22222222-2222-4222-8222-222222222222'
run uuids.sh 1
is "uuidgen is preferred to it" '[[ "$(<"$S/out")" == 22222222-* ]]'
echo 33333333-3333-4333-8333-333333333333 >"$H/proc/sys/kernel/random/uuid"
run uuids.sh 1
is "... and the kernel to uuidgen" '[[ "$(<"$S/out")" == 33333333-* ]]'
unstub uuidgen; rm "$H/proc/sys/kernel/random/uuid"

# 같은 첫 실행이 겹쳐도 한 값으로 모인다. 저장소는 이름마다 첫 줄만 인정하므로 잠금이 없어도 된다.
# 대역 flock 은 잠그지 않는다. 실제 flock 은 host 에 있을 때만 시험한다.
race() {
    local n
    rm -f "$store" "$S"/race.*
    for n in 1 2 3 4 5 6; do in_sandbox "$REAL_BASH" "$R/module.sh" >"$S/race.$n" 2>/dev/null & done
    wait
}
agreed() { [[ $(cat "$S"/race.? | grep -c NAME=) == 6 && $(cat "$S"/race.? | grep NAME= | sort -u | wc -l) == 1 ]]; }
unstub flock
race
is "concurrent first runs agree on one identity without flock" agreed
if allow_tool flock; then
    race
    is "... and with it, where no line is written twice" 'agreed && [[ -z "$(sed "s/=.*//" "$store" | sort | uniq -d)" ]]'
    exec 9>>"$store.lock"; flock 9
    rm -f "$store"; in_sandbox "$REAL_BASH" "$R/module.sh" >"$S/out" 2>&1 & sleep 1
    is "a writer waits for the lock" '[[ ! -s "$store" ]]'
    exec 9>&-; wait
    is "... and goes on when it is released" 'said "NAME=" && [[ -s "$store" ]]'
else
    echo "skip - no flock on this host: the lock itself was not tested"
fi
stub flock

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
