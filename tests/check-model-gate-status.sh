#!/usr/bin/env bash
# Exercise each real model/reporting branch without requiring a Linux tree.
set -euo pipefail
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

phase() {
    local fail="$1" MODEL="$work/model" PATH="$work"
    ok() { echo "$*"; }
    err() { echo "FAIL: $*" >&2; fail=$((fail + 1)); }
    case "$2" in
        pass) python() { return 0; } ;;
        mismatch) python() { return 1; } ;;
        no_python) unset -f python python3 ;;
        no_model) MODEL="$work/missing"; python() { return 0; } ;;
        empty_model) MODEL="$work/empty"; python() { return 0; } ;;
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

echo fixture > "$work/model"
: > "$work/empty"
for gate in check-msr-arch-fidelity check-vmcall-fallback-ud check-kvm-cpuid16-forward; do
    tr -d '\r' < "$here/$gate.sh" | sed -n '/^PY=""$/,$p' > "$work/phase.sh"
    check 0 pass 0 'gate PASS'
    check 0 mismatch 1 'mismatch'
    check 0 no_python 77 'SKIP:'
    check 0 no_model 77 'SKIP:'
    check 0 empty_model 77 'SKIP:'
    check 1 no_model 1 'SKIP:'
    printf 'ok: %s model reporting (6 scenarios)\n' "$gate"
done
