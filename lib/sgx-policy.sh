#!/usr/bin/env bash
# lib/sgx-policy.sh -- StealthVM R23 Intel SGX passthrough 정책 (단일 진실 원천)
#
# modules/06(XML 생성), 07(배포), 11(CPUID preflight), 29(정합성)가 공유한다.
# 설계와 QEMU/libvirt/Linux 소스 근거: docs/sgx-passthrough.md
#
# 검사 함수의 반환 코드
#   0 통과 | 1 위반 또는 미지원 | 2 확인 불가(INCOMPLETE)
# passthrough 는 1 과 2 를 모두 거부한다. 진단은 log_*(stderr)로만 낸다.
#
# 설정 (stealthvm.conf)
#   SGX_MODE           off(기본) | passthrough
#   SGX_EPC_SIZE       <정수>K|M|G, 2MiB 배수 (기본 64M)
#   SGX_EPC_PREALLOC   on 만 지원 (libvirt 가 sgx-epc 를 항상 prealloc 한다)
#   SGX_EPC_NODE       0 만 지원 (생성 도메인의 guest NUMA 셀은 하나다)
#   SGX_PROVISIONKEY   off(기본) | on
#   SGX_KERNEL_CONFIG  커널 config 파일 경로 (자동 탐색 대신 사용)
# 테스트 전용
#   STEALTHVM_SGX_SYSROOT  /proc, /sys, /dev, /boot, /lib 를 읽을 대체 루트

if [[ -n "${_STEALTHVM_SGX_POLICY_LOADED:-}" ]]; then
    return 0 2>/dev/null || exit 0
fi
_STEALTHVM_SGX_POLICY_LOADED=1

# ── 설정 ───────────────────────────────────────────────────
stealthvm_sgx_mode() {
    local mode="${SGX_MODE:-off}"
    case "$mode" in
        off|passthrough) printf '%s\n' "$mode" ;;
        *)
            log_err "SGX_MODE='$mode' 는 지원하지 않는 값입니다 (off | passthrough)"
            return 1
            ;;
    esac
}

# SGX_EPC_SIZE 를 KiB 로 출력한다.
stealthvm_sgx_epc_kib() {
    local raw="${SGX_EPC_SIZE:-64M}" kib
    if [[ ! "$raw" =~ ^([1-9][0-9]{0,6})([KMG])$ ]]; then
        log_err "SGX_EPC_SIZE='$raw' 형식 오류 — <정수>K|M|G 로 지정하세요 (예: 64M)"
        return 1
    fi
    kib="${BASH_REMATCH[1]}"
    case "${BASH_REMATCH[2]}" in
        M) kib=$((kib * 1024)) ;;
        G) kib=$((kib * 1048576)) ;;
    esac
    if (( kib % 2048 != 0 )); then
        log_err "SGX_EPC_SIZE='$raw' 는 2MiB 배수가 아닙니다 — libvirt 가 2MiB 로 올림해 실제 크기가 달라집니다"
        return 1
    fi
    printf '%s\n' "$kib"
}

# passthrough 설정값을 검증한다. off 면 SGX_MODE 만 본다.
stealthvm_sgx_validate_config() {
    local mode rc=0
    mode="$(stealthvm_sgx_mode)" || return 1
    [[ "$mode" == "passthrough" ]] || return 0

    stealthvm_sgx_epc_kib >/dev/null || rc=1
    if [[ "${SGX_EPC_PREALLOC:-on}" != "on" ]]; then
        log_err "SGX_EPC_PREALLOC='${SGX_EPC_PREALLOC}' 는 적용할 수 없습니다 — libvirt 는 sgx-epc 를 항상 prealloc=on 으로 만듭니다"
        rc=1
    fi
    if [[ "${SGX_EPC_NODE:-0}" != "0" ]]; then
        log_err "SGX_EPC_NODE='${SGX_EPC_NODE}' 는 적용할 수 없습니다 — 생성 도메인의 guest NUMA 노드는 0 하나입니다"
        rc=1
    fi
    case "${SGX_PROVISIONKEY:-off}" in
        on|off) ;;
        *) log_err "SGX_PROVISIONKEY='${SGX_PROVISIONKEY}' 는 on 또는 off 여야 합니다"; rc=1 ;;
    esac
    # 아래 두 값으로 <maxMemory> 와 <numa> 를 계산한다.
    if [[ ! "${VM_RAM:-16}" =~ ^[1-9][0-9]{0,5}$ ]]; then
        log_err "VM_RAM='${VM_RAM}' 은 GiB 단위의 양의 정수여야 합니다"
        rc=1
    fi
    if [[ ! "${VM_VCPUS:-16}" =~ ^[1-9][0-9]{0,3}$ ]]; then
        log_err "VM_VCPUS='${VM_VCPUS}' 는 양의 정수여야 합니다"
        rc=1
    fi
    return "$rc"
}

# ── CPUID 프로파일 ─────────────────────────────────────────
# 클라이언트 Core 는 11세대부터 SGX 가 없다. 그런 브랜드면 0, 아니거나 알 수 없으면 1.
# 5자리 번호와 1로 시작하는 4자리 번호(1065G7, 1165G7, 1260P)는 앞 두 자리가 세대다.
_stealthvm_sgx_brand_lacks_sgx() {
    local re='[Ii][3579]-([0-9]{4,5})' num gen
    case "${1:-}" in
        *"Core(TM) Ultra"*|*"Core Ultra"*) return 0 ;;
    esac
    [[ "${1:-}" =~ $re ]] || return 1
    num="${BASH_REMATCH[1]}"
    if (( ${#num} == 5 )) || [[ "$num" == 1* ]]; then
        gen="${num:0:2}"
    else
        gen="${num:0:1}"
    fi
    (( gen >= 11 ))
}

# guest 에 선언한 CPUID 프로파일이 SGX 를 가질 수 있는지 확인한다.
# $1 = profile-env 경로(선택). 호출자의 변수를 바꾸지 않도록 서브셸에서 읽는다.
stealthvm_sgx_profile_check() (
    rc=0
    if [[ -n "${1:-}" && -r "$1" ]]; then
        # shellcheck disable=SC1090
        . "$1"
    fi
    name="${STEALTHVM_PROFILE_NAME:-?}"

    if [[ "${CPUID_VENDOR:-GenuineIntel}" != "GenuineIntel" ]]; then
        log_err "CPUID_VENDOR='${CPUID_VENDOR}' — SGX 는 Intel 전용입니다"
        rc=1
    fi
    case "${STEALTHVM_PROFILE_INT:-}:${STEALTHVM_PROFILE_SGX:-}" in
        [5-8]:*)
            log_err "프로파일 '$name' 은 AMD 입니다 — SGX passthrough 와 함께 쓸 수 없습니다"
            rc=1
            ;;
        *:1|*:host) ;;
        *:0)
            log_err "프로파일 '$name' 의 CPU 에는 SGX 가 없습니다 — STEALTHVM_PROFILE 을 icx-sp, spr-sp, off 중 하나로 바꾸고 모듈 00 을 다시 실행하세요"
            rc=1
            ;;
        *)
            log_err "INCOMPLETE: profile-env 에 STEALTHVM_PROFILE_SGX 가 없습니다 — 모듈 00 을 다시 실행하세요"
            (( rc != 0 )) || rc=2
            ;;
    esac
    # 기본 브랜드는 modules/06 이 model-id 로 내보내는 값과 같아야 한다.
    brand="${CPUID_BRAND:-Intel(R) Core(TM) i7-11800H @ 2.30GHz}"
    if _stealthvm_sgx_brand_lacks_sgx "$brand"; then
        if [[ "${CPUID_STRICT:-true}" == "true" ]]; then
            log_err "CPUID_BRAND='$brand' 는 SGX 가 없는 CPU 입니다 — host CPU 에 맞는 브랜드로 바꾸세요"
            rc=1
        else
            log_warn "CPUID_BRAND='$brand' 는 SGX 가 없는 CPU 입니다 (CPUID_STRICT=false 라 계속)"
        fi
    fi
    exit "$rc"
)

# ── host ───────────────────────────────────────────────────
# host /proc/cpuinfo 첫 프로세서의 필드 값. 필드가 없으면 1, 파일을 못 읽으면 2.
stealthvm_sgx_cpuinfo_field() {
    local file="${STEALTHVM_SGX_SYSROOT:-}/proc/cpuinfo" line key
    [[ -r "$file" ]] || return 2
    while IFS= read -r line; do
        key="${line%%:*}"
        key="${key%"${key##*[![:space:]]}"}"
        if [[ "$key" == "$1" ]]; then
            line="${line#*:}"
            printf '%s\n' "${line# }"
            return 0
        fi
    done < "$file"
    return 1
}

# host CPU flags 에 $1 이 있으면 0, 없으면 1, 확인할 수 없으면 2.
stealthvm_sgx_host_has_flag() {
    local flags
    flags="$(stealthvm_sgx_cpuinfo_field flags)" || return $?
    [[ " $flags " == *" $1 "* ]]
}

# libvirt 가 $1.$2 이상이면 0, 낮으면 1, 확인할 수 없으면 2.
stealthvm_sgx_libvirt_at_least() {
    local ver
    ver="$(virsh --version 2>/dev/null)" || return 2
    [[ "$ver" =~ ^([0-9]{1,4})\.([0-9]{1,4}) ]] || return 2
    (( 10#${BASH_REMATCH[1]} * 10000 + 10#${BASH_REMATCH[2]} >= $1 * 10000 + $2 ))
}

# 실행 중인 커널의 CONFIG_X86_SGX_KVM 을 "<y|n> <경로>" 로 출력한다.
# 읽을 수 있는 config 가 없으면 2.
_stealthvm_sgx_kernel_config() {
    local root="${STEALTHVM_SGX_SYSROOT:-}" rel="" f state
    local -a files
    if [[ -n "${SGX_KERNEL_CONFIG:-}" ]]; then
        files=("$SGX_KERNEL_CONFIG")
    else
        if [[ -r "$root/proc/sys/kernel/osrelease" ]]; then
            read -r rel < "$root/proc/sys/kernel/osrelease" || true
        fi
        files=("$root/proc/config.gz" "$root/boot/config-$rel"
               "$root/lib/modules/$rel/config" "$root/lib/modules/$rel/build/.config")
    fi
    for f in "${files[@]}"; do
        [[ -f "$f" && -r "$f" ]] || continue
        state="$(
            case "$f" in
                *.gz) gzip -dc -- "$f" ;;
                *)    cat -- "$f" ;;
            esac 2>/dev/null | awk '
                /^CONFIG_/ { n = 1 }
                $0 == "CONFIG_X86_SGX_KVM=y" { y = 1 }
                END { print y ? "y" : (n ? "n" : "") }'
        )" || true
        [[ -n "$state" ]] || continue
        printf '%s %s\n' "$state" "$f"
        return 0
    done
    return 2
}

# stealthvm_sgx_host_preflight 의 지역 변수 fails/unknowns 를 올린다.
_stealthvm_sgx_fail()    { log_err "SGX host: $*"; fails=$((fails + 1)); }
_stealthvm_sgx_unknown() { log_err "SGX host INCOMPLETE: $*"; unknowns=$((unknowns + 1)); }

# 이 host 가 SGX passthrough 를 실행할 수 있는지 확인한다. 값을 추정해 채우지 않는다.
stealthvm_sgx_host_preflight() {
    local root="${STEALTHVM_SGX_SYSROOT:-}" fails=0 unknowns=0
    local vendor="" kvmdir param="" kcfg dev vepc=0 f n best=-1 kib rc=0

    if [[ -n "$root" ]]; then
        log_warn "STEALTHVM_SGX_SYSROOT=$root — 대체 루트를 읽은 결과이며 실제 host 검증이 아닙니다"
    fi
    kib="$(stealthvm_sgx_epc_kib)" || return 1

    # CPU 와 BIOS. BIOS 가 SGX 나 VMX 를 끄면 커널이 해당 플래그를 지운다(feat_ctl.c).
    vendor="$(stealthvm_sgx_cpuinfo_field vendor_id)" || rc=$?
    if (( rc == 2 )); then
        _stealthvm_sgx_unknown "$root/proc/cpuinfo 를 읽을 수 없음"
    elif [[ "$vendor" != "GenuineIntel" ]]; then
        _stealthvm_sgx_fail "CPU 벤더가 '${vendor:-없음}' — SGX 는 Intel 전용"
    else
        stealthvm_sgx_host_has_flag sgx \
            || _stealthvm_sgx_fail "cpuinfo 에 sgx 플래그 없음 — CPU 미지원, BIOS 에서 비활성, 또는 nosgx 부트 옵션"
        stealthvm_sgx_host_has_flag vmx \
            || _stealthvm_sgx_fail "cpuinfo 에 vmx 플래그 없음 — BIOS 에서 VT-x 활성화 필요"
        stealthvm_sgx_host_has_flag sgx_lc \
            || log_warn "SGX host: sgx_lc 없음(Launch Control 잠김) — Linux guest 의 /dev/sgx_enclave 는 생기지 않습니다"
    fi

    # KVM. sgx 파라미터는 CONFIG_X86_SGX_KVM 으로 빌드한 kvm_intel 에만 있다.
    kvmdir="$root/sys/module/kvm_intel"
    if [[ ! -d "$kvmdir" ]]; then
        _stealthvm_sgx_unknown "kvm_intel 이 적재되지 않음 — modprobe kvm_intel 후 다시 실행"
    elif [[ ! -e "$kvmdir/parameters/sgx" ]]; then
        _stealthvm_sgx_fail "kvm_intel 에 sgx 파라미터 없음 — CONFIG_X86_SGX_KVM 없이 빌드됨"
    elif ! param="$(cat "$kvmdir/parameters/sgx" 2>/dev/null)"; then
        _stealthvm_sgx_unknown "$kvmdir/parameters/sgx 를 읽을 수 없음"
    else
        case "$param" in
            Y|1) ;;
            N|0) _stealthvm_sgx_fail "kvm_intel.sgx=$param — kvm_intel sgx=1 로 다시 적재 필요" ;;
            *)   _stealthvm_sgx_unknown "kvm_intel.sgx='$param' 를 해석할 수 없음" ;;
        esac
    fi

    # 장치 노드. libvirt 는 sgx-epc 도메인에 두 노드를 모두 넘긴다.
    for dev in sgx_vepc sgx_provision; do
        f="$root/dev/$dev"
        if [[ -c "$f" || ( -n "$root" && -e "$f" ) ]]; then
            [[ "$dev" != "sgx_vepc" ]] || vepc=1
        else
            _stealthvm_sgx_fail "$f 없음 — host 커널이 SGX 를 초기화하지 못함 (dmesg | grep -i sgx)"
        fi
    done

    if kcfg="$(_stealthvm_sgx_kernel_config)"; then
        [[ "${kcfg%% *}" == "y" ]] \
            || _stealthvm_sgx_fail "커널 config(${kcfg#* })에 CONFIG_X86_SGX_KVM=y 없음"
    elif [[ -z "${SGX_KERNEL_CONFIG:-}" && "$param" =~ ^[Y1]$ ]] && (( vepc )); then
        # 두 신호 모두 CONFIG_X86_SGX_KVM=y 일 때만 빌드되는 코드가 만든다.
        log_info "SGX host: 커널 config 는 찾지 못했지만 kvm_intel.sgx 와 /dev/sgx_vepc 로 CONFIG_X86_SGX_KVM 을 확인"
    else
        _stealthvm_sgx_unknown "커널 config 를 읽을 수 없음 — SGX_KERNEL_CONFIG 로 경로를 지정하세요"
    fi

    # EPC 용량. libvirt 는 첫 EPC 섹션보다 큰 요청을 거부한다. sysfs 로는 어느 노드가 첫
    # 섹션인지 알 수 없어, 여기서는 가장 큰 노드로도 부족한 요청만 막는다.
    for f in "$root"/sys/devices/system/node/node*/x86/sgx_total_bytes; do
        [[ -r "$f" ]] || continue
        n="$(cat "$f" 2>/dev/null)" || continue
        [[ "$n" =~ ^[0-9]{1,18}$ ]] || continue
        if (( 10#$n > best )); then best=$((10#$n)); fi
    done
    if (( best < 0 )); then
        log_warn "SGX host: sgx_total_bytes 가 없어 EPC 용량을 확인하지 못함 — define/start 단계에서 libvirt 와 QEMU 가 검사합니다"
    elif (( best < kib * 1024 )); then
        _stealthvm_sgx_fail "요청 EPC ${kib} KiB > host 노드의 최대 EPC $((best / 1024)) KiB"
    fi

    rc=0
    stealthvm_sgx_libvirt_at_least 9 5 || rc=$?
    case "$rc" in
        1) _stealthvm_sgx_fail "libvirt 9.5.0 이상 필요 (현재: $(virsh --version 2>/dev/null))" ;;
        2) _stealthvm_sgx_unknown "virsh 로 libvirt 버전을 확인할 수 없음" ;;
    esac

    if (( fails > 0 )); then return 1; fi
    if (( unknowns > 0 )); then return 2; fi
    log_ok "SGX host preflight 통과 (EPC ${kib} KiB, kvm_intel.sgx=$param)"
}

# ── 생성된 도메인 XML ──────────────────────────────────────
# SGX 구성을 none | hidden | passthrough | inconsistent 로 출력한다. 못 읽으면 2.
stealthvm_sgx_xml_state() {
    local line epc=0 req=0 off=0
    [[ -r "$1" ]] || return 2
    while IFS= read -r line; do
        case "${line#"${line%%[![:space:]]*}"}" in
            "<memory model='sgx-epc'>"*) epc=1 ;;
            "<feature policy='require' name='sgx'/>"*) req=1 ;;
            "<feature policy='disable' name='sgx'/>"*) off=1 ;;
            "<qemu:arg value='host-x86_64-cpu.sgx=off'/>"*) off=1 ;;
        esac
    done < "$1"
    case "$epc$req$off" in
        000) printf 'none\n' ;;
        001) printf 'hidden\n' ;;
        110) printf 'passthrough\n' ;;
        *)   printf 'inconsistent\n' ;;
    esac
}
