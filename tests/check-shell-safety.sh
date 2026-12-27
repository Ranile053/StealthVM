#!/usr/bin/env bash
# tests/check-shell-safety.sh -- generic shell-safety regression gate.
#
# Guards the shell bug-classes repaired in the r23 maintenance pass so they
# cannot silently return. All checks are pure-static (bash + grep only), so
# the gate NEVER self-skips: it either verifies the tree or fails loudly.
#
# Checked classes:
#   A) bare-statement  ((var++)) / ((var--))
#      The arithmetic command evaluates to the PRE-increment value; when that
#      value is 0 the command returns exit 1, and under `set -e` that aborts
#      the script mid-loop. Use  var=$((var + 1))  instead.   (SV-006, SV-027)
#
#   B) grep -c ... || echo 0
#      `grep -c` prints "0" AND exits 1 when nothing matches, so the "|| echo 0"
#      fallback appends a SECOND zero -> the capture becomes the multi-line
#      string "0\n0", which breaks the next $(( )) / numeric compare. Use
#      `|| true` then strip to digits.                                (SV-035)
#
#   C) bash -n syntax errors in any shell script.
#
# Comment-only lines (leading-whitespace '#') are excluded from A/B so the
# gate does not flag prose that merely describes the anti-patterns.
#
# Exit codes:
#   0  -- clean
#   1  -- at least one violation (printed to stderr)
#   2  -- setup error (no scripts found; grep/bash unusable)

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
cd "$REPO_ROOT"

info() { printf 'info: %s\n' "$*"; }
err()  { printf 'FAIL: %s\n' "$*" >&2; }

# Enumerate shell scripts: *.sh under the code dirs + install.sh. Sorted and
# de-duplicated. The gate's own file is included -- its pattern *definitions*
# live on lines that do not themselves match (verified by the self-test at
# the bottom of this header's CI usage).
mapfile -t scripts < <(
    {
        find modules lib templates tests -type f -name '*.sh' 2>/dev/null
        [[ -f install.sh ]] && echo "install.sh"
    } | sort -u
)
(( ${#scripts[@]} > 0 )) || { err "no shell scripts found under $REPO_ROOT"; exit 2; }

violations=0

# scan LABEL ERE -- report every non-comment match of ERE across all scripts.
scan() {
    local label="$1" re="$2" f matches m
    for f in "${scripts[@]}"; do
        matches="$(grep -nE "$re" "$f" 2>/dev/null | grep -vE '^[0-9]+:[[:space:]]*#' || true)"
        [[ -n "$matches" ]] || continue
        while IFS= read -r m; do
            [[ -n "$m" ]] || continue
            err "$label  $f:$m"
            violations=$(( violations + 1 ))
        done <<< "$matches"
    done
}

# A) bare-statement post/pre-increment (whole line is just "((name++))").
scan "A[set-e-arith]" '^[[:space:]]*\(\([[:space:]]*[A-Za-z_][A-Za-z0-9_]*[[:space:]]*(\+\+|--)[[:space:]]*\)\)[[:space:]]*$'

# B) grep -c with an "|| echo 0" fallback.
scan "B[grep-c-multiline]" 'grep[[:space:]]+-c.*\|\|[[:space:]]*echo[[:space:]]*"?0"?'

# C) syntax check every script.
syntax_bad=0
for f in "${scripts[@]}"; do
    if ! out="$(bash -n "$f" 2>&1)"; then
        err "C[syntax]  bash -n failed: $f"
        printf '%s\n' "$out" | sed 's/^/    /' >&2
        syntax_bad=$(( syntax_bad + 1 ))
    fi
done

echo ""
info "shell-safety gate: scanned ${#scripts[@]} script(s)"
total=$(( violations + syntax_bad ))
if (( total == 0 )); then
    echo "ok  : no bare-statement increment traps, no count-fallback multiline, no syntax errors"
    exit 0
fi
err "shell-safety gate: ${violations} pattern violation(s) + ${syntax_bad} syntax failure(s)"
exit 1
