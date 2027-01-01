#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════
#  모듈 06: 안티디텍트 libvirt XML 생성기 (핵심 모듈)
#  모든 VM 탐지 벡터를 차단하는 완전한 도메인 XML 생성
#
#  R4 통합:
#   • D1-smbios-full    : /opt/stealthvm/smbios-overrides.env + smbios-extra-args.xml
#   • D2-cpuid-deep     : 11-cpuid-hardening preflight + <cpu> + qemu:commandline
#   • D3-mac-virtio     : /opt/stealthvm/nic-hardening.conf + virtio 블랙리스트
#   • D4-tpm-timing     : TPM PCR banks (SHA1+SHA256+SHA384) + overcommit cpu-pm=on
# ═══════════════════════════════════════════════════════════════
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$SCRIPT_DIR/lib/common.sh"
# R23 APIC 토폴로지: SKU 레지스트리(단일 진실 원천). module 11 preflight 와 동일 판단.
source "$SCRIPT_DIR/lib/sku-topology.sh"
load_config "$SCRIPT_DIR/stealthvm.conf"
source "$SCRIPT_DIR/lib/resource-checks.sh"
check_cpu_placement
check_page_size
[[ "${VM_NAME:-}" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]*$ ]] || die "안전하지 않은 VM_NAME"
stealthvm_check_topology
stealthvm_resolve_vm_uuid create

# ── 공유 산출물 읽기 ────────────────────────────────────────
# 0 = 읽을 수 있는 파일, 1 = 없음. 있는데 읽을 수 없거나 유무를 알 수 없으면 중단한다.
# 모듈 00 은 profile-env 를 0600 root 로 만든다. 일반 사용자로 실행했을 때 이것을
# "없음"으로 보면 예제 기본값으로 만든 XML 이 조용히 나온다.
shared_file_readable() {
    local file="$1" dir
    if [[ -f "$file" && -r "$file" ]]; then return 0; fi
    dir="$(dirname -- "$file")"
    while [[ ! -e "$dir" && "$dir" != / && "$dir" != . ]]; do dir="$(dirname -- "$dir")"; done
    if [[ -e "$file" || -L "$file" || ! -d "$dir" || ! -x "$dir" ]]; then
        die "$file 을 읽을 수 없습니다 — 권한과 종류를 확인하거나 sudo 로 실행하세요 (없는 것으로 보지 않습니다)"
    fi
    return 1
}

# /opt/stealthvm 의 env 파일은 VM 하나의 설정으로 만들지만 이름에 VM 이 없다.
# 0 = 사용, 1 = 없음. STEALTHVM_ENV_VM="<VM_NAME>" 표시가 다른 VM 이면 중단한다.
# 표시는 선택 사항이다. 설정이 파일보다 나중에 바뀌었으면 경고만 한다.
shared_env_usable() {
    local file="$1" producer="$2" vm
    shared_file_readable "$file" || return 1
    vm="$(sed -n "s/^STEALTHVM_ENV_VM=[\"']\{0,1\}\([^\"']*\).*/\1/p" "$file" | tail -1)"
    if [[ -n "$vm" && "$vm" != "$VM_NAME" ]]; then
        die "$file 은 다른 VM('$vm')의 산출물입니다 — '$VM_NAME' 설정으로 modules/$producer 를 다시 실행하세요"
    fi
    if [[ "$SCRIPT_DIR/stealthvm.conf" -nt "$file" ]]; then
        log_warn "stealthvm.conf 가 $file 보다 나중에 바뀌었습니다 — 관련 설정을 고쳤다면 modules/$producer 를 다시 실행하세요"
    fi
}

# ── R6 D1: TSC/ARAT/HPET env (모듈 16 산출물) ───────────────
# 출처를 증명할 수 없는 주파수는 XML에 지정하지 않는다.
TSC_ENV_FILE="${TSC_ENV_FILE:-/opt/stealthvm/tsc-env}"
tsc_frequency=""
if shared_file_readable "$TSC_ENV_FILE" && read_tsc_record "$TSC_ENV_FILE"; then
    tsc_frequency=" frequency='$HOST_TSC_HZ'"
else
    log_warn "TSC 증빙 누락·만료·불일치 — 주파수 미지정, 정밀도 미검증"
    ARAT_PRESENT=1
    HPET_PRESENT=no
fi
# TIMING_FORCE_HPET is an explicit operator override; honor it even when the
# tsc-env was produced before the config changed.
case "${TIMING_FORCE_HPET:-auto}" in
    yes) HPET_PRESENT=yes ;;
    no)  HPET_PRESENT=no  ;;
esac

# ── TSX 정책: profile-env 의 effective IA32_TSX_CTRL 로 guest CPUID 정렬 ──
# /opt/stealthvm/profile-env (모듈 00 산출물, 코퍼스 유래) 의
# STEALTHVM_PROFILE_TSX_CTRL 가 단일 진실 원천. 이 값이 RTM_DISABLE(bit0)/
# TSX_CPUID_CLEAR(bit1) 를 요청하면 아래 <cpu> 에서 RTM/HLE 를 비광고한다.
# profile-env 가 없으면 conf/환경의 STEALTHVM_PROFILE_TSX_CTRL(또는 0x0)로 폴백.
# 이 파일은 모듈 00 이 0600 root:root 로 생성하는 신뢰 산출물이다(다른
# /opt/stealthvm/*-env 로드와 동일한 취급). 경로는 load_config 가 00 과 같은 값으로 정한다 (M2).
profile_env_loaded=0
if shared_env_usable "$PROFILE_ENV_FILE" 00-profile-env.sh; then
    profile_env_loaded=1
    # shellcheck disable=SC1090
    source "$PROFILE_ENV_FILE"
    log_info "profile-env 로드: profile=${STEALTHVM_PROFILE_NAME:-?} TSX_CTRL=${STEALTHVM_PROFILE_TSX_CTRL:-?}"
else
    log_warn "profile-env 없음 — 00-profile-env.sh 를 먼저 실행하세요 (STEALTHVM_PROFILE_TSX_CTRL 폴백 사용)"
fi
# effective 값(없으면 0x0=NO-OP) 과 선택적 override(auto|disable|passthrough).
: "${STEALTHVM_PROFILE_TSX_CTRL:=0x0}"
: "${STEALTHVM_GUEST_TSX_CPUID:=auto}"

# H-09: profile-env 가 없거나 이전 프로필의 것이면 STEALTHVM_PROFILE 과 다른 CPU 기능이
# 나온다. 이름은 모듈 00 처럼 코퍼스로 풀어 별칭(adl = adl-p)을 같은 프로필로 본다.
check_profile_env() {
    local corpus="$SCRIPT_DIR/templates/profile-corpus.sh" canon tsx
    [[ -n "${STEALTHVM_PROFILE:-}" ]] || return 0
    canon="$(bash "$corpus" resolve "$STEALTHVM_PROFILE")" \
        || die "STEALTHVM_PROFILE='$STEALTHVM_PROFILE' 을 해석할 수 없습니다"
    if (( profile_env_loaded )); then
        [[ "${STEALTHVM_PROFILE_NAME:-}" == "$canon" ]] \
            || die "$PROFILE_ENV_FILE 은 '${STEALTHVM_PROFILE_NAME:-?}' 프로필인데 STEALTHVM_PROFILE 은 '$canon' 입니다 — modules/00-profile-env.sh 를 다시 실행하세요"
        return 0
    fi
    # 파일이 없으면 폴백 값이 선택한 프로필의 값과 같을 때만 진행한다.
    tsx="$(bash "$corpus" env "$canon" | sed -n 's/^STEALTHVM_PROFILE_TSX_CTRL=//p')"
    (( ${tsx:-0} == STEALTHVM_PROFILE_TSX_CTRL )) \
        || die "프로필 '$canon' 의 TSX_CTRL 은 $tsx 인데 폴백 값은 $STEALTHVM_PROFILE_TSX_CTRL 입니다 — modules/00-profile-env.sh 를 먼저 실행하세요"
}
check_profile_env

# ── R6 D3: IOMMU env (모듈 18 산출물) ───────────────────────
IOMMU_ENV_FILE="${IOMMU_ENV_FILE:-/opt/stealthvm/iommu-env}"
if shared_env_usable "$IOMMU_ENV_FILE" 18-iommu-acpi.sh; then
    # shellcheck disable=SC1090
    source "$IOMMU_ENV_FILE"
    log_info "IOMMU env 로드: STEALTHVM_IOMMU_VENDOR=${STEALTHVM_IOMMU_VENDOR:-?}"
else
    log_warn "IOMMU env 없음 — 18-iommu-acpi.sh 를 먼저 실행하세요 (IOMMU 기능 생략)"
fi

# 모듈 20 의 PCI 슬롯 값은 도메인 XML 에 쓰지 않는다. 게스트 xHCI 는 02:00.0 고정이다.
if [[ -e "${PCI_TOPO_ENV_FILE:-/opt/stealthvm/pci-topology-env}" ]]; then
    log_warn "pci-topology-env 의 슬롯 값은 도메인 XML 에 적용되지 않습니다 (xHCI 는 02:00.0 고정)"
fi

# ── R23 F7: WAET 정책 env (모듈 09 산출물) ──────────────────
# modules/09-qemu-acpi-hardening.sh resolve_waet_policy() 가 operator 의
# ACPI_WAET_MODE(native|omit|keep) 를 keep/omit 로 해석해 여기에 기록한다.
# 이 값은 아래 <qemu:commandline> 안의 <qemu:env> 로 도메인(=VM)마다 주입되어
# 패치된 QEMU(v18-waet-mode)가 ACPI 빌드 시 g_getenv 로 읽는다. 파일이 없으면
# (정책 미설정) <qemu:env> 를 넣지 않으므로 업스트림 기본(WAET 방출)이 유지된다.
WAET_ENV_FILE="${WAET_ENV_FILE:-/opt/stealthvm/acpi-waet-env}"
if shared_env_usable "$WAET_ENV_FILE" 09-qemu-acpi-hardening.sh; then
    # shellcheck disable=SC1090
    source "$WAET_ENV_FILE"
    log_info "WAET env 로드: STEALTHVM_ACPI_WAET_MODE=${STEALTHVM_ACPI_WAET_MODE:-?} (policy=${STEALTHVM_ACPI_WAET_POLICY:-?})"
fi

# ── R23 F8: DMAR/IVRS IOMMU ACPI 방출 정책 env (모듈 09 산출물) ──
# resolve_iommu_acpi_policy() 가 operator 의 ACPI_DMAR_MODE / ACPI_IVRS_MODE
# (native|omit|keep) 를 각각 keep/omit 로 해석해 여기에 기록한다. 아래에서
# 도메인(VM)마다 <qemu:env> 로 주입되어 패치된 QEMU(v19-dmar-mode)가 ACPI 빌드
# 시 g_getenv 로 읽는다. 파일이 없으면(정책 미설정) 주입하지 않으므로 업스트림
# 기본(DMAR/IVRS 방출)이 유지된다.
IOMMU_ACPI_ENV_FILE="${IOMMU_ACPI_ENV_FILE:-/opt/stealthvm/acpi-iommu-env}"
if shared_env_usable "$IOMMU_ACPI_ENV_FILE" 09-qemu-acpi-hardening.sh; then
    # shellcheck disable=SC1090
    source "$IOMMU_ACPI_ENV_FILE"
    log_info "IOMMU ACPI env 로드: STEALTHVM_ACPI_DMAR_MODE=${STEALTHVM_ACPI_DMAR_MODE:-?} STEALTHVM_ACPI_IVRS_MODE=${STEALTHVM_ACPI_IVRS_MODE:-?}"
fi

# ── R23 F8: ICH9/PCH 프로파일 env (모듈 09 산출물) ──────────
# resolve_ich9_profile() 가 operator 의 ICH9_PROFILE(auto|off|<profile>) 를
# 검증된 프로파일 토큰(off | cml-h | tgl-lp | …)으로 해석해 여기에 기록한다.
# <qemu:env> 로 주입되어 패치된 QEMU(v20-ich9-profile)가 class_init 시 g_getenv
# 로 읽어 q35 ICH9 SMBus device_id 를 PCH 세대 값으로 바꾼다. 파일이 없거나
# off 면 주입하지 않으므로 stock ICH9 ID(업스트림 동일)가 유지된다.
ICH9_PROFILE_ENV_FILE="${ICH9_PROFILE_ENV_FILE:-/opt/stealthvm/ich9-profile-env}"
if shared_env_usable "$ICH9_PROFILE_ENV_FILE" 09-qemu-acpi-hardening.sh; then
    # shellcheck disable=SC1090
    source "$ICH9_PROFILE_ENV_FILE"
    log_info "ICH9 프로파일 env 로드: STEALTHVM_ICH9_PROFILE=${STEALTHVM_ICH9_PROFILE:-?} (source=${STEALTHVM_ICH9_PROFILE_SOURCE:-?})"
fi

: "${STEALTHVM_IOMMU_MODEL:=}"
: "${STEALTHVM_IOMMU_IOAPIC_DRIVER:=kvm}"
: "${STEALTHVM_IOMMU_INTREMAP:=off}"
: "${STEALTHVM_IOMMU_CACHING_MODE:=off}"
: "${STEALTHVM_IOMMU_EIM:=off}"
: "${STEALTHVM_IOMMU_DEV_IOTLB:=off}"

# ── R4 D1: SMBIOS overrides (모듈 10 산출물) ────────────────
SMBIOS_ENV="/opt/stealthvm/smbios-overrides.env"
SMBIOS_EXTRA_ARGS="/opt/stealthvm/smbios-extra-args.xml"
# AR-69: the overrides file is a single GLOBAL path with no VM in its name.
# 두 파일을 한 번씩만 읽는다. 교체 도중의 불완전한 쌍도 거부한다.
smbios_extra=""
_found=0
for _file in "$SMBIOS_ENV" "$SMBIOS_EXTRA_ARGS"; do
    if shared_file_readable "$_file"; then _found=1; fi
done
if (( _found )); then
    [[ -s "$SMBIOS_ENV" && -s "$SMBIOS_EXTRA_ARGS" ]] || die "SMBIOS 산출물 쌍 누락"
    _env="$(cat "$SMBIOS_ENV")" || die "SMBIOS env 읽기 실패"
    smbios_extra="$(cat "$SMBIOS_EXTRA_ARGS")" || die "SMBIOS 조각 읽기 실패"
    _digest="$(printf '%s' "$smbios_extra" | sha256sum | cut -d' ' -f1)"
    for _field in "STEALTHVM_OVERRIDES_VM=\"$VM_NAME\"" "SMBIOS_SYS_UUID=\"${SMBIOS_SYS_UUID:?}\"" \
                  "STEALTHVM_ARGS_SHA256=\"$_digest\""; do
        [[ "$(grep "^${_field%%=*}=" <<<"$_env")" == "$_field" ]] || die "SMBIOS 소유자/UUID/조각 불일치"
    done
    # shellcheck disable=SC1091
    source /dev/stdin <<<"$_env"
    unset _digest _field _env
fi

NIC_HARDENING_CONF="/opt/stealthvm/nic-hardening.conf"
# AR-69: same VM-ownership guard as the SMBIOS overrides — don't apply another
# VM's MAC / interface mode through this shared global file.
if shared_file_readable "$NIC_HARDENING_CONF"; then
    _nic_vm="$(sed -n 's/^STEALTHVM_NIC_VM=//p' "$NIC_HARDENING_CONF" | head -1 | tr -d '"')"
    if [[ -n "$_nic_vm" && "$_nic_vm" != "${VM_NAME:-}" ]]; then
        log_warn "NIC 하드닝 설정이 다른 VM('$_nic_vm')용 — 현재 VM 에 적용하지 않음 (AR-69). 12-nic-hardening.sh 재실행 필요"
    else
        # shellcheck disable=SC1090
        source "$NIC_HARDENING_CONF"
        [[ -z "$_nic_vm" ]] && log_warn "NIC 설정에 VM 스탬프 없음(legacy) — 현재 VM 용으로 간주 (12-nic-hardening.sh 재실행 권장, AR-69)"
    fi
fi

OUTPUT_XML="/opt/stealthvm/${VM_NAME}.xml"

# SV-030: escape the five XML predefined entities so operator-controlled
# free-text values (VM name, SMBIOS manufacturer/product/serial strings that
# can legitimately contain '&', e.g. "AT&T") cannot break the document or
# inject elements. Applied ONLY to leaf text values below — never to the
# pre-assembled XML fragments (cpupin_xml / devices_xml / smbios_extra /
# vendor_feature_frag / the iommu heredoc), which are already markup.
xml_escape() {
    # NOTE: a pure-bash ${s//&/&amp;} chain is NOT safe here -- bash 5.2+
    # enables patsub_replacement, so an unescaped '&' in the replacement
    # expands to the matched text ("<" -> "<lt;" instead of "&lt;"), which
    # would emit invalid XML. sed has deterministic semantics across bash
    # versions (& escaped as \& in the replacement; '&' rule applied first
    # so the entities it introduces are not re-escaped).
    printf '%s' "${1-}" | sed -e 's/&/\&amp;/g' \
                              -e 's/</\&lt;/g'  \
                              -e 's/>/\&gt;/g'  \
                              -e 's/"/\&quot;/g' \
                              -e "s/'/\\&apos;/g"
}

# AR-24: parse a PCI address into domain/bus/slot/func, validating each field.
# The pre-R23 code did `IFS=':.' read -r bus slot func <<<"$ADDR"`, which (a)
# silently mis-binds a full "DDDD:BB:SS.F" address (domain lands in bus, the
# leftover ".F" is appended to func) and (b) hard-codes domain='0x0000' in the
# emitted <address>, so a non-zero PCI domain could not be represented. This
# helper accepts short "BB:SS.F" and full "DDDD:BB:SS.F" forms, range-checks the
# slot (0x00-0x1f) and function (0-7), and prints "0xDDDD 0xBB 0xSS 0xF". It
# returns non-zero on a malformed address so the caller rejects it rather than
# emitting a bogus device.
_parse_pci_bdf() {
    local in="$1" dom bus slot func
    if [[ "$in" =~ ^([0-9a-fA-F]{1,4}):([0-9a-fA-F]{1,2}):([0-9a-fA-F]{1,2})\.([0-7])$ ]]; then
        dom="${BASH_REMATCH[1]}"; bus="${BASH_REMATCH[2]}"; slot="${BASH_REMATCH[3]}"; func="${BASH_REMATCH[4]}"
    elif [[ "$in" =~ ^([0-9a-fA-F]{1,2}):([0-9a-fA-F]{1,2})\.([0-7])$ ]]; then
        dom="0000"; bus="${BASH_REMATCH[1]}"; slot="${BASH_REMATCH[2]}"; func="${BASH_REMATCH[3]}"
    else
        log_err "잘못된 PCI 주소 형식: '$in' (기대: [DDDD:]BB:SS.F, hex, func 0-7)"
        return 1
    fi
    if (( 16#$slot > 31 )); then
        log_err "PCI slot 범위 초과 (0x00-0x1f): '$in'"
        return 1
    fi
    printf '0x%04x 0x%02x 0x%02x 0x%x' "$((16#$dom))" "$((16#$bus))" "$((16#$slot))" "$((16#$func))"
}

# 두 장치가 host 의 같은 IOMMU 그룹에 있으면 성공한다. 한쪽이라도 그룹을 확인할 수 없으면(IOMMU 가 꺼져
# 있거나 장치가 없음) 같은 그룹으로 본다. STEALTHVM_HOST_ROOT 는 시험용이다.
share_iommu_group() {
    local addr dom bus slot func group=()
    for addr in "$1" "$2"; do
        read -r dom bus slot func <<< "$(_parse_pci_bdf "$addr" 2>/dev/null)"
        addr="${dom#0x}:${bus#0x}:${slot#0x}.${func#0x}"
        group+=("$(readlink -e "${STEALTHVM_HOST_ROOT:-}/sys/bus/pci/devices/$addr/iommu_group" || :)")
    done
    [[ -z "${group[0]}" || -z "${group[1]}" || "${group[0]}" == "${group[1]}" ]]
}

# Print the effective HV_POLICY, or report an error and fail.
# Unset/empty means "features" for backward compatibility.
resolve_hv_policy() {
    local policy="${HV_POLICY:-}"
    policy="${policy:-features}"
    case "$policy" in
        features | hidden) printf '%s\n' "$policy" ;;
        *)
            printf "오류: 지원하지 않는 HV_POLICY 값입니다: '%s' (사용 가능한 값: features, hidden)\n" "$policy" >&2
            return 1
            ;;
    esac
}

# <emulator> 에 넣을 QEMU 경로를 stdout 으로 출력한다 (로그는 stderr — AR-18).
#   1) STEALTHVM_QEMU_BIN : 절대경로이고 실행 가능한 파일일 때
#   2) 모듈 09 산출물      : OUTPUT_DIR(/opt/stealthvm/qemu-acpi) 아래에 실제로 있을 때
#   3) 배포판 스톡 QEMU
# conf.example 의 STEALTHVM_QEMU_BIN 기본값은 빌드되지 않은 경로일 수 있으므로,
# 1) 이 유효하지 않으면 die 대신 경고 후 다음 후보로 넘어간다.
resolve_emulator_bin() {
    local override="${STEALTHVM_QEMU_BIN:-}"
    local acpi_bin="/opt/stealthvm/qemu-acpi/bin/qemu-system-x86_64"

    if [[ -n "$override" ]]; then
        # libvirt 스키마의 <emulator> 는 절대경로만 허용한다.
        if [[ "$override" == /* && -f "$override" && -x "$override" ]]; then
            printf '%s\n' "$override"
            return 0
        fi
        log_warn "STEALTHVM_QEMU_BIN='$override' 사용 불가 (절대경로의 실행 파일이 아님) — 다음 후보로 폴백"
    fi

    if [[ -f "$acpi_bin" && -x "$acpi_bin" ]]; then
        printf '%s\n' "$acpi_bin"
        return 0
    fi

    printf '%s\n' "/usr/bin/qemu-system-x86_64"
}

# <type machine=…> 값을 출력한다. $1 = 에뮬레이터. STEALTHVM_MACHINE_TYPE 이 우선한다.
# QEMU 가 기본값을 지원하지 않으면(예: Debian 12 의 7.2) 그 QEMU 의 최신 q35 를 쓴다.
# 템플릿의 PCIe 구성과 secure loader 때문에 q35 만 허용한다.
resolve_machine_type() {
    local want="${STEALTHVM_MACHINE_TYPE:-}" type list alias
    type="${want:-pc-q35-8.2}"
    [[ "$type" =~ ^pc-q35-[A-Za-z0-9.-]+$ ]] \
        || die "STEALTHVM_MACHINE_TYPE='$want' — 버전이 있는 q35 머신 타입만 쓸 수 있습니다 (예: pc-q35-8.2)"
    list="$(timeout 10 "$1" -machine help 2>/dev/null)" || list=""
    if [[ "$list" != *pc-q35-* ]]; then
        log_warn "$1 의 머신 타입 목록을 확인하지 못했습니다 — $type 지원 여부 미검증"
    elif [[ $'\n'"$list" != *$'\n'"$type "* ]]; then
        [[ -z "$want" ]] || die "STEALTHVM_MACHINE_TYPE='$want' — $1 이 지원하지 않습니다 ('-machine help' 로 확인)"
        alias="$(sed -n 's/^q35 .*(alias of \(pc-q35-[A-Za-z0-9.-]*\)).*/\1/p' <<< "$list")"
        [[ -n "$alias" ]] || die "$1 은 $type 을 지원하지 않습니다 — STEALTHVM_MACHINE_TYPE 을 지정하세요"
        log_warn "$1 은 $type 을 지원하지 않아 $alias 를 씁니다 — QEMU 를 올려도 유지하려면 STEALTHVM_MACHINE_TYPE 으로 고정하세요"
        type="$alias"
    fi
    printf '%s\n' "$type"
}

# M8: OVMF_CODE 와 OVMF_VARS_TEMPLATE 은 load_config 가 03 과 같은 규칙으로 고른 한 쌍이다
# (stealthvm_select_ovmf). 여기서는 바꾸지 않고, 읽을 수 있는지와 03 의 산출물이면 함께 공개된
# 쌍인지만 확인한다. 경로를 직접 지정하므로 libvirt 의 펌웨어 자동 선택(firmware='efi',
# <firmware>)과 섞지 않는다. 그 방식은 디스크립터가 있는 펌웨어만 찾고, libvirt 9.0 은 섞인
# 정의를 거부한다.
check_ovmf() {
    local file name want build=/opt/stealthvm/ovmf
    [[ -n "${OVMF_CODE:-}" ]] \
        || die "SMM 을 지원하는 배포판 OVMF_CODE·OVMF_VARS 쌍이 없습니다 — OVMF 패키지를 설치하거나 OVMF_CODE 와 OVMF_VARS_TEMPLATE 을 지정하세요"
    [[ -n "${OVMF_VARS_TEMPLATE:-}" && "$OVMF_CODE" != "$OVMF_VARS_TEMPLATE" ]] \
        || die "OVMF_CODE='$OVMF_CODE' 와 짝이 되는 VARS 를 알 수 없습니다 — OVMF_VARS_TEMPLATE 을 지정하세요"
    for file in "$OVMF_CODE" "$OVMF_VARS_TEMPLATE"; do
        shared_file_readable "$file" \
            || die "OVMF 파일이 없습니다: $file — modules/03-ovmf-build.sh 를 실행하거나 OVMF_CODE 와 OVMF_VARS_TEMPLATE 을 확인하세요"
    done

    # M9: 03 이 교체하던 중에 멈췄으면 CODE 와 VARS 가 서로 다른 빌드의 것일 수 있다.
    [[ "$OVMF_CODE:$OVMF_VARS_TEMPLATE" == "$build/OVMF_CODE.fd:$build/OVMF_VARS.fd" ]] || return 0
    if ! shared_file_readable "$build/OVMF.sha256"; then
        log_warn "$build/OVMF.sha256 이 없어 CODE 와 VARS 가 같은 빌드인지 확인하지 못했습니다 — 이전 버전의 03 이 만든 펌웨어면 03 을 다시 실행하세요"
        return 0
    fi
    for name in OVMF_CODE.fd OVMF_VARS.fd; do
        want="$(awk -v name="$name" '$2 == name || $2 == "*" name { print $1 }' "$build/OVMF.sha256")"
        if [[ "$(sha256sum <"$build/$name" | cut -d' ' -f1)" == "$want" ]]; then continue; fi
        [[ "$name" == OVMF_VARS.fd ]] \
            || die "$build/$name 이 03 의 기록(OVMF.sha256)과 다릅니다 — CODE 와 VARS 가 섞였을 수 있으니 modules/03-ovmf-build.sh 를 다시 실행하세요"
        log_warn "$build/$name 이 03 이 만든 것과 다릅니다 — Secure Boot 키를 직접 등록했다면 정상이고, 아니면 03 을 다시 실행하세요"
    done
}

# VM 이름과 OUI 마다 MAC 을 한 번만 만들어 identity 저장소에 둔다. 저장하지 못하면 sv_persist_id 는
# 값 없이 실패한다. 빈 값을 MAC 으로 쓰지 않도록 종료 코드와 형식을 모두 확인한다.
persistent_mac() {
    local oui="${NIC_MAC_OUI:-E8:9A:8F}" key mac
    if [[ ! "$oui" =~ ^[0-9A-Fa-f][02468ACEace](:[0-9A-Fa-f]{2}){2}$ ]]; then
        log_err "NIC_MAC_OUI='$oui' — 유니캐스트 OUI 가 아닙니다 (예: E8:9A:8F)"
        return 1
    fi
    key="NIC_MAC_$(printf '%s %s' "$VM_NAME" "${oui^^}" | sha256sum | cut -c1-12)"
    if ! mac="$(sv_persist_id "$key" gen_mac "$oui")"; then
        log_err "MAC 주소를 저장할 수 없습니다: ${STEALTHVM_IDENTITY_FILE:-?} — 소유자와 쓰기 권한을 확인하세요"
        return 1
    fi
    if [[ ! "$mac" =~ ^[0-9A-Fa-f]{2}(:[0-9A-Fa-f]{2}){5}$ ]]; then
        log_err "저장된 MAC 주소가 올바르지 않습니다: $key='$mac' (${STEALTHVM_IDENTITY_FILE:-?})"
        return 1
    fi
    printf '%s\n' "$mac"
}

# USB_DEVICES 항목 하나를 "0x046d 0xc08b"(벤더 제품)로 출력한다.
parse_usb_device() {
    local id='(0[xX])?([0-9a-fA-F]{1,4})'
    if [[ "$1" =~ ^vendorid=$id,productid=$id$ ]]; then
        printf '0x%04x 0x%04x\n' "0x${BASH_REMATCH[2]}" "0x${BASH_REMATCH[4]}"
    elif [[ "$1" =~ ^productid=$id,vendorid=$id$ ]]; then
        printf '0x%04x 0x%04x\n' "0x${BASH_REMATCH[4]}" "0x${BASH_REMATCH[2]}"
    else
        return 1
    fi
}

# LG_SHMEM_SIZE 를 MiB 로 출력한다. 단위가 없으면 MiB 다. QEMU 는 2의 거듭제곱만 받는다.
shmem_size_mib() {
    local raw="${LG_SHMEM_SIZE:-128M}" mib
    if [[ "$raw" =~ ^([1-9][0-9]{0,5})(M|MiB|G|GiB)?$ ]]; then
        mib="${BASH_REMATCH[1]}"
        if [[ "${BASH_REMATCH[2]}" == G* ]]; then mib=$((mib * 1024)); fi
        if (( (mib & (mib - 1)) == 0 )); then
            printf '%s\n' "$mib"
            return 0
        fi
    fi
    log_err "LG_SHMEM_SIZE='$raw' — 2의 거듭제곱인 크기를 M 또는 G 단위로 지정하세요 (예: 128M)"
    return 1
}

# iommu-env 의 설정으로 <devices> 안에 넣을 <iommu> 를 출력한다. 모델이 없으면 빈 출력.
# <iommu model='amd'> 는 최신 libvirt 에만 있다. 없는 버전에서는 스키마 검사가 거부한다.
iommu_device_xml() {
    local model="$STEALTHVM_IOMMU_MODEL" intremap="$STEALTHVM_IOMMU_INTREMAP" options
    [[ -n "$model" ]] || return 0
    options="intremap='$intremap' iotlb='$STEALTHVM_IOMMU_DEV_IOTLB'"
    case "$model" in
        intel)
            if [[ "$STEALTHVM_IOMMU_EIM" == "on" && "$intremap" != "on" ]]; then
                log_err "STEALTHVM_IOMMU_EIM=on 에는 STEALTHVM_IOMMU_INTREMAP=on 이 필요합니다"
                return 1
            fi
            options+=" caching_mode='$STEALTHVM_IOMMU_CACHING_MODE' eim='$STEALTHVM_IOMMU_EIM'"
            ;;
        amd) ;;
        *)
            log_err "STEALTHVM_IOMMU_MODEL='$model' — intel 또는 amd 여야 합니다"
            return 1
            ;;
    esac
    if [[ "$intremap" == "on" && "$STEALTHVM_IOMMU_IOAPIC_DRIVER" != "qemu" ]]; then
        log_err "STEALTHVM_IOMMU_INTREMAP=on 에는 STEALTHVM_IOMMU_IOAPIC_DRIVER=qemu 가 필요합니다 (현재 '$STEALTHVM_IOMMU_IOAPIC_DRIVER')"
        return 1
    fi
    printf "\n\n    <iommu model='%s'>\n      <driver %s/>\n    </iommu>" "$model" "$options"
}

# virtio 장치는 쓰지 않는다. $1 에서 찾은 항목을 출력한다.
virtio_devices() {
    grep -oE "(model[[:space:]]+type='virtio[^']*'|type='virtio[^']*'|model[[:space:]]+name='virtio[^']*')" "$1" || true
}

# ── R23: Intel SGX (lib/sgx-policy.sh, docs/sgx-passthrough.md) ──
# generate_xml 의 지역 변수 sgx_* 를 채운다. SGX_MODE=off 이고 host CPU 에 SGX 가
# 없으면 모두 빈 문자열로 남아 생성 XML 이 바이트 단위로 그대로다.
prepare_sgx_xml() {
    if ! declare -F stealthvm_sgx_mode >/dev/null 2>&1; then
        [[ "${SGX_MODE:-off}" == "off" ]] || die "lib/sgx-policy.sh 가 없어 SGX_MODE='${SGX_MODE}' 를 처리할 수 없음"
        return 0
    fi
    sgx_mode="$(stealthvm_sgx_mode)" || die "SGX_MODE 값 오류 — XML 생성 차단"

    local rc=0
    if [[ "$sgx_mode" == "off" ]]; then
        # host-passthrough 는 KVM 이 지원하는 SGX 비트를 모두 켜지만 EPC 는 할당하지
        # 않는다. guest 에는 SGX 가 보이는데 EPC 섹션(leaf 0x12.2)은 없는 상태가 되므로 끈다.
        stealthvm_sgx_host_has_flag sgx || return 0
        stealthvm_sgx_libvirt_at_least 8 10 || rc=$?
        if (( rc == 1 )); then
            # libvirt 8.10.0 미만의 CPU map 에는 sgx 이름이 없어 <feature> 가 거부된다.
            sgx_qemu_args="
    <!-- SGX_MODE=off: EPC 없는 SGX CPUID 노출 방지 (libvirt < 8.10.0) -->
    <qemu:arg value='-global'/>
    <qemu:arg value='host-x86_64-cpu.sgx=off'/>
    <qemu:arg value='-global'/>
    <qemu:arg value='host-x86_64-cpu.sgxlc=off'/>"
        else
            sgx_cpu_xml="
    <!-- SGX_MODE=off: EPC 없는 SGX CPUID 노출 방지 -->
    <feature policy='disable' name='sgx'/>
    <feature policy='disable' name='sgxlc'/>"
        fi
        log_info "SGX: host CPU 에 SGX 있음 → guest CPUID 에서 숨김 (SGX_MODE=off)"
        return 0
    fi

    stealthvm_sgx_validate_config || die "SGX_* 설정 오류 — XML 생성 차단"
    stealthvm_sgx_profile_check "$PROFILE_ENV_FILE" || die "SGX passthrough 를 CPUID 프로파일이 허용하지 않음 — XML 생성 차단"
    stealthvm_sgx_host_preflight || rc=$?
    case "$rc" in
        0) ;;
        2) die "INCOMPLETE: host 의 SGX 지원을 확인할 수 없음 — XML 생성 차단" ;;
        *) die "host 가 SGX passthrough 를 지원하지 않음 — XML 생성 차단" ;;
    esac

    local epc_kib ram_kib last_vcpu lc_xml="" provision_policy="disable"
    epc_kib="$(stealthvm_sgx_epc_kib)" || die "SGX_EPC_SIZE 오류 — XML 생성 차단"
    ram_kib=$(( ${VM_RAM:-16} * 1048576 ))
    last_vcpu=$(( ${VM_VCPUS:-16} - 1 ))
    if stealthvm_sgx_host_has_flag sgx_lc; then
        lc_xml="
    <feature policy='require' name='sgxlc'/>"
    fi
    # host-passthrough 는 이 비트도 자동으로 켠다. 명시적으로 허용할 때만 남긴다.
    [[ "${SGX_PROVISIONKEY:-off}" != "on" ]] || provision_policy="require"

    # libvirt 는 <memory model='sgx-epc'> 를 -object memory-backend-epc 와
    # -machine sgx-epc.0.memdev/node 로 바꾼다. 메모리 장치가 있으면 <maxMemory> 와
    # NUMA 셀이 필수이고(qemuDomainDefValidateMemoryHotplug), EPC 는 <maxMemory> 의
    # 여유분에 들어가야 한다. slots 는 DIMM 전용이라 생략한다(libvirt 9.5.0+).
    sgx_maxmem_xml="
  <maxMemory unit='KiB'>$((ram_kib + epc_kib))</maxMemory>"
    sgx_cpu_xml="
    <!-- SGX_MODE=passthrough: host SGX + virtual EPC -->
    <feature policy='require' name='sgx'/>${lc_xml}
    <feature policy='${provision_policy}' name='sgx-provisionkey'/>
    <numa>
      <cell id='0' cpus='0-${last_vcpu}' memory='${ram_kib}' unit='KiB'/>
    </numa>"
    sgx_memdev_xml="

    <!-- SGX virtual EPC: QEMU memory-backend-epc + sgx-epc.0 -->
    <memory model='sgx-epc'>
      <target>
        <size unit='KiB'>${epc_kib}</size>
        <node>${SGX_EPC_NODE:-0}</node>
      </target>
    </memory>"
    log_info "SGX: passthrough, EPC ${epc_kib} KiB, guest NUMA 노드 ${SGX_EPC_NODE:-0}, provisionkey=${SGX_PROVISIONKEY:-off}"
}

generate_xml() {
    log_step "안티디텍트 libvirt XML 생성"

    # HV_POLICY is resolved before any output or preflight side effect so an
    # unknown value cannot leave partly written XML behind.
    local hv_policy hypervclock_present="yes"
    hv_policy="$(resolve_hv_policy)" || return 1
    if [[ "$hv_policy" == "hidden" ]]; then
        hypervclock_present="no"
    elif [[ -n "${HV_NO_NONARCH_CORESHARING:-}" ]]; then
        log_info "HV_NO_NONARCH_CORESHARING 은 적용하지 않습니다 — libvirt <hyperv> 에 해당 요소가 없습니다"
    fi
    # hidden: <hyperv>를 생략하고 hypervclock도 꺼야 한다. 활성 hypervclock은
    # <hyperv> 블록이 없어도 libvirt가 hv-time=on을 만들기 때문이다.
    case "${OVERCOMMIT_CPU_PM:-on}" in
        on|off) ;;
        *) die "OVERCOMMIT_CPU_PM='$OVERCOMMIT_CPU_PM' — on 또는 off 여야 합니다" ;;
    esac

    # R23: 아래 템플릿은 항상 kvm-pv-enforce-cpuid=on 을 내보낸다. conf 가 이를
    # 끄려고 하면 무시하지 않고 여기서 중단한다.
    stealthvm_pv_enforce_require_knob
    # SGX 검사도 같은 이유로 파일을 만들기 전에 끝낸다.
    local sgx_mode="off" sgx_maxmem_xml="" sgx_cpu_xml="" sgx_memdev_xml="" sgx_qemu_args=""
    prepare_sgx_xml

    # ── R4 D2: CPUID preflight (벤더/토폴로지/brand 교차검증) ─
    # AR-56: gate on EXISTENCE (-f), not the execute bit. A pristine git
    # checkout ships modules at mode 100644 (no +x), so the pre-R23 `-x` test
    # silently fell through to the warn branch and skipped the vendor/topology
    # cross-check — even though the module is invoked via `bash` and never needs
    # +x. Use -f so the preflight runs on a clean checkout too.
    if [[ -f "$SCRIPT_DIR/modules/11-cpuid-hardening.sh" ]]; then
        bash "$SCRIPT_DIR/modules/11-cpuid-hardening.sh" || die "11-cpuid-hardening preflight 실패"
    else
        log_warn "11-cpuid-hardening.sh 없음 — vendor/topology 교차검증 생략 (권장 X)"
        detect_cpu
    fi

    # ── R23: 게스트 APIC ID 토폴로지 CPUID 0x1F 열거 (x-force-cpuid-0x1f) ──
    # preflight(11)와 동일한 레지스트리 판단을 재사용한다. auto 는 0x1F-capable SKU
    # 에만, force|on 은 강제, off|no 는 미적용. 잘못된 값/AMD force 는 fail-closed.
    # dies/clusters 를 건드리지 않으므로 게스트 die/cluster 계층·APIC ID 비트 레이아웃·
    # ACPI PPTT 가 왜곡되지 않는다 (target/i386/cpu.h:2735-2739,
    # target/i386/cpu.c:8869-8876,9669-9672, kvm/kvm.c:1896-1919).
    local cpuid_1f_decision="" _c1f_rc=0
    cpuid_1f_decision="$(sku_cpuid_1f_decision "${CPUID_1F_MODE:-auto}" \
        "${CPUID_BRAND:-Intel(R) Core(TM) i7-11800H @ 2.30GHz}" \
        "${CPUID_VENDOR:-GenuineIntel}")" || _c1f_rc=$?
    if (( _c1f_rc != 0 )); then
        die "CPUID_1F_MODE='${CPUID_1F_MODE:-auto}' 해석 실패(rc=$_c1f_rc) — 값(auto|force|on|off|no) 또는 벤더(AMD force 거부) 확인. XML 생성 차단(fail-closed)."
    fi
    local cpuid_1f_cmdline=""
    if [[ "$cpuid_1f_decision" == "on" ]]; then
        cpuid_1f_cmdline="    <!-- R23: 게스트 APIC ID 토폴로지 CPUID 0x1F 강제 열거 (0x1F-capable SKU 또는 force) -->
    <qemu:arg value='-global'/>
    <qemu:arg value='host-x86_64-cpu.x-force-cpuid-0x1f=on'/>"
    fi

    # 게스트 물리 주소 폭이 IOMMU 도메인보다 넓으면 OVMF 가 64비트 BAR 를 매핑할 수 없는 곳에 두고,
    # QEMU 는 IVSHMEM BAR 를 VFIO 에 매핑하다가 abort 한다. 빈 값이면 host 의 폭을 그대로 쓴다.
    local maxphysaddr_xml="" phys_limit="${GUEST_PHYS_BITS_LIMIT:-}"
    if [[ -n "$phys_limit" ]]; then
        [[ "$phys_limit" =~ ^(3[6-9]|4[0-9]|5[0-2])$ ]] \
            || die "GUEST_PHYS_BITS_LIMIT='$phys_limit' — 36~52 또는 빈 값이어야 합니다"
        maxphysaddr_xml="
    <maxphysaddr mode='passthrough' limit='${phys_limit}'/>"
    fi

    # ── R23 F7: WAET 정책을 도메인(VM)마다 <qemu:env> 로 주입 ──────────
    # 패치된 QEMU(v18-waet-mode)는 ACPI 빌드 시 STEALTHVM_ACPI_WAET_MODE 를
    # g_getenv 로 읽는다. libvirt 는 <qemu:env> 를 QEMU 프로세스 환경에
    # 넣으므로 이 주입은 호스트 전역이 아니라 VM 별로 적용된다. 모듈 09 가
    # keep/omit 로 해석해 준 값만 넣는다(미설정이면 생략→업스트림 기본).
    local waet_env_cmdline=""
    local _waet_mode="${STEALTHVM_ACPI_WAET_MODE:-}"
    case "$_waet_mode" in
        keep|omit|native)
            waet_env_cmdline="    <!-- R23 F7: WAET 방출 정책 (modules/09 ACPI_WAET_MODE=${STEALTHVM_ACPI_WAET_POLICY:-?} → ${_waet_mode}); v18-waet-mode 패치 QEMU 만 인식 -->
    <qemu:env name='STEALTHVM_ACPI_WAET_MODE' value='$(xml_escape "$_waet_mode")'/>"
            ;;
        "") : ;;  # 정책 미설정 → 주입 없음 (업스트림 기본 WAET 방출)
        *)  log_warn "알 수 없는 STEALTHVM_ACPI_WAET_MODE='${_waet_mode}' — <qemu:env> 주입 생략(업스트림 기본 유지)" ;;
    esac

    # ── R23 F8: DMAR/IVRS 방출 정책을 도메인(VM)마다 <qemu:env> 로 주입 ────
    # 패치된 QEMU(v19-dmar-mode)는 ACPI 빌드 시 STEALTHVM_ACPI_DMAR_MODE /
    # STEALTHVM_ACPI_IVRS_MODE 를 g_getenv 로 읽어 "omit" 이면 해당 IOMMU ACPI
    # 테이블/슬롯/RSDT 참조를 생략한다. 모듈 09 가 keep/omit 로 해석해 준 값만
    # 넣는다(미설정이면 생략→업스트림 기본 방출). WAET 와 동일하게 keep 주입은
    # C 헬퍼상 방출(no-op)이라 ACPI 바이트가 업스트림과 동일하다.
    local iommu_acpi_env_cmdline=""
    local _dmar_mode="${STEALTHVM_ACPI_DMAR_MODE:-}"
    case "$_dmar_mode" in
        keep|omit|native)
            iommu_acpi_env_cmdline="    <!-- R23 F8: DMAR(Intel VT-d) 방출 정책 (modules/09 ACPI_DMAR_MODE=${STEALTHVM_ACPI_DMAR_POLICY:-?} → ${_dmar_mode}); v19-dmar-mode 패치 QEMU 만 인식 -->
    <qemu:env name='STEALTHVM_ACPI_DMAR_MODE' value='$(xml_escape "$_dmar_mode")'/>"
            ;;
        "") : ;;  # 정책 미설정 → 주입 없음 (업스트림 기본 DMAR 방출)
        *)  log_warn "알 수 없는 STEALTHVM_ACPI_DMAR_MODE='${_dmar_mode}' — <qemu:env> 주입 생략(업스트림 기본 유지)" ;;
    esac
    local _ivrs_mode="${STEALTHVM_ACPI_IVRS_MODE:-}"
    case "$_ivrs_mode" in
        keep|omit|native)
            iommu_acpi_env_cmdline="${iommu_acpi_env_cmdline:+${iommu_acpi_env_cmdline}
}    <!-- R23 F8: IVRS(AMD-Vi) 방출 정책 (modules/09 ACPI_IVRS_MODE=${STEALTHVM_ACPI_IVRS_POLICY:-?} → ${_ivrs_mode}); v19-dmar-mode 패치 QEMU 만 인식 -->
    <qemu:env name='STEALTHVM_ACPI_IVRS_MODE' value='$(xml_escape "$_ivrs_mode")'/>"
            ;;
        "") : ;;  # 정책 미설정 → 주입 없음 (업스트림 기본 IVRS 방출)
        *)  log_warn "알 수 없는 STEALTHVM_ACPI_IVRS_MODE='${_ivrs_mode}' — <qemu:env> 주입 생략(업스트림 기본 유지)" ;;
    esac

    # ── R23 F8: ICH9/PCH 프로파일을 도메인(VM)마다 <qemu:env> 로 주입 ──────
    # 패치된 QEMU(v20-ich9-profile)는 class_init 시 STEALTHVM_ICH9_PROFILE 를
    # g_getenv 로 읽어 q35 ICH9 SMBus device_id 를 PCH 세대 값으로 바꾼다.
    # off/미설정은 stock ID(업스트림 동일)라 주입하지 않는다. 모듈 09 가 알 수
    # 없는 값을 fail-close 하므로 여기 도달한 값은 off|검증된 프로파일 뿐이다.
    local ich9_env_cmdline=""
    local _ich9_profile="${STEALTHVM_ICH9_PROFILE:-}"
    case "$_ich9_profile" in
        ""|off) : ;;  # stock ICH9 ID → 주입 없음 (업스트림 동일)
        *)
            ich9_env_cmdline="    <!-- R23 F8: ICH9/PCH 프로파일 (modules/09 ICH9_PROFILE source=${STEALTHVM_ICH9_PROFILE_SOURCE:-?} → ${_ich9_profile}); v20-ich9-profile 패치 QEMU 만 인식 -->
    <qemu:env name='STEALTHVM_ICH9_PROFILE' value='$(xml_escape "$_ich9_profile")'/>"
            ;;
    esac

    # R25: QEMU hybrid-topology profile.  The stock q35 topology cannot emit
    # the real Ultra 9 275HX P/E APIC map or the asymmetric CPUID 0x1F core
    # counts (P: EBX=1 / E: EBX=4) and 0x1A core type.  v22-hybrid-profile
    # consumes this env and injects the host APIC map plus CPUID leaves.
    local hybrid_env_cmdline=""
    local _hybrid_profile="${STEALTHVM_HYBRID_PROFILE:-}"
    case "$_hybrid_profile" in
        ""|off) : ;;
        *)
            hybrid_env_cmdline="    <!-- R25: hybrid APIC/CPUID profile (modules/09 v22-hybrid-profile) -->
    <qemu:env name='STEALTHVM_HYBRID_PROFILE' value='$(xml_escape "$_hybrid_profile")'/>"
            ;;
    esac

    local emulator_bin machine_type
    emulator_bin="$(resolve_emulator_bin)"
    machine_type="$(resolve_machine_type "$emulator_bin")" || exit 1
    log_info "QEMU 에뮬레이터: $emulator_bin ($machine_type)"

    # VM 별 변수 저장소(ovmf_vars)는 libvirt 가 첫 시작 때 VARS 템플릿으로 만든다.
    local ovmf_vars="${OVMF_VARS:-/var/lib/libvirt/qemu/nvram/${VM_NAME}_VARS.fd}"
    check_ovmf
    log_info "OVMF: $OVMF_CODE + $OVMF_VARS_TEMPLATE"
    log_warn "Secure Boot 는 VARS 템플릿에 키가 등록돼 있어야 켜집니다 — 등록 여부와 부팅은 확인하지 않았습니다"
    local tpm_dir="${TPM_DIR:-/var/lib/swtpm/$VM_NAME}"
    local vm_uuid="$SMBIOS_SYS_UUID"

    # ── CPU 핀닝 XML ───────────────────────────────────────
    local cpupin_xml=""
    if [[ -n "${GUEST_CPUS:-}" ]]; then
        local start end
        start="${GUEST_CPUS%%-*}"
        end="${GUEST_CPUS##*-}"
        local vcpu_idx=0
        for ((core=start; core<=end; core++)); do
            cpupin_xml+="    <vcpupin vcpu='${vcpu_idx}' cpuset='${core}'/>"$'\n'
            # SV-006: '((vcpu_idx++))' returns the pre-increment value, so the
            # first iteration (vcpu_idx==0) yields exit status 1 and `set -e`
            # aborts generate_xml before any domain XML is produced -> module
            # 07 deploy has nothing to define. Use the assignment form.
            vcpu_idx=$((vcpu_idx + 1))
        done
        if [[ -n "${HOST_CPUS:-}" ]]; then
            cpupin_xml+="    <emulatorpin cpuset='${HOST_CPUS}'/>"$'\n'
        fi
    fi

    # ── R4 D2: 벤더 종속 feature fragment (AMD topoext 전용) ─
    # 예전 AMD 설정이 남긴 조각을 Intel VM 에 넣지 않도록 벤더를 확인한다.
    local vendor_feature_frag="" topoext_file="/opt/stealthvm/cpuid/topoext-feature.xml"
    if [[ "${CPUID_VENDOR:-GenuineIntel}" == "AuthenticAMD" ]] && shared_file_readable "$topoext_file"; then
        vendor_feature_frag="$(cat "$topoext_file")" || die "$topoext_file 읽기 실패"
    fi

    # ── TSX: guest CPUID RTM/HLE 를 effective IA32_TSX_CTRL 과 정렬 ──
    # 단일 결정은 lib/tsx-policy.sh 에 있다(모듈 28 의 KVM shadow 와 동일 값 사용).
    # effective 가 bit0/bit1 을 요청하면 rtm/hle 를 disable 로 비광고, 아니면
    # host-passthrough 가 광고하는 그대로 둔다(다른 feature 는 건드리지 않음).
    local tsx_ctrl_eff="${STEALTHVM_PROFILE_TSX_CTRL:-0x0}"
    local tsx_feature_frag=""
    if declare -F stealthvm_tsx_cpu_feature_xml >/dev/null 2>&1; then
        tsx_feature_frag="$(stealthvm_tsx_cpu_feature_xml "$tsx_ctrl_eff" "    " "${STEALTHVM_GUEST_TSX_CPUID:-auto}")" || tsx_feature_frag=""
    else
        log_warn "lib/tsx-policy.sh 미로드 — TSX/CPUID 정렬 생략 (RTM/HLE host-passthrough 그대로)"
    fi
    if [[ -n "$tsx_feature_frag" ]]; then
        log_info "TSX: effective TSX_CTRL=${tsx_ctrl_eff} → guest CPUID RTM/HLE 비광고 (feature disable rtm,hle)"
    else
        log_info "TSX: effective TSX_CTRL=${tsx_ctrl_eff} → guest CPUID RTM/HLE 는 host/model 그대로 (policy=${STEALTHVM_GUEST_TSX_CPUID:-auto})"
    fi
    # host XBEGIN/XEND 한계 preflight (경고만; 치명적 아님). CPUID 비트를
    # 지워도 host TSX 가 꺼져 있지 않으면 XBEGIN 은 여전히 성공할 수 있다 —
    # KVM 는 게스트별 XBEGIN #UD 를 만들 수 없다(상세는 lib/tsx-policy.sh).
    if declare -F stealthvm_tsx_preflight >/dev/null 2>&1; then
        local _tsx_pf=""
        _tsx_pf="$(stealthvm_tsx_preflight "$tsx_ctrl_eff")" || true
        [[ -n "$_tsx_pf" ]] && log_info "$_tsx_pf"
    fi

    # ── Passthrough 디바이스 XML ─────────────────────────────
    local devices_xml=""

    # vIOMMU 는 게스트의 PCIe 장치마다 주소 공간을 따로 두지만 VFIO 는 host IOMMU 그룹 하나를 한 주소
    # 공간에만 붙인다. 그룹을 공유하는 GPU 와 오디오가 루트 버스에 있으면 QEMU 는 "group N used in
    # multiple address spaces" 로 끝난다. 일반 PCI 버스의 장치는 브리지의 요청자 ID 하나로 묶이므로(QEMU
    # 커밋 77ef8f8db2b2) 둘을 DMI-to-PCI 브리지 뒤에 함께 둔다. libvirt 는 이 브리지를 실제 ICH9 의 자리인
    # 00:1e.0 에 둔다. 대신 게스트에는 둘의 PCIe capability 와 확장 설정 공간이 보이지 않는다. 인덱스 4 는
    # NIC, xHCI, NVMe 가 쓸 버스 1~3 을 비워 둔다. 그룹을 공유하는 다른 장치까지 넘기는 구성은 다루지
    # 않는다(같은 오류로 끝난다).
    local gpu_slot_xml="bus='0x00' slot='0x05'" gpu_bridge_xml=""
    if [[ -n "$STEALTHVM_IOMMU_MODEL" && -n "${GPU_PCI:-}" && -n "${GPU_AUDIO_PCI:-}" ]] \
        && share_iommu_group "$GPU_PCI" "$GPU_AUDIO_PCI"; then
        gpu_slot_xml="bus='0x04' slot='0x01'"
        gpu_bridge_xml="
    <controller type='pci' index='4' model='dmi-to-pci-bridge'/>"
        log_info "vIOMMU: IOMMU 그룹이 같거나 확인되지 않은 GPU 와 오디오를 DMI-to-PCI 브리지 뒤에 둡니다"
    fi

    # GPU
    if [[ -n "${GPU_PCI:-}" ]]; then
        local gpu_dom gpu_bus gpu_slot gpu_func _bdf
        _bdf="$(_parse_pci_bdf "$GPU_PCI")" || die "GPU_PCI 주소 오류: $GPU_PCI"
        read -r gpu_dom gpu_bus gpu_slot gpu_func <<< "$_bdf"
        local rom_file=""
        if [[ -n "${GPU_VBIOS:-}" ]]; then
            [[ "$GPU_VBIOS" == /* ]] || die "GPU_VBIOS='$GPU_VBIOS' — 절대경로여야 합니다"
            rom_file="file='$(xml_escape "$GPU_VBIOS")' "
        fi
        devices_xml+="
    <!-- GPU Passthrough -->
    <hostdev mode='subsystem' type='pci' managed='yes'>
      <source>
        <address domain='${gpu_dom}' bus='${gpu_bus}' slot='${gpu_slot}' function='${gpu_func}'/>
      </source>
      <rom ${rom_file}bar='on'/>
      <address type='pci' domain='0x0000' ${gpu_slot_xml} function='0x0'/>
    </hostdev>"

        if [[ -n "${GPU_AUDIO_PCI:-}" ]]; then
            local gpua_dom gpua_bus gpua_slot gpua_func
            _bdf="$(_parse_pci_bdf "$GPU_AUDIO_PCI")" || die "GPU_AUDIO_PCI 주소 오류: $GPU_AUDIO_PCI"
            read -r gpua_dom gpua_bus gpua_slot gpua_func <<< "$_bdf"
            devices_xml+="
    <hostdev mode='subsystem' type='pci' managed='yes'>
      <source>
        <address domain='${gpua_dom}' bus='${gpua_bus}' slot='${gpua_slot}' function='${gpua_func}'/>
      </source>
      <address type='pci' domain='0x0000' ${gpu_slot_xml} function='0x1'/>
    </hostdev>"
        fi
    fi

    # NVMe
    if [[ -n "${NVME_PCI:-}" ]]; then
        local nvme_dom nvme_bus nvme_slot nvme_func _bdf
        _bdf="$(_parse_pci_bdf "$NVME_PCI")" || die "NVME_PCI 주소 오류: $NVME_PCI"
        read -r nvme_dom nvme_bus nvme_slot nvme_func <<< "$_bdf"
        devices_xml+="
    <!-- NVMe Passthrough -->
    <hostdev mode='subsystem' type='pci' managed='yes'>
      <source>
        <address domain='${nvme_dom}' bus='${nvme_bus}' slot='${nvme_slot}' function='${nvme_func}'/>
      </source>
    </hostdev>"
    fi

    # NIC — R4 D3: OUI 풀 MAC + macvtap passthrough / e1000e 폴백
    if [[ -n "${NIC_PCI:-}" ]]; then
        local nic_dom nic_bus nic_slot nic_func _bdf
        _bdf="$(_parse_pci_bdf "$NIC_PCI")" || die "NIC_PCI 주소 오류: $NIC_PCI"
        read -r nic_dom nic_bus nic_slot nic_func <<< "$_bdf"
        devices_xml+="
    <!-- NIC Passthrough -->
    <hostdev mode='subsystem' type='pci' managed='yes'>
      <source>
        <address domain='${nic_dom}' bus='${nic_bus}' slot='${nic_slot}' function='${nic_func}'/>
      </source>
    </hostdev>"
    else
        local mac="${NIC_HARDENING_MAC:-}"
        local net_model="${NIC_HARDENING_MODEL:-${NET_MODEL:-e1000e}}"
        local nic_mode="${NIC_HARDENING_MODE:-network}"
        local nic_dev="${NIC_HARDENING_DEV:-}"

        case "$net_model" in
            e1000e|rtl8139) ;;
            virtio|virtio-net|virtio-net-pci|virtio-net-device)
                log_warn "NET_MODEL='${net_model}' (virtio) 차단 — e1000e 강제"
                net_model="e1000e"
                ;;
            *) die "NET_MODEL='$net_model' — e1000e 또는 rtl8139 만 쓸 수 있습니다 (모듈 12 의 NIC_HARDENING_MODEL 이 우선합니다)" ;;
        esac

        if [[ -z "$mac" ]]; then
            mac="$(persistent_mac)" || die "MAC 주소를 정할 수 없습니다"
        fi

        if [[ "$nic_mode" == "direct" && -n "$nic_dev" ]]; then
            devices_xml+="
    <!-- macvtap passthrough NIC (host dev=${nic_dev}, OUI 풀 MAC) -->
    <interface type='direct'>
      <mac address='${mac}'/>
      <source dev='${nic_dev}' mode='passthrough'/>
      <model type='${net_model}'/>
    </interface>"
        else
            devices_xml+="
    <!-- 에뮬레이션 NIC (virtio 금지 / ${net_model} / OUI 풀 MAC) -->
    <interface type='network'>
      <mac address='${mac}'/>
      <source network='default'/>
      <model type='${net_model}'/>
    </interface>"
        fi
    fi

    # USB 컨트롤러
    if [[ -n "${USB_PCI:-}" ]]; then
        local usb_dom usb_bus usb_slot usb_func _bdf
        _bdf="$(_parse_pci_bdf "$USB_PCI")" || die "USB_PCI 주소 오류: $USB_PCI"
        read -r usb_dom usb_bus usb_slot usb_func <<< "$_bdf"
        devices_xml+="
    <!-- USB Controller Passthrough -->
    <hostdev mode='subsystem' type='pci' managed='yes'>
      <source>
        <address domain='${usb_dom}' bus='${usb_bus}' slot='${usb_slot}' function='${usb_func}'/>
      </source>
    </hostdev>"
    else
        local usb_index usb_ids vid pid
        for usb_index in "${!USB_DEVICES[@]}"; do
            [[ -n "${USB_DEVICES[usb_index]}" ]] || continue
            usb_ids="$(parse_usb_device "${USB_DEVICES[usb_index]}")" \
                || die "USB_DEVICES[$usb_index]='${USB_DEVICES[usb_index]}' 형식 오류 — \"vendorid=0x046d,productid=0xc08b\" 형식이어야 합니다"
            read -r vid pid <<< "$usb_ids"
            devices_xml+="
    <hostdev mode='subsystem' type='usb' managed='yes'>
      <source>
        <vendor id='${vid}'/>
        <product id='${pid}'/>
      </source>
    </hostdev>"
        done
    fi

    # Looking Glass IVSHMEM
    if [[ "${LOOKING_GLASS:-false}" == "true" ]]; then
        local shmem_mib
        shmem_mib="$(shmem_size_mib)" || die "Looking Glass 설정 오류"
        devices_xml+="
    <!-- Looking Glass IVSHMEM -->
    <shmem name='looking-glass'>
      <model type='ivshmem-plain'/>
      <size unit='M'>${shmem_mib}</size>
    </shmem>"
    fi

    # 크기는 check_page_size 가 1G 와 2M 으로 제한한다.
    local hp_num="1" hp_unit="GiB"
    if [[ "${HUGEPAGE_SIZE:-1G}" == "2M" ]]; then hp_num="2"; hp_unit="MiB"; fi

    local nvram_xml iommu_xml
    nvram_xml="<nvram template='$(xml_escape "$OVMF_VARS_TEMPLATE")'>$(xml_escape "$ovmf_vars")</nvram>"
    iommu_xml="$(iommu_device_xml)" || die "IOMMU 설정 오류 — $IOMMU_ENV_FILE 과 stealthvm.conf 의 STEALTHVM_IOMMU_* 를 확인하세요"

    # 기본 백엔드의 유일한 소유자는 libvirt다. external은 07 배포 대상이 아니다.
    local tpm_sock="$tpm_dir/swtpm-sock"
    local tpm_backend_block=""
    if [[ "${TPM_TYPE:-swtpm}" == "swtpm" ]]; then
        if [[ "${STEALTHVM_TPM_EXTERNAL:-0}" == "1" ]]; then
            log_info "TPM 백엔드=external — 소켓 요청: $tpm_sock (07 자동 배포 차단)"
            tpm_backend_block="    <tpm model='tpm-tis'>
      <backend type='external' version='2.0'>
        <source type='unix' mode='connect' path='$(xml_escape "$tpm_sock")'/>
      </backend>
    </tpm>"
        else
            log_info "TPM 백엔드=emulator — libvirt 가 vTPM 상태 관리(04 의 커스텀 상태 디렉터리는 게스트에 직접 연결 안 됨). 제조사 위조는 patched libtpms(전역)로 적용. 외부 TPM 자동 배포 미지원"
            tpm_backend_block="    <tpm model='tpm-tis'>
      <backend type='emulator' version='2.0'>
        <active_pcr_banks>
          <sha1/>
          <sha256/>
          <sha384/>
        </active_pcr_banks>
      </backend>
    </tpm>"
        fi
    elif [[ "${TPM_TYPE:-}" == "passthrough" ]]; then
        tpm_backend_block="    <tpm model='tpm-tis'>
      <backend type='passthrough'>
        <device path='/dev/tpm0'/>
      </backend>
    </tpm>"
    fi

    # ── R23 B-1: per-VM EDID display-profile artifact pointer (호스트 소비자용) ──
    # VFIO 풀 GPU passthrough 에 EDID 를 주입하는 qemu:arg 는 없다(qemu-11.0.3
    # hw/vfio/display.c 확인: mdev GFX_EDID 리전 전용 + xres/yres 합성). 따라서
    # 모듈 40 의 VM별 EDID 는 호스트 소비자용 산출물이며, 여기서는 도메인
    # metadata 에 경로만 '참조'로 남긴다(주입 아님). 비활성/산출물 부재 시
    # edid_meta 는 빈 문자열 → 아래 heredoc 출력은 기존과 바이트 동일.
    local edid_meta=""
    if [[ "${EDID_PROFILE_ENABLE:-false}" == "true" || "${EDID_PROFILE_ENABLE:-0}" == "1" ]]; then
        local _edid_dir="${EDID_OUTPUT_DIR:-/opt/stealthvm/edid}"
        local _edid_vmf; _edid_vmf="$(printf '%s' "${VM_NAME:-vm}" | tr -c 'A-Za-z0-9._-' '_')"
        local _edid_file="${_edid_dir}/${_edid_vmf}.edid"
        local _edid_manifest="${_edid_dir}/${_edid_vmf}.manifest.json"
        if shared_file_readable "${_edid_manifest}"; then
            edid_meta="
      <stealthvm:edid connector='$(xml_escape "${EDID_DUMMY_CONNECTOR:-auto}")' consumer='host'>
        <stealthvm:edidFile>$(xml_escape "${_edid_file}")</stealthvm:edidFile>
        <stealthvm:manifest>$(xml_escape "${_edid_manifest}")</stealthvm:manifest>
      </stealthvm:edid>"
        else
            log_warn "EDID_PROFILE_ENABLE=true 이나 매니페스트 없음(${_edid_manifest}) — 모듈 40(n) 선행 실행 필요; metadata EDID 참조 생략"
        fi
    fi

    # ── ACPI payloads: EC/battery SSDTs + host-only OEM tables ──
    # modules/09 compiles fake_battery.aml / spoofed_devices.aml through
    # spoof_acpi; module 06 only wires the resulting blobs.  MSDM/NHLT are
    # copied from the real host because no QEMU ACPI builder emits them.
    # Paths stay world-readable for the libvirt/QEMU user.
    local acpi_extra=""
    local _acpi_fw_dir="/opt/stealthvm/qemu-acpi/firmware"
    local _acpi_host_dir="/opt/stealthvm/acpi-host"
    local _acpi_tbl _acpi_path
    for _acpi_tbl in fake_battery spoofed_devices; do
        _acpi_path="${_acpi_fw_dir}/${_acpi_tbl}.aml"
        if [[ -r "$_acpi_path" ]]; then
            acpi_extra+="    <qemu:arg value='-acpitable'/>
    <qemu:arg value='file=$(xml_escape "$_acpi_path")'/>
"
        else
            log_warn "ACPI ${_acpi_tbl}.aml 없음 — modules/09(spoof_acpi)를 다시 실행하세요: ${_acpi_path}"
        fi
    done
    for _acpi_tbl in MSDM NHLT; do
        if sudo test -r "/sys/firmware/acpi/tables/${_acpi_tbl}"; then
            if sudo install -d -m 0755 "$_acpi_host_dir" \
               && sudo install -m 0644 "/sys/firmware/acpi/tables/${_acpi_tbl}" "${_acpi_host_dir}/${_acpi_tbl}.bin"; then
                acpi_extra+="    <qemu:arg value='-acpitable'/>
    <qemu:arg value='file=$(xml_escape "${_acpi_host_dir}/${_acpi_tbl}.bin")'/>
"
            else
                log_warn "호스트 ACPI ${_acpi_tbl} 복사 실패 — 계속"
            fi
        else
            log_warn "호스트 ACPI ${_acpi_tbl} 없음 또는 읽기 불가 — 계속"
        fi
    done

    # ── 최종 XML 조립 (AR-23: temp → validate → atomic replace) ──
    local tmp_xml
    tmp_xml="$(mktemp "${TMPDIR:-/tmp}/stealthvm-xml.XXXXXX")" || die "임시 XML 생성 실패"

    cat <<XMLEOF > "$tmp_xml"
<domain type='kvm' xmlns:qemu='http://libvirt.org/schemas/domain/qemu/1.0'>
  <name>$(xml_escape "${VM_NAME}")</name>
  <uuid>${vm_uuid}</uuid>
  <metadata>
    <stealthvm:config xmlns:stealthvm="http://stealthvm.local/">
      <stealthvm:version>1.0</stealthvm:version>
      <stealthvm:r4>D1+D2+D3+D4</stealthvm:r4>${edid_meta}
    </stealthvm:config>
  </metadata>

  <memory unit='GiB'>${VM_RAM:-16}</memory>${sgx_maxmem_xml}
  <currentMemory unit='GiB'>${VM_RAM:-16}</currentMemory>

  <memoryBacking>
    <hugepages>
      <page size='${hp_num}' unit='${hp_unit}'/>
    </hugepages>
    <locked/>
    <nosharepages/>
  </memoryBacking>

  <vcpu placement='static'>${VM_VCPUS:-16}</vcpu>

  <cputune>
${cpupin_xml}  </cputune>

  <os>
    <type arch='x86_64' machine='${machine_type}'>hvm</type>
    <loader readonly='yes' secure='yes' type='pflash'>$(xml_escape "$OVMF_CODE")</loader>
    ${nvram_xml}
    <boot dev='hd'/>
    <smbios mode='sysinfo'/>
  </os>

  <!-- ═══ SMBIOS 위조 (R4 D1: libvirt sysinfo + qemu:arg 보완) ═══ -->
  <sysinfo type='smbios'>
    <bios>
      <entry name='vendor'>$(xml_escape "${SMBIOS_BIOS_VENDOR:-Dell Inc.}")</entry>
      <entry name='version'>$(xml_escape "${SMBIOS_BIOS_VERSION:-1.26.0}")</entry>
      <entry name='date'>$(xml_escape "${SMBIOS_BIOS_DATE:-09/14/2024}")</entry>
    </bios>
    <system>
      <entry name='manufacturer'>$(xml_escape "${SMBIOS_SYS_MANUFACTURER:-Dell Inc.}")</entry>
      <entry name='product'>$(xml_escape "${SMBIOS_SYS_PRODUCT:-XPS 15 9510}")</entry>
      <entry name='version'>$(xml_escape "${SMBIOS_SYS_VERSION:-1.0.0}")</entry>
      <entry name='serial'>$(xml_escape "${SMBIOS_SYS_SERIAL:-UNKNOWN}")</entry>
      <entry name='uuid'>${vm_uuid}</entry>
      <entry name='family'>$(xml_escape "${SMBIOS_SYS_FAMILY:-XPS}")</entry>
      <entry name='sku'>$(xml_escape "${SMBIOS_SYS_SKU:-0A62}")</entry>
    </system>
    <baseBoard>
      <entry name='manufacturer'>$(xml_escape "${SMBIOS_BOARD_MANUFACTURER:-Dell Inc.}")</entry>
      <entry name='product'>$(xml_escape "${SMBIOS_BOARD_PRODUCT:-0DXP1F}")</entry>
      <entry name='version'>$(xml_escape "${SMBIOS_BOARD_VERSION:-A00}")</entry>
      <entry name='serial'>$(xml_escape "${SMBIOS_BOARD_SERIAL:-UNKNOWN}")</entry>
      <entry name='asset'>$(xml_escape "${SMBIOS_BOARD_ASSET:-Not Specified}")</entry>
      <entry name='location'>$(xml_escape "${SMBIOS_BOARD_LOCATION:-Part Component}")</entry>
    </baseBoard>
    <chassis>
      <entry name='manufacturer'>$(xml_escape "${SMBIOS_CHASSIS_MANUFACTURER:-Dell Inc.}")</entry>
      <entry name='version'>$(xml_escape "${SMBIOS_CHASSIS_VERSION:-Not Specified}")</entry>
      <entry name='serial'>$(xml_escape "${SMBIOS_CHASSIS_SERIAL:-UNKNOWN}")</entry>
      <entry name='asset'>$(xml_escape "${SMBIOS_CHASSIS_ASSET:-Not Specified}")</entry>
      <entry name='sku'>$(xml_escape "${SMBIOS_SYS_SKU:-0A62}")</entry>
    </chassis>
  </sysinfo>

  <!-- ═══ CPU (R4 D2-cpuid-deep) + Hyper-V Enlightenment + KVM 숨김 ═══ -->
  <cpu mode='host-passthrough' check='partial' migratable='off'>
    <!-- R23: dies/clusters 는 1 유지(실제 die/cluster 계층 없음 → APIC ID 비트
         레이아웃·ACPI PPTT 왜곡 방지). 게스트 CPUID 0x1F 확장 토폴로지는 아래
         qemu:commandline 의 x-force-cpuid-0x1f 로 열거한다(CPUID_1F_MODE). -->
    <topology sockets='${VM_SOCKETS:-1}' dies='1' cores='${VM_CORES:-8}' threads='${VM_THREADS:-2}'/>
    <cache mode='passthrough'/>${maxphysaddr_xml}
    <feature policy='disable' name='hypervisor'/>
    <feature policy='require' name='invtsc'/>
    <feature policy='require' name='x2apic'/>
    <feature policy='$( [[ "${ARAT_PRESENT:-1}" == "1" ]] && echo require || echo disable )' name='arat'/>
    <!-- TSX: IA32_TSX_CTRL(0x122) 와 guest CPUID 일관성. effective 값이
         RTM_DISABLE(bit0)/TSX_CPUID_CLEAR(bit1) 를 요청하면 RTM(CPUID.7.0:EBX.11)
         /HLE(bit4) 를 비광고한다. 주의: host TSX 가 실제로 꺼져 있지 않으면
         CPUID 만으로 XBEGIN #UD 를 보장하지 못한다(host tsx=off 필요). -->
${tsx_feature_frag}${vendor_feature_frag}${sgx_cpu_xml}
  </cpu>

  <features>
    <acpi/>
    <apic/>
$( if [[ "$hv_policy" == "features" ]]; then
cat <<HYPERV
    <hyperv mode='custom'>
      <relaxed state='${HV_RELAXED:-on}'/>
      <vapic state='${HV_VAPIC:-on}'/>
      <spinlocks state='${HV_SPINLOCKS:-on}' retries='${HV_SPINLOCK_RETRIES:-8191}'/>
      <vpindex state='${HV_VPINDEX:-on}'/>
      <runtime state='${HV_RUNTIME:-on}'/>
      <synic state='${HV_SYNIC:-on}'/>
      <stimer state='${HV_STIMER:-on}'>
        <direct state='${HV_STIMER_DIRECT:-on}'/>
      </stimer>
      <reset state='${HV_RESET:-on}'/>
      <vendor_id state='on' value='${HV_VENDOR_ID:-GenuineIntel}'/>
      <frequencies state='${HV_FREQUENCIES:-on}'/>
      <reenlightenment state='${HV_REENLIGHTENMENT:-on}'/>
      <tlbflush state='${HV_TLBFLUSH:-on}'/>
      <ipi state='${HV_IPI:-on}'/>
      <evmcs state='${HV_EVMCS:-on}'/>
    </hyperv>
HYPERV
fi )
    <kvm>
      <hidden state='on'/>
      <hint-dedicated state='on'/>
      <poll-control state='on'/>
    </kvm>
    <vmport state='off'/>
    <smm state='on'/>
    <ioapic driver='${STEALTHVM_IOMMU_IOAPIC_DRIVER:-kvm}'/>
    <pmu state='on'/>
  </features>

  <clock offset='localtime'>
    <timer name='rtc' tickpolicy='catchup'/>
    <timer name='pit' tickpolicy='delay'/>
    <timer name='hpet' present='${HPET_PRESENT:-no}'/>
    <timer name='hypervclock' present='${hypervclock_present}'/>
    <timer name='tsc' present='yes' mode='native'${tsc_frequency}/>
    <timer name='kvmclock' present='no'/>
  </clock>

  <on_poweroff>destroy</on_poweroff>
  <on_reboot>restart</on_reboot>
  <on_crash>destroy</on_crash>

  <pm>
    <suspend-to-mem enabled='no'/>
    <suspend-to-disk enabled='no'/>
  </pm>

  <devices>
    <emulator>$(xml_escape "$emulator_bin")</emulator>

    <!-- ═══ 디스크 (NVMe passthrough 미사용 시) ═══ -->
$(if [[ -z "${NVME_PCI:-}" ]]; then
cat <<DISK
    <disk type='file' device='disk'>
      <driver name='qemu' type='qcow2' cache='writeback' io='threads' discard='unmap'/>
      <source file='$(xml_escape "/var/lib/libvirt/images/${VM_NAME}.qcow2")'/>
      <target dev='sda' bus='sata'/>
    </disk>
DISK
fi)

    <!-- ═══ TPM 2.0 (R4 D4: SHA1+SHA256+SHA384 뱅크) / AR-06: owner explicit ═══ -->
${tpm_backend_block}

    <!-- ═══ Passthrough 디바이스 ═══ -->
${devices_xml}${sgx_memdev_xml}

    <!-- ═══ 최소 에뮬레이션 디바이스 (탐지 벡터 최소화) ═══ -->
    <controller type='usb' index='0' model='qemu-xhci'>
      <address type='pci' domain='0x0000' bus='0x02' slot='0x00' function='0x0'/>
    </controller>
    <controller type='sata' index='0'>
      <address type='pci' domain='0x0000' bus='0x00' slot='0x1f' function='0x2'/>
    </controller>
    <controller type='pci' index='0' model='pcie-root'/>
    <controller type='pci' index='1' model='pcie-root-port'>
      <model name='pcie-root-port'/>
      <target chassis='1' port='0x10'/>
    </controller>${gpu_bridge_xml}

    <input type='mouse' bus='ps2'/>
    <input type='keyboard' bus='ps2'/>

    <!-- virtio 디바이스 완전 금지 (R4 D3 블랙리스트에서 재확인) -->
    <memballoon model='none'/>${iommu_xml}
  </devices>

  <!-- ═══ QEMU 커맨드라인 추가 인자 (R4 D2 + D4) ═══ -->
  <qemu:commandline>
    <!-- 에뮬레이션 디바이스 최소화 -->
    <qemu:arg value='-nodefaults'/>
    <!-- R4 D2: raw -cpu 속성을 단일 libvirt CPU 객체에 -global로 적용 -->
    <qemu:arg value='-global'/>
    <qemu:arg value='host-x86_64-cpu.kvm-pv-enforce-cpuid=on'/>
    <qemu:arg value='-global'/>
    <qemu:arg value='host-x86_64-cpu.enforce=on'/>
    <qemu:arg value='-global'/>
    <qemu:arg value='host-x86_64-cpu.model-id=$(xml_escape "${CPUID_BRAND:-Intel(R) Core(TM) i7-11800H @ 2.30GHz}")'/>
${cpuid_1f_cmdline}

$( if [[ "${OVERCOMMIT_CPU_PM:-on}" == "on" ]]; then
cat <<CPU_PM
    <!-- R4 D2+D4: CPU power management passthrough (OVERCOMMIT_CPU_PM).
         KVM_X86_DISABLE_EXITS_APERFMPERF + HLT + MWAIT + PAUSE 를 한 번에 활성화.
         RDTSC;CPUID;RDTSC 지터 ~1000 cycle -> ~100-300 cycle.
         APERF/MPERF 읽기를 호스트 카운터로 직통. -->
    <qemu:arg value='-overcommit'/>
    <qemu:arg value='cpu-pm=on'/>
CPU_PM
fi )

    <!-- RTC 안정화 -->
    <qemu:arg value='-rtc'/>
    <qemu:arg value='base=localtime,clock=host,driftfix=slew'/>

    <!-- R23 remediation: '-no-hpet' 인자 제거. QEMU 9.0 에서 삭제된 옵션이라
         핀닝된 11.0.3 에 raw qemu:arg 로 넘기면 도메인 기동이 실패한다.
         HPET 비활성은 위 clock 블록의 hpet 타이머(present=no)로 표현된다. -->

    <!-- ═══ R4 D1: SMBIOS 추가 (모듈 10 산출물 — Types 0/1/2/3/4/11/17/22) ═══ -->
${smbios_extra}
${acpi_extra}

    <!-- PIT lost-tick 정책 (원본의 mis-labeled 줄 분리) -->
    <qemu:arg value='-global'/>
    <qemu:arg value='kvm-pit.lost_tick_policy=delay'/>
${waet_env_cmdline}
${iommu_acpi_env_cmdline}
${ich9_env_cmdline}
${hybrid_env_cmdline}${sgx_qemu_args}
  </qemu:commandline>

</domain>
XMLEOF

    # SV-006: fail loudly if generation produced nothing usable (now on the TEMP
    # candidate, before it can replace the live file).
    if [[ ! -s "$tmp_xml" ]] || ! grep -q '<domain' "$tmp_xml"; then
        rm -f "$tmp_xml"
        die "XML 생성 실패: 후보가 비었거나 <domain> 루트 없음 — 기존 $OUTPUT_XML 유지"
    fi

    # 구문 오류는 즉시 거부한다. 최종 스키마 검증은 아래에서 별도로 수행한다.
    if command -v xmllint >/dev/null 2>&1; then
        local xmlerr
        if ! xmlerr="$(xmllint --noout "$tmp_xml" 2>&1)"; then
            log_err "XML well-formedness 실패 — 기존 $OUTPUT_XML 유지:"
            printf '%s\n' "$xmlerr" >&2
            rm -f "$tmp_xml"
            die "생성된 XML 이 well-formed 하지 않음 (이스케이프/조립 오류). 배포 차단."
        fi
        log_ok "XML well-formedness 통과 (xmllint)"
    else
        log_warn "xmllint 미설치 — well-formedness 완전 검증 생략 (설치 권장: libxml2-utils)"
    fi

    # R23: hidden KVM PV enforcement 가드 (규칙: lib/common.sh). 템플릿 수정이나
    # 끼워 넣은 조각(smbios_extra 등) 때문에 <hidden state='on'/> 또는
    # kvm-pv-enforce-cpuid=on 이 빠지거나 덮이면 후보만 버리고 기존 파일은 둔다.
    if ! stealthvm_pv_enforce_check_xml "$tmp_xml" "생성 후보 XML"; then
        rm -f "$tmp_xml"
        die "hidden KVM PV enforcement 가드 실패 — 후보 폐기, 기존 $OUTPUT_XML 유지. 배포 차단."
    fi

    # AR-23: virtio blacklist on the CANDIDATE. The pre-R23 validate_xml ran this
    # on the already-live file and `rm`'d it on a hit; doing it here means a
    # violation discards only the temp and never deletes the previous good file.
    local virtio_hits
    virtio_hits="$(virtio_devices "$tmp_xml")"
    if [[ -n "$virtio_hits" ]]; then
        log_err "virtio 디바이스 감지 — 후보 폐기, 기존 $OUTPUT_XML 유지. 매치: ${virtio_hits//$'\n'/ | }"
        rm -f "$tmp_xml"
        die "virtio 블랙리스트 위반 — 배포 차단"
    fi

    if ! command -v virt-xml-validate >/dev/null; then
        rm -f "$tmp_xml"
        die "virt-xml-validate 없음 — 스키마 미검증, 기존 XML 유지"
    fi
    if ! virt-xml-validate "$tmp_xml" domain; then
        rm -f "$tmp_xml"
        die "도메인 스키마 검증 실패 — 기존 XML 유지"
    fi
    local stage
    if ! sudo mkdir -p /opt/stealthvm || ! stage="$(sudo mktemp "${OUTPUT_XML}.XXXXXXXX")"; then
        rm -f "$tmp_xml"
        die "XML 설치 준비 실패"
    fi
    if ! sudo install -m 0644 "$tmp_xml" "$stage" || ! sudo mv -fT -- "$stage" "$OUTPUT_XML"; then
        sudo rm -f -- "$stage"
        rm -f "$tmp_xml"
        die "XML 설치 실패: $OUTPUT_XML"
    fi
    rm -f "$tmp_xml"

    log_ok "XML 생성 완료: $OUTPUT_XML"
    log_info "XML 크기: $(wc -c < "$OUTPUT_XML") bytes"
}

validate_xml() {
    log_step "XML 검증"
    # ── R4 D3: virtio-* 디바이스 블랙리스트 (XML 전수 검사) ─
    # AR-23: generate_xml already blocks virtio on the candidate BEFORE replacing
    # the live file. This is a defensive re-check on the installed file; on a
    # (should-be-impossible) hit it blocks deployment via die WITHOUT deleting
    # the file — the pre-R23 `rm -f "$OUTPUT_XML"` destroyed the operator's only
    # on-disk definition.
    local virtio_hits
    virtio_hits="$(virtio_devices "$OUTPUT_XML")"
    if [[ -n "$virtio_hits" ]]; then
        log_err "virtio 디바이스 감지 (설치본) — 매치: ${virtio_hits//$'\n'/ | }"
        die "virtio 블랙리스트 위반 — 배포 차단 ($OUTPUT_XML 은 삭제하지 않음, 수동 검토)"
    fi
    log_ok "virtio 블랙리스트 통과 (e1000e / ich9-ahci / qemu-xhci / nvme-passthrough 만 사용)"
}

main() {
    generate_xml
    validate_xml

    log_step "완료"
    echo ""
    log_info "VM 정의:   sudo virsh define $OUTPUT_XML"
    log_info "VM 시작:   sudo virsh start $VM_NAME"
    echo ""
    log_info "다음 단계: 07-deploy.sh 또는 직접 virsh 명령 사용 (OS 를 처음 설치한다면 07-deploy.sh install <iso>)"
    log_info "주의: 직접 virsh define/start 는 07 의 PV enforce 가드를 거치지 않습니다 — docs/pv-msr-enforce-checklist.md 의 확인 명령을 먼저 실행하세요"
}

main "$@"
