#!/usr/bin/env bash
# modules/23-vm-uuid-plumbing.sh -- StealthVM R8.1 D3
#
# Installs the stealthvm-set-vm-uuid helper + libvirt hook that pushes
# per-VM UUID into KVM at prepare/begin (BEFORE guest MSR reads).
# Uses /etc/libvirt/hooks/qemu.d/ subdir, which libvirt runs itself since 6.5.0
# (https://libvirt.org/hooks.html). For an older libvirt it installs a
# chain-dispatcher that preserves any pre-existing top-level hook, and removes
# that dispatcher again once libvirt has been upgraded. A top-level hook whose
# owner is unclear is never replaced.

set -Eeuo pipefail

STEALTHVM_ROOT="${STEALTHVM_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
# shellcheck source=../lib/common.sh
. "${STEALTHVM_ROOT}/lib/common.sh"
# shellcheck source=../lib/file-txn.sh
. "${STEALTHVM_ROOT}/lib/file-txn.sh"
# shellcheck source=../lib/kvm-patch.sh
. "${STEALTHVM_ROOT}/lib/kvm-patch.sh"

MODULE_NAME="23-vm-uuid-plumbing"
MODULE_TAG="[vm-uuid]"
log()   { printf '%s %s %s\n'       "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*"; }
warn()  { printf '%s %s WARN  %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*" >&2; }
die_m() { printf '%s %s FATAL %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*" >&2; exit "${2:-1}"; }
have() { local _c; for _c in "$@"; do command -v "$_c" >/dev/null 2>&1 || return 1; done; }

: "${STEALTHVM_PREFIX:=/opt/stealthvm}"
: "${STEALTHVM_RUN_DIR:=/var/lib/stealthvm/run}"
: "${STEALTHVM_VM_UUID_ENABLE:=1}"
: "${STEALTHVM_VM_UUID_UNINSTALL:=0}"
: "${KVM_PATCH:=false}"
: "${KVM_SRC_DIR:=/usr/src/linux-stealthvm}"

PATCH_DIR="${STEALTHVM_ROOT}/patches/kvm"
SUMMARY_FILE="${STEALTHVM_RUN_DIR}/${MODULE_NAME}.summary"
HELPER_SRC="${STEALTHVM_ROOT}/templates/stealthvm-set-vm-uuid.c"
HELPER_DST="/usr/local/sbin/stealthvm-set-vm-uuid"
HOOK_SRC="${STEALTHVM_ROOT}/templates/libvirt-hooks/qemu.d/80-stealthvm-vm-uuid.sh"
HOOK_TOP="/etc/libvirt/hooks/qemu"
HOOK_TOP_BACKUP="/etc/libvirt/hooks/qemu.backup"
HOOK_DIR="/etc/libvirt/hooks/qemu.d"
HOOK_FILE_NAME="80-stealthvm-vm-uuid.sh"
HOOK_MARKER="# STEALTHVM_HOOK_DISPATCHER_MARKER_V1"

mkdir -p "${STEALTHVM_RUN_DIR}"

vu_preflight() {
    [[ "${STEALTHVM_VM_UUID_ENABLE}" == "1" ]] || { log "disabled"; exit 0; }
    have install gcc mktemp systemctl || die_m "need install/gcc/mktemp/systemctl"
    [[ -r "${HELPER_SRC}" ]] || die_m "missing ${HELPER_SRC}"
    [[ -r "${HOOK_SRC}"   ]] || die_m "missing ${HOOK_SRC}"
    if [[ "${KVM_PATCH}" == "true" ]]; then
        [[ -d "${KVM_SRC_DIR}/arch/x86/kvm" ]] || die_m "bad KVM_SRC_DIR"
        [[ -r "${PATCH_DIR}/stealthvm-uuid-ioctl.patch" ]] || die_m "missing patch"
        have patch make depmod || die_m "need patch/make/depmod"
    fi
    vu_plan_top_hook
}

vu_build_helper() {
    local tmp_bin
    tmp_bin=$(mktemp "${HELPER_DST}.build.XXXXXX")
    gcc -O2 -Wall -Wextra -std=gnu11 -o "${tmp_bin}" "${HELPER_SRC}" \
        || { rm -f "${tmp_bin}"; die_m "gcc build failed"; }
    txn_track "${HELPER_DST}"
    install -m 0750 -o root -g root "${tmp_bin}" "${HELPER_DST}"
    rm -f "${tmp_bin}"
    log "built ${HELPER_DST}"
}

# Prints 0.0.0 if no command gives a version that can be compared.
vu_detect_libvirt_version() {
    local cmd ver
    for cmd in libvirtd virtqemud virsh; do
        have "${cmd}" || continue
        ver=$("${cmd}" --version 2>/dev/null </dev/null | awk 'NR==1{print $NF}') || continue
        [[ "${ver}" =~ ^[0-9]+\.[0-9]+ ]] || continue
        printf '%s' "${ver}"
        return 0
    done
    printf '0.0.0'
}

vu_has_qemu_d() {
    [[ "$1" =~ ^([0-9]+)\.([0-9]+) ]] || return 1
    (( 10#${BASH_REMATCH[1]} > 6 || (10#${BASH_REMATCH[1]} == 6 && 10#${BASH_REMATCH[2]} >= 5) ))
}

# Who owns the top-level hook: none, ours (our dispatcher), foreign (a regular file
# of someone else) or unclear (a symlink, not a regular file, or not readable).
vu_top_hook_owner() {
    local rc=0
    if [[ ! -e "${HOOK_TOP}" && ! -L "${HOOK_TOP}" ]]; then echo none; return 0; fi
    if [[ -L "${HOOK_TOP}" || ! -f "${HOOK_TOP}" ]]; then echo unclear; return 0; fi
    grep -Fqx -- "${HOOK_MARKER}" "${HOOK_TOP}" 2>/dev/null || rc=$?
    case "${rc}" in 0) echo ours ;; 1) echo foreign ;; *) echo unclear ;; esac
}

# Decide what to do with the top-level hook while nothing has been changed yet:
#   keep     leave it alone
#   remove   libvirt runs qemu.d itself, so our old dispatcher would run it twice
#   install  libvirt does not run qemu.d, so our dispatcher has to
# AR-66: one owner per platform. With an unknown version neither direction is safe
# to guess, so the hook stays as it is.
TOP_ACTION=keep
vu_plan_top_hook() {
    local ver owner
    ver=$(vu_detect_libvirt_version)
    owner=$(vu_top_hook_owner)
    if [[ "${ver}" == "0.0.0" ]]; then
        warn "libvirt version undetectable; leaving ${HOOK_TOP} (owner: ${owner}) as it is. Before libvirt 6.5.0 something at that path has to run qemu.d; from 6.5.0 on nothing should. Install libvirt first, then rerun this module."
        return 0
    fi
    if vu_has_qemu_d "${ver}"; then
        log "libvirt=${ver} runs qemu.d itself (top-level hook owner: ${owner})"
        [[ "${owner}" != ours ]] || TOP_ACTION=remove
        return 0
    fi
    log "libvirt=${ver} does not run qemu.d; a chain-dispatcher is needed (top-level hook owner: ${owner})"
    [[ "${owner}" != unclear ]] \
        || die_m "${HOOK_TOP} is a symlink, not a regular file, or unreadable, so its owner is unclear; nothing was changed. Replace it with a regular file or remove it, then rerun."
    if [[ "${owner}" != ours && ( -e "${HOOK_TOP_BACKUP}" || -L "${HOOK_TOP_BACKUP}" ) ]]; then
        die_m "${HOOK_TOP_BACKUP} already exists and the dispatcher would run it; nothing was changed. Move it away, then rerun."
    fi
    TOP_ACTION=install
}

vu_install_qemu_d_script() {
    install -d -m 0755 -o root -g root "${HOOK_DIR}"
    install -m 0755 -o root -g root "${HOOK_SRC}" "${HOOK_DIR}/${HOOK_FILE_NAME}"
    log "installed ${HOOK_DIR}/${HOOK_FILE_NAME}"
}

vu_write_chain_dispatcher() {
    local tmp
    tmp=$(mktemp "${HOOK_TOP}.XXXXXX")
    {
        printf '#!/usr/bin/env bash\n%s\n' "${HOOK_MARKER}"
        cat <<'EOT'
# StealthVM R8.1 D3 chain-dispatcher for libvirt before 6.5.0.
set -u
rc=0
if [[ -x /etc/libvirt/hooks/qemu.backup ]]; then
    /etc/libvirt/hooks/qemu.backup "$@" || rc=$?
fi
# Since 6.5.0 libvirt runs qemu.d itself. If it was upgraded after this file was
# installed, running qemu.d here as well would deliver every event twice.
ver=$( { libvirtd --version || virtqemud --version; } 2>/dev/null </dev/null )
if [[ "${ver}" =~ ([0-9]+)\.([0-9]+)\.[0-9]+ ]] \
    && (( BASH_REMATCH[1] > 6 || (BASH_REMATCH[1] == 6 && BASH_REMATCH[2] >= 5) )); then
    exit "${rc}"
fi
if [[ -d /etc/libvirt/hooks/qemu.d ]]; then
    for s in /etc/libvirt/hooks/qemu.d/*; do
        [[ -x "$s" ]] || continue
        "$s" "$@" || rc=$?
    done
fi
exit "${rc}"
EOT
    } > "${tmp}"
    if ! { chmod 0755 "${tmp}" && chown root:root "${tmp}" && mv -fT "${tmp}" "${HOOK_TOP}"; }; then
        rm -f "${tmp}"
        die_m "could not install the chain-dispatcher ${HOOK_TOP}"
    fi
    log "installed chain-dispatcher ${HOOK_TOP}"
}

# Put back what was there before our dispatcher: the preserved hook, or nothing.
vu_remove_dispatcher() {
    if [[ -e "${HOOK_TOP_BACKUP}" ]]; then
        mv -fT "${HOOK_TOP_BACKUP}" "${HOOK_TOP}" || die_m "cannot restore ${HOOK_TOP} from ${HOOK_TOP_BACKUP}"
        log "removed our dispatcher; restored ${HOOK_TOP} from ${HOOK_TOP_BACKUP}"
    else
        rm -f "${HOOK_TOP}" || die_m "cannot remove ${HOOK_TOP}"
        log "removed our dispatcher ${HOOK_TOP}"
    fi
}

vu_install_hook() {
    txn_track "${HOOK_DIR}/${HOOK_FILE_NAME}"
    vu_install_qemu_d_script
    [[ "${TOP_ACTION}" != keep ]] || return 0
    txn_track "${HOOK_TOP}" "${HOOK_TOP_BACKUP}"
    if [[ "${TOP_ACTION}" == remove ]]; then
        vu_remove_dispatcher
        return 0
    fi
    if [[ "$(vu_top_hook_owner)" == foreign ]]; then
        # AR-43: keep mode and owner. The dispatcher runs qemu.backup only if it is
        # executable, so a hook that the administrator disabled stays disabled.
        cp -a "${HOOK_TOP}" "${HOOK_TOP_BACKUP}"
        log "preserved ${HOOK_TOP} -> ${HOOK_TOP_BACKUP} (original mode/owner kept)"
    fi
    vu_write_chain_dispatcher
}

# Removes the hook completely or, on any error, leaves everything as it was.
vu_uninstall() {
    local owner
    owner=$(vu_top_hook_owner)
    txn_begin "${MODULE_NAME}"
    txn_track "${HOOK_DIR}/${HOOK_FILE_NAME}"
    rm -f "${HOOK_DIR}/${HOOK_FILE_NAME}" || die_m "cannot remove ${HOOK_DIR}/${HOOK_FILE_NAME}"
    if [[ "${owner}" == ours ]]; then
        txn_track "${HOOK_TOP}" "${HOOK_TOP_BACKUP}"
        vu_remove_dispatcher
    elif [[ -e "${HOOK_TOP_BACKUP}" || -L "${HOOK_TOP_BACKUP}" ]]; then
        warn "${HOOK_TOP} is not our dispatcher (owner: ${owner}); leaving it and ${HOOK_TOP_BACKUP} alone"
    fi
    txn_commit
    systemctl reload libvirtd 2>/dev/null \
        || warn "libvirtd reload failed; it keeps using the hooks it found at its last start"
    log "uninstalled"
    exit 0
}

vu_apply_patch() {
    [[ "${KVM_PATCH}" == "true" ]] || return 0
    stealthvm_kvm_patch_install "${MODULE_NAME}" "${KVM_SRC_DIR}" "${PATCH_DIR}/stealthvm-uuid-ioctl.patch"
}

vu_summary() {
    {
        printf 'module: %s\n' "${MODULE_NAME}"
        printf 'timestamp: %s\n' "$(date -Iseconds)"
        printf 'KVM_PATCH=%s\n' "${KVM_PATCH}"
        printf 'helper=%s\n' "${HELPER_DST}"
        printf 'hook=%s/%s\n' "${HOOK_DIR}" "${HOOK_FILE_NAME}"
    } > "${SUMMARY_FILE}"
    chmod 0600 "${SUMMARY_FILE}"
}

main() {
    log "begin"
    if [[ "${STEALTHVM_VM_UUID_UNINSTALL}" == "1" ]]; then vu_uninstall; fi
    vu_preflight
    # The helper and the hook files are replaced together or not at all.
    txn_begin "${MODULE_NAME}"
    vu_build_helper
    vu_install_hook
    txn_commit
    systemctl reload libvirtd 2>/dev/null \
        || systemctl restart libvirtd 2>/dev/null \
        || warn "libvirtd reload failed; it keeps using the hooks it found at its last start"
    vu_apply_patch
    vu_summary
    log "done"
}

main "$@"
