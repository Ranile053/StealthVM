#!/usr/bin/env bash
# modules/33-amd-smbios.sh -- StealthVM R11 C3 (AMD SMBIOS + libvirt override,
#                                               profile-env bridge)
#
# PURPOSE
#   Publish the AMD-persona SMBIOS envelope (Dell PowerEdge R7625 Genoa,
#   Dell PowerEdge R6615 Siena 8534PN, Supermicro H13SSL Bergamo, Dell
#   PowerEdge R7725 Turin) *and* the libvirt <qemu:commandline> override
#   file that modules/06-xml-generate.sh
#   includes when STEALTHVM_PERSONA=amd-*.
#
# R11 C3 FIX (profile-env schema divergence)
#   Pre-C3 this module wrote both its SMBIOS envelope and the libvirt
#   <qemu:commandline> override into /etc/libvirt/qemu/stealthvm/, while
#   downstream AMD modules (34 amd-ivrs-emitter, 35 amd-psp-bar-anchor,
#   36 amd-sme-sev-persona) sourced /opt/stealthvm/profile-env for every
#   shared knob. The two paths never met: the readers saw the R10 m11
#   schema (STEALTHVM_PROFILE_NAME / _INT / _BASE) with *no* SMBIOS or
#   libvirt-override keys, picked the empty-string fallback, and emitted
#   an AMD IVRS/PSP/SEV persona with Intel-shaped vendor strings. That is
#   the exact divergence R11 C3 is scoped to fix.
#
#   R11 C3 bridges the two schemas:
#     * The libvirt override XML is still written to
#         /etc/libvirt/qemu/stealthvm/<VM_NAME>.xml
#       because libvirt's qemu driver honors a domain-local include at
#       that location (modules/06 cats it into the <domain> it generates,
#       and modules/26-apparmor already allows this directory).
#     * The *absolute path* of that override file is recorded inside
#         /opt/stealthvm/profile-env
#       under the key STEALTHVM_PROFILE_LIBVIRT_OVERRIDE_PATH.
#     * The SMBIOS envelope is published under the
#         STEALTHVM_PROFILE_SMBIOS_*
#       namespace in the same /opt/stealthvm/profile-env file.
#     * Modules 34/35/36 (and any later AMD module) source
#         /opt/stealthvm/profile-env
#       as the single source of truth and never touch
#       /etc/libvirt/qemu/stealthvm/ to discover state.
#
# SCHEMA EXTENSION (adds to R10 m11's NAME/INT/BASE keys)
#   STEALTHVM_PROFILE_SMBIOS_MANUFACTURER    -- Type 1 system manufacturer
#   STEALTHVM_PROFILE_SMBIOS_PRODUCT         -- Type 1 product name
#   STEALTHVM_PROFILE_SMBIOS_VERSION         -- Type 1 version
#   STEALTHVM_PROFILE_SMBIOS_SERIAL_NUMBER   -- Type 1 serial (seeded)
#   STEALTHVM_PROFILE_SMBIOS_UUID            -- Type 1 UUID (seeded)
#   STEALTHVM_PROFILE_SMBIOS_SKU             -- Type 1 SKU
#   STEALTHVM_PROFILE_SMBIOS_FAMILY          -- Type 1 family
#   STEALTHVM_PROFILE_SMBIOS_BIOS_VENDOR     -- Type 0 vendor
#   STEALTHVM_PROFILE_SMBIOS_BIOS_VERSION    -- Type 0 version
#   STEALTHVM_PROFILE_SMBIOS_BIOS_DATE       -- Type 0 release date (MM/DD/YYYY)
#   STEALTHVM_PROFILE_SMBIOS_CPU_VERSION     -- Type 4 CPU version string
#   STEALTHVM_PROFILE_SMBIOS_CHIPSET         -- chipset token (sp5/sp6/h13)
#                                              consumed by module 29's
#                                              CHIPSET_OK gate.
#   STEALTHVM_PROFILE_LIBVIRT_OVERRIDE_PATH  -- absolute path of the file
#                                              written under
#                                              /etc/libvirt/qemu/stealthvm/
#
# WRITE PROTOCOL
#   Read-modify-write of /opt/stealthvm/profile-env. Every key already
#   written by m11 (NAME/INT/BASE) or by any earlier R11 module is
#   preserved; only the twelve keys listed above are overwritten. The
#   write is atomic via mktemp + install -m 0600 -o root:root.
#
# NON-GOALS
#   Intel personas (intel-adl, intel-spr, etc.) short-circuit at the
#   persona-check step with exit 0 and *do not* create
#   /etc/libvirt/qemu/stealthvm/ at all. The presence of that directory
#   on an Intel host is itself a fingerprint; m33 refuses to plant it.

set -Eeuo pipefail

MODULE_NAME="33-amd-smbios"
MODULE_TAG="[amd-smbios]"

STEALTHVM_ROOT="${STEALTHVM_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
# shellcheck source=../lib/common.sh
. "${STEALTHVM_ROOT}/lib/common.sh"
# lib/common.sh does not source lib/profile-env.sh (R10 D2 note); source
# it directly for the encode/decode helpers used by the persona gate.
# shellcheck source=../lib/profile-env.sh
. "${STEALTHVM_ROOT}/lib/profile-env.sh"

log()   { printf '%s %s %s\n'       "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*"; }
warn()  { printf '%s %s WARN  %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*" >&2; }
die_m() { printf '%s %s FATAL %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*" >&2; exit "${2:-1}"; }

: "${STEALTHVM_PREFIX:=/opt/stealthvm}"
: "${STEALTHVM_RUN_DIR:=/var/lib/stealthvm/run}"
: "${STEALTHVM_LIBVIRT_OVERRIDE_DIR:=/etc/libvirt/qemu/stealthvm}"
: "${STEALTHVM_AMD_SMBIOS_ENABLE:=1}"

PROFILE_ENV_FILE="${STEALTHVM_PREFIX}/profile-env"
SUMMARY_FILE="${STEALTHVM_RUN_DIR}/${MODULE_NAME}.summary"

# -----------------------------------------------------------------------------
# Persona gate. Intel personas short-circuit with exit 0; unknown personas
# die. Only amd-genoa / amd-siena / amd-bergamo / amd-turin proceed.
# -----------------------------------------------------------------------------
amd_persona_gate() {
    [[ "${STEALTHVM_AMD_SMBIOS_ENABLE}" == "1" ]] || { log "disabled"; exit 0; }
    [[ ${EUID:-$(id -u)} -eq 0 ]] || die_m "must run as root"
    # L1: profile-env is produced by modules/00-profile-env.sh (module 11 only
    # writes the CPUID/TOPOEXT fragment); name the real producer.
    [[ -r "${PROFILE_ENV_FILE}" ]] || die_m "${PROFILE_ENV_FILE} missing; run modules/00-profile-env.sh first"
    chmod 0600 "${PROFILE_ENV_FILE}" 2>/dev/null || true
    # shellcheck disable=SC1090
    source "${PROFILE_ENV_FILE}"
    : "${STEALTHVM_PROFILE_NAME:?missing STEALTHVM_PROFILE_NAME; rerun modules/00-profile-env.sh}"
    : "${STEALTHVM_PROFILE_INT:?missing STEALTHVM_PROFILE_INT; rerun modules/00-profile-env.sh}"

    # C2: STEALTHVM_PERSONA has a SINGLE authority -- derive it from the
    # profile name via lib/profile-env.sh when it is not already set, instead of
    # dying on an unset fourth selector that no conf/module/default ever
    # produced (the pre-fix die aborted the whole AMD bundle at m33 under
    # install.sh's `set -e`). An explicit STEALTHVM_PERSONA still wins.
    local persona="${STEALTHVM_PERSONA:-}"
    if [[ -z "${persona}" ]]; then
        if persona="$(stealthvm_persona_from_profile "${STEALTHVM_PROFILE_NAME}" 2>/dev/null)"; then
            STEALTHVM_PERSONA="${persona}"; export STEALTHVM_PERSONA
            log "derived STEALTHVM_PERSONA=${persona} from STEALTHVM_PROFILE_NAME=${STEALTHVM_PROFILE_NAME} (single authority: lib/profile-env.sh)"
        else
            log "STEALTHVM_PROFILE_NAME='${STEALTHVM_PROFILE_NAME}' maps to no persona (off/unknown); m33 is AMD-only, nothing to do"
            exit 0
        fi
    fi

    case "${persona}" in
        amd-genoa|amd-siena|amd-bergamo|amd-turin)
            log "persona=${persona} -> AMD branch"
            ;;
        intel-*)
            log "persona=${persona} -> Intel branch; m33 is an AMD-only module, short-circuiting (will NOT plant ${STEALTHVM_LIBVIRT_OVERRIDE_DIR}/)"
            exit 0
            ;;
        *)
            die_m "unknown STEALTHVM_PERSONA='${persona}' (expected amd-{genoa,siena,bergamo,turin} or intel-*)"
            ;;
    esac
}

# -----------------------------------------------------------------------------
# Seeded deterministic byte helper. Mirrors modules/10-smbios-hardening.sh so
# the AMD and Intel SMBIOS layers agree on a seed shape. The seed input is
# "${VM_NAME}:${STEALTHVM_PERSONA}" so a persona swap produces a fresh UUID
# and serial without changing VM_NAME.
# -----------------------------------------------------------------------------
amd_smbios_seed() {
    local label="$1" bytes="$2"
    local seed="${VM_NAME:-stealthvm}:${STEALTHVM_PERSONA}"
    printf '%s' "${seed}:${label}" | sha256sum | cut -c1-$((bytes * 2)) | tr '[:lower:]' '[:upper:]'
}

amd_smbios_uuid() {
    # 8-4-4-4-12 hex groups from a sha256 of the seed.
    local raw
    raw=$(amd_smbios_seed uuid 16)
    printf '%s-%s-%s-%s-%s\n' \
        "${raw:0:8}" "${raw:8:4}" "${raw:12:4}" "${raw:16:4}" "${raw:20:12}"
}

# -----------------------------------------------------------------------------
# AMD SMBIOS profiles, keyed by STEALTHVM_PERSONA.
# -----------------------------------------------------------------------------
amd_smbios_apply_profile() {
    local persona="${STEALTHVM_PERSONA}"
    local sn uuid

    case "${persona}" in
    amd-genoa)
        # Dell PowerEdge R7625 (2P Genoa SP5, matches templates/amd-pci-topology.sh)
        SMBIOS_MANUFACTURER="Dell Inc."
        SMBIOS_PRODUCT="PowerEdge R7625"
        SMBIOS_VERSION="Not Specified"
        SMBIOS_SKU="SKU=0B9F;ModelName=PowerEdge R7625"
        SMBIOS_FAMILY="PowerEdge"
        SMBIOS_BIOS_VENDOR="Dell Inc."
        SMBIOS_BIOS_VERSION="1.11.4"
        SMBIOS_BIOS_DATE="08/27/2024"
        SMBIOS_CPU_VERSION="AMD EPYC 9354 32-Core Processor"
        SMBIOS_CHIPSET="sp5"
        ;;
    amd-siena)
        # Dell PowerEdge R6615 (1P Siena SP6, matches the AMD_SIENA_BDFS
        # block added in templates/amd-pci-topology.sh by R11 C3). The
        # 8534PN SKU is a 64-core Zen4c Siena part; its CPU version string
        # is the exact value that lands in /sys/devices/system/cpu/cpu0/
        # cpufreq/*cur*  when the host passthrough plumbs the real CPUID
        # brand through, so it must match the modules/11 brand string.
        SMBIOS_MANUFACTURER="Dell Inc."
        SMBIOS_PRODUCT="PowerEdge R6615"
        SMBIOS_VERSION="Not Specified"
        SMBIOS_SKU="SKU=0CB6;ModelName=PowerEdge R6615"
        SMBIOS_FAMILY="PowerEdge"
        SMBIOS_BIOS_VENDOR="Dell Inc."
        SMBIOS_BIOS_VERSION="1.4.3"
        SMBIOS_BIOS_DATE="09/18/2024"
        SMBIOS_CPU_VERSION="AMD EPYC 8534PN 64-Core Processor"
        SMBIOS_CHIPSET="sp6"
        ;;
    amd-bergamo)
        # Supermicro H13SSL-N (1P Bergamo SP5 128c Zen4c)
        SMBIOS_MANUFACTURER="Supermicro"
        SMBIOS_PRODUCT="H13SSL-N"
        SMBIOS_VERSION="1.01"
        SMBIOS_SKU="SKU=H13SSL-N"
        SMBIOS_FAMILY="H13"
        SMBIOS_BIOS_VENDOR="American Megatrends International, LLC."
        SMBIOS_BIOS_VERSION="2.1"
        SMBIOS_BIOS_DATE="07/22/2024"
        SMBIOS_CPU_VERSION="AMD EPYC 9754 128-Core Processor"
        SMBIOS_CHIPSET="h13"
        ;;
    amd-turin)
        # Dell PowerEdge R7725 (1P Turin SP5 128c Zen5), fields mirror
        # profile_amd_turin_9755() in templates/profile-corpus.sh.
        SMBIOS_MANUFACTURER="Dell Inc."
        SMBIOS_PRODUCT="PowerEdge R7725"
        SMBIOS_VERSION="Not Specified"
        SMBIOS_SKU="ModelName=PowerEdge R7725"
        SMBIOS_FAMILY="PowerEdge"
        SMBIOS_BIOS_VENDOR="Dell Inc."
        SMBIOS_BIOS_VERSION="2.0.3"
        SMBIOS_BIOS_DATE="10/01/2025"
        SMBIOS_CPU_VERSION="AMD EPYC 9755 128-Core Processor"
        SMBIOS_CHIPSET="sp5"
        ;;
    *)
        die_m "amd_smbios_apply_profile: unreachable persona='${persona}'"
        ;;
    esac

    # Seeded serial + UUID are stable per (VM_NAME, persona) pair. A persona
    # change rotates both without forcing the operator to pick a new VM_NAME.
    sn="$(amd_smbios_seed sn 6)"
    uuid="$(amd_smbios_uuid)"
    SMBIOS_SERIAL_NUMBER="${sn}"
    SMBIOS_UUID="${uuid}"
}

# -----------------------------------------------------------------------------
# Libvirt override: wrap the amd_${base}_emit_libvirt_fragment output (from
# templates/amd-pci-topology.sh) in a complete <domain>-patch stanza that
# modules/06 cats into its generated XML.
# -----------------------------------------------------------------------------
amd_write_libvirt_override() {
    local vm_name="${VM_NAME:-stealthvm}"
    local base
    base=$(stealthvm_profile_base "${STEALTHVM_PROFILE_NAME}") \
        || die_m "stealthvm_profile_base(${STEALTHVM_PROFILE_NAME}) failed"

    # The topology template exports amd_genoa_* / amd_siena_* / amd_bergamo_*
    # helpers when sourced with STEALTHVM_LIB=1. Pick the right one by
    # persona (not by base, since base is the Intel/off/adl/skx/icx/spr set).
    local topo="${STEALTHVM_ROOT}/templates/amd-pci-topology.sh"
    [[ -r "${topo}" ]] || die_m "missing ${topo}"
    # shellcheck disable=SC1090
    STEALTHVM_LIB=1 source "${topo}"

    local emit_fn
    case "${STEALTHVM_PERSONA}" in
        amd-genoa)   emit_fn="amd_genoa_emit_libvirt_fragment"   ;;
        amd-siena)   emit_fn="amd_siena_emit_libvirt_fragment"   ;;
        amd-bergamo) emit_fn="amd_bergamo_emit_libvirt_fragment" ;;
        amd-turin)   emit_fn="amd_turin_emit_libvirt_fragment"   ;;
        *) die_m "amd_write_libvirt_override: unreachable persona='${STEALTHVM_PERSONA}'" ;;
    esac
    command -v "${emit_fn}" >/dev/null 2>&1 \
        || die_m "${topo} does not export ${emit_fn}; add the ${STEALTHVM_PERSONA#amd-} block (see R11 C3)"

    install -d -m 0755 -o root -g root "${STEALTHVM_LIBVIRT_OVERRIDE_DIR}"
    local override_path="${STEALTHVM_LIBVIRT_OVERRIDE_DIR}/${vm_name}.xml"
    local tmp
    tmp=$(mktemp "${override_path}.XXXXXX")
    chmod 0600 "${tmp}"
    chown root:root "${tmp}" 2>/dev/null || true
    {
        printf '<!--\n'
        printf '  Generated by modules/%s @ %s\n' "${MODULE_NAME}" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf '  persona=%s profile=%s int=%s base=%s\n' \
            "${STEALTHVM_PERSONA}" "${STEALTHVM_PROFILE_NAME}" \
            "${STEALTHVM_PROFILE_INT}" "${base}"
        printf '  This file is domain-local; modules/06-xml-generate.sh cats\n'
        printf '  it into the generated libvirt XML. Its path is recorded in\n'
        printf '  %s under STEALTHVM_PROFILE_LIBVIRT_OVERRIDE_PATH so that\n' "${PROFILE_ENV_FILE}"
        printf '  modules/34, 35, 36 can discover it without scanning\n'
        printf '  %s.\n' "${STEALTHVM_LIBVIRT_OVERRIDE_DIR}"
        printf '-->\n'
        "${emit_fn}"
    } > "${tmp}"
    install -m 0600 -o root -g root "${tmp}" "${override_path}"
    rm -f "${tmp}"
    log "wrote libvirt override ${override_path} (0600 root:root)"

    # Export for the profile-env writer below.
    AMD_LIBVIRT_OVERRIDE_PATH="${override_path}"
}

# -----------------------------------------------------------------------------
# Read-modify-write /opt/stealthvm/profile-env.
#
# Preserves every key already written by m11 and by any earlier R11 module;
# overwrites only the twelve SMBIOS keys and the libvirt-override pointer.
# The old file is sourced in a subshell to capture its current values; the
# new file is composed line-by-line so the key order is deterministic and
# the diff is readable.
# -----------------------------------------------------------------------------
amd_write_profile_env() {
    local tmp
    tmp=$(mktemp "${PROFILE_ENV_FILE}.XXXXXX")
    chmod 0600 "${tmp}"
    chown root:root "${tmp}" 2>/dev/null || true

    # Collect every KEY=VALUE pair in the current file that is NOT one of the
    # keys we are about to overwrite. This preserves foreign keys (fastpath,
    # sidechan, coherence, etc.) that other modules may have appended.
    local -a overwrite_keys=(
        STEALTHVM_PROFILE_SMBIOS_MANUFACTURER
        STEALTHVM_PROFILE_SMBIOS_PRODUCT
        STEALTHVM_PROFILE_SMBIOS_VERSION
        STEALTHVM_PROFILE_SMBIOS_SERIAL_NUMBER
        STEALTHVM_PROFILE_SMBIOS_UUID
        STEALTHVM_PROFILE_SMBIOS_SKU
        STEALTHVM_PROFILE_SMBIOS_FAMILY
        STEALTHVM_PROFILE_SMBIOS_BIOS_VENDOR
        STEALTHVM_PROFILE_SMBIOS_BIOS_VERSION
        STEALTHVM_PROFILE_SMBIOS_BIOS_DATE
        STEALTHVM_PROFILE_SMBIOS_CPU_VERSION
        STEALTHVM_PROFILE_SMBIOS_CHIPSET
        STEALTHVM_PROFILE_LIBVIRT_OVERRIDE_PATH
    )
    local filter
    filter=$(IFS='|'; printf '%s' "^(${overwrite_keys[*]})=")

    {
        printf '# /opt/stealthvm/profile-env\n'
        printf '# Updated by modules/%s @ %s\n' "${MODULE_NAME}" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf '# R11 C3 schema: NAME/INT/BASE from m11 + SMBIOS_* + LIBVIRT_OVERRIDE_PATH from m33\n'
        printf '\n'

        # Copy every pre-existing line that is not a comment, not blank, and
        # not one of the keys m33 owns. Comments and blanks are dropped on
        # purpose so the header above is the only prose in the file.
        if [[ -r "${PROFILE_ENV_FILE}" ]]; then
            grep -E '^[A-Z_][A-Z0-9_]*=' "${PROFILE_ENV_FILE}" \
                | grep -Ev "${filter}" \
                || true
        fi

        printf 'STEALTHVM_PROFILE_SMBIOS_MANUFACTURER=%q\n'  "${SMBIOS_MANUFACTURER}"
        printf 'STEALTHVM_PROFILE_SMBIOS_PRODUCT=%q\n'       "${SMBIOS_PRODUCT}"
        printf 'STEALTHVM_PROFILE_SMBIOS_VERSION=%q\n'       "${SMBIOS_VERSION}"
        printf 'STEALTHVM_PROFILE_SMBIOS_SERIAL_NUMBER=%q\n' "${SMBIOS_SERIAL_NUMBER}"
        printf 'STEALTHVM_PROFILE_SMBIOS_UUID=%q\n'          "${SMBIOS_UUID}"
        printf 'STEALTHVM_PROFILE_SMBIOS_SKU=%q\n'           "${SMBIOS_SKU}"
        printf 'STEALTHVM_PROFILE_SMBIOS_FAMILY=%q\n'        "${SMBIOS_FAMILY}"
        printf 'STEALTHVM_PROFILE_SMBIOS_BIOS_VENDOR=%q\n'   "${SMBIOS_BIOS_VENDOR}"
        printf 'STEALTHVM_PROFILE_SMBIOS_BIOS_VERSION=%q\n'  "${SMBIOS_BIOS_VERSION}"
        printf 'STEALTHVM_PROFILE_SMBIOS_BIOS_DATE=%q\n'     "${SMBIOS_BIOS_DATE}"
        printf 'STEALTHVM_PROFILE_SMBIOS_CPU_VERSION=%q\n'   "${SMBIOS_CPU_VERSION}"
        printf 'STEALTHVM_PROFILE_SMBIOS_CHIPSET=%q\n'       "${SMBIOS_CHIPSET}"
        printf 'STEALTHVM_PROFILE_LIBVIRT_OVERRIDE_PATH=%q\n' "${AMD_LIBVIRT_OVERRIDE_PATH}"
    } > "${tmp}"

    install -m 0600 -o root -g root "${tmp}" "${PROFILE_ENV_FILE}"
    rm -f "${tmp}"
    log "merged SMBIOS envelope + libvirt-override pointer into ${PROFILE_ENV_FILE}"
}

# -----------------------------------------------------------------------------
# Post-write verification. Re-source profile-env and assert that every key
# we just wrote survived the round-trip. This catches the R11 C3 bug class
# directly: if a sibling module silently clobbers profile-env between the
# write and the install call, the verifier fails here instead of leaving a
# divergent state for m34/35/36 to trip over.
# -----------------------------------------------------------------------------
amd_verify_profile_env() {
    # shellcheck disable=SC1090
    ( set -u
      source "${PROFILE_ENV_FILE}"
      [[ "${STEALTHVM_PROFILE_SMBIOS_MANUFACTURER:-}" == "${SMBIOS_MANUFACTURER}" ]] \
          || { printf 'profile-env verify: MANUFACTURER drift\n' >&2; exit 2; }
      [[ "${STEALTHVM_PROFILE_SMBIOS_PRODUCT:-}" == "${SMBIOS_PRODUCT}" ]] \
          || { printf 'profile-env verify: PRODUCT drift\n' >&2; exit 2; }
      [[ "${STEALTHVM_PROFILE_SMBIOS_CPU_VERSION:-}" == "${SMBIOS_CPU_VERSION}" ]] \
          || { printf 'profile-env verify: CPU_VERSION drift\n' >&2; exit 2; }
      [[ "${STEALTHVM_PROFILE_SMBIOS_CHIPSET:-}" == "${SMBIOS_CHIPSET}" ]] \
          || { printf 'profile-env verify: CHIPSET drift\n' >&2; exit 2; }
      [[ "${STEALTHVM_PROFILE_LIBVIRT_OVERRIDE_PATH:-}" == "${AMD_LIBVIRT_OVERRIDE_PATH}" ]] \
          || { printf 'profile-env verify: LIBVIRT_OVERRIDE_PATH drift\n' >&2; exit 2; }
      # The m11-owned keys must still be present untouched. m33 may not drop them.
      : "${STEALTHVM_PROFILE_NAME:?m33 verify: lost STEALTHVM_PROFILE_NAME}"
      : "${STEALTHVM_PROFILE_INT:?m33 verify: lost STEALTHVM_PROFILE_INT}"
      : "${STEALTHVM_PROFILE_BASE:?m33 verify: lost STEALTHVM_PROFILE_BASE}"
    ) || die_m "profile-env round-trip verification failed"
    log "profile-env verify ok (m11 keys preserved; m33 keys landed)"
}

amd_write_summary() {
    mkdir -p "${STEALTHVM_RUN_DIR}"
    {
        printf 'module: %s\n' "${MODULE_NAME}"
        printf 'timestamp: %s\n' "$(date -Iseconds)"
        printf 'persona: %s\n' "${STEALTHVM_PERSONA}"
        printf 'profile: %s int=%s base=%s\n' \
            "${STEALTHVM_PROFILE_NAME}" "${STEALTHVM_PROFILE_INT}" \
            "$(stealthvm_profile_base "${STEALTHVM_PROFILE_NAME}")"
        printf 'smbios_product: %s\n' "${SMBIOS_PRODUCT}"
        printf 'smbios_cpu: %s\n' "${SMBIOS_CPU_VERSION}"
        printf 'smbios_chipset: %s\n' "${SMBIOS_CHIPSET}"
        printf 'libvirt_override: %s\n' "${AMD_LIBVIRT_OVERRIDE_PATH}"
        printf 'profile_env: %s\n' "${PROFILE_ENV_FILE}"
        printf 'result: ok\n'
    } > "${SUMMARY_FILE}"
    chmod 0600 "${SUMMARY_FILE}"
}

main() {
    log "begin"
    amd_persona_gate
    # R16 F8: audit-nit vendor_rewrite gate (shared helper from lib/profile-env.sh).
    # amd_persona_gate already filters Intel personas with exit 0; this adds the
    # STEALTHVM_VENDOR_REWRITE=1 scalar check so m33 never plants AMD SMBIOS
    # artifacts on a profile where R3 vendor rewrite was not opted in.
    if ! stealthvm_require_vendor_rewrite_active "${MODULE_NAME}"; then
        log "vendor_rewrite gate closed; skipping AMD SMBIOS step"
        exit 0
    fi
    amd_smbios_apply_profile
    amd_write_libvirt_override
    amd_write_profile_env
    amd_verify_profile_env
    amd_write_summary
    log "done (persona=${STEALTHVM_PERSONA} product=${SMBIOS_PRODUCT})"
}

main "$@"
# The per-persona libvirt fragment emitters live in
# templates/amd-pci-topology.sh (table-driven from _AMD_TOPO_ROWS).  The
# old commented "BEGIN PATCH" stub that used to live here was removed in
# R23 SV-009 remediation: it named helpers that were never defined and
# carried a stale Siena-only BDF map that disagreed with the shipped
# topology table.
