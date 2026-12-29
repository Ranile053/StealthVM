#!/usr/bin/env bash
# modules/19-rdtsc-shaping.sh -- StealthVM R7.1 D1
# Derives per-seed RDTSC jitter + TSC_DEADLINE arm/fire latencies from
# STEALTHVM_SEED, writes /opt/stealthvm/rdtsc-env (0600 root:root) plus
# /etc/modprobe.d/kvm-stealthvm-r7.conf (0600; master gate only).
# Per-seed values are pushed from the 0600 env to /sys/module/kvm/parameters/*
# at boot by stealthvm-rdtsc-shape.service, mirroring stealthvm-hv-salt.
#
# Library mode: STEALTHVM_LIB=1 source modules/19-rdtsc-shaping.sh

set -Eeuo pipefail

STEALTHVM_ROOT="${STEALTHVM_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
# shellcheck source=../lib/common.sh
. "${STEALTHVM_ROOT}/lib/common.sh"

MODULE_NAME="19-rdtsc-shaping"
MODULE_TAG="[rdtsc-shape]"

log()  { printf '%s %s %s\n'       "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*"; }
warn() { printf '%s %s WARN  %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*" >&2; }
die()  { printf '%s %s FATAL %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*" >&2; exit "${2:-1}"; }
have() { local _c; for _c in "$@"; do command -v "$_c" >/dev/null 2>&1 || return 1; done; }

: "${STEALTHVM_PREFIX:=/opt/stealthvm}"
: "${STEALTHVM_RUN_DIR:=/var/lib/stealthvm/run}"
: "${RDTSC_ENV_FILE:=${STEALTHVM_PREFIX}/rdtsc-env}"
: "${STEALTHVM_SEED_FILE:=${STEALTHVM_PREFIX}/seed}"
: "${TSC_ENV_FILE:=${STEALTHVM_PREFIX}/tsc-env}"
: "${STEALTHVM_RDTSC_ENABLE:=1}"
: "${KVM_PATCH:=false}"
: "${KVM_SRC_DIR:=/usr/src/linux-stealthvm}"
# R23 CPUID-TSC: INVD/WBINVD cache-fidelity master gate (kvm.ko param
# stealthvm_cache_fidelity, patches/kvm/invd-wbinvd-fidelity.patch). Plumbed
# alongside the RDTSC master gate because both live in the same patched kvm.ko
# and share the KVM_PATCH / sysfs-service activation path.
: "${STEALTHVM_CACHE_FIDELITY:=false}"
: "${STEALTHVM_SEED:?STEALTHVM_SEED must be set in stealthvm.conf (operator-provided; no module auto-generates it) -- AR-15}"

MODPROBE_CONF="/etc/modprobe.d/kvm-stealthvm-r7.conf"
PATCH_DIR="${STEALTHVM_ROOT}/patches/kvm"
SUMMARY_FILE="${STEALTHVM_RUN_DIR}/${MODULE_NAME}.summary"

SYSTEMD_UNIT_SRC="${STEALTHVM_ROOT}/templates/rdtsc/stealthvm-rdtsc-shape.service"
SYSTEMD_UNIT_DST="/etc/systemd/system/stealthvm-rdtsc-shape.service"
APPLY_SCRIPT_SRC="${STEALTHVM_ROOT}/templates/rdtsc/stealthvm-rdtsc-shape-apply"
APPLY_SCRIPT_DST="/usr/local/sbin/stealthvm-rdtsc-shape-apply"

R7_SIGMA_MIN=1          ; R7_SIGMA_MAX=3
R7_ARM_CYCLES_MIN=500   ; R7_ARM_CYCLES_MAX=1500
R7_FIRE_NS_MIN=200      ; R7_FIRE_NS_MAX=800
R7_VMEXIT_BUDGET_CYCLES=32
R7_MAX_SUBTRACT_CYCLES=65536

mkdir -p "${STEALTHVM_RUN_DIR}"

rdtsc_derive() {
    local tag="$1" lo="$2" hi="$3" hex v span
    hex=$(printf '%s|rdtsc-r7|%s' "${STEALTHVM_SEED}" "${tag}" | sha256sum | awk '{print $1}')
    v=$(( 16#${hex:0:8} ))
    span=$(( hi - lo + 1 ))
    (( span > 0 )) || die "rdtsc_derive: bad range ${lo}..${hi}"
    echo $(( lo + (v % span) ))
}

rdtsc_require_tsc_env() {
    [[ -r "${TSC_ENV_FILE}" ]] || die "${TSC_ENV_FILE} missing; run modules/16-timing-hardening.sh first"
    local host_hz
    host_hz=$( set +u; . "${TSC_ENV_FILE}" >/dev/null 2>&1 || true; printf '%s' "${HOST_TSC_HZ:-}" )
    [[ -n "${host_hz}" && "${host_hz}" =~ ^[0-9]+$ && "${host_hz}" -gt 0 ]] \
        || die "${TSC_ENV_FILE} missing numeric HOST_TSC_HZ"
    log "HOST_TSC_HZ=${host_hz} (informational)"
}

rdtsc_preflight() {
    log "preflight"
    [[ "${STEALTHVM_RDTSC_ENABLE}" == "1" ]] || { log "disabled"; exit 0; }
    have sha256sum install mktemp systemctl || die "missing core tool"
    rdtsc_require_tsc_env
    if [[ "${KVM_PATCH}" == "true" ]]; then
        [[ -d "${KVM_SRC_DIR}/arch/x86/kvm" ]] || die "bad KVM_SRC_DIR"
        [[ -r "${PATCH_DIR}/rdtsc-flatten.patch"        ]] || die "missing rdtsc-flatten.patch"
        [[ -r "${PATCH_DIR}/tsc-deadline-latency.patch" ]] || die "missing tsc-deadline-latency.patch"
        have patch make || die "missing patch/make"
    fi
}

rdtsc_resolve() {
    R7_SIGMA=$(rdtsc_derive          sigma   "${R7_SIGMA_MIN}"      "${R7_SIGMA_MAX}")
    R7_ARM_CYCLES=$(rdtsc_derive     arm_cyc "${R7_ARM_CYCLES_MIN}" "${R7_ARM_CYCLES_MAX}")
    R7_FIRE_NS=$(rdtsc_derive        fire_ns "${R7_FIRE_NS_MIN}"    "${R7_FIRE_NS_MAX}")
    (( R7_SIGMA       >= R7_SIGMA_MIN       && R7_SIGMA       <= R7_SIGMA_MAX       )) || die "sigma OOR"
    (( R7_ARM_CYCLES  >= R7_ARM_CYCLES_MIN  && R7_ARM_CYCLES  <= R7_ARM_CYCLES_MAX  )) || die "arm OOR"
    (( R7_FIRE_NS     >= R7_FIRE_NS_MIN     && R7_FIRE_NS     <= R7_FIRE_NS_MAX     )) || die "fire OOR"
    # 기존 기한과 즉시 종료 요청의 보존이 확인되기 전에는 지연을 적용하지 않는다.
    if [[ "${STEALTHVM_PREEMPT_TIMER_ENABLE:-0}" != 1 ]]; then
        R7_ARM_CYCLES=0
        R7_FIRE_NS=0
    fi
    export R7_SIGMA R7_ARM_CYCLES R7_FIRE_NS R7_VMEXIT_BUDGET_CYCLES R7_MAX_SUBTRACT_CYCLES
    log "resolved: sigma=<redacted> arm_cyc=<redacted> fire_ns=<redacted>"
}

rdtsc_chmod_seed_file() {
    if [[ -e "${STEALTHVM_SEED_FILE}" ]]; then
        chown root:root "${STEALTHVM_SEED_FILE}" || warn "chown seed failed"
        chmod 0600      "${STEALTHVM_SEED_FILE}" || warn "chmod seed failed"
        log "secured ${STEALTHVM_SEED_FILE} (0600 root:root)"
    else
        warn "${STEALTHVM_SEED_FILE} not found"
    fi
}

rdtsc_write_env() {
    local tmp
    install -d -m 0755 -o root -g root "$(dirname "${RDTSC_ENV_FILE}")"
    tmp=$(mktemp "${RDTSC_ENV_FILE}.XXXXXX")
    chmod 0600 "${tmp}"; chown root:root "${tmp}" 2>/dev/null || true
    cat > "${tmp}" <<EOF
# Generated by modules/19-rdtsc-shaping.sh @ $(date -u +%Y-%m-%dT%H:%M:%SZ)
# SECRECY: seed-derived; root-only (0600). Do not relax mode.
RDTSC_JITTER_SIGMA=${R7_SIGMA}
RDTSC_VMEXIT_BUDGET_CYCLES=${R7_VMEXIT_BUDGET_CYCLES}
RDTSC_MAX_SUBTRACT_CYCLES=${R7_MAX_SUBTRACT_CYCLES}
TSC_DEADLINE_ARM_CYCLES=${R7_ARM_CYCLES}
TSC_DEADLINE_FIRE_NS=${R7_FIRE_NS}
EOF
    install -m 0600 -o root -g root "${tmp}" "${RDTSC_ENV_FILE}"
    rm -f "${tmp}"
    log "wrote ${RDTSC_ENV_FILE} (0600 root:root)"
}

rdtsc_write_modprobe_conf() {
    local tmp existing=""
    # Coherence gate: the modprobe option line sets kvm module params that
    # exist ONLY in the StealthVM-patched kvm.ko (KVM_PATCH=true builds it via
    # modules/08-kvm-patch.sh). Writing them for a stock kvm.ko would make
    # `modprobe kvm` reject an unknown parameter and fail to load KVM. The
    # per-seed values are still applied post-load by the sysfs/service path
    # (both self-guard on param presence), so nothing is lost when skipped.
    if [[ "${KVM_PATCH}" != "true" ]]; then
        log "KVM_PATCH=${KVM_PATCH}: skipping ${MODPROBE_CONF} (stock kvm.ko lacks stealthvm_rdtsc_* params)"
        return 0
    fi
    [[ -r "${MODPROBE_CONF}" ]] && existing=$(grep -vE 'stealthvm_(rdtsc|tsc_deadline|cache_fidelity)' "${MODPROBE_CONF}" || true)
    tmp=$(mktemp); chmod 0600 "${tmp}"
    # Master gates on one line. hide_vmexit is always set when KVM_PATCH=true;
    # cache_fidelity (R23 INVD/WBINVD) is appended only when enabled so an
    # operator can keep the RDTSC gate without the all-CPU flush cost.
    local opts="stealthvm_rdtsc_hide_vmexit=1"
    [[ "${STEALTHVM_CACHE_FIDELITY}" == "true" ]] && opts+=" stealthvm_cache_fidelity=1"
    {
        [[ -n "${existing}" ]] && printf '%s\n' "${existing}"
        cat <<EOF
# StealthVM R7.1 D1 + R23 CPUID-TSC -- master gates only. Per-seed values pushed
# from the 0600 /opt/stealthvm/rdtsc-env by stealthvm-rdtsc-shape.service.
options kvm   ${opts}
EOF
    } > "${tmp}"
    install -m 0600 -o root -g root "${tmp}" "${MODPROBE_CONF}"
    rm -f "${tmp}"
    log "wrote ${MODPROBE_CONF} (0600; master gate only)"
}

rdtsc_install_systemd_oneshot() {
    if [[ -r "${APPLY_SCRIPT_SRC}" ]]; then
        install -m 0750 -o root -g root "${APPLY_SCRIPT_SRC}" "${APPLY_SCRIPT_DST}"
    else
        warn "${APPLY_SCRIPT_SRC} missing; generating inline"
        cat > "${APPLY_SCRIPT_DST}" <<'EOT'
#!/usr/bin/env bash
set -Eeuo pipefail
RDTSC_ENV_FILE="${RDTSC_ENV_FILE:-/opt/stealthvm/rdtsc-env}"
[[ -r "${RDTSC_ENV_FILE}" ]] || { echo "[rdtsc-apply] FATAL cannot read ${RDTSC_ENV_FILE}" >&2; exit 1; }
chmod 0600 "${RDTSC_ENV_FILE}"; chown root:root "${RDTSC_ENV_FILE}"
# shellcheck disable=SC1090
source "${RDTSC_ENV_FILE}"
[[ -d /sys/module/kvm ]] || modprobe kvm
for pv in \
    "stealthvm_rdtsc_hide_vmexit=1" \
    "stealthvm_rdtsc_vmexit_budget_cycles=${RDTSC_VMEXIT_BUDGET_CYCLES}" \
    "stealthvm_rdtsc_sigma=${RDTSC_JITTER_SIGMA}" \
    "stealthvm_rdtsc_max_subtract_cycles=${RDTSC_MAX_SUBTRACT_CYCLES}" \
    "stealthvm_tsc_deadline_arm_cycles=${TSC_DEADLINE_ARM_CYCLES}" \
    "stealthvm_tsc_deadline_fire_ns=${TSC_DEADLINE_FIRE_NS}" ; do
  p="${pv%%=*}"; v="${pv#*=}"
  [[ -w "/sys/module/kvm/parameters/${p}" ]] && printf '%s' "${v}" > "/sys/module/kvm/parameters/${p}" || true
done
unset RDTSC_JITTER_SIGMA RDTSC_VMEXIT_BUDGET_CYCLES RDTSC_MAX_SUBTRACT_CYCLES TSC_DEADLINE_ARM_CYCLES TSC_DEADLINE_FIRE_NS
exit 0
EOT
        chmod 0750 "${APPLY_SCRIPT_DST}"; chown root:root "${APPLY_SCRIPT_DST}"
    fi
    log "installed ${APPLY_SCRIPT_DST} (0750 root:root)"

    if [[ -r "${SYSTEMD_UNIT_SRC}" ]]; then
        install -m 0644 -o root -g root "${SYSTEMD_UNIT_SRC}" "${SYSTEMD_UNIT_DST}"
    else
        cat > "${SYSTEMD_UNIT_DST}" <<EOT
[Unit]
Description=StealthVM R7.1 D1 - RDTSC/TSC_DEADLINE knobs
After=systemd-modules-load.service local-fs.target
Before=libvirtd.service
ConditionPathExists=${RDTSC_ENV_FILE}

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${APPLY_SCRIPT_DST}
ProtectSystem=strict
ReadWritePaths=/sys/module/kvm/parameters
ReadOnlyPaths=${RDTSC_ENV_FILE}
NoNewPrivileges=yes
CapabilityBoundingSet=CAP_SYS_MODULE
UMask=0077

[Install]
WantedBy=multi-user.target
EOT
    fi
    log "installed ${SYSTEMD_UNIT_DST}"
    systemctl daemon-reload
    systemctl enable stealthvm-rdtsc-shape.service >/dev/null 2>&1 || warn "enable failed"
}

rdtsc_push_sysfs_live() {
    local p
    local cf=0; [[ "${STEALTHVM_CACHE_FIDELITY}" == "true" ]] && cf=1
    local -A params=(
        [stealthvm_rdtsc_hide_vmexit]="1"
        [stealthvm_rdtsc_vmexit_budget_cycles]="${R7_VMEXIT_BUDGET_CYCLES}"
        [stealthvm_rdtsc_sigma]="${R7_SIGMA}"
        [stealthvm_rdtsc_max_subtract_cycles]="${R7_MAX_SUBTRACT_CYCLES}"
        [stealthvm_tsc_deadline_arm_cycles]="${R7_ARM_CYCLES}"
        [stealthvm_tsc_deadline_fire_ns]="${R7_FIRE_NS}"
        [stealthvm_cache_fidelity]="${cf}"
    )
    for p in "${!params[@]}"; do
        if [[ -w "/sys/module/kvm/parameters/${p}" ]] && printf '%s' "${params[$p]}" > "/sys/module/kvm/parameters/${p}" 2>/dev/null; then
            log "sysfs live: ${p}=<redacted>"
        else
            warn "sysfs param absent/unwritable: ${p}"
        fi
    done
}

rdtsc_apply_patch() {
    [[ "${KVM_PATCH}" == "true" ]] || { log "KVM_PATCH=false, skipping"; return 0; }
    local tree="${KVM_SRC_DIR}" p pf applied=0
    for p in rdtsc-flatten.patch tsc-deadline-latency.patch; do
        pf="${PATCH_DIR}/${p}"
        if ( cd "${tree}" && patch -p1 --dry-run --silent < "${pf}" ); then
            ( cd "${tree}" && patch -p1 < "${pf}" ) && applied=$(( applied + 1 ))
        elif ( cd "${tree}" && patch -p1 -R --dry-run --silent < "${pf}" ); then
            log "  already applied: ${p}"
        else
            die "patch dry-run failed: ${p}"
        fi
    done
    (( applied > 0 )) || return 0
    ( cd "${tree}" && make -C "${tree}" M=arch/x86/kvm modules -j"$(nproc)" )
    install -D -m 0644 "${tree}/arch/x86/kvm/kvm.ko" "/lib/modules/$(uname -r)/updates/kvm.ko"
    [[ -r "${tree}/arch/x86/kvm/kvm-intel.ko" ]] && install -D -m 0644 "${tree}/arch/x86/kvm/kvm-intel.ko" "/lib/modules/$(uname -r)/updates/kvm-intel.ko"
    [[ -r "${tree}/arch/x86/kvm/kvm-amd.ko"   ]] && install -D -m 0644 "${tree}/arch/x86/kvm/kvm-amd.ko"   "/lib/modules/$(uname -r)/updates/kvm-amd.ko"
    depmod -a "$(uname -r)"
    warn "reboot required to load patched kvm modules"
}

rdtsc_summary() {
    local tmp; tmp=$(mktemp); chmod 0600 "${tmp}"
    {
        printf 'module: %s\n' "${MODULE_NAME}"
        printf 'timestamp: %s\n' "$(date -Iseconds)"
        printf 'RDTSC_JITTER_SIGMA=%s\n'         "${R7_SIGMA}"
        printf 'RDTSC_VMEXIT_BUDGET_CYCLES=%s\n' "${R7_VMEXIT_BUDGET_CYCLES}"
        printf 'RDTSC_MAX_SUBTRACT_CYCLES=%s\n'  "${R7_MAX_SUBTRACT_CYCLES}"
        printf 'TSC_DEADLINE_ARM_CYCLES=%s\n'    "${R7_ARM_CYCLES}"
        printf 'TSC_DEADLINE_FIRE_NS=%s\n'       "${R7_FIRE_NS}"
        printf 'KVM_PATCH=%s\n'                  "${KVM_PATCH}"
        printf 'STEALTHVM_CACHE_FIDELITY=%s\n'   "${STEALTHVM_CACHE_FIDELITY}"
        printf 'rdtsc_env=%s (0600)\n'           "${RDTSC_ENV_FILE}"
        printf 'modprobe_conf=%s (0600; master gate only)\n' "${MODPROBE_CONF}"
        printf 'systemd_unit=%s\n'               "${SYSTEMD_UNIT_DST}"
        printf 'apply_script=%s\n'               "${APPLY_SCRIPT_DST}"
    } > "${tmp}"
    install -m 0600 -o root -g root "${tmp}" "${SUMMARY_FILE}"
    rm -f "${tmp}"
    log "summary at ${SUMMARY_FILE}"
}

if [[ "${STEALTHVM_LIB:-0}" == "1" ]]; then
    rdtsc_resolve
    STEALTHVM_RDTSC_LIB=1
    export STEALTHVM_RDTSC_LIB
    export -f rdtsc_derive rdtsc_resolve
    return 0 2>/dev/null || exit 0
fi

main() {
    log "begin"
    rdtsc_preflight
    rdtsc_chmod_seed_file
    rdtsc_resolve
    rdtsc_write_env
    rdtsc_write_modprobe_conf
    rdtsc_install_systemd_oneshot
    rdtsc_push_sysfs_live
    rdtsc_apply_patch
    rdtsc_summary
    log "done"
}

main "$@"
