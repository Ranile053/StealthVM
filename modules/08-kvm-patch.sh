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
# 17/19/21/23/24/27/28); a tree the operator names is never replaced. When
# neither is set, extract_kvm_source() picks the running kernel's build tree,
# then /usr/src/linux-$KERNEL_VERSION, then a verified kernel.org download.
KERNEL_SRC_OVERRIDE="${STEALTHVM_KERNEL_SRC:-${KVM_SRC_DIR:-}}"
: "${STEALTHVM_KERNEL_SRC:=${KVM_SRC_DIR:-/usr/src/linux-${KERNEL_VERSION}}}"

# Shared by the forward apply and the reverse "already applied" check, so both
# always match with the same fuzz.
KVM_PATCH_FLAGS=(-p1 -F3 --silent)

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
            # Rerun: keep the tree with its applied patches, .config and build
            # output. Unpacking over it would revert the patched files but not
            # remove the ones the patches created. The archive it came from is
            # verified again below.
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
#        nested-vmx-msr-mask-spr.patch against a pristine linux-6.6 tree
#        (see the long comment on the `priority` array below). The full
#        order lives in that array; this list is applied first, then a
#        trailing glob pass catches any future unlisted patch best-effort.
#
#   SV-031 (fail-closed): a patch that neither applies forward nor is
#   already applied is a GENUINE failure. The bundle now snapshots every
#   target file first, and on any such failure restores the snapshot
#   (rolling the tree back to its exact pre-apply state) and dies — rather
#   than the pre-R23 fail-OPEN behaviour that logged+skipped and left a
#   silently half-patched tree reported as success. This mirrors module
#   09's hard-fail contract. (If a v6.6 point-release legitimately drifts,
#   that is a real integration break to resolve, not something to paper
#   over with a partial kvm.ko.)
#
#   Patches the tree already has (see _kvm_applied_patches) are reported
#   as "already applied" rather than an error, so the function is
#   idempotent across re-runs (and such a re-run does not trigger rollback).
# -----------------------------------------------------------------------------
apply_r1_r12_patches() {
    log_step "KVM 패치 적용 (patches/kvm/*.patch → $STEALTHVM_KERNEL_SRC)"

    local kernel_src="$STEALTHVM_KERNEL_SRC"
    [[ -d "$kernel_src/arch/x86/kvm" ]] \
        || die "커널 소스 트리 아님: $kernel_src (arch/x86/kvm 부재). STEALTHVM_KERNEL_SRC 또는 KVM_SRC_DIR 를 올바른 경로로 설정"

    local patch_dir="$SCRIPT_DIR/patches/kvm"
    [[ -d "$patch_dir" ]] || die "patches/kvm 디렉토리 없음: $patch_dir"

    # ── AR-02 / AR-28: per-run, exclusive backup dir under the configured
    #    PARENT path. The pre-R23 code did `rm -rf "$backup_dir"` on the value
    #    of STEALTHVM_KVM_BACKUP_DIR *before* writing the new backup, so a
    #    re-run (same default) or an operator pointing it at an existing backup
    #    collection destroyed the previous generation BEFORE the new snapshot
    #    existed — the very "retained backup" the prior run advertised. We now
    #    treat the configured value strictly as a parent directory, NEVER delete
    #    it, and create a fresh empty per-run subdir (mktemp -d). The backup is
    #    created here (not after the header install) so the header's pre-existing
    #    content is snapshotted too (AR-28). ──
    [[ -w "$kernel_src" ]] \
        || die "커널 소스 트리 쓰기 불가: $kernel_src — plain patch(1) 적용 불가 (쓰기 권한/소유권 확인)"

    make_run_backup_dir
    local backup_dir="$KVM_RUN_BACKUP"

    # ── SV-011: install the shared header into the kernel tree ──────────
    # Four KVM-series patches '#include <linux/stealthvm-params.h>' and
    # arch/x86/kvm/stealthvm_params.c (added by 00-stealthvm-params-def.patch)
    # define the storage declared there, but NO .patch creates the header
    # itself -- it ships in this repo as include/linux/stealthvm-params.h,
    # the designed single source of truth. Without it every including TU
    # fails with "fatal error: linux/stealthvm-params.h: No such file or
    # directory" and kvm.ko never builds. Install it before the patches that
    # include it are compiled. The patches below write into $kernel_src with
    # plain patch(1) (no sudo), so the tree is user-writable and a plain
    # install(1) is consistent. Idempotent: re-copy only when absent/stale.
    local hdr_src="$SCRIPT_DIR/include/linux/stealthvm-params.h"
    local hdr_dst="$kernel_src/include/linux/stealthvm-params.h"
    local hdr_installed_by_us=0   # SV-031: remove on rollback only if WE create it
    local hdr_backed_up=0         # AR-28: restore original on rollback if we overwrote a different one
    local hdr_backup="$backup_dir/__hdr__/stealthvm-params.h"
    [[ -f "$hdr_src" ]] \
        || die "리포지토리 헤더 부재: $hdr_src — kvm.ko 빌드에 필요 (SV-011)"
    if [[ ! -f "$hdr_dst" ]]; then
        install -D -m 0644 "$hdr_src" "$hdr_dst" \
            || die "헤더 설치 실패: $hdr_dst (경로/권한 확인). kvm.ko 는 <linux/stealthvm-params.h> 를 요구함 (SV-011)"
        hdr_installed_by_us=1
        log_ok "  header installed: include/linux/stealthvm-params.h → $kernel_src/include/linux/"
    elif ! cmp -s "$hdr_src" "$hdr_dst"; then
        # AR-28: a DIFFERENT header already exists at $hdr_dst. The pre-R23 code
        # overwrote it and only rolled back when it had *created* the file, so an
        # operator's pre-existing (different) header was lost with no restore.
        # Preserve content + mode/owner BEFORE overwriting; rollback restores it.
        mkdir -p "$(dirname "$hdr_backup")" \
            && cp -p "$hdr_dst" "$hdr_backup" \
            || die "기존 헤더 백업 실패: $hdr_dst → $hdr_backup (AR-28)"
        hdr_backed_up=1
        install -D -m 0644 "$hdr_src" "$hdr_dst" \
            || die "헤더 설치 실패: $hdr_dst (경로/권한 확인). kvm.ko 는 <linux/stealthvm-params.h> 를 요구함 (SV-011)"
        log_ok "  header refreshed (원본 백업: $hdr_backup): include/linux/stealthvm-params.h"
    else
        log_info "  header already current: include/linux/stealthvm-params.h"
    fi

    # Explicit dependency-ordered series (R23 tree-repair, apply-order fix).
    #
    # The pre-R23 code applied only the Kconfig/params-def + R12 D1 five in an
    # explicit "priority" list and left EVERYTHING ELSE to a bare alphabetical
    # shell-glob best-effort pass. That alphabetical order violated several of
    # the patches' own documented "Apply AFTER" headers (and patches/kvm/
    # README.md's "Apply order" section) and HARD-FAILED two patches against a
    # pristine linux-6.6 tree:
    #   * hv-crash-ctl.patch  -- sorts before hv-persona-full.patch ('c'<'p'),
    #     but hunk #2 rewrites the HV_X64_MSR_CRASH_CTL block that
    #     hv-persona-full.patch *adds*; with persona-full not yet applied the
    #     hunk had no context to anchor on -> reject.
    #   * nested-vmx-msr-mask-spr.patch -- sorts before its own base
    #     nested-vmx-msr-mask.patch (the '-spr' suffix collates before '.patch'
    #     because '-' < '.'), so the SPR table extension landed before the
    #     base table it extends existed -> reject.
    # Both were verified reproduced/fixed by applying `patch -p1 -F3` against
    # reduced copies of pristine linux-6.6 arch/x86/kvm.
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
    )

    local -a applied=() already=() skipped=() missing=()
    local rel p base

    # ── SV-031: fail-closed apply with a recoverable pre-apply backup ──────
    # patch(1) edits $kernel_src IN PLACE. The pre-R23 loop logged+skipped on
    # failure (fail-OPEN) and never died, so a genuine reject left a silently
    # half-patched tree that still reported success and later (STEALTHVM_KVM_BUILD=1)
    # built a partially-hardened kvm.ko. We now snapshot every file the bundle
    # can touch into a recoverable backup, and on ANY genuine apply failure
    # restore it (and drop files we newly created) before dying. When the tree
    # is legitimately writable and every patch applies, behaviour is unchanged
    # except a pristine pre-apply backup is retained.
    # (AR-02/AR-28) The writability check and the per-run backup dir
    # ($backup_dir) are created at the top of this function now — before the
    # header is installed — so the configured path is never deleted and the
    # header's pre-existing content is captured in the same snapshot.

    # Unique target paths (post -p1) across every shipped patch (superset of
    # both apply passes below).
    local -a all_targets=() new_targets=()
    local -A seen_target=()
    local pf t
    for pf in "$SCRIPT_DIR/patches/kvm"/*.patch; do
        [[ -e "$pf" ]] || continue
        while IFS= read -r t; do
            [[ -n "$t" ]] || continue
            [[ -n "${seen_target[$t]:-}" ]] && continue
            seen_target["$t"]=1
            all_targets+=("$t")
        done < <(_kvm_patch_targets "$pf")
    done

    # Snapshot existing targets; record not-yet-existing targets so rollback
    # can delete any file a patch newly creates.
    for t in "${all_targets[@]}"; do
        if [[ -f "$kernel_src/$t" ]]; then
            # AR-28: preserve mode/owner/timestamps (cp -p) so rollback restores
            # the operator's original metadata, not a normalized 0644 copy.
            mkdir -p "$backup_dir/$(dirname "$t")" \
                && cp -p "$kernel_src/$t" "$backup_dir/$t" \
                || die "백업 실패: $t (→ $backup_dir)"
        else
            new_targets+=("$t")
        fi
    done
    log_info "  pre-apply backup: ${#all_targets[@]} target(s) snapshotted → $backup_dir"

    # Rollback: restore every snapshotted file, remove files created this run,
    # and remove the header if WE installed it — returning $kernel_src to its
    # exact pre-apply state. Invoked only on a genuine apply failure.
    local rollback_incomplete=0   # AR-28: track whether the tree is truly restored
    _kvm_rollback() {
        local rt
        log_warn "  fail-closed 롤백 수행 (트리를 적용 전 상태로 복원)"
        for rt in "${all_targets[@]}"; do
            [[ -f "$backup_dir/$rt" ]] || continue
            if mkdir -p "$kernel_src/$(dirname "$rt")" \
                 && cp -p "$backup_dir/$rt" "$kernel_src/$rt" 2>/dev/null; then
                log_info "    restored: $rt"
            else
                log_warn "    restore FAILED (manual review): $rt"
                rollback_incomplete=1
            fi
        done
        for rt in "${new_targets[@]}"; do
            [[ -n "$rt" && -f "$kernel_src/$rt" ]] || continue
            # ${var:?} guards: refuse to rm if either expands empty (would
            # otherwise become a top-level path).
            if rm -f "${kernel_src:?}/${rt:?}" 2>/dev/null; then
                log_info "    removed new file: $rt"
            else
                log_warn "    remove FAILED (manual review): $rt"
                rollback_incomplete=1
            fi
        done
        # AR-28: restore the shared header to its exact pre-apply state.
        if (( hdr_backed_up == 1 )) && [[ -f "$hdr_backup" ]]; then
            if cp -p "$hdr_backup" "$hdr_dst" 2>/dev/null; then
                log_info "    restored header (원본): $hdr_dst"
            else
                log_warn "    header restore FAILED (manual review): $hdr_dst"
                rollback_incomplete=1
            fi
        elif (( hdr_installed_by_us == 1 )) && [[ -n "$hdr_dst" && -f "$hdr_dst" ]]; then
            if rm -f "${hdr_dst:?}" 2>/dev/null; then
                log_info "    removed header: $hdr_dst"
            else
                log_warn "    header remove FAILED (manual review): $hdr_dst"
                rollback_incomplete=1
            fi
        fi
    }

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
    scratch="$(mktemp -d "$KVM_BACKUP_PARENT/.probe-XXXXXX")" && cp -r "$backup_dir/." "$scratch/" \
        || { _kvm_rollback; die "적용 여부 판정용 사본 생성 실패 ($KVM_BACKUP_PARENT 하위)"; }
    while IFS= read -r base; do
        in_tree["$base"]=1
    done < <(_kvm_applied_patches "$scratch" "${series[@]}")
    rm -rf "$scratch"

    # pmu-lbr.patch was extended in place (fixed counter 3). On a tree that has an
    # earlier revision the probe above does not find it, and the forward check
    # below does not refuse it either: at -F3 insert-only hunks need no context, so
    # all of them would go in a second time and the build fail on redefinitions.
    if [[ -z "${in_tree[pmu-lbr.patch]:-}" ]] \
        && grep -qs 'stealthvm_pmu_version' "$kernel_src/arch/x86/kvm/x86.c"; then
        _kvm_rollback
        die "이전 버전의 pmu-lbr.patch 가 적용된 트리라 덧적용할 수 없음 — 원본 커널 소스를 다시 풀고 재실행: $kernel_src"
    fi

    pushd "$kernel_src" >/dev/null

    # ── priority pass: R13 G4 Kconfig+params-def + R12 D1a..D1e ──────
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
    # 09's hard-fail contract: roll back to the pre-apply snapshot and die,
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
        _kvm_rollback
        if (( rollback_incomplete == 1 )); then
            die "KVM 패치 실패 + 롤백 불완전 — 트리가 적용 전 상태와 다를 수 있습니다. 백업 $backup_dir 로 수동 복구 후 재시도하세요."
        fi
        die "KVM 패치 적용 실패 (fail-closed) — 트리를 적용 전 상태로 롤백함. 백업: $backup_dir. 위 패치를 수동 검토하세요."
    fi

    log_ok "KVM 패치 요약: applied=${#applied[@]}, already=${#already[@]}, skipped=0, missing=0 (fail-closed OK)"
    log_info "  pre-apply backup retained (복구용): $backup_dir"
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
    local kvm_dir="$STEALTHVM_KERNEL_SRC/arch/x86/kvm" f
    [[ -w "$kvm_dir" ]] \
        || die "KVM 소스 쓰기 불가: $kvm_dir — sed -i 적용 불가 (쓰기 권한/소유권 확인)"

    # The edits go into the tree that gets built, so keep the originals.
    make_run_backup_dir
    mkdir -p "$KVM_RUN_BACKUP/arch/x86/kvm"
    for f in cpuid.c x86.c; do
        [[ -f "$kvm_dir/$f" ]] || continue
        cp -p "$kvm_dir/$f" "$KVM_RUN_BACKUP/arch/x86/kvm/$f" \
            || die "백업 실패: $kvm_dir/$f (→ $KVM_RUN_BACKUP)"
    done

    log_info "패치 1: Hyper-V MaxLeaf 제한"
    if [[ -f "$kvm_dir/cpuid.c" ]]; then
        sed -i 's/entry->eax = HYPERV_CPUID_MAX/entry->eax = HYPERV_CPUID_INTERFACE/' "$kvm_dir/cpuid.c" \
            || die "sed 실패: $kvm_dir/cpuid.c (원본: $KVM_RUN_BACKUP)"
        log_ok "  CPUID MaxLeaf 제한 적용"
    fi

    log_info "패치 2: KVM PV MSR 접근 차단"
    if [[ -f "$kvm_dir/x86.c" ]]; then
        sed -i '/kvm_pv_enforce_cpuid/s/= false/= true/' "$kvm_dir/x86.c" \
            || die "sed 실패: $kvm_dir/x86.c (원본: $KVM_RUN_BACKUP)"
        log_ok "  KVM PV MSR 차단 적용"
    fi

    log_info "패치 3: steal time 비활성"
    if [[ -f "$kvm_dir/x86.c" ]]; then
        if grep -q 'vcpu->arch\.st\.steal\.steal[[:space:]]*=' "$kvm_dir/x86.c"; then
            sed -i 's|\(vcpu->arch\.st\.steal\.steal\s*=\s*\)[^;]*;|\10;|' "$kvm_dir/x86.c" \
                || die "sed 실패: $kvm_dir/x86.c (원본: $KVM_RUN_BACKUP)"
            log_ok "  steal time 비활성 적용"
        else
            log_warn "  x86.c 에 steal.steal anchor 없음 — 커널 버전 확인"
        fi
    fi
    log_info "  수정 전 원본 (복구용): $KVM_RUN_BACKUP"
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
    # AR-31: gather built modules first. The pre-R23 loop `continue`d past every
    # missing .ko and still ran depmod + reported success even with ZERO modules
    # installed. Refuse to touch the running release path on an empty build.
    local ko src
    local -a built=()
    for ko in kvm.ko kvm-intel.ko kvm-amd.ko; do
        src="${kernel_src}/arch/x86/kvm/${ko}"
        [[ -r "$src" ]] && built+=("$ko")
    done
    (( ${#built[@]} > 0 )) \
        || die "설치할 kvm 모듈이 없습니다 ($kernel_src/arch/x86/kvm) — 빌드 산출물 없음. 설치/depmod 중단 (AR-31)"

    # AR-31: verify each built module targets the RUNNING kernel release before
    # copying it into that release's updates/ dir. A module from a different
    # tree/version is rejected at load and could shadow the distro module.
    # fail-closed on a confirmed mismatch; skip only when modinfo is absent.
    if command -v modinfo >/dev/null 2>&1; then
        local vm
        for ko in "${built[@]}"; do
            vm="$(modinfo -F vermagic "${kernel_src}/arch/x86/kvm/${ko}" 2>/dev/null | awk '{print $1}')"
            if [[ -n "$vm" && "$vm" != "$KERNEL_VERSION" ]]; then
                die "모듈 vermagic 불일치: ${ko} 는 '${vm}' 용, 실행 커널은 '${KERNEL_VERSION}' — 릴리스 경로 덮어쓰기 거부 (AR-31)"
            fi
        done
        log_ok "  vermagic 확인: 모든 모듈이 ${KERNEL_VERSION} 대상"
    else
        log_warn "  modinfo 미설치 — vermagic 검증 생략 (설치 모듈이 실행 커널과 일치하는지 수동 확인 필요)"
    fi

    sudo install -d -m 0755 "$dst" || die "모듈 경로 준비 실패: $dst"

    # AR-31: back up any module we are about to overwrite so a mid-install
    # failure can be rolled back (don't leave a mixed-generation module set).
    resolve_backup_parent
    local mod_backup
    local -A existed=()
    sudo mkdir -p "$KVM_BACKUP_PARENT" || die "백업 상위 경로 생성 실패: $KVM_BACKUP_PARENT"
    mod_backup="$(sudo mktemp -d "$KVM_BACKUP_PARENT/modules-XXXXXX")" \
        || die "모듈 백업 경로 생성 실패: $KVM_BACKUP_PARENT"
    for ko in "${built[@]}"; do
        if [[ -L "$dst/$ko" || ( -e "$dst/$ko" && ! -f "$dst/$ko" ) ]]; then
            die "일반 파일이 아닌 모듈 대상: $dst/$ko"
        fi
        if [[ -f "${dst}/${ko}" ]]; then
            sudo cp -p "${dst}/${ko}" "${mod_backup}/${ko}" \
                || die "기존 모듈 백업 실패: ${dst}/${ko} → ${mod_backup} (AR-31)"
            existed[$ko]=1
        fi
    done

    # install can truncate its destination before returning an error.
    local -a touched=()
    local failure="" index_dirty=0 incomplete=0 i
    for ko in "${built[@]}"; do
        src="${kernel_src}/arch/x86/kvm/${ko}"
        touched+=("$ko")
        if ! sudo install -D -m 0644 "$src" "${dst}/${ko}"; then
            failure="install $ko"
            break
        fi
    done

    if [[ -z "$failure" ]] && ! sudo depmod -a "$KERNEL_VERSION"; then
        failure=depmod
        index_dirty=1
    fi
    if [[ -n "$failure" ]]; then
        log_err "$failure 실패 — 모듈 롤백 시작"
        for ((i=${#touched[@]}-1; i>=0; i--)); do
            ko="${touched[i]}"
            if [[ ${existed[$ko]:-0} == 1 ]]; then
                sudo cp -p "$mod_backup/$ko" "$dst/$ko" || { log_err "복원 실패: $ko"; incomplete=1; }
            else
                sudo rm -f "$dst/$ko" || { log_err "신규 파일 제거 실패: $ko"; incomplete=1; }
            fi
        done
        # Never publish a fresh index over a known mixed generation.
        if (( index_dirty && ! incomplete )) && ! sudo depmod -a "$KERNEL_VERSION"; then
            log_err "depmod 재시도 실패: $KERNEL_VERSION"
            incomplete=1
        fi
        (( incomplete == 0 )) || die "KVM 모듈 롤백 불완전 — 모듈과 색인 수동 확인 필요. 백업: $mod_backup"
        die "KVM 모듈 설치 중단 및 롤백 완료. 백업: $mod_backup"
    fi
    log_info "  module backup (복구용): $mod_backup"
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
    # kvm.ko and the vendor modules share structs that the patches change:
    # install all of them together.
    sudo install -D -m 0644 -t /lib/modules/\$(uname -r)/updates \\
        arch/x86/kvm/kvm*.ko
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
#       after build and install both succeeded, so a failed or interrupted run
#       leaves none behind.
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
#       after build and install both succeeded, so a failed or interrupted run
#       leaves none behind.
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
#       build + install both succeeded, so a failed/interrupted run leaves none.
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
#       after build and install both succeeded, so a failed or interrupted run
#       leaves none behind.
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
#       after build + install both succeeded, so a failed/interrupted run leaves
#       none behind.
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

    check_prerequisites
    extract_kvm_source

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

main "$@"
