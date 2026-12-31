#!/usr/bin/env bash
# M4: 설치 위치를 바꿨을 때 유닛, 적용 스크립트, 훅이 모두 새 위치의 파일을 읽는지 확인한다.
# 기본 위치에는 값이 다른 옛 파일을 남겨 두고, 설치된 스크립트를 실제로 실행해 어느 값이
# 커널 매개변수 대역에 들어가는지 본다.
# 종료 코드: 0 통과, 1 실패, 2 준비 오류
. "$(dirname -- "${BASH_SOURCE[0]}")/module-sandbox.sh"

install_module lib/common.sh lib/profile-env.sh lib/tsx-policy.sh lib/file-txn.sh lib/kvm-patch.sh \
    modules/{19-rdtsc-shaping,21-preempt-timer-latency,24-fastpath-nested,25-perf-msrs-gp}.sh \
    modules/{27-anchor-migration,28-sidechan-msrs,32-hv-nested}.sh \
    templates/rdtsc/stealthvm-rdtsc-shape-apply templates/rdtsc/stealthvm-rdtsc-shape.service \
    templates/systemd/stealthvm-anchor-cookie-gc.service templates/systemd/stealthvm-anchor-cookie-gc.timer \
    templates/systemd/tmpfiles.d/stealthvm-anchor.conf templates/libvirt-hooks/qemu.d/85-stealthvm-anchor.sh \
    templates/stealthvm-anchor-helper.c
PREFIX="$H/srv/vmc" OLD="$H/opt/stealthvm" PARAMS="$H/sys/module/kvm/parameters" UNITS="$H/etc/systemd/system"
mkdir -p "$PREFIX" "$OLD" "$PARAMS" "$H/sys/module/kvm_intel/parameters"

stub gcc 'while (($#)); do [[ "$1" != -o ]] || printf helper >"$2"; shift; done'
# msr-tools rdmsr -c -u emits an unsigned decimal C constant with a trailing U;
# -c alone emits the hexadecimal C constant the parser expects.
stub rdmsr 'if [[ " $* " == *" -u "* ]]; then echo 545460846614U; else echo 0x7f00000016; fi'
# 28 은 root 소유 파일만 읽는다.
stub stat 'case "$2" in %u) echo 0;; %U:%G) echo root:root;; *) exec "$(type -P -a stat | tail -n 1)" "$@";; esac'

param() { printf '%s' "${2:-}" >"$PARAMS/$1"; }
value() { cat "$1" 2>/dev/null; }
# 설치된 파일 어디에도 기본 위치가 남아 있지 않고, 유닛이 새 위치를 확인한다. 인자: 새 파일, 설치된 파일...
points_to() {
    local env="$1" file; shift
    for file in "$@"; do
        [[ -s "$file" ]] && grep -qF -- "$env" "$file" && ! grep -vE '^[[:space:]]*#' "$file" | grep -qF -- "$OLD/" || { echo "$file" >>"$S/out"; return 1; }
    done
}

printf 'HOST_TSC_HZ=2500000000\n' >"$PREFIX/tsc-env"
printf 'STEALTHVM_PROFILE_NAME=spr-sp\nSTEALTHVM_PROFILE_INT=4\nSTEALTHVM_PROFILE_ARCH_CAP=0x1\nSTEALTHVM_PROFILE_TSX_CTRL=0x3\n' >"$PREFIX/profile-env"
BASE=(STEALTHVM_PREFIX="$PREFIX" STEALTHVM_SEED=unit-test)

# ── 19 와 21 ──
param stealthvm_rdtsc_sigma
printf 'RDTSC_JITTER_SIGMA=77\nRDTSC_VMEXIT_BUDGET_CYCLES=77\nRDTSC_MAX_SUBTRACT_CYCLES=77\nTSC_DEADLINE_ARM_CYCLES=77\nTSC_DEADLINE_FIRE_NS=77\n' >"$OLD/rdtsc-env"
RUN_ENV=("${BASE[@]}" STEALTHVM_PREEMPT_TIMER_ENABLE=1); run modules/19-rdtsc-shaping.sh
is "19: 설치된 스크립트와 유닛이 새 위치를 가리킨다" '(( rc == 0 )) && points_to "$PREFIX/rdtsc-env" "$H/usr/local/sbin/stealthvm-rdtsc-shape-apply" "$UNITS/stealthvm-rdtsc-shape.service"'
want="$(sed -n 's/^RDTSC_JITTER_SIGMA=//p' "$PREFIX/rdtsc-env")"
param stealthvm_rdtsc_sigma; RUN_ENV=(); run_installed /usr/local/sbin/stealthvm-rdtsc-shape-apply
is "19: 부팅 때 새 파일의 값이 적용된다" '(( rc == 0 )) && [[ -n "$want" && "$(value "$PARAMS/stealthvm_rdtsc_sigma")" == "$want" ]]'

param stealthvm_tsc_deadline_fire_ns "$(sed -n 's/^TSC_DEADLINE_FIRE_NS=//p' "$PREFIX/rdtsc-env")"
printf Y >"$H/sys/module/kvm_intel/parameters/enable_preemption_timer"
RUN_ENV=("${BASE[@]}" STEALTHVM_PREEMPT_TIMER_ENABLE=1 STEALTHVM_PREEMPT_TIMER_REQUIRE=warn); run modules/21-preempt-timer-latency.sh
is "21: 설치된 스크립트와 유닛이 새 위치를 가리킨다" '(( rc == 0 )) && points_to "$PREFIX/rdtsc-env" "$H/usr/local/sbin/stealthvm-preempt-timer-latency-apply" "$UNITS/stealthvm-preempt-timer-latency.service"'
RUN_ENV=(); run_installed /usr/local/sbin/stealthvm-preempt-timer-latency-apply
is "21: 새 파일과 비교하므로 어긋났다고 하지 않는다" '(( rc == 0 )) && ! said WARN'
RUN_ENV=("${BASE[@]}" STEALTHVM_PREEMPT_TIMER_ENABLE=1 STEALTHVM_PREEMPT_TIMER_REQUIRE=strict); run modules/21-preempt-timer-latency.sh
is "21: strict 모드에서 실제 rdmsr 16진수 출력을 받아들인다" '(( rc == 0 )) && grep -qF "VMX bit38=1" "$S/out"'
RUN_ENV=()

# ── 24 ──
printf 'STEALTHVM_FASTPATH_SHAPE_ENABLED=0\nSTEALTHVM_NESTED_VMX_MASK_PROFILE_INT=1\n' >"$OLD/fastpath-env"
MASK="$H/sys/module/kvm_intel/parameters/stealthvm_nested_vmx_mask_profile"; : >"$MASK"
RUN_ENV=("${BASE[@]}" STEALTHVM_NESTED_VMX_MASK_PROFILE=spr); run modules/24-fastpath-nested.sh
is "24: 설치된 스크립트와 유닛이 새 위치를 가리킨다" '(( rc == 0 )) && points_to "$PREFIX/fastpath-env" "$H/usr/local/sbin/stealthvm-fastpath-nested-apply" "$UNITS/stealthvm-fastpath-nested.service"'
RUN_ENV=(); run_installed /usr/local/sbin/stealthvm-fastpath-nested-apply
is "24: 부팅 때 새 파일의 값이 적용된다" '(( rc == 0 )) && [[ "$(value "$MASK")" == 4 ]]'

# ── 25 ──
printf 'STEALTHVM_PERF_MSR_GP_VALUE=0\n' >"$OLD/perf-msrs-env"
RUN_ENV=("${BASE[@]}"); run modules/25-perf-msrs-gp.sh
is "25: 설치된 스크립트와 유닛이 새 위치를 가리킨다" '(( rc == 0 )) && points_to "$PREFIX/perf-msrs-env" "$H/usr/local/sbin/stealthvm-perf-msrs-gp-apply" "$UNITS/stealthvm-perf-msrs-gp.service"'
param stealthvm_perf_msr_gp_shaping; RUN_ENV=(); run_installed /usr/local/sbin/stealthvm-perf-msrs-gp-apply
is "25: 부팅 때 새 파일의 값이 적용된다" '(( rc == 0 )) && [[ "$(value "$PARAMS/stealthvm_perf_msr_gp_shaping")" == 1 ]]'

# ── 27 ──
RUN_ENV=("${BASE[@]}"); run modules/27-anchor-migration.sh
is "27: 훅과 정리 서비스, 타이머가 새 위치를 가리킨다" '(( rc == 0 )) && points_to "$PREFIX/anchor-migration-env" "$H/etc/libvirt/hooks/qemu.d/85-stealthvm-anchor.sh" "$UNITS"/stealthvm-anchor-cookie-gc.{service,timer}'

# ── 28 ──
printf 'STEALTHVM_SIDECHAN_ENABLE=1\nSTEALTHVM_SIDECHAN_PROFILE_INT=1\n' >"$OLD/sidechan-env"
RUN_ENV=("${BASE[@]}"); run modules/28-sidechan-msrs.sh
is "28: 설치된 스크립트와 유닛이 새 위치를 가리킨다" '(( rc == 0 )) && points_to "$PREFIX/sidechan-env" "$H/usr/local/sbin/stealthvm-sidechan-msrs-apply" "$UNITS/stealthvm-sidechan-msrs.service"'
param stealthvm_sidechan_msrs_profile; RUN_ENV=(); run_installed /usr/local/sbin/stealthvm-sidechan-msrs-apply
is "28: 부팅 때 새 파일의 값이 적용된다" '(( rc == 0 )) && [[ "$(value "$PARAMS/stealthvm_sidechan_msrs_profile")" == 4 ]]'

# ── 32 ──
printf 'STEALTHVM_HV_%s=0\n' FASTPATH_XMM EVMCS_TRACE DIRECTHYPERCALL ENLIGHTEN_VMENTRY_MODE AMD_NESTED_TLB >"$OLD/hv-nested-env"
param hv_evmcs_trace
RUN_ENV=("${BASE[@]}" STEALTHVM_HV_EVMCS_TRACE=2); run modules/32-hv-nested.sh
is "32: 설치 직후의 적용도 새 파일을 쓴다" '(( rc == 0 )) && [[ "$(value "$PARAMS/hv_evmcs_trace")" == 2 ]]'
is "32: 설치된 스크립트와 유닛이 새 위치를 가리킨다" 'points_to "$PREFIX/hv-nested-env" "$H/usr/local/sbin/kvm-hv-nested-apply" "$UNITS/kvm-hv-nested.service"'
param hv_evmcs_trace; RUN_ENV=(); run_installed /usr/local/sbin/kvm-hv-nested-apply
is "32: 부팅 때 새 파일의 값이 적용된다" '(( rc == 0 )) && [[ "$(value "$PARAMS/hv_evmcs_trace")" == 2 ]]'

# ── 유닛에 적을 수 없는 위치 ──
snap "$H/usr/local" "$H/etc" >"$S/before"
for m in 19-rdtsc-shaping 21-preempt-timer-latency 24-fastpath-nested 25-perf-msrs-gp 27-anchor-migration 28-sidechan-msrs 32-hv-nested; do
    mkdir -p "$H/srv/with space"; cp "$PREFIX"/* "$H/srv/with space/"
    RUN_ENV=(STEALTHVM_PREFIX="$H/srv/with space" STEALTHVM_SEED=unit-test STEALTHVM_PREEMPT_TIMER_ENABLE=1); run "modules/$m.sh"
    is "${m%%-*}: 공백이 있는 위치는 설치하기 전에 거부한다" '(( rc != 0 )) && said "cannot be used in a systemd unit" && diff "$S/before" <(snap "$H/usr/local" "$H/etc")'
done
finish
