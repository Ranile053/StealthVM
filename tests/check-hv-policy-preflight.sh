#!/usr/bin/env bash
# tests/check-hv-policy-preflight.sh
# Verifies that module 11 preflight follows HV_POLICY:
#   features (default/empty) -> existing vendor validation + full summary
#   hidden                   -> skip unused HV_VENDOR_ID checks + honest summary
#   anything else            -> fail closed before outputting summary data
set -u

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
MOD="$(cd -- "$SCRIPT_DIR/.." && pwd -P)/modules/11-cpuid-hardening.sh"
DIE_RC=97
passed=0
failed=0

tmp="$(mktemp -d "${TMPDIR:-/tmp}/hv-preflight.XXXXXX")" || exit 2
trap 'rm -rf -- "$tmp"' EXIT

extract_fn() {
    local fn="$1"
    awk -v fn="$fn" '
        $0 ~ "^" fn "\\(\\) \\{" { grab=1 }
        grab { print }
        grab && $0 == "}" { grab=0 }
    ' "$MOD"
}

{
    extract_fn _resolve_hv_policy
    extract_fn validate_hv_vendor_id
    extract_fn show_summary
} >"$tmp/functions.sh"

if ! grep -q '^validate_hv_vendor_id()' "$tmp/functions.sh" \
   || ! grep -q '^show_summary()' "$tmp/functions.sh" \
   || ! grep -q '^_resolve_hv_policy()' "$tmp/functions.sh" \
   || ! bash -n "$tmp/functions.sh"; then
    echo "FAIL: could not extract/syntax-check module 11 policy functions"
    exit 2
fi

pass() { printf 'ok  : %s\n' "$1"; passed=$((passed + 1)); }
fail() { printf 'FAIL: %s\n' "$1" >&2; failed=$((failed + 1)); }

# Run one extracted function in an isolated subshell with plain-text log stubs.
run_fn() {
    local fn="$1"
    shift
    OUT="$(
        exec 2>&1
        unset HV_POLICY HV_VENDOR_ID CPUID_VENDOR CPUID_BRAND CPUID_TSC_FREQ
        unset VM_SOCKETS VM_CORES VM_THREADS VM_VCPUS SMBIOS_CPU_MANUFACTURER
        for assignment in "$@"; do export "$assignment"; done

        log_info() { echo "[INFO] $*"; }
        log_ok()   { echo "[OK] $*"; }
        log_warn() { echo "[WARN] $*"; }
        log_step() { echo "[STEP] $*"; }
        die()      { echo "[DIE] $*" >&2; exit "$DIE_RC"; }

        source "$tmp/functions.sh"
        "$fn"
    )"
    RC=$?
}

expect_exact() {
    local label="$1" want_rc="$2" want_out="$3"
    if [[ "$RC" -eq "$want_rc" && "$OUT" == "$want_out" ]]; then
        pass "$label"
    else
        fail "$label (rc=$RC, want $want_rc)"
        printf '  expected: %q\n  actual:   %q\n' "$want_out" "$OUT" >&2
    fi
}

expect_contains() {
    local label="$1" needle="$2"
    if [[ "$OUT" == *"$needle"* ]]; then
        pass "$label"
    else
        fail "$label: missing [$needle]"
    fi
}

expect_lacks() {
    local label="$1" needle="$2"
    if [[ "$OUT" != *"$needle"* ]]; then
        pass "$label"
    else
        fail "$label: unexpected [$needle]"
    fi
}

# ── features: unset, empty, explicit ───────────────────────────────────────
for spec in "" "HV_POLICY=" "HV_POLICY=features"; do
    label="${spec:-HV_POLICY unset}"

    if [[ -n "$spec" ]]; then
        run_fn validate_hv_vendor_id "$spec"
    else
        run_fn validate_hv_vendor_id
    fi
    expect_exact "$label default vendor accepted" 0 "[OK] HV_VENDOR_ID='GenuineIntel' 허용 패턴"

    for vendor in "Microsoft Hv" "GenuineIntel" "AuthenticAMD" "VMwareVMware"; do
        if [[ -n "$spec" ]]; then
            run_fn validate_hv_vendor_id "$spec" "HV_VENDOR_ID=$vendor"
        else
            run_fn validate_hv_vendor_id "HV_VENDOR_ID=$vendor"
        fi
        expect_exact "$label allowed vendor [$vendor]" 0 "[OK] HV_VENDOR_ID='$vendor' 허용 패턴"
    done

    if [[ -n "$spec" ]]; then
        run_fn validate_hv_vendor_id "$spec" "HV_VENDOR_ID=1234567890123"
    else
        run_fn validate_hv_vendor_id "HV_VENDOR_ID=1234567890123"
    fi
    expect_exact "$label rejects >12 chars" "$DIE_RC" \
        "[DIE] HV_VENDOR_ID 는 12바이트 이하 (현재: '1234567890123', 13B)."

    if [[ -n "$spec" ]]; then
        run_fn show_summary "$spec" "HV_VENDOR_ID=Microsoft Hv" "CPUID_VENDOR=GenuineIntel" "CPUID_BRAND=Brand Y"
    else
        run_fn show_summary "HV_VENDOR_ID=Microsoft Hv" "CPUID_VENDOR=GenuineIntel" "CPUID_BRAND=Brand Y"
    fi
    if [[ "$RC" -eq 0 ]]; then
        pass "$label summary succeeds"
    else
        fail "$label summary returned rc=$RC"
    fi
    if [[ "$OUT" == *"Hyper-V mode      : custom (full enlightenment set)"* ]]; then
        pass "$label summary reports custom/full Hyper-V mode"
    else
        fail "$label summary missing custom/full Hyper-V mode"
    fi
    expect_contains "$label summary uses HV_VENDOR_ID" "Hyper-V vendor_id : Microsoft Hv"
    expect_contains "$label summary keeps full feature line" "[v] CPUID 0x40000001..6"
done

# ── hidden: unused vendor settings must not fail or warn ───────────────────
for vendor in "" "bad vendor" "1234567890123"; do
    run_fn validate_hv_vendor_id HV_POLICY=hidden "HV_VENDOR_ID=$vendor"
    expect_exact "hidden skips HV_VENDOR_ID=[$vendor]" 0 \
        "[INFO] HV_POLICY=hidden — <hyperv> 그룹을 생략하므로 HV_VENDOR_ID 검증 건너뜀"
done

run_fn show_summary HV_POLICY=hidden "HV_VENDOR_ID=1234567890123" "CPUID_VENDOR=GenuineIntel" "CPUID_BRAND=Brand Y"
if [[ "$RC" -eq 0 ]]; then
    pass "hidden summary succeeds even with unused invalid vendor"
else
    fail "hidden summary returned rc=$RC"
fi
expect_contains "hidden summary marks vendor unused" "Hyper-V vendor_id : not used (HV_VENDOR_ID ignored)"
expect_contains "hidden summary reports omitted policy" "Hyper-V mode      : omitted (HV_POLICY=hidden)"
expect_contains "hidden summary marks feature line omitted" "[-] CPUID 0x40000001..6"
expect_lacks "hidden summary does not claim full set" "full enlightenment set"
expect_lacks "hidden summary does not claim custom HV enlightenment" "custom HV enlightenment"

# ── invalid policy: both entry points fail without summary output ──────────
for bad in full FEATURES "features " " "; do
    run_fn validate_hv_vendor_id "HV_POLICY=$bad" "HV_VENDOR_ID=bad vendor"
    expect_exact "invalid policy [$bad] rejected by validate_hv_vendor_id" "$DIE_RC" \
        "[DIE] HV_POLICY 는 features 또는 hidden 이어야 합니다 (현재: '$bad')."

    run_fn show_summary "HV_POLICY=$bad" "HV_VENDOR_ID=GenuineIntel"
    expect_exact "invalid policy [$bad] rejected before summary" "$DIE_RC" \
        "[DIE] HV_POLICY 는 features 또는 hidden 이어야 합니다 (현재: '$bad')."
done

echo
if ((failed == 0)); then
    echo "ok  : hv-policy preflight gate passed ($passed checks)"
    exit 0
fi
echo "FAIL: hv-policy preflight gate: $failed failure(s)" >&2
exit 1
