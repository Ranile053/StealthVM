#!/usr/bin/env bash
# modules/25-perf-msrs-gp.sh -- StealthVM R9.1 D2
#
# Enables the pre-dispatch #GP gate installed by
# patches/kvm/perf-msrs-gp-shaping.patch. Back-compat: if this module
# is not run (or stealthvm_perf_msr_gp_shaping is unset), R5.1's
# silent-drop path in pmu-lbr.patch remains authoritative.
#
# F-09 OWNERSHIP (0x345/0xCE/0x1AD): module 15's stealthvm_lock_perf_msrs OWNS
# the guest write-lock + value-shaped RDMSR of these three MSRs; this #GP gate
# owns only the module-25-exclusive set (0x38D/0x38E/0x38F/0x1A0/0x3A/0x8B/
# 0x199). The sets are annotated in /opt/stealthvm/perf-msrs-env
# (STEALTHVM_PERF_MSR_GP_MSRS_{M15_LOCKED,EXCLUSIVE}) and cross-checked in
# pg_verify_all so the two mechanisms compose without a double owner.
#
# AUDIT HARDENING (R9.1 reshape fix)
# ----------------------------------
# The R9 draft of this module unconditionally wrote
#   options kvm stealthvm_perf_msr_gp_shaping=1 ignore_msrs=0
# into /etc/modprobe.d/kvm-stealthvm-r9.conf. Because the kernel-side
# patch default is 0, an audit of /etc/modprobe.d/ would see the toggle
# flipped to 1 - a direct fingerprint for the StealthVM shaping stack.
# The corrected module:
#
#   (a) prefers a runtime sysfs write to
#         /sys/module/kvm/parameters/stealthvm_perf_msr_gp_shaping
#       driven from a 0600 state file by a systemd oneshot. Primary
#       enablement path; leaves /etc/modprobe.d/ clean.
#
#   (b) only writes /etc/modprobe.d/kvm-stealthvm-r9.conf when the
#       operator explicitly opts in (STEALTHVM_PERF_MSR_GP_SHAPING=1).
#       A stale file from an older install is actively REMOVED on
#       every run when not opted in.
#
#   (c) mirrors the stealthvm-rdtsc-shape.service pattern (0600 state
#       file + atomic oneshot sysfs push + live push from the module).

set -Eeuo pipefail

STEALTHVM_ROOT="${STEALTHVM_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
# shellcheck source=../lib/common.sh
. "${STEALTHVM_ROOT}/lib/common.sh"

MODULE_NAME="25-perf-msrs-gp"
MODULE_TAG="[perf-gp]"
log()   { printf '%s %s %s\n'       "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*"; }
warn()  { printf '%s %s WARN  %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*" >&2; }
die_m() { printf '%s %s FATAL %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*" >&2; exit "${2:-1}"; }
have() { local _c; for _c in "$@"; do command -v "$_c" >/dev/null 2>&1 || return 1; done; }

: "${STEALTHVM_PREFIX:=/opt/stealthvm}"
: "${STEALTHVM_RUN_DIR:=/var/lib/stealthvm/run}"
: "${STEALTHVM_PERF_MSR_GP_ENABLE:=1}"
: "${STEALTHVM_PERF_MSR_GP_VALUE:=1}"
: "${STEALTHVM_PERF_MSR_GP_SHAPING:=0}"
: "${STEALTHVM_PERF_MSR_GP_RELOAD:=0}"

MODPROBE_CONF="/etc/modprobe.d/kvm-stealthvm-r9.conf"
ENV_FILE="${STEALTHVM_PREFIX}/perf-msrs-env"
SYSFS_BASE="/sys/module/kvm/parameters"
SYSFS_PARAM="${SYSFS_BASE}/stealthvm_perf_msr_gp_shaping"
APPLY_DST="/usr/local/sbin/stealthvm-perf-msrs-gp-apply"
UNIT_DST="/etc/systemd/system/stealthvm-perf-msrs-gp.service"
SUMMARY_FILE="${STEALTHVM_RUN_DIR}/${MODULE_NAME}.summary"

mkdir -p "${STEALTHVM_RUN_DIR}"

pg_preflight() {
    [[ "${STEALTHVM_PERF_MSR_GP_ENABLE}" == "1" ]] || { log "disabled"; exit 0; }
    [[ ${EUID:-$(id -u)} -eq 0 ]] || die_m "must run as root"
    have install mktemp systemctl modprobe \
        || die_m "need install/mktemp/systemctl/modprobe"
    stealthvm_unit_path_ok "${ENV_FILE}" || die_m "bad STEALTHVM_PREFIX"
    case "${STEALTHVM_PERF_MSR_GP_VALUE}" in
        0|1) ;;
        *)   die_m "STEALTHVM_PERF_MSR_GP_VALUE must be 0 or 1" ;;
    esac
    case "${STEALTHVM_PERF_MSR_GP_SHAPING}" in
        0|1) ;;
        *)   die_m "STEALTHVM_PERF_MSR_GP_SHAPING must be 0 or 1 (modprobe.d opt-in)" ;;
    esac
    case "${STEALTHVM_PERF_MSR_GP_RELOAD}" in
        0|1) ;;
        *)   die_m "STEALTHVM_PERF_MSR_GP_RELOAD must be 0 or 1" ;;
    esac
}

pg_assert_no_running_vms() {
    # AR-41: a FAILED or unavailable guest-list query must NOT be read as "zero
    # VMs running". Previously `virsh ... 2>/dev/null | grep -cv '^$' || true`
    # collapsed a virsh error (and virsh-absent) to vms=0, so the caller then
    # unloaded/reloaded kvm while guests might be live. Treat any unknown host
    # state as unsafe: never reload on it, and refuse loudly if a live reload
    # was explicitly requested.
    if ! have virsh; then
        if [[ "${STEALTHVM_PERF_MSR_GP_RELOAD}" == "1" ]]; then
            die_m "virsh 없음 — 실행 중 VM 유무를 확인할 수 없어 live kvm reload(RELOAD=1)를 거부합니다."
        fi
        warn "virsh 없음 — VM 상태 확인 불가, live reload 생략"
        return 1
    fi
    local out rc=0 vms
    out=$(virsh list --name --state-running 2>/dev/null) || rc=$?
    if (( rc != 0 )); then
        if [[ "${STEALTHVM_PERF_MSR_GP_RELOAD}" == "1" ]]; then
            die_m "게스트 목록 조회 실패(virsh rc=${rc}) — 상태 불명으로 live kvm reload 를 거부합니다(무변경)."
        fi
        warn "게스트 목록 조회 실패(virsh rc=${rc}) — 상태 불명, live reload 생략"
        return 1
    fi
    vms=$(printf '%s\n' "${out}" | grep -cv '^$' || true)
    if (( vms > 0 )); then
        case "${STEALTHVM_PERF_MSR_GP_RELOAD}" in
            0) warn "${vms} VM(s) running; skipping live kvm reload (sysfs push still applied)" ;;
            1) die_m "${vms} VM(s) running; stop them before STEALTHVM_PERF_MSR_GP_RELOAD=1" ;;
        esac
        return 1
    fi
    return 0
}

pg_write_env() {
    local tmp
    install -d -m 0755 -o root -g root "$(dirname "${ENV_FILE}")"
    tmp=$(mktemp "${ENV_FILE}.XXXXXX")
    chmod 0600 "${tmp}"; chown root:root "${tmp}" 2>/dev/null || true
    cat > "${tmp}" <<EOF
# Generated by modules/25-perf-msrs-gp.sh @ $(date -u +%Y-%m-%dT%H:%M:%SZ)
# SECRECY: audit-sensitive; root-only (0600). Do not relax mode.
# Consumed by stealthvm-perf-msrs-gp.service to push the shaping toggle
# into /sys/module/kvm/parameters/stealthvm_perf_msr_gp_shaping at boot.
# No value ever reaches /etc/modprobe.d/ unless the operator explicitly
# opts in via STEALTHVM_PERF_MSR_GP_SHAPING=1.
STEALTHVM_PERF_MSR_GP_VALUE=${STEALTHVM_PERF_MSR_GP_VALUE}
STEALTHVM_PERF_MSR_GP_VERSION=r9.1-d2
STEALTHVM_PERF_MSR_GP_MSRS=0x345,0xCE,0x1AD,0x38D,0x38E,0x38F,0x1A0,0x3A,0x8B,0x199
# F-09 ownership split with module 15 (stealthvm_lock_perf_msrs):
#   _M15_LOCKED  -- ALSO guest-write-locked by module 15 (BIOS-lock emulation).
#                   module 15 OWNS their WRITE semantics + value-shaped RDMSR;
#                   this #GP gate must NOT #GP reads of these three.
#   _EXCLUSIVE   -- owned solely by this gate's #GP (GP_MSRS minus _M15_LOCKED).
#   The two mechanisms compose; no MSR has two conflicting owners.
STEALTHVM_PERF_MSR_GP_MSRS_M15_LOCKED=0x345,0xCE,0x1AD
STEALTHVM_PERF_MSR_GP_MSRS_EXCLUSIVE=0x38D,0x38E,0x38F,0x1A0,0x3A,0x8B,0x199
STEALTHVM_PERF_MSR_GP_BACKCOMPAT=r5.1-silent-drop-when-param-off
EOF
    install -m 0600 -o root -g root "${tmp}" "${ENV_FILE}"
    rm -f "${tmp}"
    log "wrote ${ENV_FILE} (0600 root:root)"
}

pg_install_systemd_oneshot() {
    local tmp
    tmp=$(mktemp "${APPLY_DST}.XXXXXX")
    # @ENV_FILE@ becomes the path the unit below checks.
    sed "s|@ENV_FILE@|${ENV_FILE}|" > "${tmp}" <<'EOT'
#!/usr/bin/env bash
# StealthVM R9.1 D2 perf-MSRs #GP shaping apply helper.
set -Eeuo pipefail
ENV_FILE="${PERF_MSRS_ENV_FILE:-@ENV_FILE@}"
SYSFS_PARAM="/sys/module/kvm/parameters/stealthvm_perf_msr_gp_shaping"

[[ -r "${ENV_FILE}" ]] || {
    echo "[perf-gp-apply] FATAL cannot read ${ENV_FILE}" >&2
    exit 1
}
chmod 0600 "${ENV_FILE}" 2>/dev/null || true
chown root:root "${ENV_FILE}" 2>/dev/null || true

# shellcheck disable=SC1090
source "${ENV_FILE}"
: "${STEALTHVM_PERF_MSR_GP_VALUE:?}"

if [[ ! -d /sys/module/kvm ]]; then
    modprobe kvm 2>/dev/null || true
fi

if [[ -w "${SYSFS_PARAM}" ]]; then
    printf '%s' "${STEALTHVM_PERF_MSR_GP_VALUE}" > "${SYSFS_PARAM}"
else
    echo "[perf-gp-apply] WARN ${SYSFS_PARAM} absent/unwritable" >&2
fi

unset STEALTHVM_PERF_MSR_GP_VALUE STEALTHVM_PERF_MSR_GP_VERSION \
      STEALTHVM_PERF_MSR_GP_MSRS STEALTHVM_PERF_MSR_GP_MSRS_M15_LOCKED \
      STEALTHVM_PERF_MSR_GP_MSRS_EXCLUSIVE STEALTHVM_PERF_MSR_GP_BACKCOMPAT
exit 0
EOT
    install -m 0750 -o root -g root "${tmp}" "${APPLY_DST}"
    rm -f "${tmp}"

    cat > "${UNIT_DST}" <<EOT
[Unit]
Description=StealthVM R9.1 D2 - perf-MSR #GP shaping apply
DefaultDependencies=no
After=systemd-modules-load.service local-fs.target stealthvm-rdtsc-shape.service
Before=libvirtd.service stealthvm-fastpath-nested.service
ConditionPathExists=${ENV_FILE}

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${APPLY_DST}
ProtectSystem=strict
ReadWritePaths=/sys/module/kvm/parameters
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
    systemctl enable stealthvm-perf-msrs-gp.service >/dev/null 2>&1 \
        || warn "enable failed"
    log "installed ${UNIT_DST}"
}

pg_handle_modprobe_opt_in() {
    if [[ "${STEALTHVM_PERF_MSR_GP_SHAPING}" == "1" ]]; then
        local tmp
        install -d -m 0755 -o root -g root "$(dirname "${MODPROBE_CONF}")"
        tmp=$(mktemp "${MODPROBE_CONF}.XXXXXX")
        cat > "${tmp}" <<'EOF'
# StealthVM R9.1 D2: perf-MSRs #GP shaping (OPERATOR OPT-IN ONLY).
# Auto-generated by modules/25-perf-msrs-gp.sh when the deployment
# requires persistent modprobe-time binding (e.g. initramfs-time
# enablement). Default deployments do NOT create this file; the sysfs
# push via stealthvm-perf-msrs-gp.service handles the enablement with
# zero /etc/modprobe.d/ footprint.
options kvm stealthvm_perf_msr_gp_shaping=1 ignore_msrs=0
EOF
        chmod 0644 "${tmp}"
        chown root:root "${tmp}" 2>/dev/null || true
        mv -f "${tmp}" "${MODPROBE_CONF}"
        log "wrote ${MODPROBE_CONF} (operator opt-in)"
    else
        # Actively scrub any stale file from an older install so
        # /etc/modprobe.d/ stays clean under audit.
        if [[ -e "${MODPROBE_CONF}" ]]; then
            rm -f "${MODPROBE_CONF}"
            log "removed stale ${MODPROBE_CONF} (opt-in disabled)"
        fi
    fi
}

pg_reload_kvm() {
    [[ "${STEALTHVM_PERF_MSR_GP_SHAPING}" == "1" ]] || return 0
    [[ "${STEALTHVM_PERF_MSR_GP_RELOAD}" == "1" ]] || { log "reload skipped"; return 0; }
    local vendor=""
    if lsmod | awk '{print $1}' | grep -qx kvm_intel; then
        vendor=kvm_intel
    elif lsmod | awk '{print $1}' | grep -qx kvm_amd; then
        vendor=kvm_amd
    fi
    [[ -n "${vendor}" ]] && modprobe -r "${vendor}" 2>/dev/null || true
    modprobe -r kvm 2>/dev/null || true
    modprobe kvm
    [[ -n "${vendor}" ]] && modprobe "${vendor}"
}

pg_live_sysfs_push() {
    if [[ -w "${SYSFS_PARAM}" ]]; then
        printf '%s' "${STEALTHVM_PERF_MSR_GP_VALUE}" > "${SYSFS_PARAM}" \
            && log "live sysfs push ok (${STEALTHVM_PERF_MSR_GP_VALUE})"
    else
        warn "${SYSFS_PARAM} absent (patched kvm.ko not loaded? verify at next boot)"
    fi
}

pg_verify_all() {
    local actual
    if [[ -r "${SYSFS_PARAM}" ]]; then
        actual=$(cat "${SYSFS_PARAM}" 2>/dev/null || true)
        local want="N"
        [[ "${STEALTHVM_PERF_MSR_GP_VALUE}" == "1" ]] && want="Y"
        [[ "${actual}" == "${want}" ]] \
            || warn "${SYSFS_PARAM}=${actual}, expected ${want}"
    fi
    # F-09: the #GP gate (this module) and module 15's write-lock co-govern
    # 0x345/0xCE/0x1AD. module 15 OWNS the write-lock + value-shaped RDMSR of
    # those three; this gate only adds #GP for the module-25-exclusive set.
    # Confirm module 15's lock param is present so the ownership split holds;
    # if it is missing the split is unverified (never silently assumed OK).
    if [[ -r "${SYSFS_BASE}/stealthvm_lock_perf_msrs" ]]; then
        log "F-09: module 15 stealthvm_lock_perf_msrs present; write-lock owns 0x345/0xCE/0x1AD, this #GP gate owns 0x38D/0x38E/0x38F/0x1A0/0x3A/0x8B/0x199"
    else
        warn "R5.1 lock-perf-msrs param missing: module 15 write-lock for 0x345/0xCE/0x1AD not active (F-09 ownership split unverified)"
    fi
}

pg_summary() {
    {
        printf 'module: %s\n' "${MODULE_NAME}"
        printf 'timestamp: %s\n' "$(date -Iseconds)"
        printf 'env=%s\n' "${ENV_FILE}"
        printf 'unit=%s\n' "${UNIT_DST}"
        printf 'apply=%s\n' "${APPLY_DST}"
        printf 'modprobe_opt_in=%s\n' "${STEALTHVM_PERF_MSR_GP_SHAPING}"
        printf 'reload=%s\n' "${STEALTHVM_PERF_MSR_GP_RELOAD}"
        printf 'value=%s\n' "${STEALTHVM_PERF_MSR_GP_VALUE}"
    } > "${SUMMARY_FILE}"
    chmod 0600 "${SUMMARY_FILE}"
}

main() {
    log "begin"
    pg_preflight
    pg_write_env
    pg_install_systemd_oneshot
    pg_handle_modprobe_opt_in
    if pg_assert_no_running_vms; then
        pg_reload_kvm || warn "kvm reload failed"
    fi
    pg_live_sysfs_push
    pg_verify_all
    pg_summary
    log "done"
}

main "$@"