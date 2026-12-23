#!/usr/bin/env bash
# tests/conf-example-lint.sh — R13 guard: stealthvm.conf.example must be clean.
#
# Fails if:
#   (a) `bash -n stealthvm.conf.example` reports a syntax error
#   (b) any diff-frame scaffolding ('---', '+++', '@@') leaks into the file
#       (regression that produced the R10 blocker B1 paste)
#   (c) shellcheck is installed and reports an error (SC2xxx/SC1xxx) — warnings
#       about intentional constructs (SC2034 unused var, SC2155 masked return)
#       are suppressed; style noise never fails the lint.
#
# Exit 0 on clean, non-zero otherwise. Intended to be wired into CI.
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
CONF="${REPO_ROOT}/stealthvm.conf.example"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
pass() { printf 'ok  : %s\n' "$*"; }

[[ -f "${CONF}" ]] || fail "missing ${CONF}"

# (a) Syntax must be parseable by bash.
if ! bash -n -- "${CONF}" 2>/tmp/conf-example-lint.$$.bashn.err; then
    cat /tmp/conf-example-lint.$$.bashn.err >&2
    rm -f /tmp/conf-example-lint.$$.bashn.err
    fail "bash -n failed on stealthvm.conf.example"
fi
rm -f /tmp/conf-example-lint.$$.bashn.err
pass "bash -n stealthvm.conf.example"

# (b) No unified-diff scaffolding at the start of any line.
#     Anchored, PCRE-literal (to allow escaped plus in the alternation).
if grep -Pn '^(---|\+\+\+|@@)' -- "${CONF}" >/tmp/conf-example-lint.$$.diffleak 2>/dev/null; then
    printf 'diff-frame scaffolding found in %s:\n' "${CONF}" >&2
    cat /tmp/conf-example-lint.$$.diffleak >&2
    rm -f /tmp/conf-example-lint.$$.diffleak
    fail "diff-frame scaffolding leaked into stealthvm.conf.example"
fi
rm -f /tmp/conf-example-lint.$$.diffleak
pass "no diff-frame scaffolding"

# (c) shellcheck is optional — only exercised when the tool is on PATH.
#     We disable warnings that trigger on intentional config-file idioms:
#       SC2034 var appears unused (sourced consumers — common in .env style)
#       SC2155 declare and assign separately (random SMBIOS seeds inline)
#       SC2016 single-quoted var (documentation strings)
#       SC1091 not following source (not applicable to leaf config)
#       SC2206 word-splitting on array= (NIC_OUI_POOL is a tagged array)
#     Severity gate is "error" — warnings and info never fail the lint.
if command -v shellcheck >/dev/null 2>&1; then
    if ! shellcheck \
        --severity=error \
        --shell=bash \
        --exclude=SC2034,SC2155,SC2016,SC1091,SC2206 \
        -- "${CONF}"; then
        fail "shellcheck error on stealthvm.conf.example"
    fi
    pass "shellcheck (severity=error)"
else
    printf 'skip: shellcheck not installed\n'
fi

pass "conf-example-lint: all checks clean"
exit 0
