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
#   • CPUID 0xB / 0x1F             — topology (SKU 레지스트리 대조: per-core SMT +
#                                     물리코어 + 하이브리드 fail-closed; 0x1F 열거 모드)
#   • CPUID 0x15 / 0x16            — host timing-info (KVM 패치가 호스트값 forwarding; tsc-frequency 아님)
#   • MSR 0x4B564D00..07           — KVM PV (kvm-pv-enforce-cpuid=on)
#   • Host CPU 벤더 불일치          — validate_cpu_vendor (die)
# ═══════════════════════════════════════════════════════════════
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$SCRIPT_DIR/lib/common.sh"
# R23 APIC 토폴로지: SKU 레지스트리(단일 진실 원천). module 06 과 공유한다.
source "$SCRIPT_DIR/lib/sku-topology.sh"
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

# ── 양의 정수 검증 헬퍼 (산술 전; 빈 값/공백/0/음수/비숫자/1+1 거부) ──
_require_pos_int() {
    local name="$1" val="$2"
    if [[ ! "$val" =~ ^[0-9]+$ ]]; then
        die "$name 는 양의 정수여야 합니다 (현재: '$val'). 빈 값/공백/음수/비숫자 거부 — stealthvm.conf 수정 후 재실행."
    fi
    if (( 10#$val <= 0 )); then
        die "$name 는 1 이상이어야 합니다 (현재: '$val')."
    fi
}

# ── CPUID_BRAND(SKU) ↔ VM_SOCKETS × VM_CORES × VM_THREADS × VM_VCPUS 검증 ──
# lib/sku-topology.sh 레지스트리의 SKU 사양과 대조한다:
#   • 숫자 검증(양의 정수) 후 산술
#   • VM_VCPUS == sockets*cores*threads (구조적; <topology>↔<vcpu> 모순 차단)
#   • 대칭 SKU : VM_THREADS==per-core SMT, sockets*cores==물리코어 수
#   • 하이브리드 SKU(P:SMT2 + E:SMT1): 대칭 <topology cores=C threads=T> 로는
#     혼합 SMT 와 물리코어 수를 동시에 표현 불가 → CPUID_STRICT=true 에서 fail-closed
validate_topology() {
    log_step "CPU 토폴로지 일관성 검증"
    # '-'(colon 없음): 미설정이면 기본값, 설정됐지만 빈 값이면 그대로 둬서 아래
    # _require_pos_int 가 거부하도록 한다('${VAR:-N}' 는 빈 값을 기본값으로 가려버림).
    local sockets="${VM_SOCKETS-1}"
    local cores="${VM_CORES-8}"
    local threads="${VM_THREADS-2}"
    local vcpus="${VM_VCPUS-16}"
    local strict="${CPUID_STRICT:-true}"

    _require_pos_int VM_SOCKETS "$sockets"
    _require_pos_int VM_CORES   "$cores"
    _require_pos_int VM_THREADS "$threads"
    _require_pos_int VM_VCPUS   "$vcpus"

    local product=$((sockets * cores * threads))
    if (( product != vcpus )); then
        die "VM_VCPUS($vcpus) != VM_SOCKETS*VM_CORES*VM_THREADS ($sockets*$cores*$threads=$product).
       이 상태로 XML 을 생성하면 <topology> 와 <vcpu> 가 모순되어 libvirt 가 거부하거나
       CPUID leaf 0xB/0x1F 가 설정과 다른 값을 보고한다. VM_VCPUS 또는 토폴로지를 맞춰라."
    fi

    local total_cores=$((sockets * cores))
    local brand="${CPUID_BRAND:-Intel(R) Core(TM) i7-11800H @ 2.30GHz}"

    local rec
    if ! rec="$(sku_topo_lookup "$brand")"; then
        log_warn "CPUID_BRAND '$brand' — SKU 레지스트리 미등재. 토폴로지 교차검증 건너뜀."
        log_warn "  (등재 SKU 는 정확 토큰으로 매칭됨 — 부분 문자열 오매칭 없음. 수동 확인 필수.)"
        return 0
    fi

    local sku hybrid tcores tthreads pcores ecores pthreads ethreads
    sku="$(sku_topo_field "$rec" sku)"
    hybrid="$(sku_topo_field "$rec" hybrid)"
    tcores="$(sku_topo_field "$rec" total_cores)"
    tthreads="$(sku_topo_field "$rec" total_threads)"
    pcores="$(sku_topo_field "$rec" p_cores)"
    ecores="$(sku_topo_field "$rec" e_cores)"
    pthreads="$(sku_topo_field "$rec" p_threads)"
    ethreads="$(sku_topo_field "$rec" e_threads)"

    if [[ "$hybrid" == "1" ]]; then
        # 하이브리드: 기대 논리 CPU = sockets*(P*pt + E*et). 대칭 <topology cores=C threads=T>
        # 는 모든 코어에 동일한 T 를 적용하므로 (혼합 SMT + 물리코어 수) 를 동시에 표현 불가.
        local expected_logical=$(( sockets * (pcores * pthreads + ecores * ethreads) ))
        local symmetric_reports=$(( sockets * cores * threads ))
        # R25: with the QEMU v22 hybrid profile the P/E APIC map and the
        # per-core-type CPUID 0x1A/0x1F values are injected by QEMU, so the
        # stock-QEMU limitations below do not apply.  Keep the XML topology
        # symmetric (24c/24t here); QEMU v22 supplies the core types.
        if [[ "${STEALTHVM_HYBRID_PROFILE:-off}" == "arl-hx" \
              && "$pthreads" == "1" && "$ethreads" == "1" \
              && "$expected_logical" == "$symmetric_reports" ]]; then
            log_ok "하이브리드 프로파일 '${STEALTHVM_HYBRID_PROFILE}': ${pcores}P(×${pthreads}T)+${ecores}E(×${ethreads}T) = ${tcores}c/${tthreads}t — QEMU v22 가 P/E APIC ID·0x1A·0x1F(비대칭 EBX)를 주입한다 — strict 허용."
            return 0
        fi
        log_warn "하이브리드 SKU '$brand' ($sku): ${pcores}P(×${pthreads}T)+${ecores}E(×${ethreads}T) = ${tcores}c/${tthreads}t, 기대 논리 CPU=${expected_logical}."
        log_warn "  현재 대칭 <topology sockets=${sockets} cores=${cores} threads=${threads}> 는 ${symmetric_reports} 논리 CPU(코어×스레드)를 보고 — 혼합 SMT 와 물리코어 수를 동시에 표현 불가."
        log_warn "  (cores=${tcores} threads=2 => $((sockets*tcores*2)) 논리(≠${expected_logical}); cores=${pcores} threads=2 => $((sockets*pcores*2)) 논리이나 물리 ${pcores}c(≠${tcores}); 어느 대칭 조합도 동시 충족 불가.)"
        # stock QEMU 11.0.3 구조적 한계 (읽기 전용 소스 근거; 상세는 docs/r23-apic-topology.md):
        #   • 토폴로지는 단일 대칭곱 — init_topo_info() 가 threads_per_core = ms->smp.threads
        #     (스칼라 1개)로 설정: hw/i386/x86.c:56. 모든 물리 코어의 SMT 폭이 동일.
        #   • -smp 파서가 sockets*dies*clusters*modules*cores*threads == maxcpus 를 강제:
        #     hw/core/machine-smp.c:210-236. 코어별 스레드 수 차등은 표현 불가(파서가 거부).
        #   • CPUID 0x1F/0x0B 가 그 스칼라를 전 vCPU 동일 방출(코어 레벨 EBX=threads_per_core);
        #     per-vCPU 가변은 EDX=apic_id 뿐: target/i386/cpu.c:385,460-470(0x1F)·8674-8690(0x0B).
        #   • CPUID 0x1A(Hybrid Information) 케이스 없음 → default 로 0 방출:
        #     target/i386/cpu.c:9170-9176 (0x1F 다음 case 는 0x24; 0x1A 는 default).
        #   • CPUID.7.0.EDX[15](Hybrid) 비트 이름 미정의 → <feature>/-cpu 로 제어 불가:
        #     target/i386/cpu.c:1219-1230 (FEAT_7_0_EDX.feat_names[15]=NULL).
        log_warn "  stock QEMU 11.0.3 는 코어별 SMT 폭 차등과 CPUID 0x1A core-type 를 방출할 수 없다 (소스 근거는 docs/r23-apic-topology.md)."
        if [[ "$strict" == "true" ]]; then
            die "CPUID_STRICT=true — 하이브리드 P+E 를 stock QEMU 11.0.3/libvirt 로 충실히 열거할 수 없어 fail-closed.
       근거(읽기 전용 소스): 토폴로지는 단일 대칭곱(threads_per_core=ms->smp.threads, hw/i386/x86.c:56;
       -smp 곱==maxcpus 강제, hw/core/machine-smp.c:210-236), CPUID 0x1F/0x0B 가 그 스칼라를 전 vCPU 동일
       방출(target/i386/cpu.c:385,460-470,8674-8690), CPUID 0x1A 케이스 없음→0(default, cpu.c:9170-9176),
       Hybrid 비트 7.0.EDX[15] 이름 미정의(cpu.c:1219-1230). 상세: docs/r23-apic-topology.md.
       해결(권장順):
         (a) 대칭(비-하이브리드) SKU 로 CPUID_BRAND 변경 — P 코어만 ${pcores}c(×2T=$((pcores*2))t)로
             모델링하려면 그 코어수의 대칭 Intel SKU(레지스트리의 hybrid=0 항목) 또는 AMD SKU 를 쓴다.
             그러면 brand·물리코어·0x0B/0x1F·VM_CORES/VM_THREADS 가 서로 일관된다.
         (b) 정확한 하이브리드 열거가 필수라면 지원 스택이 나올 때까지 보류.
         (c) CPUID_STRICT=false — '기대 논리 CPU=${expected_logical} vs 대칭 보고 ${symmetric_reports}'
             불일치(및 0x1F 강제 시 대칭 열거, 0x1A=0)를 감수(비권장; 아래 경고 참조)."
        fi
        log_warn "CPUID_STRICT=false — 경고 후 계속. 게스트 보고 논리 CPU(${symmetric_reports})가 실제 SKU 사양(${expected_logical})과 다르다."
        log_warn "  주의: CPUID_1F_MODE 로 0x1F 를 켜더라도 열거는 대칭(코어별 SMT 차등 없음)이고 CPUID 0x1A core-type=0 이다 — guest 에 하이브리드로 안 보이거나 자기모순(Hybrid 비트만 뜨고 0x1A=0)일 수 있다."
        return 0
    fi

    # 대칭 SKU: 코어당 스레드 + 물리 코어 수 검증.
    local mismatch=0
    if (( threads != pthreads )); then
        mismatch=1
        log_warn "SKU '$brand' ($sku) 는 코어당 ${pthreads} 스레드(SMT)인데 VM_THREADS=${threads}."
        log_warn "  기대 VM_THREADS=${pthreads} (SKU per-core SMT), 설정=${threads}. VM_THREADS 를 ${pthreads} 로 수정."
    fi
    if (( total_cores != tcores )); then
        mismatch=1
        log_warn "SKU '$brand' ($sku) 물리 코어 ${tcores}c vs 토폴로지 ${total_cores}c (=${sockets}s×${cores}c) 불일치."
        log_warn "  CPUID 0x80000002..4 brand string 과 CPUID 0xB/0x1F logical count 가 어긋난다. 기대 sockets*cores=${tcores}, 설정=${total_cores}. VM_CORES/VM_SOCKETS 또는 CPUID_BRAND 수정."
    fi
    if (( mismatch )); then
        if [[ "$strict" == "true" ]]; then
            die "CPUID_STRICT=true — stealthvm.conf 의 VM_CORES/VM_THREADS/VM_SOCKETS 또는 CPUID_BRAND 수정 후 재실행.
       (강제로 넘기려면 CPUID_STRICT=false — 비권장)"
        fi
        log_warn "CPUID_STRICT=false — 경고 후 계속 진행."
        return 0
    fi
    log_ok "토폴로지 일관: ${sockets}s × ${cores}c × ${threads}t = ${vcpus} vCPU, SKU=$sku (${tcores}c/${tthreads}t, per-core ${pthreads}T)"
}

# ── CPUID_1F_MODE 검증 + 0x1F 열거 정책 (06 과 동일 판단 사용) ──
# auto(기본): 레지스트리상 0x1F-capable SKU 에만 적용 / force|on: 강제 /
# off|no: 미적용 / 잘못된 값: fail-closed. force 를 AMD 에 적용: 거부(die).
validate_cpuid_1f() {
    log_step "CPUID 0x1F 열거 모드 검증"
    local mode="${CPUID_1F_MODE:-auto}"
    local brand="${CPUID_BRAND:-Intel(R) Core(TM) i7-11800H @ 2.30GHz}"
    local vendor="${CPUID_VENDOR:-GenuineIntel}"
    local decision="" rc=0
    decision="$(sku_cpuid_1f_decision "$mode" "$brand" "$vendor")" || rc=$?
    case "$rc" in
        0) : ;;
        2) die "CPUID_1F_MODE 값이 잘못됨: '$mode' (허용: auto|force|on|off|no). preflight fail-closed." ;;
        3) die "CPUID_1F_MODE='$mode' (force) 는 AMD/AMD SKU 에 적용 불가 — AMD Zen 은 CPUID 0x1F 를 열거하지 않고(0xB + 0x8000001E topoext), QEMU 는 non-Intel 에서 force 시 cpuid_min_level 을 0x1F 로 올리지도 않아 무효(target/i386/cpu.c:9669-9672). CPUID_1F_MODE=off 로 두거나 Intel SKU 로 변경(fail-closed)." ;;
        *) die "CPUID_1F_MODE 해석 실패 (rc=$rc)." ;;
    esac

    if [[ "$decision" == "on" ]]; then
        local m="${mode,,}" rec cap=0 reg=0
        if rec="$(sku_topo_lookup "$brand")"; then
            reg=1
            case " $rec " in *" cpuid_1f=1 "*) cap=1 ;; esac
        fi
        if [[ "$m" == "force" || "$m" == "on" ]]; then
            if (( reg == 1 && cap == 0 )); then
                log_warn "CPUID_1F_MODE=$mode — SKU '$brand' 는 실제 하드웨어에서 0x1F 를 열거하지 않는 세대지만 강제 적용(운영자 override). 게스트 0x1F 가 실제 SKU 와 달라질 수 있음."
            elif (( reg == 0 )); then
                log_warn "CPUID_1F_MODE=$mode — 미등재 Intel SKU 에 0x1F 강제 적용(운영자 override). 실제 하드웨어 열거 여부 수동 확인 권장."
            fi
        fi
        log_ok "CPUID 0x1F 열거: ON (mode=$mode) — 06 이 -global host-x86_64-cpu.x-force-cpuid-0x1f=on 적용 (dies/clusters 불변)."
    else
        log_ok "CPUID 0x1F 열거: OFF (mode=$mode) — leaf 0x1F 미노출(스톡 동작 유지)."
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

# ── SGX 정책 검증 ──────────────────────────────────────────
# 설정값과 CPUID 프로파일만 본다. host 검사는 modules/06 과 07 이 실행한다.
validate_sgx_policy() {
    local mode="${SGX_MODE:-off}"
    if ! declare -F stealthvm_sgx_mode >/dev/null 2>&1; then
        [[ "$mode" == "off" ]] || die "lib/sgx-policy.sh 가 없어 SGX_MODE='$mode' 를 검증할 수 없음"
        return 0
    fi
    stealthvm_sgx_validate_config || die "SGX_* 설정 오류 (docs/sgx-passthrough.md)"
    [[ "$mode" == "passthrough" ]] || return 0
    stealthvm_sgx_profile_check "${PROFILE_ENV_FILE:-/opt/stealthvm/profile-env}" \
        || die "SGX_MODE=passthrough 를 CPUID 프로파일이 허용하지 않음"
    log_ok "SGX_MODE=passthrough: 설정과 CPUID 프로파일 일치"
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

    local tsc_summary="not set (CPUID_TSC_FREQ; module 16 skips the host TSC check)"
    if [[ -n "${CPUID_TSC_FREQ:-}" ]]; then
        tsc_summary="${CPUID_TSC_FREQ} Hz (CPUID_TSC_FREQ; checked against the host by module 16)"
    fi

    log_step "R4 D2-cpuid-deep 설정 요약"
    echo
    echo "  CPUID Vendor      : ${CPUID_VENDOR:-GenuineIntel}"
    echo "  CPUID Brand       : ${CPUID_BRAND:-Intel(R) Core(TM) i7-11800H @ 2.30GHz}"
    echo "  TSC Frequency     : ${tsc_summary}"
    echo "  Topology          : ${VM_SOCKETS:-1}s × ${VM_CORES:-8}c × ${VM_THREADS:-2}t = ${VM_VCPUS:-16} vCPU"
    echo "  CPUID 0x1F mode   : ${CPUID_1F_MODE:-auto}"
    echo "  SGX mode          : ${SGX_MODE:-off}"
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
    echo "   [v] CPUID 0xB / 0x1F            topology             — SKU 레지스트리(threads/하이브리드) + 0x1F 모드=${CPUID_1F_MODE:-auto}"
    echo "   [v] CPUID 0x15 / 0x16           host timing-info     — KVM 패치 forwarding (CPUID_TIMING_PASSTHROUGH)"
    echo "   [v] MSR 0x4B564D00..07          KVM PV               — kvm-pv-enforce-cpuid=on"
    echo "   [v] MSR unknown read behavior   non-#GP leak         — enforce=on, -kvmclock,-kvm-*"
    echo "   [v] Host vendor != SMBIOS       detection            — validate_cpu_vendor (die)"
    echo
}

main() {
    validate_cpu_vendor
    validate_topology
    validate_cpuid_1f
    validate_hv_vendor_id
    stealthvm_pv_enforce_require_knob   # 아래 요약의 kvm-pv-enforce-cpuid=on 과 conf 가 어긋나면 중단
    validate_sgx_policy
    generate_vendor_feature_fragment
    show_summary

    log_step "완료"
    log_info "다음 단계: 06-xml-generate.sh — 이 preflight 결과를 사용."
    log_info "           (벤더 fragment: $TOPOEXT_FRAG)"
}

main "$@"
