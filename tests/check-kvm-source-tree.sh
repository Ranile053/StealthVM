#!/usr/bin/env bash
# tests/check-kvm-source-tree.sh -- StealthVM R23 module 08 source-tree gate.
#
# Runs a copy of modules/08-kvm-patch.sh end to end in throwaway directories.
# Host paths in the copy are rewritten to point into the sandbox, sudo, wget and
# uname are stubs, and a small stacked series replaces the shipped patches, so
# nothing is downloaded, installed or built and no host file is touched.
#
#   download  the default config works: the archive is unpacked beside the backup
#             dir, and a rerun reuses the patched tree without changing it
#   select    the tree that is patched: operator-set, then the build tree, then
#             /usr/src; a header-only build tree does not count as sources
#   backup    an overlapping STEALTHVM_KVM_BACKUP_DIR is refused before anything
#             is created; a valid one is used
#   rollback  a patch that fails leaves the tree as it was
#   legacy    the sed edits land in the selected tree and the originals are kept;
#             combining them with PMU_LBR_HARDENING=true is refused
#
# Usage: check-kvm-source-tree.sh [path/to/08-kvm-patch.sh]
# Exit:  0 pass | 1 fail | 2 setup error
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
MOD08="${1:-${REPO_ROOT}/modules/08-kvm-patch.sh}"
KVER="6.6.0-sandbox"

setup_err() { printf 'FAIL: setup: %s\n' "$*" >&2; exit 2; }
for c in patch diff tar sha256sum realpath; do
    command -v "$c" >/dev/null 2>&1 || setup_err "$c not found"
done
[[ -r "$MOD08" ]] || setup_err "missing $MOD08"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/kvm-source-tree.XXXXXX")"
trap 'rm -rf -- "$WORK"' EXIT

# ── Fixture: a tiny kernel tree, its archive, and a stacked patch series ─────
KVM=arch/x86/kvm
TREE="$WORK/tree"
mkdir -p "$TREE/$KVM" "$TREE/include/linux" "$WORK/series"
seq -f 'x86 line %g' 40 >"$TREE/$KVM/x86.c"
printf '%s\n' 'bool kvm_pv_enforce_cpuid = false;' 'vcpu->arch.st.steal.steal = now;' >>"$TREE/$KVM/x86.c"
seq -f 'cpuid line %g' 20 >"$TREE/$KVM/cpuid.c"
echo 'entry->eax = HYPERV_CPUID_MAX;' >>"$TREE/$KVM/cpuid.c"
echo '/* kernel header */' >"$TREE/include/linux/kvm.h"
tar cf "$WORK/src.tar" -C "$WORK" tree
SUM="$(sha256sum "$WORK/src.tar" | awk '{print $1}')"

# mkpatch FILE OLD NEW -- unified diff of OLD -> NEW, labelled as FILE
mkpatch() { diff -u --label "a/$1" --label "b/$1" "$2" "$3" || [[ $? == 1 ]]; }
x86="$TREE/$KVM/x86.c"
{   # Inserted after line 20 with all six context lines drifted: needs fuzz 3.
    printf -- '--- /dev/null\n+++ b/%s/added.c\n@@ -0,0 +1 @@\n+int added;\n' "$KVM"
    sed -E 's/^x86 line (18|19|20|21|22|23)$/drift \1/' "$x86" >"$WORK/a"
    sed '20a first v1' "$WORK/a" >"$WORK/b"
    mkpatch "$KVM/x86.c" "$WORK/a" "$WORK/b"
} >"$WORK/series/1-first.patch"
{   # Rewrites the line the first patch added.
    sed '20a first v1' "$x86" >"$WORK/a"
    sed '20a first v2' "$x86" >"$WORK/b"
    mkpatch "$KVM/x86.c" "$WORK/a" "$WORK/b"
} >"$WORK/series/2-second.patch"
sed '10a extra' "$TREE/$KVM/cpuid.c" >"$WORK/b"   # not in the priority list
mkpatch "$KVM/cpuid.c" "$TREE/$KVM/cpuid.c" "$WORK/b" >"$WORK/series/9-extra.patch"

# ── Sandbox ──────────────────────────────────────────────────────────────────
# Sets S (root), B (module 08's BUILD_DIR) and BT (the kernel's build tree).
sandbox() {
    S="$WORK/$1"; B="$S/opt/stealthvm/build/kvm-patched"; BT="$S/lib/modules/$KVER/build"
    local mod="$S/repo/modules/08-kvm-patch.sh"
    mkdir -p "$S/bin" "$S/repo/modules" "$S/repo/lib" "$S/repo/patches" "$S/repo/include/linux" "$S/usr/src" "$BT"
    cp -r "$WORK/series" "$S/repo/patches/kvm"
    tr -d '\r' <"$REPO_ROOT/lib/common.sh" >"$S/repo/lib/common.sh"
    echo '/* shared header */' >"$S/repo/include/linux/stealthvm-params.h"
    printf '%s\n' 'KVM_PATCH=true' 'detect_distro() { DISTRO=sandbox; }' >"$S/repo/stealthvm.conf"
    printf '#!/bin/sh\nexec "$@"\n' >"$S/bin/sudo"
    printf '#!/bin/sh\necho %s\n' "$KVER" >"$S/bin/uname"
    printf '#!/bin/sh\necho x >>"%s"\nwhile [ $# -gt 0 ]; do [ "$1" = -O ] && cp "%s" "$2"; shift; done\n' \
        "$S/wget.log" "$WORK/src.tar" >"$S/bin/wget"
    chmod +x "$S/bin/"*
    tr -d '\r' <"$MOD08" | sed -E "s#/(opt/stealthvm|lib/modules|usr/src|etc/modprobe\.d)/#$S/\1/#g" | awk '
        /^    local -a priority=\(/ { print; print "patches/kvm/1-first.patch patches/kvm/2-second.patch"; cut = 1; next }
        cut && /^    \)/ { cut = 0 }
        !cut' >"$mod"
    grep -q '^patches/kvm/1-first.patch' "$mod" || setup_err "priority array not found in $MOD08"
    # Never run a copy that still names a host path.
    if grep -v '^[[:space:]]*#' "$mod" | sed "s#$S/##g" | grep -E '(^|[^[:alnum:]_.}/-])/(opt|lib|usr|etc|var)/'; then
        setup_err "module 08 uses a host path this sandbox does not rewrite"
    fi
}

# run [VAR=value ...] -- run the sandboxed module; sets rc, output in $S/log
run() {
    rc=0
    env -i HOME="$S" PATH="$S/bin:$PATH" STEALTHVM_KERNEL_SHA256="$SUM" "$@" \
        bash "$S/repo/modules/08-kvm-patch.sh" >"$S/log" 2>&1 || rc=$?
}

expect() {
    local what="$1"; shift
    if "$@"; then printf 'ok  : %s\n' "$what"; return 0; fi
    printf 'FAIL: %s\n' "$what"
    tail -n 6 "$S/log" | sed 's/^/        /'
}
same()    { diff -r -x '*.orig' -x '*.rej' "$1" "$2" >/dev/null; }
count()   { grep -cF -- "$1" "$2" || true; }
passed()  { [[ "$rc" == 0 ]]; }
refused() { [[ "$rc" != 0 ]]; }
# Whole series present in tree $1, each insertion exactly once.
patched() {
    passed && [[ -f "$1/$KVM/added.c" && "$(count 'first v2' "$1/$KVM/x86.c")" == 1 \
        && "$(count 'first v1' "$1/$KVM/x86.c")" == 0 && "$(count extra "$1/$KVM/cpuid.c")" == 1 ]]
}

# ── Scenarios ────────────────────────────────────────────────────────────────
t_download() {
    sandbox download
    local tree="$B/linux-6.6.0"
    run
    expect "download: default config patches the unpacked archive" patched "$tree"
    expect "download: default backup dir is outside that tree" test -d "$B/kvm-src-backup"
    [[ -d "$tree" ]] || return 0
    echo 'CONFIG_KVM=m' >"$tree/.config"
    cp -r "$tree" "$S/before"
    run
    expect "rerun: every patch is recognised as already applied" grep -q 'applied=0, already=3' "$S/log"
    expect "rerun: tree and .config unchanged" same "$S/before" "$tree"
    expect "rerun: no nested kvm/kvm copy" test ! -e "$B/kvm/kvm"
    expect "rerun: archive not downloaded again" test "$(count x "$S/wget.log")" = 1
}
t_select() {
    sandbox select
    mkdir -p "$BT/$KVM"; : >"$BT/$KVM/Kconfig"
    cp -r "$TREE" "$S/usr/src/linux-$KVER"
    run
    expect "select: header-only build tree is skipped for /usr/src" patched "$S/usr/src/linux-$KVER"
    cp -r "$TREE/." "$BT/"
    run
    expect "select: build tree with sources is the one patched" patched "$BT"
    cp -r "$TREE" "$S/mine"
    run KVM_SRC_DIR="$S/mine"
    expect "select: operator-set tree wins over the build tree" patched "$S/mine"
    expect "select: nothing downloaded" test ! -e "$S/wget.log"
}
t_backup() {
    sandbox backup
    cp -r "$TREE" "$S/mine"; cp -r "$TREE/." "$BT/"
    run STEALTHVM_KERNEL_SRC="$S/mine" STEALTHVM_KVM_BACKUP_DIR="$S/mine/bk/deep"
    expect "backup: overlapping dir is refused" refused
    expect "backup: refused before creating or patching anything" same "$TREE" "$S/mine"
    run STEALTHVM_KERNEL_SRC="$S/mine" STEALTHVM_KVM_BACKUP_DIR="$S/bk"
    expect "backup: valid override is used" patched "$S/mine"
    expect "backup: override holds the originals" cmp -s "$S"/bk/run-*/"$KVM/x86.c" "$TREE/$KVM/x86.c"
}
t_rollback() {
    sandbox rollback
    cp -r "$TREE" "$S/mine"; cp -r "$TREE/." "$BT/"
    printf -- '--- a/%s/x86.c\n+++ b/%s/x86.c\n@@ -5 +5 @@\n-no such line\n+never\n' "$KVM" "$KVM" \
        >"$S/repo/patches/kvm/9-fails.patch"
    run STEALTHVM_KERNEL_SRC="$S/mine"
    expect "rollback: a failing patch fails the run" refused
    expect "rollback: tree restored" same "$TREE" "$S/mine"
}
t_legacy() {
    sandbox legacy
    cp -r "$TREE" "$S/mine"; cp -r "$TREE/." "$BT/"
    run STEALTHVM_KERNEL_SRC="$S/mine" STEALTHVM_KVM_LEGACY_SED=1
    expect "legacy: run succeeds" passed
    expect "legacy: x86.c of the selected tree is edited" \
        test "$(tail -n 2 "$S/mine/$KVM/x86.c")" = $'bool kvm_pv_enforce_cpuid = true;\nvcpu->arch.st.steal.steal = 0;'
    expect "legacy: cpuid.c of the selected tree is edited" \
        grep -q 'entry->eax = HYPERV_CPUID_INTERFACE;' "$S/mine/$KVM/cpuid.c"
    expect "legacy: originals are kept" cmp -s "$B"/kvm-src-backup/run-*/"$KVM/x86.c" "$TREE/$KVM/x86.c"
    cp -r "$S/mine" "$S/before"
    run STEALTHVM_KERNEL_SRC="$S/mine" STEALTHVM_KVM_LEGACY_SED=1 PMU_LBR_HARDENING=true
    expect "legacy: combination with PMU_LBR_HARDENING=true is refused" refused
    expect "legacy: refused before touching the tree" same "$S/before" "$S/mine"
}

# Each scenario has its own sandbox, so they run side by side.
echo "module 08 source-tree gate: $MOD08"
declare -A pid=()
fail=0
for t in download select backup rollback legacy; do
    "t_$t" >"$WORK/$t.out" 2>&1 &
    pid[$t]=$!
done
for t in download select backup rollback legacy; do
    wait "${pid[$t]}" || { rc=$?; echo "FAIL: scenario $t aborted (exit $rc)" >>"$WORK/$t.out"; }
    cat "$WORK/$t.out"
    fail=$(( fail + $(count 'FAIL: ' "$WORK/$t.out") ))
done
if (( fail > 0 )); then
    printf 'FAIL: module 08 source-tree gate: %d issue(s)\n' "$fail" >&2
    exit 1
fi
echo "ok  : module 08 source-tree gate PASS (sandboxed; no kernel build)"
