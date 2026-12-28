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

# SV-031 helper: emit the post `-p1` target paths of a unified-diff patch, one
# per line, skipping /dev/null (new-file add / delete sentinels). Used by
# apply_r1_r12_patches() to snapshot exactly the files the bundle can touch so
# a failed apply can be rolled back. Target = the non-/dev/null side of each
# file pair; the leading `a/`|`b/` component is stripped to match `patch -p1`.
_kvm_patch_targets() {
    awk '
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
        # SV-062/SV-031: verify the downloaded kernel tarball against a pinned
        # SHA-256 BEFORE unpacking. fail-closed on mismatch; when unpinned the
        # operator must pin it (patches/pinned-sources.sha256 or
        # STEALTHVM_KERNEL_SHA256) or set STEALTHVM_ALLOW_UNVERIFIED_SRC=1.
        local kern_pin
        kern_pin=$(resolve_pinned_sha256 "$kern_tar" STEALTHVM_KERNEL_SHA256)
        verify_source_sha256 "${BUILD_DIR}/${kern_tar}" "$kern_pin" "$kern_tar"
        tar xf "${BUILD_DIR}/${kern_tar}" -C "$BUILD_DIR" --strip-components=1
        arch_kvm_dir="${BUILD_DIR}/arch/x86/kvm"
        # AR-32: the tree we just SHA-256-verified must be the one that is
        # patched AND built. apply_r1_r12_patches() / build_kvm_module() read
        # $STEALTHVM_KERNEL_SRC; the pre-R23 code left it at the (missing or
        # unverified) default, so the integrity check covered an archive that
        # was never actually used. Pin every downstream stage to this verified
        # tree so "verified archive" == "built tree".
        STEALTHVM_KERNEL_SRC="$BUILD_DIR"
        log_ok "  검증된 소스 트리 사용: STEALTHVM_KERNEL_SRC=$BUILD_DIR (AR-32)"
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
#   Patches already applied (per `patch -p1 -R --dry-run`) are reported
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

    local backup_parent="${STEALTHVM_KVM_BACKUP_DIR:-$BUILD_DIR/kvm-src-backup}"
    mkdir -p "$backup_parent" || die "백업 상위 디렉토리 생성 실패: $backup_parent"
    # Refuse a backup location that overlaps the source tree (would snapshot into
    # itself / be clobbered by patching). Compare resolved absolute prefixes.
    local _ks_abs _bp_abs
    _ks_abs="$(cd "$kernel_src" 2>/dev/null && pwd -P)" || _ks_abs="$kernel_src"
    _bp_abs="$(cd "$backup_parent" 2>/dev/null && pwd -P)" || _bp_abs="$backup_parent"
    if [[ "$_bp_abs" == "$_ks_abs" || "$_bp_abs" == "$_ks_abs"/* || "$_ks_abs" == "$_bp_abs"/* ]]; then
        die "백업 경로가 커널 소스와 중첩됩니다 (backup=$_bp_abs, src=$_ks_abs) — 다른 STEALTHVM_KVM_BACKUP_DIR 지정"
    fi
    local backup_dir
    backup_dir="$(mktemp -d "$backup_parent/run-$(date +%Y%m%d-%H%M%S)-XXXXXX")" \
        || die "백업 디렉토리 생성 실패 ($backup_parent 하위)"
    log_info "  per-run backup dir: $backup_dir (이전 세대는 보존)"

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
        patches/kvm/tsc-adjust-multisocket.patch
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
        patches/kvm/invd-wbinvd-fidelity.patch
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

    # ── catch-all pass: any *future* patch not in the ordered list above.
    #    After R23 every shipped patch is listed in `priority`, so this loop
    #    is a no-op on the current tree; it exists only so a newly-dropped-in
    #    patches/kvm/*.patch still gets applied (best-effort, sorted glob)
    #    without a module edit. ──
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

    sudo install -d -m 0755 "$dst"

    # AR-31: back up any module we are about to overwrite so a mid-install
    # failure can be rolled back (don't leave a mixed-generation module set).
    local mod_backup="${STEALTHVM_KVM_BACKUP_DIR:-$BUILD_DIR/kvm-src-backup}/modules-$(date +%Y%m%d-%H%M%S)-$$"
    sudo mkdir -p "$mod_backup"
    for ko in "${built[@]}"; do
        if [[ -f "${dst}/${ko}" ]]; then
            sudo cp -p "${dst}/${ko}" "${mod_backup}/${ko}" \
                || die "기존 모듈 백업 실패: ${dst}/${ko} → ${mod_backup} (AR-31)"
        fi
    done

    local -a installed=()
    for ko in "${built[@]}"; do
        src="${kernel_src}/arch/x86/kvm/${ko}"
        if sudo install -D -m 0644 "$src" "${dst}/${ko}"; then
            installed+=("$ko")
            log_ok "  installed ${dst}/${ko}"
        else
            log_err "  설치 실패: ${ko} — 이미 설치한 모듈 롤백 수행"
            local r
            for r in "${installed[@]}"; do
                if [[ -f "${mod_backup}/${r}" ]]; then
                    sudo cp -p "${mod_backup}/${r}" "${dst}/${r}" 2>/dev/null || log_warn "    복원 실패: ${r}"
                else
                    sudo rm -f "${dst}/${r}" 2>/dev/null || true   # we created it this run
                fi
            done
            die "KVM 모듈 설치 중단 (fail-closed) — 백업 $mod_backup 에서 복원 시도함 (AR-31)"
        fi
    done

    sudo depmod -a "$KERNEL_VERSION"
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

main() {
    # Before the KVM_PATCH gate and before anything that can die, so that a
    # switched-off or stale cpuid16 fragment is gone however this run ends.
    prune_cpuid16_modprobe

    if [[ "${KVM_PATCH:-false}" != "true" ]]; then
        log_info "KVM 소스 패치 비활성 (KVM_PATCH=false 로 설정됨; 표준 프로필 기본값은 true)"
        log_info "비활성 시 kvm=off + hv_vendor_id + ignore_msrs 만으로는 R23 커널측 충실도(0x15/0x16·RDTSC·INVD/WBINVD)가 적용되지 않음"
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
        remove_cpuid16_modprobe "kvm.ko 교체 전 무효화 (빌드·설치 성공 시 다시 기록)"
        # AR-29: propagate build failure. The pre-R23 `build && install` made a
        # failed build short-circuit silently; main then fell through to the
        # completion banner and returned 0, reporting success on a broken build.
        build_kvm_module || die "KVM 모듈 빌드 실패 — 설치/완료 보고 중단 (위 make 오류 확인)"
        install_and_reload
        write_cpuid16_modprobe
    else
        log_info "STEALTHVM_KVM_BUILD=0 (review-only; 표준 프로필 기본값은 1) — build/install 생략. STEALTHVM_KVM_BUILD=1 로 실행 시 make + install + depmod 수행"
        if [[ "${CPUID_TIMING_PASSTHROUGH:-true}" == "true" && ! -e "$CPUID16_MODPROBE_CONF" ]]; then
            log_info "CPUID 0x15/0x16 forwarding: 이번 실행은 $CPUID16_MODPROBE_CONF 를 쓰지 않음 — 패치된 kvm.ko 를 빌드·설치한 뒤 활성화됨 (STEALTHVM_KVM_BUILD=1 로 재실행)"
            log_info "  수동으로 빌드·설치한 경우에는 그 뒤 위 파일에 'options kvm cpuid_timing_passthrough=1' 을 직접 기록"
        fi
    fi

    print_config_hint

    log_step "완료"
    log_warn "KVM 모듈 교체 후 반드시 재부팅 또는 modprobe 재장전"
    log_warn "커널 업데이트 시 재빌드 필요"
}

main "$@"
