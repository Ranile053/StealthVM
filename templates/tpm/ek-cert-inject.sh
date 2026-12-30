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
#  AR-60: 인증서 교체는 인덱스마다 트랜잭션으로 수행한다.
#    1. 새 인증서를 먼저 검증한다.
#    2. 인덱스가 있는지 확인한다. 조회 실패는 "없음" 이 아니므로 변경하지 않는다.
#    3. 기존 데이터와 속성을 TPM_DIR 에 저장하고 NV 내용과 대조한 뒤에만 제거한다.
#    4. 정의·쓰기·읽기검증이 실패하면 원래 속성으로 복원하고 다시 대조한다.
#  교체나 복원을 확인하기 전에는 백업을 지우지 않는다. 실패나 중단 뒤에 남은
#  ek-nv-backup-* 는 데이터(.der)와 속성(.public)이며 수동 복구에 쓴다. 인덱스에
#  걸린 암호는 TPM 이 알려 주지 않아 복원할 수 없다.
#  (주입 자체는 TPM_EK_CERT_PATH 제공 시에만 실행되는 opt-in 이므로 "기본
#  프로비저닝은 교체하지 않는다" 는 요구는 모듈 04 수준에서 이미 충족된다.)
# ═══════════════════════════════════════════════════════════════
set -euo pipefail

die() { echo "[ek-inject] ERROR: $*" >&2; exit 1; }
log() { echo "[ek-inject] $*"; }

# 새로 정의하는 인덱스의 속성. 복원할 때는 이 값이 아니라 원래 속성을 쓴다.
NV_ATTRS='ppwrite|ownerread|authread|no_da|written|platformcreate'
NV_BACKUP=""   # 아직 필요한 백업 파일

# 0 = 정의됨 (공개 영역은 $2 에 저장), 1 = 없음을 확인함, 2 = 알 수 없음
nv_probe() {
    local idx="$1" pub="$2" list handles handle
    if tpm2_nvreadpublic "$idx" >"$pub" 2>/dev/null && [[ -s "$pub" ]]; then return 0; fi
    list="$(tpm2_getcap handles-nv-index)" || return 2
    [[ -n "${list//[[:space:]]/}" ]] || return 1
    handles="$(grep -oiE '0x[0-9a-f]+' <<<"$list")" || return 2
    for handle in $handles; do
        if (( handle == idx )); then return 2; fi   # 있는데 읽지 못했다
    done
    return 1
}

nv_size()  { sed -n 's/^[[:space:]]*[Ss]ize:[[:space:]]*\([0-9]\{1,\}\).*/\1/p' "$1" | head -n1; }
nv_attrs() { awk '/^[[:space:]]*attributes:/ { found = 1 } found && $1 == "value:" { print $2; exit }' "$1"; }
nv_policy() { sed -n 's/^[[:space:]]*authorization policy:[[:space:]]*\([0-9A-Fa-f]\{1,\}\).*/\1/p' "$1" | head -n1; }
nv_hash()  { awk '/^[[:space:]]*hash algorithm:/ { found = 1 } found && $1 == "friendly:" { print $2; exit }' "$1"; }

# 잠금 상태 비트(readlocked, writelocked)만 다른 것은 같은 속성으로 본다.
nv_same_attrs() { [[ "$1" =~ ^0x[0-9A-Fa-f]+$ ]] && (( ($1 & ~0x10000800) == ($2 & ~0x10000800) )); }

nv_read() {   # IDX SIZE OUT
    tpm2_nvread "$1" -C o -s "$2" -o "$3" >/dev/null && [[ "$(stat -c%s "$3")" == "$2" ]]
}

# 정의 -> 쓰기 -> 읽어서 대조. 인자: IDX DATA ATTRS 정의권한 쓰기권한 [nvdefine 옵션...]
nv_put() {
    local idx="$1" data="$2" attrs="$3" owner="$4" writer="$5" size back="$TMPDIR/readback"
    shift 5
    size="$(stat -c%s "$data")" || return 1
    tpm2_nvdefine "$idx" -C "$owner" -s "$size" -a "$attrs" "$@" >/dev/null || return 1
    tpm2_nvwrite "$idx" -C "$writer" -i "$data" >/dev/null || return 1
    nv_read "$idx" "$size" "$back" && cmp -s "$data" "$back"
}

nv_drop_backup() { rm -f -- "$NV_BACKUP" "$NV_BACKUP.public"; NV_BACKUP=""; }

# <der>(크기 <size>)를 NV <idx> 에 트랜잭션으로 게시한다. 실패하면 die 로 끝난다.
inject_nv_cert() {
    local idx="$1" der="$2" size="$3" label="$4"
    local pub="$TMPDIR/$label.pub" old="$TMPDIR/$label.old" state=0 old_size attrs hash owner=o writer

    nv_probe "$idx" "$pub" || state=$?
    if (( state == 2 )); then
        die "$label: NV $idx 가 있는지 확인하지 못함 — 변경하지 않음"
    elif (( state == 1 )); then
        if nv_put "$idx" "$der" "$NV_ATTRS" o o; then
            log "$label: NV $idx 쓰기+검증 완료 (${size} bytes)"
            return 0
        fi
        tpm2_nvundefine "$idx" >/dev/null 2>&1 || true   # 정의 전에 실패했으면 지울 것이 없다
        state=0; nv_probe "$idx" "$pub" || state=$?
        (( state == 1 )) || die "$label: NV $idx 쓰기 실패, 새로 만든 인덱스를 지웠는지 확인하지 못함 — 수동 확인 필요"
        die "$label: NV $idx 쓰기 실패 — 새 인덱스를 지워 이전 상태(없음)로 되돌림"
    fi

    old_size="$(nv_size "$pub")" attrs="$(nv_attrs "$pub")" hash="$(nv_hash "$pub")"
    [[ "$old_size" =~ ^[1-9][0-9]*$ && "$attrs" =~ ^0x[0-9A-Fa-f]+$ && -n "$hash" ]] \
        || die "$label: NV $idx 의 크기나 속성을 읽지 못함 — 변경하지 않음"
    nv_read "$idx" "$old_size" "$old" || die "$label: NV $idx 의 기존 값을 읽지 못함 — 변경하지 않음"
    if cmp -s "$der" "$old"; then
        log "$label: NV $idx 이미 동일 인증서 — 변경 없음(idempotent)"
        return 0
    fi

    # 되돌리는 방법이 확실하지 않으면 시작하지 않는다.
    [[ -z "$(nv_policy "$pub")" ]] || die "$label: NV $idx 에 접근 정책이 있어 원래대로 복원할 수 없음 — 변경하지 않음"
    if   (( attrs & 0x2 )); then writer=o          # ownerwrite
    elif (( attrs & 0x1 )); then writer=p          # ppwrite
    elif (( attrs & 0x4 )); then writer="$idx"     # authwrite
    else die "$label: NV $idx 는 다시 쓸 권한이 없어 복원할 수 없음 — 변경하지 않음"; fi
    if (( attrs & 0x40000000 )); then owner=p; fi  # platformcreate

    NV_BACKUP="$(mktemp "${TPM_DIR:?}/ek-nv-backup-$idx-XXXXXX.der")" \
        || die "$label: 백업 파일을 만들 수 없음 ($TPM_DIR) — 변경하지 않음"
    if ! { cat -- "$old" >"$NV_BACKUP" && (umask 077 && cat -- "$pub" >"$NV_BACKUP.public") \
           && sync -- "$NV_BACKUP" "$NV_BACKUP.public" \
           && nv_read "$idx" "$old_size" "$old.again" && cmp -s "$NV_BACKUP" "$old.again"; }; then
        nv_drop_backup
        die "$label: NV $idx 백업을 만들거나 대조하지 못함 — 변경하지 않음"
    fi
    log "$label: NV $idx 기존값(${old_size} bytes) 백업: $NV_BACKUP"

    if ! tpm2_nvundefine "$idx" >/dev/null; then
        if nv_read "$idx" "$old_size" "$old.again" && cmp -s "$NV_BACKUP" "$old.again"; then
            nv_drop_backup
            die "$label: NV $idx 를 지울 수 없음 — 기존 인증서는 그대로임"
        fi
        die "$label: NV $idx 를 지우지 못했고 현재 값도 확인하지 못함 — 백업 보존: $NV_BACKUP"
    fi
    if nv_put "$idx" "$der" "$NV_ATTRS" o o; then
        nv_drop_backup
        log "$label: NV $idx 교체+검증 완료 (${size} bytes)"
        return 0
    fi

    tpm2_nvundefine "$idx" >/dev/null 2>&1 || true   # 정의 전에 실패했으면 지울 것이 없다
    # written, readlocked, writelocked 는 정의할 때 줄 수 없는 상태 비트다.
    if nv_put "$idx" "$NV_BACKUP" "$(printf '0x%X' $(( attrs & ~0x30000800 )))" "$owner" "$writer" -g "$hash" \
        && nv_probe "$idx" "$pub" && nv_same_attrs "$(nv_attrs "$pub")" "$attrs"; then
        nv_drop_backup
        die "$label: NV $idx 교체 실패 — 원래 인증서와 속성으로 복원함"
    fi
    die "$label: NV $idx 교체 실패, 복원도 확인하지 못함 — 백업 보존: $NV_BACKUP"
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
command -v tpm2_getcap      >/dev/null 2>&1 || die "tpm2-tools 미설치 (tpm2_getcap)"
command -v openssl          >/dev/null 2>&1 || die "openssl 미설치"

[[ -d "$TPM_DIR" ]] || die "TPM_DIR 없음: $TPM_DIR"
[[ -f "$TPM_EK_CERT_PATH" ]] || die "EK 인증서 파일 없음: $TPM_EK_CERT_PATH"

for leftover in "$TPM_DIR"/ek-nv-backup-*.der; do
    [[ ! -e "$leftover" ]] || log "이전 실행이 남긴 백업: $leftover"
done

TMPDIR="$(mktemp -d)"
child="" SOCK=""
cleanup() {
    if [[ -n "$child" ]]; then
        kill -- "$child" 2>/dev/null || true
        wait "$child" 2>/dev/null || true
        rm -f -- "$SOCK"
    fi
    rm -rf -- "$TMPDIR"
    [[ -z "$NV_BACKUP" ]] || log "NV 백업이 남아 있음: $NV_BACKUP"
}
trap cleanup EXIT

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
