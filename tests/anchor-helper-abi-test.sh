#!/usr/bin/env bash
# tests/anchor-helper-abi-test.sh -- StealthVM R10 D1
set -Eeuo pipefail
STEALTHVM_ROOT="${STEALTHVM_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
TAG='[abi-test]'
log()   { printf '%s %s %s\n' "$(date +%H:%M:%S)" "$TAG" "$*"; }
die_t() { printf '%s %s FATAL %s\n' "$(date +%H:%M:%S)" "$TAG" "$*" >&2; exit "${2:-1}"; }

ALLOW_NON_ROOT=0; SOURCE_ONLY=0
for arg in "$@"; do case "$arg" in
    --no-root) ALLOW_NON_ROOT=1 ;;
    --source-only) SOURCE_ONLY=1 ;;
    -h|--help) sed -n '1,25p' "$0"; exit 0 ;;
    *) die_t "unknown arg: $arg" 2 ;;
esac; done

if [[ "$ALLOW_NON_ROOT" -eq 0 && ${EUID:-$(id -u)} -ne 0 ]]; then die_t "must run as root (or pass --no-root)"; fi
command -v gcc >/dev/null 2>&1 || die_t "gcc missing" 3
command -v sha256sum >/dev/null 2>&1 || die_t "sha256sum missing" 3

HELPER_SRC="${STEALTHVM_ROOT}/templates/stealthvm-anchor-helper.c"
ABI_CHECK_SRC="${STEALTHVM_ROOT}/tests/anchor-helper-abi-check.c"
ABI_EXPECTED="${STEALTHVM_ROOT}/tests/anchor-abi-manifest.expected"
UAPI_FALLBACK="${STEALTHVM_ROOT}/templates/uapi-stealthvm-anchor.h"
[[ -r "$HELPER_SRC" ]] || die_t "missing $HELPER_SRC" 4
[[ -r "$ABI_CHECK_SRC" ]] || die_t "missing $ABI_CHECK_SRC" 4
[[ -r "$ABI_EXPECTED" ]] || die_t "missing $ABI_EXPECTED" 4

resolve_uapi_header() {
    local cand
    for cand in \
        "${KVM_SRC_DIR:-/usr/src/linux-stealthvm}/include/uapi/linux/kvm.h" \
        "/lib/modules/$(uname -r 2>/dev/null)/build/include/uapi/linux/kvm.h" \
        "/usr/src/linux/include/uapi/linux/kvm.h" \
        "$UAPI_FALLBACK"; do
        if [[ -r "$cand" ]] && grep -q 'stealthvm_anchor_state' "$cand" 2>/dev/null; then
            printf '%s\n' "$cand"; return 0
        fi
    done
    return 1
}

UAPI_HDR=$(resolve_uapi_header) || die_t "no UAPI header with stealthvm_anchor_state" 5
log "UAPI header: $UAPI_HDR"

WORK=$(mktemp -d /tmp/stealthvm-abi-test.XXXXXX)
trap 'rm -rf "$WORK"' EXIT
HDR_DIR=$(dirname "$(dirname "$(dirname "$UAPI_HDR")")")
[[ "$UAPI_HDR" == "$UAPI_FALLBACK" ]] && HDR_DIR="$(dirname "$UAPI_HDR")"

log "compile abi-check"
gcc -Werror -O2 -Wall -Wextra -std=gnu11 -I"$HDR_DIR" -include "$UAPI_HDR" -o "$WORK/abi-check" "$ABI_CHECK_SRC" || die_t "abi-check compile failed (UAPI drift)" 4
log "compile helper"
gcc -Werror -O2 -Wall -Wextra -std=gnu11 -o "$WORK/stealthvm-anchor-helper" "$HELPER_SRC" || die_t "helper compile failed" 4

if [[ "$SOURCE_ONLY" -eq 1 ]]; then log "source-only ok"; exit 0; fi
"$WORK/abi-check" >/dev/null 2>&1 || die_t "abi-check runtime failed" 6
ACTUAL=$("$WORK/stealthvm-anchor-helper" --probe-abi 2>&1 | head -n1)
EXPECTED=$(head -n1 "$ABI_EXPECTED")
if [[ "$ACTUAL" != "$EXPECTED" ]]; then
    printf -- '--- expected ---\n%s\n--- actual ---\n%s\n' "$EXPECTED" "$ACTUAL" >&2
    die_t "ABI tag mismatch" 6
fi
TAG_SHA=$(printf '%s' "$ACTUAL" | sha256sum | awk '{print $1}')
log "ABI-TAG ok: $TAG_SHA"
exit 0
