#!/usr/bin/env bash
# M-01/M-02/M-26/D-06, M2/L1/L2: load_config 가 conf.d 와 하드웨어 매니페스트를 적용하는 방식.
# 조각을 읽지 못하거나 조각이 실패하는 경우와 설치기의 진입점은 check-conf-d-loading.sh 가 본다.
#
# 매니페스트의 검증은 scripts/hardware_profile.py 의 일이고 test_hardware_profile.py 가 실제
# 도구로 확인한다. 여기서는 그 도구의 `env` 규칙(값이 없거나 모르는 필드면 출력 없이 1)만
# 따르는 대역을 써서, 도구가 없는 사본에서도 셸 쪽 동작을 확인한다.
source "$(dirname "$0")/sandbox.sh"
install_copy lib/common.sh lib/identity.sh lib/hardware-profile.sh templates/hardware-profile.map.json \
    conf/stealthvm.conf.d/30-r11-amd.conf conf/stealthvm.conf.d/32-hv-nested.conf
mkdir -p "$R/scripts"
cat >"$R/scripts/hardware_profile.py" <<'PY'
import json, re, shlex, sys
command, manifest, option, mapping = sys.argv[1:]
manifest, mapping = json.load(open(manifest, encoding="utf-8")), json.load(open(mapping, encoding="utf-8"))
lines = []
if not isinstance(manifest.get("cpu"), dict):
    sys.exit("invalid manifest")
for path, target in mapping.items():
    node = manifest
    for part in path.split("."):
        try:
            node = node[int(part)] if isinstance(node, list) else node[part]
        except (KeyError, IndexError, TypeError):
            sys.exit(f"{path}: no such field")
    if node is None or isinstance(node, (dict, list)):
        sys.exit(f"{path}: no value")
    text = str(node).lower() if isinstance(node, bool) else str(node)
    lines.append(f"{target}={shlex.quote(text)}")
sys.stdout.reconfigure(newline="\n")
print("\n".join(lines))
PY

# 모듈처럼 설정을 읽고 요청한 변수를 출력한다.
cat >"$R/show.sh" <<'SH'
source "$(dirname "$0")/lib/common.sh"
load_config "$(dirname "$0")/stealthvm.conf"
for name; do printf '%s=%s\n' "$name" "${!name-<unset>}"; done
SH
config() { printf '%s\n' "$@" >"$R/stealthvm.conf"; }
shows() { grep -qxF -- "$1" "$S/out"; }
fragments="$R/conf/stealthvm.conf.d"

# ── conf.d (M-26) ────────────────────────────────────────────
config STEALTHVM_PROFILE=adl-p STEALTHVM_HV_EVMCS_TRACE=2
run show.sh STEALTHVM_HV_EVMCS_TRACE STEALTHVM_HV_FASTPATH_XMM STEALTHVM_IVHD_TYPE
is "a shipped fragment fills in a default but keeps the value of stealthvm.conf" \
    '[[ $rc == 0 ]] && shows STEALTHVM_HV_EVMCS_TRACE=2 && shows STEALTHVM_HV_FASTPATH_XMM=0'
is "the AMD fragment does not apply to an Intel profile" 'shows "STEALTHVM_IVHD_TYPE=<unset>"'
config STEALTHVM_PROFILE=genoa STEALTHVM_PROFILE_NAME=adl STEALTHVM_AMD_IBS_SHADOW_RESET=keep STEALTHVM_AMD_PSP=keep
run show.sh STEALTHVM_IVHD_TYPE STEALTHVM_PROFILE_NAME STEALTHVM_AMD_IBS_SHADOW_RESET STEALTHVM_AMD_PSP
is "the AMD fragment applies to an AMD profile" '[[ $rc == 0 ]] && shows STEALTHVM_IVHD_TYPE=0x11'
is "... without choosing a profile or changing a value of stealthvm.conf" \
    'shows STEALTHVM_PROFILE_NAME=adl && shows STEALTHVM_AMD_IBS_SHADOW_RESET=keep && shows STEALTHVM_AMD_PSP=keep'
config STEALTHVM_PROFILE=genoa
run show.sh STEALTHVM_AMD_IBS_SHADOW_RESET STEALTHVM_AMD_PSP
is "... and gives 0 to the two knobs that stealthvm.conf leaves out" \
    '[[ $rc == 0 ]] && shows STEALTHVM_AMD_IBS_SHADOW_RESET=0 && shows STEALTHVM_AMD_PSP=0'
config STEALTHVM_PROFILE=adl-p ORDER=main LATER=main
echo 'ORDER=$ORDER,50; LATER=50' >"$fragments/50-b.conf"
echo 'ORDER=$ORDER,10' >"$fragments/10-a.conf"
echo 'ORDER=ignored' >"$fragments/60-c.conf.bak"
run show.sh ORDER LATER
is "fragments are read in name order after stealthvm.conf, and only *.conf" \
    '[[ $rc == 0 ]] && shows ORDER=main,10,50 && shows LATER=50'
rm "$fragments/10-a.conf" "$fragments/50-b.conf" "$fragments/60-c.conf.bak"

config PROFILE_ENV_FILE=/x/env; run show.sh STEALTHVM_PROFILE_ENV_FILE PROFILE_ENV_FILE
is "one path for profile-env, whichever name sets it" 'shows STEALTHVM_PROFILE_ENV_FILE=/x/env && shows PROFILE_ENV_FILE=/x/env'
config STEALTHVM_PROFILE_ENV_FILE=/y/env; run show.sh STEALTHVM_PROFILE_ENV_FILE PROFILE_ENV_FILE
is "... in both directions" 'shows STEALTHVM_PROFILE_ENV_FILE=/y/env && shows PROFILE_ENV_FILE=/y/env'
config STEALTHVM_PROFILE_ENV_FILE=/y/env PROFILE_ENV_FILE=/x/env; run show.sh PROFILE_ENV_FILE
is "two different paths are refused" '[[ $rc != 0 ]] && said "/y/env.*/x/env" && ! shows PROFILE_ENV_FILE=/y/env'
config OVERCOMMIT_CPU_PM=off; run show.sh OVERCOMMIT_CPU_PM
is "OVERCOMMIT_CPU_PM=off is a working value (06 leaves the argument out), so it causes no warning" \
    '[[ $rc == 0 ]] && shows OVERCOMMIT_CPU_PM=off && ! said "WARN"'

# ── 매니페스트 (M-01, M-02) ──────────────────────────────────
# root 없이 뜬 덤프처럼 시리얼, UUID, TPM, 디스크 WWID 가 null 이다.
manifest() {   # 인자: 소켓 코어 스레드 논리CPU [바꿀 필드=JSON ...]
    "$PYTHON" -I - "$S/host.json" "$@" <<'PY'
import json, sys
out, sockets, cores, threads, logical, *changes = sys.argv[1:]
data = {
    "schema_version": 1, "meta": {"content_digest": "sha256:0"},
    "cpu": {"vendor": "GenuineIntel", "brand": "Intel(R) Xeon(R) Gold 6338 CPU @ 2.00GHz", "sockets": int(sockets),
            "physical_cores": int(cores), "threads_per_core": int(threads), "logical_cpus": int(logical),
            "threads_per_core_uniform": True},
    "smbios": {"bios_vendor": "Example BIOS", "bios_version": "1.2", "bios_date": "01/02/2026",
               "system_manufacturer": "Example Inc.", "system_product": "Model 'X' $(touch pwned)", "system_version": "1.0",
               "system_serial": None, "system_uuid": None, "board_manufacturer": "Example Inc.", "board_product": "B1",
               "board_version": "A0", "board_serial": None, "board_asset_tag": None, "chassis_manufacturer": "Example Inc.",
               "chassis_version": None, "chassis_serial": None, "chassis_type": 23, "chassis_asset_tag": None},
    "nic": {"interface": "eno1", "oui": None, "permanent_mac": None},
    "tpm": {"present": False, "manufacturer": None, "model": None, "firmware": None},
    "disks": [{"model": "Example NVMe", "serial": None, "wwid": None, "bus": "nvme"}],
    "acpi": {"oem_id": "EXMPL ", "oem_table_id": None, "iommu_table_present": True,
             "present": {"WAET": False, "DMAR": True, "IVRS": False, "APIC": True}},
}
for change in changes:
    path, _, value = change.partition("=")
    *parents, last = path.split(".")
    node = data
    for part in parents:
        node = node[part]
    node[last] = json.loads(value)
json.dump(data, open(out, "w", encoding="utf-8"))
PY
}
BASE=(VM_NAME=vm VM_VCPUS=16 VM_SOCKETS=1 VM_CORES=8 VM_THREADS=2 GUEST_CPUS=4-19 SMBIOS_SYS_SERIAL=KEEP-SERIAL
    SMBIOS_SYS_UUID=KEEP-UUID SMBIOS_SYS_FAMILY=XPS TPM_MANUFACTURER=IFX CPUID_BRAND=old SMBIOS_CPU_VERSION=old
    SMBIOS_CPU_MANUFACTURER=old STEALTHVM_HW_PROFILE_JSON="$S/host.json")
topology() { shows "VM_SOCKETS=$1" && shows "VM_CORES=$2" && shows "VM_THREADS=$3" && shows "VM_VCPUS=$4"; }
TOPOLOGY=(VM_SOCKETS VM_CORES VM_THREADS VM_VCPUS)

manifest 1 32 2 64
config "${BASE[@]}"
run show.sh "${TOPOLOGY[@]}" SMBIOS_SYS_SERIAL SMBIOS_SYS_UUID TPM_MANUFACTURER SMBIOS_SYS_PRODUCT SMBIOS_CPU_VERSION \
    SMBIOS_CPU_MANUFACTURER STEALTHVM_HW_ACPI_DMAR SMBIOS_CHASSIS_TYPE
is "a manifest with nulls loads from any directory" '[[ $rc == 0 ]] && shows STEALTHVM_HW_ACPI_DMAR=true && shows SMBIOS_CHASSIS_TYPE=23'
is "sockets * cores * threads equals the vCPU count" 'topology 1 32 2 64'
is "fields without a value keep the configured ones, by name" \
    'shows SMBIOS_SYS_SERIAL=KEEP-SERIAL && shows SMBIOS_SYS_UUID=KEEP-UUID && shows TPM_MANUFACTURER=IFX && said "no value.*SMBIOS_SYS_SERIAL"'
is "the SMBIOS processor strings follow the CPU" \
    'shows "SMBIOS_CPU_VERSION=Intel(R) Xeon(R) Gold 6338 CPU @ 2.00GHz" && shows "SMBIOS_CPU_MANUFACTURER=Intel(R) Corporation"'
is "values are data, not shell code" 'shows "SMBIOS_SYS_PRODUCT=Model '"'X'"' \$(touch pwned)" && [[ ! -e "$S/cwd/pwned" ]]'
is "a GUEST_CPUS of another size is pointed out" 'said "WARN.*GUEST_CPUS=4-19"'
is "loading writes nothing below /opt/stealthvm" '[[ -z "$(ls -A "$H/opt/stealthvm")" ]]'

manifest 2 64 2 128
run show.sh "${TOPOLOGY[@]}"
is "a two-socket host gives cores per socket" '[[ $rc == 0 ]] && topology 2 32 2 128'
manifest 1 6 1 6
run show.sh "${TOPOLOGY[@]}"
is "a host without SMT gives one thread per core" '[[ $rc == 0 ]] && topology 1 6 1 6'
manifest 1 16 2 24 cpu.threads_per_core_uniform=false
run show.sh "${TOPOLOGY[@]}"
is "a hybrid CPU is refused instead of giving a false topology" '[[ $rc != 0 ]] && said "mixed core types" && ! topology 1 16 2 24'
manifest 1 8 2 14
run show.sh "${TOPOLOGY[@]}"
is "offline CPUs are refused" '[[ $rc != 0 ]]'
manifest 2 9 2 18
run show.sh "${TOPOLOGY[@]}"
is "uneven sockets are refused" '[[ $rc != 0 ]]'
manifest 1 8 2 16 cpu.brand=null
run show.sh CPUID_BRAND
is "a missing CPU field is an error, not a default" '[[ $rc != 0 ]] && ! shows CPUID_BRAND=old'
manifest 1 8 2 16
echo '{"cpu.nope": "CPUID_BRAND"}' >"$S/bad.map"
config "${BASE[@]}" STEALTHVM_HW_PROFILE_MAP="$S/bad.map"
run show.sh CPUID_BRAND
is "an unknown field in the mapping is an error" '[[ $rc != 0 ]]'
config "${BASE[@]}" STEALTHVM_HW_PROFILE_JSON="$S/missing.json"
run show.sh CPUID_BRAND
is "a missing manifest is an error" '[[ $rc != 0 ]] && said "missing.json"'

# 노브 하나의 두 쓰임 (M-02)
config "${BASE[@]}" STEALTHVM_HW_PROFILE_SCOPE=acpi
run show.sh CPUID_BRAND VM_VCPUS
is "scope acpi leaves the identity alone" '[[ $rc == 0 ]] && shows CPUID_BRAND=old && shows VM_VCPUS=16'
for text in '{"hardware_profile":{"acpi":{"waet":true}}}' '{"acpi":{"present":{"WAET":true}}}'; do
    echo "$text" >"$S/host.json"
    config "${BASE[@]}"
    run show.sh CPUID_BRAND
    is "an ACPI-only file no longer stops every module: ${text:0:20}..." '[[ $rc == 0 ]] && shows CPUID_BRAND=old && said "WARN.*ACPI"'
    config "${BASE[@]}" STEALTHVM_HW_PROFILE_SCOPE=identity
    run show.sh CPUID_BRAND
    is "... unless the identity was asked for" '[[ $rc != 0 ]]'
done
echo '{ broken' >"$S/host.json"
config "${BASE[@]}"
run show.sh CPUID_BRAND
is "a broken file is an error, not an ACPI-only file" '[[ $rc != 0 ]]'
config "${BASE[@]}" STEALTHVM_HW_PROFILE_SCOPE=some
run show.sh CPUID_BRAND
is "an unknown scope is refused" '[[ $rc != 0 ]] && said "STEALTHVM_HW_PROFILE_SCOPE"'

# ── 직접 호출하는 API: 두 함수가 같은 변수·파일 검사를 쓴다 ──
manifest 1 8 2 16 'smbios.board_version="x[$(touch pwned)]"'
echo '{"cpu.brand": "FIRST", "smbios.board_version": "LAST"}' >"$S/two.map"
cat >"$R/api.sh" <<'SH'
source "$(dirname "$0")/lib/hardware-profile.sh"
json="$1" map="$2"
call() { if [[ "$1" == export ]]; then hwprofile_export "$2" "$json" "$map"; else hwprofile_apply_env "$json" "$map" "$2"; fi; }
for name in export apply; do
    for flag in -r -i -l -u -a; do (declare $flag LAST; call $name -; echo "$name $flag $? ${FIRST-unset}"); done
    if [[ -e pwned ]]; then echo "$name ran the value"; rm -f pwned; fi
    mkdir "$TMPDIR/dir"; mkfifo "$TMPDIR/fifo"
    for out in dir fifo dir/; do (call $name "$TMPDIR/$out"; echo "$name $out $? ${FIRST-unset}"); done
    [[ -d "$TMPDIR/dir" && -p "$TMPDIR/fifo" ]] && echo "$name kept"
    rm -r "${TMPDIR:?}/dir" "${TMPDIR:?}/fifo"
    (call $name "$TMPDIR/out.env"; echo "$name file $? $LAST")
    rm -f "${TMPDIR:?}/out.env"
    (call $name "$TMPDIR/new/out.env"; echo "$name new-directory $? ${FIRST+set}")
done
SH
run api.sh "$S/host.json" "$S/two.map"
refused_flags() { local flag; for flag in -r -i -l -u -a; do shows "$1 $flag 2 unset" || return 1; done; }
for name in export apply; do
    is "hwprofile_$name: a variable that would change or run the value is refused" \
        'refused_flags $name && ! shows "$name ran the value"'
    is "... and so is a target that is not a regular file" \
        'shows "$name dir 2 unset" && shows "$name fifo 2 unset" && shows "$name dir/ 2 unset" && shows "$name kept"'
    is "... but a regular file is written" 'shows "$name file 0 x[\$(touch pwned)]"'
done
is "only hwprofile_apply_env creates a missing directory, as documented" \
    'shows "export new-directory 2 " && shows "apply new-directory 0 set"'
finish
