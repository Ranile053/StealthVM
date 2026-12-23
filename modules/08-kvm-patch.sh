#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════
#  모듈 08: KVM 소스 패치 + 커널 모듈 재빌드 (고급)
#  patches/kvm/*.patch 를 커널 소스 트리에 적용하고 kvm.ko 재빌드
#  ⚠ 커널 업데이트 시 재빌드 필요
#
#  R13 B6/M13 fix — apply patches/kvm/*.patch via a sorted loop
#  (priority: Kconfig gate + params-def → R12 D1 five → pre-R12
#  R1..R11 best-effort). The previous implementation only did inline
#  `sed` edits on x86.c / cpuid.c and never invoked any of the
#  shipped .patch files, so install.sh:348 advertised an apply step
#  that was in fact a no-op. This module now closes that gap.
# ═══════════════════════════════════════════════════════════════
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"
load_config "$SCRIPT_DIR/stealthvm.conf"

BUILD_DIR="/opt/stealthvm/build/kvm-patched"
KERNEL_VERSION="$(uname -r)"

# Where the kernel source tree lives. Honors both STEALTHVM_KERNEL_SRC
# (task-brief name) and KVM_SRC_DIR (the convention used by modules
# 17/19/21/23/24/27/28). Falls back to /usr/src/linux-$KERNEL_VERSION
# when neither is set — distros that ship kernel sources under that
# layout (Arch linux-headers, kernel-devel).
: "${STEALTHVM_KERNEL_SRC:=${KVM_SRC_DIR:-/usr/src/linux-${KERNEL_VERSION}}}"

check_prerequisites() {
    log_step "빌드 환경 확인"
    detect_distro

    case "$DISTRO" in
        arch)
            $PKG_INSTALL linux-headers base-devel bc cpio patch
            ;;
        debian)
            $PKG_INSTALL "linux-headers-${KERNEL_VERSION}" build-essential bc cpio flex bison libelf-dev libssl-dev patch
            ;;
        fedora)
            $PKG_INSTALL "kernel-devel-${KERNEL_VERSION}" gcc make bc cpio flex bison elfutils-libelf-devel openssl-devel patch
            ;;
        suse)
            $PKG_INSTALL "kernel-devel=${KERNEL_VERSION%-*}" gcc make bc cpio flex bison libelf-devel libopenssl-devel patch
            ;;
    esac

    # 커널 소스 디렉토리 확인
    local kdir="/lib/modules/${KERNEL_VERSION}/build"
    [[ -d "$kdir" ]] || die "커널 헤더 없음: $kdir"
    log_ok "커널 헤더: $kdir"

    command -v patch >/dev/null 2>&1 || die "'patch' 미설치"
}

extract_kvm_source() {
    log_step "KVM 모듈 소스 추출"
    sudo mkdir -p "$BUILD_DIR"
    sudo chown "$(id -u):$(id -g)" "$BUILD_DIR"
    cd "$BUILD_DIR"

    local kvm_src="/lib/modules/${KERNEL_VERSION}/build"

    # KVM 소스 경로 (배포판마다 다름)
    local arch_kvm_dir
    if [[ -d "${kvm_src}/arch/x86/kvm" ]]; then
        arch_kvm_dir="${kvm_src}/arch/x86/kvm"
    else
        # 소스가 없으면 커널 소스 다운로드
        log_info "커널 소스 다운로드 중..."
        local major_ver="${KERNEL_VERSION%%.*}"
        local kern_tar="linux-${KERNEL_VERSION%%-*}.tar.xz"
        wget -q "https://cdn.kernel.org/pub/linux/kernel/v${major_ver}.x/${kern_tar}" -O "${BUILD_DIR}/${kern_tar}" 2>/dev/null || \
            die "커널 소스 다운로드 실패"
        tar xf "${BUILD_DIR}/${kern_tar}" -C "$BUILD_DIR" --strip-components=1
        arch_kvm_dir="${BUILD_DIR}/arch/x86/kvm"
    fi

    # KVM 소스 복사 (legacy out-of-tree build 용)
    cp -r "$arch_kvm_dir" "${BUILD_DIR}/kvm"
    log_ok "KVM 소스 추출 완료 ($arch_kvm_dir → ${BUILD_DIR}/kvm)"
}

# -----------------------------------------------------------------------------
# apply_r1_r12_patches
#
#   Apply every patches/kvm/*.patch file against the kernel source tree
#   rooted at $STEALTHVM_KERNEL_SRC, in a stable order:
#
#     1. patches/kvm/kconfig-hv-stealth.patch          (CONFIG_KVM_HYPERV_STEALTH
#                                                       + Makefile wiring of
#                                                       stealthvm_params.o)
#     2. patches/kvm/00-stealthvm-params-def.patch     (single-source-of-truth
#                                                       TU for every extern
#                                                       stealthvm_* symbol)
#     3. R12 D1a..D1e  (hv-nested-fastpath-xmm,
#                       hv-evmcs-trace-counter,
#                       hv-directhypercall-toggle,
#                       hv-enlighten-vmentry-mode,
#                       hv-amd-nested-enlightened-tlb)
#     4. Everything else in patches/kvm/*.patch, in shell-glob (sorted)
#        order, best-effort. A patch that fails to apply is logged and
#        skipped; it does NOT abort the whole bundle, because earlier
#        R-rounds (R1..R11) target upstream line ranges that may drift
#        between v6.6 point releases.
#
#   Patches already applied (per `patch -p1 -R --dry-run`) are reported
#   as "already applied" rather than an error, so the function is
#   idempotent across re-runs.
# -----------------------------------------------------------------------------
apply_r1_r12_patches() {
    log_step "KVM 패치 적용 (patches/kvm/*.patch → $STEALTHVM_KERNEL_SRC)"

    local kernel_src="$STEALTHVM_KERNEL_SRC"
    [[ -d "$kernel_src/arch/x86/kvm" ]] \
        || die "커널 소스 트리 아님: $kernel_src (arch/x86/kvm 부재). STEALTHVM_KERNEL_SRC 또는 KVM_SRC_DIR 를 올바른 경로로 설정"

    local patch_dir="$SCRIPT_DIR/patches/kvm"
    [[ -d "$patch_dir" ]] || die "patches/kvm 디렉토리 없음: $patch_dir"

    # Priority list: Kconfig gate + params-def FIRST, then R12 D1 five,
    # then (implicit) every other *.patch best-effort.
    local -a priority=(
        patches/kvm/kconfig-hv-stealth.patch
        patches/kvm/00-stealthvm-params-def.patch
        patches/kvm/hv-nested-fastpath-xmm.patch
        patches/kvm/hv-evmcs-trace-counter.patch
        patches/kvm/hv-directhypercall-toggle.patch
        patches/kvm/hv-enlighten-vmentry-mode.patch
        patches/kvm/hv-amd-nested-enlightened-tlb.patch
    )

    local -a applied=() already=() skipped=()
    local rel p base

    pushd "$kernel_src" >/dev/null

    # ── priority pass: R13 G4 Kconfig+params-def + R12 D1a..D1e ──────
    for rel in "${priority[@]}"; do
        p="$SCRIPT_DIR/$rel"
        base="$(basename "$p")"
        if [[ ! -e "$p" ]]; then
            log_warn "  priority missing: $rel"
            continue
        fi
        if patch -p1 -F3 -N --silent --dry-run <"$p" >/dev/null 2>&1; then
            if patch -p1 -F3 -N --silent <"$p" >/dev/null 2>&1; then
                applied+=("$base")
                log_ok "  applied (priority): $base"
            else
                skipped+=("$base")
                log_warn "  apply failed (priority, dry-run passed): $base"
            fi
        elif patch -p1 -R --dry-run --silent <"$p" >/dev/null 2>&1; then
            already+=("$base")
            log_info "  already applied (priority): $base"
        else
            skipped+=("$base")
            log_warn "  priority skip (dry-run failed, manual review): $base"
        fi
    done

    # Build a set of priority basenames so we can skip them in the
    # best-effort pass without double-applying.
    local -A priority_set=()
    for rel in "${priority[@]}"; do
        priority_set["$(basename "$rel")"]=1
    done

    # ── best-effort pass: everything else, sorted (shell glob is sorted) ──
    for p in "$SCRIPT_DIR/patches/kvm"/*.patch; do
        [[ -e "$p" ]] || continue
        base="$(basename "$p")"
        [[ -n "${priority_set[$base]:-}" ]] && continue
        if patch -p1 -F3 -N --silent --dry-run <"$p" >/dev/null 2>&1; then
            if patch -p1 -F3 -N --silent <"$p" >/dev/null 2>&1; then
                applied+=("$base")
                log_ok "  applied: $base"
            else
                skipped+=("$base")
                log_warn "  apply failed (dry-run passed): $base"
            fi
        elif patch -p1 -R --dry-run --silent <"$p" >/dev/null 2>&1; then
            already+=("$base")
            log_info "  already applied: $base"
        else
            skipped+=("$base")
            log_warn "  skip (dry-run failed, manual review): $base"
        fi
    done

    popd >/dev/null

    log_ok "KVM 패치 요약: applied=${#applied[@]}, already=${#already[@]}, skipped=${#skipped[@]}"
    local s
    for s in "${skipped[@]}"; do log_warn "  skipped: $s"; done
}

# -----------------------------------------------------------------------------
# apply_antidetect_legacy_sed
#
#   Legacy inline-sed path. Kept behind STEALTHVM_KVM_LEGACY_SED=1 for
#   environments where the operator intentionally wants only the three
#   historical inline edits (CPUID MaxLeaf, kvm_pv_enforce_cpuid=true,
#   steal.steal=0) without the full .patch bundle. The default (and
#   recommended) path is apply_r1_r12_patches().
# -----------------------------------------------------------------------------
apply_antidetect_legacy_sed() {
    log_step "레거시 sed 기반 안티디텍트 edit (STEALTHVM_KVM_LEGACY_SED=1)"
    cd "${BUILD_DIR}/kvm"

    log_info "패치 1: Hyper-V MaxLeaf 제한"
    if [[ -f cpuid.c ]]; then
        sed -i 's/entry->eax = HYPERV_CPUID_MAX/entry->eax = HYPERV_CPUID_INTERFACE/' cpuid.c 2>/dev/null || true
        log_ok "  CPUID MaxLeaf 제한 적용"
    fi

    log_info "패치 2: KVM PV MSR 접근 차단"
    if [[ -f x86.c ]]; then
        sed -i '/kvm_pv_enforce_cpuid/s/= false/= true/' x86.c 2>/dev/null || true
        log_ok "  KVM PV MSR 차단 적용"
    fi

    log_info "패치 3: steal time 비활성"
    if [[ -f x86.c ]]; then
        if grep -q 'vcpu->arch\.st\.steal\.steal[[:space:]]*=' x86.c; then
            sed -i 's|\(vcpu->arch\.st\.steal\.steal\s*=\s*\)[^;]*;|\10;|' x86.c
            log_ok "  steal time 비활성 적용"
        else
            log_warn "  x86.c 에 steal.steal anchor 없음 — 커널 버전 확인"
        fi
    fi
}

# -----------------------------------------------------------------------------
# apply_r5_optional
#
#   R5 D3 PMU/LBR shaping is a separate bundle gated by
#   PMU_LBR_HARDENING=true and lives in modules/15. We invoke the
#   library-mode entry point so R5 patches get applied against the
#   out-of-tree ${BUILD_DIR}/kvm copy as well.
# -----------------------------------------------------------------------------
apply_r5_optional() {
    [[ "${PMU_LBR_HARDENING:-false}" == "true" ]] || return 0
    log_info "R5 KVM 패치 적용 (MTRR/PAT/SMM/PMU/LBR)"
    if [[ -f "$SCRIPT_DIR/modules/15-pmu-lbr-hardening.sh" ]]; then
        R5_LIB_ONLY=1 source "$SCRIPT_DIR/modules/15-pmu-lbr-hardening.sh"
        if declare -F apply_r5_kvm_patches >/dev/null 2>&1; then
            apply_r5_kvm_patches "$BUILD_DIR/kvm" || log_warn "  R5 패치 일부 실패"
        else
            log_warn "  apply_r5_kvm_patches 함수 미발견 — R5 생략"
        fi
    else
        log_warn "  modules/15-pmu-lbr-hardening.sh 없음 — R5 생략"
    fi
}

build_kvm_module() {
    log_step "KVM 모듈 빌드"

    local kernel_src="$STEALTHVM_KERNEL_SRC"
    [[ -d "$kernel_src/arch/x86/kvm" ]] || die "bad STEALTHVM_KERNEL_SRC: $kernel_src"

    log_info "빌드: make -C $kernel_src M=arch/x86/kvm modules -j$(nproc)"
    if ( cd "$kernel_src" && make M=arch/x86/kvm modules -j"$(nproc)" ); then
        log_ok "KVM 모듈 빌드 성공"
    else
        log_warn "KVM 모듈 빌드 실패 — .config 확인 (CONFIG_KVM / CONFIG_KVM_HYPERV_STEALTH / CONFIG_KVM_INTEL / CONFIG_KVM_AMD)"
        log_warn "수동 복구: cd $kernel_src && make olddefconfig && make M=arch/x86/kvm modules"
        return 1
    fi
}

install_and_reload() {
    log_step "KVM 모듈 설치 + depmod + modprobe"

    local kernel_src="$STEALTHVM_KERNEL_SRC"
    local dst="/lib/modules/${KERNEL_VERSION}/updates"
    sudo install -d -m 0755 "$dst"

    local ko
    for ko in kvm.ko kvm-intel.ko kvm-amd.ko; do
        local src="${kernel_src}/arch/x86/kvm/${ko}"
        [[ -r "$src" ]] || continue
        sudo install -D -m 0644 "$src" "${dst}/${ko}"
        log_ok "  installed ${dst}/${ko}"
    done

    sudo depmod -a "$KERNEL_VERSION"
    log_warn "modprobe -r kvm_amd / kvm_intel / kvm 후 재장전 또는 재부팅 필요"
}

# -----------------------------------------------------------------------------
# print_config_hint
#
#   R13 B6 companion — remind the operator that .config must have
#   CONFIG_KVM_HYPERV_STEALTH=y before rebuilding. Shipped as a
#   printf block rather than touching .config automatically, since
#   kernel .config edits need `make olddefconfig` and are policy.
# -----------------------------------------------------------------------------
print_config_hint() {
    cat <<CONFIGHINT

═══════════════════════════════════════════════════════════════
  R13 B6 — .config hint (manual, one-time)
═══════════════════════════════════════════════════════════════

The patches/kvm/kconfig-hv-stealth.patch introduces a new
Kconfig symbol, CONFIG_KVM_HYPERV_STEALTH, that gates every
R12 D1 tracepoint / module_param / UAPI ioctl. It defaults to
'n' upstream. Enable it before rebuilding:

    cd ${STEALTHVM_KERNEL_SRC}
    scripts/config --enable CONFIG_KVM_HYPERV_STEALTH
    make olddefconfig
    make -j\$(nproc) M=arch/x86/kvm modules
    sudo install -D -m 0644 arch/x86/kvm/kvm.ko \\
        /lib/modules/\$(uname -r)/updates/kvm.ko
    sudo depmod -a
    sudo modprobe -r kvm_intel kvm_amd kvm
    sudo modprobe kvm_intel   # or kvm_amd

Verify the gate wired up:
    zgrep -h CONFIG_KVM_HYPERV_STEALTH /proc/config.gz /boot/config-\$(uname -r) 2>/dev/null
    ls /sys/module/kvm/parameters/hv_fastpath_xmm

═══════════════════════════════════════════════════════════════
CONFIGHINT
}

generate_patch_manifest() {
    log_step "패치 매니페스트 생성"
    local manifest="/opt/stealthvm/build/kvm-patch-manifest.txt"
    sudo mkdir -p "$(dirname "$manifest")"
    {
        echo "# StealthVM KVM patch manifest (generated $(date -Iseconds))"
        echo "# KERNEL_VERSION=${KERNEL_VERSION}"
        echo "# STEALTHVM_KERNEL_SRC=${STEALTHVM_KERNEL_SRC}"
        echo
        echo "# Priority (R13 G4 Kconfig+params-def → R12 D1a..D1e):"
        local rel
        for rel in \
            patches/kvm/kconfig-hv-stealth.patch \
            patches/kvm/00-stealthvm-params-def.patch \
            patches/kvm/hv-nested-fastpath-xmm.patch \
            patches/kvm/hv-evmcs-trace-counter.patch \
            patches/kvm/hv-directhypercall-toggle.patch \
            patches/kvm/hv-enlighten-vmentry-mode.patch \
            patches/kvm/hv-amd-nested-enlightened-tlb.patch
        do
            printf '  %s\n' "$rel"
        done
        echo
        echo "# Best-effort (sorted):"
        local p
        for p in "$SCRIPT_DIR/patches/kvm"/*.patch; do
            [[ -e "$p" ]] || continue
            printf '  patches/kvm/%s\n' "$(basename "$p")"
        done
    } | sudo tee "$manifest" >/dev/null
    log_ok "매니페스트: $manifest"
}

main() {
    if [[ "${KVM_PATCH:-false}" != "true" ]]; then
        log_info "KVM 소스 패치 비활성 (stealthvm.conf: KVM_PATCH=true 로 변경)"
        log_info "대부분의 경우 kvm=off + hv_vendor_id + ignore_msrs 로 충분"
        return 0
    fi

    check_prerequisites
    extract_kvm_source

    if [[ "${STEALTHVM_KVM_LEGACY_SED:-0}" == "1" ]]; then
        apply_antidetect_legacy_sed
    else
        apply_r1_r12_patches
    fi

    apply_r5_optional
    generate_patch_manifest

    # Build + install are gated — operator may want to review patch
    # application first. Set STEALTHVM_KVM_BUILD=1 to run the full
    # build/install/depmod chain.
    if [[ "${STEALTHVM_KVM_BUILD:-0}" == "1" ]]; then
        build_kvm_module && install_and_reload
    else
        log_info "STEALTHVM_KVM_BUILD=0 (default) — build/install 생략. STEALTHVM_KVM_BUILD=1 로 실행 시 make + install + depmod 수행"
    fi

    print_config_hint

    log_step "완료"
    log_warn "KVM 모듈 교체 후 반드시 재부팅 또는 modprobe 재장전"
    log_warn "커널 업데이트 시 재빌드 필요"
}

main "$@"
