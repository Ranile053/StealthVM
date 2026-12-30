#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════
#  모듈 04: TPM 설정 (swtpm 제조사 위조)
#
#  기본 guest 의 TPM 은 libvirt 가 만들고 관리한다. 이 모듈의 상태는 그 guest 에
#  연결되지 않는다. swtpm 을 직접 운용할 때만 쓰는 별도 수동 작업이다 (D-09).
#
#  상태 보존 (H-08): tpm2-00.permall 에는 EK/SRK 와 guest 가 봉인한 비밀이 있다.
#    - 있는지는 쓰기와 같은 권한(sudo)으로 확인하고, 확인할 수 없으면 중단한다.
#    - STEALTHVM_TPM_REINIT=1 일 때만 다시 초기화한다. 그 밖에는 지우거나 덮어쓰지 않는다.
#    - 잠금 파일은 건드리지 않는다. 다른 swtpm 이 쓰는 중이면 swtpm_setup 이 거절한다.
#
#  R4-D4:
#    - vendor_id 계산을 전역 헬퍼로 이관 (patch_swtpm_source scoping 버그 수정)
#    - swtpm_setup 이 제조사 옵션을 지원하면 자동 전달
#    - 설치 직후 TPM_PT_MANUFACTURER readback 검증
#    - EK 인증서 주입 + PCR0 reference seed 호출
#    - 배포용 swtpm 런처는 설치하지 않음
# ═══════════════════════════════════════════════════════════════
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$SCRIPT_DIR/lib/common.sh"
load_config "$SCRIPT_DIR/stealthvm.conf"

# --patch-source 가 설치하는 곳. /usr 의 libtpms 는 host 의 다른 VM 도 쓰므로 바꾸지 않는다.
LIBTPMS_PREFIX="/opt/stealthvm/libtpms"

# ─────────────────────────────────────────────────────────────
#  R4-D4: 공유 헬퍼 (patch_swtpm_source scoping 버그 수정)
# ─────────────────────────────────────────────────────────────
compute_tpm_vendor_id() {
    local m="${1:-${TPM_MANUFACTURER:-IFX}}"
    case "$m" in
        IFX)  echo "49465800" ;;  # "IFX\0"
        STM)  echo "53544D20" ;;  # "STM "
        INTC) echo "494E5443" ;;  # "INTC"
        AMD)  echo "414D4420" ;;  # "AMD "
        NTC)  echo "4E544300" ;;  # "NTC\0"
        *)    die "지원하지 않는 TPM_MANUFACTURER='$m' (IFX, STM, INTC, AMD, NTC)" ;;
    esac
}

compute_tpm_fw() {
    local v="${TPM_FIRMWARE_VERSION:-7.85}"
    echo "${v%%.*} ${v##*.}"
}

# 파이프로 grep -q 에 넘기면 pipefail 에서 SIGPIPE 때문에 "없음"이 될 수 있다.
swtpm_setup_supports() {
    local help
    help="$(swtpm_setup --help 2>&1)" || true
    [[ "$help" == *"$1"* ]]
}

# 상태를 바꾸는 명령과 같은 권한으로 경로를 확인해 present 또는 absent 를 출력한다.
# "볼 수 없음"은 "없음"이 아니다. 어느 쪽인지 모르면 실패한다.
tpm_path_state() {
    local rc=0
    sudo python3 -I -c '
import os, sys
try:
    os.lstat(sys.argv[1])
except FileNotFoundError:
    sys.exit(10)
except OSError as error:
    print(error, file=sys.stderr)
    sys.exit(11)' "$1" || rc=$?
    case "$rc" in
        0)  echo present ;;
        10) echo absent ;;
        *)  log_err "존재 여부를 확인할 수 없음 (rc=$rc): $1"; return 1 ;;
    esac
}

# --patch-source 로 설치한 libtpms 가 있으면 그것으로 실행한다.
with_tpm_library() {
    if [[ -e "$LIBTPMS_PREFIX/lib/libtpms.so.0" ]]; then
        sudo env LD_LIBRARY_PATH="$LIBTPMS_PREFIX/lib" "$@"
    else
        sudo "$@"
    fi
}

# 마무리 단계. 상태가 새것이든 보존한 것이든 같은 절차를 쓴다. 0 = 완료, 1 = 불일치
finish_tpm_setup() {
    local tpm_dir="$1" vendor_id="$2" manufacturer="$3" vrc=0
    # AR-07: 검증을 통과했을 때만 완료로 표시한다. 77 은 도구가 없어 확인하지 못한 것이다.
    verify_tpm_manufacturer "$vendor_id" "$manufacturer" || vrc=$?
    case "$vrc" in
        0)  sudo touch -- "$tpm_dir/.stealthvm-tpm-complete" || die "완료 표시 기록 실패: $tpm_dir"
            log_ok "TPM 설정 완료 (제조사 검증 통과): $tpm_dir" ;;
        77) log_warn "제조사 검증 불가 — 상태는 보존하되 완료로 표시하지 않음. 다음 실행에서 다시 검증합니다" ;;
        *)  log_err "swtpm 의 TPM_PT_MANUFACTURER 가 설정과 다름 — vTPM 상태는 그대로 두었습니다"
            return 1 ;;
    esac
}

setup_swtpm() {
    local manufacturer="${TPM_MANUFACTURER:-IFX}" model="${TPM_MODEL:-SLB9670}"
    local reinit="${STEALTHVM_TPM_REINIT:-0}"
    local vendor_id tpm_dir state marker setup_rc=0
    local -a args=()

    # 이름이 비면 TPM_DIR 이 모든 VM 의 상위 디렉터리를 가리키게 된다.
    [[ "${VM_NAME:-}" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]*$ ]] || die "안전하지 않은 VM_NAME: '${VM_NAME:-}'"
    tpm_dir="${TPM_DIR:-/var/lib/swtpm/$VM_NAME}"
    [[ "$tpm_dir" == /*[!/]* && "$tpm_dir" != *..* ]] || die "TPM_DIR 은 VM 전용 절대 경로여야 합니다: '$tpm_dir'"
    [[ "$reinit" == [01] ]] || die "STEALTHVM_TPM_REINIT='$reinit' 는 0 또는 1 이어야 합니다"
    vendor_id="$(compute_tpm_vendor_id "$manufacturer")" || exit 1
    check_command swtpm_setup

    log_step "vTPM 상태 확인: $tpm_dir"
    # SV-034: 여기서 "없음"이 확실하지 않으면 아무것도 바꾸지 않는다.
    state="$(tpm_path_state "$tpm_dir/tpm2-00.permall")" \
        || die "기존 vTPM 이 있는지 알 수 없어 중단합니다 — 아무것도 바꾸지 않음"
    marker="$(tpm_path_state "$tpm_dir/.stealthvm-tpm-complete")" \
        || die "vTPM 완료 표시를 확인할 수 없어 중단합니다 — 아무것도 바꾸지 않음"

    if [[ "$state" == present && "$reinit" != 1 ]]; then
        # AR-07: 상태 파일이 있다고 설정이 끝난 것은 아니다. 완료 표시가 없으면 상태를
        # 보존한 채 마무리 단계만 다시 한다.
        if [[ "$marker" == absent ]]; then
            log_warn "기존 vTPM 에 완료 표시가 없음 — 상태를 보존하고 마무리 단계만 다시 수행"
            if [[ -n "${TPM_EK_CERT_PATH:-}" ]]; then inject_ek_cert "$tpm_dir"; fi
            if [[ -n "${TPM_PCR0_REFERENCE_PATH:-}" ]]; then seed_pcr0_reference "$tpm_dir"; fi
        fi
        log_info "기존 vTPM 상태 보존 (다시 초기화하려면 STEALTHVM_TPM_REINIT=1 — EK/SRK/봉인 비밀 소실)"
        finish_tpm_setup "$tpm_dir" "$vendor_id" "$manufacturer"
        return
    fi

    # 새로 만든 디렉터리의 소유자만 정한다. 기존 디렉터리의 소유권은 바꾸지 않는다.
    if [[ "$(tpm_path_state "$tpm_dir")" == absent ]]; then
        sudo bash -c 'umask 022; mkdir -p -- "$1"' bash "$tpm_dir" || die "TPM 디렉터리 생성 실패: $tpm_dir"
        sudo chown tss:tss "$tpm_dir" 2>/dev/null || sudo chown "$(id -u):$(id -g)" "$tpm_dir" \
            || die "TPM 디렉터리 소유자 설정 실패: $tpm_dir"
    fi

    log_step "swtpm 초기화"
    args=(--tpm2 --tpmstate "$tpm_dir" --create-ek-cert --create-platform-cert)
    # swtpm_setup 의 표준 배포본에는 아래 두 옵션이 없다. 있을 때만 넘긴다 (M-24).
    if swtpm_setup_supports --tpm-manufacturer; then
        args+=(--tpm-manufacturer "$manufacturer")
    else
        log_warn "이 swtpm_setup 은 제조사 지정을 지원하지 않음 — libtpms 의 기본 제조사 값이 유지됩니다"
    fi
    if swtpm_setup_supports --tpm-model; then args+=(--tpm-model "$model"); fi
    # --allow-signing 은 EK 템플릿을 signing 가능으로 만들어 TCG EK-Credential-Profile 과
    # 어긋나므로 R4 에서는 제거
    if [[ "$state" == present ]]; then
        log_warn "STEALTHVM_TPM_REINIT=1 — 기존 vTPM 을 다시 초기화합니다. EK/SRK/봉인 비밀은 되돌릴 수 없습니다"
        args+=(--overwrite)   # 없으면 swtpm_setup 이 기존 상태를 보고 스스로 거절한다
    fi
    if [[ "$marker" == present ]]; then
        sudo rm -f -- "$tpm_dir/.stealthvm-tpm-complete" || die "이전 완료 표시 제거 실패"
    fi
    with_tpm_library swtpm_setup "${args[@]}" 2>&1 \
        | while IFS= read -r line; do log_info "  $line"; done || setup_rc=${PIPESTATUS[0]}
    if (( setup_rc != 0 )); then
        log_err "swtpm_setup 실패 (rc=$setup_rc) — 위 출력과 $tpm_dir 의 권한(tss 계정)을 확인하세요"
        return 1
    fi
    [[ "$(tpm_path_state "$tpm_dir/tpm2-00.permall")" == present ]] || die "swtpm_setup 이 상태 파일을 만들지 않음: $tpm_dir"
    log_ok "swtpm 초기화 완료: $tpm_dir"

    # R4-D4: EK-cert 주입 (사용자가 TPM_EK_CERT_PATH 제공 시)
    if [[ -n "${TPM_EK_CERT_PATH:-}" ]]; then
        inject_ek_cert "$tpm_dir"
    else
        log_info "TPM_EK_CERT_PATH 미설정 — swtpm-localca 가 EK 서명자로 남음 (templates/tpm/ek-cert-inject.sh 참조)"
    fi
    # R4-D4: PCR0 reference seed
    if [[ -n "${TPM_PCR0_REFERENCE_PATH:-}" ]]; then seed_pcr0_reference "$tpm_dir"; fi

    finish_tpm_setup "$tpm_dir" "$vendor_id" "$manufacturer"
}

# libtpms 소스 패치. 고정 리비전을 자기 디렉터리에서 빌드해 전용 경로에 설치한다.
# 고칠 정의가 하나라도 없으면 아무것도 바꾸기 전에 멈춘다. 확인한 v0.9.6 에는
# PLATFORM_MANUFACTURER 가 없어 여기서 멈춘다.
patch_swtpm_source() {
    log_step "libtpms 소스 패치 (TPM_PT_MANUFACTURER)"

    local manufacturer="${TPM_MANUFACTURER:-IFX}" mfr_full="${TPM_MANUFACTURER_FULL:-Infineon}"
    local rev="${LIBTPMS_REV:-v0.9.6}" commit="${LIBTPMS_COMMIT:-}"
    local vendor_id fw_major fw_minor build_dir profile_file define head
    local -a missing=()
    vendor_id="$(compute_tpm_vendor_id "$manufacturer")" || exit 1
    read -r fw_major fw_minor <<<"$(compute_tpm_fw)"
    [[ "$fw_major" =~ ^(0x)?[0-9a-fA-F]+$ && "$fw_minor" =~ ^(0x)?[0-9a-fA-F]+$ ]] \
        || die "TPM_FIRMWARE_VERSION='${TPM_FIRMWARE_VERSION:-}' 형식 오류 (예: 7.85)"
    [[ "$mfr_full" =~ ^[A-Za-z0-9\ ._-]+$ ]] || die "TPM_MANUFACTURER_FULL='$mfr_full' 에 쓸 수 없는 문자가 있음"
    # 기본 리비전은 커밋까지 고정한다. 다른 리비전을 쓰면 LIBTPMS_COMMIT 도 지정할 수 있다.
    if [[ -z "$commit" && "$rev" == v0.9.6 ]]; then commit=f8c2dc7e12a730dcca4220d7ac5ad86d13dfd630; fi

    sudo mkdir -p /opt/stealthvm/build
    build_dir="$(sudo mktemp -d /opt/stealthvm/build/libtpms.XXXXXX)" || die "빌드 디렉터리 생성 실패"
    sudo chown "$(id -u):$(id -g)" "$build_dir" || die "빌드 디렉터리 소유자 설정 실패"
    git -c advice.detachedHead=false clone --quiet --branch "$rev" --depth 1 https://github.com/stefanberger/libtpms.git "$build_dir/libtpms" \
        || die "libtpms '$rev' 클론 실패"
    cd "$build_dir/libtpms"
    head="$(git rev-parse HEAD)" || die "libtpms HEAD 조회 실패"
    [[ -z "$commit" || "$head" == "$commit" ]] || die "libtpms $rev 의 커밋 $head 가 고정값 $commit 와 다름 — 중단"

    profile_file="$(find . -name 'TpmProfile*.h' -path '*/tpm2/*' | sort | head -n 1)"
    [[ -n "$profile_file" ]] || die "TpmProfile 헤더 미발견 (libtpms $rev)"
    for define in PLATFORM_MANUFACTURER MANUFACTURER VENDOR_STRING_1 VENDOR_STRING_2 FIRMWARE_V1 FIRMWARE_V2; do
        grep -qE "^#define[[:space:]]+${define}\b" "$profile_file" || missing+=("$define")
    done
    if (( ${#missing[@]} > 0 )); then
        cd / && rm -rf -- "$build_dir"
        die "libtpms $rev 의 $profile_file 에 없는 정의: ${missing[*]} — 이 리비전은 --patch-source 로 바꿀 수 없습니다. 시스템의 libtpms 는 바꾸지 않았습니다"
    fi
    log_info "패치 대상: $profile_file (vendor_id=0x${vendor_id}, fw=${fw_major}.${fw_minor})"
    sed -i -E \
        -e "s|^#define[[:space:]]+PLATFORM_MANUFACTURER\b.*|#define PLATFORM_MANUFACTURER (0x${vendor_id})|" \
        -e "s|^#define[[:space:]]+MANUFACTURER\b.*|#define MANUFACTURER \"${manufacturer}\"|" \
        -e "s|^#define[[:space:]]+VENDOR_STRING_1\b.*|#define VENDOR_STRING_1 \"${manufacturer}\"|" \
        -e "s|^#define[[:space:]]+VENDOR_STRING_2\b.*|#define VENDOR_STRING_2 \"${mfr_full:0:4}\"|" \
        -e "s|^#define[[:space:]]+FIRMWARE_V1\b.*|#define FIRMWARE_V1 (${fw_major})|" \
        -e "s|^#define[[:space:]]+FIRMWARE_V2\b.*|#define FIRMWARE_V2 (${fw_minor})|" \
        "$profile_file" || die "libtpms 헤더 패치 실패"

    # 빌드 — R4: 실패 시 die (silent-success 금지)
    log_info "libtpms 빌드 중..."
    ./autogen.sh --with-tpm2 --with-openssl --prefix="$LIBTPMS_PREFIX" --libdir="$LIBTPMS_PREFIX/lib" \
        || die "libtpms autogen 실패"
    make -j"$(nproc)"     || die "libtpms make 실패"
    sudo make install     || die "libtpms make install 실패"
    cd / && sudo rm -rf -- "$build_dir"
    log_ok "libtpms $rev 설치 완료: $LIBTPMS_PREFIX (이 모듈만 사용하며 시스템 libtpms 는 그대로입니다)"
}

# ─────────────────────────────────────────────────────────────
#  R4-D4: EK 인증서 주입
# ─────────────────────────────────────────────────────────────
inject_ek_cert() {
    local tpm_dir="$1"
    local helper="$SCRIPT_DIR/templates/tpm/ek-cert-inject.sh"
    log_step "EK 인증서 주입 (NV 0x01C00002)"

    [[ -f "$helper" ]] || { log_warn "EK 주입 헬퍼 미발견: $helper"; return 0; }
    sudo test -f "${TPM_EK_CERT_PATH}" || die "TPM_EK_CERT_PATH 가 유효하지 않음: ${TPM_EK_CERT_PATH}"

    sudo env TPM_DIR="$tpm_dir" \
             TPM_EK_CERT_PATH="${TPM_EK_CERT_PATH}" \
             TPM_EK_CA_CERT_PATH="${TPM_EK_CA_CERT_PATH:-}" \
             TPM_MANUFACTURER="${TPM_MANUFACTURER:-IFX}" \
             bash "$helper" || die "EK 주입 실패"
    log_ok "EK 인증서 주입 완료"
}

# ─────────────────────────────────────────────────────────────
#  R4-D4: PCR0 reference 시드
# ─────────────────────────────────────────────────────────────
seed_pcr0_reference() {
    local tpm_dir="$1"
    local helper="$SCRIPT_DIR/templates/tpm/pcr0-reference.sh"
    log_step "PCR0 reference seed"

    [[ -f "$helper" ]] || { log_warn "PCR0 헬퍼 미발견: $helper"; return 0; }
    sudo test -f "${TPM_PCR0_REFERENCE_PATH}" || {
        log_warn "TPM_PCR0_REFERENCE_PATH 가 유효하지 않음: ${TPM_PCR0_REFERENCE_PATH}"
        return 0
    }

    sudo env TPM_DIR="$tpm_dir" \
             TPM_PCR0_REFERENCE_PATH="${TPM_PCR0_REFERENCE_PATH}" \
             bash "$helper" || die "PCR0 seed 실패"
    log_ok "PCR0 reference 시드 완료"
}

# ─────────────────────────────────────────────────────────────
#  R4-D4: TPM_PT_MANUFACTURER 검증
# ─────────────────────────────────────────────────────────────
# 제조사 값은 상태가 아니라 libtpms 가 정한다. 그래서 VM 의 상태를 열지 않고 빈 임시
# 상태로 확인한다. 0 = 일치, 77 = 도구가 없어 확인 불가, 그 밖 = 불일치나 실행 실패.
verify_tpm_manufacturer() {
    local expected_vid="$1" expected_mfr="$2" out mfr_hex
    log_step "TPM_PT_MANUFACTURER 검증 (tpm2_getcap --tcti=swtpm)"

    # AR-07: "tools absent" must NOT read as "verified OK".
    if ! command -v tpm2_getcap >/dev/null 2>&1 || ! command -v swtpm >/dev/null 2>&1; then
        log_warn "tpm2-tools 또는 swtpm 미설치 — 검증 불가(NOT verified). 프로덕션에서는 설치 필수"
        return 77
    fi

    # swtpm TCTI 는 path=P 에서 명령을 P 로, 제어를 P.ctrl 로 보낸다. 소켓을 둘 다 열고
    # 준비될 때까지 기다린다. 임시 프로세스와 디렉터리는 이 셸이 정리한다.
    out="$(with_tpm_library bash -s <<'SH'
set -euo pipefail
dir="$(mktemp -d "${TMPDIR:-/tmp}/vmtpm.XXXXXX")" child=""
trap 'if [[ -n "$child" ]]; then kill -- "$child" 2>/dev/null || true; wait "$child" 2>/dev/null || true; fi; rm -rf -- "$dir"' EXIT
mkdir -- "$dir/state"
swtpm socket --tpm2 --tpmstate dir="$dir/state" --flags not-need-init,startup-clear \
    --server type=unixio,path="$dir/tpm" --ctrl type=unixio,path="$dir/tpm.ctrl" >"$dir/log" 2>&1 </dev/null &
child=$!
for (( i = 0; i < 50; i++ )); do
    if [[ -S "$dir/tpm" && -S "$dir/tpm.ctrl" ]]; then break; fi
    if ! kill -0 "$child" 2>/dev/null; then break; fi
    sleep 0.1
done
if [[ ! -S "$dir/tpm" || ! -S "$dir/tpm.ctrl" ]]; then
    echo "swtpm 이 소켓을 열지 않음:" >&2
    cat -- "$dir/log" >&2
    exit 1
fi
TPM2TOOLS_TCTI="swtpm:path=$dir/tpm" tpm2_getcap properties-fixed </dev/null
SH
)" || { log_err "임시 TPM 검증 실패"; return 1; }

    mfr_hex="$(awk '/TPM2?_PT_MANUFACTURER/{getline; print $NF}' <<<"$out")"
    # strip 0x prefix if present
    mfr_hex="${mfr_hex#0[xX]}"
    [[ -n "$mfr_hex" ]] || { log_err "tpm2_getcap 응답 파싱 실패: $out"; return 1; }

    if [[ "${mfr_hex,,}" == "${expected_vid,,}" ]]; then
        log_ok "TPM_PT_MANUFACTURER=0x${mfr_hex} (= ${expected_mfr} / 기대값)"
        return 0
    else
        log_err "TPM_PT_MANUFACTURER=0x${mfr_hex} (기대: 0x${expected_vid} / ${expected_mfr})"
        return 1
    fi
}

main() {
    local tpm_type="${TPM_TYPE:-swtpm}"

    if [[ "$tpm_type" == "passthrough" ]]; then
        # AR-10: host TPM passthrough binds the physical TPM to the guest, which
        # couples host/guest trust state and requires EXCLUSIVE access (no host
        # service or other VM using tpm0). Refuse by default in a shared lab; the
        # shipped default is the isolated swtpm. Opt-in asserts exclusivity.
        if [[ "${STEALTHVM_ALLOW_TPM_PASSTHROUGH:-0}" != "1" ]]; then
            die "TPM_TYPE=passthrough 는 호스트 TPM 을 게스트에 직접 연결합니다(호스트/게스트 신뢰 결합, 독점 사용 필요). 공유 환경 기본 차단 — 격리된 swtpm 사용, 또는 전용·미사용 TPM 확인 후 STEALTHVM_ALLOW_TPM_PASSTHROUGH=1 로 재실행"
        fi
        log_warn "STEALTHVM_ALLOW_TPM_PASSTHROUGH=1 — 호스트 TPM passthrough 진행 (독점 사용·전용 장치 여부를 직접 확인하세요)"
        log_info "물리 TPM passthrough 모드 — swtpm 설정 건너뜀"
        log_info "TPM 디바이스가 IOMMU 그룹에서 분리 가능한지 확인:"
        log_info "  ls /sys/class/tpm/tpm0/device/iommu_group/devices/"
        return 0
    fi

    case "${1:-}" in
        "") ;;
        # 소스 패치는 선택적 — 그러나 --patch-source 는 반드시 setup 전 수행
        --patch-source) patch_swtpm_source; shift ;;
        *) die "사용법: $0 [--patch-source]" ;;
    esac

    setup_swtpm

    log_step "완료"
    log_info "다음 단계: 05-performance.sh"
}

main "$@"
