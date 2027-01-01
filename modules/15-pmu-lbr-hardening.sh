#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════
#  모듈 15: KVM MTRR/PAT/SMM/PMU/LBR 하드닝 (R5.1 D2 + D4)
#
#  R5 → R5.1:
#   • apply_r5_kvm_patches: 심볼릭 링크 shim → cp -al 하드링크 복사
#     (patch -p1 가 실제 파일에 적용되게, 실패는 log_warn 로 계속)
#   • r5_modprobe_conf: host 벤더 자동 판정, Intel 에서 kvm_amd 생략
#   • r5_mtrrcap_compose: (VCNT, WC) 튜플, AMD Zen2+ WC=1 (과거 WC=0 오류)
#   • r5_compose_turbo_ratio: 평탄 fill → SKU 별 per-core turbo bins
#   • r5_perf_caps_for_brand: ICL/ADL/RPL/MTL 별 분리 (과거 고정 0x6C7FA83)
#   • _r5_derive_smrr: BIOS 2019-2024 TSEG 풀, PHYSMASK 정렬 매칭
#   • SMI 지터 기본값 5/2000 us (smm-latency.patch 의 heavy-tail mixture)
# ═══════════════════════════════════════════════════════════════
set -euo pipefail
# F-15: use the shared convention -- STEALTHVM_ROOT is the repo root, resolved
# the same way as modules 16-29 and overridable by the caller. The old
# SCRIPT_DIR here held the REPO ROOT (dirname/..), the opposite of lib/common.sh
# where SCRIPT_DIR is the running script's own directory; that inversion was a
# maintenance trap. All repo-root-relative paths below now use STEALTHVM_ROOT.
STEALTHVM_ROOT="${STEALTHVM_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
# shellcheck source=lib/common.sh
source "$STEALTHVM_ROOT/lib/common.sh"

R5_OUT_DIR="/opt/stealthvm/r5"
R5_MODPROBE_CONF="/etc/modprobe.d/kvm-stealthvm-r5.conf"
R5_CPU_FRAGMENT="$R5_OUT_DIR/qemu-cpu-props.xml"
R5_ENV_FILE="$R5_OUT_DIR/env"
R5_PATCH_DIR="$STEALTHVM_ROOT/patches/kvm"
R5_PROFILE_CORPUS="$STEALTHVM_ROOT/templates/profile-corpus.sh"

r5_sku_lookup() {
    local brand="$1"
    case "$brand" in
        *"i3-10100"*) echo "36 43 8 8" ;;
        *"i3-10300"*) echo "37 46 8 8" ;;
        *"i3-12100"*) echo "33 43 8 8" ;;
        *"i5-9600"*)  echo "29 46 8 8" ;;
        *"i5-10400"*) echo "29 43 8 8" ;;
        *"i5-10500"*) echo "31 46 8 8" ;;
        *"i5-11400"*) echo "26 44 8 8" ;;
        *"i5-11500"*) echo "27 44 8 8" ;;
        *"i5-11600"*) echo "29 48 8 8" ;;
        *"i5-12600K"*) echo "37 49 8 8" ;;
        *"i5-13600K"*) echo "35 51 8 8" ;;
        *"i5-14600K"*) echo "35 53 8 8" ;;
        *"i7-9700"*)  echo "30 47 8 8" ;;
        *"i7-10700"*) echo "29 47 8 8" ;;
        *"i7-11700"*) echo "25 49 8 8" ;;
        *"i7-11800H"*) echo "23 46 8 8" ;;
        *"i7-12700"*) echo "36 49 8 8" ;;
        *"i7-13700K"*) echo "34 54 8 8" ;;
        *"i7-14700K"*) echo "34 56 8 8" ;;
        *"i9-9900"*)  echo "36 50 8 8" ;;
        *"i9-11900"*) echo "25 53 8 8" ;;
        *"i9-12900"*) echo "32 52 8 8" ;;
        *"i9-13900K"*) echo "30 58 8 8" ;;
        *"i9-14900K"*) echo "32 60 8 8" ;;
        # Arrow Lake-HX: 실기 MSR 0xCE = 0x0804083cf1811f00 → base ratio 31,
        # max_eff 8, min_op 4. CPUID 0x16 base 3100 MHz 와 일치한다.
        # (공칭 P-core base 2.7 GHz 는 MSR 0x648 의 값이다.)
        *"Ultra 9 275HX"*) echo "31 54 8 4" ;;
        *"Ryzen"*|*"AuthenticAMD"*) echo "0 0 0 0" ;;
        *) echo "" ;;
    esac
}

# ── CPUID_BRAND → "VCNT WC" for MSR 0xFE (R5.1 N5) ────────
r5_mtrrcap_compose() {
    local brand="$1"
    local vcnt=8 wc=1
    case "$brand" in
        *"EPYC 9"[0-9][0-9][0-9]*)                       vcnt=8;  wc=1 ;;
        *"EPYC 7"[02-9][0-9][0-9]*|*"EPYC 7F"*)          vcnt=8;  wc=1 ;;
        *"EPYC 7"[0-1][0-9][0-9]*)                       vcnt=8;  wc=1 ;;
        *"Ryzen"*" "[3-9][0-9][0-9][0-9]*|*"Ryzen AI"*)  vcnt=8;  wc=1 ;;
        *"Ryzen"*" "[12][0-9][0-9][0-9]*)                vcnt=8;  wc=1 ;;
        *"Opteron"*|*"Phenom"*|*"Athlon"*|*"FX-"*|\
        *"A10-"*|*"A8-"*|*"A6-"*|*"A4-"*)                vcnt=8;  wc=0 ;;
        *"AuthenticAMD"*)                                vcnt=8;  wc=1 ;;
        *"Xeon"*" Platinum 8"[456][0-9][0-9]*|\
        *"Xeon"*" Gold 6"[456][0-9][0-9]*|\
        *"Xeon"*" Silver 44"[0-9][0-9]*|\
        *"Xeon"*" Bronze 34"[0-9][0-9]*|\
        *"Xeon"*" Max 94"[0-9][0-9]*|\
        *"Xeon"*" 6"[0-9][0-9][0-9]*)                    vcnt=12; wc=1 ;;
        *"Xeon"*)                                        vcnt=10; wc=1 ;;
        *"Core(TM) i"*|*"Core(TM) Ultra"*|*"Core Ultra"*|\
        *"Celeron"*|*"Pentium"*)                         vcnt=10; wc=1 ;;
        *)                                               vcnt=8;  wc=1 ;;
    esac
    printf '%s %s\n' "$vcnt" "$wc"
}

# ── CPUID_BRAND → IA32_PERF_CAPABILITIES (R5.1 N3) ────────
r5_perf_caps_for_brand() {
    local brand="$1"
    case "$brand" in
        *"11th"*|*"-11"[0-9][0-9][0-9]*)
            echo "0x6C70485" ;;
        *"12th"*|*"13th"*|*"14th"*|*"-12"[0-9][0-9][0-9]*|*"-13"[0-9][0-9][0-9]*|*"-14"[0-9][0-9][0-9]*)
            echo "0x6870517" ;;
        # Core Ultra (MTL/ARL): ADL/RPL 과 같은 값을 쓰는 표 관례이며 ARL 실측값이 아니다.
        *"Core(TM) Ultra"*|*"Core Ultra"*)
            echo "0x6870517" ;;
        *) echo "0x6C70405" ;;
    esac
}

r5_compose_platform_info() {
    local base="$1" max_eff="$2" min_op="$3"
    printf '0x%016x' $(( (min_op << 48) | (max_eff << 40) | (base << 8) ))
}

# ── CPUID_BRAND → 8 per-core turbo bins (R5.1 N2) ─────────
r5_turbo_bins_for_brand() {
    local brand="$1"
    case "$brand" in
        *"i3-10100"*)  echo "43 43 41 40 40 40 40 40" ;;
        *"i3-10300"*)  echo "46 46 45 43 43 43 43 43" ;;
        *"i3-12100"*)  echo "43 43 42 41 41 41 41 41" ;;
        *"i5-9600"*)   echo "46 46 45 44 43 43 43 43" ;;
        *"i5-10400"*)  echo "43 43 42 41 40 40 40 40" ;;
        *"i5-10500"*)  echo "46 46 45 44 43 43 43 43" ;;
        *"i5-11400"*)  echo "44 44 43 43 42 42 42 42" ;;
        *"i5-11500"*)  echo "44 44 43 43 42 42 42 42" ;;
        *"i5-11600"*)  echo "48 48 47 46 45 45 45 45" ;;
        *"i5-12600K"*) echo "49 49 47 47 44 44 44 44" ;;
        *"i5-13600K"*) echo "51 51 49 49 46 46 46 46" ;;
        *"i5-14600K"*) echo "53 53 51 51 48 48 48 48" ;;
        *"i7-9700"*)   echo "47 47 46 45 44 44 44 44" ;;
        *"i7-10700"*)  echo "47 47 46 45 44 44 44 44" ;;
        *"i7-11700"*)  echo "49 49 48 47 46 46 46 46" ;;
        *"i7-11800H"*) echo "46 46 43 42 42 42 42 42" ;;
        *"i7-12700"*)  echo "49 49 48 47 46 46 46 46" ;;
        *"i7-13700K"*) echo "54 54 53 52 51 51 51 51" ;;
        *"i7-14700K"*) echo "56 56 55 54 53 53 53 53" ;;
        *"i9-9900"*)   echo "50 50 49 48 47 47 47 47" ;;
        *"i9-11900"*)  echo "53 53 51 50 49 49 49 49" ;;
        *"i9-12900"*)  echo "52 52 51 50 49 49 49 49" ;;
        *"i9-13900K"*) echo "56 56 54 52 52 49 49 49" ;;
        *"i9-14900K"*) echo "60 60 58 56 54 54 54 54" ;;
        # 실기 MSR 0x1AD = 0x3434343434343636 (공개 275HX 덤프): P-core 1-2개 54, 3-8개 52.
        *"Ultra 9 275HX"*) echo "54 54 52 52 52 52 52 52" ;;
        *"Ryzen"*|*"EPYC"*|*"AuthenticAMD"*) echo "" ;;
        *) echo "" ;;
    esac
}

r5_compose_turbo_ratio() {
    local brand="$1"
    local bins_str; bins_str="$(r5_turbo_bins_for_brand "$brand")"
    [[ -n "$bins_str" ]] || die "r5_compose_turbo_ratio: brand '$brand' 가 r5_turbo_bins_for_brand 에 없음"
    # shellcheck disable=SC2206
    local -a bins=( $bins_str )
    (( ${#bins[@]} == 8 )) || die "r5_compose_turbo_ratio: brand '$brand' → ${#bins[@]} bins (expect 8)"
    local prev="${bins[0]}" i
    for ((i=1; i<8; i++)); do
        (( bins[i] <= prev )) || die "turbo bins non-monotonic: brand '$brand' bin[$i]=${bins[i]} > prev=$prev"
        prev="${bins[i]}"
    done
    local v=0
    for ((i=0; i<8; i++)); do
        v=$(( v | (bins[i] << (i*8)) ))
    done
    printf '0x%016x' "$v"
}

# ── R5.1 SMRR 풀 + 도출 (N1) ──────────────────────────────
R5_SMRR_BASE_POOL=( 0x7F800000 0x8F000000 0x9F000000 0xAB800000 0xB7000000 0xBF800000 0xCF000000 0xDC000000 )
R5_TSEG_SIZE_POOL=( 0x800000 0x1000000 0x2000000 )  # 8/16/32 MiB

_r5_derive_seed() {
    local salt="$1" src
    if [[ -n "${STEALTHVM_SEED:-}" ]]; then
        src="${STEALTHVM_SEED}|${salt}"
    else
        local sysid; sysid="$(cat /etc/machine-id 2>/dev/null || hostname)"
        src="${VM_NAME:-unnamed}|${salt}|${sysid}|$(date -u +%Y%m)"
    fi
    printf '%s' "$src" | sha256sum | awk '{print $1}'
}

_r5_seed_pick() {
    local seed="$1" idx="$2" mod="$3"
    local word="${seed:$((idx*8)):8}"
    printf '%d' $(( 0x${word} % mod ))
}

_r5_derive_smrr() {
    if [[ -n "${STEALTHVM_SMRR_BASE:-}" && -n "${STEALTHVM_SMRR_MASK:-}" ]]; then
        R5_SMRR_BASE_RESOLVED="${STEALTHVM_SMRR_BASE}"
        R5_SMRR_MASK_RESOLVED="${STEALTHVM_SMRR_MASK}"
        return 0
    fi
    if [[ -n "${STEALTHVM_SMRR_BASE:-}" || -n "${STEALTHVM_SMRR_MASK:-}" ]]; then
        die "STEALTHVM_SMRR_BASE 와 STEALTHVM_SMRR_MASK 는 함께 설정해야 함"
    fi
    local seed; seed="$(_r5_derive_seed smrr)"
    local base_idx base_hex base_dec
    base_idx="$(_r5_seed_pick "$seed" 0 ${#R5_SMRR_BASE_POOL[@]})"
    base_hex="${R5_SMRR_BASE_POOL[$base_idx]}"
    base_dec=$(( base_hex ))
    local compat=() s
    for s in "${R5_TSEG_SIZE_POOL[@]}"; do
        (( base_dec % s == 0 )) && compat+=("$s")
    done
    (( ${#compat[@]} > 0 )) || die "SMRR 풀 버그: ${base_hex} 나누는 TSEG 크기 없음"
    local size_idx size_hex size_dec
    size_idx="$(_r5_seed_pick "$seed" 1 ${#compat[@]})"
    size_hex="${compat[$size_idx]}"
    size_dec=$(( size_hex ))
    local mask_dec=$(( (~(size_dec - 1)) & 0xFFFFFFFF ))
    R5_SMRR_BASE_RESOLVED="$base_hex"
    R5_SMRR_MASK_RESOLVED="$(printf '0x%X' "$mask_dec")"
}

# ── CPUID 0xA.EDX[4:0] 아키텍처 fixed counter 수 ───────────
# 우선순위: STEALTHVM_PMU_FIXED_COUNTERS > STEALTHVM_PROFILE 의 코퍼스 행.
# 0 = 재정의 없음 (KVM/QEMU 가 보고한 수 유지). 모델별 값과 프로필 미지정 시의
# 처리는 templates/profile-corpus.sh 에만 둔다. 여기에 기본값을 추가하지 말 것.
# 4 이상은 fixed counter 3 (TOPDOWN.SLOTS) 요청이다. 패치된 KVM 은 host 가 Intel
# PMU v5+ 이고 그 카운터가 있을 때만 구현하며, 아니면 3 으로 클램프한다.
_r5_resolve_pmu_fixed() {
    local vendor_is_amd="$1"
    local val="${STEALTHVM_PMU_FIXED_COUNTERS:-}" src="STEALTHVM_PMU_FIXED_COUNTERS"
    if [[ -z "$val" ]]; then
        src="STEALTHVM_PROFILE"
        # 서브셸: 코퍼스/SKU overlay 의 변수가 이 모듈로 새지 않게 한다.
        val="$(source "$R5_PROFILE_CORPUS" \
               && name="$(profile_resolve "${STEALTHVM_PROFILE:-}")" \
               && profile_pmu_fixed "$name")" \
            || die "STEALTHVM_PROFILE='${STEALTHVM_PROFILE:-}' 의 fixed counter 수를 코퍼스에서 찾지 못함"
    fi
    [[ "$val" =~ ^[0-9]{1,3}$ ]] && (( 10#$val <= 31 )) \
        || die "$src: fixed counter 수 '$val' 가 잘못됨 — 0..31 정수 (CPUID 0xA.EDX[4:0] 은 5비트, 0=host 값 유지)"
    val=$(( 10#$val ))   # kvm.ko 는 0 으로 시작하는 수를 8진수로 읽는다
    if [[ "$vendor_is_amd" == "true" ]] && (( val )); then
        log_warn "$src=$val 무시 — AMD guest 에는 CPUID 0xA fixed counter 가 없음"
        val=0
    fi
    if (( val > 3 && (R5_PERF_CAPS_RESOLVED >> 15 & 1) )); then
        log_warn "PERF_CAPS=$R5_PERF_CAPS_RESOLVED 의 비트 15 (PERF_METRICS) 는 KVM 이 구현하지 않음 — Linux guest 는 GLOBAL_CTRL[48] 쓰기에서 #GP 를 받아 카운터를 켜지 못함. STEALTHVM_PERF_CAPS 를 비우거나 비트 15 를 끌 것"
    fi
    R5_PMU_FIXED_COUNTERS_RESOLVED="$val"
}

r5_resolve_values() {
    local brand="${CPUID_BRAND:-Intel(R) Core(TM) i7-11800H @ 2.30GHz}"
    local sku; sku="$(r5_sku_lookup "$brand")"
    [[ -n "$sku" ]] || die "CPUID_BRAND '$brand' 가 r5_sku_lookup 에 없음"
    # shellcheck disable=SC2086
    set -- $sku
    local base="$1" turbo="$2" max_eff="$3" min_op="$4"

    local vendor_is_amd="false"
    [[ "${CPUID_VENDOR:-GenuineIntel}" == "AuthenticAMD" ]] && vendor_is_amd="true"

    # MTRRCAP (R5.1 N5): (VCNT, WC) 튜플
    local _mtrr_vcnt_default _mtrr_wc_default
    read -r _mtrr_vcnt_default _mtrr_wc_default < <(r5_mtrrcap_compose "$brand")
    R5_MTRR_VCNT_RESOLVED="${STEALTHVM_MTRR_VCNT:-${_mtrr_vcnt_default}}"
    if [[ -n "${STEALTHVM_MTRR_SMRR:-}" ]]; then
        R5_MTRR_SMRR_RESOLVED="${STEALTHVM_MTRR_SMRR}"
    else
        [[ "$vendor_is_amd" == "true" ]] && R5_MTRR_SMRR_RESOLVED=0 || R5_MTRR_SMRR_RESOLVED=1
    fi
    if [[ -n "${STEALTHVM_MTRR_WC_FORCE:-}" && "${STEALTHVM_MTRR_WC_FORCE}" != "auto" ]]; then
        R5_MTRR_WC_RESOLVED="${STEALTHVM_MTRR_WC_FORCE}"
    else
        R5_MTRR_WC_RESOLVED="${_mtrr_wc_default}"
    fi

    case "${STEALTHVM_PAT_DEFAULT:-auto}" in
        windows) R5_PAT_RESOLVED="0x0007050600070106" ;;
        linux)   R5_PAT_RESOLVED="0x0007040600070406" ;;
        auto)
            if [[ "${GUEST_OS_PROFILE:-windows}" == "linux" ]]; then
                R5_PAT_RESOLVED="0x0007040600070406"
            else
                R5_PAT_RESOLVED="0x0007050600070106"
            fi ;;
        0x*) R5_PAT_RESOLVED="${STEALTHVM_PAT_DEFAULT}" ;;
        *)   die "잘못된 STEALTHVM_PAT_DEFAULT" ;;
    esac

    # SMRR (R5.1 N1): 풀 기반
    _r5_derive_smrr

    # PERF_CAPS / PLATFORM_INFO / TURBO (R5.1 N3 + N2)
    R5_PERF_CAPS_RESOLVED="${STEALTHVM_PERF_CAPS:-$(r5_perf_caps_for_brand "$brand")}"
    if [[ "$vendor_is_amd" == "true" || ( "$base" == "0" && "$turbo" == "0" ) ]]; then
        R5_PLATFORM_INFO_RESOLVED="${STEALTHVM_PLATFORM_INFO:-0x0}"
        R5_TURBO_RATIO_RESOLVED="${STEALTHVM_TURBO_RATIO_LIMIT:-0x0}"
    else
        R5_PLATFORM_INFO_RESOLVED="${STEALTHVM_PLATFORM_INFO:-$(r5_compose_platform_info "$base" "$max_eff" "$min_op")}"
        R5_TURBO_RATIO_RESOLVED="${STEALTHVM_TURBO_RATIO_LIMIT:-$(r5_compose_turbo_ratio "$brand")}"
    fi
    R5_BASE_RATIO="$base"
    R5_TURBO_1C="$turbo"

    # R5.1: heavy-tail mixture 기본값 (smm-latency.patch 와 정합)
    R5_SMM_JITTER_MIN="${STEALTHVM_SMM_JITTER_MIN_US:-5}"
    R5_SMM_JITTER_MAX="${STEALTHVM_SMM_JITTER_MAX_US:-2000}"
    (( R5_SMM_JITTER_MAX >= R5_SMM_JITTER_MIN )) || die "SMM_JITTER_MAX < MIN"

    R5_PMU_VERSION_RESOLVED="${STEALTHVM_PMU_VERSION:-3}"
    _r5_resolve_pmu_fixed "$vendor_is_amd"
    R5_LBR_RESOLVED="${STEALTHVM_LBR_ENABLE:-on}"

    export R5_MTRR_VCNT_RESOLVED R5_MTRR_SMRR_RESOLVED R5_MTRR_WC_RESOLVED \
           R5_PAT_RESOLVED R5_SMRR_BASE_RESOLVED R5_SMRR_MASK_RESOLVED \
           R5_PERF_CAPS_RESOLVED R5_PLATFORM_INFO_RESOLVED R5_TURBO_RATIO_RESOLVED \
           R5_BASE_RATIO R5_TURBO_1C R5_SMM_JITTER_MIN R5_SMM_JITTER_MAX \
           R5_PMU_VERSION_RESOLVED R5_PMU_FIXED_COUNTERS_RESOLVED R5_LBR_RESOLVED
}

# ── apply_r5_kvm_patches (R5.1 Blocker 1: cp -al 하드링크 shim) ──
apply_r5_kvm_patches() {
    local kvm_src="$1"
    [[ -d "$kvm_src" ]] || { log_err "apply_r5: '$kvm_src' not a dir"; return 1; }
    [[ -d "$R5_PATCH_DIR" ]] || { log_err "apply_r5: 패치 디렉토리 없음: $R5_PATCH_DIR"; return 1; }

    # pmu-lbr.patch 는 arch/x86/kvm 밖의 이 헤더도 고친다.
    local parent shim hdr="include/asm/kvm_host.h"
    parent="$(dirname "$kvm_src")"
    [[ -f "$parent/$hdr" ]] \
        || { log_err "apply_r5: $parent/$hdr 없음 — 커널 트리 안의 arch/x86/kvm 을 지정해야 함"; return 1; }
    shim="$(mktemp -d -p "$parent" .r5-kvm-shim.XXXXXX 2>/dev/null)" \
        || shim="$(mktemp -d -t r5-kvm-shim.XXXXXX)" \
        || { log_err "apply_r5: mktemp -d 실패"; return 1; }

    mkdir -p "$shim/arch/x86/include/asm"
    cp -a "$parent/$hdr" "$shim/arch/x86/$hdr" \
        || { log_err "apply_r5: shim 준비 실패"; rm -rf "$shim"; return 1; }

    local copy_mode="hardlink"
    if ! cp -al "$kvm_src" "$shim/arch/x86/kvm" 2>/dev/null; then
        rm -rf "$shim/arch/x86/kvm"
        if ! cp -a "$kvm_src" "$shim/arch/x86/kvm"; then
            log_err "apply_r5: shim 준비 실패"
            rm -rf "$shim"; return 1
        fi
        copy_mode="copy"
        log_warn "apply_r5: 하드링크 복사 실패 — 전체 복사로 폴백"
    fi
    log_info "apply_r5: shim 준비 완료 (mode=$copy_mode, dir=$shim)"

    local errors=0 applied=0 p pf log
    # SV-039: a fixed /tmp/r5-*.log path is a symlink/clobber target when this
    # runs as root. Use a per-run private directory with mode 0700.
    local r5_logdir
    r5_logdir=$(mktemp -d "${TMPDIR:-/tmp}/stealthvm-r5.XXXXXX") \
        || { log_err "apply_r5: mktemp -d 실패"; rm -rf "$shim"; return 1; }
    for p in mtrr-shaping.patch smm-latency.patch pmu-lbr.patch; do
        pf="$R5_PATCH_DIR/$p"
        log="$r5_logdir/${p}.log"
        if [[ ! -f "$pf" ]]; then
            log_warn "skip: $p 누락"; continue
        fi
        log_info "  R5 patch dry-run: $p"
        if ! (cd "$shim" && patch -p1 --dry-run --fuzz=3 -F3 < "$pf") >"$log" 2>&1; then
            log_warn "  dry-run 실패: $p ($log)"
            errors=$((errors+1)); continue
        fi
        if ! (cd "$shim" && patch -p1 --fuzz=3 -F3 < "$pf") >>"$log" 2>&1; then
            log_warn "  apply 실패: $p ($log) — shim rollback 시도"
            errors=$((errors+1))
            (cd "$shim" && patch -p1 -R --fuzz=3 -F3 --force < "$pf") >>"$log" 2>&1 || true
            continue
        fi
        log_ok "  적용 OK: $p"
        applied=$((applied+1))
    done

    # SV-039: do NOT commit a partially-patched shim to the live kernel tree.
    # If any R5 patch failed to apply (even after the per-patch rollback above),
    # the shim may be internally inconsistent; syncing it would leave a
    # half-shaped kvm.ko that builds into confusing failures. Fail closed:
    # discard the shim and surface the log directory for triage.
    if (( errors > 0 )); then
        log_err "apply_r5: ${errors} 개 패치 실패 — '$kvm_src' 에 커밋하지 않고 shim 폐기 (fail-closed). 로그: $r5_logdir"
        rm -rf "$shim"
        return 1
    fi
    if (( applied > 0 )); then
        if ! cp -a "$shim/arch/x86/kvm/." "$kvm_src/" \
            || ! cp -a "$shim/arch/x86/$hdr" "$parent/$hdr"; then
            log_err "apply_r5: shim → '$kvm_src' 동기화 실패 (로그: $r5_logdir)"
            rm -rf "$shim"; return 1
        fi
        log_info "apply_r5: ${applied} 개 패치를 '$kvm_src' 로 커밋"
    fi
    rm -rf "$shim" "$r5_logdir"
    if (( errors == 0 )); then return 0; fi
    log_warn "apply_r5: ${errors} 개 패치 실패, ${applied} 개 적용됨"
    return 1
}

# ── 호스트 CPU 벤더 탐지 (R5.1 Blocker 2) ─────────────────
r5_detect_host_vendor() {
    local vid=""
    if [[ -r /proc/cpuinfo ]]; then
        vid="$(awk -F': ' '/^vendor_id/ {print $2; exit}' /proc/cpuinfo 2>/dev/null || true)"
    fi
    case "$vid" in
        AuthenticAMD) echo "amd" ;;
        GenuineIntel) echo "intel" ;;
        *)
            case "${STEALTHVM_HOST_VENDOR:-${CPUID_VENDOR:-}}" in
                AuthenticAMD|amd|AMD) echo "amd" ;;
                GenuineIntel|intel|Intel) echo "intel" ;;
                *) echo "unknown" ;;
            esac ;;
    esac
}

# 아래 세 함수는 파일 내용을 표준 출력으로 낸다. 파일은 r5_publish 가 한 묶음으로 바꾼다.

# ── KVM 모듈 파라미터 (R5.1 Blocker 2: 벤더 매칭) ─────────
r5_modprobe_conf() {
    local host_vendor; host_vendor="$(r5_detect_host_vendor)"
    log_info "호스트 벤더 감지: ${host_vendor}"
    local lbrv="0"
    [[ "${R5_LBR_RESOLVED}" == "on" ]] && lbrv="1"

    cat <<EOF
# ═══════════════════════════════════════════════════════════════
# StealthVM R5.1 (D2+D4) — KVM 모듈 파라미터
# 15-pmu-lbr-hardening.sh 가 재생성 — 수동 편집 금지
# host_vendor=${host_vendor}
# ═══════════════════════════════════════════════════════════════

# ── 공통 KVM 옵션 (ABI 안정) ──
options kvm ignore_msrs=0 enable_pmu=1
EOF
    # SV-R23: the stealthvm_* params below exist only in the KVM-patched
    # kvm.ko (KVM_PATCH=true builds it via modules/08-kvm-patch.sh). On a
    # stock kvm.ko modprobe rejects the whole 'options kvm ...' line at the
    # first unknown param, which would also drop the stable common options
    # above. Gate them as module 19 does; the common line above and the
    # vendor case below stay unconditional. mod15 runs `set -u` and defines
    # no KVM_PATCH default, so use the ${KVM_PATCH:-false} expansion.
    if [[ "${KVM_PATCH:-false}" == "true" ]]; then
        cat <<EOF

# ── MTRR/PAT/SMRR (D2) ──
options kvm   stealthvm_mtrr_vcnt=${R5_MTRR_VCNT_RESOLVED}
options kvm   stealthvm_mtrr_smrr=${R5_MTRR_SMRR_RESOLVED}
options kvm   stealthvm_mtrr_wc=${R5_MTRR_WC_RESOLVED}
# R18 F4: the CR_PAT default/mask shaping was split out of mtrr-shaping.patch
# and no in-tree patch currently exposes stealthvm_pat_default via
# module_param*, so modprobe would silently drop this option. Keep the
# resolved value materialised below for the follow-up patch; do not emit a
# modprobe line until that patch lands.
# TODO(R19): re-enable once a cr-pat-shaping.patch declares
#   module_param_named(stealthvm_pat_default, ...).
# options kvm   stealthvm_pat_default=${R5_PAT_RESOLVED}
options kvm   stealthvm_smrr_base=${R5_SMRR_BASE_RESOLVED}
options kvm   stealthvm_smrr_mask=${R5_SMRR_MASK_RESOLVED}

# ── SMI 지연 (D4, heavy-tail mixture; 아래 값은 advisory clamp) ──
options kvm   stealthvm_smm_latency_min_us=${R5_SMM_JITTER_MIN}
options kvm   stealthvm_smm_latency_max_us=${R5_SMM_JITTER_MAX}

# ── PERF_CAPS/PLATFORM_INFO/TURBO/PMU (D4) ──
options kvm   stealthvm_perf_caps=${R5_PERF_CAPS_RESOLVED}
options kvm   stealthvm_platform_info=${R5_PLATFORM_INFO_RESOLVED}
options kvm   stealthvm_turbo_ratio=${R5_TURBO_RATIO_RESOLVED}
options kvm   stealthvm_pmu_version=${R5_PMU_VERSION_RESOLVED}
# 0 = KVM/QEMU 가 보고한 fixed counter 수 유지. 4 이상 = host 에 있으면 fixed counter 3 도 구현.
# vPMU 지원 수를 넘으면 클램프 + dmesg 경고.
options kvm   stealthvm_pmu_fixed_counters=${R5_PMU_FIXED_COUNTERS_RESOLVED}
options kvm   stealthvm_hide_ds_without_lbr=$([[ "${STEALTHVM_HIDE_DS_WITHOUT_LBR:-true}" == "true" ]] && echo 1 || echo 0)
# F-09 ownership (0x345 PERF_CAPS / 0xCE PLATFORM_INFO / 0x1AD TURBO):
#   module 15 (this file) OWNS the guest WRITE-LOCK of these three MSRs
#   (stealthvm_lock_perf_msrs = BIOS-lock emulation: guest WRMSR denied, the
#   value-shaped RDMSR above is preserved). module 25
#   (stealthvm_perf_msr_gp_shaping) owns the pre-dispatch #GP gate for the WIDER
#   set and must NOT #GP RDMSR of these three (they are value-shaped here). The
#   two compose: for 0x345/0xCE/0x1AD the lock is authoritative for writes; the
#   gate adds #GP only for the module-25-exclusive MSRs. See modules/25.
options kvm   stealthvm_lock_perf_msrs=$([[ "${STEALTHVM_LOCK_PERF_MSRS:-true}" == "true" ]] && echo 1 || echo 0)
EOF
    fi
    case "$host_vendor" in
        amd)
            cat <<EOF

# ── AMD 호스트: kvm_amd 전용 (enable_lbrv 는 SVM only) ──
options kvm_amd enable_lbrv=${lbrv}
EOF
            ;;
        intel)
            cat <<EOF

# ── Intel 호스트: kvm_intel LBR 는 vCPU CPUID.7.EDX + DEBUGCTL MSR
#    로 pmu-lbr.patch 가 제어 (module_param stealthvm_hide_ds_without_lbr
#    참조). 과거 R5 는 'options kvm_intel enable_lbrv=' 를 썼으나
#    enable_lbrv 는 SVM 전용 → modprobe 거부. R5.1 에서 제거.
EOF
            ;;
        *)
            cat <<EOF

# ── 벤더 미확인: STEALTHVM_HOST_VENDOR=intel|amd 로 강제 지정 가능 ──
EOF
            ;;
    esac
}

# QEMU -cpu 조각
r5_cpu_fragment() {
    local lbr_prop="-lbr"
    [[ "${R5_LBR_RESOLVED}" == "on" ]] && lbr_prop="lbr=on"
    local mtrr_wc_flag="on"
    [[ "${R5_MTRR_WC_RESOLVED}" == "0" ]] && mtrr_wc_flag="off"
    cat <<FRAG
,mtrr=on,mtrr_wc=${mtrr_wc_flag},pmu-version=${R5_PMU_VERSION_RESOLVED},${lbr_prop},pdcm=on,perf-capabilities=${R5_PERF_CAPS_RESOLVED}
FRAG
}

r5_env() {
    cat <<EOF
# R5.1 resolved values — verify.ps1 참조용
R5_MTRR_VCNT=${R5_MTRR_VCNT_RESOLVED}
R5_MTRR_SMRR=${R5_MTRR_SMRR_RESOLVED}
R5_MTRR_WC=${R5_MTRR_WC_RESOLVED}
R5_PAT_DEFAULT=${R5_PAT_RESOLVED}
R5_SMRR_BASE=${R5_SMRR_BASE_RESOLVED}
R5_SMRR_MASK=${R5_SMRR_MASK_RESOLVED}
R5_PERF_CAPS=${R5_PERF_CAPS_RESOLVED}
R5_PLATFORM_INFO=${R5_PLATFORM_INFO_RESOLVED}
R5_TURBO_RATIO=${R5_TURBO_RATIO_RESOLVED}
R5_BASE_RATIO=${R5_BASE_RATIO}
R5_TURBO_1C=${R5_TURBO_1C}
R5_SMM_JITTER_MIN_US=${R5_SMM_JITTER_MIN}
R5_SMM_JITTER_MAX_US=${R5_SMM_JITTER_MAX}
R5_PMU_VERSION=${R5_PMU_VERSION_RESOLVED}
# 요청값 (0 = host 값 유지). guest 실제 값은 kvm.ko 의 vPMU 지원 수로 제한된다.
R5_PMU_FIXED_COUNTERS=${R5_PMU_FIXED_COUNTERS_RESOLVED}
R5_LBR=${R5_LBR_RESOLVED}
CPUID_BRAND="${CPUID_BRAND:-}"
CPUID_VENDOR="${CPUID_VENDOR:-GenuineIntel}"
GUEST_OS_PROFILE="${GUEST_OS_PROFILE:-windows}"
EOF
}

# 세 파일을 한 묶음으로 바꾼다. 하나라도 만들거나 쓰지 못하면 셋 다 이전 내용으로 남고 실패로 끝난다.
# 이 모듈은 일반 사용자로도 실행되므로 교체와 복원은 sudo 로 연 셸 하나가 맡는다.
r5_publish() {
    log_step "KVM 모듈 파라미터와 QEMU -cpu 조각 (R5.1) 게시"
    (
        staged="$(mktemp -d "${TMPDIR:-/tmp}/stealthvm-r5.XXXXXX")" || die "임시 폴더 생성 실패"
        trap 'rm -rf -- "$staged"' EXIT
        r5_modprobe_conf >"$staged/modprobe"
        r5_cpu_fragment >"$staged/cpu"
        r5_env >"$staged/env"
        sudo bash -c '
            . "$1/lib/common.sh"
            . "$1/lib/file-txn.sh"
            STEALTHVM_RUN_DIR="$2"; shift 2
            txn_begin 15-pmu-lbr-hardening
            while (( $# )); do
                txn_track "$2"
                install -D -m 0644 -- "$1" "$2"
                cmp -- "$1" "$2"
                shift 2
            done
            txn_commit
        ' r5_publish "$STEALTHVM_ROOT" "${STEALTHVM_RUN_DIR:-/var/lib/stealthvm/run}" \
            "$staged/modprobe" "$R5_MODPROBE_CONF" "$staged/cpu" "$R5_CPU_FRAGMENT" "$staged/env" "$R5_ENV_FILE"
    )
    log_ok "$R5_MODPROBE_CONF, $R5_CPU_FRAGMENT, $R5_ENV_FILE"
}

show_summary() {
    log_step "R5.1 D2+D4 설정 요약"
    echo
    echo "  ─ MTRR/PAT/SMRR (D2) ─"
    echo "   MSR 0xFE  VCNT       : ${R5_MTRR_VCNT_RESOLVED}"
    echo "   MSR 0xFE  SMRR       : ${R5_MTRR_SMRR_RESOLVED}"
    echo "   MSR 0xFE  WC         : ${R5_MTRR_WC_RESOLVED}"
    echo "   MSR 0x277 PAT        : ${R5_PAT_RESOLVED}"
    echo "   MSR 0x1F2 SMRR BASE  : ${R5_SMRR_BASE_RESOLVED}"
    echo "   MSR 0x1F3 SMRR MASK  : ${R5_SMRR_MASK_RESOLVED}"
    echo "  ─ SMM/PMU/LBR (D4) ─"
    echo "   SMI jitter range     : ${R5_SMM_JITTER_MIN}..${R5_SMM_JITTER_MAX} us"
    echo "   MSR 0x345 PERF_CAPS  : ${R5_PERF_CAPS_RESOLVED}"
    echo "   MSR 0xCE  PLAT_INFO  : ${R5_PLATFORM_INFO_RESOLVED}"
    echo "   MSR 0x1AD TURBO      : ${R5_TURBO_RATIO_RESOLVED}"
    echo "   PMU version          : ${R5_PMU_VERSION_RESOLVED}"
    echo "   PMU fixed counters   : ${R5_PMU_FIXED_COUNTERS_RESOLVED} (0 = host 값 유지)"
    echo "   LBR enable           : ${R5_LBR_RESOLVED}"
    echo
}

main() {
    load_config "$STEALTHVM_ROOT/stealthvm.conf"
    if [[ "${PMU_LBR_HARDENING:-false}" != "true" ]]; then
        log_info "R5 PMU/LBR 하드닝 비활성 (PMU_LBR_HARDENING=true)"
        return 0
    fi
    r5_resolve_values
    r5_publish
    show_summary
    log_step "완료"
    log_info "다음: 08-kvm-patch.sh → 06-xml-generate.sh → reboot or modprobe -r/modprobe kvm"
}

if [[ "${R5_LIB_ONLY:-0}" == "1" ]]; then
    return 0 2>/dev/null || true
fi
main "$@"
