#!/usr/bin/env bash
# tests/check-smbios-comma-escape.sh -- StealthVM finding F4 (SV-036).
#
# QEMU QemuOpts treats a literal ',' in a -smbios value as the key=value
# separator, so an un-doubled comma inside a free-text field (e.g. "SAMSUNG
# ELECTRONICS CO., LTD.") truncates the field and corrupts every pair after
# it. modules/10-smbios-hardening.sh defines smbios_esc() to double commas and
# promises to apply it to "all free-text -smbios field values", but pre-F4 the
# Type 17 (DIMM) builder interpolated raw profile values.  Type 22 (battery)
# has no QEMU field builder, so it must come from a host raw blob, not xml_arg.
#
# This gate is static + behavioural (no QEMU needed):
#   C1  smbios_esc() doubles commas (behavioural: source the one-liner, test it).
#   C2  the Type 17 xml_arg line wraps every free-text field in
#       $(smbios_esc ...).
#   C3  no xml_arg line interpolates a free-text field RAW (key=${...}); numeric
#       / enum / fixed-literal fields (speed, release, uuid, max-speed,
#       current-speed, oem-string, part=Primary) are allowed raw.
#
# Exit: 0 pass | 1 fail | 2 setup error.

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
MOD10="${REPO_ROOT}/modules/10-smbios-hardening.sh"

fail=0
info() { printf 'ok  : %s\n' "$*"; }
err()  { printf 'FAIL: %s\n' "$*" >&2; fail=$((fail + 1)); }

[[ -r "$MOD10" ]] || { printf 'setup: missing %s\n' "$MOD10" >&2; exit 2; }

# --- C1: behavioural -- smbios_esc doubles commas ---------------------
esc_def="$(grep -E '^[[:space:]]*smbios_esc\(\)' "$MOD10" | head -1)"
if [[ -z "$esc_def" ]]; then
    err "C1 smbios_esc() definition not found in module 10"
else
    # Evaluate ONLY the function definition line (a trusted one-liner from the
    # module) in a subshell, then exercise it.
    out="$(eval "$esc_def"; smbios_esc 'SAMSUNG CO., LTD.,X')"
    if [[ "$out" == 'SAMSUNG CO.,, LTD.,,X' ]]; then
        info "C1 smbios_esc doubles commas correctly"
    else
        err "C1 smbios_esc did not double commas: got [$out]"
    fi
fi

# --- Extract the Type 17 xml_arg builder line --------------------------
t17="$(grep -nE 'xml_arg "type=17' "$MOD10" | head -1 | cut -d: -f1)"
[[ -n "$t17" ]] || err "could not find Type 17 xml_arg line"
l17="$(sed -n "${t17:-0}p" "$MOD10" 2>/dev/null || true)"

# --- C2: free-text fields wrapped in smbios_esc -----------------------
check_wrapped() { # $1=line  $2=label  $3..=keys
    local line="$1" label="$2"; shift 2
    local k
    for k in "$@"; do
        if printf '%s' "$line" | grep -qE "${k}=\\\$\(smbios_esc "; then
            info "C2 $label: ${k} is smbios_esc-wrapped"
        else
            err "C2 $label: ${k} is NOT wrapped in \$(smbios_esc ...)"
        fi
    done
}
[[ -n "$l17" ]] && check_wrapped "$l17" "Type 17" loc_pfx bank manufacturer serial asset part

# --- C3: no RAW free-text interpolation on any xml_arg line -----------
# Free-text keys whose values may contain a comma and therefore MUST be
# escaped. (Numeric/enum/literal keys deliberately excluded.)
freetext_re='(manufacturer|product|version|serial|asset|location|sku|family|value|loc_pfx|bank|vendor|date|sock_pfx|part)'
raw_hits="$(grep -nE 'xml_arg' "$MOD10" | grep -E "${freetext_re}=\\\$\{" || true)"
if [[ -n "$raw_hits" ]]; then
    while IFS= read -r h; do
        [[ -z "$h" ]] && continue
        err "C3 raw (unescaped) free-text interpolation: $h"
    done <<< "$raw_hits"
else
    info "C3 no raw free-text field interpolation in any -smbios xml_arg line"
fi

# --- C4: Type 22 must not go through QEMU's non-existent field builder -
t22="$(grep -nE 'xml_arg "type=22' "$MOD10" || true)"
if [[ -n "$t22" ]]; then
    err "C4 Type 22 still has a QEMU field builder: $t22"
else
    info "C4 Type 22 has no QEMU -smbios field builder (host raw blob only)"
fi

printf '\n'
if [[ "$fail" -gt 0 ]]; then
    printf 'FAIL: %d SMBIOS comma-escape issue(s)\n' "$fail" >&2
    exit 1
fi
info "SMBIOS free-text fields (Type 17) are comma-escaped (F4)"
exit 0
