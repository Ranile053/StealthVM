#!/usr/bin/env bash
# tests/check-apic-topology-model.sh -- R23 guest APIC-ID topology model gate.
#
# Verifies the SKU-registry-driven topology model wired across:
#   lib/sku-topology.sh        (single source of truth: SKU -> cores/threads/
#                               hybrid/cpuid_1f)
#   modules/11-cpuid-hardening.sh  validate_topology / validate_cpuid_1f /
#                               _require_pos_int (preflight)
#   modules/06-xml-generate.sh XMLEOF heredoc + cpuid_1f_cmdline injection
#
# Pure-static + self-contained render (bash/awk/grep, optional python3 for an
# ElementTree cross-check). It NEVER self-skips: every requirement is verified
# with bash/awk/grep; python is an ADDITIONAL cross-check when present. root /
# libvirt / qemu are not required and never invoked.
#
# Exit codes: 0 clean | 1 violation | 2 setup error

set -u

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd -P)"
MOD11="$REPO_ROOT/modules/11-cpuid-hardening.sh"
MOD06="$REPO_ROOT/modules/06-xml-generate.sh"
LIB="$REPO_ROOT/lib/sku-topology.sh"
DIE_RC=97

passed=0
failed=0
pass() { printf 'ok  : %s\n' "$1"; passed=$((passed + 1)); }
fail() { printf 'FAIL: %s\n' "$1" >&2; failed=$((failed + 1)); }

for f in "$MOD11" "$MOD06" "$LIB"; do
    [[ -f "$f" ]] || { fail "missing input: $f"; exit 2; }
done
command -v awk >/dev/null 2>&1 || { fail "awk unavailable"; exit 2; }

tmp="$(mktemp -d "${TMPDIR:-/tmp}/apic-topo.XXXXXX")" || exit 2
trap 'rm -rf -- "$tmp"' EXIT

FUNCS="$tmp/functions.sh"

# ── extract the preflight functions from module 11 (same awk shape as
#    tests/check-hv-policy-preflight.sh). If this list/shape drifts, update here.
extract_fn() {
    awk -v fn="$1" '
        $0 ~ "^" fn "\\(\\) \\{" { grab=1 }
        grab { print }
        grab && $0 == "}" { grab=0 }
    ' "$MOD11"
}
{
    extract_fn _require_pos_int
    extract_fn validate_topology
    extract_fn validate_cpuid_1f
} > "$FUNCS"

if ! grep -q '^_require_pos_int()'   "$FUNCS" \
   || ! grep -q '^validate_topology()' "$FUNCS" \
   || ! grep -q '^validate_cpuid_1f()' "$FUNCS" \
   || ! bash -n "$FUNCS"; then
    fail "could not extract/syntax-check module 11 topology functions"
    exit 2
fi

# ── run one extracted preflight fn in an isolated subshell with stubs ─────────
run_val() {
    local fn="$1"; shift
    OUT="$(
        exec 2>&1
        unset VM_SOCKETS VM_CORES VM_THREADS VM_VCPUS
        unset CPUID_BRAND CPUID_VENDOR CPUID_STRICT CPUID_1F_MODE
        for assignment in "$@"; do export "$assignment"; done
        log_info() { :; }
        log_ok()   { echo "[OK] $*"; }
        log_warn() { echo "[WARN] $*"; }
        log_step() { :; }
        die()      { echo "[DIE] $*" >&2; exit "$DIE_RC"; }
        # shellcheck disable=SC1090
        source "$LIB"
        # shellcheck disable=SC1090
        source "$FUNCS"
        "$fn"
    )"
    RC=$?
}

expect_rc() {
    local label="$1" want="$2"
    if [[ "$RC" -eq "$want" ]]; then pass "$label (rc=$RC)"
    else fail "$label (rc=$RC, want $want)"; printf '  out: %s\n' "$OUT" >&2; fi
}
expect_rc_contains() {
    local label="$1" want="$2" needle="$3"
    if [[ "$RC" -eq "$want" && "$OUT" == *"$needle"* ]]; then pass "$label"
    else fail "$label (rc=$RC want $want; needle=[$needle])"; printf '  out: %s\n' "$OUT" >&2; fi
}
expect_lacks() {
    local label="$1" needle="$2"
    if [[ "$OUT" != *"$needle"* ]]; then pass "$label"
    else fail "$label: unexpected [$needle]"; fi
}

echo "── (1) symmetric SKUs: valid topologies pass (rc 0) ─────────────────"
run_val validate_topology CPUID_BRAND="Intel(R) Core(TM) i7-11800H @ 2.30GHz" VM_SOCKETS=1 VM_CORES=8 VM_THREADS=2 VM_VCPUS=16
expect_rc_contains "i7-11800H 1x8x2=16 ok" 0 "[OK] 토폴로지 일관"
run_val validate_topology CPUID_BRAND="Intel(R) Core(TM) i5-10400 @ 2.90GHz" VM_SOCKETS=1 VM_CORES=6 VM_THREADS=2 VM_VCPUS=12
expect_rc "i5-10400 1x6x2=12 ok" 0
run_val validate_topology CPUID_BRAND="Intel(R) Core(TM) i7-9700 @ 3.00GHz" VM_SOCKETS=1 VM_CORES=8 VM_THREADS=1 VM_VCPUS=8
expect_rc "i7-9700 1x8x1=8 ok (no-HT)" 0
run_val validate_topology CPUID_BRAND="Intel(R) Core(TM) i5-9600 @ 3.10GHz" VM_SOCKETS=1 VM_CORES=6 VM_THREADS=1 VM_VCPUS=6
expect_rc "i5-9600 1x6x1=6 ok (no-HT)" 0
run_val validate_topology CPUID_BRAND="Intel(R) Core(TM) i3-12100 @ 3.30GHz" VM_SOCKETS=1 VM_CORES=4 VM_THREADS=2 VM_VCPUS=8
expect_rc "i3-12100 1x4x2=8 ok" 0
run_val validate_topology CPUID_BRAND="AMD Ryzen 9 7950X 16-Core Processor" VM_SOCKETS=1 VM_CORES=16 VM_THREADS=2 VM_VCPUS=32
expect_rc "Ryzen 9 7950X 1x16x2=32 ok" 0

echo "── (2) VM_THREADS (per-core SMT) mismatch ───────────────────────────"
run_val validate_topology CPUID_STRICT=true CPUID_BRAND="Intel(R) Core(TM) i7-11800H @ 2.30GHz" VM_SOCKETS=1 VM_CORES=8 VM_THREADS=1 VM_VCPUS=8
expect_rc_contains "i7-11800H threads=1 strict -> die" "$DIE_RC" "CPUID_STRICT=true"
run_val validate_topology CPUID_STRICT=false CPUID_BRAND="Intel(R) Core(TM) i7-11800H @ 2.30GHz" VM_SOCKETS=1 VM_CORES=8 VM_THREADS=1 VM_VCPUS=8
expect_rc_contains "i7-11800H threads=1 non-strict -> warn rc0" 0 "코어당 2 스레드"
run_val validate_topology CPUID_STRICT=true CPUID_BRAND="Intel(R) Core(TM) i7-9700 @ 3.00GHz" VM_SOCKETS=1 VM_CORES=8 VM_THREADS=2 VM_VCPUS=16
expect_rc "i7-9700 threads=2 strict -> die" "$DIE_RC"
run_val validate_topology CPUID_STRICT=true CPUID_BRAND="Intel(R) Core(TM) i5-10400 @ 2.90GHz" VM_SOCKETS=1 VM_CORES=6 VM_THREADS=1 VM_VCPUS=6
expect_rc "i5-10400 threads=1 strict -> die" "$DIE_RC"

echo "── (3) physical-core mismatch + hybrid fail-closed ──────────────────"
run_val validate_topology CPUID_STRICT=true CPUID_BRAND="Intel(R) Core(TM) i7-11800H @ 2.30GHz" VM_SOCKETS=1 VM_CORES=6 VM_THREADS=2 VM_VCPUS=12
expect_rc_contains "i7-11800H cores=6 strict -> die (physical 6!=8)" "$DIE_RC" "물리 코어 8c"
run_val validate_topology CPUID_STRICT=true CPUID_BRAND="Intel(R) Core(TM) i5-12600K @ 3.70GHz" VM_SOCKETS=1 VM_CORES=10 VM_THREADS=2 VM_VCPUS=20
expect_rc_contains "12600K 10x2=20 strict -> die (hybrid, logical 16)" "$DIE_RC" "기대 논리 CPU=16"
run_val validate_topology CPUID_STRICT=true CPUID_BRAND="Intel(R) Core(TM) i5-12600K @ 3.70GHz" VM_SOCKETS=1 VM_CORES=8 VM_THREADS=2 VM_VCPUS=16
expect_rc "12600K 8x2=16 strict -> die (hybrid)" "$DIE_RC"
run_val validate_topology CPUID_STRICT=true CPUID_BRAND="Intel(R) Core(TM) i5-12600K @ 3.70GHz" VM_SOCKETS=1 VM_CORES=16 VM_THREADS=1 VM_VCPUS=16
expect_rc "12600K 16x1=16 strict -> die (hybrid)" "$DIE_RC"
run_val validate_topology CPUID_STRICT=true CPUID_BRAND="Intel(R) Core(TM) i5-12600K @ 3.70GHz" VM_SOCKETS=1 VM_CORES=10 VM_THREADS=1 VM_VCPUS=10
expect_rc "12600K 10x1=10 strict -> die (hybrid)" "$DIE_RC"
run_val validate_topology CPUID_STRICT=true CPUID_BRAND="Intel(R) Core(TM) i9-13900K @ 3.00GHz" VM_SOCKETS=1 VM_CORES=24 VM_THREADS=2 VM_VCPUS=48
expect_rc_contains "13900K 24x2=48 strict -> die (hybrid, logical 32)" "$DIE_RC" "기대 논리 CPU=32"
run_val validate_topology CPUID_STRICT=false CPUID_BRAND="Intel(R) Core(TM) i5-12600K @ 3.70GHz" VM_SOCKETS=1 VM_CORES=10 VM_THREADS=2 VM_VCPUS=20
expect_rc_contains "12600K non-strict -> warn rc0 (logical 16 vs 20)" 0 "실제 SKU 사양(16)"

echo "── (4) exact SKU token matching (no substring absorption) ───────────"
# i9-12900K must NOT be a 16c/32t symmetric SKU: it is 8P+8E=16c/24t hybrid.
run_val validate_topology CPUID_STRICT=true CPUID_BRAND="Intel(R) Core(TM) i9-12900K @ 3.20GHz" VM_SOCKETS=1 VM_CORES=16 VM_THREADS=2 VM_VCPUS=32
expect_rc_contains "i9-12900K is hybrid 16c/24t -> die" "$DIE_RC" "기대 논리 CPU=24"
expect_lacks "i9-12900K die message does not claim 32t valid" "기대 논리 CPU=32"
# i7-14700K (8P+12E=20c/28t) must be distinct from i7-13700K (8P+8E=16c/24t).
run_val validate_topology CPUID_STRICT=true CPUID_BRAND="Intel(R) Core(TM) i7-14700K @ 3.40GHz" VM_SOCKETS=1 VM_CORES=16 VM_THREADS=2 VM_VCPUS=32
expect_rc_contains "i7-14700K is 20c/28t hybrid" "$DIE_RC" "20c/28t"
run_val validate_topology CPUID_STRICT=true CPUID_BRAND="Intel(R) Core(TM) i7-13700K @ 3.40GHz" VM_SOCKETS=1 VM_CORES=16 VM_THREADS=2 VM_VCPUS=32
expect_rc_contains "i7-13700K is 16c/24t hybrid" "$DIE_RC" "16c/24t"
# i5-12600 (non-K, 6P+0E=6c/12t) must NOT be mistaken for i5-12600K.
run_val validate_topology CPUID_STRICT=true CPUID_BRAND="Intel(R) Core(TM) i5-12600 @ 3.30GHz" VM_SOCKETS=1 VM_CORES=6 VM_THREADS=2 VM_VCPUS=12
expect_rc_contains "i5-12600 non-K treated as 6c/12t symmetric -> ok" 0 "[OK] 토폴로지 일관"

echo "── (5) numeric validation (non-int / 0 / empty / sign / expr) ───────"
run_val validate_topology CPUID_BRAND="Intel(R) Core(TM) i7-11800H @ 2.30GHz" VM_SOCKETS=1 VM_CORES=abc VM_THREADS=2 VM_VCPUS=16
expect_rc_contains "VM_CORES=abc -> die naming var" "$DIE_RC" "VM_CORES"
run_val validate_topology CPUID_BRAND="Intel(R) Core(TM) i7-11800H @ 2.30GHz" VM_SOCKETS=1 VM_CORES=0 VM_THREADS=2 VM_VCPUS=16
expect_rc_contains "VM_CORES=0 -> die" "$DIE_RC" "VM_CORES"
run_val validate_topology CPUID_BRAND="Intel(R) Core(TM) i7-11800H @ 2.30GHz" VM_SOCKETS=1 VM_CORES= VM_THREADS=2 VM_VCPUS=16
expect_rc_contains "VM_CORES='' (empty set) -> die" "$DIE_RC" "VM_CORES"
run_val validate_topology CPUID_BRAND="Intel(R) Core(TM) i7-11800H @ 2.30GHz" VM_SOCKETS=1 VM_CORES=8 VM_THREADS=1+1 VM_VCPUS=16
expect_rc_contains "VM_THREADS=1+1 -> die" "$DIE_RC" "VM_THREADS"
run_val validate_topology CPUID_BRAND="Intel(R) Core(TM) i7-11800H @ 2.30GHz" VM_SOCKETS=-1 VM_CORES=8 VM_THREADS=2 VM_VCPUS=16
expect_rc_contains "VM_SOCKETS=-1 -> die" "$DIE_RC" "VM_SOCKETS"
run_val validate_topology CPUID_BRAND="Intel(R) Core(TM) i7-11800H @ 2.30GHz" VM_SOCKETS=1 VM_CORES=8 VM_THREADS=2 VM_VCPUS=" "
expect_rc_contains "VM_VCPUS=' ' (space) -> die" "$DIE_RC" "VM_VCPUS"

echo "── (6) unregistered brand: warn then rc 0 (legacy contract) ─────────"
run_val validate_topology CPUID_BRAND="Totally Unknown CPU X1" VM_SOCKETS=1 VM_CORES=8 VM_THREADS=2 VM_VCPUS=16
expect_rc_contains "unregistered brand warn+skip rc0" 0 "미등재"

echo "── (6b) CPUID_1F_MODE policy (validate_cpuid_1f) ────────────────────"
run_val validate_cpuid_1f CPUID_1F_MODE=bogus CPUID_BRAND="Intel(R) Core(TM) i7-11800H @ 2.30GHz" CPUID_VENDOR=GenuineIntel
expect_rc_contains "CPUID_1F_MODE=bogus -> die" "$DIE_RC" "잘못됨"
run_val validate_cpuid_1f CPUID_1F_MODE=force CPUID_BRAND="AMD Ryzen 9 7950X 16-Core Processor" CPUID_VENDOR=AuthenticAMD
expect_rc_contains "force on AMD -> die" "$DIE_RC" "AMD"
run_val validate_cpuid_1f CPUID_1F_MODE=auto CPUID_BRAND="Intel(R) Core(TM) i5-12600K @ 3.70GHz" CPUID_VENDOR=GenuineIntel
expect_rc_contains "auto + capable SKU -> ON" 0 "0x1F 열거: ON"
run_val validate_cpuid_1f CPUID_1F_MODE=auto CPUID_BRAND="Intel(R) Core(TM) i7-11800H @ 2.30GHz" CPUID_VENDOR=GenuineIntel
expect_rc_contains "auto + non-capable SKU -> OFF" 0 "0x1F 열거: OFF"
run_val validate_cpuid_1f CPUID_1F_MODE=force CPUID_BRAND="Intel(R) Core(TM) i7-11800H @ 2.30GHz" CPUID_VENDOR=GenuineIntel
expect_rc_contains "force + non-capable Intel -> ON + override warn" 0 "강제 적용"
run_val validate_cpuid_1f CPUID_1F_MODE=off CPUID_BRAND="Intel(R) Core(TM) i5-12600K @ 3.70GHz" CPUID_VENDOR=GenuineIntel
expect_rc_contains "off -> OFF" 0 "0x1F 열거: OFF"

echo ""
echo "── (7) module 06 XMLEOF render: cpuid_1f_cmdline gating ─────────────"
# Static wiring assertions on module 06 (fail loud if the module drifts).
FORCE_ARG="host-x86_64-cpu.x-force-cpuid-0x1f=on"
if grep -qF 'source "$SCRIPT_DIR/lib/sku-topology.sh"' "$MOD06"; then pass "06 sources lib/sku-topology.sh"; else fail "06 does not source lib/sku-topology.sh"; fi
if grep -qF 'sku_cpuid_1f_decision' "$MOD06"; then pass "06 calls sku_cpuid_1f_decision"; else fail "06 missing sku_cpuid_1f_decision call"; fi
if grep -qF '${cpuid_1f_cmdline}' "$MOD06"; then pass "06 heredoc injects \${cpuid_1f_cmdline}"; else fail "06 heredoc missing \${cpuid_1f_cmdline}"; fi
n_force="$(grep -cF "$FORCE_ARG" "$MOD06")"; n_force="${n_force//[^0-9]/}"
if [[ "${n_force:-0}" -ge 1 ]]; then pass "06 contains x-force-cpuid-0x1f literal ($n_force)"; else fail "06 missing x-force-cpuid-0x1f literal"; fi

# Build a standalone renderer around module 06's XMLEOF heredoc (same extraction
# shape as tests/check-cpu-single.sh), plus the real lib + cpuid_1f_cmdline calc.
RENDER="$tmp/render.sh"
{
    printf '%s\n' '#!/usr/bin/env bash'
    printf '%s\n' 'set +u'
    printf '%s\n' "source \"$LIB\""
    printf '%s\n' 'xml_escape() {'
    awk '$0 ~ /^xml_escape\(\) \{/{g=1;next} g&&$0=="}"{exit} g{print}' "$MOD06"
    printf '%s\n' '}'
    printf '%s\n' 'VM_NAME=testvm; vm_uuid=00000000-0000-0000-0000-000000000000'
    printf '%s\n' 'OVMF_CODE=/usr/share/OVMF/OVMF_CODE.fd'
    printf '%s\n' 'nvram_xml="<nvram>/var/lib/libvirt/qemu/nvram/testvm_VARS.fd</nvram>"'
    printf '%s\n' 'cpupin_xml=""; devices_xml=""; smbios_extra=""; vendor_feature_frag=""; tpm_backend_block=""'
    printf '%s\n' 'hp_num=1; hp_unit=GiB; tsc_frequency=""; machine_type=pc-q35-8.2; iommu_xml=""'
    printf '%s\n' 'hv_policy=hidden; hypervclock_present=no'
    # cpuid_1f decision via the REAL shared lib function (as module 06 does).
    printf '%s\n' 'cpuid_1f_decision="$(sku_cpuid_1f_decision "${CPUID_1F_MODE:-auto}" "${CPUID_BRAND:-Intel(R) Core(TM) i7-11800H @ 2.30GHz}" "${CPUID_VENDOR:-GenuineIntel}")" || { echo "DECISION_FAIL rc=$?" >&2; exit 9; }'
    printf '%s\n' 'cpuid_1f_cmdline=""'
    printf '%s\n' "if [[ \"\$cpuid_1f_decision\" == on ]]; then cpuid_1f_cmdline=\"    <qemu:arg value='-global'/>
    <qemu:arg value='${FORCE_ARG}'/>\"; fi"
    printf '%s\n' 'cat <<XMLEOF'
    awk '$0 ~ /cat <<XMLEOF/{g=1;next} g&&$0=="XMLEOF"{exit} g{print}' "$MOD06"
    printf '%s\n' 'XMLEOF'
} > "$RENDER"

bodylines="$(awk 'f&&$0=="XMLEOF"{exit} f{c++} /cat <<XMLEOF/{f=1} END{print c+0}' "$MOD06")"
[[ "${bodylines:-0}" -ge 50 ]] || fail "heredoc extraction looked wrong (${bodylines:-0} lines)"

render_case() {
    # $1 label  $2 mode  $3 brand  $4 vendor  $5 vcpus  $6 cores  $7 threads  $8 expect(on|off)
    local label="$1" mode="$2" brand="$3" vendor="$4" vcpus="$5" cores="$6" threads="$7" expect="$8"
    local xml rc
    xml="$(CPUID_1F_MODE="$mode" CPUID_BRAND="$brand" CPUID_VENDOR="$vendor" \
           VM_VCPUS="$vcpus" VM_SOCKETS=1 VM_CORES="$cores" VM_THREADS="$threads" \
           bash "$RENDER" 2>/dev/null)"; rc=$?
    if (( rc != 0 )); then fail "[$label] render rc=$rc"; return; fi
    if ! grep -q '<domain' <<<"$xml"; then fail "[$label] no <domain>"; return; fi
    local xf="$tmp/render-$label.xml"; printf '%s\n' "$xml" > "$xf"

    # raw -cpu must never appear
    local nraw; nraw="$(grep -cE "<qemu:arg[[:space:]][^>]*value='-cpu'" "$xf")"; nraw="${nraw//[^0-9]/}"
    (( ${nraw:-0} == 0 )) && pass "[$label] no raw -cpu" || fail "[$label] raw -cpu x${nraw}"

    # x-force presence must match expectation, and appear at most once
    local nf; nf="$(grep -cF "$FORCE_ARG" "$xf")"; nf="${nf//[^0-9]/}"; nf="${nf:-0}"
    if [[ "$expect" == on ]]; then
        (( nf == 1 )) && pass "[$label] x-force present once" || fail "[$label] x-force count=$nf (want 1)"
    else
        (( nf == 0 )) && pass "[$label] x-force absent" || fail "[$label] x-force present x$nf (want 0)"
    fi

    # topology: dies='1' kept, no clusters, no dies>1
    grep -qF "dies='1'" "$xf" && pass "[$label] topology keeps dies='1'" || fail "[$label] dies='1' missing"
    if grep -qE "clusters=|dies='[2-9]'" "$xf"; then fail "[$label] unexpected clusters/dies>1"; else pass "[$label] no clusters / dies>1"; fi

    # exactly one libvirt <cpu> object; no raw -cpu already checked
    local ncpu; ncpu="$(grep -cE "^[[:space:]]*<cpu mode='host-passthrough'" "$xf")"; ncpu="${ncpu//[^0-9]/}"
    (( ${ncpu:-0} == 1 )) && pass "[$label] exactly one <cpu>" || fail "[$label] <cpu> count=${ncpu}"

    # topology product == VM_VCPUS
    local t_s t_c t_t v prod
    t_s="$(grep -oE "sockets='[0-9]+'" "$xf" | head -1 | grep -oE '[0-9]+')"
    t_c="$(grep -oE "<topology[^>]*cores='[0-9]+'" "$xf" | grep -oE "cores='[0-9]+'" | grep -oE '[0-9]+')"
    t_t="$(grep -oE "threads='[0-9]+'" "$xf" | head -1 | grep -oE '[0-9]+')"
    v="$(grep -oE "<vcpu placement='static'>[0-9]+" "$xf" | grep -oE '[0-9]+$')"
    prod=$(( t_s * t_c * t_t ))
    (( prod == v )) && pass "[$label] topology ${t_s}x${t_c}x${t_t}=$prod == vcpu $v" || fail "[$label] topology product $prod != vcpu $v"
}

#            label              mode   brand                                             vendor        vcpus cores thr expect
render_case  auto-noncap        auto  "Intel(R) Core(TM) i7-11800H @ 2.30GHz"            GenuineIntel  16    8     2   off
render_case  auto-capable       auto  "Intel(R) Core(TM) i5-12600K @ 3.70GHz"           GenuineIntel  16    8     2   on
render_case  force-noncap       force "Intel(R) Core(TM) i7-11800H @ 2.30GHz"           GenuineIntel  16    8     2   on
render_case  off-capable        off   "Intel(R) Core(TM) i5-12600K @ 3.70GHz"           GenuineIntel  16    8     2   off
render_case  auto-amd           auto  "AMD Ryzen 9 7950X 16-Core Processor"             AuthenticAMD  32    16    2   off

# invalid CPUID_1F_MODE must fail closed in the render path too (decision rc!=0).
if out="$(CPUID_1F_MODE=bogus CPUID_BRAND="Intel(R) Core(TM) i7-11800H @ 2.30GHz" CPUID_VENDOR=GenuineIntel \
          VM_VCPUS=16 VM_SOCKETS=1 VM_CORES=8 VM_THREADS=2 bash "$RENDER" 2>/dev/null)"; then
    fail "invalid CPUID_1F_MODE render exited 0 (should fail closed)"
else
    [[ -z "$out" ]] && pass "invalid CPUID_1F_MODE fails closed (no XML)" || fail "invalid CPUID_1F_MODE emitted XML"
fi

# Optional python3 ElementTree cross-check (bonus; grep already covers the gate).
PY=""
for c in python3 python; do
    if command -v "$c" >/dev/null 2>&1 && "$c" -I -c 'import xml.etree.ElementTree' >/dev/null 2>&1; then PY="$c"; break; fi
done
if [[ -n "$PY" ]]; then
    cat > "$tmp/parse.py" <<'PYEOF'
import sys, xml.etree.ElementTree as ET
QEMU = "http://libvirt.org/schemas/domain/qemu/1.0"
path, expect = sys.argv[1], sys.argv[2]
root = ET.parse(path).getroot()
args = [a.get("value") for a in root.iter("{%s}arg" % QEMU)]
# no raw -cpu
if "-cpu" in args:
    print("PYFAIL raw -cpu in qemu:args"); sys.exit(1)
force = "host-x86_64-cpu.x-force-cpuid-0x1f=on"
has = force in args
if expect == "on" and not has:
    print("PYFAIL expected x-force arg, absent"); sys.exit(1)
if expect == "off" and has:
    print("PYFAIL x-force arg present but expected off"); sys.exit(1)
# every -global must be followed by a value arg (paired)
for i, v in enumerate(args):
    if v == "-global":
        if i + 1 >= len(args) or args[i+1].startswith("-"):
            print("PYFAIL dangling -global at %d" % i); sys.exit(1)
# if force present it must be immediately preceded by -global
if has:
    j = args.index(force)
    if j == 0 or args[j-1] != "-global":
        print("PYFAIL x-force not preceded by -global"); sys.exit(1)
print("PYOK args=%d force=%s" % (len(args), has))
PYEOF
    for pair in "auto-noncap:off" "auto-capable:on" "force-noncap:on" "off-capable:off" "auto-amd:off"; do
        lbl="${pair%%:*}"; exp="${pair##*:}"
        if "$PY" -I "$tmp/parse.py" "$tmp/render-$lbl.xml" "$exp" >/tmp/py.out 2>&1 || { r=$?; cat /tmp/py.out >&2; false; }; then
            pass "[py:$lbl] ElementTree qemu:arg pairing + x-force=$exp"
        else
            fail "[py:$lbl] $(cat /tmp/py.out 2>/dev/null)"
        fi
    done
else
    printf 'info: python3 with xml.etree not found — grep-based XML checks already cover the gate (no self-skip)\n'
fi

echo ""
echo "── (8) registry consistency (lib/sku-topology.sh invariants) ────────"
# Dump every SKU record and assert: p+e==total_cores; hybrid => tt==p*pt+e*et;
# non-hybrid => tt==tc*pt (e==0,et==0); cpuid_1f in {0,1}; vendor in {intel,amd}.
reg_bad=0
while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    eval "$(printf '%s\n' "$line" | tr ' ' '\n' | sed -n 's/^\([a-z0-9_]*\)=\(.*\)$/__\1="\2"/p')"
    sku="${__sku:-?}"
    if (( __p_cores + __e_cores != __total_cores )); then echo "  BAD $sku: p+e != total_cores"; reg_bad=1; fi
    case "$__vendor" in intel|amd) : ;; *) echo "  BAD $sku: vendor=$__vendor"; reg_bad=1 ;; esac
    case "$__cpuid_1f" in 0|1) : ;; *) echo "  BAD $sku: cpuid_1f=$__cpuid_1f"; reg_bad=1 ;; esac
    if [[ "$__hybrid" == "1" ]]; then
        if (( __total_threads != __p_cores*__p_threads + __e_cores*__e_threads )); then echo "  BAD $sku: hybrid threads"; reg_bad=1; fi
    else
        if (( __e_cores != 0 || __e_threads != 0 )); then echo "  BAD $sku: non-hybrid has E"; reg_bad=1; fi
        if (( __total_threads != __total_cores*__p_threads )); then echo "  BAD $sku: symmetric threads"; reg_bad=1; fi
    fi
done < <(bash -c "source '$LIB'; sku_topo_dump")
if (( reg_bad == 0 )); then pass "registry invariants hold for all SKUs"; else fail "registry invariants violated"; fi

echo ""
if (( failed == 0 )); then
    echo "ok  : apic-topology model gate passed ($passed checks)"
    exit 0
fi
echo "FAIL: apic-topology model gate: $failed failure(s), $passed passed" >&2
exit 1

