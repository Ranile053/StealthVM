#!/usr/bin/env bash
# tests/check-qemu-dmar-mode.sh -- StealthVM R23 F8
#
# Dedicated static gate for the DMAR/IVRS IOMMU-ACPI emission policy
# (v19-dmar-mode) and its bash wiring.  Mirrors check-qemu-waet-mode.sh.
# Three tiers:
#
#   A. Patch structure (always): v19 exists, adds the static helper
#      stealthvm_iommu_acpi_should_emit(const char *mode_var), and WRAPS both
#      IOMMU-dispatch branches -- acpi_add_table()+build_dmar_q35() (Intel VT-d)
#      and acpi_add_table()+build_amd_iommu() (AMD-Vi) -- so each table's RSDT
#      slot is suppressed too, not just the bytes.  The Intel branch reads
#      STEALTHVM_ACPI_DMAR_MODE, the AMD branch STEALTHVM_ACPI_IVRS_MODE.
#   B. Wiring coherence (always): module 09 registers v19 (gate "-") and
#      resolve_iommu_acpi_policy() resolves ACPI_DMAR_MODE / ACPI_IVRS_MODE ->
#      STEALTHVM_ACPI_DMAR_MODE / STEALTHVM_ACPI_IVRS_MODE with a fail-closed
#      native path that consults the canonical acpi.present.DMAR /
#      acpi.present.IVRS (or acpi.iommu_table_present); module 06 sources the
#      env file and injects per-domain <qemu:env> for both vars;
#      stealthvm.conf.example documents ACPI_DMAR_MODE + ACPI_IVRS_MODE.
#   C. Compile + behaviour (best-effort): extract the SHIPPED helper from the
#      patch, compile it (-Wall -Wextra -Werror) with stubs, and assert the
#      guard emits for unset/keep/native/unknown and suppresses for "omit".
#      Skipped (reported, not failed) when no C compiler is present.
#
# Exit: 0 all three tiers pass; 1 a check failed; 2 setup error; 77 no C
# compiler, so tier C did not run (NOT a pass, even if A and B are clean).

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
PATCH="${REPO_ROOT}/patches/qemu-acpi/v19-dmar-mode.patch"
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
grep -Eq '^\+static bool stealthvm_iommu_acpi_should_emit\(const char \*mode_var\)' "$PATCH" \
    || err "A: v19 does not define static helper stealthvm_iommu_acpi_should_emit(const char *mode_var)"
grep -Eq '^\+    return !\(mode && !strcmp\(mode, "omit"\)\);' "$PATCH" \
    || err "A: v19 helper does not implement the emit-unless-omit rule"
grep -Eq '^\+        if \(stealthvm_iommu_acpi_should_emit\("STEALTHVM_ACPI_DMAR_MODE"\)\) \{' "$PATCH" \
    || err "A: v19 does not wrap the Intel VT-d (DMAR) branch with STEALTHVM_ACPI_DMAR_MODE"
grep -Eq '^\+        if \(stealthvm_iommu_acpi_should_emit\("STEALTHVM_ACPI_IVRS_MODE"\)\) \{' "$PATCH" \
    || err "A: v19 does not wrap the AMD-Vi (IVRS) branch with STEALTHVM_ACPI_IVRS_MODE"
grep -Eq '^\+            build_dmar_q35\(tables_blob, tables->linker,' "$PATCH" \
    || err "A: guard does not cover build_dmar_q35 (DMAR)"
grep -Eq '^\+            build_amd_iommu\(tables_blob, tables->linker,' "$PATCH" \
    || err "A: guard does not cover build_amd_iommu (IVRS)"
grep -Eq '^\+            acpi_add_table\(table_offsets, tables_blob\);' "$PATCH" \
    || err "A: guard does not cover acpi_add_table (RSDT slot would leak)"
grep -Eq '^-        build_dmar_q35\(tables_blob, tables->linker,' "$PATCH" \
    || err "A: v19 does not remove the unconditional build_dmar_q35"
grep -Eq '^-        build_amd_iommu\(tables_blob, tables->linker,' "$PATCH" \
    || err "A: v19 does not remove the unconditional build_amd_iommu"
grep -q 'g_getenv(mode_var)' "$PATCH" \
    || err "A: helper does not read the per-table mode env var via g_getenv(mode_var)"
(( fail == 0 )) && ok "A: v19 wraps both IOMMU-ACPI branches behind stealthvm_iommu_acpi_should_emit()"

# ── B. Wiring coherence ────────────────────────────────────────────────────
grep -Eq '\["v19-dmar-mode\.patch"\]="-"' "$MOD09" \
    || err "B: module 09 gate_for does not register v19 as always-apply (\"-\")"
grep -q 'resolve_iommu_acpi_policy' "$MOD09" \
    || err "B: module 09 has no resolve_iommu_acpi_policy"
# module 09 reads the operator knob (ACPI_*_MODE) then the fallback
# (STEALTHVM_ACPI_*_MODE) and hands both to the shared resolve_acpi_table_mode
# (first-set-wins is done inside the resolver, not via a nested ${a:-${b}}).
grep -Eq '"\$\{ACPI_DMAR_MODE:-\}" "\$\{STEALTHVM_ACPI_DMAR_MODE:-\}"' "$MOD09" \
    || err "B: module 09 does not read ACPI_DMAR_MODE / STEALTHVM_ACPI_DMAR_MODE"
grep -Eq '"\$\{ACPI_IVRS_MODE:-\}" "\$\{STEALTHVM_ACPI_IVRS_MODE:-\}"' "$MOD09" \
    || err "B: module 09 does not read ACPI_IVRS_MODE / STEALTHVM_ACPI_IVRS_MODE"
grep -q 'acpi\.present\.DMAR' "$MOD09" \
    || err "B: module 09 DMAR native path does not consult canonical acpi.present.DMAR"
grep -q 'acpi\.present\.IVRS' "$MOD09" \
    || err "B: module 09 IVRS native path does not consult canonical acpi.present.IVRS"
grep -q 'acpi\.iommu_table_present' "$MOD09" \
    || err "B: module 09 native path does not accept the rolled-up acpi.iommu_table_present"
grep -q 'fail-closed' "$MOD09" \
    || err "B: module 09 native path is not documented/implemented fail-closed"
grep -q 'STEALTHVM_ACPI_DMAR_MODE=' "$MOD09" \
    || err "B: module 09 does not persist STEALTHVM_ACPI_DMAR_MODE"
grep -q 'STEALTHVM_ACPI_IVRS_MODE=' "$MOD09" \
    || err "B: module 09 does not persist STEALTHVM_ACPI_IVRS_MODE"
grep -q 'acpi-iommu-env' "$MOD06" \
    || err "B: module 06 does not source the IOMMU-ACPI env file"
grep -q "qemu:env name='STEALTHVM_ACPI_DMAR_MODE'" "$MOD06" \
    || err "B: module 06 does not inject <qemu:env name='STEALTHVM_ACPI_DMAR_MODE'>"
grep -q "qemu:env name='STEALTHVM_ACPI_IVRS_MODE'" "$MOD06" \
    || err "B: module 06 does not inject <qemu:env name='STEALTHVM_ACPI_IVRS_MODE'>"
grep -Eq '^ACPI_DMAR_MODE=' "$CONF" \
    || err "B: stealthvm.conf.example does not document ACPI_DMAR_MODE"
grep -Eq '^ACPI_IVRS_MODE=' "$CONF" \
    || err "B: stealthvm.conf.example does not document ACPI_IVRS_MODE"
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
    WORK="$(mktemp -d "${TMPDIR:-/tmp}/dmar-shape.XXXXXX")"
    trap 'rm -rf -- "$WORK"' EXIT
    # Extract the shipped helper verbatim (strip leading '+').
    awk '/^\+static bool stealthvm_iommu_acpi_should_emit\(const char \*mode_var\)/{on=1}
         on{sub(/^\+/,""); print}
         on&&/^\+?\}/{exit}' "$PATCH" > "$WORK/helper.inc"
    if ! grep -q 'stealthvm_iommu_acpi_should_emit' "$WORK/helper.inc"; then
        err "C: could not extract helper from patch"
    else
        cat > "$WORK/t.c" <<'EOF'
#include <stdbool.h>
#include <string.h>
#include <stdio.h>
static const char *test_mode;
/* stub: the helper passes the env-var NAME; return the test value regardless
 * of which table's var it asks for (DMAR or IVRS -- same logic). */
static const char *g_getenv(const char *n) { (void)n; return test_mode; }
#include "helper.inc"
static int once(const char *var) {
    return stealthvm_iommu_acpi_should_emit(var) ? 1 : 0;
}
int main(void) {
    int rc = 0;
    struct { const char *m; int w; } cs[] = {
        {0,1}, {"",1}, {"keep",1}, {"native",1}, {"x",1}, {"omit",0}
    };
    const char *vars[] = { "STEALTHVM_ACPI_DMAR_MODE", "STEALTHVM_ACPI_IVRS_MODE" };
    for (size_t v = 0; v < sizeof(vars)/sizeof(vars[0]); v++) {
        for (size_t i = 0; i < sizeof(cs)/sizeof(cs[0]); i++) {
            test_mode = cs[i].m;
            int g = once(vars[v]);
            if (g != cs[i].w) {
                printf("  var=%s mode=%s emit=%d want=%d MISMATCH\n",
                       vars[v], cs[i].m ? cs[i].m : "(unset)", g, cs[i].w);
                rc = 1;
            }
        }
    }
    return rc;
}
EOF
        if "$CC" -I"$WORK" -Wall -Wextra -Werror -std=c11 -o "$WORK/t" "$WORK/t.c" 2>"$WORK/cc.log"; then
            if "$WORK/t"; then
                ok "C: shipped helper compiles clean ($CC -Wall -Wextra -Werror) and guard logic correct for DMAR+IVRS (omit->suppress, else->emit)"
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
    printf 'SKIP: qemu-dmar-mode gate: tier C not run (exit 77 = not verified, NOT a pass)\n' >&2
    exit 77
fi
if (( fail == 0 )); then
    ok "DMAR/IVRS-mode gate PASS"
    exit 0
fi
printf 'FAIL: qemu-dmar-mode gate: %d issue(s)\n' "$fail" >&2
exit 1

