#!/usr/bin/env bash
# tests/check-qemu-ich9-profile.sh -- StealthVM R23 F8
#
# Dedicated static gate for the ICH9/PCH PCI-profile mapping (v20-ich9-profile)
# and its bash wiring.  Mirrors check-qemu-waet-mode.sh / check-qemu-dmar-mode.sh.
# Four tiers:
#
#   A. Patch structure (always): v20 creates include/hw/stealthvm-ich9-profile.h
#      with the static-inline helper stealthvm_ich9_profile_id(role, def) and the
#      SMBus id table (sourced from Linux v6.6 i2c-i801.c), and rewrites ONLY the
#      device_id in the three q35 ICH9 class_init sites (smbus/sata/lpc) --
#      vendor_id / class_id / revision are NOT touched.  v21 leaves the
#      subsystem IDs of the root port class at 0: QEMU asserts that for every
#      device with a type 1 header.  They go in the SSVID capability.
#   B. Wiring coherence (always): module 09 registers v20 (gate "-"),
#      resolve_ich9_profile() validates ICH9_PROFILE (auto|off|<profile>) with
#      a fail-closed unknown path + Intel-only auto rule, publishes the shared
#      STEALTHVM_ICH9_PROFILES list, and persists STEALTHVM_ICH9_PROFILE; module
#      06 sources the env file and injects a per-domain <qemu:env
#      name='STEALTHVM_ICH9_PROFILE'>; stealthvm.conf.example documents
#      ICH9_PROFILE.
#   C. Compile + behaviour (best-effort): extract the SHIPPED header, compile it
#      (-Wall -Wextra -Werror) with stubs, and assert unset/off/unknown ->
#      default id, a mapped (profile,smbus) -> its device id, and an unmapped
#      role (lpc/sata) -> default.  Skipped (reported, not failed) with no CC.
#   D. Built QEMU (only if its path is given): it must start with the two
#      bridges that module 06 uses (pcie-root-port, dmi-to-pci-bridge) and show
#      the root port ID of the profile.  Runs without KVM.
#
# Usage: tests/check-qemu-ich9-profile.sh [patched qemu-system-x86_64]
# Exit: 0 all tiers that ran pass; 1 a check failed; 2 setup error; 77 no C
# compiler, so tier C did not run (NOT a pass, even if A and B are clean).

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
PATCH="${REPO_ROOT}/patches/qemu-acpi/v20-ich9-profile.patch"
PATCH21="${REPO_ROOT}/patches/qemu-acpi/v21-pci-id-profile.patch"
MOD09="${REPO_ROOT}/modules/09-qemu-acpi-hardening.sh"
MOD06="${REPO_ROOT}/modules/06-xml-generate.sh"
CONF="${REPO_ROOT}/stealthvm.conf.example"
qemu_bin="${1:+$(realpath -m -- "$1")}"

fail=0
err() { printf 'FAIL: %s\n' "$*" >&2; fail=$(( fail + 1 )); }
ok()  { printf 'ok  : %s\n' "$*"; }
note(){ printf 'note: %s\n' "$*"; }

for f in "$PATCH" "$PATCH21" "$MOD09" "$MOD06" "$CONF" ${qemu_bin:+"$qemu_bin"}; do
    [[ -r "$f" ]] || { echo "FAIL: missing required file: $f" >&2; exit 2; }
done

# ── A. Patch structure ────────────────────────────────────────────────────
grep -Eq '^\+\+\+ b/include/hw/stealthvm-ich9-profile\.h' "$PATCH" \
    || err "A: v20 does not add include/hw/stealthvm-ich9-profile.h"
grep -Eq '^\+static inline uint16_t stealthvm_ich9_profile_id\(const char \*role, uint16_t def\)' "$PATCH" \
    || err "A: v20 header does not define stealthvm_ich9_profile_id(role, def)"
grep -Eq '^\+    const char \*profile = g_getenv\("STEALTHVM_ICH9_PROFILE"\);' "$PATCH" \
    || err "A: v20 header does not read STEALTHVM_ICH9_PROFILE via g_getenv"
grep -Eq '^\+    if \(!profile \|\| !\*profile \|\| !strcmp\(profile, "off"\)\) \{' "$PATCH" \
    || err "A: v20 header does not short-circuit unset/empty/off to the default id"
# SMBus id table rows must be present AND carry the i2c-i801.c source note.
grep -q 'i2c-i801.c' "$PATCH" \
    || err "A: v20 SMBus id table is not sourced to Linux i2c-i801.c"
for row in '"cml-h",[[:space:]]+"smbus",[[:space:]]*0x06a3' \
           '"tgl-lp",[[:space:]]+"smbus",[[:space:]]*0xa0a3' \
           '"tgl-h",[[:space:]]+"smbus",[[:space:]]*0x43a3' \
           '"adl-s",[[:space:]]+"smbus",[[:space:]]*0x7aa3' \
           '"adl-p",[[:space:]]+"smbus",[[:space:]]*0x51a3' \
           '"rpl-s",[[:space:]]+"smbus",[[:space:]]*0x7a23' \
           '"mtl-p",[[:space:]]+"smbus",[[:space:]]*0x7e22' \
           '"arl-hx",[[:space:]]+"smbus",[[:space:]]*0x7f23'; do
    grep -Eq "$row" "$PATCH" || err "A: v20 SMBus id table missing row: $row"
done
# Three class_init call sites rewrite ONLY device_id.
grep -Eq '^\+    k->device_id = stealthvm_ich9_profile_id\("smbus", PCI_DEVICE_ID_INTEL_ICH9_6\);' "$PATCH" \
    || err "A: v20 does not wrap the SMBus device_id (smbus role)"
grep -Eq '^\+    k->device_id = stealthvm_ich9_profile_id\("sata", PCI_DEVICE_ID_INTEL_82801IR\);' "$PATCH" \
    || err "A: v20 does not wrap the SATA device_id (sata role)"
grep -Eq '^\+    k->device_id = stealthvm_ich9_profile_id\("lpc", PCI_DEVICE_ID_INTEL_ICH9_8\);' "$PATCH" \
    || err "A: v20 does not wrap the LPC device_id (lpc role)"
grep -Eq '^\+#include "hw/stealthvm-ich9-profile.h"' "$PATCH" \
    || err "A: v20 does not include the new header in the edited TUs"
# Only device_id changes: no +/- line may touch vendor_id / class_id / revision.
for field in vendor_id class_id revision; do
    if grep -Eq "^[+-][[:space:]]*k->${field}" "$PATCH"; then
        err "A: v20 modifies k->${field} (must change ONLY device_id)"
    fi
done
(( fail == 0 )) && ok "A: v20 adds the header + rewrites only device_id at smbus/sata/lpc"
# A root port has a type 1 header: hw/pci/pci.c aborts unless subsystem_* is 0 in its class.
rootport="$(awk '/^diff --git /{ on = /hw\/pci-bridge\// } on && /^\+/' "$PATCH21")"
if grep -Eq 'subsystem_(vendor_)?id +=' <<<"$rootport"; then
    err "A: v21 sets subsystem IDs in the class of pcie-root-port (QEMU aborts in do_pci_register_device)"
elif ! grep -Eq 'rpc->ssvid += id->subsystem_vendor_id;' <<<"$rootport" \
    || ! grep -Eq 'rpc->ssid += id->subsystem_id;' <<<"$rootport" \
    || ! grep -Eq '^\+ +rpc->ssvid \? rpc->ssvid : dc->vendor_id,' "$PATCH21"; then
    err "A: v21 does not report the subsystem IDs of pcie-root-port through the SSVID capability"
else
    ok "A: v21 reports the subsystem IDs of pcie-root-port through the SSVID capability"
fi

# ── B. Wiring coherence ────────────────────────────────────────────────────
grep -Eq '\["v20-ich9-profile\.patch"\]="-"' "$MOD09" \
    || err "B: module 09 gate_for does not register v20 as always-apply (\"-\")"
grep -q 'resolve_ich9_profile' "$MOD09" \
    || err "B: module 09 has no resolve_ich9_profile"
grep -Eq 'STEALTHVM_ICH9_PROFILES="cml-h tgl-lp tgl-h adl-s adl-p rpl-s mtl-p arl-hx"' "$MOD09" \
    || err "B: module 09 does not publish the shared STEALTHVM_ICH9_PROFILES list (8 profiles)"
grep -Eq 'STEALTHVM_ICH9_PROFILE:-\$\{ICH9_PROFILE' "$MOD09" \
    || err "B: module 09 does not read STEALTHVM_ICH9_PROFILE / ICH9_PROFILE"
grep -q 'GenuineIntel' "$MOD09" \
    || err "B: module 09 auto rule does not gate on the GenuineIntel CPUID vendor"
grep -q 'fail-closed' "$MOD09" \
    || err "B: module 09 ICH9 path is not documented/implemented fail-closed"
grep -q 'STEALTHVM_ICH9_PROFILE=' "$MOD09" \
    || err "B: module 09 does not persist STEALTHVM_ICH9_PROFILE"
grep -q 'ich9-profile-env' "$MOD06" \
    || err "B: module 06 does not source the ICH9-profile env file"
grep -q "qemu:env name='STEALTHVM_ICH9_PROFILE'" "$MOD06" \
    || err "B: module 06 does not inject <qemu:env name='STEALTHVM_ICH9_PROFILE'>"
grep -Eq '^ICH9_PROFILE=' "$CONF" \
    || err "B: stealthvm.conf.example does not document ICH9_PROFILE"
(( fail == 0 )) && ok "B: module 09 policy + module 06 <qemu:env> + config wiring coherent"

# ── C. Compile + behaviour of the SHIPPED header (best-effort) ─────────────
CC=""
skipped=0
for c in "${CC_OVERRIDE:-}" cc gcc clang; do
    [[ -n "$c" ]] && command -v "$c" >/dev/null 2>&1 && { CC="$c"; break; }
done
if [[ -z "$CC" ]]; then
    skipped=1
    note "C: no C compiler (cc/gcc/clang) -- compile+behaviour tier SKIPPED (not a pass)"
else
    WORK="$(mktemp -d "${TMPDIR:-/tmp}/ich9-shape.XXXXXX")"
    trap 'rm -rf -- "$WORK"' EXIT
    # Extract the shipped header verbatim (strip leading '+'), bounded to its
    # own new-file hunk (stops at the next `diff --git`).
    awk '
        /^\+\+\+ b\/include\/hw\/stealthvm-ich9-profile\.h/ { on=1; next }
        on && /^diff --git / { on=0 }
        on && /^@@ /         { next }
        on && /^\+/          { sub(/^\+/,""); print }
    ' "$PATCH" > "$WORK/ich9.inc"
    if ! grep -q 'stealthvm_ich9_profile_id' "$WORK/ich9.inc"; then
        err "C: could not extract header from patch"
    else
        cat > "$WORK/t.c" <<'EOF'
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include <stdio.h>
#define ARRAY_SIZE(a) (sizeof(a) / sizeof((a)[0]))
static const char *test_profile;
static const char *g_getenv(const char *n)
{ return strcmp(n, "STEALTHVM_ICH9_PROFILE") ? (void*)0 : test_profile; }
#include "ich9.inc"
int main(void) {
    int rc = 0;
    const uint16_t DEF = 0xDEAD;   /* sentinel = "returned the default" */
    struct { const char *p; const char *role; uint16_t want; } cs[] = {
        {0,       "smbus", DEF},      /* unset   -> default */
        {"",      "smbus", DEF},      /* empty   -> default */
        {"off",   "smbus", DEF},      /* off     -> default */
        {"adl-p", "smbus", 0x51a3},   /* mapped  */
        {"cml-h", "smbus", 0x06a3},
        {"mtl-p", "smbus", 0x7e22},
        {"arl-hx", "smbus", 0x7f23},  /* Core Ultra 9 275HX / HM870 800 Series */
        {"rpl-s", "smbus", 0x7a23},
        {"adl-p", "lpc",   DEF},      /* no lpc row  -> default */
        {"adl-p", "sata",  DEF},      /* no sata row -> default */
        {"bogus", "smbus", DEF},      /* unknown profile -> default */
    };
    for (size_t i = 0; i < ARRAY_SIZE(cs); i++) {
        test_profile = cs[i].p;
        uint16_t g = stealthvm_ich9_profile_id(cs[i].role, DEF);
        if (g != cs[i].want) {
            printf("  profile=%s role=%s got=0x%04x want=0x%04x MISMATCH\n",
                   cs[i].p ? cs[i].p : "(unset)", cs[i].role, g, cs[i].want);
            rc = 1;
        }
    }
    return rc;
}
EOF
        if "$CC" -I"$WORK" -Wall -Wextra -Werror -std=c11 -o "$WORK/t" "$WORK/t.c" 2>"$WORK/cc.log"; then
            if "$WORK/t"; then
                ok "C: shipped header compiles clean ($CC -Wall -Wextra -Werror) and mapping correct (unset/off/unknown->default, mapped smbus->id, unmapped role->default)"
            else
                err "C: header compiled but device_id mapping behaviour is wrong"
            fi
        else
            err "C: shipped header did NOT compile clean under -Wall -Wextra -Werror"
            sed 's/^/      /' "$WORK/cc.log" >&2 || true
        fi
    fi
fi

# ── D. A built QEMU starts with the profile (only if a path is given) ──────
if [[ -z "${qemu_bin:-}" ]]; then
    note "D: no QEMU binary given -- not checked whether a build starts with the profile"
else
    for profile in "" off arl-hx; do
        want=1b36:000c
        [[ "$profile" != arl-hx ]] || want=8086:7ecc
        rc=0
        out="$(ulimit -c 0; printf 'info pci\nquit\n' | STEALTHVM_ICH9_PROFILE="$profile" timeout 30 "$qemu_bin" -accel qtest \
            -machine q35 -nodefaults -display none -monitor stdio \
            -device pcie-root-port -device i82801b11-bridge 2>&1)" || rc=$?
        if (( rc == 0 )) && grep -q "PCI bridge: PCI device $want" <<<"$out"; then
            ok "D: profile '${profile:-(unset)}': QEMU starts, pcie-root-port is $want"
        else
            err "D: profile '${profile:-(unset)}': QEMU exit $rc, want pcie-root-port $want: $(grep -m1 -i 'assert\|error' <<<"$out" || tail -n 1 <<<"$out")"
        fi
    done
fi

echo
if (( fail == 0 && skipped )); then
    printf 'SKIP: qemu-ich9-profile gate: tier C not run (exit 77 = not verified, NOT a pass)\n' >&2
    exit 77
fi
if (( fail == 0 )); then
    ok "ICH9-profile gate PASS"
    exit 0
fi
printf 'FAIL: qemu-ich9-profile gate: %d issue(s)\n' "$fail" >&2
exit 1

