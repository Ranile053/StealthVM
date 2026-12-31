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
#
#  44개 필수 패치를 priority 순서로 적용한다. 마지막 host-MMIO 패치는
#  기본 비활성이고 HOST_MMIO_EMULATION=true 빌드에서만 설정을 켠다.
#
#    08-kvm-patch.sh                패치하고, STEALTHVM_KVM_BUILD=1 이면 빌드·설치한다
#    08-kvm-patch.sh check [TREE]   트리가 이 번들로 패치되어 그 빌드가 설치되어 있는지 확인만 한다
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
# 17/19/21/23/24/27/28); a tree the operator names is never replaced. When
# neither is set, extract_kvm_source() picks the running kernel's build tree,
# then /usr/src/linux-$KERNEL_VERSION, then a verified kernel.org download.
KERNEL_SRC_OVERRIDE="${STEALTHVM_KERNEL_SRC:-${KVM_SRC_DIR:-}}"
: "${STEALTHVM_KERNEL_SRC:=${KVM_SRC_DIR:-/usr/src/linux-${KERNEL_VERSION}}}"

# The modules one build can produce, and the file next to them that records which
# ones it did (`sha256sum -c` format).
KVM_MODULES=(kvm.ko kvm-intel.ko kvm-amd.ko)
KVM_BUILD_RECORD="stealthvm-kvm.sha256"

# Names the tree that was patched last. lib/kvm-patch.sh looks for this file too.
KVM_PATCH_MANIFEST="/opt/stealthvm/build/kvm-patch-manifest.txt"

# extract_kvm_source sets KVM_SRC_UNPACKED=1 for the tree module 08 unpacked
# itself, whose .config is regenerated for every build. In any other tree
# KVM_CONFIG_RECORD holds the sha256 of the .config module 08 wrote there.
# prepare_kvm_tree sets the LOCALVERSION that makes the release exactly `uname -r`.
KVM_SRC_UNPACKED=0
KVM_CONFIG_RECORD="stealthvm-config.sha256"
KVM_LOCALVERSION=""

# Shared by the forward apply and the reverse "already applied" check, so both
# always match with the same fuzz. No *.orig or *.rej files: a tree that is rolled
# back has to end up exactly as it was.
KVM_PATCH_FLAGS=(-p1 -F3 --silent -r - --no-backup-if-mismatch)

# Rollback state is global because an EXIT trap that runs after an errexit no
# longer sees the locals of the function that failed.
#
# Source tree (snapshot_tree / restore_tree): its root, the files saved under
# $KVM_RUN_BACKUP and the files that did not exist, as paths below that root.
KVM_TREE_ROOT=""
KVM_TREE_SAVED=()
KVM_TREE_NEW=()
#
# Host files (begin_host_swap / rollback_host_swap): the paths covered so far, in
# KVM_HOST_HAD 1 for a path saved in $KVM_HOST_BACKUP and 0 for one that did not
# exist, and whether depmod may have indexed the new modules. KVM_SET holds the
# modules that verify_kvm_set accepted.
KVM_SET=()
KVM_HOST_BACKUP=""
KVM_HOST_FILES=()
declare -A KVM_HOST_HAD=()
KVM_HOST_INDEX_DIRTY=0

# Run function $1 however the script ends, until disarm_rollback. The signals are
# trapped too: bash then waits for the running command, so the rollback never races
# with a patch(1) or install(1) that is still writing.
arm_rollback() {
    # shellcheck disable=SC2064  # $1 is a function name, meant to expand here
    trap "$1 || true" EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
}

disarm_rollback() {
    trap - EXIT HUP INT TERM
}

# SV-031 helper: emit the post `-p1` target paths of a unified-diff patch, one
# per line, skipping /dev/null (new-file add / delete sentinels). Used by
# apply_r1_r12_patches() to snapshot exactly the files the bundle can touch so
# a failed apply can be rolled back. Target = the non-/dev/null side of each
# file pair; the leading `a/`|`b/` component is stripped to match `patch -p1`.
# patch(1) also strips the CRs of a CRLF patch; keeping them here would name
# files that do not exist and leave the snapshot empty.
_kvm_patch_targets() {
    awk '
        { sub(/\r$/, "") }
        /^--- / { a=$2 }
        /^\+\+\+ / {
            b=$2
            t = (b == "/dev/null") ? a : b
            if (t != "/dev/null") { sub(/^[^/]+\//, "", t); print t }
        }
    ' "$1"
}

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

# True if $1 holds the KVM sources themselves. Distro header packages ship
# arch/x86/kvm with only Kconfig/Makefile, so the directory alone is no proof.
has_kvm_source() {
    [[ -f "$1/arch/x86/kvm/x86.c" ]]
}

# Settles STEALTHVM_KERNEL_SRC: the one tree every later stage patches, builds
# and installs from.
extract_kvm_source() {
    log_step "KVM 모듈 소스 추출"
    sudo mkdir -p "$BUILD_DIR"
    sudo chown "$(id -u):$(id -g)" "$BUILD_DIR"
    cd "$BUILD_DIR"

    local build_tree="/lib/modules/${KERNEL_VERSION}/build"
    if [[ -n "$KERNEL_SRC_OVERRIDE" ]]; then
        has_kvm_source "$STEALTHVM_KERNEL_SRC" \
            || die "지정한 트리에 KVM 소스 없음: $STEALTHVM_KERNEL_SRC (arch/x86/kvm/x86.c 부재). STEALTHVM_KERNEL_SRC 또는 KVM_SRC_DIR 를 올바른 경로로 설정"
    elif has_kvm_source "$build_tree"; then
        STEALTHVM_KERNEL_SRC="$(realpath -e -- "$build_tree")"
    elif ! has_kvm_source "$STEALTHVM_KERNEL_SRC"; then
        # 소스가 없으면 커널 소스 다운로드
        local major_ver="${KERNEL_VERSION%%.*}"
        local kern_tar="linux-${KERNEL_VERSION%%-*}.tar.xz"
        # A child of $BUILD_DIR, not $BUILD_DIR itself: the default backup dir
        # lives there too and must stay outside the source tree.
        local src_tree="${BUILD_DIR}/${kern_tar%.tar.xz}"
        if has_kvm_source "$src_tree"; then
            # Rerun: keep the tree with its applied patches and build output.
            # Unpacking over it would revert the patched files but not remove the
            # ones the patches created. The archive it came from is verified
            # again below, and a build replaces its .config (prepare_kvm_tree).
            log_info "기존 소스 트리 재사용: $src_tree"
            [[ -f "${BUILD_DIR}/${kern_tar}" ]] \
                || die "재검증할 원본 아카이브 없음: ${BUILD_DIR}/${kern_tar} — 이 트리를 그대로 쓰려면 STEALTHVM_KERNEL_SRC=$src_tree 로 지정"
        else
            log_info "커널 소스 다운로드 중..."
            wget -q "https://cdn.kernel.org/pub/linux/kernel/v${major_ver}.x/${kern_tar}" -O "${BUILD_DIR}/${kern_tar}" 2>/dev/null || \
                die "커널 소스 다운로드 실패"
        fi
        # SV-062/SV-031: verify the downloaded kernel tarball against a pinned
        # SHA-256 BEFORE unpacking. fail-closed on mismatch; when unpinned the
        # operator must pin it (patches/pinned-sources.sha256 or
        # STEALTHVM_KERNEL_SHA256) or set STEALTHVM_ALLOW_UNVERIFIED_SRC=1.
        local kern_pin
        kern_pin=$(resolve_pinned_sha256 "$kern_tar" STEALTHVM_KERNEL_SHA256)
        verify_source_sha256 "${BUILD_DIR}/${kern_tar}" "$kern_pin" "$kern_tar"
        if ! has_kvm_source "$src_tree"; then
            # Unpack aside and rename, so an interrupted run never leaves a
            # partial tree for the check above to reuse.
            rm -rf "${src_tree}.partial"
            mkdir "${src_tree}.partial"
            tar xf "${BUILD_DIR}/${kern_tar}" -C "${src_tree}.partial" --strip-components=1
            mv -T "${src_tree}.partial" "$src_tree" \
                || die "소스 트리 배치 실패: $src_tree 가 이미 있으나 KVM 소스가 없음 — 확인 후 옮기고 재실행"
        fi
        # AR-32: the tree we just SHA-256-verified must be the one that is
        # patched AND built. The pre-R23 code left STEALTHVM_KERNEL_SRC at the
        # (missing or unverified) default, so the integrity check covered an
        # archive that was never actually used.
        STEALTHVM_KERNEL_SRC="$src_tree"
        KVM_SRC_UNPACKED=1
    fi
    log_ok "  패치·빌드 대상 소스 트리: STEALTHVM_KERNEL_SRC=$STEALTHVM_KERNEL_SRC (AR-32)"

    # KVM 소스 참조용 사본 (패치·빌드 대상 아님). Copy the contents ("/."), not
    # the directory: on a rerun the latter would nest a second kvm/kvm.
    local arch_kvm_dir="$STEALTHVM_KERNEL_SRC/arch/x86/kvm"
    mkdir -p "${BUILD_DIR}/kvm"
    cp -r "$arch_kvm_dir/." "${BUILD_DIR}/kvm/"
    log_ok "KVM 소스 추출 완료 ($arch_kvm_dir → ${BUILD_DIR}/kvm)"
}

# Decide where backups go, refusing a location that overlaps the source tree
# (would snapshot into itself / be clobbered by patching). Creates nothing, so a
# rejected path leaves no directory behind. Sets KVM_BACKUP_PARENT.
resolve_backup_parent() {
    local want="${STEALTHVM_KVM_BACKUP_DIR:-$BUILD_DIR/kvm-src-backup}" src_abs
    src_abs="$(realpath -e -- "$STEALTHVM_KERNEL_SRC")" \
        || die "커널 소스 트리 접근 불가: $STEALTHVM_KERNEL_SRC"
    KVM_BACKUP_PARENT="$(realpath -m -- "$want")" || die "백업 경로 해석 실패: $want"
    if [[ "$KVM_BACKUP_PARENT" == "$src_abs" || "$KVM_BACKUP_PARENT" == "${src_abs%/}"/* \
          || "$src_abs" == "${KVM_BACKUP_PARENT%/}"/* ]]; then
        die "백업 경로가 커널 소스와 중첩됩니다 (backup=$KVM_BACKUP_PARENT, src=$src_abs) — 다른 STEALTHVM_KVM_BACKUP_DIR 지정"
    fi
}

# Create a fresh, empty per-run dir under that parent. Sets KVM_RUN_BACKUP.
make_run_backup_dir() {
    resolve_backup_parent
    mkdir -p "$KVM_BACKUP_PARENT" || die "백업 상위 디렉토리 생성 실패: $KVM_BACKUP_PARENT"
    KVM_RUN_BACKUP="$(mktemp -d "$KVM_BACKUP_PARENT/run-$(date +%Y%m%d-%H%M%S)-XXXXXX")" \
        || die "백업 디렉토리 생성 실패 ($KVM_BACKUP_PARENT 하위)"
    log_info "  per-run backup dir: $KVM_RUN_BACKUP (이전 세대는 보존)"
}

# Save the given files of the source tree in a new per-run backup. To be called
# before the first change: a backup that fails then leaves the tree untouched.
snapshot_tree() {
    local f
    make_run_backup_dir
    KVM_TREE_ROOT="$(realpath -e -- "$STEALTHVM_KERNEL_SRC")" \
        || die "커널 소스 트리 접근 불가: $STEALTHVM_KERNEL_SRC"
    KVM_TREE_SAVED=()
    KVM_TREE_NEW=()
    for f in "$@"; do
        # AR-28: cp -a keeps mode, owner and timestamps for the restore.
        if [[ -f "$KVM_TREE_ROOT/$f" ]] && mkdir -p "$KVM_RUN_BACKUP/${f%/*}" \
            && cp -a "$KVM_TREE_ROOT/$f" "$KVM_RUN_BACKUP/$f"; then
            KVM_TREE_SAVED+=("$f")
        elif [[ ! -e "$KVM_TREE_ROOT/$f" && ! -L "$KVM_TREE_ROOT/$f" ]]; then
            KVM_TREE_NEW+=("$f")
        else
            # Nobody should later take a partial backup for a complete one.
            rm -rf -- "${KVM_RUN_BACKUP:?}"
            die "백업 실패: $KVM_TREE_ROOT/$f — 커널 소스 트리는 변경하지 않음"
        fi
    done
    log_info "  pre-apply backup: ${#KVM_TREE_SAVED[@]} file(s) → $KVM_RUN_BACKUP"
}

# Put the tree back as snapshot_tree found it. Files that did not change are not
# rewritten, so a failing disk cannot damage them.
restore_tree() {
    trap '' HUP INT TERM
    local f failed=0
    log_warn "  fail-closed 롤백 수행 (트리를 적용 전 상태로 복원)"
    for f in "${KVM_TREE_SAVED[@]}"; do
        # olddefconfig can drop a requested option and leave identical bytes
        # with a new mtime. Kbuild uses that mtime to invalidate auto.conf.
        if [[ ! "$KVM_TREE_ROOT/$f" -nt "$KVM_RUN_BACKUP/$f" && ! "$KVM_TREE_ROOT/$f" -ot "$KVM_RUN_BACKUP/$f" ]] \
            && cmp -s "$KVM_RUN_BACKUP/$f" "$KVM_TREE_ROOT/$f"; then
            continue
        fi
        if mkdir -p "$KVM_TREE_ROOT/${f%/*}" \
            && cp -a --remove-destination "$KVM_RUN_BACKUP/$f" "$KVM_TREE_ROOT/$f"; then
            log_info "    restored: $f"
        else
            log_err "    restore FAILED (manual review): $f"
            failed=1
        fi
    done
    for f in "${KVM_TREE_NEW[@]}"; do
        [[ -e "$KVM_TREE_ROOT/$f" || -L "$KVM_TREE_ROOT/$f" ]] || continue
        # ${var:?}: refuse to rm if either expands empty (would otherwise become
        # a top-level path).
        if rm -f -- "${KVM_TREE_ROOT:?}/${f:?}"; then
            log_info "    removed new file: $f"
        else
            log_err "    remove FAILED (manual review): $f"
            failed=1
        fi
    done
    if (( failed )); then
        log_err "커널 소스 롤백 불완전 — 트리가 적용 전 상태와 다를 수 있음. 백업으로 수동 복구 후 재시도: $KVM_RUN_BACKUP"
        return 1
    fi
    log_warn "  커널 소스 롤백 완료 — 적용 전 상태와 같음. 백업: $KVM_RUN_BACKUP"
}

# Print the basename of every patch the tree already has. $1 is a scratch copy
# of the patch targets (consumed); the rest is the series in apply order.
#
# The series is stacked: later patches rewrite lines that earlier ones added. On
# a patched tree a lone `-R` check of an earlier patch therefore fails, while
# the forward check can pass a second time (-F3 drops the whole 3-line context
# of an insert-only hunk) and insert it twice. Unwinding last-to-first tests
# each patch against the state it left behind.
_kvm_applied_patches() {
    local scratch="$1" i
    shift
    local -a series=("$@")
    for (( i = ${#series[@]} - 1; i >= 0; i-- )); do
        # A delete-only patch adds no line to look for, and at -F3 its reverse
        # would match anywhere. Leave it to the forward check.
        grep -qE '^\+([^+]|$)' "${series[i]}" || continue
        if patch -d "$scratch" "${KVM_PATCH_FLAGS[@]}" -R -f --dry-run <"${series[i]}" >/dev/null 2>&1 \
            && patch -d "$scratch" "${KVM_PATCH_FLAGS[@]}" -R -f <"${series[i]}" >/dev/null 2>&1; then
            printf '%s\n' "${series[i]##*/}"
        fi
    done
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
#     4. Every remaining shipped patch, in the explicit dependency order
#        documented in patches/kvm/README.md ("Apply order") and in each
#        patch's own "Apply AFTER"/"Depends on" header. R23 tree-repair
#        replaced the pre-R23 bare alphabetical shell-glob here, which
#        violated those headers and hard-failed hv-crash-ctl.patch and
#        nested-vmx-msr-mask-spr.patch against a pristine Linux 7.3.11 tree
#        (see the long comment on the `priority` array below). The full
#        order lives in that array; this list is applied first, then a
#        trailing glob pass catches any future unlisted patch best-effort.
#
#   SV-031 (fail-closed): a patch that neither applies forward nor is
#   already applied is a GENUINE failure. The bundle now snapshots every
#   file it can touch (the shared header included) before the first change,
#   and on any such failure, or on a signal, restores the snapshot
#   (rolling the tree back to its exact pre-apply state) and dies — rather
#   than the pre-R23 fail-OPEN behaviour that logged+skipped and left a
#   silently half-patched tree reported as success. This mirrors module
#   09's hard-fail contract. (If a Linux 7.3.11 point-release legitimately drifts,
#   that is a real integration break to resolve, not something to paper
#   over with a partial kvm.ko.)
#
#   Patches the tree already has (see _kvm_applied_patches) are reported
#   as "already applied" rather than an error, so the function is
#   idempotent across re-runs (and such a re-run does not trigger rollback).
#
#   With the argument "check" it changes nothing in the tree, and dies unless the
#   tree is a source without StealthVM code plus the patches of this bundle.
# -----------------------------------------------------------------------------
apply_r1_r12_patches() {
    log_step "KVM 패치 적용 (patches/kvm/*.patch → $STEALTHVM_KERNEL_SRC)"

    local kernel_src="$STEALTHVM_KERNEL_SRC"
    [[ -d "$kernel_src/arch/x86/kvm" ]] \
        || die "커널 소스 트리 아님: $kernel_src (arch/x86/kvm 부재). STEALTHVM_KERNEL_SRC 또는 KVM_SRC_DIR 를 올바른 경로로 설정"

    local patch_dir="$SCRIPT_DIR/patches/kvm"
    [[ -d "$patch_dir" ]] || die "patches/kvm 디렉토리 없음: $patch_dir"

    [[ "${1:-}" == check || -w "$kernel_src" ]] \
        || die "커널 소스 트리 쓰기 불가: $kernel_src — plain patch(1) 적용 불가 (쓰기 권한/소유권 확인)"

    # ── SV-011: the shared header ───────────────────────────────────────
    # Four KVM-series patches '#include <linux/stealthvm-params.h>' and
    # arch/x86/kvm/stealthvm_params.c (added by 00-stealthvm-params-def.patch)
    # define the storage declared there, but NO .patch creates the header
    # itself -- it ships in this repo as include/linux/stealthvm-params.h,
    # the designed single source of truth. Without it every including TU
    # fails with "fatal error: linux/stealthvm-params.h: No such file or
    # directory" and kvm.ko never builds. It is installed below, once the
    # tree is backed up.
    local hdr="include/linux/stealthvm-params.h"
    [[ -f "$SCRIPT_DIR/$hdr" ]] \
        || die "리포지토리 헤더 부재: $SCRIPT_DIR/$hdr — kvm.ko 빌드에 필요 (SV-011)"

    # Explicit dependency-ordered series (R23 tree-repair, apply-order fix).
    #
    # The pre-R23 code applied only the Kconfig/params-def + R12 D1 five in an
    # explicit "priority" list and left EVERYTHING ELSE to a bare alphabetical
    # shell-glob best-effort pass. That alphabetical order violated several of
    # the patches' own documented "Apply AFTER" headers (and patches/kvm/
    # README.md's "Apply order" section) and HARD-FAILED two patches against a
    # pristine Linux 7.3.11 tree:
    #   * hv-crash-ctl.patch  -- sorts before hv-persona-full.patch ('c'<'p'),
    #     but hunk #2 rewrites the HV_X64_MSR_CRASH_CTL block that
    #     hv-persona-full.patch *adds*; with persona-full not yet applied the
    #     hunk had no context to anchor on -> reject.
    #   * nested-vmx-msr-mask-spr.patch -- sorts before its own base
    #     nested-vmx-msr-mask.patch (the '-spr' suffix collates before '.patch'
    #     because '-' < '.'), so the SPR table extension landed before the
    #     base table it extends existed -> reject.
    # Both were verified reproduced/fixed by applying `patch -p1 -F3` against
    # reduced copies of pristine Linux 7.3.11 arch/x86/kvm.
    #
    # The full series below is the dependency-respecting order derived from the
    # README "Apply order" line plus every patch's "Apply AFTER"/"Depends on"
    # header. Applying it as the priority list (the existing priority-pass loop
    # already does dry-run + forward + idempotent detection, in order) honours
    # those constraints. The trailing best-effort glob pass is retained ONLY as
    # a catch-all for any *future* patch dropped into patches/kvm/ that is not
    # listed here; every shipped patch is listed, so that pass is now a no-op
    # on the current tree. Behaviour is otherwise unchanged (same patches, same
    # per-feature default-off gating; only the apply sequence is corrected).
    local -a priority=(
        patches/kvm/kconfig-hv-stealth.patch
        patches/kvm/00-stealthvm-params-def.patch
        patches/kvm/hv-nested-fastpath-xmm.patch
        patches/kvm/hv-evmcs-trace-counter.patch
        patches/kvm/hv-directhypercall-toggle.patch
        patches/kvm/hv-enlighten-vmentry-mode.patch
        patches/kvm/hv-amd-nested-enlightened-tlb.patch
        patches/kvm/mtrr-shaping.patch
        patches/kvm/smm-latency.patch
        patches/kvm/pmu-lbr.patch
        patches/kvm/hv-msr-shape.patch
        patches/kvm/rdtsc-flatten.patch
        patches/kvm/tsc-deadline-latency.patch
        patches/kvm/hv-persona-full.patch
        patches/kvm/hv-reference-tsc.patch
        patches/kvm/hv-cpuid-40000005-6.patch
        patches/kvm/hv-crash-ctl.patch
        patches/kvm/hv-stimer-defaults.patch
        patches/kvm/hv-synic-simp-siefp.patch
        patches/kvm/preempt-timer-latency.patch
        patches/kvm/stealthvm-uuid-ioctl.patch
        patches/kvm/msr-gp-shaping.patch
        patches/kvm/amd-rapl.patch
        patches/kvm/amd-cppc.patch
        patches/kvm/amd-microcode-version.patch
        patches/kvm/amd-cpuid-persona.patch
        patches/kvm/amd-msr-corpus.patch
        patches/kvm/anchor-migration.patch
        patches/kvm/fastpath-preempt-timer.patch
        patches/kvm/nested-vmx-msr-mask.patch
        patches/kvm/nested-vmx-msr-mask-spr.patch
        patches/kvm/nested-vmx-preempt-disable.patch
        patches/kvm/perf-msrs-gp-shaping.patch
        patches/kvm/sidechan-msrs.patch
        patches/kvm/tsx-ctrl-write-shadow.patch
        patches/kvm/mcu-opt-ctrl-shadow.patch
        patches/kvm/cpuid-timing-passthrough.patch
        patches/kvm/feature-control-init.patch
        patches/kvm/invd-wbinvd-fidelity.patch
        patches/kvm/vmcall-fallback-ud.patch
        patches/kvm/svm-msr-fidelity.patch
        patches/kvm/intel-debugctl-fidelity.patch
        patches/kvm/7.3.11-kvm-port-fixes.patch
        patches/kvm/host-mmio-read-emulation.patch
    )

    local -a applied=() already=() skipped=() missing=()
    local rel p base

    # ── SV-031: fail-closed apply with a recoverable pre-apply backup ──────
    # patch(1) edits $kernel_src IN PLACE. The pre-R23 loop logged+skipped on
    # failure (fail-OPEN) and never died, so a genuine reject left a silently
    # half-patched tree that still reported success and later (STEALTHVM_KVM_BUILD=1)
    # built a partially-hardened kvm.ko. Everything this function can touch is
    # saved first: the unique target paths (post -p1) of every shipped patch, a
    # superset of both apply passes below, plus the shared header.
    #
    # AR-02 / AR-28: the backup goes to a new directory for each run. The
    # configured STEALTHVM_KVM_BACKUP_DIR is only its parent and is never deleted,
    # so earlier generations survive.
    local -a targets=("$hdr")
    local -A seen_target=(["$hdr"]=1)
    local pf t
    for pf in "$SCRIPT_DIR/patches/kvm"/*.patch; do
        [[ -e "$pf" ]] || continue
        while IFS= read -r t; do
            [[ -n "$t" ]] || continue
            [[ -n "${seen_target[$t]:-}" ]] && continue
            seen_target["$t"]=1
            targets+=("$t")
        done < <(_kvm_patch_targets "$pf")
    done
    snapshot_tree "${targets[@]}"

    # Set of priority basenames, so the best-effort pass can skip them without
    # double-applying.
    local -A priority_set=()
    for rel in "${priority[@]}"; do
        priority_set["$(basename "$rel")"]=1
    done

    # Which patches does the tree already have? Probe the whole series in apply
    # order (both passes below) on a scratch copy of the snapshot.
    local -a series=()
    local -A in_tree=()
    local scratch
    for rel in "${priority[@]}"; do
        if [[ -e "$SCRIPT_DIR/$rel" ]]; then series+=("$SCRIPT_DIR/$rel"); fi
    done
    for p in "$SCRIPT_DIR/patches/kvm"/*.patch; do
        if [[ -e "$p" && -z "${priority_set[${p##*/}]:-}" ]]; then series+=("$p"); fi
    done
    scratch="$(mktemp -d "$KVM_BACKUP_PARENT/.probe-XXXXXX")" && cp -r "$KVM_RUN_BACKUP/." "$scratch/" \
        || die "적용 여부 판정용 사본 생성 실패 ($KVM_BACKUP_PARENT 하위) — 커널 소스 트리는 변경하지 않음"
    while IFS= read -r base; do
        in_tree["$base"]=1
    done < <(_kvm_applied_patches "$scratch" "${series[@]}")
    [[ "${1:-}" == check ]] || rm -rf "$scratch"

    # pmu-lbr.patch was extended in place (fixed counter 3). On a tree that has an
    # earlier revision the probe above does not find it, and the forward check
    # below does not refuse it either: at -F3 insert-only hunks need no context, so
    # all of them would go in a second time and the build fail on redefinitions.
    if [[ -z "${in_tree[pmu-lbr.patch]:-}" ]] \
        && grep -qs 'stealthvm_pmu_version' "$kernel_src/arch/x86/kvm/x86.c"; then
        die "이전 버전의 pmu-lbr.patch 가 적용된 트리라 덧적용할 수 없음 — 원본 커널 소스를 다시 풀고 재실행: $kernel_src"
    fi

    if [[ "${1:-}" == check ]]; then
        local redo="원본 커널 소스부터 모듈 08 을 다시 실행해야 함 (08 이 받아 온 트리이면 이 폴더를 옮긴 뒤): $kernel_src"
        for rel in "${priority[@]}"; do
            if [[ ! -e "$SCRIPT_DIR/$rel" ]]; then missing+=("${rel##*/}(번들에 없음)"); fi
        done
        for p in "${series[@]}"; do
            if [[ -z "${in_tree[${p##*/}]:-}" ]]; then missing+=("${p##*/}"); fi
        done
        if ! cmp -s "$SCRIPT_DIR/$hdr" "$kernel_src/$hdr"; then missing+=("${hdr##*/}"); fi
        (( ${#missing[@]} == 0 )) \
            || die "이 번들의 패치 그대로 적용된 트리가 아님 (확인되지 않은 항목 ${#missing[@]}개: ${missing[*]}) — $redo"
        # $scratch is now the source before the series. StealthVM code in it is from a
        # patch, or from a revision of a patch, that this bundle does not have.
        [[ -z "$(grep -rli --exclude="${hdr##*/}" stealthvm "$scratch" 2>&1)" ]] \
            || die "이 번들에 없는 StealthVM 코드가 남아 있는 트리임 — $redo"
        # At -F3 the reverse check also finds lines that this bundle puts at another
        # place. Applying the series to that source again has to give the same tree.
        for p in "${series[@]}"; do
            patch -d "$scratch" "${KVM_PATCH_FLAGS[@]}" -N <"$p" >/dev/null 2>&1 || break
        done
        diff -r "$KVM_RUN_BACKUP" "$scratch" >/dev/null \
            || die "이 번들의 패치를 적용한 결과와 다른 트리임 — $redo"
        return 0
    fi

    # The first change to the tree. From here on every way out restores it.
    arm_rollback restore_tree

    if cmp -s "$SCRIPT_DIR/$hdr" "$kernel_src/$hdr"; then
        log_info "  header already current: $hdr"
    else
        # The patches below write into $kernel_src with plain patch(1) (no sudo),
        # so the tree is user-writable and a plain install(1) is consistent.
        install -D -m 0644 "$SCRIPT_DIR/$hdr" "$kernel_src/$hdr" \
            || die "헤더 설치 실패: $kernel_src/$hdr (경로/권한 확인). kvm.ko 는 <linux/stealthvm-params.h> 를 요구함 (SV-011)"
        log_ok "  header installed: $hdr"
    fi

    pushd "$kernel_src" >/dev/null

    # ── priority pass: full required series in dependency order ──────
    for rel in "${priority[@]}"; do
        p="$SCRIPT_DIR/$rel"
        base="$(basename "$p")"
        if [[ ! -e "$p" ]]; then
            # AR-29: a required (priority) patch that is absent is a GENUINE
            # failure — the shipped bundle is incomplete, so record it and
            # fail-closed below rather than silently continuing and later
            # reporting success with a partially-hardened kvm.ko.
            log_err "  priority MISSING (required): $rel"
            missing+=("$base")
            continue
        fi
        if [[ -n "${in_tree[$base]:-}" ]]; then
            already+=("$base")
            log_info "  already applied (priority): $base"
        elif patch "${KVM_PATCH_FLAGS[@]}" -N --dry-run <"$p" >/dev/null 2>&1; then
            if patch "${KVM_PATCH_FLAGS[@]}" -N <"$p" >/dev/null 2>&1; then
                applied+=("$base")
                log_ok "  applied (priority): $base"
            else
                skipped+=("$base")
                log_warn "  apply failed (priority, dry-run passed): $base"
            fi
        else
            skipped+=("$base")
            log_warn "  priority skip (dry-run failed, manual review): $base"
        fi
    done

    # ── catch-all pass: any *future* patch not in the ordered list above.
    #    After R23 every shipped patch is listed in `priority`, so this loop
    #    is a no-op on the current tree; it exists only so a newly-dropped-in
    #    patches/kvm/*.patch still gets applied (best-effort, sorted glob)
    #    without a module edit. ──
    for p in "$SCRIPT_DIR/patches/kvm"/*.patch; do
        [[ -e "$p" ]] || continue
        base="$(basename "$p")"
        [[ -n "${priority_set[$base]:-}" ]] && continue
        if [[ -n "${in_tree[$base]:-}" ]]; then
            already+=("$base")
            log_info "  already applied: $base"
        elif patch "${KVM_PATCH_FLAGS[@]}" -N --dry-run <"$p" >/dev/null 2>&1; then
            if patch "${KVM_PATCH_FLAGS[@]}" -N <"$p" >/dev/null 2>&1; then
                applied+=("$base")
                log_ok "  applied: $base"
            else
                skipped+=("$base")
                log_warn "  apply failed (dry-run passed): $base"
            fi
        else
            skipped+=("$base")
            log_warn "  skip (dry-run failed, manual review): $base"
        fi
    done

    popd >/dev/null

    # ── SV-031: fail CLOSED on any genuine apply failure ──────────────────
    # A non-empty `skipped` means at least one patch neither applied forward
    # nor was already applied (a real reject / partial apply). Mirror module
    # 09's hard-fail contract: die, which rolls back to the pre-apply snapshot,
    # instead of leaving a silently half-patched tree reported as success.
    # AR-29: a missing required patch OR a genuine reject both fail-closed.
    if (( ${#skipped[@]} > 0 || ${#missing[@]} > 0 )); then
        local s
        if (( ${#missing[@]} > 0 )); then
            log_err "KVM 필수 패치 ${#missing[@]}개 누락 (번들 불완전):"
            for s in "${missing[@]}"; do log_err "    - $s"; done
        fi
        if (( ${#skipped[@]} > 0 )); then
            log_warn "KVM 패치 ${#skipped[@]}개 적용 실패:"
            for s in "${skipped[@]}"; do log_warn "    - $s"; done
        fi
        die "KVM 패치 적용 실패 (fail-closed) — 위 패치를 수동 검토하세요. 트리는 적용 전 상태로 되돌립니다."
    fi
    disarm_rollback

    log_ok "KVM 패치 요약: applied=${#applied[@]}, already=${#already[@]}, skipped=0, missing=0 (fail-closed OK)"
    log_info "  pre-apply backup retained (복구용): $KVM_RUN_BACKUP"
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
    log_step "레거시 sed 기반 안티디텍트 edit (STEALTHVM_KVM_LEGACY_SED=1 → $STEALTHVM_KERNEL_SRC)"
    local kvm_dir="$STEALTHVM_KERNEL_SRC/arch/x86/kvm"
    [[ -w "$kvm_dir" ]] \
        || die "KVM 소스 쓰기 불가: $kvm_dir — sed -i 적용 불가 (쓰기 권한/소유권 확인)"

    # The edits go into the tree that gets built, so keep the originals, and put
    # them back if a later edit fails.
    snapshot_tree arch/x86/kvm/cpuid.c arch/x86/kvm/x86.c
    arm_rollback restore_tree

    log_info "패치 1: Hyper-V MaxLeaf 제한"
    if [[ -f "$kvm_dir/cpuid.c" ]]; then
        sed -i 's/entry->eax = HYPERV_CPUID_MAX/entry->eax = HYPERV_CPUID_INTERFACE/' "$kvm_dir/cpuid.c" \
            || die "sed 실패: $kvm_dir/cpuid.c"
        log_ok "  CPUID MaxLeaf 제한 적용"
    fi

    log_info "패치 2: KVM PV MSR 접근 차단"
    if [[ -f "$kvm_dir/x86.c" ]]; then
        sed -i '/kvm_pv_enforce_cpuid/s/= false/= true/' "$kvm_dir/x86.c" \
            || die "sed 실패: $kvm_dir/x86.c"
        log_ok "  KVM PV MSR 차단 적용"
    fi

    log_info "패치 3: steal time 비활성"
    if [[ -f "$kvm_dir/x86.c" ]]; then
        if grep -q 'vcpu->arch\.st\.steal\.steal[[:space:]]*=' "$kvm_dir/x86.c"; then
            sed -i 's|\(vcpu->arch\.st\.steal\.steal\s*=\s*\)[^;]*;|\10;|' "$kvm_dir/x86.c" \
                || die "sed 실패: $kvm_dir/x86.c"
            log_ok "  steal time 비활성 적용"
        else
            log_warn "  x86.c 에 steal.steal anchor 없음 — 커널 버전 확인"
        fi
    fi
    disarm_rollback
    log_info "  수정 전 원본 (복구용): $KVM_RUN_BACKUP"
}

# -----------------------------------------------------------------------------
# Build configuration
#
#   A tree unpacked from kernel.org has no .config, generated headers or
#   Module.symvers, so "make M=arch/x86/kvm" stops at include/config/auto.conf,
#   and a bare "make olddefconfig" there starts from a generic defconfig.
#   prepare_kvm_tree() takes all of it from the running kernel instead and
#   refuses to build when it cannot.
# -----------------------------------------------------------------------------

# Write the running kernel's config to $1: the first of /proc/config.gz, the
# build tree's .config and /boot/config-<release> that is a config of this kernel
# version. Returns 1 if there is none.
write_running_config() {
    local out="$1" tree="/lib/modules/${KERNEL_VERSION}/build"
    local base="${KERNEL_VERSION%%[!0-9.]*}" src
    local -a sources=(/proc/config.gz)
    # The build tree's .config only if that tree was built as this very release.
    if [[ "$(cat "$tree/include/config/kernel.release" 2>/dev/null)" == "$KERNEL_VERSION" ]]; then
        sources+=("$tree/.config")
    fi
    sources+=("/boot/config-${KERNEL_VERSION}")
    for src in "${sources[@]}"; do
        [[ -r "$src" ]] || continue
        # -f passes a plain file through unchanged.
        if gzip -cdf -- "$src" >"$out" 2>/dev/null \
            && grep -qE "^# Linux/x86[^ ]* ${base//./\\.}([^0-9.]|\$)" "$out" \
            && grep -qx 'CONFIG_MODULES=y' "$out"; then
            log_info "  실행 커널 설정: $src"
            return 0
        fi
        log_warn "  건너뜀 — 커널 $base 의 설정이 아니거나 읽을 수 없음: $src"
    done
    rm -f -- "$out"
    return 1
}

# True if $1/.config is the one module 08 wrote: its record matches, or is still
# empty because the write did not finish.
module_wrote_config() {
    [[ -f "$1/$KVM_CONFIG_RECORD" ]] || return 1
    [[ -s "$1/$KVM_CONFIG_RECORD" ]] || return 0
    ( cd "$1" && sha256sum --status -c -- "$KVM_CONFIG_RECORD" ) 2>/dev/null
}

# Make $STEALTHVM_KERNEL_SRC ready for "make M=arch/x86/kvm" for the running
# kernel: .config with the StealthVM gate on, Module.symvers, modules_prepare.
# Sets KVM_LOCALVERSION. Every failure dies; nothing here touches the host.
prepare_kvm_tree() {
    local src="$STEALTHVM_KERNEL_SRC" gate=KVM_HYPERV_STEALTH has_gate=0 seeded=0 kept="" sym line release
    local build="/lib/modules/${KERNEL_VERSION}/build"
    local symvers="$build/Module.symvers"
    local running="$BUILD_DIR/running-kernel.config"
    local -a edits=() keep=(DEBUG_INFO_BTF_MODULES)   # struct module: a mismatch cannot load
    local host_mmio="${HOST_MMIO_EMULATION:-false}"

    log_info "빌드 트리 준비 (실행 커널 $KERNEL_VERSION 기준): $src"
    if grep -qsx "config $gate" "$src/arch/x86/kvm/Kconfig"; then
        has_gate=1
    elif [[ "${STEALTHVM_KVM_LEGACY_SED:-0}" != "1" ]]; then
        die "패치한 트리에 Kconfig $gate 가 없음: $src/arch/x86/kvm/Kconfig (patches/kvm/kconfig-hv-stealth.patch 확인)"
    fi
    [[ -s "$symvers" ]] || die "Module.symvers 없음: $symvers — 실행 커널의 linux-headers 를 설치하고 재실행"

    # Other modules (DKMS) are built against the running kernel's own build tree:
    # check that it is ready, never reconfigure it.
    if [[ "$src" -ef "$build" ]]; then
        [[ "$(cat "$src/include/config/kernel.release" 2>/dev/null)" == "$KERNEL_VERSION" ]] \
            && grep -qsx 'CONFIG_KVM=m' "$src/include/config/auto.conf" \
            && { (( ! has_gate )) || grep -qsx "CONFIG_$gate=y" "$src/include/config/auto.conf"; } \
            || die "실행 커널의 빌드 트리는 설정을 바꾸지 않음 (DKMS 등이 함께 씀): $src — CONFIG_KVM=m·CONFIG_$gate=y 로 준비돼 있지 않음. 소스를 복사해 STEALTHVM_KERNEL_SRC 로 지정"
        if [[ "$host_mmio" == true ]]; then
            grep -qsx 'CONFIG_KVM_VFIO_MMIO_EMU=y' "$src/include/config/auto.conf" \
                || die "HOST_MMIO_EMULATION=true 이지만 실행 커널 빌드 트리의 auto.conf 에 CONFIG_KVM_VFIO_MMIO_EMU=y 없음: $src — 소스를 복사해 STEALTHVM_KERNEL_SRC 로 지정"
        else
            ! grep -qsx 'CONFIG_KVM_VFIO_MMIO_EMU=y' "$src/include/config/auto.conf" \
                || die "HOST_MMIO_EMULATION=false 이지만 실행 커널 빌드 트리에 CONFIG_KVM_VFIO_MMIO_EMU=y 활성: $src"
        fi
        KVM_LOCALVERSION=""
        return 0
    fi

    write_running_config "$running" \
        || die "실행 커널 $KERNEL_VERSION 의 설정이 없음 (/proc/config.gz, $build/.config, /boot/config-$KERNEL_VERSION) — 실행 커널의 linux-headers 를 설치하고 재실행. 범용 defconfig 로는 빌드하지 않음"
    grep -qx 'CONFIG_KVM=m' "$running" \
        || die "실행 커널의 KVM 이 모듈(CONFIG_KVM=m)이 아님 — 교체할 kvm.ko 가 없음"

    # Seed .config from the running kernel unless it is the operator's own. The
    # tree module 08 unpacked is always seeded: what is left in it may be of
    # another kernel or a generic defconfig.
    if (( KVM_SRC_UNPACKED )) || [[ ! -f "$src/.config" ]] || module_wrote_config "$src"; then
        seeded=1
        : >"$src/$KVM_CONFIG_RECORD" || die "설정 기록 작성 실패: $src/$KVM_CONFIG_RECORD"
        cp -- "$running" "$src/.config" || die ".config 생성 실패: $src/.config"
        # No C code depends on Rust, so no Rust toolchain is needed; and a git
        # suffix of the tree must not reach vermagic.
        edits=(--disable RUST --disable LOCALVERSION_AUTO)
        keep+=(KVM_X86 KVM_INTEL KVM_AMD KVM_IOAPIC KVM_HYPERV KVM_SMM KVM_XEN KVM_AMD_SEV KVM_INTEL_TDX)
        log_info "  .config: 실행 커널 설정에서 생성"
    else
        kept=" (트리의 .config 를 그대로 씀 — 지우면 실행 커널 설정에서 다시 만듦)"
        log_info "  .config: 트리의 기존 설정 유지"
    fi
    if (( has_gate )); then edits+=(--enable KVM_HYPERV --enable "$gate"); fi
    if [[ "$host_mmio" == true ]]; then edits+=(--enable KVM_VFIO_MMIO_EMU); fi
    if (( ${#edits[@]} )); then
        ( cd "$src" && ./scripts/config --file .config "${edits[@]}" ) || die "scripts/config 실패: $src"
    fi
    ( cd "$src" && make -s olddefconfig ) || die "make olddefconfig 실패: $src"
    if (( seeded )); then
        ( cd "$src" && sha256sum -- .config >"$KVM_CONFIG_RECORD" ) \
            || die "설정 기록 작성 실패: $src/$KVM_CONFIG_RECORD"
    fi

    grep -qx 'CONFIG_KVM=m' "$src/.config" || die "빌드 설정의 CONFIG_KVM 이 =m 이 아님: $src/.config$kept"
    if [[ "$host_mmio" == true ]]; then
        grep -qx 'CONFIG_KVM_VFIO_MMIO_EMU=y' "$src/.config" \
            || die "CONFIG_KVM_VFIO_MMIO_EMU 가 켜지지 않음 (KVM_MMIO/KVM 의존성 확인) — 게이트 없이는 빌드하지 않음: $src/.config$kept"
    elif grep -qsx 'CONFIG_KVM_VFIO_MMIO_EMU=y' "$src/.config"; then
        die "HOST_MMIO_EMULATION=false 이지만 CONFIG_KVM_VFIO_MMIO_EMU=y 가 활성: $src/.config — 비활성화 후 다시 실행"
    fi
    if (( has_gate )) && ! grep -qx "CONFIG_$gate=y" "$src/.config"; then
        die "CONFIG_$gate 가 켜지지 않음 (KVM_HYPERV 와 KVM_INTEL/KVM_AMD 필요) — 게이트 없이는 빌드하지 않음: $src/.config$kept"
    fi
    for sym in "${keep[@]}"; do
        line="$(grep -x "CONFIG_${sym}=[ym]" "$running")" || continue
        grep -qx "$line" "$src/.config" \
            || die "실행 커널의 $line 이 빌드 설정에서 빠짐: $src/.config$kept (비교: $running; DEBUG_INFO_BTF_MODULES 는 pahole 필요)"
    done

    # modpost resolves the symbols of the kernel that will load the modules.
    if [[ ! "$symvers" -ef "$src/Module.symvers" ]]; then
        cp -- "$symvers" "$src/Module.symvers" || die "Module.symvers 복사 실패: $src"
    fi

    # An M= build takes vermagic from the headers modules_prepare generates, so
    # LOCALVERSION must be right here. Arch and other distro kernels add a suffix
    # (7.3.11 + -arch1-2); kernelrelease needs include/config/auto.conf first.
    ( cd "$src" && make -s syncconfig ) || die "make syncconfig 실패: $src"
    if [[ "$host_mmio" == true ]]; then
        grep -qx 'CONFIG_KVM_VFIO_MMIO_EMU=y' "$src/include/config/auto.conf" \
            && grep -qx '#define CONFIG_KVM_VFIO_MMIO_EMU 1' "$src/include/generated/autoconf.h" \
            || die "CONFIG_KVM_VFIO_MMIO_EMU=y 가 생성된 빌드 설정에 반영되지 않음: $src"
    fi
    release="$(cd "$src" && make -s LOCALVERSION= kernelrelease)" || die "make kernelrelease 실패: $src"
    # Only a suffix may be missing: "7.3.1" is a prefix of 7.3.11, not its source.
    [[ "$KERNEL_VERSION" == "$release" || "$KERNEL_VERSION" == "$release"[-+]* ]] \
        || die "빌드 트리의 릴리스(${release:-확인 불가})가 실행 커널 $KERNEL_VERSION 과 다름 (vermagic 불일치) — 소스 버전 확인: $src"
    KVM_LOCALVERSION="${KERNEL_VERSION#"$release"}"
    ( cd "$src" && make -j"$(nproc)" LOCALVERSION="$KVM_LOCALVERSION" modules_prepare ) \
        || die "make modules_prepare 실패: $src"
    release="$(cat "$src/include/config/kernel.release")" || release=""
    [[ "$release" == "$KERNEL_VERSION" ]] \
        || die "빌드 트리의 릴리스(${release:-확인 불가})가 실행 커널 $KERNEL_VERSION 과 다름 (vermagic 불일치) — 소스 버전 확인: $src"
}

build_kvm_module() {
    log_step "KVM 모듈 빌드"

    local kernel_src="$STEALTHVM_KERNEL_SRC" ko
    local obj="$kernel_src/arch/x86/kvm"
    local -a built=()
    [[ -d "$obj" ]] || die "bad STEALTHVM_KERNEL_SRC: $kernel_src"

    # make does not delete the module of a vendor that .config no longer selects.
    # Remove them all first: what is there afterwards is from this build.
    ( cd "$obj" && rm -f -- "${KVM_MODULES[@]}" "$KVM_BUILD_RECORD" ) \
        || die "이전 빌드의 모듈 제거 실패: $obj"

    # A signal need not wait for a long make: the rollback of the host files leaves
    # this tree alone. install_and_reload arms the signals again.
    trap - HUP INT TERM

    prepare_kvm_tree   # first: a tree it refuses keeps its objects
    # An M= build does not recompile when only .config changes: it looks for the
    # include/config/ dependencies from arch/x86/kvm. So no object or generated
    # *.s may stay. "make M=arch/x86/kvm clean" would leave those of virt/kvm.
    ( cd "$kernel_src" && find arch/x86/kvm virt/kvm \( -name '*.o' -o -name '*.s' \) -type f -delete ) \
        || die "이전 빌드의 오브젝트 제거 실패: $kernel_src"

    log_info "빌드: make -C $kernel_src -j$(nproc) LOCALVERSION=$KVM_LOCALVERSION M=arch/x86/kvm modules"
    if ( cd "$kernel_src" && make -j"$(nproc)" LOCALVERSION="$KVM_LOCALVERSION" M=arch/x86/kvm modules ); then
        log_ok "KVM 모듈 빌드 성공"
    else
        log_warn "KVM 모듈 빌드 실패 — 위에서 처음 난 make 오류를 확인"
        log_warn "해결한 뒤 STEALTHVM_KVM_BUILD=1 로 모듈 08 을 다시 실행 (설정 준비부터 다시 함)"
        return 1
    fi

    for ko in "${KVM_MODULES[@]}"; do
        if [[ -f "$obj/$ko" ]]; then built+=("$ko"); fi
    done
    if [[ "${built[0]:-}" != kvm.ko ]]; then
        log_err "make 는 성공했지만 kvm.ko 가 없음 — .config 의 CONFIG_KVM=m 확인 ($kernel_src)"
        return 1
    fi
    if ! ( cd "$obj" && { echo "# release=$KERNEL_VERSION" \
            && sha256sum -- "${built[@]}"; } >"$KVM_BUILD_RECORD" ); then
        log_err "빌드 기록 작성 실패: $obj/$KVM_BUILD_RECORD"
        return 1
    fi
    log_info "  이번 빌드의 모듈: ${built[*]} (기록: $obj/$KVM_BUILD_RECORD)"
}

# -----------------------------------------------------------------------------
# Host swap
#
#   kvm.ko, the vendor modules, their depmod index and the five modprobe.d
#   fragments below only fit together as one generation. A run replaces them as a
#   unit: between begin_host_swap and commit_host_swap every way out, a signal
#   included, puts back what was there before. Only SIGKILL or a power cut can
#   leave a mix; the backup directory is logged up front for that case.
# -----------------------------------------------------------------------------

# Save $1 for the rollback. "Did not exist" has to be proven, not assumed from a
# failed lookup: the rollback deletes such a file.
save_host_file() {
    local f="$1" had
    if sudo test -e "$f" || sudo test -L "$f"; then
        sudo cp -a -- "$f" "$KVM_HOST_BACKUP/${f##*/}" \
            || die "백업 실패: $f → $KVM_HOST_BACKUP"
        had=1
    elif sudo test ! -e "$f"; then
        had=0
    else
        die "파일 상태 확인 실패: $f"
    fi
    KVM_HOST_HAD["$f"]=$had
    KVM_HOST_FILES+=("$f")
}

restore_host_file() {
    local f="$1" saved="$KVM_HOST_BACKUP/${1##*/}"
    if [[ "${KVM_HOST_HAD["$f"]}" == 0 ]]; then
        sudo rm -f -- "$f"
    elif ! sudo cmp -s -- "$saved" "$f"; then
        sudo cp -a --remove-destination -- "$saved" "$f"
    fi
}

begin_host_swap() {
    local f
    resolve_backup_parent
    sudo mkdir -p -- "$KVM_BACKUP_PARENT" || die "백업 상위 경로 생성 실패: $KVM_BACKUP_PARENT"
    KVM_HOST_BACKUP="$(sudo mktemp -d "$KVM_BACKUP_PARENT/host-$(date +%Y%m%d-%H%M%S)-XXXXXX")" \
        || die "호스트 백업 경로 생성 실패: $KVM_BACKUP_PARENT"
    KVM_HOST_FILES=()
    KVM_HOST_HAD=()
    KVM_HOST_INDEX_DIRTY=0
    for f in "$CPUID16_MODPROBE_CONF" "$VMCALL_UD_MODPROBE_CONF" "$SVM_MSR_FIDELITY_MODPROBE_CONF" \
             "$FEATCTL_MODPROBE_CONF" "$INTEL_DEBUGCTL_MODPROBE_CONF"; do
        save_host_file "$f"
    done
    log_info "  교체 전 modprobe 설정·모듈 백업: $KVM_HOST_BACKUP (강제 종료나 정전 시 여기서 수동 복구)"
    arm_rollback rollback_host_swap
}

rollback_host_swap() {
    trap '' HUP INT TERM
    local f modules_failed=0 confs_failed=0
    log_err "KVM 교체 중단 — 모듈, depmod 색인, modprobe 설정 롤백 시작"
    for f in "${KVM_HOST_FILES[@]}"; do
        restore_host_file "$f" && continue
        log_err "  복원 실패: $f"
        if [[ "$f" == *.ko ]]; then modules_failed=1; else confs_failed=1; fi
    done
    # Never publish a fresh index over a known mixed generation.
    if (( KVM_HOST_INDEX_DIRTY && ! modules_failed )) && ! sudo depmod -a "$KERNEL_VERSION"; then
        log_err "  depmod 재시도 실패: $KERNEL_VERSION"
        modules_failed=1
    fi
    # Two results: old modules do not imply that the old load options are back.
    if (( modules_failed )); then
        log_err "KVM 모듈·색인 롤백 불완전 — 모듈과 색인 수동 확인 필요"
    else
        log_warn "KVM 모듈·색인 롤백 완료 — 교체 전과 같음"
    fi
    if (( confs_failed )); then
        log_err "modprobe 설정 롤백 불완전 — 위 파일 수동 확인 필요"
    else
        log_warn "modprobe 설정 롤백 완료 — 교체 전과 같음"
    fi
    log_warn "  백업: $KVM_HOST_BACKUP"
}

commit_host_swap() {
    disarm_rollback
    log_info "  교체 전 모듈·modprobe 설정 백업 (복구용): $KVM_HOST_BACKUP"
}

# Check that the tree holds one complete build for this kernel and this CPU, and
# set KVM_SET to its modules. The patches change structs that kvm.ko shares with
# the vendor modules, so a vendor module from another build may load and then
# corrupt memory. Anything missing, left over or unproven is refused.
verify_kvm_set() {
    local obj="$STEALTHVM_KERNEL_SRC/arch/x86/kvm" vendor ko vm
    local record="$obj/$KVM_BUILD_RECORD"
    local -a listed=()

    [[ -r "$record" ]] \
        || die "빌드 기록 없음: $record — 같은 빌드의 모듈인지 확인할 수 없어 설치 거부 (AR-31)"
    grep -qxF -- "# release=$KERNEL_VERSION" "$record" \
        || die "빌드 기록이 실행 커널 $KERNEL_VERSION 용이 아님: $record — 설치 거부 (AR-31)"
    mapfile -t listed < <(sed -n 's/^[0-9a-f]\{64\} [ *]//p' "$record")

    KVM_SET=()
    for ko in "${KVM_MODULES[@]}"; do
        if [[ " ${listed[*]} " == *" $ko "* ]]; then
            KVM_SET+=("$ko")
        elif [[ -e "$obj/$ko" ]]; then
            die "이번 빌드의 것이 아닌 모듈이 있음: $obj/$ko — 설치 거부 (AR-31)"
        fi
    done

    # detect_cpu dies on a vendor it does not know; the subshell keeps that local.
    vendor="$(detect_cpu >/dev/null 2>&1 && printf '%s' "$CPU_TYPE")" \
        || die "CPU 벤더 확인 실패 — 필요한 KVM 모듈을 정할 수 없어 설치 거부 (AR-31)"
    for ko in kvm.ko "kvm-${vendor}.ko"; do
        [[ " ${KVM_SET[*]} " == *" $ko "* ]] \
            || die "이 호스트에 필요한 $ko 가 이번 빌드에 없음 (빌드된 모듈: ${KVM_SET[*]:-없음}) — .config 의 CONFIG_KVM / CONFIG_KVM_INTEL / CONFIG_KVM_AMD 확인. 설치 거부 (AR-31)"
    done

    ( cd "$obj" && sha256sum -c --strict --status "$KVM_BUILD_RECORD" ) \
        || die "모듈이 빌드 기록과 다르거나 없음: $obj — 설치 거부 (AR-31)"

    # A module of another tree or version is rejected at load and would shadow the
    # distro module.
    for ko in "${KVM_SET[@]}"; do
        vm="$(sudo modinfo -F vermagic "$obj/$ko" 2>/dev/null | awk '{print $1}')" || vm=""
        [[ "$vm" == "$KERNEL_VERSION" ]] \
            || die "모듈 vermagic 불일치: $ko 는 '${vm:-확인 불가}', 실행 커널은 '$KERNEL_VERSION' — 설치 거부 (AR-31)"
    done
    log_ok "  설치 대상 확인: ${KVM_SET[*]} (같은 빌드, $KERNEL_VERSION, $vendor 호스트)"
}

# Needs a running host swap: whatever fails here is undone by rollback_host_swap.
install_and_reload() {
    log_step "KVM 모듈 설치 + depmod + modprobe"

    local obj="$STEALTHVM_KERNEL_SRC/arch/x86/kvm"
    local dst="/lib/modules/${KERNEL_VERSION}/updates"
    local ko found
    : "${KVM_HOST_BACKUP:?begin_host_swap 이 먼저 실행되어야 함}"

    # Nothing under /lib/modules is touched before the whole set is accepted.
    verify_kvm_set

    sudo install -d -m 0755 "$dst" || die "모듈 경로 준비 실패: $dst"
    for ko in "${KVM_MODULES[@]}"; do
        if [[ -L "$dst/$ko" || ( -e "$dst/$ko" && ! -f "$dst/$ko" ) ]]; then
            die "일반 파일이 아닌 모듈 대상: $dst/$ko"
        fi
        save_host_file "$dst/$ko"
    done

    arm_rollback rollback_host_swap
    for ko in "${KVM_MODULES[@]}"; do
        if [[ " ${KVM_SET[*]} " == *" $ko "* ]]; then
            sudo install -D -m 0644 "$obj/$ko" "$dst/$ko" || die "모듈 설치 실패: $dst/$ko"
        elif [[ -e "$dst/$ko" ]]; then
            log_warn "  $ko: 이번 빌드에 없음 — 새 kvm.ko 와 맞지 않는 이전 사본 제거 ($dst)"
            sudo rm -f -- "$dst/$ko" || die "이전 모듈 제거 실패: $dst/$ko"
        fi
    done
    ( cd "$dst" && sudo sha256sum -c --strict --status ) <"$obj/$KVM_BUILD_RECORD" \
        || die "설치된 모듈이 빌드한 것과 다름: $dst"

    KVM_HOST_INDEX_DIRTY=1
    sudo depmod -a "$KERNEL_VERSION" || die "depmod 실패: $KERNEL_VERSION"
    # A depmod.d override or search order can still prefer another copy.
    for ko in "${KVM_SET[@]}"; do
        found="$(sudo modinfo -k "$KERNEL_VERSION" -F filename "${ko%.ko}" 2>/dev/null)" || found=""
        [[ "$found" -ef "$dst/$ko" ]] \
            || die "modprobe 가 설치한 ${ko} 대신 다른 파일을 고름: ${found:-확인 불가} — depmod.d 의 search/override 확인"
    done
    log_ok "  설치 완료: ${KVM_SET[*]} → $dst"
    log_warn "modprobe -r kvm_amd / kvm_intel / kvm 후 재장전 또는 재부팅 필요"
}

# -----------------------------------------------------------------------------
# print_config_hint
#
#   R13 B6 companion — how the CONFIG_KVM_HYPERV_STEALTH gate gets on, and the
#   same preparation as prepare_kvm_tree() for a build by hand. An explicit
#   HOST_MMIO_EMULATION=true build adds CONFIG_KVM_VFIO_MMIO_EMU to that
#   preparation.
# -----------------------------------------------------------------------------
print_config_hint() {
    if [[ "${HOST_MMIO_EMULATION:-false}" == true && "${STEALTHVM_KVM_BUILD:-0}" != 1 ]]; then
        log_info "HOST_MMIO_EMULATION=true — 검토 전용 실행은 .config 를 바꾸지 않습니다."
        log_info "  STEALTHVM_KVM_BUILD=1 로 재실행하거나, 수동 빌드 전에 소스 트리에서 실행:"
        log_info "  scripts/config --enable CONFIG_KVM_VFIO_MMIO_EMU && make olddefconfig && make syncconfig"
        log_info "  .config 와 include/config/auto.conf 에 CONFIG_KVM_VFIO_MMIO_EMU=y 가 있는지 확인하세요."
    fi
    cat <<CONFIGHINT

═══════════════════════════════════════════════════════════════
  R13 B6 — KVM build configuration
═══════════════════════════════════════════════════════════════

The patches/kvm/kconfig-hv-stealth.patch introduces a new
Kconfig symbol, CONFIG_KVM_HYPERV_STEALTH, that gates every
R12 D1 tracepoint / module_param / UAPI ioctl. It defaults to
'n' upstream.

kvm.ko and the vendor modules share structs that the patches change, so all of
them have to come from one build. Rerun this module with STEALTHVM_KVM_BUILD=1:
it prepares the tree (running kernel's .config with that gate on, its
Module.symvers, modules_prepare), checks the set and rolls back on failure.
By hand:

    cd ${STEALTHVM_KERNEL_SRC}
    zcat /proc/config.gz >.config    # or /lib/modules/\$(uname -r)/build/.config
    scripts/config -e KVM_HYPERV -e KVM_HYPERV_STEALTH -d RUST -d LOCALVERSION_AUTO
    make olddefconfig syncconfig
    cp /lib/modules/\$(uname -r)/build/Module.symvers .
    rel=\$(uname -r) base=\$(make -s LOCALVERSION= kernelrelease)
    make LOCALVERSION="\${rel#"\$base"}" modules_prepare
    rm -f arch/x86/kvm/kvm*.ko      # nothing from an earlier build
    find arch/x86/kvm virt/kvm -name '*.[os]' -delete   # M= misses .config changes
    make -j\$(nproc) M=arch/x86/kvm modules
    ls arch/x86/kvm/kvm*.ko         # kvm.ko plus kvm-intel.ko or kvm-amd.ko?
    sudo install -D -m 0644 -t /lib/modules/\$(uname -r)/updates \\
        arch/x86/kvm/kvm*.ko
    # Move a vendor module that this build did not make out of updates/.
    sudo depmod -a
    sudo modprobe -r kvm_intel kvm_amd kvm
    sudo modprobe kvm_intel   # or kvm_amd

Verify the gate wired up (the second one after the new kvm.ko is loaded):
    grep CONFIG_KVM_HYPERV_STEALTH ${STEALTHVM_KERNEL_SRC}/.config
    ls /sys/module/kvm/parameters/hv_fastpath_xmm

═══════════════════════════════════════════════════════════════
CONFIGHINT
}

generate_patch_manifest() {
    log_step "패치 매니페스트 생성"
    local manifest="$KVM_PATCH_MANIFEST"
    sudo mkdir -p "$(dirname "$manifest")"
    {
        echo "# StealthVM KVM patch manifest (generated $(date -Iseconds))"
        echo "# KERNEL_VERSION=${KERNEL_VERSION}"
        echo "# STEALTHVM_KERNEL_SRC=${STEALTHVM_KERNEL_SRC}"
        echo
        # The authoritative apply order is the explicit dependency-ordered
        # `priority` array in apply_r1_r12_patches() (and patches/kvm/README.md
        # "Apply order"), NOT filename order -- R23 tree-repair corrected an
        # alpha-glob order that hard-failed hv-crash-ctl / nested-vmx-msr-mask-spr.
        echo "# Apply order: dependency order (see apply_r1_r12_patches / patches/kvm/README.md)."
        echo "# The list below is a filename-sorted INVENTORY of shipped patches,"
        echo "# not the apply sequence."
        echo
        echo "# Inventory (filename order):"
        local p
        for p in "$SCRIPT_DIR/patches/kvm"/*.patch; do
            [[ -e "$p" ]] || continue
            printf '  patches/kvm/%s\n' "$(basename "$p")"
        done
    } | sudo tee "$manifest" >/dev/null
    log_ok "매니페스트: $manifest"
}

# -----------------------------------------------------------------------------
# R23 CPUID16 — modprobe.d fragment for cpuid_timing_passthrough
#
#   The fragment loads kvm.ko with cpuid_timing_passthrough=1, which turns on
#   the host CPUID 0x15/0x16 forwarding (module default 0 = strict upstream).
#   Only a kvm.ko built with patches/kvm/cpuid-timing-passthrough.patch has that
#   parameter, so the fragment must not exist alongside a stock kvm.ko.
#   Contract (pinned by tests/check-kvm-cpuid16-forward.sh):
#
#     * CPUID_TIMING_PASSTHROUGH!=true — an existing fragment is removed and
#       none is written, whether or not this run builds.
#     * STEALTHVM_KVM_BUILD!=1 (patch-only) — none is written. An existing one
#       stays only if the installed kvm.ko has the parameter.
#     * STEALTHVM_KVM_BUILD=1 — removed before the build and written again only
#       after build and install both succeeded. A failed or interrupted run puts
#       the previous one back together with the previous modules (host swap).
# -----------------------------------------------------------------------------
CPUID16_MODPROBE_CONF="/etc/modprobe.d/kvm-stealthvm-cpuid16.conf"

# True if the kvm.ko that modprobe would load for $KERNEL_VERSION has the
# parameter. Looked up by name through the depmod index, so updates/ versus the
# distro copy resolves exactly as it does for modprobe. The output is captured
# first because `modinfo | grep -q` can fail with SIGPIPE under pipefail.
cpuid16_param_supported() {
    local parms
    parms="$(sudo modinfo -k "$KERNEL_VERSION" -F parm kvm 2>/dev/null)" || return 1
    grep -q '^cpuid_timing_passthrough:' <<<"$parms"
}

remove_cpuid16_modprobe() {
    local reason="$1"
    [[ -e "$CPUID16_MODPROBE_CONF" ]] || return 0
    sudo rm -f "$CPUID16_MODPROBE_CONF" || die "제거 실패: $CPUID16_MODPROBE_CONF"
    log_info "removed $CPUID16_MODPROBE_CONF — $reason"
}

prune_cpuid16_modprobe() {
    if [[ "${CPUID_TIMING_PASSTHROUGH:-true}" != "true" ]]; then
        log_info "CPUID_TIMING_PASSTHROUGH=false — CPUID 0x15/0x16 forwarding 비활성(upstream 동작)"
        remove_cpuid16_modprobe "CPUID_TIMING_PASSTHROUGH=false"
    elif [[ -e "$CPUID16_MODPROBE_CONF" ]] && ! cpuid16_param_supported; then
        remove_cpuid16_modprobe "적재될 kvm.ko 에 cpuid_timing_passthrough 파라미터 없음"
    fi
}

# The only writer. main() calls it only after build + install succeeded.
write_cpuid16_modprobe() {
    [[ "${CPUID_TIMING_PASSTHROUGH:-true}" == "true" ]] || return 0
    if ! cpuid16_param_supported; then
        log_warn "설치된 kvm.ko 에 cpuid_timing_passthrough 파라미터 없음 — $CPUID16_MODPROBE_CONF 미작성"
        log_warn "  (STEALTHVM_KVM_LEGACY_SED=1 경로는 cpuid-timing-passthrough.patch 를 적용하지 않음)"
        return 0
    fi
    sudo install -d -m 755 "$(dirname "$CPUID16_MODPROBE_CONF")"
    sudo tee "$CPUID16_MODPROBE_CONF" >/dev/null <<'MODPROBE'
# StealthVM R23 CPUID16 — host CPUID timing-info leaf passthrough.
# Makes a host-passthrough guest observe the host's real CPUID basic
# leaves 0x15 (TSC/crystal) and 0x16 (processor MHz) instead of 0, bounded
# by the guest max basic leaf and host support. Consumed by the patched
# kvm.ko (patches/kvm/cpuid-timing-passthrough.patch). Kernel default is 0
# (upstream); this line opts in.
options kvm cpuid_timing_passthrough=1
MODPROBE
    log_ok "  $CPUID16_MODPROBE_CONF (options kvm cpuid_timing_passthrough=1)"
    log_info "  적용: 패치된 kvm.ko 재장전 후 유효 (modprobe -r kvm_intel kvm_amd kvm && modprobe ...)"
}

# -----------------------------------------------------------------------------
# R23 VMCALL-UD — modprobe.d fragment for stealthvm_vmcall_fallback_ud
#
#   The fragment loads kvm.ko with stealthvm_vmcall_fallback_ud=1, which makes an
#   unrecognized VMCALL/VMMCALL raise #UD (bare-metal fidelity) instead of
#   returning -ENOSYS -- but ONLY for a guest with no hypercall backend
#   advertised (the patched kvm.ko additionally gates on kvm_cpuid.base==0, i.e.
#   no KVM PV signature; the standard hardened profile hides it via -cpu
#   kvm=off). Only a kvm.ko built with patches/kvm/vmcall-fallback-ud.patch has
#   the parameter, so the fragment must not exist alongside a stock kvm.ko.
#
#   This fragment file carries ONLY this one parameter, so it cannot disturb the
#   merge order of the ignore_msrs (kvm-stealthvm.conf) / rdtsc+cache_fidelity
#   (kvm-stealthvm-r7.conf) / cpuid16 (kvm-stealthvm-cpuid16.conf) fragments: no
#   shared key, so modprobe's lexical merge has nothing to resolve.
#   Contract (pinned by tests/check-vmcall-fallback-ud.sh), mirrors cpuid16:
#     * STEALTHVM_VMCALL_FALLBACK_UD!=true — an existing fragment is removed and
#       none is written, whether or not this run builds.
#     * STEALTHVM_KVM_BUILD!=1 (patch-only) — none is written. An existing one
#       stays only if the installed kvm.ko has the parameter.
#     * STEALTHVM_KVM_BUILD=1 — removed before the build and written again only
#       after build and install both succeeded. A failed or interrupted run puts
#       the previous one back together with the previous modules (host swap).
# -----------------------------------------------------------------------------
VMCALL_UD_MODPROBE_CONF="/etc/modprobe.d/kvm-stealthvm-vmcall.conf"

# True if the kvm.ko that modprobe would load for $KERNEL_VERSION has the
# parameter (same depmod-index lookup as cpuid16_param_supported).
vmcall_ud_param_supported() {
    local parms
    parms="$(sudo modinfo -k "$KERNEL_VERSION" -F parm kvm 2>/dev/null)" || return 1
    grep -q '^stealthvm_vmcall_fallback_ud:' <<<"$parms"
}

remove_vmcall_ud_modprobe() {
    local reason="$1"
    [[ -e "$VMCALL_UD_MODPROBE_CONF" ]] || return 0
    sudo rm -f "$VMCALL_UD_MODPROBE_CONF" || die "제거 실패: $VMCALL_UD_MODPROBE_CONF"
    log_info "removed $VMCALL_UD_MODPROBE_CONF — $reason"
}

prune_vmcall_ud_modprobe() {
    if [[ "${STEALTHVM_VMCALL_FALLBACK_UD:-true}" != "true" ]]; then
        log_info "STEALTHVM_VMCALL_FALLBACK_UD=false — VMCALL/VMMCALL fallback #UD 비활성(upstream -ENOSYS 반환)"
        remove_vmcall_ud_modprobe "STEALTHVM_VMCALL_FALLBACK_UD=false"
    elif [[ -e "$VMCALL_UD_MODPROBE_CONF" ]] && ! vmcall_ud_param_supported; then
        remove_vmcall_ud_modprobe "적재될 kvm.ko 에 stealthvm_vmcall_fallback_ud 파라미터 없음"
    fi
}

# The only writer. main() calls it only after build + install succeeded.
write_vmcall_ud_modprobe() {
    [[ "${STEALTHVM_VMCALL_FALLBACK_UD:-true}" == "true" ]] || return 0
    if ! vmcall_ud_param_supported; then
        log_warn "설치된 kvm.ko 에 stealthvm_vmcall_fallback_ud 파라미터 없음 — $VMCALL_UD_MODPROBE_CONF 미작성"
        log_warn "  (STEALTHVM_KVM_LEGACY_SED=1 경로는 vmcall-fallback-ud.patch 를 적용하지 않음)"
        return 0
    fi
    sudo install -d -m 755 "$(dirname "$VMCALL_UD_MODPROBE_CONF")"
    sudo tee "$VMCALL_UD_MODPROBE_CONF" >/dev/null <<'MODPROBE'
# StealthVM R23 VMCALL-UD — VMCALL/VMMCALL fallback #UD fidelity.
# Makes an unrecognized VMCALL (Intel) / VMMCALL (AMD) raise #UD, as on bare
# metal, instead of returning -ENOSYS and advancing RIP. The patched kvm.ko
# applies this ONLY to a guest with no hypercall backend advertised (not Xen,
# not Hyper-V, and no KVM PV CPUID signature -- kvm_cpuid.base==0); the standard
# hardened profile hides the KVM signature via -cpu kvm=off, so this is active
# there and a strict no-op for any guest that is shown a KVM PV interface.
# Consumed by the patched kvm.ko (patches/kvm/vmcall-fallback-ud.patch). Kernel
# default is 0 (upstream); this line opts in. This file sets ONLY this one
# parameter, so it does not affect any other kvm-stealthvm*.conf merge order.
options kvm stealthvm_vmcall_fallback_ud=1
MODPROBE
    log_ok "  $VMCALL_UD_MODPROBE_CONF (options kvm stealthvm_vmcall_fallback_ud=1)"
    log_info "  적용: 패치된 kvm.ko 재장전 후 유효 (modprobe -r kvm_intel kvm_amd kvm && modprobe ...)"
    log_info "  끄기: STEALTHVM_VMCALL_FALLBACK_UD=false 로 재실행, 또는 echo 0 > /sys/module/kvm/parameters/stealthvm_vmcall_fallback_ud"
}

# -----------------------------------------------------------------------------
# R23 SVM-MSR fidelity — modprobe.d fragment for vm_cr_fidelity + debugctl_fidelity
#
#   Loads kvm_amd.ko with vm_cr_fidelity=1 debugctl_fidelity=1 (both default 0 in
#   the module). They make an AMD guest observe (a) VM_CR (0xC0010114) reads that
#   match its CPUID SVM exposure -- SVM_DIS|SVM_LOCK when SVM is hidden, SVM_LOCK
#   when present -- instead of the bare 0 KVM returns from nested.vm_cr_msr; and
#   (b) IA32_DEBUGCTL (0x1D9) read/write round-trip via a per-vCPU shadow when LBR
#   virtualization is unavailable (!lbrv), instead of silently dropping the write.
#   Only a kvm_amd.ko built with patches/kvm/svm-msr-fidelity.patch has the params,
#   so the fragment must not exist alongside a stock kvm_amd.ko. These are kvm_amd
#   (svm.c) knobs, so the fragment targets `options kvm_amd`, like modules/01
#   (nested=0) and modules/15 (enable_lbrv); it carries ONLY these two keys, so it
#   cannot perturb any other kvm_amd fragment's merge order. On an Intel host
#   kvm_amd is never loaded, so the fragment is inert there (correct: VM_CR and the
#   AMD DEBUGCTL path do not exist on Intel).
#   Contract (pinned by tests/check-msr-arch-fidelity.sh), mirrors cpuid16/vmcall:
#     * STEALTHVM_SVM_MSR_FIDELITY!=true — an existing fragment is removed and none
#       is written, whether or not this run builds.
#     * STEALTHVM_KVM_BUILD!=1 (patch-only) — none is written. An existing one stays
#       only if the installed kvm_amd.ko has the params.
#     * STEALTHVM_KVM_BUILD=1 — removed before the build and written again only after
#       build + install both succeeded. A failed or interrupted run puts the
#       previous one back together with the previous modules (host swap).
# -----------------------------------------------------------------------------
SVM_MSR_FIDELITY_MODPROBE_CONF="/etc/modprobe.d/kvm-stealthvm-svm-msr.conf"

# True if the kvm_amd.ko that modprobe would load for $KERNEL_VERSION has BOTH
# params (same depmod-index lookup as cpuid16/vmcall, but on kvm_amd).
svm_msr_fidelity_param_supported() {
    local parms
    parms="$(sudo modinfo -k "$KERNEL_VERSION" -F parm kvm_amd 2>/dev/null)" || return 1
    grep -q '^vm_cr_fidelity:' <<<"$parms" && grep -q '^debugctl_fidelity:' <<<"$parms"
}

remove_svm_msr_fidelity_modprobe() {
    local reason="$1"
    [[ -e "$SVM_MSR_FIDELITY_MODPROBE_CONF" ]] || return 0
    sudo rm -f "$SVM_MSR_FIDELITY_MODPROBE_CONF" || die "제거 실패: $SVM_MSR_FIDELITY_MODPROBE_CONF"
    log_info "removed $SVM_MSR_FIDELITY_MODPROBE_CONF — $reason"
}

prune_svm_msr_fidelity_modprobe() {
    if [[ "${STEALTHVM_SVM_MSR_FIDELITY:-true}" != "true" ]]; then
        log_info "STEALTHVM_SVM_MSR_FIDELITY=false — AMD VM_CR/DEBUGCTL fidelity 비활성(upstream 동작)"
        remove_svm_msr_fidelity_modprobe "STEALTHVM_SVM_MSR_FIDELITY=false"
    elif [[ -e "$SVM_MSR_FIDELITY_MODPROBE_CONF" ]] && ! svm_msr_fidelity_param_supported; then
        remove_svm_msr_fidelity_modprobe "적재될 kvm_amd.ko 에 vm_cr_fidelity/debugctl_fidelity 파라미터 없음"
    fi
}

# The only writer. main() calls it only after build + install succeeded.
write_svm_msr_fidelity_modprobe() {
    [[ "${STEALTHVM_SVM_MSR_FIDELITY:-true}" == "true" ]] || return 0
    if ! svm_msr_fidelity_param_supported; then
        log_warn "설치된 kvm_amd.ko 에 vm_cr_fidelity/debugctl_fidelity 파라미터 없음 — $SVM_MSR_FIDELITY_MODPROBE_CONF 미작성"
        log_warn "  (STEALTHVM_KVM_LEGACY_SED=1 경로는 svm-msr-fidelity.patch 를 적용하지 않음)"
        return 0
    fi
    sudo install -d -m 755 "$(dirname "$SVM_MSR_FIDELITY_MODPROBE_CONF")"
    sudo tee "$SVM_MSR_FIDELITY_MODPROBE_CONF" >/dev/null <<'MODPROBE'
# StealthVM R23 SVM-MSR — AMD VM_CR (0xC0010114) + IA32_DEBUGCTL (0x1D9) fidelity.
# vm_cr_fidelity: a guest VM_CR read reflects its CPUID SVM exposure (SVM_DIS|
#   SVM_LOCK when SVM is hidden, SVM_LOCK when present) instead of the bare 0
#   KVM returns from nested.vm_cr_msr. debugctl_fidelity: IA32_DEBUGCTL read/
#   write round-trips through a per-vCPU shadow when LBR virtualization is off
#   (!lbrv), still #GP-ing reserved bits, instead of dropping the write.
# Consumed by the patched kvm_amd.ko (patches/kvm/svm-msr-fidelity.patch); both
# kernel defaults are 0 (upstream). This file sets ONLY these two kvm_amd keys,
# so it does not affect any other kvm_amd fragment merge order. Inert on an
# Intel host (kvm_amd not loaded).
options kvm_amd vm_cr_fidelity=1 debugctl_fidelity=1
MODPROBE
    log_ok "  $SVM_MSR_FIDELITY_MODPROBE_CONF (options kvm_amd vm_cr_fidelity=1 debugctl_fidelity=1)"
    log_info "  적용: 패치된 kvm_amd.ko 재장전 후 유효 (modprobe -r kvm_amd && modprobe kvm_amd)"
    log_info "  끄기: STEALTHVM_SVM_MSR_FIDELITY=false 로 재실행, 또는 echo 0 > /sys/module/kvm_amd/parameters/vm_cr_fidelity 등"
}

# -----------------------------------------------------------------------------
# R23 feature-control-init — modprobe.d fragment for feature_control_init
#
#   Loads kvm.ko with feature_control_init=1, which presents a firmware-like
#   locked Intel IA32_FEATURE_CONTROL (0x3A) at guest power-on (LOCK, plus
#   VMXON-outside-SMX when nested VMX is exposed) instead of the raw VMX reset
#   value 0 (module default 0 = strict upstream). Only a kvm.ko built with
#   patches/kvm/feature-control-init.patch has that parameter, so the fragment
#   must not exist alongside a stock kvm.ko. This file carries ONLY this one kvm
#   key, so it cannot perturb any other kvm-stealthvm*.conf merge order. Inert on
#   an AMD guest (0x3A is Intel-only; kvm-amd never reads the knob).
#   Contract (pinned by tests/check-feature-control-init.sh), mirrors cpuid16:
#     * FEATURE_CONTROL_INIT!=true — an existing fragment is removed and none is
#       written, whether or not this run builds.
#     * STEALTHVM_KVM_BUILD!=1 (patch-only) — none is written. An existing one
#       stays only if the installed kvm.ko has the parameter.
#     * STEALTHVM_KVM_BUILD=1 — removed before the build and written again only
#       after build and install both succeeded. A failed or interrupted run puts
#       the previous one back together with the previous modules (host swap).
# -----------------------------------------------------------------------------
FEATCTL_MODPROBE_CONF="/etc/modprobe.d/kvm-stealthvm-feature-control.conf"

# True if the kvm.ko that modprobe would load for $KERNEL_VERSION has the
# parameter (same depmod-index lookup as cpuid16_param_supported).
featctl_param_supported() {
    local parms
    parms="$(sudo modinfo -k "$KERNEL_VERSION" -F parm kvm 2>/dev/null)" || return 1
    grep -q '^feature_control_init:' <<<"$parms"
}

remove_featctl_modprobe() {
    local reason="$1"
    [[ -e "$FEATCTL_MODPROBE_CONF" ]] || return 0
    sudo rm -f "$FEATCTL_MODPROBE_CONF" || die "제거 실패: $FEATCTL_MODPROBE_CONF"
    log_info "removed $FEATCTL_MODPROBE_CONF — $reason"
}

prune_featctl_modprobe() {
    if [[ "${FEATURE_CONTROL_INIT:-false}" != "true" ]]; then
        log_info "FEATURE_CONTROL_INIT=false — firmware-like 0x3A 초기화 비활성(upstream reset-0 동작)"
        remove_featctl_modprobe "FEATURE_CONTROL_INIT=false"
    elif [[ -e "$FEATCTL_MODPROBE_CONF" ]] && ! featctl_param_supported; then
        remove_featctl_modprobe "적재될 kvm.ko 에 feature_control_init 파라미터 없음"
    fi
}

# The only writer. main() calls it only after build + install succeeded.
write_featctl_modprobe() {
    [[ "${FEATURE_CONTROL_INIT:-false}" == "true" ]] || return 0
    if ! featctl_param_supported; then
        log_warn "설치된 kvm.ko 에 feature_control_init 파라미터 없음 — $FEATCTL_MODPROBE_CONF 미작성"
        log_warn "  (STEALTHVM_KVM_LEGACY_SED=1 경로는 feature-control-init.patch 를 적용하지 않음)"
        return 0
    fi
    sudo install -d -m 755 "$(dirname "$FEATCTL_MODPROBE_CONF")"
    sudo tee "$FEATCTL_MODPROBE_CONF" >/dev/null <<'MODPROBE'
# StealthVM R23 feature-control-init — firmware-like Intel IA32_FEATURE_CONTROL.
# Presents a locked 0x3A at guest power-on (LOCK, plus VMXON-outside-SMX when
# nested VMX is exposed) instead of the raw VMX reset value 0, as real platform
# firmware would leave it. Guest post-lock writes keep upstream #GP semantics;
# host-initiated migration writes are preserved; SGX/LMCE-exposed guests fall
# back to upstream unlocked-0 (fail-closed). Consumed by the patched kvm.ko
# (patches/kvm/feature-control-init.patch). Kernel default is 0 (upstream); this
# line opts in. This file sets ONLY this one kvm key, so it does not affect any
# other kvm-stealthvm*.conf merge order. Inert for AMD guests (0x3A is Intel-only).
options kvm feature_control_init=1
MODPROBE
    log_ok "  $FEATCTL_MODPROBE_CONF (options kvm feature_control_init=1)"
    log_info "  적용: 패치된 kvm.ko 재장전 후 유효 (modprobe -r kvm_intel kvm_amd kvm && modprobe ...)"
    log_info "  끄기: FEATURE_CONTROL_INIT=false 로 재실행, 또는 echo 0 > /sys/module/kvm/parameters/feature_control_init"
}

# -----------------------------------------------------------------------------
# R23 Intel DEBUGCTL — modprobe.d fragment for kvm_intel debugctl_fidelity
#
#   Loads kvm_intel.ko with debugctl_fidelity=1, which makes a guest's
#   IA32_DEBUGCTL (0x1D9) read back the value it wrote (including BTF / an
#   unsupported LBR) via a per-vCPU shadow, while the VMCS/real hardware keeps
#   only the hw-supported subset (never BTF; LBR only when genuinely enabled).
#   Only a kvm_intel.ko built with patches/kvm/intel-debugctl-fidelity.patch has
#   the parameter, so the fragment must not exist alongside a stock kvm_intel.ko.
#   This is a kvm_intel (vmx.c) knob, so the fragment targets `options kvm_intel`
#   (sibling of module 15's kvm_intel LBR wiring); it carries ONLY this one key,
#   so it cannot perturb any other kvm_intel fragment's merge order. On an AMD
#   host kvm_intel is never loaded, so the fragment is inert there (correct: the
#   AMD DEBUGCTL !lbrv path is handled by kvm-stealthvm-svm-msr.conf instead).
#   Contract (pinned by tests/check-intel-debugctl-fidelity.sh), mirrors svm-msr:
#     * STEALTHVM_INTEL_DEBUGCTL_FIDELITY!=true — an existing fragment is removed
#       and none is written, whether or not this run builds.
#     * STEALTHVM_KVM_BUILD!=1 (patch-only) — none is written. An existing one
#       stays only if the installed kvm_intel.ko has the parameter.
#     * STEALTHVM_KVM_BUILD=1 — removed before the build and written again only
#       after build + install both succeeded. A failed or interrupted run puts
#       the previous one back together with the previous modules (host swap).
# -----------------------------------------------------------------------------
INTEL_DEBUGCTL_MODPROBE_CONF="/etc/modprobe.d/kvm-stealthvm-intel-debugctl.conf"

# True if the kvm_intel.ko that modprobe would load for $KERNEL_VERSION has the
# parameter (same depmod-index lookup as cpuid16/vmcall/svm, but on kvm_intel).
intel_debugctl_param_supported() {
    local parms
    parms="$(sudo modinfo -k "$KERNEL_VERSION" -F parm kvm_intel 2>/dev/null)" || return 1
    grep -q '^debugctl_fidelity:' <<<"$parms"
}

remove_intel_debugctl_modprobe() {
    local reason="$1"
    [[ -e "$INTEL_DEBUGCTL_MODPROBE_CONF" ]] || return 0
    sudo rm -f "$INTEL_DEBUGCTL_MODPROBE_CONF" || die "제거 실패: $INTEL_DEBUGCTL_MODPROBE_CONF"
    log_info "removed $INTEL_DEBUGCTL_MODPROBE_CONF — $reason"
}

prune_intel_debugctl_modprobe() {
    if [[ "${STEALTHVM_INTEL_DEBUGCTL_FIDELITY:-true}" != "true" ]]; then
        log_info "STEALTHVM_INTEL_DEBUGCTL_FIDELITY=false — Intel DEBUGCTL fidelity 비활성(upstream 동작)"
        remove_intel_debugctl_modprobe "STEALTHVM_INTEL_DEBUGCTL_FIDELITY=false"
    elif [[ -e "$INTEL_DEBUGCTL_MODPROBE_CONF" ]] && ! intel_debugctl_param_supported; then
        remove_intel_debugctl_modprobe "적재될 kvm_intel.ko 에 debugctl_fidelity 파라미터 없음"
    fi
}

# The only writer. main() calls it only after build + install succeeded.
write_intel_debugctl_modprobe() {
    [[ "${STEALTHVM_INTEL_DEBUGCTL_FIDELITY:-true}" == "true" ]] || return 0
    if ! intel_debugctl_param_supported; then
        log_warn "설치된 kvm_intel.ko 에 debugctl_fidelity 파라미터 없음 — $INTEL_DEBUGCTL_MODPROBE_CONF 미작성"
        log_warn "  (STEALTHVM_KVM_LEGACY_SED=1 경로는 intel-debugctl-fidelity.patch 를 적용하지 않음)"
        return 0
    fi
    sudo install -d -m 755 "$(dirname "$INTEL_DEBUGCTL_MODPROBE_CONF")"
    sudo tee "$INTEL_DEBUGCTL_MODPROBE_CONF" >/dev/null <<'MODPROBE'
# StealthVM R23 Intel DEBUGCTL — IA32_DEBUGCTL (0x1D9) guest read-back fidelity.
# Makes a guest RDMSR(0x1D9) read back the value it wrote (including BTF / an
# unsupported LBR) via a per-vCPU shadow, while the VMCS/real hardware keeps only
# the hw-supported subset — never BTF, and LBR only when Intel LBR virtualization
# is genuinely enabled. Removes the upstream "write 3, read 0" tell without
# arming real LBR/BTF hardware. Consumed by the patched kvm_intel.ko
# (patches/kvm/intel-debugctl-fidelity.patch); kernel default is 0 (upstream).
# This file sets ONLY this one kvm_intel key, so it does not affect any other
# kvm_intel fragment merge order. Inert on an AMD host (kvm_intel not loaded;
# AMD DEBUGCTL fidelity uses kvm-stealthvm-svm-msr.conf).
options kvm_intel debugctl_fidelity=1
MODPROBE
    log_ok "  $INTEL_DEBUGCTL_MODPROBE_CONF (options kvm_intel debugctl_fidelity=1)"
    log_info "  적용: 패치된 kvm_intel.ko 재장전 후 유효 (modprobe -r kvm_intel && modprobe kvm_intel)"
    log_info "  끄기: STEALTHVM_INTEL_DEBUGCTL_FIDELITY=false 로 재실행, 또는 echo 0 > /sys/module/kvm_intel/parameters/debugctl_fidelity"
}

# -----------------------------------------------------------------------------
# check_patched_kvm [TREE]   (08-kvm-patch.sh check [TREE])
#
#   For the modules that need a patch of this series in the KVM of this host.
#   Prints the patched tree and returns 0 only if all of this holds:
#
#     * the manifest is for the running kernel, and its tree is the one the
#       configuration (STEALTHVM_KERNEL_SRC / KVM_SRC_DIR) and TREE name, if any
#     * the tree is a source without StealthVM code plus the patches of this bundle
#     * its modules are one complete build, and no patched file changed since
#     * those modules are installed, and modprobe picks them
#
#   The modprobe.d fragments of a normal run are not looked at. The manifest is
#   only a pointer: a patch-only or a STEALTHVM_KVM_LEGACY_SED=1 run writes the
#   same one, and its list is the inventory of the bundle.
# -----------------------------------------------------------------------------
check_patched_kvm() {
    local dst="/lib/modules/${KERNEL_VERSION}/updates" kernel tree record f ko found
    # The steps shared with a normal run only read here: no privilege, no log of a backup.
    sudo() { "$@"; }
    log_step() { :; }
    log_info() { :; }

    [[ -r "$KVM_PATCH_MANIFEST" ]] || die "패치 매니페스트 없음: $KVM_PATCH_MANIFEST"
    kernel="$(sed -n 's/^# KERNEL_VERSION=//p' "$KVM_PATCH_MANIFEST")"
    tree="$(sed -n 's/^# STEALTHVM_KERNEL_SRC=//p' "$KVM_PATCH_MANIFEST")"
    [[ "$kernel" == "$KERNEL_VERSION" ]] \
        || die "마지막으로 패치한 것은 커널 ${kernel:-(확인 불가)} 용이고 실행 커널은 $KERNEL_VERSION 임: $KVM_PATCH_MANIFEST"
    has_kvm_source "$tree" || die "패치한 커널 트리가 없음: ${tree:-(확인 불가)} (매니페스트: $KVM_PATCH_MANIFEST)"
    for f in "$KERNEL_SRC_OVERRIDE" "$@"; do
        [[ -z "$f" || "$f" -ef "$tree" ]] \
            || die "지정한 트리는 모듈 08 이 패치한 트리가 아님: $f (패치한 트리: $tree) — STEALTHVM_KERNEL_SRC·KVM_SRC_DIR 지정을 지우거나, 그 트리로 모듈 08 을 다시 실행"
    done

    KVM_CHECK_DIR="$(mktemp -d)" || die "임시 디렉토리 생성 실패"
    trap 'rm -rf -- "$KVM_CHECK_DIR"' EXIT
    STEALTHVM_KERNEL_SRC="$tree"
    STEALTHVM_KVM_BACKUP_DIR="$KVM_CHECK_DIR"
    apply_r1_r12_patches check

    verify_kvm_set
    record="$tree/arch/x86/kvm/$KVM_BUILD_RECORD"
    for f in "${KVM_TREE_SAVED[@]}"; do
        [[ ! "$tree/$f" -nt "$record" ]] || die "모듈을 빌드한 뒤에 바뀐 소스가 있음: $tree/$f"
    done

    ( cd "$dst" && sha256sum -c --strict --status ) <"$record" 2>/dev/null \
        || die "설치된 모듈이 이 트리에서 빌드한 것과 다르거나 없음: $dst"
    for ko in "${KVM_SET[@]}"; do
        found="$(modinfo -k "$KERNEL_VERSION" -F filename "${ko%.ko}" 2>/dev/null)" || found=""
        [[ "$found" -ef "$dst/$ko" ]] || die "modprobe 가 $dst/$ko 대신 다른 파일을 고름: ${found:-(확인 불가)} — 그 파일을 옮기거나 depmod.d 의 search/override 를 고친 뒤 depmod -a"
    done
    printf '%s\n' "$tree"
}

main() {
    # Before the KVM_PATCH gate and before anything that can die, so that a
    # switched-off or stale cpuid16 / vmcall-ud / svm-msr fragment is gone however
    # this run ends.
    prune_cpuid16_modprobe
    prune_vmcall_ud_modprobe
    prune_svm_msr_fidelity_modprobe
    prune_featctl_modprobe
    prune_intel_debugctl_modprobe

    if [[ "${KVM_PATCH:-false}" != "true" ]]; then
        [[ "${HOST_MMIO_EMULATION:-false}" != true ]] \
            || die "모듈 08 에서 HOST_MMIO_EMULATION=true 를 사용하려면 KVM_PATCH=true 가 필요합니다"
        log_info "KVM 소스 패치 비활성 (KVM_PATCH=false 로 설정됨; 표준 프로필 기본값은 true)"
        log_info "비활성 시 kvm=off + hv_vendor_id + ignore_msrs 만으로는 R23 커널측 충실도(0x15/0x16·RDTSC·INVD/WBINVD)가 적용되지 않음"
        return 0
    fi

    # R5 (mtrr-shaping, smm-latency, pmu-lbr) is part of the patch series, so the
    # default path puts it into the built tree without a separate step. The
    # legacy path skips the series: refuse rather than build a kvm.ko without the
    # R5 that PMU_LBR_HARDENING asks for.
    if [[ "${STEALTHVM_KVM_LEGACY_SED:-0}" == "1" && "${PMU_LBR_HARDENING:-false}" == "true" ]]; then
        die "STEALTHVM_KVM_LEGACY_SED=1 은 PMU_LBR_HARDENING=true 와 함께 쓸 수 없음 — R5 패치는 기본 경로(patches/kvm 시리즈)로만 적용됨. 둘 중 하나를 해제"
    fi
    if [[ "${STEALTHVM_KVM_LEGACY_SED:-0}" == 1 && "${HOST_MMIO_EMULATION:-false}" == true ]]; then
        die "STEALTHVM_KVM_LEGACY_SED=1 은 HOST_MMIO_EMULATION=true 에 필요한 KVM 패치를 적용하지 않습니다"
    fi

    check_prerequisites
    extract_kvm_source

    # A reused tree can still carry an earlier opt-in. Never rewrite the
    # operator's config on the default path or silently build with MMIO on.
    if [[ "${STEALTHVM_KVM_BUILD:-0}" == 1 && "${HOST_MMIO_EMULATION:-false}" != true ]]; then
        local cfg
        for cfg in .config include/config/auto.conf include/generated/autoconf.h; do
            if grep -qsEx 'CONFIG_KVM_VFIO_MMIO_EMU=y|#define CONFIG_KVM_VFIO_MMIO_EMU 1' "$STEALTHVM_KERNEL_SRC/$cfg"; then
                die "HOST_MMIO_EMULATION=false 이지만 $cfg 에서 CONFIG_KVM_VFIO_MMIO_EMU 활성 — 비활성화 후 make olddefconfig && make syncconfig 필요"
            fi
        done
    fi

    if [[ "${STEALTHVM_KVM_LEGACY_SED:-0}" == "1" ]]; then
        apply_antidetect_legacy_sed
    else
        apply_r1_r12_patches
    fi

    generate_patch_manifest

    # Build + install are gated — operator may want to review patch
    # application first. Set STEALTHVM_KVM_BUILD=1 to run the full
    # build/install/depmod chain.
    if [[ "${STEALTHVM_KVM_BUILD:-0}" == "1" ]]; then
        # From here to the commit, any failure restores the modules, their index
        # and the fragments of the previous generation.
        begin_host_swap
        remove_cpuid16_modprobe "kvm.ko 교체 전 무효화 (빌드·설치 성공 시 다시 기록)"
        remove_vmcall_ud_modprobe "kvm.ko 교체 전 무효화 (빌드·설치 성공 시 다시 기록)"
        remove_svm_msr_fidelity_modprobe "kvm_amd.ko 교체 전 무효화 (빌드·설치 성공 시 다시 기록)"
        remove_featctl_modprobe "kvm.ko 교체 전 무효화 (빌드·설치 성공 시 다시 기록)"
        remove_intel_debugctl_modprobe "kvm_intel.ko 교체 전 무효화 (빌드·설치 성공 시 다시 기록)"
        # AR-29: propagate build failure. The pre-R23 `build && install` made a
        # failed build short-circuit silently; main then fell through to the
        # completion banner and returned 0, reporting success on a broken build.
        build_kvm_module || die "KVM 모듈 빌드 실패 — 설치/완료 보고 중단 (위 make 오류 확인)"
        install_and_reload
        write_cpuid16_modprobe
        write_vmcall_ud_modprobe
        write_svm_msr_fidelity_modprobe
        write_featctl_modprobe
        write_intel_debugctl_modprobe
        commit_host_swap
    else
        log_info "STEALTHVM_KVM_BUILD=0 (review-only; 표준 프로필 기본값은 1) — build/install 생략. STEALTHVM_KVM_BUILD=1 로 실행 시 make + install + depmod 수행"
        if [[ "${CPUID_TIMING_PASSTHROUGH:-true}" == "true" && ! -e "$CPUID16_MODPROBE_CONF" ]]; then
            log_info "CPUID 0x15/0x16 forwarding: 이번 실행은 $CPUID16_MODPROBE_CONF 를 쓰지 않음 — 패치된 kvm.ko 를 빌드·설치한 뒤 활성화됨 (STEALTHVM_KVM_BUILD=1 로 재실행)"
            log_info "  수동으로 빌드·설치한 경우에는 그 뒤 위 파일에 'options kvm cpuid_timing_passthrough=1' 을 직접 기록"
        fi
        if [[ "${STEALTHVM_VMCALL_FALLBACK_UD:-true}" == "true" && ! -e "$VMCALL_UD_MODPROBE_CONF" ]]; then
            log_info "VMCALL/VMMCALL fallback #UD: 이번 실행은 $VMCALL_UD_MODPROBE_CONF 를 쓰지 않음 — 패치된 kvm.ko 를 빌드·설치한 뒤 활성화됨 (STEALTHVM_KVM_BUILD=1 로 재실행)"
            log_info "  수동으로 빌드·설치한 경우에는 그 뒤 위 파일에 'options kvm stealthvm_vmcall_fallback_ud=1' 을 직접 기록"
        fi
        if [[ "${STEALTHVM_SVM_MSR_FIDELITY:-true}" == "true" && ! -e "$SVM_MSR_FIDELITY_MODPROBE_CONF" ]]; then
            log_info "AMD VM_CR/DEBUGCTL fidelity: 이번 실행은 $SVM_MSR_FIDELITY_MODPROBE_CONF 를 쓰지 않음 — 패치된 kvm_amd.ko 를 빌드·설치한 뒤 활성화됨 (STEALTHVM_KVM_BUILD=1 로 재실행)"
            log_info "  수동으로 빌드·설치한 경우에는 그 뒤 위 파일에 'options kvm_amd vm_cr_fidelity=1 debugctl_fidelity=1' 을 직접 기록"
        fi
        if [[ "${FEATURE_CONTROL_INIT:-false}" == "true" && ! -e "$FEATCTL_MODPROBE_CONF" ]]; then
            log_info "firmware-like 0x3A 초기화: 이번 실행은 $FEATCTL_MODPROBE_CONF 를 쓰지 않음 — 패치된 kvm.ko 를 빌드·설치한 뒤 활성화됨 (STEALTHVM_KVM_BUILD=1 로 재실행)"
            log_info "  수동으로 빌드·설치한 경우에는 그 뒤 위 파일에 'options kvm feature_control_init=1' 을 직접 기록"
        fi
        if [[ "${STEALTHVM_INTEL_DEBUGCTL_FIDELITY:-true}" == "true" && ! -e "$INTEL_DEBUGCTL_MODPROBE_CONF" ]]; then
            log_info "Intel DEBUGCTL fidelity: 이번 실행은 $INTEL_DEBUGCTL_MODPROBE_CONF 를 쓰지 않음 — 패치된 kvm_intel.ko 를 빌드·설치한 뒤 활성화됨 (STEALTHVM_KVM_BUILD=1 로 재실행)"
            log_info "  수동으로 빌드·설치한 경우에는 그 뒤 위 파일에 'options kvm_intel debugctl_fidelity=1' 을 직접 기록"
        fi
    fi

    print_config_hint

    log_step "완료"
    log_warn "KVM 모듈 교체 후 반드시 재부팅 또는 modprobe 재장전"
    log_warn "커널 업데이트 시 재빌드 필요"
}

if [[ "${1:-}" == check ]]; then
    check_patched_kvm "${@:2}"
    exit
fi

main "$@"
