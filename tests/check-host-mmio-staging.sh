#!/usr/bin/env bash
# tests/check-host-mmio-staging.sh -- R24 M2 regression for module 39.
#
# M2: module 39 used to rm the active rule-*.json BEFORE staging the new set, so
# a rejected rule left a partial set + stale manifest; and the disable path left
# stale managed rules behind. This gate proves, against a temp interface dir:
#   1. a valid run stages rule-*.json + manifest.json;
#   2. a run whose rule the tool REJECTS dies WITHOUT disturbing the previously
#      published good set (validate-before-remove);
#   3. the disable path (HOST_MMIO_EMULATION=false) cleans the managed files.
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
M39="${REPO_ROOT}/modules/39-host-mmio-emulation.sh"
CTL="${REPO_ROOT}/scripts/host/mmio_emulation_ctl.py"

fail=0
err() { printf 'FAIL: %s\n' "$*" >&2; fail=$(( fail + 1 )); }
ok()  { printf 'ok  : %s\n' "$*"; }

[[ -r "${M39}" && -r "${CTL}" ]] || { echo "FAIL: missing module 39 / ctl tool" >&2; exit 2; }
# Needs a working python for the ctl tool (same probe the module uses).
if ! { command -v python >/dev/null 2>&1 && python -I -c 'import sys' >/dev/null 2>&1; } \
   && ! { command -v python3 >/dev/null 2>&1 && python3 -I -c 'import sys' >/dev/null 2>&1; }; then
    echo "skip: no isolated python interpreter available" >&2
    exit 0
fi

tmp="$(mktemp -d)"
trap 'rm -rf -- "${tmp}"' EXIT
iface="${tmp}/iface"
blob="${tmp}/blob.bin"
printf '\xde\xad\xbe\xef\x01\x02\x03\x04' > "${blob}"   # 8 bytes, 8B-aligned size

mkconf() { # $1 = enable(true/false), $2 = rule-spec (may be empty)
    local enable="$1" rule="$2" conf="${tmp}/stealthvm.conf"
    {
        printf 'HOST_MMIO_EMULATION="%s"\n' "${enable}"
        printf 'HOST_MMIO_EMULATION_INTERFACE_DIR="%s"\n' "${iface}"
        printf 'HOST_MMIO_EMULATION_RESET="true"\n'
        if [[ -n "${rule}" ]]; then
            printf 'HOST_MMIO_EMULATION_RULES=("%s")\n' "${rule}"
        fi
    } > "${conf}"
    printf '%s' "${conf}"
}

run39() { # $1 = conf path ; echoes nothing, returns module rc
    STEALTHVM_CONF="$1" STEALTHVM_ROOT="${REPO_ROOT}" bash "${M39}" >/dev/null 2>&1
}

count_rules() { find "${iface}" -maxdepth 1 -name 'rule-*.json' 2>/dev/null | wc -l | tr -d ' '; }

# ── 1. valid run stages a rule + manifest ────────────────────────────────────
conf="$(mkconf true "gpa=0xf0000000 size=0x1000 blob=${blob}")"
set +e; run39 "${conf}"; rc=$?; set -e
if (( rc != 0 )); then
    err "valid staging run exited ${rc}"
else
    (( "$(count_rules)" == 1 )) || err "valid run did not stage exactly 1 rule (got $(count_rules))"
    [[ -f "${iface}/manifest.json" ]] || err "valid run did not write manifest.json"
    ok "valid run staged rule-*.json + manifest.json"
fi

# Snapshot the good published set.
good_rule="$(find "${iface}" -maxdepth 1 -name 'rule-*.json' | head -n1)"
good_sum=""; [[ -n "${good_rule}" ]] && good_sum="$(sha256sum "${good_rule}" 2>/dev/null | awk '{print $1}')"

# ── 2. a rejected rule must NOT disturb the published good set ────────────────
# gpa 0xf0000001 is not 8-byte aligned -> the ctl tool rejects it -> module dies.
confbad="$(mkconf true "gpa=0xf0000001 size=0x1000 blob=${blob}")"
set +e; run39 "${confbad}"; rcbad=$?; set -e
(( rcbad != 0 )) || err "M2: run with an invalid (misaligned) rule unexpectedly succeeded"
(( "$(count_rules)" == 1 )) \
    || err "M2: a rejected run changed the live rule count (got $(count_rules), want 1) -- validate-before-remove broken"
[[ -f "${iface}/manifest.json" ]] || err "M2: a rejected run removed the live manifest.json"
new_sum=""; [[ -n "${good_rule}" && -f "${good_rule}" ]] && new_sum="$(sha256sum "${good_rule}" | awk '{print $1}')"
[[ "${new_sum}" == "${good_sum}" ]] || err "M2: a rejected run mutated the published good rule"
# No staging scratch dir left behind.
if find "${iface}" -maxdepth 1 -name '.stage.*' | grep -q .; then
    err "M2: staging scratch dir leaked into the interface dir after a failed run"
fi
ok "M2: a rejected rule leaves the active set + manifest intact (validate-before-remove)"

# ── 3. disable path cleans managed files ─────────────────────────────────────
confoff="$(mkconf false "")"
set +e; run39 "${confoff}"; rcoff=$?; set -e
(( rcoff == 0 )) || err "M2: disable run exited ${rcoff}"
(( "$(count_rules)" == 0 )) || err "M2: disable path left rule-*.json behind (got $(count_rules))"
[[ -f "${iface}/manifest.json" ]] && err "M2: disable path left manifest.json behind"
ok "M2: disable path cleans managed rules + manifest"

if (( fail == 0 )); then
    ok "host-mmio staging (M2): all checks clean"
    exit 0
fi
printf 'FAIL: check-host-mmio-staging: %d issue(s)\n' "${fail}" >&2
exit 1
