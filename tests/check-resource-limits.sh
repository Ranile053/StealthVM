#!/usr/bin/env bash
# CPU·페이지·TSC 입력은 임시 디렉터리에서만 읽는다.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
S="$(mktemp -d)"; trap 'rm -rf -- "$S"' EXIT
PY=""
for c in python3 python; do   # Windows 의 python3 은 실행되지 않는 Store 대역일 수 있다
    if "$c" -I -c '' >/dev/null 2>&1; then PY="$(command -v "$c")"; break; fi
done
[[ -n "$PY" ]] || { echo "SKIP: python3 이 필요합니다" >&2; exit 77; }
python3() { "$PY" "$@"; }
# 대역이 없는 host 명령은 보이지 않는다 (H3).
source "$root/tests/sandbox-tools.sh"
strict_tools "$S"
source "$S/bash_env"
host_path="$PATH" PATH="$S/bin:$S/tools"
tr -d '\r' <"$root/lib/resource-checks.sh" | sed -e "s#/sys/devices/system/cpu/online#$S/online#g" \
    -e "s#/proc/sys/kernel/random/boot_id#$S/boot#g" -e "s#/proc/cpuinfo#$S/flags#g" >"$S/guards"
source "$S/guards"
die() { echo "$*" >&2; exit 1; }
log_step() { :; }
log_info() { :; }
mountpoint() { return 0; }
sudo() { echo "unexpected write" >"$S/write"; exit 99; }
reject() { if ( "$@" ) 2>/dev/null; then echo "unexpected success: $*"; exit 1; fi; }
echo 0-7 >"$S/online"; VM_VCPUS=4; HOST_CPUS=0-3; GUEST_CPUS=4-7
check_cpu_placement
for g in 4-6 4-8 5-8 3-6 4,5,6,7 4-4,4-6 04-07; do GUEST_CPUS="$g" reject check_cpu_placement; done
HOST_CPUS=0-2,2 reject check_cpu_placement
echo "ok: CPU bounds, counts, overlap, duplicates"
# 실제 상대/절대 경로의 마운트나 libvirt 설정에 접근하지 않는다.
sed -n '/^setup_hugepages() {/,/^}/p' "$root/modules/05-performance.sh" | sed \
    -e "s#/proc/cpuinfo#$S/flags#g" -e "s#/sys/kernel/mm/hugepages#$S#g" \
    -e "s#/etc/libvirt#$S#g" >"$S/pages"
source "$S/pages"
echo empty >"$S/flags"
VM_RAM=1; HUGEPAGE_SIZE=1G
reject setup_hugepages
for size in 1G 2M; do
    echo pdpe1gb >"$S/flags"
    if [[ "$size" == 1G ]]; then kb=1048576; pages=1; else kb=2048; pages=512; fi
    HUGEPAGE_SIZE="$size"; pool="$S/hugepages-${kb}kB"; mkdir "$pool"
    echo "$pages" >"$pool/free_hugepages"; echo 1 >"$pool/resv_hugepages"
    reject setup_hugepages
    echo 0 >"$pool/resv_hugepages"; setup_hugepages
done
HUGEPAGE_SIZE=4G reject setup_hugepages
[[ ! -e "$S/write" ]]
echo "ok: no fallback or pool write, free minus reserved"
echo boot >"$S/boot"
CPUID_TSC_FREQ=2304000000; now="$(date +%s)"
cat >"$S/record" <<EOF
TSC_BOOT_ID=boot
TSC_RECORDED_AT=$now
TSC_SOURCE=cpuid15
TSC_CONFIG_HZ=2304000000
TSC_LIMIT_PPM=10
HOST_TSC_HZ=2304000000
ARAT_PRESENT=1
HPET_PRESENT=no
EOF
read_tsc_record "$S/record"
reject read_tsc_record "$S/missing"
for change in 's/=boot/=old/' "s/=$now/=$((now-86401))/" "s/=$now/=$((now+300))/" \
    's/cpuid15/cpuid16/' '/TSC_CONFIG/s/2304/2305/' '/HOST_TSC/s/2304/2305/' 's/PPM=10/PPM=11/'; do
    sed "$change" "$S/record" >"$S/bad"
    reject read_tsc_record "$S/bad"
done
echo "ok: stale, foreign, missing and mismatched TSC rejected"
grep -qx 'STEALTHVM_CACHE_FIDELITY="false"' "$root/stealthvm.conf.example"
grep -Fq 'STEALTHVM_CACHE_FIDELITY:=false' "$root/modules/19-rdtsc-shaping.sh"
echo "ok: global cache policy defaults off"

for key in STEALTHVM_FASTPATH_SHAPE_ENABLED STEALTHVM_PREEMPT_TIMER_ENABLE STEALTHVM_ACPI_DEEP_BERT_PPTT; do
    grep -qx "$key=\"0\"" "$root/stealthvm.conf.example"
done
grep -qx 'FEATURE_CONTROL_INIT="false"' "$root/stealthvm.conf.example"
grep -Fq 'FEATURE_CONTROL_INIT:-false' "$root/modules/08-kvm-patch.sh"
grep -Fq 'STEALTHVM_FASTPATH_SHAPE_ENABLED:=0' "$root/modules/24-fastpath-nested.sh"
grep -Fq 'STEALTHVM_PREEMPT_TIMER_ENABLE:=0' "$root/modules/21-preempt-timer-latency.sh"
grep -Fq 'STEALTHVM_ACPI_DEEP_BERT_PPTT:=0' "$root/modules/31-acpi-deep-tables.sh"
# 라이브러리 모드에서 기본값이 호스트 타이머 지연을 쓰지 않는지 확인한다.
(
    PATH="$host_path"   # 모듈 19 가 라이브러리 모드에서 찾는 명령은 여기서 정하지 않는다
    deny_host_tools "$S/denied"
    unset STEALTHVM_PREEMPT_TIMER_ENABLE
    STEALTHVM_ROOT="$root" STEALTHVM_RUN_DIR="$S/run" STEALTHVM_PREFIX="$S" STEALTHVM_SEED=test STEALTHVM_LIB=1 source "$root/modules/19-rdtsc-shaping.sh"
    [[ "$R7_ARM_CYCLES" == 0 && "$R7_FIRE_NS" == 0 ]]
)
echo "ok: unverified timer, feature-control and BERT/PPTT policies default off"
