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
        "VM_RAM=${3:-16}" \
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
is "Type 22 is not emitted through QEMU's unsupported field builder" \
    '! grep -q "type=22" "$args" &&
     said "SMBIOS Type 22: QEMU -smbios 필드 빌더 미지원"'
is "the validator ignores XML comments and uses the profile serial prefix" \
    'said "SMBIOS 검증 통과" &&
     ! said "placeholder 발견: QEMU" &&
     ! said "serial prefix 불일치"'

config lenovo_legion_9_18iax10 "$stock_qemu"
run modules/10-smbios-hardening.sh
is "a stock QEMU does not receive unknown Type 4 options" \
    '[[ $rc == 0 ]] &&
     ! grep -q "socket-designation=" "$args" &&
     ! grep -q "processor-characteristics=" "$args"'
is "the skipped Type 4 options are reported" \
    'said "SMBIOS Type 4 전체 필드 옵션 생략"'

# The host's original SMBIOS blobs are the preferred path for the tables
# QEMU cannot reproduce faithfully (Type 4/7/16/17/19/20/22).
dmi="$H/sys/firmware/dmi/tables/DMI"
mkdir -p "${dmi%/*}"
python3 - "$dmi" <<'PY'
import pathlib
import struct
import sys

def table(typ, handle, length, fields=(), strings=()):
    raw = bytearray(length)
    raw[0] = typ
    raw[1] = length
    struct.pack_into("<H", raw, 2, handle)
    for offset, fmt, value in fields:
        struct.pack_into(fmt, raw, offset, value)
    body = b"\0".join(s.encode() for s in strings) + b"\0\0"
    return bytes(raw) + body

def empty_type17(handle, locator, bank):
    return table(17, handle, 0x5C, fields=(
        (0x04, "H", 0x0028),
        (0x06, "H", 0xFFFE),
        (0x0E, "B", 2),
        (0x10, "B", 1),
        (0x11, "B", 2),
        (0x12, "B", 2),
    ), strings=(locator, bank))

def dimm(handle, locator, bank, serial):
    return table(17, handle, 0x5C, fields=(
        (0x04, "H", 0x0028),
        (0x06, "H", 0xFFFE),
        (0x08, "H", 0x0040),
        (0x0A, "H", 0x0040),
        (0x0C, "H", 0x7FFF),
        (0x0E, "B", 0x0D),
        (0x10, "B", 1),
        (0x11, "B", 2),
        (0x12, "B", 0x22),
        (0x13, "H", 0x0080),
        (0x15, "H", 5600),
        (0x17, "B", 3),
        (0x18, "B", 4),
        (0x19, "B", 5),
        (0x1A, "B", 6),
        (0x1B, "B", 2),
        (0x1C, "I", 32768),
        (0x20, "H", 5200),
        (0x26, "H", 1100),
        (0x28, "B", 3),
        (0x29, "H", 8),
        (0x2C, "H", 0xCE80),
        (0x3C, "Q", 32 * 1024 * 1024 * 1024),
    ), strings=(locator, bank, "Samsung", serial, "9876543210",
                "M425R4GA3EB0-CWMOD  "))

def mapped(handle, device, position):
    return table(20, handle, 0x23, fields=(
        (0x04, "I", 0),
        (0x08, "I", 0x01FFFFFF),
        (0x0C, "H", device),
        (0x0E, "H", 0x002D),
        (0x10, "B", 0xFF),
        (0x11, "B", position),
        (0x12, "B", 1),
    ))

blob = b"".join((
    table(4, 0x0004, 0x33),
    table(7, 0x000A, 0x1B),
    table(16, 0x0028, 0x17, fields=(
        (0x04, "B", 3),
        (0x05, "B", 3),
        (0x06, "B", 3),
        (0x07, "I", 64 * 1024 * 1024),
        (0x0B, "H", 0xFFFE),
        (0x0D, "H", 4),
    )),
    empty_type17(0x0029, "Controller0-ChannelA-DIMM0", "BANK 0"),
    dimm(0x002A, "Controller0-ChannelA-DIMM1", "BANK 0", "33E54876"),
    empty_type17(0x002B, "Controller0-ChannelB-DIMM0", "BANK 1"),
    dimm(0x002C, "Controller0-ChannelB-DIMM1", "BANK 1", "33E54711"),
    table(19, 0x002D, 0x1F, fields=(
        (0x04, "I", 0),
        (0x08, "I", 0x03FFFFFF),
        (0x0C, "H", 0x0028),
        (0x0E, "B", 2),
    )),
    mapped(0x002E, 0x002A, 1),
    mapped(0x002F, 0x002C, 2),
    table(22, 0x0022, 0x1A, fields=(
        (0x04, "B", 1),
        (0x05, "B", 2),
        (0x06, "B", 3),
        (0x07, "B", 4),
        (0x08, "B", 5),
        (0x09, "B", 6),
        (0x0A, "H", 9990),
        (0x0C, "H", 15520),
        (0x0F, "B", 0xFF),
        (0x15, "B", 10),
    ), strings=("Primary", "SMP", "Unknown", "621228", "Legion Battery")),
))
pathlib.Path(sys.argv[1]).write_bytes(blob)
PY

cat >"$H/check-memory-fit.py" <<'PY'
import struct
import sys
from pathlib import Path

root = Path(sys.argv[1])
expected_gib = int(sys.argv[2])
gib = 1024 ** 3

def u16(raw, offset):
    return struct.unpack_from("<H", raw, offset)[0]

def u32(raw, offset):
    return struct.unpack_from("<I", raw, offset)[0]

def u64(raw, offset):
    return struct.unpack_from("<Q", raw, offset)[0]

def blob(name):
    return (root / name).read_bytes()

# Type 16 describes the host array and must stay host-exact.
t16 = blob("type16-0028.bin")
assert u32(t16, 0x07) == 64 * 1024 * 1024
assert u16(t16, 0x0D) == 4

devices = sorted(root.glob("type17-*.bin"))
assert len(devices) == 4
total = 0
populated = 0
for path in devices:
    raw = path.read_bytes()
    size = u16(raw, 0x0C)
    if size == 0:
        assert u64(raw, 0x3C) == 0
        assert b"Samsung" not in raw
        assert b"33E5" not in raw
        continue
    if size == 0x7FFF:
        size_bytes = u32(raw, 0x1C) * 1024 * 1024
    else:
        size_bytes = size * 1024 * 1024
    assert u64(raw, 0x3C) == size_bytes
    total += size_bytes
    populated += 1
assert total == expected_gib * gib

t19 = blob("type19-002d.bin")
assert u32(t19, 0x04) == 0
assert u32(t19, 0x08) == expected_gib * 1024 * 1024 - 1
assert t19[0x0E] == populated

mappings = sorted(root.glob("type20-*.bin"))
assert len(mappings) == populated
mapped = 0
for path in mappings:
    raw = path.read_bytes()
    mapped += u32(raw, 0x08) - u32(raw, 0x04) + 1
    if populated == 1:
        assert raw[0x11] == 0
        assert raw[0x12] == 0
assert mapped == expected_gib * 1024 * 1024
PY

config lenovo_legion_9_18iax10 "$stock_qemu" 32
run modules/10-smbios-hardening.sh
is "the host raw Type 4 replaces the generated Type 4" \
    '[[ $rc == 0 ]] &&
     grep -q "file=.*type4-0004.bin" "$args" &&
     ! grep -q "type=4," "$args"'
is "the host raw Type 7, memory, and Type 22 tables are passed through" \
    'grep -q "file=.*type7-000a.bin" "$args" &&
     grep -q "file=.*type16-0028.bin" "$args" &&
     grep -q "file=.*type17-002a.bin" "$args" &&
     grep -q "file=.*type19-002d.bin" "$args" &&
     grep -q "file=.*type20-002e.bin" "$args" &&
     grep -q "file=.*type22-0022.bin" "$args" &&
     ! grep -q "type20-002f.bin" "$args" &&
     ! grep -q "type=22," "$args" &&
     ! grep -q "type=17," "$args"'
is "the host blobs are installed under /opt/stealthvm/smbios-host" \
    '[[ -s "$H/opt/stealthvm/smbios-host/type4-0004.bin" ]] &&
     [[ -s "$H/opt/stealthvm/smbios-host/type7-000a.bin" ]] &&
     [[ -s "$H/opt/stealthvm/smbios-host/type16-0028.bin" ]] &&
     [[ -s "$H/opt/stealthvm/smbios-host/type22-0022.bin" ]]'
is "the host raw mode is recorded in the overrides environment" \
    'grep -q "^SMBIOS_HOST_RAW_TYPES=\" 4 7 16 17 19 20 22\"$" "$envf"'
is "the memory inventory is fitted to the configured 32 GiB" \
    'python3 "$H/check-memory-fit.py" "$H/opt/stealthvm/smbios-host" 32'

config lenovo_legion_9_18iax10 "$stock_qemu" 16
run modules/10-smbios-hardening.sh
is "the same host inventory follows a different VM_RAM" \
    '[[ $rc == 0 ]] &&
     python3 "$H/check-memory-fit.py" "$H/opt/stealthvm/smbios-host" 16'

config dell_xps_15_9510
run modules/10-smbios-hardening.sh
is "an existing profile keeps seed-derived serials" \
    '[[ $rc == 0 ]] &&
     ! grep -q "^SMBIOS_SYS_SERIAL=\"PFSYS0001\"$" "$envf" &&
     ! grep -q "^SMBIOS_BOARD_SERIAL=\"PFBRD0001\"$" "$envf" &&
     ! grep -q "^SMBIOS_CHASSIS_SERIAL=\"PFCHS0001\"$" "$envf"'

# R25: host DMI serials are opt-in; when enabled they replace seed/configured
# serials, and an unusable host value keeps the current serial.
mkdir -p "$H/sys/class/dmi/id"
printf 'HOSTSYS0001\n' >"$H/sys/class/dmi/id/product_serial"
printf 'HOSTBRD0001\n' >"$H/sys/class/dmi/id/board_serial"
printf 'HOSTCHS0001\n' >"$H/sys/class/dmi/id/chassis_serial"

config dell_xps_15_9510
printf 'SMBIOS_USE_HOST_SERIALS=true\n' >>"$R/stealthvm.conf"
run modules/10-smbios-hardening.sh
is "enabled host DMI serials replace seed-derived values" \
    '[[ $rc == 0 ]] &&
     grep -q "^SMBIOS_SYS_SERIAL=\"HOSTSYS0001\"$" "$envf" &&
     grep -q "^SMBIOS_BOARD_SERIAL=\"HOSTBRD0001\"$" "$envf" &&
     grep -q "^SMBIOS_CHASSIS_SERIAL=\"HOSTCHS0001\"$" "$envf"'

config lenovo_legion_9_18iax10
printf 'SMBIOS_USE_HOST_SERIALS=true\n' >>"$R/stealthvm.conf"
run modules/10-smbios-hardening.sh
is "enabled host DMI serials replace configured SMBIOS serials" \
    '[[ $rc == 0 ]] &&
     grep -q "^SMBIOS_SYS_SERIAL=\"HOSTSYS0001\"$" "$envf" &&
     grep -q "^SMBIOS_BOARD_SERIAL=\"HOSTBRD0001\"$" "$envf" &&
     grep -q "^SMBIOS_CHASSIS_SERIAL=\"HOSTCHS0001\"$" "$envf"'

config dell_xps_15_9510
run modules/10-smbios-hardening.sh
is "host DMI serials are ignored unless explicitly enabled" \
    '[[ $rc == 0 ]] &&
     ! grep -q "HOSTSYS0001" "$envf" &&
     ! grep -q "HOSTBRD0001" "$envf" &&
     ! grep -q "HOSTCHS0001" "$envf"'

finish
