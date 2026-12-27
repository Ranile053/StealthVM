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

# AR-64: enumerate shell inputs from the FULL TRACKED file list (git ls-files),
# not a hand-picked set of directories. The previous list walked only
# modules/lib/templates/tests for *.sh (+install.sh), silently excluding tracked
# shell inputs that live elsewhere or carry no .sh extension -- e.g.
# scripts/acpi/*.sh, scripts/probe/*.sh, and the extensionless apply helpers /
# hooks under templates/ that run only AFTER install. A regression in any of
# those never reached this gate's tally. We now include (1) every tracked *.sh,
# (2) every tracked extensionless file whose first line is a sh/bash shebang,
# and (3) the shell-sourced stealthvm.conf.example, then reconcile the scanned
# set against the tracked *.sh total so a coverage gap is reported, never
# silent. The gate's own file is included; its pattern definitions live on lines
# that do not themselves match (A/B are anchored so the `scan` calls do not
# self-trip -- see the comment-filter in scan()).
declare -a scripts=()
declare -a excluded=()
have_git=0
if git -C "$REPO_ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then have_git=1; fi

tracked_sh_total=0
if (( have_git )); then
    while IFS= read -r p; do
        [[ -n "$p" ]] || continue
        scripts+=("$p"); tracked_sh_total=$(( tracked_sh_total + 1 ))
    done < <(git -C "$REPO_ROOT" ls-files -- '*.sh' | sort -u)

    # (2) tracked extensionless files whose first line is a sh/bash shebang.
    while IFS= read -r p; do
        [[ -n "$p" ]] || continue
        case "$p" in *.*) continue ;; esac               # has an extension
        if [[ ! -f "$REPO_ROOT/$p" ]]; then excluded+=("$p (tracked but not a regular file)"); continue; fi
        if head -n1 -- "$REPO_ROOT/$p" 2>/dev/null \
             | grep -qE '^#![[:print:]]*(bash|[/ ]sh|dash|ksh|zsh)([[:space:]]|$)'; then
            scripts+=("$p")
        fi
    done < <(git -C "$REPO_ROOT" ls-files | sort -u)

    # (3) shell-sourced example config.
    [[ -f "$REPO_ROOT/stealthvm.conf.example" ]] && scripts+=("stealthvm.conf.example")
else
    # Fallback outside a git worktree: widen the directory walk to scripts/ and
    # include install.sh + conf.example. (Best-effort; the git path above is
    # authoritative in CI / self-check.)
    mapfile -t scripts < <(
        { find modules lib templates tests scripts -type f -name '*.sh' 2>/dev/null
          [[ -f install.sh ]] && echo "install.sh"
          [[ -f stealthvm.conf.example ]] && echo "stealthvm.conf.example"
        } | sort -u )
fi
mapfile -t scripts < <(printf '%s\n' "${scripts[@]}" | sort -u)
(( ${#scripts[@]} > 0 )) || { err "no shell scripts found under $REPO_ROOT"; exit 2; }

# AR-64: reconcile against the tracked list -- every tracked *.sh must be in the
# scanned set. (True by construction on the git path; this guards the fallback
# and any future filter change from silently dropping tracked scripts.)
coverage_gap=0
if (( have_git )); then
    while IFS= read -r p; do
        [[ -n "$p" ]] || continue
        printf '%s\n' "${scripts[@]}" | grep -qxF "$p" || {
            err "coverage: tracked script NOT scanned: $p"; coverage_gap=$(( coverage_gap + 1 )); }
    done < <(git -C "$REPO_ROOT" ls-files -- '*.sh' | sort -u)
fi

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
# AR-64: report actual coverage -- how many tracked shell inputs were scanned,
# and anything tracked-but-excluded (with a reason), so completeness is visible
# rather than assumed from the gate's name.
info "shell-safety gate: scanned ${#scripts[@]} shell input(s) (tracked *.sh=${tracked_sh_total}, +extensionless shell + conf.example)"
if (( ${#excluded[@]} > 0 )); then
    local_e=""
    for local_e in "${excluded[@]}"; do info "  excluded: ${local_e}"; done
fi
total=$(( violations + syntax_bad + coverage_gap ))
if (( total == 0 )); then
    echo "ok  : no bare-statement increment traps, no count-fallback multiline, no syntax errors; all tracked shell scripts covered"
    exit 0
fi
err "shell-safety gate: ${violations} pattern violation(s) + ${syntax_bad} syntax failure(s) + ${coverage_gap} coverage gap(s)"
exit 1
