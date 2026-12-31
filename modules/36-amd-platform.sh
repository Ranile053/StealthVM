#!/usr/bin/env bash
# modules/36-amd-platform.sh -- StealthVM R11 D5
#
# Orchestrates patches/kvm/amd-microcode-version.patch, amd-rapl.patch,
# amd-cppc.patch, plus patches/qemu-amd-pci/v1-amd-root-complex.patch
# and v2-amd-psp.patch.
#
# Reads /opt/stealthvm/profile-env (from m00) and the AMD PCI topology
# corpus (templates/amd-pci-topology.sh) to resolve the platform surface:
#   (a) MSR 0x8B shaped to persona-stable microcode revision
#   (b) AMD SP5 root complex (or Q35 fallback with amd-persona=on)
#   (c) PSP stub device at per-persona BDF
#   (d) RAPL energy MSRs (dual task/canonical ranges)
#   (e) CPPC MSRs 0xC00102B0..B4
#
# Writes:
#   /etc/modprobe.d/stealthvm-amd.conf     (0644; kvm module params)
#   /opt/stealthvm/amd-platform-env         (0600; machine-type + device args)
#   /etc/libvirt/qemu/stealthvm-amd-platform.xml.inc  (0644; libvirt snippet)
#   /opt/stealthvm/.amd-platform-apply      (0644; sentinel for m08)

set -Eeuo pipefail

STEALTHVM_ROOT="${STEALTHVM_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
# shellcheck source=../lib/common.sh
. "${STEALTHVM_ROOT}/lib/common.sh"
# shellcheck source=../lib/profile-env.sh
# R16 F8: audit-nit vendor_rewrite gate uses stealthvm_require_vendor_rewrite_active.
. "${STEALTHVM_ROOT}/lib/profile-env.sh"
# shellcheck source=../templates/amd-pci-topology.sh
. "${STEALTHVM_ROOT}/templates/amd-pci-topology.sh"

MODULE_NAME="36-amd-platform"
MODULE_TAG="[amd-platform]"
log()   { printf '%s %s %s\n'       "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*"; }
warn()  { printf '%s %s WARN  %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*" >&2; }
die_m() { printf '%s %s FATAL %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*" >&2; exit "${2:-1}"; }
have() { local _c; for _c in "$@"; do command -v "$_c" >/dev/null 2>&1 || return 1; done; }

: "${STEALTHVM_PREFIX:=/opt/stealthvm}"
: "${STEALTHVM_RUN_DIR:=/var/lib/stealthvm/run}"
: "${AMD_PLATFORM_ENV_FILE:=${STEALTHVM_PREFIX}/amd-platform-env}"
: "${AMD_MODPROBE_FILE:=/etc/modprobe.d/stealthvm-amd.conf}"
: "${AMD_LIBVIRT_SNIPPET:=/etc/libvirt/qemu/stealthvm-amd-platform.xml.inc}"
: "${AMD_APPLY_SENTINEL:=${STEALTHVM_PREFIX}/.amd-platform-apply}"

: "${STEALTHVM_AMD_PLATFORM_ENABLE:=0}"
: "${STEALTHVM_AMD_PLATFORM_UNINSTALL:=0}"
: "${STEALTHVM_AMD_MICROCODE:=1}"
# R23 SV-073: empty means "derive from the resolved persona's
# STEALTHVM_PROFILE_UCODE_REV in profile-env" (corpus: templates/
# profile-corpus.sh).  An explicit operator override still wins.
: "${STEALTHVM_AMD_MICROCODE_REVISION:=}"
: "${STEALTHVM_AMD_ROOT_COMPLEX:=1}"
# H3: PSP defaults to 0 (safe). The pre-fix default was 1 with an empty BDF,
# so merely enabling this optional module aborted (ap_validate_invariants died
# on the unset BDF), and the only documented BDF (conf.d/30's 00:60.5) has slot
# 0x60 > the PCI 5-bit maximum 0x1f and would also have died. With PSP enabled
# and the BDF left empty, ap_validate_invariants now DERIVES a valid in-range
# BDF from the persona's templates/amd-pci-topology.sh row instead of dying.
: "${STEALTHVM_AMD_PSP:=0}"
# Empty means "derive from the persona topology row" (H3); an explicit operator
# value (bus:slot.func, slot <= 0x1f) still wins.
: "${STEALTHVM_AMD_PSP_BDF:=}"
: "${STEALTHVM_AMD_RAPL:=0}"
: "${STEALTHVM_AMD_CPPC:=0}"
: "${STEALTHVM_AMD_CPPC_LOWEST:=0x18}"
: "${STEALTHVM_AMD_CPPC_NOMINAL:=0x5A}"
: "${STEALTHVM_AMD_CPPC_HIGHEST:=0xA0}"
# R23 SV-073: derived in ap_load_profile() from the resolved AMD persona;
# never a hardcoded Genoa default.
: "${STEALTHVM_AMD_TOPOLOGY_PROFILE:=}"
: "${MACHINE_TYPE:=q35}"

SUMMARY_FILE="${STEALTHVM_RUN_DIR}/${MODULE_NAME}.summary"
mkdir -p "${STEALTHVM_RUN_DIR}"

ap_uninstall() {
    # AR-48: remove only the files this module creates, and report an explicit,
    # verified result (even on the disabled path -- main() runs this before the
    # enable gate). A residual module-owned file is a hard failure.
    local f removed=0 missing=0 failed=0
    for f in "${AMD_MODPROBE_FILE}" "${AMD_PLATFORM_ENV_FILE}" \
             "${AMD_LIBVIRT_SNIPPET}" "${AMD_APPLY_SENTINEL}"; do
        if [[ -e "$f" || -L "$f" ]]; then
            if rm -f "$f"; then log "  removed ${f}"; removed=$((removed+1))
            else warn "  FAILED to remove ${f}"; failed=$((failed+1)); fi
        else
            missing=$((missing+1))
        fi
    done
    log "uninstall result: removed=${removed} already-absent=${missing} failed=${failed}"
    (( failed == 0 )) || die_m "uninstall incomplete: ${failed} module-owned path(s) could not be removed"
    exit 0
}

ap_load_profile() {
    # L1: profile-env is written by modules/00-profile-env.sh, not module 11.
    stealthvm_profile_env_resolve || die_m "cannot tell which profile-env to read"
    [[ -r "${PROFILE_ENV_FILE}" ]] \
        || die_m "profile env ${PROFILE_ENV_FILE} missing; run modules/00-profile-env.sh first"
    # shellcheck disable=SC1090
    source "${PROFILE_ENV_FILE}"
    # R23 SV-073: the topology selector and the MSR 0x8B revision both
    # follow the persona that profile-env resolved (modules/00 ->
    # templates/profile-corpus.sh).  The old Genoa-only constants applied
    # Genoa topology/microcode values to every AMD SKU.
    STEALTHVM_AMD_TOPOLOGY_PROFILE="${STEALTHVM_AMD_PROFILE:-${STEALTHVM_PROFILE_NAME:-}}"
    if [[ -z "${STEALTHVM_AMD_MICROCODE_REVISION}" ]]; then
        STEALTHVM_AMD_MICROCODE_REVISION="${STEALTHVM_PROFILE_UCODE_REV:-}"
    fi
    log "profile=${STEALTHVM_PROFILE_NAME:-<unset>} amd_profile=${STEALTHVM_AMD_PROFILE:-<unset>}"
}

ap_check_amd_profile_set() {
    local p="${STEALTHVM_AMD_PROFILE:-${STEALTHVM_PROFILE_NAME:-}}"
    case "${p}" in
        genoa-*|bergamo-*|siena-*|turin-*) return 0 ;;
        "")
            log "no AMD profile active; nothing to do (Intel build)"
            exit 0 ;;
        adl|rpl|skx|icx|spr)
            log "Intel profile '${p}' active; nothing to do"
            exit 0 ;;
        *)
            die_m "unknown profile '${p}' - not an AMD row and not a known Intel row" ;;
    esac
}

ap_validate_invariants() {
    # Cross-vendor mutex.
    case "${STEALTHVM_PROFILE_NAME:-}" in
        adl|rpl|skx|icx|spr)
            [[ -n "${STEALTHVM_AMD_PROFILE:-}" ]] \
                && die_m "cross-vendor mutex: both STEALTHVM_PROFILE_NAME='${STEALTHVM_PROFILE_NAME}' and STEALTHVM_AMD_PROFILE='${STEALTHVM_AMD_PROFILE}' set" ;;
    esac
    # Microcode revision sanity.
    [[ "${STEALTHVM_AMD_MICROCODE_REVISION}" =~ ^0x[0-9A-Fa-f]{1,8}$ ]] \
        || die_m "STEALTHVM_AMD_MICROCODE_REVISION='${STEALTHVM_AMD_MICROCODE_REVISION}' not a valid 32-bit hex (profile-env STEALTHVM_PROFILE_UCODE_REV missing?)"
    # Topology must be a row of templates/amd-pci-topology.sh; fail early and
    # name the persona instead of silently emitting a Genoa row.
    amd_topology_resolve "${STEALTHVM_AMD_TOPOLOGY_PROFILE}" >/dev/null \
        || die_m "amd-pci-topology: no row for resolved persona '${STEALTHVM_AMD_TOPOLOGY_PROFILE}'"
    # PSP BDF sanity -- only when the PSP device is actually emitted. PSP-
    # disabled runs never use the BDF, so they are not validated.
    if [[ "${STEALTHVM_AMD_PSP:-0}" == "1" ]]; then
        # H3: derive a valid in-range PSP BDF from the persona's topology row
        # when the operator did not pin one (default), instead of dying.
        # amd_topology_resolve above populated STEALTHVM_AMD_TOPOLOGY_PSP_BDF with
        # the row's OEM ECAM label (e.g. 00:60.5); amd_psp_bdf_normalize folds
        # the slot into the real PCI device number (<= 0x1f) with the single
        # shared rule (templates/amd-pci-topology.sh), so the derived value
        # passes the range check below. An explicit operator BDF still wins.
        if [[ -z "${STEALTHVM_AMD_PSP_BDF}" ]]; then
            STEALTHVM_AMD_PSP_BDF="$(amd_psp_bdf_normalize "${STEALTHVM_AMD_TOPOLOGY_PSP_BDF}")" \
                || die_m "could not derive STEALTHVM_AMD_PSP_BDF from topology PSP '${STEALTHVM_AMD_TOPOLOGY_PSP_BDF}' for persona '${STEALTHVM_AMD_TOPOLOGY_PROFILE}'; set STEALTHVM_AMD_PSP_BDF explicitly or STEALTHVM_AMD_PSP=0"
            log "derived STEALTHVM_AMD_PSP_BDF=${STEALTHVM_AMD_PSP_BDF} from persona ${STEALTHVM_AMD_TOPOLOGY_PROFILE} (topology row ${STEALTHVM_AMD_TOPOLOGY_PSP_BDF}, normalized)"
        fi
        [[ "${STEALTHVM_AMD_PSP_BDF}" =~ ^[0-9A-Fa-f]{2}:[0-9A-Fa-f]{2}\.[0-7]$ ]] \
            || die_m "STEALTHVM_AMD_PSP_BDF='${STEALTHVM_AMD_PSP_BDF}' not a valid BDF (expected bus:slot.func, hex)"
        # SV-038: a PCI slot (device number) is 5 bits -> max 0x1f. The regex
        # above accepts two hex digits (00-ff), so an out-of-range slot passes
        # the pattern but reaches QEMU as 'addr=<slot>.<fn>', where QEMU aborts
        # the guest with 'PCI slot ... out of range'. Range-check the slot here
        # so an invalid value is a clear, early config error rather than a
        # cryptic launch failure.
        local _psp_sf="${STEALTHVM_AMD_PSP_BDF#*:}"   # slot.function, e.g. 06.5
        local _psp_slot=$(( 0x${_psp_sf%%.*} ))
        (( _psp_slot <= 0x1f )) \
            || die_m "STEALTHVM_AMD_PSP_BDF='${STEALTHVM_AMD_PSP_BDF}' slot 0x${_psp_sf%%.*} exceeds the PCI maximum 0x1f; set STEALTHVM_AMD_PSP_BDF to a slot <= 0x1f, or STEALTHVM_AMD_PSP=0"
    fi
    # CPPC perf triple ordering.
    local lo=$(( STEALTHVM_AMD_CPPC_LOWEST ))
    local nom=$(( STEALTHVM_AMD_CPPC_NOMINAL ))
    local hi=$(( STEALTHVM_AMD_CPPC_HIGHEST ))
    (( lo < nom && nom < hi )) \
        || die_m "CPPC perf triple not strictly increasing: lowest=${lo} nominal=${nom} highest=${hi}"
}

ap_write_modprobe() {
    local tmp
    install -d -m 0755 -o root -g root "$(dirname "${AMD_MODPROBE_FILE}")"
    tmp=$(mktemp "${AMD_MODPROBE_FILE}.XXXXXX")
    {
        printf '# Generated by modules/36-amd-platform.sh @ %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf '# R11 D5: AMD KVM module params. Reboot or reload kvm.ko to take effect.\n'
        # R18 F4: param names below MUST equal the first arg of the
        # corresponding module_param_named() declaration in patches/kvm/*;
        # modprobe silently ignores unknown options (so a typo'd gate just
        # leaves the kvm.ko default in place). amd_microcode_revision is
        # declared by 00-stealthvm-params-def.patch as
        #   module_param_named(amd_microcode_revision, stealthvm_amd_microcode_revision, uint, 0644);
        # hence the userspace name is amd_microcode_revision, not
        # stealthvm_amd_microcode_revision (the backing C var). The same
        # applies to amd_rapl / amd_microcode / amd_cppc* .
        # F1: the microcode gate is the single header knob amd_microcode
        # (backing variable stealthvm_amd_microcode); the old
        # stealthvm_amd_microcode_enable parameter no longer exists.
        printf 'options kvm'
        [[ "${STEALTHVM_AMD_MICROCODE}" == "1" ]] && \
            printf ' amd_microcode=Y amd_microcode_revision=%d' \
                "$(( STEALTHVM_AMD_MICROCODE_REVISION ))"
        [[ "${STEALTHVM_AMD_RAPL}" == "1" ]] && {
            printf ' amd_rapl=Y'
            # F1: only the live amd_rapl_tdp_uw (microwatts) knob exists;
            # the removed amd_rapl_taskspec/canonical toggles are no longer
            # emitted here or pushed by module 38.
            # R19 F6: resolve per-profile TDP in microwatts from the corpus.
            # templates/profile-corpus.sh emits STEALTHVM_PROFILE_TDP_UW for
            # each AMD row into /opt/stealthvm/profile-env (Genoa 9654/9354
            # = 360 W, Bergamo 9754 = 360 W, Siena 8534PN = 200 W, Turin
            # 9755 = 500 W); ap_load_profile() sources that file above. The
            # :- fallback mirrors STEALTHVM_PROFILE_TDP_UW_DEFAULT in
            # patches/kvm/amd-rapl.patch (Genoa 360 W = 360_000_000 uW) so
            # a corpus that forgets the field degrades to the kvm.ko
            # built-in default instead of a zero that would freeze the
            # emulated RAPL energy counter. The userspace param name below
            # (stealthvm_amd_rapl_tdp_uw) MUST equal the first arg of the
            # module_param_named() in that patch -- see the R18 F4 note
            # above for why abbreviating it breaks silently.
            printf ' stealthvm_amd_rapl_tdp_uw=%u' \
                "$(( ${STEALTHVM_PROFILE_TDP_UW:-360000000} ))"
        }
        [[ "${STEALTHVM_AMD_CPPC}" == "1" ]] && \
            printf ' amd_cppc=Y amd_cppc_lowest=%d amd_cppc_nominal=%d amd_cppc_highest=%d' \
                "$(( STEALTHVM_AMD_CPPC_LOWEST ))" \
                "$(( STEALTHVM_AMD_CPPC_NOMINAL ))" \
                "$(( STEALTHVM_AMD_CPPC_HIGHEST ))"
        printf '\n'
    } > "${tmp}"
    install -m 0644 -o root -g root "${tmp}" "${AMD_MODPROBE_FILE}"
    rm -f "${tmp}"
    log "wrote ${AMD_MODPROBE_FILE}"
}

ap_write_env() {
    local tmp args
    install -d -m 0755 -o root -g root "$(dirname "${AMD_PLATFORM_ENV_FILE}")"
    tmp=$(mktemp "${AMD_PLATFORM_ENV_FILE}.XXXXXX")
    chmod 0600 "${tmp}"
    # Resolve PCI topology.
    args="$(amd_topology_qemu_args "${STEALTHVM_AMD_TOPOLOGY_PROFILE}")" \
        || die_m "amd-pci-topology: no row for '${STEALTHVM_AMD_TOPOLOGY_PROFILE}'"
    # M1: EVERY value is emitted %q-quoted so one containing spaces (the
    # -device / -machine / -global arg strings) round-trips cleanly through
    # `source` instead of the second word being executed as a command.
    {
        printf '# Generated by modules/36-amd-platform.sh @ %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf '# All values are %%q-quoted; source this file to consume them.\n'
        printf 'STEALTHVM_AMD_TOPOLOGY_PROFILE=%q\n' "${STEALTHVM_AMD_TOPOLOGY_PROFILE}"
        # H4: PCI args already carry the PSP device (gated by STEALTHVM_AMD_PSP,
        # slot normalized) from amd_topology_qemu_args, so there is no separate
        # STEALTHVM_AMD_PSP_ARGS line -- that removes the pre-fix double emit of
        # the PSP device (topology args + PSP_ARGS). STEALTHVM_AMD_PSP(_BDF) are
        # still recorded for provenance/consumers.
        printf 'STEALTHVM_AMD_PCI_ARGS=%q\n' "${args}"
        printf 'STEALTHVM_AMD_PSP=%q\n' "${STEALTHVM_AMD_PSP}"
        [[ "${STEALTHVM_AMD_PSP}" == "1" ]] && \
            printf 'STEALTHVM_AMD_PSP_BDF=%q\n' "${STEALTHVM_AMD_PSP_BDF}"
        if [[ "${STEALTHVM_AMD_ROOT_COMPLEX}" == "1" ]]; then
            case "${MACHINE_TYPE}" in
                amd-sp5) printf 'STEALTHVM_AMD_MACHINE_ARG=%q\n' "-machine amd-sp5" ;;
                q35|*)   printf 'STEALTHVM_AMD_MACHINE_ARG=%q\n' "-global q35-pcihost.amd-persona=on" ;;
            esac
        fi
        printf 'STEALTHVM_AMD_MICROCODE_REVISION=%q\n' "${STEALTHVM_AMD_MICROCODE_REVISION}"
    } > "${tmp}"
    install -m 0600 -o root -g root "${tmp}" "${AMD_PLATFORM_ENV_FILE}"
    rm -f "${tmp}"
    log "wrote ${AMD_PLATFORM_ENV_FILE}"
}

ap_write_libvirt() {
    # H4: normalize the PSP addr through the single shared rule so the libvirt
    # snippet, the QEMU args, and the m33 fragment all emit the same in-range
    # addr=0x<slot>.0x<fn> (never the raw out-of-range OEM label).
    local tmp psp_addr=""
    [[ "${STEALTHVM_AMD_PSP}" == "1" ]] && psp_addr="$(_amd_libvirt_psp_addr "${STEALTHVM_AMD_PSP_BDF}")"
    install -d -m 0755 -o root -g root "$(dirname "${AMD_LIBVIRT_SNIPPET}")"
    tmp=$(mktemp "${AMD_LIBVIRT_SNIPPET}.XXXXXX")
    {
        printf '<!-- modules/36-amd-platform.sh @ %s -->\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf '<qemu:commandline xmlns:qemu="http://libvirt.org/schemas/domain/qemu/1.0">\n'
        if [[ "${STEALTHVM_AMD_ROOT_COMPLEX}" == "1" ]]; then
            printf '  <qemu:arg value="-global"/>\n'
            printf '  <qemu:arg value="q35-pcihost.amd-persona=on"/>\n'
        fi
        if [[ "${STEALTHVM_AMD_PSP}" == "1" ]]; then
            printf '  <qemu:arg value="-device"/>\n'
            printf '  <qemu:arg value="amd-psp,addr=%s"/>\n' "${psp_addr}"
        fi
        printf '</qemu:commandline>\n'
    } > "${tmp}"
    install -m 0644 -o root -g root "${tmp}" "${AMD_LIBVIRT_SNIPPET}"
    rm -f "${tmp}"
    log "wrote ${AMD_LIBVIRT_SNIPPET}"
}

ap_sentinel() {
    install -d -m 0755 "${STEALTHVM_PREFIX}"
    : > "${AMD_APPLY_SENTINEL}"
    chmod 0644 "${AMD_APPLY_SENTINEL}"
    log "sentinel at ${AMD_APPLY_SENTINEL}; m08/m09 pick up KVM + QEMU AMD patches on next rebuild"
}

ap_summary() {
    {
        printf 'module: %s\n' "${MODULE_NAME}"
        printf 'timestamp: %s\n' "$(date -Iseconds)"
        printf 'amd_profile=%s topology=%s\n' \
               "${STEALTHVM_AMD_PROFILE:-<unset>}" "${STEALTHVM_AMD_TOPOLOGY_PROFILE}"
        printf 'microcode=%s(rev=%s) root_complex=%s psp=%s(bdf=%s)\n' \
               "${STEALTHVM_AMD_MICROCODE}" "${STEALTHVM_AMD_MICROCODE_REVISION}" \
               "${STEALTHVM_AMD_ROOT_COMPLEX}" \
               "${STEALTHVM_AMD_PSP}" "${STEALTHVM_AMD_PSP_BDF}"
        printf 'rapl=%s(tdp_uw=%s) cppc=%s(l=%s n=%s h=%s)\n' \
               "${STEALTHVM_AMD_RAPL}" "${STEALTHVM_AMD_RAPL_TDP_UW:-}" \
               "${STEALTHVM_AMD_CPPC}" \
               "${STEALTHVM_AMD_CPPC_LOWEST}" "${STEALTHVM_AMD_CPPC_NOMINAL}" "${STEALTHVM_AMD_CPPC_HIGHEST}"
        printf 'modprobe=%s env=%s snippet=%s sentinel=%s\n' \
               "${AMD_MODPROBE_FILE}" "${AMD_PLATFORM_ENV_FILE}" \
               "${AMD_LIBVIRT_SNIPPET}" "${AMD_APPLY_SENTINEL}"
    } > "${SUMMARY_FILE}"
    chmod 0600 "${SUMMARY_FILE}"
}

main() {
    log "begin"
    [[ ${EUID:-$(id -u)} -eq 0 ]] || die_m "must run as root"
    # AR-48: honor uninstall BEFORE the enable gate so "disable + remove"
    # (STEALTHVM_AMD_PLATFORM_ENABLE=0 + STEALTHVM_AMD_PLATFORM_UNINSTALL=1)
    # actually removes the artifacts and reports a verified result, instead of
    # exiting success at the disable check with apply markers left behind.
    [[ "${STEALTHVM_AMD_PLATFORM_UNINSTALL}" == "1" ]] && ap_uninstall
    [[ "${STEALTHVM_AMD_PLATFORM_ENABLE}" == "1" ]] || { log "disabled (STEALTHVM_AMD_PLATFORM_ENABLE=0)"; exit 0; }
    have install mktemp || die_m "need install/mktemp"

    ap_load_profile
    ap_check_amd_profile_set
    # R16 F8: audit-nit vendor_rewrite gate (shared helper from lib/profile-env.sh).
    # ap_check_amd_profile_set already filters non-AMD profiles with exit 0;
    # this adds the STEALTHVM_VENDOR_REWRITE=1 scalar check so m36 never writes
    # AMD modprobe/libvirt artifacts on a profile where R3 vendor rewrite was
    # not opted in.
    if ! stealthvm_require_vendor_rewrite_active "${MODULE_NAME}"; then
        log "vendor_rewrite gate closed; skipping AMD platform step"
        exit 0
    fi
    ap_validate_invariants
    ap_write_modprobe
    ap_write_env
    ap_write_libvirt
    ap_sentinel
    ap_summary
    log "done"
}

main "$@"
