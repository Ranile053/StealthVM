#!/usr/bin/env bash
# lib/sku-topology.sh -- StealthVM R23 CPU SKU 토폴로지 레지스트리 (단일 진실 원천)
#
# PURPOSE
#   게스트 APIC ID 토폴로지(CPUID 0x0B / 0x1F) 정합성 검증과 XML 생성이
#   동일한 SKU 사양을 쓰도록 하는 공용 라이브러리. modules/11-cpuid-hardening.sh
#   (preflight)와 modules/06-xml-generate.sh (XML 생성)가 이 파일 하나를
#   source 한다. 같은 표를 두 모듈에 복제하지 말 것.
#
# RECORD SCHEMA ("k=v" 공백 구분; 값에는 공백 없음)
#   vendor        intel | amd
#   total_cores   물리 코어 수 (p_cores + e_cores)
#   total_threads 논리 CPU 수
#   p_cores       Performance 코어 수 (비하이브리드는 전체 코어 수)
#   e_cores       Efficiency 코어 수 (비하이브리드는 0)
#   p_threads     P 코어당 스레드 (비하이브리드는 코어당 스레드: HT=2, no-HT=1, AMD SMT2=2)
#   e_threads     E 코어당 스레드 (E 코어 없으면 0; Intel 하이브리드 E 코어는 1)
#   hybrid        1 = 하이브리드(P+E 혼합 SMT), 0 = 대칭
#   cpuid_1f      1 = 해당 SKU 가 실제 하드웨어에서 CPUID 0x1F 확장 토폴로지를
#                     열거, 0 = 미열거 (Intel 12세대+ 클라이언트=1, 11세대 이하 및
#                     AMD Zen=0 — 근거는 docs/r23-apic-topology.md)
#                     실기 덤프의 최대 기본 leaf: Intel 9/10세대 0x16, 11세대 0x1B,
#                     12~14세대 0x20(0x1F 가 SMT/Core 레벨 열거), Zen3/Zen4 0x10
#   sku           매칭된 정규화 토큰 (대문자, 공백 '_')
#
# INVARIANTS (tests/check-sku-topology-registry.sh, tests/check-apic-topology-model.sh 로 고정)
#   p_cores + e_cores == total_cores
#   hybrid==1 -> total_threads == p_cores*p_threads + e_cores*e_threads  (p_threads=2, e_threads=1)
#   hybrid==0 -> total_threads == total_cores*p_threads  (e_cores==0, e_threads==0)

# Guard: source once. Using `return 0` is safe when sourced; if this file is
# ever executed directly the guard still short-circuits a repeat load.
if [[ -n "${_STEALTHVM_SKU_TOPOLOGY_LOADED:-}" ]]; then
    return 0 2>/dev/null || exit 0
fi
_STEALTHVM_SKU_TOPOLOGY_LOADED=1

# ── 레지스트리 데이터 ──────────────────────────────────────────
# 한 줄 = "KEY[,KEY...]|vendor|tc|tt|pc|ec|pt|et|hybrid|1f"
#   KEY 는 정규화 토큰(대문자, 공백 '_'). 같은 사양의 접미사 변형은 쉼표로 묶는다.
#   '#' 로 시작하는 줄과 빈 줄은 무시.
# 정확 토큰 단위 매칭이므로 'i5-12600' 과 'i5-12600K', 'i9-12900' 과
# 'i9-12900K', 'i7-13700K' 와 'i7-14700K' 는 서로 흡수되지 않는다.
#
# 번호가 같아도 구성이 다른 변형이 있으므로 사양을 확인하지 않고 묶지 말 것:
#   i3-10100Y 2c/4t, i5-10400H 4c/8t, i5-12600H 4P+8E, i7-12700H 6P+8E,
#   Ryzen 9 5900XT 16c/32t (5900X 는 12c/24t)
# 모바일(H/HX 등) 변형은 I7-11800H 와 Ultra 9 275HX(Arrow Lake-HX,
# 8P+16E, P/E 모두 1T)가 등재되어 있다.
_SKU_TOPO_DATA='
# ── Intel 대칭 (non-hybrid), Hyper-Threading (코어당 2 스레드) ──
I3-10100,I3-10100F,I3-10100T,I3-10100E,I3-10100TE,I3-10300,I3-10300T|intel|4|8|4|0|2|0|0|0
I3-12100,I3-12100F,I3-12100T,I3-12100E,I3-12100TE|intel|4|8|4|0|2|0|0|1
I5-10400,I5-10400F,I5-10400T,I5-10500,I5-10500T,I5-10500E,I5-10500TE,I5-11400,I5-11400F,I5-11400T,I5-11500,I5-11500T,I5-11600,I5-11600K,I5-11600KF,I5-11600T|intel|6|12|6|0|2|0|0|0
I5-12600,I5-12600T|intel|6|12|6|0|2|0|0|1
I7-10700,I7-10700F,I7-10700K,I7-10700KF,I7-10700T,I7-10700E,I7-10700TE,I7-11700,I7-11700F,I7-11700K,I7-11700KF,I7-11700T,I7-11800H,I9-9900,I9-9900K,I9-9900KF,I9-9900KS,I9-9900T,I9-11900,I9-11900F,I9-11900K,I9-11900KF,I9-11900T|intel|8|16|8|0|2|0|0|0
# ── Intel 대칭 (non-hybrid), HT 없음 (코어당 1 스레드) ──
I5-9600,I5-9600K,I5-9600KF,I5-9600T|intel|6|6|6|0|1|0|0|0
I7-9700,I7-9700K,I7-9700F,I7-9700KF,I7-9700T,I7-9700E,I7-9700TE|intel|8|8|8|0|1|0|0|0
# ── Intel 하이브리드 (P: SMT2, E: SMT1) — 12세대+ 클라이언트, CPUID 0x1F 열거 ──
I5-12600K,I5-12600KF|intel|10|16|6|4|2|1|1|1
I7-12700,I7-12700F,I7-12700K,I7-12700KF,I7-12700T,I7-12700E,I7-12700TE|intel|12|20|8|4|2|1|1|1
I5-13600K,I5-13600KF,I5-13600,I5-13600T,I5-14600K,I5-14600KF,I5-14600,I5-14600T|intel|14|20|6|8|2|1|1|1
I7-13700K,I7-13700KF,I7-13700,I7-13700F,I7-13700T,I7-13700E,I7-13700TE|intel|16|24|8|8|2|1|1|1
I7-14700K,I7-14700KF,I7-14700,I7-14700F,I7-14700T|intel|20|28|8|12|2|1|1|1
I9-12900,I9-12900F,I9-12900K,I9-12900KF,I9-12900KS,I9-12900T,I9-12900E,I9-12900TE|intel|16|24|8|8|2|1|1|1
I9-13900K,I9-13900KF,I9-13900KS,I9-13900,I9-13900F,I9-13900T,I9-13900E,I9-13900TE,I9-14900K,I9-14900KF,I9-14900KS,I9-14900,I9-14900F,I9-14900T|intel|24|32|8|16|2|1|1|1
# ── Intel 하이브리드, no-SMT (Arrow Lake-HX; P:1T / E:1T) ──
# QEMU v22-hybrid-profile 이 P/E 별 APIC ID·0x1A·0x1F 서브리프를 주입한다.
ULTRA_9_275HX|intel|24|24|8|16|1|1|1|1
# ── AMD Zen3/Zen4 (SMT2) — 0x1F 비대상(0xB + 0x8000001E topoext 경로, Zen4 는 0x80000026 도 열거) ──
RYZEN_5_5600X,RYZEN_5_5600,RYZEN_5_5600F,RYZEN_5_5600T,RYZEN_5_5600XT,RYZEN_5_5600X3D,RYZEN_5_5600G,RYZEN_5_5600GE,RYZEN_5_5600GT,RYZEN_5_7600X,RYZEN_5_7600,RYZEN_5_7600X3D|amd|6|12|6|0|2|0|0|0
RYZEN_7_5700X,RYZEN_7_5700,RYZEN_7_5700X3D,RYZEN_7_5700G,RYZEN_7_5700GE,RYZEN_7_5800X,RYZEN_7_5800,RYZEN_7_5800XT,RYZEN_7_5800X3D,RYZEN_7_7700X,RYZEN_7_7700,RYZEN_7_7700X3D|amd|8|16|8|0|2|0|0|0
RYZEN_9_5900X,RYZEN_9_5900,RYZEN_9_7900X,RYZEN_9_7900,RYZEN_9_7900X3D|amd|12|24|12|0|2|0|0|0
RYZEN_9_5950X,RYZEN_9_5900XT,RYZEN_9_7950X,RYZEN_9_7950X3D|amd|16|32|16|0|2|0|0|0
'

# ── brand string 에서 SKU 토큰 추출 ───────────────────────────
# Intel  "Intel(R) Core(TM) i7-11800H @ 2.30GHz" -> "i7-11800H"
# AMD    "AMD Ryzen 9 7950X 16-Core Processor"    -> "Ryzen 9 7950X"
# 대소문자 무관. 토큰을 중간에서 자르지 않는다: 잘린 토큰은 다른 SKU 로
# 조회될 수 있다 (예: "i7-117000" -> "i7-11700").
# 성공: 토큰을 stdout, return 0 / 실패: 빈 출력, return 1
sku_extract_token() {
    local brand="${1:-}" tok=""
    local intel='(^|[^[:alnum:]])[Ii]([3579]-[0-9]{3,5}[A-Za-z0-9]{0,3})([^[:alnum:]]|$)'
    local intel_ultra='(^|[^[:alnum:]])[Uu][Ll][Tt][Rr][Aa][[:space:]]+([3579])[[:space:]]+([0-9]{3}[A-Za-z0-9]{0,3})([^[:alnum:]]|$)'
    local amd='(^|[^[:alnum:]])[Rr][Yy][Zz][Ee][Nn][[:space:]]+([3579])[[:space:]]+([0-9]{3,4}[A-Za-z0-9]{0,4})([^[:alnum:]]|$)'
    if [[ "$brand" =~ $intel ]]; then
        tok="i${BASH_REMATCH[2]}"
    elif [[ "$brand" =~ $intel_ultra ]]; then
        tok="Ultra ${BASH_REMATCH[2]} ${BASH_REMATCH[3]}"
    elif [[ "$brand" =~ $amd ]]; then
        tok="Ryzen ${BASH_REMATCH[2]} ${BASH_REMATCH[3]}"
    else
        return 1
    fi
    printf '%s' "$tok"
}

# 토큰 정규화: 대문자 + 공백->'_'  (예: "Ryzen 9 7950X" -> "RYZEN_9_7950X")
sku_normalize_token() {
    local t="${1:-}"
    t="${t//i/I}"   # tr/az 로캘의 ^^ 는 i 를 I 가 아닌 U+0130 으로 바꾼다
    t="${t^^}"
    printf '%s' "${t// /_}"
}

# ── brand -> 레코드 ───────────────────────────────────────────
# 성공: "vendor=.. total_cores=.. ... sku=NORM" 한 줄을 stdout, return 0
# 미등재: 빈 출력, return 1
sku_topo_lookup() {
    local brand="${1:-}" tok norm
    tok="$(sku_extract_token "$brand")" || return 1
    norm="$(sku_normalize_token "$tok")"
    local keys vendor tc tt pc ec pt et hyb f1
    while IFS='|' read -r keys vendor tc tt pc ec pt et hyb f1; do
        [[ -n "$keys" ]] || continue
        case "$keys" in \#*) continue ;; esac
        case ",$keys," in
            *,"$norm",*)
                printf 'vendor=%s total_cores=%s total_threads=%s p_cores=%s e_cores=%s p_threads=%s e_threads=%s hybrid=%s cpuid_1f=%s sku=%s\n' \
                    "$vendor" "$tc" "$tt" "$pc" "$ec" "$pt" "$et" "$hyb" "$f1" "$norm"
                return 0
                ;;
        esac
    done <<< "$_SKU_TOPO_DATA"
    return 1
}

# 레코드에서 필드 값 추출: sku_topo_field "<record>" <key>
sku_topo_field() {
    local rec="${1:-}" key="${2:-}" kv
    local IFS=$' \t\n'   # 호출자의 IFS 와 무관하게 공백으로만 분리
    for kv in $rec; do
        if [[ "${kv%%=*}" == "$key" ]]; then
            printf '%s' "${kv#*=}"
            return 0
        fi
    done
    return 1
}

# 전체 레지스트리 덤프(그룹별 첫 키를 sku 로). 정합성 테스트/문서용.
sku_topo_dump() {
    local keys vendor tc tt pc ec pt et hyb f1 first
    while IFS='|' read -r keys vendor tc tt pc ec pt et hyb f1; do
        [[ -n "$keys" ]] || continue
        case "$keys" in \#*) continue ;; esac
        first="${keys%%,*}"
        printf 'vendor=%s total_cores=%s total_threads=%s p_cores=%s e_cores=%s p_threads=%s e_threads=%s hybrid=%s cpuid_1f=%s sku=%s all_keys=%s\n' \
            "$vendor" "$tc" "$tt" "$pc" "$ec" "$pt" "$et" "$hyb" "$f1" "$first" "$keys"
    done <<< "$_SKU_TOPO_DATA"
}

# ── CPUID 0x1F 모드 해석 (06/11 공용 단일 판단) ───────────────
# sku_cpuid_1f_decision <mode> <brand> <vendor>
#   mode   : auto | force | on | off | no   (대소문자 무시; on=force, no=off)
#   brand  : CPUID_BRAND
#   vendor : CPUID_VENDOR (GenuineIntel | AuthenticAMD)
# stdout : "on" | "off"
# return : 0 정상 / 2 잘못된 mode / 3 force 를 AMD(선언 또는 SKU)에 적용 시도(거부)
sku_cpuid_1f_decision() {
    local mode="${1:-auto}" brand="${2:-}" vendor="${3:-GenuineIntel}"
    local m="${mode,,}"
    case "$m" in
        off|no)        printf 'off'; return 0 ;;
        auto|force|on) : ;;
        *)             return 2 ;;
    esac

    local rec="" cap=0 skuvendor="intel"
    if rec="$(sku_topo_lookup "$brand" 2>/dev/null)"; then
        case " $rec " in *" cpuid_1f=1 "*) cap=1 ;; esac
        case " $rec " in *" vendor=amd "*) skuvendor="amd" ;; esac
    else
        # 미등재 AMD SKU 는 레지스트리로 벤더를 알 수 없으므로 브랜드 문자열로 판정
        case "${brand,,}" in *amd*|*ryzen*) skuvendor="amd" ;; esac
    fi
    local amd=0
    [[ "$vendor" == "AuthenticAMD" || "$skuvendor" == "amd" ]] && amd=1

    if [[ "$m" == "force" || "$m" == "on" ]]; then
        (( amd )) && return 3
        printf 'on'; return 0
    fi
    # auto
    if (( amd )); then printf 'off'; return 0; fi
    if (( cap )); then printf 'on'; else printf 'off'; fi
    return 0
}
