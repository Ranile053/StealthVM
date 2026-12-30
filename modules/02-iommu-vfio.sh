#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════
#  모듈 02: IOMMU + VFIO 설정
#
#    02-iommu-vfio.sh          GRUB·initramfs 설정 (재부팅 필요)
#    02-iommu-vfio.sh check    passthrough 장치만 확인한다. 아무것도 바꾸지 않는다.
#
#  종료 코드 3: IOMMU 가 아직 꺼져 있어 그룹을 확인하지 못했다 (M-16). 커널
#  매개변수만 넣었으므로 재부팅한 뒤 다시 실행해야 끝난다.
#
#  이 모듈은 부팅할 때 장치를 vfio-pci 에 묶지 않는다 (M-19). 지정한 장치는 libvirt 가
#  VM 을 시작할 때 host 드라이버에서 떼어 낸다 (도메인 XML 의 managed='yes'). 그래서
#  host 가 쓰는 장치인지 여기서 확인한다 (M-20).
# ═══════════════════════════════════════════════════════════════
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$SCRIPT_DIR/lib/common.sh"
load_config "$SCRIPT_DIR/stealthvm.conf"
source "$SCRIPT_DIR/lib/resource-checks.sh"

# ── initramfs 생성기 설정 ───────────────────────────────────
# /etc/modules-load.d 는 root 전환 이후에 읽히므로 initramfs 내용에는 영향이
# 없다. host 드라이버보다 vfio-pci 를 먼저 적재하려면 initramfs 생성기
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

# mkinitcpio 설정은 셸 스크립트다. 문자열을 찾지 않고 mkinitcpio 처럼 읽어서, 주석과
# 여러 줄 배열을 반영한 최종 MODULES 에 VFIO 모듈이 모두 있는지 본다 (M-18).
mkinitcpio_has_vfio() {
    local modules mod
    modules="$(env -i PATH="$PATH" bash -c \
        'MODULES=(); for f in "$@"; do . "$f" || exit 1; done; printf "%s\n" "${MODULES[@]}"' bash "$@")" || return 1
    for mod in vfio_pci vfio vfio_iommu_type1; do
        grep -qxE "${mod//_/[-_]}[?]?" <<<"$modules" || return 1
    done
}

register_vfio_mkinitcpio() {
    local conf=/etc/mkinitcpio.conf tmp backup file
    local -a files=("$conf")
    [[ -f "$conf" && ! -L "$conf" ]] || die "mkinitcpio 설정이 일반 파일이 아님: $conf"
    if ! mkinitcpio_has_vfio "$conf"; then
        tmp="$(mktemp "$conf.candidate.XXXXXX")" || die "mkinitcpio 임시 파일 생성 실패"
        # 배열을 고치지 않고 파일 끝에서 앞쪽에 끼워 넣는다. 다른 GPU 드라이버가
        # MODULES 에 있으면 VFIO 모듈이 그보다 먼저 와야 한다.
        if ! cp -p -- "$conf" "$tmp" ||
            ! printf '\n%s\n%s\n' '# StealthVM — VFIO 모듈을 다른 드라이버보다 먼저 적재' \
                'MODULES=(vfio_pci vfio vfio_iommu_type1 "${MODULES[@]}")' >>"$tmp" ||
            ! mkinitcpio_has_vfio "$tmp"; then
            rm -f -- "$tmp"
            die "mkinitcpio MODULES 후보 검증 실패 — $conf 는 바꾸지 않음"
        fi
        backup="$(mktemp "$conf.stealthvm.bak.XXXXXX")" && cp -p -- "$conf" "$backup" && cmp -s -- "$conf" "$backup" \
            || die "mkinitcpio 설정 백업 실패"
        mv -fT -- "$tmp" "$conf" || die "mkinitcpio 설정 교체 실패"
        log_ok "mkinitcpio MODULES 에 VFIO 모듈 추가 (백업: $backup)"
    fi
    # 뒤에 읽히는 drop-in 이 MODULES 를 새로 정하면 위 설정이 사라진다.
    for file in "$conf.d"/*.conf; do
        if [[ -f "$file" ]]; then files+=("$file"); fi
    done
    mkinitcpio_has_vfio "${files[@]}" \
        || die "$conf.d 의 설정이 MODULES 를 덮어써 VFIO 모듈이 빠짐 — 그 파일의 MODULES=(...) 를 MODULES+=(...) 로 바꾸세요"
}

# M-18: 만들어진 initramfs 에 vfio-pci 가 실제로 들어 있는지 커널마다 확인한다.
verify_vfio_initramfs() {
    local dir kver image tool listing checked=0
    for dir in /lib/modules/*/; do
        kver="$(basename "$dir")"
        [[ -d "${dir}kernel" ]] || continue   # 제거된 커널이 남긴 디렉터리
        if grep -qsF '/vfio-pci.ko' "${dir}modules.builtin"; then
            checked=$((checked + 1))
            continue
        fi
        case "$DISTRO" in
            arch) image="/boot/initramfs-$(cat "${dir}pkgbase" 2>/dev/null || true).img" tool=lsinitcpio ;;
            debian) image="/boot/initrd.img-$kver" tool=lsinitramfs ;;
            *) image="/boot/initramfs-$kver.img" tool=lsinitrd ;;
        esac
        if ! command -v "$tool" >/dev/null 2>&1; then tool=lsinitrd; fi
        if [[ ! -f "$image" ]] || ! command -v "$tool" >/dev/null 2>&1; then
            log_warn "커널 $kver: initramfs 를 확인하지 못함 ($image)"
            continue
        fi
        listing="$("$tool" "$image" 2>/dev/null)" || die "initramfs 내용 조회 실패: $image"
        [[ "$listing" == */vfio-pci.ko* ]] || die "initramfs 에 vfio-pci 가 없음: $image — 생성기 설정을 확인하세요"
        checked=$((checked + 1))
    done
    if (( checked > 0 )); then
        log_ok "initramfs 확인: 커널 ${checked}개에 vfio-pci 포함"
    else
        log_warn "vfio-pci 포함 여부를 확인한 initramfs 가 없음 — 재부팅 후 'lsmod | grep vfio_pci' 로 확인하세요"
    fi
}

main() {
    local action="${1:-apply}" vfio_rc=0
    case "$action" in
        apply|check) ;;
        *) die "사용법: $0 [apply|check]" ;;
    esac
    require_root
    check_vfio_devices || vfio_rc=$?
    case "$vfio_rc" in
        0) ;;
        3) log_warn "IOMMU 가 꺼져 있어 장치의 그룹을 확인할 수 없음 (나머지 확인은 통과)" ;;
        *) die "VFIO 주소·ID·그룹 확인 실패 — host 변경 중단" ;;
    esac
    if [[ "$action" == check ]]; then
        if (( vfio_rc == 0 )); then log_ok "passthrough 장치 확인 통과"; fi
        return "$vfio_rc"
    fi
    detect_distro
    detect_cpu

    # initramfs 를 설정할 수 없는 배포판이면 GRUB/modprobe.d 를 바꾸기 전에 중단한다.
    case "$DISTRO" in
        arch|debian|fedora) ;;
        *) die "initramfs VFIO 설정을 지원하지 않는 배포판: ${DISTRO} — 호스트를 변경하지 않고 중단합니다." ;;
    esac
    check_page_size

    log_step "IOMMU 커널 파라미터 설정"
    local -a params=("${CPU_TYPE}_iommu=on" "iommu=pt")
    add_isolation_params
    # 1G 페이지는 부팅할 때만 예약할 수 있다. 2M 은 05 가 요청하거나 관리자가 예약한다.
    if [[ "${HUGEPAGE_SIZE:-1G}" == "1G" ]]; then add_hugepage_params; fi
    # 이 목록이 02 가 원하는 전부다. 이전 실행이 넣었지만 여기 없는 값은 제거된다 (M-17).
    apply_grub_params "${params[@]}" || die "GRUB 설정 실패 — 후속 쓰기 중단"

    if (( vfio_rc == 3 )); then
        if grep -qw -- "${CPU_TYPE}_iommu=on" /proc/cmdline; then
            die "커널 매개변수는 이미 적용됐지만 IOMMU 가 꺼져 있음 — BIOS/UEFI 에서 VT-d(Intel) 또는 AMD-Vi/IOMMU(AMD)를 켜세요"
        fi
        log_warn "커널 매개변수만 추가했습니다. 재부팅한 뒤 이 모듈을 다시 실행하세요 — 그룹 확인과 initramfs 설정이 남아 있습니다"
        return 3
    fi

    # ── VFIO 모듈 설정 ──────────────────────────────────────
    log_step "VFIO 모듈 로드 설정"

    cat <<'VFIO_CONF' | sudo tee /etc/modprobe.d/vfio-stealthvm.conf >/dev/null
# StealthVM — vfio-pci 를 GPU 드라이버보다 먼저 적재한다. 순서만 정하며 장치를 잡지는
# 않는다. 지정한 장치는 libvirt 가 VM 을 시작할 때 host 드라이버에서 떼어 낸다.
softdep nouveau pre: vfio-pci
softdep nvidia pre: vfio-pci
softdep nvidia_drm pre: vfio-pci
softdep nvidia_modeset pre: vfio-pci
softdep amdgpu pre: vfio-pci
softdep radeon pre: vfio-pci
softdep i915 pre: vfio-pci
VFIO_CONF
    # 전용 파일 이름을 쓴다. 이전 버전이 덮어쓰던 vfio.conf 는 관리자 파일일 수 있어 그대로 둔다.
    if [[ "$DISTRO" != arch ]]; then
        printf '%s\n' vfio vfio_iommu_type1 vfio_pci | sudo tee /etc/modules-load.d/vfio-stealthvm.conf >/dev/null
    fi

    # 설정이 그대로여도 initramfs 는 매번 다시 만든다. 이전 실행이 빌드 중에 실패했을 수
    # 있다. 설치된 커널 전체를 갱신해야 다른 커널로 부팅해도 적용된다.
    case "$DISTRO" in
        arch)
            register_vfio_mkinitcpio
            sudo mkinitcpio -P || die "initramfs 생성 실패 (mkinitcpio)"
            ;;
        debian)
            # dracut 으로 교체된 Debian 계열은 /etc/initramfs-tools 를 읽지 않으므로
            # 설치되어 있는 생성기 모두에 등록한다.
            if [[ -d /etc/initramfs-tools ]]; then register_vfio_initramfs_tools; fi
            if command -v dracut >/dev/null 2>&1; then register_vfio_dracut; fi
            if command -v update-initramfs >/dev/null 2>&1; then
                sudo update-initramfs -u -k all || die "initramfs 생성 실패 (update-initramfs)"
            else
                sudo dracut -f --regenerate-all || die "initramfs 생성 실패 (dracut)"
            fi
            ;;
        fedora)
            register_vfio_dracut
            sudo dracut -f --regenerate-all || die "initramfs 생성 실패 (dracut)"
            ;;
        *)
            # 위 사전 검사와 이 분기 목록이 어긋나도 성공으로 보고하지 않는다.
            die "initramfs VFIO 설정 분기가 없는 배포판: ${DISTRO}"
            ;;
    esac
    verify_vfio_initramfs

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
