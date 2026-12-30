#!/usr/bin/env bash
# Exercise each real model/reporting branch without requiring a Linux tree.
#
# The end of every gate below, from the line that looks for its tools, runs with
# stand-ins for them. A tier that did not run has to end in 77 (or in 1 if a
# check failed before), never in 0. The same goes for gates that need a source
# tree and get none. Then the three outcomes of check-qemu-patch-counts.sh.
set -euo pipefail
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

# phase <earlier failures> <scenario>: run $work/phase.sh, which sees only the
# tools that are functions here.
phase() {
    local fail="$1" FAIL="$1" MODEL="$work/model" PYMODEL="$work/model" CMODEL="$work/model"
    local WORK="$work" PATCH="$work/patch" vmxc="$work/model" HARNESS="$work/model"
    local SCHEMA_PY="$work/model" FIXTURE="$work/model" PATH="$work/none" pass=0 skipped=0
    section() { echo "$*"; }
    skip() { echo "skip $*"; skipped=$((skipped + 1)); }
    ok() { echo "$*"; }
    err() { echo "FAIL: $*" >&2; fail=$((fail + 1)); }
    bad() { err "$*"; }
    note() { echo "note: $*"; }
    python() { return 0; }
    case "$2" in
        mismatch) python() { return 1; } ;;
        no_python) unset -f python ;;
        no_model) MODEL="$work/missing" ;;
        empty_model) MODEL="$work/empty" ;;
    esac
    source "$work/phase.sh"
}

check() {
    local status=0 out
    out=$(phase "$1" "$2" 2>&1) || status=$?
    if [[ $status != "$3" || "$out" != *"$4"* || ($status != 0 && "$out" == *"gate PASS"*) ]]; then
        printf 'FAIL: %s %s (prior failures=%s) rc=%s\n%s\n' "$gate" "$2" "$1" "$status" "$out" >&2
        exit 1
    fi
}

# tail_of <gate> <first line, as a regex>
tail_of() {
    gate=$1
    tr -d '\r' < "$here/$gate.sh" | sed -n "/^$2\$/,\$p" > "$work/phase.sh"
    [[ -s "$work/phase.sh" ]] || { echo "FAIL: $gate: no line '$2'" >&2; exit 1; }
}

echo fixture > "$work/model"
: > "$work/empty"
: > "$work/patch"
for gate in check-msr-arch-fidelity check-vmcall-fallback-ud check-kvm-cpuid16-forward; do
    tail_of "$gate" 'PY=""'
    check 0 pass 0 'gate PASS'
    check 0 mismatch 1 'mismatch'
    check 0 no_python 77 'SKIP:'
    check 0 no_model 77 'SKIP:'
    check 0 empty_model 77 'SKIP:'
    check 1 no_model 1 'SKIP:'
    printf 'ok: %s model reporting (6 scenarios)\n' "$gate"
done

# A model that needs Python only.
for gate in check-hv-tsc-consistency check-hv-vbs-profile; do
    tail_of "$gate" 'PY=""'
    check 0 pass 0 'gate PASS'
    check 0 mismatch 1 'mismatch'
    check 0 no_python 77 'SKIP:'
    check 1 no_python 1 'skipped'
    printf 'ok: %s model reporting (4 scenarios)\n' "$gate"
done

# check-guest-finalize-pipeline delegates its functional phase to
# check-finalize-gate.sh (which exit-77s when Python is unavailable) and maps
# every non-zero functional result to INCOMPLETE (77). Assert that wiring
# statically; the dynamic model scenarios above cover the shared PY="" gates.
grep -q 'bash "$HERE/check-finalize-gate.sh"' "$here/check-guest-finalize-pipeline.sh" \
    && grep -q 'RESULT: INCOMPLETE' "$here/check-guest-finalize-pipeline.sh" \
    && echo "ok: check-guest-finalize-pipeline delegates functional tier and reports INCOMPLETE on skip" \
    || { echo "FAIL: check-guest-finalize-pipeline delegation/INCOMPLETE wiring missing" >&2; exit 1; }

# Gates that need a compiler; two of them Python as well. The successful run needs
# a real one and is left to the gates themselves.
for gate in check-qemu-waet-mode check-qemu-dmar-mode check-qemu-ich9-profile \
            rdtsc-flatten-accounting-test check-feature-control-init; do
    tail_of "$gate" 'CC=""'
    check 0 pass 77 'SKIP:'
    check 1 pass 1 'compiler'
    printf 'ok: %s compiler reporting (2 scenarios)\n' "$gate"
done
tail_of check-intel-debugctl-fidelity 'PY=""'
check 0 pass 77 'SKIP: not run: C model'
check 0 no_python 77 'SKIP: not run: python model, C model'
check 1 pass 1 'compiler'
printf 'ok: %s model reporting (3 scenarios)\n' "$gate"

# The last tier needs patch(1) and a reference tree. Check the skip marker and
# exit 77 contract statically; the phase-extraction harness above predates the
# array-based skip/needs bookkeeping used by this gate.
grep -q 'NOT COMPLETE: skipped checks are not verified' "$here/tsx-policy-test.sh" \
    && grep -q 'exit 77' "$here/tsx-policy-test.sh" \
    && echo "ok: tsx-policy-test patch tier reporting (static: skip -> exit 77)" \
    || { echo "FAIL: tsx-policy-test lacks skip -> exit 77 reporting" >&2; exit 1; }

# No source tree: nothing is verified.
for gate in check-qemu-acpi-chain test-pmu-fixed-counters; do
    mkdir -p "$work/bare/tests"
    tr -d '\r' < "$here/$gate.sh" > "$work/bare/tests/$gate.sh"
    status=0
    out=$(env -u QEMU_ACPI_TREE -u KVM_SRC_DIR bash "$work/bare/tests/$gate.sh" 2>&1) || status=$?
    [[ $status == 77 && "$out" == *"NOT a pass"* ]] ||
        { printf 'FAIL: %s without a tree: rc=%s\n%s\n' "$gate" "$status" "$out" >&2; exit 1; }
    printf 'ok: %s without a tree\n' "$gate"
done

# Hunk counts: a missing directory is not a damaged patch.
gate=check-qemu-patch-counts
mkdir -p "$work/patches/a" "$work/patches/b"
printf '%s\n' '--- a/f' '+++ b/f' '@@ -1 +1,2 @@' ' one' '+two' > "$work/patches/a/good.patch"
counts() {   # <want rc> <want text> <subdirs>
    local status=0 out
    out=$(PATCH_ROOT_OVERRIDE="$work/patches" QEMU_SUBDIRS="$3" bash "$here/$gate.sh" 2>&1) || status=$?
    [[ $status == "$1" && "$out" == *"$2"* ]] ||
        { printf 'FAIL: %s [%s]: rc=%s, want %s with "%s"\n%s\n' "$gate" "$3" "$status" "$1" "$2" "$out" >&2; exit 1; }
}
counts 0 'info: 0 hunk count mismatch(es), 0 missing dir(s), 0 patch(es) not parsed' 'a'
counts 2 'info: 0 hunk count mismatch(es), 2 missing dir(s), 0 patch(es) not parsed' 'a gone lost'
: > "$work/patches/b/empty.patch"
counts 2 'info: 0 hunk count mismatch(es), 1 missing dir(s), 1 patch(es) not parsed' 'a b gone'
sed 's/+1,2/+1,3/' "$work/patches/a/good.patch" > "$work/patches/b/bad.patch"
counts 1 'info: 1 hunk count mismatch(es), 1 missing dir(s), 1 patch(es) not parsed' 'a b gone'
counts 1 'FAIL: 1 hunk count mismatch(es) across 3 patch(es)' 'a b gone'
printf 'ok: %s categories (5 scenarios)\n' "$gate"
