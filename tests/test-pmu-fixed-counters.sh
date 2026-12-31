#!/usr/bin/env bash
# Regression test for the CPUID 0xA fixed-counter count and for fixed counter 3:
# patches/kvm/pmu-lbr.patch, how modules/08-kvm-patch.sh and
# modules/15-pmu-lbr-hardening.sh apply and configure it, and
# templates/profile-corpus.sh.
#
#   bash tests/test-pmu-fixed-counters.sh
#
# Needs patch, git, awk and a C compiler ($CC, default gcc).  The kernel sources come
# from reference/linux.  vmx/vmx.h is not in that subset, so its hunk only meets a
# stand-in unless KVM_SRC_DIR points at an unpatched arch/x86/kvm directory (v6.6).
#
# Exit: 0 every case passed, 1 a case failed, 77 no failure but not everything ran
# (no source tree, or cases marked "skip" for a file that is missing here).
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
KVM_SRC_DIR="${KVM_SRC_DIR:-}" KVM_SRC_DIR="${KVM_SRC_DIR%/}"
if [[ -d "$ROOT/reference/linux/arch/x86/kvm" ]]; then
    REF="$ROOT/reference/linux/arch/x86"
elif [[ -f "$KVM_SRC_DIR/cpuid.c" ]]; then
    REF="${KVM_SRC_DIR%/kvm}"
else
    echo "skip - PMU fixed-counter model gate requires a Linux v6.6 source tree"
    echo "       set KVM_SRC_DIR to an unpatched .../arch/x86/kvm directory"
    echo "       (exit 77 = prerequisite unavailable, this is NOT a pass)"
    exit 77
fi
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
source "$ROOT/tests/sandbox-tools.sh"; deny_host_tools "$TMP/denied"   # H3
SRC="$TMP/src"
PATCH_FILE="$SRC/patches/kvm/pmu-lbr.patch"

# Cases are independent.  t runs one in the background with its own $OUT directory,
# section waits for them and prints the results in order.  Each case must print
# exactly one ok/FAIL line, which the totals at the end verify.
N=0
SKIPPED=0
skip() { SKIPPED=$(( SKIPPED + 1 )); echo "skip - $1"; }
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
MISSING=()
for f in lib/common.sh lib/file-txn.sh modules/06-xml-generate.sh modules/08-kvm-patch.sh \
         modules/11-cpuid-hardening.sh modules/15-pmu-lbr-hardening.sh \
         templates/profile-corpus.sh stealthvm.conf.example patches/kvm/pmu-lbr.patch \
         tests/test-pmu-fixed-counters.sh; do
    if [[ "$f" == modules/@(06|11)-* && ! -e "$ROOT/$f" ]]; then
        skip "$f is not in this subset"
        continue
    fi
    tr -d '\r' <"$ROOT/$f" >"$SRC/$f"
    [[ "$f" == *.patch ]] || t check "bash -n $f" bash -n "$SRC/$f"
done

section "# patch"
mkdir "$TMP/hunks"
awk -v dir="$TMP/hunks" '/^diff --git /{ n = split($4, p, "/"); out = dir "/" p[n] ".patch" }
                         out { print > out }' "$PATCH_FILE"
mapfile -t TARGETS < <(sed -n 's|^+++ b/arch/x86/||p' "$PATCH_FILE")
STOCK="$TMP/stock/arch/x86" PATCHED="$TMP/patched/arch/x86"
for f in include/asm/{kvm_host,msr-index,perf_event}.h events/intel/core.c \
         kvm/{cpuid.c,pmu.c,pmu.h,x86.c,svm/pmu.c,vmx/pmu_intel.c,vmx/vmx.h}; do
    for d in "$STOCK" "$PATCHED"; do
        mkdir -p "$d/${f%/*}" && tr -d '\r' <"$REF/$f" >"$d/$f"
    done
done

preimage() {   # <file.patch>: the lines its hunks expect, at the line they expect them
    awk '/^@@ / { split($2, at, ","); while (n < -at[1] - 1) { print ""; n++ }; on = 1; next }
         /^--( |$)/ { on = 0 }
         on && !/^\+/ { print substr($0, 2); n++ }' "$1"
}
tree() {   # <dir>: the stock files the patch touches, as a kernel tree
    local f
    for f in "${TARGETS[@]}"; do
        mkdir -p "$1/arch/x86/${f%/*}"
        if [[ -n "$KVM_SRC_DIR" ]]; then tr -d '\r' <"${KVM_SRC_DIR%/kvm}/$f"
        elif [[ -f "$REF/$f" ]]; then tr -d '\r' <"$REF/$f"
        else preimage "$TMP/hunks/${f##*/}.patch"; fi >"$1/arch/x86/$f" || return 1
    done
}
apply_exact() {   # <target>: apply to the stock file with neither fuzz nor offset
    local out
    out="$(cd "$TMP/patched" && patch -p1 -F3 -N <"$TMP/hunks/${1##*/}.patch" 2>&1)" || { echo "$out"; return 1; }
    [[ "$out" != *fuzz* && "$out" != *offset* ]] || { echo "$out"; return 1; }
}
apply_whole() {
    local out
    tree "$OUT" && out="$(cd "$OUT" && patch -p1 -F3 -N <"$PATCH_FILE" 2>&1)" || { echo "$out"; return 1; }
    [[ "$out" != *fuzz* ]] || { echo "$out"; return 1; }
}
t check "every hunk is well-formed" git apply --numstat "$PATCH_FILE"
for f in "${TARGETS[@]}"; do
    if [[ -f "$REF/$f" ]]; then
        t check "$f: applies with neither fuzz nor offset (patch -p1 -F3 -N)" apply_exact "$f"
    else
        skip "$f is not in the reference subset${KVM_SRC_DIR:+, see KVM_SRC_DIR below}"
    fi
done
if [[ -n "$KVM_SRC_DIR" ]]; then
    t check "KVM_SRC_DIR: the whole patch applies without fuzz (patch -p1 -F3 -N)" apply_whole
else
    t check "the whole patch applies, vmx.h being a stand-in" apply_whole
fi

section "# KVM model"
fn() {   # <file> <function...>: print the definitions, fail if one is missing
    local file="$1" name; shift
    for name in "$@"; do
        awk -v fn="$name" '
            !on && $0 ~ ("^[a-z].*[ *]" fn "\\(") && !/;$/ { on = 1 }
            on { print }
            on && /^}/ { exit }
            END { exit !on }' "$file" || { echo "no $name() in $file" >&2; return 1; }
    done
}
range() {   # <file> <first line> <last line>: print from one regex to the other
    awk -v first="$2" -v last="$3" '
        !on && $0 ~ first { on = 1 }
        on { print; if ($0 ~ last) { done = 1; exit } }
        END { exit !done }' "$1" || { echo "no $2 in $1" >&2; return 1; }
}
whole() {   # <file>: everything but the includes; the static call list undefines its macros
    sed 's/^#include <asm\/kvm-x86-pmu-ops.h>/#undef KVM_X86_PMU_OP\n#undef KVM_X86_PMU_OP_OPTIONAL/
         /^#include/d' "$1"
}
types() {   # <arch/x86>
    whole "$1/include/asm/msr-index.h" && whole "$1/include/asm/perf_event.h" &&
    range "$1/include/asm/kvm_host.h" '^enum pmc_type \\{' '^#define KVM_AMD_PMC_MAX_GENERIC' &&
    range "$1/include/asm/kvm_host.h" '^struct kvm_pmu \\{' '^};' &&
    range "$1/include/asm/kvm_host.h" '^struct kvm_x86_pmu_event_filter \\{' '^};'
}
msr_default() {   # <file> <function>: its "default:" branch, where PMU MSRs end up
    echo "static int ${2}_default(struct kvm_vcpu *vcpu, struct msr_data *msr_info) {"
    echo "u32 msr = msr_info->index; u64 data = msr_info->data; (void)msr; (void)data; switch (0) {"
    fn "$1" "$2" | awk '/^\tdefault:/ { text = ""; on = 1 } on { text = text $0 "\n" }
                        END { printf "%s", text; exit !on }'
}
code() {   # <arch/x86> [functions the patch adds: <cpuid.c> <x86.c>]
    local kvm="$1/kvm"
    whole "$kvm/pmu.h" &&
    fn "$kvm/cpuid.c" cpuid_entry2_find kvm_find_cpuid_entry_index kvm_find_cpuid_entry \
        kvm_cpuid_check_equal ${2:-} __kvm_update_cpuid_runtime kvm_update_cpuid_runtime \
        kvm_set_cpuid &&
    echo 'static void kvm_supported_leaf_0xa(struct kvm_cpuid_entry2 *entry) { switch (0xa) {' &&
    range "$kvm/cpuid.c" '^\tcase 0xa: \\{' '^\t}' && echo '} }' &&
    whole "$kvm/pmu.c" && whole "$kvm/vmx/pmu_intel.c" && whole "$kvm/svm/pmu.c" &&
    range "$kvm/x86.c" '^static const u32 msrs_to_save_pmu\\[' '^};' &&
    range "$kvm/x86.c" '^static u32 msrs_to_save\\[' ';$' &&
    range "$kvm/x86.c" '^static unsigned num_msrs_to_save;' ';$' &&
    fn "$kvm/x86.c" kvm_probe_msr_to_save kvm_init_msr_lists kvm_is_msr_to_save ${3:-} &&
    msr_default "$kvm/x86.c" kvm_get_msr_common && msr_default "$kvm/x86.c" kvm_set_msr_common
}
cc() {   # <include dir> <output> [flags]
    local inc="$1" out="$2"; shift 2
    "${CC:-gcc}" -std=gnu11 -O1 -Wall -Wextra -Werror -Wno-sign-compare -Wno-unused-parameter \
        -Wno-unused-value -Wno-missing-field-initializers -Wno-type-limits "$@" -I "$inc" -o "$out" \
        "$ROOT/tests/pmu-leaf-model.c"
}
build() {   # <stock|patched>
    local inc="$TMP/$1.inc"
    mkdir -p "$inc" "$TMP/bin" && types "$TMP/$1/arch/x86" >"$inc/kernel_types.h" || return 1
    if [[ "$1" == stock ]]; then
        : >"$inc/vmx_fields.h"
        code "$STOCK" >"$inc/kernel_code.h" && cc "$inc" "$TMP/bin/stock"
    else
        sed -n '/^+++/d; s/^+//p' "$TMP/hunks/vmx.h.patch" >"$inc/vmx_fields.h"
        code "$PATCHED" stealthvm_shape_pmu_leaf stealthvm_set_pmu_fixed_counters \
            >"$inc/kernel_code.h" && cc "$inc" "$TMP/bin/patched" -DPATCHED
    fi
}
refreshes() { fn "$PATCHED/kvm/cpuid.c" kvm_vcpu_after_set_cpuid | grep "kvm_pmu_refresh(vcpu)"; }
layout() {   # <include dir>: offsets in struct kvm_pmu
    cc "$1" "$OUT/layout" -DLAYOUT && "$OUT/layout"
}
same_layout() {   # vmlinux keeps using the stock layout, see the comment in kvm_host.h
    local stock patched
    stock="$(layout "$TMP/stock.inc")" && patched="$(layout "$TMP/patched.inc")" || return 1
    [[ -n "$stock" && "$stock" == "$patched" ]] || { printf '%s\n' "$stock" "$patched"; return 1; }
}
grown_layout() {   # what a fourth slot in struct kvm_pmu would do
    mkdir "$OUT/inc" && sed 's/^#define KVM_PMC_MAX_FIXED\t3$/#define KVM_PMC_MAX_FIXED\t4/' \
        "$TMP/stock.inc/kernel_types.h" >"$OUT/inc/kernel_types.h"
    local stock grown
    stock="$(layout "$TMP/stock.inc")" && grown="$(layout "$OUT/inc")" || return 1
    echo "$stock / $grown"
    [[ "${stock##*ds_area=}" != "${grown##*ds_area=}" && "${stock##*sizeof=}" != "${grown##*sizeof=}" ]]
}
slots_tables() {   # perf runs the event KVM creates on fixed counter 3, whatever the v5+ model
    awk '/^static struct event_constraint .*\[\]/ { name = $4 }
         /FIXED_EVENT_CONSTRAINT\(0x0400, 3\)/ { sub(/\[\]/, "", name); print name }' \
        "$STOCK/events/intel/core.c" | sort | tr '\n' ' ' |
        grep -x 'intel_icl_event_constraints intel_spr_event_constraints intel_v5_gen_event_constraints '
}
wait
t check "kvm_vcpu_after_set_cpuid() still refreshes the vPMU" refreshes
t check "perf's v5+ tables tie event 0x0400 to fixed counter 3" slots_tables
t check "build model of stock KVM" build stock
t check "build model of patched KVM" build patched
wait
t check "struct kvm_pmu keeps the layout vmlinux was built with" same_layout
t check "a fourth slot in struct kvm_pmu would not keep it" grown_layout

model() {   # <name> <stock|patched> <args> <expected key=value...>
    local got tok
    got="$("$TMP/bin/$2" $3 2>/dev/null)" || { bad "$1" "model failed: $3"; return; }
    for tok in $4; do
        [[ " $got " == *" $tok "* ]] || { bad "$1" "want $tok; $2 $3 -> $got"; return; }
    done
    ok "$1"
}
like_stock() {   # <name> <args> [args for the patched KVM only]: same result, bar the exceptions
    local stock patched
    # Turning off counter 2 is the one thing that is fixed without opting in.
    # So expect every counter that counts to stop, which stock only does for 0 and 1.
    stock="$("$TMP/bin/stock" $2 2>/dev/null |
             sed 's/ count=\([0-9a-f]*\) \(.*\) stop=[0-9a-f]* / count=\1 \2 stop=\1 /')"
    patched="$("$TMP/bin/patched" $2 ${3:-} 2>/dev/null)"
    [[ -z "${3:-}" ]] || patched="${patched/ warn=1 / warn=0 }"
    if [[ -n "$stock" && "$stock" == "$patched" ]]; then ok "$1"; else bad "$1" "$stock"$'\n       '"$patched"; fi
}
# sup = count in KVM_GET_SUPPORTED_CPUID, set/run = guest EDX[4:0] after KVM_SET_CPUID2 /
# after a runtime update, linux = count a Linux guest derives, nr = vPMU count,
# again = repeated KVM_SET_CPUID2 after KVM_RUN, same = leaf left untouched.
# The rest are bit masks, one bit per fixed counter: rdpmc, msr = guest can read (and
# write) it, save = in the MSR save list, count = counts the right event, user = honours
# the ring bits, stop = stops when turned off, pmi = overflow sets status and raises a
# PMI, reset, clean = perf event released, migrate = runs on after save and restore,
# emul = counts emulated instructions.  ctrl/global/ovf = bits the guest can set in
# FIXED_CTR_CTRL, GLOBAL_CTRL and GLOBAL_OVF_CTRL, metrics = ways into PERF_METRICS.
WORKS4="nr=4 rdpmc=f msr=f count=f user=f stop=f pmi=f reset=f clean=f emul=1
        ctrl=bbbb global=f000000ff ovf=c000000f000000ff metrics=0"
WORKS3="nr=3 rdpmc=7 msr=7 count=7 user=7 stop=7 pmi=7 reset=7 clean=7 emul=1
        ctrl=bbb global=7000000ff ovf=c0000007000000ff metrics=0"
WORKS0="nr=0 rdpmc=0 msr=0 count=0 pmi=0"
AGREE4="set=4 run=4 linux=4 again=0 $WORKS4"
AGREE3="set=3 run=3 linux=3 again=0 $WORKS3"

section "# not opted in: like stock"
t model "stock misses the guest turning off counter 2"  stock   "hwfix=4"             "count=7 stop=3"
t model "patched does not"                              patched "hwfix=4"             "count=7 stop=7"
for args in hwfix=4 hwfix=3 "hwecx=0x77" "hwver=4 hwfix=4" "hwver=2 hwfix=3" "hwver=1 hwfix=0" \
            hybrid=1 enable_pmu=0 vmpmu=0 user=4 user=2 user=0 pebs=1 deny=2 amd=1 "amd=1 user=4" \
            "cpl=3 pce=0" "cpl=3 pce=1" "amdhost=1 amd=1" "amdhost=1" "amdhost=1 userver=2 user=4"; do
    t like_stock "no parameters, $args"                 "$args"
done
t like_stock "count 3 on a 4-counter host"              "hwfix=4" "fixed=3"
t like_stock "count 4 on a 3-counter host"              "hwfix=3" "fixed=4"
t like_stock "count 4, but the host lacks counter 3"    "hwecx=0x77" "fixed=4"
t like_stock "count 4 on a v4 PMU that claims to have it" "hwver=4 hwfix=4 hwecx=0xf" "fixed=4"
t like_stock "count 4 on a hybrid host"                 "hybrid=1" "fixed=4"
t like_stock "count 4 with enable_pmu=0"                "enable_pmu=0" "fixed=4"
t like_stock "count 4 on an AMD host"                   "amdhost=1 amd=1" "fixed=4"
t like_stock "count 4 on a VMX host that is not Intel"  "zhaoxin=1" "fixed=4"
t model "not opted in: 0x30C is not in the save list"   patched "hwfix=4 fixed=3"     "sup=3 save=7 migrate=7"
t model "not opted in: a count of 4 from the VMM is not backed" patched "user=4 pin=3" \
    "set=4 run=4 warn=0 $WORKS3"

section "# opted in: fixed counter 3"
t model "count 4 on a 4-counter host"                   patched "hwfix=4 fixed=4"     "$AGREE4 warn=0"
t model "count 4 with a PMU v3 pin"                     patched "pin=3 fixed=4"       "ver=3 $AGREE4 warn=0"
t model "count 4 with a PMU v5 pin: ECX bitmap matches" patched "pin=5 fixed=4"       "ver=5 $AGREE4 warn=0"
t model "count 31 is clamped to 4, with a warning"      patched "fixed=31"            "$AGREE4 warn=1"
t model "host with more than 4: no fifth counter"       patched "hwecx=0x7f fixed=5"  "$AGREE4 warn=1"
t model "a VMM that asks for fewer is overridden"       patched "user=2 fixed=4"      "$AGREE4"
t model "KVM_GET_SUPPORTED_CPUID keeps saying 3"        patched "fixed=4"             "sup=3 set=4"
t model "count 4 on a 3-counter host: 3 + warning"      patched "hwfix=3 fixed=4"     "$AGREE3 save=7 warn=1"
t model "host without counter 3 (ECX 0x77): 3 + warning" patched "hwecx=0x77 fixed=4" "$AGREE3 save=7 warn=1"
t model "PMU v4 host: 3 + warning"                      patched "hwver=4 hwfix=4 hwecx=0xf fixed=4" "$AGREE3 save=7 warn=1"
t model "adaptive PEBS bit of counter 3"                patched "pebs=1 fixed=4"      "ctrl=11110000bbbb nr=4 count=f"
t model "adaptive PEBS without opting in"               patched "pebs=1"              "ctrl=11100000bbb nr=3 count=7"
t model "event filter can deny counter 3"               patched "fixed=4 deny=8"      "rdpmc=f count=7"
t model "event filter for 0-2 leaves counter 3 alone"   patched "fixed=4 deny=7"      "rdpmc=f count=8"
t model "host uses counter 3: it reads 0, no #GP"       patched "fixed=4 busy=1"      "rdpmc=f msr=f count=7 pmi=7"
t model "save and restore includes 0x30C"               patched "fixed=4"             "save=f migrate=f"
t model "restore on a host that has not opted in fails" patched "fixed=4 dst=0"       "save=f migrate=0"
t model "restore from a host that has not opted in"     patched "fixed=0 dst=4"       "save=7 migrate=7"
t model "AMD guest: leaf untouched, no counter 3"       patched "amd=1 fixed=4"       "same=1 set=3 $WORKS3"
t model "AMD guest given a count of 4 by the VMM"       patched "amd=1 user=4 fixed=4" "same=1 set=4 $WORKS3"
t model "AMD host: leaf 0xA stays empty"                patched "amdhost=1 amd=1 fixed=4" "ver=0 same=1 nr=0 msr=0 save=0 count=0 ctrl=0"
t model "AMD host, Intel guest given a leaf 0xA"        patched "amdhost=1 userver=2 user=4 fixed=4" "set=0 nr=0 msr=0 save=0 count=0 warn=1"
t model "VM without a vPMU: no counters in the leaf"    patched "vmpmu=0 fixed=4"     "set=0 run=0 linux=0 $WORKS0 warn=1"
t model "enable_pmu=0: count adds nothing"              patched "enable_pmu=0 pin=3 fixed=4" "ver=0 same=1 save=0 $WORKS0"
t model "hybrid host (KVM disables the vPMU)"           patched "hybrid=1 pin=3 fixed=4" "ver=0 same=1 save=0 $WORKS0"
t model "vPMU hidden by the VMM: pin and count add nothing" patched "userver=0 pin=3 fixed=4" "ver=0 same=1 $WORKS0"
t model "RDPMC of counter 3 at CPL3 needs CR4.PCE"      patched "fixed=4 cpl=3 pce=0" "rdpmc=0"
t model "RDPMC of counter 3 at CPL3 with CR4.PCE"       patched "fixed=4 cpl=3 pce=1" "rdpmc=f"

section "# count and version parameters"
t model "no parameters: leaf 0xA is untouched"          patched "hwfix=4"             "same=1"
t model "no override: a 4-counter host still shows 3"   patched "hwfix=4 pin=3"       "$AGREE3 warn=0"
t model "no override: host count 3 is preserved"        patched "hwfix=3 pin=3"       "$AGREE3 warn=0"
t model "explicit 3 on a 4-counter host"                patched "hwfix=4 pin=3 fixed=3" "$AGREE3 warn=0"
t model "explicit 2"                                    patched "fixed=2"             "set=2 run=2 linux=2 nr=2 rdpmc=3 msr=3 count=3 warn=0"
for v in 32 4294967296 -1 abc 3x ""; do
    t model "module parameter rejects '$v'"             patched "fixed=$v"            "param=-22"
done
t model "PMU v2 pin keeps the host count"               patched "pin=2"               "ver=2 $AGREE3"
t model "PMU v2 pin with explicit 4"                    patched "pin=2 fixed=4"       "ver=2 $AGREE4"
t model "no version pin (KVM reports v2), explicit 3"   patched "fixed=3"             "ver=2 $AGREE3"
t model "PMU v1 has no fixed counters, count unused"    patched "pin=1 fixed=4"       "ver=1 run=3 linux=0 $WORKS0 warn=0"
t model "v1 host, count unused"                         patched "hwver=1 hwfix=0 fixed=4" "ver=1 run=0 save=0 $WORKS0"
t model "AMD guest: leaf 0xA is never modified"         patched "amd=1 pin=3 fixed=3" "same=1"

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
        STEALTHVM_RUN_DIR="$OUT.run" r5_publish; show_summary
    ' "$SRC" >"$OUT.m15" 2>&1
}
wired() {   # <name> <overrides> <expected count> [pattern the output must contain [must not]]
    local mp env
    m15 "$2" || { bad "$1" "$(tail -2 "$OUT.m15")"; return; }
    mp="$(sed -n 's/^options kvm  *stealthvm_pmu_fixed_counters=//p' "$OUT/modprobe.conf")"
    env="$(sed -n 's/^R5_PMU_FIXED_COUNTERS=//p' "$OUT/env")"
    if [[ "$mp" != "$3" || "$env" != "$3" ]]; then bad "$1" "want $3, modprobe='$mp' env='$env'"
    elif ! grep -q -- "${4:-}" "$OUT.m15"; then bad "$1" "no '$4' in the output"
    elif [[ -n "${5:-}" ]] && grep -- "$5" "$OUT.m15"; then bad "$1" "'$5' in the output"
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
end_to_end() {   # <profile> <host args> <expected>: what module 15 writes, loaded by patched KVM
    local args
    m15 "STEALTHVM_PROFILE=$1" || { bad "end to end: $1" "$(tail -2 "$OUT.m15")"; return; }
    args="$(sed -n 's/^options kvm  *stealthvm_pmu_version=/pin=/p
                    s/^options kvm  *stealthvm_pmu_fixed_counters=/fixed=/p' "$OUT/modprobe.conf" | tr '\n' ' ')"
    model "end to end: $1, $2 (${args% })" patched "$2 $args" "$3"
}
shim() {   # module 15's own way of applying the patch, to a tree of its own
    local before
    tree "$OUT/linux" && mkdir "$OUT/plain" && cp -r "$OUT/linux/." "$OUT/plain/" || return 1
    (cd "$OUT/plain" && patch -p1 -F3 -N --silent <"$PATCH_FILE") || return 1
    TMPDIR="$OUT" R5_LIB_ONLY=1 bash -c 'cd "$0" && source modules/15-pmu-lbr-hardening.sh && apply_r5_kvm_patches "$1"' \
        "$SRC" "$OUT/linux/arch/x86/kvm" || return 1
    diff -r "$OUT/plain" "$OUT/linux" || return 1
    # Without the header next to it, arch/x86/kvm must stay as it is.
    tree "$OUT/lone" && rm -r "$OUT/lone/arch/x86/include" && before="$(cd "$OUT/lone" && find . -type f | sort | xargs cat | cksum)" || return 1
    ! TMPDIR="$OUT" R5_LIB_ONLY=1 bash -c 'cd "$0" && source modules/15-pmu-lbr-hardening.sh && apply_r5_kvm_patches "$1"' \
        "$SRC" "$OUT/lone/arch/x86/kvm" || { echo "accepted a tree without kvm_host.h"; return 1; }
    [[ "$(cd "$OUT/lone" && find . -type f | sort | xargs cat | cksum)" == "$before" ]]
}

t check "patch declares the parameter module 15 writes" \
    grep '^+module_param_cb(stealthvm_pmu_fixed_counters,' "$PATCH_FILE"
t check "apply_r5_kvm_patches also patches asm/kvm_host.h" shim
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
# F-06: the warning is a property of an explicit bit-15 PERF_CAPS value, not of
# the shipped conf.example default (which is now empty -> per-brand auto, bit 15
# clear). Set the legacy bit-15 value explicitly to still exercise the warning.
t wired "PERF_METRICS in PERF_CAPS: warning"   "STEALTHVM_PROFILE=icx-sp STEALTHVM_PERF_CAPS=0x6C7FA83" 4 'WARN.*PERF_METRICS'
t wired "no such warning without the bit"      "STEALTHVM_PROFILE=icx-sp STEALTHVM_PERF_CAPS=0x6C77A83" 4 "" PERF_METRICS
t wired "nor with the brand's PERF_CAPS"       "STEALTHVM_PROFILE=icx-sp STEALTHVM_PERF_CAPS=" 4 "" PERF_METRICS
# F-06: the shipped conf.example PERF_CAPS default (empty) must NOT warn.
t wired "shipped default PERF_CAPS: no warning" "STEALTHVM_PROFILE=icx-sp"            4 "" PERF_METRICS
t wired "nor with three counters"              "STEALTHVM_PROFILE=clx-sp"             3 "" PERF_METRICS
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

t end_to_end adl-p  hwfix=4 "$AGREE3 save=7 warn=0"
t end_to_end skx-sp hwfix=4 "$AGREE3 save=7 warn=0"
t end_to_end icx-sp hwfix=3 "$AGREE3 save=7 warn=1"
t end_to_end icx-sp hwfix=4 "$AGREE4 save=f warn=0"
t end_to_end spr-sp hwfix=4 "$AGREE4 save=f warn=0"

section "# module 08"
# The other patches of the series and the shared header are not in this subset.  Dummies
# that each add a file of their own stand in for them, so that the real
# apply_r1_r12_patches() runs from start to end.
M08="$TMP/m08"
mkdir -p "$M08"/{lib,modules,patches/kvm,include/linux}
cp "$SRC/lib/common.sh" "$M08/lib/" && cp "$PATCH_FILE" "$M08/patches/kvm/"
cp "$SRC/stealthvm.conf.example" "$M08/stealthvm.conf"
sed '/^main "\$@"$/d' "$SRC/modules/08-kvm-patch.sh" >"$M08/modules/08-kvm-patch.sh"
echo "/* dummy */" >"$M08/include/linux/stealthvm-params.h"
while read -r p; do
    [[ "$p" == pmu-lbr.patch ]] || printf '%s\n' "--- /dev/null" "+++ b/arch/x86/kvm/dummy-$p.h" \
        "@@ -0,0 +1 @@" "+/* $p */" >"$M08/patches/kvm/$p"
done < <(sed -n 's|^ *patches/kvm/\([^ ]*\.patch\)$|\1|p' "$SRC/modules/08-kvm-patch.sh")
m08() {   # <kernel tree>
    STEALTHVM_KERNEL_SRC="$1" STEALTHVM_KVM_BACKUP_DIR="$OUT/backup" bash -c '
        cd "$0" && source modules/08-kvm-patch.sh && apply_r1_r12_patches' "$M08" >"$OUT/log" 2>&1
}
new_tree() { tree "$1" && mkdir -p "$1/include/linux" && cp -r "$1" "$1.orig"; }
fresh() {
    local f
    new_tree "$OUT/linux" || return 1
    m08 "$OUT/linux" || { tail -5 "$OUT/log"; return 1; }
    for f in "${TARGETS[@]}"; do
        cmp "$OUT/linux.orig/arch/x86/$f" "$OUT"/backup/run-*/arch/x86/"$f" || return 1   # backed up
        ! cmp -s "$OUT/linux.orig/arch/x86/$f" "$OUT/linux/arch/x86/$f" || { echo "$f not patched"; return 1; }
    done
    rm -r "$OUT/linux.orig" && cp -r "$OUT/linux" "$OUT/linux.orig" && m08 "$OUT/linux" || { tail -5 "$OUT/log"; return 1; }
    diff -r "$OUT/linux.orig" "$OUT/linux" && grep -q "applied=0, already=" "$OUT/log"      # and a rerun
}
rolled_back() {   # one file the patch does not fit: every file must be as before
    new_tree "$OUT/linux" && rm -r "$OUT/linux.orig" || return 1
    sed -i 's/^#define KVM_PMC_MAX_FIXED.*/#define KVM_PMC_MAX_FIXED 5/' "$OUT/linux/arch/x86/include/asm/kvm_host.h"
    cp -r "$OUT/linux" "$OUT/linux.orig"
    ! m08 "$OUT/linux" || { echo "accepted"; return 1; }
    diff -r "$OUT/linux.orig" "$OUT/linux"
}
older_revision() {
    # The revision before fixed counter 3 only inserted lines in x86.c and cpuid.c.  The
    # wording differs as well, or patch(1) would notice that a file begins the same way.
    awk 'function flush() { if (hunk != "" && !changes) printf "%s", hunk; hunk = "" }
         /^diff --git / { flush(); wanted = /\/(x86|cpuid)\.c$/ }
         /^(diff|---|\+\+\+) / { if (wanted) print; next }
         /^@@ / { flush(); changes = 0; on = 1 }
         /^-/ { changes = 1 }
         wanted && on { hunk = hunk $0 "\n" }
         END { flush() }' "$PATCH_FILE" | sed 's/StealthVM R5.1 D4/StealthVM R5.1/' >"$OUT/older.patch"
    new_tree "$OUT/linux" && rm -r "$OUT/linux.orig" &&
        (cd "$OUT/linux" && patch -p1 -F3 -N --silent <"$OUT/older.patch") || return 1
    cp -r "$OUT/linux" "$OUT/linux.orig"
    # patch(1) alone would insert everything a second time.
    (cd "$OUT/linux" && patch -p1 -F3 -N --silent --dry-run <"$PATCH_FILE" >/dev/null) ||
        { echo "patch refuses by itself, this case tests nothing"; return 1; }
    ! m08 "$OUT/linux" || { echo "accepted"; return 1; }
    diff -r "$OUT/linux.orig" "$OUT/linux" && grep -q "pmu-lbr.patch" <(tail -1 "$OUT/log") || { tail -3 "$OUT/log"; return 1; }
}
t check "applies the patch, backs up all its targets, and a rerun is a no-op" fresh
t check "restores every file if one hunk does not fit" rolled_back
t check "refuses a tree with an older pmu-lbr.patch instead of patching twice" older_revision

section ""
pass="$(grep -c '^ok ' "$TMP/results")" fail="$(grep -c '^FAIL ' "$TMP/results")"
echo "passed $pass, failed $fail, skipped $SKIPPED, cases $N"
(( fail == 0 && pass == N )) || exit 1
(( SKIPPED == 0 )) || exit 77
