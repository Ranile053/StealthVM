#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════
#  모듈 04: TPM 설정 (swtpm 제조사 위조)
#
#  R4-D4:
#    - vendor_id 계산을 전역 헬퍼로 이관 (patch_swtpm_source scoping 버그 수정)
#    - swtpm_setup --tpm-manufacturer 네이티브 지원 시 자동 전달
#    - libtpms 재빌드 시 silent-success (2>/dev/null) 전부 제거
#    - 설치 직후 TPM_PT_MANUFACTURER readback 검증
#    - EK 인증서 주입 + PCR0 reference seed 호출
#    - swtpm 런처: 영속 PCR 상태 감지 시 startup-state, latency injector LD_PRELOAD
# ═══════════════════════════════════════════════════════════════
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$SCRIPT_DIR/lib/common.sh"
load_config "$SCRIPT_DIR/stealthvm.conf"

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
        *)    echo "49465800" ;;
    esac
}

compute_tpm_fw() {
    local v="${TPM_FIRMWARE_VERSION:-7.85}"
    echo "${v%%.*} ${v##*.}"
}

swtpm_supports_manufacturer() {
    swtpm_setup --help 2>&1 | grep -q -- '--tpm-manufacturer'
}

setup_swtpm() {
    log_step "swtpm 디렉토리 생성"
    local tpm_dir="${TPM_DIR:-/var/lib/swtpm/$VM_NAME}"
    sudo mkdir -p "$tpm_dir"
    sudo chown -R tss:tss "$tpm_dir" 2>/dev/null || sudo chown -R "$(id -u):$(id -g)" "$tpm_dir"

    log_step "swtpm 초기화 — 제조사 위조"

    local manufacturer="${TPM_MANUFACTURER:-IFX}"
    local mfr_full="${TPM_MANUFACTURER_FULL:-Infineon}"
    local model="${TPM_MODEL:-SLB9670}"
    local fw_ver="${TPM_FIRMWARE_VERSION:-7.85}"
    local vendor_id; vendor_id="$(compute_tpm_vendor_id "$manufacturer")"

    # SV-034: tpm2-00.permall is the vTPM's persistent state — its EK/SRK and
    # any guest-sealed secrets (e.g. BitLocker recovery keys). Deleting it (and
    # re-running swtpm_setup --overwrite) on every run destroys those secrets
    # irrecoverably. Initialize only when state is absent; preserve an existing
    # vTPM unless the operator explicitly opts into a destructive re-init via
    # STEALTHVM_TPM_REINIT=1. On the preserve path the idempotent launcher is
    # still regenerated and the manufacturer re-verified so re-runs keep working.
    local reinit="${STEALTHVM_TPM_REINIT:-0}"
    local complete_marker="$tpm_dir/.stealthvm-tpm-complete"
    if [[ -e "$tpm_dir/tpm2-00.permall" && "$reinit" != "1" ]]; then
        # AR-07: a persistent state file is NOT proof the first setup FINISHED.
        # PR#24 preserved state (good) but then declared "완료" unconditionally
        # and downgraded a verify failure to a warning. Distinguish complete
        # (our end-of-setup marker present AND manufacturer verifies) from
        # in-progress/unverified, resume the non-destructive finishing steps when
        # incomplete, and NEVER delete state on this path (EK/SRK/sealed secrets
        # live in permall).
        create_swtpm_launch_script "$tpm_dir"
        local vrc=0
        verify_tpm_manufacturer "$tpm_dir" "$vendor_id" "$manufacturer" || vrc=$?
        if [[ -f "$complete_marker" && "$vrc" -eq 0 ]]; then
            log_ok "기존 vTPM 상태 보존 (완료 마커 + 제조사 검증 통과): $tpm_dir"
            return 0
        fi
        if [[ ! -f "$complete_marker" ]]; then
            log_warn "기존 vTPM 상태가 있으나 완료 마커 없음 — 이전 설정 미완료로 보고 상태를 보존한 채 마무리 단계만 재수행 (삭제하지 않음)"
            [[ -n "${TPM_EK_CERT_PATH:-}" ]] && inject_ek_cert "$tpm_dir"
            [[ -n "${TPM_PCR0_REFERENCE_PATH:-}" ]] && seed_pcr0_reference "$tpm_dir"
            vrc=0
            verify_tpm_manufacturer "$tpm_dir" "$vendor_id" "$manufacturer" || vrc=$?
        fi
        case "$vrc" in
            0)  sudo touch "$complete_marker" 2>/dev/null || true
                log_ok "TPM 설정 완료 (기존 상태 유지, 검증 통과)"
                return 0 ;;
            77) log_warn "제조사 검증 불가(tpm2-tools 미설치) — 상태 보존하되 '완료' 미표시. tpm2-tools 설치 후 재실행하여 검증 권장"
                return 0 ;;
            *)  log_err "기존 vTPM 제조사 검증 실패 — 상태는 보존됨(삭제 안 함). 재초기화하려면 STEALTHVM_TPM_REINIT=1 (EK/봉인 비밀 소실 주의)"
                return 1 ;;
        esac
    fi
    if [[ -e "$tpm_dir/tpm2-00.permall" ]]; then
        log_warn "STEALTHVM_TPM_REINIT=1 — 기존 vTPM 상태 삭제 후 재초기화 (EK/SRK/봉인 비밀 소실)"
    fi
    sudo rm -f "$tpm_dir"/tpm2-00.permall "$tpm_dir"/*.lock "$complete_marker" 2>/dev/null || true

    # swtpm_setup — R4: --tpm-manufacturer 지원 시 바로 전달
    local mfr_args=()
    if swtpm_supports_manufacturer; then
        mfr_args+=( --tpm-manufacturer "$manufacturer" )
        log_info "swtpm_setup --tpm-manufacturer=$manufacturer (네이티브 지원)"
    else
        log_warn "swtpm_setup 가 --tpm-manufacturer 미지원 — libtpms 재빌드 경로 필요"
        log_warn "  --patch-source 로 재실행하거나 TPM_TYPE=passthrough 로 전환 권장"
    fi

    # --allow-signing 은 EK 템플릿을 signing 가능으로 만들어 TCG EK-Credential-Profile 과
    # 어긋나므로 R4 에서는 제거
    local setup_rc=0
    sudo swtpm_setup \
        --tpm2 \
        --tpmstate "$tpm_dir" \
        --create-ek-cert \
        --create-platform-cert \
        --tpm-model "$model" \
        "${mfr_args[@]}" \
        --overwrite \
        2>&1 | while read -r line; do log_info "  $line"; done
    setup_rc=${PIPESTATUS[0]:-0}
    if [[ "$setup_rc" -ne 0 ]]; then
        log_err "swtpm_setup 실패 (rc=$setup_rc) — $tpm_dir 확인"
        return 1
    fi

    log_ok "swtpm 초기화 완료: $tpm_dir"

    create_swtpm_launch_script "$tpm_dir"

    # R4-D4: EK-cert 주입 (사용자가 TPM_EK_CERT_PATH 제공 시)
    if [[ -n "${TPM_EK_CERT_PATH:-}" ]]; then
        inject_ek_cert "$tpm_dir"
    else
        log_warn "TPM_EK_CERT_PATH 미설정 — swtpm-localca 가 EK 서명자로 남음"
        log_warn "  원격 attestation 대응이 필요하면 ${manufacturer} 서명 EK 인증서를 준비"
        log_warn "  -> templates/tpm/ek-cert-inject.sh 참조"
    fi

    # R4-D4: PCR0 reference seed
    if [[ -n "${TPM_PCR0_REFERENCE_PATH:-}" ]]; then
        seed_pcr0_reference "$tpm_dir"
    fi

    # R4-D4 / AR-07: verify after setup and record a completion marker only on a
    # genuine pass. 0 = verified → mark complete; 77 = tools absent → cannot
    # verify, do NOT mark complete (next run re-verifies) but do not hard-fail;
    # other = real mismatch → fail.
    local vrc=0
    verify_tpm_manufacturer "$tpm_dir" "$vendor_id" "$manufacturer" || vrc=$?
    case "$vrc" in
        0)  sudo touch "$complete_marker" 2>/dev/null || true
            log_ok "TPM 설정 완료 (검증 통과, 완료 마커 기록)" ;;
        77) log_warn "TPM 제조사 검증 불가(tpm2-tools 미설치) — '완료' 미표시 (다음 실행에서 재검증). 프로덕션에서는 tpm2-tools 설치 필수" ;;
        *)  log_err "TPM_PT_MANUFACTURER 검증 실패 — libtpms 재빌드 필요"
            log_err "  해결: sudo bash $SCRIPT_DIR/modules/04-tpm-setup.sh --patch-source"
            return 1 ;;
    esac
}

create_swtpm_launch_script() {
    local tpm_dir="$1"
    local script_path="/opt/stealthvm/start-swtpm.sh"

    sudo mkdir -p /opt/stealthvm

    cat <<SCRIPT | sudo tee "$script_path" >/dev/null
#!/usr/bin/env bash
# StealthVM swtpm 런처
# VM 시작 전에 실행하거나 libvirt hook 에서 호출

TPM_DIR="$tpm_dir"
LATENCY_INJECT="${TPM_LATENCY_INJECT:-true}"
LATENCY_PRELOAD="/opt/stealthvm/lib/libtpm-latency.so"

# 기존 프로세스 종료
pkill -f "swtpm.*\$TPM_DIR" 2>/dev/null || true
sleep 0.5

# R4-D4: 영속 PCR 상태가 있으면 startup-state, 없으면 startup-clear
FLAGS="startup-clear"
if [[ -f "\$TPM_DIR/tpm2-00.pcr-state" ]]; then
    FLAGS="startup-state"
fi

# R4-D4: 응답 지연 주입 (LD_PRELOAD 로 Infineon SLB9670 지연 흉내)
PRELOAD_ENV=""
if [[ "\$LATENCY_INJECT" == "true" && -f "\$LATENCY_PRELOAD" ]]; then
    PRELOAD_ENV="LD_PRELOAD=\$LATENCY_PRELOAD"
fi

env \$PRELOAD_ENV swtpm socket \\
    --tpmstate dir="\$TPM_DIR" \\
    --tpm2 \\
    --ctrl type=unixio,path="\$TPM_DIR/swtpm-sock" \\
    --log level=0,file="\$TPM_DIR/swtpm.log" \\
    --flags "\$FLAGS" \\
    --daemon

echo "swtpm 시작: PID \$(pgrep -f "swtpm.*\$TPM_DIR") flags=\$FLAGS preload=\${PRELOAD_ENV:-<none>}"
SCRIPT

    sudo chmod +x "$script_path"
    log_ok "swtpm 런처: $script_path"
}

patch_swtpm_source() {
    # libtpms 소스 패치 — --tpm-manufacturer 미지원 swtpm 용
    log_step "libtpms 소스 패치 (TPM_PT_MANUFACTURER)"

    local manufacturer="${TPM_MANUFACTURER:-IFX}"
    local vendor_id; vendor_id="$(compute_tpm_vendor_id "$manufacturer")"
    local fw_major fw_minor; read -r fw_major fw_minor <<<"$(compute_tpm_fw)"
    local mfr_full="${TPM_MANUFACTURER_FULL:-Infineon}"
    local build_dir="/opt/stealthvm/build/swtpm-patched"
    sudo mkdir -p "$build_dir"
    cd "$build_dir"

    if [[ ! -d libtpms/.git ]]; then
        git clone --depth=1 https://github.com/stefanberger/libtpms.git || die "libtpms 클론 실패"
    fi

    cd libtpms

    local profile_file
    profile_file=$(find . -name 'TpmProfile*.h' -path '*/tpm2/*' | head -1)
    [[ -n "$profile_file" && -f "$profile_file" ]] || die "TpmProfile 헤더 미발견"
    log_info "패치 대상: $profile_file (vendor_id=0x${vendor_id}, fw=${fw_major}.${fw_minor})"

    _patch_define() {
        local name="$1" value="$2" file="$3"
        grep -q "^#define[[:space:]]\+${name}\b" "$file" || die "libtpms 헤더에 ${name} 정의 없음 ($file)"
        sudo sed -i "s|^#define[[:space:]]\+${name}\b.*|#define ${name} ${value}|" "$file"
        log_info "  patched ${name} <- ${value}"
    }

    _patch_define PLATFORM_MANUFACTURER "(0x${vendor_id})" "$profile_file"
    _patch_define MANUFACTURER          "\"${manufacturer}\"" "$profile_file"
    _patch_define VENDOR_STRING_1       "\"${manufacturer}\"" "$profile_file"
    _patch_define VENDOR_STRING_2       "\"${mfr_full:0:4}\"" "$profile_file"
    _patch_define FIRMWARE_V1           "(${fw_major})" "$profile_file"
    _patch_define FIRMWARE_V2           "(${fw_minor})" "$profile_file"

    log_ok "libtpms 프로파일 패치 완료"

    # 빌드 — R4: 실패 시 die (silent-success 금지)
    log_info "libtpms 빌드 중..."
    ./autogen.sh --with-tpm2 --with-openssl --prefix=/usr || die "libtpms autogen 실패"
    make -j"$(nproc)"                                     || die "libtpms make 실패"
    sudo make install                                     || die "libtpms make install 실패"

    # swtpm 는 /usr/lib 에서 찾는 경우가 있으므로 symlink 보장
    if [[ -f /usr/local/lib/libtpms.so.0 && ! -L /usr/lib/libtpms.so.0 ]]; then
        sudo ln -sf /usr/local/lib/libtpms.so.0 /usr/lib/libtpms.so.0
    fi
    sudo ldconfig
    log_ok "패치된 libtpms 설치 완료"
}

# ─────────────────────────────────────────────────────────────
#  R4-D4: EK 인증서 주입
# ─────────────────────────────────────────────────────────────
inject_ek_cert() {
    local tpm_dir="$1"
    local helper="$SCRIPT_DIR/templates/tpm/ek-cert-inject.sh"
    log_step "EK 인증서 주입 (NV 0x01C00002)"

    [[ -f "$helper" ]] || { log_warn "EK 주입 헬퍼 미발견: $helper"; return 0; }
    [[ -f "${TPM_EK_CERT_PATH}" ]] || die "TPM_EK_CERT_PATH 가 유효하지 않음: ${TPM_EK_CERT_PATH}"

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
    [[ -f "${TPM_PCR0_REFERENCE_PATH}" ]] || {
        log_warn "TPM_PCR0_REFERENCE_PATH 가 유효하지 않음: ${TPM_PCR0_REFERENCE_PATH}"
        return 0
    }

    sudo env TPM_DIR="$tpm_dir" \
             TPM_PCR0_REFERENCE_PATH="${TPM_PCR0_REFERENCE_PATH}" \
             bash "$helper" || die "PCR0 seed 실패"
    log_ok "PCR0 reference 시드 완료"
}

# ─────────────────────────────────────────────────────────────
#  R4-D4: 설치 직후 TPM_PT_MANUFACTURER 검증
# ─────────────────────────────────────────────────────────────
verify_tpm_manufacturer() {
    local tpm_dir="$1" expected_vid="$2" expected_mfr="$3"
    log_step "TPM_PT_MANUFACTURER 검증 (tpm2_getcap --tcti=swtpm)"

    # AR-07: "tools absent" must NOT read as "verified OK". Return 77 so callers
    # can tell could-not-verify (do not mark the state complete) from a genuine
    # pass (0) or a real mismatch (non-zero, non-77).
    command -v tpm2_getcap >/dev/null 2>&1 || {
        log_warn "tpm2-tools 미설치 — 검증 불가(NOT verified). 프로덕션에서는 설치 필수"
        return 77
    }

    # 임시 swtpm 기동
    local sock="$tpm_dir/verify-sock"
    sudo pkill -f "swtpm.*${tpm_dir}.*verify-sock" 2>/dev/null || true
    sudo swtpm socket --tpmstate dir="$tpm_dir" --tpm2 \
        --ctrl type=unixio,path="$sock" --flags startup-clear --daemon
    sleep 0.3

    local out mfr_hex
    out="$(sudo TPM2TOOLS_TCTI="swtpm:path=$sock" tpm2_getcap properties-fixed 2>&1)" || out=""
    sudo pkill -f "swtpm.*${tpm_dir}.*verify-sock" 2>/dev/null || true

    mfr_hex="$(echo "$out" | awk '/TPM2_PT_MANUFACTURER/{getline; print $NF}')"
    # strip 0x prefix if present
    mfr_hex="${mfr_hex#0x}"
    mfr_hex="${mfr_hex#0X}"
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

    # 소스 패치는 선택적 — 그러나 --patch-source 는 반드시 setup 전 수행
    if [[ "${1:-}" == "--patch-source" ]]; then
        patch_swtpm_source
        shift
    fi

    setup_swtpm

    log_step "완료"
    log_info "다음 단계: 05-performance.sh"
}

main "$@"
