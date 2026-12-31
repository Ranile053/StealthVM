#!/usr/bin/env bash
# tests/check-profile-env-lib.sh -- runtime remediation F-04 / F-05 unit tests.
#
# Pure, rerunnable, no root / KVM / /proc. Verifies:
#   F-05  stealthvm_require_vendor_rewrite_active accepts the AMD base-family
#         NAMES (genoa|bergamo|siena|turin) as well as their sub-models, rejects
#         Intel/off/unknown, honours STEALTHVM_VENDOR_REWRITE, and no longer
#         relies on the dead `amd-*` glob.
#   F-04  the canonical lib/profile-env.sh encode/decode/validate/base mapping
#         covers Intel (0..4) AND AMD (5..8) incl. sub-models -- the single
#         source of truth modules 24/28/29 now use instead of hardcoded cases.
#   F-04  module 24's fp_profile_to_int (extracted from the real module) resolves
#         names/sub-models/ints through that map and makes AMD a no-op (off/0),
#         dying only on genuinely unknown input.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LIB="${ROOT}/lib/profile-env.sh"
M24="${ROOT}/modules/24-fastpath-nested.sh"

pass=0; fail=0
ok() { printf '  ok   %s\n' "$1"; pass=$((pass + 1)); }
no() { printf '  FAIL %s\n' "$1"; fail=$((fail + 1)); }
section() { printf '\n== %s ==\n' "$1"; }
eq() { if [[ "$2" == "$3" ]]; then ok "$1"; else no "$1 (expected=[$2] got=[$3])"; fi; }
rc_is() { if [[ "$2" == "$3" ]]; then ok "$1"; else no "$1 (expected rc=$2 got rc=$3)"; fi; }

# shellcheck disable=SC1090
. "${LIB}" || { echo "FATAL: cannot source ${LIB}"; exit 2; }

# ---------------------------------------------------------------------------
section "F-04 canonical encode/decode/validate/base (Intel + AMD + sub-models)"
eq "encode adl -> 1"          1 "$(stealthvm_profile_encode_int adl)"
eq "encode adl-p -> 1"        1 "$(stealthvm_profile_encode_int adl-p)"
eq "encode spr-sp -> 4"       4 "$(stealthvm_profile_encode_int spr-sp)"
eq "encode genoa -> 5"        5 "$(stealthvm_profile_encode_int genoa)"
eq "encode genoa-9654 -> 5"   5 "$(stealthvm_profile_encode_int genoa-9654)"
eq "encode bergamo -> 6"      6 "$(stealthvm_profile_encode_int bergamo)"
eq "encode siena-8534pn -> 7" 7 "$(stealthvm_profile_encode_int siena-8534pn)"
eq "encode turin-9755 -> 8"   8 "$(stealthvm_profile_encode_int turin-9755)"
eq "decode 5 -> genoa"        genoa   "$(stealthvm_profile_decode_name 5)"
eq "decode 8 -> turin"        turin   "$(stealthvm_profile_decode_name 8)"
eq "base adl-p -> adl"        adl     "$(stealthvm_profile_base adl-p)"
eq "base clx-sp -> skx"       skx     "$(stealthvm_profile_base clx-sp)"
eq "base genoa-9654 -> genoa" genoa   "$(stealthvm_profile_base genoa-9654)"
if stealthvm_profile_validate genoa 5;      then ok "validate genoa/5 ok";          else no "validate genoa/5"; fi
if stealthvm_profile_validate genoa-9654 5; then ok "validate genoa-9654/5 ok";     else no "validate genoa-9654/5"; fi
if stealthvm_profile_validate adl 1;        then ok "validate adl/1 ok";            else no "validate adl/1"; fi
if stealthvm_profile_validate adl 2;        then no "validate adl/2 should fail";   else ok "validate adl/2 rejected"; fi
if stealthvm_profile_encode_int bogus >/dev/null 2>&1; then no "encode bogus should fail"; else ok "encode bogus rejected"; fi

# ---------------------------------------------------------------------------
section "F-05 stealthvm_require_vendor_rewrite_active (base names + sub-models)"
gate() {  # <profile_name> <vendor_rewrite>
    STEALTHVM_PROFILE_NAME="$1" STEALTHVM_VENDOR_REWRITE="$2" \
        stealthvm_require_vendor_rewrite_active test >/dev/null 2>&1
}
for p in genoa bergamo siena turin genoa-9654 bergamo-9754 siena-8534pn turin-9755; do
    if gate "$p" 1; then ok "gate open for AMD '$p' (VENDOR_REWRITE=1)"; else no "gate closed for AMD '$p'"; fi
done
for p in adl adl-p skx icx spr off rpl bogus amd-foo; do
    if gate "$p" 1; then no "gate WRONGLY open for non-AMD '$p'"; else ok "gate closed for non-AMD '$p'"; fi
done
if gate genoa 0; then no "gate open with VENDOR_REWRITE=0"; else ok "gate closed when VENDOR_REWRITE!=1"; fi
if STEALTHVM_PROFILE_NAME="" STEALTHVM_VENDOR_REWRITE=1 stealthvm_require_vendor_rewrite_active test >/dev/null 2>&1
   then no "gate open with unset PROFILE_NAME"; else ok "gate closed when PROFILE_NAME unset"; fi
# The retired dead case glob (which also required a trailing suffix and never
# matched the base names) must be gone from the source.
if grep -Fq 'amd-*|genoa-*|bergamo-*|siena-*|turin-*' "${LIB}"; then
    no "lib still contains the dead 'amd-*|genoa-*|...-*' case glob"
else
    ok "dead 'amd-*|genoa-*|...-*' case glob removed"
fi

# ---------------------------------------------------------------------------
section "F-04 module 24 fp_profile_to_int (extracted from the real module)"
fp_src="$(sed -n '/^fp_profile_to_int() {/,/^}/p' "${M24}")"
[[ -n "${fp_src}" ]] || { no "could not extract fp_profile_to_int from ${M24}"; printf '\n%d passed, %d failed\n' "$pass" "$fail"; exit 1; }
# Run the real function with the real lib; stub the module-local helpers.
fp() {  # <input> -> prints int; exit 97 on die
    (
        die_m() { echo "DIE: $*" >&2; exit 97; }
        warn()  { echo "WARN: $*" >&2; }
        log()   { :; }
        eval "${fp_src}"
        fp_profile_to_int "$1"
    )
}
eq "fp adl -> 1"         1 "$(fp adl 2>/dev/null)"
eq "fp ADL (case) -> 1"  1 "$(fp ADL 2>/dev/null)"
eq "fp adl-p -> 1"       1 "$(fp adl-p 2>/dev/null)"
eq "fp skx-sp -> 2"      2 "$(fp skx-sp 2>/dev/null)"
eq "fp spr-sp -> 4"      4 "$(fp spr-sp 2>/dev/null)"
eq "fp int 3 -> 3"       3 "$(fp 3 2>/dev/null)"
eq "fp off -> 0"         0 "$(fp off 2>/dev/null)"
eq "fp 0 -> 0"           0 "$(fp 0 2>/dev/null)"
# AMD base families + sub-models collapse to off(0) -- no-op, no die (F-04).
eq "fp genoa -> 0 (AMD no-op)"       0 "$(fp genoa 2>/dev/null)"
eq "fp turin-9755 -> 0 (AMD no-op)"  0 "$(fp turin-9755 2>/dev/null)"
eq "fp int 7 -> 0 (AMD no-op)"       0 "$(fp 7 2>/dev/null)"
# Genuinely unknown input still dies.
fp bogus >/dev/null 2>&1; rc_is "fp bogus dies" 97 "$?"
fp 9 >/dev/null 2>&1;     rc_is "fp int 9 (out of range) dies" 97 "$?"

# ---------------------------------------------------------------------------
section "M3 one path for profile-env"
resolve() {   # <STEALTHVM_PROFILE_ENV_FILE or -> <PROFILE_ENV_FILE or -> -> both names after resolving, or "refused"
    (
        unset STEALTHVM_PROFILE_ENV_FILE PROFILE_ENV_FILE
        STEALTHVM_PREFIX=/p
        [[ "$1" == - ]] || STEALTHVM_PROFILE_ENV_FILE="$1"
        [[ "$2" == - ]] || PROFILE_ENV_FILE="$2"
        if stealthvm_profile_env_resolve 2>/dev/null; then echo "$STEALTHVM_PROFILE_ENV_FILE $PROFILE_ENV_FILE"; else echo refused; fi
    )
}
eq "no name set: the default under STEALTHVM_PREFIX" "/p/profile-env /p/profile-env" "$(resolve - -)"
eq "only STEALTHVM_PROFILE_ENV_FILE set"             "/x/env /x/env"                 "$(resolve /x/env -)"
eq "only PROFILE_ENV_FILE set"                      "/y/env /y/env"                 "$(resolve - /y/env)"
eq "both set to the same path"                      "/x/env /x/env"                 "$(resolve /x/env /x/env)"
eq "both set and different: refused"                refused                         "$(resolve /x/env /y/env)"
# Every module that loads profile-env must use this resolver, not a default of its own.
for m in 24 28 29 30 32 33 35 36; do
    f="$(echo "${ROOT}"/modules/${m}-*.sh)"
    if grep -q 'stealthvm_profile_env_resolve ||' "$f" && ! grep -nE '^[[:space:]]*(: "\$\{)?PROFILE_ENV_FILE:?=' "$f"; then
        ok "module ${m} uses the shared path"
    else
        no "module ${m} chooses its own profile-env path"
    fi
done

printf '\n== summary: %d passed, %d failed ==\n' "$pass" "$fail"
(( fail == 0 ))
