#!/usr/bin/env bash
# Exercise the standalone refusal gate on synthetic diff fragments.
# R23 default-kernel-on policy:
#   * static defects (AR-34/AR-37) in a selected lane ALWAYS block and can
#     never be bypassed by a build-evidence record;
#   * KVM lane with no static defect + STEALTHVM_KVM_BUILD=1 (shipped default)
#     PASSES preflight without a pre-build record (no build is observed);
#   * KVM lane review-only (STEALTHVM_KVM_BUILD=0) needs an evidence record;
#   * AR-35 cross-mm helper is DECOUPLED: non-blocking informational note unless
#     opted in via STEALTHVM_UUID_HELPER_DEPLOY=true (then record-gated).
set -euo pipefail

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
mkdir -p "$work/tests" "$work/patches/kvm" "$work/patches/qemu-acpi" "$work/templates"
gate="$work/tests/check-build-unverified-artifacts.sh"
cp -- "$here/check-build-unverified-artifacts.sh" "$gate"
kvm="$work/patches/kvm/stealthvm-uuid-ioctl.patch"
qemu="$work/patches/qemu-acpi/fixture.patch"
# AR-35 helper sources must exist (readable) for the opt-in lane read-check.
helper_a="$work/templates/stealthvm-anchor-helper.c"
helper_b="$work/templates/stealthvm-set-vm-uuid.c"
printf '/* synthetic helper */\nint main(void){return 0;}\n' > "$helper_a"
printf '/* synthetic helper */\nint main(void){return 0;}\n' > "$helper_b"
# Synthetic revision and artifact. No real Git metadata or build is needed.
git() {
    case "$1 $2" in
        'rev-parse --show-prefix') return 0 ;;
        'rev-parse --verify') printf '%040d\n' 1 ;;
        'show -s') echo 1577836800 ;;
        'diff --no-ext-diff') return "${DIRTY:-0}" ;;
        *) return 2 ;;
    esac
}
export -f git
export STEALTHVM_KVM_ARTIFACT="$work/artifact"
export STEALTHVM_QEMU_ARTIFACT="$work/artifact" STEALTHVM_HELPER_ARTIFACT="$work/artifact"
printf 'synthetic' > "$work/artifact"
digest=$(sha256sum "$work/artifact")
digest=${digest%% *}
record="$work/dummy"
evidence() {
    printf '{"commit":"%040d","targets":{"%s":{"result":"%s","completed_at":"%s","artifact_sha256":"%s","boot":"%s"}}}\n' \
        "${2:-1}" "$1" "${3:-pass}" "${4:-2021-01-01T00:00:00Z}" "${5:-$digest}" "${6:-pass}" > "$record"
}
evidence kvm

# expect <rc> <msg> <KVM_PATCH> <QEMU_ACPI_BUILD> <record> [KVM_BUILD=0] [HELPER=false]
expect() {
    local expected="$1" message="$2" kvm_p="$3" qemu_p="$4" rec="$5"
    local kbuild="${6:-0}" helper="${7:-false}" rc=0 out
    out="$(KVM_PATCH="$kvm_p" QEMU_ACPI_BUILD="$qemu_p" STEALTHVM_BUILD_VERIFIED_RECORD="$rec" \
           STEALTHVM_KVM_BUILD="$kbuild" STEALTHVM_UUID_HELPER_DEPLOY="$helper" \
           bash "$gate" 2>&1)" || rc=$?
    if [[ "$rc" != "$expected" || "$out" != *"$message"* ]]; then
        printf 'FAIL: expected rc=%s and "%s", got rc=%s\n%s\n' "$expected" "$message" "$rc" "$out" >&2
        exit 1
    fi
    printf 'ok  : rc=%s, %s\n' "$rc" "$message"
}

# ---- AR-34 static defect: nested function definition in ioctl switch -------
cat > "$kvm" <<'DIFF'
@@ -1 +1,4 @@
+static void nested(void)
+{
+}
  switch (ioctl) {
DIFF
# not selected -> informational, never blocks
expect 0 'detected: AR-34' false false ''
# a static defect blocks EVEN with STEALTHVM_KVM_BUILD=1 (build never bypasses it)
expect 1 'static defect was detected' true false '' 1
# a static defect is never bypassed by an evidence record either
expect 1 'static defect was detected' true false "$record" 0
# DEFINE_SPINLOCK file-scope construct inside the body, with build=1 -> still blocks
printf '%s\n' '@@ -1 +1,2 @@' '+DEFINE_SPINLOCK(example);' '  switch (ioctl) {' > "$kvm"
expect 1 'detected: AR-34' true false "$record" 1

# Separate hunks must not share scope markers. A removed include and an
# ordinary system header must not count as added stale includes.
printf '%s\n' '@@ -0,0 +1 @@' '+DEFINE_SPINLOCK(example);' \
    '@@ -10 +11,2 @@' '  switch (ioctl) {' '+  break;' > "$kvm"
printf '%s\n' '@@ -1 +1 @@' '-#include "hw/boards.h"' '+#include <stddef.h>' > "$qemu"
expect 0 'no static defect detected' false false ''

# ---- clean KVM patch: the R23 default-on lane ------------------------------
# shipped default: KVM_PATCH=true + STEALTHVM_KVM_BUILD=1, no record -> PASS
expect 0 'build/link success are unverified' true false '' 1
# review-only (build=0), no record -> refused (needs evidence)
expect 1 'no approved isolated-build evidence' true false '' 0
# review-only (build=0) + record -> allowed on attestation
expect 0 'deploy allowed on operator isolated-build attestation' true false "$record" 0
DIRTY=1 expect 1 'clean tracked revision' true false "$record"
: > "$record"
expect 1 'no approved isolated-build evidence' true false "$record"
printf '%s\n' 'invalid json' > "$record"
expect 1 'unmatched operator evidence' true false "$record"
evidence kvm 2
expect 1 'commit or result mismatch' true false "$record"
evidence kvm 1 fail
expect 1 'commit or result mismatch' true false "$record"
evidence kvm 1 pass 2019-01-01T00:00:00Z
expect 1 'time outside revision interval' true false "$record"
evidence kvm 1 pass 2099-01-01T00:00:00Z
expect 1 'time outside revision interval' true false "$record"
evidence kvm 1 pass '' wrong
expect 1 'artifact mismatch' true false "$record"
evidence kvm
expect 1 'no approved isolated-build evidence' true true "$record"
# AR-35 stays a visible, UNRESOLVED, NON-blocking note on the default lane
expect 0 'NOTE: AR-35 unresolved' true false '' 1

# ---- AR-37 QEMU include relocation -----------------------------------------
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
# QEMU lane (out of scope default): selected + record -> allowed; no record -> refused
evidence qemu
expect 0 'deploy allowed on operator isolated-build attestation' false true "$record"
expect 1 'no approved isolated-build evidence' false true ''

# ---- AR-35 helper lane (opt-in, decoupled from KVM_PATCH) -------------------
# opt-in + no record -> refused, AR-35 unresolved
expect 1 'AR-35 is unresolved' false false '' 0 true
# opt-in + record -> allowed on build+boot attestation
evidence helper 1 pass '' '' fail
expect 1 'commit or result mismatch' false false "$record" 0 true
evidence helper
expect 0 'Helper lane allowed on operator isolated build+boot attestation' false false "$record" 0 true

# ---- error paths -----------------------------------------------------------
# Simulate a parser failure without changing system tools or real patches.
(
    awk() { return 2; }
    export -f awk
    expect 2 'AR-34 scan failed' true false "$record" 1
)
# Unreadable helper source when the helper lane is opted in -> error 2.
rm -f "$helper_a"; mkdir "$helper_a"
expect 2 'cannot read helper source' false false "$record" 0 true
rmdir "$helper_a"; printf 'int main(void){return 0;}\n' > "$helper_a"
# Unreadable patch -> error 2.
mkdir "$work/patches/qemu-acpi/unreadable.patch"
expect 2 'cannot read patch' false true "$record"

printf '\nALL build-unverified-artifacts scenarios passed\n'
