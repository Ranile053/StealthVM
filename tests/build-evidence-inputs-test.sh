#!/usr/bin/env bash
# Exercise the refusal reported by CI without a checkout, a build or a pass record.
set -euo pipefail

here="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
mkdir "$work/tests"
gate="$work/tests/check-build-unverified-artifacts.sh"
cp -- "$here/check-build-unverified-artifacts.sh" "$gate"
: > "$work/empty"

expect_refusal() {
    local record="$1" artifact="$2" reason="$3" out rc=0
    out="$(KVM_PATCH=true STEALTHVM_KVM_BUILD=1 QEMU_ACPI_BUILD=true \
        STEALTHVM_UUID_HELPER_DEPLOY=false STEALTHVM_BUILD_VERIFIED_RECORD="$record" \
        STEALTHVM_QEMU_ARTIFACT="$artifact" bash "$gate" 2>&1)" || rc=$?
    if [[ "$rc" != 1 || "$out" != *"qemu: $reason"* ||
          "$out" != *"FAIL: QEMU lane: no approved isolated-build evidence"* ||
          "$out" == *"$work"* ]]; then
        printf 'FAIL: expected a path-free refusal for %s, got rc=%s\n%s\n' "$reason" "$rc" "$out" >&2
        exit 1
    fi
    printf 'ok  : refused (1) — %s\n' "$reason"
}

check_both_inputs() {
    # For the second check the script itself is a nonempty regular file.
    # The artifact check must refuse before Git or the JSON reader is reached.
    expect_refusal "$1" "" "STEALTHVM_BUILD_VERIFIED_RECORD $2"
    expect_refusal "$gate" "$1" "STEALTHVM_QEMU_ARTIFACT $2"
}

check_both_inputs "" "is unset or empty"
check_both_inputs "$work/no such file" "does not resolve to a regular file"
check_both_inputs "$work/tests" "does not resolve to a regular file"
check_both_inputs "$work/empty" "points to an empty file"
chmod 000 "$work/empty"
if [[ -r "$work/empty" ]]; then
    printf 'SKIP: this account can read mode 000 files\n'
else
    check_both_inputs "$work/empty" "is not readable"
fi
