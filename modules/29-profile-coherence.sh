#!/usr/bin/env bash
# modules/29-profile-coherence.sh -- StealthVM R10 D2
# Cross-module profile coherence gate. Runs after 24/28, before 30/31/06.
set -Eeuo pipefail
STEALTHVM_ROOT="${STEALTHVM_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
# shellcheck source=../lib/common.sh
. "${STEALTHVM_ROOT}/lib/common.sh"
MODULE_NAME="29-profile-coherence"
MODULE_TAG="[coherence]"
log()   { printf '%s %s %s\n'       "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*"; }
warn()  { printf '%s %s WARN  %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*" >&2; }
die_m() { printf '%s %s FATAL %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*" >&2; exit "${2:-1}"; }
: "${STEALTHVM_PREFIX:=/opt/stealthvm}"
: "${STEALTHVM_RUN_DIR:=/var/lib/stealthvm/run}"
: "${STEALTHVM_COHERENCE_ENABLE:=1}"
# SV-058: when STEALTHVM_COHERENCE_STRICT=1, a check that cannot verify its
# input (e.g. the SMBIOS chipset check with no smbios-env / empty / unknown
# chipset) is treated as a hard failure (die) instead of a reported-incomplete
# pass. Default 0 preserves install compatibility (no module currently writes
# smbios-env), but the result is recorded honestly as INCOMPLETE rather than OK.
: "${STEALTHVM_COHERENCE_STRICT:=0}"
PROFILE_ENV_FILE="${STEALTHVM_PREFIX}/profile-env"
FASTPATH_ENV_FILE="${STEALTHVM_PREFIX}/fastpath-env"
SIDECHAN_ENV_FILE="${STEALTHVM_PREFIX}/sidechan-env"
SMBIOS_ENV_FILE="${STEALTHVM_PREFIX}/smbios-env"
COHERENCE_ENV_FILE="${STEALTHVM_PREFIX}/coherence-env"
PROFILE_CORPUS="${STEALTHVM_ROOT}/templates/sidechan/profile-corpus.sh"
PROCBASED_CORPUS="${STEALTHVM_ROOT}/templates/sidechan/procbased-ctls2-corpus.sh"
SIDECHAN_PATCH="${STEALTHVM_ROOT}/patches/kvm/sidechan-msrs.patch"
NESTED_PATCH="${STEALTHVM_ROOT}/patches/kvm/nested-vmx-msr-mask.patch"
NESTED_SPR_PATCH="${STEALTHVM_ROOT}/patches/kvm/nested-vmx-msr-mask-spr.patch"
SUMMARY_FILE="${STEALTHVM_RUN_DIR}/${MODULE_NAME}.summary"
declare -A CHIPSET_OK=(
    [z690]='adl' [z790]='adl' [b760]='adl' [q670]='adl' [w680]='adl' [h670]='adl'
    [c621]='skx' [c622]='skx' [c741]='icx' [c621a]='icx' [w790]='spr'
)
STEALTHVM_PROFILE_NAME=""; STEALTHVM_PROFILE_INT=0
# SV-058: checks that could not verify their input record a human-readable
# reason here instead of silently returning 0. A non-empty array downgrades
# the coherence verdict from OK to INCOMPLETE (co_write_env / co_summary).
declare -a CO_INCOMPLETE=()
mkdir -p "${STEALTHVM_RUN_DIR}"
# Record an "incomplete" (could-not-verify) condition. Under strict mode this
# is promoted to a hard failure; otherwise it is logged loudly (never silent)
# and tracked so the written verdict is honest.
co_incomplete() {
    local reason="$1"
    if [[ "${STEALTHVM_COHERENCE_STRICT}" == "1" ]]; then
        die_m "INCOMPLETE (strict): ${reason}"
    fi
    CO_INCOMPLETE+=("${reason}")
    warn "INCOMPLETE: ${reason} (verdict will be recorded as incomplete; set STEALTHVM_COHERENCE_STRICT=1 to fail closed)"
}
co_preflight() {
    [[ "${STEALTHVM_COHERENCE_ENABLE}" == "1" ]] || { log "disabled"; exit 0; }
    [[ ${EUID:-$(id -u)} -eq 0 ]] || die_m "must run as root"
    [[ -r "${PROFILE_ENV_FILE}" ]] || die_m "${PROFILE_ENV_FILE} missing; run modules/11-cpuid-hardening.sh first"
    chmod 0600 "${PROFILE_ENV_FILE}" 2>/dev/null || true
    # shellcheck disable=SC1090
    source "${PROFILE_ENV_FILE}"
    : "${STEALTHVM_PROFILE_NAME:?missing STEALTHVM_PROFILE_NAME}"
    : "${STEALTHVM_PROFILE_INT:?missing STEALTHVM_PROFILE_INT}"
    case "${STEALTHVM_PROFILE_NAME}:${STEALTHVM_PROFILE_INT}" in
        adl:1|adl-p:1|rpl:1|rpl-s:1|skx:2|skx-sp:2|clx:2|clx-sp:2|icx:3|icx-sp:3|spr:4|spr-sp:4) ;;
        off:0) log "profile=off; coherence gate is a no-op"; exit 0 ;;
        *) die_m "profile-env name/int mismatch: ${STEALTHVM_PROFILE_NAME}/${STEALTHVM_PROFILE_INT}" ;;
    esac
    log "source of truth: profile=${STEALTHVM_PROFILE_NAME} int=${STEALTHVM_PROFILE_INT}"
}
co_check_fastpath_env() {
    [[ -r "${FASTPATH_ENV_FILE}" ]] || die_m "${FASTPATH_ENV_FILE} missing; run modules/24-fastpath-nested.sh first"
    local nested
    nested=$(set +u; . "${FASTPATH_ENV_FILE}" >/dev/null 2>&1 || true; printf '%s' "${STEALTHVM_NESTED_VMX_MASK_PROFILE:-}")
    [[ "${nested}" =~ ^[0-9]+$ ]] || die_m "nested_vmx_mask_profile='${nested}' not numeric"
    if (( nested != STEALTHVM_PROFILE_INT )); then die_m "m24 int=${nested} != m11 int=${STEALTHVM_PROFILE_INT}"; fi
    log "m24 nested_vmx_mask_profile=${nested} ok"
}
co_check_sidechan_env() {
    [[ -r "${SIDECHAN_ENV_FILE}" ]] || die_m "${SIDECHAN_ENV_FILE} missing; run modules/28-sidechan-msrs.sh first"
    local sc
    sc=$(set +u; . "${SIDECHAN_ENV_FILE}" >/dev/null 2>&1 || true; printf '%s' "${STEALTHVM_SIDECHAN_PROFILE_INT:-}")
    [[ "${sc}" =~ ^[0-9]+$ ]] || die_m "sidechan_profile_int='${sc}' not numeric"
    if (( sc != STEALTHVM_PROFILE_INT )); then die_m "m28 int=${sc} != m11 int=${STEALTHVM_PROFILE_INT}"; fi
    log "m28 sidechan_profile_int=${sc} ok"
}
co_check_smbios_chipset() {
    # SV-058: this check used to `return 0` (silent pass) whenever its input
    # was absent/empty/unknown. Because no module currently writes smbios-env,
    # that made the chipset/profile coherence check PERMANENTLY VACUOUS while
    # the overall gate still reported "ok" — a mismatch would never be caught
    # and the operator had no signal the check did nothing. Each
    # cannot-verify branch now routes through co_incomplete(): the verdict is
    # recorded as INCOMPLETE (or hard-fails under STEALTHVM_COHERENCE_STRICT=1),
    # never a silent success. A genuine incompatibility still hard-dies.
    if [[ ! -r "${SMBIOS_ENV_FILE}" ]]; then
        co_incomplete "chipset check: ${SMBIOS_ENV_FILE} missing (no module writes smbios-env; chipset/profile coherence UNVERIFIED)"
        return 0
    fi
    local chipset base_profile
    chipset=$(set +u; . "${SMBIOS_ENV_FILE}" >/dev/null 2>&1 || true; printf '%s' "${STEALTHVM_SMBIOS_CHIPSET:-}")
    if [[ -z "${chipset}" ]]; then
        co_incomplete "chipset check: STEALTHVM_SMBIOS_CHIPSET empty in ${SMBIOS_ENV_FILE} (UNVERIFIED)"
        return 0
    fi
    local allow="${CHIPSET_OK[${chipset,,}]:-}"
    if [[ -z "${allow}" ]]; then
        co_incomplete "chipset check: unknown chipset='${chipset}' not in CHIPSET_OK table (cannot confirm compatibility with profile='${STEALTHVM_PROFILE_NAME}')"
        return 0
    fi
    base_profile="${STEALTHVM_PROFILE_NAME%%-*}"
    if [[ ",${allow}" != *",${base_profile}"* ]]; then
        die_m "chipset='${chipset}' (allows [${allow}]) incompatible with profile='${STEALTHVM_PROFILE_NAME}'"
    fi
    log "m10 chipset='${chipset}' ok for profile='${STEALTHVM_PROFILE_NAME}'"
}
co_check_corpora() {
    [[ -r "${PROFILE_CORPUS}" ]] || die_m "missing ${PROFILE_CORPUS}"
    [[ -r "${PROCBASED_CORPUS}" ]] || die_m "missing ${PROCBASED_CORPUS}"
    [[ -r "${SIDECHAN_PATCH}" ]] || die_m "missing ${SIDECHAN_PATCH}"
    [[ -r "${NESTED_PATCH}" ]] || die_m "missing ${NESTED_PATCH}"
    local prof_u="${STEALTHVM_PROFILE_NAME^^}"; prof_u="${prof_u%%-*}"
    grep -Eq "STEALTHVM_ARCH_CAP_${prof_u}\\b" "${SIDECHAN_PATCH}" || die_m "${SIDECHAN_PATCH} missing STEALTHVM_ARCH_CAP_${prof_u}"
    if (( STEALTHVM_PROFILE_INT == 4 )); then
        if ! grep -Eq "STEALTHVM_NESTED_PROFILE_SPR\\b" "${NESTED_PATCH}" ; then
            [[ -r "${NESTED_SPR_PATCH}" ]] || die_m "profile=spr but no SPR patch"
            grep -Eq "STEALTHVM_NESTED_PROFILE_SPR\\b" "${NESTED_SPR_PATCH}" || die_m "${NESTED_SPR_PATCH} does not define SPR"
        fi
    else
        grep -Eq "STEALTHVM_NESTED_PROFILE_${prof_u}\\b" "${NESTED_PATCH}" || die_m "${NESTED_PATCH} missing STEALTHVM_NESTED_PROFILE_${prof_u}"
    fi
    log "corpora ok for profile=${STEALTHVM_PROFILE_NAME}"
}
co_check_sysfs_live() {
    # AR-50: informational live cross-check (these sysfs params only exist after
    # a reboot into the patched kvm). The previous form ended with a
    # `[[ -r ... ]] && { ... }` test, so when the LAST sysfs path was unreadable
    # (the common pre-reboot / AMD / kvm_intel-not-loaded case) the test
    # returned 1 as the function's exit status; under `set -e` main() then
    # aborted BEFORE co_write_env/co_summary, leaving a stale verdict in place.
    # Each branch is now guarded as an if/else (absent value reported, never
    # fatal) and the function always returns success so the verdict is always
    # (re)written downstream.
    local base_kvm='/sys/module/kvm/parameters'
    local base_vmx='/sys/module/kvm_intel/parameters'
    local v
    if [[ -r "${base_kvm}/stealthvm_sidechan_msrs_profile" ]]; then
        v=$(cat "${base_kvm}/stealthvm_sidechan_msrs_profile" 2>/dev/null || true)
        [[ "${v}" == "${STEALTHVM_PROFILE_INT}" ]] || warn "sysfs kvm.sidechan_profile=${v} != ${STEALTHVM_PROFILE_INT}; reboot"
    else
        log "sysfs kvm.sidechan_profile not present (pre-reboot / unpatched kvm); live check skipped"
    fi
    if [[ -r "${base_vmx}/stealthvm_nested_vmx_mask_profile" ]]; then
        v=$(cat "${base_vmx}/stealthvm_nested_vmx_mask_profile" 2>/dev/null || true)
        [[ "${v}" == "${STEALTHVM_PROFILE_INT}" ]] || warn "sysfs kvm_intel.nested_profile=${v} != ${STEALTHVM_PROFILE_INT}; reboot"
    else
        log "sysfs kvm_intel.nested_vmx_mask_profile not present (pre-reboot / non-Intel / unpatched); live check skipped"
    fi
    return 0
}
# AR-50: stamp the verdict file as PENDING (OK=0) before any check runs, so a
# stale OK=1 from a previous run cannot survive if this module dies mid-run and
# be mistaken for the current verdict. co_write_env overwrites it with the real
# verdict at the end; if the module aborts first, the PENDING (not-OK) state
# remains and the previous success is invalidated.
co_invalidate_prior_verdict() {
    local tmp
    install -d -m 0755 -o root -g root "$(dirname "${COHERENCE_ENV_FILE}")"
    tmp=$(mktemp "${COHERENCE_ENV_FILE}.XXXXXX")
    chmod 0600 "${tmp}"; chown root:root "${tmp}" 2>/dev/null || true
    {
        printf '# Generated by modules/29-profile-coherence.sh @ %s (PENDING — run in progress)\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf 'STEALTHVM_COHERENCE_OK=0\n'
        printf 'STEALTHVM_COHERENCE_PROFILE=%s\n' "${STEALTHVM_PROFILE_NAME}"
        printf 'STEALTHVM_COHERENCE_PROFILE_INT=%s\n' "${STEALTHVM_PROFILE_INT}"
        printf 'STEALTHVM_COHERENCE_INCOMPLETE_COUNT=1\n'
        printf 'STEALTHVM_COHERENCE_INCOMPLETE=%q\n' "coherence run in progress (no verdict yet)"
    } > "${tmp}"
    install -m 0600 -o root -g root "${tmp}" "${COHERENCE_ENV_FILE}"; rm -f "${tmp}"
    log "prior verdict invalidated -> PENDING before checks (AR-50)"
}
co_write_env() {
    local tmp
    install -d -m 0755 -o root -g root "$(dirname "${COHERENCE_ENV_FILE}")"
    tmp=$(mktemp "${COHERENCE_ENV_FILE}.XXXXXX")
    chmod 0600 "${tmp}"; chown root:root "${tmp}" 2>/dev/null || true
    # SV-058: OK=1 only when every check actually verified. If any check could
    # not verify its input (CO_INCOMPLETE non-empty), record OK=0 plus the
    # reasons so the written verdict never overstates what was checked.
    local ok=1 incomplete_csv=""
    if (( ${#CO_INCOMPLETE[@]} > 0 )); then
        ok=0
        incomplete_csv=$(printf '%s; ' "${CO_INCOMPLETE[@]}")
        incomplete_csv="${incomplete_csv%; }"
    fi
    {
        printf '# Generated by modules/29-profile-coherence.sh @ %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf 'STEALTHVM_COHERENCE_OK=%s\n' "${ok}"
        printf 'STEALTHVM_COHERENCE_PROFILE=%s\n' "${STEALTHVM_PROFILE_NAME}"
        printf 'STEALTHVM_COHERENCE_PROFILE_INT=%s\n' "${STEALTHVM_PROFILE_INT}"
        printf 'STEALTHVM_COHERENCE_INCOMPLETE_COUNT=%s\n' "${#CO_INCOMPLETE[@]}"
        printf 'STEALTHVM_COHERENCE_INCOMPLETE=%q\n' "${incomplete_csv}"
    } > "${tmp}"
    install -m 0600 -o root -g root "${tmp}" "${COHERENCE_ENV_FILE}"; rm -f "${tmp}"
    if (( ok == 1 )); then
        log "wrote ${COHERENCE_ENV_FILE} (0600 root:root) — verdict=OK"
    else
        warn "wrote ${COHERENCE_ENV_FILE} (0600 root:root) — verdict=INCOMPLETE (${#CO_INCOMPLETE[@]} unverified)"
    fi
}
co_summary() {
    # SV-058: report 'incomplete' (with reasons) rather than a flat 'ok' when
    # any check could not verify its input.
    local result="ok" r
    (( ${#CO_INCOMPLETE[@]} > 0 )) && result="incomplete (${#CO_INCOMPLETE[@]} unverified)"
    { printf 'module: %s\n' "${MODULE_NAME}"
      printf 'timestamp: %s\n' "$(date -Iseconds)"
      printf 'profile=%s (int=%s)\n' "${STEALTHVM_PROFILE_NAME}" "${STEALTHVM_PROFILE_INT}"
      printf 'result: %s\n' "${result}"
      for r in "${CO_INCOMPLETE[@]}"; do printf 'incomplete: %s\n' "${r}"; done
    } > "${SUMMARY_FILE}"
    chmod 0600 "${SUMMARY_FILE}"
}
main() {
    log "begin"
    co_preflight
    co_invalidate_prior_verdict   # AR-50: no stale OK survives a mid-run abort
    co_check_fastpath_env
    co_check_sidechan_env
    co_check_smbios_chipset
    co_check_corpora
    co_check_sysfs_live
    co_write_env
    co_summary
    log "done"
}
main "$@"
