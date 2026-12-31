#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════════════════
# tests/cr-desc-aux-invariants-test.sh  --  StealthVM R23 static regression test
#
# PURPOSE
#   Guard the configuration-generation modules against *unintended* shaping of
#   a set of guest-visible architectural instructions / state on the default
#   host-passthrough profile:
#
#       MOV CR0/CR3/CR4     SIDT / SGDT     SLDT / SMSW / STR
#       XGETBV (XSAVE/XCR0/OSXSAVE)         VMREAD (VMX)
#
#   The intended baseline is STOCK KVM/QEMU guest-state virtualization:
#   CR / XCR0 / GDT / IDT / TSS belong to the guest and are not shaped; VMREAD
#   must #UD on the default profile because nested VMX is off (kvm_intel
#   nested=0) and the guest CPUID must not advertise VMX. This test fails if a
#   future edit introduces a restriction on any of the above, or regresses the
#   two conditions that keep VMREAD a #UD on the default profile.
#
# WHAT THIS TEST DOES *NOT* DO  (hard limits — read before trusting a PASS)
#   • It is a STATIC source check (grep over the config modules). It CANNOT
#     observe runtime behaviour: it does not prove SIDT/SGDT/SLDT/SMSW/STR
#     actually execute (or #GP under UMIP at CPL>0), that XGETBV returns the
#     host XCR0, that MOV-to/from-CRn behaves architecturally, or that VMREAD
#     really takes #UD. Those require an in-guest measurement on a real
#     host-passthrough VM (e.g. a tiny kernel probe / CPUID+instruction test).
#   • It only inspects the review subset present in this repo. It does not
#     parse the patched kvm.ko / kvm_intel.ko sources, QEMU, or libvirt, and it
#     does not source the runtime helpers that are absent from this subset
#     (lib/sku-topology.sh, patches/, templates/sidechan/). A clean run here is
#     a necessary, not a sufficient, condition.
#   • The `STR` descriptor mnemonic is matched case-sensitively as the
#     uppercase token to avoid false hits on substrings such as `OEM_STRINGS`.
#
# USAGE
#   bash tests/cr-desc-aux-invariants-test.sh
#   Exit 0 = all invariants hold; exit 1 = at least one regressed.
# ═══════════════════════════════════════════════════════════════════════════
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || { echo "cannot cd to repo root" >&2; exit 2; }

PASS=0; FAIL=0
pass() { printf '  PASS  %s\n' "$*"; PASS=$((PASS + 1)); }
fail() { printf '  FAIL  %s\n' "$*"; FAIL=$((FAIL + 1)); }

# All static files in the CR/descriptor/aux review surface.
SCAN_FILES=(
    modules/00-profile-env.sh
    modules/01-base-setup.sh
    modules/06-xml-generate.sh
    modules/11-cpuid-hardening.sh
    modules/24-fastpath-nested.sh
    modules/29-profile-coherence.sh
    templates/profile-corpus.sh
    lib/common.sh
    lib/profile-env.sh
    stealthvm.conf.example
)

XML=modules/06-xml-generate.sh
BASE=modules/01-base-setup.sh
FP=modules/24-fastpath-nested.sh
CONF=stealthvm.conf.example

# Sanity: every file we rely on must exist.
for f in "${SCAN_FILES[@]}"; do
    [[ -f "$f" ]] || { echo "missing expected file: $f" >&2; exit 2; }
done

# assert_present_fixed <file> <fixed-string> <desc>
assert_present_fixed() {
    if grep -qF -- "$2" "$1"; then pass "$3"; else fail "$3 — expected substring not found in $1: $2"; fi
}
# assert_present_re <file> <ERE> <desc>
assert_present_re() {
    if grep -qE -- "$2" "$1"; then pass "$3"; else fail "$3 — expected /$2/ in $1"; fi
}
# assert_absent_re <desc> <grep-flags> <ERE>   (scans all SCAN_FILES)
assert_absent_re() {
    local desc="$1" flags="$2" pat="$3" hits
    hits="$(grep -n $flags -E -- "$pat" "${SCAN_FILES[@]}" 2>/dev/null || true)"
    if [[ -z "$hits" ]]; then pass "$desc"; else fail "$desc — unexpected match(es):"$'\n'"$hits"; fi
}

echo "── INV-1  default nested VMX is OFF (VMREAD #UD precondition) ──"
assert_present_fixed "$BASE" "options kvm_intel nested=0" "01: kvm_intel nested=0 present"
assert_present_fixed "$BASE" "options kvm_amd nested=0"   "01: kvm_amd nested=0 present"
if grep -qE 'nested=[1-9]' "$BASE"; then
    fail "01: a nested=<non-zero> option is set (would change the VMREAD boundary)"
else
    pass "01: no nested=<non-zero> option (default stays nested-off)"
fi

echo "── INV-2  host-passthrough path is intact / maximally faithful ──"
assert_present_re  "$XML" "<cpu mode='host-passthrough'" "06: <cpu mode='host-passthrough'> present"
assert_present_fixed "$XML" "migratable='off'" "06: migratable='off' (no migration feature trimming of XSAVE/CRs)"

echo "── INV-3  the ONLY force-disabled CPU feature is 'hypervisor' ──"
disable_names="$(grep -oE "policy='disable' name='[^']*'" "$XML" | sed -E "s/.*name='([^']*)'.*/\1/" | sort -u | paste -sd, -)"
if [[ "$disable_names" == "hypervisor" ]]; then
    pass "06: hardcoded feature disables = {hypervisor} only"
else
    fail "06: unexpected hardcoded feature disable set = {${disable_names}} (expected only 'hypervisor')"
fi

echo "── INV-4  guest CPUID must not advertise VMX/SVM in the XML ──"
if grep -qE "name='(vmx|svm)'" "$XML"; then
    fail "06: XML advertises vmx/svm as a guest CPU feature"
else
    pass "06: XML does not add vmx/svm to the guest feature set"
fi

echo "── INV-5  no shaping of CR / descriptor-table / XSAVE-XCR0 instructions ──"
assert_absent_re "no UMIP shaping (SIDT/SGDT/SLDT/SMSW/STR stay host-governed)" "-i" 'umip'
assert_absent_re "no XSAVE/XGETBV/XCR0/OSXSAVE shaping"                         "-i" 'xsave|xsaveopt|xsavec|xgetbv|xcr0|osxsave'
assert_absent_re "no CR0/CR3/CR4 pinning or CR-mask knob"                       "-i" '\bcr[034]\b|cr[-_]pin|pin[-_]cr|cr[034][-_]mask'
assert_absent_re "no SIDT/SGDT/SLDT/SMSW descriptor-read mnemonics (any case)"  "-i" '\b(sidt|sgdt|sldt|smsw)\b'
assert_absent_re "no STR task-register-read mnemonic (uppercase token)"         ""   '\bSTR\b'

echo "── INV-6  nested-VMX MSR mask cannot touch a stock kvm (NO-OP gate) ──"
assert_present_re  "$FP" "\[\[ -w /sys/module/kvm_intel/parameters/stealthvm_nested_vmx_mask_profile \]\]" \
    "24: sysfs mask write is guarded by a -w existence test (absent on stock kvm_intel)"
assert_present_fixed "$CONF" "Strict NO-OP until KVM_PATCH=true" \
    "conf: nested-VMX mask documented as NO-OP until KVM_PATCH=true"

echo
echo "────────────────────────────────────────────────────────────"
printf 'RESULT: %d passed, %d failed\n' "$PASS" "$FAIL"
if (( FAIL > 0 )); then
    echo "STATUS: FAIL — a CR/descriptor/aux-instruction invariant regressed."
    exit 1
fi
echo "STATUS: OK — all static invariants hold (runtime measurement still required; see header)."
exit 0
