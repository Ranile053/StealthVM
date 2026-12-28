#!/usr/bin/env bash
# tests/check-msr-ignore-policy.sh -- StealthVM MSR 예외 정책 기본값 정적 게이트.
#
# 구현되지 않은(미등록) MSR 접근은 아키텍처 기본 동작(#GP)을 따라야 하며, 설치
# 스크립트가 ignore_msrs=1 / report_ignored_msrs=0 으로 이를 조용한 0 반환으로
# 바꾸면 안 된다. 이 게이트는 설치 경로(모듈 / install.sh / conf)가 아래 불변식을
# 지키는지 순수 정적(grep/bash)으로 검사한다. 커널 build/모듈 적재는 이 환경에서
# 검증 불가 -- 소스가 생성하는 modprobe 라인만 검사한다.
#
# 불변식:
#   1. 설치 경로의 어떤 `options kvm ...` 라인도 ignore_msrs=1 을 쓰지 않는다.
#   2. 설치 경로의 어떤 `options kvm ...` 라인도 report_ignored_msrs=0 을 쓰지 않는다.
#   3. modules/01-base-setup.sh 가 options kvm ignore_msrs=0 을 기록한다.
#   4. modules/15-pmu-lbr-hardening.sh 가 options kvm ignore_msrs=0 enable_pmu=1 을 기록한다.
#   5. modules/25-perf-msrs-gp.sh 의 opt-in 라인은 ignore_msrs=0 이다.
#   6. modules/01 이 선택적 MSR #GP shaping(stealthvm_msr_gp_shaping=1)을 켜되,
#      실제 kvm.ko 지원 여부 probe 뒤에만 기록한다.
#   7. modules/17-hv-msr-hardening.sh preflight 기대값이 0/N(#GP) 이다.
#
# 최종 effective 값: 설치 경로가 쓰는 `options kvm ... ignore_msrs=` 값은 전부 0
# 이므로 modprobe 가 /etc/modprobe.d 전체를 병합해도 effective ignore_msrs=0.
#
# patches/ reference/ 와 이 게이트 자신은 제외한다(정책 설명 주석 오탐 방지).
# Exit: 0 clean, 1 위반, 2 setup error. 절대 self-skip 하지 않는다.
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
cd "${REPO_ROOT}"

ok()  { printf 'ok  : %s\n' "$*"; }
err() { printf 'FAIL: %s\n' "$*" >&2; }

fails=0

M01="modules/01-base-setup.sh"
M15="modules/15-pmu-lbr-hardening.sh"
M17="modules/17-hv-msr-hardening.sh"
M25="modules/25-perf-msrs-gp.sh"

for f in "${M01}" "${M15}" "${M17}" "${M25}" install.sh stealthvm.conf.example; do
    [[ -r "${REPO_ROOT}/${f}" ]] || { err "missing input: ${f}"; exit 2; }
done

# 설치 경로 파일 목록 (patches/ reference/ tests/ 제외).
declare -a INSTALL_PATHS=()
while IFS= read -r p; do
    [[ -n "$p" ]] || continue
    INSTALL_PATHS+=("$p")
done < <(
    { ls modules/*.sh 2>/dev/null
      ls lib/*.sh 2>/dev/null
      ls conf/stealthvm.conf.d/*.conf 2>/dev/null
      echo install.sh
      echo stealthvm.conf.example
    } | sort -u )
(( ${#INSTALL_PATHS[@]} > 0 )) || { err "no install-path files found"; exit 2; }

# 1+2) 금지: options kvm 라인의 ignore_msrs=1 / report_ignored_msrs=0.
bad="$(grep -nE 'options[[:space:]]+kvm[^#]*(ignore_msrs=1([^0-9]|$)|report_ignored_msrs=0([^0-9]|$))' "${INSTALL_PATHS[@]}" 2>/dev/null || true)"
if [[ -n "${bad}" ]]; then
    err "금지된 MSR 정책이 설치 경로에 남아 있음 (ignore_msrs=1 / report_ignored_msrs=0):"
    printf '%s\n' "${bad}" | sed 's/^/    /' >&2
    fails=$(( fails + 1 ))
else
    ok "설치 경로에 ignore_msrs=1 / report_ignored_msrs=0 modprobe 라인 없음 (아키텍처 #GP 기본값)"
fi

# 3) 모듈 01: ignore_msrs=0.
if grep -qF 'options kvm ignore_msrs=0' "${M01}"; then
    ok "모듈 01: options kvm ignore_msrs=0 기록"
else
    err "모듈 01: 'options kvm ignore_msrs=0' 를 찾지 못함"; fails=$(( fails + 1 ))
fi

# 4) 모듈 15: ignore_msrs=0 (+ enable_pmu 유지).
if grep -qE 'options kvm ignore_msrs=0[[:space:]]+enable_pmu=1' "${M15}"; then
    ok "모듈 15: options kvm ignore_msrs=0 enable_pmu=1 기록"
else
    err "모듈 15: 'options kvm ignore_msrs=0 ... enable_pmu=1' 를 찾지 못함"; fails=$(( fails + 1 ))
fi

# 5) 모듈 25 opt-in: ignore_msrs=0.
if grep -qF 'stealthvm_perf_msr_gp_shaping=1 ignore_msrs=0' "${M25}"; then
    ok "모듈 25: perf-MSR opt-in 라인이 ignore_msrs=0"
else
    err "모듈 25: 'stealthvm_perf_msr_gp_shaping=1 ignore_msrs=0' 를 찾지 못함"; fails=$(( fails + 1 ))
fi

# 6) 모듈 01: 선택적 shaping 활성 + kvm.ko 지원 probe 유지.
if grep -qF 'stealthvm_msr_gp_shaping=1' "${M01}"; then
    ok "모듈 01: stealthvm_msr_gp_shaping=1 (선택적 MSR #GP shaping) 활성"
else
    err "모듈 01: 'stealthvm_msr_gp_shaping=1' 활성화를 찾지 못함"; fails=$(( fails + 1 ))
fi
if grep -qF '/sys/module/kvm/parameters/stealthvm_msr_gp_shaping' "${M01}"; then
    ok "모듈 01: kvm.ko 지원 probe 유지 (불가능한 옵션으로 적재가 깨지지 않도록)"
else
    err "모듈 01: kvm.ko 지원 probe 를 찾지 못함"; fails=$(( fails + 1 ))
fi

# 7) 모듈 17 preflight 기대값이 0/N.
if grep -qF '"${ignore}" == "N"' "${M17}" && grep -qF 'expected 0/N' "${M17}"; then
    ok "모듈 17: preflight ignore_msrs 기대값 0/N (#GP)"
else
    err "모듈 17: preflight 기대값이 0/N 으로 갱신되지 않음"; fails=$(( fails + 1 ))
fi
if grep -qF 'expected 1/Y' "${M17}"; then
    err "모듈 17: 낡은 기대값 'expected 1/Y' 가 남아 있음"; fails=$(( fails + 1 ))
fi

echo ""
if (( fails == 0 )); then
    ok "msr-ignore-policy: 모든 불변식 충족 (최종 effective ignore_msrs=0 = 아키텍처 #GP)"
    exit 0
fi
err "msr-ignore-policy: ${fails} 개 위반"
exit 1
