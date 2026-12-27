#!/usr/bin/env bash
# tests/check-stealthvm-env-collisions.sh -- StealthVM R24 F3
#
# Static (pre-apply, pre-compile) checker over patches/qemu-acpi/*.patch
# that flags two classes of STEALTHVM_* env-var surface drift:
#
#   1. DEFAULT_COLLISION -- the same env-var name is read with DIFFERENT
#      default literals in two or more patches, e.g.
#         v10:  stealthvm_env_u32("STEALTHVM_FOO", 42);
#         v11:  stealthvm_env_u32("STEALTHVM_FOO", 100);
#      Even if both patches apply and compile cleanly, the behaviour the
#      guest sees now depends on which translation unit executes first
#      -- a silent cross-patch contract violation.
#
#   2. UNDOCUMENTED_ENV -- an env var is consumed by a patch but is not
#      mentioned in either stealthvm.conf.example or in the human-
#      authored patch-header comments (patches/qemu-acpi/*.patch lines
#      before the first `diff --git`), nor in an optional
#      ENV_VAR_REFERENCE section of patches/qemu-acpi/README.md if one
#      exists.  Operators cannot tune what they cannot read about.
#
# Scope
# -----
#   patches/qemu-acpi/*.patch  (patches/kvm/ has its own module_param
#                               surface; patches/qemu-memory and
#                               patches/qemu-smbios do not use the
#                               stealthvm_env_* helper family.)
#
# Approach (bash + awk)
# ---------------------
# 1. For each patch, scan `+` lines (ignoring `+++` headers and block-
#    comment continuations) for
#        stealthvm_env_{flag,u32,u64}\s*\(\s*"STEALTHVM_[A-Z0-9_]+"
#        (                                                \s*,\s*<default>)?\)
#    stealthvm_env_flag takes NO default argument (returns bool from a
#    present/absent-or-zero check), so flag sites contribute a fixed
#    sentinel "<flag>" default rather than a literal token.  u32/u64
#    sites carry a textual default -- a numeric literal, a hex constant,
#    a macro name (e.g. upstream_default), or even an arithmetic
#    expression -- which we record verbatim after whitespace
#    normalisation.
#
# 2. For each (name, patch, default_token) triple:
#      - record every distinct default_token seen per name;
#      - if cardinality > 1, that name is a DEFAULT_COLLISION (dump the
#        patches and tokens).  Multiple sites in the SAME patch that
#        use the same default_token are deduped first so "v14 reads
#        STEALTHVM_FOO 20 times with default 460800" is one data point,
#        not twenty.
#
# 3. UNDOCUMENTED_ENV check: for every unique name seen, grep for it
#    whole-word in
#        stealthvm.conf.example
#        patches/qemu-acpi/README.md
#        patches/qemu-acpi/*.patch   (but ONLY the lines before the
#                                      first `diff --git` of each patch
#                                      -- the authored comment header,
#                                      not the `+` lines that just
#                                      consumed the name)
#    If the name is absent from all three, it is undocumented.
#
# Exit codes
#   0 -- no collisions AND no undocumented names.
#   1 -- at least one DEFAULT_COLLISION or UNDOCUMENTED_ENV violation.
#   2 -- setup error (awk or grep unavailable; not applicable in any
#        environment this checker is meant to run in -- reserved so
#        callers can distinguish "tool busted" from "repo busted".)
#   77 -- could NOT verify: patches/qemu-acpi/ missing / empty, so the
#        gate had nothing to scan. This is NOT a pass -- install.sh
#        self_check() surfaces it as SKIP (prerequisite unavailable).
#
# Overrides
#   PATCH_DIR_OVERRIDE=/path   use /path instead of
#                              ${REPO_ROOT}/patches/qemu-acpi
#   STEALTHVM_ENV_CONF=/path   use /path instead of
#                              ${REPO_ROOT}/stealthvm.conf.example
#
# Intended wiring: static --self-check tier (install.sh self_check()),
# same bucket as tests/check-qemu-patch-counts.sh and R23 F6
# tests/check-qemu-patch-pristine-symbols.sh.

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
PATCH_DIR="${PATCH_DIR_OVERRIDE:-${REPO_ROOT}/patches/qemu-acpi}"
CONF_EX="${STEALTHVM_ENV_CONF:-${REPO_ROOT}/stealthvm.conf.example}"
README_MD="${PATCH_DIR}/README.md"

info() { printf 'info: %s\n' "$*"; }
err()  { printf 'FAIL: %s\n' "$*" >&2; }

# -----------------------------------------------------------------
# CI-safe skip: no patches dir, or dir is empty of *.patch files.
# -----------------------------------------------------------------
if [[ ! -d "$PATCH_DIR" ]]; then
    err "R24 F3 env-collisions gate: could NOT verify -- patch dir not found ($PATCH_DIR). exit 77 = prerequisite unavailable, NOT a pass."
    exit 77
fi

shopt -s nullglob
patches=( "$PATCH_DIR"/*.patch )
shopt -u nullglob
if (( ${#patches[@]} == 0 )); then
    err "R24 F3 env-collisions gate: could NOT verify -- no *.patch files under $PATCH_DIR. exit 77 = prerequisite unavailable, NOT a pass."
    exit 77
fi

TMP="$(mktemp -d 2>/dev/null || mktemp -d -t stealthvm-r24-f3)"
trap 'rm -rf -- "$TMP"' EXIT

# -----------------------------------------------------------------
# 1. Harvest (name, patch, default_token) triples from every patch.
#    Written one TSV row per occurrence to $TMP/raw.tsv; we dedupe
#    identical rows in step 2 so same-patch repeats collapse.
# -----------------------------------------------------------------
: > "$TMP/raw.tsv"
for pf in "${patches[@]}"; do
    pb="$(basename "$pf")"
    awk -v patch="$pb" '
        BEGIN { in_hunk = 0 }
        /^diff --git / || /^--- / { in_hunk = 0; next }
        /^\+\+\+/                { in_hunk = 0; next }
        /^@@ /                   { in_hunk = 1; next }
        !in_hunk { next }
        /^\+/ {
            line = substr($0, 2)
            # strip trailing // line comment
            p = index(line, "//")
            if (p > 0) line = substr(line, 1, p - 1)
            # skip pure block-comment lines
            if (line ~ /^[[:space:]]*\*/) next
            if (line ~ /^[[:space:]]*\/\*/) next
            # scan for every stealthvm_env_{flag,u32,u64}("NAME"[, default])
            s = line
            while (match(s, /stealthvm_env_(flag|u32|u64)[[:space:]]*\([[:space:]]*"STEALTHVM_[A-Z0-9_]+"/)) {
                head = substr(s, RSTART, RLENGTH)
                rest = substr(s, RSTART + RLENGTH)
                # kind: flag | u32 | u64
                k = head
                sub(/^stealthvm_env_/, "", k)
                sub(/[[:space:]]*\(.*$/, "", k)
                # name: the STEALTHVM_* token inside the quoted literal
                n = head
                sub(/^.*"STEALTHVM_/, "STEALTHVM_", n)
                sub(/".*$/, "", n)
                # default token
                if (k == "flag") {
                    dtok = "<flag>"
                } else {
                    # rest starts somewhere after the closing quote of
                    # the name; advance past the first "," (if any)
                    # before the matching ")".  We use a lightweight
                    # paren-depth scanner because defaults can be
                    # arithmetic (e.g. "upstream_default + 1" or
                    # "sizeof(x) - 1") and we want the raw token the
                    # author wrote, trimmed of surrounding whitespace.
                    # If no comma is seen before depth returns to 0,
                    # the call had no default (uncommon for u32/u64 but
                    # possible) and we record "<nodefault>".
                    depth = 1  # we are already inside the opening "("
                    i = 1
                    saw_comma = 0
                    buf = ""
                    while (i <= length(rest)) {
                        c = substr(rest, i, 1)
                        if (c == "(") { depth++; if (saw_comma) buf = buf c }
                        else if (c == ")") {
                            depth--
                            if (depth == 0) break
                            if (saw_comma) buf = buf c
                        }
                        else if (c == "," && depth == 1 && !saw_comma) {
                            saw_comma = 1
                        }
                        else if (saw_comma) {
                            buf = buf c
                        }
                        i++
                    }
                    if (!saw_comma) {
                        dtok = "<nodefault>"
                    } else {
                        # trim leading/trailing whitespace
                        sub(/^[[:space:]]+/, "", buf)
                        sub(/[[:space:]]+$/, "", buf)
                        # collapse internal runs of whitespace to a
                        # single space so "1  +  2" and "1 + 2" match
                        gsub(/[[:space:]]+/, " ", buf)
                        dtok = buf
                    }
                }
                printf "%s\t%s\t%s\t%s\n", n, patch, k, dtok
                s = rest
            }
        }
    ' "$pf" >> "$TMP/raw.tsv"
done

# -----------------------------------------------------------------
# 2. Dedupe identical rows.  A patch that reads STEALTHVM_FOO fifty
#    times with the same default is one data point.
# -----------------------------------------------------------------
sort -u "$TMP/raw.tsv" > "$TMP/uniq.tsv"

# Unique env-var names seen on the consumer side.
awk -F'\t' '{print $1}' "$TMP/uniq.tsv" | sort -u > "$TMP/names.ids"

total_names=$(wc -l < "$TMP/names.ids" | tr -d ' ')
total_patches=${#patches[@]}

# -----------------------------------------------------------------
# 3. DEFAULT_COLLISION detection.
#    For each name, project to the set of distinct (default_token)
#    values across all patches.  More than one => collision; print
#    the per-patch breakdown so the operator sees what to reconcile.
# -----------------------------------------------------------------
: > "$TMP/collisions.log"
collision_count=0
while IFS= read -r name; do
    [[ -z "$name" ]] && continue
    # rows for this name:  name <TAB> patch <TAB> kind <TAB> default
    distinct=$(awk -F'\t' -v n="$name" '$1 == n { print $4 }' "$TMP/uniq.tsv" \
                 | sort -u | wc -l | tr -d ' ')
    if (( distinct > 1 )); then
        collision_count=$(( collision_count + 1 ))
        {
            printf 'DEFAULT_COLLISION  %s  (%d distinct defaults)\n' "$name" "$distinct"
            awk -F'\t' -v n="$name" '$1 == n { printf "    %-32s %-5s default=%s\n", $2, $3, $4 }' "$TMP/uniq.tsv" \
                | sort -u
        } >> "$TMP/collisions.log"
    fi
done < "$TMP/names.ids"

# -----------------------------------------------------------------
# 4. UNDOCUMENTED_ENV detection.
#    A name is documented if it appears whole-word in ANY of:
#      - stealthvm.conf.example
#      - patches/qemu-acpi/README.md
#      - patch-header comments (lines before the first `diff --git`
#        inside each *.patch under patches/qemu-acpi/)
#
#    Build a single documentation corpus so the per-name lookup is
#    one grep, not N file scans.
# -----------------------------------------------------------------
: > "$TMP/doc.corpus"
[[ -r "$CONF_EX" ]] && cat "$CONF_EX" >> "$TMP/doc.corpus"
[[ -r "$README_MD" ]] && cat "$README_MD" >> "$TMP/doc.corpus"
for pf in "${patches[@]}"; do
    awk '/^diff --git / { exit } { print }' "$pf" >> "$TMP/doc.corpus"
done

: > "$TMP/undoc.log"
undoc_count=0
while IFS= read -r name; do
    [[ -z "$name" ]] && continue
    if ! grep -qE "\b${name}\b" "$TMP/doc.corpus"; then
        undoc_count=$(( undoc_count + 1 ))
        # Report which patch(es) consumed it, so the author knows where
        # to add the doc comment.
        consumers=$(awk -F'\t' -v n="$name" '$1 == n { print $2 }' "$TMP/uniq.tsv" \
                      | sort -u | paste -sd ',' -)
        printf 'UNDOCUMENTED_ENV   %s  (consumed by: %s)\n' "$name" "$consumers" >> "$TMP/undoc.log"
    fi
done < "$TMP/names.ids"

# -----------------------------------------------------------------
# 5. Summary + exit.
# -----------------------------------------------------------------
echo ""
echo "R24 F3 env-collisions gate -- patches/qemu-acpi/*.patch"
printf '  patches scanned     : %d\n' "$total_patches"
printf '  unique env-var names: %d\n' "$total_names"
printf '  conf.example        : %s\n' "$CONF_EX"
printf '  README              : %s\n' "$README_MD"

if [[ -s "$TMP/collisions.log" ]]; then
    echo ""
    echo "=== DEFAULT_COLLISION ==="
    cat "$TMP/collisions.log"
fi
if [[ -s "$TMP/undoc.log" ]]; then
    echo ""
    echo "=== UNDOCUMENTED_ENV ==="
    cat "$TMP/undoc.log"
fi

echo ""
if (( collision_count == 0 && undoc_count == 0 )); then
    printf 'ok  : no default collisions, no undocumented STEALTHVM_* env vars\n'
    exit 0
fi

err "env-collisions gate: $collision_count collision(s), $undoc_count undocumented name(s)"
exit 1
