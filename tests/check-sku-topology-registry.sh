#!/usr/bin/env bash
# tests/check-sku-topology-registry.sh -- lib/sku-topology.sh 회귀 테스트
#
# 사용법: bash tests/check-sku-topology-registry.sh
# Bash 4+ 만 필요하다(root, libvirt, 네트워크 불필요). 실패가 하나라도 있으면 exit 1.
set -u
export LC_ALL=C

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit 1
LIB="$ROOT/lib/sku-topology.sh"
# shellcheck source=../lib/sku-topology.sh
source "$LIB" || { echo "FATAL: cannot source $LIB" >&2; exit 1; }

PASS=0
FAIL=0

# check <설명> <기대> <실제>
check() {
    if [[ "$2" == "$3" ]]; then
        PASS=$((PASS + 1))
    else
        FAIL=$((FAIL + 1))
        printf 'FAIL: %s\n  expected: %s\n  actual:   %s\n' "$1" "$2" "$3"
    fi
}

# 명령의 return code 와 stdout 을 "rc=N [출력]" 으로 합친다.
capture() {
    local out rc
    out="$("$@")"
    rc=$?
    printf 'rc=%d [%s]' "$rc" "$out"
}

# SKU 표기 -> 실기에서 관측되는 형식의 CPUID brand string (BRAND 에 저장)
brand_of() {
    case "$1" in
        Ryzen*)    BRAND="AMD $1 8-Core Processor" ;;
        i?-11*)    BRAND="11th Gen Intel(R) Core(TM) $1 @ 2.50GHz" ;;
        i?-1[23]*) BRAND="12th Gen Intel(R) Core(TM) $1" ;;
        i?-14*)    BRAND="Intel(R) Core(TM) $1" ;;
        *)         BRAND="Intel(R) Core(TM) $1 CPU @ 3.00GHz" ;;
    esac
}

# ── 1. 공개 사양 대조 ─────────────────────────────────────────
# 모델|접미사 변형('-' = 접미사 없음)|tc tt pc ec pt et hybrid 1f
# 레지스트리에서 계산한 값이 아니라 출처에서 옮겨 적은 값이다. SKU 를 추가할 때도
# 레지스트리를 복사하지 말고 아래 출처에서 확인한 값을 적는다.
#   코어/스레드: Intel ARK 와 플랫폼 페이지, AMD 제품 페이지, 실기 CPUID 덤프
#   1f         : 실기 CPUID 덤프(InstLatx64)의 최대 기본 leaf 와 0x1F 서브리프
SPEC='
i3-10100|- F T E TE|4 8 4 0 2 0 0 0
i3-10300|- T|4 8 4 0 2 0 0 0
i3-12100|- F T E TE|4 8 4 0 2 0 0 1
i5-9600|- K KF T|6 6 6 0 1 0 0 0
i5-10400|- F T|6 12 6 0 2 0 0 0
i5-10500|- T E TE|6 12 6 0 2 0 0 0
i5-11400|- F T|6 12 6 0 2 0 0 0
i5-11500|- T|6 12 6 0 2 0 0 0
i5-11600|- K KF T|6 12 6 0 2 0 0 0
i5-12600|- T|6 12 6 0 2 0 0 1
i5-12600|K KF|10 16 6 4 2 1 1 1
i5-13600|- K KF T|14 20 6 8 2 1 1 1
i5-14600|- K KF T|14 20 6 8 2 1 1 1
i7-9700|- F K KF T E TE|8 8 8 0 1 0 0 0
i7-10700|- F K KF T E TE|8 16 8 0 2 0 0 0
i7-11700|- F K KF T|8 16 8 0 2 0 0 0
i7-11800|H|8 16 8 0 2 0 0 0
i7-12700|- F K KF T E TE|12 20 8 4 2 1 1 1
i7-13700|- F K KF T E TE|16 24 8 8 2 1 1 1
i7-14700|- F K KF T|20 28 8 12 2 1 1 1
i9-9900|- K KF KS T|8 16 8 0 2 0 0 0
i9-11900|- F K KF T|8 16 8 0 2 0 0 0
i9-12900|- F K KF KS T E TE|16 24 8 8 2 1 1 1
i9-13900|- F K KF KS T E TE|24 32 8 16 2 1 1 1
i9-14900|- F K KF KS T|24 32 8 16 2 1 1 1
Ultra 9 275HX|-|24 24 8 16 1 1 1 1
Ryzen 5 5600|- F T X XT X3D G GE GT|6 12 6 0 2 0 0 0
Ryzen 5 7600|- X X3D|6 12 6 0 2 0 0 0
Ryzen 7 5700|- X X3D G GE|8 16 8 0 2 0 0 0
Ryzen 7 5800|- X XT X3D|8 16 8 0 2 0 0 0
Ryzen 7 7700|- X X3D|8 16 8 0 2 0 0 0
Ryzen 9 5900|- X|12 24 12 0 2 0 0 0
Ryzen 9 5900|XT|16 32 16 0 2 0 0 0
Ryzen 9 5950|X|16 32 16 0 2 0 0 0
Ryzen 9 7900|- X X3D|12 24 12 0 2 0 0 0
Ryzen 9 7950|X X3D|16 32 16 0 2 0 0 0
'
RECORD_FORMAT='vendor=%s total_cores=%s total_threads=%s p_cores=%s e_cores=%s p_threads=%s e_threads=%s hybrid=%s cpuid_1f=%s sku=%s'

declare -A IN_SPEC=()
while IFS='|' read -r model suffixes values; do
    [[ -n "$model" ]] || continue
    vendor=intel
    [[ "$model" == Ryzen* ]] && vendor=amd
    read -r -a spec <<< "$values"
    for suffix in $suffixes; do
        sku="$model${suffix#-}"
        key="${sku^^}"
        key="${key// /_}"
        IN_SPEC[$key]=1
        brand_of "$sku"
        # shellcheck disable=SC2059
        printf -v want "$RECORD_FORMAT" "$vendor" "${spec[@]}" "$key"
        check "spec: $sku" "rc=0 [$want]" "$(capture sku_topo_lookup "$BRAND")"
    done
done <<< "$SPEC"

# ── 2. 레지스트리 불변식 (전체 행) ────────────────────────────
DUMP_RE='^vendor=(intel|amd) total_cores=([0-9]+) total_threads=([0-9]+) p_cores=([0-9]+) e_cores=([0-9]+) p_threads=([0-9]+) e_threads=([0-9]+) hybrid=([01]) cpuid_1f=([01]) sku=([^ ]+) all_keys=([^ ]+)$'
declare -A SEEN=()
rows=0
while IFS= read -r line; do
    rows=$((rows + 1))
    if ! [[ "$line" =~ $DUMP_RE ]]; then
        check "dump row $rows format" "$DUMP_RE" "$line"
        continue
    fi
    vendor="${BASH_REMATCH[1]}" tc="${BASH_REMATCH[2]}" tt="${BASH_REMATCH[3]}"
    pc="${BASH_REMATCH[4]}" ec="${BASH_REMATCH[5]}" pt="${BASH_REMATCH[6]}" et="${BASH_REMATCH[7]}"
    hybrid="${BASH_REMATCH[8]}" f1="${BASH_REMATCH[9]}" sku="${BASH_REMATCH[10]}" keys="${BASH_REMATCH[11]}"

    check "$sku: p_cores + e_cores == total_cores" "$tc" "$((pc + ec))"
    check "$sku: dump sku is the first key" "${keys%%,*}" "$sku"
    if [[ "$hybrid" == 1 ]]; then
        check "$sku: hybrid has P- and E-cores" 1 "$((pc > 0 && ec > 0))"
        check "$sku: hybrid E=1T and P=1T or 2T" 1 "$(( et == 1 && (pt == 1 || pt == 2) ))"
        check "$sku: hybrid thread count" "$tt" "$((pc * pt + ec * et))"
    else
        check "$sku: symmetric e_cores and e_threads are 0" "0 0" "$ec $et"
        check "$sku: symmetric 1 or 2 threads per core" 1 "$((pt == 1 || pt == 2))"
        check "$sku: symmetric thread count" "$tt" "$((tc * pt))"
    fi
    [[ "$vendor" == amd ]] && check "$sku: AMD is symmetric without leaf 0x1F" "0 0" "$hybrid $f1"

    IFS=, read -r -a key_list <<< "$keys"
    for key in "${key_list[@]}"; do
        check "$key: registered once" "" "${SEEN[$key]:-}"
        SEEN[$key]="also in the row of $sku"
        check "$key: has an entry in SPEC" 1 "${IN_SPEC[$key]:-missing}"
    done
done < <(sku_topo_dump)
check "registry has rows" 1 "$((rows > 0))"

# ── 3. 토큰 추출과 정규화 ─────────────────────────────────────
while IFS='|' read -r brand want; do
    check "extract: $brand" "rc=0 [$want]" "$(capture sku_extract_token "$brand")"
done <<'EOF'
11th Gen Intel(R) Core(TM) i7-11800H @ 2.30GHz|i7-11800H
12th Gen Intel(R) Core(TM) i5-12600KF|i5-12600KF
Intel(R) Core(TM) i7-9700K CPU @ 3.60GHz|i7-9700K
i7-9700K@3.60GHz|i7-9700K
i7-9700K|i7-9700K
AMD Ryzen 9 7950X 16-Core Processor            |Ryzen 9 7950X
AMD Ryzen 7 5700G with Radeon Graphics|Ryzen 7 5700G
AMD Ryzen 5 5600 6-Core Processor|Ryzen 5 5600
INTEL(R) CORE(TM) I7-11800H @ 2.30GHZ|i7-11800H
intel(r) core(tm) i5-12600kf|i5-12600kf
AMD RYZEN 9 7950X 16-CORE PROCESSOR|Ryzen 9 7950X
amd ryzen 9 7950x 16-core processor|Ryzen 9 7950x
Intel(R) Core(TM) Ultra 9 275HX|Ultra 9 275HX
Intel(R) Core(TM) Ultra 9 285K|Ultra 9 285K
  AMD Ryzen  9   7950X|Ryzen 9 7950X
11th Gen Intel(R) Core(TM) i7-1185G7 @ 3.00GHz|i7-1185G7
Intel(R) Core(TM) i5-1038NG7 CPU @ 2.00GHz|i5-1038NG7
AMD Ryzen 9 7945HX3D 16-Core Processor|Ryzen 9 7945HX3D
EOF
check "extract: tab separated" "rc=0 [Ryzen 9 7950X]" "$(capture sku_extract_token $'AMD Ryzen\t9\t7950X')"

while IFS= read -r brand; do
    check "extract nothing: [$brand]" "rc=1 []" "$(capture sku_extract_token "$brand")"
done <<'EOF'


*
i7-
i7-*
Xi7-9700K
i5-12600KFXYZ
XRyzen 9 7950X
Ryzen 9 7950XABCDE
Intel(R) Core(TM) i7 CPU 920 @ 2.67GHz
Intel(R) Xeon(R) W-1290P CPU @ 3.70GHz
AMD EPYC 7763 64-Core Processor
AMD Ryzen Threadripper PRO 5995WX 64-Cores
EOF
check "extract nothing: no argument" "rc=1 []" "$(capture sku_extract_token)"

check "normalize: AMD token" "rc=0 [RYZEN_9_7950X]" "$(capture sku_normalize_token "Ryzen 9 7950x")"
check "normalize: Intel token" "rc=0 [I5-12600KF]" "$(capture sku_normalize_token "i5-12600kf")"
check "normalize: no argument" "rc=0 []" "$(capture sku_normalize_token)"

# ── 4. 오매칭 방지 ────────────────────────────────────────────
# 인접한 SKU 는 각자의 레코드로만 조회된다.
while IFS='|' read -r sku key cores threads; do
    brand_of "$sku"
    rec="$(sku_topo_lookup "$BRAND")"
    check "own record: $sku" "$key $cores/$threads" \
        "$(sku_topo_field "$rec" sku) $(sku_topo_field "$rec" total_cores)/$(sku_topo_field "$rec" total_threads)"
done <<'EOF'
i9-12900|I9-12900|16|24
i9-12900K|I9-12900K|16|24
i7-13700K|I7-13700K|16|24
i7-14700K|I7-14700K|20|28
i5-12600|I5-12600|6|12
i5-12600K|I5-12600K|10|16
Ryzen 9 5900X|RYZEN_9_5900X|12|24
Ryzen 9 5900XT|RYZEN_9_5900XT|16|32
EOF

# 미등재: 번호는 같지만 구성이 다른 실제 SKU, 잘리면 등재 SKU 가 되는 문자열, 그 밖의 SKU
while IFS= read -r brand; do
    check "not registered: [$brand]" "rc=1 []" "$(capture sku_topo_lookup "$brand")"
done <<'EOF'

Intel(R) Core(TM) i3-10100Y CPU @ 1.30GHz
Intel(R) Core(TM) i5-10400H CPU @ 2.60GHz
12th Gen Intel(R) Core(TM) i5-12600H
12th Gen Intel(R) Core(TM) i7-12700H
12th Gen Intel(R) Core(TM) i9-12900H
AMD Ryzen 9 5900HS with Radeon Graphics
Intel(R) Core(TM) i7-117000 CPU
Intel(R) Core(TM) i5-12600K5
12th Gen Intel(R) Core(TM) i5-12600KX
12th Gen Intel(R) Core(TM) i9-1290
12th Gen Intel(R) Core(TM) i9-129000
AMD Ryzen 9 7950 16-Core Processor
AMD Ryzen 9 79500X 16-Core Processor
AMD Ryzen 5 7950X 16-Core Processor
Intel(R) Core(TM) i7-7700K CPU @ 4.20GHz
AMD Ryzen 7 9800X3D 8-Core Processor
EOF
check "not registered: no argument" "rc=1 []" "$(capture sku_topo_lookup)"

rec="$(sku_topo_lookup "12th Gen Intel(R) Core(TM) i5-12600K")"
while read -r field want; do
    check "field: $field" "rc=0 [$want]" "$(capture sku_topo_field "$rec" "$field")"
done <<'EOF'
vendor intel
total_cores 10
total_threads 16
p_cores 6
e_cores 4
p_threads 2
e_threads 1
hybrid 1
cpuid_1f 1
sku I5-12600K
EOF
check "field: partial name" "rc=1 []" "$(capture sku_topo_field "$rec" cores)"
check "field: empty name" "rc=1 []" "$(capture sku_topo_field "$rec" "")"
check "field: empty record" "rc=1 []" "$(capture sku_topo_field "" vendor)"

# ── 5. CPUID 0x1F 모드 판정 ───────────────────────────────────
# 브랜드|선언 벤더|auto 기대|force 기대
while IFS='|' read -r brand vendor auto force; do
    label="[$brand] vendor=[$vendor]"
    for mode in auto AUTO ""; do
        check "1f mode=[$mode] $label" "$auto" "$(capture sku_cpuid_1f_decision "$mode" "$brand" "$vendor")"
    done
    for mode in force on Force ON; do
        check "1f mode=[$mode] $label" "$force" "$(capture sku_cpuid_1f_decision "$mode" "$brand" "$vendor")"
    done
    for mode in off no OFF No; do
        check "1f mode=[$mode] $label" "rc=0 [off]" "$(capture sku_cpuid_1f_decision "$mode" "$brand" "$vendor")"
    done
    for mode in bogus "auto " yes 1; do
        check "1f mode=[$mode] $label" "rc=2 []" "$(capture sku_cpuid_1f_decision "$mode" "$brand" "$vendor")"
    done
done <<'EOF'
12th Gen Intel(R) Core(TM) i9-12900K|GenuineIntel|rc=0 [on]|rc=0 [on]
12th Gen Intel(R) Core(TM) i3-12100|GenuineIntel|rc=0 [on]|rc=0 [on]
12th Gen Intel(R) Core(TM) i5-12600K||rc=0 [on]|rc=0 [on]
11th Gen Intel(R) Core(TM) i9-11900K @ 3.50GHz|GenuineIntel|rc=0 [off]|rc=0 [on]
Intel(R) Core(TM) i7-7700K CPU @ 4.20GHz|GenuineIntel|rc=0 [off]|rc=0 [on]
|GenuineIntel|rc=0 [off]|rc=0 [on]
AMD Ryzen 9 7950X 16-Core Processor|AuthenticAMD|rc=0 [off]|rc=3 []
AMD Ryzen 9 7950X 16-Core Processor|GenuineIntel|rc=0 [off]|rc=3 []
AMD Ryzen 7 9800X3D 8-Core Processor|GenuineIntel|rc=0 [off]|rc=3 []
AMD EPYC 7763 64-Core Processor||rc=0 [off]|rc=3 []
12th Gen Intel(R) Core(TM) i9-12900K|AuthenticAMD|rc=0 [off]|rc=3 []
EOF
check "1f no arguments" "rc=0 [off]" "$(capture sku_cpuid_1f_decision)"

# ── 6. 호출자 환경 ────────────────────────────────────────────
rec="$(sku_topo_lookup "i7-9700K")"
for ifs in $'\n' , =; do
    check "caller IFS=$(printf '%q' "$ifs"): field" "rc=0 [intel]" "$(IFS="$ifs"; capture sku_topo_field "$rec" vendor)"
    check "caller IFS=$(printf '%q' "$ifs"): lookup" "rc=0 [$rec]" "$(IFS="$ifs"; capture sku_topo_lookup "i7-9700K")"
done

# shellcheck disable=SC2016
check "caller set -euo pipefail" "rc=0 [I7-9700K miss on off]" "$(capture bash -c '
    set -euo pipefail
    source "$1"
    rec="$(sku_topo_lookup "i7-9700K")"
    printf "%s " "$(sku_topo_field "$rec" sku)"
    if sku_topo_lookup "i7-7700K"; then printf "hit "; else printf "miss "; fi
    sku_cpuid_1f_decision auto "i9-12900K" GenuineIntel
    printf " "
    sku_cpuid_1f_decision auto "" ""
' _ "$LIB")"

# tr_TR 의 대문자 변환은 i 를 U+0130 으로 바꾼다. 이 로캘이 없는 호스트에서는
# bash 가 C 로 동작하므로 검사는 실행되지만 이 결함을 검출하지는 못한다.
# shellcheck disable=SC2016
check "caller locale tr_TR.UTF-8" "rc=0 [I7-9700K]" \
    "$(capture env LC_ALL=tr_TR.UTF-8 bash -c 'source "$1"; sku_normalize_token "i7-9700k"' _ "$LIB" 2>/dev/null)"

printf 'check-sku-topology-registry: %d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]] || exit 1
