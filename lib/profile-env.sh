#!/usr/bin/env bash
# lib/profile-env.sh -- StealthVM R10 canonical profile schema
#
# PURPOSE
#   Single source of truth for the (STEALTHVM_PROFILE_NAME <-> STEALTHVM_PROFILE_INT)
#   encoding. Module 11 (writer of /opt/stealthvm/profile-env) and modules
#   24/27/28/29/30/31 (readers) all agree on exactly one mapping by sourcing
#   this file via lib/common.sh.
#
# BACKGROUND
#   Module 28 (R9 D4) hard-coded `adl:1|skx:2|icx:3|spr:4` as the only legal
#   (name, int) pairs. Module 29 (R10 D2 coherence gate) extended the set
#   to include sub-model suffixes (adl-p, rpl, rpl-s, skx-sp, clx, clx-sp,
#   icx-sp, spr-sp) plus the `off:0` disable sentinel, but without a shared
#   encode/decode library the two modules would disagree on anything a
#   submodel-aware stack (ACPI deep tables, HV v9 persona, SMBIOS) wrote.
#   lib/profile-env.sh is that shared library.
#
# CANONICAL TABLE
#   Name           Int   Base family   Where the submodel matters
#   -----------    ---   -----------   -----------------------------------
#   off            0     off           every stack is a NO-OP
#   adl            1     adl           CPUID persona, nested-VMX, sidechan
#   adl-p          1     adl           + HV v9 SIMP/SIEFP GPAs (client)
#   rpl            1     adl           treated as adl family (same 0xB06F2)
#   rpl-s          1     adl           + HV v9 (RPL desktop placement)
#   skx            2     skx           CPUID, nested-VMX, sidechan
#   skx-sp         2     skx           + ACPI MADT/SRAT x2APIC entries
#   clx            2     skx           treated as skx family (CLX stepping)
#   clx-sp         2     skx           + ACPI MADT/SRAT x2APIC entries
#   icx            3     icx           CPUID, nested-VMX, sidechan
#   icx-sp         3     icx           + ACPI DMAR cap-mask, HV v9 GPAs
#   spr            4     spr           requires R10 D2 nested-VMX patch
#   spr-sp         4     spr           + BERT/PPTT, DMAR cap-mask, HV v9
#
#   Only four base families (adl/skx/icx/spr) have kernel.ko uint module
#   params; the sub-model suffix lives in STEALTHVM_PROFILE_NAME for the
#   ACPI/SMBIOS/HV shaping to read, but collapses to the base int for the
#   nested-VMX / sidechan sysfs sinks.
#
# INVARIANTS
#   1. stealthvm_profile_encode_int "$name" and stealthvm_profile_decode_name
#      "$int" round-trip through the base family: decode(encode(name))
#      yields the base family name for every valid name.
#   2. The only valid ints are 0..4. Any writer that emits another int
#      violates the schema; any reader that accepts another int is a bug.
#   3. Adding a new submodel requires ONE edit to this file (both the
#      encoder and the base-family decoder stay honest) and nowhere else.
#
# USAGE
#   lib/common.sh sources this file, so any module that already sources
#   common.sh automatically has the functions. Modules may also source it
#   directly:    . "${STEALTHVM_ROOT}/lib/profile-env.sh"
#   Sourcing is idempotent (guarded by _STEALTHVM_PROFILE_ENV_LOADED).

# Guard: source once. Using `return 0` is safe when sourced; if this file
# is ever executed directly the guard still short-circuits a repeat load.
if [[ -n "${_STEALTHVM_PROFILE_ENV_LOADED:-}" ]]; then
    return 0 2>/dev/null || exit 0
fi
_STEALTHVM_PROFILE_ENV_LOADED=1

# stealthvm_profile_encode_int <name>
#
#   Print the canonical integer (0..4) for the given profile name on stdout.
#   Return 0 on success, 1 if the name is not in the canonical table.
#
#   Example:
#       $ stealthvm_profile_encode_int adl-p   # -> 1
#       $ stealthvm_profile_encode_int spr-sp  # -> 4
#       $ stealthvm_profile_encode_int off     # -> 0
#       $ stealthvm_profile_encode_int bogus   # -> (nothing, returns 1)
stealthvm_profile_encode_int() {
    local name="${1:-}"
    case "${name}" in
        off)                        echo 0 ;;
        adl|adl-p|rpl|rpl-s)        echo 1 ;;
        skx|skx-sp|clx|clx-sp)      echo 2 ;;
        icx|icx-sp)                 echo 3 ;;
        spr|spr-sp)                 echo 4 ;;
        *) return 1 ;;
    esac
    return 0
}

# stealthvm_profile_decode_name <int>
#
#   Print the canonical BASE FAMILY name for the given integer on stdout.
#   The decode is intentionally lossy: the (-p, -s, -sp) submodel suffix
#   lives in STEALTHVM_PROFILE_NAME, not in the int. Callers that need
#   the full submodel must read STEALTHVM_PROFILE_NAME from profile-env
#   directly; callers that only need the kernel-side family int use this.
#   Return 0 on success, 1 if the int is not in 0..4.
#
#   Example:
#       $ stealthvm_profile_decode_name 1  # -> adl
#       $ stealthvm_profile_decode_name 4  # -> spr
#       $ stealthvm_profile_decode_name 7  # -> (nothing, returns 1)
stealthvm_profile_decode_name() {
    local i="${1:-}"
    case "${i}" in
        0) echo off ;;
        1) echo adl ;;
        2) echo skx ;;
        3) echo icx ;;
        4) echo spr ;;
        *) return 1 ;;
    esac
    return 0
}

# stealthvm_profile_base <name>
#
#   Print the canonical base family (off|adl|skx|icx|spr) for the given
#   full profile name (which may carry a -p/-s/-sp suffix). Equivalent to
#   `stealthvm_profile_decode_name "$(stealthvm_profile_encode_int "$name")"`.
#   Return 0 on success, 1 on unknown name.
stealthvm_profile_base() {
    local name="${1:-}"
    local i
    i=$(stealthvm_profile_encode_int "${name}") || return 1
    stealthvm_profile_decode_name "${i}"
}

# stealthvm_profile_validate <name> <int>
#
#   Return 0 iff (name, int) is a valid canonical pair under the table
#   above. Used by preflight gates (module 29 coherence check, module 28
#   profile-env sanity check) to catch drift between what module 11 wrote
#   and what a downstream reader expects.
#
#   Example:
#       $ stealthvm_profile_validate adl-p 1 && echo ok   # -> ok
#       $ stealthvm_profile_validate adl-p 2 || echo bad  # -> bad
stealthvm_profile_validate() {
    local name="${1:-}" want_int="${2:-}"
    local have_int
    have_int=$(stealthvm_profile_encode_int "${name}") || return 1
    [[ "${have_int}" == "${want_int}" ]]
}

# stealthvm_profile_names
#
#   Print every canonical profile name (one per line) on stdout, including
#   both base families and submodel aliases. Order is stable so tests can
#   diff against a golden list.
stealthvm_profile_names() {
    printf '%s\n' \
        off \
        adl adl-p rpl rpl-s \
        skx skx-sp clx clx-sp \
        icx icx-sp \
        spr spr-sp
}

# stealthvm_profile_ints
#
#   Print every canonical integer (one per line) on stdout, in ascending
#   order. The set is exactly {0, 1, 2, 3, 4}.
stealthvm_profile_ints() {
    printf '%s\n' 0 1 2 3 4
}

# stealthvm_profile_emit_env <name>
#
#   Print (to stdout) the canonical STEALTHVM_PROFILE_{NAME,INT,BASE}
#   assignments suitable for appending to /opt/stealthvm/profile-env.
#   Writes nothing to disk; the caller is responsible for the tempfile +
#   install -m 0600 dance. Return 1 on unknown name.
#
#   STEALTHVM_PROFILE_NAME keeps the submodel suffix (adl-p stays adl-p)
#   so ACPI/HV/SMBIOS shaping can distinguish variants.
#   STEALTHVM_PROFILE_INT is the base family int (0..4) that kernel.ko
#   uint module params consume.
#   STEALTHVM_PROFILE_BASE is the base family name (adl/skx/icx/spr/off)
#   so corpus lookups can skip encoding themselves.
stealthvm_profile_emit_env() {
    local name="${1:-}"
    local i
    i=$(stealthvm_profile_encode_int "${name}") || return 1
    printf 'STEALTHVM_PROFILE_NAME=%s\n' "${name}"
    printf 'STEALTHVM_PROFILE_INT=%s\n'  "${i}"
    printf 'STEALTHVM_PROFILE_BASE=%s\n' "$(stealthvm_profile_decode_name "${i}")"
}

# stealthvm_profile_self_test
#
#   Round-trip every canonical name through encode -> decode -> re-encode
#   and verify the int is stable. Prints "ok" on success and returns 0;
#   prints a diagnostic to stderr and returns 1 on any mismatch. Used by
#   tests/anchor-helper-abi-test.sh --source-only and by install.sh's
#   R10 bundle ABI preflight step.
stealthvm_profile_self_test() {
    local n i base i2
    while read -r n; do
        [[ -n "${n}" ]] || continue
        if ! i=$(stealthvm_profile_encode_int "${n}"); then
            printf 'profile_self_test: encode(%s) failed\n' "${n}" >&2
            return 1
        fi
        if ! base=$(stealthvm_profile_decode_name "${i}"); then
            printf 'profile_self_test: decode(%s) failed\n' "${i}" >&2
            return 1
        fi
        if ! i2=$(stealthvm_profile_encode_int "${base}"); then
            printf 'profile_self_test: re-encode(%s) failed\n' "${base}" >&2
            return 1
        fi
        if [[ "${i}" != "${i2}" ]]; then
            printf 'profile_self_test: %s -> %s -> %s -> %s (int drift)\n' \
                "${n}" "${i}" "${base}" "${i2}" >&2
            return 1
        fi
    done < <(stealthvm_profile_names)
    echo ok
    return 0
}

# --- R11 C2: vendor_rewrite gate (shared helper for AMD modules 33/34/35/36) ---
# Returns 0 iff R3 vendor_rewrite is active (i.e. the user has opted into AMD vendor
# rewrite at profile scope). All AMD modules should guard themselves with this
# so they never run on a profile that is still advertising Intel in SMBIOS/CPUID.
stealthvm_require_vendor_rewrite_active() {
    local caller="${1:-$(basename "${BASH_SOURCE[1]:-stealthvm}")}"
    local pname="${STEALTHVM_PROFILE_NAME:-}"
    if [[ -z "$pname" ]]; then
        echo "[$caller] vendor_rewrite gate: STEALTHVM_PROFILE_NAME unset; skipping AMD step" >&2
        return 1
    fi
    case "$pname" in
        amd-*|genoa-*|bergamo-*|siena-*|turin-*)
            # Explicit AMD base-family profile: gate open.
            : ;;
        *)
            echo "[$caller] vendor_rewrite gate: profile '$pname' is not an AMD base-family profile; skipping AMD step" >&2
            return 1 ;;
    esac
    # Require R3 vendor_rewrite flag in profile-env to be set.
    if [[ "${STEALTHVM_VENDOR_REWRITE:-0}" != "1" ]]; then
        echo "[$caller] vendor_rewrite gate: STEALTHVM_VENDOR_REWRITE!=1; skipping AMD step (run R3 vendor_rewrite first)" >&2
        return 1
    fi
    return 0
}
