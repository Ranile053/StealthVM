#!/usr/bin/env bash
# D3/D4: a failed step in spoof_acpi must stop module 09 before the QEMU build, and
# the AML seed must be persisted only by a run whose tables compiled.
#
# Runs the real modules/09 and scripts/acpi/* in a throwaway tree. Stubbed: lib/common.sh,
# sudo, the host ACPI tables, and QEMU's configure/make. iasl and python3 are the real
# ones behind wrappers that fail on request. Nothing outside the temp dir is written.
#
# Usage: tests/check-spoof-acpi-failures.sh [SOURCE_ROOT]   (needs iasl, xxd, python3)
set -uo pipefail

SRC="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
for tool in iasl xxd python3; do
    command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 2; }
done
T="$(mktemp -d)"
trap 'rm -rf -- "$T"' EXIT
REPO="$T/repo" OPT="$T/opt/stealthvm" BIN="$T/bin"
TREE="$OPT/build/qemu-acpi/qemu-11.0.3"
STATE="$TREE/.spoof_acpi.state" FW="$OPT/qemu-acpi/firmware"
fails=0

# ── stubs ───────────────────────────────────────────────────────
mkdir -p "$BIN" "$T/acpi"
stub() { printf '#!/usr/bin/env bash\n%s\n' "$2" > "$BIN/$1"; chmod +x "$BIN/$1"; }
stub sudo                'exec "$@"'
stub systemd-detect-virt 'exit 1'
stub findmnt             'echo sysfs'
stub make                'if [[ "$*" == install ]]; then mkdir -p "$TEST_OUT/bin"; printf "#!/bin/sh\n" > "$TEST_OUT/bin/qemu-system-x86_64"; chmod +x "$TEST_OUT/bin/qemu-system-x86_64"; fi'
# TEST_FAIL selects the step that fails.
stub iasl "case \"\$TEST_FAIL:\$*\" in
  iasl:*fake_battery.dsl|iasl-devices:*spoofed_devices.dsl) echo 'mock iasl error'; exit 255 ;;
  iasl-silent:*.dsl) exit 0 ;;
esac
exec '$(command -v iasl)' \"\$@\""
stub python3 "case \"\$TEST_FAIL:\$*\" in
  randomizer:*aml_randomizer.py*|strip:*strip_iasl_banner.py*) echo 'mock python failure' >&2; exit 1 ;;
esac
exec '$(command -v python3)' \"\$@\""
stub sed "case \"\$TEST_FAIL:\$*\" in
  sed-dsl:*__OEMID__*|sed-c:*ACPI_BUILD_APPNAME6*) echo 'mock sed failure' >&2; exit 4 ;;
esac
exec '$(command -v sed)' \"\$@\""

# FACP: OEMID/TableID/revisions as a real table has them, Preferred_PM_Profile 2 (Mobile).
{ printf 'FACP\x14\x01\x00\x00\x06\x00TESTCOTESTTBL1\x02\x00\x00\x00TEST\x00\x00\x04\x00'
  head -c 9 /dev/zero; printf '\x02'; head -c 230 /dev/zero; } > "$T/acpi/FACP"

reset_tree() {
    rm -rf -- "$REPO" "$T/opt"
    mkdir -p "$REPO/lib" "$REPO/modules" "$REPO/scripts" "$REPO/patches/qemu-acpi" \
             "$TREE/include/hw/acpi" "$TREE/hw/acpi" "$TREE/hw/nvram"
    cp -r "$SRC/scripts/acpi" "$REPO/scripts/acpi"
    cp "$SRC"/patches/qemu-acpi/{fake_battery,spoofed_devices}.dsl.tmpl "$REPO/patches/qemu-acpi/"
    "$SED" "s|/opt/stealthvm|$OPT|g" "$SRC/modules/09-qemu-acpi-hardening.sh" > "$REPO/modules/09.sh"
    "$SED" -i "s|/sys/firmware/acpi/tables/|$T/acpi/|g" "$REPO/scripts/acpi/spoof_acpi.sh"
    cat > "$REPO/lib/common.sh" <<'STUB'
set -euo pipefail
log_step() { echo "[STEP] $*"; }; log_info() { echo "[INFO] $*"; }; log_ok() { echo "[OK] $*"; }
log_warn() { echo "[WARN] $*" >&2; }; log_err() { echo "[ERR] $*" >&2; }
die() { log_err "$*"; exit 1; }
load_config() { :; }; detect_distro() { DISTRO=none; }
STUB
    printf '#define ACPI_BUILD_APPNAME6 "BOCHS "\n#define ACPI_BUILD_APPNAME8 "BXPC    "\n#define ACPI_BUILD_CREATOR_ID "BXPC"\n' \
        > "$TREE/include/hw/acpi/aml-build.h"
    printf 'uint32_t acpi_build_oem_rev;\nuint32_t acpi_build_creator_rev;\n    build_append_int_noprefix(tbl, 1 /* Desktop */, 1);\n' \
        > "$TREE/hw/acpi/aml-build.c"
    printf 'static uint8_t fw_cfg_pio_signature[4] = { 0x51, 0x45, 0x4d, 0x55 };\nstatic uint64_t fw_cfg_dma_signature = FW_CFG_DMA_SIGNATURE_DEFAULT;\n' \
        > "$TREE/hw/nvram/fw_cfg.c"
    printf '#!/bin/sh\ntouch "$TEST_OUT.configured"\n' > "$TREE/configure"; chmod +x "$TREE/configure"
    touch "$TREE/.autovirt-applied" "$TREE/.autovirt-base-applied"
}
SED="$(command -v sed)"

# run FAIL_STEP [VAR=value...]: one module 09 run; sets rc.
run() {
    local step="$1"; shift
    rm -f "$OPT/qemu-acpi.configured"
    rc=0
    env -i PATH="$BIN:$PATH" HOME="$T" TMPDIR="$T" LC_ALL=C TEST_FAIL="$step" TEST_OUT="$OPT/qemu-acpi" \
        STEALTHVM_PREFIX="$OPT" STEALTHVM_SEED=test QEMU_ACPI_BUILD=true "$@" \
        bash "$REPO/modules/09.sh" > "$T/out" 2>&1 < /dev/null || rc=$?
}
# direct FAIL_STEP: spoof_acpi called as `spoof_acpi || ...`, where bash ignores set -e; sets rc.
direct() {
    rc=0
    env -i PATH="$BIN:$PATH" HOME="$T" TMPDIR="$T" LC_ALL=C TEST_FAIL="$1" STEALTHVM_SEED=test \
        ROOT_DIR="$REPO" QEMU_SRC="$TREE" OUT_DIR="$OPT/qemu-acpi" LOG_FILE="$T/direct.log" \
        bash -c 'cd "$QEMU_SRC"; mkdir -p patches/QEMU; cp "$ROOT_DIR"/patches/qemu-acpi/*.tmpl patches/QEMU/
                 source "$ROOT_DIR/scripts/acpi/spoof_acpi.sh"
                 spoof_acpi || exit 7' > "$T/out" 2>&1 < /dev/null || rc=$?
}

check() {   # check DESCRIPTION CONDITION...
    local what="$1"; shift
    if "$@"; then echo "  ok    $what"
    else echo "  FAIL  $what"; fails=$((fails + 1)); fi
}
seed_is()    { [[ "$(cat "$STATE/aml_seed" 2>/dev/null)" == "$1" ]]; }
no_file()    { [[ ! -e "$1" ]]; }
both_aml()   { [[ -s "$FW/fake_battery.aml" && -s "$FW/spoofed_devices.aml" ]]; }
stopped()    { [[ $rc -ne 0 && ! -e "$TREE/.stealthvm-ready" && ! -e "$OPT/qemu-acpi.configured" ]]; }
built()      { [[ $rc -eq 0 && -e "$TREE/.stealthvm-ready" && -e "$OPT/qemu-acpi.configured" ]]; }
# The values the FACP fixture leads to; these edits once failed unnoticed.
c_patched()  {
    grep -qx 'uint32_t acpi_build_oem_rev = 0x00000002;' "$TREE/hw/acpi/aml-build.c" &&
    grep -qx 'uint32_t acpi_build_creator_rev = 0x00040000;' "$TREE/hw/acpi/aml-build.c" &&
    grep -q  'tbl, 2 /\* Mobile \*/, 1);' "$TREE/hw/acpi/aml-build.c" &&
    grep -q  'fw_cfg_pio_signature\[4\] = { 0x54, 0x45, 0x53, 0x54 };' "$TREE/hw/nvram/fw_cfg.c" &&
    grep -qx 'static uint64_t fw_cfg_dma_signature = 0x5445535454455354ULL;' "$TREE/hw/nvram/fw_cfg.c" &&
    grep -q  'APPNAME6 "TESTCO"' "$TREE/include/hw/acpi/aml-build.h"
}
no_litter()  { [[ -z "$(find "$T" -mindepth 1 -maxdepth 1 -name 'tmp.*'; find "$TREE/patches" -name '*.rand.*')" ]]; }

# ── success ─────────────────────────────────────────────────────
echo "== no failure, seed 689c3f22 (the seed that broke the deployment)"
reset_tree; run none ACPI_AML_SEED=689c3f22
check "module 09 succeeds and builds"       built
check "both .aml files are installed"       both_aml
check "override seed is persisted"          seed_is 689c3f22
check "QEMU sources are patched"            c_patched
check "no temp files are left"              no_litter
run none
check "second run reuses the seed"          seed_is 689c3f22
check "second run succeeds"                 built

# ── every failing step stops the module ─────────────────────────
for step in iasl iasl-devices iasl-silent randomizer strip sed-dsl sed-c; do
    echo "== failing step: $step"
    reset_tree; run "$step"
    check "module 09 fails before the build (rc=$rc)" stopped
    check "failed seed is not persisted"              no_file "$STATE/aml_seed"
    check "no stamp is written"                       no_file "$STATE/stamp"
    check "no temp files are left"                    no_litter
    reset_tree; direct "$step"
    check "'spoof_acpi || ...' sees it too (rc=$rc)"  test "$rc" -eq 7
done

# ── seed handling after a failure ───────────────────────────────
echo "== persisted seed that fails"
reset_tree; mkdir -p "$STATE"; echo 0badc0de > "$STATE/aml_seed"; run iasl
check "it is dropped"                       no_file "$STATE/aml_seed"
run none
check "the next run recovers"               built
check "with a different, persisted seed"    test "$(cat "$STATE/aml_seed" 2>/dev/null)" != 0badc0de -a -s "$STATE/aml_seed"

echo "== override that fails while another seed is persisted"
reset_tree; mkdir -p "$STATE"; echo 11223344 > "$STATE/aml_seed"; run iasl SPOOF_ACPI_AML_SEED=AABBCCDD
check "module 09 fails before the build"    stopped
check "the persisted seed is kept"          seed_is 11223344

# ── output check, with a spoof_acpi that claims success ─────────
echo "== spoof_acpi returns 0 without producing tables"
reset_tree; echo 'spoof_acpi() { return 0; }' > "$REPO/scripts/acpi/spoof_acpi.sh"; run none
check "missing .aml stops module 09"        stopped
mkdir -p "$FW"; for f in fake_battery spoofed_devices; do echo old > "$FW/$f.aml"; touch -d yesterday "$FW/$f.aml"; done
run none
check "stale .aml stops module 09"          stopped
check "stale .aml is not deleted"           both_aml

echo
if (( fails )); then echo "FAILED: $fails check(s)"; exit 1; fi
echo "all checks passed"
