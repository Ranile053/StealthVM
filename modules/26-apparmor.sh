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

MODULE_NAME="26-apparmor"
MODULE_TAG="[apparmor]"
log()   { printf '%s %s %s\n'       "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*"; }
warn()  { printf '%s %s WARN  %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*" >&2; }
die_m() { printf '%s %s FATAL %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*" >&2; exit "${2:-1}"; }
have() { local _c; for _c in "$@"; do command -v "$_c" >/dev/null 2>&1 || return 1; done; }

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
INCLUDE_MARKER='# STEALTHVM_APPARMOR_INCLUDE_MARKER_V1'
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
}

aa_install_abstraction() {
    install -d -m 0755 -o root -g root /etc/apparmor.d/abstractions
    if [[ -r "${DST_ABSTRACTION}" ]] && cmp -s "${SRC_ABSTRACTION}" "${DST_ABSTRACTION}"; then
        log "abstraction already current"
        return 0
    fi
    install -m 0644 -o root -g root "${SRC_ABSTRACTION}" "${DST_ABSTRACTION}"
    log "installed ${DST_ABSTRACTION}"
}

aa_target_profile() {
    if [[ "${STEALTHVM_APPARMOR_USE_LOCAL}" == "1" ]]; then
        install -d -m 0755 -o root -g root /etc/apparmor.d/local
        [[ -r "${LOCAL_PROFILE}" ]] || install -m 0644 -o root -g root /dev/null "${LOCAL_PROFILE}"
        printf '%s' "${LOCAL_PROFILE}"
        return 0
    fi
    [[ -r "${VENDOR_PROFILE}"     ]] && { printf '%s' "${VENDOR_PROFILE}";     return 0; }
    [[ -r "${VENDOR_PROFILE_ALT}" ]] && { printf '%s' "${VENDOR_PROFILE_ALT}"; return 0; }
    die_m "no libvirt-qemu AppArmor profile found"
}

# AR-42: remember which profile this run modified and where its pre-change
# backup lives, so a failed reload can restore the original and propagate.
AA_INJECTED_TARGET=""
AA_INJECTED_BACKUP=""

aa_inject_include() {
    local target tmp
    target=$(aa_target_profile)
    if grep -Fq "${INCLUDE_MARKER}" "${target}" 2>/dev/null; then
        log "include already present in ${target}"
        return 0
    fi
    # AR-42: back up the original BEFORE modifying it so aa_reload can restore
    # it verbatim if the parser rejects the new policy.
    local bak="${target}.stealthvm.bak"
    cp -p "${target}" "${bak}" 2>/dev/null || true
    tmp=$(mktemp "${target}.XXXXXX")
    cat "${target}" > "${tmp}"
    {
        printf '\n%s\n' "${INCLUDE_MARKER}"
        printf '%s\n'   "${INCLUDE_LINE}"
        printf '# end %s\n' "${INCLUDE_MARKER#* }"
    } >> "${tmp}"
    chmod 0644 "${tmp}"
    chown root:root "${tmp}" 2>/dev/null || true
    mv -f "${tmp}" "${target}"
    AA_INJECTED_TARGET="${target}"
    AA_INJECTED_BACKUP="${bak}"
    log "injected include into ${target} (backup: ${bak})"
}

# AR-42: a reload FAILURE is not success. Returns 0 only when the profile was
# reloaded cleanly (or there is no profile to reload); on apparmor_parser
# failure it restores the original injected profile, attempts to reload that,
# and returns non-zero so the caller can propagate. (A standalone syntax check
# of the candidate is intentionally not used: with STEALTHVM_APPARMOR_USE_LOCAL=1
# the injected file is an include FRAGMENT that does not parse on its own; the
# vendor-profile reload below is the real gate for both layouts.)
aa_reload() {
    local profile="${VENDOR_PROFILE}"
    [[ -r "${profile}" ]] || profile="${VENDOR_PROFILE_ALT}"
    if [[ -r "${profile}" ]]; then
        if apparmor_parser -r "${profile}" 2>/dev/null; then
            log "reloaded ${profile}"
        else
            warn "apparmor_parser -r failed on ${profile}"
            if [[ -n "${AA_INJECTED_TARGET}" && -r "${AA_INJECTED_BACKUP:-}" ]]; then
                if cp -p "${AA_INJECTED_BACKUP}" "${AA_INJECTED_TARGET}"; then
                    log "restored original ${AA_INJECTED_TARGET}"
                    apparmor_parser -r "${profile}" 2>/dev/null \
                        && log "reloaded original ${profile} after restore" \
                        || warn "reload of restored ${profile} also failed — inspect manually"
                else
                    warn "restore of ${AA_INJECTED_TARGET} FAILED — inspect manually"
                fi
            fi
            systemctl reload apparmor 2>/dev/null || true
            return 1
        fi
    fi
    systemctl reload apparmor 2>/dev/null || true
    return 0
}

aa_uninstall() {
    local target tmp
    for target in "${LOCAL_PROFILE}" "${VENDOR_PROFILE}" "${VENDOR_PROFILE_ALT}"; do
        [[ -r "${target}" ]] || continue
        grep -Fq "${INCLUDE_MARKER}" "${target}" || continue
        tmp=$(mktemp "${target}.XXXXXX")
        awk -v marker="${INCLUDE_MARKER}" '
            $0 ~ marker { skip=1; next }
            /^# end STEALTHVM_APPARMOR_INCLUDE_MARKER_V1$/ { skip=0; next }
            !skip { print }
        ' "${target}" > "${tmp}"
        chmod 0644 "${tmp}"; chown root:root "${tmp}" 2>/dev/null || true
        mv -f "${tmp}" "${target}"
        log "removed include from ${target}"
    done
    rm -f "${DST_ABSTRACTION}"
    # Uninstall already removed the include; tolerate a reload failure here
    # (don't abort the uninstall) but surface it.
    aa_reload || warn "uninstall 후 AppArmor 재로드 실패 — 수동 확인 필요"
    exit 0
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
    [[ "${STEALTHVM_APPARMOR_UNINSTALL}" == "1" ]] && aa_uninstall
    aa_preflight
    aa_install_abstraction
    aa_inject_include
    # AR-42: propagate a reload failure instead of reporting completion.
    aa_reload || die "AppArmor 재로드 실패 — include 변경을 가능한 한 롤백함(원본 보존); 실패 전파"
    aa_summary
    log "done"
}

main "$@"
