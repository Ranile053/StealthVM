#!/usr/bin/env bash
# tests/check-deploy-hook-isolation.sh -- StealthVM R23 module 07 libvirt-hook gate.
#
# Runs `07-deploy.sh hook` from a copy in throwaway directories, then fires
# libvirt events at the hook it generated. Host paths in the copy are rewritten
# to point into the sandbox, and sudo, systemctl, cpupower and pkill are stubs.
# Nothing else that changes the host is on PATH (sandbox-tools.sh), so no host
# file, service or process is touched.
#
#   target  no TPM or governor changes for the target or another guest,
#           whatever characters the name contains and whatever a stray
#           /opt/stealthvm/stealthvm.conf says
#   empty   an empty VM_NAME selects no guest, and the hook still succeeds
#   chain   an administrator hook is preserved once and keeps running first for
#           every guest, with its arguments, stdin and exit status intact
#   hidden  the same when only sudo can see the hook, as with a 0700 /etc/libvirt;
#           nothing is overwritten when sudo cannot tell or cannot read
#   link    a hook that is a symbolic link is refused, and so is a preserved copy
#   off     an administrator hook that is not executable stays switched off
#   sample  templates/hooks/qemu, which is installed by hand, records the events of
#           the VM that it names, and is kept like an administrator hook
#
# Usage: check-deploy-hook-isolation.sh [path/to/07-deploy.sh]
# Exit:  0 pass | 1 fail | 2 setup error | 77 no usable python (skip)
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
MOD07="${1:-${REPO_ROOT}/modules/07-deploy.sh}"

setup_err() { printf 'FAIL: setup: %s\n' "$*" >&2; exit 2; }
[[ -r "$MOD07" ]] || setup_err "missing $MOD07"

PY=""
for f in python3 python; do   # on Windows, python3 can be a stub that only opens the store
    if "$f" -I -c '' >/dev/null 2>&1; then PY="$(command -v "$f")"; break; fi
done
[[ -n "$PY" ]] || { echo "SKIP: python 3 is required" >&2; exit 77; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/deploy-hook.XXXXXX")"
trap 'rm -rf -- "$WORK"' EXIT
# shellcheck source=sandbox-tools.sh
source "$SCRIPT_DIR/sandbox-tools.sh"

# ── Sandbox ──────────────────────────────────────────────────────────────────
# Sets S (root) and H (the generated hook). Every stubbed action appends its
# name and arguments to $S/actions.
sandbox() {
    S="$WORK/$1"; H="$S/etc/libvirt/hooks/qemu"
    local mod="$S/repo/modules/07-deploy.sh" f
    mkdir -p "$S/repo/modules" "$S/repo/lib" "$S/etc/libvirt/hooks" "$S/opt/stealthvm"
    strict_tools "$S" || setup_err "cannot build the command allowlist"
    for f in common identity resource-checks; do tr -d '\r' <"$REPO_ROOT/lib/$f.sh" >"$S/repo/lib/$f.sh"; done
    printf '#!/bin/sh\nexec "$@"\n' >"$S/bin/sudo"
    printf '#!/bin/sh\necho "$*" >>"%s/systemctl"\n' "$S" >"$S/bin/systemctl"
    cat >"$S/bin/pkill" <<STUB
#!/bin/sh
printf '%s\n' "\${0##*/}\${*:+ \$*}" >>"$S/actions"
STUB
    # Python for Windows needs a native path for the file that it looks up.
    cat >"$S/bin/python3" <<STUB
#!/usr/bin/env bash
args=("\$@")
if command -v cygpath >/dev/null; then args[\$#-1]="\$(cygpath -m "\${!#}")"; fi
MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' exec "$PY" "\${args[@]}"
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
    env -i HOME="$S" PATH="$S/bin:$S/tools" BASH_ENV="$S/bash_env" \
        bash "$S/repo/modules/07-deploy.sh" hook >>"$S/log" 2>&1 \
        || { tail -n 6 "$S/log"; return 1; }
}

# event GUEST ACTION RC ACTIONS -- run the hook the way libvirt does (domain XML
# on stdin); true if it exits RC having taken exactly ACTIONS
event() {
    local rc=0 did
    : >"$S/actions"
    env -i PATH="$S/bin:$S/tools" BASH_ENV="$S/bash_env" "$H" "$1" "$2" begin - <<<'<domain/>' >>"$S/log" 2>&1 || rc=$?
    did="$(<"$S/actions")"
    [[ "$rc" == "$3" && "$did" == "$4" ]] && return 0
    printf "guest '%s' %s: exit %s, did [%s]; want exit %s, [%s]\n" "$1" "$2" "$rc" "$did" "$3" "$4" >>"$S/log"
    return 1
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
    ln "$H" "$S/installed"
    generate 'VM_NAME="lab-vm"'
    expect "target: an identical hook is not replaced" test "$H" -ef "$S/installed"
    expect "target: no TPM or governor action for the selected VM" idle_for lab-vm
    expect "target: no action runs for other guests" idle_for neighbour lab-vm-2 lab ""
    echo 'VM_NAME=neighbour' >"$S/opt/stealthvm/stealthvm.conf"
    expect "target: a stray deployed config does not redirect the hook" idle_for neighbour
    expect "target: target remains idle" idle_for lab-vm
    rm "$S/opt/stealthvm/stealthvm.conf"

    # The shipped default is a command substitution only the module can resolve.
    generate "$(grep '^VM_NAME=' "$REPO_ROOT/stealthvm.conf.example" | tr -d '\r')"
    local name odd
    name="$(sed -n 's/^VM_NAME=//p' "$S/repo/.stealthvm-identity.env")"
    expect "target: persisted default is safe" idle_for "${name:?not persisted}"
    expect "target: a rerun drops the previous name" idle_for lab-vm

    odd="a b\"c'd \$(touch $S/ran) \`touch $S/ran\` \\ *"
    generate "$(printf 'VM_NAME=%q' "$odd")"
    expect "target: a name full of shell syntax is matched literally" idle_for "$odd"
    expect "target: ... not as a pattern or a prefix" idle_for "${odd%\*}x" a "a b"
    expect "target: ... and is never executed" test ! -e "$S/ran"
    # libvirt looks for the hook only when it starts.
    expect "target: libvirt is restarted for the first hook only" test "$(grep -c '^restart' "$S/systemctl")" = 1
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
        event lab-vm prepare 0 $'admin lab-vm prepare begin - <domain/>'
    expect "chain: its failure is returned, before any action" event lab-vm started 7 "admin lab-vm started begin - <domain/>"
    expect "chain: ... for other guests too" event neighbour started 7 "admin neighbour started begin - <domain/>"
    generate 'VM_NAME=""'
    expect "chain: it runs even when VM_NAME is empty" event neighbour prepare 0 "admin neighbour prepare begin - <domain/>"
    expect "chain: reruns leave the preserved copy alone" cmp -s "$S/original" "$H.stealthvm-preserved"
    echo '# changed by administrator' >"$H"
    if generate 'VM_NAME=lab-vm' >/dev/null; then echo "FAIL: changed administrator hook overwritten"; fi
    expect "chain: later admin edits are preserved" grep -qx '# changed by administrator' "$H"
}
t_hidden() {
    sandbox hidden
    # This sudo finds everything below $S/etc in $S/root/etc, where the calling
    # user does not see it. It fails for the command named in $S/denied.
    local real="$S/root/etc/libvirt/hooks/qemu" denied
    rm -r "$S/etc"
    mkdir -p "${real%/*}"
    cat >"$S/bin/sudo" <<STUB
#!/usr/bin/env bash
[[ "\$1" != "\$(cat "$S/denied" 2>/dev/null)" ]] || { echo "sudo: refused" >&2; exit 1; }
args=()
for arg in "\$@"; do
    [[ "\$arg" != "$S/etc/"* ]] || arg="$S/root\${arg#"$S"}"
    args+=("\$arg")
done
exec "\${args[@]}"
STUB
    printf '#!/bin/sh\n# administrator hook\n' >"$real"
    chmod +x "$real"
    cp -p "$real" "$S/original"
    for denied in python3 cat; do
        echo "$denied" >"$S/denied"
        if generate 'VM_NAME=lab-vm' >/dev/null; then echo "FAIL: hidden: installed although sudo $denied fails"; fi
        expect "hidden: the hook is not overwritten when sudo $denied fails" cmp -s "$S/original" "$real"
        cp -p "$S/original" "$real"
    done
    rm "$S/denied"
    generate 'VM_NAME=lab-vm'
    expect "hidden: a hook that only sudo sees is preserved" cmp -s "$S/original" "$real.stealthvm-preserved"
    expect "hidden: ... and the new hook is installed" grep -q '^VM_NAME=lab-vm$' "$real"
    expect "hidden: no temporary file is left" test "$(ls -A "${real%/*}" | wc -l)" -eq 2
}
t_link() {
    sandbox link
    export MSYS=winsymlinks:sys   # Git Bash copies the file otherwise
    local link
    echo '# managed elsewhere' >"$S/target"
    for link in "$H" "$H.stealthvm-preserved"; do
        ln -s "$S/target" "$link"
        # Python for Windows does not see these links, so its answer is simulated.
        if [[ -n "$(command -v cygpath)" ]]; then
            printf '#!/usr/bin/env bash\n[[ ! -L "${!#}" ]] || exit 12\n[[ -e "${!#}" ]] || exit 10\n' >"$S/bin/python3"
        fi
        if generate 'VM_NAME=lab-vm' >/dev/null; then echo "FAIL: link: installed over ${link##*/}"; fi
        expect "link: ${link##*/} that is a symbolic link is refused" grep -qF "링크 교체 거부: $link" "$S/log"
        expect "link: ... and stays" test -L "$link"
        rm -f -- "${link:?}"
    done
    expect "link: the target is unchanged" grep -qx '# managed elsewhere' "$S/target"
}
t_off() {
    sandbox off
    # No #! line: Git Bash would call the file executable because of it.
    echo "echo admin >>'$S/actions'" >"$H"
    chmod -x "$H"
    generate 'VM_NAME=lab-vm'
    expect "off: an administrator hook that is not executable is kept" grep -q '^echo admin' "$H.stealthvm-preserved"
    expect "off: ... and still does not run" idle_for neighbour lab-vm
}
t_sample() {
    sandbox sample
    local log="$S/hook.log"
    tr -d '\r' <"$REPO_ROOT/templates/hooks/qemu" | sed "s#/var/log/stealthvm-hook.log#$log#" >"$H"
    chmod +x "$H"
    expect "sample: takes no action as shipped" idle_for lab-vm ""
    expect "sample: ... and records nothing" test ! -e "$log"
    sed -i 's/^VM_NAME=.*/VM_NAME="lab-vm"/' "$H"
    cp -p "$H" "$S/original"
    generate 'VM_NAME=lab-vm'
    expect "sample: 'hook' keeps it" cmp -s "$S/original" "$H.stealthvm-preserved"
    expect "sample: takes no action for the VM that it names" idle_for neighbour lab-vm
    expect "sample: ... but records its events" grep -q 'lab-vm/prepare' "$log"
    expect "sample: ... and no others" test "$(grep -vc 'lab-vm/' "$log")" = 0
}

# Each scenario has its own sandbox, so they run side by side.
echo "module 07 hook-isolation gate: $MOD07"
declare -A pid=()
fail=0
scenarios=(target empty chain hidden link off sample)
scenario() {
    local calls
    "t_$1"
    if calls="$(strict_violations)"; then echo "FAIL: $1: called outside the sandbox: $calls"; fi
}
for t in "${scenarios[@]}"; do
    scenario "$t" >"$WORK/$t.out" 2>&1 &
    pid[$t]=$!
done
for t in "${scenarios[@]}"; do
    wait "${pid[$t]}" || { rc=$?; echo "FAIL: scenario $t aborted (exit $rc)" >>"$WORK/$t.out"; }
    cat "$WORK/$t.out"
    fail=$(( fail + $(grep -c '^FAIL: ' "$WORK/$t.out" || true) ))
done
if (( fail > 0 )); then
    printf 'FAIL: module 07 hook-isolation gate: %d issue(s)\n' "$fail" >&2
    exit 1
fi
echo "ok  : module 07 hook-isolation gate PASS (sandboxed; no libvirt)"
