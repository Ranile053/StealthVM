#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════
#  모듈 01: 기본 패키지 설치 (KVM/QEMU/libvirt)
# ═══════════════════════════════════════════════════════════════
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$SCRIPT_DIR/lib/common.sh"

# KVM 모듈 옵션 작성.
#  - 구현되지 않은 MSR 접근은 아키텍처 기본 예외 동작(#GP)을 따른다: ignore_msrs=0.
#    (ignore_msrs 는 모든 kvm.ko 가 지원하는 표준 param 이라 항상 안전하게 기록 가능.)
#  - 패치된 kvm.ko(KVM_PATCH)에서는 선택적 MSR #GP shaping
#    (patches/kvm/msr-gp-shaping.patch 의 stealthvm_msr_gp_shaping)을 켠다. 이 param 은
#    패치된 kvm.ko 에만 존재하므로, 실제 설치/적재된 kvm.ko 가 지원할 때만 기록해
#    insmod 거부로 적재가 깨지지 않게 한다 (기존 probe 패턴 유지).
configure_kvm_module_options() {
    log_step "KVM 모듈 옵션 설정"

    cat <<'MODCONF' | sudo tee /etc/modprobe.d/kvm-stealthvm.conf >/dev/null
# StealthVM — KVM 가상화 구성 QA 옵션
# 구현되지 않은 MSR 접근은 아키텍처 기본 예외 동작(#GP)을 따른다.
options kvm ignore_msrs=0

# 중첩 가상화 비활성 (불필요한 구성 점검 항목 제거)
options kvm_intel nested=0
options kvm_amd nested=0
MODCONF

    if [[ "${KVM_PATCH:-false}" == "true" && "${STEALTHVM_MSR_GP_SHAPING_ENABLE:-1}" == "1" ]]; then
        local krel supported="false"
        krel="$(uname -r)"
        if [[ -r "/sys/module/kvm/parameters/stealthvm_msr_gp_shaping" ]]; then
            supported="true"
        elif grep -q stealthvm_msr_gp_shaping "/lib/modules/${krel}/updates/kvm.ko" 2>/dev/null; then
            supported="true"
        elif grep -q stealthvm_msr_gp_shaping "/lib/modules/${krel}/kernel/arch/x86/kvm/kvm.ko" 2>/dev/null; then
            supported="true"
        fi
        if [[ "${supported}" == "true" ]]; then
            local model="${STEALTHVM_MSR_MODEL:-0}" energy="${STEALTHVM_MSR_ENERGY_RATE_MJ_S:-15000}"
            local opts="stealthvm_msr_gp_shaping=1"
            [[ "${model}" =~ ^[0-5]$ ]] && opts+=" stealthvm_msr_model=${model}"
            [[ "${energy}" =~ ^[0-9]+$ ]] && opts+=" stealthvm_msr_energy_rate_mj_s=${energy}"
            # 위 heredoc 이 매 실행마다 파일을 새로 쓰므로(truncate) 여기서 한 번
            # append 해도 재실행 시 중복 라인이 쌓이지 않는다.
            echo "options kvm ${opts}" | sudo tee -a /etc/modprobe.d/kvm-stealthvm.conf >/dev/null
            log_info "선택적 MSR #GP shaping 활성 (KVM_PATCH=true): options kvm ${opts}"
        else
            log_warn "stealthvm_msr_gp_shaping 미지원 kvm.ko — 모듈 08 KVM 재빌드·적재 후 재실행 시 활성화"
        fi
    fi

    log_ok "KVM 모듈 옵션 설정 완료"
}

main() {
    log_step "기본 가상화 패키지 설치"
    detect_distro
    detect_cpu

    case "$DISTRO" in
        arch)
            $PKG_INSTALL \
                qemu-full libvirt virt-manager \
                dnsmasq edk2-ovmf swtpm \
                bridge-utils openbsd-netcat \
                iptables-nft dmidecode \
                python python-pip \
                base-devel git wget curl \
                nasm iasl
            ;;
        debian)
            sudo apt-get update
            $PKG_INSTALL \
                qemu-system-x86 qemu-utils \
                libvirt-daemon-system libvirt-clients \
                virt-manager ovmf swtpm swtpm-tools \
                bridge-utils dmidecode \
                python3 python3-pip \
                build-essential git wget curl \
                nasm iasl uuid-dev \
                libtpms-dev
            ;;
        fedora)
            $PKG_INSTALL \
                qemu-kvm libvirt virt-manager \
                edk2-ovmf swtpm swtpm-tools \
                bridge-utils dmidecode \
                python3 python3-pip \
                @development-tools git wget curl \
                nasm iasl uuid-devel \
                libtpms-devel
            ;;
        suse)
            $PKG_INSTALL \
                qemu-kvm libvirt virt-manager \
                qemu-ovmf-x86_64 swtpm \
                bridge-utils dmidecode \
                python3 python3-pip \
                -t devel_basis git wget curl \
                nasm iasl
            ;;
    esac
    log_ok "패키지 설치 완료"

    log_step "libvirt 서비스 활성화"
    sudo systemctl enable --now libvirtd
    sudo systemctl enable --now virtlogd

    # 현재 사용자를 libvirt/kvm 그룹에 추가
    local user="${SUDO_USER:-$USER}"
    sudo usermod -aG libvirt "$user" 2>/dev/null || true
    sudo usermod -aG kvm "$user" 2>/dev/null || true
    log_ok "사용자 '$user' → libvirt, kvm 그룹 추가"

    # KVM 모듈 로드 확인
    if lsmod | grep -q "kvm_${CPU_TYPE}"; then
        log_ok "kvm_${CPU_TYPE} 모듈 로드됨"
    else
        log_warn "kvm_${CPU_TYPE} 모듈 미로드 — 재부팅 필요할 수 있음"
        sudo modprobe "kvm_${CPU_TYPE}" 2>/dev/null || true
    fi

    configure_kvm_module_options

    log_step "완료"
    log_info "재부팅 후 'groups' 명령으로 libvirt/kvm 그룹 확인"
    log_info "다음 단계: 02-iommu-vfio.sh"
}

main "$@"
