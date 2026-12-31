#!/usr/bin/env bash
# Lenovo Legion 9 18IAX10 SMBIOS profile: host identity and DIMM overrides.
#
# The profile must keep the host's DMI strings (including the leading space
# in the board version) and use the configured system/board/chassis serials
# and per-DIMM serials/locators. Existing profiles must keep deriving their
# serials from the seed.
source "$(dirname "$0")/sandbox.sh"
install_copy lib/common.sh lib/identity.sh modules/10-smbios-hardening.sh \
    scripts/extract_smbios_tables.py

envf="$H/opt/stealthvm/smbios-overrides.env"
args="$H/opt/stealthvm/smbios-extra-args.xml"
qemu="$H/fake-qemu"
stock_qemu="$H/stock-qemu"
printf '%s\n' '#!/bin/sh' '# socket-designation processor-characteristics' >"$qemu"
printf '%s\n' '#!/bin/sh' '# stock qemu' >"$stock_qemu"
chmod 755 "$qemu" "$stock_qemu"

config() {
    printf '%s\n' \
        'VM_NAME=vm' \
        'VM_RAM=16' \
        "SMBIOS_PROFILE=${1:-lenovo_legion_9_18iax10}" \
        "STEALTHVM_QEMU_BIN=${2:-$qemu}" \
        'SMBIOS_SEED=test-seed' \
        'SMBIOS_SYS_UUID=11111111-2222-4333-8444-555555555555' \
        'SMBIOS_SYS_SERIAL=PFSYS0001' \
        'SMBIOS_BOARD_SERIAL=PFBRD0001' \
        'SMBIOS_CHASSIS_SERIAL=PFCHS0001' >"$R/stealthvm.conf"
}

config
run modules/10-smbios-hardening.sh
is "the Lenovo Legion 9 profile runs" '[[ $rc == 0 ]]'
is "the profile name is recorded" \
    'grep -q "^SMBIOS_PROFILE_ACTIVE=\"lenovo_legion_9_18iax10\"$" "$envf"'
is "the host system identity is emitted" \
    'grep -q "^SMBIOS_SYS_MANUFACTURER=\"LENOVO\"$" "$envf" &&
     grep -q "^SMBIOS_SYS_PRODUCT=\"83EY\"$" "$envf" &&
     grep -q "^SMBIOS_SYS_VERSION=\"Legion 9 18IAX10\"$" "$envf" &&
     grep -q "^SMBIOS_SYS_SKU=\"LENOVO_MT_83EY_BU_idea_FM_Legion 9 18IAX10\"$" "$envf"'
is "the board version keeps the host's leading space" \
    'grep -q "type=2,.*version= NO DPK," "$args" && grep -q "^SMBIOS_BOARD_ASSET=\"NO Asset Tag\"$" "$envf"'
is "the configured serials replace the seed-derived serials" \
    'grep -q "^SMBIOS_SYS_SERIAL=\"PFSYS0001\"$" "$envf" &&
     grep -q "^SMBIOS_BOARD_SERIAL=\"PFBRD0001\"$" "$envf" &&
     grep -q "^SMBIOS_CHASSIS_SERIAL=\"PFCHS0001\"$" "$envf"'
is "the profile emits both host DIMM serials and locators" \
    'grep -q "type=17,.*serial=33E54876,.*" "$args" &&
     grep -q "type=17,.*serial=33E54711,.*" "$args" &&
     grep -q "type=17,loc_pfx=Controller0-ChannelA-DIMM1," "$args" &&
     grep -q "type=17,loc_pfx=Controller0-ChannelB-DIMM1," "$args" &&
     [[ $(grep -c "value=.type=17," "$args") -eq 2 ]]'
is "the host CPU version and 24-core counts are emitted" \
    'grep -q "^SMBIOS_CPU_VERSION=\"Intel(R) Core(TM) Ultra 9 275HX\"$" "$envf" &&
     grep -q "Core Count: 24" "$H/opt/stealthvm/smbios-dmidecode.txt" &&
     grep -q "Thread Count: 24" "$H/opt/stealthvm/smbios-dmidecode.txt"'
is "the host processor family, ID and speeds are emitted" \
    'grep -q "type=4,.*processor-family=8087" "$args" &&
     grep -q "processor-id=0xBFEBFBFF000C0662" "$args" &&
     grep -q "max-speed=8500,current-speed=4554" "$args" &&
     grep -q "Processor ID: 0xBFEBFBFF000C0662" "$H/opt/stealthvm/smbios-dmidecode.txt"'
is "the patched QEMU receives every exact Type 4 field" \
    'grep -q "socket-designation=U3E1" "$args" &&
     grep -q "voltage=0x8A" "$args" &&
     grep -q "external-clock=100" "$args" &&
     grep -q "processor-upgrade=0x56" "$args" &&
     grep -q "l1-cache-handle=0x000A" "$args" &&
     grep -q "l2-cache-handle=0x000B" "$args" &&
     grep -q "l3-cache-handle=0x000C" "$args" &&
     grep -q "processor-characteristics=0xEC" "$args"'
is "the QEMU Type 4 fidelity patch ships the exact-field options" \
    'grep -q "socket-designation" "$ROOT/patches/qemu-smbios/v2-type4-fidelity.patch" &&
     grep -q "voltage" "$ROOT/patches/qemu-smbios/v2-type4-fidelity.patch" &&
     grep -q "processor-characteristics" "$ROOT/patches/qemu-smbios/v2-type4-fidelity.patch"'
is "module 09 applies the QEMU Type 4 fidelity patch unconditionally" \
    'grep -q "v2-type4-fidelity.patch.*\"-\"" "$ROOT/modules/09-qemu-acpi-hardening.sh"'
is "the QEMU SMBIOS 3.6 anchor patch ships" \
    'grep -q "SMBIOS_ENTRY_POINT_TYPE_64" "$ROOT/patches/qemu-smbios/v3-smbios-36.patch" &&
     grep -q "smbios_minor_version = 6" "$ROOT/patches/qemu-smbios/v3-smbios-36.patch"'
is "module 09 applies the SMBIOS 3.6 anchor patch unconditionally" \
    'grep -q "v3-smbios-36.patch.*\"-\"" "$ROOT/modules/09-qemu-acpi-hardening.sh"'
is "the host CPU part placeholder is emitted" \
    'grep -q "part=To Be Filled By O.E.M." "$args" &&
     grep -q "Part Number: To Be Filled By O.E.M." "$H/opt/stealthvm/smbios-dmidecode.txt"'
is "the host OEM strings are emitted" \
    'grep -q "type=11,value=Modern Preload" "$args" &&
     [[ $(grep -c "type=11,value=" "$args") -eq 1 ]]'
is "the host RAM speed and part number are emitted" \
    'grep -q "type=17,.*speed=5600" "$args" &&
     grep -q "Part Number: M425R4GA3EB0-CWMOD" "$H/opt/stealthvm/smbios-dmidecode.txt"'

config lenovo_legion_9_18iax10 "$stock_qemu"
run modules/10-smbios-hardening.sh
is "a stock QEMU does not receive unknown Type 4 options" \
    '[[ $rc == 0 ]] &&
     ! grep -q "socket-designation=" "$args" &&
     ! grep -q "processor-characteristics=" "$args"'
is "the skipped Type 4 options are reported" \
    'said "SMBIOS Type 4 전체 필드 옵션 생략"'

# The host's original SMBIOS blobs are the preferred path for the tables
# QEMU cannot reproduce faithfully (Type 4/7/16/17/19/20).
dmi="$H/sys/firmware/dmi/tables/DMI"
mkdir -p "${dmi%/*}"
python3 - "$dmi" <<'PY'
import pathlib
import struct
import sys

def table(typ, handle, length):
    raw = bytes([typ, length]) + struct.pack("<H", handle)
    raw += bytes(length - len(raw))
    return raw + b"\0\0"

blob = b"".join((
    table(4, 0x0004, 0x33),
    table(7, 0x000A, 0x1B),
    table(16, 0x0010, 0x17),
    table(17, 0x0011, 0x28),
    table(19, 0x0014, 0x1F),
    table(20, 0x0015, 0x23),
))
pathlib.Path(sys.argv[1]).write_bytes(blob)
PY

config lenovo_legion_9_18iax10 "$stock_qemu"
run modules/10-smbios-hardening.sh
is "the host raw Type 4 replaces the generated Type 4" \
    '[[ $rc == 0 ]] &&
     grep -q "file=.*type4-0004.bin" "$args" &&
     ! grep -q "type=4," "$args"'
is "the host raw Type 7 and memory tables are passed through" \
    'grep -q "file=.*type7-000a.bin" "$args" &&
     grep -q "file=.*type16-0010.bin" "$args" &&
     grep -q "file=.*type17-0011.bin" "$args" &&
     grep -q "file=.*type19-0014.bin" "$args" &&
     grep -q "file=.*type20-0015.bin" "$args" &&
     ! grep -q "type=17," "$args"'
is "the host blobs are installed under /opt/stealthvm/smbios-host" \
    '[[ -s "$H/opt/stealthvm/smbios-host/type4-0004.bin" ]] &&
     [[ -s "$H/opt/stealthvm/smbios-host/type7-000a.bin" ]] &&
     [[ -s "$H/opt/stealthvm/smbios-host/type17-0011.bin" ]]'
is "the host raw mode is recorded in the overrides environment" \
    'grep -q "^SMBIOS_HOST_RAW_TYPES=\" 4 7 16 17 19 20\"$" "$envf"'

config dell_xps_15_9510
run modules/10-smbios-hardening.sh
is "an existing profile keeps seed-derived serials" \
    '[[ $rc == 0 ]] &&
     ! grep -q "^SMBIOS_SYS_SERIAL=\"PFSYS0001\"$" "$envf" &&
     ! grep -q "^SMBIOS_BOARD_SERIAL=\"PFBRD0001\"$" "$envf" &&
     ! grep -q "^SMBIOS_CHASSIS_SERIAL=\"PFCHS0001\"$" "$envf"'

finish
