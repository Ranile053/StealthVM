#!/usr/bin/env bash
# tests/check-sgx-passthrough.sh -- SGX passthrough regression gate.
#
# Runs the real lib/sgx-policy.sh and modules 06/07/11/29 from a temp copy in
# which /opt/stealthvm, /var/lib/libvirt and /proc/cpuinfo point at synthetic
# fixtures, with stub sudo, virsh and qemu-img. The generated XML is checked by
# tests/sgx_passthrough_model.py. Nothing outside the temp directory is written.
#
# No SGX hardware, libvirt or QEMU is involved. Whether a real host passes the
# preflight, libvirt defines the domain and an enclave runs in the guest has to
# be tested on hardware (docs/sgx-passthrough.md).
#
# Optional: with xmllint and a libvirt schema (STEALTHVM_LIBVIRT_RNG, default
# /usr/share/libvirt/schemas/domain.rng) the generated XML is validated too.
#
# Exit codes:  0 clean | 1 violation | 2 setup error | 77 no usable python (skip)

set -Eeuo pipefail

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$REPO_ROOT"

violations=0
ok()   { printf 'ok  : %s\n' "$*"; }
fail() { printf 'FAIL: %s\n' "$*" >&2; violations=$((violations + 1)); }
setup_error() { printf 'FAIL: %s\n' "$*" >&2; exit 2; }

PY=""
for candidate in python3 python; do
    # The Windows Store stub is on PATH as python3 but cannot run anything.
    if "$candidate" -I -c 'import sys; sys.exit(sys.version_info < (3, 8))' >/dev/null 2>&1; then
        PY="$candidate"
        break
    fi
done
[[ -n "$PY" ]] || { printf 'SKIP: python 3.8 or later is required\n' >&2; exit 77; }
MODEL="tests/sgx_passthrough_model.py"
for f in "$MODEL" lib/sgx-policy.sh docs/sgx-passthrough.md stealthvm.conf.example install.sh; do
    [[ -f "$f" ]] || setup_error "missing $f"
done

# ── sandbox ────────────────────────────────────────────────────────────────
SBX="$(mktemp -d "${TMPDIR:-/tmp}/sgx-gate.XXXXXX")"
trap 'rm -rf "$SBX"' EXIT
source tests/sandbox-tools.sh; deny_host_tools "$SBX/denied"   # H3
mkdir -p "$SBX/repo" "$SBX/bin" "$SBX/run" "$SBX/env" "$SBX/ovmf"
printf 'code\n' > "$SBX/ovmf/OVMF_CODE.fd"
printf 'vars\n' > "$SBX/ovmf/OVMF_VARS.fd"
cp -r modules lib templates "$SBX/repo/"
export SBX
# shellcheck disable=SC2016  # expanded when the module copies run
sed -i -e 's#/opt/stealthvm#${SBX_OPT}#g' -e 's#/var/lib/libvirt#${SBX}/libvirt#g' \
       -e 's#/proc/cpuinfo#${SBX_HOST}/proc/cpuinfo#g' \
       "$SBX"/repo/modules/*.sh "$SBX/repo/lib/common.sh"
# Baseline generator: the same module 06 with every SGX hook removed.
sed -e 's/\${sgx_[a-z_]*}//g' -e '/^ *prepare_sgx_xml$/d' \
    "$SBX/repo/modules/06-xml-generate.sh" > "$SBX/repo/modules/06-baseline.sh"
# Module 29 without its main call, so single checks can be run.
sed -e '/^main "\$@"/d' "$SBX/repo/modules/29-profile-coherence.sh" > "$SBX/repo/modules/29-functions.sh"

cat > "$SBX/repo/stealthvm.conf" <<'EOF'
VM_NAME="qa-sgx"
: "${VM_RAM:=16}" "${VM_VCPUS:=16}" "${VM_CORES:=8}"
VM_SOCKETS=1
VM_THREADS=2
: "${CPUID_VENDOR:=GenuineIntel}"
: "${CPUID_BRAND:=Intel(R) Xeon(R) Platinum 8380 CPU @ 2.30GHz}"
HV_POLICY="hidden"
SMBIOS_SYS_UUID="11111111-2222-4333-8444-555555555555"
SMBIOS_EXTRA_ARGS="/nonexistent"
NIC_HARDENING_MAC="e8:9a:8f:00:00:01"
USB_DEVICES=()
OVMF_CODE="$SBX/ovmf/OVMF_CODE.fd"
STEALTHVM_QA_FINALIZE_GATE=0
EOF
# Only the stubs below and file commands whose destination (the last argument) is
# in the sandbox may run, so a broken module cannot change this host.
cat > "$SBX/bin/sudo" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
    virsh|qemu-img) exec "$@" ;;
    mkdir|cp|install|tee|mktemp|mv|rm) [[ "${!#}" != "$SBX"/* ]] || exec "$@" ;;
esac
printf 'sudo refused: %s\n' "$*" >> "$SBX_OPT/calls.log"
exit 1
EOF
cat > "$SBX/bin/virsh" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "--version" ]]; then
    [[ "${SBX_LIBVIRT:-10.0.0}" != "none" ]] || exit 1
    printf '%s\n' "${SBX_LIBVIRT:-10.0.0}"
    exit 0
fi
printf 'virsh %s\n' "$*" >> "$SBX_OPT/calls.log"
case "${1:-}" in
    domcapabilities) printf "<features><sgx supported='%s'></sgx></features>\n" "${SBX_SGX_CAP:-yes}" ;;
    dominfo) exit 1 ;;
esac
EOF
cat > "$SBX/bin/qemu-img" <<'EOF'
#!/usr/bin/env bash
printf 'qemu-img %s\n' "$*" >> "$SBX_OPT/calls.log"
EOF
# 이 시험의 스키마 대역은 배포 순서만 검사한다. 실제 RNG 검사는 아래에서 별도 집계한다.
printf '#!/usr/bin/env bash\n[[ -s "$1" && "$2" == domain ]]\n' >"$SBX/bin/virt-xml-validate"
# The modules call python3, which on Windows can be the Store stub and writes CR LF.
printf '#!/usr/bin/env bash\nset -o pipefail\n"%s" "$@" | tr -d "\\r"\n' "$(command -v "$PY")" > "$SBX/bin/python3"
chmod +x "$SBX"/bin/*
export PATH="$SBX/bin:$PATH"

# ── fixtures ───────────────────────────────────────────────────────────────
REL="6.6.0-test"
KVM_PARAM="sys/module/kvm_intel/parameters/sgx"
EPC_BYTES="sys/devices/system/node/node0/x86/sgx_total_bytes"
cpuinfo() {   # cpuinfo <host> <vendor> <flags>
    printf 'processor\t: 0\nvendor_id\t: %s\nmodel name\t: synthetic\nflags\t\t: %s\n\n' \
        "$2" "$3" > "$SBX/host/$1/proc/cpuinfo"
}
mkdir -p "$SBX"/host/good/{proc/sys/kernel,boot,dev,sys/module/kvm_intel/parameters,sys/devices/system/node/node0/x86}
cpuinfo good GenuineIntel "fpu vmx sgx sgx_lc"
printf '%s\n' "$REL" > "$SBX/host/good/proc/sys/kernel/osrelease"
printf 'CONFIG_X86_SGX=y\nCONFIG_X86_SGX_KVM=y\n' > "$SBX/host/good/boot/config-$REL"
printf 'Y\n' > "$SBX/host/good/$KVM_PARAM"
printf '268435456\n' > "$SBX/host/good/$EPC_BYTES"
: > "$SBX/host/good/dev/sgx_vepc"
: > "$SBX/host/good/dev/sgx_provision"
variant() { cp -r "$SBX/host/good" "$SBX/host/$1"; }   # variant <host>: copy of the good host

variant no-sgx;      cpuinfo no-sgx GenuineIntel "fpu vmx"
variant no-vmx;      cpuinfo no-vmx GenuineIntel "fpu sgx sgx_lc"
variant no-lc;       cpuinfo no-lc GenuineIntel "fpu vmx sgx"
variant amd;         cpuinfo amd AuthenticAMD "fpu svm"
variant no-cpuinfo;  rm "$SBX/host/no-cpuinfo/proc/cpuinfo"
variant kvm-off;     printf 'N\n' > "$SBX/host/kvm-off/$KVM_PARAM"
variant kvm-old;     rm "$SBX/host/kvm-old/$KVM_PARAM"
variant kvm-garbage; printf '?\n' > "$SBX/host/kvm-garbage/$KVM_PARAM"
variant kvm-absent;  rm -r "$SBX/host/kvm-absent/sys/module/kvm_intel"
variant cfg-off;     printf 'CONFIG_X86_SGX=y\n# CONFIG_X86_SGX_KVM is not set\n' > "$SBX/host/cfg-off/boot/config-$REL"
variant cfg-none;    rm "$SBX/host/cfg-none/boot/config-$REL"
variant cfg-gz;      gzip -c "$SBX/host/good/boot/config-$REL" > "$SBX/host/cfg-gz/proc/config.gz"; rm "$SBX/host/cfg-gz/boot/config-$REL"
variant cfg-gz-off;  gzip -c "$SBX/host/cfg-off/boot/config-$REL" > "$SBX/host/cfg-gz-off/proc/config.gz"
variant cfg-kvm-unknown; rm -r "$SBX/host/cfg-kvm-unknown/sys/module/kvm_intel" "$SBX/host/cfg-kvm-unknown/boot/config-$REL"
variant no-vepc;     rm "$SBX/host/no-vepc/dev/sgx_vepc"
variant no-provision; rm "$SBX/host/no-provision/dev/sgx_provision"
variant epc-small;   printf '33554432\n' > "$SBX/host/epc-small/$EPC_BYTES"
variant epc-unknown; rm "$SBX/host/epc-unknown/$EPC_BYTES"
variant epc-node1;   printf '33554432\n' > "$SBX/host/epc-node1/$EPC_BYTES"
mkdir -p "$SBX/host/epc-node1/sys/devices/system/node/node1/x86"
printf '134217728\n' > "$SBX/host/epc-node1/sys/devices/system/node/node1/x86/sgx_total_bytes"

for p in off adl-p rpl-s skx-sp clx-sp icx-sp spr-sp genoa; do
    bash templates/profile-corpus.sh env "$p" > "$SBX/env/$p"
done
grep -v PROFILE_SGX "$SBX/env/icx-sp" > "$SBX/env/stale"

# expect <rc> <label> <text|-> <command...>
expect() {
    local want="$1" label="$2" text="$3" out rc=0
    shift 3
    out="$("$@" 2>&1)" || rc=$?
    if (( rc != want )); then
        fail "$label: rc=$rc, want $want: ${out##*$'\n'}"
    elif [[ "$text" != "-" && "$out" != *"$text"* ]]; then
        fail "$label: output lacks '$text'"
    else
        ok "$label (rc=$rc)"
    fi
}

echo "── (1) settings ───────────────────────────────────────────────"
# shellcheck source=../lib/common.sh
. lib/common.sh
virsh() { [[ "${SBX_LIBVIRT:-10.0.0}" != "none" ]] && printf '%s\n' "${SBX_LIBVIRT:-10.0.0}"; }
unset SGX_MODE SGX_EPC_SIZE SGX_EPC_PREALLOC SGX_EPC_NODE SGX_PROVISIONKEY SGX_KERNEL_CONFIG

expect 0 "SGX_MODE unset means off" "off" stealthvm_sgx_mode
SGX_MODE=on expect 1 "unknown SGX_MODE" "SGX_MODE='on'" stealthvm_sgx_validate_config
SGX_MODE=off SGX_EPC_SIZE=junk SGX_EPC_NODE=9 expect 0 "off ignores the EPC settings" - stealthvm_sgx_validate_config
export SGX_MODE=passthrough
expect 0 "passthrough defaults are valid" - stealthvm_sgx_validate_config
for pair in 64M=65536 2M=2048 4096K=4096 1G=1048576; do
    SGX_EPC_SIZE="${pair%=*}" expect 0 "EPC size ${pair%=*}" "${pair#*=}" stealthvm_sgx_epc_kib
done
for size in 64 0M -64M 1.5G 064M 64MB 64m " 64M" 3M 1023K 99999999M '64M;id'; do
    SGX_EPC_SIZE="$size" expect 1 "EPC size '$size' rejected" "SGX_EPC_SIZE=" stealthvm_sgx_validate_config
done
SGX_EPC_PREALLOC=off expect 1 "prealloc=off rejected" "SGX_EPC_PREALLOC" stealthvm_sgx_validate_config
SGX_EPC_NODE=1 expect 1 "EPC node 1 rejected" "SGX_EPC_NODE" stealthvm_sgx_validate_config
SGX_PROVISIONKEY=yes expect 1 "bad provisionkey rejected" "SGX_PROVISIONKEY" stealthvm_sgx_validate_config
VM_RAM=16G expect 1 "non-integer VM_RAM rejected" "VM_RAM" stealthvm_sgx_validate_config

echo
echo "── (2) CPUID profile ──────────────────────────────────────────"
export CPUID_BRAND="Intel(R) Xeon(R) Platinum 8380 CPU @ 2.30GHz"
for p in icx-sp spr-sp off; do
    expect 0 "profile $p allows SGX" - stealthvm_sgx_profile_check "$SBX/env/$p"
done
for p in adl-p rpl-s skx-sp clx-sp; do
    expect 1 "profile $p has no SGX" "SGX 가 없습니다" stealthvm_sgx_profile_check "$SBX/env/$p"
done
expect 1 "AMD profile rejected" "AMD" stealthvm_sgx_profile_check "$SBX/env/genoa"
CPUID_VENDOR=AuthenticAMD expect 1 "AMD vendor rejected" "Intel 전용" stealthvm_sgx_profile_check "$SBX/env/icx-sp"
expect 2 "profile-env without the SGX field" "INCOMPLETE" stealthvm_sgx_profile_check "$SBX/env/stale"
for brand in "i7-11800H" "i7-1165G7" "i5-12600K" "i9-14900K" "Core(TM) Ultra 7 155H"; do
    CPUID_BRAND="$brand" expect 1 "brand $brand has no SGX" "CPUID_BRAND" stealthvm_sgx_profile_check "$SBX/env/off"
done
for brand in "i7-6700" "i9-9900K" "i7-1065G7" "i7-10700"; do
    CPUID_BRAND="$brand" expect 0 "brand $brand is not rejected" - stealthvm_sgx_profile_check "$SBX/env/off"
done
CPUID_BRAND="" expect 1 "default brand has no SGX" "i7-11800H" stealthvm_sgx_profile_check "$SBX/env/off"
CPUID_STRICT=false CPUID_BRAND="i7-11800H" expect 0 "CPUID_STRICT=false only warns" "WARN" stealthvm_sgx_profile_check "$SBX/env/off"

echo
echo "── (3) host preflight ─────────────────────────────────────────"
# host <rc> <fixture> <text|-> <label>
host() { STEALTHVM_SGX_SYSROOT="$SBX/host/$2" expect "$1" "$4" "$3" stealthvm_sgx_host_preflight; }
host 0 good "실제 host 검증이 아닙니다" "supported host, marked as synthetic"
host 0 no-lc "sgx_lc" "locked launch control only warns"
host 0 cfg-gz - "config from /proc/config.gz"
host 0 cfg-none "CONFIG_X86_SGX_KVM 을 확인" "no config file, inferred from the KVM parameter and vepc"
host 0 epc-unknown "용량을 확인하지 못함" "unknown EPC capacity warns"
host 0 epc-node1 - "EPC fits on one of two nodes"
host 1 amd "Intel 전용" "AMD host"
host 1 no-sgx "sgx 플래그 없음" "CPU without SGX"
host 1 no-vmx "vmx 플래그 없음" "VT-x disabled"
host 1 kvm-off "kvm_intel.sgx=N" "kvm_intel.sgx=N"
host 1 kvm-old "sgx 파라미터 없음" "kvm_intel without the sgx parameter"
host 1 cfg-off "CONFIG_X86_SGX_KVM=y 없음" "kernel without CONFIG_X86_SGX_KVM"
host 1 cfg-gz-off "CONFIG_X86_SGX_KVM=y 없음" "config.gz without CONFIG_X86_SGX_KVM"
host 1 no-vepc "sgx_vepc 없음" "no /dev/sgx_vepc"
host 1 no-provision "sgx_provision 없음" "no /dev/sgx_provision"
host 1 epc-small "최대 EPC" "request larger than the host EPC"
SGX_EPC_SIZE=160M host 1 epc-node1 "최대 EPC" "request larger than any single node"
SBX_LIBVIRT=9.4.0 host 1 good "9.5.0" "libvirt 9.4.0"
SBX_LIBVIRT=9.5.0 host 0 good - "libvirt 9.5.0"
host 2 no-cpuinfo "INCOMPLETE" "unreadable cpuinfo"
host 2 kvm-absent "INCOMPLETE" "kvm_intel not loaded"
host 2 kvm-garbage "INCOMPLETE" "unrecognized kvm_intel.sgx"
host 2 cfg-kvm-unknown "INCOMPLETE" "neither config nor kvm_intel visible"
SGX_KERNEL_CONFIG=/nonexistent host 2 good "INCOMPLETE" "unreadable SGX_KERNEL_CONFIG"
SBX_LIBVIRT=none host 2 good "INCOMPLETE" "unknown libvirt version"

echo
echo "── (4) module 06 end to end ───────────────────────────────────"
unset SGX_MODE CPUID_BRAND
unset -f virsh
# start <name> <module> <host> <profile> [KEY=VALUE...] runs in the background and
# leaves run/<name>/{rc,log,opt}. An older XML is planted to prove that a refused
# run does not touch it.
start() {
    local dir="$SBX/run/$1" module="$2" host="$3" profile="$4"
    shift 4
    mkdir -p "$dir/opt"
    [[ -f "$dir/opt/qa-sgx.xml" ]] || printf 'previous\n' > "$dir/opt/qa-sgx.xml"
    cp "$SBX/env/$profile" "$dir/opt/profile-env"
    (
        rc=0
        env SBX_OPT="$dir/opt" SBX_HOST="$SBX/host/$host" STEALTHVM_SGX_SYSROOT="$SBX/host/$host" \
            TMPDIR="$dir" "$@" bash "$SBX/repo/modules/$module.sh" ${ACTION:+"$ACTION"} > "$dir/log" 2>&1 || rc=$?
        printf '%s\n' "$rc" > "$dir/rc"
    ) &
}
gen=06-xml-generate
pt=SGX_MODE=passthrough
start baseline     06-baseline no-sgx adl-p
start base-icx    06-baseline no-sgx icx-sp
start off-plain    $gen no-sgx adl-p SGX_EPC_SIZE=junk
start off-sgx      $gen good   adl-p
start off-old      $gen good   adl-p SBX_LIBVIRT=8.0.0
start on-default   $gen good   icx-sp $pt
start on-custom    $gen no-lc  spr-sp $pt SGX_EPC_SIZE=128M SGX_PROVISIONKEY=on VM_RAM=8 VM_VCPUS=4 VM_CORES=2
start base-custom  06-baseline no-lc spr-sp VM_RAM=8 VM_VCPUS=4 VM_CORES=2
start bad-mode     $gen good   icx-sp SGX_MODE=on
start bad-size     $gen good   icx-sp $pt SGX_EPC_SIZE=63M
start bad-amd      $gen good   genoa  $pt
start bad-profile  $gen good   adl-p  $pt
start bad-host     $gen no-sgx icx-sp $pt
start bad-kvm      $gen kvm-off icx-sp $pt
start bad-config   $gen cfg-off icx-sp $pt
start bad-unknown  $gen kvm-absent icx-sp $pt
start bad-11       11-cpuid-hardening good adl-p $pt
wait

xml() { printf '%s' "$SBX/run/$1/opt/qa-sgx.xml"; }
for name in baseline base-icx off-plain off-sgx off-old on-default on-custom base-custom; do
    [[ "$(<"$SBX/run/$name/rc")" == 0 ]] || { fail "$name: generator failed"; tail -5 "$SBX/run/$name/log" >&2; }
done
if cmp -s "$(xml baseline)" "$(xml off-plain)"; then
    ok "off on a host without SGX: XML is byte-identical to the generator without SGX hooks"
else
    fail "off on a host without SGX changes the XML"
fi
cat > "$SBX/cases" <<'EOF'
off, host without SGX: no EPC, no SGX features|none|off-plain/opt/qa-sgx.xml|baseline/opt/qa-sgx.xml|
off, host with SGX: SGX CPUID hidden, nothing else changed|hidden|off-sgx/opt/qa-sgx.xml|baseline/opt/qa-sgx.xml|
off, libvirt 8.0.0: SGX hidden through -global|hidden-global|off-old/opt/qa-sgx.xml|baseline/opt/qa-sgx.xml|
passthrough: features, EPC, NUMA, maxMemory, QEMU arguments|passthrough|on-default/opt/qa-sgx.xml|base-icx/opt/qa-sgx.xml|ram=16,vcpus=16,epc=65536,lc=1,provision=off
passthrough: 128M, provisionkey, no launch control|passthrough|on-custom/opt/qa-sgx.xml|base-custom/opt/qa-sgx.xml|ram=8,vcpus=4,epc=131072,lc=0,provision=on
EOF
"$PY" -I "$MODEL" selftest || fail "model self-test"
"$PY" -I "$MODEL" check "$SBX/run" < "$SBX/cases" || fail "generated XML"

# refused <name> <text>: the run failed with the message and left the old XML alone
refused() {
    local rc log
    rc="$(<"$SBX/run/$1/rc")"
    log="$(<"$SBX/run/$1/log")"
    if [[ "$rc" == 0 ]]; then
        fail "$1: generator accepted it"
    elif [[ "$log" != *"$2"* ]]; then
        fail "$1: log lacks '$2': ${log##*$'\n'}"
    elif [[ "$(<"$(xml "$1")")" != previous ]]; then
        fail "$1: replaced the existing XML"
    else
        ok "$1 refused: $2"
    fi
}
refused bad-mode    "SGX_MODE='on'"
refused bad-size    "2MiB 배수가 아닙니다"
refused bad-amd     "AMD 입니다"
refused bad-profile "SGX 가 없습니다"
refused bad-host    "sgx 플래그 없음"
refused bad-kvm     "kvm_intel.sgx=N"
refused bad-config  "CONFIG_X86_SGX_KVM=y 없음"
refused bad-unknown "INCOMPLETE: host"
refused bad-11      "CPUID 프로파일이 허용하지 않음"

rng="${STEALTHVM_LIBVIRT_RNG:-/usr/share/libvirt/schemas/domain.rng}"
if [[ -r "$rng" ]] && command -v xmllint >/dev/null 2>&1; then
    for name in off-plain off-sgx on-default; do
        if xmllint --noout --relaxng "$rng" "$(xml "$name")" 2>"$SBX/rng.log"; then
            ok "$name: XML is valid against $rng"
        else
            fail "$name: XML is invalid against $rng"
            head -5 "$SBX/rng.log" >&2
        fi
    done
else
    printf 'skip: libvirt schema check (needs xmllint and %s)\n' "$rng"
fi

echo
echo "── (5) module 07 deploy gate ──────────────────────────────────"
# deploy <name> <xml from run> <host> <define|all> [KEY=VALUE...]
deploy() {
    local name="$1" from="$2" host="$3" action="$4"
    shift 4
    mkdir -p "$SBX/run/$name/opt"
    cp "$(xml "$from")" "$(xml "$name")"
    ACTION="$action" start "$name" 07-deploy "$host" icx-sp "$@"
}
deploy dep-off      off-sgx    good    define
deploy dep-on       on-default good    define $pt
deploy dep-stale    off-sgx    good    define $pt
deploy dep-leftover on-default good    all
deploy dep-host     on-default kvm-off define $pt
deploy dep-libvirt  on-default good    define $pt SBX_SGX_CAP=no
wait
calls() { cat "$SBX/run/$1/opt/calls.log" 2>/dev/null || true; }
for name in dep-off dep-on; do
    if [[ "$(<"$SBX/run/$name/rc")" == 0 && "$(calls "$name")" == *"virsh define --validate"* ]]; then
        ok "$name: defined"
    else
        fail "$name: not defined"
        tail -3 "$SBX/run/$name/log" >&2
    fi
done
# blocked <name> <text>: refused with the message, and nothing but a query was run
blocked() {
    local log
    log="$(<"$SBX/run/$1/log")"
    if [[ "$(<"$SBX/run/$1/rc")" == 0 || "$log" != *"$2"* ]]; then
        fail "$1: not refused with '$2'"
    elif calls "$1" | grep -qv '^virsh domcapabilities '; then
        fail "$1: ran other commands before refusing"
    else
        ok "$1 refused: $2"
    fi
}
blocked dep-stale    "SGX_MODE=passthrough 불일치"
blocked dep-leftover "SGX_MODE=off 불일치"
blocked dep-host     "kvm_intel.sgx=N"
blocked dep-libvirt  "capabilities 캐시"

echo
echo "── (6) module 29 coherence ────────────────────────────────────"
# coherence <profile> <xml path|-> [KEY=VALUE...]: runs co_check_sgx, prints the
# number of conditions it could not verify
coherence() {
    local dir
    dir="$(mktemp -d "$SBX/run/co.XXXXXX")"
    cp "$SBX/env/$1" "$dir/profile-env"
    [[ "$2" == "-" ]] || cp "$2" "$dir/qa-sgx.xml"
    shift 2
    # shellcheck disable=SC2016
    env STEALTHVM_PREFIX="$dir" STEALTHVM_RUN_DIR="$dir" VM_NAME=qa-sgx CPUID_BRAND="Xeon" "$@" \
        bash -c '. "$SBX/repo/modules/29-functions.sh"; co_check_sgx; echo "incomplete=${#CO_INCOMPLETE[@]}"'
}
sed -e "/<memory model='sgx-epc'>/,/<\/memory>/d" "$(xml on-default)" > "$SBX/half.xml"
expect 0 "passthrough, SGX profile, no XML yet" "incomplete=0" coherence icx-sp - $pt
expect 0 "passthrough, matching XML" "incomplete=0" coherence icx-sp "$(xml on-default)" $pt
expect 0 "off, hidden XML" "incomplete=0" coherence adl-p "$(xml off-sgx)"
expect 1 "passthrough with a profile without SGX" "conflicts with the CPUID profile" coherence adl-p - $pt
expect 1 "passthrough with an AMD vendor" "conflicts with the CPUID profile" coherence icx-sp - $pt CPUID_VENDOR=AuthenticAMD
expect 1 "passthrough with a malformed size" "invalid SGX_* settings" coherence icx-sp - $pt SGX_EPC_SIZE=1
expect 1 "XML with SGX but no EPC" "mismatch" coherence icx-sp "$SBX/half.xml" $pt
expect 0 "profile-env without the SGX field" "incomplete=1" coherence stale - $pt
expect 0 "passthrough, XML from off mode" "incomplete=1" coherence icx-sp "$(xml off-sgx)" $pt
expect 0 "off, XML from passthrough mode" "incomplete=1" coherence icx-sp "$(xml on-default)"
expect 1 "strict mode refuses a stale XML" "INCOMPLETE (strict)" coherence icx-sp "$(xml off-sgx)" $pt STEALTHVM_COHERENCE_STRICT=1

echo
echo "── (7) wiring ─────────────────────────────────────────────────"
# has <file> <ERE> <label>
has() { if grep -qE -- "$2" "$1"; then ok "$3"; else fail "$3 ($1)"; fi; }
for line in 'SGX_MODE="off"' 'SGX_EPC_SIZE="64M"' 'SGX_EPC_PREALLOC="on"' 'SGX_EPC_NODE="0"' \
            'SGX_PROVISIONKEY="off"' 'SGX_KERNEL_CONFIG=""'; do
    has stealthvm.conf.example "^$line" "conf.example default $line"
    has docs/sgx-passthrough.md "${line%%=*}" "documented: ${line%%=*}"
done
has modules/29-profile-coherence.sh '^    co_check_sgx$' "module 29 main runs co_check_sgx"
has modules/11-cpuid-hardening.sh '^    validate_sgx_policy$' "module 11 main runs validate_sgx_policy"
has modules/00-profile-env.sh '^ +STEALTHVM_PROFILE_SGX$' "module 00 requires STEALTHVM_PROFILE_SGX"
has install.sh '^[^#]*tests/check-sgx-passthrough\.sh' "install.sh self_check runs this gate"

echo
if (( violations > 0 )); then
    printf 'FAIL: sgx-passthrough gate: %d violation(s)\n' "$violations" >&2
    exit 1
fi
ok "sgx-passthrough gate passed (static and model checks only; no SGX hardware used)"
