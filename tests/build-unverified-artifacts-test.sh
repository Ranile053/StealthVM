#!/usr/bin/env bash
# Exercise only the standalone refusal gate on synthetic diff fragments.
set -euo pipefail

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
mkdir -p "$work/tests" "$work/patches/kvm" "$work/patches/qemu-acpi"
gate="$work/tests/check-build-unverified-artifacts.sh"
cp -- "$here/check-build-unverified-artifacts.sh" "$gate"
kvm="$work/patches/kvm/stealthvm-uuid-ioctl.patch"
qemu="$work/patches/qemu-acpi/fixture.patch"
# A readable test file must never override a detected defect.
record="$work/dummy"
: > "$record"

expect() {
    local expected="$1" message="$2" rc=0 out
    out="$(KVM_PATCH="$3" QEMU_ACPI_BUILD="$4" STEALTHVM_BUILD_VERIFIED_RECORD="$5" \
           bash "$gate" 2>&1)" || rc=$?
    if [[ "$rc" != "$expected" || "$out" != *"$message"* ]]; then
        printf 'FAIL: expected rc=%s and "%s", got rc=%s\n%s\n' "$expected" "$message" "$rc" "$out" >&2
        exit 1
    fi
    printf 'ok  : rc=%s, %s\n' "$rc" "$message"
}

cat > "$kvm" <<'DIFF'
@@ -1 +1,4 @@
+static void nested(void)
+{
+}
  switch (ioctl) {
DIFF
expect 0 'detected: AR-34' false false ''
expect 1 'static defect was detected' true false "$record"
printf '%s\n' '@@ -1 +1,2 @@' '+DEFINE_SPINLOCK(example);' '  switch (ioctl) {' > "$kvm"
expect 1 'detected: AR-34' true false "$record"

# Separate hunks must not share scope markers. A removed include and
# an ordinary system header must not count as added stale includes.
printf '%s\n' '@@ -0,0 +1 @@' '+DEFINE_SPINLOCK(example);' \
    '@@ -10 +11,2 @@' '  switch (ioctl) {' '+  break;' > "$kvm"
printf '%s\n' '@@ -1 +1 @@' '-#include "hw/boards.h"' '+#include <stddef.h>' > "$qemu"
expect 0 'no static defect detected' false false ''
expect 1 'no approved isolated-build evidence' true true ''

# Exercise a filename outside the original three-file list.
for path in hw/boards.h sysemu/numa.h hw/qdev-properties.h exec/memory.h; do
    printf '@@ -0,0 +1 @@\n+#include "%s"\n' "$path" > "$qemu"
    expect 1 'detected: AR-37' false true "$record"
done
printf '%s\n' '@@ -0,0 +1 @@' '+  # include <exec/memory.h>' > "$qemu"
expect 1 'static defect was detected' false true "$record"
# Relocated QEMU 11.0.3 include paths must not trigger AR-37.
printf '%s\n' '@@ -0,0 +1,4 @@' \
    '+#include "hw/core/boards.h"' \
    '+#include "system/numa.h"' \
    '+#include "hw/core/qdev-properties.h"' \
    '+#include "system/memory.h"' > "$qemu"
expect 0 'no static defect detected' false false ''
expect 0 'deploy allowed on operator isolated-build attestation' true true "$record"
expect 1 'no approved isolated-build evidence' true true ''
# Simulate a parser failure without changing system tools or real patches.
(
    awk() { return 2; }
    export -f awk
    expect 2 'AR-34 scan failed' true false "$record"
)
mkdir "$work/patches/qemu-acpi/unreadable.patch"
expect 2 'cannot read patch' false true "$record"
