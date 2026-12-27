#!/usr/bin/env bash
# modules/00-profile-env.sh -- StealthVM R9 D5
#
# profile-env writer. Runs BEFORE every other module (filename sorts
# first under install.sh's `modules/*.sh` glob iteration) and emits
# /opt/stealthvm/profile-env, mode 0600 root:root, from the corpus in
# templates/profile-corpus.sh. Modules 11, 24, 25, 28, and any future
# module needing a persona-stable value MUST source that file first
# and use STEALTHVM_PROFILE_* as the authoritative source.
#
# Operator input: STEALTHVM_PROFILE in stealthvm.conf. Accepted forms:
#   integer:   0 1 2 3 4
#   short tag: off adl rpl skx clx icx spr
#   canonical: adl-p rpl-s skx-sp clx-sp icx-sp spr-sp
# The resolver (templates/profile-corpus.sh profile_resolve) canonicalises
# all three to the same row key, so downstreams never have to care.
#
# Env knobs:
#   STEALTHVM_PROFILE_ENV_ENABLE    (default 1)
#   STEALTHVM_PROFILE_ENV_VALIDATE  (default 1) -- run the corpus validator
#                                                  across modules/*.sh and
#                                                  refuse on cross-row drift
#   STEALTHVM_PROFILE_ENV_FILE      (default /opt/stealthvm/profile-env)
#
# R13: extracted verbatim from templates/profile-corpus.sh (B11 fix).
# Only addition: explicit sourcing of lib/profile-env.sh so the canonical
# profile-name <-> int helpers are available to this writer and any
# future helpers called before downstream modules consume profile-env.

set -Eeuo pipefail

STEALTHVM_ROOT="${STEALTHVM_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
. "${STEALTHVM_ROOT}/lib/common.sh"
# shellcheck source=../lib/profile-env.sh
. "${STEALTHVM_ROOT}/lib/profile-env.sh"

# stealthvm.conf is optional at this very-first-module stage (install.sh
# may not have copied .example into place yet in a fresh checkout);
# tolerate its absence but still prefer its values when present.
STEALTHVM_CONF="${STEALTHVM_CONF:-${STEALTHVM_ROOT}/stealthvm.conf}"
if [[ -r "${STEALTHVM_CONF}" ]]; then
    # shellcheck disable=SC1090
    . "${STEALTHVM_CONF}"
fi

MODULE_NAME="00-profile-env"
MODULE_TAG="[profile-env]"
log()   { printf '%s %s %s\n'       "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*"; }
warn()  { printf '%s %s WARN  %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*" >&2; }
die_m() { printf '%s %s FATAL %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*" >&2; exit "${2:-1}"; }
have() { local _c; for _c in "$@"; do command -v "$_c" >/dev/null 2>&1 || return 1; done; }

: "${STEALTHVM_PREFIX:=/opt/stealthvm}"
: "${STEALTHVM_RUN_DIR:=/var/lib/stealthvm/run}"
: "${STEALTHVM_PROFILE_ENV_ENABLE:=1}"
: "${STEALTHVM_PROFILE_ENV_VALIDATE:=1}"
: "${STEALTHVM_PROFILE_ENV_FILE:=${STEALTHVM_PREFIX}/profile-env}"
: "${STEALTHVM_PROFILE:=adl-p}"

CORPUS="${STEALTHVM_ROOT}/templates/profile-corpus.sh"
SUMMARY_FILE="${STEALTHVM_RUN_DIR}/${MODULE_NAME}.summary"

mkdir -p "${STEALTHVM_RUN_DIR}"

pe_preflight() {
    [[ "${STEALTHVM_PROFILE_ENV_ENABLE}" == "1" ]] || { log "disabled"; exit 0; }
    [[ ${EUID:-$(id -u)} -eq 0 ]] || die_m "must run as root"
    have install mktemp bash || die_m "need install/mktemp/bash"
    [[ -r "${CORPUS}" ]] || die_m "missing corpus: ${CORPUS}"
    # Sanity: the corpus must at least parse.
    bash -n "${CORPUS}" || die_m "corpus does not parse: ${CORPUS}"
}

# Canonicalise STEALTHVM_PROFILE via the corpus resolver so the writer
# and all downstreams agree on the row key.
pe_resolve_profile() {
    local canon
    canon=$(bash "${CORPUS}" resolve "${STEALTHVM_PROFILE}") \
        || die_m "cannot resolve STEALTHVM_PROFILE='${STEALTHVM_PROFILE}'"
    printf '%s' "${canon}"
}

pe_write_env() {
    local canon="$1" tmp body
    install -d -m 0755 -o root -g root "$(dirname "${STEALTHVM_PROFILE_ENV_FILE}")"
    # Generate body via the corpus formatter so this writer stays
    # single-purpose (no variable-name duplication across files).
    body=$(bash "${CORPUS}" env "${canon}") \
        || die_m "corpus env emit failed for ${canon}"
    tmp=$(mktemp "${STEALTHVM_PROFILE_ENV_FILE}.XXXXXX")
    chmod 0600 "${tmp}"
    chown root:root "${tmp}" 2>/dev/null || true
    printf '%s\n' "${body}" > "${tmp}"
    # Atomic install with explicit mode/owner so a lingering umask or
    # ACL can't widen permissions. 0600 is load-bearing: a world-
    # readable persona file is itself an operator-detection surface
    # (any guest-visible side-channel that leaks /proc/<qemu>/root
    # would then disclose the profile).
    install -m 0600 -o root -g root "${tmp}" "${STEALTHVM_PROFILE_ENV_FILE}"
    rm -f "${tmp}"
    log "wrote ${STEALTHVM_PROFILE_ENV_FILE} (0600 root:root) profile=${canon}"
}

# Verify the file we just wrote sources cleanly and all eight required
# variables are set. Catches the case where a future corpus edit
# forgets a field; downstream modules will have been written assuming
# every field is present.
pe_verify_env() {
    local f="${STEALTHVM_PROFILE_ENV_FILE}" v
    local -a required=(
        STEALTHVM_PROFILE_NAME
        STEALTHVM_PROFILE_INT
        STEALTHVM_PROFILE_CPUID_SIGNATURE
        STEALTHVM_PROFILE_ARCH_CAP
        STEALTHVM_PROFILE_TSX_CTRL
        STEALTHVM_PROFILE_VMX_MISC_RATE
        STEALTHVM_PROFILE_SECONDARY_CTLS2_MASK
        STEALTHVM_PROFILE_SIDECHAN
    )
    # Source in a subshell to protect this script's own env.
    (
        set +u
        # shellcheck disable=SC1090
        . "${f}"
        for v in "${required[@]}"; do
            if [[ -z "${!v+x}" ]]; then
                printf 'missing %s in %s\n' "${v}" "${f}" >&2
                exit 1
            fi
        done
    ) || die_m "profile-env missing required var; see stderr"
    log "verified: all 8 STEALTHVM_PROFILE_* vars present"
}

# Run the corpus validator across modules/*.sh. Fails install on any
# cross-row drift (a module hardcoding a value that belongs to a
# different profile row), unless STEALTHVM_PROFILE_ENV_VALIDATE=0.
pe_validate_modules() {
    [[ "${STEALTHVM_PROFILE_ENV_VALIDATE}" == "1" ]] || { log "validator disabled"; return 0; }
    local canon="$1"
    if bash "${CORPUS}" validate "${STEALTHVM_ROOT}" "${canon}"; then
        log "corpus validator clean across modules/*.sh"
    else
        die_m "corpus validator found cross-row drift (see above). \
Fix the offending module to reference STEALTHVM_PROFILE_* instead of \
a hardcoded hex, or export STEALTHVM_PROFILE_ENV_VALIDATE=0 to \
temporarily bypass (NOT recommended)."
    fi
}

pe_summary() {
    local canon="$1"
    {
        printf 'module: %s\n' "${MODULE_NAME}"
        printf 'timestamp: %s\n' "$(date -Iseconds)"
        printf 'profile_input: %s\n' "${STEALTHVM_PROFILE}"
        printf 'profile_canonical: %s\n' "${canon}"
        printf 'profile_env_file: %s\n' "${STEALTHVM_PROFILE_ENV_FILE}"
        printf 'corpus: %s\n' "${CORPUS}"
        printf 'validator: %s\n' "${STEALTHVM_PROFILE_ENV_VALIDATE}"
    } > "${SUMMARY_FILE}"
    chmod 0600 "${SUMMARY_FILE}"
    log "summary at ${SUMMARY_FILE}"
}

main() {
    log "begin"
    pe_preflight
    local canon
    canon=$(pe_resolve_profile)
    pe_write_env "${canon}"
    pe_verify_env
    pe_validate_modules "${canon}"
    pe_summary "${canon}"
    log "done"
}

main "$@"
