#!/usr/bin/env bash
# modules/28-sidechan-msrs.sh -- StealthVM R9.1 D4
#
# Enables patches/kvm/sidechan-msrs.patch (IA32_ARCH_CAPABILITIES +
# IA32_TSX_CTRL profile-stable shaping). The patch is a strict NO-OP
# when stealthvm_sidechan_msrs_enable=0, so this module primarily:
#   - reads STEALTHVM_PROFILE_* from /opt/stealthvm/profile-env (0600),
#     the single source of truth written by modules/11-cpuid-hardening,
#   - writes /opt/stealthvm/sidechan-env (0600),
#   - installs stealthvm-sidechan-msrs.service (systemd oneshot) that
#     pushes stealthvm_sidechan_msrs_{enable,profile} to sysfs at boot
#     with zero /etc/modprobe.d/ footprint (R9.1 audit hardening),
#   - optionally applies the patch when KVM_PATCH=true.
#
# Profile MUST match the CPUID persona AND the nested-VMX profile picked
# by modules/24 - all three MUST read the same STEALTHVM_PROFILE_NAME.

set -Eeuo pipefail

STEALTHVM_ROOT="${STEALTHVM_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
# shellcheck source=../lib/common.sh
. "${STEALTHVM_ROOT}/lib/common.sh"

MODULE_NAME="28-sidechan-msrs"
MODULE_TAG="[sidechan]"
log()   { printf '%s %s %s\n'       "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*"; }
warn()  { printf '%s %s WARN  %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*" >&2; }
die_m() { printf '%s %s FATAL %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*" >&2; exit "${2:-1}"; }
have() { local _c; for _c in "$@"; do command -v "$_c" >/dev/null 2>&1 || return 1; done; }

: "${STEALTHVM_PREFIX:=/opt/stealthvm}"
: "${STEALTHVM_RUN_DIR:=/var/lib/stealthvm/run}"
: "${STEALTHVM_SIDECHAN_ENABLE:=1}"
: "${PROFILE_ENV_FILE:=${STEALTHVM_PREFIX}/profile-env}"
: "${KVM_PATCH:=false}"
: "${KVM_SRC_DIR:=/usr/src/linux-stealthvm}"
# R10 D2 write-shadow (tsx-ctrl-write-shadow.patch): 0=R9 D4 static corpus,
# 1=per-vCPU write-shadow. The shadow's reset seed (kvm.ko param
# stealthvm_profile_tsx_ctrl) MUST equal the effective TSX_CTRL; leave
# STEALTHVM_TSX_CTRL_RESET_VALUE empty to derive it from the profile (so the
# two MSR code paths cannot disagree -- see sc_resolve_tsx).
: "${STEALTHVM_SIDECHAN_TSX_CTRL_SHAPE:=0}"
: "${STEALTHVM_TSX_CTRL_RESET_VALUE:=}"

ENV_FILE="${STEALTHVM_PREFIX}/sidechan-env"
APPLY_DST="/usr/local/sbin/stealthvm-sidechan-msrs-apply"
UNIT_DST="/etc/systemd/system/stealthvm-sidechan-msrs.service"
# F-08: write-shadow (SHAPE=1) reset seed is a 0444 LOAD-TIME kvm param, so it
# must be wired at modprobe time (never via sysfs). This dedicated drop-in holds
# ONLY stealthvm_profile_tsx_ctrl and is written only when SHAPE=1 (scrubbed
# otherwise), keeping the default static-corpus path at zero modprobe footprint.
SHADOW_MODPROBE_CONF="/etc/modprobe.d/kvm-stealthvm-sidechan.conf"
# F-16: the side-channel reference corpus was renamed from the ambiguous
# profile-corpus.sh (collided by basename with templates/profile-corpus.sh, the
# real persona corpus module 15 sources) to sidechan-model-corpus.sh.
PROFILE_CORPUS="${STEALTHVM_ROOT}/templates/sidechan/sidechan-model-corpus.sh"
PROCBASED_CORPUS="${STEALTHVM_ROOT}/templates/sidechan/procbased-ctls2-corpus.sh"
SYSFS_BASE="/sys/module/kvm/parameters"
SUMMARY_FILE="${STEALTHVM_RUN_DIR}/${MODULE_NAME}.summary"
PATCH_DIR="${STEALTHVM_ROOT}/patches/kvm"
PATCH_FILE="sidechan-msrs.patch"

STEALTHVM_PROFILE_NAME=""
STEALTHVM_PROFILE_INT=0
STEALTHVM_PROFILE_ARCH_CAP=""
STEALTHVM_PROFILE_TSX_CTRL=""
# Derived by sc_resolve_tsx from the single effective value.
STEALTHVM_TSX_CTRL_EFFECTIVE=""
STEALTHVM_TSX_RTM_HLE_POLICY=""
STEALTHVM_TSX_HOST_STATE=""

mkdir -p "${STEALTHVM_RUN_DIR}"

# AR-70: a privileged path must verify a config file's PROVENANCE before it
# sources it -- not merely chmod it. The previous code chmod'd the file to 0600
# and sourced it, which neither changes ownership nor detects that an
# attacker-writable file (wrong owner, loose perms, symlink, or a
# group/world-writable parent directory) had already placed content there. We
# refuse such a file and tell the operator to regenerate it from the trusted
# producer (modules/00-profile-env.sh) instead of laundering it.
sc_assert_trusted_file() {
    local f="$1" dir owner mode downer dmode
    have stat || die_m "need 'stat' to validate ${f} provenance"
    [[ -L "${f}" ]] && die_m "refusing to source ${f}: it is a symlink (possible redirect); re-run modules/00-profile-env.sh"
    [[ -f "${f}" ]] || die_m "refusing to source ${f}: not a regular file"
    dir=$(cd "$(dirname "${f}")" 2>/dev/null && pwd -P) || die_m "cannot resolve parent directory of ${f}"
    owner=$(stat -c '%u' "${f}") || die_m "cannot stat ${f}"
    mode=$(stat -c '%a' "${f}")  || die_m "cannot stat ${f}"
    [[ "${owner}" == "0" ]] \
        || die_m "refusing to source ${f}: owner uid=${owner}, expected root(0); re-run modules/00-profile-env.sh"
    (( (8#${mode} & 022) == 0 )) \
        || die_m "refusing to source ${f}: mode ${mode} is group/world-writable; re-run modules/00-profile-env.sh"
    downer=$(stat -c '%u' "${dir}") || die_m "cannot stat ${dir}"
    dmode=$(stat -c '%a' "${dir}")  || die_m "cannot stat ${dir}"
    [[ "${downer}" == "0" ]] \
        || die_m "refusing to source ${f}: parent ${dir} is not root-owned (uid=${downer})"
    (( (8#${dmode} & 022) == 0 )) \
        || die_m "refusing to source ${f}: parent ${dir} is group/world-writable (${dmode})"
}

sc_load_profile_env() {
    if [[ ! -r "${PROFILE_ENV_FILE}" ]]; then
        # SV-002: the producer of profile-env is modules/00-profile-env.sh
        # (module 11 only writes the CPUID/TOPOEXT fragment). install.sh wires
        # module 00 ahead of this module in the option-j flow.
        die_m "profile env ${PROFILE_ENV_FILE} missing; run modules/00-profile-env.sh first"
    fi
    # AR-70: validate provenance BEFORE sourcing; reject anything suspicious.
    sc_assert_trusted_file "${PROFILE_ENV_FILE}"
    # Provenance verified (root-owned, not other-writable, safe parent); tighten
    # perms to 0600 for secrecy as defence in depth, then read it.
    chmod 0600 "${PROFILE_ENV_FILE}" 2>/dev/null || true
    # shellcheck disable=SC1090
    source "${PROFILE_ENV_FILE}"
    : "${STEALTHVM_PROFILE_NAME:?missing STEALTHVM_PROFILE_NAME}"
    : "${STEALTHVM_PROFILE_INT:?missing STEALTHVM_PROFILE_INT}"
    : "${STEALTHVM_PROFILE_ARCH_CAP:?missing STEALTHVM_PROFILE_ARCH_CAP}"
    : "${STEALTHVM_PROFILE_TSX_CTRL:?missing STEALTHVM_PROFILE_TSX_CTRL}"
    # F-04/D1: validate against the canonical lib/profile-env.sh table (sourced
    # via common.sh) instead of a hardcoded Intel-only whitelist that drifted
    # from it. off and AMD personas are an explicit no-op for Intel side-channel
    # MSR shaping -- not a bogus "name/int mismatch" die for a valid AMD pair
    # (e.g. genoa/5), which lib/profile-env.sh's encoder has supported since R14.
    if ! stealthvm_profile_validate "${STEALTHVM_PROFILE_NAME}" "${STEALTHVM_PROFILE_INT}"; then
        die_m "profile-env name/int mismatch: ${STEALTHVM_PROFILE_NAME}/${STEALTHVM_PROFILE_INT} (not a canonical lib/profile-env.sh pair)"
    fi
    if (( STEALTHVM_PROFILE_INT == 0 )); then
        log "profile=off; sidechan msr shaping is a no-op"; exit 0
    fi
    if (( STEALTHVM_PROFILE_INT >= 5 )); then
        log "profile=${STEALTHVM_PROFILE_NAME} (int=${STEALTHVM_PROFILE_INT}) is an AMD persona; Intel side-channel MSR shaping is a no-op; skipping"
        exit 0
    fi
    log "loaded profile=${STEALTHVM_PROFILE_NAME} (int=${STEALTHVM_PROFILE_INT})"
}

# sc_resolve_tsx -- single effective IA32_TSX_CTRL + coherent write-shadow reset.
#
# The effective value is STEALTHVM_PROFILE_TSX_CTRL (corpus-derived by
# templates/profile-corpus.sh profile_tsx_ctrl, written to profile-env by
# modules/00). It drives BOTH:
#   * the guest CPUID RTM/HLE policy (modules/06, via lib/tsx-policy.sh), and
#   * the KVM-visible RDMSR(0x122) value (R9 D4 sidechan constant AND the
#     R10 D2 per-vCPU write-shadow reset seed stealthvm_profile_tsx_ctrl).
#
# Contradiction fixed: tsx-ctrl-write-shadow.patch documents its reset seed as
# "Seeded from /opt/stealthvm/profile-env STEALTHVM_PROFILE_TSX_CTRL", but
# nothing wired it and stealthvm.conf.example defaulted
# STEALTHVM_TSX_CTRL_RESET_VALUE=0x0. On an SKX/CLX/ICX profile (effective 0x3)
# that made the write-shadow reset to 0x0 while the sidechan constant and the
# corpus say 0x3 -- the exact WRMSR/RDMSR divergence the write-shadow exists to
# remove. We derive the reset value from the effective value here (empty =>
# derive). An explicit operator override that disagrees is honored but loudly
# flagged. NOTE: the shadow params are 0444 (load-time only), so the reset
# value is recorded for module-load (modprobe) wiring, never pushed to sysfs.
sc_resolve_tsx() {
    STEALTHVM_TSX_CTRL_EFFECTIVE="${STEALTHVM_PROFILE_TSX_CTRL}"
    if [[ -z "${STEALTHVM_TSX_CTRL_RESET_VALUE:-}" ]]; then
        STEALTHVM_TSX_CTRL_RESET_VALUE="${STEALTHVM_TSX_CTRL_EFFECTIVE}"
        log "tsx: write-shadow reset value derived from profile = ${STEALTHVM_TSX_CTRL_RESET_VALUE}"
    elif declare -F stealthvm_tsx_ctrl_to_int >/dev/null 2>&1; then
        local a b
        a="$(stealthvm_tsx_ctrl_to_int "${STEALTHVM_TSX_CTRL_RESET_VALUE}" 2>/dev/null || echo NaN)"
        b="$(stealthvm_tsx_ctrl_to_int "${STEALTHVM_TSX_CTRL_EFFECTIVE}" 2>/dev/null || echo NaN)"
        if [[ "${a}" != "${b}" ]]; then
            warn "tsx: STEALTHVM_TSX_CTRL_RESET_VALUE=${STEALTHVM_TSX_CTRL_RESET_VALUE} disagrees with profile effective ${STEALTHVM_TSX_CTRL_EFFECTIVE}; this re-opens the WRMSR/RDMSR fingerprint the write-shadow closes (honoring the explicit operator value)"
        else
            log "tsx: write-shadow reset value ${STEALTHVM_TSX_CTRL_RESET_VALUE} agrees with profile effective"
        fi
    fi
    # Record the value-driven guest-CPUID policy + best-effort host TSX state.
    if declare -F stealthvm_tsx_rtm_hle_policy >/dev/null 2>&1; then
        STEALTHVM_TSX_RTM_HLE_POLICY="$(stealthvm_tsx_rtm_hle_policy "${STEALTHVM_TSX_CTRL_EFFECTIVE}" auto)" || STEALTHVM_TSX_RTM_HLE_POLICY="?"
    fi
    if declare -F stealthvm_tsx_host_state >/dev/null 2>&1; then
        STEALTHVM_TSX_HOST_STATE="$(stealthvm_tsx_host_state)" || STEALTHVM_TSX_HOST_STATE="unknown"
    fi
    # Host XBEGIN/XEND limitation diagnostic (non-fatal; warnings to stderr).
    if declare -F stealthvm_tsx_preflight >/dev/null 2>&1; then
        local pf=""
        pf="$(stealthvm_tsx_preflight "${STEALTHVM_TSX_CTRL_EFFECTIVE}")" || true
        [[ -n "${pf}" ]] && log "${pf}"
    fi
}

sc_preflight() {
    [[ "${STEALTHVM_SIDECHAN_ENABLE}" == "1" ]] || { log "disabled"; exit 0; }
    [[ ${EUID:-$(id -u)} -eq 0 ]] || die_m "must run as root"
    have install mktemp systemctl || die_m "need install/mktemp/systemctl"
    sc_load_profile_env
    [[ -r "${PROFILE_CORPUS}" ]] || warn "profile corpus ${PROFILE_CORPUS} not found"
    [[ -r "${PROCBASED_CORPUS}" ]] || warn "procbased-ctls2 corpus ${PROCBASED_CORPUS} not found"
    if [[ "${KVM_PATCH}" == "true" ]]; then
        [[ -d "${KVM_SRC_DIR}/arch/x86/kvm" ]] || die_m "bad KVM_SRC_DIR"
        [[ -r "${PATCH_DIR}/${PATCH_FILE}" ]] || die_m "missing ${PATCH_FILE}"
        have patch make depmod || die_m "need patch/make/depmod"
    fi
}

sc_write_env() {
    local tmp
    install -d -m 0755 -o root -g root "$(dirname "${ENV_FILE}")"
    tmp=$(mktemp "${ENV_FILE}.XXXXXX")
    chmod 0600 "${tmp}"; chown root:root "${tmp}" 2>/dev/null || true
    cat > "${tmp}" <<EOF
# Generated by modules/28-sidechan-msrs.sh @ $(date -u +%Y-%m-%dT%H:%M:%SZ)
# SECRECY: audit-sensitive; root-only (0600). Consumed by
# stealthvm-sidechan-msrs.service for sysfs push with zero
# /etc/modprobe.d/ footprint.
STEALTHVM_SIDECHAN_ENABLE=1
STEALTHVM_SIDECHAN_PROFILE=${STEALTHVM_PROFILE_NAME}
STEALTHVM_SIDECHAN_PROFILE_INT=${STEALTHVM_PROFILE_INT}
STEALTHVM_SIDECHAN_ARCH_CAP=${STEALTHVM_PROFILE_ARCH_CAP}
STEALTHVM_SIDECHAN_TSX_CTRL=${STEALTHVM_PROFILE_TSX_CTRL}
# Single effective value that also drives the guest CPUID RTM/HLE policy
# (modules/06 via lib/tsx-policy.sh) and the R10 D2 write-shadow reset seed.
STEALTHVM_SIDECHAN_TSX_CTRL_EFFECTIVE=${STEALTHVM_TSX_CTRL_EFFECTIVE}
STEALTHVM_SIDECHAN_TSX_CTRL_SHAPE=${STEALTHVM_SIDECHAN_TSX_CTRL_SHAPE}
STEALTHVM_SIDECHAN_TSX_CTRL_RESET_VALUE=${STEALTHVM_TSX_CTRL_RESET_VALUE}
STEALTHVM_SIDECHAN_TSX_RTM_HLE_POLICY=${STEALTHVM_TSX_RTM_HLE_POLICY}
STEALTHVM_SIDECHAN_TSX_HOST_STATE=${STEALTHVM_TSX_HOST_STATE}
STEALTHVM_SIDECHAN_MSRS=0x10A,0x122
STEALTHVM_SIDECHAN_PROFILE_CORPUS=${PROFILE_CORPUS}
EOF
    install -m 0600 -o root -g root "${tmp}" "${ENV_FILE}"
    rm -f "${tmp}"
    log "wrote ${ENV_FILE} (0600 root:root)"
}

# F-08: wire the R10 D2 write-shadow reset seed to the kernel at modprobe time.
#
# stealthvm_profile_tsx_ctrl is a 0444 (load-time only) kvm param: it CANNOT be
# set via sysfs, so the per-vCPU IA32_TSX_CTRL(0x122) write-shadow reset value
# has to be bound in /etc/modprobe.d before kvm.ko loads. The module derived
# that reset value (sc_resolve_tsx -> STEALTHVM_TSX_CTRL_RESET_VALUE) and wrote
# it only into sidechan-env, but NOTHING consumed it into the 0444 param -- so
# with SHAPE=1 the shadow reset stayed at the kernel default (0x0), re-opening
# the exact WRMSR/RDMSR divergence the write-shadow exists to remove.
#
# We now bind it here. SHAPE=1 REQUIRES the patched kvm.ko (KVM_PATCH=true): on
# a stock kvm.ko the 0444 param does not exist, so emitting it would make
# `modprobe kvm` reject the whole options line (and would otherwise be a silent
# no-op). Fail closed with an actionable diagnostic. When SHAPE!=1, scrub any
# stale drop-in so the default static-corpus deployment keeps modprobe.d clean.
sc_handle_shadow_shape_modprobe() {
    if [[ "${STEALTHVM_SIDECHAN_TSX_CTRL_SHAPE}" != "1" ]]; then
        if [[ -e "${SHADOW_MODPROBE_CONF}" ]]; then
            rm -f "${SHADOW_MODPROBE_CONF}"
            log "removed stale ${SHADOW_MODPROBE_CONF} (write-shadow SHAPE disabled)"
        fi
        return 0
    fi
    if [[ "${KVM_PATCH}" != "true" ]]; then
        die_m "STEALTHVM_SIDECHAN_TSX_CTRL_SHAPE=1 (per-vCPU write-shadow) requires KVM_PATCH=true: the reset seed is a 0444 load-time kvm param (stealthvm_profile_tsx_ctrl) that exists ONLY in the patched kvm.ko. On a stock kvm.ko the shadow would reset to 0x0 (the WRMSR/RDMSR fingerprint). Set KVM_PATCH=true, or use STEALTHVM_SIDECHAN_TSX_CTRL_SHAPE=0 (static corpus)."
    fi
    local reset="${STEALTHVM_TSX_CTRL_RESET_VALUE}"
    [[ "${reset}" =~ ^0[xX][0-9a-fA-F]+$ || "${reset}" =~ ^[0-9]+$ ]] \
        || die_m "write-shadow reset value '${reset}' is not a parseable integer; refusing to wire stealthvm_profile_tsx_ctrl (SHAPE=1)"
    local tmp
    install -d -m 0755 -o root -g root "$(dirname "${SHADOW_MODPROBE_CONF}")"
    tmp=$(mktemp "${SHADOW_MODPROBE_CONF}.XXXXXX")
    cat > "${tmp}" <<EOF
# StealthVM R10 D2 write-shadow (module 28) -- load-time TSX_CTRL reset seed.
# stealthvm_profile_tsx_ctrl is a 0444 (load-time only) kvm param and therefore
# cannot be set via sysfs; the per-vCPU IA32_TSX_CTRL(0x122) write-shadow reset
# value is bound here at modprobe time. Kept equal to the effective TSX_CTRL
# (STEALTHVM_PROFILE_TSX_CTRL) so RDMSR after a guest WRMSR resets coherently.
# Written only when STEALTHVM_SIDECHAN_TSX_CTRL_SHAPE=1 AND KVM_PATCH=true.
options kvm stealthvm_profile_tsx_ctrl=${reset}
EOF
    chmod 0644 "${tmp}"; chown root:root "${tmp}" 2>/dev/null || true
    mv -f "${tmp}" "${SHADOW_MODPROBE_CONF}"
    log "wrote ${SHADOW_MODPROBE_CONF}: stealthvm_profile_tsx_ctrl=${reset} (write-shadow reset seed)"
}

sc_install_systemd_oneshot() {
    local tmp
    tmp=$(mktemp "${APPLY_DST}.XXXXXX")
    cat > "${tmp}" <<'EOT'
#!/usr/bin/env bash
# StealthVM R9.1 D4 sidechan-msrs apply helper.
set -Eeuo pipefail
ENV_FILE="${SIDECHAN_ENV_FILE:-/opt/stealthvm/sidechan-env}"
SYSFS_ENABLE="/sys/module/kvm/parameters/stealthvm_sidechan_msrs_enable"
SYSFS_PROFILE="/sys/module/kvm/parameters/stealthvm_sidechan_msrs_profile"

# AR-70: verify provenance before sourcing at boot; NEVER chown/chmod an
# untrusted file into looking trusted. The old helper ran `chown root:root`
# then sourced -- laundering content an attacker could have pre-created into a
# root-owned file executed with CAP_SYS_MODULE. Refuse a symlink, a
# non-root-owned file, a group/world-writable file, or an unsafe parent dir.
if [[ -L "${ENV_FILE}" || ! -f "${ENV_FILE}" ]]; then
    echo "[sidechan-apply] FATAL ${ENV_FILE} missing, not a regular file, or a symlink" >&2
    exit 1
fi
_env_dir=$(cd "$(dirname "${ENV_FILE}")" 2>/dev/null && pwd -P) || {
    echo "[sidechan-apply] FATAL cannot resolve parent of ${ENV_FILE}" >&2
    exit 1
}
if [[ "$(stat -c '%u' "${ENV_FILE}")" != "0" ]] || (( (8#$(stat -c '%a' "${ENV_FILE}") & 022) != 0 )); then
    echo "[sidechan-apply] FATAL ${ENV_FILE} is not root-owned or is writable by non-root; refusing to source" >&2
    exit 1
fi
if [[ "$(stat -c '%u' "${_env_dir}")" != "0" ]] || (( (8#$(stat -c '%a' "${_env_dir}") & 022) != 0 )); then
    echo "[sidechan-apply] FATAL parent ${_env_dir} is not root-owned or is writable by non-root; refusing" >&2
    exit 1
fi

# shellcheck disable=SC1090
source "${ENV_FILE}"
: "${STEALTHVM_SIDECHAN_ENABLE:?}"
: "${STEALTHVM_SIDECHAN_PROFILE_INT:?}"

if [[ ! -d /sys/module/kvm ]]; then
    modprobe kvm 2>/dev/null || true
fi

if [[ -w "${SYSFS_PROFILE}" ]]; then
    printf '%s' "${STEALTHVM_SIDECHAN_PROFILE_INT}" > "${SYSFS_PROFILE}"
fi
if [[ -w "${SYSFS_ENABLE}" ]]; then
    printf '%s' "${STEALTHVM_SIDECHAN_ENABLE}" > "${SYSFS_ENABLE}"
fi

unset STEALTHVM_SIDECHAN_ENABLE STEALTHVM_SIDECHAN_PROFILE \
      STEALTHVM_SIDECHAN_PROFILE_INT STEALTHVM_SIDECHAN_ARCH_CAP \
      STEALTHVM_SIDECHAN_TSX_CTRL STEALTHVM_SIDECHAN_MSRS \
      STEALTHVM_SIDECHAN_PROFILE_CORPUS \
      STEALTHVM_SIDECHAN_TSX_CTRL_EFFECTIVE STEALTHVM_SIDECHAN_TSX_CTRL_SHAPE \
      STEALTHVM_SIDECHAN_TSX_CTRL_RESET_VALUE STEALTHVM_SIDECHAN_TSX_RTM_HLE_POLICY \
      STEALTHVM_SIDECHAN_TSX_HOST_STATE
exit 0
EOT
    install -m 0750 -o root -g root "${tmp}" "${APPLY_DST}"
    rm -f "${tmp}"

    cat > "${UNIT_DST}" <<EOT
[Unit]
Description=StealthVM R9.1 D4 - side-channel MSR shaping apply
DefaultDependencies=no
After=systemd-modules-load.service local-fs.target stealthvm-perf-msrs-gp.service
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
    systemctl enable stealthvm-sidechan-msrs.service >/dev/null 2>&1 \
        || warn "enable failed"
    log "installed ${UNIT_DST}"
}

sc_apply_patch() {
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
    depmod -a "$(uname -r)"
    warn "reboot required to load patched kvm modules"
}

sc_live_push() {
    local p="${SYSFS_BASE}/stealthvm_sidechan_msrs_profile"
    local e="${SYSFS_BASE}/stealthvm_sidechan_msrs_enable"
    if [[ -w "${p}" ]]; then
        printf '%s' "${STEALTHVM_PROFILE_INT}" > "${p}"
    fi
    if [[ -w "${e}" ]]; then
        printf '%s' "1" > "${e}"
        log "live sysfs push ok (profile=${STEALTHVM_PROFILE_INT})"
    else
        warn "${e} absent (patched kvm.ko not loaded? verify at next boot)"
    fi
}

sc_verify_all() {
    local a
    if [[ -r "${SYSFS_BASE}/stealthvm_sidechan_msrs_enable" ]]; then
        a=$(cat "${SYSFS_BASE}/stealthvm_sidechan_msrs_enable" 2>/dev/null || true)
        [[ "${a}" == "Y" ]] || warn "enable=${a}, expected Y"
    fi
    if [[ -r "${SYSFS_BASE}/stealthvm_sidechan_msrs_profile" ]]; then
        a=$(cat "${SYSFS_BASE}/stealthvm_sidechan_msrs_profile" 2>/dev/null || true)
        [[ "${a}" == "${STEALTHVM_PROFILE_INT}" ]] \
            || warn "profile=${a}, expected ${STEALTHVM_PROFILE_INT}"
    fi
}

sc_summary() {
    {
        printf 'module: %s\n' "${MODULE_NAME}"
        printf 'timestamp: %s\n' "$(date -Iseconds)"
        printf 'profile=%s (int=%s)\n' "${STEALTHVM_PROFILE_NAME}" "${STEALTHVM_PROFILE_INT}"
        printf 'arch_cap=%s\n' "${STEALTHVM_PROFILE_ARCH_CAP}"
        printf 'tsx_ctrl=%s\n' "${STEALTHVM_PROFILE_TSX_CTRL}"
        printf 'tsx_ctrl_effective=%s\n' "${STEALTHVM_TSX_CTRL_EFFECTIVE}"
        printf 'tsx_ctrl_reset_value=%s\n' "${STEALTHVM_TSX_CTRL_RESET_VALUE}"
        printf 'tsx_ctrl_shadow_shape=%s\n' "${STEALTHVM_SIDECHAN_TSX_CTRL_SHAPE}"
        if [[ "${STEALTHVM_SIDECHAN_TSX_CTRL_SHAPE}" == "1" ]]; then
            printf 'tsx_ctrl_shadow_modprobe=%s (stealthvm_profile_tsx_ctrl=%s)\n' "${SHADOW_MODPROBE_CONF}" "${STEALTHVM_TSX_CTRL_RESET_VALUE}"
        else
            printf 'tsx_ctrl_shadow_modprobe=none (SHAPE=0, static corpus)\n'
        fi
        printf 'tsx_rtm_hle_policy=%s\n' "${STEALTHVM_TSX_RTM_HLE_POLICY}"
        printf 'tsx_host_state=%s\n' "${STEALTHVM_TSX_HOST_STATE}"
        printf 'env=%s\n' "${ENV_FILE}"
        printf 'unit=%s\n' "${UNIT_DST}"
        printf 'apply=%s\n' "${APPLY_DST}"
        printf 'KVM_PATCH=%s\n' "${KVM_PATCH}"
    } > "${SUMMARY_FILE}"
    chmod 0600 "${SUMMARY_FILE}"
}

main() {
    log "begin"
    sc_preflight
    sc_resolve_tsx
    sc_write_env
    sc_handle_shadow_shape_modprobe
    sc_install_systemd_oneshot
    sc_apply_patch
    sc_live_push
    sc_verify_all
    sc_summary
    log "done"
}

main "$@"