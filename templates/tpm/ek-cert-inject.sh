#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════
#  StealthVM R4-D4: EK 인증서 주입 헬퍼
#
#  환경 변수:
#    TPM_DIR               swtpm 상태 디렉토리 (/var/lib/swtpm/<vm>)
#    TPM_EK_CERT_PATH      사용자 제공 EK 인증서 (PEM 또는 DER)
#    TPM_EK_CA_CERT_PATH   (선택) EK-CA 중간 인증서
#    TPM_MANUFACTURER      IFX / STM / NTC / INTC / AMD
#
#  TCG EK Credential Profile for TPM 2.0 (rev 2.4) NV 인덱스:
#    0x01C00002 — RSA 2048 EK 인증서
#    0x01C0000A — Platform 인증서
#    0x01C0000C — ECC NIST P256 EK 인증서
#    0x01C07F01 — RSA 2048 EK 템플릿
#    0x01C0800C — ECC NIST P256 EK 템플릿
# ═══════════════════════════════════════════════════════════════
set -euo pipefail

TPM_DIR="${TPM_DIR:?TPM_DIR 필수}"
TPM_EK_CERT_PATH="${TPM_EK_CERT_PATH:?TPM_EK_CERT_PATH 필수}"
TPM_EK_CA_CERT_PATH="${TPM_EK_CA_CERT_PATH:-}"
TPM_MANUFACTURER="${TPM_MANUFACTURER:-IFX}"

die() { echo "[ek-inject] ERROR: $*" >&2; exit 1; }
log() { echo "[ek-inject] $*"; }

command -v swtpm        >/dev/null 2>&1 || die "swtpm 미설치"
command -v tpm2_nvdefine >/dev/null 2>&1 || die "tpm2-tools 미설치 (tpm2_nvdefine)"
command -v tpm2_nvwrite  >/dev/null 2>&1 || die "tpm2-tools 미설치 (tpm2_nvwrite)"
command -v openssl      >/dev/null 2>&1 || die "openssl 미설치"

[[ -d "$TPM_DIR" ]] || die "TPM_DIR 없음: $TPM_DIR"
[[ -f "$TPM_EK_CERT_PATH" ]] || die "EK 인증서 파일 없음: $TPM_EK_CERT_PATH"

TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT

EK_DER="$TMPDIR/ek.der"
if head -c 40 "$TPM_EK_CERT_PATH" | grep -q 'BEGIN CERTIFICATE'; then
    openssl x509 -in "$TPM_EK_CERT_PATH" -outform DER -out "$EK_DER"
    log "EK PEM -> DER 변환 완료 ($(stat -c%s "$EK_DER") bytes)"
else
    cp "$TPM_EK_CERT_PATH" "$EK_DER"
    log "EK 이미 DER 형식"
fi

EK_SIZE="$(stat -c%s "$EK_DER")"
[[ "$EK_SIZE" -gt 0 && "$EK_SIZE" -lt 8192 ]] || die "EK 인증서 크기 비정상: $EK_SIZE"

# ── 임시 swtpm 기동 ────────────────────────────────────────
SOCK="$TPM_DIR/ek-inject-sock"
sudo pkill -f "swtpm.*${TPM_DIR}.*ek-inject-sock" 2>/dev/null || true
sudo swtpm socket \
    --tpmstate dir="$TPM_DIR" \
    --tpm2 \
    --ctrl type=unixio,path="$SOCK" \
    --flags startup-clear \
    --daemon
sleep 0.5
export TPM2TOOLS_TCTI="swtpm:path=$SOCK"

cleanup_swtpm() {
    sudo pkill -f "swtpm.*${TPM_DIR}.*ek-inject-sock" 2>/dev/null || true
}
trap 'cleanup_swtpm; rm -rf "$TMPDIR"' EXIT

# ── NV 0x01C00002 — RSA 2048 EK cert ───────────────────────
NV_RSA_EK="0x01C00002"
log "NV define $NV_RSA_EK (RSA EK cert, size=$EK_SIZE)"
tpm2_nvundefine "$NV_RSA_EK" 2>/dev/null || true
tpm2_nvdefine "$NV_RSA_EK" \
    -C o \
    -s "$EK_SIZE" \
    -a 'ppwrite|ownerread|authread|no_da|written|platformcreate' \
    || die "NV define 실패"
tpm2_nvwrite "$NV_RSA_EK" -C o -i "$EK_DER" || die "NV write 실패"
log "RSA EK cert -> NV $NV_RSA_EK ($EK_SIZE bytes) 완료"

# ── NV 0x01C0000A — Platform cert ──────────────────────────
if [[ -n "$TPM_EK_CA_CERT_PATH" && -f "$TPM_EK_CA_CERT_PATH" ]]; then
    CA_DER="$TMPDIR/ekca.der"
    if head -c 40 "$TPM_EK_CA_CERT_PATH" | grep -q 'BEGIN CERTIFICATE'; then
        openssl x509 -in "$TPM_EK_CA_CERT_PATH" -outform DER -out "$CA_DER"
    else
        cp "$TPM_EK_CA_CERT_PATH" "$CA_DER"
    fi
    CA_SIZE="$(stat -c%s "$CA_DER")"
    NV_PLAT="0x01C0000A"
    log "NV define $NV_PLAT (Platform/EK-CA cert, size=$CA_SIZE)"
    tpm2_nvundefine "$NV_PLAT" 2>/dev/null || true
    tpm2_nvdefine "$NV_PLAT" \
        -C o \
        -s "$CA_SIZE" \
        -a 'ppwrite|ownerread|authread|no_da|written|platformcreate' \
        || die "NV define (platform) 실패"
    tpm2_nvwrite "$NV_PLAT" -C o -i "$CA_DER" || die "NV write (platform) 실패"
    log "Platform cert -> NV $NV_PLAT ($CA_SIZE bytes) 완료"
else
    log "TPM_EK_CA_CERT_PATH 미설정 — platform cert 체인 건너뜀"
    log "  주의: Windows DHA / Azure AD attestation 은 체인 검증 실패 가능"
fi

# ── 검증: 저장된 EK cert 가 다시 읽히는지 확인 ──────────────
READBACK="$TMPDIR/ek-readback.der"
tpm2_nvread "$NV_RSA_EK" -C o -s "$EK_SIZE" -o "$READBACK" || die "NV readback 실패"
if cmp -s "$EK_DER" "$READBACK"; then
    log "OK: EK cert NV readback 일치"
else
    die "EK cert NV readback 불일치 — 쓰기 손상"
fi

ISSUER="$(openssl x509 -inform DER -in "$EK_DER" -noout -issuer 2>/dev/null || true)"
log "EK cert Issuer: $ISSUER"
if echo "$ISSUER" | grep -qi 'swtpm-localca'; then
    die "EK cert 가 여전히 swtpm-localca 서명 — 제조사 CA 서명 cert 필요"
fi

log "EK 인증서 주입 완료 (manufacturer=$TPM_MANUFACTURER)"
