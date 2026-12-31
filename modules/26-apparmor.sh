#!/usr/bin/env bash
# modules/26-apparmor.sh -- StealthVM R9 D3
#
# Installs the stealthvm-kvm AppArmor abstraction + include line so the
# libvirt-confined QEMU (and the libvirt-qemu hook processes under the
# same profile) can talk to the StealthVM-patched kvm.ko. Idempotent.
# Uninstall with STEALTHVM_APPARMOR_UNINSTALL=1.

set -Eeuo pipefail

STEALTHVM_ROOT="${STEALTHVM_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
# shellcheck source=../lib/common.sh
. "${STEALTHVM_ROOT}/lib/common.sh"
# shellcheck source=../lib/file-txn.sh
. "${STEALTHVM_ROOT}/lib/file-txn.sh"

MODULE_NAME="26-apparmor"
MODULE_TAG="[apparmor]"
log()   { printf '%s %s %s\n'       "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*"; }
warn()  { printf '%s %s WARN  %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*" >&2; }
die_m() { printf '%s %s FATAL %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*" >&2; exit "${2:-1}"; }
have() { local _c; for _c in "$@"; do command -v "$_c" >/dev/null 2>&1 || return 1; done; }

: "${STEALTHVM_PREFIX:=/opt/stealthvm}"
: "${STEALTHVM_RUN_DIR:=/var/lib/stealthvm/run}"
: "${STEALTHVM_APPARMOR_ENABLE:=1}"
: "${STEALTHVM_APPARMOR_UNINSTALL:=0}"
: "${STEALTHVM_APPARMOR_USE_LOCAL:=1}"

SRC_ABSTRACTION="${STEALTHVM_ROOT}/templates/apparmor/abstractions/stealthvm-kvm"
DST_ABSTRACTION="/etc/apparmor.d/abstractions/stealthvm-kvm"
VENDOR_PROFILE="/etc/apparmor.d/libvirt/libvirt-qemu"
VENDOR_PROFILE_ALT="/etc/apparmor.d/usr.lib.libvirt.virt-aa-helper"
LOCAL_PROFILE="/etc/apparmor.d/local/libvirt-qemu"
INCLUDE_LINE='#include <abstractions/stealthvm-kvm>'
MARKER_TAG='STEALTHVM_APPARMOR_INCLUDE_MARKER_V1'
INCLUDE_MARKER="# ${MARKER_TAG}"
INCLUDE_END="# end ${MARKER_TAG}"
SUMMARY_FILE="${STEALTHVM_RUN_DIR}/${MODULE_NAME}.summary"

mkdir -p "${STEALTHVM_RUN_DIR}"

aa_preflight() {
    [[ "${STEALTHVM_APPARMOR_ENABLE}" == "1" ]] || { log "disabled"; exit 0; }
    [[ -r "${SRC_ABSTRACTION}" ]] || die_m "missing ${SRC_ABSTRACTION}"
    have apparmor_parser || { warn "apparmor_parser not installed; AppArmor likely disabled"; exit 0; }
    have systemctl || die_m "need systemctl"
    if ! systemctl is-active --quiet apparmor 2>/dev/null; then
        warn "apparmor service not active; profile will be reloaded at next boot"
    fi
    # QEMU may read everything below this directory, so /, /srv or a pattern
    # would open far more than the files of this toolkit.
    [[ "${STEALTHVM_PREFIX}" =~ ^(/[A-Za-z0-9._+@:-]+){2,}/?$ && ! "${STEALTHVM_PREFIX}/" =~ /\.\.?/ ]] \
        || die_m "STEALTHVM_PREFIX '${STEALTHVM_PREFIX}' cannot be used in the AppArmor policy; nothing was changed. It must be a directory below a top-level one, like /srv/stealthvm, with only letters, digits and ._+@:- in its name."
}

# The abstraction to install. The template covers /opt/stealthvm; another
# STEALTHVM_PREFIX gets the same rules next to it, because some modules keep
# their files in the default place.
aa_abstraction() {
    local prefix="${STEALTHVM_PREFIX%/}"
    if [[ "${prefix}" == /opt/stealthvm ]]; then cat -- "${SRC_ABSTRACTION}"
    else sed "s|^\( *\)/opt/stealthvm\(/.*\)\$|&\n\1${prefix}\2|" "${SRC_ABSTRACTION}"; fi
}

# The file that gets the include line.
aa_target_profile() {
    [[ "${STEALTHVM_APPARMOR_USE_LOCAL}" == "1" ]] && { printf '%s' "${LOCAL_PROFILE}"; return 0; }
    [[ -r "${VENDOR_PROFILE}"     ]] && { printf '%s' "${VENDOR_PROFILE}";     return 0; }
    [[ -r "${VENDOR_PROFILE_ALT}" ]] && { printf '%s' "${VENDOR_PROFILE_ALT}"; return 0; }
    die_m "no libvirt-qemu AppArmor profile found"
}

# none: FILE has no block of ours. pair: exactly the block this module writes.
# broken: anything else with our marker in it. Only a complete block may be
# removed, because everything between the markers goes with it.
aa_block_state() {
    [[ -e "$1" ]] || { printf 'none'; return 0; }
    awk -v tag="${MARKER_TAG}" -v begin="${INCLUDE_MARKER}" -v line="${INCLUDE_LINE}" -v end="${INCLUDE_END}" '
        n == 1 { n = ($0 == line) ? 2 : -1; next }
        n == 2 { n = ($0 == end)  ? 3 : -1; next }
        index($0, tag) { n = (n == 0 && $0 == begin) ? 1 : -1 }
        END { printf "%s", (n == 0) ? "none" : (n == 3) ? "pair" : "broken" }
    ' "$1" || die_m "cannot read $1"
}

aa_refuse_broken() {
    die_m "$1: incomplete or edited '${MARKER_TAG}' block; nothing was changed. Restore the three lines '${INCLUDE_MARKER}', '${INCLUDE_LINE}', '${INCLUDE_END}' or remove what is left of them, then run this again."
}

# Replaces FILE with standard input in one step, keeping its owner and mode.
aa_replace() {
    local file="$1" tmp
    tmp="$(mktemp "${file%/*}/.stealthvm.XXXXXX")" || return 1
    if cat >"${tmp}" \
        && { if [[ -e "${file}" ]]; then chown --reference="${file}" -- "${tmp}" && chmod --reference="${file}" -- "${tmp}"
             else chown root:root -- "${tmp}" && chmod 0644 -- "${tmp}"; fi; } \
        && mv -fT -- "${tmp}" "${file}"; then
        return 0
    fi
    rm -f -- "${tmp}"
    return 1
}

# Loads the policy that is on disk now. Fails if AppArmor does not accept it.
# (The included file is a fragment and cannot be checked on its own.)
aa_load() {
    local profile=""
    have apparmor_parser || { warn "apparmor_parser not installed; nothing to reload"; return 0; }
    [[ -r "${VENDOR_PROFILE_ALT}" ]] && profile="${VENDOR_PROFILE_ALT}"
    [[ -r "${VENDOR_PROFILE}"     ]] && profile="${VENDOR_PROFILE}"
    if [[ -z "${profile}" ]]; then
        warn "no libvirt-qemu profile on this host; the files are not in use yet"
        return 0
    fi
    apparmor_parser -r "${profile}" || { warn "apparmor_parser -r failed on ${profile}"; return 1; }
    log "reloaded ${profile}"
    systemctl is-active --quiet apparmor 2>/dev/null || return 0
    systemctl reload apparmor || { warn "systemctl reload apparmor failed"; return 1; }
}

# Puts the previous files back, loads them again and ends with an error.
aa_revert() {
    txn_rollback || die_m "AppArmor reload failed and the previous files could not be restored (backup path above)"
    aa_load || die_m "AppArmor reload failed; the previous files are restored, but reloading them failed too"
    die_m "AppArmor reload failed; the previous policy is restored and loaded"
}

aa_install() {
    local target state
    target="$(aa_target_profile)"
    state="$(aa_block_state "${target}")"
    [[ "${state}" != broken ]] || aa_refuse_broken "${target}"

    install -d -m 0755 -o root -g root "${DST_ABSTRACTION%/*}" "${target%/*}"
    txn_begin "${MODULE_NAME}"
    txn_track "${DST_ABSTRACTION}" "${target}"
    if [[ -e "${DST_ABSTRACTION}" ]] && cmp -s <(aa_abstraction) "${DST_ABSTRACTION}"; then
        log "abstraction already current"
    else
        aa_abstraction | aa_replace "${DST_ABSTRACTION}"
        log "installed ${DST_ABSTRACTION}"
    fi
    if [[ "${state}" == pair ]]; then
        log "include already present in ${target}"
    else
        { [[ ! -e "${target}" ]] || cat -- "${target}"
          printf '\n%s\n%s\n%s\n' "${INCLUDE_MARKER}" "${INCLUDE_LINE}" "${INCLUDE_END}"
        } | aa_replace "${target}"
        log "added include to ${target}"
    fi
    aa_load || aa_revert
    txn_commit
}

aa_uninstall() {
    local target state
    local -a targets=()
    # Look at every file before changing the first one.
    for target in "${LOCAL_PROFILE}" "${VENDOR_PROFILE}" "${VENDOR_PROFILE_ALT}"; do
        state="$(aa_block_state "${target}")"
        [[ "${state}" != broken ]] || aa_refuse_broken "${target}"
        [[ "${state}" != pair ]] || targets+=("${target}")
    done
    if (( ${#targets[@]} == 0 )) && [[ ! -e "${DST_ABSTRACTION}" ]]; then
        log "not installed; nothing to remove"
        return 0
    fi

    txn_begin "${MODULE_NAME}"
    txn_track "${DST_ABSTRACTION}" ${targets[@]+"${targets[@]}"}
    for target in ${targets[@]+"${targets[@]}"}; do
        # the block and the empty line that aa_install put before it
        awk -v begin="${INCLUDE_MARKER}" -v end="${INCLUDE_END}" '
            $0 == begin { if (held && prev != "") print prev; held = 0; skip = 1 }
            !skip { if (held) print prev; prev = $0; held = 1 }
            $0 == end { skip = 0 }
            END { if (held) print prev }
        ' "${target}" | aa_replace "${target}"
        log "removed include from ${target}"
    done
    rm -f -- "${DST_ABSTRACTION}"
    aa_load || aa_revert
    txn_commit
    log "uninstalled"
}

aa_summary() {
    {
        printf 'module: %s\n' "${MODULE_NAME}"
        printf 'timestamp: %s\n' "$(date -Iseconds)"
        printf 'abstraction: %s\n' "${DST_ABSTRACTION}"
        printf 'target_profile: %s\n' "$(aa_target_profile 2>/dev/null || true)"
        printf 'use_local: %s\n' "${STEALTHVM_APPARMOR_USE_LOCAL}"
    } > "${SUMMARY_FILE}"
    chmod 0600 "${SUMMARY_FILE}"
}

main() {
    log "begin"
    if [[ "${STEALTHVM_APPARMOR_UNINSTALL}" == "1" ]]; then
        aa_uninstall
        exit 0
    fi
    aa_preflight
    aa_install
    aa_summary
    log "done"
}

main "$@"
