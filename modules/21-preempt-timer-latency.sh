#!/usr/bin/env bash
# modules/21-preempt-timer-latency.sh -- StealthVM R8.1 D1
#
# Verifies VMX preempt-timer host support, applies
# patches/kvm/preempt-timer-latency.patch
# (R23: tsc-adjust-multisocket.patch dropped -- dead/architecturally-unsound
#  per-socket IA32_TSC_ADJUST seed; upstream TSC_ADJUST is preserved as-is.)
# into KVM_SRC_DIR, installs stealthvm-preempt-timer-latency.service.
#
# F-10: stealthvm_tsc_deadline_fire_ns is a SINGLE kvm.ko param OWNED by module
# 19 (stealthvm-rdtsc-shape.service). This module no longer pushes it (that was a
# duplicate sysfs write of the same knob from the same rdtsc-env); its service
# now only orders after module 19's and VERIFIES the value. Single owner, other
# only depends.

set -Eeuo pipefail

STEALTHVM_ROOT="${STEALTHVM_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
# shellcheck source=../lib/common.sh
. "${STEALTHVM_ROOT}/lib/common.sh"

MODULE_NAME="21-preempt-timer-latency"
MODULE_TAG="[preempt-pt]"
log()   { printf '%s %s %s\n'       "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*"; }
warn()  { printf '%s %s WARN  %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*" >&2; }
die_m() { printf '%s %s FATAL %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*" >&2; exit "${2:-1}"; }
# SV-063: have() was non-variadic (checked only $1) but is called with a list
# of tools ("have install mktemp systemctl rdmsr"), so a missing mktemp/
# systemctl/rdmsr slipped past preflight and failed later with a vague error.
# Verify every argument.
have()  { local _c; for _c in "$@"; do command -v "$_c" >/dev/null 2>&1 || return 1; done; }

: "${STEALTHVM_PREFIX:=/opt/stealthvm}"
: "${STEALTHVM_RUN_DIR:=/var/lib/stealthvm/run}"
: "${RDTSC_ENV_FILE:=${STEALTHVM_PREFIX}/rdtsc-env}"
: "${STEALTHVM_PREEMPT_TIMER_ENABLE:=0}"
: "${STEALTHVM_PREEMPT_TIMER_REQUIRE:=strict}"
: "${KVM_PATCH:=false}"
: "${KVM_SRC_DIR:=/usr/src/linux-stealthvm}"

PATCH_DIR="${STEALTHVM_ROOT}/patches/kvm"
SUMMARY_FILE="${STEALTHVM_RUN_DIR}/${MODULE_NAME}.summary"
UNIT_DST="/etc/systemd/system/stealthvm-preempt-timer-latency.service"
APPLY_DST="/usr/local/sbin/stealthvm-preempt-timer-latency-apply"
PATCHES=( preempt-timer-latency.patch )

mkdir -p "${STEALTHVM_RUN_DIR}"

pt_preflight() {
    [[ "${STEALTHVM_PREEMPT_TIMER_ENABLE}" == "1" ]] \
        || { log "disabled"; exit 0; }
    have install mktemp systemctl rdmsr || die_m "need install/mktemp/systemctl/rdmsr (msr-tools)"
    [[ -r "${RDTSC_ENV_FILE}" ]] || die_m "${RDTSC_ENV_FILE} missing; run m19 first"
    local fire_ns
    fire_ns=$( set +u; . "${RDTSC_ENV_FILE}" >/dev/null 2>&1 || true; printf '%s' "${TSC_DEADLINE_FIRE_NS:-}" )
    [[ "${fire_ns}" =~ ^[0-9]+$ && "${fire_ns}" -gt 0 ]] \
        || die_m "missing numeric TSC_DEADLINE_FIRE_NS"
    if [[ "${KVM_PATCH}" == "true" ]]; then
        [[ -d "${KVM_SRC_DIR}/arch/x86/kvm" ]] || die_m "bad KVM_SRC_DIR"
        have patch make depmod install || die_m "need patch/make/depmod"
        local p
        for p in "${PATCHES[@]}"; do
            [[ -r "${PATCH_DIR}/${p}" ]] || die_m "missing patch: ${p}"
        done
    fi
}

pt_verify_support() {
    local msr hi kern="?"
    msr=$(rdmsr -c -u 0x481 2>/dev/null || true)
    msr="${msr#0x}"
    if [[ "${msr}" =~ ^[0-9a-fA-F]+$ && -n "${msr}" ]]; then
        # SV-033: IA32_VMX_PINBASED_CTLS (0x481) holds allowed-0 settings in
        # bits 31:0 and allowed-1 settings in bits 63:32. "Activate VMX-
        # preemption timer" is pin-based control bit 6, so its allowed-1 copy
        # is bit 6+32 = 38 -- NOT bit 54 (which is the allowed-1 copy of the
        # undefined control bit 22 and reads 0 on real hardware). The old
        # 2^54 test was a false-negative on fully-supported CPUs, which under
        # STEALTHVM_PREEMPT_TIMER_REQUIRE=strict killed the module.
        hi=$(awk -v v="${msr}" 'BEGIN{printf "%d", (strtonum("0x" v) / 2^38) % 2}')
    else
        hi="?"
    fi
    for cand in /sys/module/kvm_intel/parameters/enable_preemption_timer \
                /sys/module/kvm/parameters/enable_vmx_preemption_timer; do
        [[ -r "${cand}" ]] && kern=$(cat "${cand}" 2>/dev/null) && break
    done
    log "VMX bit38=${hi} kern=${kern}"
    if [[ "${hi}" != "1" || ( "${kern}" != "Y" && "${kern}" != "y" && "${kern}" != "1" ) ]]; then
        case "${STEALTHVM_PREEMPT_TIMER_REQUIRE}" in
            strict) die_m "VMX preempt-timer unavailable" ;;
            warn)   warn "VMX preempt-timer unavailable; continuing" ;;
        esac
        return 1
    fi
    return 0
}

pt_apply_patches() {
    [[ "${KVM_PATCH}" == "true" ]] || { log "KVM_PATCH=false; skip"; return 0; }
    local tree="${KVM_SRC_DIR}" p pf applied=0
    for p in "${PATCHES[@]}"; do
        pf="${PATCH_DIR}/${p}"
        if ( cd "${tree}" && patch -p1 --dry-run --silent < "${pf}" ); then
            ( cd "${tree}" && patch -p1 < "${pf}" ) && applied=$(( applied + 1 ))
            log "applied: ${p}"
        elif ( cd "${tree}" && patch -p1 -R --dry-run --silent < "${pf}" ); then
            log "already applied: ${p}"
        else
            die_m "patch dry-run failed: ${p}"
        fi
    done
    (( applied > 0 )) || return 0
    ( cd "${tree}" && make -C "${tree}" M=arch/x86/kvm modules -j"$(nproc)" )
    install -D -m 0644 "${tree}/arch/x86/kvm/kvm.ko" "/lib/modules/$(uname -r)/updates/kvm.ko"
    [[ -r "${tree}/arch/x86/kvm/kvm-intel.ko" ]] && \
        install -D -m 0644 "${tree}/arch/x86/kvm/kvm-intel.ko" "/lib/modules/$(uname -r)/updates/kvm-intel.ko"
    depmod -a "$(uname -r)"
    warn "reboot required"
}

pt_install_systemd() {
    # F-10: stealthvm_tsc_deadline_fire_ns is a SINGLE kvm.ko module param OWNED
    # by module 19 (stealthvm-rdtsc-shape.service pushes it from rdtsc-env; see
    # docs/kvm-build-validation.md -- rdtsc-flatten + preempt-timer patches share
    # one definition in lapic.c). This unit used to push the SAME knob from the
    # SAME rdtsc-env, so the two services dual-owned it and could drift. It now
    # only VERIFIES (read-only) that module 19 applied the value, ordering AFTER
    # stealthvm-rdtsc-shape.service -- "single owner, other only depends".
    cat > "${APPLY_DST}" <<'EOT'
#!/usr/bin/env bash
# StealthVM R8.1 D1 preempt-timer verifier (F-10).
# Module 19 (stealthvm-rdtsc-shape.service) OWNS stealthvm_tsc_deadline_fire_ns.
# This helper NEVER writes it; it only reports drift so the two services cannot
# diverge. Runs after module 19's service via the unit ordering below.
set -Eeuo pipefail
RDTSC_ENV_FILE="${RDTSC_ENV_FILE:-/opt/stealthvm/rdtsc-env}"
PARAM=/sys/module/kvm/parameters/stealthvm_tsc_deadline_fire_ns
[[ -r "${RDTSC_ENV_FILE}" ]] || exit 0
# shellcheck disable=SC1090
source "${RDTSC_ENV_FILE}"
: "${TSC_DEADLINE_FIRE_NS:?}"
if [[ -r "${PARAM}" ]]; then
    cur="$(cat "${PARAM}" 2>/dev/null || true)"
    [[ "${cur}" == "${TSC_DEADLINE_FIRE_NS}" ]] \
        || echo "[preempt-pt-verify] WARN ${PARAM}=${cur} != rdtsc-env ${TSC_DEADLINE_FIRE_NS} (owner: stealthvm-rdtsc-shape.service / module 19)" >&2
else
    echo "[preempt-pt-verify] ${PARAM} absent (pre-reboot / unpatched kvm); nothing to verify" >&2
fi
unset TSC_DEADLINE_FIRE_NS
exit 0
EOT
    chmod 0750 "${APPLY_DST}"; chown root:root "${APPLY_DST}"

    cat > "${UNIT_DST}" <<EOT
[Unit]
Description=StealthVM R8.1 D1 - VMX preempt-timer fire-latency (verify; module 19 owns the knob)
DefaultDependencies=no
After=systemd-modules-load.service local-fs.target stealthvm-rdtsc-shape.service
Before=libvirtd.service
Requires=stealthvm-rdtsc-shape.service
ConditionPathExists=${RDTSC_ENV_FILE}

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${APPLY_DST}
ProtectSystem=strict
ReadOnlyPaths=${RDTSC_ENV_FILE}
NoNewPrivileges=yes
LockPersonality=yes
MemoryDenyWriteExecute=yes
CapabilityBoundingSet=
UMask=0077

[Install]
WantedBy=multi-user.target
EOT
    systemctl daemon-reload
    systemctl enable stealthvm-preempt-timer-latency.service >/dev/null 2>&1 || true
}

pt_summary() {
    {
        printf 'module: %s\n' "${MODULE_NAME}"
        printf 'timestamp: %s\n' "$(date -Iseconds)"
        printf 'KVM_PATCH=%s\n' "${KVM_PATCH}"
        printf 'patches=%s\n' "${PATCHES[*]}"
    } > "${SUMMARY_FILE}"
    chmod 0600 "${SUMMARY_FILE}"
}

main() {
    log "begin"
    pt_preflight
    pt_verify_support || true
    pt_apply_patches
    pt_install_systemd
    pt_summary
    log "done"
}

main "$@"
