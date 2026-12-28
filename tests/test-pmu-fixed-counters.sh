#!/usr/bin/env bash
# Regression test for the CPUID 0xA fixed-counter count: patches/kvm/pmu-lbr.patch,
# modules/15-pmu-lbr-hardening.sh and templates/profile-corpus.sh.
#
#   bash tests/test-pmu-fixed-counters.sh
#
# Needs patch, git, awk and a C compiler ($CC, default gcc).  The reference subset
# has no x86.c, so those hunks are only checked for well-formedness unless
# KVM_SRC_DIR points at an unpatched arch/x86/kvm directory (v6.6..v6.12).
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ -d "$ROOT/reference/linux/arch/x86/kvm" ]]; then
    REF="$ROOT/reference/linux/arch/x86"
elif [[ -n "${KVM_SRC_DIR:-}" && -f "$KVM_SRC_DIR/cpuid.c" ]]; then
    REF="${KVM_SRC_DIR%/kvm}"
else
    echo "skip - PMU fixed-counter model gate requires a Linux v6.6+ source tree"
    echo "       set KVM_SRC_DIR to an unpatched .../arch/x86/kvm directory"
    exit 0
fi
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
SRC="$TMP/src"
PATCH_FILE="$SRC/patches/kvm/pmu-lbr.patch"

# Cases are independent.  t runs one in the background with its own $OUT directory,
# section waits for them and prints the results in order.  Each case must print
# exactly one ok/FAIL line, which the totals at the end verify.
N=0
t() {
    local dir
    printf -v dir '%s/case.%03d' "$TMP" $((++N))
    ( mkdir "$dir"; OUT="$dir"; "$@" ) >"$dir.log" 2>&1 &
    (( N % 16 )) || wait
}
section() {
    wait
    cat "$TMP"/case.*.log 2>/dev/null | tee -a "$TMP/results"
    rm -f "$TMP"/case.*.log
    echo "$1"
}
ok()  { printf 'ok   - %s\n' "$1"; }
bad() { printf 'FAIL - %s\n       %s\n' "$1" "${2:-}"; }
check() {   # <name> <command...>
    local name="$1" out; shift
    if out="$("$@" 2>&1)"; then ok "$name"; else bad "$name" "$out"; fi
}

section "# syntax"
# Windows checkouts are CRLF (core.autocrlf); test what a Linux host would run.
mkdir -p "$SRC"/{lib,modules,templates,patches/kvm,tests}
for f in lib/common.sh modules/06-xml-generate.sh modules/11-cpuid-hardening.sh \
         modules/15-pmu-lbr-hardening.sh templates/profile-corpus.sh \
         stealthvm.conf.example patches/kvm/pmu-lbr.patch tests/test-pmu-fixed-counters.sh; do
    tr -d '\r' <"$ROOT/$f" >"$SRC/$f"
    [[ "$f" == *.patch ]] || t check "bash -n $f" bash -n "$SRC/$f"
done

section "# patch"
awk -v dir="$TMP" '/^diff --git /{ n = split($4, p, "/"); out = dir "/" p[n] ".patch" }
                   out { print > out }' "$PATCH_FILE"
apply_exact() {   # apply to the stock file with neither fuzz nor offset
    local out
    out="$(cd "$TMP/tree" && patch -p1 -F3 -N <"$TMP/cpuid.c.patch" 2>&1)" || { echo "$out"; return 1; }
    [[ "$out" != *fuzz* && "$out" != *offset* ]] || { echo "$out"; return 1; }
}
apply_whole() {
    mkdir -p "$OUT/arch/x86/kvm" && cp "$KVM_SRC_DIR"/{x86,cpuid}.c "$OUT/arch/x86/kvm/" &&
        cd "$OUT" && patch -p1 -F3 -N <"$PATCH_FILE"
}
mkdir -p "$TMP/tree/arch/x86/kvm"
cp "$REF/kvm/cpuid.c" "$TMP/tree/arch/x86/kvm/"
t check "every hunk is well-formed" git apply --numstat "$PATCH_FILE"
t check "cpuid.c hunks apply to the reference tree (patch -p1 -F3 -N)" apply_exact
if [[ -n "${KVM_SRC_DIR:-}" ]]; then
    t check "whole patch applies to KVM_SRC_DIR (patch -p1 -F3 -N)" apply_whole
else
    echo "skip - x86.c hunks not applied (not in the reference subset; set KVM_SRC_DIR)"
fi

section "# KVM model"
fn() {   # <file> <function...>: print the definitions, fail if one is missing
    local file="$1" name; shift
    for name in "$@"; do
        awk -v fn="$name" '
            { sub(/\r$/, "") }
            !on && $0 ~ ("^[a-z].*[ *]" fn "\\(") && !/;$/ { on = 1 }
            on { print }
            on && /^}/ { exit }
            END { exit !on }' "$file" || { echo "no $name() in $file" >&2; return 1; }
    done
}
extract() {
    local patched="$TMP/tree/arch/x86/kvm/cpuid.c"
    sed -n 's/^+//p' "$TMP/x86.c.patch" >"$TMP/x86-added.c"
    fn "$patched" cpuid_entry2_find kvm_find_cpuid_entry_index kvm_find_cpuid_entry \
        kvm_cpuid_check_equal &&
    fn "$REF/kvm/pmu.h" kvm_init_pmu_capability &&
    fn "$REF/kvm/vmx/pmu_intel.c" intel_rdpmc_ecx_to_pmc intel_pmu_refresh &&
    fn "$REF/kvm/pmu.c" kvm_pmu_refresh kvm_pmu_rdpmc &&
    fn "$patched" stealthvm_shape_pmu_leaf __kvm_update_cpuid_runtime \
        kvm_update_cpuid_runtime kvm_set_cpuid &&
    fn "$TMP/x86-added.c" stealthvm_set_pmu_fixed_counters &&
    echo 'static void kvm_supported_leaf_0xa(struct kvm_cpuid_entry2 *entry) { switch (0xa) {' &&
    awk '{ sub(/\r$/, "") } /^\tcase 0xa: \{/ { on = 1 } on { print } on && /^\t\}/ { exit }
         END { exit !on }' "$REF/kvm/cpuid.c" &&
    echo '} }'
}
header() { extract >"$TMP/kernel_extract.h"; }
refreshes() { fn "$REF/kvm/cpuid.c" kvm_vcpu_after_set_cpuid | grep "kvm_pmu_refresh(vcpu)"; }
build() {   # <KVM_PMC_MAX_FIXED> <output>
    "${CC:-gcc}" -std=gnu11 -Wall -Wextra -Werror -Wno-sign-compare -Wno-unused-parameter \
        -Wno-unused-value -DKVM_PMC_MAX_FIXED="$1" -DKVM_INTEL_PMC_MAX_GENERIC=8 \
        -I "$TMP" -o "$2" "$ROOT/tests/pmu-leaf-model.c"
}
STOCK_MAX="$(sed -n 's/^#define KVM_PMC_MAX_FIXED[[:space:]]*\([0-9]*\).*/\1/p' "$REF/include/asm/kvm_host.h")"
t check "kvm_vcpu_after_set_cpuid() still refreshes the vPMU" refreshes
t check "extract the kernel functions" header
wait
t check "build model of the reference KVM (KVM_PMC_MAX_FIXED=$STOCK_MAX)" build "$STOCK_MAX" "$TMP/stock"
t check "build model of a KVM that backs 4 fixed counters" build 4 "$TMP/kvm4"
wait

model() {   # <name> <stock|kvm4> <args> <expected key=value...>
    local got tok
    got="$("$TMP/$2" $3 2>/dev/null)" || { bad "$1" "model failed: $3"; return; }
    for tok in $4; do
        [[ " $got " == *" $tok "* ]] || { bad "$1" "want $tok; $2 $3 -> $got"; return; }
    done
    ok "$1"
}
# set/run = guest EDX[4:0] after KVM_SET_CPUID2 / after a runtime update,
# linux = count a Linux guest derives, nr = vPMU count, rdpmc = readable counters,
# reset = repeated KVM_SET_CPUID2 after KVM_RUN, same = leaf left untouched.
AGREE4="set=4 run=4 linux=4 nr=4 rdpmc=4 reset=0"
AGREE3="set=3 run=3 linux=3 nr=3 rdpmc=3 reset=0"

t model "no override: host count 4 is preserved"        kvm4  "hwfix=4 pin=3"         "$AGREE4 warn=0"
t model "no override: host count 3 is preserved"        kvm4  "hwfix=3 pin=3"         "$AGREE3 warn=0"
t model "no override: a count of 4 from the VMM stays"  stock "user=4 pin=3"          "set=4 run=4 warn=0"
t model "no parameters: leaf 0xA is untouched"          stock "hwfix=4"               "same=1"
t model "reference KVM itself reports 3 on a 4-counter host" stock "hwfix=4"          "$AGREE3 warn=0"
t model "explicit 3 on a 4-counter host"                kvm4  "hwfix=4 pin=3 fixed=3" "$AGREE3 warn=0"
t model "explicit 4 on a 4-counter host"                kvm4  "hwfix=4 pin=3 fixed=4" "$AGREE4 warn=0"
t model "explicit 4 on the reference KVM: 3 + warning"  stock "hwfix=4 pin=3 fixed=4" "$AGREE3 warn=1"
t model "explicit 4 on a 3-counter host: 3 + warning"   kvm4  "hwfix=3 pin=3 fixed=4" "$AGREE3 warn=1"
t model "explicit 31 fits the field but is clamped"     stock "pin=3 fixed=31"        "param=0 $AGREE3 warn=1"
for v in 32 4294967296 -1 abc 3x ""; do
    t model "module parameter rejects '$v'"             stock "fixed=$v"              "param=-22"
done
t model "PMU v2 pin keeps the host count"               kvm4  "pin=2"                 "ver=2 $AGREE4"
t model "PMU v2 pin with explicit 3"                    kvm4  "pin=2 fixed=3"         "ver=2 $AGREE3"
t model "no version pin (KVM reports v2), explicit 3"   kvm4  "fixed=3"               "ver=2 $AGREE3"
t model "PMU v1 has no fixed counters, count unused"    kvm4  "pin=1 fixed=3"         "ver=1 run=4 linux=0 nr=0 rdpmc=0 warn=0"
t model "v1 host, count unused"                         stock "hwver=1 hwfix=0 fixed=3" "ver=1 run=0 nr=0 rdpmc=0"
t model "vPMU disabled: pin and count add nothing"      stock "hwver=0 pin=3 fixed=3" "ver=0 rdpmc=0 same=1"
t model "hybrid host (KVM disables the vPMU)"           stock "hybrid=1 pin=3 fixed=3" "ver=0 rdpmc=0 same=1"
t model "PMU v5: ECX bitmap matches the count"          kvm4  "pin=5 fixed=4"         "ver=5 $AGREE4"
t model "AMD guest: leaf 0xA is never modified"         kvm4  "amd=1 pin=3 fixed=3"   "same=1"
t model "RDPMC at CPL3 needs CR4.PCE"                   stock "cpl=3 pce=0"           "rdpmc=0"
t model "RDPMC at CPL3 with CR4.PCE"                    stock "cpl=3 pce=1"           "rdpmc=3"

section "# profile corpus and module 15"
m15() {   # <config overrides>: run the real resolver and writers into $OUT
    OVERRIDES="$1" OUT="$OUT" R5_LIB_ONLY=1 bash -c '
        cd "$0" && source modules/15-pmu-lbr-hardening.sh
        sudo() { "$@"; }
        sv_persist_id() { printf "test-%s" "$1"; }   # lib/identity.sh is not in this subset
        load_config stealthvm.conf.example
        eval "$OVERRIDES"
        R5_OUT_DIR="$OUT" R5_MODPROBE_CONF="$OUT/modprobe.conf"
        R5_CPU_FRAGMENT="$OUT/cpu.xml" R5_ENV_FILE="$OUT/env"
        r5_resolve_values
        write_modprobe_conf; write_cpu_fragment; write_env_file; show_summary
    ' "$SRC" >"$OUT.m15" 2>&1
}
wired() {   # <name> <overrides> <expected count> [pattern the output must contain]
    local mp env
    m15 "$2" || { bad "$1" "$(tail -2 "$OUT.m15")"; return; }
    mp="$(sed -n 's/^options kvm  *stealthvm_pmu_fixed_counters=//p' "$OUT/modprobe.conf")"
    env="$(sed -n 's/^R5_PMU_FIXED_COUNTERS=//p' "$OUT/env")"
    if [[ "$mp" != "$3" || "$env" != "$3" ]]; then bad "$1" "want $3, modprobe='$mp' env='$env'"
    elif ! grep -q -- "${4:-}" "$OUT.m15"; then bad "$1" "no '$4' in the output"
    else ok "$1 -> $3"; fi
}
refused() {   # <name> <overrides>: must stop before writing anything
    if m15 "$2"; then bad "$1" "accepted"
    elif [[ -n "$(ls -A "$OUT")" ]]; then bad "$1" "left $(ls "$OUT")"
    else ok "$1"; fi
}
exported() {   # <profile> <expected count, empty = no such line>
    local got
    got="$(bash "$SRC/templates/profile-corpus.sh" env "$1" >"$OUT/env" &&
           sed -n 's/^STEALTHVM_PROFILE_PMU_FIXED_COUNTERS=//p' "$OUT/env")" || got="env failed"
    if [[ "$got" == "$2" ]]; then ok "profile-env $1 -> '$2'"; else bad "profile-env $1" "want '$2', got '$got'"; fi
}
unpatched() {
    if m15 "KVM_PATCH=false" && ! grep '^options .*stealthvm_' "$OUT/modprobe.conf"; then ok "$1"
    else bad "$1" "$(tail -2 "$OUT.m15")"; fi
}
end_to_end() {   # <profile> <model> <expected>: what module 15 writes, loaded by that KVM
    local args
    m15 "STEALTHVM_PROFILE=$1" || { bad "end to end: $1" "$(tail -2 "$OUT.m15")"; return; }
    args="$(sed -n 's/^options kvm  *stealthvm_pmu_version=/pin=/p
                    s/^options kvm  *stealthvm_pmu_fixed_counters=/fixed=/p' "$OUT/modprobe.conf" | tr '\n' ' ')"
    model "end to end: $1 on $2 (${args% })" "$2" "hwfix=4 $args" "$3"
}

t check "patch declares the parameter module 15 writes" \
    grep '^+module_param_cb(stealthvm_pmu_fixed_counters,' "$PATCH_FILE"
t wired "example config as shipped"            ""                                    0
# Pinned on purpose: changing a model's count must be a deliberate edit.
for row in off=0 adl-p=0 rpl-s=0 skx-sp=3 clx-sp=3 icx-sp=4 spr-sp=4; do
    t wired "profile ${row%=*}"                "STEALTHVM_PROFILE=${row%=*}"          "${row#*=}"
    t exported "${row%=*}" "${row#*=}"
done
t wired "no profile set"                       "unset STEALTHVM_PROFILE"              0
t wired "profile alias (int 3 = icx-sp)"       "STEALTHVM_PROFILE=3"                  4
t wired "explicit count beats the profile"     "STEALTHVM_PROFILE=icx-sp STEALTHVM_PMU_FIXED_COUNTERS=3"  3
t wired "explicit 0 keeps the host count"      "STEALTHVM_PROFILE=icx-sp STEALTHVM_PMU_FIXED_COUNTERS=0"  0
t wired "leading zero is decimal, not octal"   "STEALTHVM_PMU_FIXED_COUNTERS=010"     10
for v in 32 100 -1 abc 0x4 3.5 '"3 4"'; do
    t refused "module 15 refuses $v"           "STEALTHVM_PMU_FIXED_COUNTERS=$v"
done
t refused "module 15 refuses an unknown profile" "STEALTHVM_PROFILE=no-such-cpu"

AMD='CPUID_VENDOR=AuthenticAMD CPUID_BRAND="AMD Ryzen 9 7950X 16-Core Processor"'
t wired "AMD guest with an AMD profile"        "$AMD STEALTHVM_PROFILE=genoa"         0
t wired "AMD guest with an Intel profile"      "$AMD STEALTHVM_PROFILE=icx-sp"        0
t wired "AMD guest ignores an explicit count, with a warning" \
    "$AMD STEALTHVM_PMU_FIXED_COUNTERS=4" 0 'WARN.*STEALTHVM_PMU_FIXED_COUNTERS=4'
t exported genoa ""
t unpatched "stock kvm.ko gets no stealthvm_ parameters"

t end_to_end skx-sp stock "$AGREE3 warn=0"
t end_to_end icx-sp stock "$AGREE3 warn=1"
t end_to_end icx-sp kvm4  "$AGREE4 warn=0"
t end_to_end spr-sp kvm4  "$AGREE4 warn=0"

section ""
pass="$(grep -c '^ok ' "$TMP/results")" fail="$(grep -c '^FAIL ' "$TMP/results")"
echo "passed $pass, failed $fail, cases $N"
(( fail == 0 && pass == N ))
