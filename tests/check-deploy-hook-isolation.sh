#!/usr/bin/env bash
# tests/check-deploy-hook-isolation.sh -- StealthVM R23 module 07 libvirt-hook gate.
#
# Runs `07-deploy.sh hook` from a copy in throwaway directories, then fires
# libvirt events at the hook it generated. Host paths in the copy are rewritten
# to point into the sandbox, and sudo, systemctl, cpupower and pkill are stubs,
# so no host file, service or process is touched.
#
#   target  StealthVM actions run for the selected VM and for no other guest,
#           whatever characters the name contains and whatever a stray
#           /opt/stealthvm/stealthvm.conf says
#   empty   an empty VM_NAME selects no guest, and the hook still succeeds
#   chain   an administrator hook is preserved once and keeps running first for
#           every guest, with its arguments, stdin and exit status intact
#
# Usage: check-deploy-hook-isolation.sh [path/to/07-deploy.sh]
# Exit:  0 pass | 1 fail | 2 setup error
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
MOD07="${1:-${REPO_ROOT}/modules/07-deploy.sh}"

setup_err() { printf 'FAIL: setup: %s\n' "$*" >&2; exit 2; }
[[ -r "$MOD07" ]] || setup_err "missing $MOD07"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/deploy-hook.XXXXXX")"
trap 'rm -rf -- "$WORK"' EXIT

# ── Sandbox ──────────────────────────────────────────────────────────────────
# Sets S (root) and H (the generated hook). Every stubbed action appends its
# name and arguments to $S/actions.
sandbox() {
    S="$WORK/$1"; H="$S/etc/libvirt/hooks/qemu"
    local mod="$S/repo/modules/07-deploy.sh" f
    mkdir -p "$S/bin" "$S/repo/modules" "$S/repo/lib" "$S/etc/libvirt/hooks" "$S/opt/stealthvm"
    for f in common identity; do tr -d '\r' <"$REPO_ROOT/lib/$f.sh" >"$S/repo/lib/$f.sh"; done
    printf '#!/bin/sh\nexec "$@"\n' >"$S/bin/sudo"
    printf '#!/bin/sh\nexit 0\n' >"$S/bin/systemctl"
    cat >"$S/bin/pkill" <<STUB
#!/bin/sh
printf '%s\n' "\${0##*/}\${*:+ \$*}" >>"$S/actions"
STUB
    cp "$S/bin/pkill" "$S/bin/cpupower"
    cp "$S/bin/pkill" "$S/opt/stealthvm/start-swtpm.sh"
    chmod +x "$S/bin/"* "$S/opt/stealthvm/start-swtpm.sh"
    tr -d '\r' <"$MOD07" | sed -E "s#/(opt/stealthvm|etc/libvirt|var/lib/libvirt)/#$S/\1/#g" >"$mod"
    # Never run a copy that still names a host path.
    if grep -v '^[[:space:]]*#' "$mod" | sed "s#$S/##g" | grep -E '(^|[^[:alnum:]_.}/-])/(opt|lib|usr|etc|var)/'; then
        setup_err "module 07 uses a host path this sandbox does not rewrite"
    fi
}

# generate CONFIG -- (re)install the hook with CONFIG as stealthvm.conf
generate() {
    printf '%s\n' "$1" >"$S/repo/stealthvm.conf"
    env -i HOME="$S" PATH="$S/bin:$PATH" bash "$S/repo/modules/07-deploy.sh" hook >>"$S/log" 2>&1 \
        || { tail -n 6 "$S/log"; return 1; }
}

# event GUEST ACTION RC ACTIONS -- run the hook the way libvirt does (domain XML
# on stdin); true if it exits RC having taken exactly ACTIONS
event() {
    local rc=0 did
    : >"$S/actions"
    env -i PATH="$S/bin:$PATH" "$H" "$1" "$2" begin - <<<'<domain/>' >>"$S/log" 2>&1 || rc=$?
    did="$(<"$S/actions")"
    [[ "$rc" == "$3" && "$did" == "$4" ]] && return 0
    printf "guest '%s' %s: exit %s, did [%s]; want exit %s, [%s]\n" "$1" "$2" "$rc" "$did" "$3" "$4" >>"$S/log"
    return 1
}
# acts_for VM -- each event for VM takes its own action
acts_for() {
    event "$1" prepare 0 "start-swtpm.sh" \
        && event "$1" started 0 "cpupower frequency-set -g performance" \
        && event "$1" stopped 0 "pkill -f swtpm.*$1"
}
# idle_for GUEST... -- no event for any GUEST takes an action
idle_for() {
    local g a
    for g in "$@"; do
        for a in prepare started stopped; do event "$g" "$a" 0 "" || return 1; done
    done
}

expect() {
    local what="$1"; shift
    if "$@"; then printf 'ok  : %s\n' "$what"; return 0; fi
    printf 'FAIL: %s\n' "$what"
    tail -n 3 "$S/log" | sed 's/^/        /'
}

# ── Scenarios ────────────────────────────────────────────────────────────────
t_target() {
    sandbox target
    generate 'VM_NAME="lab-vm"'
    expect "target: every action runs for the selected VM" acts_for lab-vm
    expect "target: no action runs for other guests" idle_for neighbour lab-vm-2 lab ""
    echo 'VM_NAME=neighbour' >"$S/opt/stealthvm/stealthvm.conf"
    expect "target: a stray deployed config does not redirect the hook" idle_for neighbour
    expect "target: ... nor disable it" acts_for lab-vm
    rm "$S/opt/stealthvm/stealthvm.conf"

    # The shipped default is a command substitution only the module can resolve.
    generate "$(grep '^VM_NAME=' "$REPO_ROOT/stealthvm.conf.example" | tr -d '\r')"
    local name odd
    name="$(sed -n 's/^VM_NAME=//p' "$S/repo/.stealthvm-identity.env")"
    expect "target: shipped default selects the persisted name" acts_for "${name:?not persisted}"
    expect "target: a rerun drops the previous name" idle_for lab-vm

    odd="a b\"c'd \$(touch $S/ran) \`touch $S/ran\` \\ *"
    generate "$(printf 'VM_NAME=%q' "$odd")"
    expect "target: a name full of shell syntax is matched literally" acts_for "$odd"
    expect "target: ... not as a pattern or a prefix" idle_for "${odd%\*}x" a "a b"
    expect "target: ... and is never executed" test ! -e "$S/ran"
}
t_empty() {
    sandbox empty
    generate 'VM_NAME=""'
    expect "empty: the operator is warned" grep -q 'WARN.*VM_NAME' "$S/log"
    expect "empty: no action runs for any guest" idle_for neighbour ""
}
t_chain() {
    sandbox chain
    # Records its arguments and stdin as an action; rejects "started".
    cat >"$H" <<ADMIN
#!/bin/sh
echo "admin \$* \$(cat)" >>"$S/actions"
[ "\$2" != started ] || exit 7
ADMIN
    chmod +x "$H"
    cp -p "$H" "$S/original"
    generate 'VM_NAME=lab-vm'
    expect "chain: administrator hook is preserved" cmp -s "$S/original" "$H.stealthvm-preserved"
    expect "chain: it runs for other guests" event neighbour prepare 0 "admin neighbour prepare begin - <domain/>"
    expect "chain: it runs first for the selected VM" \
        event lab-vm prepare 0 $'admin lab-vm prepare begin - <domain/>\nstart-swtpm.sh'
    expect "chain: its failure is returned, before any action" event lab-vm started 7 "admin lab-vm started begin - <domain/>"
    expect "chain: ... for other guests too" event neighbour started 7 "admin neighbour started begin - <domain/>"
    generate 'VM_NAME=""'
    expect "chain: it runs even when VM_NAME is empty" event neighbour prepare 0 "admin neighbour prepare begin - <domain/>"
    expect "chain: reruns leave the preserved copy alone" cmp -s "$S/original" "$H.stealthvm-preserved"
}

# Each scenario has its own sandbox, so they run side by side.
echo "module 07 hook-isolation gate: $MOD07"
declare -A pid=()
fail=0
for t in target empty chain; do
    "t_$t" >"$WORK/$t.out" 2>&1 &
    pid[$t]=$!
done
for t in target empty chain; do
    wait "${pid[$t]}" || { rc=$?; echo "FAIL: scenario $t aborted (exit $rc)" >>"$WORK/$t.out"; }
    cat "$WORK/$t.out"
    fail=$(( fail + $(grep -c '^FAIL: ' "$WORK/$t.out" || true) ))
done
if (( fail > 0 )); then
    printf 'FAIL: module 07 hook-isolation gate: %d issue(s)\n' "$fail" >&2
    exit 1
fi
echo "ok  : module 07 hook-isolation gate PASS (sandboxed; no libvirt)"
