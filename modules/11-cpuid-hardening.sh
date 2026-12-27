#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════
#  모듈 11: CPUID 심화 은닉 (R4 D2-cpuid-deep)
#  06-xml-generate.sh 가 생성할 CPU/HV/KVM XML 블록의 자기모순을
#  사전 검증하고, 벤더 종속 feature fragment 를 export.
#
#  차단 벡터:
#   • CPUID 0x1 ECX[31]           — hypervisor-present
#   • CPUID 0x40000000             — KVMKVMKVM 시그니처 (kvm=off)
#   • CPUID 0x40000001..6          — KVM/HV feature leaf
#   • CPUID 0x80000002..4          — brand string (model-id)
#   • CPUID 0xB / 0x1F             — topology (sockets×cores×threads 검증)
#   • CPUID 0x15 / 0x16            — host timing-info (KVM 패치가 호스트값 forwarding; tsc-frequency 아님)
#   • MSR 0x4B564D00..07           — KVM PV (kvm-pv-enforce-cpuid=on)
#   • Host CPU 벤더 불일치          — validate_cpu_vendor (die)
# ═══════════════════════════════════════════════════════════════
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$SCRIPT_DIR/lib/common.sh"
load_config "$SCRIPT_DIR/stealthvm.conf"

FRAG_DIR="/opt/stealthvm/cpuid"
TOPOEXT_FRAG="${FRAG_DIR}/topoext-feature.xml"

# ── host CPU 벤더 ↔ CPUID_VENDOR ↔ SMBIOS 교차 검증 ─────────
validate_cpu_vendor() {
    log_step "CPU 벤더 일관성 검증"
    detect_cpu

    local declared="${CPUID_VENDOR:-GenuineIntel}"
    local declared_type
    case "$declared" in
        GenuineIntel) declared_type="intel" ;;
        AuthenticAMD) declared_type="amd"   ;;
        *) die "CPUID_VENDOR 는 GenuineIntel 또는 AuthenticAMD 여야 함 (현재: '$declared')" ;;
    esac

    if [[ "$CPU_TYPE" != "$declared_type" ]]; then
        die "호스트 CPU('$CPU_VENDOR'=$CPU_TYPE) 와 CPUID_VENDOR('$declared') 불일치.
       host-passthrough 는 호스트 vendor 를 CPUID 0x0 로 노출하므로
       SMBIOS/XML 과 다르면 치명적 탐지 (Vanguard/EAC 1-shot kill).
       해결: stealthvm.conf 의 CPUID_VENDOR 를 호스트에 맞추거나,
             호스트를 바꾼 뒤 다시 실행."
    fi

    local smbios_cpu="${SMBIOS_CPU_MANUFACTURER:-}"
    if [[ -n "$smbios_cpu" ]]; then
        case "$declared_type" in
            intel)
                if [[ "$smbios_cpu" != *Intel* ]]; then
                    die "CPUID_VENDOR=GenuineIntel 인데 SMBIOS_CPU_MANUFACTURER='$smbios_cpu' (Intel 미포함)"
                fi
                ;;
            amd)
                if [[ "$smbios_cpu" != *"Advanced Micro Devices"* && "$smbios_cpu" != *AMD* ]]; then
                    die "CPUID_VENDOR=AuthenticAMD 인데 SMBIOS_CPU_MANUFACTURER='$smbios_cpu' (AMD 미포함)"
                fi
                ;;
        esac
    fi

    log_ok "CPU 벤더 일관: host=$CPU_TYPE, CPUID='$declared', SMBIOS='$smbios_cpu'"
}

# ── CPUID_BRAND ↔ VM_SOCKETS × VM_CORES × VM_THREADS 검증 ──
validate_topology() {
    log_step "CPU 토폴로지 일관성 검증"
    local sockets="${VM_SOCKETS:-1}"
    local cores="${VM_CORES:-8}"
    local threads="${VM_THREADS:-2}"
    local vcpus="${VM_VCPUS:-16}"
    local expected=$((sockets * cores * threads))

    if (( expected != vcpus )); then
        die "VM_VCPUS($vcpus) != VM_SOCKETS*VM_CORES*VM_THREADS ($sockets*$cores*$threads=$expected).
       이 상태로 XML 을 생성하면 <topology> 와 <vcpu> 가 모순되어 libvirt 가 거부하거나
       CPUID leaf 0xB/0x1F 가 설정과 다른 값을 보고한다."
    fi

    local total_cores=$((sockets * cores))
    local brand="${CPUID_BRAND:-Intel(R) Core(TM) i7-11800H @ 2.30GHz}"
    local brand_cores=""

    case "$brand" in
        *"i3-10100"*|*"i3-10300"*|*"i3-12100"*) brand_cores=4 ;;
        *"i5-10400"*|*"i5-10500"*|*"i5-11400"*|*"i5-11500"*|*"i5-11600"*|*"i5-9600"*|*"Ryzen 5 5600X"*|*"Ryzen 5 7600X"*) brand_cores=6 ;;
        *"i7-9700"*|*"i7-10700"*|*"i7-11700"*|*"i7-11800H"*|*"i9-9900"*|*"i9-11900"*|*"Ryzen 7 5800X"*|*"Ryzen 7 5700X"*|*"Ryzen 7 7700X"*) brand_cores=8 ;;
        *"i5-12600K"*|*"i5-12600KF"*) brand_cores=10 ;;
        *"i7-12700"*|*"Ryzen 9 5900X"*|*"Ryzen 9 7900X"*) brand_cores=12 ;;
        *"i5-13600K"*|*"i5-14600K"*) brand_cores=14 ;;
        *"i7-13700K"*|*"i7-14700K"*|*"i9-12900"*|*"Ryzen 9 5950X"*|*"Ryzen 9 7950X"*) brand_cores=16 ;;
        *"i9-13900K"*|*"i9-14900K"*) brand_cores=24 ;;
        *)
            log_warn "CPUID_BRAND '$brand' — 코어 수 사전등록 안됨. 토폴로지 교차검증 건너뜀."
            log_warn "안티치트는 brand string 과 CPUID 0xB/0x1F 코어수 일치를 검사함. 수동 확인 필수."
            return 0
            ;;
    esac

    if (( brand_cores != total_cores )); then
        log_warn "Brand '$brand' (${brand_cores}c) vs 토폴로지 ${total_cores}c 불일치."
        log_warn "  CPUID 0x80000002..4 brand string 과 CPUID 0xB logical count 가 다르면"
        log_warn "  EAC/Vanguard 최신 빌드가 이 교차검증에서 즉시 flag."
        if [[ "${CPUID_STRICT:-true}" == "true" ]]; then
            die "CPUID_STRICT=true — stealthvm.conf 의 VM_CORES/VM_THREADS 또는 CPUID_BRAND 수정 후 재실행.
       (강제로 넘기려면 CPUID_STRICT=false — 비권장)"
        fi
    else
        log_ok "토폴로지 일관: ${sockets}s × ${cores}c × ${threads}t = ${vcpus} vCPU, brand=${brand_cores}c"
    fi
}

# ── AMD 전용 feature fragment (06 이 cat) ───────────────────
generate_vendor_feature_fragment() {
    log_step "벤더 종속 feature fragment 생성"
    sudo mkdir -p "$FRAG_DIR"

    if [[ "${CPUID_VENDOR:-GenuineIntel}" == "AuthenticAMD" ]]; then
        cat <<'EOF' | sudo tee "$TOPOEXT_FRAG" >/dev/null
    <feature policy='require' name='topoext'/>
EOF
        log_ok "AMD topoext fragment: $TOPOEXT_FRAG"
    else
        sudo install -m 644 /dev/null "$TOPOEXT_FRAG"
        log_ok "Intel 호스트 — 벤더 종속 feature 없음 (빈 fragment)"
    fi
}

# ── HV_POLICY 해석 ─────────────────────────────────────────
# 해석한 정책(features|hidden)을 이름이 $1 인 변수에 넣는다.
# 미설정·빈 값은 features. $(...) 안에서 die를 호출하면 서브셸만 끝나므로
# 직접 변수에 대입한다.
_resolve_hv_policy() {
    case "${HV_POLICY:-features}" in
        features|hidden)
            printf -v "$1" '%s' "${HV_POLICY:-features}"
            ;;
        *)
            die "HV_POLICY 는 features 또는 hidden 이어야 합니다 (현재: '${HV_POLICY}')."
            ;;
    esac
}

# ── HV vendor_id 검증 ──────────────────────────────────────
validate_hv_vendor_id() {
    local policy=""
    _resolve_hv_policy policy
    if [[ "$policy" == "hidden" ]]; then
        log_info "HV_POLICY=hidden — <hyperv> 그룹을 생략하므로 HV_VENDOR_ID 검증 건너뜀"
        return 0
    fi

    local hv="${HV_VENDOR_ID:-GenuineIntel}"
    if (( ${#hv} > 12 )); then
        die "HV_VENDOR_ID 는 12바이트 이하 (현재: '${hv}', ${#hv}B)."
    fi
    case "$hv" in
        "Microsoft Hv"|"GenuineIntel"|"AuthenticAMD"|"VMwareVMware")
            log_ok "HV_VENDOR_ID='$hv' 허용 패턴"
            ;;
        *)
            log_warn "HV_VENDOR_ID='$hv' — 알려진 벤더 스트링이 아님. 안티치트 사전매칭에서 튈 수 있음."
            ;;
    esac
}

show_summary() {
    local policy="" hv_vendor_summary hv_mode_summary hv_feature_summary
    _resolve_hv_policy policy
    if [[ "$policy" == "hidden" ]]; then
        hv_vendor_summary="not used (HV_VENDOR_ID ignored)"
        hv_mode_summary="omitted (HV_POLICY=hidden)"
        hv_feature_summary="   [-] CPUID 0x40000001..6         KVM/HV feature leaf  — omitted with <hyperv> (HV_POLICY=hidden)"
    else
        hv_vendor_summary="${HV_VENDOR_ID:-GenuineIntel}"
        hv_mode_summary="custom (full enlightenment set)"
        hv_feature_summary="   [v] CPUID 0x40000001..6         KVM/HV feature leaf  — custom HV enlightenment"
    fi

    log_step "R4 D2-cpuid-deep 설정 요약"
    echo
    echo "  CPUID Vendor      : ${CPUID_VENDOR:-GenuineIntel}"
    echo "  CPUID Brand       : ${CPUID_BRAND:-Intel(R) Core(TM) i7-11800H @ 2.30GHz}"
    echo "  TSC Frequency     : ${CPUID_TSC_FREQ:-2304000000} Hz"
    echo "  Topology          : ${VM_SOCKETS:-1}s × ${VM_CORES:-8}c × ${VM_THREADS:-2}t = ${VM_VCPUS:-16} vCPU"
    echo "  Hyper-V vendor_id : ${hv_vendor_summary}"
    echo "  Hyper-V mode      : ${hv_mode_summary}"
    echo "  KVM signature     : hidden (kvm=off via <kvm><hidden state='on'/>)"
    echo "  KVM PV MSRs       : disabled + enforce (#GP on unadvertised access)"
    echo
    echo "  차단되는 탐지 벡터:"
    echo "   [v] CPUID 0x1 ECX[31]           hypervisor-present   — <feature disable>"
    echo "   [v] CPUID 0x40000000            KVMKVMKVM            — -cpu kvm=off"
    echo "${hv_feature_summary}"
    echo "   [v] CPUID 0x80000002..4         brand string         — -cpu model-id=..."
    echo "   [v] CPUID 0xB / 0x1F            topology             — sockets*cores*threads 검증"
    echo "   [v] CPUID 0x15 / 0x16           host timing-info     — KVM 패치 forwarding (CPUID_TIMING_PASSTHROUGH)"
    echo "   [v] MSR 0x4B564D00..07          KVM PV               — kvm-pv-enforce-cpuid=on"
    echo "   [v] MSR unknown read behavior   non-#GP leak         — enforce=on, -kvmclock,-kvm-*"
    echo "   [v] Host vendor != SMBIOS       detection            — validate_cpu_vendor (die)"
    echo
}

main() {
    validate_cpu_vendor
    validate_topology
    validate_hv_vendor_id
    generate_vendor_feature_fragment
    show_summary

    log_step "완료"
    log_info "다음 단계: 06-xml-generate.sh — 이 preflight 결과를 사용."
    log_info "           (벤더 fragment: $TOPOEXT_FRAG)"
}

main "$@"
