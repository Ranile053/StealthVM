#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════
#  모듈 02: IOMMU + VFIO 설정
# ═══════════════════════════════════════════════════════════════
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$SCRIPT_DIR/lib/common.sh"
load_config "$SCRIPT_DIR/stealthvm.conf"

# ── initramfs 생성기 설정 ───────────────────────────────────
# /etc/modules-load.d 는 root 전환 이후에 읽히므로 initramfs 내용에는 영향이
# 없다. 호스트 드라이버보다 vfio-pci 가 먼저 장치를 잡으려면 initramfs 생성기
# 자체의 설정에 모듈을 등록해야 한다.

# initramfs-tools: 목록의 모듈은 initramfs 에 포함되고 그 안에서 로드된다.
# 시스템 공용 파일이므로 빠진 항목만 덧붙인다.
register_vfio_initramfs_tools() {
    local file="/etc/initramfs-tools/modules" mod
    local -a missing=()
    for mod in vfio vfio_iommu_type1 vfio_pci; do
        # 주석 줄은 제외하고, '-' 표기(vfio-pci)나 옵션이 붙은 줄은 같은 모듈로 본다.
        grep -qsE "^[[:space:]]*${mod//_/[-_]}([[:space:]]|\$)" "$file" || missing+=("$mod")
    done
    (( ${#missing[@]} > 0 )) || return 0
    # 파일이 개행 없이 끝나면 마지막 항목에 이어 붙으므로 개행부터 넣는다.
    if [[ -s "$file" && -n "$(tail -c1 "$file")" ]]; then
        missing=("" "${missing[@]}")
    fi
    printf '%s\n' "${missing[@]}" | sudo tee -a "$file" >/dev/null
}

# dracut: add_drivers 는 포함만 하지만 force_drivers 는 udev 시작 전에 로드까지
# 한다. 전용 파일을 통째로 다시 쓰므로 재실행해도 항목이 쌓이지 않는다.
register_vfio_dracut() {
    sudo mkdir -p /etc/dracut.conf.d
    cat <<'DRACUT_CONF' | sudo tee /etc/dracut.conf.d/vfio-stealthvm.conf >/dev/null
# StealthVM — VFIO 모듈을 initramfs 에 포함하고 udev 보다 먼저 로드
# (dracut 규칙상 값의 앞뒤 공백이 필요하다)
force_drivers+=" vfio vfio_iommu_type1 vfio_pci "
DRACUT_CONF
}

main() {
    require_root
    detect_distro
    detect_cpu

    # initramfs 를 설정할 수 없는 배포판이면 GRUB/modprobe.d 를 바꾸기 전에 중단한다.
    case "$DISTRO" in
        arch|debian|fedora) ;;
        *) die "initramfs VFIO 설정을 지원하지 않는 배포판: ${DISTRO} — 호스트를 변경하지 않고 중단합니다." ;;
    esac

    # ── IOMMU 커널 파라미터 ──────────────────────────────────
    log_step "IOMMU 커널 파라미터 설정"

    if [[ "$CPU_TYPE" == "amd" ]]; then
        add_grub_param "amd_iommu=on"
        add_grub_param "iommu=pt"
    else
        add_grub_param "intel_iommu=on"
        add_grub_param "iommu=pt"
    fi

    # GPU isolation (부팅 시 호스트 드라이버가 잡지 않도록)
    if [[ -n "${GPU_PCI:-}" ]]; then
        # AR-04: GPU_PCI 를 지정했으면 vfio-pci.ids 에 쓸 vendor:device 도
        # 반드시 함께 지정해야 한다. 비어 있으면 'vfio-pci.ids=:' 같은
        # 잘못된 커널 파라미터가 GRUB 에 들어가므로 fail-closed 로 중단한다.
        if [[ -z "${GPU_VENDOR_ID:-}" || -z "${GPU_DEVICE_ID:-}" ]]; then
            die "GPU_PCI='${GPU_PCI}' 를 지정했으나 GPU_VENDOR_ID/GPU_DEVICE_ID 가 비어 있습니다. 'lspci -nn' 의 [vendor:device] 값을 stealthvm.conf 에 설정하세요."
        fi
        local gpu_ids="${GPU_VENDOR_ID}:${GPU_DEVICE_ID}"
        [[ -n "${GPU_AUDIO_DEVICE_ID:-}" ]] && gpu_ids+=",${GPU_VENDOR_ID}:${GPU_AUDIO_DEVICE_ID}"
        add_grub_param "vfio-pci.ids=${gpu_ids}"
    fi

    # CPU 격리 (선택)
    if [[ "${ISOLATE_CPUS:-false}" == "true" && -n "${GUEST_CPUS:-}" ]]; then
        add_grub_param "isolcpus=${GUEST_CPUS}"
        add_grub_param "nohz_full=${GUEST_CPUS}"
        add_grub_param "rcu_nocbs=${GUEST_CPUS}"
        log_ok "CPU 격리: cores ${GUEST_CPUS}"
    fi

    # hugepages (커널 부팅 시 사전 할당)
    if [[ "${HUGEPAGE_SIZE:-}" == "1G" ]]; then
        add_grub_param "hugepagesz=1G"
        add_grub_param "hugepages=${HUGEPAGE_COUNT:-16}"
        add_grub_param "default_hugepagesz=1G"
    fi

    update_grub

    # ── VFIO 모듈 설정 ──────────────────────────────────────
    log_step "VFIO 모듈 로드 설정"

    cat <<'VFIO_CONF' | sudo tee /etc/modprobe.d/vfio-stealthvm.conf >/dev/null
# StealthVM — VFIO 모듈 (GPU 등을 호스트보다 먼저 잡기)
softdep nouveau pre: vfio-pci
softdep nvidia pre: vfio-pci
softdep nvidia_drm pre: vfio-pci
softdep nvidia_modeset pre: vfio-pci
softdep amdgpu pre: vfio-pci
softdep radeon pre: vfio-pci
softdep i915 pre: vfio-pci
VFIO_CONF

    # initramfs 에 vfio 모듈 추가
    case "$DISTRO" in
        arch)
            # mkinitcpio.conf MODULES 에 추가
            if ! grep -q "vfio_pci" /etc/mkinitcpio.conf; then
                sudo sed -i 's/^MODULES=(\(.*\))/MODULES=(\1 vfio_pci vfio vfio_iommu_type1)/' /etc/mkinitcpio.conf
                sudo mkinitcpio -P
                log_ok "initramfs 갱신 (mkinitcpio)"
            fi
            ;;
        debian)
            echo -e "vfio\nvfio_iommu_type1\nvfio_pci" | sudo tee /etc/modules-load.d/vfio.conf >/dev/null
            # dracut 으로 교체된 Debian 계열은 /etc/initramfs-tools 를 읽지 않으므로
            # 설치되어 있는 생성기 모두에 등록한다.
            if [[ -d /etc/initramfs-tools ]]; then register_vfio_initramfs_tools; fi
            if command -v dracut >/dev/null 2>&1; then register_vfio_dracut; fi
            sudo update-initramfs -u
            log_ok "initramfs 갱신 (update-initramfs)"
            ;;
        fedora)
            echo -e "vfio\nvfio_iommu_type1\nvfio_pci" | sudo tee /etc/modules-load.d/vfio.conf >/dev/null
            register_vfio_dracut
            # -f 만 쓰면 실행 중인 커널만 갱신된다. 설치만 되고 아직 부팅하지 않은
            # 커널로 재부팅해도 적용되도록 설치된 커널 전체를 갱신한다.
            sudo dracut -f --regenerate-all
            log_ok "initramfs 갱신 (dracut)"
            ;;
        *)
            # 위 사전 검사와 이 분기 목록이 어긋나도 성공으로 보고하지 않는다.
            die "initramfs VFIO 설정 분기가 없는 배포판: ${DISTRO}"
            ;;
    esac

    # ── IOMMU 그룹 확인 ─────────────────────────────────────
    log_step "IOMMU 그룹 확인"
    if [[ -d /sys/kernel/iommu_groups/0 ]]; then
        list_iommu_groups
    else
        log_warn "IOMMU 그룹 미감지 — 재부팅 후 다시 확인 필요"
    fi

    log_step "완료"
    log_warn "⚠ 재부팅 필요 (GRUB + initramfs 변경됨)"
    log_info "재부팅 후 'dmesg | grep -i iommu' 로 IOMMU 활성 확인"
    log_info "다음 단계: 03-ovmf-build.sh"
}

main "$@"
