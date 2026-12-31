#!/usr/bin/env bash
# templates/libvirt-hooks/qemu.d/90-stealthvm-mmio.sh -- StealthVM R23 ws2b
#
# Libvirt QEMU hook: put the staged MMIO read-emulation rules into the configured
# guest. Installed and removed by modules/39-host-mmio-emulation.sh; edits are lost.
#
#   started/begin     QEMU runs and has created its KVM VM  -> applier "apply"
#   reconnect/begin   the libvirt daemon was restarted      -> applier "apply"
#                     (idempotent: rules that are there stay)
#   release/end       QEMU is gone, its rules with it       -> applier "cleanup"
#   anything else     nothing
#
# The guest: only the domain named in ENV_FILE. For any other guest this script ends
# before it writes a log line or calls the applier.
#
# Failure policy (POLICY in ENV_FILE):
#   fail-safe     (default) log a failed apply and keep the guest running. It may
#                 have old or partial rules. Check the log and verified status.
#   fail-closed   a failed apply at started/begin exits 1 to report a startup failure.
#                 For test runs that must not go on without their fixture.
#   reconnect/begin and release/end always exit 0. libvirt KILLS a running guest if its
#   reconnect hook fails, and at release there is nothing left to stop.
#
# Other hooks: libvirt runs /etc/libvirt/hooks/qemu first, then qemu.d/* by name, and
# passes stdout on as the domain XML. This script prints nothing on stdout ("XML
# unchanged") and touches no other hook file. It never calls virsh: the daemon waits
# for this script, so that could deadlock.

set -u

GUEST="${1:-}"
EVENT="${2:-}/${3:-}"

case "$EVENT" in
    started/begin|reconnect/begin|release/end) ;;
    *) exit 0 ;;
esac

# Root runs this hook. Only module 39 selects the executable and settings.
ENV_FILE="/opt/stealthvm/mmio-applier-env"
APPLIER="/usr/local/sbin/stealthvm-mmio-applier"
LOG="/var/log/stealthvm/mmio-hook.log"

trusted_dir() {
    local mode
    [[ -d "$1" && ! -L "$1" && -O "$1" ]] || return 1
    mode="$(stat -c %a -- "$1" 2>/dev/null)" && (( (8#$mode & 022) == 0 ))
}

trusted_file() {
    [[ -f "$1" && ! -L "$1" && -O "$1" && "$(stat -c '%a %h' -- "$1" 2>/dev/null)" == "$2 1" ]]
}

# One open keeps all settings from the same installation. Treat the value after
# the first '=' literally. Ambiguous or untrusted settings select no guest.
trusted_dir "${ENV_FILE%/*}" && trusted_file "$ENV_FILE" 600 || exit 0
unset VM_NAME INTERFACE_DIR POLICY
while IFS= read -r line || [[ -n "$line" ]]; do
    case "$line" in
        ''|'#'*) ;;
        VM_NAME=*) [[ ! -v VM_NAME ]] || exit 0; VM_NAME="${line#*=}" ;;
        INTERFACE_DIR=*) [[ ! -v INTERFACE_DIR ]] || exit 0; INTERFACE_DIR="${line#*=}" ;;
        POLICY=*) [[ ! -v POLICY ]] || exit 0; POLICY="${line#*=}" ;;
        *) exit 0 ;;
    esac
done <"$ENV_FILE"
[[ -n "${VM_NAME:-}" && "$GUEST" == "$VM_NAME" ]] || exit 0
[[ "${INTERFACE_DIR:-}" == /* && ( "${POLICY:-}" == fail-safe || "${POLICY:-}" == fail-closed ) ]] || exit 0

# libvirt may send the domain XML; nothing here needs it.
if [[ ! -t 0 ]]; then cat >/dev/null 2>&1 || true; fi

umask 077
LOG_DIR="${LOG%/*}"
if [[ ! -e "$LOG_DIR" && ! -L "$LOG_DIR" ]]; then
    mkdir -p -- "$LOG_DIR" 2>/dev/null || true
fi

log() {
    if trusted_dir "$LOG_DIR" && [[ ! -L "$LOG" ]] && { [[ ! -e "$LOG" ]] || trusted_file "$LOG" 600; }; then
        printf '[%s] %s %s: %s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" "$GUEST" "$EVENT" "$*" \
            2>/dev/null >>"$LOG" && return 0
    fi
    echo "stealthvm-mmio: cannot write private hook log for $EVENT" >&2
}

# The applier prints ranges, lengths and shortened hashes, never blob bytes.
applier() {
    local output rc=0
    if ! trusted_dir "${APPLIER%/*}" || ! trusted_file "$APPLIER" 755 || [[ ! -x "$APPLIER" ]]; then
        log "untrusted or not executable: $APPLIER"
        return 127
    fi
    output="$("$APPLIER" "$@" </dev/null 2>&1)" || rc=$?
    log "applier ${3:-$1} rc=$rc${output:+: ${output//$'\n'/ | }}"
    return "$rc"
}

case "$EVENT" in
    release/end)
        applier cleanup || true
        exit 0
        ;;
esac

rc=0
applier --interface-dir "$INTERFACE_DIR" apply "--domain=$GUEST" || rc=$?
if (( rc != 0 )); then
    if [[ "$POLICY" == fail-closed && "$EVENT" == started/begin ]]; then
        log "POLICY=fail-closed: stopping the guest"
        echo "stealthvm-mmio: the MMIO rules could not be applied to $GUEST (applier exit $rc), see $LOG" >&2
        exit 1
    fi
    log "guest continues with unverified MMIO state"
fi
exit 0
