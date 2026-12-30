#!/usr/bin/env bash
# tests/tsx-policy-test.sh -- rerunnable static/model tests for the TSX_CTRL
# <-> guest CPUID (RTM/HLE) consistency work.
#
# Covers (task requirement 4):
#   * TSX_CTRL=0x0 keeps CPUID bits; 0x1/0x2/0x3 clear both RTM and HLE
#   * value parsing (hex/dec/upper/suffix) and invalid-value handling
#   * other CPU features are preserved (only rtm/hle are touched)
#   * XML generation (model) contains the expected feature policies + is
#     well-formed (xmllint when available)
#   * module/patch wiring is consistent: corpus profile_tsx_ctrl ==
#     sidechan-msrs.patch stealthvm_sidechan_tsx_ctrl() for every profile int,
#     and clears_guest_cpuid matches the corpus value
#   * the KVM patches still apply to the reference source (patch -p1 -F3 -N),
#     stacked in order, against reference x86.c/cpuid.c + a stub kvm_host.h
#
# No root, no /proc, no VM. Pure bash + patch + (optional) xmllint. Safe to
# run repeatedly; uses only temp dirs it creates and removes.

# NOTE: intentionally NOT `set -e` -- assertions must keep running after a
# failure so the summary reflects every case.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LIB="${ROOT}/lib/tsx-policy.sh"
CORPUS="${ROOT}/templates/profile-corpus.sh"
PATCH_DIR="${ROOT}/patches/kvm"
REF="${ROOT}/reference/linux"

# shellcheck disable=SC1090
. "${LIB}" || { echo "FATAL: cannot source ${LIB}"; exit 2; }

pass=0; fail=0
ok()  { printf '  ok   %s\n' "$1"; pass=$((pass + 1)); }
no()  { printf '  FAIL %s\n' "$1"; fail=$((fail + 1)); }
section() { printf '\n== %s ==\n' "$1"; }

eq() { # desc expected actual
    if [[ "$2" == "$3" ]]; then ok "$1"; else no "$1 (expected=[$2] actual=[$3])"; fi
}
is_true()  { local d="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else no "$d (cmd rc=$?: $*)"; fi; }
is_false() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then no "$d (expected non-zero: $*)"; else ok "$d"; fi; }

# well_formed <xml-string> -> 0 if well-formed. Prefers xmllint; falls back to
# Python (-I isolated). Prints nothing on success.
WF_TOOL=""
if command -v xmllint >/dev/null 2>&1; then WF_TOOL="xmllint"
elif command -v python  >/dev/null 2>&1; then WF_TOOL="python"
elif command -v python3 >/dev/null 2>&1; then WF_TOOL="python3"; fi
well_formed() {
    case "$WF_TOOL" in
        xmllint) printf '%s' "$1" | xmllint --noout - ;;
        python|python3) printf '%s' "$1" | "$WF_TOOL" -I -c 'import sys,xml.dom.minidom as m; m.parseString(sys.stdin.read())' ;;
        *) return 0 ;;  # no tool: treated as skip by the caller
    esac
}
contains()     { local d="$1" h="$2" n="$3"; case "$h" in *"$n"*) ok "$d" ;; *) no "$d (missing: $n)" ;; esac; }
not_contains() { local d="$1" h="$2" n="$3"; case "$h" in *"$n"*) no "$d (unexpected: $n)" ;; *) ok "$d" ;; esac; }

# ---------------------------------------------------------------------------
section "value parsing"
eq  "hex 0x0 -> 0"        0 "$(stealthvm_tsx_ctrl_to_int 0x0)"
eq  "hex 0x3 -> 3"        3 "$(stealthvm_tsx_ctrl_to_int 0x3)"
eq  "upper 0X3 -> 3"      3 "$(stealthvm_tsx_ctrl_to_int 0X3)"
eq  "decimal 3 -> 3"      3 "$(stealthvm_tsx_ctrl_to_int 3)"
eq  "C suffix 0x3ULL -> 3" 3 "$(stealthvm_tsx_ctrl_to_int 0x3ULL)"
eq  "whitespace ' 0x1 ' -> 1" 1 "$(stealthvm_tsx_ctrl_to_int ' 0x1 ')"
is_false "garbage 'xyz' rejected"      stealthvm_tsx_ctrl_to_int xyz
is_false "empty rejected"              stealthvm_tsx_ctrl_to_int ''
is_false "bad hex '0xZ' rejected"      stealthvm_tsx_ctrl_to_int 0xZ

# ---------------------------------------------------------------------------
section "predicates: 0x0 keeps, 0x1/0x2/0x3 clear"
is_false "0x0 clears_guest_cpuid=false" stealthvm_tsx_clears_guest_cpuid 0x0
is_true  "0x1 clears_guest_cpuid=true"  stealthvm_tsx_clears_guest_cpuid 0x1
is_true  "0x2 clears_guest_cpuid=true"  stealthvm_tsx_clears_guest_cpuid 0x2
is_true  "0x3 clears_guest_cpuid=true"  stealthvm_tsx_clears_guest_cpuid 0x3
is_false "0x0 has_rtm_disable=false"    stealthvm_tsx_has_rtm_disable 0x0
is_true  "0x1 has_rtm_disable=true"     stealthvm_tsx_has_rtm_disable 0x1
is_false "0x1 has_cpuid_clear=false"    stealthvm_tsx_has_cpuid_clear 0x1
is_true  "0x2 has_cpuid_clear=true"     stealthvm_tsx_has_cpuid_clear 0x2
is_true  "0x3 has both bits"            bash -c '. "'"$LIB"'"; stealthvm_tsx_has_rtm_disable 0x3 && stealthvm_tsx_has_cpuid_clear 0x3'

section "policy strings"
eq "0x0 -> host"        host    "$(stealthvm_tsx_rtm_hle_policy 0x0)"
eq "0x3 -> disable"     disable "$(stealthvm_tsx_rtm_hle_policy 0x3)"
eq "override disable"   disable "$(stealthvm_tsx_rtm_hle_policy 0x0 disable)"
eq "override passthrough" host  "$(stealthvm_tsx_rtm_hle_policy 0x3 passthrough)"
is_false "unknown override returns error" stealthvm_tsx_rtm_hle_policy 0x3 bogus

# ---------------------------------------------------------------------------
# M8 (platform report): an unknown override OR an unparseable effective value
# must FAIL CLOSED (conservatively disable RTM/HLE), never silently fall through
# to 'host' (which keeps advertising RTM/HLE).
section "M8 fail-closed (unknown override / unparseable value)"
eq "unknown override -> disable (not host)"          disable "$(stealthvm_tsx_rtm_hle_policy 0x0 bogus 2>/dev/null)"
eq "unparseable value (empty override) -> disable"   disable "$(stealthvm_tsx_rtm_hle_policy 0xZ '' 2>/dev/null)"
eq "unparseable value (auto) -> disable"             disable "$(stealthvm_tsx_rtm_hle_policy nonsense 2>/dev/null)"
is_false "unparseable value returns non-zero"        stealthvm_tsx_rtm_hle_policy 0xZ
# Known passthrough/host overrides are a valid operator choice -> still 'host'.
eq "known passthrough override stays host"           host    "$(stealthvm_tsx_rtm_hle_policy 0x3 passthrough)"
# The XML helper must EMIT the disable lines when failing closed, not stay empty.
fragbad="$(stealthvm_tsx_cpu_feature_xml 0xZ 2>/dev/null)"
contains "unparseable value emits rtm disable"       "$fragbad" "name='rtm'"
contains "unparseable value emits hle disable"       "$fragbad" "name='hle'"
fragovr="$(stealthvm_tsx_cpu_feature_xml 0x0 '    ' bogus 2>/dev/null)"
contains "unknown override emits rtm disable"        "$fragovr" "name='rtm'"
# A parseable value with neither bit still advertises host (emits nothing).
eq "0x0 (auto) still emits no fragment"              "" "$(stealthvm_tsx_cpu_feature_xml 0x0 2>/dev/null)"

# ---------------------------------------------------------------------------
section "feature XML fragment"
frag0="$(stealthvm_tsx_cpu_feature_xml 0x0)"
frag3="$(stealthvm_tsx_cpu_feature_xml 0x3)"
eq  "0x0 emits no fragment" "" "$frag0"
contains     "0x3 disables rtm" "$frag3" "<feature policy='disable' name='rtm'/>"
contains     "0x3 disables hle" "$frag3" "<feature policy='disable' name='hle'/>"
not_contains "fragment touches nothing else" "$frag3" "invtsc"
eq "0x3 fragment is exactly two lines" 2 "$(printf '%s\n' "$frag3" | grep -c "<feature")"

# ---------------------------------------------------------------------------
section "XML model: <cpu> block preserves other features"
render_cpu() { # <tsx_val>
    local tsxfrag; tsxfrag="$(stealthvm_tsx_cpu_feature_xml "$1" "    " auto)"
    cat <<EOF
<domain type='kvm'>
  <cpu mode='host-passthrough' check='partial' migratable='off'>
    <topology sockets='1' dies='1' cores='8' threads='2'/>
    <vendor>GenuineIntel</vendor>
    <feature policy='disable' name='hypervisor'/>
    <feature policy='require' name='invtsc'/>
    <feature policy='require' name='x2apic'/>
    <feature policy='require' name='arat'/>
${tsxfrag}
  </cpu>
</domain>
EOF
}
cpu0="$(render_cpu 0x0)"
cpu3="$(render_cpu 0x3)"
# 0x3 (SKX/CLX/ICX): rtm/hle disabled, every other feature intact.
contains     "skx/icx cpu hides rtm"      "$cpu3" "name='rtm'"
contains     "skx/icx cpu hides hle"      "$cpu3" "name='hle'"
contains     "skx/icx keeps invtsc"       "$cpu3" "name='invtsc'"
contains     "skx/icx keeps x2apic"       "$cpu3" "name='x2apic'"
contains     "skx/icx keeps arat"         "$cpu3" "name='arat'"
contains     "skx/icx keeps hypervisor disable" "$cpu3" "name='hypervisor'"
# 0x0 (off/adl/spr): no rtm/hle lines, others intact.
not_contains "adl/spr cpu advertises rtm (no disable line)" "$cpu0" "name='rtm'"
not_contains "adl/spr cpu advertises hle (no disable line)" "$cpu0" "name='hle'"
contains     "adl/spr keeps invtsc"       "$cpu0" "name='invtsc'"
contains     "adl/spr keeps arat"         "$cpu0" "name='arat'"
if [[ -n "$WF_TOOL" ]]; then
    is_true  "0x3 cpu block well-formed ($WF_TOOL)" well_formed "$cpu3"
    is_true  "0x0 cpu block well-formed ($WF_TOOL)" well_formed "$cpu0"
else
    printf '  skip no xmllint/python for well-formedness check\n'
fi

# ---------------------------------------------------------------------------
section "host TSX-disable detection (synthetic fixtures)"
hsdir="$(mktemp -d)"
printf 'Mitigation: TSX disabled\n'                > "${hsdir}/taa_disabled"
printf 'Mitigation: Clear CPU buffers; SMT vulnerable\n' > "${hsdir}/taa_active"
printf 'flags : fpu vme rtm hle avx2\n'            > "${hsdir}/cpuinfo_rtm"
printf 'flags : fpu vme avx2\n'                    > "${hsdir}/cpuinfo_nortm"
# rdmsr is authoritative: bit0 set => disabled, clear => active.
eq "rdmsr 0x122=3 -> disabled" disabled \
   "$(_STEALTHVM_TSX_RDMSR_CMD='printf 3' stealthvm_tsx_host_state)"
eq "rdmsr 0x122=0 -> active" active \
   "$(_STEALTHVM_TSX_RDMSR_CMD='printf 0' _STEALTHVM_TSX_TAA_PATH=/nope _STEALTHVM_TSX_CPUINFO_PATH=/nope stealthvm_tsx_host_state)"
# sysfs TAA (rdmsr disabled via empty cmd).
eq "taa 'TSX disabled' -> disabled" disabled \
   "$(_STEALTHVM_TSX_RDMSR_CMD= _STEALTHVM_TSX_TAA_PATH="${hsdir}/taa_disabled" stealthvm_tsx_host_state)"
eq "taa 'Clear CPU buffers' -> active" active \
   "$(_STEALTHVM_TSX_RDMSR_CMD= _STEALTHVM_TSX_TAA_PATH="${hsdir}/taa_active" stealthvm_tsx_host_state)"
# cpuinfo rtm flag fallback (no rdmsr, no TAA).
eq "cpuinfo has rtm -> active" active \
   "$(_STEALTHVM_TSX_RDMSR_CMD= _STEALTHVM_TSX_TAA_PATH=/nope _STEALTHVM_TSX_DEBUGFS_PATH=/nope _STEALTHVM_TSX_CPUINFO_PATH="${hsdir}/cpuinfo_rtm" stealthvm_tsx_host_state)"
eq "no signals -> unknown" unknown \
   "$(_STEALTHVM_TSX_RDMSR_CMD= _STEALTHVM_TSX_TAA_PATH=/nope _STEALTHVM_TSX_DEBUGFS_PATH=/nope _STEALTHVM_TSX_CPUINFO_PATH="${hsdir}/cpuinfo_nortm" stealthvm_tsx_host_state)"
# preflight return codes keyed off host state (0x3 requests a clear).
( _STEALTHVM_TSX_RDMSR_CMD='printf 3'; stealthvm_tsx_preflight 0x3 >/dev/null 2>&1 ); eq "preflight 0x3 + host disabled -> rc 0" 0 "$?"
( _STEALTHVM_TSX_RDMSR_CMD='printf 0' _STEALTHVM_TSX_TAA_PATH=/nope _STEALTHVM_TSX_CPUINFO_PATH=/nope; stealthvm_tsx_preflight 0x3 >/dev/null 2>&1 ); eq "preflight 0x3 + host active -> rc 10" 10 "$?"
( _STEALTHVM_TSX_RDMSR_CMD= _STEALTHVM_TSX_TAA_PATH=/nope _STEALTHVM_TSX_DEBUGFS_PATH=/nope _STEALTHVM_TSX_CPUINFO_PATH="${hsdir}/cpuinfo_nortm"; stealthvm_tsx_preflight 0x3 >/dev/null 2>&1 ); eq "preflight 0x3 + host unknown -> rc 11" 11 "$?"
( stealthvm_tsx_preflight 0x0 >/dev/null 2>&1 ); eq "preflight 0x0 -> rc 0 (no dependency)" 0 "$?"
rm -rf "$hsdir"

# ---------------------------------------------------------------------------
section "corpus <-> sidechan-msrs.patch wiring (per profile)"
# Expected effective TSX_CTRL per profile int, independently from the corpus.
declare -A EXPECT_INT=( [0]=0 [1]=0 [2]=3 [3]=3 [4]=0 )
# Parse stealthvm_sidechan_tsx_ctrl() in the patch: pair each "case N:" with the
# following "return 0xV".
declare -A PATCH_INT=()
patch_fn="$(awk '
    /static u64 stealthvm_sidechan_tsx_ctrl/ {f=1}
    f && /case[ \t]+[0-9]+:/     {match($0,/case[ \t]+([0-9]+)/,m); c=m[1]}
    f && /default:/              {c="d"}
    f && /return[ \t]+0x[0-9a-fA-F]+/ {
        match($0,/0x[0-9a-fA-F]+/,v); print c" "v[0]
    }
    f && /^\+}/ {f=0}
' "${PATCH_DIR}/sidechan-msrs.patch")"
while read -r k v; do
    [[ -n "$k" ]] || continue
    PATCH_INT[$k]="$(stealthvm_tsx_ctrl_to_int "$v")"
done <<< "$patch_fn"
for i in 1 2 3 4; do
    eq "patch case $i returns expected int" "${EXPECT_INT[$i]}" "${PATCH_INT[$i]:-MISSING}"
done
eq "patch default returns 0" 0 "${PATCH_INT[d]:-MISSING}"

# For each canonical profile: corpus value == patch value for its int, and the
# guest-CPUID decision matches whether the value is non-zero.
for prof in off adl-p rpl-s skx-sp clx-sp icx-sp spr-sp; do
    cint="$(bash "${CORPUS}" name-to-int "$prof" 2>/dev/null)"
    ctsx="$(bash "${CORPUS}" env "$prof" 2>/dev/null | sed -n 's/^STEALTHVM_PROFILE_TSX_CTRL=//p')"
    cnum="$(stealthvm_tsx_ctrl_to_int "$ctsx")"
    eq "corpus $prof (int=$cint) == patch int map" "${EXPECT_INT[$cint]}" "$cnum"
    if [[ "$cnum" == "0" ]]; then
        is_false "corpus $prof keeps CPUID (TSX_CTRL=$ctsx)"  stealthvm_tsx_clears_guest_cpuid "$ctsx"
    else
        is_true  "corpus $prof clears CPUID (TSX_CTRL=$ctsx)" stealthvm_tsx_clears_guest_cpuid "$ctsx"
    fi
done

# ---------------------------------------------------------------------------
section "module/config static wiring"
contains "common.sh sources tsx-policy.sh" "$(cat "${ROOT}/lib/common.sh")" "tsx-policy.sh"
contains "module 06 uses the resolver" "$(cat "${ROOT}/modules/06-xml-generate.sh")" "stealthvm_tsx_cpu_feature_xml"
contains "module 06 injects the fragment" "$(cat "${ROOT}/modules/06-xml-generate.sh")" '${tsx_feature_frag}'
contains "module 28 resolves tsx" "$(cat "${ROOT}/modules/28-sidechan-msrs.sh")" "sc_resolve_tsx"
contains "module 29 checks tsx coherence" "$(cat "${ROOT}/modules/29-profile-coherence.sh")" "co_check_tsx_coherence"
contains "conf.example derives reset value (empty default)" "$(cat "${ROOT}/stealthvm.conf.example")" 'STEALTHVM_TSX_CTRL_RESET_VALUE=""'
contains "conf.example documents GUEST_TSX_CPUID knob" "$(cat "${ROOT}/stealthvm.conf.example")" 'STEALTHVM_GUEST_TSX_CPUID="auto"'

# ---------------------------------------------------------------------------
section "KVM patches apply to reference (patch -p1 -F3 -N, stacked)"
if ! command -v patch >/dev/null 2>&1; then
    printf '  skip patch(1) not installed\n'
elif [[ ! -f "${REF}/arch/x86/kvm/x86.c" ]]; then
    printf '  skip reference tree missing\n'
else
    tdir="$(mktemp -d)"
    mkdir -p "${tdir}/arch/x86/kvm" "${tdir}/arch/x86/include/asm"
    cp "${REF}/arch/x86/kvm/x86.c"   "${tdir}/arch/x86/kvm/x86.c"
    cp "${REF}/arch/x86/kvm/cpuid.c" "${tdir}/arch/x86/kvm/cpuid.c"
    # Minimal kvm_host.h stub with the exact anchors the struct hunks expect
    # (reference subset ships no kvm_host.h; this lets the include hunks apply
    # with fuzz so the full stack -- struct fields + x86.c -- is verified).
    cat > "${tdir}/arch/x86/include/asm/kvm_host.h" <<'STUB'
struct kvm_vcpu_arch {
	u64 msr_kvm_poll_control;

	/* set at EPT violation at this point */
	unsigned long exit_qualification;
};
STUB
    ( cd "${tdir}"
      rc_all=0
      for p in sidechan-msrs tsx-ctrl-write-shadow mcu-opt-ctrl-shadow; do
          out="$(patch -p1 -F3 -N -r - < "${PATCH_DIR}/${p}.patch" 2>&1)"
          prc=$?
          if (( prc == 0 )); then
              printf '  ok   %s applies (rc=0)\n' "$p"
          else
              printf '  FAIL %s rc=%s\n%s\n' "$p" "$prc" "$(printf '%s\n' "$out" | sed 's/^/        /')"
              rc_all=1
          fi
      done
      # Verify the substance actually landed in the files.
      g() { grep -q "$1" "$2"; }
      if g "stealthvm_sidechan_tsx_ctrl" "arch/x86/kvm/x86.c"; then printf '  ok   x86.c has sidechan tsx_ctrl\n'; else printf '  FAIL x86.c missing sidechan tsx_ctrl\n'; rc_all=1; fi
      if g "stealthvm_tsx_ctrl_shadow" "arch/x86/include/asm/kvm_host.h"; then printf '  ok   kvm_host.h has tsx_ctrl shadow field\n'; else printf '  FAIL kvm_host.h missing shadow field\n'; rc_all=1; fi
      if g "stealthvm_mcu_opt_ctrl_last_written" "arch/x86/kvm/x86.c"; then printf '  ok   x86.c has mcu shadow\n'; else printf '  FAIL x86.c missing mcu shadow\n'; rc_all=1; fi
      exit "$rc_all"
    )
    if (( $? == 0 )); then ok "all three patches apply + content verified"; else no "patch stack apply/verify"; fi
    rm -rf "${tdir}"
fi

# ---------------------------------------------------------------------------
printf '\n== summary: %d passed, %d failed ==\n' "$pass" "$fail"
(( fail == 0 ))
