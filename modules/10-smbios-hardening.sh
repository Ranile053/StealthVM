#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════
#  모듈 10: SMBIOS 완전 하드닝 (R4 D1-smbios-full)
#  Types 0/1/2/3/4/11/17 + host raw 4/7/16/17/19/20/22
#
#  산출물:
#    /opt/stealthvm/smbios-overrides.env   (bash source — 모듈 06 가 로드)
#    /opt/stealthvm/smbios-extra-args.xml  (qemu:arg 블록 — 모듈 06 가 cat)
#    /opt/stealthvm/smbios-dmidecode.txt   (dmidecode 스타일 검증 덤프)
# ═══════════════════════════════════════════════════════════════
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$SCRIPT_DIR/lib/common.sh"
load_config "$SCRIPT_DIR/stealthvm.conf"

OUT_DIR="/opt/stealthvm"
OUT_ENV="$OUT_DIR/smbios-overrides.env"
OUT_ARGS="$OUT_DIR/smbios-extra-args.xml"
OUT_DMI="$OUT_DIR/smbios-dmidecode.txt"
HOST_SMBIOS_RAW_DIR="$OUT_DIR/smbios-host"
HOST_SMBIOS_RAW_TYPES=""
HOST_SMBIOS_RAW_FILES=()

# ── 유틸: 시드 기반 결정론적 난수 ──────────────────────────
smbios_seed() {
    if [[ -z "${SMBIOS_SEED:-}" ]]; then
        SMBIOS_SEED="$(printf '%s' "${VM_NAME:-stealthvm}" | sha256sum | cut -c1-16)"
    fi
    echo "$SMBIOS_SEED"
}

seed_hex() {
    local label="$1" bytes="$2" seed
    seed=$(smbios_seed)
    printf '%s' "${seed}:${label}" | sha256sum | cut -c1-$((bytes*2)) | tr '[:lower:]' '[:upper:]'
}

# ── 월별 프로필 선택 (SMBIOS_PROFILE 명시 시 우선) ──────────
pick_profile() {
    if [[ -n "${SMBIOS_PROFILE:-}" ]]; then
        echo "$SMBIOS_PROFILE"; return
    fi
    local month idx
    month=$(date -u +%Y%m)
    idx=$(( 10#$month % 4 ))
    case "$idx" in
        0) echo "dell_xps_15_9510" ;;
        1) echo "lenovo_thinkpad_t14_g3" ;;
        2) echo "hp_elitebook_840_g9" ;;
        3) echo "samsung_galaxybook3_pro" ;;
    esac
}

# ── 프로필 데이터 적용 ─────────────────────────────────────
apply_profile() {
    local p="$1"
    # Optional per-DIMM and serial overrides. Existing laptop profiles leave
    # these empty and keep the deterministic seed-derived identity.
    PROF_DIMM_SN_A=""; PROF_DIMM_SN_B=""
    PROF_RAM_LOC_A=""; PROF_RAM_LOC_B=""
    PROF_RAM_BANK_A=""; PROF_RAM_BANK_B=""
    PROF_USE_CONFIG_SERIALS=""
    PROF_CPU_FAMILY=""; PROF_CPU_ID=""
    PROF_CPU_TYPE4_FIDELITY=""
    PROF_CPU_VOLTAGE=""; PROF_CPU_UPGRADE=""
    PROF_CPU_L1_CACHE_HANDLE=""; PROF_CPU_L2_CACHE_HANDLE=""
    PROF_CPU_L3_CACHE_HANDLE=""; PROF_CPU_CHARACTERISTICS=""
    PROF_HOST_SMBIOS_RAW=""
    case "$p" in
    dell_xps_15_9510)
        PROF_OEM="Dell Inc."
        PROF_BIOS_VENDOR="Dell Inc."
        PROF_BIOS_VERSION="1.26.0"
        PROF_BIOS_DATE="09/14/2024"
        PROF_BIOS_SIZE="32768"
        PROF_BIOS_REL_MAJOR="1"; PROF_BIOS_REL_MINOR="26"
        PROF_EC_MAJOR="1"; PROF_EC_MINOR="4"
        PROF_SYS_MFG="Dell Inc."
        PROF_SYS_PRODUCT="XPS 15 9510"
        PROF_SYS_VERSION="1.0.0"
        PROF_SYS_FAMILY="XPS"
        PROF_SYS_SKU="0A62"
        PROF_BOARD_MFG="Dell Inc."
        PROF_BOARD_PRODUCT="0DXP1F"
        PROF_BOARD_VERSION="A00"
        PROF_BOARD_ASSET="Not Specified"
        PROF_BOARD_LOC="Part Component"
        PROF_CHASSIS_MFG="Dell Inc."
        PROF_CHASSIS_VERSION="Not Specified"
        PROF_CHASSIS_TYPE="10"
        PROF_CHASSIS_ASSET="Not Specified"
        PROF_CPU_SOCKET="U3E1"
        PROF_CPU_MFG="Intel(R) Corporation"
        PROF_CPU_VERSION="11th Gen Intel(R) Core(TM) i7-11800H @ 2.30GHz"
        PROF_CPU_MAX_MHZ="4600"
        PROF_CPU_CUR_MHZ="2300"
        PROF_CPU_EXT_CLOCK="100"
        PROF_CPU_CORE_COUNT="8"
        PROF_CPU_CORE_EN="8"
        PROF_CPU_THREAD_COUNT="16"
        PROF_CPU_PART="i7-11800H"
        PROF_RAM_MFG="Samsung"
        PROF_RAM_TYPE="26"
        PROF_RAM_FORM="13"
        PROF_RAM_SPEED="3200"
        PROF_RAM_PART="M471A2K43EB1-CWE"
        PROF_RAM_BANK_BASE="BANK"; PROF_RAM_LOC_BASE="ChannelA-DIMM"
        PROF_RAM_VOLT="1200"
        PROF_BATT_MFG="SMP"
        PROF_BATT_LOC="Primary"
        PROF_BATT_CHEM="LION"
        PROF_BATT_CAP_MWH="86000"
        PROF_BATT_DESIGN_V="11400"
        PROF_BATT_MFG_DATE="2024/03/14"
        PROF_OEM_STRINGS=("Dell System" "1[0A62]" "3[1.0]" "12[www.dell.com]" "14[1]" "15[0]")
        PROF_SN_PREFIX="$(seed_hex sn 4)"
        ;;
    lenovo_legion_9_18iax10)
        # Lenovo Legion 9 18IAX10 (83EY), BIOS RZCN32WW, Core Ultra 9 275HX.
        # Values read from the host's DMI, udev memory inventory, battery
        # sysfs and dmidecode. Root-only system/board/chassis serials and the
        # system UUID come from SMBIOS_* (or the identity store). Type 4
        # speed/family/ID and the OEM string are the host's reported values;
        # current-speed is a snapshot and moves with the host clock.
        # The host's own Type 4/7/16/17/19/20/22 blobs are preferred when
        # readable; the static fields above remain the fallback.
        PROF_HOST_SMBIOS_RAW="1"
        PROF_OEM="LENOVO"
        PROF_BIOS_VENDOR="LENOVO"
        PROF_BIOS_VERSION="RZCN32WW"
        PROF_BIOS_DATE="05/14/2025"
        PROF_BIOS_SIZE="32768"
        PROF_BIOS_REL_MAJOR="1"; PROF_BIOS_REL_MINOR="32"
        PROF_EC_MAJOR="1"; PROF_EC_MINOR="32"
        PROF_SYS_MFG="LENOVO"
        PROF_SYS_PRODUCT="83EY"
        PROF_SYS_VERSION="Legion 9 18IAX10"
        PROF_SYS_FAMILY="Legion 9 18IAX10"
        PROF_SYS_SKU="LENOVO_MT_83EY_BU_idea_FM_Legion 9 18IAX10"
        PROF_BOARD_MFG="LENOVO"
        PROF_BOARD_PRODUCT="LNVNB161216"
        PROF_BOARD_VERSION=" NO DPK"
        PROF_BOARD_ASSET="NO Asset Tag"
        PROF_BOARD_LOC="Part Component"
        PROF_CHASSIS_MFG="LENOVO"
        PROF_CHASSIS_VERSION="Legion 9 18IAX10"
        PROF_CHASSIS_TYPE="10"
        PROF_CHASSIS_ASSET="NO Asset Tag"
        PROF_CPU_SOCKET="U3E1"
        PROF_CPU_MFG="Intel(R) Corporation"
        PROF_CPU_VERSION="Intel(R) Core(TM) Ultra 9 275HX"
        PROF_CPU_FAMILY="8087"
        PROF_CPU_TYPE4_FIDELITY="1"
        PROF_CPU_MAX_MHZ="8500"
        PROF_CPU_CUR_MHZ="4554"
        PROF_CPU_EXT_CLOCK="100"
        PROF_CPU_VOLTAGE="0x8A"
        PROF_CPU_UPGRADE="0x56"
        PROF_CPU_L1_CACHE_HANDLE="0x000A"
        PROF_CPU_L2_CACHE_HANDLE="0x000B"
        PROF_CPU_L3_CACHE_HANDLE="0x000C"
        PROF_CPU_CHARACTERISTICS="0xEC"
        PROF_CPU_CORE_COUNT="24"
        PROF_CPU_CORE_EN="24"
        PROF_CPU_THREAD_COUNT="24"
        PROF_CPU_PART="To Be Filled By O.E.M."
        PROF_CPU_ID="0xBFEBFBFF000C0662"
        PROF_RAM_MFG="Samsung"
        PROF_RAM_TYPE="34"
        PROF_RAM_FORM="13"
        PROF_RAM_SPEED="5600"
        PROF_RAM_PART="M425R4GA3EB0-CWMOD"
        PROF_RAM_BANK_BASE="BANK"; PROF_RAM_LOC_BASE="Controller0-ChannelA-DIMM"
        PROF_RAM_LOC_A="Controller0-ChannelA-DIMM1"
        PROF_RAM_LOC_B="Controller0-ChannelB-DIMM1"
        PROF_RAM_BANK_A="BANK 0"
        PROF_RAM_BANK_B="BANK 1"
        PROF_RAM_VOLT="1100"
        PROF_BATT_MFG="SMP"
        PROF_BATT_LOC="Primary"
        PROF_BATT_CHEM="LION"
        PROF_BATT_CAP_MWH="99900"
        PROF_BATT_DESIGN_V="15520"
        PROF_BATT_MFG_DATE="Unknown"
        PROF_OEM_STRINGS=("Modern Preload")
        PROF_SN_PREFIX="PF"
        PROF_DIMM_SN_A="33E54876"
        PROF_DIMM_SN_B="33E54711"
        PROF_USE_CONFIG_SERIALS="1"
        ;;
    lenovo_thinkpad_t14_g3)
        PROF_OEM="LENOVO"
        PROF_BIOS_VENDOR="LENOVO"
        PROF_BIOS_VERSION="R23ET75W (1.50 )"
        PROF_BIOS_DATE="06/18/2024"
        PROF_BIOS_SIZE="16384"
        PROF_BIOS_REL_MAJOR="1"; PROF_BIOS_REL_MINOR="50"
        PROF_EC_MAJOR="1"; PROF_EC_MINOR="23"
        PROF_SYS_MFG="LENOVO"
        PROF_SYS_PRODUCT="21CF002WKR"
        PROF_SYS_VERSION="ThinkPad T14 Gen 3"
        PROF_SYS_FAMILY="ThinkPad T14 Gen 3"
        PROF_SYS_SKU="LENOVO_MT_21CF_BU_Think_FM_ThinkPad T14 Gen 3"
        PROF_BOARD_MFG="LENOVO"
        PROF_BOARD_PRODUCT="21CF002WKR"
        PROF_BOARD_VERSION="SDK0T76463 WIN"
        PROF_BOARD_ASSET="Not Available"
        PROF_BOARD_LOC="Not Available"
        PROF_CHASSIS_MFG="LENOVO"
        PROF_CHASSIS_VERSION="None"
        PROF_CHASSIS_TYPE="10"
        PROF_CHASSIS_ASSET="No Asset Information"
        PROF_CPU_SOCKET="U3E1"
        PROF_CPU_MFG="Intel(R) Corporation"
        PROF_CPU_VERSION="12th Gen Intel(R) Core(TM) i7-1260P"
        PROF_CPU_MAX_MHZ="4700"
        PROF_CPU_CUR_MHZ="2100"
        PROF_CPU_EXT_CLOCK="100"
        PROF_CPU_CORE_COUNT="12"
        PROF_CPU_CORE_EN="12"
        PROF_CPU_THREAD_COUNT="16"
        PROF_CPU_PART="i7-1260P"
        PROF_RAM_MFG="Micron Technology"
        PROF_RAM_TYPE="26"
        PROF_RAM_FORM="13"
        PROF_RAM_SPEED="3200"
        PROF_RAM_PART="8ATF2G64HZ-3G2E1"
        PROF_RAM_BANK_BASE="BANK"; PROF_RAM_LOC_BASE="Controller0-ChannelA-DIMM"
        PROF_RAM_VOLT="1200"
        PROF_BATT_MFG="Celxpert"
        PROF_BATT_LOC="Rear"
        PROF_BATT_CHEM="LION"
        PROF_BATT_CAP_MWH="52500"
        PROF_BATT_DESIGN_V="15440"
        PROF_BATT_MFG_DATE="2024/01/22"
        PROF_OEM_STRINGS=("TP-N2P" "TP-C9X" "TP-N2N" "TP-7HM")
        PROF_SN_PREFIX="PF$(seed_hex sn 3)"
        ;;
    hp_elitebook_840_g9)
        PROF_OEM="HP"
        PROF_BIOS_VENDOR="HP"
        PROF_BIOS_VERSION="U70 Ver. 01.15.00"
        PROF_BIOS_DATE="07/22/2024"
        PROF_BIOS_SIZE="32768"
        PROF_BIOS_REL_MAJOR="1"; PROF_BIOS_REL_MINOR="15"
        PROF_EC_MAJOR="72"; PROF_EC_MINOR="43"
        PROF_SYS_MFG="HP"
        PROF_SYS_PRODUCT="HP EliteBook 840 G9 Notebook PC"
        PROF_SYS_VERSION=""
        PROF_SYS_FAMILY="103C_5336AN HP EliteBook 840"
        PROF_SYS_SKU="6T1N4EA#ABN"
        PROF_BOARD_MFG="HP"
        PROF_BOARD_PRODUCT="8993"
        PROF_BOARD_VERSION="KBC Version 72.43.00"
        PROF_BOARD_ASSET="PGUVW34YZ8E0JL"
        PROF_BOARD_LOC="Base Board"
        PROF_CHASSIS_MFG="HP"
        PROF_CHASSIS_VERSION="Chassis Version"
        PROF_CHASSIS_TYPE="10"
        PROF_CHASSIS_ASSET="PGUVW34YZ8E0JL"
        PROF_CPU_SOCKET="U3E1"
        PROF_CPU_MFG="Intel(R) Corporation"
        PROF_CPU_VERSION="12th Gen Intel(R) Core(TM) i5-1245U"
        PROF_CPU_MAX_MHZ="4400"
        PROF_CPU_CUR_MHZ="1600"
        PROF_CPU_EXT_CLOCK="100"
        PROF_CPU_CORE_COUNT="10"
        PROF_CPU_CORE_EN="10"
        PROF_CPU_THREAD_COUNT="12"
        PROF_CPU_PART="i5-1245U"
        PROF_RAM_MFG="Hynix/Hyundai"
        PROF_RAM_TYPE="26"
        PROF_RAM_FORM="13"
        PROF_RAM_SPEED="3200"
        PROF_RAM_PART="HMAA2GS6AJR8N-XN"
        PROF_RAM_BANK_BASE="BANK"; PROF_RAM_LOC_BASE="Controller0-ChannelA-DIMM"
        PROF_RAM_VOLT="1200"
        PROF_BATT_MFG="333-57-H5-A"
        PROF_BATT_LOC="Primary"
        PROF_BATT_CHEM="LION"
        PROF_BATT_CAP_MWH="51000"
        PROF_BATT_DESIGN_V="11580"
        PROF_BATT_MFG_DATE="2024/02/05"
        PROF_OEM_STRINGS=("ABS 70/71 77 78" "CheckPoint" "HP ProtectTools")
        PROF_SN_PREFIX="5CD$(date -u +%y%j)"
        ;;
    samsung_galaxybook3_pro|*)
        PROF_OEM="Samsung Electronics Co., Ltd."
        PROF_BIOS_VENDOR="American Megatrends International, LLC."
        PROF_BIOS_VERSION="P15AAB.054.240620.SK"
        PROF_BIOS_DATE="06/20/2024"
        PROF_BIOS_SIZE="16384"
        PROF_BIOS_REL_MAJOR="5"; PROF_BIOS_REL_MINOR="29"
        PROF_EC_MAJOR="5"; PROF_EC_MINOR="4"
        PROF_SYS_MFG="SAMSUNG ELECTRONICS CO., LTD."
        PROF_SYS_PRODUCT="960XFG"
        PROF_SYS_VERSION="P15AAB"
        PROF_SYS_FAMILY="Galaxy Book3 Pro"
        PROF_SYS_SKU="SCAI-M-SN-A5F"
        PROF_BOARD_MFG="SAMSUNG ELECTRONICS CO., LTD."
        PROF_BOARD_PRODUCT="960XFG"
        PROF_BOARD_VERSION="SGL"
        PROF_BOARD_ASSET="Base Board Asset Tag"
        PROF_BOARD_LOC="Base Board"
        PROF_CHASSIS_MFG="SAMSUNG ELECTRONICS CO., LTD."
        PROF_CHASSIS_VERSION="P15AAB"
        PROF_CHASSIS_TYPE="10"
        PROF_CHASSIS_ASSET="No Asset Tag"
        PROF_CPU_SOCKET="U3E1"
        PROF_CPU_MFG="Intel(R) Corporation"
        PROF_CPU_VERSION="13th Gen Intel(R) Core(TM) i7-1360P"
        PROF_CPU_MAX_MHZ="5000"
        PROF_CPU_CUR_MHZ="2200"
        PROF_CPU_EXT_CLOCK="100"
        PROF_CPU_CORE_COUNT="12"
        PROF_CPU_CORE_EN="12"
        PROF_CPU_THREAD_COUNT="16"
        PROF_CPU_PART="i7-1360P"
        PROF_RAM_MFG="Samsung"
        PROF_RAM_TYPE="34"
        PROF_RAM_FORM="13"
        PROF_RAM_SPEED="5200"
        PROF_RAM_PART="M425R2GA3BB0-CQKOD"
        PROF_RAM_BANK_BASE="BANK"; PROF_RAM_LOC_BASE="Controller0-ChannelA"
        PROF_RAM_VOLT="1100"
        PROF_BATT_MFG="SDI"
        PROF_BATT_LOC="Primary"
        PROF_BATT_CHEM="LION"
        PROF_BATT_CAP_MWH="76000"
        PROF_BATT_DESIGN_V="15440"
        PROF_BATT_MFG_DATE="2024/04/02"
        PROF_OEM_STRINGS=("SECAB" "SCAI-M" "CSB-$(seed_hex csb 2)" "P15AAB")
        PROF_SN_PREFIX="$(seed_hex sn 4)"
        ;;
    esac
    PROF_ID="$p"
}

# ── UUID / 시리얼 생성 (한 시드에서 전부) ──────────────────
gen_identity() {
    SN_SYSTEM="${PROF_SN_PREFIX}$(seed_hex sys 3)"
    SN_BOARD="${PROF_SN_PREFIX}$(seed_hex brd 3)"
    SN_CHASSIS="${PROF_SN_PREFIX}$(seed_hex chs 3)"
    PROC_ID="$(seed_hex proc 8)"
    [[ -n "${PROF_CPU_ID:-}" ]] && PROC_ID="$PROF_CPU_ID"
    DIMM_SN_A="$(seed_hex dimm_a 4)"
    DIMM_SN_B="$(seed_hex dimm_b 4)"
    BATT_SN="$(seed_hex batt 3)"
    [[ -n "${PROF_DIMM_SN_A:-}" ]] && DIMM_SN_A="$PROF_DIMM_SN_A"
    [[ -n "${PROF_DIMM_SN_B:-}" ]] && DIMM_SN_B="$PROF_DIMM_SN_B"
    if [[ "${PROF_USE_CONFIG_SERIALS:-0}" == "1" ]]; then
        [[ -n "${SMBIOS_SYS_SERIAL:-}" ]] && SN_SYSTEM="$SMBIOS_SYS_SERIAL"
        [[ -n "${SMBIOS_BOARD_SERIAL:-}" ]] && SN_BOARD="$SMBIOS_BOARD_SERIAL"
        [[ -n "${SMBIOS_CHASSIS_SERIAL:-}" ]] && SN_CHASSIS="$SMBIOS_CHASSIS_SERIAL"
    fi
    # R25: prefer the real host's DMI serials over seed-generated AND
    # configured values when explicitly enabled.  The product/board/chassis
    # serials are root-readable sysfs attributes; a random "PFxxxxxx" or
    # persisted sv_persist_id value looks plausible but is not the machine the
    # SMBIOS, CPUID and ACPI persona claim to be.  Keep the current value when
    # the host has no usable serial (container, VM, permission failure, or a
    # sandbox without real sysfs).
    if [[ "${SMBIOS_USE_HOST_SERIALS:-false}" == "true" ]]; then
        local _host_serial _host_file _host_var
        for _host_var in SN_SYSTEM SN_BOARD SN_CHASSIS; do
            case "$_host_var" in
                SN_SYSTEM)  _host_file=product_serial ;;
                SN_BOARD)   _host_file=board_serial ;;
                SN_CHASSIS) _host_file=chassis_serial ;;
            esac
            _host_serial="$(sudo cat "/sys/class/dmi/id/${_host_file}" 2>/dev/null | tr -d '\r\n' || true)"
            case "${_host_serial,,}" in
                ""|none|"not specified"|"to be filled by o.e.m."|"system serial number"|default\ string)
                    : ;;
                *)
                    case "$_host_var" in
                        SN_SYSTEM)  SN_SYSTEM="$_host_serial" ;;
                        SN_BOARD)   SN_BOARD="$_host_serial" ;;
                        SN_CHASSIS) SN_CHASSIS="$_host_serial" ;;
                    esac
                    ;;
            esac
        done
        unset _host_serial _host_file _host_var
    fi
    if [[ -z "${SMBIOS_SYS_UUID:-}" ]]; then
        local h; h=$(printf '%s' "$(smbios_seed):uuid" | sha256sum | cut -c1-32)
        SMBIOS_SYS_UUID="${h:0:8}-${h:8:4}-4${h:13:3}-8${h:17:3}-${h:20:12}"
    fi
}

# ── overrides.env — 모듈 06 이 source ──────────────────────
write_env() {
    sudo mkdir -p "$OUT_DIR"
    sudo tee "$OUT_ENV" >/dev/null <<ENV
# Auto-generated by 10-smbios-hardening.sh — profile: $PROF_ID
# AR-69: stamp the owning VM so module 06 never applies one VM's SMBIOS identity
# (UUID/serials) to a DIFFERENT VM through this single shared global file.
STEALTHVM_OVERRIDES_VM="${VM_NAME:-}"
STEALTHVM_ARGS_SHA256="$args_sha256"
SMBIOS_BIOS_VENDOR="$PROF_BIOS_VENDOR"
SMBIOS_BIOS_VERSION="$PROF_BIOS_VERSION"
SMBIOS_BIOS_DATE="$PROF_BIOS_DATE"
SMBIOS_SYS_MANUFACTURER="$PROF_SYS_MFG"
SMBIOS_SYS_PRODUCT="$PROF_SYS_PRODUCT"
SMBIOS_SYS_VERSION="$PROF_SYS_VERSION"
SMBIOS_SYS_SERIAL="$SN_SYSTEM"
SMBIOS_SYS_UUID="$SMBIOS_SYS_UUID"
SMBIOS_SYS_FAMILY="$PROF_SYS_FAMILY"
SMBIOS_SYS_SKU="$PROF_SYS_SKU"
SMBIOS_BOARD_MANUFACTURER="$PROF_BOARD_MFG"
SMBIOS_BOARD_PRODUCT="$PROF_BOARD_PRODUCT"
SMBIOS_BOARD_VERSION="$PROF_BOARD_VERSION"
SMBIOS_BOARD_SERIAL="$SN_BOARD"
SMBIOS_BOARD_ASSET="$PROF_BOARD_ASSET"
SMBIOS_BOARD_LOCATION="$PROF_BOARD_LOC"
SMBIOS_CHASSIS_MANUFACTURER="$PROF_CHASSIS_MFG"
SMBIOS_CHASSIS_VERSION="$PROF_CHASSIS_VERSION"
SMBIOS_CHASSIS_SERIAL="$SN_CHASSIS"
SMBIOS_CHASSIS_TYPE="$PROF_CHASSIS_TYPE"
SMBIOS_CHASSIS_ASSET="$PROF_CHASSIS_ASSET"
SMBIOS_CPU_MANUFACTURER="$PROF_CPU_MFG"
SMBIOS_CPU_VERSION="$PROF_CPU_VERSION"
SMBIOS_PROFILE_ACTIVE="$PROF_ID"
SMBIOS_HOST_RAW_TYPES="$HOST_SMBIOS_RAW_TYPES"
ENV
    log_ok "env 생성: $OUT_ENV"
}

# ── Type 별 -smbios qemu:arg XML 조각 ──────────────────────
xml_arg() { echo "      <qemu:arg value='-smbios'/>"; echo "      <qemu:arg value='$1'/>"; }

# SV-036: QEMU QemuOpts parses a literal ',' as the separator between
# key=value pairs, so a comma inside a value (e.g. "SAMSUNG ELECTRONICS CO.,
# LTD." or "American Megatrends International, LLC.") silently truncates the
# field and corrupts every pair after it. A literal comma in a value must be
# doubled (',,'). Apply to all free-text -smbios field values below.
smbios_esc() { printf '%s' "${1-}" | sed 's/,/,,/g'; }

# The v2 qemu-smbios patch adds optional -smbios type=4 fields that stock
# QEMU rejects as unknown options. Detect the patched binary before emitting
# them: the option names are QemuOptDesc string literals in the binary.
qemu_type4_fidelity_supported() {
    local bin="${STEALTHVM_QEMU_BIN:-}"
    [[ -n "$bin" && -x "$bin" ]] || return 1
    grep -aq -- 'socket-designation' "$bin" 2>/dev/null || return 1
    grep -aq -- 'processor-characteristics' "$bin" 2>/dev/null || return 1
}

# Read the host's own SMBIOS tables through QEMU's existing -smbios file=
# interface.  This is used for the tables where QEMU's generated version
# cannot represent the host faithfully: Type 4 (51-byte layout, Thread
# Enabled, exact handles), Type 7 cache information, the Type 16/17/19/20
# memory inventory, and Type 22 portable battery.  The memory inventory is
# fitted to VM_RAM when possible, because the guest cannot use more RAM than
# the VM actually has; Type 16's maximum capacity and slot count stay
# host-exact.  The static profile values remain the fallback.
prepare_host_smbios_raw() {
    HOST_SMBIOS_RAW_TYPES=""
    HOST_SMBIOS_RAW_FILES=()
    [[ "${PROF_HOST_SMBIOS_RAW:-0}" == "1" ]] || return 0

    local dmi=/sys/firmware/dmi/tables/DMI
    local tmp
    tmp="$(mktemp -d)" || { log_warn "SMBIOS 임시 디렉터리 생성 실패 — 정적 프로필 값으로 폴백"; return 0; }
    if ! sudo cat "$dmi" >"$tmp/DMI" 2>/dev/null; then
        log_warn "호스트 SMBIOS DMI 테이블을 읽을 수 없음 — 정적 프로필 값으로 폴백"
        rm -rf "$tmp"
        return 0
    fi
    local -a extract_args=("$tmp/DMI" "$tmp" 4 7 16 17 19 20 22)
    if [[ "${VM_RAM:-}" =~ ^[1-9][0-9]*$ ]]; then
        extract_args+=(--ram-gib "$VM_RAM")
    else
        log_warn "VM_RAM이 비어 있거나 숫자가 아님 — 호스트 메모리 테이블을 VM RAM에 맞추지 않음"
    fi
    if ! python3 "$SCRIPT_DIR/scripts/extract_smbios_tables.py" \
            "${extract_args[@]}" >/dev/null 2>&1; then
        log_warn "호스트 SMBIOS 테이블 추출 실패 — 정적 프로필 값으로 폴백"
        rm -rf "$tmp"
        return 0
    fi
    local -a extracted=("$tmp"/type*.bin)
    if [[ ! -e "${extracted[0]}" ]]; then
        log_warn "호스트 SMBIOS 테이블에서 필요한 타입을 찾지 못함 — 정적 프로필 값으로 폴백"
        rm -rf "$tmp"
        return 0
    fi
    if ! sudo mkdir -p "$HOST_SMBIOS_RAW_DIR"; then
        log_warn "호스트 SMBIOS 원본 저장 디렉터리 생성 실패 — 정적 프로필 값으로 폴백"
        rm -rf "$tmp"
        return 0
    fi
    local old
    for old in "$HOST_SMBIOS_RAW_DIR"/type*.bin; do
        if [[ -e "$old" ]]; then sudo rm -f "$old"; fi
    done
    local f
    for f in "${extracted[@]}"; do
        if ! sudo install -m 0644 "$f" "$HOST_SMBIOS_RAW_DIR/"; then
            log_warn "호스트 SMBIOS 원본 테이블 설치 실패 — 정적 프로필 값으로 폴백"
            rm -rf "$tmp"
            return 0
        fi
    done
    shopt -s nullglob
    local -a installed=("$HOST_SMBIOS_RAW_DIR"/type*.bin)
    shopt -u nullglob
    HOST_SMBIOS_RAW_FILES=("${installed[@]}")
    local type
    for type in 4 7 16 17 19 20 22; do
        if compgen -G "$HOST_SMBIOS_RAW_DIR/type${type}-*.bin" >/dev/null; then
            HOST_SMBIOS_RAW_TYPES+=" $type"
        fi
    done
    log_info "호스트 SMBIOS 원본 테이블 사용:${HOST_SMBIOS_RAW_TYPES:- 없음} (메모리 기준: ${VM_RAM:-미설정} GiB)"
    rm -rf "$tmp"
}

write_args() {
    sudo mkdir -p "$OUT_DIR"
    local ram_gib="${VM_RAM:-16}"
    local dimm_count=2 dimm_size=$(( ram_gib / 2 ))
    if [[ "$ram_gib" -le 8 ]]; then dimm_count=1; dimm_size="$ram_gib"; fi
    local raw_type4=0 raw_type17=0 raw_type22=0
    [[ " ${HOST_SMBIOS_RAW_TYPES:-} " == *" 4 "* ]] && raw_type4=1
    [[ " ${HOST_SMBIOS_RAW_TYPES:-} " == *" 17 "* ]] && raw_type17=1
    [[ " ${HOST_SMBIOS_RAW_TYPES:-} " == *" 22 "* ]] && raw_type22=1
    local cpu_extra=""
    local type4_fidelity=""
    if (( ! raw_type4 )); then
        [[ -n "${PROF_CPU_FAMILY:-}" ]] && cpu_extra+=",processor-family=${PROF_CPU_FAMILY}"
        [[ -n "${PROF_CPU_ID:-}" ]] && cpu_extra+=",processor-id=${PROF_CPU_ID}"
        if [[ "${PROF_CPU_TYPE4_FIDELITY:-0}" == "1" ]]; then
            if qemu_type4_fidelity_supported; then
                [[ -n "${PROF_CPU_SOCKET:-}" ]] && type4_fidelity+=",socket-designation=$(smbios_esc "${PROF_CPU_SOCKET}")"
                [[ -n "${PROF_CPU_VOLTAGE:-}" ]] && type4_fidelity+=",voltage=${PROF_CPU_VOLTAGE}"
                [[ -n "${PROF_CPU_EXT_CLOCK:-}" ]] && type4_fidelity+=",external-clock=${PROF_CPU_EXT_CLOCK}"
                [[ -n "${PROF_CPU_UPGRADE:-}" ]] && type4_fidelity+=",processor-upgrade=${PROF_CPU_UPGRADE}"
                [[ -n "${PROF_CPU_L1_CACHE_HANDLE:-}" ]] && type4_fidelity+=",l1-cache-handle=${PROF_CPU_L1_CACHE_HANDLE}"
                [[ -n "${PROF_CPU_L2_CACHE_HANDLE:-}" ]] && type4_fidelity+=",l2-cache-handle=${PROF_CPU_L2_CACHE_HANDLE}"
                [[ -n "${PROF_CPU_L3_CACHE_HANDLE:-}" ]] && type4_fidelity+=",l3-cache-handle=${PROF_CPU_L3_CACHE_HANDLE}"
                [[ -n "${PROF_CPU_CHARACTERISTICS:-}" ]] && type4_fidelity+=",processor-characteristics=${PROF_CPU_CHARACTERISTICS}"
            else
                log_warn "SMBIOS Type 4 전체 필드 옵션 생략: ${STEALTHVM_QEMU_BIN:-<unset>} 에 패치된 QEMU 옵션이 없음 (QEMU_ACPI_BUILD=true 로 빌드 후 모듈 09·10 재실행)"
            fi
        fi
    fi

    local args
    args="$(
    # Type 0 — libvirt sysinfo 가 vendor/version/date 처리하므로 release 만 보완
    xml_arg "type=0,vendor=$(smbios_esc "${PROF_BIOS_VENDOR}"),version=$(smbios_esc "${PROF_BIOS_VERSION}"),date=$(smbios_esc "${PROF_BIOS_DATE}"),release=${PROF_BIOS_REL_MAJOR}.${PROF_BIOS_REL_MINOR}"
    # Type 1 — SKU 추가
    xml_arg "type=1,manufacturer=$(smbios_esc "${PROF_SYS_MFG}"),product=$(smbios_esc "${PROF_SYS_PRODUCT}"),version=$(smbios_esc "${PROF_SYS_VERSION}"),serial=$(smbios_esc "${SN_SYSTEM}"),uuid=${SMBIOS_SYS_UUID},sku=$(smbios_esc "${PROF_SYS_SKU}"),family=$(smbios_esc "${PROF_SYS_FAMILY}")"
    # Type 2 — Asset/Location 보완
    xml_arg "type=2,manufacturer=$(smbios_esc "${PROF_BOARD_MFG}"),product=$(smbios_esc "${PROF_BOARD_PRODUCT}"),version=$(smbios_esc "${PROF_BOARD_VERSION}"),serial=$(smbios_esc "${SN_BOARD}"),asset=$(smbios_esc "${PROF_BOARD_ASSET}"),location=$(smbios_esc "${PROF_BOARD_LOC}")"
    # Type 3 — Chassis Type enum 반드시 (10=Notebook)
    xml_arg "type=3,manufacturer=$(smbios_esc "${PROF_CHASSIS_MFG}"),version=$(smbios_esc "${PROF_CHASSIS_VERSION}"),serial=$(smbios_esc "${SN_CHASSIS}"),asset=$(smbios_esc "${PROF_CHASSIS_ASSET}"),sku=$(smbios_esc "${PROF_SYS_SKU}")"
    # Type 4 — full population unless the host's own Type 4 blob is provided
    if (( raw_type4 )); then
        : # supplied as -smbios file=... below
    else
        xml_arg "type=4,sock_pfx=$(smbios_esc "${PROF_CPU_SOCKET}"),manufacturer=$(smbios_esc "${PROF_CPU_MFG}"),version=$(smbios_esc "${PROF_CPU_VERSION}"),serial=$(smbios_esc "To Be Filled By O.E.M."),asset=$(smbios_esc "To Be Filled By O.E.M."),part=$(smbios_esc "${PROF_CPU_PART}"),max-speed=${PROF_CPU_MAX_MHZ},current-speed=${PROF_CPU_CUR_MHZ}${cpu_extra}${type4_fidelity}"
    fi
    # Type 11 — OEM Strings (value= 하나당 문자열 하나; 콤마는 ',,' 로 이스케이프해 보존)
    local oem_val
    for oem_val in "${PROF_OEM_STRINGS[@]}"; do
        xml_arg "type=11,value=$(smbios_esc "${oem_val}")"
    done
    # Type 17 — QEMU's generated table is used only when the host's raw
    # Type 16/17/19/20 memory inventory is unavailable.
    if (( ! raw_type17 )); then
        local i
        for ((i=0; i<dimm_count; i++)); do
            local loc bank sn
            if (( i == 0 )); then sn="$DIMM_SN_A"; else sn="$DIMM_SN_B"; fi
            if (( i == 0 )); then
                loc="${PROF_RAM_LOC_A:-${PROF_RAM_LOC_BASE}-0}"
                bank="${PROF_RAM_BANK_A:-${PROF_RAM_BANK_BASE}-0}"
            else
                loc="${PROF_RAM_LOC_B:-${PROF_RAM_LOC_BASE}-1}"
                bank="${PROF_RAM_BANK_B:-${PROF_RAM_BANK_BASE}-1}"
            fi
            # SV-036 / F4: comma-escape every free-text value (loc_pfx/bank/
            # manufacturer/serial/asset/part); speed is numeric so it is left raw.
            xml_arg "type=17,loc_pfx=$(smbios_esc "${loc}"),bank=$(smbios_esc "${bank}"),manufacturer=$(smbios_esc "${PROF_RAM_MFG}"),serial=$(smbios_esc "${sn}"),asset=$(smbios_esc "${PROF_RAM_PART}"),part=$(smbios_esc "${PROF_RAM_PART}"),speed=${PROF_RAM_SPEED}"
        done
    fi
    # Type 22 — QEMU's -smbios field parser has no Type 22 builder and aborts
    # the domain with "Don't know how to build fields for SMBIOS type 22".
    # A host Type 22 blob is passed through -smbios file= below when available;
    # otherwise the type is omitted.  Never emit type=22 fields.
    # Host-original blobs for the tables QEMU cannot reproduce faithfully
    # (Type 4/7/16/17/19/20/22).  QEMU's own table builders skip a type when a
    # binary blob for that type was loaded, so the static Type 4/17 arguments
    # above are omitted whenever the host blobs are present.
    if (( ${#HOST_SMBIOS_RAW_FILES[@]} > 0 )); then
        local raw_file
        for raw_file in "${HOST_SMBIOS_RAW_FILES[@]}"; do
            xml_arg "file=$raw_file"
        done
    fi
    # Type 8/9 는 QEMU -smbios 가 미지원. OVMF SMBIOS 제너레이터 패치가 필요 (모듈 03 확장).
    echo "      <!-- R4 note: Type 7 은 호스트 원본 blob, Type 8/9 는 QEMU -smbios 미지원 -->"
    )"
    if [[ "$PROF_CHASSIS_TYPE" =~ ^(9|10|14)$ ]] && (( ! raw_type22 )); then
        log_warn "SMBIOS Type 22: QEMU -smbios 필드 빌더 미지원 — 호스트 raw Type 22가 없어 생략"
    fi
    args_sha256="$(printf '%s' "$args" | sha256sum | cut -d' ' -f1)"
    printf '%s\n' "$args" | sudo tee "$OUT_ARGS" >/dev/null
    log_ok "qemu:arg 조각 생성: $OUT_ARGS"
}

# ── dmidecode 스타일 검증 덤프 ─────────────────────────────
write_dmi_dump() {
    sudo tee "$OUT_DMI" >/dev/null <<DMI
# dmidecode-style emulated dump — profile: $PROF_ID
# host raw SMBIOS tables:${HOST_SMBIOS_RAW_TYPES:- none}
Handle 0x0000, DMI type 0, BIOS Information
    Vendor: $PROF_BIOS_VENDOR
    Version: $PROF_BIOS_VERSION
    Release Date: $PROF_BIOS_DATE
    ROM Size: $PROF_BIOS_SIZE kB
    BIOS Revision: ${PROF_BIOS_REL_MAJOR}.${PROF_BIOS_REL_MINOR}
    Firmware Revision: ${PROF_EC_MAJOR}.${PROF_EC_MINOR}

Handle 0x0001, DMI type 1, System Information
    Manufacturer: $PROF_SYS_MFG
    Product Name: $PROF_SYS_PRODUCT
    Version: $PROF_SYS_VERSION
    Serial Number: $SN_SYSTEM
    UUID: $SMBIOS_SYS_UUID
    SKU Number: $PROF_SYS_SKU
    Family: $PROF_SYS_FAMILY

Handle 0x0002, DMI type 2, Base Board Information
    Manufacturer: $PROF_BOARD_MFG
    Product Name: $PROF_BOARD_PRODUCT
    Version: $PROF_BOARD_VERSION
    Serial Number: $SN_BOARD
    Asset Tag: $PROF_BOARD_ASSET
    Location In Chassis: $PROF_BOARD_LOC

Handle 0x0003, DMI type 3, Chassis Information
    Manufacturer: $PROF_CHASSIS_MFG
    Type: $PROF_CHASSIS_TYPE (10=Notebook, 9=Laptop, 14=Sub-Notebook)
    Version: $PROF_CHASSIS_VERSION
    Serial Number: $SN_CHASSIS
    Asset Tag: $PROF_CHASSIS_ASSET

Handle 0x0004, DMI type 4, Processor Information
    Socket Designation: $PROF_CPU_SOCKET
    Manufacturer: $PROF_CPU_MFG
    Version: $PROF_CPU_VERSION
    Max Speed: $PROF_CPU_MAX_MHZ MHz
    Current Speed: $PROF_CPU_CUR_MHZ MHz
    External Clock: $PROF_CPU_EXT_CLOCK MHz
    Core Count: $PROF_CPU_CORE_COUNT
    Thread Count: $PROF_CPU_THREAD_COUNT
    Part Number: $PROF_CPU_PART
    Processor ID: $PROC_ID

Handle 0x0011, DMI type 17, Memory Device (slot 0)
    Manufacturer: $PROF_RAM_MFG
    Part Number: $PROF_RAM_PART
    Speed: $PROF_RAM_SPEED MT/s
    Serial Number: $DIMM_SN_A
    Form Factor: $PROF_RAM_FORM (13=SODIMM)
    Memory Type: $PROF_RAM_TYPE (26=DDR4, 34=DDR5)

Handle 0x0022, DMI type 22, Portable Battery
    Location: $PROF_BATT_LOC
    Manufacturer: $PROF_BATT_MFG
    Manufacture Date: $PROF_BATT_MFG_DATE
    Serial Number: $BATT_SN
    Design Capacity: $PROF_BATT_CAP_MWH mWh
    Design Voltage: $PROF_BATT_DESIGN_V mV
    Chemistry: $PROF_BATT_CHEM
DMI
    log_ok "dmidecode 스타일 덤프: $OUT_DMI"
}

# ── 검증 (placeholder 스캔 + 필수 필드 확인) ──────────────
validate_smbios() {
    log_step "SMBIOS 검증"
    local fail=0
    local blocklist=("Default string" "To be filled by O.E.M." "System manufacturer" "System Product Name" "00000000" "QEMU" "Bochs" "OVMF" "SeaBIOS" "innotek")
    for pat in "${blocklist[@]}"; do
        # To Be Filled By O.E.M. (대소문자 다름) 은 Dell/Lenovo Type 4 기본값이라 허용
        if [[ "$pat" == "To be filled by O.E.M." ]]; then continue; fi
        if sudo grep -hE "$pat" "$OUT_ENV" "$OUT_ARGS" 2>/dev/null \
                | grep -vE '^[[:space:]]*(#|<!--)' | grep -q .; then
            log_warn "placeholder 발견: $pat"
            fail=1
        fi
    done
    [[ "$PROF_CHASSIS_TYPE" =~ ^(9|10|14)$ ]] || { log_err "Chassis Type 비노트북: $PROF_CHASSIS_TYPE"; fail=1; }
    [[ -n "$SN_SYSTEM" && -n "$SN_BOARD" && -n "$SN_CHASSIS" ]] || { log_err "serial 비어 있음"; fail=1; }
    local prefix="${PROF_SN_PREFIX:-}"
    if [[ -n "$prefix" &&
          "${SN_SYSTEM:0:${#prefix}}" == "$prefix" &&
          "${SN_BOARD:0:${#prefix}}" == "$prefix" &&
          "${SN_CHASSIS:0:${#prefix}}" == "$prefix" ]]; then
        log_ok "serial prefix 일치: $prefix"
    else
        log_warn "serial prefix 불일치 — OEM 추적 시 의심"
    fi
    if [[ "$PROF_CPU_CUR_MHZ" == "2000" ]]; then
        log_err "CPU current-speed=2000 — QEMU 기본값, 교정 필요"; fail=1
    fi
    if [[ $fail -eq 0 ]]; then
        log_ok "SMBIOS 검증 통과"
    else
        log_warn "SMBIOS 검증 경고 — 상단 로그 확인"
    fi
    return $fail
}

main() {
    log_step "SMBIOS 완전 하드닝 (R4 D1-smbios-full)"
    local profile; profile=$(pick_profile)
    log_info "프로필: $profile"
    apply_profile "$profile"
    gen_identity
    prepare_host_smbios_raw
    local args_sha256
    write_args
    write_env
    write_dmi_dump
    validate_smbios || true
    echo
    log_info "다음 단계: 06-xml-generate.sh (overrides.env + extra-args.xml 자동 반영)"
}

main "$@"
