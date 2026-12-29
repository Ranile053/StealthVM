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

# 모델 ID는 같은 모델의 다른 카드까지 묶는다. 부팅 시 ID를 등록하지 않고,
# 명시한 GPU/오디오 주소가 동일 호스트에서 안전한 후보인지 먼저 확인한다.
check_vfio_devices() {
    python3 -I - /sys/bus/pci/devices "${GPU_PCI:-}" "${GPU_VENDOR_ID:-}" "${GPU_DEVICE_ID:-}" \
        "${GPU_AUDIO_PCI:-}" "${GPU_AUDIO_DEVICE_ID:-}" "${NVME_PCI:-}" "${NIC_PCI:-}" "${USB_PCI:-}" <<'PY'
from pathlib import Path
import re, sys

root, gpu, vendor, device, audio, audio_id, *others = sys.argv[1:]
root = Path(root)

def bdf(addr):
    m = re.fullmatch(r"(?:([\da-f]{1,4}):)?([\da-f]{1,2}):([\da-f]{1,2})\.([0-7])", addr.lower(), re.ASCII)
    if not m or int(m[3], 16) > 31:
        sys.exit(f"invalid PCI address: {addr}")
    return f"{(m[1] or '0'):0>4}:{m[2]:0>2}:{m[3]:0>2}.{m[4]}"

requested = [bdf(a) for a in (gpu, audio, *others) if a]
if len(set(requested)) != len(requested):
    sys.exit("duplicate PCI assignment")
if not gpu:
    if vendor or device or audio or audio_id:
        sys.exit("GPU_PCI missing for GPU ID or audio configuration")
    sys.exit(0)
if bool(audio) != bool(audio_id):
    sys.exit("GPU_AUDIO_PCI and GPU_AUDIO_DEVICE_ID must be set together")
selected = {bdf(gpu): device}
if audio:
    selected[bdf(audio)] = audio_id
for addr, dev_id in selected.items():
    if not re.fullmatch(r"[\da-fA-F]{4}:[\da-fA-F]{4}", f"{vendor}:{dev_id}", re.ASCII):
        sys.exit(f"missing or invalid GPU vendor/device ID: {addr}")
    pci = root / addr
    ids = [(pci / field).read_text().strip().lower() for field in ("vendor", "device")]
    if ids != ["0x" + vendor.lower(), "0x" + dev_id.lower()]:
        sys.exit(f"GPU ID mismatch: {addr}")
    if (addr == bdf(gpu) or (pci / "boot_vga").exists()) and (pci / "boot_vga").read_text().strip() != "0":
        sys.exit(f"refusing host boot GPU: {addr}")
    group = {p.name for p in (pci / "iommu_group/devices").iterdir()}
    if addr not in group or not group <= selected.keys():
        sys.exit(f"unconfirmed IOMMU group ownership: {addr}")
PY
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
    check_vfio_devices || die "VFIO 주소·ID·그룹 확인 실패 — 호스트 변경 중단"
    source "$SCRIPT_DIR/lib/resource-checks.sh"
    check_page_size

    log_step "IOMMU 커널 파라미터 설정"
    local -a params=("${CPU_TYPE}_iommu=on" "iommu=pt")
    if [[ "${ISOLATE_CPUS:-false}" == "true" ]]; then
        [[ -n "${GUEST_CPUS:-}" ]] || die "CPU 격리에는 명시적인 GUEST_CPUS 필요"
        check_cpu_placement
        params+=("isolcpus=$GUEST_CPUS" "nohz_full=$GUEST_CPUS" "rcu_nocbs=$GUEST_CPUS")
    fi
    if [[ "${HUGEPAGE_SIZE:-}" == "1G" ]]; then
        grep -qw pdpe1gb /proc/cpuinfo || die "1G hugepages 미지원 — 자동 폴백 없음"
        [[ "${VM_RAM:-16}" =~ ^[1-9][0-9]{0,6}$ && "${HUGEPAGE_COUNT:-16}" =~ ^[1-9][0-9]{0,9}$ ]] &&
            (( ${HUGEPAGE_COUNT:-16} >= ${VM_RAM:-16} )) || die "VM_RAM 또는 1G HUGEPAGE_COUNT 오류"
        params+=("hugepagesz=1G" "hugepages=${HUGEPAGE_COUNT:-16}" "default_hugepagesz=1G")
    fi
    apply_grub_params "${params[@]}" || die "GRUB 설정 실패 — 후속 쓰기 중단"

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
