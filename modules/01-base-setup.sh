#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════
#  모듈 01: 기본 패키지 설치 (KVM/QEMU/libvirt)
# ═══════════════════════════════════════════════════════════════
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$SCRIPT_DIR/lib/common.sh"
# 단독 실행에서도 KVM_PATCH, STEALTHVM_KVM_NESTED 등이 적용되도록 설정이 있으면 읽는다.
if [[ -f "$SCRIPT_DIR/stealthvm.conf" ]]; then load_config "$SCRIPT_DIR/stealthvm.conf"; fi

# KVM 모듈 옵션 작성.
#  - 구현되지 않은 MSR 접근은 아키텍처 기본 예외 동작(#GP)을 따른다: ignore_msrs=0.
#    (ignore_msrs 는 모든 kvm.ko 가 지원하는 표준 param 이라 항상 안전하게 기록 가능.)
#  - 패치된 kvm.ko(KVM_PATCH)에서는 선택적 MSR #GP shaping
#    (patches/kvm/msr-gp-shaping.patch 의 stealthvm_msr_gp_shaping)을 켠다. 이 param 은
#    패치된 kvm.ko 에만 존재하므로, 실제 설치/적재된 kvm.ko 가 지원할 때만 기록해
#    insmod 거부로 적재가 깨지지 않게 한다 (기존 probe 패턴 유지).
#  - 중첩 가상화는 host 의 모든 VM 에 적용된다 (M-22). STEALTHVM_KVM_NESTED 로 고른다.
#      0 = 끔 (기본, 이전 동작), 1 = 켬,
#      keep = 값을 정하지 않음. 이 도구가 전에 쓴 nested= 줄은 지우므로(L4), KVM 을 다음에 적재할
#             때부터 관리자가 둔 다른 modprobe.d 파일이나 커널 기본값이 적용된다.
configure_kvm_module_options() {
    log_step "KVM 모듈 옵션 설정"

    local nested="${STEALTHVM_KVM_NESTED:-0}" nested_conf had_nested=0
    if sudo grep -qsE '^options kvm_(intel|amd) nested=' /etc/modprobe.d/kvm-stealthvm.conf; then had_nested=1; fi
    nested_conf="
# STEALTHVM_KVM_NESTED=$nested — host 의 모든 VM 에 적용된다.
options kvm_intel nested=0
options kvm_amd nested=0"
    case "$nested" in
        1) nested_conf="${nested_conf//nested=0/nested=$nested}" ;;
        keep) nested_conf="" ;;
    esac

    cat <<MODCONF | sudo tee /etc/modprobe.d/kvm-stealthvm.conf >/dev/null
# StealthVM — KVM 가상화 구성 QA 옵션
# 구현되지 않은 MSR 접근은 아키텍처 기본 예외 동작(#GP)을 따른다.
options kvm ignore_msrs=0
$nested_conf
MODCONF
    case "$nested" in
        0) log_warn "중첩 가상화를 끔: 이 host 의 모든 VM 에 적용됩니다. 필요하면 stealthvm.conf 에 STEALTHVM_KVM_NESTED=1 또는 keep 을 지정하세요" ;;
        1) log_warn "중첩 가상화를 켬: 이 host 의 모든 VM 에 적용됩니다" ;;
        keep)
            if (( had_nested )); then
                log_warn "STEALTHVM_KVM_NESTED=keep: 이 도구가 전에 쓴 nested= 를 지움 — KVM 을 다시 적재하면 관리자 설정이나 커널 기본값이 적용됩니다"
            else
                log_info "STEALTHVM_KVM_NESTED=keep: 중첩 가상화 값을 정하지 않음 (관리자 설정이나 커널 기본값을 따름)"
            fi ;;
    esac
    log_info "KVM 모듈을 다시 적재하거나 재부팅해야 적용됩니다"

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

# L-03: 결과를 확인한 뒤 기록한다.
add_user_to_groups() {
    local user="${SUDO_USER:-${USER:-$(id -un)}}" group members
    local -a missing=()
    if [[ "$user" == root ]]; then
        log_info "root 로 실행 중 — libvirt, kvm 그룹에 추가할 일반 사용자가 없음"
        return 0
    fi
    for group in libvirt kvm; do
        sudo usermod -aG "$group" "$user" || true
    done
    members=" $(id -nG "$user") " || members=""
    for group in libvirt kvm; do
        [[ "$members" == *" $group "* ]] || missing+=("$group")
    done
    if (( ${#missing[@]} > 0 )); then
        log_warn "사용자 '$user' 를 추가하지 못한 그룹: ${missing[*]} — 직접 확인: sudo usermod -aG <그룹> $user"
        return 0
    fi
    log_ok "사용자 '$user' → libvirt, kvm 그룹 추가"
    log_info "다시 로그인한 뒤 'groups' 명령으로 확인"
}

main() {
    case "${STEALTHVM_KVM_NESTED:-0}" in
        0|1|keep) ;;
        *) die "STEALTHVM_KVM_NESTED='$STEALTHVM_KVM_NESTED' 는 0, 1, keep 중 하나여야 합니다" ;;
    esac
    log_step "기본 가상화 패키지 설치"
    detect_distro
    # L-12: 02 가 SUSE 의 initramfs 를 설정하지 못한다. 패키지를 설치하기 전에 멈춘다.
    [[ "$DISTRO" != suse ]] || die "SUSE 는 지원하지 않습니다 (모듈 02 가 initramfs 를 설정할 수 없음) — host 를 변경하지 않고 중단합니다"
    detect_cpu

    case "$DISTRO" in
        arch)
            # Arch 계열(ID=arch, manjaro, endeavouros, garuda, artix — detect_distro)은 공식 저장소의 실제
            # 패키지 이름을 쓴다. pacman 은 대상 하나라도 없으면 아무것도 설치하지 않는다.
            #   iasl         → acpica    /usr/bin/iasl 은 extra/acpica 에 있다 (iasl 이라는 패키지·provides 없음)
            #   bridge-utils → iproute2  2026-01 공식 저장소에서 빠져 AUR 로 갔다. brctl 대신 ip/bridge 를 쓴다
            #                            (base 의 의존성이라 이미 설치돼 있고 --needed 가 건너뛴다)
            #   iptables-nft → iptables  core/iptables(nft 백엔드)가 iptables-nft 를 provides·replaces 한다
            # 이름 목록의 시험: tests/check-distro-packages.sh, tests/fixtures/arch-packages.txt
            stealthvm_pkg_install "기본 가상화 패키지" \
                qemu-full libvirt virt-manager \
                dnsmasq edk2-ovmf swtpm \
                iproute2 openbsd-netcat \
                iptables dmidecode \
                python python-pip \
                base-devel git wget curl \
                nasm acpica
            ;;
        debian)
            sudo apt-get update
            stealthvm_pkg_install "기본 가상화 패키지" \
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
            stealthvm_pkg_install "기본 가상화 패키지" \
                qemu-kvm libvirt virt-manager \
                edk2-ovmf swtpm swtpm-tools \
                bridge-utils dmidecode \
                python3 python3-pip \
                @development-tools git wget curl \
                nasm iasl uuid-devel \
                libtpms-devel
            ;;
        *) die "패키지 목록이 없는 배포판: $DISTRO" ;;
    esac
    log_ok "패키지 설치 완료"

    log_step "libvirt 서비스 활성화"
    sudo systemctl enable --now libvirtd
    sudo systemctl enable --now virtlogd

    add_user_to_groups

    # KVM 모듈 로드 확인
    if lsmod | grep -q "kvm_${CPU_TYPE}"; then
        log_ok "kvm_${CPU_TYPE} 모듈 로드됨"
    else
        log_warn "kvm_${CPU_TYPE} 모듈 미로드 — 재부팅 필요할 수 있음"
        sudo modprobe "kvm_${CPU_TYPE}" 2>/dev/null || true
    fi

    configure_kvm_module_options

    log_step "완료"
    log_info "다음 단계: 02-iommu-vfio.sh"
}

main "$@"
