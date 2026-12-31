#!/usr/bin/env bash
# templates/libvirt-hooks/qemu.d/80-stealthvm-vm-uuid.sh
# StealthVM R8.1+N3 D3 libvirt hook. Fires at prepare/begin + migrate/begin
# (destination) + restore/begin so KVM_QUEUE_STEALTHVM_VM_UUID lands BEFORE
# QEMU is forked, and the next KVM_CREATE_VM() by the same credentials
# pops the pending UUID.
#
# R8.2 N3 fix: NO raw UUID in any filename or log line. Filenames use a
# SHA256-truncated opaque tag; lockfile uses the hook's own $$ PID so
# parallel libvirt starts don't race the pending-UUID queue.

set -u

GUEST_NAME="${1:-}"
ACTION="${2:-}"
SUB_ACTION="${3:-}"
EXTRA_ARG="${4:-}"

# SV-071: the guest name is interpolated into filesystem paths below
# (e.g. /var/lib/libvirt/qemu/${GUEST_NAME}.xml). libvirt normally constrains
# domain names, but do not trust $1 blindly: refuse any name containing a
# path separator or a parent-dir token before it can traverse.
case "${GUEST_NAME}" in
    */*|*..*) exit 0 ;;
esac

# Log at 0600 (root-only). Never log raw UUID -- only the opaque tag.
LOG="/var/log/stealthvm/vm-uuid-hook.log"
HELPER=/usr/local/sbin/stealthvm-set-vm-uuid
LOCK_DIR=/run/stealthvm/vm-uuid-locks
STATE_DIR=/var/lib/stealthvm/vm-uuid-state

install -d -m 0700 -o root -g root "$(dirname "${LOG}")" 2>/dev/null || true
install -d -m 0700 -o root -g root "${LOCK_DIR}" 2>/dev/null || true
install -d -m 0700 -o root -g root "${STATE_DIR}" 2>/dev/null || true

log() {
    # Guest name is operator-visible already (libvirt process arg); log it.
    # Raw UUID is sensitive -- NEVER log it here. Only the opaque tag.
    printf '[%s] %s/%s/%s: %s\n' \
        "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" \
        "${GUEST_NAME}" "${ACTION}" "${SUB_ACTION}" "$*" \
        >> "${LOG}" 2>/dev/null || true
    chmod 0600 "${LOG}" 2>/dev/null || true
}

[[ -x "${HELPER}" ]] || exit 0

uuid_opaque_tag() {
    # SHA256-truncate to 16 hex chars so filenames don't leak the raw UUID.
    # The tag is deterministic per UUID so cleanup on stopped/end can find it.
    printf '%s' "$1" | sha256sum 2>/dev/null | cut -c1-16
}

read_vm_uuid() {
    local xml="" candidate uuid
    if [[ ! -t 0 ]]; then
        xml=$(cat 2>/dev/null || true)
    fi
    if [[ -z "${xml}" ]]; then
        candidate="/var/lib/libvirt/qemu/${GUEST_NAME}.xml"
        [[ -r "${candidate}" ]] && xml=$(cat "${candidate}" 2>/dev/null || true)
    fi
    [[ -n "${xml}" ]] || return 1
    uuid=$(printf '%s' "${xml}" \
        | sed -n 's|.*<uuid>\([^<]*\)</uuid>.*|\1|p' \
        | head -n1 | tr -d '[:space:]')
    [[ "${uuid}" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]] || {
        log "invalid uuid format"; return 1; }
    printf '%s' "${uuid}"
}

# AR-46: the lock must be keyed by the RESOURCE it protects (this VM's
# pending-queue / state), NOT the hook's own PID. The old hook-$$.lock gave
# every invocation its own distinct file, so two hooks for the SAME VM flock'd
# different files and never excluded each other. Key the lockfile by the opaque
# tag (SHA256-16) so concurrent calls for the same VM serialize, while different
# VMs stay independent -- and no raw UUID lands in a filename (preserving the
# filename-scrape protection). The lockfile is NOT unlinked on exit: removing a
# file another hook is about to flock() reintroduces the race, so we only
# release our fd and leave the small per-VM rendezvous file in place.
acquire_lock() {
    local key="${1:?acquire_lock needs a resource key}"
    local lockfile="${LOCK_DIR}/hook-${key}.lock"
    exec 9>"${lockfile}" 2>/dev/null || return 1
    if ! flock -w 5 9 2>/dev/null; then
        log "flock timeout on ${lockfile} (another hook holds this VM's lock)"
        return 1
    fi
    chmod 0600 "${lockfile}" 2>/dev/null || true
    trap "exec 9>&- 2>/dev/null || true" EXIT
    return 0
}

seed_anchor() {
    local vm_uuid="$1" attempt tag state_file tmp
    tag=$(uuid_opaque_tag "${vm_uuid}")
    # AR-46: lock on the per-VM opaque tag so parallel hooks for THIS VM
    # actually serialize (a timeout means another hook is handling it -> skip).
    acquire_lock "${tag}" || return 0

    # State file keyed by opaque tag (SHA256-16), not raw UUID.
    # Mode 0600, root-only. Contains raw UUID only inside the file content
    # (not the filename) so host-side scanners that enumerate filenames
    # cannot harvest VM UUIDs.
    state_file="${STATE_DIR}/tag-${tag}"
    tmp=$(mktemp "${state_file}.XXXXXX" 2>/dev/null) || return 0
    {
        printf '# stealthvm hook @ %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf 'VM_NAME=%s\n' "${GUEST_NAME}"
        printf 'VM_UUID=%s\n' "${vm_uuid}"
        printf 'PHASE=%s/%s\n' "${ACTION}" "${SUB_ACTION}"
    } > "${tmp}" 2>/dev/null
    chmod 0600 "${tmp}" 2>/dev/null || true
    chown root:root "${tmp}" 2>/dev/null || true
    mv -f "${tmp}" "${state_file}" 2>/dev/null || rm -f "${tmp}" 2>/dev/null

    for attempt in 1 2 3; do
        if "${HELPER}" --pending "${vm_uuid}" > /dev/null 2>&1; then
            log "queued tag=${tag} attempt=${attempt}"
            return 0
        fi
        sleep 0.05 2>/dev/null || sleep 1
    done
    log "FAILED queue tag=${tag}"
    return 0
}

cleanup_anchor() {
    local vm_uuid tag
    vm_uuid=$(read_vm_uuid) || return 0
    tag=$(uuid_opaque_tag "${vm_uuid}")
    rm -f "${STATE_DIR}/tag-${tag}" 2>/dev/null || true
    # Lockfile is PID-based, so it's already cleaned by the trap.
    log "cleanup tag=${tag}"
}

case "${ACTION}/${SUB_ACTION}" in
    prepare/begin|restore/begin)
        vm_uuid=$(read_vm_uuid) || exit 0
        seed_anchor "${vm_uuid}"
        ;;
    migrate/begin)
        case "${EXTRA_ARG}" in
            end|"")
                vm_uuid=$(read_vm_uuid) || exit 0
                seed_anchor "${vm_uuid}"
                ;;
            *)
                log "source-side migrate/begin -- no-op"
                ;;
        esac
        ;;
    stopped/end|release/end)
        cleanup_anchor
        ;;
esac

exit 0
