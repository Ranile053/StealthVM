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
#
#  AR-60: 인증서 교체는 트랜잭션으로 수행한다. 기존 인덱스를 파괴하기 전에
#  스냅샷을 뜨고, 새 인증서를 먼저 검증하며(파괴 전), 정의/쓰기/읽기검증 중
#  어느 단계든 실패하면 스냅샷을 복원한다. 따라서 손상된 입력이나 거부된
#  NV 쓰기가 있어도 가상 TPM 이 인증서 없는/부분 변경 상태로 남지 않는다.
#  (주입 자체는 TPM_EK_CERT_PATH 제공 시에만 실행되는 opt-in 이므로 "기본
#  프로비저닝은 교체하지 않는다" 는 요구는 모듈 04 수준에서 이미 충족된다.)
# ═══════════════════════════════════════════════════════════════
set -euo pipefail

die() { echo "[ek-inject] ERROR: $*" >&2; exit 1; }
log() { echo "[ek-inject] $*"; }

# AR-60: TCG EK-cert NV 속성(원본과 동일). 트랜잭션 쓰기와 롤백 복원이 모두
# 이 문자열을 쓰므로 복원된 인덱스는 원래와 동일한 속성으로 재생성된다.
NV_ATTRS='ppwrite|ownerread|authread|no_da|written|platformcreate'

# AR-60: NV 인덱스의 정의된 크기(정의 안 됨이면 빈 문자열).
nv_defined_size() {
    tpm2_nvreadpublic "$1" 2>/dev/null \
        | sed -n 's/.*[Ss]ize:[[:space:]]*\([0-9]\{1,\}\).*/\1/p' | head -n1
}

# AR-60: (undefine ->) define -> write -> readback 검증. 검증된 쓰기면 0.
nv_define_write_verify() {
    local idx="$1" der="$2" size="$3" rb
    rb="$(mktemp "${TMPDIR}/rb.XXXXXX")"
    tpm2_nvundefine "$idx"                              >/dev/null 2>&1 || true
    tpm2_nvdefine "$idx" -C o -s "$size" -a "$NV_ATTRS" >/dev/null 2>&1 || return 1
    tpm2_nvwrite  "$idx" -C o -i "$der"                 >/dev/null 2>&1 || return 1
    tpm2_nvread   "$idx" -C o -s "$size" -o "$rb"       >/dev/null 2>&1 || return 1
    cmp -s "$der" "$rb"
}

# AR-60: 스냅샷을 원래 속성으로 복원하고 복원 결과를 읽기검증한다.
nv_restore() {
    local idx="$1" bkp="$2" bsize rb
    bsize="$(stat -c%s "$bkp" 2>/dev/null || echo 0)"
    [[ "$bsize" -gt 0 ]] || return 1
    tpm2_nvundefine "$idx"                               >/dev/null 2>&1 || true
    tpm2_nvdefine "$idx" -C o -s "$bsize" -a "$NV_ATTRS"  >/dev/null 2>&1 || return 1
    tpm2_nvwrite  "$idx" -C o -i "$bkp"                   >/dev/null 2>&1 || return 1
    rb="$(mktemp "${TMPDIR}/restore-rb.XXXXXX")"
    tpm2_nvread   "$idx" -C o -s "$bsize" -o "$rb"        >/dev/null 2>&1 || return 1
    cmp -s "$bkp" "$rb"
}

# AR-60: <der>(크기 <size>)를 NV <idx> 에 트랜잭션으로 게시한다.
#   - 건드리기 전에 기존 인덱스를 스냅샷(스냅샷 불가 시 파괴적 변경 거부),
#   - 동일 내용이면 멱등 처리(파괴/재쓰기 없음),
#   - 정의/쓰기/검증 실패 시 스냅샷을 복원(이전에 정의 안 된 인덱스면 부분
#     정의를 제거)하여 TPM 이 인증서 없는/반쯤 쓰인 상태로 남지 않게 한다.
inject_nv_cert() {
    local idx="$1" der="$2" size="$3" label="$4"
    local was_defined=0 old_size bkp
    bkp="$(mktemp "${TMPDIR}/${label}.bkp.XXXXXX")"

    if tpm2_nvreadpublic "$idx" >/dev/null 2>&1; then
        was_defined=1
        old_size="$(nv_defined_size "$idx" || true)"
        [[ -n "$old_size" && "$old_size" -gt 0 ]] \
            || die "$label: NV $idx 가 정의됐으나 크기를 읽지 못함 — 파괴적 변경 거부(원본 보존)"
        tpm2_nvread "$idx" -C o -s "$old_size" -o "$bkp" >/dev/null 2>&1 \
            || die "$label: 기존 NV $idx 스냅샷 읽기 실패 — 파괴적 변경 거부(원본 보존)"
        if cmp -s "$der" "$bkp"; then
            log "$label: NV $idx 이미 동일 인증서 — 변경 없음(idempotent)"
            return 0
        fi
        log "$label: NV $idx 기존값(${old_size} bytes) 스냅샷 확보 후 교체"
    fi

    if nv_define_write_verify "$idx" "$der" "$size"; then
        log "$label: NV $idx 쓰기+검증 완료 (${size} bytes)"
        return 0
    fi

    # 실패 — 롤백.
    if [[ "$was_defined" -eq 1 ]]; then
        if nv_restore "$idx" "$bkp"; then
            die "$label: NV $idx 정의/쓰기/검증 실패 — 원본 인증서 복원 완료(상태 보존)"
        fi
        die "$label: NV $idx 정의/쓰기/검증 실패 + 원본 복원 실패 — 인덱스가 비정상 상태(수동 복구 필요)"
    fi
    tpm2_nvundefine "$idx" >/dev/null 2>&1 || true
    die "$label: NV $idx 정의/쓰기/검증 실패 — 신규 인덱스였으므로 정의 해제(원상 복구)"
}

# AR-60 test hook: `STEALTHVM_EK_INJECT_LIB_ONLY=1 . ek-cert-inject.sh` 로
# 위 함수들만 로드해 모의 NV 저장소로 트랜잭션/롤백을 검증한다(실 TPM 불필요).
if [[ "${STEALTHVM_EK_INJECT_LIB_ONLY:-0}" == "1" ]]; then
    return 0 2>/dev/null || exit 0
fi

# ── normal execution ───────────────────────────────────────
TPM_DIR="${TPM_DIR:?TPM_DIR 필수}"
TPM_EK_CERT_PATH="${TPM_EK_CERT_PATH:?TPM_EK_CERT_PATH 필수}"
TPM_EK_CA_CERT_PATH="${TPM_EK_CA_CERT_PATH:-}"
TPM_MANUFACTURER="${TPM_MANUFACTURER:-IFX}"

command -v swtpm            >/dev/null 2>&1 || die "swtpm 미설치"
command -v tpm2_nvdefine    >/dev/null 2>&1 || die "tpm2-tools 미설치 (tpm2_nvdefine)"
command -v tpm2_nvwrite     >/dev/null 2>&1 || die "tpm2-tools 미설치 (tpm2_nvwrite)"
command -v tpm2_nvread      >/dev/null 2>&1 || die "tpm2-tools 미설치 (tpm2_nvread)"      # AR-60
command -v tpm2_nvundefine  >/dev/null 2>&1 || die "tpm2-tools 미설치 (tpm2_nvundefine)"  # AR-60
command -v tpm2_nvreadpublic >/dev/null 2>&1 || die "tpm2-tools 미설치 (tpm2_nvreadpublic)" # AR-60
command -v openssl          >/dev/null 2>&1 || die "openssl 미설치"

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

# AR-60: 새 EK 인증서의 신뢰성(발급자)을 '파괴적 NV 작업 전에' 검증한다.
# 이렇게 하면 부적합한 교체본 때문에 기존 인증서를 지우는 일이 없다.
EK_ISSUER="$(openssl x509 -inform DER -in "$EK_DER" -noout -issuer 2>/dev/null || true)"
log "EK cert Issuer: $EK_ISSUER"
if echo "$EK_ISSUER" | grep -qi 'swtpm-localca'; then
    die "EK cert 가 여전히 swtpm-localca 서명 — 제조사 CA 서명 cert 필요(기존 NV 미변경)"
fi

# ── 임시 swtpm 기동 ────────────────────────────────────────
SOCK="$TPM_DIR/ek-inject-sock"
[[ ! -e "$SOCK" && ! -L "$SOCK" ]] || die "기존 TPM 소켓 인수 거부"
swtpm socket --tpmstate dir="$TPM_DIR" --tpm2 \
    --ctrl type=unixio,path="$SOCK" --flags startup-clear &
child=$!
cleanup_swtpm() {
    kill -- "$child" 2>/dev/null || true
    wait "$child" 2>/dev/null || true
}
trap 'cleanup_swtpm; rm -rf "$TMPDIR"' EXIT
sleep 0.5
kill -0 "$child" && [[ -S "$SOCK" ]] || die "임시 TPM 시작 실패"
export TPM2TOOLS_TCTI="swtpm:path=$SOCK"

# ── NV 0x01C00002 — RSA 2048 EK cert (트랜잭션) ────────────
NV_RSA_EK="0x01C00002"
log "NV $NV_RSA_EK (RSA EK cert, size=$EK_SIZE) 트랜잭션 주입"
inject_nv_cert "$NV_RSA_EK" "$EK_DER" "$EK_SIZE" "RSA-EK"

# ── NV 0x01C0000A — Platform cert (트랜잭션) ───────────────
if [[ -n "$TPM_EK_CA_CERT_PATH" && -f "$TPM_EK_CA_CERT_PATH" ]]; then
    CA_DER="$TMPDIR/ekca.der"
    if head -c 40 "$TPM_EK_CA_CERT_PATH" | grep -q 'BEGIN CERTIFICATE'; then
        openssl x509 -in "$TPM_EK_CA_CERT_PATH" -outform DER -out "$CA_DER"
    else
        cp "$TPM_EK_CA_CERT_PATH" "$CA_DER"
    fi
    CA_SIZE="$(stat -c%s "$CA_DER")"
    [[ "$CA_SIZE" -gt 0 && "$CA_SIZE" -lt 8192 ]] || die "Platform 인증서 크기 비정상: $CA_SIZE"
    NV_PLAT="0x01C0000A"
    log "NV $NV_PLAT (Platform/EK-CA cert, size=$CA_SIZE) 트랜잭션 주입"
    inject_nv_cert "$NV_PLAT" "$CA_DER" "$CA_SIZE" "Platform"
else
    log "TPM_EK_CA_CERT_PATH 미설정 — platform cert 체인 건너뜀"
    log "  주의: Windows DHA / Azure AD attestation 은 체인 검증 실패 가능"
fi

log "EK 인증서 주입 완료 (manufacturer=$TPM_MANUFACTURER)"
