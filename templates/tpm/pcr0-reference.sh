#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════
#  StealthVM R4-D4: PCR0 reference seeder
#
#  목적: 실하드웨어에서 측정된 PCR0 값(혹은 extend 이벤트 시퀀스)과
#        일치하도록 swtpm 의 영속 PCR 상태를 만든다. 다음 부팅부터
#        swtpm --flags startup-state 로 그 상태를 재사용.
#
#  환경 변수:
#    TPM_DIR                   swtpm 상태 디렉토리
#    TPM_PCR0_REFERENCE_PATH   아래 두 형식 중 하나:
#       (A) 32 byte 최종 PCR0 hex
#           예: sha256:1a2b3c...  또는  1a2b3c... (64 hex chars)
#       (B) 이벤트 로그 — 한 줄에 한 extend:
#           EV_POST_CODE <hex>
#           EV_EFI_PLATFORM_FIRMWARE_BLOB <hex>
#           EV_SEPARATOR <hex>
# ═══════════════════════════════════════════════════════════════
set -euo pipefail

TPM_DIR="${TPM_DIR:?TPM_DIR 필수}"
REF="${TPM_PCR0_REFERENCE_PATH:?TPM_PCR0_REFERENCE_PATH 필수}"

die() { echo "[pcr0-seed] ERROR: $*" >&2; exit 1; }
log() { echo "[pcr0-seed] $*"; }

command -v swtpm         >/dev/null 2>&1 || die "swtpm 미설치"
command -v tpm2_pcrevent >/dev/null 2>&1 || die "tpm2-tools 미설치 (tpm2_pcrevent)"
command -v tpm2_pcrread  >/dev/null 2>&1 || die "tpm2-tools 미설치 (tpm2_pcrread)"

[[ -f "$REF" ]] || die "reference 파일 없음: $REF"

SOCK="$TPM_DIR/pcr0-seed-sock"
[[ ! -e "$SOCK" && ! -L "$SOCK" ]] || die "기존 TPM 소켓 인수 거부"
swtpm socket --tpmstate dir="$TPM_DIR" --tpm2 \
    --ctrl type=unixio,path="$SOCK" --flags startup-clear &
child=$!
cleanup_swtpm() {
    kill -- "$child" 2>/dev/null || true
    wait "$child" 2>/dev/null || true
}
trap 'cleanup_swtpm' EXIT
sleep 0.5
kill -0 "$child" && [[ -S "$SOCK" ]] || die "임시 TPM 시작 실패"
export TPM2TOOLS_TCTI="swtpm:path=$SOCK"

FIRST_LINE="$(head -n1 "$REF" | tr -d '[:space:]')"
if [[ "$FIRST_LINE" =~ ^(sha256:)?[0-9a-fA-F]{64}$ ]]; then
    hex="${FIRST_LINE#sha256:}"
    log "형식 (A) 감지 — 단일 PCR0 extend (hash=${hex:0:12}...)"
    command -v tpm2_pcrextend >/dev/null 2>&1 || die "tpm2_pcrextend 필요"
    tpm2_pcrextend "0:sha256=${hex}" || die "PCR0 extend 실패"
else
    log "형식 (B) 감지 — EventLog replay"
    line_no=0
    while IFS= read -r line; do
        line_no=$((line_no+1))
        [[ -z "${line// /}" || "$line" =~ ^# ]] && continue
        evtype="$(echo "$line" | awk '{print $1}')"
        evhex="$(echo "$line" | awk '{print $2}')"
        [[ -n "$evhex" ]] || { log "  line $line_no: '$evtype' 데이터 비어있음 — 건너뜀"; continue; }
        tmp_bin="$(mktemp)"
        printf '%s' "$evhex" | xxd -r -p >"$tmp_bin"
        tpm2_pcrevent 0 "$tmp_bin" >/dev/null || die "PCR0 event replay 실패 (line $line_no)"
        rm -f "$tmp_bin"
        log "  replayed line $line_no: $evtype (${#evhex} hex)"
    done <"$REF"
fi

FINAL="$(tpm2_pcrread sha256:0 2>&1 | awk '/0[[:space:]]*:/{print $NF}')"
[[ -n "$FINAL" ]] || die "PCR0 최종 값 조회 실패"
log "최종 PCR0 (sha256) = $FINAL"

sudo touch "$TPM_DIR/tpm2-00.pcr-state"
sudo chown --reference="$TPM_DIR" "$TPM_DIR/tpm2-00.pcr-state" 2>/dev/null || true

log "swtpm 상태를 영속화 — 다음 부팅부터 startup-state 로 재사용"
log "PCR0 시드 완료"
