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
# Order (M-21): every check that can fail runs before the first write, so a
# failed run leaves the previous profile-env, and nothing else, in place.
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
if [[ -e "${STEALTHVM_CONF}" ]]; then
    # Same loader as every other module: conf.d fragments and the optional
    # hardware manifest are applied too (in memory; see pe_write_hw_env).
    load_config "${STEALTHVM_CONF}"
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
    local canon raw="${STEALTHVM_PROFILE}"
    # AR-11: 'auto' is not resolvable at the profile-env stage. modules/00
    # runs before CPU detection (modules/11), so host-CPUID-derived auto
    # selection is unavailable here; the corpus has no 'auto' row either.
    # Reject it with actionable guidance BEFORE any host change (this runs
    # before pe_write_env) instead of dying with an opaque "cannot resolve".
    case "${raw,,}" in
        auto)
            die_m "STEALTHVM_PROFILE='auto' 는 profile-env 단계(modules/00)에서 지원하지 않습니다. \
00 이 CPU 감지(modules/11)보다 먼저 실행되므로 host-CPUID 기반 자동 선택을 할 수 없습니다. \
stealthvm.conf 에서 구체 프로필을 지정하세요: off | adl-p | rpl-s | skx-sp | clx-sp | icx-sp | spr-sp \
(AMD: genoa | bergamo | siena | turin)."
            ;;
    esac
    canon=$(bash "${CORPUS}" resolve "${raw}") \
        || die_m "cannot resolve STEALTHVM_PROFILE='${raw}'"
    printf '%s' "${canon}"
}

# pe_profile_is_amd <canonical-name>
#   Return 0 for the AMD canonical submodel names the corpus `env`
#   subcommand dispatches through profile_export_env_amd (which emits
#   NAME/INT/BASE + the SMBIOS envelope, NOT the Intel VMX/ARCH_CAP set).
#   Kept in lockstep with the AMD case arms in templates/profile-corpus.sh.
pe_profile_is_amd() {
    case "$1" in
        genoa-9654|genoa-9354|bergamo-9754|siena-8534pn|turin-9755) return 0 ;;
        *) return 1 ;;
    esac
}

pe_write_env() {
    local canon="$1" tmp body lock
    install -d -m 0755 -o root -g root "$(dirname "${STEALTHVM_PROFILE_ENV_FILE}")"
    # Generate body via the corpus formatter so this writer stays
    # single-purpose (no variable-name duplication across files). The
    # corpus `env` subcommand dispatches Intel vs AMD personas internally.
    #
    # AR-13: install.sh exports the operator's entire STEALTHVM_* config via
    # `set -a`, so a plain child would inherit all of it -- and the AMD
    # emitter's `compgen -v | grep '^STEALTHVM_'` dump would freeze unrelated
    # config knobs into profile-env (a cross-generation leak: downstreams then
    # source a stale snapshot that can diverge from a later config edit). The
    # corpus takes the profile as an ARGUMENT and needs none of those vars as
    # input, so strip every inherited exported STEALTHVM_* from the child
    # except the corpus overlay-path knobs. Only the persona the corpus itself
    # derives then lands in profile-env.
    local -a __strip=()
    local __v
    while IFS= read -r __v; do
        case "${__v}" in
            STEALTHVM_PROFILE_CORPUS_INTEL|STEALTHVM_PROFILE_CORPUS_AMD) continue ;;
            STEALTHVM_*) __strip+=( -u "${__v}" ) ;;
        esac
    done < <(compgen -e | grep '^STEALTHVM_' || true)
    body=$(env ${__strip[@]+"${__strip[@]}"} bash "${CORPUS}" env "${canon}") \
        || die_m "corpus env emit failed for ${canon}"

    # AR-12: render to an ISOLATED temp file in the target directory, verify
    # it against the SELECTED profile's vendor schema, and only THEN replace
    # the live file. Previously the body was installed first and verified
    # afterwards, so an AMD profile (whose body intentionally omits the Intel
    # VMX/ARCH_CAP fields) failed the hardcoded 8-var Intel check *after* the
    # bad file was already live -- and a later run then mistook that invalid
    # file for a valid cache. A failed render/verify is now removed and never
    # activated; the previous good profile-env is left untouched.
    tmp=$(mktemp "${STEALTHVM_PROFILE_ENV_FILE}.XXXXXX") \
        || die_m "cannot create temp next to ${STEALTHVM_PROFILE_ENV_FILE}"
    chmod 0600 "${tmp}"
    chown root:root "${tmp}" 2>/dev/null || true
    printf '%s\n' "${body}" > "${tmp}"

    if ! pe_verify_body "${tmp}" "${canon}"; then
        rm -f "${tmp}"
        die_m "rendered profile-env for '${canon}' failed schema verification; \
live file left unchanged (see stderr)"
    fi
    # M-09: mark the VM this shared env belongs to; module 06 refuses a file
    # stamped for another VM. Marking after verification keeps the profile
    # schema check untouched.
    printf 'STEALTHVM_ENV_VM=%q\n' "${VM_NAME:-}" >> "${tmp}"

    # Serialise the atomic replace so two concurrent module-00 runs cannot
    # interleave a half-written file. flock on a sibling lockfile; degrade to
    # an unlocked rename if flock is unavailable (still atomic per-op). 0600
    # is load-bearing: a world-readable persona file is itself an operator-
    # detection surface, so the temp is pre-chmodded and rename preserves it.
    lock="${STEALTHVM_PROFILE_ENV_FILE}.lock"
    if have flock; then
        exec 9>"${lock}" || die_m "cannot open lock ${lock}"
        flock 9          || die_m "cannot acquire lock ${lock}"
    fi
    # Atomic replace: rename within the same directory (mode/owner already
    # set on the temp). mv -f is a single rename(2), unlike install's copy.
    if ! mv -f "${tmp}" "${STEALTHVM_PROFILE_ENV_FILE}"; then
        rm -f "${tmp}"
        die_m "atomic replace of ${STEALTHVM_PROFILE_ENV_FILE} failed"
    fi
    if have flock; then
        exec 9>&- 2>/dev/null || true
    fi
    log "wrote ${STEALTHVM_PROFILE_ENV_FILE} (0600 root:root) profile=${canon} (verified)"
}

# pe_verify_body <file> <canon>
#   Verify a CANDIDATE profile-env body (sources cleanly, carries every
#   required variable for the selected profile's vendor schema, and its
#   STEALTHVM_PROFILE_NAME matches the resolved canonical name so a stale or
#   foreign body can't masquerade as the requested profile). Returns 0 on
#   success, 1 on any failure (diagnostic to stderr). AR-12: the required
#   set is vendor-aware -- Intel/off rows carry the VMX/ARCH_CAP octet; AMD
#   rows (profile_export_env_amd) carry NAME/INT/BASE + the SMBIOS envelope
#   and intentionally omit the Intel-only fields, so applying the Intel
#   schema to them (as the old code did) was a guaranteed false failure.
pe_verify_body() {
    local f="$1" canon="$2" v
    local -a required
    if pe_profile_is_amd "${canon}"; then
        required=(
            STEALTHVM_PROFILE_NAME
            STEALTHVM_PROFILE_INT
            STEALTHVM_PROFILE_BASE
        )
    else
        required=(
            STEALTHVM_PROFILE_NAME
            STEALTHVM_PROFILE_INT
            STEALTHVM_PROFILE_CPUID_SIGNATURE
            STEALTHVM_PROFILE_ARCH_CAP
            STEALTHVM_PROFILE_TSX_CTRL
            STEALTHVM_PROFILE_SGX
            STEALTHVM_PROFILE_VMX_MISC_RATE
            STEALTHVM_PROFILE_SECONDARY_CTLS2_MASK
            STEALTHVM_PROFILE_SIDECHAN
        )
    fi
    # Source in a subshell to protect this script's own env.
    (
        set +u
        # shellcheck disable=SC1090
        . "${f}"
        if [[ "${STEALTHVM_PROFILE_NAME:-}" != "${canon}" ]]; then
            printf 'profile-env NAME=%s does not match requested %s\n' \
                "${STEALTHVM_PROFILE_NAME:-<unset>}" "${canon}" >&2
            exit 1
        fi
        for v in "${required[@]}"; do
            if [[ -z "${!v+x}" ]]; then
                printf 'missing %s in %s\n' "${v}" "${f}" >&2
                exit 1
            fi
        done
    ) || return 1
    log "verified candidate for '${canon}' (${#required[@]} required vars present)"
    return 0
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

# M-01: the only writer of the manifest's env file. load_config applies the
# manifest in memory, so modules that run without root do not need to write
# below /opt/stealthvm.
pe_write_hw_env() {
    [[ -n "${STEALTHVM_HW_PROFILE_JSON:-}" ]] || return 0
    stealthvm_apply_hw_profile \
        "${STEALTHVM_HW_PROFILE_ENV:-${STEALTHVM_PREFIX}/hardware-profile.env}"
}

pe_summary() {
    local canon="$1"
    mkdir -p "${STEALTHVM_RUN_DIR}"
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
    # M-21: validate the modules first. pe_write_env then verifies the candidate
    # body against the profile's vendor schema before it replaces the live file
    # (AR-12), so nothing after that point can reject the new profile-env.
    pe_validate_modules "${canon}"
    pe_write_env "${canon}"
    pe_write_hw_env
    pe_summary "${canon}"
    log "done"
}

main "$@"
