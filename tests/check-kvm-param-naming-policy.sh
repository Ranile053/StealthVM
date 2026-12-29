#!/usr/bin/env bash
# tests/check-kvm-param-naming-policy.sh -- StealthVM finding F2.
#
# Makes the R12.1 sysfs naming policy AUDITABLE and prevents silent drift.
#
# Policy (see include/linux/stealthvm-params.h, stated honestly after F2):
#   * Knobs owned by the single-source-of-truth TU
#     arch/x86/kvm/stealthvm_params.c (every symbol declared `extern` in
#     <linux/stealthvm-params.h>) and the R23-era standalone knobs rename via
#     module_param_named() to DROP the stealthvm_ prefix.
#   * A fixed set of legacy per-feature knobs predating R12.1 STILL expose the
#     stealthvm_ prefix (they are consumed by name by module 08/17/19,
#     modprobe.d fragments, tests and stealthvm.conf.example). That set is
#     frozen in tests/kvm-legacy-prefixed-params.txt. The anti-fingerprint
#     carve-out is therefore PARTIAL, and this gate keeps it from getting worse.
#
# Invariants:
#   INV-A  Every SSOT (header-exported) module_param is registered with a
#          NON-prefixed sysfs name. A header knob exposed as
#          /sys/module/kvm/parameters/stealthvm_* fails.
#   INV-B  Every prefixed (stealthvm_*) sysfs param MUST be listed in the frozen
#          legacy inventory. A NEW prefixed param not on the list fails (drift).
#   INV-C  Every inventory entry MUST still exist as a prefixed param in the
#          patch set. A stale entry fails: the list may only shrink (when a
#          legacy knob is finally renamed/removed, delete its line).
#   INV-D  The inventory file may only contain stealthvm_-prefixed names.
#
# Static only: parses patches/kvm/*.patch + the header + the inventory. No
# kernel build / module load / sysfs inspection is possible here.
#
# Exit: 0 pass | 1 fail | 2 setup error (missing inputs).

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
PATCH_DIR="${PATCH_DIR_OVERRIDE:-${REPO_ROOT}/patches/kvm}"
HEADER="${STEALTHVM_PARAMS_HEADER:-${REPO_ROOT}/include/linux/stealthvm-params.h}"
INVENTORY="${KVM_LEGACY_PREFIXED_LIST:-${SCRIPT_DIR}/kvm-legacy-prefixed-params.txt}"

fail=0
info() { printf 'ok  : %s\n' "$*"; }
err()  { printf 'FAIL: %s\n' "$*" >&2; fail=$((fail + 1)); }

for f in "$PATCH_DIR" "$HEADER" "$INVENTORY"; do
    [[ -e "$f" ]] || { printf 'setup: missing %s\n' "$f" >&2; exit 2; }
done

WORK="$(mktemp -d "${TMPDIR:-/tmp}/check-kvm-param-naming.XXXXXX")"
trap 'rm -rf -- "$WORK"' EXIT

# ---------------------------------------------------------------------
# 1. Extract (sysfs_name, c_storage_symbol) for every module_param*() added by
#    the patch set. Handles registrations that span multiple + lines.
#      module_param_named(SYSFS, CSYM, type, perm)  -> (SYSFS, CSYM)
#      module_param[_unsafe](NAME, type, perm)      -> (NAME,  NAME)
# ---------------------------------------------------------------------
REG="$WORK/registrations.tsv"      # sysfs \t csym \t patch
: >"$REG"
for patch in "$PATCH_DIR"/*.patch; do
    [[ -f "$patch" ]] || continue
    pb="$(basename "$patch")"
    awk -v patch="$pb" '
    function emit(buf,   kind, a, n) {
        kind = (buf ~ /^@named@/) ? "named" : "plain"
        sub(/^@[a-z]+@/, "", buf)
        sub(/\).*/, "", buf)                 # keep args up to first )
        n = split(buf, a, ",")
        gsub(/[ \t]/, "", a[1])
        if (a[1] == "") return
        if (kind == "named" && n >= 2) {
            gsub(/[ \t]/, "", a[2])
            printf "%s\t%s\t%s\n", a[1], a[2], patch
        } else {
            printf "%s\t%s\t%s\n", a[1], a[1], patch
        }
    }
    !/^\+/ { collecting = 0; buf = ""; next }   # reset on any non-+ line
    /^\+/ {
        line = substr($0, 2)
        if (collecting) {
            buf = buf " " line
            if (index(buf, ")") > 0) { emit(buf); collecting = 0; buf = "" }
            next
        }
        if (match(line, /module_param_named[ \t]*\(/)) {
            buf = "@named@" substr(line, RSTART + RLENGTH)
            if (index(buf, ")") > 0) { emit(buf); buf = "" } else collecting = 1
            next
        }
        if (match(line, /module_param(_unsafe)?[ \t]*\(/)) {
            buf = "@plain@" substr(line, RSTART + RLENGTH)
            if (index(buf, ")") > 0) { emit(buf); buf = "" } else collecting = 1
            next
        }
    }
    ' "$patch" >>"$REG"
done
sort -u -o "$REG" "$REG"

reg_count=$(wc -l <"$REG" | tr -d ' ')
printf 'info: parsed %d module_param registration(s) from %s\n' "$reg_count" "$PATCH_DIR"
if [[ "$reg_count" -eq 0 ]]; then
    err "no module_param registrations parsed -- parser contract not met"
    exit 1
fi

# ---------------------------------------------------------------------
# 2. SSOT symbols = header extern variable declarations.
# ---------------------------------------------------------------------
HEADER_SYMS="$WORK/header_syms.txt"
grep -E '^[[:space:]]*extern[[:space:]]' "$HEADER" | grep -v '(' \
    | grep -oE 'stealthvm_[A-Za-z0-9_]+' | sort -u >"$HEADER_SYMS"

# ---------------------------------------------------------------------
# 3. Frozen legacy inventory (bare names; strip comments/blanks).
# ---------------------------------------------------------------------
LEGACY="$WORK/legacy.txt"
grep -vE '^[[:space:]]*(#|$)' "$INVENTORY" | awk '{print $1}' | sort -u >"$LEGACY"
legacy_count=$(wc -l <"$LEGACY" | tr -d ' ')
printf 'info: %d frozen legacy-prefixed param(s) in %s\n' "$legacy_count" "$(basename "$INVENTORY")"

# INV-D: inventory entries must all be prefixed.
while IFS= read -r nm; do
    [[ -z "$nm" ]] && continue
    case "$nm" in
        stealthvm_*) : ;;
        *) err "INV-D misfiled inventory entry: '$nm' is not stealthvm_-prefixed (does not belong in the legacy-prefixed list)";;
    esac
done <"$LEGACY"

# ---------------------------------------------------------------------
# 4. INV-A + INV-B over every registration.
# ---------------------------------------------------------------------
seen_prefixed="$WORK/seen_prefixed.txt"; : >"$seen_prefixed"
while IFS=$'\t' read -r sysfs csym patch; do
    [[ -z "$sysfs" ]] && continue
    is_header=0
    grep -qxF "$csym" "$HEADER_SYMS" && is_header=1
    case "$sysfs" in
        stealthvm_*)
            printf '%s\n' "$sysfs" >>"$seen_prefixed"
            # INV-A: an SSOT (header-exported) knob must NOT stay prefixed.
            if [[ "$is_header" -eq 1 ]]; then
                err "INV-A SSOT knob keeps prefix: header-exported '$csym' is registered as prefixed sysfs '$sysfs' ($patch) -- SSOT knobs must drop the stealthvm_ prefix."
            fi
            # INV-B: a prefixed knob must be on the frozen legacy list.
            if ! grep -qxF "$sysfs" "$LEGACY"; then
                err "INV-B new prefixed param: '$sysfs' ($patch) is NOT in $(basename "$INVENTORY"). New knobs must drop the stealthvm_ prefix; if it is genuinely a legacy carry-over, justify it and add it to the frozen list."
            fi
            ;;
        *)
            : # non-prefixed: policy-compliant
            ;;
    esac
done <"$REG"
sort -u -o "$seen_prefixed" "$seen_prefixed"

# ---------------------------------------------------------------------
# 5. INV-C: every inventory entry must still exist as a prefixed param.
# ---------------------------------------------------------------------
while IFS= read -r nm; do
    [[ -z "$nm" ]] && continue
    if ! grep -qxF "$nm" "$seen_prefixed"; then
        err "INV-C stale inventory entry: '$nm' is listed in $(basename "$INVENTORY") but no patch registers it as a prefixed param any more. The list may only shrink -- delete this line."
    fi
done <"$LEGACY"

# ---------------------------------------------------------------------
# Summary.
# ---------------------------------------------------------------------
prefixed_now=$(wc -l <"$seen_prefixed" | tr -d ' ')
nonprefixed_now=$(( reg_count - prefixed_now ))
printf '\ninfo: %d prefixed (legacy) + %d non-prefixed (policy-compliant) sysfs params\n' \
    "$prefixed_now" "$nonprefixed_now"
if [[ "$fail" -gt 0 ]]; then
    printf 'FAIL: %d naming-policy violation(s)\n' "$fail" >&2
    exit 1
fi
info "KVM sysfs naming policy consistent: SSOT knobs unprefixed, legacy-prefixed set matches the frozen inventory exactly"
exit 0
