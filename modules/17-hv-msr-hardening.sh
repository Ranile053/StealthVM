#!/usr/bin/env bash
# modules/17-hv-msr-hardening.sh
# StealthVM R6.1 D2-hv-msr-shape orchestrator.
#
# R6.1 fixes merged over R6:
#   BLOCKER 3 : TSC frequency derived from /opt/stealthvm/tsc-env (module 16
#               output), not from a module-local CPUID 0x16 call. Single
#               authority for TSC rate across D1/D2/06.
#   RESHAPE 1 : hypercall-page-fixed-hash - the per-seed stub assembly lives
#               in patches/kvm/hv-msr-shape.patch. Module 17 feeds
#               STEALTHVM_SEED to the kernel via a sysfs write (not modprobe).
#   RESHAPE 2 : modprobe-salt-leak - stealthvm_hv_partition_salt is written
#               to /etc/stealthvm/hv-salt (0400 root) and pushed into
#               /sys/module/kvm/parameters/* by stealthvm-hv-salt.service.
#               The modprobe conf stays 0600 and NEVER contains the salt.
#
# Library mode: STEALTHVM_LIB=1 source modules/17-hv-msr-hardening.sh

set -Eeuo pipefail

STEALTHVM_ROOT="${STEALTHVM_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
# shellcheck source=../lib/common.sh
. "${STEALTHVM_ROOT}/lib/common.sh"

MODULE_NAME="17-hv-msr-hardening"
MODULE_TAG="[hv-msr]"

log()  { printf '%s %s %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*"; }
warn() { printf '%s %s WARN %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*" >&2; }
die()  { printf '%s %s FATAL %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*" >&2; exit "${2:-1}"; }
have() { local _c; for _c in "$@"; do command -v "$_c" >/dev/null 2>&1 || return 1; done; }

: "${STEALTHVM_HV_ENABLE:=1}"
: "${STEALTHVM_HV_PARTITION_SALT:=auto}"
: "${STEALTHVM_HV_TSC_FREQ_HZ:=auto}"
: "${STEALTHVM_HV_APIC_FREQ_HZ:=auto}"
: "${STEALTHVM_HV_GUEST_OS_ID_STRICT:=1}"
: "${STEALTHVM_HV_HYPERCALL_STUB_STYLE:=microsoft}"
: "${STEALTHVM_HV_VP_INDEX_SHAPE:=crc32c}"
: "${STEALTHVM_HV_REF_TSC_RECOMPUTE:=1}"
: "${STEALTHVM_HV_NESTED_TLFS5:=1}"
: "${KVM_PATCH:=false}"
: "${KVM_SRC_DIR:=/usr/src/linux-stealthvm}"
: "${STEALTHVM_RUN_DIR:=/var/lib/stealthvm/run}"
: "${STEALTHVM_SEED:?STEALTHVM_SEED must be set in stealthvm.conf (operator-provided; no module auto-generates it) -- AR-15}"

: "${STEALTHVM_PREFIX:=/opt/stealthvm}"
: "${TSC_ENV_FILE:=${STEALTHVM_PREFIX}/tsc-env}"

MODPROBE_CONF="/etc/modprobe.d/kvm-stealthvm.conf"
SALT_DIR="/etc/stealthvm"
SALT_FILE="${SALT_DIR}/hv-salt"
SEED_FILE="${SALT_DIR}/hv-seed"
# F-01: resolve the bundled unit + apply script from templates/, the same
# convention every other module uses (cf. module 19's templates/rdtsc/...). The
# previous etc/systemd/system/... and usr/local/sbin/... layout does not exist
# anywhere in the repo, so hv_preflight's AR-20 bundle check (and
# hv_install_systemd_oneshot) died on every run with "required bundle file
# missing/unreadable", making the whole HV MSR module non-startable.
SYSTEMD_UNIT_SRC="${STEALTHVM_ROOT}/templates/systemd/stealthvm-hv-salt.service"
SYSTEMD_UNIT_DST="/etc/systemd/system/stealthvm-hv-salt.service"
APPLY_SCRIPT_SRC="${STEALTHVM_ROOT}/templates/hv-salt/stealthvm-hv-salt-apply"
APPLY_SCRIPT_DST="/usr/local/sbin/stealthvm-hv-salt-apply"
PATCH_FILE="${STEALTHVM_ROOT}/patches/kvm/hv-msr-shape.patch"
SUMMARY_FILE="${STEALTHVM_RUN_DIR}/${MODULE_NAME}.summary"

mkdir -p "${STEALTHVM_RUN_DIR}"

# ---------------------------------------------------------------------------
# BLOCKER 3 fix: HOST_TSC_HZ from module 16 is the single authority.
# ---------------------------------------------------------------------------
hv_derive_salt() {
    local raw
    raw=$(printf '%s|hv_msr' "${STEALTHVM_SEED}" | sha256sum | awk '{print $1}')
    printf '0x%s' "${raw:0:16}"
}

hv_read_host_tsc_hz() {
    if [[ ! -r "${TSC_ENV_FILE}" ]]; then
        die "${TSC_ENV_FILE} missing; run modules/16-timing-hardening.sh before module 17"
    fi
    local host_tsc_hz
    # shellcheck disable=SC1090
    host_tsc_hz=$(
        unset HOST_TSC_HZ
        set +u
        . "${TSC_ENV_FILE}" >/dev/null 2>&1 || true
        printf '%s' "${HOST_TSC_HZ:-}"
    )
    if [[ -z "${host_tsc_hz}" || ! "${host_tsc_hz}" =~ ^[0-9]+$ ]]; then
        die "${TSC_ENV_FILE} did not export a numeric HOST_TSC_HZ (module 16 output malformed)"
    fi
    if (( host_tsc_hz == 0 )); then
        die "${TSC_ENV_FILE} exports HOST_TSC_HZ=0 (module 16 bug; rerun it)"
    fi
    printf '%s' "${host_tsc_hz}"
}

hv_resolve_apic_freq_hz() {
    if [[ "${STEALTHVM_HV_APIC_FREQ_HZ}" != "auto" ]]; then
        printf '%s' "${STEALTHVM_HV_APIC_FREQ_HZ}"
        return 0
    fi
    printf '1000000000'
}

hv_resolve_tsc_freq_hz() {
    if [[ "${STEALTHVM_HV_TSC_FREQ_HZ}" != "auto" ]]; then
        printf '%s' "${STEALTHVM_HV_TSC_FREQ_HZ}"
        return 0
    fi
    hv_read_host_tsc_hz
}

# ---------------------------------------------------------------------------
# Preflight
# ---------------------------------------------------------------------------
hv_preflight() {
    log "preflight: checking host environment"
    [[ "${STEALTHVM_HV_ENABLE}" == "1" ]] || { log "disabled, skipping"; exit 0; }

    [[ -r /sys/module/kvm/parameters/ignore_msrs ]] \
        || die "kvm module not loaded; load it (module 01) before running module 17"
    local ignore
    ignore=$(cat /sys/module/kvm/parameters/ignore_msrs)
    [[ "${ignore}" == "N" || "${ignore}" == "0" ]] \
        || warn "ignore_msrs is '${ignore}', expected 0/N (architecture #GP default)"

    modprobe -n crc32c_generic >/dev/null 2>&1 || modprobe -n crc32c-intel >/dev/null 2>&1 \
        || die "crc32c kernel module not available; VP_INDEX shaping requires it"

    # Cross-check against module 16 authority.
    local tsc_hz host_tsc_hz diff tol
    tsc_hz=$(hv_resolve_tsc_freq_hz)
    host_tsc_hz=$(hv_read_host_tsc_hz)
    tol=10000
    diff=$(( tsc_hz - host_tsc_hz )); diff=${diff#-}
    if (( diff > tol )); then
        die "STEALTHVM_HV_TSC_FREQ_HZ=${tsc_hz} disagrees with HOST_TSC_HZ=${host_tsc_hz} (diff=${diff} Hz, tol=${tol}); unset STEALTHVM_HV_TSC_FREQ_HZ or rerun module 16"
    fi

    # AR-20: validate EVERY deployment input this module installs BEFORE the
    # first host write. These checks previously lived in
    # hv_install_systemd_oneshot (step 4 of main), by which point
    # hv_write_salt_secret and hv_write_modprobe_conf had already replaced the
    # secret files and the shared modprobe conf; a bundle that omitted these
    # sources left a half-applied install on the host. Fail here, before any
    # mutation, so a missing input aborts with the host untouched.
    [[ -f "${SYSTEMD_UNIT_SRC}" && -r "${SYSTEMD_UNIT_SRC}" ]] \
        || die "required bundle file missing/unreadable (install aborted before any write): ${SYSTEMD_UNIT_SRC}"
    [[ -f "${APPLY_SCRIPT_SRC}" && -r "${APPLY_SCRIPT_SRC}" ]] \
        || die "required bundle file missing/unreadable (install aborted before any write): ${APPLY_SCRIPT_SRC}"

    if [[ "${KVM_PATCH}" == "true" ]]; then
        [[ -d "${KVM_SRC_DIR}/arch/x86/kvm" ]] \
            || die "KVM_PATCH=true but ${KVM_SRC_DIR} is not a kernel source tree"
        [[ -r "${PATCH_FILE}" ]] || die "patch file not found: ${PATCH_FILE}"
        have patch || die "'patch' command missing"
        have make  || die "'make' command missing"
    fi
}

# ---------------------------------------------------------------------------
# Write modprobe conf (NON-SECRET params only). Strip legacy salt lines.
# ---------------------------------------------------------------------------
hv_write_modprobe_conf() {
    # SV-R23: every option emitted here is a patch-only stealthvm_hv_* param
    # that exists ONLY in the StealthVM-patched kvm.ko (KVM_PATCH=true builds it
    # via modules/08-kvm-patch.sh). Writing them for a stock kvm.ko makes
    # `modprobe kvm` reject the whole options line and fail to load KVM. Gate
    # exactly as module 19 does; the salt/seed service still pushes secrets
    # post-load on a patched kernel.
    if [[ "${KVM_PATCH}" != "true" ]]; then
        log "KVM_PATCH=${KVM_PATCH}: skipping ${MODPROBE_CONF} (stock kvm.ko lacks stealthvm_hv_* params)"
        return 0
    fi
    local tsc_hz apic_hz guest_strict stub_style vp_shape ref_tsc tlfs5
    local crash_reset crash_v9_passthrough crash_log_ratelimit_sec
    local get_vp_idx guest_os_id_vendor_check
    local ipi_latency ipi_lat_ns_min ipi_lat_ns_max
    local ref_tsc_v9 stimer_persona synic_simp_v9
    local time_ref_partition vp_assist_full tlfs_v8

    # NOTE (R23 follow-up C): vp_assist_full (stealthvm_hv_vp_assist_full) and
    # guest_os_id_vendor_check (stealthvm_hv_guest_os_id_vendor_check) are now
    # WIRED kernel params -- their helpers in hv-persona-full.patch
    # (stealthvm_hv_fill_vp_assist_page / stealthvm_hv_guest_os_id_vendor_match)
    # have live call sites:
    #   * vp_assist_full=1: on HV_X64_MSR_VP_ASSIST_PAGE enable, reset only the
    #     KVM-owned TLFS v9 fields (apic_assist/vtl_entry_reason/synthetic timer)
    #     via kvm_vcpu_map, preserving the guest-owned nested-virt fields; 0 =
    #     exact upstream apic_assist-only clear.
    #   * guest_os_id_vendor_check=1: a non-zero HV_X64_MSR_GUEST_OS_ID write
    #     requires the partition to advertise "Microsoft Hv" in CPUID 0x40000000,
    #     #GP otherwise. It composes with (is independent of) the wired
    #     stealthvm_hv_guest_os_id_strict knob (guest_strict below); vendor_check=0
    #     preserves the strict-only behaviour.

    tsc_hz=$(hv_resolve_tsc_freq_hz)
    apic_hz=$(hv_resolve_apic_freq_hz)
    guest_strict="${STEALTHVM_HV_GUEST_OS_ID_STRICT}"

    case "${STEALTHVM_HV_HYPERCALL_STUB_STYLE}" in
        microsoft) stub_style=1 ;;
        kvm)       stub_style=0 ;;
        *) die "invalid STEALTHVM_HV_HYPERCALL_STUB_STYLE=${STEALTHVM_HV_HYPERCALL_STUB_STYLE}" ;;
    esac
    case "${STEALTHVM_HV_VP_INDEX_SHAPE}" in
        crc32c)   vp_shape=1 ;;
        identity) vp_shape=0 ;;
        *) die "invalid STEALTHVM_HV_VP_INDEX_SHAPE=${STEALTHVM_HV_VP_INDEX_SHAPE}" ;;
    esac
    ref_tsc="${STEALTHVM_HV_REF_TSC_RECOMPUTE}"
    tlfs5="${STEALTHVM_HV_NESTED_TLFS5}"

    # R19 F2: resolve the 13 additional kvm module_param_named knobs that
    # R18 F4 left as TODO.  Each knob reads STEALTHVM_HV_* from the environment
    # and falls back to the module_param default documented in
    # patches/kvm/hv-{crash-ctl,persona-full,reference-tsc,stimer-defaults,
    # synic-simp-siefp}.patch so an operator who does NOT set the env var in
    # stealthvm.conf still gets the kvm.ko-default behaviour spelled out in
    # /etc/modprobe.d/kvm-stealthvm.conf.
    crash_reset="${STEALTHVM_HV_CRASH_RESET:-1}"
    crash_v9_passthrough="${STEALTHVM_HV_CRASH_V9_PASSTHROUGH:-1}"
    crash_log_ratelimit_sec="${STEALTHVM_HV_CRASH_LOG_RATELIMIT_SEC:-60}"
    get_vp_idx="${STEALTHVM_HV_GET_VP_IDX:-1}"
    guest_os_id_vendor_check="${STEALTHVM_HV_GUEST_OS_ID_VENDOR_CHECK:-1}"
    ipi_latency="${STEALTHVM_HV_IPI_LATENCY:-1}"
    # R20 F3 introduced STEALTHVM_HV_IPI_LAT_NS_{MIN,MAX} to match the
    # kernel param names stealthvm_hv_ipi_lat_ns_{min,max} in
    # patches/kvm/hv-persona-full.patch, and kept the legacy R7.1 spelling
    # STEALTHVM_HV_IPI_LATENCY_NS_{MIN,MAX} as a one-release transitional
    # fallback.  R22 F5 removes that fallback (release-note documented in
    # docs/r22-release-notes.md): operators carrying the legacy names in a
    # hand-edited stealthvm.conf must now rename them or they fall through
    # to the kernel module_param defaults (500 ns / 2000 ns).  conf.example
    # has shipped the new names since R20 F3.
    ipi_lat_ns_min="${STEALTHVM_HV_IPI_LAT_NS_MIN:-500}"
    ipi_lat_ns_max="${STEALTHVM_HV_IPI_LAT_NS_MAX:-2000}"
    ref_tsc_v9="${STEALTHVM_HV_REF_TSC_V9:-1}"
    stimer_persona="${STEALTHVM_HV_STIMER_PERSONA:-0}"
    synic_simp_v9="${STEALTHVM_HV_SYNIC_SIMP_V9:-1}"
    time_ref_partition="${STEALTHVM_HV_TIME_REF_PARTITION:-1}"
    vp_assist_full="${STEALTHVM_HV_VP_ASSIST_FULL:-1}"
    # F-14: the R7.1 C2 TLFS-v8 override (stealthvm_hv_tlfs_v8) used to be
    # appended to a SEPARATE /etc/modprobe.d/stealthvm-hv.conf after main(),
    # splitting ownership of `options kvm stealthvm_hv_*` across two files. It is
    # a patch-only kvm param just like the rest, so fold it into this single
    # conf line (already KVM_PATCH-gated). Default 1 matches the former block.
    tlfs_v8="${STEALTHVM_HV_TLFS_V8:-1}"

    log "writing ${MODPROBE_CONF} (non-secret params; tsc=${tsc_hz} apic=${apic_hz})"

    # Strip legacy pre-R6.1 lines that leaked salt/seed into the conf.
    local existing=""
    if [[ -r "${MODPROBE_CONF}" ]]; then
        existing=$(grep -vE 'stealthvm_hv_(partition_salt|seed)=' "${MODPROBE_CONF}" \
                   | grep -v 'stealthvm_hv_' || true)
    fi

    local tmp
    tmp=$(mktemp)
    {
        [[ -n "${existing}" ]] && printf '%s\n' "${existing}"
        cat <<EOF
# StealthVM R6.1 D2-hv-msr-shape (module 17) parameters - do not hand-edit.
# NOTE: stealthvm_hv_partition_salt and stealthvm_hv_seed are secrets and are
# NOT written here; they are stuffed into /sys/module/kvm/parameters/* by
# stealthvm-hv-salt.service at boot. Mode 0600 so even the non-secret knobs
# are not world-readable, in case a future param becomes sensitive.
options kvm stealthvm_hv_enable=1 stealthvm_hv_tsc_freq_hz=${tsc_hz} stealthvm_hv_apic_freq_hz=${apic_hz} stealthvm_hv_guest_os_id_strict=${guest_strict} stealthvm_hv_hypercall_microsoft=${stub_style} stealthvm_hv_vp_index_crc=${vp_shape} stealthvm_hv_ref_tsc_recompute=${ref_tsc} stealthvm_hv_tlfs5=${tlfs5} stealthvm_hv_crash_reset=${crash_reset} stealthvm_hv_crash_v9_passthrough=${crash_v9_passthrough} stealthvm_hv_crash_log_ratelimit_sec=${crash_log_ratelimit_sec} stealthvm_hv_get_vp_idx=${get_vp_idx} stealthvm_hv_guest_os_id_vendor_check=${guest_os_id_vendor_check} stealthvm_hv_ipi_latency=${ipi_latency} stealthvm_hv_ipi_lat_ns_min=${ipi_lat_ns_min} stealthvm_hv_ipi_lat_ns_max=${ipi_lat_ns_max} stealthvm_hv_ref_tsc_v9=${ref_tsc_v9} stealthvm_hv_stimer_persona=${stimer_persona} stealthvm_hv_synic_simp_v9=${synic_simp_v9} stealthvm_hv_time_ref_partition=${time_ref_partition} stealthvm_hv_vp_assist_full=${vp_assist_full} stealthvm_hv_tlfs_v8=${tlfs_v8}
EOF
    } > "${tmp}"
    install -m 0600 -o root -g root "${tmp}" "${MODPROBE_CONF}"
    rm -f "${tmp}"
}

# ---------------------------------------------------------------------------
# Write salt and seed as secrets (/etc/stealthvm/*, mode 0400 root)
# and install the systemd oneshot + apply script.
# ---------------------------------------------------------------------------
hv_write_salt_secret() {
    local salt
    if [[ "${STEALTHVM_HV_PARTITION_SALT}" == "auto" ]]; then
        salt=$(hv_derive_salt)
    else
        salt="${STEALTHVM_HV_PARTITION_SALT}"
    fi
    [[ "${salt}" =~ ^0x[0-9a-fA-F]{1,16}$ ]] \
        || die "STEALTHVM_HV_PARTITION_SALT='${salt}' must match ^0x[0-9a-fA-F]{1,16}$"

    install -d -m 0700 -o root -g root "${SALT_DIR}"

    local tmp
    tmp=$(mktemp "${SALT_FILE}.XXXXXX")
    printf '%s\n' "${salt}" >"${tmp}"
    install -m 0400 -o root -g root "${tmp}" "${SALT_FILE}"
    rm -f "${tmp}"
    log "wrote ${SALT_FILE} (mode 0400 root:root)"

    tmp=$(mktemp "${SEED_FILE}.XXXXXX")
    printf '%s\n' "${STEALTHVM_SEED}" >"${tmp}"
    install -m 0400 -o root -g root "${tmp}" "${SEED_FILE}"
    rm -f "${tmp}"
    log "wrote ${SEED_FILE} (mode 0400 root:root)"

    export STEALTHVM_HV_PARTITION_SALT="${salt}"
}

hv_install_systemd_oneshot() {
    [[ -r "${SYSTEMD_UNIT_SRC}" ]] \
        || die "${SYSTEMD_UNIT_SRC} missing from bundle"
    [[ -r "${APPLY_SCRIPT_SRC}" ]] \
        || die "${APPLY_SCRIPT_SRC} missing from bundle"

    install -m 0700 -o root -g root "${APPLY_SCRIPT_SRC}" "${APPLY_SCRIPT_DST}"
    install -m 0644 -o root -g root "${SYSTEMD_UNIT_SRC}" "${SYSTEMD_UNIT_DST}"

    if have systemctl; then
        systemctl daemon-reload
        systemctl enable stealthvm-hv-salt.service >/dev/null 2>&1 || true
        if [[ -w /sys/module/kvm/parameters/stealthvm_hv_partition_salt ]]; then
            systemctl start stealthvm-hv-salt.service || \
                warn "stealthvm-hv-salt.service start failed (will retry at boot)"
        else
            warn "sysfs params not writable yet; rebuild KVM (patched) then reboot to apply"
        fi
    else
        warn "systemctl missing; salt will not be applied automatically"
    fi
}

# ---------------------------------------------------------------------------
# Patch application
# ---------------------------------------------------------------------------
hv_apply_patch() {
    [[ "${KVM_PATCH}" == "true" ]] || { log "KVM_PATCH=false, skipping kernel patch"; return 0; }

    local tree="${KVM_SRC_DIR}"
    log "applying hv-msr-shape.patch to ${tree}"

    if ( cd "${tree}" && patch -p1 --dry-run --silent < "${PATCH_FILE}" ) \
       && ! ( cd "${tree}" && patch -p1 -R --dry-run --silent < "${PATCH_FILE}" ); then
        ( cd "${tree}" && patch -p1 < "${PATCH_FILE}" )
    elif ( cd "${tree}" && patch -p1 -R --dry-run --silent < "${PATCH_FILE}" ); then
        log "patch already applied, skipping"
        return 0
    else
        die "patch dry-run failed; refresh hv-msr-shape.patch"
    fi

    log "rebuilding kvm modules"
    ( cd "${tree}" && make -C "${tree}" M=arch/x86/kvm modules -j"$(nproc)" )

    log "installing kvm modules"
    install -D -m 0644 "${tree}/arch/x86/kvm/kvm.ko"       "/lib/modules/$(uname -r)/updates/kvm.ko"
    [[ -r "${tree}/arch/x86/kvm/kvm-intel.ko" ]] \
        && install -D -m 0644 "${tree}/arch/x86/kvm/kvm-intel.ko" "/lib/modules/$(uname -r)/updates/kvm-intel.ko"
    [[ -r "${tree}/arch/x86/kvm/kvm-amd.ko" ]] \
        && install -D -m 0644 "${tree}/arch/x86/kvm/kvm-amd.ko"   "/lib/modules/$(uname -r)/updates/kvm-amd.ko"
    depmod -a "$(uname -r)"
    warn "reboot required to load patched kvm modules (StealthVM never auto-reboots)"
}

hv_postflight_summary() {
    {
        printf 'module: %s\n' "${MODULE_NAME}"
        printf 'timestamp: %s\n' "$(date -Iseconds)"
        printf 'STEALTHVM_HV_ENABLE=%s\n'                "${STEALTHVM_HV_ENABLE}"
        printf 'STEALTHVM_HV_PARTITION_SALT=<redacted-secret-at-%s>\n' "${SALT_FILE}"
        printf 'STEALTHVM_HV_TSC_FREQ_HZ=%s\n'           "$(hv_resolve_tsc_freq_hz)"
        printf 'STEALTHVM_HV_APIC_FREQ_HZ=%s\n'          "$(hv_resolve_apic_freq_hz)"
        printf 'STEALTHVM_HV_GUEST_OS_ID_STRICT=%s\n'    "${STEALTHVM_HV_GUEST_OS_ID_STRICT}"
        printf 'STEALTHVM_HV_HYPERCALL_STUB_STYLE=%s\n'  "${STEALTHVM_HV_HYPERCALL_STUB_STYLE}"
        printf 'STEALTHVM_HV_VP_INDEX_SHAPE=%s\n'        "${STEALTHVM_HV_VP_INDEX_SHAPE}"
        printf 'STEALTHVM_HV_REF_TSC_RECOMPUTE=%s\n'     "${STEALTHVM_HV_REF_TSC_RECOMPUTE}"
        printf 'STEALTHVM_HV_NESTED_TLFS5=%s\n'          "${STEALTHVM_HV_NESTED_TLFS5}"
        printf 'KVM_PATCH=%s\n'                          "${KVM_PATCH}"
    } > "${SUMMARY_FILE}"
    log "summary at ${SUMMARY_FILE}"
}

if [[ "${STEALTHVM_LIB:-0}" == "1" ]]; then
    STEALTHVM_HV_MSR_LIB=1
    export STEALTHVM_HV_MSR_LIB
    export -f hv_derive_salt hv_read_host_tsc_hz hv_resolve_apic_freq_hz hv_resolve_tsc_freq_hz
    return 0 2>/dev/null || exit 0
fi

# ---------------------------------------------------------------------------
# AR-20: atomic backup/restore for the reversible host writes. The three files
# this module replaces (secret salt, secret seed, shared modprobe conf) plus
# the two install targets are snapshotted before the first write; if any write
# through hv_install_systemd_oneshot fails the previous contents are restored
# (or a newly-created file is removed) so no half-applied state survives. The
# transaction is committed before hv_apply_patch, which is forward-only (a
# kernel rebuild cannot be auto-reverted and the module never auto-reboots).
# ---------------------------------------------------------------------------
HV_BACKUP_DIR=""
HV_COMMITTED=0
HV_TXN_FILES=()

hv_txn_begin() {
    HV_BACKUP_DIR=$(mktemp -d "${STEALTHVM_RUN_DIR}/${MODULE_NAME}.txn.XXXXXX")
    HV_COMMITTED=0
    HV_TXN_FILES=()
}

hv_txn_track() {
    local path="$1" b
    HV_TXN_FILES+=("${path}")
    b="${HV_BACKUP_DIR}/$(printf '%s' "${path}" | tr '/' '_')"
    if [[ -e "${path}" ]]; then
        cp -a "${path}" "${b}"
    else
        : >"${b}.ABSENT"
    fi
}

hv_txn_rollback() {
    [[ -n "${HV_BACKUP_DIR}" && -d "${HV_BACKUP_DIR}" ]] || return 0
    local path b
    warn "install failed before commit; restoring previous host state"
    for path in ${HV_TXN_FILES[@]+"${HV_TXN_FILES[@]}"}; do
        b="${HV_BACKUP_DIR}/$(printf '%s' "${path}" | tr '/' '_')"
        if [[ -e "${b}.ABSENT" ]]; then
            rm -f "${path}"
        elif [[ -e "${b}" ]]; then
            cp -a "${b}" "${path}"
        fi
    done
}

hv_txn_commit() {
    HV_COMMITTED=1
}

hv_on_exit() {
    local rc=$?
    if (( HV_COMMITTED == 0 )); then
        hv_txn_rollback || true
    fi
    [[ -n "${HV_BACKUP_DIR}" && -d "${HV_BACKUP_DIR}" ]] && rm -rf "${HV_BACKUP_DIR}"
    return "${rc}"
}

main() {
    log "begin"
    hv_preflight

    # AR-20: all inputs validated above; now snapshot every file we replace and
    # arm the rollback before the first write.
    hv_txn_begin
    trap hv_on_exit EXIT
    hv_txn_track "${SALT_FILE}"
    hv_txn_track "${SEED_FILE}"
    hv_txn_track "${MODPROBE_CONF}"
    hv_txn_track "${APPLY_SCRIPT_DST}"
    hv_txn_track "${SYSTEMD_UNIT_DST}"

    hv_write_salt_secret
    hv_write_modprobe_conf
    hv_install_systemd_oneshot

    # AR-20: reversible writes all succeeded -- commit before the forward-only
    # kernel patch step so a later patch/build failure does not revert a valid
    # modprobe/secret install.
    hv_txn_commit

    hv_apply_patch
    hv_postflight_summary
    log "done"
}

main "$@"

# F-14: the R7.1 C2 TLFS-v8 override (stealthvm_hv_tlfs_v8) is now emitted on the
# single `options kvm stealthvm_hv_*` line in hv_write_modprobe_conf (KVM_PATCH
# gated, regenerated idempotently via install -m 0600). The former second
# drop-in /etc/modprobe.d/stealthvm-hv.conf is retired so one module no longer
# splits `options kvm` ownership across two files. An upgrade from a release
# that shipped that file removes the now-redundant drop-in below.
_hv_legacy_conf="/etc/modprobe.d/stealthvm-hv.conf"
if [[ -e "${_hv_legacy_conf}" ]]; then
    if have sudo; then sudo rm -f "${_hv_legacy_conf}"; else rm -f "${_hv_legacy_conf}"; fi
    log "removed retired ${_hv_legacy_conf} (stealthvm_hv_tlfs_v8 folded into ${MODPROBE_CONF})"
fi
