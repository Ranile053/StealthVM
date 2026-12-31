#!/usr/bin/env bash
# tests/check-qemu-v12a-gate.sh -- StealthVM R24 F7
#
# Static (pre-apply) gate-coherence check over modules/09-qemu-acpi-hardening.sh.
#
# v12a-env-helpers.patch CREATES hw/acpi/stealthvm.{c,h}; that TU is then EDITED
# by v12b-mcfg-base.patch (gated acpi-deep-env, module 31) and REFERENCED by the
# v13/v14/v15/v17 AMD patches (gated .amd-acpi-apply, module 35).  If v12a is
# gated more narrowly than its consumers, a run that selects a consumer but not
# v12a leaves stealthvm.c absent and the consumer dies with
# "can't find file to patch".  This gate pins the invariant:
#
#   gate(v12a)  must be a SUPERSET of  gate(v12b)  AND of  gate(v13..v17)
#
# i.e. every sentinel that selects a consumer also selects v12a.  Gate strings
# are "|"-separated sentinel lists (OR semantics); we compare the literal source
# tokens (e.g. "$prefix/acpi-deep-env"), not resolved paths.  We also assert the
# apply loop actually implements OR parsing, so a multi-sentinel gate is honored
# rather than treated as one literal path that never exists.
#
# Exit:
#   0 - invariant holds and OR parsing is present
#   1 - invariant violated / OR parsing missing
#   2 - could-not-verify: module 09 or a required gate entry not found
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
MOD09="${REPO_ROOT}/modules/09-qemu-acpi-hardening.sh"

fail=0
err() { printf 'FAIL: %s\n' "$*" >&2; fail=$(( fail + 1 )); }
ok()  { printf 'ok  : %s\n' "$*"; }

[[ -r "$MOD09" ]] || { echo "FAIL: missing $MOD09" >&2; exit 2; }

# Extract the literal gate string for a gate_for["<name>"] entry.
gate_of() {
    local name="$1" line val
    line="$(grep -F "[\"${name}\"]=" "$MOD09" | head -1 || true)"
    [[ -n "$line" ]] || return 1
    val="${line#*\]=\"}"   # strip up to ]="
    val="${val%\"*}"       # strip trailing " and remainder
    printf '%s' "$val"
}

# Assert every sentinel token of $2 (consumer) appears in $1 (prereq v12a).
assert_superset() {
    local prereq_gate="$1" consumer_gate="$2" consumer_name="$3"
    local -a p_toks c_toks
    IFS='|' read -r -a p_toks <<< "$prereq_gate"
    IFS='|' read -r -a c_toks <<< "$consumer_gate"
    local ct pt found
    for ct in "${c_toks[@]}"; do
        found=0
        for pt in "${p_toks[@]}"; do
            [[ "$pt" == "$ct" ]] && { found=1; break; }
        done
        (( found )) || err "v12a gate ('${prereq_gate}') does NOT cover ${consumer_name} sentinel '${ct}' -- a run selecting ${consumer_name} but not v12a would fail on missing hw/acpi/stealthvm.c"
    done
}

V12A="$(gate_of 'v12a-env-helpers.patch' || true)"
V12B="$(gate_of 'v12b-mcfg-base.patch'  || true)"
V13="$(gate_of  'v13-amd-srat-ccd.patch' || true)"

[[ -n "$V12A" ]] || { echo "FAIL: gate_for[v12a-env-helpers.patch] not found in module 09" >&2; exit 2; }
[[ -n "$V12B" ]] || { echo "FAIL: gate_for[v12b-mcfg-base.patch] not found in module 09"  >&2; exit 2; }
[[ -n "$V13"  ]] || { echo "FAIL: gate_for[v13-amd-srat-ccd.patch] not found in module 09" >&2; exit 2; }

assert_superset "$V12A" "$V12B" "v12b-mcfg-base.patch (acpi-deep-env)"
assert_superset "$V12A" "$V13"  "v13..v17 AMD set (.amd-acpi-apply)"

# The apply loop must honour "|"-separated OR gates, else the multi-sentinel
# v12a gate would be treated as one literal path that can never exist on disk.
if ! grep -Eq "IFS='\|'[[:space:]]+read[[:space:]]+-r[[:space:]]+-a[[:space:]]+_sentinels" "$MOD09"; then
    err "module 09 apply loop does not split '|'-separated gates (OR parsing missing) -- v12a's multi-sentinel gate would never match"
fi

if (( fail == 0 )); then
    ok "v12a gate covers both v12b (acpi-deep-env) and v13..v17 (.amd-acpi-apply); OR parsing present"
    exit 0
fi
printf 'FAIL: qemu-v12a-gate: %d issue(s)\n' "${fail}" >&2
exit 1
