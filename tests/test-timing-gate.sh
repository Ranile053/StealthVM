#!/usr/bin/env bash
# tests/test-timing-gate.sh
# Runs the real modules/16-timing-hardening.sh with a stub cpuid(1) and checks
# the CPUID_TSC_FREQ vs host TSC gate. Needs no root or KVM; writes only to a
# temporary directory.
#
# Usage: bash tests/test-timing-gate.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
source "${ROOT}/tests/sandbox-tools.sh"; deny_host_tools "${WORK}/denied"   # H3

# i7-11800H: brand text says 2.30GHz, CPUID 0x15 gives 38.4 MHz * 120 / 2.
HOST_HZ=2304000000
TEN_PPM=$(( HOST_HZ / 100000 ))
BRAND='CPUID_BRAND="Intel(R) Core(TM) i7-11800H @ 2.30GHz"'

mkdir -p "${WORK}/bin" "${WORK}/modules"
printf '%s\n' test-boot >"$WORK/boot_id"
# 실제 부팅 ID나 호스트 설정을 읽지 않는다.
cp -R "$ROOT/lib" "$WORK/lib"
sed "s#/proc/sys/kernel/random/boot_id#$WORK/boot_id#g" "$ROOT/modules/16-timing-hardening.sh" >"$WORK/modules/16-timing-hardening.sh"
cat >"${WORK}/bin/cpuid" <<'EOF'
#!/usr/bin/env bash
leaf=0
while (( $# )); do
    [[ "$1" == "-l" ]] && leaf="$2"
    shift
done
case "${leaf}" in
    0x15) regs="eax=0x00000002 ebx=0x00000078 ecx=0x0249f000" ;;
    0x6)  regs="eax=0x00000004 ebx=0x00000000 ecx=0x00000000" ;;
    *)    regs="eax=0x00000000 ebx=0x00000000 ecx=0x00000000" ;;
esac
printf 'CPU:\n   0x%08x 0x00: %s edx=0x00000000\n' "${leaf}" "${regs}"
EOF
chmod +x "${WORK}/bin/cpuid"

passed=0
failed=0

# check NAME pass|fail LOG_REGEX [CONF_LINE...]
# pass: the module succeeds and publishes the host-derived HOST_TSC_HZ.
# fail: the module aborts and publishes nothing.
check() {
    local name="$1" want="$2" regex="$3" rc problem=""
    shift 3
    rm -rf "${WORK}/out"
    printf '%s\n' 'STEALTHVM_SEED="test"' "$@" >"${WORK}/stealthvm.conf"
    env -u CPUID_BRAND -u CPUID_TSC_FREQ -u TSC_TOLERANCE_PPM -u TSC_ENV_FILE \
        -u TIMING_FORCE_HPET \
        PATH="${WORK}/bin:${PATH}" STEALTHVM_ROOT="${CHECK_ROOT:-${ROOT}}" \
        STEALTHVM_CONF="${WORK}/stealthvm.conf" STEALTHVM_PREFIX="${WORK}/out" \
        bash "${WORK}/modules/16-timing-hardening.sh" >"${WORK}/log" 2>&1
    rc=$?

    if [[ "${want}" == pass ]]; then
        (( rc == 0 )) || problem+=" [expected success, exit ${rc}]"
        grep -qx "HOST_TSC_HZ=${HOST_HZ}" "${WORK}/out/tsc-env" 2>/dev/null \
            || problem+=" [tsc-env lacks HOST_TSC_HZ=${HOST_HZ}]"
    else
        (( rc != 0 )) || problem+=" [expected abort, exit 0]"
        [[ ! -e "${WORK}/out/tsc-env" ]] || problem+=" [tsc-env was published]"
    fi
    grep -Eq -- "${regex}" "${WORK}/log" || problem+=" [log lacks /${regex}/]"

    if [[ -z "${problem}" ]]; then
        passed=$(( passed + 1 ))
        printf 'ok    %s\n' "${name}"
    else
        failed=$(( failed + 1 ))
        printf 'FAIL  %s:%s\n' "${name}" "${problem}"
        sed 's/^/      | /' "${WORK}/log"
    fi
}

# Brand text is not a TSC value.
check "brand 2.30GHz, host and configured TSC 2304 MHz" pass 'delta=0 ppm' \
    "${BRAND}" "CPUID_TSC_FREQ=${HOST_HZ}"
check "brand text without a GHz figure" pass 'delta=0 ppm' \
    'CPUID_BRAND="13th Gen Intel(R) Core(TM) i9-13900K"' "CPUID_TSC_FREQ=${HOST_HZ}"
check "CPUID_BRAND unset" pass 'delta=0 ppm' "CPUID_TSC_FREQ=${HOST_HZ}"
mapfile -t shipped < <(grep -E '^(CPUID_BRAND|CPUID_TSC_FREQ|TSC_TOLERANCE_PPM)=' \
    "${ROOT}/stealthvm.conf.example" | tr -d '\r')
check "stealthvm.conf.example values on an i7-11800H host" pass 'delta=0 ppm' "${shipped[@]}"

# Default 10 ppm tolerance, both sides of the limit.
check "configured TSC exactly +10 ppm" pass 'delta=10 ppm' \
    "${BRAND}" "CPUID_TSC_FREQ=$(( HOST_HZ + TEN_PPM ))"
check "configured TSC exactly -10 ppm" pass 'delta=10 ppm' \
    "${BRAND}" "CPUID_TSC_FREQ=$(( HOST_HZ - TEN_PPM ))"
check "configured TSC 1 Hz past +10 ppm" fail '11 ppm > 10 ppm' \
    "${BRAND}" "CPUID_TSC_FREQ=$(( HOST_HZ + TEN_PPM + 1 ))"
check "configured TSC 1 Hz past -10 ppm" fail '11 ppm > 10 ppm' \
    "${BRAND}" "CPUID_TSC_FREQ=$(( HOST_HZ - TEN_PPM - 1 ))"
check "base clock 2300000000 configured as the TSC" fail '1737 ppm > 10 ppm' \
    "${BRAND}" "CPUID_TSC_FREQ=2300000000"

# No configured value: warn and skip, still publish the host rate.
check "CPUID_TSC_FREQ missing" pass 'WARN.*CPUID_TSC_FREQ is not set; skipping' "${BRAND}"
check "CPUID_TSC_FREQ empty" pass 'WARN.*CPUID_TSC_FREQ is not set; skipping' \
    "${BRAND}" 'CPUID_TSC_FREQ=""'

# Malformed values abort instead of being skipped or misread.
for bad in 0 -2304000000 2.304GHz '2304000000 Hz' 02304000000 99999999999999999999; do
    check "CPUID_TSC_FREQ='${bad}'" fail 'CPUID_TSC_FREQ=.* must be a positive integer in Hz' \
        "${BRAND}" "CPUID_TSC_FREQ='${bad}'"
done
check "TSC_TOLERANCE_PPM='10.5' does not disable the gate" fail 'TSC_TOLERANCE_PPM=.* must be a whole number' \
    "${BRAND}" "CPUID_TSC_FREQ=2300000000" 'TSC_TOLERANCE_PPM=10.5'

# conf.d fragments are read after stealthvm.conf, as in load_config, so the gate has
# to judge the value that the other modules see.
mkdir -p "${WORK}/conf/stealthvm.conf.d"
echo 'CPUID_TSC_FREQ=2300000000' >"${WORK}/conf/stealthvm.conf.d/90-test.conf"
CHECK_ROOT="${WORK}" check "a conf.d fragment replaces CPUID_TSC_FREQ" fail '1737 ppm > 10 ppm' \
    "${BRAND}" "CPUID_TSC_FREQ=${HOST_HZ}"

printf '\n%d passed, %d failed\n' "${passed}" "${failed}"
(( failed == 0 ))
