#!/usr/bin/env bash
# tests/check-qemu-patch-module-wiring.sh -- StealthVM R25 F3
#
# Static (pre-apply) consistency gate between
#     modules/09-qemu-acpi-hardening.sh      (the `gate_for[...]` assoc. array)
#     patches/qemu-acpi/v*.patch
#     patches/qemu-amd-pci/*.patch
#     patches/qemu-smbios/*.patch
#     patches/qemu-memory/*.patch
#
# Background / rationale
# ----------------------
# Module 09's apply_stealthvm_acpi() iterates every patch under the
# four qemu-* dirs and looks each basename up in its `gate_for`
# associative array to decide whether to apply the patch unconditionally
# ("-"), gate it on an on-disk sentinel, or (when `gate_for[$base]` is
# unset) log a soft "gate_for[$base] 미정의 -- 시도 (future patch?)"
# warning and still apply it. Both failure modes of that mapping are
# silent:
#
#   MISSING_WIRING    -- a patch file exists on disk but has no gate_for
#                        entry. Module 09 only logs a warning and still
#                        applies the patch, so the drift only surfaces
#                        the next time somebody reads the module source.
#   DANGLING_WIRING   -- a gate_for entry references a basename that no
#                        longer exists under any of the four patch
#                        dirs. Dead weight -- silent until someone
#                        notices.
#   DUPLICATE_WIRING  -- the same basename appears in gate_for twice
#                        (bash assoc-array semantics silently keep the
#                        last value; the earlier entries are shadowed).
#
# R24 F1 renamed v12.5-env-helpers -> v12a-env-helpers and v9-mcfg-base
# -> v12b-mcfg-base; any future rename that forgets to update gate_for
# re-introduces exactly these three bugs. This gate catches them before
# patch(1) is ever invoked.
#
# Approach
# --------
# 1. Parse modules/09-qemu-acpi-hardening.sh for the `gate_for` block.
#    awk state machine: enter state on
#        ^[[:space:]]*declare[[:space:]]+-A[[:space:]]+gate_for[[:space:]]*=[[:space:]]*\(
#    exit state on
#        ^[[:space:]]*\)[[:space:]]*$
#    Within the state, match `["<name>"]="<value>"` (whitespace-tolerant)
#    and emit `basename\tsentinel\tline_no` to a TSV. Comments, blank
#    lines, and continuation lines that do not match are tolerated.
# 2. If 0 rows are emitted, the header shape has drifted -- this is a
#    parse regression, exit 2 (do NOT silently pass with "no entries").
# 3. DUPLICATE_WIRING: any basename appearing in 2+ rows is reported
#    with every (line_no, sentinel) occurrence so the operator sees
#    which gate_for lines to reconcile.
# 4. MISSING_WIRING: every `patches/qemu-acpi/v*.patch` basename that
#    does not appear in the parsed gate_for key set is reported.
#    autovirt-base.patch has its own apply path (sentinel
#    `.autovirt-base-applied` set in apply_autovirt_base()) and is
#    deliberately not expected to carry a gate_for entry -- the
#    `v*.patch` glob already excludes it.
# 5. DANGLING_WIRING: every parsed gate_for entry whose basename is
#    not present under any of the four patch dirs is reported with
#    the module-09 line number. The sentinel value itself ("-",
#    "$prefix/iommu-env", etc.) is NOT evaluated or checked --
#    sentinels are runtime operator state, not this static gate's
#    concern.
#
# Exit codes
#   0 -- gate_for is consistent with the four patch dirs.
#   1 -- at least one MISSING_WIRING / DANGLING_WIRING /
#        DUPLICATE_WIRING violation.
#   2 -- setup error (module file missing, qemu-acpi dir missing,
#        parse regression -- the `declare -A gate_for=(` header was
#        renamed or the file restructured, or the qemu-acpi dir holds
#        no v*.patch files at all).
#
# Overrides
#   MODULE_09_FILE=/path       use /path instead of
#                              ${REPO_ROOT}/modules/09-qemu-acpi-hardening.sh
#   PATCH_ROOT_OVERRIDE=/path  use /path/{qemu-acpi,...} instead of
#                              ${REPO_ROOT}/patches
#
# Intended wiring: install.sh --self-check tier alongside
# check-qemu-patch-counts.sh, check-stealthvm-env-collisions.sh, and
# check-qemu-patch-pristine-symbols.sh. Pure-static, no QEMU tree
# needed, so no CI-safe-skip branch is required.

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
MODULE_09="${MODULE_09_FILE:-${REPO_ROOT}/modules/09-qemu-acpi-hardening.sh}"
PATCH_ROOT="${PATCH_ROOT_OVERRIDE:-${REPO_ROOT}/patches}"

PATCH_DIRS=(qemu-acpi qemu-amd-pci qemu-smbios qemu-memory)

info() { printf 'info: %s\n' "$*"; }
err()  { printf 'FAIL: %s\n' "$*" >&2; }

# ---------------------------------------------------------------------
# Setup checks (exit 2 on anything that keeps the gate from running).
# ---------------------------------------------------------------------
if [[ ! -f "$MODULE_09" ]]; then
    err "module 09 file not found: $MODULE_09"
    err "       (set MODULE_09_FILE=/path to override)"
    exit 2
fi
if [[ ! -d "$PATCH_ROOT/qemu-acpi" ]]; then
    err "patches/qemu-acpi dir not found under: $PATCH_ROOT"
    err "       (set PATCH_ROOT_OVERRIDE=/path to override)"
    exit 2
fi

TMP="$(mktemp -d 2>/dev/null || mktemp -d -t stealthvm-r25-f3)"
trap 'rm -rf -- "$TMP"' EXIT

# ---------------------------------------------------------------------
# 1. Parse the gate_for block out of module 09.
#
# awk state machine:
#   - OUTSIDE: scan for the `declare -A gate_for=(` header.
#   - INSIDE : collect `["<name>"]="<value>"` rows until a standalone
#              `)` line closes the block.
# ---------------------------------------------------------------------
: > "$TMP/entries.tsv"
awk '
    BEGIN { in_block = 0 }
    # Enter the gate_for declaration.
    !in_block && $0 ~ /^[[:space:]]*declare[[:space:]]+-A[[:space:]]+gate_for[[:space:]]*=[[:space:]]*\(/ {
        in_block = 1
        next
    }
    !in_block { next }
    # Exit on a standalone close-paren.
    in_block && $0 ~ /^[[:space:]]*\)[[:space:]]*$/ {
        in_block = 0
        next
    }
    # Tolerate comments and blank lines inside the block.
    $0 ~ /^[[:space:]]*#/ { next }
    $0 ~ /^[[:space:]]*$/ { next }
    # Entry line:  ["basename"]="sentinel"
    # Use a paren-tolerant regex so the first [ ... ]= pair is captured
    # regardless of leading whitespace or trailing inline comments.
    {
        line = $0
        if (match(line, /\[[[:space:]]*"[^"]+"[[:space:]]*\][[:space:]]*=[[:space:]]*"[^"]*"/)) {
            m = substr(line, RSTART, RLENGTH)
            # Pull basename: between the first "..." pair
            name = m
            sub(/^\[[[:space:]]*"/, "", name)
            sub(/".*$/, "", name)
            # Pull sentinel: between the second "..." pair
            val = m
            sub(/^[^=]*=[[:space:]]*"/, "", val)
            sub(/"$/, "", val)
            printf "%s\t%s\t%d\n", name, val, NR
        }
    }
' "$MODULE_09" > "$TMP/entries.tsv"

entry_count=$(wc -l < "$TMP/entries.tsv" | tr -d ' ')
if [[ "$entry_count" -eq 0 ]]; then
    err "parsed 0 gate_for entries from $MODULE_09"
    err "       -- the 'declare -A gate_for=(' header was renamed, removed, or"
    err "          the block shape has changed. Fix this gate OR fix the module."
    exit 2
fi

# ---------------------------------------------------------------------
# 2. Collect v*.patch basenames under patches/qemu-acpi/.
# ---------------------------------------------------------------------
shopt -s nullglob
qemu_acpi_patches=( "$PATCH_ROOT/qemu-acpi"/v*.patch )
shopt -u nullglob
if (( ${#qemu_acpi_patches[@]} == 0 )); then
    err "no v*.patch files under $PATCH_ROOT/qemu-acpi"
    err "       -- the patch dir was emptied. Nothing to wire-check against."
    exit 2
fi

: > "$TMP/acpi_vpatches.list"
for p in "${qemu_acpi_patches[@]}"; do
    printf '%s\n' "$(basename "$p")"
done | sort -u > "$TMP/acpi_vpatches.list"

# gate_for basename set (unique).
awk -F'\t' '{print $1}' "$TMP/entries.tsv" | sort -u > "$TMP/gate_keys.list"

# ---------------------------------------------------------------------
# 3. DUPLICATE_WIRING: same basename appears in 2+ gate_for rows.
# ---------------------------------------------------------------------
: > "$TMP/dup.log"
dup_count=0
# Group entries by basename; anything with count>1 is a duplicate.
awk -F'\t' '{print $1}' "$TMP/entries.tsv" | sort | uniq -c \
    | awk '$1 > 1 { print $2 }' > "$TMP/dup.names"

while IFS= read -r name; do
    [[ -z "$name" ]] && continue
    dup_count=$(( dup_count + 1 ))
    {
        printf 'DUPLICATE_WIRING  %s  (%d gate_for entries -- bash assoc-array silently keeps the last)\n' \
            "$name" \
            "$(awk -F'\t' -v n="$name" '$1 == n' "$TMP/entries.tsv" | wc -l | tr -d ' ')"
        awk -F'\t' -v n="$name" '
            $1 == n {
                printf "    module 09:L%-5s sentinel=%s\n", $3, $2
            }
        ' "$TMP/entries.tsv"
    } >> "$TMP/dup.log"
done < "$TMP/dup.names"

# ---------------------------------------------------------------------
# 4. MISSING_WIRING: patches/qemu-acpi/v*.patch basename not in gate_for.
#
#    autovirt-base.patch is naturally excluded by the `v*.patch` glob
#    (its basename does not start with 'v'); the apply path is separate
#    and documented in apply_autovirt_base() via the
#    .autovirt-base-applied sentinel.
# ---------------------------------------------------------------------
: > "$TMP/missing.log"
missing_count=0
# comm -23 A B: lines in A not in B. Both inputs are sorted unique.
while IFS= read -r base; do
    [[ -z "$base" ]] && continue
    missing_count=$(( missing_count + 1 ))
    printf 'MISSING_WIRING    %s  (no gate_for entry in %s)\n' \
        "$base" \
        "modules/$(basename "$MODULE_09")" \
        >> "$TMP/missing.log"
done < <(comm -23 "$TMP/acpi_vpatches.list" "$TMP/gate_keys.list")

# ---------------------------------------------------------------------
# 5. DANGLING_WIRING: gate_for entry whose basename isn't on disk under
#    any of the four patch dirs. Sentinel value is NOT evaluated.
# ---------------------------------------------------------------------
: > "$TMP/dangling.log"
dangling_count=0

# Build a global set of every patch basename under the four dirs
# (used to look up each gate_for key in O(1) via an awk hash).
: > "$TMP/all_patches.list"
for d in "${PATCH_DIRS[@]}"; do
    dir="$PATCH_ROOT/$d"
    [[ -d "$dir" ]] || continue
    shopt -s nullglob
    for pf in "$dir"/*.patch; do
        printf '%s\n' "$(basename "$pf")"
    done
    shopt -u nullglob
done | sort -u > "$TMP/all_patches.list"

# Walk unique gate_for basenames; for each, pick the FIRST occurrence's
# line number (duplicates are already reported by DUPLICATE_WIRING) and
# check presence against the on-disk set.
awk -F'\t' '
    !seen[$1]++ { print $1 "\t" $2 "\t" $3 }
' "$TMP/entries.tsv" > "$TMP/unique_entries.tsv"

while IFS=$'\t' read -r name sentinel lineno; do
    [[ -z "$name" ]] && continue
    if ! grep -qxF -- "$name" "$TMP/all_patches.list"; then
        dangling_count=$(( dangling_count + 1 ))
        printf 'DANGLING_WIRING   %s  (gate_for at %s:L%s, no patch file under %s/{%s}/)\n' \
            "$name" \
            "modules/$(basename "$MODULE_09")" \
            "$lineno" \
            "patches" \
            "$(IFS=,; echo "${PATCH_DIRS[*]}")" \
            >> "$TMP/dangling.log"
    fi
done < "$TMP/unique_entries.tsv"

# ---------------------------------------------------------------------
# 6. Summary + exit.
# ---------------------------------------------------------------------
gate_unique_count=$(wc -l < "$TMP/gate_keys.list" | tr -d ' ')
acpi_patch_count=$(wc -l < "$TMP/acpi_vpatches.list" | tr -d ' ')

echo ""
echo "R25 F3 module-wiring gate -- modules/$(basename "$MODULE_09") vs patches/qemu-*/"
printf '  module                 : %s\n' "$MODULE_09"
printf '  gate_for entries       : %d (rows: %d, unique basenames: %d)\n' \
    "$entry_count" "$entry_count" "$gate_unique_count"
printf '  scanned qemu-acpi/v*   : %d patch(es)\n' "$acpi_patch_count"
printf '  patch root             : %s\n' "$PATCH_ROOT"

if [[ -s "$TMP/missing.log" ]]; then
    echo ""
    echo "=== MISSING_WIRING ==="
    cat "$TMP/missing.log"
fi
if [[ -s "$TMP/dangling.log" ]]; then
    echo ""
    echo "=== DANGLING_WIRING ==="
    cat "$TMP/dangling.log"
fi
if [[ -s "$TMP/dup.log" ]]; then
    echo ""
    echo "=== DUPLICATE_WIRING ==="
    cat "$TMP/dup.log"
fi

echo ""
if (( missing_count == 0 && dangling_count == 0 && dup_count == 0 )); then
    printf 'ok  : gate_for map is consistent with patches/qemu-*/\n'
    exit 0
fi

err "module-wiring gate: $missing_count missing, $dangling_count dangling, $dup_count duplicate"
exit 1
