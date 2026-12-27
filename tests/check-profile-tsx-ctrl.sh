#!/usr/bin/env bash
# tests/check-profile-tsx-ctrl.sh -- StealthVM R23 SV-008 regression gate.
#
# Every Intel profile-env body emitted by templates/profile-corpus.sh must
# carry STEALTHVM_PROFILE_TSX_CTRL, derived from the row's profile INT and
# equal to stealthvm_sidechan_tsx_ctrl() in patches/kvm/sidechan-msrs.patch:
#   int 1 (ADL/RPL) / 4 (SPR) / 0 (off) -> 0x0 (TSX fuse-removed / no-op)
#   int 2 (SKX/CLX) / 3 (ICX)           -> 0x3 (TSX present, mitigated)
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
CORPUS="${REPO_ROOT}/templates/profile-corpus.sh"
PATCH="${REPO_ROOT}/patches/kvm/sidechan-msrs.patch"
M00="${REPO_ROOT}/modules/00-profile-env.sh"
M28="${REPO_ROOT}/modules/28-sidechan-msrs.sh"

fail=0
err() { printf 'FAIL: %s\n' "$*" >&2; fail=$(( fail + 1 )); }
ok()  { printf 'ok  : %s\n' "$*"; }

[[ -r "${CORPUS}" ]] || { echo "FAIL: missing ${CORPUS}" >&2; exit 2; }
[[ -r "${PATCH}" ]]  || { echo "FAIL: missing ${PATCH}" >&2; exit 2; }

# Extract the kernel-side return literal for a given switch case so the
# gate tracks the real shaper, not a second hardcoded copy of the table.
kernel_tsx_for_int() {
    local n="$1"
    awk -v n="${n}" '
        /static u64 stealthvm_sidechan_tsx_ctrl/ { in_fn = 1 }
        in_fn && $0 ~ ("case " n ":") { in_case = 1 }
        in_case && match($0, /return 0x[0-9A-Fa-f]+ULL/) {
            s = substr($0, RSTART + 7, RLENGTH - 10)
            print s
            exit
        }
    ' "${PATCH}"
}

mapfile -t rows < <(bash "${CORPUS}" list | awk 'NR > 1 { print $1 }')
[[ ${#rows[@]} -ge 5 ]] || { echo "FAIL: no profile rows enumerated" >&2; exit 2; }

checked=0
for name in "${rows[@]}"; do
    [[ -n "${name}" ]] || continue
    case "${name}" in
        genoa-*|bergamo-*|siena-*|turin-*) continue ;;   # AMD rows are not Intel VMX rows
    esac
    body="$(bash "${CORPUS}" env "${name}")" || { err "env emit failed for ${name}"; continue; }
    tsx="$(printf '%s\n' "${body}" | sed -n 's/^STEALTHVM_PROFILE_TSX_CTRL=//p')"
    int="$(bash "${CORPUS}" name-to-int "${name}")" || { err "name-to-int failed for ${name}"; continue; }
    if [[ -z "${tsx}" ]]; then
        err "${name}: profile-env body has no STEALTHVM_PROFILE_TSX_CTRL"
        continue
    fi
    want="$(kernel_tsx_for_int "${int}")"
    if [[ -z "${want}" ]]; then
        # off (int 0) has no explicit case in the kernel switch; default 0x0.
        want="0x0"
    fi
    if (( tsx != want )); then
        err "${name}: emitted TSX_CTRL=${tsx}, sidechan patch case int=${int} returns ${want}"
    fi
    # The emitted body must source cleanly under the same strict shell the
    # consumers use.
    tmp="$(mktemp "${TMPDIR:-/tmp}/check-tsx.XXXXXX")"
    printf '%s\n' "${body}" > "${tmp}"
    if ! bash --noprofile --norc -c 'set -euo pipefail; . "$1"; : "${STEALTHVM_PROFILE_TSX_CTRL:?}"' _ "${tmp}"; then
        err "${name}: emitted profile-env does not source cleanly"
    fi
    rm -f "${tmp}"
    checked=$(( checked + 1 ))
done

(( checked >= 6 )) || err "expected at least 6 Intel rows (off + 5 personas), checked ${checked}"

grep -q 'STEALTHVM_PROFILE_TSX_CTRL' "${M00}" \
    || err "modules/00-profile-env.sh no longer verifies STEALTHVM_PROFILE_TSX_CTRL"
grep -q 'STEALTHVM_PROFILE_TSX_CTRL:?' "${M28}" \
    || err "modules/28-sidechan-msrs.sh lost its TSX_CTRL guard"

# The profile_tsx_ctrl derivation itself must exist in the corpus.
grep -q '^profile_tsx_ctrl()' "${CORPUS}" || err "profile_tsx_ctrl() missing from corpus"

if (( fail == 0 )); then
    ok "TSX_CTRL emitted for ${checked} Intel rows and matches sidechan-msrs.patch"
    exit 0
fi
printf 'FAIL: profile-tsx-ctrl gate: %d issue(s)\n' "${fail}" >&2
exit 1
