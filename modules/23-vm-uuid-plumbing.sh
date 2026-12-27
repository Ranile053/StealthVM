#!/usr/bin/env bash
# modules/23-vm-uuid-plumbing.sh -- StealthVM R8.1 D3
#
# Installs the stealthvm-set-vm-uuid helper + libvirt hook that pushes
# per-VM UUID into KVM at prepare/begin (BEFORE guest MSR reads).
# Uses /etc/libvirt/hooks/qemu.d/ subdir; on libvirt < 7.0 installs a
# chain-dispatcher that preserves any pre-existing top-level hook.

set -Eeuo pipefail

STEALTHVM_ROOT="${STEALTHVM_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
# shellcheck source=../lib/common.sh
. "${STEALTHVM_ROOT}/lib/common.sh"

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
}

vu_build_helper() {
    local tmp_bin
    tmp_bin=$(mktemp "${HELPER_DST}.build.XXXXXX")
    gcc -O2 -Wall -Wextra -std=gnu11 -o "${tmp_bin}" "${HELPER_SRC}" \
        || die_m "gcc build failed"
    install -m 0750 -o root -g root "${tmp_bin}" "${HELPER_DST}"
    rm -f "${tmp_bin}"
    log "built ${HELPER_DST}"
}

vu_detect_libvirt_version() {
    local ver=""
    have libvirtd && ver=$(libvirtd --version 2>/dev/null | awk 'NR==1{print $NF}')
    [[ -z "${ver}" ]] && have virsh && ver=$(virsh --version 2>/dev/null | awk 'NR==1{print $1}')
    printf '%s' "${ver:-0.0.0}"
}

vu_has_qemu_d() {
    local major
    major=$(printf '%s' "$1" | awk -F. '{print $1+0}')
    (( major >= 7 ))
}

vu_install_qemu_d_script() {
    install -d -m 0755 -o root -g root "${HOOK_DIR}"
    install -m 0755 -o root -g root "${HOOK_SRC}" "${HOOK_DIR}/${HOOK_FILE_NAME}"
    log "installed ${HOOK_DIR}/${HOOK_FILE_NAME}"
}

vu_write_chain_dispatcher() {
    local tmp
    tmp=$(mktemp "${HOOK_TOP}.XXXXXX")
    cat > "${tmp}" <<EOT
#!/usr/bin/env bash
${HOOK_MARKER}
# StealthVM R8.1 D3 chain-dispatcher (libvirt < 7.0).
set -u
rc=0
if [[ -x /etc/libvirt/hooks/qemu.backup ]]; then
    /etc/libvirt/hooks/qemu.backup "\$@" || rc=\$?
fi
if [[ -d /etc/libvirt/hooks/qemu.d ]]; then
    for s in /etc/libvirt/hooks/qemu.d/*; do
        [[ -x "\$s" ]] || continue
        "\$s" "\$@" || rc=\$?
    done
fi
exit "\${rc}"
EOT
    install -m 0755 -o root -g root "${tmp}" "${HOOK_TOP}"
    rm -f "${tmp}"
    log "installed chain-dispatcher ${HOOK_TOP}"
}

vu_preserve_existing_top_hook() {
    [[ -e "${HOOK_TOP}" ]] || return 0
    [[ -L "${HOOK_TOP}" ]] && { warn "${HOOK_TOP} is symlink; skipping"; return 0; }
    grep -Fq "${HOOK_MARKER}" "${HOOK_TOP}" 2>/dev/null && { log "already our dispatcher"; return 0; }
    [[ -e "${HOOK_TOP_BACKUP}" ]] && die_m "${HOOK_TOP_BACKUP} already exists; resolve manually"
    mv -f "${HOOK_TOP}" "${HOOK_TOP_BACKUP}"
    chmod 0755 "${HOOK_TOP_BACKUP}"
    log "preserved ${HOOK_TOP} -> ${HOOK_TOP_BACKUP}"
}

vu_install_hook() {
    local ver uses_qemu_d=0
    ver=$(vu_detect_libvirt_version)
    vu_has_qemu_d "${ver}" && uses_qemu_d=1
    log "libvirt=${ver} native-qemu.d=$([[ ${uses_qemu_d} == 1 ]] && echo yes || echo no)"
    vu_install_qemu_d_script
    if (( uses_qemu_d == 0 )); then
        vu_preserve_existing_top_hook
        vu_write_chain_dispatcher
    fi
    systemctl reload libvirtd 2>/dev/null \
        || systemctl restart libvirtd 2>/dev/null \
        || warn "libvirtd reload failed"
}

vu_uninstall() {
    rm -f "${HOOK_DIR}/${HOOK_FILE_NAME}" 2>/dev/null || true
    if [[ -r "${HOOK_TOP}" ]] && grep -Fq "${HOOK_MARKER}" "${HOOK_TOP}" 2>/dev/null; then
        if [[ -r "${HOOK_TOP_BACKUP}" ]]; then
            mv -f "${HOOK_TOP_BACKUP}" "${HOOK_TOP}"
            log "restored ${HOOK_TOP}"
        else
            rm -f "${HOOK_TOP}"
            log "removed ${HOOK_TOP}"
        fi
    fi
    systemctl reload libvirtd 2>/dev/null || true
    exit 0
}

vu_apply_patch() {
    [[ "${KVM_PATCH}" == "true" ]] || return 0
    local tree="${KVM_SRC_DIR}" pf="${PATCH_DIR}/stealthvm-uuid-ioctl.patch"
    if ( cd "${tree}" && patch -p1 --dry-run --silent < "${pf}" ); then
        ( cd "${tree}" && patch -p1 < "${pf}" )
    elif ( cd "${tree}" && patch -p1 -R --dry-run --silent < "${pf}" ); then
        log "already applied"; return 0
    else
        die_m "patch dry-run failed"
    fi
    ( cd "${tree}" && make -C "${tree}" M=arch/x86/kvm modules -j"$(nproc)" )
    install -D -m 0644 "${tree}/arch/x86/kvm/kvm.ko" "/lib/modules/$(uname -r)/updates/kvm.ko"
    depmod -a "$(uname -r)"
    warn "reboot required"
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
    [[ "${STEALTHVM_VM_UUID_UNINSTALL}" == "1" ]] && vu_uninstall
    vu_preflight
    vu_build_helper
    vu_install_hook
    vu_apply_patch
    vu_summary
    log "done"
}

main "$@"
