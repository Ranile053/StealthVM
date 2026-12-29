# shellcheck shell=bash
# Bash 4.4+ helpers for hardware_profile.py manifests. Source this file.
#
# It only defines functions: it changes no shell option or trap, never calls exit, and
# works with or without `set -euo pipefail` in the caller. Functions return 0 on success,
# 1 for an invalid manifest or a mismatch, 2 for misuse or I/O errors. Messages go to
# stderr and name variables, never values; set -x and set -v are off inside them.
# Files are handled through `command`, which skips the caller's aliases and functions.
#
# Optional settings:
#   HWPROFILE_PYTHON  Python 3.8+ interpreter (default: python3, then python)
#   HWPROFILE_MAP     mapping to use when none is given
#                     (default: examples/hardware-profile.map.json)
# hwprofile_resolve_from_env has its own settings, listed there.

_HWPROFILE_ROOT=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd) || _HWPROFILE_ROOT=.
_HWPROFILE_LAST_MAP=${_HWPROFILE_LAST_MAP:-}

_hwprofile_say() {
    printf 'hwprofile: %s\n' "$1" >&2
}

_hwprofile_tool() {
    local python
    local -a candidates=(python3 python)
    if [[ -n ${HWPROFILE_PYTHON:-} ]]; then
        candidates=("$HWPROFILE_PYTHON")
    fi
    for python in "${candidates[@]}"; do
        # Run it: on Windows, python3 can be a stub that only opens the app store.
        if "$python" -I -c 'import sys; sys.exit(sys.version_info < (3, 8))' >/dev/null 2>&1; then
            "$python" -I "$_HWPROFILE_ROOT/scripts/hardware_profile.py" "$@"
            return
        fi
    done
    _hwprofile_say 'no working Python 3.8+ found; set HWPROFILE_PYTHON'
    return 2
}

# _hwprofile_same A B: compare exactly. [[ ]] ignores case if the caller set nocasematch.
_hwprofile_same() {
    [ "$1" = "$2" ]
}

# _hwprofile_write FILE TEXT: atomically replace FILE, readable by the owner only.
_hwprofile_write() {
    local temporary
    if [[ ! -d $1 ]] && temporary=$(umask 077 && command mktemp -- "$1.XXXXXX"); then
        if command chmod -- 600 "$temporary" && printf '%s\n' "$2" >|"$temporary" &&
            command mv -f -- "$temporary" "$1"; then
            return 0
        fi
        command rm -f -- "$temporary"
    fi
    _hwprofile_say "cannot write $1"
    return 2
}

# _hwprofile_store FILE TEXT: like _hwprofile_write, but refuse to replace a link or anything
# else that is not a regular file, and create a missing directory (not writable by others).
_hwprofile_store() {
    if [[ $1 == */ || -L $1 || (-e $1 && ! -f $1) ]]; then
        _hwprofile_say "refusing to replace $1: not a regular file"
        return 2
    fi
    if [[ $1 == */* ]] && ! (umask go-w && command mkdir -p -- "${1%/*}/"); then
        _hwprofile_say "cannot create the directory of $1"
        return 2
    fi
    _hwprofile_write "$1" "$2"
}

# _hwprofile_load TEXT: export the NAME='value' lines of TEXT, as if sourced with set -a.
_hwprofile_load() {
    local -
    set -a
    eval "$1" # quoted by shlex.quote, names checked by the tool
}

# _hwprofile_load_unnamed TEXT: pass TEXT through a private temporary file and export it.
# The file loses its name while it is still empty. So no error, signal or exit can leave
# values behind, and there is no need for a trap that could replace one of the caller's.
_hwprofile_load_unnamed() {
    local _hwprofile_file _hwprofile_text
    if _hwprofile_file=$(umask 077 && command mktemp -- "${TMPDIR:-/tmp}/hwprofile.XXXXXX"); then
        if {
            command rm -f -- "$_hwprofile_file" && printf '%s\n' "$1" >&4 && _hwprofile_text=$(command cat <&3)
        } 3<"$_hwprofile_file" 4>|"$_hwprofile_file"; then
            _hwprofile_load "$_hwprofile_text"
            return
        fi
        command rm -f -- "$_hwprofile_file"
    fi
    _hwprofile_say "cannot use a temporary file in ${TMPDIR:-/tmp}"
    return 2
}

# _hwprofile_assignable TEXT: check that every variable assigned in TEXT would take its value
# unchanged. A readonly one cannot. Integer, case-changing, reference and array variables
# alter or redirect it, and an integer one even runs a $(command) inside a quoted value.
_hwprofile_assignable() {
    local _hwprofile_line
    while IFS= read -r _hwprofile_line; do
        if [[ ! $(declare -p "${_hwprofile_line%%=*}" 2>/dev/null) =~ ^(declare\ -[-tx]+\ |$) ]]; then
            _hwprofile_say "${_hwprofile_line%%=*} is readonly, typed or an array in this shell; nothing exported"
            return 2
        fi
    done <<<"$1"
}

# _hwprofile_remember_map MAPPING: the default of hwprofile_validate_env, still valid after cd.
_hwprofile_remember_map() {
    case $1 in
        /* | [A-Za-z]:[\\/]*) _HWPROFILE_LAST_MAP=$1 ;;
        *) _HWPROFILE_LAST_MAP=$PWD/$1 ;;
    esac
}

# _hwprofile_derive MANIFEST MAPPING: fill the caller's array _hwprofile_values by name.
_hwprofile_derive() {
    local _hwprofile_lines _hwprofile_line
    _hwprofile_lines=$(_hwprofile_tool env "$1" --map "$2") || return
    while IFS= read -r _hwprofile_line; do
        eval "_hwprofile_values[${_hwprofile_line%%=*}]=${_hwprofile_line#*=}"
    done <<<"$_hwprofile_lines"
}

# _hwprofile_difference ACTUAL EXPECTED: say where two values differ without showing them.
_hwprofile_difference() {
    local low=0 middle high
    high=$((${#1} < ${#2} ? ${#1} : ${#2}))
    while ((low < high)); do # low becomes the length of the common start
        middle=$(((low + high + 1) / 2))
        if _hwprofile_same "${1:0:middle}" "${2:0:middle}"; then
            low=$middle
        else
            high=$((middle - 1))
        fi
    done
    printf 'differs from the manifest at character %d (length %d, manifest %d)' "$((low + 1))" "${#1}" "${#2}"
}

# hwprofile_export ENV_FILE MANIFEST [MAPPING]
# Validate MANIFEST, save its mapped NAME='value' lines to ENV_FILE and export them in
# the current shell. ENV_FILE may be "-" to save nothing. Failure exports nothing.
hwprofile_export() {
    # Names that a mapping could also use would hide the caller's variable, so every
    # local has the prefix that hardware_profile.py refuses to map.
    local - _hwprofile_map _hwprofile_lines _hwprofile_line
    set +xv
    if [[ $# -lt 2 || $# -gt 3 ]]; then
        _hwprofile_say 'usage: hwprofile_export ENV_FILE MANIFEST [MAPPING]'
        return 2
    fi
    _hwprofile_map=${3:-${HWPROFILE_MAP:-$_HWPROFILE_ROOT/examples/hardware-profile.map.json}}
    _hwprofile_lines=$(_hwprofile_tool env "$2" --map "$_hwprofile_map") || return

    while IFS= read -r _hwprofile_line; do
        if [[ $(declare -p "${_hwprofile_line%%=*}" 2>/dev/null) =~ ^declare\ -[^\ ]*r ]]; then
            _hwprofile_say "${_hwprofile_line%%=*} is readonly in this shell; nothing exported"
            return 2
        fi
    done <<<"$_hwprofile_lines"
    if [[ $1 != - ]]; then
        _hwprofile_write "$1" "$_hwprofile_lines" || return
    fi
    _hwprofile_load "$_hwprofile_lines" || return
    _hwprofile_remember_map "$_hwprofile_map"
}

# hwprofile_apply_env MANIFEST MAPPING ENV_OUT
# Validate MANIFEST, store its mapped NAME='value' lines in ENV_OUT (mode 0600) and export
# them in the current shell. ENV_OUT must be new or a regular file; its directory is created
# if needed. With ENV_OUT "-" the lines go through a temporary file that is gone on return.
# Failure changes no variable and keeps an existing ENV_OUT.
hwprofile_apply_env() {
    local - _hwprofile_lines
    set +xv
    if [[ $# -ne 3 || -z ${3:-} ]]; then
        _hwprofile_say 'usage: hwprofile_apply_env MANIFEST MAPPING ENV_OUT'
        return 2
    fi
    # "env" validates the very bytes it maps; a separate "validate" would read the file twice.
    _hwprofile_lines=$(_hwprofile_tool env "$1" --map "$2") || return
    _hwprofile_assignable "$_hwprofile_lines" || return
    if [[ $3 == - ]]; then
        _hwprofile_load_unnamed "$_hwprofile_lines" || return
    else
        # Load the stored text, not the path: someone else may have replaced the file by now.
        _hwprofile_store "$3" "$_hwprofile_lines" || return
        _hwprofile_load "$_hwprofile_lines" || return
    fi
    _hwprofile_remember_map "$2"
}

# hwprofile_resolve_from_env
# For a config hook: apply the manifest that the environment names, or do nothing and return
# 0 if it names none. Any failure is reported and returned; there is no fallback.
#   STEALTHVM_HW_PROFILE_JSON  manifest; unset or empty means "not used"
#   STEALTHVM_HW_PROFILE_MAP   mapping (default: examples/hardware-profile.map.json in
#                             STEALTHVM_ROOT or, without that, in the current directory)
#   STEALTHVM_HW_PROFILE_ENV   env file to write, or "-" (default: hardware-profile.env in
#                             STEALTHVM_PREFIX or, without that, in /opt/stealthvm)
hwprofile_resolve_from_env() {
    local - _hwprofile_manifest=${STEALTHVM_HW_PROFILE_JSON:-} _hwprofile_map _hwprofile_output _hwprofile_status
    set +xv
    if [[ -z $_hwprofile_manifest ]]; then
        return 0
    fi
    _hwprofile_map=${STEALTHVM_HW_PROFILE_MAP:-${STEALTHVM_ROOT:-$(pwd)}/examples/hardware-profile.map.json}
    _hwprofile_output=${STEALTHVM_HW_PROFILE_ENV:-${STEALTHVM_PREFIX:-/opt/stealthvm}/hardware-profile.env}
    if [[ ! -f $_hwprofile_manifest || ! -r $_hwprofile_manifest ]]; then
        _hwprofile_say "STEALTHVM_HW_PROFILE_JSON is not a readable file: $_hwprofile_manifest"
        return 2
    fi
    if [[ ! -f $_hwprofile_map || ! -r $_hwprofile_map ]]; then
        _hwprofile_say "no readable mapping: $_hwprofile_map; set STEALTHVM_HW_PROFILE_MAP or STEALTHVM_ROOT"
        return 2
    fi
    hwprofile_apply_env "$_hwprofile_manifest" "$_hwprofile_map" "$_hwprofile_output" || {
        _hwprofile_status=$?
        _hwprofile_say "STEALTHVM_HW_PROFILE_JSON was not applied: $_hwprofile_manifest"
        return "$_hwprofile_status"
    }
}

# hwprofile_strict_check MANIFEST MAPPING NAME...
# Final gate: every NAME must be mapped, set in this shell and equal to its manifest value.
# Every problem is reported, by position and length instead of value, before returning.
hwprofile_strict_check() {
    local - _hwprofile_name _hwprofile_status=0
    local -A _hwprofile_values=()
    set +xv
    if [[ $# -lt 3 ]]; then
        _hwprofile_say 'usage: hwprofile_strict_check MANIFEST MAPPING NAME...'
        return 2
    fi
    for _hwprofile_name in "${@:3}"; do
        if [[ ! $_hwprofile_name =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
            _hwprofile_say 'hwprofile_strict_check needs variable names, without values'
            return 2
        fi
    done

    _hwprofile_derive "$1" "$2" || return
    for _hwprofile_name in "${@:3}"; do
        if [[ -z ${_hwprofile_values[$_hwprofile_name]+set} ]]; then
            _hwprofile_say "$_hwprofile_name is not in the mapping"
            _hwprofile_status=2
        elif [[ -z ${!_hwprofile_name+set} ]]; then
            _hwprofile_say "mismatch: $_hwprofile_name is not set in this shell"
            _hwprofile_status=$((_hwprofile_status > 1 ? _hwprofile_status : 1))
        elif ! _hwprofile_same "${!_hwprofile_name}" "${_hwprofile_values[$_hwprofile_name]}"; then
            _hwprofile_say "mismatch: $_hwprofile_name $(
                _hwprofile_difference "${!_hwprofile_name}" "${_hwprofile_values[$_hwprofile_name]}"
            )"
            _hwprofile_status=$((_hwprofile_status > 1 ? _hwprofile_status : 1))
        fi
    done
    return "$_hwprofile_status"
}

# hwprofile_validate_env MANIFEST [--map MAPPING] --expect NAME=VALUE ...
# For each NAME, compare VALUE and, if NAME is set in this shell, its current value with
# the manifest field mapped to NAME. The mapping defaults to the one that was last
# exported or applied. Every mismatch is reported before returning 1.
hwprofile_validate_env() {
    local - _hwprofile_manifest=${1:-} _hwprofile_map _hwprofile_line
    local _hwprofile_name _hwprofile_status=0
    local -a _hwprofile_expected=()
    local -A _hwprofile_values=()
    set +xv
    _hwprofile_map=${_HWPROFILE_LAST_MAP:-${HWPROFILE_MAP:-$_HWPROFILE_ROOT/examples/hardware-profile.map.json}}
    if [[ $# -gt 0 ]]; then
        shift
    fi
    while [[ $# -ge 2 ]]; do
        case $1 in
            --map) _hwprofile_map=$2 ;;
            --expect)
                if [[ ! $2 =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; then
                    _hwprofile_say '--expect needs NAME=VALUE'
                    return 2
                fi
                _hwprofile_expected+=("$2")
                ;;
            *) break ;;
        esac
        shift 2
    done
    if [[ $# -gt 0 || ${#_hwprofile_expected[@]} -eq 0 ]]; then
        _hwprofile_say 'usage: hwprofile_validate_env MANIFEST [--map MAPPING] --expect NAME=VALUE ...'
        return 2
    fi

    _hwprofile_derive "$_hwprofile_manifest" "$_hwprofile_map" || return
    for _hwprofile_line in "${_hwprofile_expected[@]}"; do
        _hwprofile_name=${_hwprofile_line%%=*}
        if [[ -z ${_hwprofile_values[$_hwprofile_name]+set} ]]; then
            _hwprofile_say "$_hwprofile_name is not in the mapping"
            _hwprofile_status=2
            continue
        fi
        if ! _hwprofile_same "${_hwprofile_line#*=}" "${_hwprofile_values[$_hwprofile_name]}"; then
            _hwprofile_say "mismatch: the expected value of $_hwprofile_name differs from the manifest"
            _hwprofile_status=$((_hwprofile_status > 1 ? _hwprofile_status : 1))
        fi
        if [[ -n ${!_hwprofile_name+set} ]] &&
            ! _hwprofile_same "${!_hwprofile_name}" "${_hwprofile_values[$_hwprofile_name]}"; then
            _hwprofile_say "mismatch: the current value of $_hwprofile_name differs from the manifest"
            _hwprofile_status=$((_hwprofile_status > 1 ? _hwprofile_status : 1))
        fi
    done
    return "$_hwprofile_status"
}

# hwprofile_reject_override NAME EXPECTED ACTUAL
# Return 1 if ACTUAL, a caller's override of NAME, is non-empty and is not EXPECTED.
hwprofile_reject_override() {
    local -
    set +xv
    if [[ $# -ne 3 ]]; then
        _hwprofile_say 'usage: hwprofile_reject_override NAME EXPECTED ACTUAL'
        return 2
    fi
    if [[ -n $3 ]] && ! _hwprofile_same "$3" "$2"; then
        _hwprofile_say "refusing to override $1: the value differs from the manifest"
        return 1
    fi
}
