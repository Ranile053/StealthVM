#!/usr/bin/env bash
# Module 09 must not patch a QEMU tree twice.
#
# spoof_acpi rewrites lines that the patches added. patch(1) then no longer recognises
# such a hunk as applied and, with its usual fuzz, inserts it again: the second module 09
# run stopped with "redefinition of 'fw_cfg_dma_signature'". A patched tree is therefore
# only used again for the same patches, without patching it; otherwise a new one is unpacked.
#
# Runs the real module 09, lib/common.sh and scripts/acpi/* in a throwaway directory. The
# QEMU archive and the patches are small stand-ins; sudo, configure and make are stubs.
#
# Usage: tests/check-qemu-patch-rerun.sh [path/to/09-*.sh]   (needs iasl, xxd, python3)
# Exit:  0 pass | 1 fail | 2 setup error
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MOD09="${1:-$ROOT/modules/09-qemu-acpi-hardening.sh}"
for tool in iasl xxd python3 patch xz flock; do
    command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 2; }
done
T="$(mktemp -d)" || exit 2   # without it the paths below are those of the system
trap 'rm -rf -- "$T"' EXIT
REPO="$T/repo" OPT="$T/opt/stealthvm" BIN="$T/bin"
BUILD="$OPT/build/qemu-acpi" TREE="$OPT/build/qemu-acpi/qemu-1.0"
TAR="$BUILD/qemu-1.0.tar.xz" PATCHES="$REPO/patches/qemu-acpi"
FW=hw/nvram/fw_cfg.c ACPI=hw/i386/acpi-build.c
fails=0

# ── stubs and host tables ───────────────────────────────────────
mkdir -p "$BIN" "$T/acpi" "$T/tmp" "$BUILD" "$PATCHES" "$REPO"/{lib,modules,scripts}
stub() { printf '#!/usr/bin/env bash\n%s\n' "$2" >"$BIN/$1"; chmod +x "$BIN/$1"; }
stub sudo                'exec "$@"'
stub systemd-detect-virt 'exit 1'
stub findmnt             'echo sysfs'
stub wget                'echo "unexpected download" >&2; exit 1'
stub iasl                '[[ -z "${IASL_FAIL:-}" ]] || exit 1; exec '"$(command -v iasl)"' "$@"'
stub make                'if [[ "$*" == install ]]; then mkdir -p "$OUT/bin"; printf "#!/bin/sh\n" >"$OUT/bin/qemu-system-x86_64"; chmod +x "$OUT/bin/qemu-system-x86_64"; fi'
# FACP with OEMID TESTCO and table ID TESTTBL1: the signature becomes "TESTTEST".
{ printf 'FACP\x14\x01\x00\x00\x06\x00TESTCOTESTTBL1\x02\x00\x00\x00TEST\x00\x00\x04\x00'
  head -c 240 /dev/zero; } >"$T/acpi/FACP"
SIGNED='static uint64_t fw_cfg_dma_signature = 0x5445535454455354ULL;'

# ── a small QEMU and patches with the names and gates of the shipped ones ──
mkdir -p "$T"/a/{hw/{acpi,i386,nvram},include/hw/acpi}
printf '#define ACPI_BUILD_APPNAME6 "BOCHS "\n#define ACPI_BUILD_APPNAME8 "BXPC    "\n#define ACPI_BUILD_CREATOR_ID "BXPC"\n' \
    >"$T/a/include/hw/acpi/aml-build.h"
printf 'uint32_t acpi_build_oem_rev;\nuint32_t acpi_build_creator_rev;\n' >"$T/a/hw/acpi/aml-build.c"
{ seq -f '/* head %g */' 8; printf '#define FW_CFG_DMA_SIGNATURE 1\n\nstruct FWCfgEntry {\n'
  seq -f '    int field%g;' 30; printf '};\nreturn FW_CFG_DMA_SIGNATURE;\n'; } >"$T/a/$FW"
seq -f 'acpi line %g' 60 >"$T/a/$ACPI"
printf '#!/bin/sh\n' >"$T/a/configure"; chmod +x "$T/a/configure"
cp -r "$T/a" "$T/qemu-1.0"
tar -C "$T" -cJf "$TAR" qemu-1.0
sum() { sha256sum <"$TAR" | cut -d' ' -f1; }
SUM="$(sum)"
cp -r "$T/a" "$T/b"
series() {   # NAME FILE SED-SCRIPT [FILE SED-SCRIPT]: edit $T/b and make that a patch
    sed -i "$3" "$T/b/$2"
    (( $# < 5 )) || sed -i "$5" "$T/b/$4"
    (cd "$T" && diff -ru a b) >"$PATCHES/$1.patch"
    rm -rf "$T/a"; cp -r "$T/b" "$T/a"
}
series autovirt-base "$FW" '/^#define FW_CFG_DMA_SIGNATURE /i static uint8_t fw_cfg_pio_signature[4] = { 0x51, 0x45, 0x4d, 0x55 };   /* base 1 */'
# As in the shipped v3-delta: a hunk that only inserts, one that replaces, another file.
series v3-delta "$ACPI" 's/line 10$/& v3/; s/line 20$/& three/' \
    "$FW" '/^struct FWCfgEntry/i static uint64_t fw_cfg_dma_signature = FW_CFG_DMA_SIGNATURE_DEFAULT;\n
           s/^return FW_CFG_DMA_SIGNATURE;/return fw_cfg_dma_signature;/'
series v4-iommu "$ACPI" 's/line 30$/& v4/'             # gated on iommu-env
series v18-waet-mode "$ACPI" 's/line 20 three$/& v18/' # only goes in after v3

cp "$ROOT/lib/common.sh" "$REPO/lib/"
cp -r "$ROOT/scripts/acpi" "$REPO/scripts/acpi"
cp "$ROOT"/patches/qemu-acpi/{fake_battery,spoofed_devices}.dsl.tmpl "$PATCHES/"
cp "$ROOT/patches/pinned-sources.sha256" "$REPO/patches/"
sed "s|/opt/stealthvm|$OPT|g" "$MOD09" >"$REPO/modules/09.sh"
sed -i "s|=/opt/stealthvm|='$OPT'|; s|:-/opt/stealthvm|:-$OPT|g" "$REPO/lib/common.sh"
sed -i "s|/sys/firmware/acpi/tables/|'$T/acpi/'|g" "$REPO/scripts/acpi/spoof_acpi.sh"
printf '%s\n' QEMU_ACPI_BUILD=true QEMU_ACPI_VERSION=1.0 'detect_distro() { DISTRO=none; }' >"$REPO/stealthvm.conf"

# ── helpers ─────────────────────────────────────────────────────
run() {   # [VAR=value...]: one module 09 run, started in $T; sets rc, output in $T/out
    rc=0
    rm -f "$OPT/qemu-acpi/bin/qemu-system-x86_64"
    env -i -C "$T" PATH="$BIN:$PATH" HOME="$T" TMPDIR="$T/tmp" LC_ALL=C OUT="$OPT/qemu-acpi" \
        STEALTHVM_PREFIX="$OPT" STEALTHVM_SEED=test STEALTHVM_QEMU_SHA256="$SUM" "$@" \
        bash "$REPO/modules/09.sh" >"$T/out" 2>&1 </dev/null || rc=$?
}
check() {   # DESCRIPTION CONDITION...
    local what="$1"; shift
    if "$@"; then echo "  ok    $what"; return; fi
    echo "  FAIL  $what"; tail -n 4 "$T/out" | sed 's/^/          /'; fails=$((fails + 1))
}
built()   { [[ $rc -eq 0 && -e "$TREE/.stealthvm-ready" && -e "$OPT/qemu-acpi/bin/qemu-system-x86_64" ]]; }
stopped() { [[ $rc -ne 0 && ! -e "$OPT/qemu-acpi/bin/qemu-system-x86_64" ]]; }
# The base with the mark $BASE and the patches named in $1 are in the tree, each once and
# no others, with the host's signature.
BASE="base 1"
holds() {   # MARKS [TREE]
    local t="${2:-$TREE}"
    [[ "$(grep -o 'base [0-9]' "$t/$FW")" == "$BASE" ]] &&
        [[ "$(grep 'uint64_t fw_cfg_dma_signature' "$t/$FW")" == "$SIGNED" ]] &&
        [[ "$(grep -o ' v[0-9].*' "$t/$ACPI" | tr -d '\n')" == "$1" ]] &&
        grep -qx 'return fw_cfg_dma_signature;' "$t/$FW"
}
seed()      { cat "$TREE/.spoof_acpi.state/aml_seed"; }
same_seed() { [[ -n "$first" && "$(seed)" == "$first" ]]; }
aside()     { [[ "$(compgen -G "$TREE.old-*" | wc -l)" -eq $1 ]]; }
tidy()      { rm -rf "$TREE".old-*; }
sources()   { (cd "$TREE" && find hw include configure -type f -exec sha256sum {} + | sort); }
mark_tree() { : >"$TREE/build/canary"; sources >"$T/before"; }
same_tree() { [[ -e "$TREE/build/canary" ]] && diff "$T/before" <(sources) && aside 0; }
new_tree()  { [[ ! -e "$TREE/build/canary" ]]; }

# ── scenarios ───────────────────────────────────────────────────
echo "== clean run, then the same command again"
run
check "the first run builds"                       built
check "every patch is in the tree once"            holds " v3 v18"
first="$(seed)"; mark_tree; run
check "the second run builds too"                  built
check "from the same tree, with unchanged sources" same_tree

echo "== a gate is opened (module 18 wrote iommu-env)"
: >"$OPT/iommu-env"; run
check "the run builds"                             built
check "with the new patch"                         holds " v3 v18 v4"
check "in a newly unpacked tree"                   new_tree
check "the previous tree is set aside, complete"   test -e "$TREE".old-*/build/canary
check "the AML seed is carried over"               same_seed

echo "== a shipped patch is updated"
sleep 1   # the names of old trees differ by the second
mark_tree; sed -i 's/^+acpi line 20 three v18$/&b/' "$PATCHES/v18-waet-mode.patch"; run
check "the run builds"                             built
check "with the new version of it only"            holds " v3 v18b v4"
check "in a newly unpacked tree"                   new_tree
check "next to the older one"                      aside 2
tidy

echo "== the base patch is updated"
mark_tree; BASE="base 2"; sed -i "s/base 1/$BASE/" "$PATCHES/autovirt-base.patch"; run
check "the run builds"                             built
check "with the new base"                          holds " v3 v18b v4"
tidy

echo "== spoof_acpi.sh is updated"
mark_tree; echo '# updated' >>"$REPO/scripts/acpi/spoof_acpi.sh"; run
check "the run builds"                             built
check "in a newly unpacked tree"                   new_tree
tidy

echo "== the gate is closed again"
rm "$OPT/iommu-env"; run
check "the run builds"                             built
check "without its patch"                          holds " v3 v18b"
tidy

# Until this was fixed, module 09 left the marker empty and kept the text of an existing one.
for marker in empty kept; do
    echo "== the tree that a second run left before this was fixed (marker $marker)"
    [[ $marker == kept ]] || : >"$TREE/.autovirt-applied"
    sed -i '/uint64_t fw_cfg_dma_signature/p' "$TREE/$FW"; run
    check "the run builds"                         built
    check "without the second definition"          holds " v3 v18b"
    tidy
done

echo "== the archive was unpacked over the patched tree"
mark_tree; tar -C "$BUILD" -xJf "$TAR"; run
check "the run builds"                             built
check "from patched sources, not the stock ones"   holds " v3 v18b"
check "in a newly unpacked tree"                   new_tree
tidy

echo "== the first run was interrupted while patching"
mark_tree; rm -r "$TREE"/.{autovirt-applied,spoof_acpi.state,stealthvm-ready}; run
check "the run builds"                             built
check "every patch is in the tree once"            holds " v3 v18b"
check "in a newly unpacked tree"                   new_tree
check "and the unfinished one is set aside"        aside 1
tidy

echo "== a new tree is needed, but cannot be made"
first="$(seed)"; mark_tree; rm "$TREE/.autovirt-applied"
run STEALTHVM_QEMU_SHA256="${SUM//[0-9]/0}"
check "the run stops if the archive is not the pinned one" stopped
check "and leaves the tree where it is"            same_tree
cp "$TAR" "$T/whole"; truncate -s -200 "$TAR"; run STEALTHVM_QEMU_SHA256="$(sum)"; mv "$T/whole" "$TAR"
check "the run stops if the archive is cut off"    stopped
check "and leaves the tree where it is"            same_tree
echo 'tar() { command tar "$@"; exec 2>/dev/full; }' >"$T/env"; run BASH_ENV="$T/env"
check "the run stops if its output cannot be written" stopped
check "and leaves the tree where it is"            same_tree
check "still ready for module 14"                  test -e "$TREE/.stealthvm-ready"
run
check "the next run builds"                        built
check "with the same AML seed"                     same_seed
tidy

echo "== ACPI_AUTOVIRT_BASE_PATCH names another base"
sed "s/base 2/base 3/" "$PATCHES/autovirt-base.patch" >"$T/own.patch"
BASE="base 3"; run ACPI_AUTOVIRT_BASE_PATCH=own.patch
check "the run builds"                             built
check "with that base"                             holds " v3 v18b"
tidy; mark_tree; run ACPI_AUTOVIRT_BASE_PATCH=none.patch
check "a run stops if the file cannot be read"     stopped
check "and leaves the tree where it is"            same_tree
BASE="base 2"; run
check "a run without it builds"                    built
check "with the shipped base"                      holds " v3 v18b"
tidy

echo "== a patch that is not registered"
mark_tree; : >"$PATCHES/v99-new.patch"; run; rm "$PATCHES/v99-new.patch"
check "the run stops"                              stopped
check "and leaves the tree where it is"            same_tree

echo "== another module 09 run is not finished"
exec 8<"$BUILD"; flock 8; run; exec 8<&-
check "the run stops"                              stopped
check "and leaves the tree where it is"            same_tree

echo "== STEALTHVM_QEMU_SRC names another tree"
ext() { rm -rf "$T/ext" "$T/ext0"; cp -r "$1" "$T/ext"; patch -sf -d "$T/ext" -p1 <"$PATCHES/autovirt-base.patch" >/dev/null; }
rm "$TREE/.autovirt-applied"   # that series does not go into the default tree
ext "$T/qemu-1.0"; run STEALTHVM_QEMU_SRC="$T/ext"
check "the run builds"                             built
run STEALTHVM_QEMU_SRC="$T/ext"
check "the same run again builds too"              built
check "that tree has every patch once"             holds " v3 v18b" "$T/ext"
check "the default tree is not changed"            same_tree
ext "$T/qemu-1.0"; run STEALTHVM_QEMU_SRC="$T/ext" IASL_FAIL=1
check "a run can stop after patching it"           stopped
cp -r "$T/ext" "$T/ext0"; run STEALTHVM_QEMU_SRC="$T/ext"
check "the next run refuses the unfinished tree"   stopped
check "and does not change it"                     diff -r "$T/ext0" "$T/ext"
rm "$T/ext/.autovirt-applied"
sed -i "s/fw_cfg_dma_signature = .*/fw_cfg_dma_signature = 0x5445535454455354ULL;/" "$T/ext/$FW"
run STEALTHVM_QEMU_SRC="$T/ext"
check "a reject next to 'previously applied' stops the run" stopped
check "the patch is named"                         grep -q 'skipped: qemu-acpi/v3-delta.patch' "$T/out"

echo "== the tree is a link to a directory that is gone"
rm -r "$TREE"; ln -s "$T/gone" "$TREE"; run
check "the run builds"                             built
check "every patch is in the tree once"            holds " v3 v18b"

echo
if (( fails )); then echo "FAILED: $fails check(s)"; exit 1; fi
echo "all checks passed"
