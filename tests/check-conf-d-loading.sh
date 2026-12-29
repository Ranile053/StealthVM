#!/usr/bin/env bash
# tests/check-conf-d-loading.sh -- R24 C1 regression.
#
# C1: conf/stealthvm.conf.d/*.conf used to be an ORPHAN -- install.sh sourced
# only stealthvm.conf, so every AMD knob in 30-r11-amd.conf was a dead value and
# README's "install.sh dispatches conf.d in lexical order" claim was false.
#
# This gate proves the fix end-to-end, WITHOUT root:
#   1. install.sh exposes stealthvm_load_conf_d and check_config calls it.
#   2. The loader sources *.conf in deterministic sorted order (a later fragment
#      wins a shared key) and EXPORTS the values (so run_module's child bash
#      inherits them).
#   3. The shipped conf.d/30-r11-amd.conf ships the AMD persona selector
#      COMMENTED (opt-in) so a default load does not force AMD on an Intel build.
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
INSTALL="${REPO_ROOT}/install.sh"

fail=0
err() { printf 'FAIL: %s\n' "$*" >&2; fail=$(( fail + 1 )); }
ok()  { printf 'ok  : %s\n' "$*"; }

[[ -r "${INSTALL}" ]] || { echo "FAIL: missing ${INSTALL}" >&2; exit 2; }

# --- 1. static wiring --------------------------------------------------------
grep -q 'stealthvm_load_conf_d()' "${INSTALL}" \
    || err "install.sh defines no stealthvm_load_conf_d() loader"
grep -q 'stealthvm_load_conf_d "\$SCRIPT_DIR/conf/stealthvm.conf.d"' "${INSTALL}" \
    || err "check_config does not call stealthvm_load_conf_d"

# --- 2. functional: loader sources *.conf in sorted order and exports --------
tmp="$(mktemp -d)"
trap 'rm -rf -- "${tmp}"' EXIT
mkdir -p "${tmp}/conf/stealthvm.conf.d"
cat > "${tmp}/conf/stealthvm.conf.d/10-a.conf" <<'EOF'
FOO=from10
ONLY_A=alpha
EOF
cat > "${tmp}/conf/stealthvm.conf.d/20-b.conf" <<'EOF'
FOO=from20
ONLY_B=bravo
EOF

# Source install.sh for its helpers only (guard skips the CLI/menu), run the
# loader against the temp dir, and print the resolved values -- all inside a
# child bash so install.sh's `set -euo pipefail` cannot leak into this gate.
out="$(STEALTHVM_INSTALL_SH_LIB=1 bash -c '
    # shellcheck disable=SC1090
    source "$1" >/dev/null 2>&1
    stealthvm_load_conf_d "$2" >/dev/null 2>&1
    printf "FOO=%s ONLY_A=%s ONLY_B=%s\n" "${FOO:-}" "${ONLY_A:-}" "${ONLY_B:-}"
' _ "${INSTALL}" "${tmp}/conf/stealthvm.conf.d")" \
    || err "sourcing install.sh + stealthvm_load_conf_d failed"

[[ "${out}" == *"FOO=from20"* ]] \
    || err "loader did not apply sorted-last-wins (expected FOO=from20, got: ${out})"
[[ "${out}" == *"ONLY_A=alpha"* && "${out}" == *"ONLY_B=bravo"* ]] \
    || err "loader dropped a fragment value (got: ${out})"

# Values must be EXPORTED (set -a) so child modules inherit them.
exported="$(STEALTHVM_INSTALL_SH_LIB=1 bash -c '
    source "$1" >/dev/null 2>&1
    stealthvm_load_conf_d "$2" >/dev/null 2>&1
    bash -c "printf %s \"\${FOO:-UNSET}\""
' _ "${INSTALL}" "${tmp}/conf/stealthvm.conf.d")"
[[ "${exported}" == "from20" ]] \
    || err "loader did not export conf.d values to child shells (got: '${exported}')"

ok "stealthvm_load_conf_d: sorted-last-wins + exported to children"

# --- 3. shipped AMD fragment is opt-in (persona selector commented) ----------
AMDCONF="${REPO_ROOT}/conf/stealthvm.conf.d/30-r11-amd.conf"
if [[ -r "${AMDCONF}" ]]; then
    if grep -Eq '^[[:space:]]*STEALTHVM_PROFILE_NAME=' "${AMDCONF}"; then
        err "30-r11-amd.conf ships an UNCOMMENTED STEALTHVM_PROFILE_NAME; a default conf.d load would force AMD onto an Intel build (C1)"
    else
        ok "30-r11-amd.conf ships the AMD persona selector commented (opt-in)"
    fi
    # Loading the shipped fragment must NOT set STEALTHVM_PROFILE_NAME.
    shipped="$(STEALTHVM_INSTALL_SH_LIB=1 bash -c '
        source "$1" >/dev/null 2>&1
        stealthvm_load_conf_d "$2" >/dev/null 2>&1
        printf %s "${STEALTHVM_PROFILE_NAME:-<unset>}"
    ' _ "${INSTALL}" "${REPO_ROOT}/conf/stealthvm.conf.d")"
    [[ "${shipped}" == "<unset>" ]] \
        || err "loading shipped conf.d set STEALTHVM_PROFILE_NAME='${shipped}' (should stay unset until opt-in)"
    ok "shipped conf.d load leaves STEALTHVM_PROFILE_NAME unset (Intel default preserved)"
    # M5/H3: shipped AMD defaults are the safe ones.
    grep -Eq '^[[:space:]]*STEALTHVM_AMD_IBS_SHADOW_RESET=0' "${AMDCONF}" \
        || err "30-r11-amd.conf IBS default is not 0 (M5)"
    grep -Eq '^[[:space:]]*STEALTHVM_AMD_PSP="?0"?' "${AMDCONF}" \
        || err "30-r11-amd.conf PSP default is not 0 (H3)"
    grep -q '00:60.5' "${AMDCONF}" && grep -Eq '^[[:space:]]*STEALTHVM_AMD_PSP_BDF="?00:60.5"?' "${AMDCONF}" \
        && err "30-r11-amd.conf still sets the stale out-of-range PSP BDF 00:60.5 (H3)"
    ok "30-r11-amd.conf ships safe IBS=0 / PSP=0 defaults, no stale 00:60.5"
else
    err "missing ${AMDCONF}"
fi

if (( fail == 0 )); then
    ok "conf.d loading (C1): all checks clean"
    exit 0
fi
printf 'FAIL: check-conf-d-loading: %d issue(s)\n' "${fail}" >&2
exit 1
