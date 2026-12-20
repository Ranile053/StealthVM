#!/usr/bin/env bash
# R5.1 D2 — 게스트/호스트 MTRR + PAT + SMRR 자체점검
#   MSR 0xFE  MTRRCAP, MSR 0x277 IA32_PAT, MSR 0x1F2/3 SMRR,
#   MSR 0x2FF MTRRdefType, MSR 0x250 FIX64K.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CONF="${STEALTHVM_CONF:-$SCRIPT_DIR/stealthvm.conf}"
[[ -f "$CONF" ]] && source "$CONF" || true
R5_ENV="/opt/stealthvm/r5/env"
[[ -f "$R5_ENV" ]] && source "$R5_ENV" || true

LOG_JOURNAL="false"; STRICT="false"
for arg in "$@"; do
    case "$arg" in
        --log-journal) LOG_JOURNAL="true" ;;
        --strict)      STRICT="true" ;;
    esac
done

log() {
    if [[ "$LOG_JOURNAL" == "true" ]] && command -v systemd-cat &>/dev/null; then
        echo "$*" | systemd-cat -t stealthvm-r5-probe -p info
    else echo "$*"; fi
}
fail() {
    if [[ "$LOG_JOURNAL" == "true" ]] && command -v systemd-cat &>/dev/null; then
        echo "MISMATCH: $*" | systemd-cat -t stealthvm-r5-probe -p err
    else echo "MISMATCH: $*" >&2; fi
    exit 1
}

command -v rdmsr &>/dev/null || { echo "msr-tools 필요 (apt install msr-tools)" >&2; exit 2; }
sudo modprobe msr 2>/dev/null || true

VENDOR="$(grep -m1 'vendor_id' /proc/cpuinfo | awk '{print $3}')"
VENDOR_IS_AMD="false"
[[ "$VENDOR" == "AuthenticAMD" ]] && VENDOR_IS_AMD="true"
log "R5 probe: vendor=$VENDOR"

MTRRCAP=$(sudo rdmsr -c 0xFE)
VCNT=$(( MTRRCAP & 0xFF ))
FIX=$(( (MTRRCAP >> 8) & 1 ))
WC=$(( (MTRRCAP >> 10) & 1 ))
SMRR=$(( (MTRRCAP >> 11) & 1 ))
log "MTRRCAP=${MTRRCAP} VCNT=${VCNT} FIX=${FIX} WC=${WC} SMRR=${SMRR}"

EXPECT_VCNT="${R5_MTRR_VCNT:-${STEALTHVM_MTRR_VCNT:-10}}"
EXPECT_SMRR="${R5_MTRR_SMRR:-${STEALTHVM_MTRR_SMRR:-1}}"
EXPECT_WC="${R5_MTRR_WC:-${STEALTHVM_MTRR_WC_FORCE:-auto}}"
[[ "$EXPECT_WC" == "auto" ]] && { [[ "$VENDOR_IS_AMD" == "true" ]] && EXPECT_WC=1 || EXPECT_WC=1; }

(( VCNT == EXPECT_VCNT )) || fail "VCNT expected ${EXPECT_VCNT}, got ${VCNT}"
(( FIX == 1 )) || fail "FIX bit must be 1"
(( WC == EXPECT_WC )) || fail "WC expected ${EXPECT_WC}, got ${WC}"
if [[ "$VENDOR_IS_AMD" == "true" ]]; then
    (( SMRR == 0 )) || fail "AMD SMRR must be 0 (got ${SMRR})"
else
    (( SMRR == EXPECT_SMRR )) || fail "SMRR expected ${EXPECT_SMRR}, got ${SMRR}"
fi

PAT=$(sudo rdmsr -c 0x277)
log "IA32_PAT=${PAT}"
RESERVED_MASK=$(( 0xF8F8F8F8F8F8F8F8 ))
if (( (PAT & RESERVED_MASK) != 0 )); then
    fail "IA32_PAT reserved bits non-zero"
fi
if [[ "$STRICT" == "true" ]]; then
    EXPECT_PAT="${R5_PAT_DEFAULT:-0x0007050600070106}"
    PAT_N=$(printf '%d' "$PAT"); EXP_N=$(printf '%d' "$EXPECT_PAT")
    (( PAT_N == EXP_N )) || fail "PAT expected ${EXPECT_PAT}, got ${PAT}"
fi

if [[ "$VENDOR_IS_AMD" == "false" && "${EXPECT_SMRR}" == "1" ]]; then
    if SMRR_BASE=$(sudo rdmsr -c 0x1F2 2>/dev/null); then
        SMRR_MASK=$(sudo rdmsr -c 0x1F3 2>/dev/null) || fail "SMRR_PHYSMASK #GP"
        log "SMRR_PHYSBASE=${SMRR_BASE} SMRR_PHYSMASK=${SMRR_MASK}"
        (( (SMRR_MASK & 0x800) != 0 )) || fail "SMRR_PHYSMASK V bit must be 1"
    else
        fail "Intel + SMRR=1 광고되나 MSR 0x1F2 #GP"
    fi
elif [[ "$VENDOR_IS_AMD" == "true" ]]; then
    sudo rdmsr -c 0x1F2 &>/dev/null && fail "AMD guest 에서 SMRR_PHYSBASE non-#GP" || true
fi

DEFTYPE=$(sudo rdmsr -c 0x2FF)
(( (DEFTYPE & 0x800) != 0 )) || fail "MTRRdefType E bit must be 1"

log "R5.1 D2 probe: 모든 검증 통과"
exit 0
