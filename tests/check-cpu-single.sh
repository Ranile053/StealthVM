#!/usr/bin/env bash
# tests/check-cpu-single.sh -- CPU command-line consistency regression gate.
#
# Guards regression CPU-DUAL-001 repaired in modules/06-xml-generate.sh.
#
# Root cause (verified against reference/ public sources):
#   * QEMU stores -cpu in a SINGLE scalar (static const char *cpu_option;
#     vl.c:166), overwritten on every -cpu (vl.c:2937); only the LAST one is
#     passed to parse_cpu_option() (vl.c:3834-3835) -> multiple -cpu is
#     last-wins, NOT a merge.
#   * libvirt emits its own -cpu early in qemuBuildCpuCommandLine()
#     (qemu_command.c:10947) and appends <qemu:commandline> args much later
#     (qemu_command.c:11106-11116) -> a raw second '-cpu' is always last and
#     silently discards libvirt's CPU policy (kvm=off / hv-* / -hypervisor...).
#
# Fix contract enforced here:
#   (a) The module must NOT emit a second raw '-cpu' qemu:arg
#       (neither in the source template, nor in any rendered branch).
#   (b) The CPU policy that must survive (now owned solely by the libvirt
#       <cpu>/<features>/<clock> block, i.e. the single -cpu libvirt builds)
#       is present: kvm=off (<kvm><hidden>), -hypervisor, kvmclock=off,
#       tsc-frequency, host-cache-info=on (<cache passthrough>), hyperv.
#   (c) (a)+(b) hold across the in-template branches (NVMe disk on/off,
#       TPM swtpm/passthrough) -- the CPU region is branch-independent and is
#       proven so by actually rendering the heredoc under each combination.
#   (d) HV_POLICY selects between the full <hyperv> feature group plus active
#       hypervclock timer ("features", default) and omitting both ("hidden").
#       Invalid values fail closed before emitting XML.
#   (e) The raw-only CPU properties removed with the second -cpu are restored
#       on the same CPU object through QEMU -global: kvm-pv-enforce-cpuid=on,
#       enforce=on, and model-id=<CPUID_BRAND>.
#
# This gate is pure-static + a self-contained render (bash/awk only); it never
# self-skips: it either verifies the tree or fails loudly. It does NOT and
# cannot launch libvirt/QEMU, so "exactly one -cpu in the final argv" is
# verified only at the XML layer (no raw -cpu + policy intact); the runtime
# assembly is out of scope for a static gate (see CPU_CONFIG_REPORT.md).
#
# Exit codes:  0 clean | 1 violation | 2 setup error

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
cd "$REPO_ROOT"

MOD="modules/06-xml-generate.sh"

info() { printf 'info: %s\n' "$*"; }
ok()   { printf 'ok  : %s\n' "$*"; }
err()  { printf 'FAIL: %s\n' "$*" >&2; }

command -v awk  >/dev/null 2>&1 || { err "awk not available"; exit 2; }
[[ -f "$MOD" ]]                 || { err "module not found: $MOD"; exit 2; }

violations=0
fail() { err "$1"; violations=$(( violations + 1 )); }

# ── helpers ────────────────────────────────────────────────────────────────
# count matches of an ERE in a file (0 on no match, never errors)
count_re() { grep -cE "$2" "$1" 2>/dev/null || true; }
# require ERE present (>=1) in file $1
need() {
    local f="$1" re="$2" label="$3" n
    n="$(count_re "$f" "$re")"; n="${n//[^0-9]/}"; n="${n:-0}"
    if (( n >= 1 )); then ok "$label present ($n)"; else fail "$label MISSING ($f)"; fi
}
# require ERE absent (==0) in file $1
forbid() {
    local f="$1" re="$2" label="$3" n
    n="$(count_re "$f" "$re")"; n="${n//[^0-9]/}"; n="${n:-0}"
    if (( n == 0 )); then ok "$label absent"; else fail "$label present x$n (must be 0) in $f"; fi
}

# Exact-once check (e.g. a single <cpu> element)
need_exactly() {
    local f="$1" re="$2" want="$3" label="$4" n
    n="$(count_re "$f" "$re")"; n="${n//[^0-9]/}"; n="${n:-0}"
    if (( n == want )); then ok "$label == $want"; else fail "$label == $n (want $want) in $f"; fi
}

# ERE that matches a raw CPU qemu:arg in template OR rendered XML.
RAW_CPU_RE="<qemu:arg[[:space:]][^>]*value='-cpu'"

echo "── (1) static source checks on $MOD ───────────────────────────────"
# (a) no second raw -cpu qemu:arg
forbid "$MOD" "$RAW_CPU_RE" "A[no-raw-cpu-arg] raw '-cpu' qemu:arg"
# HV_POLICY contract and fail-closed helper.
need "$MOD" "^[[:space:]]*resolve_hv_policy\\(\\) \\{" "A[hv-policy resolver]"
need "$MOD" "features \\| hidden" "A[hv-policy accepted values]"
need "$MOD" "HV_POLICY 값입니다" "A[hv-policy error diagnostic]"
# R23 CPUID-TSC: the shipped QA profile selects hidden so the RDTSC/VMEXIT
# compensation is effective (no live Hyper-V reference-TSC page) and the HV
# signature leaf is not exposed. The module's resolve_hv_policy still falls back
# to features when HV_POLICY is unset (legacy), which the render checks below
# exercise; the SHIPPED conf default must be hidden.
if grep -qF 'HV_POLICY="${HV_POLICY:-hidden}"' stealthvm.conf.example; then
    ok "A[conf hv-policy default] HV_POLICY=\${HV_POLICY:-hidden} (R23 QA default)"
else
    fail "A[conf hv-policy default] shipped conf must default HV_POLICY to hidden (R23)"
fi
# exactly one <cpu> element drives libvirt's single -cpu.
# NOTE: patterns are anchored to the start-of-element ("^[[:space:]]*<...") so
# they match the ACTUAL XML element only, NOT the documentation comment that
# also names these constructs -- otherwise deleting an element but keeping the
# comment could pass the gate.
need_exactly "$MOD" "^[[:space:]]*<cpu mode='host-passthrough'" 1 "one <cpu> element"
# (b) surviving policy (single source of truth = libvirt <cpu>/<features>/<clock>)
need "$MOD" "^[[:space:]]*<kvm>"                                        "B[kvm block]"
need "$MOD" "^[[:space:]]*<hidden state='on'/>"                         "B[kvm=off via <hidden>]"
need "$MOD" "^[[:space:]]*<feature policy='disable' name='hypervisor'/>" "B[-hypervisor]"
need "$MOD" "^[[:space:]]*<timer name='kvmclock' present='no'/>"        "B[kvmclock=off]"
need "$MOD" "^[[:space:]]*<timer name='tsc'[^>]*frequency="            "B[tsc-frequency]"
need "$MOD" "^[[:space:]]*<cache mode='passthrough'/>"                  "B[host-cache-info=on]"
need "$MOD" "^[[:space:]]*<hyperv mode='custom'>"                       "B[hyperv custom]"
need "$MOD" "^[[:space:]]*<vendor_id state='on'"                         "B[hv-vendor-id]"
# guard against the false belief that caused the bug ever returning verbatim
forbid "$MOD" "merge_lists=true 이므로 추가 -cpu" "A[stale merge_lists claim]"
# (e) properties that used to live only in the discarded raw -cpu string.
for prop in \
    "<qemu:arg value='host-x86_64-cpu.kvm-pv-enforce-cpuid=on'/>" \
    "<qemu:arg value='host-x86_64-cpu.enforce=on'/>" \
    "<qemu:arg value='host-x86_64-cpu.model-id=\$(xml_escape \"\${CPUID_BRAND:-Intel(R) Core(TM) i7-11800H @ 2.30GHz}\")'/>"
do
    if grep -qF -- "$prop" "$MOD"; then
        ok "E[cpu-global-property] $prop"
    else
        fail "E[cpu-global-property] missing: $prop"
    fi
done

echo ""
echo "── (2) render the XMLEOF heredoc & re-check across branches ────────"

# Build a standalone renderer around the module's XMLEOF heredoc. The body is
# emitted verbatim inside an unquoted  cat <<XMLEOF  so ${..}/$(..) expand.
RENDER="$(mktemp "${TMPDIR:-/tmp}/cpu-render.XXXXXX.sh")"
trap 'rm -f "$RENDER"' EXIT

{
    printf '%s\n' '#!/usr/bin/env bash'
    printf '%s\n' 'set +u'
    printf '%s\n' 'xml_escape() {'
    awk '
        $0 ~ /^xml_escape\(\) \{/ { grab=1; next }
        grab && $0 == "}" { exit }
        grab { print }
    ' "$MOD"
    printf '%s\n' '}'
    # Minimal environment so the CPU region renders with realistic values.
    printf '%s\n' 'VM_NAME=testvm'
    printf '%s\n' 'vm_uuid=00000000-0000-0000-0000-000000000000'
    printf '%s\n' 'ovmf_code=/usr/share/OVMF/OVMF_CODE.fd'
    printf '%s\n' 'nvram_xml="<nvram>/var/lib/libvirt/qemu/nvram/testvm_VARS.fd</nvram>"'
    printf '%s\n' 'cpupin_xml=""; devices_xml=""; smbios_extra=""; vendor_feature_frag=""'
    printf '%s\n' 'hp_num=1; hp_unit=GiB; HOST_TSC_HZ=2304000000'
    printf '%s\n' 'STEALTHVM_IOMMU_MODEL=""'
    # Extract the real policy resolver from the module; invalid values must
    # fail before the template writes anything.
    printf '%s\n' 'resolve_hv_policy() {'
    awk '
        $0 ~ /^resolve_hv_policy\(\) \{/ { grab=1; next }
        grab && $0 == "}" { exit }
        grab { print }
    ' "$MOD"
    printf '%s\n' '}'
    printf '%s\n' 'hv_policy="$(resolve_hv_policy)" || exit 1'
    printf '%s\n' 'hypervclock_present=yes'
    printf '%s\n' '[[ "$hv_policy" == hidden ]] && hypervclock_present=no'
    # Extract the heredoc body: everything strictly between the line that opens
    # "cat <<XMLEOF" and the first line that is exactly "XMLEOF".
    printf '%s\n' 'cat <<XMLEOF'
    awk '
        $0 ~ /cat <<XMLEOF/ { grab=1; next }
        grab && $0 == "XMLEOF" { exit }
        grab { print }
    ' "$MOD"
    printf '%s\n' 'XMLEOF'
} > "$RENDER"

bodylines="$(awk 'f && $0=="XMLEOF"{exit} f{c++} /cat <<XMLEOF/{f=1} END{print c+0}' "$MOD")"
if [[ "${bodylines:-0}" -lt 50 ]]; then
    fail "heredoc extraction looked wrong (only ${bodylines:-0} body lines)"
fi
info "extracted heredoc body: ${bodylines} lines"

render_one() {
    # $1=label  $2=NVME_PCI  $3=TPM_TYPE
    local label="$1" xml
    if ! xml="$(NVME_PCI="$2" TPM_TYPE="$3" bash "$RENDER" 2>/dev/null)"; then
        fail "render failed for branch: $label"
        return
    fi
    # sanity: this really is the domain XML
    if ! grep -q "<domain" <<<"$xml"; then
        fail "render produced no <domain> for branch: $label"
        return
    fi
    local tmp; tmp="$(mktemp "${TMPDIR:-/tmp}/cpu-xml.XXXXXX")"
    printf '%s' "$xml" > "$tmp"

    local nraw; nraw="$(count_re "$tmp" "$RAW_CPU_RE")"; nraw="${nraw//[^0-9]/}"; nraw="${nraw:-0}"
    if (( nraw == 0 )); then ok "[$label] (a) no raw '-cpu' arg in rendered XML"
    else fail "[$label] rendered XML has $nraw raw '-cpu' arg(s)"; fi

    # Anchored to start-of-element so the documentation comment (which the
    # heredoc also emits into the XML) cannot by itself satisfy the check.
    local p miss=0
    for p in \
        "^[[:space:]]*<hidden state='on'/>" \
        "^[[:space:]]*<feature policy='disable' name='hypervisor'/>" \
        "^[[:space:]]*<timer name='kvmclock' present='no'/>" \
        "^[[:space:]]*<timer name='tsc'[^>]*frequency=" \
        "^[[:space:]]*<cache mode='passthrough'/>" \
        "^[[:space:]]*<hyperv mode='custom'>"
    do
        local n; n="$(count_re "$tmp" "$p")"; n="${n//[^0-9]/}"; n="${n:-0}"
        (( n >= 1 )) || { fail "[$label] (b) policy missing in rendered XML: $p"; miss=1; }
    done
    (( miss == 0 )) && ok "[$label] (b) CPU policy preserved in single-source block"
    rm -f "$tmp"
}

# (c) every relevant in-template branch combination
render_one "nvme=off,tpm=swtpm"      ""            "swtpm"
render_one "nvme=on ,tpm=swtpm"      "0000:01:00.0" "swtpm"
render_one "nvme=off,tpm=passthru"   ""            "passthrough"
render_one "nvme=on ,tpm=passthru"   "0000:01:00.0" "passthrough"

echo ""
echo "── (3) HV_POLICY modes: features/default vs hidden, fail-closed ──────"

ERROR_LOG="$(mktemp "${TMPDIR:-/tmp}/hv-policy-err.XXXXXX")"
trap 'rm -f "$RENDER" "$ERROR_LOG"' EXIT

render_policy() {
    # $1=policy value, $2=output file; returns renderer exit code
    HV_POLICY="$1" NVME_PCI="" TPM_TYPE="swtpm" bash "$RENDER" >"$2" 2>"$ERROR_LOG"
}

DEFAULT_XML="$(mktemp "${TMPDIR:-/tmp}/hv-default.XXXXXX")"
EMPTY_XML="$(mktemp "${TMPDIR:-/tmp}/hv-empty.XXXXXX")"
FEATURES_XML="$(mktemp "${TMPDIR:-/tmp}/hv-features.XXXXXX")"
HIDDEN_XML="$(mktemp "${TMPDIR:-/tmp}/hv-hidden.XXXXXX")"
trap 'rm -f "$RENDER" "$ERROR_LOG" "$DEFAULT_XML" "$EMPTY_XML" "$FEATURES_XML" "$HIDDEN_XML"' EXIT

env -u HV_POLICY NVME_PCI="" TPM_TYPE="swtpm" bash "$RENDER" >"$DEFAULT_XML" 2>"$ERROR_LOG" \
    || fail "default (HV_POLICY unset) render failed"
render_policy "" "$EMPTY_XML" || fail "HV_POLICY empty render failed"
render_policy "features" "$FEATURES_XML" || fail "HV_POLICY=features render failed"
render_policy "hidden" "$HIDDEN_XML" || fail "HV_POLICY=hidden render failed"

if cmp -s "$DEFAULT_XML" "$EMPTY_XML" && cmp -s "$DEFAULT_XML" "$FEATURES_XML"; then
    ok "unset, empty, and explicit features produce identical XML"
else
    fail "default/empty/features outputs differ"
fi

if grep -qE "^[[:space:]]*<hyperv([[:space:]>])" "$DEFAULT_XML" \
   && grep -qF "<timer name='hypervclock' present='yes'/>" "$DEFAULT_XML"; then
    ok "default includes the <hyperv> group and active hypervclock timer"
else
    fail "default missing <hyperv> group or active hypervclock timer"
fi

if grep -qE "^[[:space:]]*<hyperv([[:space:]>])|^[[:space:]]*</hyperv>" "$HIDDEN_XML" \
   || grep -qF 'HV_' "$HIDDEN_XML" \
   || grep -qF "<timer name='hypervclock' present='yes'/>" "$HIDDEN_XML"; then
    fail "hidden output still contains Hyper-V block/HV_*/active hypervclock"
else
    ok "hidden omits <hyperv>, HV_* output, and active hypervclock"
fi

local_base_re='<cpu mode='"'"'host-passthrough'"'"' check='"'"'partial'"'"' migratable='"'"'off'"'"'>|<feature policy='"'"'disable'"'"' name='"'"'hypervisor'"'"'/>|<hidden state='"'"'on'"'"'/>|<cache mode='"'"'passthrough'"'"'/>'
if grep -qE "$local_base_re" "$HIDDEN_XML" \
   && grep -qF "<timer name='kvmclock' present='no'/>" "$HIDDEN_XML" \
   && grep -qF "<timer name='hypervclock' present='no'/>" "$HIDDEN_XML" \
   && grep -qE "^[[:space:]]*<timer name='tsc'[^>]*frequency=" "$HIDDEN_XML"; then
    ok "hidden preserves base CPU/hypervisor/kvmclock/TSC policy and disables hypervclock"
else
    fail "hidden lost a base policy element"
fi

# The only intended difference: the whole <hyperv>...</hyperv> block disappears
# and hypervclock present flips yes -> no. Everything else must match bytes.
awk '
    /^[[:space:]]*<hyperv mode='"'"'custom'"'"'>[[:space:]]*$/ { skip=1; next }
    skip && /^[[:space:]]*<\/hyperv>[[:space:]]*$/ { skip=0; next }
    !skip { print }
' "$FEATURES_XML" | sed "s/<timer name='hypervclock' present='yes'\\/>/<timer name='hypervclock' present='no'\\/>/" | sed '/^[[:space:]]*$/d' >"$ERROR_LOG.features-minus"
sed '/^[[:space:]]*$/d' "$HIDDEN_XML" >"$ERROR_LOG.hidden-normalized"
if cmp -s "$ERROR_LOG.features-minus" "$ERROR_LOG.hidden-normalized"; then
    ok "hidden differs from features only by omitted <hyperv> block and timer state (ignoring blank lines)"
else
    fail "hidden changed unrelated output (- features-minus-block, + hidden)"
    diff -u "$ERROR_LOG.features-minus" "$ERROR_LOG.hidden-normalized" | head -40 >&2 || true
fi
rm -f "$ERROR_LOG.features-minus" "$ERROR_LOG.hidden-normalized"

if invalid_out="$(HV_POLICY="not-a-policy" NVME_PCI="" TPM_TYPE="swtpm" bash "$RENDER" 2>"$ERROR_LOG")"; then
    fail "invalid HV_POLICY exited zero"
else
    invalid_rc=$?
    if [[ -n "$invalid_out" ]]; then
        fail "invalid HV_POLICY emitted partial XML"
    elif [[ "$invalid_rc" -eq 1 ]] && grep -qF "지원하지 않는 HV_POLICY" "$ERROR_LOG"; then
        ok "invalid HV_POLICY fails closed (exit 1, no XML, diagnostic)"
    else
        fail "invalid HV_POLICY error contract mismatch (rc=$invalid_rc)"
    fi
fi

echo ""
echo "── (4) -global CPU properties restored on the single CPU object ──────"

cat >"$ERROR_LOG.cmdline-expected" <<'EXPECTED'
  <qemu:commandline>
    <qemu:arg value='-nodefaults'/>
    <qemu:arg value='-global'/>
    <qemu:arg value='host-x86_64-cpu.kvm-pv-enforce-cpuid=on'/>
    <qemu:arg value='-global'/>
    <qemu:arg value='host-x86_64-cpu.enforce=on'/>
    <qemu:arg value='-global'/>
    <qemu:arg value='host-x86_64-cpu.model-id=Intel(R) Core(TM) i7-11800H @ 2.30GHz'/>
    <qemu:arg value='-overcommit'/>
    <qemu:arg value='cpu-pm=on'/>
    <qemu:arg value='-global'/>
    <qemu:arg value='kvm.halt-poll-ns=200000'/>
    <qemu:arg value='-rtc'/>
    <qemu:arg value='base=localtime,clock=host,driftfix=slew'/>
    <qemu:arg value='-no-hpet'/>
    <qemu:arg value='-global'/>
    <qemu:arg value='kvm-pit.lost_tick_policy=delay'/>
  </qemu:commandline>
EXPECTED

check_cmdline() {
    local label="$1" file="$2" actual
    actual="$ERROR_LOG.cmdline-$label"
    sed -n '/<qemu:commandline>/,/<\/qemu:commandline>/p' "$file" |
        awk '
            /^[[:space:]]*<!--/ { in_comment=1 }
            in_comment { if ($0 ~ /-->/) in_comment=0; next }
            /^[[:space:]]*$/ { next }
            { print }
        ' >"$actual"
    if cmp -s "$ERROR_LOG.cmdline-expected" "$actual"; then
        ok "[$label] commandline preserves exact order; 3 -global CPU properties applied once"
    else
        fail "[$label] commandline differs from expected (- expected, + actual)"
        diff -u "$ERROR_LOG.cmdline-expected" "$actual" | head -50 >&2 || true
    fi
    rm -f "$actual"
}

check_cmdline "default" "$DEFAULT_XML"
check_cmdline "features" "$FEATURES_XML"
check_cmdline "hidden" "$HIDDEN_XML"

# A brand containing XML metacharacters and a comma must survive XML escaping
# as one complete attribute value. The short -global form treats everything
# after its first '=' as the value, so that comma remains in model-id.
CUSTOM_BRAND="QA & Test 'Brand', Rev <A> @ 3GHz"
if HV_POLICY=hidden CPUID_BRAND="$CUSTOM_BRAND" NVME_PCI="" TPM_TYPE="swtpm" \
        bash "$RENDER" >"$ERROR_LOG.custom" 2>"$ERROR_LOG"; then
    if grep -qF "<qemu:arg value='host-x86_64-cpu.model-id=QA &amp; Test &apos;Brand&apos;, Rev &lt;A&gt; @ 3GHz'/>" "$ERROR_LOG.custom"; then
        ok "custom model-id is XML-escaped as one -global value (ampersand, quotes, angle brackets, comma)"
    else
        fail "custom model-id escaping/one-value form mismatch"
    fi
else
    fail "custom CPUID_BRAND render failed"
fi
rm -f "$ERROR_LOG.custom" "$ERROR_LOG.cmdline-expected"

echo ""
if (( violations == 0 )); then
    ok "cpu-single gate: single -cpu invariant + policy preservation hold (static + rendered)"
    exit 0
fi
err "cpu-single gate: ${violations} violation(s)"
exit 1
