#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════
#  StealthVM — 안티디텍트 VM 자동 구축 도구
#  Anti-cheat(VGK/EAC) 비탐지 KVM/QEMU VM 환경 구축
# ═══════════════════════════════════════════════════════════════
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib/common.sh"

VERSION="1.0.0"
ASSUME_YES=0   # --yes: 질문마다 진행 쪽으로 답한다

show_banner() {
    echo -e "${CYAN}"
    cat <<'BANNER'
  ____  _             _ _   _  __     ____  __
 / ___|| |_ ___  __ _| | |_| |_\ \   / /  \/  |
 \___ \| __/ _ \/ _` | | __| '_ \ \ / /| |\/| |
  ___) | ||  __/ (_| | | |_| | | \ V / | |  | |
 |____/ \__\___|\__,_|_|\__|_| |_|\_/  |_|  |_|
BANNER
    echo -e "${NC}"
    echo -e "  ${BOLD}Anti-Detect VM Builder v${VERSION}${NC}"
    echo -e "  VGK/EAC bypass KVM/QEMU 환경 자동 구축"
    echo ""
}

show_menu() {
    echo -e "  ${BOLD}═══ 메인 메뉴 ═══${NC}"
    echo ""
    echo -e "  ${GREEN}1)${NC}  전체 자동 설치 (1~7 순차 실행)"
    echo -e "  ${GREEN}2)${NC}  기본 패키지 설치"
    echo -e "  ${GREEN}3)${NC}  IOMMU / VFIO 설정"
    echo -e "  ${GREEN}4)${NC}  커스텀 OVMF 빌드 (ACPI 패치)"
    echo -e "  ${GREEN}5)${NC}  TPM 설정"
    echo -e "  ${GREEN}6)${NC}  성능 최적화 (CPU 핀닝/hugepages)"
    echo -e "  ${GREEN}7)${NC}  안티디텍트 XML 생성"
    echo -e "  ${GREEN}8)${NC}  VM 배포 (디스크 생성 + 시작)"
    echo -e "  ${GREEN}9)${NC}  KVM 소스 패치 (고급)"
    echo -e "  ${GREEN}a)${NC}  QEMU ACPI 하드닝 — AML 랜덤화·누락 테이블·host OEM 이식 (고급)"
    echo ""
    echo -e "  ${BOLD}═══ R4 — 심화 하드닝 ═══${NC}"
    echo -e "  ${GREEN}b)${NC}  SMBIOS 완전 하드닝 — Types 0/1/2/3/4/11/17/22 + 월별 프로필 로테이션 (D1)"
    echo -e "  ${GREEN}c)${NC}  CPUID 심화 은닉 — 벤더/토폴로지/brand 교차검증 + PV-MSR enforce (D2)"
    echo -e "  ${GREEN}d)${NC}  NIC 하드닝 — OUI 풀 + macvtap passthrough + virtio 블랙리스트 (D3)"
    echo -e "  ${GREEN}e)${NC}  TPM/타이밍 심화 — libtpms 재빌드 + EK 인증서 + PCR0 + 응답 지연 + GRUB (D4)"
    echo ""
    echo -e "  ${BOLD}═══ R5 — 메모리 레이아웃 / MTRR / PMU/LBR ═══${NC}"
    echo -e "  ${GREEN}f)${NC}  R5 메모리/MTRR/PMU/LBR 하드닝 — E820 overlay + ECAM 랜덤화 +"
    echo -e "         SMM 지연 + MSR 0x345/0xCE/0x1AD shaping (D1+D2+D3+D4)"
    echo ""
    echo -e "  ${BOLD}═══ R6 — 타이밍 / HV MSR / IOMMU ACPI ═══${NC}"
    echo -e "  ${GREEN}g)${NC}  R6.1 타이밍 + HV MSR + IOMMU/ACPI — TSC/LAPIC/HPET 일관성 +"
    echo -e "         Hyper-V MSR shaping + DMAR/IVRS (D1+D2+D3)"
    echo ""
    echo -e "  ${BOLD}═══ R7 — RDTSC / PCI 토폴로지 / HV persona ═══${NC}"
    echo -e "  ${GREEN}h)${NC}  R7.1 RDTSC 평탄화 + PCI 토폴로지 + HV persona — bimodal 지터 shaping,"
    echo -e "         xHCI/iGPU BDF 정합성, HvCallGetVpIndexFromApicId, DSDT ACPI0030/AMDI0030"
    echo ""
    echo -e "  ${BOLD}═══ R8 — preempt-timer / pcihp / VM_UUID / MSR #GP ═══${NC}"
    echo -e "  ${GREEN}i)${NC}  R8.1 preempt-timer + pcihp + VM_UUID + MSR #GP — VMX preempt-timer"
    echo -e "         fire-latency, pcihp AML 식별자 제거, KVM_SET_UUID ioctl, HW whitelist #GP"
    echo ""
    echo -e "  ${BOLD}═══ R9 — fastpath / nested VMX / perf-MSR #GP / AppArmor / sidechan MSR ═══${NC}"
    echo -e "  ${GREEN}j)${NC}  R9.1 fastpath + nested VMX + perf-MSR #GP + AppArmor + anchor migration"
    echo -e "         + sidechan MSR — fastpath preempt-timer/WRMSR 슬로우-패스 재분기, nested"
    echo -e "         IA32_VMX_MISC rate 마스킹, perf MSR selective #GP, 라이브 마이그 anchor handoff"
    echo ""
    echo -e "  ${BOLD}═══ R10 — anchor ABI + SPR + TSX/MCU + HV v9 + ACPI v7-v12 ═══${NC}"
    echo -e "  ${GREEN}k)${NC}  R10.1 bundle — anchor-helper ABI 재작성 (32B struct) + profile-env"
    echo -e "         + coherence gate, SPR nested-VMX + TSX/MCU write-shadow + preempt-disable,"
    echo -e "         Hyper-V TLFS v9 persona (reference-tsc / stimer / synic / CPUID 5-6 / crash-ctl),"
    echo -e "         QEMU ACPI v7-v12 (MADT/SRAT/MCFG/OEM/DMAR/BERT+PPTT)"
    echo ""
    echo -e "  ${BOLD}═══ R11 — AMD Zen4/Zen5 persona + fingerprint fixes ═══${NC}"
    echo -e "  ${GREEN}l)${NC}  R11 bundle — AMD EPYC Zen4 (Genoa/Bergamo/Siena) + Zen5 (Turin) persona,"
    echo -e "         CPUID+SMBIOS+MSR corpus, ACPI deep (SRAT CCD/HMAT physical latency/PPTT"
    echo -e "         4-level/IVRS EFR+flags/MCFG SP5), PCI root complex+PSP BAR, microcode"
    echo -e "         (patch level), RAPL sub-ms granularity, CPPC 50µs convergence."
    echo -e "         (HV TLFS v9 nested hypercalls/evmcs v2 는 R12 로 유보: v6.6 KVM 상류 재확인 필요)"
    echo ""
    echo -e "  ${BOLD}═══ R12 — Hyper-V TLFS v9 nested enlightenments (observational) ═══${NC}"
    echo -e "  ${GREEN}m)${NC}  R12 bundle — D1a fast-path XMM 분류 (observational, status 보존),"
    echo -e "         D1b evmcs bit15/0xFFFF clean_fields 추적 + KVM_GET_HV_EVMCS_STATS ioctl(0xFA),"
    echo -e "         D1c DirectHypercall opt-in 정책 (0/1/2, fail-closed),"
    echo -e "         D1d enlighten_vmentry mirror(0/1) + KVM_GET_HV_ENLIGHTEN_VMENTRY_STATE(0xF9),"
    echo -e "         D1e AMD NESTED_ENLIGHTENED_TLB BIT(22) — R11 D2 AMD persona build-dep."
    echo -e "         기본값 전부 OFF. sysfs: /sys/module/kvm/parameters/hv_* (stealthvm_ prefix 제거)."
    echo ""
    echo -e "  ${BOLD}═══ R23 B-1 — VM별 HDMI 더미 EDID 디스플레이 프로파일 ═══${NC}"
    echo -e "  ${GREEN}n)${NC}  EDID 프로파일 생성 — HDMI 더미 기저 EDID + GPU 시리얼 시드로"
    echo -e "         VM별 결정적 모니터 신원(EDID 1.4/CTA-861) 재작성 (opt-in, 모듈 40)"
    echo ""
    echo -e "  ${YELLOW}T)${NC}  IOMMU 그룹 확인"
    echo -e "  ${YELLOW}C)${NC}  CPU 토폴로지 확인"
    echo -e "  ${YELLOW}D)${NC}  현재 SMBIOS/DMI 덤프 (물리 머신 값 확인용)"
    echo ""
    echo -e "  ${RED}q)${NC}  종료"
    echo ""
}

# 인자: 질문, 기본값(Y 또는 N). 0 = 예, 1 = 아니오
# L-15: 표준 입력이 닫혀 있으면 메시지 없이 끝나지 않고 이유를 알린다.
ask() {
    local answer hint="[Y/n]"
    [[ "$2" == Y ]] || hint="[y/N]"
    if (( ASSUME_YES )); then
        log_info "$1 → 예 (--yes)"
        return 0
    fi
    read -rp "  $1 $hint " answer \
        || die "답을 입력받을 수 없음 (표준 입력이 닫힘) — 무인 실행은 '$0 --full --yes' 를 쓰세요"
    [[ "${answer:-$2}" == [Yy]* ]]
}

# C1: installer-local conf.d loader. load_config() (lib/common.sh) calls this
# after sourcing stealthvm.conf, so normal install uses the same sorted,
# exported loading as every module. It is idempotent per directory because
# check_config also calls it explicitly (keeps the installer self-contained
# and testable when load_config is stubbed).
stealthvm_load_conf_d() {
    local dir="${1:-$SCRIPT_DIR/conf/stealthvm.conf.d}"
    [[ -d "$dir" ]] || return 0
    [[ "${_STEALTHVM_CONF_D_LOADED_DIR:-}" == "$dir" ]] && return 0
    local f loaded=0
    set -a
    for f in "$dir"/*.conf; do
        [[ -e "$f" ]] || continue
        # shellcheck disable=SC1090
        if . "$f"; then
            loaded=$(( loaded + 1 ))
        else
            set +a
            log_warn "conf.d 조각 로드 실패(건너뜀): $f"
            set -a
        fi
    done
    set +a
    _STEALTHVM_CONF_D_LOADED_DIR="$dir"
    (( loaded > 0 )) && log_ok "conf.d 조각 ${loaded}개 로드(사전순): $dir"
    return 0
}

check_config() {
    if [[ ! -f "$SCRIPT_DIR/stealthvm.conf" ]]; then
        log_warn "설정 파일 없음"
        # 예제 값은 특정 host 를 가정하므로 확인 없이 설치에 쓰지 않는다.
        if (( ASSUME_YES )); then
            die "--yes 실행에는 편집을 마친 stealthvm.conf 가 필요합니다: cp stealthvm.conf.example stealthvm.conf"
        fi
        log_info "stealthvm.conf.example → stealthvm.conf 복사 후 편집 필요"
        echo ""
        ask "기본 설정으로 복사할까요?" Y || die "설정 파일 없이 계속할 수 없습니다"
        cp "$SCRIPT_DIR/stealthvm.conf.example" "$SCRIPT_DIR/stealthvm.conf"
        log_ok "stealthvm.conf 생성됨 — 환경에 맞게 편집하세요"
        log_info "편집: nano $SCRIPT_DIR/stealthvm.conf"
    fi

    # SV-005: `set -a` exports the knobs so the gates below and run_module's child
    # `bash "$script"` see the operator's values. The loader is the one the modules
    # use, so conf.d fragments and the manifest apply here too (M-26). Do not call
    # it from `||` or `if`: that would disable errexit inside it (H-07).
    set -a
    load_config "$SCRIPT_DIR/stealthvm.conf"
    set +a
    stealthvm_load_conf_d "$SCRIPT_DIR/conf/stealthvm.conf.d"
}

run_module() {
    local module="$1"
    shift

    # AR-21: the module identifier is turned straight into a path and executed
    # with bash. Reject anything that is not a bare "<name>.sh" basename so a
    # crafted value (path separator, "..", absolute path) cannot pull in code
    # from outside modules/. The menu and bundles always pass plain basenames,
    # so normal use is unchanged.
    if [[ "$module" != *.sh || "$module" == */* || "$module" == *'\'* || "$module" == *..* ]]; then
        log_err "잘못된 모듈 이름: '$module' (modules/ 아래의 <이름>.sh basename 만 허용)"
        return 1
    fi

    local script="$SCRIPT_DIR/modules/${module}"
    if [[ ! -f "$script" ]]; then
        # AR-51: a missing module is a real error, not a no-op success. The
        # pre-R23 branch only logged and returned 0, so a packaging gap or a
        # typo in a bundle was silently counted as a completed step.
        log_err "모듈 없음: $script"
        return 1
    fi

    # Confirm the resolved target is a regular file physically inside modules/.
    local modroot resolved
    modroot="$(cd "$SCRIPT_DIR/modules" && pwd -P)"
    resolved="$(cd "$(dirname "$script")" && pwd -P)/$(basename "$script")"
    case "$resolved" in
        "$modroot"/*) : ;;
        *) log_err "모듈 경로가 modules/ 밖을 가리킴: $resolved"; return 1 ;;
    esac

    log_step "모듈 실행: $module"
    bash "$script" "$@"
}

# AR-71: single preflight gate shared by every full-install entry point.
# Before R23 only `--full` ran self_check; the interactive "1) 전체 자동 설치"
# menu item and the same install reached by other paths ran NO static gate, so
# an identical install had different pre-checks depending on how it was started.
# full_install() now calls this unconditionally, so all paths gate identically.
# (`--module <one>` stays an explicit single-step escape hatch and is exempt.)
run_preflight_gate() {
    local _rc=0
    self_check || _rc=$?
    if (( _rc == 1 )); then
        die "self-check failed — 전체 설치를 중단합니다 (위 게이트 오류 확인)"
    elif (( _rc == 2 )); then
        log_warn "self-check INCOMPLETE — 미검증 항목은 각 SKIP 참조. 기본 VM 단계만 계속하며 패치 빌드·적재는 수행하지 않습니다."
    fi
}

# H-09: 현재 STEALTHVM_PROFILE 로 profile-env 를 다시 만들고, 파일이 정말 그 프로필인지
# 확인한다. 00 이 꺼져 있으면(STEALTHVM_PROFILE_ENV_ENABLE=0) 기존 파일이 같은 프로필일
# 때만 계속한다. 06 으로 끝나는 모든 경로가 이 함수를 먼저 부른다.
refresh_profile_env() {
    local file="${STEALTHVM_PROFILE_ENV_FILE:-/opt/stealthvm/profile-env}" have
    run_module "00-profile-env.sh"
    PROFILE_CANON="$(bash "$SCRIPT_DIR/templates/profile-corpus.sh" resolve "${STEALTHVM_PROFILE:-adl-p}")" \
        || die "STEALTHVM_PROFILE='${STEALTHVM_PROFILE:-}' 을 해석할 수 없음"
    have="$(sed -nE "s/^(export )?STEALTHVM_PROFILE_NAME=['\"]?([A-Za-z0-9_-]+)['\"]?\$/\2/p" "$file")" || have=""
    [[ "$have" == "$PROFILE_CANON" ]] \
        || die "$file 의 프로필은 '${have:-없음}' 인데 설정은 '$PROFILE_CANON' 입니다 — STEALTHVM_PROFILE_ENV_ENABLE=1 로 다시 실행하세요"
}

# M-20: 02 를 실행한 뒤 주소를 바꿨을 수 있으므로 배포 직전에 다시 확인한다 (변경 없음).
check_passthrough() {
    [[ -n "${GPU_PCI:-}${GPU_AUDIO_PCI:-}${NVME_PCI:-}${NIC_PCI:-}${USB_PCI:-}" ]] || return 0
    if (( EUID == 0 )); then
        run_module "02-iommu-vfio.sh" check
    else
        sudo bash "$SCRIPT_DIR/modules/02-iommu-vfio.sh" check
    fi
}

# M-22: 중첩 가상화를 다루는 번들은 host 의 현재 값을 먼저 알린다.
report_nested_state() {
    local file value
    for file in /sys/module/kvm_intel/parameters/nested /sys/module/kvm_amd/parameters/nested; do
        [[ -r "$file" ]] || continue
        value="$(<"$file")"
        if [[ "$value" == [1Yy] ]]; then
            log_info "host 중첩 가상화: 켜짐 ($file)"
        else
            log_warn "host 중첩 가상화가 꺼져 있어($file=$value) 이 번들의 중첩 설정은 효과가 없습니다 — 필요하면 STEALTHVM_KVM_NESTED=1 로 모듈 01 을 다시 실행하세요"
        fi
        return 0
    done
    log_warn "kvm_intel/kvm_amd 가 적재되지 않아 중첩 가상화 상태를 확인할 수 없음"
}

reboot_and_rerun() {
    log_warn "$1"
    log_warn "재부팅한 뒤 같은 명령을 다시 실행하세요. 이미 끝난 단계는 다시 실행해도 됩니다 (종료 코드 3)"
    exit 3
}

# M-12/M-16: 재부팅해야 생기는 자원이 있으면 긴 OVMF 빌드를 시작하기 전에 멈춘다.
# 인자: 모듈 02 의 종료 코드
prepare_boot() {
    local iommu_rc="$1" token pending="" shortage rc=0
    # 05 의 커널 매개변수도 지금 넣어야 재부팅이 한 번으로 끝난다.
    run_module "05-performance.sh" boot
    (( iommu_rc == 0 )) || reboot_and_rerun "IOMMU 가 아직 꺼져 있어 passthrough 장치를 확인하지 못함"

    source "$SCRIPT_DIR/lib/resource-checks.sh"
    shortage="$(hugepage_shortage /sys/kernel/mm/hugepages)" || rc=$?
    if (( rc == 1 )) && [[ "${HUGEPAGE_SIZE:-1G}" == 2M && "${KERNEL_CMDLINE_PATCH:-false}" != true ]]; then
        die "2M hugepage 부족 ($shortage) — 재부팅으로 해결되지 않습니다. KERNEL_CMDLINE_PATCH=true 로 부팅 때 예약하거나 sysctl vm.nr_hugepages 를 설정하세요"
    elif (( rc == 1 )); then
        reboot_and_rerun "${HUGEPAGE_SIZE:-1G} hugepage 부족 ($shortage). 실행 중인 VM 이 쓰고 있다면 재부팅 대신 그 VM 을 끄세요"
    elif (( rc != 0 )); then
        die "hugepage 여유량 조회 실패: ${HUGEPAGE_SIZE:-1G}"
    fi

    # apply_grub_params 가 남긴 기록과 지금 부팅된 커널의 매개변수를 비교한다.
    for token in $(sed -n 's/^# stealthvm-managed [a-z]* [A-Z_]*: //p' /etc/default/grub); do
        [[ " $(</proc/cmdline) " == *" $token "* ]] || pending+=" $token"
    done
    [[ -n "$pending" ]] || return 0
    log_warn "아직 적용되지 않은 커널 매개변수:$pending"
    if (( ASSUME_YES )) || ! ask "재부팅 없이 3-7 (OVMF/성능/XML/배포) 단계를 이어서 진행할까요?" N; then
        reboot_and_rerun "커널 매개변수를 적용하려면 재부팅이 필요함"
    fi
}

full_install() {
    local iommu_rc=0
    require_root         # 00·02 에 필요하다. 패키지를 설치하기 전에 확인한다.
    run_preflight_gate   # AR-71: same gate for interactive and --full
    log_step "전체 자동 설치 시작"
    echo ""
    echo -e "  ${YELLOW}실행 순서:${NC}"
    echo "  0. profile-env 생성 (STEALTHVM_PROFILE=${STEALTHVM_PROFILE:-adl-p})"
    echo "  1. 기본 패키지 설치"
    echo "  2. IOMMU / VFIO 설정 — 처음이면 재부팅 후 같은 명령을 다시 실행"
    echo "  3. 커스텀 OVMF 빌드"
    echo "  4. TPM은 libvirt 관리 (04 별도 설정 생략)"
    echo "  5. 성능 최적화"
    echo "  6. 안티디텍트 XML 생성"
    echo "  7. VM 배포"
    echo ""
    ask "계속?" Y || return 0
    refresh_profile_env
    run_module "01-base-setup.sh"
    echo ""
    ask "IOMMU 설정을 지금 진행할까요?" Y || { log_info "IOMMU 설정 전에 멈춤 — 준비되면 다시 실행하세요"; return 0; }
    run_module "02-iommu-vfio.sh" || iommu_rc=$?
    (( iommu_rc == 0 || iommu_rc == 3 )) || die "모듈 02 실패 (종료 코드 $iommu_rc)"
    prepare_boot "$iommu_rc"

    run_module "03-ovmf-build.sh"
    log_info "04 외부 TPM 초기화 생략 — 기존 상태 유지"
    run_module "05-performance.sh"
    run_module "06-xml-generate.sh"
    check_passthrough
    # M-25: a brand-new VM has no QA finalization report yet (it can only be
    # produced inside the installed guest). Use the report-free `install <iso>`
    # path for the first boot; once a clean report exists (or the legacy gate is
    # explicitly disabled), deploy normally.
    local install_iso="${WINDOWS_ISO:-}" report_ready=0
    if [[ "${STEALTHVM_QA_FINALIZE_GATE:-1}" == "0" || "${STEALTHVM_ALLOW_UNFINALIZED_IMAGE:-0}" == "1" ]]; then
        report_ready=1
    elif [[ -n "${STEALTHVM_QA_FINALIZE_REPORT:-}" && -f "${STEALTHVM_QA_FINALIZE_REPORT}" ]]; then
        report_ready=1
    fi
    if [[ -n "$install_iso" ]]; then
        [[ -f "$install_iso" ]] || die "WINDOWS_ISO 파일 없음: $install_iso"
    elif (( ! report_ready )); then
        if (( ASSUME_YES )); then
            die "QA finalization 리포트가 없어 일반 배포를 할 수 없습니다. 최초 OS 설치: WINDOWS_ISO=/path/windows.iso 로 --full --yes 를 다시 실행하거나, 'sudo bash modules/07-deploy.sh install /path/windows.iso' → guest finalize-qa-image.ps1 → 리포트 복사 → '07-deploy.sh all' 순서로 진행하세요."
        fi
        local iso_answer=""
        read -r -p "  최초 설치용 Windows ISO 경로 (비우면 배포 중단): " iso_answer || iso_answer=""
        install_iso="$iso_answer"
    fi
    local -a deploy_args=()
    if [[ -n "$install_iso" ]]; then
        [[ -f "$install_iso" ]] || die "WINDOWS_ISO 파일 없음: $install_iso"
        deploy_args=(install "$install_iso")
        log_info "OS 최초 설치 모드 (07-deploy.sh install): $install_iso"
    elif (( ! report_ready )); then
        log_warn "QA finalization 리포트와 Windows ISO 가 없어 배포를 건너뜁니다."
        log_info "다음 단계: 'sudo bash modules/07-deploy.sh install /path/windows.iso' → guest finalize-qa-image.ps1 → 리포트 복사 → 'sudo bash modules/07-deploy.sh all'"
        return 0
    fi
    run_module "07-deploy.sh" "${deploy_args[@]}"
    if (( ${#deploy_args[@]} > 0 )); then
        log_ok "OS 설치 부팅 시작 — 설치 완료 후 guest 에서 guest/finalize-qa-image.ps1 실행 → REPORT_PATH 를 호스트 STEALTHVM_QA_FINALIZE_REPORT 로 복사 → VM 종료 → 'sudo bash modules/07-deploy.sh all'"
        return 0
    fi
    log_ok "기본 VM 단계 완료 (00~03, 05~07) — KVM/QEMU 패치 빌드·적재·guest 검증 미수행"
}

self_check() {
    # R20 F6: static pre-build invariant gates. Fails the install when
    # either the KVM symbol-collision checker (R19 F7 + R20 F6 S6) or
    # the QEMU hunk-count checker (R20 F6) reports an issue.
    #
    # R21: optional dynamic tier -- a full-chain qemu-acpi *apply* smoke
    # (tests/check-qemu-acpi-chain.sh). It is OFF by default because it
    # needs a QEMU source tree to patch; export QEMU_ACPI_VERIFY_TREE=<qemu
    # src> to enable it (tune the pass bar with QEMU_ACPI_MIN_PASS, default
    # 15 after R24 F2 -- was 12 in R22/R23 while 3 of the 15 were still
    # fragile; R23 brought all 15 scored patches to PASS, so R24 F2 raised
    # the floor to the actual pass count). When unset, the chain smoke is
    # skipped and only the two static
    # gates run -- so --self-check stays tree-free on CI by default.
    #
    # R23 F6: pristine-symbol static gate
    # (tests/check-qemu-patch-pristine-symbols.sh). Catches the apply-
    # clean / compile-broken regression class R21 verification turned up
    # (v12 referenced x86ms->numa_nodes and acpi_has_iommu()); patches
    # whose +lines name identifiers that do not exist in the pristine
    # QEMU 11.0.3 snapshot are refused. Snapshot path: $STEALTHVM_PRISTINE_QEMU
    # (or the bundled fallback). If the snapshot is not on disk the gate
    # self-skips so --self-check stays viable in environments that do
    # not carry it.
    log_step "self-check: patch invariants"

    local kvm_checker="$SCRIPT_DIR/tests/check-kvm-symbol-collisions.sh"
    local qemu_checker="$SCRIPT_DIR/tests/check-qemu-patch-counts.sh"
    local chain_checker="$SCRIPT_DIR/tests/check-qemu-acpi-chain.sh"
    local pristine_checker="$SCRIPT_DIR/tests/check-qemu-patch-pristine-symbols.sh"
    # R24 F3 + F4 static gates (both self-skip when preconditions absent).
    local env_coll_checker="$SCRIPT_DIR/tests/check-stealthvm-env-collisions.sh"
    local apply_order_checker="$SCRIPT_DIR/tests/check-qemu-apply-order.sh"
    # SV-048: KVM struct kvm_hv anchor git-apply gate (self-skips, needs Linux tree).
    local struct_anchor_checker="$SCRIPT_DIR/tests/check-kvm-struct-anchor-apply.sh"
    # R23 CPUID16: host CPUID 0x15/0x16 timing-info forwarding gate (resolves
    # reference/linux by default; self-skips 77 only if no pristine tree).
    local cpuid16_checker="$SCRIPT_DIR/tests/check-kvm-cpuid16-forward.sh"
    # R23 VMCALL-UD: VMCALL/VMMCALL fallback-#UD gate (resolves reference/linux
    # by default; self-skips 77 only if no pristine tree).
    local vmcall_ud_checker="$SCRIPT_DIR/tests/check-vmcall-fallback-ud.sh"
    # R23 MSR-arch-fidelity: 0x3A/0x3B/0x1D9/0xC0000082/0xC0010114 + HV hidden +
    # STIMER count. Pins the SVM VM_CR/DEBUGCTL fidelity patch wiring+apply+logic,
    # the tsc-adjust-multisocket removal, the perf FEATURE_CONTROL dead-case
    # removal, the STIMER-count-swallow fix, and the persona no-op honesty; also
    # runs the behavioural model. Resolves reference/linux by default; self-skips
    # 77 only if no pristine tree.
    local msr_arch_checker="$SCRIPT_DIR/tests/check-msr-arch-fidelity.sh"
    # R23 remaining-11 regression gates (pure static, never self-skip).
    local r23_profile_tsx_checker="$SCRIPT_DIR/tests/check-profile-tsx-ctrl.sh"
    local r23_amd_persona_checker="$SCRIPT_DIR/tests/check-amd-persona-coverage.sh"
    local r23_anchor_checker="$SCRIPT_DIR/tests/check-anchor-migration-cohesion.sh"
    local r23_kvm_wiring_checker="$SCRIPT_DIR/tests/check-kvm-r23-wiring.sh"
    local r23_qemu_acpi_checker="$SCRIPT_DIR/tests/check-qemu-acpi-r23-fixes.sh"
    # AR-64: generic shell-safety gate -- pure-static (never self-skips); now
    # part of self_check so regressions in post-install-only shell inputs
    # (scripts/, the extensionless apply helpers/hooks, conf.example) are
    # tallied instead of being silently outside the self-check corpus.
    local r23_shell_safety_checker="$SCRIPT_DIR/tests/check-shell-safety.sh"
    # AR-34/35/37: fail-closed deploy gate for the build-dependent kernel/QEMU
    # artifacts that cannot be compile/ASL/boot-verified in this environment.
    # Per-lane policy (R23 default-kernel-on): statically decidable structural
    # defects (AR-34/AR-37) and unreadable inputs ALWAYS block; the standard
    # default (KVM_PATCH=true + STEALTHVM_KVM_BUILD=1, no static defect) PASSES
    # because the patched kvm.ko is built in-install by module 08 (its real make
    # judges success, fail-closed). Review-only (STEALTHVM_KVM_BUILD=0) needs a
    # STEALTHVM_BUILD_VERIFIED_RECORD; the AR-35 cross-mm helper is decoupled
    # (opt-in via STEALTHVM_UUID_HELPER_DEPLOY), never blocking the default alone.
    local r23_build_unverified_checker="$SCRIPT_DIR/tests/check-build-unverified-artifacts.sh"
    local msr_policy_checker="$SCRIPT_DIR/tests/check-msr-ignore-policy.sh"
    # R23: QA guest-image finalization pipeline gate (pure static; never self-skips).
    local r23_finalize_checker="$SCRIPT_DIR/tests/check-guest-finalize-pipeline.sh"
    # R23 ws2b: host MMIO read-emulation gate. Model + control-tool round-trip are
    # pure-static (never self-skip); the pristine-anchor/git-apply portion
    # self-skips 77 when no pristine Linux 6.6 tree is reachable (set
    # STEALTHVM_PRISTINE_LINUX=<path>, or drop one at reference/linux).
    local r23_host_mmio_checker="$SCRIPT_DIR/tests/check-host-mmio-emulation.sh"
    # R23: SGX passthrough gate (synthetic host fixtures, needs python; no SGX
    # hardware, libvirt or QEMU required).
    local r23_sgx_checker="$SCRIPT_DIR/tests/check-sgx-passthrough.sh"
    local kvm_rc=0
    local qemu_rc=0
    local chain_rc=0
    local pristine_rc=0
    local env_coll_rc=0
    local apply_order_rc=0
    local struct_anchor_rc=0
    local cpuid16_rc=0
    local vmcall_ud_rc=0
    local msr_arch_rc=0
    local r23_host_mmio_rc=0
    # D-15: 아래 반복문이 결과를 기록한다. 기록이 빠지면 통과가 아니라 NOT_RUN(200)이다.
    local r23_profile_tsx_rc=200
    local r23_amd_persona_rc=200
    local r23_anchor_rc=200
    local r23_kvm_wiring_rc=200
    local r23_qemu_acpi_rc=200
    local r23_shell_safety_rc=200
    local r23_build_unverified_rc=200
    local msr_policy_rc=200
    local r23_finalize_rc=200
    local r23_sgx_rc=200

    if [[ -f "$kvm_checker" ]]; then
        echo ""
        log_info "running: tests/check-kvm-symbol-collisions.sh"
        bash "$kvm_checker" || kvm_rc=$?
    else
        log_err "missing: $kvm_checker (NOT_RUN)"; kvm_rc=200   # AR-52
    fi

    if [[ -f "$qemu_checker" ]]; then
        echo ""
        log_info "running: tests/check-qemu-patch-counts.sh"
        bash "$qemu_checker" || qemu_rc=$?
    else
        log_err "missing: $qemu_checker (NOT_RUN)"; qemu_rc=200   # AR-52
    fi

    # R23 F6: pristine-symbol gate. Self-skips if the pristine QEMU
    # snapshot is not reachable, so this is safe to call unconditionally.
    if [[ -f "$pristine_checker" ]]; then
        echo ""
        log_info "running: tests/check-qemu-patch-pristine-symbols.sh"
        bash "$pristine_checker" || pristine_rc=$?
    else
        log_err "missing: $pristine_checker (NOT_RUN)"; pristine_rc=200   # AR-52
    fi

    # R24 F3: STEALTHVM_* env-var collision + undoc gate.
    # Pure-static; self-skips only when patches/qemu-acpi/ is absent.
    if [[ -f "$env_coll_checker" ]]; then
        echo ""
        log_info "running: tests/check-stealthvm-env-collisions.sh"
        bash "$env_coll_checker" || env_coll_rc=$?
    else
        log_err "missing: $env_coll_checker (NOT_RUN)"; env_coll_rc=200   # AR-52
    fi

    # R24 F4: qemu-acpi apply-order (sort vs sort -V) gate.
    # Self-skips when no pristine QEMU tree is reachable, so this is safe
    # to call unconditionally; when it does run, it needs patch(1).
    if [[ -f "$apply_order_checker" ]]; then
        echo ""
        log_info "running: tests/check-qemu-apply-order.sh"
        bash "$apply_order_checker" || apply_order_rc=$?
    else
        log_err "missing: $apply_order_checker (NOT_RUN)"; apply_order_rc=200   # AR-52
    fi

    # SV-048: KVM struct kvm_hv anchor git-apply gate. Verifies the
    # hv-persona-full / hv-reference-tsc struct additions apply IN ORDER at
    # zero fuzz under `git apply` (distinct anchors, no silent collision).
    # Self-skips (77) when no pristine Linux 6.6 tree is reachable; when it
    # runs it needs git(1). Point it at a tree via STEALTHVM_PRISTINE_LINUX.
    if [[ -f "$struct_anchor_checker" ]]; then
        echo ""
        log_info "running: tests/check-kvm-struct-anchor-apply.sh"
        bash "$struct_anchor_checker" || struct_anchor_rc=$?
    else
        log_err "missing: $struct_anchor_checker (NOT_RUN)"; struct_anchor_rc=200   # AR-52
    fi

    # R23 CPUID16: host CPUID 0x15/0x16 timing-info forwarding gate. Verifies
    # the patch applies (pristine cpuid.c + 00-params TU, documented order),
    # asserts the forwarding / max-basic-leaf / explicit-entry / disabled-no-op
    # logic, and runs the algorithmic behavioural model. Returns 77 on missing tree or model prerequisites.
    if [[ -f "$cpuid16_checker" ]]; then
        echo ""
        log_info "running: tests/check-kvm-cpuid16-forward.sh"
        bash "$cpuid16_checker" || cpuid16_rc=$?
    else
        log_err "missing: $cpuid16_checker (NOT_RUN)"; cpuid16_rc=200   # AR-52
    fi

    # R23 VMCALL-UD: unrecognized VMCALL/VMMCALL -> #UD when no hypercall
    # backend is advertised. Verifies wiring, the modprobe-fragment order /
    # merge-contract, the patch apply (pristine x86.c), the applied #UD logic,
    # vendor-neutral dispatch, and the behavioural model. Returns 77 on missing tree or model prerequisites.
    # AR-52: fail closed (NOT_RUN=200) if the gate file is missing.
    if [[ -f "$vmcall_ud_checker" ]]; then
        echo ""
        log_info "running: tests/check-vmcall-fallback-ud.sh"
        bash "$vmcall_ud_checker" || vmcall_ud_rc=$?
    else
        log_err "missing: $vmcall_ud_checker (NOT_RUN)"; vmcall_ud_rc=200
    fi

    # R23 MSR-arch-fidelity: architectural MSR state consistency gate. Verifies
    # the SVM VM_CR (0xC0010114) + IA32_DEBUGCTL (0x1D9) fidelity patch wiring /
    # modprobe order / apply / applied logic, the IA32_TSC_ADJUST (0x3B) dead-
    # patch removal, the IA32_FEATURE_CONTROL (0x3A) perf dead-case removal, the
    # STIMER-count-swallow fix, the IA32_LSTAR + HV-hidden contracts, and the
    # persona no-op honesty, then runs the behavioural model. Returns 77 on missing tree or model prerequisites.
    # AR-52: fail closed (NOT_RUN=200) if the gate file is missing.
    if [[ -f "$msr_arch_checker" ]]; then
        echo ""
        log_info "running: tests/check-msr-arch-fidelity.sh"
        bash "$msr_arch_checker" || msr_arch_rc=$?
    else
        log_err "missing: $msr_arch_checker (NOT_RUN)"; msr_arch_rc=200
    fi

    # R23 remaining-11 regression gates: SV-008, SV-009/059/073,
    # SV-037, SV-044, SV-052/053/054/069/070.  All pure-static.
    for g in \
        "check-profile-tsx-ctrl.sh=$r23_profile_tsx_checker" \
        "check-amd-persona-coverage.sh=$r23_amd_persona_checker" \
        "check-anchor-migration-cohesion.sh=$r23_anchor_checker" \
        "check-kvm-r23-wiring.sh=$r23_kvm_wiring_checker" \
        "check-qemu-acpi-r23-fixes.sh=$r23_qemu_acpi_checker" \
        "check-shell-safety.sh=$r23_shell_safety_checker" \
        "check-build-unverified-artifacts.sh=$r23_build_unverified_checker" \
        "check-msr-ignore-policy.sh=$msr_policy_checker" \
        "check-guest-finalize-pipeline.sh=$r23_finalize_checker" \
        "check-sgx-passthrough.sh=$r23_sgx_checker"; do
        gname="${g%%=*}"; gpath="${g#*=}"
        if [[ -f "$gpath" ]]; then
            echo ""
            log_info "running: tests/$gname"
            set +e
            bash "$gpath"
            grc=$?
            set -e
            case "$gname" in
                check-profile-tsx-ctrl.sh)        r23_profile_tsx_rc=$grc ;;
                check-amd-persona-coverage.sh)    r23_amd_persona_rc=$grc ;;
                check-anchor-migration-cohesion.sh) r23_anchor_rc=$grc ;;
                check-kvm-r23-wiring.sh)          r23_kvm_wiring_rc=$grc ;;
                check-qemu-acpi-r23-fixes.sh)     r23_qemu_acpi_rc=$grc ;;
                check-shell-safety.sh)            r23_shell_safety_rc=$grc ;;   # AR-64
                check-build-unverified-artifacts.sh) r23_build_unverified_rc=$grc ;;   # AR-34/35/37
                check-msr-ignore-policy.sh)       msr_policy_rc=$grc ;;
                check-guest-finalize-pipeline.sh) r23_finalize_rc=$grc ;;
                check-sgx-passthrough.sh)         r23_sgx_rc=$grc ;;
            esac
        else
            log_err "missing: $gpath (NOT_RUN: $gname)"   # AR-52
            case "$gname" in
                check-profile-tsx-ctrl.sh)          r23_profile_tsx_rc=200 ;;
                check-amd-persona-coverage.sh)      r23_amd_persona_rc=200 ;;
                check-anchor-migration-cohesion.sh) r23_anchor_rc=200 ;;
                check-kvm-r23-wiring.sh)            r23_kvm_wiring_rc=200 ;;
                check-qemu-acpi-r23-fixes.sh)       r23_qemu_acpi_rc=200 ;;
                check-shell-safety.sh)              r23_shell_safety_rc=200 ;;   # AR-64
                check-build-unverified-artifacts.sh) r23_build_unverified_rc=200 ;;   # AR-34/35/37
                check-msr-ignore-policy.sh)       msr_policy_rc=200 ;;
                check-guest-finalize-pipeline.sh) r23_finalize_rc=200 ;;
                check-sgx-passthrough.sh)         r23_sgx_rc=200 ;;
            esac
        fi
    done

    # R23 ws2b: host MMIO read-emulation gate (model + control tool always run;
    # pristine-anchor/git-apply self-skips 77 without a Linux tree). AR-52: fail
    # closed (NOT_RUN=200) if the gate file is missing.
    if [[ -f "$r23_host_mmio_checker" ]]; then
        echo ""
        log_info "running: tests/check-host-mmio-emulation.sh"
        bash "$r23_host_mmio_checker" || r23_host_mmio_rc=$?
    else
        log_err "missing: $r23_host_mmio_checker (NOT_RUN)"; r23_host_mmio_rc=200
    fi

    # R21: optional dynamic chain-apply smoke. Runs ONLY when the operator
    # points QEMU_ACPI_VERIFY_TREE at a QEMU source tree; otherwise skipped
    # (the static gates above need no tree, so default --self-check stays
    # tree-free). When it does run, its exit status gates self-check just
    # like the static checkers.
    if [[ -n "${QEMU_ACPI_VERIFY_TREE:-}" ]]; then
        if [[ -f "$chain_checker" ]]; then
            echo ""
            log_info "running: tests/check-qemu-acpi-chain.sh (tree: $QEMU_ACPI_VERIFY_TREE)"
            bash "$chain_checker" "$QEMU_ACPI_VERIFY_TREE" || chain_rc=$?
        else
            # AR-52: requested (tree set) but the gate file is missing → NOT_RUN.
            log_err "missing: $chain_checker (NOT_RUN, but chain smoke was requested)"; chain_rc=200
        fi
    else
        echo ""
        log_info "skip: QEMU chain-apply smoke — set QEMU_ACPI_VERIFY_TREE=<qemu src> to enable"
        chain_rc=201   # AR-52: NOT_REQUESTED — excluded from the pass tally
    fi

    echo ""
    # SV-010/SV-042: classify each gate as pass (rc 0), SKIP (rc 77 =
    # prerequisite such as a pristine QEMU tree unavailable, so the gate
    # verified NOTHING), or hard-fail (any other non-zero). A skip is never
    # conflated with a pass ("every invariant holds") and is surfaced loudly,
    # but on its own does not block a base-VM --full that legitimately has no
    # QEMU source tree. Return codes: 0 = all gates ran & passed, 1 = a gate
    # failed, 2 = no failure but one or more gates could not verify (skipped).
    # AR-52: classify each gate HONESTLY. 0=PASS, 77=SKIP (ran but verified
    # nothing), 200=NOT_RUN (a required gate file was missing — we CANNOT claim
    # it passed), 201=NOT_REQUESTED (an optional gate the operator did not
    # enable). The pre-R23 code left both missing and not-requested gates at
    # their rc 0 init and counted them as passes, so "all gates ran" could print
    # when gates had in fact never run. NOT_RUN now fails closed; NOT_REQUESTED
    # is excluded from the ran/expected tally instead of masquerading as a pass.
    local fails=0 skips=0 notrun=0 ran=0 expected=0 entry gname grc
    for entry in \
        "check-kvm-symbol-collisions.sh=$kvm_rc" \
        "check-qemu-patch-counts.sh=$qemu_rc" \
        "check-qemu-patch-pristine-symbols.sh=$pristine_rc" \
        "check-stealthvm-env-collisions.sh=$env_coll_rc" \
        "check-qemu-apply-order.sh=$apply_order_rc" \
        "check-kvm-struct-anchor-apply.sh=$struct_anchor_rc" \
        "check-kvm-cpuid16-forward.sh=$cpuid16_rc" \
        "check-vmcall-fallback-ud.sh=$vmcall_ud_rc" \
        "check-msr-arch-fidelity.sh=$msr_arch_rc" \
        "check-profile-tsx-ctrl.sh=$r23_profile_tsx_rc" \
        "check-amd-persona-coverage.sh=$r23_amd_persona_rc" \
        "check-anchor-migration-cohesion.sh=$r23_anchor_rc" \
        "check-kvm-r23-wiring.sh=$r23_kvm_wiring_rc" \
        "check-qemu-acpi-r23-fixes.sh=$r23_qemu_acpi_rc" \
        "check-shell-safety.sh=$r23_shell_safety_rc" \
        "check-build-unverified-artifacts.sh=$r23_build_unverified_rc" \
        "check-msr-ignore-policy.sh=$msr_policy_rc" \
        "check-guest-finalize-pipeline.sh=$r23_finalize_rc" \
        "check-sgx-passthrough.sh=$r23_sgx_rc" \
        "check-host-mmio-emulation.sh=$r23_host_mmio_rc" \
        "check-qemu-acpi-chain.sh=$chain_rc"; do
        gname="${entry%=*}"; grc="${entry##*=}"
        case "$grc" in
            0)   ran=$((ran+1));  expected=$((expected+1)) ;;
            77)  ran=$((ran+1));  expected=$((expected+1))
                 log_warn "SKIP (NOT verified): $gname — prerequisite unavailable"; skips=$((skips+1)) ;;
            200) expected=$((expected+1))
                 log_err  "NOT_RUN: $gname — required gate file missing"; notrun=$((notrun+1)) ;;
            201) log_info "not requested (optional, excluded from tally): $gname" ;;
            *)   ran=$((ran+1));  expected=$((expected+1))
                 log_err  "FAIL: $gname exited $grc"; fails=$((fails+1)) ;;
        esac
    done

    if (( fails > 0 || notrun > 0 )); then
        (( fails  > 0 )) && log_err "self-check FAIL — ${fails} gate(s) failed"
        (( notrun > 0 )) && log_err "self-check FAIL — ${notrun} required gate(s) did NOT run (missing file)"
        log_err "  ${ran}/${expected} gate(s) ran; fix the above before re-running install"
        return 1
    fi
    if (( skips > 0 )); then
        log_warn "self-check INCOMPLETE — ${skips}/${ran} gate(s) SKIPPED. 각 SKIP의 전제 조건을 확인하세요."
        return 2
    fi
    log_ok "self-check PASS — ${ran}/${expected} gate(s) ran & passed (빌드·적재·부팅 미검증)"
    return 0
}

dump_smbios() {
    log_step "현재 시스템 SMBIOS/DMI 정보"
    echo ""

    if command -v dmidecode &>/dev/null; then
        echo "─── Type 0 (BIOS) ───"
        sudo dmidecode -t 0 2>/dev/null | grep -E '^\s+(Vendor|Version|Release Date|BIOS Revision)'
        echo ""
        echo "─── Type 1 (System) ───"
        sudo dmidecode -t 1 2>/dev/null | grep -E '^\s+(Manufacturer|Product Name|Version|Serial Number|UUID|Family)'
        echo ""
        echo "─── Type 2 (Baseboard) ───"
        sudo dmidecode -t 2 2>/dev/null | grep -E '^\s+(Manufacturer|Product Name|Version|Serial Number)'
        echo ""
        echo "─── Type 3 (Chassis) ───"
        sudo dmidecode -t 3 2>/dev/null | grep -E '^\s+(Manufacturer|Type|Version|Serial Number)'
        echo ""
        echo "─── Type 17 (Memory) ───"
        sudo dmidecode -t 17 2>/dev/null | grep -E '^\s+(Manufacturer|Part Number|Serial Number|Speed|Size)' | head -8
        echo ""
        log_info "위 값을 stealthvm.conf 의 SMBIOS_* 항목에 복사하세요"
    else
        log_warn "dmidecode 미설치 — sudo apt install dmidecode"
    fi
}

main() {
    show_banner

    # root 확인 (일부 모듈만 root 필요)
    if [[ $EUID -eq 0 ]]; then
        log_warn "일부 모듈은 root 없이도 실행 가능 — 필요시 sudo 를 자동 사용합니다"
    fi

    check_config

    while true; do
        show_menu
        read -rp "  선택 [1-9/a-n/T/C/D/q]: " choice \
            || die "메뉴 선택을 입력받을 수 없음 (표준 입력이 닫힘) — '$0 --help' 의 옵션을 쓰세요"
        echo ""

        case "$choice" in
            1) full_install ;;
            2) run_module "01-base-setup.sh" ;;
            3) run_module "02-iommu-vfio.sh" ;;
            4) run_module "03-ovmf-build.sh" ;;
            5) run_module "04-tpm-setup.sh" ;;
            6) run_module "05-performance.sh" ;;
            7) refresh_profile_env; run_module "06-xml-generate.sh" ;;
            8) check_passthrough; run_module "07-deploy.sh" ;;
            9) run_module "08-kvm-patch.sh" ;;
            a) run_module "09-qemu-acpi-hardening.sh" ;;
            b) run_module "10-smbios-hardening.sh" ;;
            c) run_module "11-cpuid-hardening.sh" ;;
            d) run_module "12-nic-hardening.sh" ;;
            e) run_module "13-tpm-timing-deep.sh" ;;
            f|F)
                run_module "14-memory-layout-hardening.sh"
                run_module "15-pmu-lbr-hardening.sh"
                ;;
            g|G)
                refresh_profile_env
                run_module "16-timing-hardening.sh"
                run_module "17-hv-msr-hardening.sh"
                run_module "18-iommu-acpi.sh"
                if [[ "${KVM_PATCH:-false}" == "true" ]]; then
                    log_info "KVM 패치는 모듈 08 실행 시 적용 (option 9)"
                fi
                if [[ "${QEMU_PATCH:-false}" == "true" ]]; then
                    log_info "QEMU 패치는 모듈 09 재실행 필요 (option a)"
                fi
                run_module "06-xml-generate.sh"
                log_ok "R6.1 번들 완료 — 타이밍/HV/IOMMU 일관성 달성"
                ;;
            h|H)
                log_info "R7.1 — RDTSC 평탄화 + PCI 토폴로지 + HV persona 하드닝 시작"
                refresh_profile_env
                # env prereqs: tsc-env (m16), iommu-env (m18)
                if [[ ! -r /opt/stealthvm/tsc-env ]]; then
                    log_info "tsc-env 없음 — 모듈 16 선행 실행"
                    run_module "16-timing-hardening.sh"
                fi
                if [[ ! -r /opt/stealthvm/iommu-env ]]; then
                    log_info "iommu-env 없음 — 모듈 18 선행 실행"
                    run_module "18-iommu-acpi.sh"
                fi
                run_module "19-rdtsc-shaping.sh"
                run_module "20-pci-topology-hardening.sh"
                if [[ "${HV_MSR_HARDENING:-false}" == "true" ]]; then
                    run_module "17-hv-msr-hardening.sh"
                fi
                if [[ "${KVM_PATCH:-false}" == "true" ]]; then
                    log_info "KVM 패치 (rdtsc-flatten/tsc-deadline-latency/hv-persona-full) 는 모듈 08 실행 시 적용 (option 9)"
                fi
                if [[ "${QEMU_PATCH:-false}" == "true" ]]; then
                    log_info "QEMU 패치 (v5-dsdt-iommu) 는 모듈 09 재실행 필요 (option a)"
                fi
                run_module "06-xml-generate.sh"
                log_ok "R7.1 번들 완료 — RDTSC/PCI/HV persona 일관성 달성"
                ;;
            i|I)
                log_info "R8.1 — preempt-timer + pcihp + VM_UUID + MSR #GP 하드닝 시작"
                refresh_profile_env
                # env prereqs: tsc-env (m16), iommu-env (m18), rdtsc-env (m19)
                [[ -r /opt/stealthvm/tsc-env ]] || run_module "16-timing-hardening.sh"
                [[ -r /opt/stealthvm/iommu-env ]] || run_module "18-iommu-acpi.sh"
                [[ -r /opt/stealthvm/rdtsc-env ]] || run_module "19-rdtsc-shaping.sh"
                run_module "21-preempt-timer-latency.sh"
                run_module "22-pcihp-hardening.sh"
                run_module "23-vm-uuid-plumbing.sh"
                if [[ "${KVM_PATCH:-false}" == "true" ]]; then
                    log_info "KVM 패치 (preempt-timer-latency/stealthvm-uuid-ioctl/msr-gp-shaping) 는 모듈 08 실행 시 적용 (option 9)"
                fi
                if [[ "${QEMU_PATCH:-false}" == "true" ]]; then
                    log_info "QEMU 패치 (v6-pcihp-cleanup) 는 모듈 09 재실행 필요 (option a)"
                fi
                run_module "06-xml-generate.sh"
                log_ok "R8.1 번들 완료 — preempt-timer/pcihp/VM_UUID/MSR #GP 일관성 달성"
                ;;
            j|J)
                log_info "R9.1 — fastpath + nested VMX + perf-MSR #GP + AppArmor + anchor migration + sidechan MSR 하드닝 시작"
                # SV-002: profile-env is the cross-stack source of truth and is
                # written by module 00 (NOT module 11, which only writes the
                # CPUID/TOPOEXT fragment). m28 below sources profile-env, so the
                # producer must run first.
                refresh_profile_env
                report_nested_state
                run_module "11-cpuid-hardening.sh"
                run_module "24-fastpath-nested.sh"
                run_module "25-perf-msrs-gp.sh"
                run_module "26-apparmor.sh"
                run_module "27-anchor-migration.sh"
                run_module "28-sidechan-msrs.sh"
                if [[ "${KVM_PATCH:-false}" == "true" ]]; then
                    log_info "KVM 패치 (fastpath/nested-vmx-msr-mask/perf-msrs-gp/anchor-migration/sidechan-msrs) 는 모듈 08 실행 시 적용 (option 9)"
                fi
                run_module "06-xml-generate.sh"
                log_ok "R9.1 번들 완료 — fastpath/nested-VMX/perf-MSR/AppArmor/anchor/sidechan 일관성 달성"
                ;;
            k|K)
                log_info "R10.1 — anchor ABI + SPR + TSX/MCU + HV v9 + ACPI v7-v12 하드닝 시작"
                # Phase 1: source-of-truth. SV-002: module 00 writes
                # /opt/stealthvm/profile-env (module 11 only writes the CPUID/
                # TOPOEXT fragment, so it can never satisfy the profile-env
                # guards the coherence gate and HV/AMD modules depend on).
                refresh_profile_env
                run_module "11-cpuid-hardening.sh"
                # Phase 2: ABI preflight BEFORE any helper build
                if [[ "${STEALTHVM_ABI_PREFLIGHT:-1}" == "1" ]] && [[ -f "${SCRIPT_DIR}/tests/anchor-helper-abi-test.sh" ]]; then   # AR-56: -f not -x (100644 checkout)
                    log_info "R10 D1 ABI preflight: tests/anchor-helper-abi-test.sh"
                    bash "${SCRIPT_DIR}/tests/anchor-helper-abi-test.sh" --no-root --source-only \
                        || log_warn "anchor-helper ABI preflight failed — continuing (tests advisory)"
                fi
                # Phase 3: R9.1 shaping (coherence gate below checks all agree).
                # Phase 4: R10 D2 cross-module coherence gate
                run_module "29-profile-coherence.sh"
                # Phase 5: R10 D3 Hyper-V v9 persona
                run_module "30-hv-v9-persona.sh"
                # Phase 6: R10 D4 ACPI deep tables
                run_module "31-acpi-deep-tables.sh"
                if [[ "${KVM_PATCH:-false}" == "true" ]]; then
                    log_info "KVM 패치 (nested-vmx-msr-mask-spr / tsx-ctrl-write-shadow / mcu-opt-ctrl-shadow / nested-vmx-preempt-disable / hv-reference-tsc / hv-stimer-defaults / hv-synic-simp-siefp / hv-cpuid-40000005-6 / hv-crash-ctl) 는 모듈 08 실행 시 적용 (option 9)"
                fi
                if [[ "${QEMU_PATCH:-false}" == "true" ]]; then
                    log_info "QEMU 패치 (v7-madt-x2apic / v8-srat-x2apic-affinity / v12b-mcfg-base / v10-oem-uniformity / v11-dmar-cap-mask / v12-bert-pptt) 는 모듈 09 재실행 필요 (option a)"
                fi
                run_module "06-xml-generate.sh"
                log_ok "R10.1 번들 완료 — anchor ABI / SPR / TSX/MCU / HV v9 / ACPI v7-v12 일관성 달성"
                ;;
            l|L)
                log_info "R11 — AMD Zen4/Zen5 persona + fingerprint fixes 시작 (HV nested D1 은 R12 로 유보, IBS shadow-reset 은 R17 에서 추가)"
                # SV-002: profile-env (the vendor_rewrite-gate source of truth)
                # is written by module 00, not module 11.
                refresh_profile_env
                case "$PROFILE_CANON" in
                    genoa-*|bergamo-*|siena-*|turin-*) ;;
                    *) die "R11 번들은 AMD 프로필 전용입니다 (현재 $PROFILE_CANON) — STEALTHVM_PROFILE 을 genoa, bergamo, siena, turin 중 하나로 지정하세요" ;;
                esac
                run_module "33-amd-smbios.sh"
                run_module "34-amd-msr-shaping.sh"
                run_module "35-amd-acpi-deep.sh"
                run_module "36-amd-platform.sh"
                # R17 — AMD IBS shadow-reset (host-side MSR zero-write pass).
                # No-op unless STEALTHVM_AMD_IBS_SHADOW_RESET=1; see
                # stealthvm.conf.example and conf/stealthvm.conf.d/30-r11-amd.conf.
                run_module "37-amd-ibs-shaping.sh"
                # R20 F4 — AMD RAPL operator-time overrides. Dedicated module for
                # pushing STEALTHVM_AMD_RAPL_{TDP_UW,TASKSPEC,CANONICAL} to
                # /sys/module/kvm/parameters/* live, on top of the m36 modprobe.d
                # bootstrap. Short-circuits on non-AMD profile or closed
                # vendor_rewrite gate; the modprobe.d write (which seeds the
                # kvm.ko defaults at insmod) stays in m36.
                run_module "38-amd-rapl.sh"
                if [[ "${KVM_PATCH:-false}" == "true" ]]; then
                    log_info "KVM 패치 (amd-cpuid-persona / amd-msr-corpus / amd-microcode-version / amd-rapl / amd-cppc) 는 모듈 08 실행 시 적용 (option 9)"
                fi
                if [[ "${QEMU_PATCH:-false}" == "true" ]]; then
                    log_info "QEMU 패치 (v13-amd-srat-ccd / v14-amd-hmat-ccd / v15-amd-pptt / v16-ivrs-cap-mask / v17-amd-mcfg-ivrs / qemu-smbios/v1-amd-genoa / qemu-amd-pci/v1-amd-root-complex / v2-amd-psp) 는 모듈 09 재실행 필요 (option a)"
                fi
                run_module "06-xml-generate.sh"
                log_ok "R11 번들 완료 — AMD Zen4/Zen5 persona + ACPI deep (SRAT/HMAT/PPTT/IVRS) + MSR/PCI/RAPL/CPPC + IBS shadow-reset (R17) + RAPL operator overrides (R20 F4)"
                ;;
            m|M)
                log_info "R12 — Hyper-V TLFS v9 nested enlightenments (observational, D1a..D1e) 시작"
                # SV-002: profile-env (the vendor_rewrite-gate source of truth)
                # is written by module 00, not module 11. The STEALTHVM_HV_* defaults
                # come from conf.d/32-hv-nested.conf, which check_config has loaded.
                refresh_profile_env
                report_nested_state
                run_module "32-hv-nested.sh"
                if [[ "${KVM_PATCH:-false}" == "true" ]]; then
                    log_info "KVM 패치 (kconfig-hv-stealth + hv-nested-fastpath-xmm / hv-evmcs-trace-counter / hv-directhypercall-toggle / hv-enlighten-vmentry-mode / hv-amd-nested-enlightened-tlb) 는 모듈 08 실행 시 적용 (option 9)"
                    log_info "R12 전제: .config 에 CONFIG_KVM_HYPERV_STEALTH=y (default n). sysfs: /sys/module/kvm/parameters/hv_*"
                fi
                log_ok "R12 번들 완료 — Hyper-V nested enlightenments (D1a..D1e, sysfs=hv_*, UAPI=KVM_GET_HV_*, Kconfig=KVM_HYPERV_STEALTH, default all OFF)"
                ;;
            n|N) run_module "40-edid-profile.sh" ;;
            T) detect_cpu; list_iommu_groups ;;
            C) lscpu -e 2>/dev/null || lscpu ;;
            D) dump_smbios ;;
            q|Q) echo "  종료"; exit 0 ;;
            *) log_warn "잘못된 선택: $choice" ;;
        esac

        echo ""
        read -rp "  계속하려면 Enter..." _ || true
        echo ""
    done
}

# Allow a regression test to source install.sh for its helper functions
# (stealthvm_load_conf_d / check_config) WITHOUT running the CLI or the
# interactive menu. Production invocation never sets this.
if [[ "${STEALTHVM_INSTALL_SH_LIB:-0}" == "1" ]]; then
    return 0 2>/dev/null || exit 0
fi

# 직접 실행 모드 (인자가 있으면 메뉴 없이 실행)
if [[ $# -gt 0 ]]; then
    case "$1" in
        --full)
            # AR-71: the static patch-invariant gate now lives in
            # run_preflight_gate(), called at the top of full_install(), so the
            # CLI --full and the interactive "1) 전체 자동 설치" path run the
            # exact same preflight. (R20 F6 rationale unchanged: a hard-failing
            # invariant must stop the install before broken patches land in the
            # kernel/QEMU trees; a could-not-verify (rc 2) warns and continues
            # for a base-VM install that needs no QEMU patch tree.)
            case "$#:${2:-}" in
                1:) ;;
                2:--yes) ASSUME_YES=1 ;;
                *) log_err "사용법: $0 --full [--yes]"; exit 1 ;;
            esac
            check_config; full_install
            ;;
        --module)   check_config; run_module "${2:?모듈 이름 필요}" "${@:3}" ;;
        --dump)     dump_smbios ;;
        --self-check|--consistency)
            # Documented invocation: `$0 --consistency check` (two tokens; see
            # --help). The trimmed tree shipped `--consistency check)` as a single
            # case pattern, but an unquoted space in a case pattern is a bash
            # syntax error, so install.sh failed `bash -n` in its entirety (and
            # `case "$1"` could never match a two-token value anyway). Match $1 and
            # require the `check` sub-token, preserving the documented CLI.
            if [[ ( "$1" == --consistency && "${2:-}" != check ) || ( "$1" == --self-check && $# != 1 ) ]]; then
                log_err "사용법: $0 --self-check | --consistency check"; exit 1
            fi
            # Run the static patch-invariant checkers (and, when
            # QEMU_ACPI_VERIFY_TREE is set, the R21 chain-apply smoke) and
            # exit with the combined result.
            # SV-010/SV-042: three-way verdict so CI can tell a genuine pass
            # from a could-not-verify skip:
            #   0 = all gates clean
            #   1 = at least one gate HARD-FAILED (broken patch/invariant)
            #   2 = at least one gate could not verify (prerequisite unavailable)
            # self_check returns non-zero for 1 and 2, which under
            # `set -e` would abort before we can propagate the real code, so
            # capture it explicitly.
            _sc_rc=0
            self_check || _sc_rc=$?
            exit "$_sc_rc"
            ;;
        --version)  echo "StealthVM v${VERSION}" ;;
        --help|-h)
            echo "사용법: $0 [옵션]"
            echo "  (인자 없음)      대화형 메뉴"
            echo "  --full [--yes]   전체 자동 설치 (self-check 실패 시 중단). --yes 는 묻지 않고 진행"
            echo "                   종료 코드 3 = 재부팅한 뒤 같은 명령을 다시 실행"
            echo "  --module NAME    개별 모듈 실행"
            echo "  --dump           SMBIOS 정보 덤프"
            echo "  --self-check     patches/kvm + patches/qemu-* 정적 불변식 검사 (R23 F6 pristine-symbol + R24 F3 env-collisions + R24 F4 apply-order 게이트 포함; QEMU_ACPI_VERIFY_TREE 설정 시 chain-apply 스모크 추가)"
            echo "  --version        버전 표시"
            echo "  --help, -h       이 도움말 표시"
            ;;
        *) log_err "알 수 없는 옵션: $1"; exit 1 ;;
    esac
else
    main
fi
