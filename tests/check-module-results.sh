#!/usr/bin/env bash
# M5: 모듈 19, 32, 34, 37, 38 의 성공 표시가 실제로 일어난 변경과 같은지 확인한다.
# 미리 보기는 아무것도 바꾸지 않아야 하고, 일부만 되었으면 실패로 끝나야 한다.
# 쓰기를 거부하는 커널 매개변수는 같은 이름의 디렉터리로 흉내 낸다 (root 로 돌려도 쓸 수 없다).
# 종료 코드: 0 통과, 1 실패, 2 준비 오류
. "$(dirname -- "${BASH_SOURCE[0]}")/module-sandbox.sh"

install_module lib/common.sh lib/profile-env.sh lib/file-txn.sh lib/kvm-patch.sh \
    modules/{19-rdtsc-shaping,32-hv-nested,34-amd-msr-shaping,37-amd-ibs-shaping,38-amd-rapl}.sh \
    templates/rdtsc/stealthvm-rdtsc-shape-apply templates/rdtsc/stealthvm-rdtsc-shape.service \
    templates/profile-corpus.d/amd-msr/genoa-9654.env
PREFIX="$H/opt/stealthvm" PARAMS="$H/sys/module/kvm/parameters" UNITS="$H/etc/systemd/system"
mkdir -p "$PARAMS"
AMD=(STEALTHVM_PROFILE_NAME=genoa-9654 STEALTHVM_VENDOR_REWRITE=1)

# ── 37: 미리 보기 ──
printf 'vendor_id\t: AuthenticAMD\nflags\t\t: fpu ibs\n' >"$H/proc/cpuinfo"
RUN_ENV=("${AMD[@]}" STEALTHVM_AMD_IBS_SHADOW_RESET=1 STEALTHVM_DRY_RUN=1); run modules/37-amd-ibs-shaping.sh
is "37: 미리 보기는 커널 모듈을 적재하지 않고 레지스터도 쓰지 않는다" '(( rc == 0 )) && [[ ! -s "$S/log" ]] && said "0 writes performed"'
RUN_ENV=("${AMD[@]}" STEALTHVM_AMD_IBS_SHADOW_RESET=1); run modules/37-amd-ibs-shaping.sh
is "37: 실제 실행은 적재한 다음 10개를 쓴다" '(( rc == 0 )) && [[ "$(head -n 1 "$S/log")" == "modprobe msr" && "$(grep -c "^wrmsr -a" "$S/log")" == 10 ]]'
stub wrmsr '[[ "$2" != 0xC0011033 ]]'
run modules/37-amd-ibs-shaping.sh
is "37: 도중에 실패하면 어디까지 썼는지 알리고 실패한다" '(( rc != 0 )) && said "INCOMPLETE: 3/10" && ! said "zeroed 10/10"'
stub wrmsr

# ── 38: 적용 결과 ──
TDP="$PARAMS/stealthvm_amd_rapl_tdp_uw"
rapl() { RUN_ENV=("${AMD[@]}" STEALTHVM_AMD_RAPL_TDP_UW="$1"); run modules/38-amd-rapl.sh; }
rapl ""
is "38: 요청이 없으면 not-requested" '(( rc == 0 )) && said "result=not-requested"'
rapl 400000000
is "38: 매개변수가 없으면 deferred 이고 적용했다고 하지 않는다" '(( rc == 0 )) && said "result=deferred" && ! said "result=applied" && [[ ! -e "$TDP" ]]'
: >"$TDP"; rapl 400000000
is "38: 쓰면 applied" '(( rc == 0 )) && said "result=applied" && [[ "$(cat "$TDP")" == 400000000 ]]'
rm -f "$TDP"; mkdir "$TDP"; rapl 400000000
is "38: 쓰기가 거부되면 failed 이고 실패로 끝난다" '(( rc == 74 )) && said "result=failed" && ! said "done result="'

# ── 34: 빌드 요청 파일 ──
REQUEST="$PREFIX/.amd-msr-apply"
rm -rf -- "${H:?}/sys/kernel/stealthvm" "${REQUEST:?}"; mkdir "$REQUEST"
RUN_ENV=("${AMD[@]}"); run modules/34-amd-msr-shaping.sh
is "34: 요청 파일을 쓰지 못하면 준비했다고 하지 않고 실패한다" '(( rc == 73 )) && ! said "staged build/apply request"'
rmdir "$REQUEST"; : >"$H/not-a-dir"
RUN_ENV=("${AMD[@]}" STEALTHVM_PREFIX="$H/not-a-dir/x"); run modules/34-amd-msr-shaping.sh
is "34: 설치 폴더를 만들지 못해도 실패한다" '(( rc == 73 )) && ! said "staged build/apply request"'

# ── 19: seed 보호 ──
printf 'HOST_TSC_HZ=2500000000\n' >"$PREFIX/tsc-env"; echo seed >"$PREFIX/seed"
RUN_ENV=(STEALTHVM_SEED=unit-test)
refused() { (( rc != 0 )) && ! said "secured" && [[ ! -e "$PREFIX/rdtsc-env" && ! -e "$UNITS/stealthvm-rdtsc-shape.service" ]]; }
stub chown '[[ "${!#}" != */seed ]]'; run modules/19-rdtsc-shaping.sh
is "19: 소유자를 바꾸지 못하면 보호 완료라고 하지 않고 아무것도 설치하지 않는다" refused
stub chown
stub chmod '[[ "${!#}" != */seed ]] || exit 1; exec "$(type -P -a chmod | tail -n 1)" "$@"'; run modules/19-rdtsc-shaping.sh
is "19: 권한을 바꾸지 못해도 마찬가지다" refused
rm -f -- "$S/bin/chmod"
run modules/19-rdtsc-shaping.sh
is "19: 성공하면 보호 완료를 알리고 설치한다" '(( rc == 0 )) && said "secured" && [[ -s "$UNITS/stealthvm-rdtsc-shape.service" ]]'

# ── 32: 제거 ──
MANIFEST="$PREFIX/.hv-nested.manifest" UNIT="$UNITS/kvm-hv-nested.service"
installed() {
    rm -rf -- "${PARAMS:?}/hv_evmcs_trace"; echo 2 >"$PARAMS/hv_evmcs_trace"
    stub systemctl; RUN_ENV=(STEALTHVM_HV_EVMCS_TRACE=2); run modules/32-hv-nested.sh
    (( rc == 0 )) && [[ -s "$UNIT" && -s "$MANIFEST" ]] || setup_error "모듈 32 설치 실패"
    RUN_ENV=(STEALTHVM_HV_NESTED_UNINSTALL=1)
}
installed; run modules/32-hv-nested.sh
is "32: 모두 제거하면 성공한다" '(( rc == 0 )) && [[ ! -e "$UNIT" && ! -e "$MANIFEST" && "$(cat "$PARAMS/hv_evmcs_trace")" == 0 ]] && logged "^systemctl disable --now kvm-hv-nested" && ! logged "stealthvm-hv-nested.service"'
run modules/32-hv-nested.sh
is "32: 남은 것이 없으면 다시 제거해도 성공한다" '(( rc == 0 )) && ! logged "^systemctl disable"'
for step in disable daemon-reload; do
    installed; stub systemctl "[[ \$1 != $step ]]"; run modules/32-hv-nested.sh
    is "32: systemctl $step 실패는 제거 실패이고 목록을 남긴다" '(( rc != 0 )) && said "uninstall incomplete" && [[ -e "$MANIFEST" ]]'
    stub systemctl; run modules/32-hv-nested.sh
    is "32: 고친 다음 다시 실행하면 끝까지 제거한다 ($step)" '(( rc == 0 )) && logged "^systemctl daemon-reload" && [[ ! -e "$MANIFEST" ]]'
done
installed; rm -f "$PARAMS/hv_evmcs_trace"; mkdir "$PARAMS/hv_evmcs_trace"; run modules/32-hv-nested.sh
is "32: 되돌리지 못한 매개변수도 실패로 센다" '(( rc != 0 )) && said "could not clear hv_evmcs_trace" && [[ -e "$MANIFEST" ]]'
installed; stub rm '[[ " $* " != *hv-nested.manifest* ]] || exit 1; exec "$(type -P -a rm | tail -n 1)" "$@"'; run modules/32-hv-nested.sh
is "32: 설치 목록을 지우지 못해도 실패한다" '(( rc != 0 )) && said "FAILED to remove .*hv-nested.manifest"'
rm -f -- "$S/bin/rm"
finish
