#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════
#  모듈 13: TPM/타이밍 심화 오케스트레이터 (R4 D4-tpm-timing-deep)
#    - 응답 지연 주입기 (libtpm-latency.so) 빌드 (rustc 가용 시)
#    - swtpm 소스 패치 (TPM_PT_MANUFACTURER 완전 위조) 재실행
#    - EK 인증서 주입 + PCR0 reference 시드 안내
#    - KERNEL_CMDLINE_PATCH=true 로 05-performance.sh 를 재호출하여
#      GRUB 커맨드라인에 tsc=reliable + isolcpus + hugepages 반영
# ═══════════════════════════════════════════════════════════════
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$SCRIPT_DIR/lib/common.sh"
load_config "$SCRIPT_DIR/stealthvm.conf"

LIB_DIR="/opt/stealthvm/lib"
LATENCY_SO="${LIB_DIR}/libtpm-latency.so"
LATENCY_SRC="$SCRIPT_DIR/templates/tpm/latency-inject.rs"

build_latency_injector() {
    log_step "TPM 응답 지연 주입기 빌드"

    if [[ "${TPM_LATENCY_INJECT:-true}" != "true" ]]; then
        log_info "TPM_LATENCY_INJECT=false — 빌드 건너뜀"
        return 0
    fi
    if [[ ! -f "$LATENCY_SRC" ]]; then
        log_warn "소스 미발견: $LATENCY_SRC — 건너뜀"
        return 0
    fi
    if ! command -v rustc &>/dev/null; then
        log_warn "rustc 미설치 — libtpm-latency.so 빌드 생략"
        log_info "  수동 빌드: rustc --crate-type cdylib $LATENCY_SRC -o $LATENCY_SO"
        return 0
    fi

    sudo mkdir -p "$LIB_DIR"
    if sudo rustc --crate-type cdylib "$LATENCY_SRC" -o "$LATENCY_SO" 2>&1 | \
        while read -r line; do log_info "  $line"; done
    then
        log_ok "빌드 완료: $LATENCY_SO"
    else
        log_err "libtpm-latency.so 빌드 실패 — rustc 로그 확인"
        return 1
    fi
}

maybe_patch_swtpm() {
    log_step "swtpm 소스 패치 (선택적)"
    if [[ "${TPM_PATCH_SOURCE:-false}" != "true" ]]; then
        log_info "TPM_PATCH_SOURCE=false — libtpms 재빌드 건너뜀"
        log_info "  활성화하려면 stealthvm.conf: TPM_PATCH_SOURCE=\"true\""
        return 0
    fi
    bash "$SCRIPT_DIR/modules/04-tpm-setup.sh" --patch-source
}

guide_ek_pcr0() {
    log_step "EK 인증서 / PCR0 reference 상태"
    if [[ -n "${TPM_EK_CERT_PATH:-}" && -f "${TPM_EK_CERT_PATH}" ]]; then
        log_ok "EK 인증서 발견: ${TPM_EK_CERT_PATH}"
    else
        log_warn "TPM_EK_CERT_PATH 미설정 — 원격 attestation 대응 불가"
        log_info "  제조사 CA 서명 EK 인증서를 /opt/stealthvm/pki/ 에 배치 후"
        log_info "  stealthvm.conf: TPM_EK_CERT_PATH=\"...\""
    fi
    if [[ -n "${TPM_PCR0_REFERENCE_PATH:-}" && -f "${TPM_PCR0_REFERENCE_PATH}" ]]; then
        log_ok "PCR0 reference 발견: ${TPM_PCR0_REFERENCE_PATH}"
    else
        log_warn "TPM_PCR0_REFERENCE_PATH 미설정 — swtpm 기본 PCR0 (zero + OVMF) 노출"
        log_info "  실하드웨어 tpm2_pcrread sha256:0 결과 또는 EventLog 를 저장 후"
        log_info "  stealthvm.conf: TPM_PCR0_REFERENCE_PATH=\"...\""
    fi
}

maybe_run_tpm_setup() {
    log_step "04-tpm-setup.sh 재실행"
    bash "$SCRIPT_DIR/modules/04-tpm-setup.sh"
}

maybe_apply_kernel_cmdline() {
    log_step "커널 커맨드라인 적용 (선택적)"
    if [[ "${KERNEL_CMDLINE_PATCH:-false}" != "true" ]]; then
        log_info "KERNEL_CMDLINE_PATCH=false — GRUB 수정 건너뜀"
        log_info "  활성화하려면 stealthvm.conf: KERNEL_CMDLINE_PATCH=\"true\""
        return 0
    fi
    bash "$SCRIPT_DIR/modules/05-performance.sh"
}

show_summary() {
    log_step "R4 D4-tpm-timing-deep 적용 요약"
    echo
    echo "  TPM_TYPE                : ${TPM_TYPE:-swtpm}"
    echo "  TPM_MANUFACTURER         : ${TPM_MANUFACTURER:-IFX}"
    echo "  TPM_FIRMWARE_VERSION     : ${TPM_FIRMWARE_VERSION:-7.85}"
    echo "  TPM_PATCH_SOURCE         : ${TPM_PATCH_SOURCE:-false}"
    echo "  TPM_LATENCY_INJECT       : ${TPM_LATENCY_INJECT:-true} ($(test -f "$LATENCY_SO" && echo "built" || echo "missing"))"
    echo "  TPM_EK_CERT_PATH         : ${TPM_EK_CERT_PATH:-<unset>}"
    echo "  TPM_EK_CA_CERT_PATH      : ${TPM_EK_CA_CERT_PATH:-<unset>}"
    echo "  TPM_PCR0_REFERENCE_PATH  : ${TPM_PCR0_REFERENCE_PATH:-<unset>}"
    echo "  KERNEL_CMDLINE_PATCH     : ${KERNEL_CMDLINE_PATCH:-false}"
    echo
    # F7: separate what THIS module actually does/orchestrates from what later
    # modules wire up. Module 13 only builds the latency injector and re-invokes
    # modules 04 (swtpm/EK/PCR0) and 05 (kernel cmdline); the LD_PRELOAD /
    # overcommit / IRQ-affinity / NUMA wiring is done by later modules and
    # cannot be verified from here, so it must NOT be marked done ([v]).
    echo "  이 모듈(13)이 직접 수행 / 오케스트레이션 ([v]):"
    echo "   [v] libtpm-latency.so 빌드 (rustc 가용 시 — 이 모듈이 직접 생성)"
    echo "   [v] TPM_PT_MANUFACTURER 'SW'/'IBM' 위조: TPM_PATCH_SOURCE=true 시"
    echo "       maybe_patch_swtpm → 모듈 04 --patch-source 호출"
    echo "   [v] swtpm-localca issuer / EK 인증서: maybe_run_tpm_setup → 모듈 04"
    echo "       (TPM_EK_CERT_PATH 설정 시 유효)"
    echo "   [v] PCR0 all-zero + OVMF deterministic extend: 모듈 04 (TPM_PCR0_REFERENCE_PATH 시)"
    echo "   [v] GRUB tsc=reliable/isolcpus/hugepages: KERNEL_CMDLINE_PATCH=true 시 모듈 05 호출"
    echo
    echo "  후속/타 모듈이 배선 — 모듈 13 범위 밖, 여기서 검증 불가 ([→]):"
    echo "   [→] swtpm us-level 응답: libtpm-latency.so LD_PRELOAD 주입"
    echo "   [→] RDTSC/CPUID VM-exit 지터: -overcommit cpu-pm=on + <qemu:override> PV enforce"
    echo "   [→] IRQ smp_affinity CPU idx>=64 멀티워드 마스크"
    echo "   [→] AllowedMemoryNodes=0 cross-NUMA 할당 (numactl 자동 도출)"
    echo "       (위 [→] 4개 배선은 후속 모듈 04/05/06/07 소관 — 모듈 13 은 주입기 빌드만 담당)"
    echo
}

main() {
    build_latency_injector
    maybe_patch_swtpm
    maybe_run_tpm_setup
    guide_ek_pcr0
    maybe_apply_kernel_cmdline
    show_summary
    log_step "완료"
    log_info "다음 단계: 06-xml-generate.sh 재실행 (TPM PCR banks + overcommit cpu-pm=on 반영)"
}

main "$@"
