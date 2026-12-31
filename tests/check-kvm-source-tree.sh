#!/usr/bin/env bash
# tests/check-kvm-source-tree.sh -- StealthVM R23 module 08 source-tree and host gate.
#
# Runs a copy of modules/08-kvm-patch.sh end to end in throwaway directories.
# Host paths in the copy are rewritten to point into the sandbox, a small stacked
# series replaces the shipped patches, and sudo, wget, uname, make, depmod and
# modinfo are stubs, so nothing is downloaded, compiled or loaded and no host file
# is touched.
#
#   download  the default config works: the archive is unpacked beside the backup
#             dir, and a rerun reuses the patched tree without changing it
#   pin       the shipped manifest alone settles the digest: linux-7.3.11.tar.xz
#             passes with the published SHA-256 and fails with any other, even
#             with STEALTHVM_ALLOW_UNVERIFIED_SRC=1; a release without an entry
#             is refused
#   select    the tree that is patched: operator-set, then the build tree, then
#             /usr/src; a header-only build tree does not count as sources
#   backup    an overlapping STEALTHVM_KVM_BACKUP_DIR is refused before anything
#             is created; a valid one is used; a backup that fails leaves the tree
#             alone, the shared header included
#   rollback  a patch that fails, or a signal, leaves the tree as it was
#   legacy    the sed edits land in the selected tree and the originals are kept;
#             a failing edit is rolled back; combining them with
#             PMU_LBR_HARDENING=true is refused
#   install   STEALTHVM_KVM_BUILD=1 replaces modules, depmod index and modprobe.d
#             fragments together, and drops a vendor module of an older build
#   swap-*    whatever stops such a run, all three are as they were before
#
# Usage: check-kvm-source-tree.sh [path/to/08-kvm-patch.sh]
# Exit:  0 pass | 1 fail | 2 setup error
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
MOD08="${1:-${REPO_ROOT}/modules/08-kvm-patch.sh}"
KVER="6.6.0-sandbox"

setup_err() { printf 'FAIL: setup: %s\n' "$*" >&2; exit 2; }
for c in patch diff cmp tar sha256sum realpath cksum; do
    command -v "$c" >/dev/null 2>&1 || setup_err "$c not found"
done
[[ -r "$MOD08" ]] || setup_err "missing $MOD08"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/kvm-source-tree.XXXXXX")"
trap 'rm -rf -- "$WORK"' EXIT
source "$REPO_ROOT/tests/sandbox-tools.sh"; deny_host_tools "$WORK/denied"   # H3

# ── Fixture: a tiny kernel tree, its archive, and a stacked patch series ─────
KVM=arch/x86/kvm
HDR=include/linux/stealthvm-params.h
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

# ── Stubs, shared by all sandboxes ───────────────────────────────────────────
BIN="$WORK/bin"
mkdir "$BIN"
# Every stand-in sources this first. $FAULT and $TERM_AT are shell patterns for
# "<command> <last argument>". The first call that matches $FAULT fails and leaves
# a damaged output file, as a full disk would. The first that matches $TERM_AT
# sends the module a SIGTERM and goes on a second later. $SANDBOX/overlap stays if
# the module did not wait for that.
cat >"$WORK/stub.sh" <<'EOF'
call=${0##*/}
for last; do :; done
call="$call $last"
if [ ! -e "$SANDBOX/fired" ]; then
    case $call in
        $FAULT)
            echo "$call" >"$SANDBOX/fired"
            case $call in cp*|install*|tee*) echo damaged >"$last" ;; esac
            echo "$call: injected failure" >&2
            exit 1 ;;
        $TERM_AT)
            echo "$call" >"$SANDBOX/fired"
            : >"$SANDBOX/overlap"
            kill -TERM "$(cat "$SANDBOX/pid")"
            sleep 1
            grep -qE '롤백 (시작|수행)' "$SANDBOX/log" || rm "$SANDBOX/overlap" ;;
    esac
fi
EOF
stub() {   # NAME: a stub from stdin, after the common part
    { printf '#!/bin/sh\n. "%s"\n' "$WORK/stub.sh"; cat; } >"$BIN/$1"
}
for c in cp install tee rm sed; do
    stub "$c" <<<"exec '$(command -v "$c")' \"\$@\""
done
printf '#!/bin/sh\nexec "$@"\n' >"$BIN/sudo"
printf '#!/bin/sh\necho "${KREL:-%s}"\n' "$KVER" >"$BIN/uname"
# Module 08 runs `sudo chown` on its sandbox build directory. The temporary
# tree is owned by the test runner already; a no-op keeps ownership changes
# away from the host while exercising the same code path.
printf '#!/bin/sh\nexit 0\n' >"$BIN/chown"
stub wget <<EOF
echo x >>"\$SANDBOX/wget.log"
while [ \$# -gt 0 ]; do [ "\$1" = -O ] && cp "$WORK/src.tar" "\$2"; shift; done
EOF
# "Builds" the modules named in $BUILT, by default the full set.
stub make <<'EOF'
for ko in ${BUILT-kvm.ko kvm-intel.ko kvm-amd.ko}; do
    { echo "$ko of the new build"; cat "$SANDBOX/parms"; } >"arch/x86/kvm/$ko" || exit
done
EOF
# The index says which file a name resolves to, and is only right for its modules.
stub depmod <<EOF
cd "\$SANDBOX/lib/modules/$KVER" || exit
for f in \$(printf '%s\\n' updates/*.ko | LC_ALL=C sort); do [ ! -f "\$f" ] || echo "\$f: \$(cksum <"\$f")"; done >modules.dep
EOF
stub modinfo <<EOF
while [ "\$1" != -F ]; do shift; done
mods="\$SANDBOX/lib/modules/$KVER"
found=\$(grep "/\$(echo "\$last" | tr _ -)\\.ko:" "\$mods/modules.dep" 2>/dev/null | cut -d: -f1)
case \$2 in
    vermagic) echo "\${VERMAGIC-$KVER} SMP mod_unload" ;;
    filename) [ -n "\$found" ] && echo "\${SHADOW-\$mods/\$found}" ;;
    parm)     [ -n "\$found" ] && sed -n 's/^parm: //p' "\$mods/\$found" ;;
esac
EOF
chmod +x "$BIN/"*

# ── Sandbox ──────────────────────────────────────────────────────────────────
# Sets S (root), B (module 08's BUILD_DIR), BT (the kernel's build tree) and MODS.
sandbox() {
    S="$WORK/$1"; B="$S/opt/stealthvm/build/kvm-patched"
    MODS="$S/lib/modules/$KVER"; BT="$MODS/build"
    local mod="$S/repo/modules/08-kvm-patch.sh"
    mkdir -p "$S/repo/modules" "$S/repo/lib" "$S/repo/patches" "$S/repo/include/linux" "$S/usr/src" "$BT"
    cp -r "$WORK/series" "$S/repo/patches/kvm"
    tr -d '\r' <"$REPO_ROOT/lib/common.sh" >"$S/repo/lib/common.sh"
    echo '/* shared header */' >"$S/repo/$HDR"
    printf '%s\n' 'KVM_PATCH=true' 'FEATURE_CONTROL_INIT=true' 'detect_distro() { DISTRO=sandbox; }' \
        'detect_cpu() { CPU_TYPE="${HOST_CPU:-intel}"; }' >"$S/repo/stealthvm.conf"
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

# A sandbox whose host has a complete older generation installed: three modules,
# their index and four of the five fragments, one of them edited by the operator.
# The tree to build from is $S/mine.
host() {
    local ko f
    sandbox "$1"
    cp -a "$TREE" "$S/mine"
    printf 'parm: %s:x (bool)\n' cpuid_timing_passthrough stealthvm_vmcall_fallback_ud vm_cr_fidelity \
        debugctl_fidelity feature_control_init >"$S/parms"
    mkdir -p "$MODS/updates" "$S/etc/modprobe.d"
    for ko in kvm.ko kvm-intel.ko kvm-amd.ko; do
        { echo "$ko of the old build"; cat "$S/parms"; } >"$MODS/updates/$ko"
    done
    for f in cpuid16 vmcall svm-msr intel-debugctl; do
        echo "# old $f fragment" >"$S/etc/modprobe.d/kvm-stealthvm-$f.conf"
    done
    echo '# operator comment' >>"$S/etc/modprobe.d/kvm-stealthvm-cpuid16.conf"
    SANDBOX="$S" "$BIN/depmod" -a "$KVER"
    mkdir "$S/before"
    cp -a "$S/etc" "$MODS" "$S/before/"
}

# run [VAR=value ...] -- run the sandboxed module; sets rc, output in $S/log
run() {
    rc=0
    rm -f "$S/fired" "$S/overlap"
    # exec keeps the PID that the stubs send their signal to. The braces put the
    # shell's own "Terminated" message into the log as well.
    { env -i HOME="$S" PATH="$BIN:$PATH" SANDBOX="$S" STEALTHVM_KERNEL_SHA256="$SUM" "$@" \
        bash -c 'echo $$ >"$0"; exec bash "$1"' "$S/pid" "$S/repo/modules/08-kvm-patch.sh"; } >"$S/log" 2>&1 || rc=$?
}

expect() {
    local what="$1"; shift
    if "$@"; then printf 'ok  : %s\n' "$what"; return 0; fi
    printf 'FAIL: %s\n' "$what"
    tail -n 6 "$S/log" | sed 's/^/        /'
}
# Same files with the same content, mode and mtime: patch(1) leftovers count too.
meta()    { ( cd "$1" && find . -type f -printf '%P %m %T@\n' | sort ); }
same()    { diff -r "$1" "$2" >/dev/null && [[ "$(meta "$1")" == "$(meta "$2")" ]]; }
count()   { grep -cF -- "$1" "$2" || true; }
passed()  { [[ "$rc" == 0 ]]; }
refused() { [[ "$rc" != 0 ]]; }
# Stopped by the injected fault or signal, not by something before it.
stopped() { [[ "$rc" == "$1" && -e "$S/fired" ]]; }
# Whole series present in tree $1, each insertion exactly once.
patched() {
    passed && [[ -f "$1/$KVM/added.c" && "$(count 'first v2' "$1/$KVM/x86.c")" == 1 \
        && "$(count 'first v1' "$1/$KVM/x86.c")" == 0 && "$(count extra "$1/$KVM/cpuid.c")" == 1 ]]
}
# Modules, index and fragments are the ones of before the run.
host_same() { diff -r "$S/before/etc" "$S/etc" && diff -r "$S/before/$KVER" "$MODS"; }

# ── Scenarios ────────────────────────────────────────────────────────────────
t_download() {
    sandbox download
    local tree="$B/linux-6.6.0"
    run
    expect "download: default config patches the unpacked archive" patched "$tree"
    expect "download: default backup dir is outside that tree" test -d "$B/kvm-src-backup"
    [[ -d "$tree" ]] || return 0
    echo 'CONFIG_KVM=m' >"$tree/.config"
    cp -a "$tree" "$S/before"
    run
    expect "rerun: every patch is recognised as already applied" grep -q 'applied=0, already=3' "$S/log"
    expect "rerun: tree and .config unchanged" same "$S/before" "$tree"
    expect "rerun: no nested kvm/kvm copy" test ! -e "$B/kvm/kvm"
    expect "rerun: archive not downloaded again" test "$(count x "$S/wget.log")" = 1
}
# A sandbox named $1 for a host that runs kernel $2, with the shipped manifest.
pin_sandbox() {
    sandbox "$1"
    mkdir -p "$S/lib/modules/$2/build"
    tr -d '\r' <"$REPO_ROOT/patches/pinned-sources.sha256" >"$S/repo/patches/pinned-sources.sha256"
}
t_pin() {
    local pin=8113b22d40f3b971283e134e5c666b3ad7f3874d9c1e9bbc0356ca3ff6cfc65e   # kernel.org sha256sums.asc
    local krel=7.3.11-arch1-2 other=7.3.999-arch1-1 allow

    # STEALTHVM_KERNEL_SHA256= (empty) keeps run's override out of the way. No
    # fixture can have the SHA-256 of the real archive; to get it accepted, a
    # stand-in for sha256sum reports the published digest for that one file.
    pin_sandbox pin "$krel"
    mkdir "$S/bin"
    cat >"$S/bin/sha256sum" <<EOF
#!/bin/sh
for last; do :; done
case \$last in
    */linux-7.3.11.tar.xz) echo "$pin  \$last" ;;
    *) exec '$(command -v sha256sum)' "\$@" ;;
esac
EOF
    chmod +x "$S/bin/sha256sum"
    run KREL="$krel" STEALTHVM_KERNEL_SHA256= PATH="$S/bin:$BIN:$PATH"
    expect "pin: the published linux-7.3.11.tar.xz is patched" patched "$B/linux-7.3.11"
    expect "pin: the manifest entry vouched for it" grep -qF "linux-7.3.11.tar.xz SHA-256 검증 통과 ($pin)" "$S/log"

    pin_sandbox pin-bad "$krel"
    for allow in 0 1; do
        run KREL="$krel" STEALTHVM_KERNEL_SHA256= STEALTHVM_ALLOW_UNVERIFIED_SRC="$allow"
        expect "pin: other content is refused (bypass=$allow)" refused
        expect "pin: as a mismatch (bypass=$allow)" grep -qF "SHA-256 불일치 — expected $pin, got $SUM" "$S/log"
    done
    # Searched by content: module 08 unpacks into <tree>.partial before renaming.
    expect "pin: the refused archive is not unpacked" test -z "$(find "$B" -name x86.c)"

    pin_sandbox pin-none "$other"
    run KREL="$other" STEALTHVM_KERNEL_SHA256=
    expect "pin: a release without an entry is refused" refused
    expect "pin: as unpinned" grep -qF "linux-7.3.999.tar.xz 에 pinned SHA-256 없음" "$S/log"
    expect "pin: the unpinned archive is not unpacked" test -z "$(find "$B" -name x86.c)"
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
    cp -a "$TREE" "$S/mine"; cp -r "$TREE/." "$BT/"
    run STEALTHVM_KERNEL_SRC="$S/mine" STEALTHVM_KVM_BACKUP_DIR="$S/mine/bk/deep"
    expect "backup: overlapping dir is refused" refused
    expect "backup: refused before creating or patching anything" same "$TREE" "$S/mine"

    # The I/O error hits the second file. Neither a header that is already there
    # nor its absence may have changed by then.
    run STEALTHVM_KERNEL_SRC="$S/mine" STEALTHVM_KVM_BACKUP_DIR="$S/bk" FAULT="cp $S/bk/run-*/$KVM/x86.c"
    expect "backup: an I/O error stops the run" stopped 1
    expect "backup: no header is left in the tree" same "$TREE" "$S/mine"
    echo '/* operator header */' >"$S/mine/$HDR"
    cp -a "$S/mine" "$S/before"
    run STEALTHVM_KERNEL_SRC="$S/mine" STEALTHVM_KVM_BACKUP_DIR="$S/bk" FAULT="cp $S/bk/run-*/$KVM/x86.c"
    expect "backup: an I/O error stops the run (own header)" stopped 1
    expect "backup: the operator's header is still there" same "$S/before" "$S/mine"
    expect "backup: no partial backup is kept" test -z "$(ls "$S/bk" 2>/dev/null)"

    run STEALTHVM_KERNEL_SRC="$S/mine" STEALTHVM_KVM_BACKUP_DIR="$S/bk"
    expect "backup: valid override is used" patched "$S/mine"
    expect "backup: override holds the originals" cmp -s "$S"/bk/run-*/"$KVM/x86.c" "$TREE/$KVM/x86.c"
    expect "backup: override holds the operator's header" cmp -s "$S"/bk/run-*/"$HDR" "$S/before/$HDR"
}
t_rollback() {
    sandbox rollback
    cp -a "$TREE" "$S/mine"; cp -r "$TREE/." "$BT/"
    echo '/* operator header */' >"$S/mine/$HDR"
    cp -a "$S/mine" "$S/before"
    run STEALTHVM_KERNEL_SRC="$S/mine" TERM_AT="install $S/mine/$HDR"
    expect "rollback: a signal after the header install ends the run" stopped 143
    expect "rollback: it waits for the running command" test ! -e "$S/overlap"
    expect "rollback: tree restored after the signal" same "$S/before" "$S/mine"
    printf -- '--- a/%s/x86.c\n+++ b/%s/x86.c\n@@ -5 +5 @@\n-no such line\n+never\n' "$KVM" "$KVM" \
        >"$S/repo/patches/kvm/9-fails.patch"
    run STEALTHVM_KERNEL_SRC="$S/mine"
    expect "rollback: a failing patch fails the run" refused
    expect "rollback: tree restored" same "$S/before" "$S/mine"
    expect "rollback: reported as complete" grep -q '롤백 완료' "$S/log"
}
t_legacy() {
    sandbox legacy
    cp -a "$TREE" "$S/mine"; cp -r "$TREE/." "$BT/"
    run STEALTHVM_KERNEL_SRC="$S/mine" STEALTHVM_KVM_LEGACY_SED=1 FAULT="sed $S/mine/$KVM/x86.c"
    expect "legacy: a failing edit fails the run" stopped 1
    expect "legacy: the edit before it is rolled back" same "$TREE" "$S/mine"
    run STEALTHVM_KERNEL_SRC="$S/mine" STEALTHVM_KVM_LEGACY_SED=1 STEALTHVM_KVM_BACKUP_DIR="$S/bk"
    expect "legacy: run succeeds" passed
    expect "legacy: x86.c of the selected tree is edited" \
        test "$(tail -n 2 "$S/mine/$KVM/x86.c")" = $'bool kvm_pv_enforce_cpuid = true;\nvcpu->arch.st.steal.steal = 0;'
    expect "legacy: cpuid.c of the selected tree is edited" \
        grep -q 'entry->eax = HYPERV_CPUID_INTERFACE;' "$S/mine/$KVM/cpuid.c"
    expect "legacy: originals are kept" cmp -s "$S"/bk/run-*/"$KVM/x86.c" "$TREE/$KVM/x86.c"
    cp -a "$S/mine" "$S/before"
    run STEALTHVM_KERNEL_SRC="$S/mine" STEALTHVM_KVM_LEGACY_SED=1 PMU_LBR_HARDENING=true
    expect "legacy: combination with PMU_LBR_HARDENING=true is refused" refused
    expect "legacy: refused before touching the tree" same "$S/before" "$S/mine"
}
t_install() {
    local ko conf
    host install
    conf="$S/etc/modprobe.d"
    run KVM_SRC_DIR="$S/mine"
    expect "install: a patch-only run leaves the host alone" host_same
    run KVM_SRC_DIR="$S/mine" STEALTHVM_KVM_BUILD=1 STEALTHVM_KVM_BACKUP_DIR="$S/bk"
    expect "install: full build succeeds" passed
    for ko in kvm.ko kvm-intel.ko kvm-amd.ko; do
        expect "install: $ko is the one just built" cmp "$S/mine/$KVM/$ko" "$MODS/updates/$ko"
    done
    cp "$MODS/modules.dep" "$S/dep"
    SANDBOX="$S" "$BIN/depmod" -a "$KVER"
    expect "install: the index matches the modules" cmp "$S/dep" "$MODS/modules.dep"
    expect "install: all five fragments are written anew" \
        test "$(grep -l '^options kvm' "$conf"/*.conf | wc -l) $(cat "$conf"/*.conf | grep -c '# old')" = "5 0"
    expect "install: the old module is in the backup" cmp "$S"/bk/host-*/kvm.ko "$S/before/$KVER/updates/kvm.ko"
    expect "install: the old fragment is in the backup" \
        cmp "$S"/bk/host-*/kvm-stealthvm-cpuid16.conf "$S/before/etc/modprobe.d/kvm-stealthvm-cpuid16.conf"

    # Only what this host needs is built. The tree still has the kvm-amd.ko of the
    # run above, and so has updates/: neither fits the new kvm.ko.
    run KVM_SRC_DIR="$S/mine" STEALTHVM_KVM_BUILD=1 STEALTHVM_KVM_BACKUP_DIR="$S/bk2" BUILT='kvm.ko kvm-intel.ko'
    expect "install: a build without the other vendor's module succeeds" passed
    expect "install: that vendor's module of the older build is gone" test ! -e "$MODS/updates/kvm-amd.ko"
    expect "install: it is in the backup" test -s "$(echo "$S"/bk2/host-*/kvm-amd.ko)"
    expect "install: no fragment for a module without the parameter" test ! -e "$conf/kvm-stealthvm-svm-msr.conf"
}

# The build runs that must not get through, as "name|what stops it|exit status|
# variables" ("@" is the sandbox root). Each starts from the same older generation.
SWAPS=(
    "make|the build fails|1|FAULT=make modules"
    "fragment|removing the second fragment fails|1|FAULT=rm */kvm-stealthvm-vmcall.conf"
    "backup-conf|backing up a fragment fails|1|FAULT=cp */host-*/kvm-stealthvm-vmcall.conf"
    "backup-ko|backing up a module fails|1|FAULT=cp */host-*/kvm-intel.ko"
    "copy|installing the second module fails|1|FAULT=install */updates/kvm-intel.ko"
    "depmod|depmod fails|1|FAULT=depmod *"
    "writer|writing the last fragment fails|1|FAULT=tee */kvm-stealthvm-intel-debugctl.conf"
    "term-fragment|SIGTERM while a fragment is removed|143|TERM_AT=rm */kvm-stealthvm-vmcall.conf"
    "term-make|SIGTERM during the build|143|TERM_AT=make modules"
    "term-copy|SIGTERM during the module install|143|TERM_AT=install */updates/kvm-intel.ko"
    "no-common|kvm.ko is not built|1|BUILT=kvm-intel.ko kvm-amd.ko"
    "no-vendor|the module of this CPU is not built|1|BUILT=kvm.ko kvm-amd.ko"
    "no-vendor-amd|the same on an AMD host|1|HOST_CPU=amd|BUILT=kvm.ko kvm-intel.ko"
    "release|the modules are for another kernel|1|VERMAGIC=6.5.0"
    "no-release|modinfo cannot read a module|1|FAULT=modinfo */kvm-intel.ko"
    "shadowed|depmod prefers another copy|1|SHADOW=@/repo/lib/common.sh"
)
t_swap() {   # one entry of SWAPS
    local -a f
    IFS='|' read -ra f <<<"${1//@/"$WORK/swap-${1%%|*}"}"
    host "swap-${f[0]}"
    # Left over from an older build: may not stand in for a module that is missing.
    cp "$MODS"/updates/*.ko "$S/mine/$KVM/"
    run KVM_SRC_DIR="$S/mine" STEALTHVM_KVM_BUILD=1 "${f[@]:3}"
    if [[ "${f[3]}" == @(FAULT|TERM_AT)=* ]]; then
        expect "swap-${f[0]}: ${f[1]}: the run stops there" stopped "${f[2]}"
    else
        expect "swap-${f[0]}: ${f[1]}: refused" test "$rc" = "${f[2]}"
    fi
    # Not for make: a rollback leaves the tree it works in alone.
    [[ "${f[3]}" != TERM_AT=* || "${f[0]}" == term-make ]] \
        || expect "swap-${f[0]}: the rollback waits for the running command" test ! -e "$S/overlap"
    expect "swap-${f[0]}: modules, index and fragments are as before" host_same
}

# Each scenario has its own sandbox, so they run side by side.
echo "module 08 source-tree and host gate: $MOD08"
declare -A pid=()
names=(download pin select backup rollback legacy install)
fail=0
for t in "${names[@]}"; do
    "t_$t" >"$WORK/$t.out" 2>&1 &
    pid[$t]=$!
done
for s in "${SWAPS[@]}"; do
    t="swap-${s%%|*}"
    names+=("$t")
    t_swap "$s" >"$WORK/$t.out" 2>&1 &
    pid[$t]=$!
done
for t in "${names[@]}"; do
    wait "${pid[$t]}" || { rc=$?; echo "FAIL: scenario $t aborted (exit $rc)" >>"$WORK/$t.out"; }
    cat "$WORK/$t.out"
    fail=$(( fail + $(count 'FAIL: ' "$WORK/$t.out") ))
done
if (( fail > 0 )); then
    printf 'FAIL: module 08 source-tree and host gate: %d issue(s)\n' "$fail" >&2
    exit 1
fi
echo "ok  : module 08 source-tree and host gate PASS (sandboxed; stub make, no kernel build)"
