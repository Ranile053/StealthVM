#!/usr/bin/env bash
# Lenovo Legion 9 18IAX10 SMBIOS profile: host identity and DIMM overrides.
#
# The profile must keep the host's DMI strings (including the leading space
# in the board version) and use the configured system/board/chassis serials
# and per-DIMM serials/locators. Existing profiles must keep deriving their
# serials from the seed.
source "$(dirname "$0")/sandbox.sh"
install_copy lib/common.sh lib/identity.sh modules/10-smbios-hardening.sh

envf="$H/opt/stealthvm/smbios-overrides.env"
args="$H/opt/stealthvm/smbios-extra-args.xml"

config() {
    printf '%s\n' \
        'VM_NAME=vm' \
        'VM_RAM=16' \
        "SMBIOS_PROFILE=${1:-lenovo_legion_9_18iax10}" \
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
is "both host DIMMs keep their serials and locators" \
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
is "the host CPU part placeholder is emitted" \
    'grep -q "part=To Be Filled By O.E.M." "$args" &&
     grep -q "Part Number: To Be Filled By O.E.M." "$H/opt/stealthvm/smbios-dmidecode.txt"'
is "the host OEM strings are emitted" \
    'grep -q "type=11,value=Modern Preload" "$args" &&
     [[ $(grep -c "type=11,value=" "$args") -eq 1 ]]'
is "the host RAM speed and part number are emitted" \
    'grep -q "type=17,.*speed=5600" "$args" &&
     grep -q "Part Number: M425R4GA3EB0-CWMOD" "$H/opt/stealthvm/smbios-dmidecode.txt"'

config dell_xps_15_9510
run modules/10-smbios-hardening.sh
is "an existing profile keeps seed-derived serials" \
    '[[ $rc == 0 ]] &&
     ! grep -q "^SMBIOS_SYS_SERIAL=\"PFSYS0001\"$" "$envf" &&
     ! grep -q "^SMBIOS_BOARD_SERIAL=\"PFBRD0001\"$" "$envf" &&
     ! grep -q "^SMBIOS_CHASSIS_SERIAL=\"PFCHS0001\"$" "$envf"'

finish
