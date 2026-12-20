#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════
#  모듈 09: QEMU 소스 ACPI 하드닝 (고급)
#  AutoVirt ACPI 분석 기반 v1+v2+v3 번들
#   - fw_cfg PIO/DMA 서명 호스트 OEMID 런타임 주입
#   - FADT HV Vendor Identity 제거, Preferred_PM_Profile 호스트 매칭
#   - OEM ID/Table ID/Revision/Creator ID 호스트 FACP 이식
#   - _OSI/OSYS 윈도우 호환 블록, _CST C-state 방법 삽입
#   - MCHC/PDRC/pcihp 리얼하드웨어 PCI 디바이스 이름
#   - TPM2/BGRT/SRAT/SLIT/WAET/FPDT 표준 누락 테이블 보강
#   - fake_battery/spoofed_devices SSDT (EC0 스코프, _BIX, 물리 일관성)
#   - AML 바이트 랜덤화 (seeded) + iasl 배너 스트립
#  ⚠ OVMF 패치(03-ovmf-build.sh)와 별개로 QEMU 바이너리를 커스텀 빌드
#  ⚠ 호스트 OEMID가 바이너리에 각인 — 공유 금지 (ACPI-SECURITY-ADDENDUM.md 참조)
# ═══════════════════════════════════════════════════════════════
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$SCRIPT_DIR/lib/common.sh"
load_config "$SCRIPT_DIR/stealthvm.conf"

QEMU_VERSION="${QEMU_ACPI_VERSION:-11.0.3}"
BUILD_DIR="/opt/stealthvm/build/qemu-acpi"
QEMU_DIR="$BUILD_DIR/qemu-${QEMU_VERSION}"
OUTPUT_DIR="/opt/stealthvm/qemu-acpi"
PATCH_DIR="$SCRIPT_DIR/patches/qemu-acpi"
SCRIPT_ACPI_DIR="$SCRIPT_DIR/scripts/acpi"

install_build_deps() {
    detect_distro
    log_step "QEMU 빌드 의존성 설치"

    case "$DISTRO" in
        arch)
            $PKG_INSTALL base-devel ninja meson python iasl \
                         glib2 pixman zlib bzip2 libaio libcap-ng \
                         vim-common xxd
            ;;
        debian)
            $PKG_INSTALL build-essential ninja-build meson python3 iasl \
                         libglib2.0-dev libpixman-1-dev zlib1g-dev \
                         libbz2-dev libaio-dev libcap-ng-dev xxd
            ;;
        fedora)
            $PKG_INSTALL gcc gcc-c++ make ninja-build meson python3 iasl \
                         glib2-devel pixman-devel zlib-devel bzip2-devel \
                         libaio-devel libcap-ng-devel xxd
            ;;
    esac
}

fetch_qemu_source() {
    log_step "QEMU ${QEMU_VERSION} 소스 받기"
    sudo mkdir -p "$BUILD_DIR"
    sudo chown "$(id -u):$(id -g)" "$BUILD_DIR"

    if [[ -d "$QEMU_DIR/.autovirt-applied" ]]; then
        log_info "기존 소스 재사용: $QEMU_DIR"
        return 0
    fi

    local tarball="qemu-${QEMU_VERSION}.tar.xz"
    local url="https://download.qemu.org/${tarball}"
    cd "$BUILD_DIR"

    if [[ ! -f "$tarball" ]]; then
        log_info "다운로드: $url"
        wget -q "$url" -O "$tarball" || die "QEMU ${QEMU_VERSION} 다운로드 실패"
    fi

    if [[ ! -d "$QEMU_DIR" ]]; then
        tar xf "$tarball" || die "압축 해제 실패"
    fi

    log_ok "QEMU 소스 준비: $QEMU_DIR"
}

apply_autovirt_base() {
    # AutoVirt의 Intel-v11.0.3.patch는 third-party 라이선스가 걸려 StealthVM에
    # 직접 포함하지 않는다. 사용자가 ACPI_AUTOVIRT_BASE_PATCH 를 통해 경로를
    # 지정했거나, 저장소에 patches/qemu-acpi/autovirt-base.patch 가 있을 때만
    # 적용한다. v2-cumulative.patch는 이 베이스 위에 쌓인다는 걸 전제.
    log_step "AutoVirt 베이스 패치 (선택)"
    cd "$QEMU_DIR"

    local base="${ACPI_AUTOVIRT_BASE_PATCH:-$PATCH_DIR/autovirt-base.patch}"

    if [[ -f "$base" ]]; then
        log_info "베이스 패치 적용: $base"
        git apply --check "$base" 2>/dev/null && git apply "$base" || \
            patch -p1 --forward < "$base" || \
            die "AutoVirt 베이스 패치 실패"
        log_ok "AutoVirt 베이스 적용 완료"
    else
        log_warn "AutoVirt 베이스 패치 없음 — v2 패치가 베이스 심볼을 못 찾으면 실패할 수 있음"
        log_warn "  (ACPI_AUTOVIRT_BASE_PATCH=<경로> 로 지정하거나 patches/qemu-acpi/autovirt-base.patch 배치)"
    fi
}

apply_stealthvm_acpi() {
    log_step "StealthVM ACPI 하드닝 패치 적용 (v2 cumulative + v3 delta)"
    cd "$QEMU_DIR"

    # v2 cumulative (R1+R2 머지됨, AutoVirt 베이스 위에 쌓임)
    local v2="$PATCH_DIR/v2-cumulative.patch"
    local v3="$PATCH_DIR/v3-delta.patch"

    [[ -f "$v2" ]] || die "v2 패치 없음: $v2"
    [[ -f "$v3" ]] || die "v3 패치 없음: $v3"

    log_info "v2 cumulative 적용 ($(wc -l < "$v2") 라인)"
    patch -p1 --forward < "$v2" || die "v2 패치 실패"

    log_info "v3 delta 적용 ($(wc -l < "$v3") 라인)"
    patch -p1 --forward < "$v3" || die "v3 패치 실패"

    # DSL 템플릿 배치 (spoof_acpi가 host-OEM 센티넬을 치환함)
    sudo mkdir -p "$QEMU_DIR/patches/QEMU"
    cp "$PATCH_DIR/fake_battery.dsl.tmpl"    "$QEMU_DIR/patches/QEMU/fake_battery.dsl.tmpl"
    cp "$PATCH_DIR/spoofed_devices.dsl.tmpl" "$QEMU_DIR/patches/QEMU/spoofed_devices.dsl.tmpl"

    touch "$QEMU_DIR/.autovirt-applied"
    log_ok "ACPI 패치 적용 완료"
}

run_spoof_acpi() {
    log_step "spoof_acpi 실행 (호스트 OEM 이식 + DSL 랜덤화 + iasl 컴파일)"
    cd "$QEMU_DIR"

    # scripts/acpi/ 를 ROOT_DIR 로 노출
    export ROOT_DIR="$SCRIPT_DIR"
    export AUTOVIRT_STRIP_IASL=1   # iasl Creator ID/Rev 재기입 (기본 켬)

    # bash 함수 import
    source "$SCRIPT_ACPI_DIR/spoof_acpi.sh"

    # ACPI 랜덤화 seed (stealthvm.conf 또는 자동 생성)
    if [[ -n "${ACPI_AML_SEED:-}" ]]; then
        export SPOOF_ACPI_AML_SEED="$ACPI_AML_SEED"
    fi

    spoof_acpi || die "spoof_acpi 실패"

    log_ok "spoof_acpi 완료"
}

build_qemu() {
    log_step "QEMU 빌드"
    cd "$QEMU_DIR"

    local build_type="${QEMU_BUILD_TYPE:-release}"
    mkdir -p build
    cd build

    ../configure \
        --prefix="$OUTPUT_DIR" \
        --target-list=x86_64-softmmu \
        --enable-kvm \
        --enable-vhost-net \
        --enable-vhost-user \
        --enable-tpm \
        --enable-slirp \
        --enable-tools \
        --disable-docs \
        --disable-werror \
        --enable-"${build_type}" \
        2>&1 | tee "$BUILD_DIR/configure.log"

    make -j"$(nproc)" 2>&1 | tee "$BUILD_DIR/build.log"

    sudo mkdir -p "$OUTPUT_DIR"
    sudo make install

    log_ok "QEMU 빌드 완료: $OUTPUT_DIR/bin/qemu-system-x86_64"
    log_info "verify:  $OUTPUT_DIR/bin/qemu-system-x86_64 --version"
}

main() {
    if [[ "${QEMU_ACPI_BUILD:-false}" != "true" ]]; then
        log_info "QEMU ACPI 커스텀 빌드 비활성 (stealthvm.conf: QEMU_ACPI_BUILD=true 로 변경)"
        log_info "시스템 QEMU 사용 — OVMF 레이어의 ACPI OEM 패치(모듈 03)만 적용됨"
        log_info "깊은 하드닝을 원하면: QEMU_ACPI_BUILD=true 로 재실행"
        return 0
    fi

    # 호스트가 VM이면 거부 (spoof_acpi 자체도 확인하지만 중첩 빌드 방지)
    if command -v systemd-detect-virt >/dev/null 2>&1 \
       && systemd-detect-virt --quiet; then
        die "호스트가 VM인 것으로 감지됨 — 호스트 지문이 바이너리에 각인되므로 중단"
    fi

    install_build_deps
    fetch_qemu_source
    apply_autovirt_base
    apply_stealthvm_acpi
    run_spoof_acpi
    build_qemu

    log_step "완료"
    log_warn "⚠ 빌드된 QEMU 바이너리는 호스트 OEMID/배터리 시리얼을 담고 있음"
    log_warn "⚠ 공유 전 반드시 재빌드 또는 바이너리 제거 — docs/research/ACPI-SECURITY-ADDENDUM.md 참조"
    log_info "다음 단계: 06-xml-generate.sh (QEMU 경로를 $OUTPUT_DIR 로 설정)"
}

main "$@"
