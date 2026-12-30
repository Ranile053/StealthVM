#!/usr/bin/env bash
# modules/24-fastpath-nested.sh -- StealthVM R9 D1
#
# Orchestrator for:
#   patches/kvm/fastpath-preempt-timer.patch  (vmx.c fastpath gating)
#   patches/kvm/nested-vmx-msr-mask.patch     (nested MSR capability mask)
#
# Reads /opt/stealthvm/tsc-env for HOST_TSC_HZ (sanity gate only; the
# nested-vmx masks are persona-stable constants, not seed-derived).
# Writes /opt/stealthvm/fastpath-env (0600 root:root) and installs
# stealthvm-fastpath-nested.service that pushes the two sysfs params
# AFTER stealthvm-rdtsc-shape.service and BEFORE libvirtd.service.

set -Eeuo pipefail

STEALTHVM_ROOT="${STEALTHVM_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
# shellcheck source=../lib/common.sh
. "${STEALTHVM_ROOT}/lib/common.sh"

MODULE_NAME="24-fastpath-nested"
MODULE_TAG="[fastpath]"
log()   { printf '%s %s %s\n'       "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*"; }
warn()  { printf '%s %s WARN  %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*" >&2; }
die_m() { printf '%s %s FATAL %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*" >&2; exit "${2:-1}"; }
have() { local _c; for _c in "$@"; do command -v "$_c" >/dev/null 2>&1 || return 1; done; }

: "${STEALTHVM_PREFIX:=/opt/stealthvm}"
: "${STEALTHVM_RUN_DIR:=/var/lib/stealthvm/run}"
: "${TSC_ENV_FILE:=${STEALTHVM_PREFIX}/tsc-env}"
: "${FASTPATH_ENV_FILE:=${STEALTHVM_PREFIX}/fastpath-env}"
: "${STEALTHVM_FASTPATH_ENABLE:=1}"
: "${STEALTHVM_FASTPATH_SHAPE_ENABLED:=0}"
: "${STEALTHVM_NESTED_VMX_MASK_PROFILE:=adl}"
: "${KVM_PATCH:=false}"
: "${KVM_SRC_DIR:=/usr/src/linux-stealthvm}"

PATCH_DIR="${STEALTHVM_ROOT}/patches/kvm"
SUMMARY_FILE="${STEALTHVM_RUN_DIR}/${MODULE_NAME}.summary"
UNIT_DST="/etc/systemd/system/stealthvm-fastpath-nested.service"
APPLY_DST="/usr/local/sbin/stealthvm-fastpath-nested-apply"
PATCHES=( fastpath-preempt-timer.patch nested-vmx-msr-mask.patch )
PROFILE_INT=0

mkdir -p "${STEALTHVM_RUN_DIR}"

# F-04/D1: resolve the mask profile through the canonical lib/profile-env.sh
# map (sourced via common.sh) instead of a hardcoded Intel-only table that
# drifted from it. Accepts the canonical names AND their sub-models (adl-p,
# rpl, rpl-s, skx-sp, clx, clx-sp, icx-sp, spr-sp, ...) plus the raw ints 0..8,
# case-insensitively. AMD base families (ints 5..8) are NOT Intel VMX nested-
# mask targets, so they collapse to off(0) with a clear message rather than a
# bogus "unknown profile" die (the false "mismatch" this finding is about).
fp_profile_to_int() {
    local in="${1:-}" lc int=""
    lc="${in,,}"
    if [[ "${lc}" =~ ^(0|[1-9][0-9]*)$ ]]; then
        stealthvm_profile_decode_name "${lc}" >/dev/null 2>&1 \
            || die_m "STEALTHVM_NESTED_VMX_MASK_PROFILE int '${in}' out of range (canonical 0..8)"
        int="${lc}"
    else
        int="$(stealthvm_profile_encode_int "${lc}")" \
            || die_m "unknown STEALTHVM_NESTED_VMX_MASK_PROFILE='${in}' (see lib/profile-env.sh stealthvm_profile_names: off|adl|adl-p|rpl|skx|skx-sp|icx|icx-sp|spr|spr-sp|genoa|bergamo|siena|turin...)"
    fi
    if (( int >= 5 )); then
        warn "STEALTHVM_NESTED_VMX_MASK_PROFILE='${in}' is an AMD profile (int ${int}); the Intel nested-VMX mask does not apply -> treating as off(0)"
        int=0
    fi
    printf '%s' "${int}"
}

fp_preflight() {
    [[ "${STEALTHVM_FASTPATH_ENABLE}" == "1" ]] || { log "disabled"; exit 0; }
    have install mktemp systemctl || die_m "need install/mktemp/systemctl"
    [[ -r "${TSC_ENV_FILE}" ]] || die_m "${TSC_ENV_FILE} missing; run modules/16-timing-hardening.sh first"
    local host_hz
    host_hz=$( set +u; . "${TSC_ENV_FILE}" >/dev/null 2>&1 || true; printf '%s' "${HOST_TSC_HZ:-}" )
    [[ "${host_hz}" =~ ^[0-9]+$ && "${host_hz}" -gt 0 ]] \
        || die_m "${TSC_ENV_FILE} missing numeric HOST_TSC_HZ"
    log "HOST_TSC_HZ=${host_hz} (sanity gate only; nested masks are persona-stable)"

    PROFILE_INT=$(fp_profile_to_int "${STEALTHVM_NESTED_VMX_MASK_PROFILE}")

    # AR-14 / F-04: this module shapes the Intel nested-VMX MSR mask only. The
    # mask profile comes from the standalone STEALTHVM_NESTED_VMX_MASK_PROFILE,
    # but the ACTIVE persona is owned by /opt/stealthvm/profile-env (written by
    # modules/00). Read its int so AMD/sub-model personas no longer trip a
    # hardcoded Intel-only table. stealthvm.conf documents that the two MUST stay
    # in lockstep ("Mismatch is itself a fingerprint ... MUST match
    # STEALTHVM_PROFILE_INT"); we do NOT auto-rewrite the override (a source-
    # unification change, out of scope), only refuse incoherent input. If
    # profile-env is absent (24 run before 00/11) the check is skipped.
    local pe pe_int=""
    pe="${STEALTHVM_PROFILE_ENV_FILE:-${STEALTHVM_PREFIX}/profile-env}"
    if [[ -r "${pe}" ]]; then
        pe_int=$( set +u; . "${pe}" >/dev/null 2>&1 || true; printf '%s' "${STEALTHVM_PROFILE_INT:-}" )
    fi
    if [[ "${pe_int}" =~ ^(0|[1-9][0-9]*)$ ]] && (( pe_int >= 5 )); then
        # Active persona is AMD: the Intel nested-VMX mask does not apply. No-op
        # cleanly (F-04) instead of dying with a bogus "mismatch" just because
        # the mask override still carries its Intel default.
        log "active persona int=${pe_int} is AMD; Intel nested-VMX mask is a no-op (forcing off/0)"
        PROFILE_INT=0
    elif [[ "${PROFILE_INT}" -ne 0 && "${pe_int}" =~ ^(0|[1-9][0-9]*)$ && "${pe_int}" != "${PROFILE_INT}" ]]; then
        die_m "STEALTHVM_NESTED_VMX_MASK_PROFILE='${STEALTHVM_NESTED_VMX_MASK_PROFILE}' (int ${PROFILE_INT}) 가 활성 ${pe} 의 STEALTHVM_PROFILE_INT=${pe_int} 와 충돌합니다. 두 값을 lockstep 로 맞추거나(STEALTHVM_PROFILE 에 일치) 이 오버라이드를 제거하세요."
    fi

    case "${STEALTHVM_FASTPATH_SHAPE_ENABLED}" in
        0|1) ;;
        *)   die_m "STEALTHVM_FASTPATH_SHAPE_ENABLED must be 0 or 1" ;;
    esac

    if [[ "${KVM_PATCH}" == "true" ]]; then
        [[ -d "${KVM_SRC_DIR}/arch/x86/kvm" ]] || die_m "bad KVM_SRC_DIR"
        have patch make depmod install || die_m "need patch/make/depmod/install"
        local p
        for p in "${PATCHES[@]}"; do
            [[ -r "${PATCH_DIR}/${p}" ]] || die_m "missing patch: ${p}"
        done
    fi
}

# AR-30: patches THIS run applied, so a later failure can roll them back and
# leave the kernel source tree as we found it (transaction semantics). Reversed
# in LIFO order.
FP_APPLIED_PATCHES=()
fp_rollback_applied() {
    local tree="${KVM_SRC_DIR}" idx rp
    for (( idx=${#FP_APPLIED_PATCHES[@]}-1; idx>=0; idx-- )); do
        rp="${FP_APPLIED_PATCHES[idx]}"
        if ( cd "${tree}" && patch -p1 -R --forward < "${PATCH_DIR}/${rp}" ); then
            log "rolled back: ${rp}"
        else
            warn "ROLLBACK INCOMPLETE for ${rp} — tree may be dirty; inspect ${tree}"
        fi
    done
    FP_APPLIED_PATCHES=()
}

fp_apply_patches() {
    [[ "${KVM_PATCH}" == "true" ]] || { log "KVM_PATCH=false; skip"; return 0; }
    local tree="${KVM_SRC_DIR}" p pf applied=0
    FP_APPLIED_PATCHES=()
    for p in "${PATCHES[@]}"; do
        pf="${PATCH_DIR}/${p}"
        if ( cd "${tree}" && patch -p1 --dry-run --silent < "${pf}" ); then
            # AR-30: a REAL-apply failure after a passing dry-run must STOP the
            # transaction. Previously it was swallowed by `&& applied=...` (the
            # left side of an && list is exempt from set -e), so the loop went on
            # to build+install a partially-patched tree. Now: on real failure,
            # roll back everything this run applied and die with the tree intact.
            if ( cd "${tree}" && patch -p1 < "${pf}" ); then
                FP_APPLIED_PATCHES+=("${p}")
                applied=$(( applied + 1 ))
                log "applied: ${p}"
            else
                warn "real apply failed though dry-run passed: ${p} — rolling back"
                fp_rollback_applied
                die_m "patch apply failed: ${p} (rolled back; original tree preserved)"
            fi
        elif ( cd "${tree}" && patch -p1 -R --dry-run --silent < "${pf}" ); then
            log "already applied: ${p}"
        else
            fp_rollback_applied
            die_m "patch dry-run failed: ${p} (rolled back; original tree preserved)"
        fi
    done
    (( applied > 0 )) || return 0
    # AR-30: a build failure must also abort BEFORE install so a half-built or
    # stale module set is never copied into /lib/modules; roll back first.
    if ! ( cd "${tree}" && make -C "${tree}" M=arch/x86/kvm modules -j"$(nproc)" ); then
        fp_rollback_applied
        die_m "kvm module build failed — rolled back; not installing"
    fi
    install -D -m 0644 "${tree}/arch/x86/kvm/kvm.ko" "/lib/modules/$(uname -r)/updates/kvm.ko"
    [[ -r "${tree}/arch/x86/kvm/kvm-intel.ko" ]] && \
        install -D -m 0644 "${tree}/arch/x86/kvm/kvm-intel.ko" "/lib/modules/$(uname -r)/updates/kvm-intel.ko"
    depmod -a "$(uname -r)"
    warn "reboot required to load patched kvm modules"
}

fp_write_env() {
    local tmp
    install -d -m 0755 -o root -g root "$(dirname "${FASTPATH_ENV_FILE}")"
    tmp=$(mktemp "${FASTPATH_ENV_FILE}.XXXXXX")
    chmod 0600 "${tmp}"; chown root:root "${tmp}" 2>/dev/null || true
    cat > "${tmp}" <<EOF
# Generated by modules/24-fastpath-nested.sh @ $(date -u +%Y-%m-%dT%H:%M:%SZ)
# Persona-stable constants (NOT seed-derived); 0600 for mode-parity.
STEALTHVM_FASTPATH_SHAPE_ENABLED=${STEALTHVM_FASTPATH_SHAPE_ENABLED}
# F-13: record the RESOLVED INTEGER under a distinct name so it no longer
# collides semantically with the conf knob STEALTHVM_NESTED_VMX_MASK_PROFILE
# (an operator-facing SELECTOR: a profile name OR an int). The int sink that
# module 29 compares and the apply script pushes is _INT; the name stays _NAME.
STEALTHVM_NESTED_VMX_MASK_PROFILE_INT=${PROFILE_INT}
STEALTHVM_NESTED_VMX_MASK_PROFILE_NAME=${STEALTHVM_NESTED_VMX_MASK_PROFILE}
EOF
    install -m 0600 -o root -g root "${tmp}" "${FASTPATH_ENV_FILE}"
    rm -f "${tmp}"
    log "wrote ${FASTPATH_ENV_FILE} (0600 root:root)"
}

fp_install_systemd() {
    cat > "${APPLY_DST}" <<'EOT'
#!/usr/bin/env bash
set -Eeuo pipefail
FASTPATH_ENV_FILE="${FASTPATH_ENV_FILE:-/opt/stealthvm/fastpath-env}"
[[ -r "${FASTPATH_ENV_FILE}" ]] || { echo "[fastpath-apply] FATAL cannot read ${FASTPATH_ENV_FILE}" >&2; exit 1; }
chmod 0600 "${FASTPATH_ENV_FILE}" 2>/dev/null || true
chown root:root "${FASTPATH_ENV_FILE}" 2>/dev/null || true
# shellcheck disable=SC1090
source "${FASTPATH_ENV_FILE}"
: "${STEALTHVM_FASTPATH_SHAPE_ENABLED:?}"
: "${STEALTHVM_NESTED_VMX_MASK_PROFILE_INT:?}"
[[ -d /sys/module/kvm       ]] || modprobe kvm       || true
[[ -d /sys/module/kvm_intel ]] || modprobe kvm_intel || true
if [[ -w /sys/module/kvm_intel/parameters/stealthvm_fastpath_shape_enabled ]]; then
    printf '%s' "${STEALTHVM_FASTPATH_SHAPE_ENABLED}" \
        > /sys/module/kvm_intel/parameters/stealthvm_fastpath_shape_enabled
fi
if [[ -w /sys/module/kvm_intel/parameters/stealthvm_nested_vmx_mask_profile ]]; then
    printf '%s' "${STEALTHVM_NESTED_VMX_MASK_PROFILE_INT}" \
        > /sys/module/kvm_intel/parameters/stealthvm_nested_vmx_mask_profile
fi
unset STEALTHVM_FASTPATH_SHAPE_ENABLED STEALTHVM_NESTED_VMX_MASK_PROFILE_INT STEALTHVM_NESTED_VMX_MASK_PROFILE_NAME
exit 0
EOT
    chmod 0750 "${APPLY_DST}"; chown root:root "${APPLY_DST}"

    cat > "${UNIT_DST}" <<EOT
[Unit]
Description=StealthVM R9 D1 - VMX fastpath gating + nested VMX MSR mask
DefaultDependencies=no
After=systemd-modules-load.service local-fs.target stealthvm-rdtsc-shape.service
Before=libvirtd.service
ConditionPathExists=${FASTPATH_ENV_FILE}

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${APPLY_DST}
ProtectSystem=strict
ReadWritePaths=/sys/module/kvm/parameters /sys/module/kvm_intel/parameters
ReadOnlyPaths=${FASTPATH_ENV_FILE}
NoNewPrivileges=yes
LockPersonality=yes
MemoryDenyWriteExecute=yes
CapabilityBoundingSet=CAP_SYS_MODULE
UMask=0077

[Install]
WantedBy=multi-user.target
EOT
    systemctl daemon-reload
    systemctl enable stealthvm-fastpath-nested.service >/dev/null 2>&1 || warn "enable failed"
    log "installed ${UNIT_DST}"
}

fp_summary() {
    {
        printf 'module: %s\n'                     "${MODULE_NAME}"
        printf 'timestamp: %s\n'                  "$(date -Iseconds)"
        printf 'KVM_PATCH=%s\n'                   "${KVM_PATCH}"
        printf 'STEALTHVM_FASTPATH_SHAPE_ENABLED=%s\n' "${STEALTHVM_FASTPATH_SHAPE_ENABLED}"
        printf 'STEALTHVM_NESTED_VMX_MASK_PROFILE=%s (int=%s)\n' \
               "${STEALTHVM_NESTED_VMX_MASK_PROFILE}" "${PROFILE_INT}"
        printf 'fastpath_env=%s (0600)\n'         "${FASTPATH_ENV_FILE}"
        printf 'systemd_unit=%s\n'                "${UNIT_DST}"
        printf 'apply_script=%s\n'                "${APPLY_DST}"
        printf 'patches=%s\n'                     "${PATCHES[*]}"
    } > "${SUMMARY_FILE}"
    chmod 0600 "${SUMMARY_FILE}"
    log "summary at ${SUMMARY_FILE}"
}

main() {
    log "begin"
    fp_preflight
    fp_apply_patches
    fp_write_env
    fp_install_systemd
    fp_summary
    log "done"
}

main "$@"
