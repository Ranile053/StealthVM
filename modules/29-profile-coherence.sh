#!/usr/bin/env bash
# modules/29-profile-coherence.sh -- StealthVM R10 D2
# Cross-module profile coherence gate. Runs after 24/28, before 30/31/06.
#
# Exit 0 means that no mismatch was found, not that everything was verified. The
# last line and STEALTHVM_COHERENCE_OK in coherence-env say which it was:
#   result: OK           every check verified its input (OK=1)
#   result: INCOMPLETE   some checks had nothing to compare (OK=0, reasons listed);
#                        STEALTHVM_COHERENCE_STRICT=1 turns this into a failure
#   no result line       the gate did not run for this profile, or it failed;
#                        coherence-env stays PENDING (OK=0)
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
# Files below the prefix. Set here, so that main() can invalidate the old verdict
# before anything else, and again in co_load_conf, because stealthvm.conf may move
# the prefix. A path that the operator set wins over the derived one.
CO_GIVEN_PATHS=("${STEALTHVM_PROFILE_ENV_FILE:-}" "${PROFILE_ENV_FILE:-}" "${FASTPATH_ENV_FILE:-}")
co_set_paths() {
    stealthvm_profile_env_resolve 2>/dev/null || true   # co_preflight reports a conflict
    : "${FASTPATH_ENV_FILE:=${STEALTHVM_PREFIX}/fastpath-env}"
    SIDECHAN_ENV_FILE="${STEALTHVM_PREFIX}/sidechan-env"
    SMBIOS_ENV_FILE="${STEALTHVM_PREFIX}/smbios-env"
    COHERENCE_ENV_FILE="${STEALTHVM_PREFIX}/coherence-env"
    SUMMARY_FILE="${STEALTHVM_RUN_DIR}/${MODULE_NAME}.summary"
}
co_set_paths
# F-16: renamed from the ambiguous profile-corpus.sh (basename-collided with
# templates/profile-corpus.sh, the real persona corpus) to sidechan-model-corpus.sh.
PROFILE_CORPUS="${STEALTHVM_ROOT}/templates/sidechan/sidechan-model-corpus.sh"
PROCBASED_CORPUS="${STEALTHVM_ROOT}/templates/sidechan/procbased-ctls2-corpus.sh"
SIDECHAN_PATCH="${STEALTHVM_ROOT}/patches/kvm/sidechan-msrs.patch"
NESTED_PATCH="${STEALTHVM_ROOT}/patches/kvm/nested-vmx-msr-mask.patch"
NESTED_SPR_PATCH="${STEALTHVM_ROOT}/patches/kvm/nested-vmx-msr-mask-spr.patch"
declare -A CHIPSET_OK=(
    [z690]='adl' [z790]='adl' [b760]='adl' [q670]='adl' [w680]='adl' [h670]='adl'
    # c741 = Emmitsburg PCH (Eagle Stream) -> Sapphire/Emerald Rapids = spr
    # family (c621a is the Ice Lake-SP PCH, kept distinct). R23 remediation.
    [c621]='skx' [c622]='skx' [c741]='spr' [c621a]='icx' [w790]='spr'
)
STEALTHVM_PROFILE_NAME=""; STEALTHVM_PROFILE_INT=0
# Base family (adl|skx|icx|spr) of the validated profile, set by co_preflight.
# CHIPSET_OK and the patch symbols exist per family only, so the rpl*/clx*
# aliases collapse to adl/skx, as in lib/profile-env.sh.
CO_PROFILE_FAMILY=""
# SV-058: checks that could not verify their input record a human-readable
# reason here instead of silently returning 0. A non-empty array downgrades
# the coherence verdict from OK to INCOMPLETE (co_write_env / co_summary).
declare -a CO_INCOMPLETE=()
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

# Load operator configuration once, before co_preflight sources the authoritative
# profile-env. That ordering lets config supply VM_NAME/SGX_*/hardware-manifest
# settings without overwriting STEALTHVM_PROFILE_NAME/INT/TSX values that
# profile-env must own (the latter is sourced afterwards).
co_load_conf() {
    local conf="${STEALTHVM_CONF:-${STEALTHVM_ROOT}/stealthvm.conf}" before="${COHERENCE_ENV_FILE} ${SUMMARY_FILE}"
    if [[ ! -r "${conf}" ]]; then
        log "config not readable: ${conf} (using environment values)"
        return 0
    fi
    STEALTHVM_PROFILE_ENV_FILE="${CO_GIVEN_PATHS[0]}" PROFILE_ENV_FILE="${CO_GIVEN_PATHS[1]}" FASTPATH_ENV_FILE="${CO_GIVEN_PATHS[2]}"
    # shellcheck disable=SC1090
    . "${conf}"
    # Same order as load_config: the conf.d fragments come after stealthvm.conf.
    stealthvm_load_conf_d
    co_set_paths
    [[ "${COHERENCE_ENV_FILE} ${SUMMARY_FILE}" == "${before}" ]] || co_invalidate_prior_verdict
}
co_preflight() {
    [[ "${STEALTHVM_COHERENCE_ENABLE}" == "1" ]] || { log "disabled"; exit 0; }
    [[ ${EUID:-$(id -u)} -eq 0 ]] || die_m "must run as root"
    stealthvm_profile_env_resolve || die_m "cannot tell which profile-env to check"
    [[ -r "${PROFILE_ENV_FILE}" ]] || die_m "${PROFILE_ENV_FILE} missing; run modules/00-profile-env.sh first"
    chmod 0600 "${PROFILE_ENV_FILE}" 2>/dev/null || true
    # shellcheck disable=SC1090
    source "${PROFILE_ENV_FILE}"
    : "${STEALTHVM_PROFILE_NAME:?missing STEALTHVM_PROFILE_NAME}"
    : "${STEALTHVM_PROFILE_INT:?missing STEALTHVM_PROFILE_INT}"
    # F-04/D1: validate against the canonical lib/profile-env.sh table (sourced
    # via common.sh) and collapse to the base family for the Intel-only checks
    # below (rpl*/clx* -> adl/skx, exactly as lib/profile-env.sh does). off and
    # AMD personas are a clean no-op for THIS (Intel) coherence gate -- not a
    # bogus "mismatch" die. The previous hardcoded Intel-only case drifted from
    # the shared encoder and hard-failed every valid AMD (int 5..8) persona.
    if ! stealthvm_profile_validate "${STEALTHVM_PROFILE_NAME}" "${STEALTHVM_PROFILE_INT}"; then
        die_m "profile-env name/int mismatch: ${STEALTHVM_PROFILE_NAME}/${STEALTHVM_PROFILE_INT} (not a canonical lib/profile-env.sh pair)"
    fi
    if (( STEALTHVM_PROFILE_INT == 0 )); then
        log "profile=off; coherence gate is a no-op"; exit 0
    fi
    if (( STEALTHVM_PROFILE_INT >= 5 )); then
        log "profile=${STEALTHVM_PROFILE_NAME} (int=${STEALTHVM_PROFILE_INT}) is an AMD persona; the Intel profile-coherence gate is a no-op (AMD coherence is owned by the AMD stack); skipping"
        exit 0
    fi
    CO_PROFILE_FAMILY="$(stealthvm_profile_base "${STEALTHVM_PROFILE_NAME}")" \
        || die_m "cannot resolve base family for ${STEALTHVM_PROFILE_NAME}"
    log "source of truth: profile=${STEALTHVM_PROFILE_NAME} int=${STEALTHVM_PROFILE_INT} family=${CO_PROFILE_FAMILY}"
}
co_check_fastpath_env() {
    [[ -r "${FASTPATH_ENV_FILE}" ]] || die_m "${FASTPATH_ENV_FILE} missing; run modules/24-fastpath-nested.sh first"
    local nested
    # F-13: module 24 now records the resolved integer as
    # STEALTHVM_NESTED_VMX_MASK_PROFILE_INT (the old name doubled as the conf
    # selector). Prefer the new field; fall back to the legacy name so an
    # env written by a pre-F-13 module 24 still validates during an upgrade.
    nested=$(set +u; . "${FASTPATH_ENV_FILE}" >/dev/null 2>&1 || true; printf '%s' "${STEALTHVM_NESTED_VMX_MASK_PROFILE_INT:-${STEALTHVM_NESTED_VMX_MASK_PROFILE:-}}")
    # Canonical decimal only, compared as a string. Inside (( )) a value such as
    # 08 is an invalid octal literal: the test errors out as "false" and the
    # mismatch would be logged as ok.
    [[ "${nested}" =~ ^(0|[1-9][0-9]*)$ ]] || die_m "nested_vmx_mask_profile='${nested}' not numeric (canonical decimal, no leading zeros)"
    if [[ "${nested}" != "${STEALTHVM_PROFILE_INT}" ]]; then die_m "m24 int=${nested} != profile-env int=${STEALTHVM_PROFILE_INT}"; fi
    log "m24 nested_vmx_mask_profile=${nested} ok"
}
co_check_sidechan_env() {
    [[ -r "${SIDECHAN_ENV_FILE}" ]] || die_m "${SIDECHAN_ENV_FILE} missing; run modules/28-sidechan-msrs.sh first"
    local sc
    sc=$(set +u; . "${SIDECHAN_ENV_FILE}" >/dev/null 2>&1 || true; printf '%s' "${STEALTHVM_SIDECHAN_PROFILE_INT:-}")
    # Canonical decimal, string compare: same reason as co_check_fastpath_env.
    [[ "${sc}" =~ ^(0|[1-9][0-9]*)$ ]] || die_m "sidechan_profile_int='${sc}' not numeric (canonical decimal, no leading zeros)"
    if [[ "${sc}" != "${STEALTHVM_PROFILE_INT}" ]]; then die_m "m28 int=${sc} != profile-env int=${STEALTHVM_PROFILE_INT}"; fi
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
    local chipset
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
    # Compare on the base family so rpl*/clx* match their adl/skx chipsets. Both
    # sides are comma-delimited: whole-token match, and an empty family fails.
    if [[ ",${allow}," != *",${CO_PROFILE_FAMILY},"* ]]; then
        die_m "chipset='${chipset}' (allows [${allow}]) incompatible with profile='${STEALTHVM_PROFILE_NAME}' (family=${CO_PROFILE_FAMILY})"
    fi
    log "m10 chipset='${chipset}' ok for profile='${STEALTHVM_PROFILE_NAME}'"
}
co_check_tsx_coherence() {
    # The guest CPUID RTM/HLE policy (modules/06) and the KVM-visible
    # RDMSR(0x122) value (R9 D4 sidechan constant + R10 D2 write-shadow reset)
    # MUST derive from ONE effective value: STEALTHVM_PROFILE_TSX_CTRL. Assert
    # the sidechan env agrees with profile-env; then, when the effective value
    # requests RTM_DISABLE/TSX_CPUID_CLEAR, confirm (best-effort) that the host
    # actually has TSX disabled -- otherwise XBEGIN #UD parity does NOT hold and
    # we record the gate as INCOMPLETE (never a silent OK), matching SV-058.
    local prof="${STEALTHVM_PROFILE_TSX_CTRL:-}"
    if [[ -z "${prof}" ]]; then
        co_incomplete "tsx check: STEALTHVM_PROFILE_TSX_CTRL absent in ${PROFILE_ENV_FILE} (cannot verify TSX/CPUID coherence)"
        return 0
    fi
    # Pull the sidechan-side values written by modules/28.
    local sc_tsx sc_eff
    sc_tsx=$(set +u; . "${SIDECHAN_ENV_FILE}" >/dev/null 2>&1 || true; printf '%s' "${STEALTHVM_SIDECHAN_TSX_CTRL:-}")
    sc_eff=$(set +u; . "${SIDECHAN_ENV_FILE}" >/dev/null 2>&1 || true; printf '%s' "${STEALTHVM_SIDECHAN_TSX_CTRL_EFFECTIVE:-${STEALTHVM_SIDECHAN_TSX_CTRL:-}}")
    # Numeric comparison via the shared resolver when present (0x3 == 3 etc.).
    local pn sn en
    if declare -F stealthvm_tsx_ctrl_to_int >/dev/null 2>&1; then
        pn=$(stealthvm_tsx_ctrl_to_int "${prof}" 2>/dev/null || echo NaN)
        sn=$(stealthvm_tsx_ctrl_to_int "${sc_tsx:-}" 2>/dev/null || echo NaN)
        en=$(stealthvm_tsx_ctrl_to_int "${sc_eff:-}" 2>/dev/null || echo NaN)
        [[ "${pn}" == "${sn}" ]] || die_m "m28 sidechan TSX_CTRL=${sc_tsx} != m00 profile TSX_CTRL=${prof}"
        [[ "${pn}" == "${en}" ]] || die_m "m28 effective TSX_CTRL=${sc_eff} != m00 profile TSX_CTRL=${prof}"
    else
        [[ "${sc_tsx}" == "${prof}" ]] || die_m "m28 sidechan TSX_CTRL=${sc_tsx} != m00 profile TSX_CTRL=${prof} (no resolver for numeric compare)"
    fi
    log "m28/m00 effective TSX_CTRL=${prof} ok"

    # Does the effective value require the guest CPUID to hide RTM/HLE?
    if declare -F stealthvm_tsx_clears_guest_cpuid >/dev/null 2>&1 \
       && stealthvm_tsx_clears_guest_cpuid "${prof}"; then
        local hs="unknown"
        declare -F stealthvm_tsx_host_state >/dev/null 2>&1 && hs="$(stealthvm_tsx_host_state)"
        log "tsx: effective ${prof} => guest CPUID must hide RTM/HLE (modules/06 feature policy=disable)"
        case "${hs}" in
            disabled)
                log "tsx: host TSX disabled => XBEGIN #UD parity holds" ;;
            active)
                co_incomplete "tsx XBEGIN parity: profile requests RTM_DISABLE/TSX_CPUID_CLEAR (TSX_CTRL=${prof}) but host TSX is ACTIVE; KVM cannot make XBEGIN #UD per guest -> CPUID(RTM=0) while XBEGIN works. Needs host tsx=off." ;;
            *)
                co_incomplete "tsx XBEGIN parity: profile requests RTM_DISABLE/TSX_CPUID_CLEAR (TSX_CTRL=${prof}) but host TSX state is UNKNOWN; cannot confirm XBEGIN #UD parity (needs host tsx=off / verify rdmsr 0x122)." ;;
        esac
    else
        log "tsx: effective ${prof} keeps guest CPUID RTM/HLE as host/model (no XBEGIN dependency)"
    fi
}
co_check_corpora() {
    [[ -r "${PROFILE_CORPUS}" ]] || die_m "missing ${PROFILE_CORPUS}"
    [[ -r "${PROCBASED_CORPUS}" ]] || die_m "missing ${PROCBASED_CORPUS}"
    [[ -r "${SIDECHAN_PATCH}" ]] || die_m "missing ${SIDECHAN_PATCH}"
    [[ -r "${NESTED_PATCH}" ]] || die_m "missing ${NESTED_PATCH}"
    # The patches define ADL/SKX/ICX/SPR symbols only; there is no RPL or CLX one.
    local prof_u="${CO_PROFILE_FAMILY^^}"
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
# R23: RDMSR 0x4b564d00 only raises #GP in the guest while the domain XML keeps
# both <kvm><hidden state='on'/></kvm> and kvm-pv-enforce-cpuid=on (rule and
# rationale: lib/common.sh stealthvm_pv_enforce_check_xml). A violating XML is
# fatal. modules/06 writes the XML and normally runs after this gate, so on a
# first install there is nothing to check yet: that is recorded as INCOMPLETE,
# never as OK, until this module runs again after 06.
co_check_pv_enforce_xml() {
    local conf="${STEALTHVM_CONF:-${STEALTHVM_ROOT}/stealthvm.conf}" vm xml rc=0
    # co_load_conf has set VM_NAME, conf.d included. Without it, read the conf in a
    # subshell: it also sets variables of this module.
    vm="${VM_NAME:-}"
    [[ -n "${vm}" ]] || vm=$(set +u; . "${conf}" >/dev/null 2>&1 || true; printf '%s' "${VM_NAME:-}") || vm=""
    if [[ -z "${vm}" ]]; then
        co_incomplete "pv-enforce check: VM_NAME not set, domain XML path unknown (hidden KVM PV enforcement UNVERIFIED)"
        return 0
    fi
    xml="${STEALTHVM_PREFIX}/${vm}.xml"
    if [[ ! -e "${xml}" ]]; then
        co_incomplete "pv-enforce check: ${xml} missing (hidden KVM PV enforcement UNVERIFIED; run modules/06-xml-generate.sh, then this module again)"
        return 0
    fi
    stealthvm_pv_enforce_check_xml "${xml}" || rc=$?
    case "${rc}" in
        0) log "m06 hidden KVM PV enforcement ok (${xml})" ;;
        1) die_m "${xml} violates hidden KVM PV enforcement (reasons above); regenerate it with modules/06-xml-generate.sh" ;;
        *) co_incomplete "pv-enforce check: could not validate ${xml} (reason above; hidden KVM PV enforcement UNVERIFIED)" ;;
    esac
}
# Publish $2 as $1 with mode 0600 (root:root when privileged). The temp file is
# created next to the target, so mv is a rename(2): readers see the old file or
# the new one, never a partial one, and a symlink at $1 is replaced instead of
# followed. On failure the temp file is removed, $1 is left as it was, and the
# caller decides what that means.
co_publish() {
    local target="$1" content="$2" tmp
    tmp=$(mktemp "${target}.XXXXXX") || return 1
    if printf '%s\n' "${content}" > "${tmp}" \
        && chmod 0600 "${tmp}" \
        && { [[ ${EUID:-$(id -u)} -ne 0 ]] || chown root:root "${tmp}"; } \
        && mv -fT "${tmp}" "${target}"; then
        return 0
    fi
    rm -f "${tmp}"
    return 1
}
# AR-50: stamp the verdict and the summary as PENDING (not OK) before anything
# that can exit, so an OK from an earlier run cannot be mistaken for the current
# one. main() calls this ahead of co_preflight because the preflight exits (gate
# disabled, not root, profile-env missing or inconsistent, profile=off) must not
# leave the previous result standing either. A complete run replaces both files
# at the end (co_write_env / co_summary); any other run leaves them PENDING. The
# profile is not resolved yet here, so its fields hold the initial empty/0.
co_invalidate_prior_verdict() {
    local why="no verdict: latest run in progress, skipped or aborted"
    local env_body summary_body failed=""
    env_body=$(
        printf '# Generated by modules/29-profile-coherence.sh @ %s (PENDING — no verdict)\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf 'STEALTHVM_COHERENCE_OK=0\n'
        printf 'STEALTHVM_COHERENCE_PROFILE=%s\n' "${STEALTHVM_PROFILE_NAME}"
        printf 'STEALTHVM_COHERENCE_PROFILE_INT=%s\n' "${STEALTHVM_PROFILE_INT}"
        printf 'STEALTHVM_COHERENCE_INCOMPLETE_COUNT=1\n'
        printf 'STEALTHVM_COHERENCE_INCOMPLETE=%q\n' "${why}"
    )
    summary_body=$(
        printf 'module: %s\n' "${MODULE_NAME}"
        printf 'timestamp: %s\n' "$(date -Iseconds)"
        printf 'result: pending (%s)\n' "${why}"
    )
    if [[ ${EUID:-$(id -u)} -eq 0 ]]; then
        install -d -m 0755 -o root -g root "$(dirname "${COHERENCE_ENV_FILE}")" || true
        mkdir -p "${STEALTHVM_RUN_DIR}" || true
    fi
    # If PENDING cannot be written, dropping the old file still invalidates it.
    co_publish "${COHERENCE_ENV_FILE}" "${env_body}" \
        || { failed+=" ${COHERENCE_ENV_FILE}"; rm -f "${COHERENCE_ENV_FILE}" || true; }
    co_publish "${SUMMARY_FILE}" "${summary_body}" \
        || { failed+=" ${SUMMARY_FILE}"; rm -f "${SUMMARY_FILE}" || true; }
    if [[ -z "${failed}" ]]; then
        log "prior verdict and summary invalidated -> PENDING (AR-50)"
    elif [[ ${EUID:-$(id -u)} -eq 0 ]]; then
        die_m "cannot write PENDING state:${failed}"
    else
        # Root-owned state is out of reach here; co_preflight ends the run next.
        warn "not root; cannot write PENDING state:${failed} (any verdict there is from an earlier run)"
    fi
}
co_write_env() {
    install -d -m 0755 -o root -g root "$(dirname "${COHERENCE_ENV_FILE}")"
    # SV-058: OK=1 only when every check actually verified. If any check could
    # not verify its input (CO_INCOMPLETE non-empty), record OK=0 plus the
    # reasons so the written verdict never overstates what was checked.
    local ok=1 incomplete_csv="" body
    if (( ${#CO_INCOMPLETE[@]} > 0 )); then
        ok=0
        incomplete_csv=$(printf '%s; ' "${CO_INCOMPLETE[@]}")
        incomplete_csv="${incomplete_csv%; }"
    fi
    body=$(
        printf '# Generated by modules/29-profile-coherence.sh @ %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf 'STEALTHVM_COHERENCE_OK=%s\n' "${ok}"
        printf 'STEALTHVM_COHERENCE_PROFILE=%s\n' "${STEALTHVM_PROFILE_NAME}"
        printf 'STEALTHVM_COHERENCE_PROFILE_INT=%s\n' "${STEALTHVM_PROFILE_INT}"
        printf 'STEALTHVM_COHERENCE_INCOMPLETE_COUNT=%s\n' "${#CO_INCOMPLETE[@]}"
        printf 'STEALTHVM_COHERENCE_INCOMPLETE=%q\n' "${incomplete_csv}"
    )
    co_publish "${COHERENCE_ENV_FILE}" "${body}" || die_m "cannot write ${COHERENCE_ENV_FILE}"
    if (( ok == 1 )); then
        log "wrote ${COHERENCE_ENV_FILE} (0600 root:root) — verdict=OK"
    else
        warn "wrote ${COHERENCE_ENV_FILE} (0600 root:root) — verdict=INCOMPLETE (${#CO_INCOMPLETE[@]} unverified)"
    fi
}
co_summary() {
    # SV-058: report 'incomplete' (with reasons) rather than a flat 'ok' when
    # any check could not verify its input.
    local result="ok" r body
    (( ${#CO_INCOMPLETE[@]} > 0 )) && result="incomplete (${#CO_INCOMPLETE[@]} unverified)"
    # Expanding an empty array under set -u is an unbound-variable error on
    # bash < 4.4, so the reasons loop is guarded on the count.
    body=$(
        printf 'module: %s\n' "${MODULE_NAME}"
        printf 'timestamp: %s\n' "$(date -Iseconds)"
        printf 'profile=%s (int=%s)\n' "${STEALTHVM_PROFILE_NAME}" "${STEALTHVM_PROFILE_INT}"
        printf 'result: %s\n' "${result}"
        if (( ${#CO_INCOMPLETE[@]} > 0 )); then
            for r in "${CO_INCOMPLETE[@]}"; do printf 'incomplete: %s\n' "${r}"; done
        fi
    )
    co_publish "${SUMMARY_FILE}" "${body}" || die_m "cannot write ${SUMMARY_FILE}"
}

# Optional hardware identity manifest gate. Empty STEALTHVM_HW_PROFILE_JSON
# preserves legacy profile-only behavior. When configured, the manifest is
# re-applied authoritatively and key identity values must match it; tampering
# or a module that drifted from the manifest fails closed.
co_check_hardware_profile() {
    [[ -n "${STEALTHVM_HW_PROFILE_JSON:-}" ]] || return 0
    declare -F hwprofile_resolve_from_env >/dev/null 2>&1 \
        || die_m "hardware manifest configured but lib/hardware-profile.sh is not loaded"
    : "${STEALTHVM_HW_PROFILE_MAP:=${STEALTHVM_ROOT}/templates/hardware-profile.map.json}"
    hwprofile_resolve_from_env || die_m "hardware manifest apply failed: ${STEALTHVM_HW_PROFILE_JSON}"
    hwprofile_strict_check "${STEALTHVM_HW_PROFILE_JSON}" "${STEALTHVM_HW_PROFILE_MAP}" \
        CPUID_VENDOR CPUID_BRAND VM_SOCKETS VM_CORES VM_THREADS \
        SMBIOS_BIOS_VENDOR SMBIOS_SYS_MANUFACTURER SMBIOS_SYS_PRODUCT SMBIOS_SYS_UUID \
        NIC_MAC_OUI TPM_MANUFACTURER \
        STEALTHVM_HW_DISK_MODEL STEALTHVM_HW_DISK_SERIAL \
        STEALTHVM_HW_ACPI_WAET STEALTHVM_HW_ACPI_DMAR STEALTHVM_HW_ACPI_IVRS \
        || die_m "hardware manifest coherence check failed (strict)"
    log "hardware manifest coherence ok (${STEALTHVM_HW_PROFILE_JSON})"
}

# SGX_MODE vs. the CPUID profile and, when one exists, the generated domain XML.
# Host capability is checked by modules/06 and 07, not here. SGX_*, CPUID_* and
# VM_NAME come from stealthvm.conf, sourced by co_load_conf before co_preflight
# (which then sources the authoritative profile-env).
co_check_sgx() {
    if ! declare -F stealthvm_sgx_mode >/dev/null 2>&1; then
        [[ "${SGX_MODE:-off}" == "off" ]] || die_m "sgx check: SGX_MODE=${SGX_MODE} but lib/sgx-policy.sh is not loaded"
        return 0
    fi
    local mode state xml rc=0
    mode=$(stealthvm_sgx_mode) || die_m "sgx check: invalid SGX_MODE='${SGX_MODE:-}'"
    if [[ "${mode}" == "passthrough" ]]; then
        stealthvm_sgx_validate_config || die_m "sgx check: invalid SGX_* settings (errors above)"
        stealthvm_sgx_profile_check "${PROFILE_ENV_FILE}" || rc=$?
        case "${rc}" in
            0) log "sgx: passthrough allowed by the CPUID profile" ;;
            2) co_incomplete "sgx check: ${PROFILE_ENV_FILE} has no STEALTHVM_PROFILE_SGX; re-run modules/00-profile-env.sh" ;;
            *) die_m "sgx check: SGX_MODE=passthrough conflicts with the CPUID profile (errors above)" ;;
        esac
    fi

    xml="${STEALTHVM_PREFIX}/${VM_NAME:-}.xml"
    if [[ -z "${VM_NAME:-}" || ! -r "${xml}" ]]; then
        log "sgx: SGX_MODE=${mode}; no domain XML to compare yet"
        return 0
    fi
    state=$(stealthvm_sgx_xml_state "${xml}")
    case "${mode}:${state}" in
        off:none|off:hidden|passthrough:passthrough)
            log "sgx: SGX_MODE=${mode} matches ${xml} (${state})" ;;
        *:inconsistent)
            die_m "sgx check: ${xml} has an SGX CPUID/EPC mismatch; re-run modules/06-xml-generate.sh" ;;
        *)
            # This module runs before 06, so an XML from an earlier mode is stale,
            # not corrupt. modules/07 refuses to deploy it.
            co_incomplete "sgx check: ${xml} was generated for another SGX_MODE (XML=${state}, conf=${mode}); re-run modules/06-xml-generate.sh" ;;
    esac
}

main() {
    co_invalidate_prior_verdict   # AR-50: ahead of every exit, so no run leaves an old OK standing
    log "begin"
    co_load_conf
    co_preflight
    co_check_fastpath_env
    co_check_sidechan_env
    co_check_tsx_coherence
    co_check_smbios_chipset
    co_check_corpora
    co_check_sysfs_live
    # Run after profile-env is sourced so profile/SGX/manifest facts are coherent.
    co_check_pv_enforce_xml
    co_check_hardware_profile
    co_check_sgx
    co_write_env
    co_summary
    if (( ${#CO_INCOMPLETE[@]} > 0 )); then
        warn "result: INCOMPLETE — no mismatch found, but ${#CO_INCOMPLETE[@]} check(s) had nothing to verify against (reasons above and in ${COHERENCE_ENV_FILE})"
    else
        log "result: OK — every check verified"
    fi
}
main "$@"
