#!/usr/bin/env bash
# tests/check-qemu-memory-rebuild.sh -- StealthVM module 14 host-change gate.
#
# Runs a copy of modules/14-memory-layout-hardening.sh end to end in throwaway
# directories. Host paths in the copy are rewritten to point into the sandbox, two
# small patches replace patches/qemu-memory, and sudo, make and systemctl are
# stubs, so nothing is compiled and no host file or service is touched.
#
#   fresh     the patches are applied, QEMU is rebuilt and installed, the manifest
#             names the new binary, and libvirtd runs with the new settings; a
#             rerun changes nothing
#   by09      a tree that module 09 patched and built is neither patched twice nor
#             rebuilt; if it has only the first patch, the second one is added
#   stale     a manifest that does not match the installed binary is renewed
#   nobuild   QEMU_ACPI_BUILD=false leaves the QEMU tree and install alone
#   first     a failed first run leaves nothing behind
#   mismatch  a patch that does not fit the tree stops the run
#   unready   so does a tree that module 09 did not get through
#   undo-*    whatever stops a run, the env file, the overlay, the installed QEMU
#             with its manifest, the patched sources and libvirtd are as before
#   broken    a rollback that fails itself says so and keeps the saved copies
#   module09  its failed install leaves no manifest that still looks valid, and it
#             marks only a tree as ready that got through all of its steps
#   pin       fetch_qemu_source() of module 09 with the shipped manifest: the
#             default release is unpacked with the pinned SHA-256; other content,
#             downloaded or already there, is refused, even with
#             STEALTHVM_ALLOW_UNVERIFIED_SRC=1; a release without an entry needs
#             a matching STEALTHVM_QEMU_SHA256 or that bypass; a refused archive
#             is not unpacked
#
# Usage: check-qemu-memory-rebuild.sh [path/to/14-*.sh [path/to/09-*.sh]]
# Exit:  0 pass | 1 fail | 2 setup error
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
MOD14="${1:-${REPO_ROOT}/modules/14-memory-layout-hardening.sh}"
MOD09="${2:-${REPO_ROOT}/modules/09-qemu-acpi-hardening.sh}"

setup_err() { printf 'FAIL: setup: %s\n' "$*" >&2; exit 2; }
for c in patch diff cmp find sha256sum tar; do
    command -v "$c" >/dev/null 2>&1 || setup_err "$c not found"
done
for f in "$MOD14" "$MOD09"; do [[ -r "$f" ]] || setup_err "missing $f"; done

WORK="$(mktemp -d "${TMPDIR:-/tmp}/qemu-memory.XXXXXX")"
trap 'rm -rf -- "$WORK"' EXIT

# ── Fixture: a two-file source tree, plain and patched, and the patch series ─
PC=hw/i386/pc.c
Q35=hw/pci-host/q35.c
mkdir -p "$WORK/plain/hw/i386" "$WORK/plain/hw/pci-host" "$WORK/series" "$WORK/bin"
seq -f 'pc line %g' 40 >"$WORK/plain/$PC"
seq -f 'q35 line %g' 40 >"$WORK/plain/$Q35"
printf '#!/bin/sh\n' >"$WORK/plain/configure"
# mkpatch FILE OLD NEW -- unified diff of OLD -> NEW, labelled as FILE
mkpatch() { diff -u --label "a/$1" --label "b/$1" "$2" "$3" || [[ $? == 1 ]]; }
sed '20a stealthvm_e820_apply v1' "$WORK/plain/$PC" >"$WORK/a"
sed '20a stealthvm_e820_apply v2' "$WORK/plain/$PC" >"$WORK/b"
sed 's/^q35 line 20$/stealthvm_apply_q35_env/' "$WORK/plain/$Q35" >"$WORK/c"
mkpatch "$PC" "$WORK/plain/$PC" "$WORK/a" >"$WORK/series/e820-normalize.patch"
{   # Stacked: also rewrites the line that the first patch adds. The other hunk
    # replaces a line, because at fuzz 3 one that only inserts fits any tree.
    mkpatch "$PC" "$WORK/a" "$WORK/b"
    mkpatch "$Q35" "$WORK/plain/$Q35" "$WORK/c"
} >"$WORK/series/pci-hole-randomize.patch"
cp -r "$WORK/plain" "$WORK/half"; cp "$WORK/a" "$WORK/half/$PC"
cp -r "$WORK/plain" "$WORK/patched"; cp "$WORK/b" "$WORK/patched/$PC"; cp "$WORK/c" "$WORK/patched/$Q35"

# ── Stubs, shared by all sandboxes ───────────────────────────────────────────
BIN="$WORK/bin"
# Every stand-in sources this first. The variables are shell patterns for
# "<command> <last argument>" ("systemctl <verb>"). The first call that matches
# $FAULT fails and leaves its work half done, every call that matches $BROKEN
# fails, and the first that matches $TERM_AT sends the module a SIGTERM and goes on
# a second later. $SANDBOX/overlap stays if the module did not wait for that.
cat >"$WORK/stub.sh" <<'EOF'
call=${0##*/}
for last; do :; done
[ "$call" != systemctl ] || last=$1
call="$call $last"
case $call in $BROKEN) echo "$call: injected failure" >&2; exit 1 ;; esac
if [ ! -e "$SANDBOX/fired" ]; then
    case $call in
        $FAULT)
            echo "$call" >"$SANDBOX/fired"
            case $call in
                cp*|tee*)       echo damaged >"$last" ;;
                patch*)         echo damaged >"$2/hw/i386/pc.c" ;;
                'make install') echo damaged >"$SANDBOX/opt/stealthvm/qemu-acpi/bios.bin" ;;
                *restart)       rm -f "$SANDBOX/libvirtd/running" ;;
            esac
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
for c in cp tee patch; do
    stub "$c" <<<"exec '$(command -v "$c")' \"\$@\""
done
printf '#!/bin/sh\nexec "$@"\n' >"$BIN/sudo"
printf '#!/bin/sh\nexit 1\n' >"$BIN/systemd-detect-virt"
# The "binary" is the sources it was built from. Like the real make, this one goes
# by file times. An install replaces the firmware first and the binary last, and
# keeps a copy of the manifest that a hard kill would leave at that point.
stub make <<'EOF'
[ "$1" != -C ] || cd "$2" || exit
if ! [ qemu -nt ../hw/i386/pc.c ] || ! [ qemu -nt ../hw/pci-host/q35.c ]; then
    echo compiled >>"$SANDBOX/make.log"
    { echo '#!/bin/sh'; cat ../hw/i386/pc.c ../hw/pci-host/q35.c; } >qemu
fi
[ "$last" = install ] || exit 0
out=$SANDBOX/opt/stealthvm/qemu-acpi
cat "$out/.qemu-acpi-manifest" >"$SANDBOX/killed" 2>/dev/null
mkdir -p "$out/bin" && echo "firmware $$" >"$out/bios.bin"
rm -f "$out/bin/qemu-system-x86_64"
[ -n "$NO_BINARY" ] || { cat qemu >"$out/bin/qemu-system-x86_64" && chmod 755 "$out/bin/qemu-system-x86_64"; }
EOF
# libvirtd/loaded is the overlay as systemd last read it, libvirtd/running what the
# daemon was started with. The latter is missing while the daemon is stopped.
stub systemctl <<'EOF'
cd "$SANDBOX/libvirtd" || exit
echo "$1" >>../calls
case $1 in
    is-active)     [ -e running ] ;;
    daemon-reload) cat "$SANDBOX"/etc/systemd/system/libvirtd.service.d/*.conf >loaded 2>/dev/null || : ;;
    try-restart)   [ ! -e running ] || cat loaded "$SANDBOX/opt/stealthvm/memlayout.env" >running ;;
    restart)       cat loaded "$SANDBOX/opt/stealthvm/memlayout.env" >running ;;
esac
EOF
chmod +x "$BIN/"*

# ── Sandbox ──────────────────────────────────────────────────────────────────
# Sets S (root), OPT, SRC (the QEMU tree), OUT (the QEMU install), QEMU (its binary)
# and CONF (the overlay).
sandbox() {
    S="$WORK/$1"; OPT="$S/opt/stealthvm"
    SRC="$OPT/build/qemu-acpi/qemu-1.0"; OUT="$OPT/qemu-acpi"; QEMU="$OUT/bin/qemu-system-x86_64"
    CONF="$S/etc/systemd/system/libvirtd.service.d/50-stealthvm-memlayout.conf"
    local mod="$S/repo/modules/14-memory-layout-hardening.sh"
    mkdir -p "$S/repo/modules" "$S/repo/lib" "$S/repo/patches" "$S/etc" "$S/tmp" "$S/libvirtd"
    cp -r "$WORK/series" "$S/repo/patches/qemu-memory"
    tr -d '\r' <"$REPO_ROOT/lib/common.sh" >"$S/repo/lib/common.sh"
    printf '%s\n' MEMLAYOUT_HARDENING=true QEMU_ACPI_VERSION=1.0 ': "${QEMU_ACPI_BUILD=true}"' \
        >"$S/repo/stealthvm.conf"
    echo sandbox-machine-id >"$S/etc/machine-id"
    tr -d '\r' <"$MOD14" | sed -E "s#/(opt/stealthvm|etc)/#$S/\1/#g" >"$mod"
    # Never run a copy that still names a host path.
    if grep -v '^[[:space:]]*#' "$mod" | sed "s#$S/##g" | grep -E '(^|[^[:alnum:]_.}/-])/(opt|lib|usr|etc|var)/'; then
        setup_err "module 14 uses a host path this sandbox does not rewrite"
    fi
}
source_tree() {   # NAME: plain, half or patched; prepared by module 09, not built
    mkdir -p "${SRC%/*}"
    cp -a "$WORK/$1" "$SRC"
    mkdir "$SRC/build"
    : >"$SRC/.stealthvm-ready"
}
record() {   # as module 09 writes it
    printf '%s\n' "qemu_acpi_binary=$QEMU" "qemu_acpi_sha256=$(sha256sum <"$QEMU" | cut -d' ' -f1)" \
        qemu_acpi_version=1.0 recorded_at=before >"$OUT/.qemu-acpi-manifest"
}
# A sandbox whose host has an older generation deployed: QEMU built from source
# tree $2 and recorded, the settings of another month, an overlay edited by the
# operator, and libvirtd running with these.
host() {
    sandbox "$1"
    source_tree "$2"
    SANDBOX="$S" "$BIN/make" -C "$SRC/build" install
    record
    printf '%s\n' 'MEMLAYOUT_MONTH="200001"' '# operator comment' >"$OPT/memlayout.env"
    mkdir -p "${CONF%/*}"
    echo '# operator overlay' >"$CONF"
    for c in daemon-reload restart; do SANDBOX="$S" "$BIN/systemctl" "$c"; done
    remember
}
remember() {
    rm -rf "$S/before" "$S/calls" "$S/make.log"
    mkdir "$S/before"
    cp -a "$S/opt" "$S/etc" "$S/libvirtd" "$S/before/"
}

# run [VAR=value ...] -- run the sandboxed module; sets rc, output in $S/log
run() {
    rc=0
    rm -f "$S/fired" "$S/calls" "$S/overlap"
    # exec keeps the PID that the stubs send their signal to. The braces put the
    # shell's own "Terminated" message into the log as well.
    { env -i HOME="$S" PATH="$BIN:$PATH" TMPDIR="$S/tmp" SANDBOX="$S" "$@" \
        bash -c 'echo $$ >"$0"; exec bash "$1"' "$S/pid" "$S/repo/modules/14-memory-layout-hardening.sh"; } \
        >"$S/log" 2>&1 || rc=$?
}

expect() {
    local what="$1"; shift
    if "$@"; then printf 'ok  : %s\n' "$what"; return 0; fi
    printf 'FAIL: %s\n' "$what"
    tail -n 6 "$S/log" | sed 's/^/        /'
}
count()    { grep -cF -- "$1" "$2" || true; }
passed()   { [[ "$rc" == 0 ]]; }
refused()  { [[ "$rc" != 0 ]]; }
# Stopped by the injected fault or signal, not by something before it.
stopped()  { [[ "$rc" == "$1" && -e "$S/fired" ]]; }
# No saved copies, scratch directories or patch(1) leftovers.
tidy()     { [[ -z "$(ls -A "$S/tmp"; find "$S/opt" -name 'memlayout-undo.*' -o -name '*.orig' -o -name '*.rej')" ]]; }
# Mode and mtime of every file outside the QEMU build area.
meta()     { ( cd "$1" && find opt etc -path opt/stealthvm/build -prune -o -type f -printf '%p %m %T@\n' | sort ); }
same_src() { diff -r -x build "$S/before/${SRC#"$S/"}" "$SRC"; }
same_out() { diff -r "$S/before/${OUT#"$S/"}" "$OUT"; }
undone() {
    diff -r -x build "$S/before/opt" "$S/opt" && diff -r "$S/before/etc" "$S/etc" \
        && diff <(meta "$S/before") <(meta "$S") && same_src && diff -r "$S/before/libvirtd" "$S/libvirtd" && tidy
}
# Tree or binary $1 has both patches, each insertion exactly once.
patched()  { [[ "$(cat "$@" | grep '^stealthvm_')" == $'stealthvm_e820_apply v2\nstealthvm_apply_q35_env' ]]; }
# The manifest names the binary that is installed.
recorded() {
    [[ -s "$QEMU" && "$(grep -v '^recorded_at=' "$OUT/.qemu-acpi-manifest")" == "qemu_acpi_binary=$QEMU
qemu_acpi_sha256=$(sha256sum <"$QEMU" | cut -d' ' -f1)
qemu_acpi_version=1.0" ]]
}
# libvirtd was started with the overlay and the settings that are in place now, and
# those are of this run.
in_use()   {
    cat "$CONF" "$OPT/memlayout.env" | cmp - "$S/libvirtd/running" \
        && grep -q "^EnvironmentFile=-$OPT/memlayout.env" "$CONF" \
        && grep -q "^MEMLAYOUT_MONTH=\"$(date -u +%Y%m)\"" "$OPT/memlayout.env"
}

# ── Scenarios ────────────────────────────────────────────────────────────────
t_fresh() {
    host fresh plain
    run
    expect "fresh: run succeeds" passed
    expect "fresh: both patches are in the tree" patched "$SRC/$PC" "$SRC/$Q35"
    expect "fresh: the installed QEMU is built from it" patched "$QEMU"
    expect "fresh: the manifest names that QEMU" recorded
    expect "fresh: during the install it vouched for no binary" grep -qx 'qemu_acpi_sha256=invalid' "$S/killed"
    expect "fresh: libvirtd runs with the new settings" in_use
    expect "fresh: nothing is left over" tidy
    remember
    run
    expect "fresh: a rerun succeeds" passed
    expect "fresh: a rerun compiles nothing" test ! -e "$S/make.log"
    expect "fresh: a rerun leaves the tree as it is" same_src
    expect "fresh: a rerun leaves the installed QEMU as it is" same_out
}
t_by09() {
    host by09 patched
    run
    expect "by09: run succeeds" passed
    expect "by09: the tree is not patched twice" same_src
    expect "by09: a current QEMU is not reinstalled" same_out
    expect "by09: libvirtd runs with the new settings" in_use
    host by09-half half
    run
    expect "by09: run succeeds with only the first patch in the tree" passed
    expect "by09: the second one is added" patched "$SRC/$PC" "$SRC/$Q35"
    expect "by09: the installed QEMU has both" patched "$QEMU"
    expect "by09: the manifest names that QEMU" recorded
}
t_stale() {
    host stale patched
    printf '# reinstalled without a record\n' >>"$QEMU"
    run
    expect "stale: a QEMU that is not the recorded one is replaced" patched "$QEMU"
    expect "stale: the manifest names the new one" recorded
    sed -i 's/^qemu_acpi_sha256=.*/qemu_acpi_sha256=invalid/' "$OUT/.qemu-acpi-manifest"
    run
    expect "stale: the manifest of an interrupted install is renewed" recorded
    rm "$OUT/.qemu-acpi-manifest"
    run
    expect "stale: a missing manifest is written" recorded
}
t_nobuild() {
    host nobuild plain
    run QEMU_ACPI_BUILD=false
    expect "nobuild: run succeeds" passed
    expect "nobuild: the tree is not patched" same_src
    expect "nobuild: the installed QEMU is left alone" same_out
    expect "nobuild: libvirtd runs with the new settings" in_use
}
t_first() {
    sandbox first
    nothing() { [[ -z "$(ls -A "$OPT" | grep -vx build)" && ! -e "$CONF" && ! -e "$S/libvirtd/running" ]] && tidy; }
    run
    expect "first: a run without QEMU sources fails" refused
    expect "first: it leaves no settings behind" nothing
    source_tree plain
    run FAULT='systemctl daemon-reload'
    expect "first: a failure in the last step stops the run" stopped 1
    expect "first: it leaves no settings and no QEMU behind" nothing
    run
    expect "first: the next run succeeds" passed
    expect "first: the manifest names the installed QEMU" recorded
    expect "first: a stopped libvirtd is not started" test ! -e "$S/libvirtd/running"
}
t_mismatch() {
    host mismatch plain
    sed -i 's/^q35 line/other line/' "$SRC/$Q35"
    remember
    run
    expect "mismatch: a patch that does not fit fails the run" refused
    expect "mismatch: the output of patch(1) is shown" grep -q 'FAILED' "$S/log"
    expect "mismatch: everything is as before, the first patch included" undone
    expect "mismatch: libvirtd is not touched" test "$(cat "$S/calls")" = is-active
}
t_unready() {
    host unready plain
    rm "$SRC/.stealthvm-ready"
    remember
    run
    expect "unready: a tree that module 09 did not finish is not built" refused
    expect "unready: everything is as before" undone
}
t_broken() {
    host broken plain
    run FAULT='make install' BROKEN="cp $OPT/memlayout.env"
    expect "broken: the failed install stops the run" stopped 1
    expect "broken: the incomplete rollback is reported" grep -q '롤백 불완전' "$S/log"
    expect "broken: the saved copy is kept" \
        cmp "$S/before/opt/stealthvm/memlayout.env" "$(echo "$OPT"/memlayout-undo.*)$OPT/memlayout.env"
    expect "broken: the installed QEMU is restored all the same" same_out
}

# The runs that must not get through, as "name|what stops it|exit status|variable".
UNDO=(
    "env|writing the settings fails|1|FAULT=tee */memlayout.env"
    "patch|a patch stops half way|1|FAULT=patch --forward"
    "make|the build fails|1|FAULT=make -j*"
    "save|saving the installed QEMU fails|1|FAULT=cp */memlayout-undo.*/qemu-acpi"
    "manifest|writing the manifest fails|1|FAULT=tee */.qemu-acpi-manifest"
    "install|the install stops half way|1|FAULT=make install"
    "no-binary|the install has no binary|1|NO_BINARY=1"
    "overlay|writing the overlay fails|1|FAULT=tee */50-stealthvm-memlayout.conf"
    "reload|systemd cannot reload|1|FAULT=systemctl daemon-reload"
    "restart|libvirtd does not come back|1|FAULT=systemctl try-restart"
    "term-make|SIGTERM during the build|143|TERM_AT=make -j*"
    "term-install|SIGTERM during the install|143|TERM_AT=make install"
    "term-restart|SIGTERM during the restart|143|TERM_AT=systemctl try-restart"
)
t_undo() {   # one entry of UNDO
    local -a f
    IFS='|' read -ra f <<<"$1"
    local n="undo-${f[0]}"
    host "$n" plain
    run "${f[3]}"
    if [[ "${f[3]}" == @(FAULT|TERM_AT)=* ]]; then
        expect "$n: ${f[1]}: the run stops there" stopped "${f[2]}"
    else
        expect "$n: ${f[1]}: refused" test "$rc" = "${f[2]}"
    fi
    [[ "${f[3]}" != TERM_AT=* ]] || expect "$n: the rollback waits for the running command" test ! -e "$S/overlap"
    expect "$n: everything is as before" undone
    [[ "$n" == *@(reload|restart) ]] \
        || expect "$n: libvirtd is not touched" test "$(cat "$S/calls")" = is-active
    # Objects of the patched sources are newer than the original sources.
    SANDBOX="$S" "$BIN/make" -C "$SRC/build" install
    expect "$n: the next build is made from the restored sources" \
        cmp "$S/before/${QEMU#"$S/"}" "$QEMU"
}

# Function $2 of script $1. awk reads the file itself: it exits early, which
# under pipefail would fail a pipeline whose writer is still busy.
fn() { awk -v start="$2() {" '{ sub(/\r$/, "") } $0 == start { p = 1 } p; p && /^}/ { exit }' "$1"; }
# Modules 09 and 14 install to the same place, so they have to keep one record.
t_module09() {
    host module09 plain
    { printf '%s\n' 'set -euo pipefail' 'die() { echo "$*" >&2; exit 1; }' 'log_step() { :; }' \
          'log_ok() { :; }' 'log_info() { :; }' QEMU_VERSION=1.0 "QEMU_DIR='$SRC'" "OUTPUT_DIR='$OUT'" "BUILD_DIR='${SRC%/*}'"
      fn "$MOD09" write_qemu_manifest
      fn "$MOD09" build_qemu
      echo build_qemu
    } >"$S/repo/modules/14-memory-layout-hardening.sh"
    chmod +x "$SRC/configure"
    run FAULT='make install'
    expect "module09: a failing install stops the run" stopped 1
    expect "module09: its manifest does not vouch for the mixed install" eval '! recorded'
    run
    expect "module09: a good install succeeds" passed
    expect "module09: the manifest names the installed QEMU" recorded
    expect "module09: module 14 writes the same record" \
        test "$(fn "$MOD14" write_qemu_manifest)" = "$(fn "$MOD09" write_qemu_manifest)"

    # main() with stand-ins for the steps. The ones that change the sources must not
    # see a marker, not even that of an earlier run; the build must.
    { printf '%s\n' 'set -euo pipefail' "QEMU_DIR='$SRC'" "OUTPUT_DIR='$OUT'" QEMU_ACPI_BUILD=true
      printf '%s() { :; }\n' log_step log_ok log_info log_warn resolve_waet_policy \
          resolve_iommu_acpi_policy resolve_ich9_profile install_build_deps select_qemu_patches fetch_qemu_source
      printf '%s() { [[ ! -e "$QEMU_DIR/.stealthvm-ready" && "${STOP:-}" != "$FUNCNAME" ]]; }\n' \
          apply_autovirt_base apply_stealthvm_acpi run_spoof_acpi
      echo 'build_qemu() { [[ -e "$QEMU_DIR/.stealthvm-ready" ]]; }'
      fn "$MOD09" main
      echo main
    } >"$S/repo/modules/14-memory-layout-hardening.sh"
    run STOP=run_spoof_acpi
    expect "module09: a run that stops at the last source step fails" refused
    expect "module09: it leaves the tree unmarked" test ! -e "$SRC/.stealthvm-ready"
    run
    expect "module09: a tree that got through is marked for the build" passed
}

# A sandbox named $1 that runs fetch_qemu_source() of module 09, with its version
# default, the real lib/common.sh and the shipped manifest. wget delivers a small
# stand-in archive with the digest SUM, which differs from sandbox to sandbox (tar
# stores the time); BUILD is where it is saved and unpacked.
pin_sandbox() {
    local version
    sandbox "$1"
    BUILD="$OPT/build/qemu-acpi"
    version=$(grep -m1 '^QEMU_VERSION=' "$MOD09" | tr -d '\r') || setup_err "no QEMU_VERSION in $MOD09"
    tr -d '\r' <"$REPO_ROOT/patches/pinned-sources.sha256" >"$S/repo/patches/pinned-sources.sha256"
    { printf '%s\n' "source '$S/repo/lib/common.sh'" "$version" "BUILD_DIR='$BUILD'" \
          'QEMU_DIR="$BUILD_DIR/qemu-$QEMU_VERSION"'
      fn "$MOD09" fetch_qemu_source
      echo fetch_qemu_source
    } >"$S/repo/modules/14-memory-layout-hardening.sh"
    mkdir -p "$S/bin" "$S/upstream/qemu-11.0.3"
    echo 11.0.3 >"$S/upstream/qemu-11.0.3/VERSION"
    tar -cf "$S/archive.tar" -C "$S/upstream" qemu-11.0.3
    SUM=$(sha256sum <"$S/archive.tar" | cut -d' ' -f1)
    printf '#!/bin/sh\nwhile [ $# -gt 0 ]; do [ "$1" = -O ] && cp "%s" "$2"; shift; done\n' \
        "$S/archive.tar" >"$S/bin/wget"
    printf '#!/bin/sh\nexit 0\n' >"$S/bin/chown"    # no ownership changes on the host
    chmod +x "$S/bin/"*
}
# Anywhere in the sandbox, so that a staging directory counts too.
unpacked() { [[ -n "$(find "$S" -path "$S/upstream" -prune -o -name VERSION -print)" ]]; }
t_pin() {
    local pin=da5fcffc32762820568b828ed430a728864d34d50b6d2f30358597760cbb0523   # signed qemu.org release
    local allow

    # No fixture can have the SHA-256 of the real archive; to get it accepted, a
    # stand-in for sha256sum reports the pinned digest for that one file.
    pin_sandbox pin
    cat >"$S/bin/sha256sum" <<EOF
#!/bin/sh
for last; do :; done
case \$last in
    */qemu-11.0.3.tar.xz) echo "$pin  \$last" ;;
    *) exec '$(command -v sha256sum)' "\$@" ;;
esac
EOF
    chmod +x "$S/bin/sha256sum"
    run PATH="$S/bin:$BIN:$PATH"
    expect "pin: the pinned qemu-11.0.3.tar.xz passes" passed
    expect "pin: the manifest entry vouched for it" grep -qF "qemu-11.0.3.tar.xz SHA-256 검증 통과 ($pin)" "$S/log"
    expect "pin: it is unpacked" unpacked

    pin_sandbox pin-bad
    for allow in 0 1; do
        run PATH="$S/bin:$BIN:$PATH" STEALTHVM_ALLOW_UNVERIFIED_SRC="$allow"
        expect "pin: other content is refused (bypass=$allow)" refused
        expect "pin: as a mismatch (bypass=$allow)" grep -qF "SHA-256 불일치 — expected $pin, got $SUM" "$S/log"
    done
    expect "pin: the refused archive is not unpacked" eval '! unpacked'

    # An archive left by an earlier run is checked like a new download.
    pin_sandbox pin-cached
    mkdir -p "$BUILD"
    cp "$S/archive.tar" "$BUILD/qemu-11.0.3.tar.xz"
    run PATH="$S/bin:$BIN:$PATH"
    expect "pin: an archive already there is refused too" grep -qF "SHA-256 불일치 — expected $pin, got $SUM" "$S/log"
    expect "pin: and not unpacked" eval '! unpacked'

    # A version that will never have an entry in the manifest. The refusals come
    # first: the runs that are accepted unpack the archive.
    pin_sandbox pin-none
    run PATH="$S/bin:$BIN:$PATH" QEMU_ACPI_VERSION=0.0.0
    expect "pin: a release without an entry is refused" refused
    expect "pin: as unpinned" grep -qF "qemu-0.0.0.tar.xz 에 pinned SHA-256 없음" "$S/log"
    run PATH="$S/bin:$BIN:$PATH" QEMU_ACPI_VERSION=0.0.0 STEALTHVM_QEMU_SHA256="$pin"
    expect "pin: a wrong explicit pin is refused" refused
    expect "pin: the unpinned archive is not unpacked" eval '! unpacked'
    run PATH="$S/bin:$BIN:$PATH" QEMU_ACPI_VERSION=0.0.0 STEALTHVM_QEMU_SHA256="$SUM"
    expect "pin: a matching explicit pin is accepted" passed
    run PATH="$S/bin:$BIN:$PATH" QEMU_ACPI_VERSION=0.0.0 STEALTHVM_ALLOW_UNVERIFIED_SRC=1
    expect "pin: the documented bypass still works without a pin" passed
}

# Each scenario has its own sandbox, so they run side by side.
echo "module 14 host-change gate: $MOD14"
declare -A pid=()
names=(fresh by09 stale nobuild first mismatch unready broken module09 pin)
fail=0
for t in "${names[@]}"; do
    "t_$t" >"$WORK/$t.out" 2>&1 &
    pid[$t]=$!
done
for s in "${UNDO[@]}"; do
    t="undo-${s%%|*}"
    names+=("$t")
    t_undo "$s" >"$WORK/$t.out" 2>&1 &
    pid[$t]=$!
done
for t in "${names[@]}"; do
    wait "${pid[$t]}" || { rc=$?; echo "FAIL: scenario $t aborted (exit $rc)" >>"$WORK/$t.out"; }
    cat "$WORK/$t.out"
    fail=$(( fail + $(count 'FAIL: ' "$WORK/$t.out") ))
done
if (( fail > 0 )); then
    printf 'FAIL: module 14 host-change gate: %d issue(s)\n' "$fail" >&2
    exit 1
fi
echo "ok  : module 14 host-change gate PASS (sandboxed; stub make and systemctl, no QEMU build)"
