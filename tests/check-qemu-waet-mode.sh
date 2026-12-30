#!/usr/bin/env bash
# tests/check-qemu-waet-mode.sh -- StealthVM R23 F7
#
# Dedicated static gate for the WAET-emission policy (v18-waet-mode) and its
# bash wiring.  Three tiers:
#
#   A. Patch structure (always): v18 exists, adds the static helper
#      stealthvm_waet_should_emit(), and WRAPS both acpi_add_table() and
#      build_waet() in the guard (so the RSDT slot is suppressed too, not
#      just the table bytes).
#   B. Wiring coherence (always): module 09 registers v18 (gate "-") and
#      resolves ACPI_WAET_MODE -> STEALTHVM_ACPI_WAET_MODE with a fail-closed
#      native path; module 06 sources the env file and injects a per-domain
#      <qemu:env name='STEALTHVM_ACPI_WAET_MODE'>; stealthvm.conf.example
#      documents ACPI_WAET_MODE.
#   C. Compile + behaviour (best-effort): extract the SHIPPED helper from the
#      patch, compile it (-Wall -Wextra -Werror) with stubs, and assert the
#      emission guard emits for unset/keep/native/unknown and suppresses for
#      "omit".  Skipped (reported, not failed) when no C compiler is present.
#
# Exit: 0 all three tiers pass; 1 a check failed; 2 setup error; 77 no C
# compiler, so tier C did not run (NOT a pass, even if A and B are clean).

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
PATCH="${REPO_ROOT}/patches/qemu-acpi/v18-waet-mode.patch"
MOD09="${REPO_ROOT}/modules/09-qemu-acpi-hardening.sh"
MOD06="${REPO_ROOT}/modules/06-xml-generate.sh"
CONF="${REPO_ROOT}/stealthvm.conf.example"

fail=0
err() { printf 'FAIL: %s\n' "$*" >&2; fail=$(( fail + 1 )); }
ok()  { printf 'ok  : %s\n' "$*"; }
note(){ printf 'note: %s\n' "$*"; }

for f in "$PATCH" "$MOD09" "$MOD06" "$CONF"; do
    [[ -r "$f" ]] || { echo "FAIL: missing required file: $f" >&2; exit 2; }
done

# ── A. Patch structure ────────────────────────────────────────────────────
grep -Eq '^\+static bool stealthvm_waet_should_emit\(void\)' "$PATCH" \
    || err "A: v18 does not define static helper stealthvm_waet_should_emit()"
grep -Eq '^\+    if \(stealthvm_waet_should_emit\(\)\) \{' "$PATCH" \
    || err "A: v18 does not wrap the emission in the guard"
grep -Eq '^\+        acpi_add_table\(table_offsets, tables_blob\);' "$PATCH" \
    || err "A: guard does not cover acpi_add_table (RSDT slot would leak)"
grep -Eq '^\+        build_waet\(tables_blob, tables->linker,' "$PATCH" \
    || err "A: guard does not cover build_waet"
grep -Eq '^-    acpi_add_table\(table_offsets, tables_blob\);' "$PATCH" \
    || err "A: v18 does not remove the unconditional acpi_add_table"
grep -Eq '^-    build_waet\(tables_blob, tables->linker,' "$PATCH" \
    || err "A: v18 does not remove the unconditional build_waet"
grep -q 'g_getenv("STEALTHVM_ACPI_WAET_MODE")' "$PATCH" \
    || err "A: helper does not read STEALTHVM_ACPI_WAET_MODE"
(( fail == 0 )) && ok "A: v18 wraps acpi_add_table + build_waet behind stealthvm_waet_should_emit()"

# ── B. Wiring coherence ────────────────────────────────────────────────────
grep -Eq '\["v18-waet-mode\.patch"\]="-"' "$MOD09" \
    || err "B: module 09 gate_for does not register v18 as always-apply (\"-\")"
grep -q 'resolve_waet_policy' "$MOD09" \
    || err "B: module 09 has no resolve_waet_policy"
grep -Eq 'ACPI_WAET_MODE:-\$\{STEALTHVM_ACPI_WAET_MODE' "$MOD09" \
    || err "B: module 09 does not read ACPI_WAET_MODE / STEALTHVM_ACPI_WAET_MODE"
grep -q 'hardware_profile' "$MOD09" \
    || err "B: module 09 native path does not consult hardware_profile JSON"
grep -q 'fail-closed' "$MOD09" \
    || err "B: module 09 native path is not documented/implemented fail-closed"
grep -q 'STEALTHVM_ACPI_WAET_MODE=' "$MOD09" \
    || err "B: module 09 does not persist STEALTHVM_ACPI_WAET_MODE"
# R23 F8 (WP3 fix): the canonical hardware_profile.py manifest records WAET
# presence at acpi.present.WAET, NOT the legacy hand-authored
# hardware_profile.acpi.waet the R23 F7 resolver read exclusively (which no
# in-repo producer emits -> native ALWAYS fail-closed on a real manifest).
# Assert module 09 now consults the canonical path (legacy kept as fallback)
# via the shared acpi_native_decide resolver.
grep -q 'acpi\.present\.WAET' "$MOD09" \
    || err "B: module 09 native path does not consult canonical acpi.present.WAET (R23 F8 WP3 fix)"
grep -q 'acpi_native_decide WAET ACPI_WAET_MODE' "$MOD09" \
    || err "B: module 09 WAET native does not route through the shared acpi_native_decide resolver"
grep -q 'acpi-waet-env' "$MOD06" \
    || err "B: module 06 does not source the WAET env file"
grep -q "qemu:env name='STEALTHVM_ACPI_WAET_MODE'" "$MOD06" \
    || err "B: module 06 does not inject <qemu:env name='STEALTHVM_ACPI_WAET_MODE'>"
grep -Eq '^ACPI_WAET_MODE=' "$CONF" \
    || err "B: stealthvm.conf.example does not document ACPI_WAET_MODE"
(( fail == 0 )) && ok "B: module 09 policy + module 06 <qemu:env> + config wiring coherent"

# ── C. Compile + behaviour of the SHIPPED helper (best-effort) ─────────────
CC=""
skipped=0
for c in "${CC_OVERRIDE:-}" cc gcc clang; do
    [[ -n "$c" ]] && command -v "$c" >/dev/null 2>&1 && { CC="$c"; break; }
done
if [[ -z "$CC" ]]; then
    skipped=1
    note "C: no C compiler (cc/gcc/clang) -- compile+behaviour tier SKIPPED (not a pass)"
else
    WORK="$(mktemp -d "${TMPDIR:-/tmp}/waet-shape.XXXXXX")"
    trap 'rm -rf -- "$WORK"' EXIT
    # Extract the shipped helper verbatim (strip leading '+').
    awk '/^\+static bool stealthvm_waet_should_emit\(void\)/{on=1}
         on{sub(/^\+/,""); print}
         on&&/^\+?\}/{exit}' "$PATCH" > "$WORK/helper.inc"
    if ! grep -q 'stealthvm_waet_should_emit' "$WORK/helper.inc"; then
        err "C: could not extract helper from patch"
    else
        cat > "$WORK/t.c" <<EOF
#include <stdbool.h>
#include <string.h>
#include <stdio.h>
static const char *test_mode;
static const char *g_getenv(const char *n)
{ return strcmp(n,"STEALTHVM_ACPI_WAET_MODE") ? (void*)0 : test_mode; }
#include "helper.inc"
static int emitted;
static void acpi_add_table(void*a,void*b){(void)a;(void)b;}
static void build_waet(void*a,void*b,const char*c,const char*d){(void)a;(void)b;(void)c;(void)d;emitted++;}
static int once(void){emitted=0; if(stealthvm_waet_should_emit()){acpi_add_table(0,0);build_waet(0,0,"O","T");} return emitted;}
int main(void){
  int rc=0; struct{const char*m;int w;}cs[]={{0,1},{"",1},{"keep",1},{"native",1},{"x",1},{"omit",0}};
  for(size_t i=0;i<sizeof(cs)/sizeof(cs[0]);i++){test_mode=cs[i].m;int g=once();
    if(g!=cs[i].w){printf("  mode=%s emitted=%d want=%d MISMATCH\n",cs[i].m?cs[i].m:"(unset)",g,cs[i].w);rc=1;}}
  return rc;
}
EOF
        if "$CC" -I"$WORK" -Wall -Wextra -Werror -std=c11 -o "$WORK/t" "$WORK/t.c" 2>"$WORK/cc.log"; then
            if "$WORK/t"; then
                ok "C: shipped helper compiles clean ($CC -Wall -Wextra -Werror) and guard logic correct (omit->suppress, else->emit)"
            else
                err "C: helper compiled but emission guard behaviour is wrong"
            fi
        else
            err "C: shipped helper did NOT compile clean under -Wall -Wextra -Werror"
            sed 's/^/      /' "$WORK/cc.log" >&2 || true
        fi
    fi
fi

echo
if (( fail == 0 && skipped )); then
    printf 'SKIP: qemu-waet-mode gate: tier C not run (exit 77 = not verified, NOT a pass)\n' >&2
    exit 77
fi
if (( fail == 0 )); then
    ok "WAET-mode gate PASS"
    exit 0
fi
printf 'FAIL: qemu-waet-mode gate: %d issue(s)\n' "$fail" >&2
exit 1
