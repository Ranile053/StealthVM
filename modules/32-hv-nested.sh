#!/usr/bin/env bash
# modules/32-hv-nested.sh -- StealthVM R12.1 D1 (Hyper-V nested enlightenments)
#
# Orchestrator for the five R12 KVM patches:
#   patches/kvm/hv-nested-fastpath-xmm.patch   (D1a)
#   patches/kvm/hv-evmcs-trace-counter.patch   (D1b)
#   patches/kvm/hv-directhypercall-toggle.patch (D1c)
#   patches/kvm/hv-enlighten-vmentry-mode.patch (D1d)
#   patches/kvm/hv-amd-nested-enlightened-tlb.patch        (D1e)
#   patches/kvm/kconfig-hv-stealth.patch       (R12.1 C1: Kconfig gate)
#
# Writes /opt/stealthvm/hv-nested-env (0600 root:root) with the five
# module-param values. Pushes each to /sys/module/kvm/parameters/
# under the RENAMED (R12.1 B9-N1..N5) sysfs names:
#     hv_fastpath_xmm / hv_evmcs_trace / hv_directhypercall /
#     hv_enlighten_vmentry_mode / hv_amd_nested_tlb
# (The pre-R12.1 stealthvm_hv_* sysfs paths no longer exist.)
#
# Default state: ALL FIVE OFF (0). The operator must set at least one
# of the knobs in conf/stealthvm.conf.d/32-hv-nested.conf to a non-zero
# value to opt in. D1e (AMD nested TLB) additionally requires the R11
# C2 vendor_rewrite gate to be open (AMD base-family profile +
# STEALTHVM_VENDOR_REWRITE=1).
#
# Uninstall path: STEALTHVM_HV_NESTED_UNINSTALL=1 clears the sysfs
# params back to 0, removes the env file and the systemd oneshot, and
# exits cleanly.
#
# R12.1 user-space rename: systemd unit, apply script, and default
# env file paths lose the 'stealthvm' token. The project-internal
# /opt/stealthvm/hv-nested-env persistence file stays under the
# project folder (not guest-visible, not probe-inspectable).

set -Eeuo pipefail

STEALTHVM_ROOT="${STEALTHVM_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
# shellcheck source=../lib/common.sh
. "${STEALTHVM_ROOT}/lib/common.sh"
# shellcheck source=../lib/profile-env.sh
. "${STEALTHVM_ROOT}/lib/profile-env.sh"

MODULE_NAME="32-hv-nested"
MODULE_TAG="[hv-nested]"
log()   { printf '%s %s %s\n'       "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*"; }
warn()  { printf '%s %s WARN  %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*" >&2; }
die_m() { printf '%s %s FATAL %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*" >&2; exit "${2:-1}"; }
have() { local _c; for _c in "$@"; do command -v "$_c" >/dev/null 2>&1 || return 1; done; }

: "${STEALTHVM_PREFIX:=/opt/stealthvm}"
: "${STEALTHVM_RUN_DIR:=/var/lib/stealthvm/run}"
: "${ENV_FILE:=${STEALTHVM_PREFIX}/hv-nested-env}"
: "${STEALTHVM_HV_NESTED_ENABLE:=1}"
: "${STEALTHVM_HV_NESTED_UNINSTALL:=0}"

# Default EVERYTHING OFF -- operator opts in via conf file.
: "${STEALTHVM_HV_FASTPATH_XMM:=0}"
: "${STEALTHVM_HV_EVMCS_TRACE:=0}"
: "${STEALTHVM_HV_DIRECTHYPERCALL:=0}"
: "${STEALTHVM_HV_ENLIGHTEN_VMENTRY_MODE:=0}"
: "${STEALTHVM_HV_AMD_NESTED_TLB:=0}"

SUMMARY_FILE="${STEALTHVM_RUN_DIR}/${MODULE_NAME}.summary"

# R12.1 B9-N4 renames (drop 'stealthvm' from userspace-visible paths).
UNIT_DST="/etc/systemd/system/kvm-hv-nested.service"
APPLY_DST="/usr/local/sbin/kvm-hv-nested-apply"
DEFAULT_ENVFILE="/etc/default/kvm-hv-nested"

SYSFS_BASE="/sys/module/kvm/parameters"

# R12.1 B9-N1 renamed sysfs param names (dropped 'stealthvm_').
SYSFS_PARAM_NAMES=(
    hv_fastpath_xmm
    hv_evmcs_trace
    hv_directhypercall
    hv_enlighten_vmentry_mode
    hv_amd_nested_tlb
)

# AR-48: install manifest. Uninstall removes only files THIS module recorded
# creating (plus the fixed set of module-owned legacy paths), never an admin
# file the module does not own. DEFAULT_ENVFILE (/etc/default/kvm-hv-nested) is
# deliberately NOT in the owned set: the install path never writes it, so it is
# operator/admin content and must survive uninstall.
MANIFEST="${STEALTHVM_PREFIX}/.hv-nested.manifest"
hvn_manifest_reset() {
    install -d -m 0755 "${STEALTHVM_PREFIX}"
    : > "${MANIFEST}"; chmod 0600 "${MANIFEST}"
}
hvn_manifest_add() { printf '%s\n' "$1" >> "${MANIFEST}"; }

mkdir -p "${STEALTHVM_RUN_DIR}"

hvn_validate_knobs() {
    # R12.1: D1d enlighten_vmentry mode 2 (force-slow) dropped, accept only 0/1.
    case "${STEALTHVM_HV_FASTPATH_XMM}" in
        0|1) ;; *) die_m "STEALTHVM_HV_FASTPATH_XMM must be 0 or 1" ;;
    esac
    case "${STEALTHVM_HV_EVMCS_TRACE}" in
        0|1|2) ;; *) die_m "STEALTHVM_HV_EVMCS_TRACE must be 0, 1 or 2" ;;
    esac
    case "${STEALTHVM_HV_DIRECTHYPERCALL}" in
        0|1|2) ;; *) die_m "STEALTHVM_HV_DIRECTHYPERCALL must be 0, 1 or 2" ;;
    esac
    case "${STEALTHVM_HV_ENLIGHTEN_VMENTRY_MODE}" in
        0|1) ;; *) die_m "STEALTHVM_HV_ENLIGHTEN_VMENTRY_MODE must be 0 or 1 (R12.1 dropped mode 2)" ;;
    esac
    case "${STEALTHVM_HV_AMD_NESTED_TLB}" in
        0|1) ;; *) die_m "STEALTHVM_HV_AMD_NESTED_TLB must be 0 or 1" ;;
    esac
}

hvn_uninstall() {
    log "uninstall: clearing sysfs + removing module-owned files"
    local p v removed=0 missing=0 failed=0 f unit units="${UNIT_DST%/*}"
    # 1) Clear sysfs params back to 0 (report each). A param that exists but
    #    cannot be written keeps its value, so that is a failure too.
    for p in "${SYSFS_PARAM_NAMES[@]}"; do
        v="${SYSFS_BASE}/${p}"
        [[ -e "${v}" ]] || continue
        if echo 0 2>/dev/null > "${v}"; then log "  cleared ${p}=0"
        else warn "  could not clear ${p}"; failed=$((failed+1)); fi
    done
    # 2) Disable the systemd units we own (current + legacy names). systemctl
    #    reports an error for a unit that does not exist, so ask only for one
    #    that is installed or still enabled.
    for unit in kvm-hv-nested.service stealthvm-hv-nested.service; do
        [[ -e "${units}/${unit}" || -L "${units}/${unit}" || -L "${units}/multi-user.target.wants/${unit}" ]] || continue
        if systemctl disable --now "${unit}" >/dev/null; then log "  disabled ${unit}"
        else warn "  could not disable ${unit}"; failed=$((failed+1)); fi
    done
    # 3) AR-48: remove ONLY module-owned files -- the install manifest entries
    # (this install) plus the fixed set of paths this module (current and
    # pre-R12.1) is known to create. The admin default file /etc/default/* is
    # NOT in this set: the module never writes it, so deleting it would destroy
    # operator content it never owned.
    local -a owned=()
    if [[ -r "${MANIFEST}" ]]; then
        while IFS= read -r f; do [[ -n "$f" ]] && owned+=("$f"); done < "${MANIFEST}"
    fi
    owned+=("${ENV_FILE}" "${APPLY_DST}" "${UNIT_DST}" "${SUMMARY_FILE}"
            "/etc/systemd/system/stealthvm-hv-nested.service"
            "/usr/local/sbin/stealthvm-hv-nested-apply")
    local -a uniq=(); declare -A seen=()
    for f in "${owned[@]}"; do [[ -n "${seen[$f]:-}" ]] && continue; seen[$f]=1; uniq+=("$f"); done
    for f in "${uniq[@]}"; do
        if [[ -e "$f" || -L "$f" ]]; then
            if rm -f "$f"; then log "  removed ${f}"; removed=$((removed+1))
            else warn "  FAILED to remove ${f}"; failed=$((failed+1)); fi
        else
            missing=$((missing+1))
        fi
    done
    if have systemctl && ! systemctl daemon-reload; then
        warn "  systemctl daemon-reload failed; systemd may still know the removed units"; failed=$((failed+1))
    fi
    # The list of owned files goes last, and only when nothing is left to retry.
    if (( failed == 0 )) && ! rm -f "${MANIFEST}"; then
        warn "  FAILED to remove ${MANIFEST}"; failed=$((failed+1))
    fi
    # AR-48: explicit, verified removal result (reported even on the disabled
    # path -- main() runs hvn_uninstall before the enable gate). A residual
    # file the module owns is a hard failure, not a silent "complete".
    log "uninstall result: removed=${removed} already-absent=${missing} failed=${failed}"
    (( failed == 0 )) || die_m "uninstall incomplete: ${failed} step(s) failed (see the warnings above); run it again after fixing them"
}

hvn_preflight() {
    [[ "${STEALTHVM_HV_NESTED_ENABLE}" == "1" ]] || { log "disabled"; exit 0; }
    [[ ${EUID:-$(id -u)} -eq 0 ]] || die_m "must run as root"
    have install mktemp systemctl || die_m "need install/mktemp/systemctl"
    stealthvm_unit_path_ok "${ENV_FILE}" || die_m "bad ENV_FILE"
    hvn_validate_knobs

    if [[ -d "${SYSFS_BASE}" ]]; then
        if ! [[ -e "${SYSFS_BASE}/hv_fastpath_xmm" ]]; then
            warn "CONFIG_KVM_HYPERV_STEALTH appears to be =n (no hv_fastpath_xmm sysfs); env+unit still staged for next boot"
        fi
    fi

    # M4: source the GENERATED profile-env file so the vendor_rewrite gate sees
    # STEALTHVM_PROFILE_NAME / STEALTHVM_VENDOR_REWRITE (written by
    # modules/00-profile-env.sh). lib/profile-env.sh (sourced at the top) only
    # provides the gate FUNCTION; the scalars it reads come from this file. The
    # pre-fix module defined PROFILE_ENV_FILE but never sourced it, so the gate
    # always saw the scalars unset and silently clamped the AMD nested-TLB knob
    # to 0 even on a valid AMD persona.
    if [[ "${STEALTHVM_HV_AMD_NESTED_TLB}" == "1" ]]; then
        stealthvm_profile_env_resolve || die_m "cannot tell which profile-env to read"
        if [[ -r "${PROFILE_ENV_FILE}" ]]; then
            # shellcheck disable=SC1090
            source "${PROFILE_ENV_FILE}"
            log "sourced ${PROFILE_ENV_FILE} for vendor_rewrite gate (profile=${STEALTHVM_PROFILE_NAME:-<unset>})"
        else
            warn "${PROFILE_ENV_FILE} missing; run modules/00-profile-env.sh first — AMD nested-TLB gate will treat vendor_rewrite as closed"
        fi
        if ! stealthvm_require_vendor_rewrite_active "${MODULE_NAME}"; then
            warn "STEALTHVM_HV_AMD_NESTED_TLB=1 but vendor_rewrite gate closed; clamping to 0"
            STEALTHVM_HV_AMD_NESTED_TLB=0
        fi
    fi
}

hvn_write_env() {
    install -d -m 0755 -o root -g root "$(dirname "${ENV_FILE}")"
    local tmp
    tmp=$(mktemp "${ENV_FILE}.XXXXXX")
    chmod 0600 "${tmp}"; chown root:root "${tmp}" 2>/dev/null || true
    cat > "${tmp}" <<EOF
# Generated by modules/32-hv-nested.sh @ $(date -u +%Y-%m-%dT%H:%M:%SZ)
# R12.1 D1 Hyper-V nested enlightenment module-param values.
# All knobs default OFF; set per conf/stealthvm.conf.d/32-hv-nested.conf.
STEALTHVM_HV_FASTPATH_XMM=${STEALTHVM_HV_FASTPATH_XMM}
STEALTHVM_HV_EVMCS_TRACE=${STEALTHVM_HV_EVMCS_TRACE}
STEALTHVM_HV_DIRECTHYPERCALL=${STEALTHVM_HV_DIRECTHYPERCALL}
STEALTHVM_HV_ENLIGHTEN_VMENTRY_MODE=${STEALTHVM_HV_ENLIGHTEN_VMENTRY_MODE}
STEALTHVM_HV_AMD_NESTED_TLB=${STEALTHVM_HV_AMD_NESTED_TLB}
EOF
    install -m 0600 -o root -g root "${tmp}" "${ENV_FILE}"
    rm -f "${tmp}"
    # AR-48: start a fresh install manifest and record this file as owned.
    hvn_manifest_reset
    hvn_manifest_add "${ENV_FILE}"
    log "wrote ${ENV_FILE} (0600 root:root)"
}

hvn_install_systemd() {
    # @ENV_FILE@ becomes the path the unit below checks.
    sed "s|@ENV_FILE@|${ENV_FILE}|" > "${APPLY_DST}" <<'EOT'
#!/usr/bin/env bash
# /usr/local/sbin/kvm-hv-nested-apply -- R12.1 D1 sysfs writer.
set -Eeuo pipefail
ENV_FILE="${ENV_FILE:-@ENV_FILE@}"
[[ -r "${ENV_FILE}" ]] || { echo "[kvm-hv-nested-apply] FATAL cannot read ${ENV_FILE}" >&2; exit 1; }
chmod 0600 "${ENV_FILE}" 2>/dev/null || true
chown root:root "${ENV_FILE}" 2>/dev/null || true
# shellcheck disable=SC1090
source "${ENV_FILE}"
: "${STEALTHVM_HV_FASTPATH_XMM:?}"
: "${STEALTHVM_HV_EVMCS_TRACE:?}"
: "${STEALTHVM_HV_DIRECTHYPERCALL:?}"
: "${STEALTHVM_HV_ENLIGHTEN_VMENTRY_MODE:?}"
: "${STEALTHVM_HV_AMD_NESTED_TLB:?}"
[[ -d /sys/module/kvm ]] || modprobe kvm || true
SYSFS=/sys/module/kvm/parameters
push() {
    local n="$1" v="$2"
    if [[ -w "${SYSFS}/${n}" ]]; then
        printf '%s' "${v}" > "${SYSFS}/${n}" || true
    else
        echo "[kvm-hv-nested-apply] WARN  ${SYSFS}/${n} not writable (CONFIG_KVM_HYPERV_STEALTH=n?)" >&2
    fi
}
push hv_fastpath_xmm            "${STEALTHVM_HV_FASTPATH_XMM}"
push hv_evmcs_trace             "${STEALTHVM_HV_EVMCS_TRACE}"
push hv_directhypercall         "${STEALTHVM_HV_DIRECTHYPERCALL}"
push hv_enlighten_vmentry_mode  "${STEALTHVM_HV_ENLIGHTEN_VMENTRY_MODE}"
push hv_amd_nested_tlb          "${STEALTHVM_HV_AMD_NESTED_TLB}"
unset STEALTHVM_HV_FASTPATH_XMM STEALTHVM_HV_EVMCS_TRACE \
      STEALTHVM_HV_DIRECTHYPERCALL STEALTHVM_HV_ENLIGHTEN_VMENTRY_MODE \
      STEALTHVM_HV_AMD_NESTED_TLB
exit 0
EOT
    chmod 0750 "${APPLY_DST}"; chown root:root "${APPLY_DST}"

    cat > "${UNIT_DST}" <<EOT
[Unit]
Description=KVM Hyper-V nested enlightenment module params (R12.1 D1)
DefaultDependencies=no
After=systemd-modules-load.service local-fs.target
Before=libvirtd.service
ConditionPathExists=${ENV_FILE}

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${APPLY_DST}
ProtectSystem=strict
# M4: leading '-' makes the path OPTIONAL. kvm.ko may not be loaded when this
# oneshot runs (the ExecStart apply script itself does `modprobe kvm`), so a
# non-'-' ReadWritePaths on an absent /sys/module/kvm/parameters would fail the
# mount-namespace setup and the service would never reach its own modprobe.
ReadWritePaths=-/sys/module/kvm/parameters
ReadOnlyPaths=${ENV_FILE}
NoNewPrivileges=yes
LockPersonality=yes
MemoryDenyWriteExecute=yes
CapabilityBoundingSet=CAP_SYS_MODULE
UMask=0077

[Install]
WantedBy=multi-user.target
EOT
    systemctl daemon-reload
    systemctl enable kvm-hv-nested.service >/dev/null 2>&1 || warn "enable failed"
    # AR-48: record the two files this step installs as module-owned.
    hvn_manifest_add "${APPLY_DST}"
    hvn_manifest_add "${UNIT_DST}"
    log "installed ${UNIT_DST}"
}

hvn_push_sysfs() {
    [[ -d "${SYSFS_BASE}" ]] || { log "kvm sysfs absent (patch not loaded); skipping live push"; return 0; }
    "${APPLY_DST}" || warn "apply script failed (patch may not be loaded)"
}

hvn_summary() {
    {
        printf 'module: %s\n'                            "${MODULE_NAME}"
        printf 'timestamp: %s\n'                         "$(date -Iseconds)"
        printf 'STEALTHVM_HV_FASTPATH_XMM=%s\n'           "${STEALTHVM_HV_FASTPATH_XMM}"
        printf 'STEALTHVM_HV_EVMCS_TRACE=%s\n'            "${STEALTHVM_HV_EVMCS_TRACE}"
        printf 'STEALTHVM_HV_DIRECTHYPERCALL=%s\n'        "${STEALTHVM_HV_DIRECTHYPERCALL}"
        printf 'STEALTHVM_HV_ENLIGHTEN_VMENTRY_MODE=%s\n' "${STEALTHVM_HV_ENLIGHTEN_VMENTRY_MODE}"
        printf 'STEALTHVM_HV_AMD_NESTED_TLB=%s\n'         "${STEALTHVM_HV_AMD_NESTED_TLB}"
        printf 'env_file=%s\n'                           "${ENV_FILE}"
        printf 'systemd_unit=%s\n'                       "${UNIT_DST}"
        printf 'apply_script=%s\n'                       "${APPLY_DST}"
        printf 'sysfs_names=%s\n'                        "${SYSFS_PARAM_NAMES[*]}"
    } > "${SUMMARY_FILE}"
    chmod 0600 "${SUMMARY_FILE}"
    log "summary at ${SUMMARY_FILE}"
}

main() {
    log "begin (R12.1 rename-compliant)"
    if [[ "${STEALTHVM_HV_NESTED_UNINSTALL}" == "1" ]]; then
        hvn_uninstall
        exit 0
    fi
    hvn_preflight
    hvn_write_env
    hvn_install_systemd
    hvn_push_sysfs
    hvn_summary
    log "done"
}

main "$@"
