#!/usr/bin/env bash
# tests/check-profile-corpus.sh -- consistency of templates/profile-corpus.sh and
# the files in templates/profile-corpus.d/.
#
#   rows     every profile resolves to itself and has the number that
#            lib/profile-env.sh gives it
#   values   a row does not depend on the configuration: modules/00 clears
#            STEALTHVM_* before it runs the corpus, so such a knob has no effect
#   amd-msr  every AMD profile has a file, and its fields equal the row
#   intel    an overlay sets only its base row and SKU, and the file is named
#            after that SKU
#
# Usage: tests/check-profile-corpus.sh [repository]
# Exit codes:  0 clean | 1 violation | 2 setup error
set -u

ROOT="$(cd -- "${1:-$(dirname -- "${BASH_SOURCE[0]}")/..}" && pwd -P)" || exit 2
CORPUS="$ROOT/templates/profile-corpus.sh"
OVERLAYS="$ROOT/templates/profile-corpus.d"
for f in "$CORPUS" "$ROOT/lib/profile-env.sh" "$OVERLAYS/amd-msr" "$OVERLAYS/intel"; do
    [[ -r "$f" ]] || { echo "FAIL: setup: missing $f" >&2; exit 2; }
done
# shellcheck source=../lib/profile-env.sh
. "$ROOT/lib/profile-env.sh"

passed=0
failed=0
# is LABEL GOT WANT
is() {
    if [[ "$2" == "$3" ]]; then passed=$((passed + 1))
    else printf "FAIL: %s: got '%s', want '%s'\n" "$1" "$2" "$3" >&2; failed=$((failed + 1)); fi
}
# The corpus as modules/00 runs it, without any STEALTHVM_* variable
corpus() { env -i PATH="$PATH" bash "$CORPUS" "$@" 2>&1 | tr -d '\r'; }
# names FILE: the variables that a file sets
names() { tr -d '\r' < "$1" | sed -nE 's/^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)=.*/\2/p' | LC_ALL=C sort | paste -sd' ' -; }

AMD_FIELDS=(CCDS CORES_PER_CCD FAMILY MODEL PATCH_LEVEL RAPL_TDP SMT STEPPING TDP_UW)
numbers() {
    local field var
    for field in "${AMD_FIELDS[@]}"; do
        var="STEALTHVM_PROFILE_$field"
        printf '%s=%d ' "$field" "${!var}"
    done
}

is "names with digits are not overlooked" "$(names <(printf 'A=1\nexport L3_KB=2\n  V9_X1=3\n# NO1=4\n'))" "A L3_KB V9_X1"
is "row values that read a STEALTHVM_* variable" \
    "$(tr -d '\r' < "$CORPUS" | grep -cE '^ *STEALTHVM_[A-Z0-9_]+="?\$\{?STEALTHVM_')" 0

rows=" "
while read -r name int _; do
    [[ "$name" != NAME ]] || continue
    rows+="$name "
    is "$name resolves to itself" "$(corpus resolve "$name")" "$name"
    is "$name: number in lib/profile-env.sh" "$(stealthvm_profile_encode_int "$name")" "$int"
    is "$name: number in its profile-env" "$(corpus env "$name" | sed -n 's/^STEALTHVM_PROFILE_INT=//p')" "$int"
    (( int >= 5 )) || continue
    file="$OVERLAYS/amd-msr/$name.env"
    [[ -r "$file" ]] || { is "$name: file in amd-msr" missing present; continue; }
    is "$name: fields in amd-msr" "$(names "$file")" "$(printf 'STEALTHVM_PROFILE_%s ' "${AMD_FIELDS[@]}" | sed 's/ $//')"
    want="$(
        # shellcheck disable=SC1090
        . <(corpus env "$name")
        STEALTHVM_PROFILE_PATCH_LEVEL="$STEALTHVM_PROFILE_UCODE_REV"
        STEALTHVM_PROFILE_RAPL_TDP=$((STEALTHVM_PROFILE_TDP_UW / 1000000))
        STEALTHVM_PROFILE_SMT=$((STEALTHVM_PROFILE_THREADS > STEALTHVM_PROFILE_CORES))
        numbers
    )"
    # shellcheck disable=SC1090
    is "$name: values in amd-msr" "$(. <(tr -d '\r' < "$file"); numbers)" "$want"
done < <(corpus list)
is "number of profiles" "$(wc -w <<< "$rows" | tr -d ' ')" 12

for file in "$OVERLAYS"/amd-msr/*.env; do
    name="${file##*/}"; name="${name%.env}"
    [[ "$rows" == *" $name "* ]] || is "amd-msr/$name.env" "no such profile" "a profile of the corpus"
done

for file in "$OVERLAYS"/intel/*.env; do
    name="${file##*/}"; name="${name%.env}"
    is "intel/$name.env: fields" "$(names "$file")" "STEALTHVM_PROFILE_BASE STEALTHVM_PROFILE_SKU"
    # shellcheck disable=SC1090
    IFS='|' read -r base sku < <(. <(tr -d '\r' < "$file"); printf '%s|%s\n' "${STEALTHVM_PROFILE_BASE:-}" "${STEALTHVM_PROFILE_SKU:-}")
    [[ "$rows" == *" $base "* ]] || is "intel/$name.env: base row" "$base" "a profile of the corpus"
    is "intel/$name.env: resolves to its base row" "$(corpus resolve "$name")" "$base"
    # rpl-13900k is i9-13900K, emr-8592plus is Xeon Platinum 8592+
    words=" ${sku,,}"; words="${words//+/plus}"; words="${words//-/ }"
    [[ "$words" == *" ${name##*-}"* ]] || is "intel/$name.env: SKU" "$sku" "the SKU in the file name"
done

# Names of files that were renamed because they did not match the SKU
is "clx-8268 still resolves" "$(corpus resolve clx-8268)" clx-sp
is "skx-8260 still resolves" "$(corpus resolve skx-8260)" skx-sp
is "rpl-7980hx still resolves" "$(corpus resolve rpl-7980hx)" rpl-s

if (( failed > 0 )); then
    echo "FAIL: profile corpus gate: $failed failed, $passed passed" >&2
    exit 1
fi
echo "ok  : profile corpus gate: $passed checks passed"
