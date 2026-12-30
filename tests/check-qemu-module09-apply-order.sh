#!/usr/bin/env bash
# tests/check-qemu-module09-apply-order.sh -- StealthVM finding F3.
#
# Tree-INDEPENDENT companion to check-qemu-apply-order.sh (which needs a
# pristine QEMU tree and otherwise SKIPs with 77). This gate verifies, with no
# tree, that module 09 applies patches/qemu-acpi/*.patch in a DETERMINISTIC
# version order that matches the documented order -- not bash's lexicographic
# glob order, which places v3-delta AFTER v18/v19/v20 ('v1' < 'v3') even though
# the README calls v3-delta the first patch on the base.
#
# Checks:
#   G1  modules/09-qemu-acpi-hardening.sh reorders the patch list with
#       `sort -V` before the apply loop (not a bare `for p in "$pdir"/*.patch`).
#   G2  Under `sort -V`, v3-delta precedes v18/v19/v20 (the three acpi-build.c
#       patches land base-first), AND bare lexicographic `sort` does NOT -- i.e.
#       the version sort is load-bearing here, confirming the fix matters.
#   G3  patches/qemu-acpi/README.md documents version/`sort -V` order and no
#       longer claims plain "alphanumeric filename order".
#
# Exit: 0 pass | 1 fail | 2 setup error.

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
MOD9="${REPO_ROOT}/modules/09-qemu-acpi-hardening.sh"
PATCH_DIR="${QEMU_ACPI_PATCH_DIR:-${REPO_ROOT}/patches/qemu-acpi}"
README="${PATCH_DIR}/README.md"

fail=0
info() { printf 'ok  : %s\n' "$*"; }
err()  { printf 'FAIL: %s\n' "$*" >&2; fail=$((fail + 1)); }

for f in "$MOD9" "$PATCH_DIR" "$README"; do
    [[ -e "$f" ]] || { printf 'setup: missing %s\n' "$f" >&2; exit 2; }
done

# --- G1: module 09 sorts the patch list with `sort -V` ----------------
if grep -qE 'sort -V' "$MOD9"; then
    info "G1 module 09 reorders the apply list with 'sort -V'"
else
    err "G1 module 09 does NOT use 'sort -V' -- the apply loop would run in bash lexicographic glob order (v3-delta after v18/v19/v20)."
fi

# --- G2: version order is load-bearing (v3 before v18/19/20) ----------
shopt -s nullglob
vpatches=( "$PATCH_DIR"/v*.patch )
shopt -u nullglob
if (( ${#vpatches[@]} == 0 )); then
    err "G2 no v*.patch under $PATCH_DIR"
else
    names=(); for p in "${vpatches[@]}"; do names+=("$(basename "$p")"); done
    order_V="$(printf '%s\n' "${names[@]}" | sort -V)"
    order_lex="$(printf '%s\n' "${names[@]}" | LC_ALL=C sort)"

    pos() { printf '%s\n' "$1" | grep -nxF "$2" | head -1 | cut -d: -f1; }

    v3V=$(pos "$order_V" "v3-delta.patch" || true)
    ok_v=1
    for late in v18-waet-mode.patch v19-dmar-mode.patch v20-ich9-profile.patch; do
        if printf '%s\n' "${names[@]}" | grep -qxF "$late"; then
            lp=$(pos "$order_V" "$late")
            if [[ -z "$v3V" || -z "$lp" || "$v3V" -ge "$lp" ]]; then
                err "G2 sort -V order wrong: v3-delta (pos ${v3V:-?}) must precede $late (pos ${lp:-?})"
                ok_v=0
            fi
        fi
    done
    (( ok_v )) && info "G2 sort -V places v3-delta before v18/v19/v20 (base-first, as documented)"

    # Confirm the bug the fix addresses: bare lexicographic sort misorders it.
    v3L=$(pos "$order_lex" "v3-delta.patch" || true)
    v18L=$(pos "$order_lex" "v18-waet-mode.patch" || true)
    if [[ -n "$v3L" && -n "$v18L" && "$v3L" -gt "$v18L" ]]; then
        info "G2 confirmed: bare lexicographic glob WOULD misorder (v3-delta pos $v3L after v18 pos $v18L) -- the sort -V fix is load-bearing"
    else
        info "note: lexicographic and version order agree for v3/v18 here (fix still enforces determinism)"
    fi
fi

# --- G3: README documents version / sort -V order --------------------
if grep -qiE 'sort -V|version-sorted' "$README"; then
    info "G3 README documents version/sort -V apply order"
else
    err "G3 README does not document version/sort -V order"
fi
if grep -qE 'in alphanumeric filename order' "$README"; then
    err "G3 README still claims 'alphanumeric filename order' (stale after F3)"
fi

printf '\n'
if [[ "$fail" -gt 0 ]]; then
    printf 'FAIL: %d module-09 apply-order issue(s)\n' "$fail" >&2
    exit 1
fi
info "module 09 applies qemu-acpi patches in documented version order (F3)"
exit 0
