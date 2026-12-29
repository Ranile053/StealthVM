#!/usr/bin/env bash
# modules/27-anchor-migration.sh -- StealthVM R9 D3
#
# Builds + installs /usr/local/sbin/stealthvm-anchor-helper and the
# live-migration-aware libvirt qemu.d hook (85-stealthvm-anchor.sh) plus
# its tmpfiles/GC units. Optionally applies patches/kvm/anchor-migration.patch
# when KVM_PATCH=true.
#
# Dependencies:
#   - modules/23-vm-uuid-plumbing.sh (R8.1 D3 state tree + helper)
#   - modules/26-apparmor.sh         (so libvirt-qemu can open /dev/kvm)
#   - patches/kvm/anchor-migration.patch is applied only if KVM_PATCH=true;
#     without the patch, the ioctl path returns ENOTTY and the helper
#     logs-and-skips (non-fatal, matching R8.1 "best-effort" contract).

set -Eeuo pipefail

STEALTHVM_ROOT="${STEALTHVM_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
# shellcheck source=../lib/common.sh
. "${STEALTHVM_ROOT}/lib/common.sh"

MODULE_NAME="27-anchor-migration"
MODULE_TAG="[anchor-mig]"
log()   { printf '%s %s %s\n'       "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*"; }
warn()  { printf '%s %s WARN  %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*" >&2; }
die_m() { printf '%s %s FATAL %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*" >&2; exit "${2:-1}"; }
have() { local _c; for _c in "$@"; do command -v "$_c" >/dev/null 2>&1 || return 1; done; }

: "${STEALTHVM_PREFIX:=/opt/stealthvm}"
: "${STEALTHVM_RUN_DIR:=/var/lib/stealthvm/run}"
: "${STEALTHVM_ANCHOR_MIGRATION_ENABLE:=1}"
: "${STEALTHVM_ANCHOR_MIGRATION_UNINSTALL:=0}"
: "${STEALTHVM_ANCHOR_SET_POLICY:=strict}"
: "${STEALTHVM_ANCHOR_COOKIE_TTL_SEC:=300}"
: "${STEALTHVM_ANCHOR_SET_WAIT_MS:=3000}"
: "${KVM_PATCH:=false}"
: "${KVM_SRC_DIR:=/usr/src/linux-stealthvm}"

HELPER_SRC="${STEALTHVM_ROOT}/templates/stealthvm-anchor-helper.c"
HELPER_DST="/usr/local/sbin/stealthvm-anchor-helper"
ENV_FILE="${STEALTHVM_PREFIX}/anchor-migration-env"
SUMMARY_FILE="${STEALTHVM_RUN_DIR}/${MODULE_NAME}.summary"
HOOK_SRC="${STEALTHVM_ROOT}/templates/libvirt-hooks/qemu.d/85-stealthvm-anchor.sh"
HOOK_DIR="/etc/libvirt/hooks/qemu.d"
HOOK_FILE_NAME="85-stealthvm-anchor.sh"
TMPFILES_SRC="${STEALTHVM_ROOT}/templates/systemd/tmpfiles.d/stealthvm-anchor.conf"
TMPFILES_DST="/etc/tmpfiles.d/stealthvm-anchor.conf"
GC_SERVICE_SRC="${STEALTHVM_ROOT}/templates/systemd/stealthvm-anchor-cookie-gc.service"
GC_SERVICE_DST="/etc/systemd/system/stealthvm-anchor-cookie-gc.service"
GC_TIMER_SRC="${STEALTHVM_ROOT}/templates/systemd/stealthvm-anchor-cookie-gc.timer"
GC_TIMER_DST="/etc/systemd/system/stealthvm-anchor-cookie-gc.timer"
# R23 SV-037: one cookie directory everywhere (helper, 85-hook, tmpfiles,
# GC unit, stealthvm.conf.example and README).  It lives on tmpfs so anchor
# cookies never survive a reboot.
COOKIE_DIR="/run/stealthvm/anchor-cookies"
PATCH_DIR="${STEALTHVM_ROOT}/patches/kvm"
PATCH_FILE="anchor-migration.patch"

am_preflight() {
    [[ "${STEALTHVM_ANCHOR_MIGRATION_ENABLE}" == "1" ]] || { log "disabled"; exit 0; }
    [[ ${EUID:-$(id -u)} -eq 0 ]] || die_m "must run as root"
    have gcc install mktemp || die_m "need gcc/install/mktemp"
    [[ -r "${HELPER_SRC}" ]] || die_m "missing ${HELPER_SRC}"
    [[ -r "${HOOK_SRC}" ]] || die_m "missing ${HOOK_SRC}"
    [[ -r "${TMPFILES_SRC}" ]] || die_m "missing ${TMPFILES_SRC}"
    [[ -r "${GC_SERVICE_SRC}" ]] || die_m "missing ${GC_SERVICE_SRC}"
    [[ -r "${GC_TIMER_SRC}" ]] || die_m "missing ${GC_TIMER_SRC}"
    case "${STEALTHVM_ANCHOR_SET_POLICY}" in
        strict|force|lazy) ;;
        *) die_m "STEALTHVM_ANCHOR_SET_POLICY must be strict|force|lazy" ;;
    esac
    if [[ "${KVM_PATCH}" == "true" ]]; then
        [[ -d "${KVM_SRC_DIR}/arch/x86/kvm" ]] || die_m "bad KVM_SRC_DIR"
        [[ -r "${PATCH_DIR}/${PATCH_FILE}" ]] || die_m "missing ${PATCH_FILE}"
        have patch make depmod || die_m "need patch/make/depmod"
    fi
}

am_uninstall() {
    local file unit fragment state dir
    have systemctl || die_m "cannot verify GC shutdown without systemctl"
    # Stop scheduling before waiting for the current oneshot. Refuse units
    # supplied by another installation, and distinguish absence from a bus error.
    for file in "$GC_TIMER_DST" "$GC_SERVICE_DST"; do
        unit="${file##*/}"
        fragment=$(systemctl show --property=FragmentPath --value "$unit") \
            || die_m "cannot identify $unit"
        [[ -z "$fragment" || "$fragment" == "$file" ]] || die_m "unexpected unit: $fragment"
        if [[ "$file" == "$GC_TIMER_DST" && -e "$file" ]]; then
            systemctl disable --now "$unit" || die_m "cannot disable $unit"
        elif [[ -n "$fragment" ]]; then
            systemctl stop "$unit" || die_m "cannot stop $unit"
        fi
        state=$(systemctl show --property=ActiveState --value "$unit") \
            || die_m "cannot verify $unit"
        [[ "$state" == inactive ]] || die_m "$unit still $state"
    done

    # Block new hook dispatch. Never recursively delete pending migration data.
    rm -f "${HOOK_DIR}/${HOOK_FILE_NAME}" || die_m "cannot remove anchor hook"
    for dir in "$COOKIE_DIR/send" "$COOKIE_DIR/recv"; do
        [[ -e "$dir" || -L "$dir" ]] || continue
        rmdir "$dir" || die_m "cookie directory busy, nonempty or inaccessible: $dir"
    done
    rm -f "$HELPER_DST" "$ENV_FILE" "$TMPFILES_DST" || die_m "cannot remove anchor files"
    rm -f "$GC_SERVICE_DST" "$GC_TIMER_DST" || die_m "cannot remove GC unit files"
    systemctl daemon-reload || die_m "GC unit files removed but daemon-reload failed"
    log "uninstalled"
    exit 0
}

am_build_helper() {
    local tmp_bin
    tmp_bin=$(mktemp "${HELPER_DST}.build.XXXXXX")
    gcc -O2 -Wall -Wextra -std=gnu11 -o "${tmp_bin}" "${HELPER_SRC}" \
        || die_m "gcc build failed"
    install -m 0750 -o root -g root "${tmp_bin}" "${HELPER_DST}"
    rm -f "${tmp_bin}"
    log "built ${HELPER_DST}"
}

am_cookie_dirs() {
    install -d -m 0700 -o root -g root "${COOKIE_DIR}"       2>/dev/null || true
    install -d -m 0700 -o root -g root "${COOKIE_DIR}/send"  2>/dev/null || true
    install -d -m 0700 -o root -g root "${COOKIE_DIR}/recv"  2>/dev/null || true
    log "cookie dirs at ${COOKIE_DIR}"
}

am_install_hook() {
    # SV-037: previously the 85-hook was only mentioned in a comment and
    # never copied, so the live-migration anchor handoff never ran.  Install
    # it exactly like modules/23 installs the 80-hook.
    install -d -m 0755 -o root -g root "${HOOK_DIR}"
    install -m 0755 -o root -g root "${HOOK_SRC}" "${HOOK_DIR}/${HOOK_FILE_NAME}"
    log "installed ${HOOK_DIR}/${HOOK_FILE_NAME}"

    # Cookie lifecycle: /run is tmpfs, so recreate the dirs via tmpfiles and
    # enforce STEALTHVM_ANCHOR_COOKIE_TTL_SEC with the GC timer.
    install -d -m 0755 -o root -g root "$(dirname "${TMPFILES_DST}")"
    install -m 0644 -o root -g root "${TMPFILES_SRC}" "${TMPFILES_DST}"
    install -d -m 0755 -o root -g root "$(dirname "${GC_SERVICE_DST}")"
    install -m 0644 -o root -g root "${GC_SERVICE_SRC}" "${GC_SERVICE_DST}"
    install -m 0644 -o root -g root "${GC_TIMER_SRC}" "${GC_TIMER_DST}"
    if have systemd-tmpfiles; then
        systemd-tmpfiles --create "${TMPFILES_DST}" >/dev/null 2>&1 || true
    fi
    if have systemctl; then
        systemctl daemon-reload >/dev/null 2>&1 || true
        systemctl enable --now stealthvm-anchor-cookie-gc.timer >/dev/null 2>&1 \
            || warn "enable failed for stealthvm-anchor-cookie-gc.timer"
        systemctl reload libvirtd >/dev/null 2>&1 || true
    fi
    log "installed ${TMPFILES_DST} + stealthvm-anchor-cookie-gc.{service,timer}"
}

am_apply_patch() {
    [[ "${KVM_PATCH}" == "true" ]] || { log "KVM_PATCH=false; patch skipped"; return 0; }
    local tree="${KVM_SRC_DIR}" pf="${PATCH_DIR}/${PATCH_FILE}"
    if ( cd "${tree}" && patch -p1 --dry-run --silent < "${pf}" ); then
        ( cd "${tree}" && patch -p1 < "${pf}" )
        log "applied ${PATCH_FILE}"
    elif ( cd "${tree}" && patch -p1 -R --dry-run --silent < "${pf}" ); then
        log "already applied"
        return 0
    else
        die_m "patch dry-run failed"
    fi
    ( cd "${tree}" && make -C "${tree}" M=arch/x86/kvm modules -j"$(nproc)" )
    install -D -m 0644 "${tree}/arch/x86/kvm/kvm.ko" "/lib/modules/$(uname -r)/updates/kvm.ko"
    [[ -r "${tree}/arch/x86/kvm/kvm-intel.ko" ]] && \
        install -D -m 0644 "${tree}/arch/x86/kvm/kvm-intel.ko" "/lib/modules/$(uname -r)/updates/kvm-intel.ko"
    depmod -a "$(uname -r)"
    warn "reboot required to load patched kvm modules"
}

am_write_env() {
    local tmp
    install -d -m 0755 -o root -g root "$(dirname "${ENV_FILE}")"
    tmp=$(mktemp "${ENV_FILE}.XXXXXX")
    cat > "${tmp}" <<EOF
# Generated by modules/27-anchor-migration.sh @ $(date -u +%Y-%m-%dT%H:%M:%SZ)
STEALTHVM_ANCHOR_MIGRATION_ENABLE=${STEALTHVM_ANCHOR_MIGRATION_ENABLE}
STEALTHVM_ANCHOR_SET_POLICY=${STEALTHVM_ANCHOR_SET_POLICY}
STEALTHVM_ANCHOR_COOKIE_TTL_SEC=${STEALTHVM_ANCHOR_COOKIE_TTL_SEC}
STEALTHVM_ANCHOR_SET_WAIT_MS=${STEALTHVM_ANCHOR_SET_WAIT_MS}
STEALTHVM_ANCHOR_COOKIE_DIR=${COOKIE_DIR}
STEALTHVM_ANCHOR_HELPER=${HELPER_DST}
EOF
    install -m 0600 -o root -g root "${tmp}" "${ENV_FILE}"
    rm -f "${tmp}"
    log "wrote ${ENV_FILE} (0600)"
}

am_summary() {
    {
        printf 'module: %s\n' "${MODULE_NAME}"
        printf 'timestamp: %s\n' "$(date -Iseconds)"
        printf 'helper=%s\n' "${HELPER_DST}"
        printf 'hook=%s/%s\n' "${HOOK_DIR}" "${HOOK_FILE_NAME}"
        printf 'env=%s\n' "${ENV_FILE}"
        printf 'cookie_dir=%s\n' "${COOKIE_DIR}"
        printf 'policy=%s\n' "${STEALTHVM_ANCHOR_SET_POLICY}"
        printf 'KVM_PATCH=%s\n' "${KVM_PATCH}"
    } > "${SUMMARY_FILE}"
    chmod 0600 "${SUMMARY_FILE}"
}

main() {
    log "begin"
    [[ "${STEALTHVM_ANCHOR_MIGRATION_UNINSTALL}" == "1" ]] && am_uninstall
    # AR-62: am_preflight rejects an unsupported STEALTHVM_ANCHOR_SET_POLICY
    # (strict|force|lazy) BEFORE anything is installed.
    am_preflight
    mkdir -p "${STEALTHVM_RUN_DIR}"
    am_build_helper
    am_cookie_dirs
    am_apply_patch
    am_write_env
    # AR-62: install (ACTIVATE) the libvirt hook LAST -- only after the helper is
    # built, the KVM patch step has run, and the policy/env file has been
    # written. Previously am_install_hook ran BEFORE am_apply_patch and
    # am_write_env (and reloaded libvirtd), so a failure in either left a LIVE
    # hook with no recorded policy and, under KVM_PATCH, no patched module -- an
    # unsynced state the upper layers saw as a successful install. Activating
    # last means a mid-install failure never leaves the hook enabled, and the
    # env file the hook now consults for its SET policy always exists before the
    # hook can fire.
    am_install_hook
    am_summary
    log "done"
}

main "$@"
