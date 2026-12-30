#!/usr/bin/env bash
# R23 hardware profile manifest integration gate.
#
# Verifies the host-dump-derived manifest loader in lib/hardware-profile.sh,
# its load_config() hook in lib/common.sh, the project mapping, and module 29's
# strict coherence hook. Runs static/functional checks with a synthetic manifest;
# no real host dump or root-owned module execution is required.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 2
PASS=0; FAIL=0
ok()   { printf 'ok   - %s\n' "$1"; PASS=$((PASS+1)); }
bad()  { printf 'FAIL - %s\n       %s\n' "$1" "${2:-}"; FAIL=$((FAIL+1)); }
# A subshell inside `if` or before `&&` runs without `set -e`, even if it sets it itself, so
# only its last command counts. Every case below therefore runs as a plain command that
# reports the assertion that stopped it, and one of these looks at its exit status.
passes() { if (( $1 == 0 )); then ok "$2"; else bad "$2" "exit $1: $(tail -n 3 "$3")"; fi; }
# A case that must be refused prints "ready" before the call under test. It must get that
# far, exit non-zero and give the expected message.
refuses() {   # STATUS LABEL OUT ERR MESSAGE
    if (( $1 != 0 )) && grep -qx ready "$3" && grep -qE -- "$5" "$4"; then ok "$2"
    else bad "$2" "exit $1, want a refusal with '$5': $(tail -n 3 "$3" "$4")"; fi
}
STRICT='set -Eeuo pipefail; trap '\''echo "stopped at: $BASH_COMMAND" >&2'\'' ERR'

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
PY="$(command -v python || command -v python3)"

MANIFEST="$ROOT/examples/hardware-profile.example.json"
MAP="$ROOT/templates/hardware-profile.map.json"

# ── static wiring ───────────────────────────────────────────────────────────
grep -q 'hardware-profile.sh' "$ROOT/lib/common.sh" \
    && ok "lib/common.sh sources lib/hardware-profile.sh" \
    || bad "lib/common.sh sources lib/hardware-profile.sh"
grep -q 'hwprofile_resolve_from_env' "$ROOT/lib/common.sh" \
    && ok "load_config() applies configured manifest after sourcing config" \
    || bad "load_config() applies configured manifest after sourcing config"
[[ -f "$MAP" ]] \
    && ok "project mapping file exists" \
    || bad "project mapping file exists"
"$PY" - "$MAP" <<'PY' && ok "mapping is valid JSON and maps the required identity fields" \
    || bad "mapping is valid JSON and maps the required identity fields"
import json, sys
m = json.load(open(sys.argv[1], encoding="utf-8"))
need = {
    "cpu.brand": "CPUID_BRAND", "cpu.vendor": "CPUID_VENDOR",
    "cpu.sockets": "VM_SOCKETS", "cpu.physical_cores": "VM_CORES", "cpu.threads_per_core": "VM_THREADS",
    "cpu.logical_cpus": "STEALTHVM_HW_CPU_LOGICAL",
    "cpu.threads_per_core_uniform": "STEALTHVM_HW_CPU_THREADS_UNIFORM",
    "smbios.system_manufacturer": "SMBIOS_SYS_MANUFACTURER",
    "nic.oui": "NIC_MAC_OUI", "tpm.manufacturer": "TPM_MANUFACTURER",
    "disks.0.model": "STEALTHVM_HW_DISK_MODEL",
    "acpi.present.WAET": "STEALTHVM_HW_ACPI_WAET",
    "acpi.present.DMAR": "STEALTHVM_HW_ACPI_DMAR",
    "acpi.present.IVRS": "STEALTHVM_HW_ACPI_IVRS",
}
for field, var in need.items():
    assert m.get(field) == var, (field, m.get(field), var)
PY
grep -q 'co_check_hardware_profile' "$ROOT/modules/29-profile-coherence.sh" \
    && ok "module 29 has hardware profile coherence gate" \
    || bad "module 29 has hardware profile coherence gate"

# ── manifest validate/env and loader wrapper ────────────────────────────────
if "$PY" -I scripts/hardware_profile.py validate "$MANIFEST" >/dev/null 2>"$TMP/validate.err"; then
    ok "example manifest validates"
else
    bad "example manifest validates" "$(cat "$TMP/validate.err")"
fi

(
    eval "$STRICT"
    source "$ROOT/lib/hardware-profile.sh"
    hwprofile_apply_env "$MANIFEST" "$MAP" "$TMP/hardware-profile.env"
    [[ -n "${CPUID_BRAND:-}" && -n "${SMBIOS_SYS_MANUFACTURER:-}" ]]
    [[ "${STEALTHVM_HW_ACPI_WAET:-}" == "false" ]]
    [[ "${STEALTHVM_HW_ACPI_DMAR:-}" == "true" ]]
    [[ "${STEALTHVM_HW_DISK_MODEL:-}" != "" ]]
) >"$TMP/loader.out" 2>"$TMP/loader.err"
passes $? "hwprofile_apply_env exports mapped identity variables" "$TMP/loader.err"
[[ -s "$TMP/hardware-profile.env" ]] \
    && ok "manifest env file was written" \
    || bad "manifest env file was written"

# ── load_config integration: manifest overrides config defaults after source ─
cat > "$TMP/test.conf" <<'EOF'
CPUID_VENDOR="AuthenticAMD"
CPUID_BRAND="Sentinel CPU @ 1.00GHz"
VM_SOCKETS="4"
VM_CORES="2"
VM_THREADS="1"
SMBIOS_BIOS_VENDOR="Sentinel BIOS"
SMBIOS_SYS_MANUFACTURER="Sentinel Systems"
SMBIOS_SYS_PRODUCT="Sentinel Product"
SMBIOS_SYS_UUID="00000000-0000-0000-0000-000000000000"
NIC_MAC_OUI="AA:BB:CC"
TPM_MANUFACTURER="IFX"
STEALTHVM_HW_PROFILE_JSON="__MANIFEST__"
STEALTHVM_HW_PROFILE_MAP="__MAP__"
STEALTHVM_HW_PROFILE_ENV="__ENVFILE__"
EOF
sed -i "s|__MANIFEST__|$MANIFEST|; s|__MAP__|$MAP|; s|__ENVFILE__|$TMP/load.env|" "$TMP/test.conf"
(
    eval "$STRICT"
    export STEALTHVM_ROOT="$ROOT"
    source "$ROOT/lib/common.sh"
    load_config "$TMP/test.conf" >/dev/null
    # Emitted value is shell-quoted; compare via evaluated manifest export.
    expected_brand="$("$PY" - "$MANIFEST" <<'PY'
import json, sys
print(json.load(open(sys.argv[1], encoding="utf-8"))["cpu"]["brand"])
PY
)"
    [[ "$CPUID_BRAND" == "$expected_brand" ]]
    [[ "$CPUID_VENDOR" != "AuthenticAMD" ]]
    [[ "$VM_CORES" != "2" ]]
    [[ "$SMBIOS_SYS_MANUFACTURER" != "Sentinel Systems" ]]
) >"$TMP/load.out" 2>"$TMP/load.err"
passes $? "load_config applies manifest after config and overrides conflicting identity" "$TMP/load.err"

# The entry points set neither STEALTHVM_ROOT nor a mapping, and may start anywhere.
sed -i '/^STEALTHVM_HW_PROFILE_\(MAP\|ENV\)=/d' "$TMP/test.conf"
(
    eval "$STRICT"
    unset STEALTHVM_ROOT STEALTHVM_HW_PROFILE_MAP STEALTHVM_HW_PROFILE_ENV
    export STEALTHVM_PREFIX="$TMP/prefix"
    cd "$TMP"
    source "$ROOT/lib/common.sh"
    load_config "$TMP/test.conf"
    [[ "$CPUID_BRAND" != Sentinel* && "$SMBIOS_CPU_VERSION" == "$CPUID_BRAND" ]]
    (( VM_VCPUS == VM_SOCKETS * VM_CORES * VM_THREADS ))
    [[ ! -e "$TMP/prefix" ]]
) >"$TMP/anywhere.out" 2>"$TMP/anywhere.err"
passes $? "load_config works from any directory, writes no file and gives a coherent topology" "$TMP/anywhere.err"

# ── empty knob preserves legacy values ─────────────────────────────────────
cat > "$TMP/legacy.conf" <<'EOF'
CPUID_VENDOR="LegacyVendor"
CPUID_BRAND="Legacy CPU"
VM_CORES="2"
STEALTHVM_HW_PROFILE_JSON=""
EOF
(
    eval "$STRICT"
    export STEALTHVM_ROOT="$ROOT"
    source "$ROOT/lib/common.sh"
    load_config "$TMP/legacy.conf" >/dev/null
    [[ "$CPUID_BRAND" == "Legacy CPU" ]]
    [[ "$CPUID_VENDOR" == "LegacyVendor" ]]
) >"$TMP/legacy.out" 2>"$TMP/legacy.err"
passes $? "empty manifest knob preserves legacy config behavior" "$TMP/legacy.err"

# ── invalid manifest fails closed ───────────────────────────────────────────
printf '{ not json' > "$TMP/bad.json"
cat > "$TMP/bad.conf" <<EOF
CPUID_BRAND="Legacy CPU"
STEALTHVM_HW_PROFILE_JSON="$TMP/bad.json"
STEALTHVM_HW_PROFILE_MAP="$MAP"
STEALTHVM_HW_PROFILE_ENV="$TMP/bad.env"
EOF
(
    eval "$STRICT"
    export STEALTHVM_ROOT="$ROOT"
    source "$ROOT/lib/common.sh"
    echo ready
    load_config "$TMP/bad.conf"
) >"$TMP/bad.out" 2>"$TMP/bad.err"
refuses $? "invalid manifest fails closed" "$TMP/bad.out" "$TMP/bad.err" "manifest is invalid; nothing exported"

# ── strict check catches tampering ─────────────────────────────────────────
(
    eval "$STRICT"
    source "$ROOT/lib/hardware-profile.sh"
    hwprofile_apply_env "$MANIFEST" "$MAP" "-"
    fields=(CPUID_BRAND CPUID_VENDOR SMBIOS_SYS_MANUFACTURER STEALTHVM_HW_ACPI_WAET)
    hwprofile_strict_check "$MANIFEST" "$MAP" "${fields[@]}"   # the untouched values must pass
    echo ready
    CPUID_BRAND="Tampered CPU"
    hwprofile_strict_check "$MANIFEST" "$MAP" "${fields[@]}"
) >"$TMP/strict.out" 2>"$TMP/strict.err"
refuses $? "hwprofile_strict_check rejects tampered mapped value" "$TMP/strict.out" "$TMP/strict.err" "mismatch: CPUID_BRAND differs"

# ── no shell syntax errors ─────────────────────────────────────────────────
for f in lib/hardware-profile.sh lib/common.sh tests/check-hardware-profile-integration.sh; do
    bash -n "$f" && ok "bash -n $f" || bad "bash -n $f"
done

echo
echo "hardware-profile-integration: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
