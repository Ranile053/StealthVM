#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════
#  모듈 09: QEMU 소스 ACPI 하드닝 (고급)
#  AutoVirt ACPI 분석 기반 autovirt-base + v3-delta 번들 (R22 F1)
#   - fw_cfg PIO/DMA 서명 호스트 OEMID 런타임 주입
#   - FADT HV Vendor Identity 제거, Preferred_PM_Profile 호스트 매칭
#   - OEM ID/Table ID/Revision/Creator ID 호스트 FACP 이식
#   - _OSI/OSYS 윈도우 호환 블록, _CST C-state 방법 삽입
#   - MCHC/PDRC/pcihp 리얼하드웨어 PCI 디바이스 이름
#   - TPM2/BGRT/SRAT/SLIT/WAET/FPDT 표준 누락 테이블 보강
#   - fake_battery/spoofed_devices SSDT (EC0 스코프, _BIX, 물리 일관성)
#   - AML 바이트 랜덤화 (seeded) + iasl 배너 스트립
#  ⚠ OVMF 패치(03-ovmf-build.sh)와 별개로 QEMU 바이너리를 커스텀 빌드
#  ⚠ 호스트 OEMID가 바이너리에 각인 — 공유 금지 (ACPI-SECURITY-ADDENDUM.md 참조)
# ═══════════════════════════════════════════════════════════════
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$SCRIPT_DIR/lib/common.sh"
load_config "$SCRIPT_DIR/stealthvm.conf"

QEMU_VERSION="${QEMU_ACPI_VERSION:-11.0.3}"
BUILD_DIR="/opt/stealthvm/build/qemu-acpi"
QEMU_DIR="$BUILD_DIR/qemu-${QEMU_VERSION}"
OUTPUT_DIR="/opt/stealthvm/qemu-acpi"
PATCH_DIR="$SCRIPT_DIR/patches/qemu-acpi"
SCRIPT_ACPI_DIR="$SCRIPT_DIR/scripts/acpi"

# R23 F7: WAET policy artifact consumed by module 06 (sourced there to emit a
# per-domain <qemu:env>). Lives alongside the other /opt/stealthvm/*-env files.
STEALTHVM_PREFIX="${STEALTHVM_PREFIX:-/opt/stealthvm}"
WAET_ENV_FILE="${WAET_ENV_FILE:-$STEALTHVM_PREFIX/acpi-waet-env}"

# R23 F8: DMAR/IVRS emission policy + ICH9/PCH profile artifacts, consumed on
# the SAME path as WAET (module 06 sources these to emit per-domain <qemu:env>
# that the v19-dmar-mode / v20-ich9-profile patched QEMU reads via g_getenv).
IOMMU_ACPI_ENV_FILE="${IOMMU_ACPI_ENV_FILE:-$STEALTHVM_PREFIX/acpi-iommu-env}"
ICH9_PROFILE_ENV_FILE="${ICH9_PROFILE_ENV_FILE:-$STEALTHVM_PREFIX/ich9-profile-env}"

# R23 F8: the ICH9/PCH SMBus profiles v20-ich9-profile.patch ships a mapping
# for.  SINGLE SOURCE OF TRUTH shared by resolve_ich9_profile (validation +
# auto) and documented in stealthvm.conf.example / the v20 header table.  Each
# id is sourced from Linux v6.6 drivers/i2c/busses/i2c-i801.c (see the patch).
STEALTHVM_ICH9_PROFILES="cml-h tgl-lp tgl-h adl-s adl-p rpl-s mtl-p arl-hx"

# ───────────────────────────────────────────────────────────────
# R23 F7: resolve the operator WAET policy (native|omit|keep) into a concrete
# runtime mode and persist it for module 06 to wire into the domain XML.
#
# Policy source (first set wins): ACPI_WAET_MODE, then STEALTHVM_ACPI_WAET_MODE.
# Default = "keep" (upstream behaviour; the patched build is byte-identical to
# stock QEMU when the env is unset/keep).  The three-way "native" case is
# resolved HERE (not in C): we read the hardware-profile JSON and map the
# boolean hardware_profile.acpi.waet to keep/omit.  C never parses JSON; the
# v18 helper only ever sees the resolved keep/omit (plus a fail-safe for a
# residual bare "native").  "native" with no usable profile FAILS CLOSED
# rather than silently guessing (task R23 requirement).
#
# The resolved mode is written to WAET_ENV_FILE as:
#   STEALTHVM_ACPI_WAET_MODE=<keep|omit>     # consumed by patched QEMU via m06
#   STEALTHVM_ACPI_WAET_POLICY=<native|omit|keep>  # audit: operator's choice
#   STEALTHVM_ACPI_WAET_SOURCE=<default|policy|native-profile>  # provenance
# ───────────────────────────────────────────────────────────────
waet_pybin() {
    # Resolve a WORKING python interpreter.  Prefer python3, fall back to
    # python; verify it actually runs (some hosts ship a non-functional
    # python3 launcher stub).  Echo the binary or return non-zero.
    local p
    for p in python3 python; do
        command -v "$p" >/dev/null 2>&1 || continue
        "$p" -I -c 'import sys;sys.exit(0)' >/dev/null 2>&1 && { printf '%s' "$p"; return 0; }
    done
    return 1
}

acpi_profile_bool_lookup() {
    # Echo "true"/"false" for the DOTTED boolean path $2 inside the hardware-
    # profile JSON $1, or exit non-zero: 2 parse/unreadable, 3 no python,
    # 4 path absent, 5 present-but-not-boolean.  Uses -I (hardened: no cwd/site
    # imports) so a planted json.py next to the profile can't hijack
    # `import json`.  Generalised in R23 F8 from the R23 F7 WAET-only lookup so
    # WAET / DMAR / IVRS native resolution all share ONE JSON reader.
    local json_path="$1" dotted="$2" py
    py="$(waet_pybin)" || return 3
    "$py" -I - "$json_path" "$dotted" <<'PY'
import json, sys
try:
    with open(sys.argv[1], "r", encoding="utf-8") as fh:
        doc = json.load(fh)
except (OSError, ValueError):
    sys.exit(2)
node = doc
for key in sys.argv[2].split("."):
    if not isinstance(node, dict) or key not in node:
        sys.exit(4)          # field absent -> caller fails closed
    node = node[key]
if isinstance(node, bool):
    print("true" if node else "false")
    sys.exit(0)
sys.exit(5)                  # present but not a boolean
PY
}

# R23 F8: resolve an ACPI_*_MODE=native table into keep/omit from the hardware
# profile, fail-closed.  Sets ACPI_NATIVE_RESULT=keep|omit, or die()s.  MUST be
# called DIRECTLY (not inside $()) so a die() exits the whole run -- the python
# lookup is the only thing captured in $() (it never die()s, only returns rc).
# Candidate dotted paths are tried in order; the FIRST one present decides.
# All candidates absent -> fail-closed (never silently guess).  The canonical
# scripts/hardware_profile.py manifest emits acpi.present.<TABLE> (and
# acpi.iommu_table_present); the legacy hand-authored hardware_profile.acpi.*
# mini-schema documented pre-R23-F8 is kept as a fallback candidate.
ACPI_NATIVE_RESULT=""
acpi_native_decide() {
    local label="$1" knob="$2" prof="$3"; shift 3
    local cand rc val found=""
    for cand in "$@"; do
        rc=0
        val="$(acpi_profile_bool_lookup "$prof" "$cand")" || rc=$?
        case "$rc" in
            0) found="$val"; break ;;             # present boolean -> decide
            4) continue ;;                        # absent -> try next candidate
            3) die "${knob}=native: python3 없음 — JSON 프로파일을 해석할 수 없음(fail-closed). python3 설치 또는 keep|omit 로 명시." ;;
            2) die "${knob}=native: 프로파일 JSON 파싱 실패: $prof (fail-closed)" ;;
            5) die "${knob}=native: ${label} 프로파일 필드 '${cand}' 가 boolean 이 아님: $prof (fail-closed)" ;;
            *) die "${knob}=native: ${label} 프로파일 조회 실패(rc=$rc): $prof (fail-closed)" ;;
        esac
    done
    [[ -n "$found" ]] \
        || die "${knob}=native: 프로파일에 ${label} 존재 여부 필드가 없음(시도: $*): $prof — 조용히 추정하지 않고 중단(fail-closed)."
    if [[ "$found" == "true" ]]; then ACPI_NATIVE_RESULT="keep"; else ACPI_NATIVE_RESULT="omit"; fi
}

resolve_waet_policy() {
    log_step "WAET 정책 해석 (native|omit|keep) 및 영속화"
    local policy="${ACPI_WAET_MODE:-${STEALTHVM_ACPI_WAET_MODE:-keep}}"
    policy="$(printf '%s' "$policy" | tr '[:upper:]' '[:lower:]')"
    local resolved="" source="policy"

    case "$policy" in
        keep)
            resolved="keep"; source="default"
            log_info "WAET=keep — 업스트림 동작 유지 (WAET 방출, Flags=0x2)"
            ;;
        omit)
            resolved="omit"
            log_info "WAET=omit — 패치된 QEMU 가 WAET 테이블/슬롯/RSDT 참조를 방출하지 않음"
            ;;
        native)
            # Consume the optional hardware-profile JSON; fail closed otherwise.
            local prof="${STEALTHVM_HW_PROFILE_JSON:-}"
            if [[ -z "$prof" ]]; then
                die "ACPI_WAET_MODE=native 인데 STEALTHVM_HW_PROFILE_JSON(하드웨어 프로파일 JSON 경로)가 설정되지 않음 — 조용히 추정하지 않고 중단(fail-closed). native 프로파일을 제공하거나 ACPI_WAET_MODE=keep|omit 로 명시하십시오."
            fi
            [[ -r "$prof" ]] || die "ACPI_WAET_MODE=native: 하드웨어 프로파일을 읽을 수 없음: $prof (fail-closed)"
            # R23 F8 FIX: the canonical scripts/hardware_profile.py manifest
            # records WAET presence at acpi.present.WAET -- NOT the legacy
            # hand-authored hardware_profile.acpi.waet the R23 F7 resolver read,
            # which no in-repo producer emits (so native ALWAYS fail-closed
            # against a real manifest).  Try the canonical path first, then the
            # legacy mini-schema as a fallback; all-absent / non-boolean =
            # fail-closed (acpi_native_decide die()s in THIS scope).
            acpi_native_decide WAET ACPI_WAET_MODE "$prof" \
                acpi.present.WAET hardware_profile.acpi.waet
            resolved="$ACPI_NATIVE_RESULT"
            source="native-profile"
            if [[ "$resolved" == "keep" ]]; then
                log_info "WAET=native — 프로파일상 WAET present=true → keep (모델링 머신이 WAET 보유)"
            else
                log_info "WAET=native — 프로파일상 WAET present=false → omit (모델링 머신에 WAET 없음)"
            fi
            ;;
        *)
            die "지원하지 않는 ACPI_WAET_MODE='$policy' — native|omit|keep 중 하나여야 함(fail-closed)."
            ;;
    esac

    # omit is only honored by the custom-patched QEMU (v18). Warn loudly if the
    # operator asked to drop WAET but is NOT building the patched binary — the
    # stock system QEMU ignores the env var and still emits WAET. No fake pass.
    if [[ "$resolved" == "omit" ]]; then
        log_warn "⚠ WAET omit 는 실제 Windows 부팅/부하 테스트로 검증해야 함: WAET 의 'ACPI PM timer good' 플래그 제거 시"
        log_warn "   Windows 가 PM 타이머를 재교정/재확인할 수 있음(타이밍 경로 변경). 이 환경엔 빌드된 QEMU/Windows 부팅이 없어 정적 검증만 수행됨."
        if [[ "${QEMU_ACPI_BUILD:-false}" != "true" ]]; then
            log_warn "⚠ QEMU_ACPI_BUILD!=true — 시스템 QEMU 는 v18 패치가 없어 이 env 를 무시하고 WAET 를 계속 방출함."
            log_warn "   omit 를 실제로 적용하려면 QEMU_ACPI_BUILD=true 로 패치된 QEMU 를 빌드하십시오."
        fi
    fi

    # Persist for module 06 (0600; same treatment as the other *-env files).
    local tmp
    install -d -m 0755 "$STEALTHVM_PREFIX" 2>/dev/null || sudo mkdir -p "$STEALTHVM_PREFIX"
    tmp="$(mktemp "${WAET_ENV_FILE}.XXXXXX")" || die "WAET env 임시파일 생성 실패"
    {
        printf '# Generated by modules/09-qemu-acpi-hardening.sh @ %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf 'STEALTHVM_ACPI_WAET_MODE=%s\n'   "$resolved"
        printf 'STEALTHVM_ACPI_WAET_POLICY=%s\n' "$policy"
        printf 'STEALTHVM_ACPI_WAET_SOURCE=%s\n' "$source"
        printf 'STEALTHVM_ENV_VM=%q\n' "${VM_NAME:-}"
    } > "$tmp"
    if ! install -m 0600 "$tmp" "$WAET_ENV_FILE" 2>/dev/null; then
        sudo install -m 0600 "$tmp" "$WAET_ENV_FILE" || die "WAET env 설치 실패: $WAET_ENV_FILE"
    fi
    rm -f "$tmp"
    log_ok "WAET env 기록: $WAET_ENV_FILE (mode=$resolved policy=$policy source=$source)"
}

# ───────────────────────────────────────────────────────────────
# R23 F8: generic keep|omit|native resolver for ONE ACPI-table emission knob,
# mirroring resolve_waet_policy (WAET keeps its bespoke function because it
# carries the PM-timer-specific warnings + its own *-env schema).  Sets the
# globals ACPI_TABLE_RESOLVED (keep|omit -- what the patched QEMU consumes),
# ACPI_TABLE_POLICY (operator's raw lowercased choice) and ACPI_TABLE_SOURCE
# (default|policy|native-profile).  MUST be called directly (not in $()): the
# native branch die()s on an unusable profile and that has to abort the run.
#   $1 label (DMAR/IVRS, for logs)   $2 primary knob name (for messages)
#   $3 primary knob value            $4 fallback knob value
#   $5.. native candidate dotted JSON paths (first present wins)
# ───────────────────────────────────────────────────────────────
ACPI_TABLE_RESOLVED=""
ACPI_TABLE_POLICY=""
ACPI_TABLE_SOURCE=""
resolve_acpi_table_mode() {
    local label="$1" primary_knob="$2" primary_val="$3" fallback_val="$4"; shift 4
    local policy="${primary_val:-${fallback_val:-keep}}"
    policy="$(printf '%s' "$policy" | tr '[:upper:]' '[:lower:]')"
    local resolved="" source="policy"
    case "$policy" in
        keep)
            resolved="keep"; source="default"
            log_info "${label}=keep — 업스트림 동작 유지 (${label} 테이블 방출)"
            ;;
        omit)
            resolved="omit"
            log_info "${label}=omit — 패치된 QEMU 가 ${label} 테이블/슬롯/RSDT 참조를 방출하지 않음"
            ;;
        native)
            local prof="${STEALTHVM_HW_PROFILE_JSON:-}"
            [[ -n "$prof" ]] || die "${primary_knob}=native 인데 STEALTHVM_HW_PROFILE_JSON(하드웨어 프로파일 JSON 경로)가 설정되지 않음 — 조용히 추정하지 않고 중단(fail-closed). native 프로파일을 제공하거나 ${primary_knob}=keep|omit 로 명시하십시오."
            [[ -r "$prof" ]] || die "${primary_knob}=native: 하드웨어 프로파일을 읽을 수 없음: $prof (fail-closed)"
            # Canonical scripts/hardware_profile.py manifest emits
            # acpi.present.<TABLE>; acpi.iommu_table_present is the rolled-up
            # fallback; the legacy hardware_profile.acpi.* mini-schema is last.
            acpi_native_decide "$label" "$primary_knob" "$prof" "$@"
            resolved="$ACPI_NATIVE_RESULT"
            source="native-profile"
            if [[ "$resolved" == "keep" ]]; then
                log_info "${label}=native — 프로파일상 ${label} present=true → keep (모델링 머신이 ${label} 보유)"
            else
                log_info "${label}=native — 프로파일상 ${label} present=false → omit (모델링 머신에 ${label} 없음)"
            fi
            ;;
        *)
            die "지원하지 않는 ${primary_knob}='$policy' — native|omit|keep 중 하나여야 함(fail-closed)."
            ;;
    esac
    ACPI_TABLE_RESOLVED="$resolved"
    ACPI_TABLE_POLICY="$policy"
    ACPI_TABLE_SOURCE="$source"
}

# ───────────────────────────────────────────────────────────────
# R23 F8: resolve + persist the DMAR (Intel VT-d) and IVRS (AMD-Vi) IOMMU ACPI
# emission policy for the v19-dmar-mode patched QEMU.  Both default to keep
# (upstream behaviour; env unset => byte-identical output).  The resolved
# keep/omit for each is written to IOMMU_ACPI_ENV_FILE; module 06 sources it
# and injects a per-domain <qemu:env> that the v19 static helper reads.
# ───────────────────────────────────────────────────────────────
resolve_iommu_acpi_policy() {
    log_step "DMAR/IVRS IOMMU ACPI 방출 정책 해석 (native|omit|keep) 및 영속화"

    # Intel VT-d DMAR.  acpi.present.DMAR first, then the rolled-up
    # acpi.iommu_table_present, then the legacy hand-authored mini-schema.
    resolve_acpi_table_mode DMAR ACPI_DMAR_MODE \
        "${ACPI_DMAR_MODE:-}" "${STEALTHVM_ACPI_DMAR_MODE:-}" \
        acpi.present.DMAR acpi.iommu_table_present hardware_profile.acpi.dmar
    local dmar_mode="$ACPI_TABLE_RESOLVED" dmar_policy="$ACPI_TABLE_POLICY" dmar_source="$ACPI_TABLE_SOURCE"

    # AMD-Vi IVRS.  Same treatment; acpi.present.IVRS first.
    resolve_acpi_table_mode IVRS ACPI_IVRS_MODE \
        "${ACPI_IVRS_MODE:-}" "${STEALTHVM_ACPI_IVRS_MODE:-}" \
        acpi.present.IVRS acpi.iommu_table_present hardware_profile.acpi.ivrs
    local ivrs_mode="$ACPI_TABLE_RESOLVED" ivrs_policy="$ACPI_TABLE_POLICY" ivrs_source="$ACPI_TABLE_SOURCE"

    # omit/native only take effect in the v19-patched QEMU. Warn loudly if the
    # operator asked to drop a table but is NOT building the patched binary.
    if [[ "$dmar_mode" == "omit" || "$ivrs_mode" == "omit" ]]; then
        log_warn "⚠ DMAR/IVRS omit 는 실제 게스트 부팅으로 검증해야 함: IOMMU ACPI 테이블 제거는 VT-d/AMD-Vi 를 쓰는 게스트 드라이버 초기화 경로에 영향을 줌."
        log_warn "   이 환경엔 빌드된 QEMU/게스트 부팅이 없어 정적 검증만 수행됨."
        if [[ "${QEMU_ACPI_BUILD:-false}" != "true" ]]; then
            log_warn "⚠ QEMU_ACPI_BUILD!=true — 시스템 QEMU 는 v19 패치가 없어 이 env 를 무시하고 DMAR/IVRS 를 계속 방출함."
        fi
    fi

    # Persist for module 06 (0600; same treatment as the other *-env files).
    local tmp
    install -d -m 0755 "$STEALTHVM_PREFIX" 2>/dev/null || sudo mkdir -p "$STEALTHVM_PREFIX"
    tmp="$(mktemp "${IOMMU_ACPI_ENV_FILE}.XXXXXX")" || die "IOMMU ACPI env 임시파일 생성 실패"
    {
        printf '# Generated by modules/09-qemu-acpi-hardening.sh @ %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf 'STEALTHVM_ACPI_DMAR_MODE=%s\n'   "$dmar_mode"
        printf 'STEALTHVM_ACPI_DMAR_POLICY=%s\n' "$dmar_policy"
        printf 'STEALTHVM_ACPI_DMAR_SOURCE=%s\n' "$dmar_source"
        printf 'STEALTHVM_ACPI_IVRS_MODE=%s\n'   "$ivrs_mode"
        printf 'STEALTHVM_ACPI_IVRS_POLICY=%s\n' "$ivrs_policy"
        printf 'STEALTHVM_ACPI_IVRS_SOURCE=%s\n' "$ivrs_source"
    } > "$tmp"
    if ! install -m 0600 "$tmp" "$IOMMU_ACPI_ENV_FILE" 2>/dev/null; then
        sudo install -m 0600 "$tmp" "$IOMMU_ACPI_ENV_FILE" || die "IOMMU ACPI env 설치 실패: $IOMMU_ACPI_ENV_FILE"
    fi
    rm -f "$tmp"
    log_ok "IOMMU ACPI env 기록: $IOMMU_ACPI_ENV_FILE (DMAR=$dmar_mode/$dmar_policy IVRS=$ivrs_mode/$ivrs_policy)"
}

# Pure-bash membership test against the STEALTHVM_ICH9_PROFILES word list (avoids
# a grep subshell + any regex-metachar surprise in a profile token like adl-p).
ich9_profile_known() {
    local needle="$1" p
    for p in $STEALTHVM_ICH9_PROFILES; do
        [[ "$p" == "$needle" ]] && return 0
    done
    return 1
}

# ───────────────────────────────────────────────────────────────
# R23 F8: resolve + persist the ICH9/PCH SMBus profile for the v20-ich9-profile
# patched QEMU.  Knob STEALTHVM_ICH9_PROFILE (ICH9_PROFILE alias):
#   off       -> stock q35 ICH9 device-ids (default; byte-identical)
#   auto      -> adopt the declared STEALTHVM_PROFILE IFF CPUID_VENDOR is
#                GenuineIntel; AMD/other vendor -> off (the v20 q35 table is
#                Intel-PCH-only; AMD FCH is a separate chipset, not mapped onto
#                q35's ICH9 by design).
#   <profile> -> one of STEALTHVM_ICH9_PROFILES, passed through verbatim.
# Unknown profile / auto-with-unmapped-STEALTHVM_PROFILE = fail-closed.  The
# resolved token is written to ICH9_PROFILE_ENV_FILE; module 06 injects it and
# the v20 header maps role+profile -> device-id (unset/off/unknown -> stock).
# ───────────────────────────────────────────────────────────────
resolve_ich9_profile() {
    log_step "ICH9/PCH 프로파일 해석 (auto|off|<profile>) 및 영속화"
    local raw="${STEALTHVM_ICH9_PROFILE:-${ICH9_PROFILE:-off}}"
    raw="$(printf '%s' "$raw" | tr '[:upper:]' '[:lower:]')"
    local resolved="" source="policy"

    case "$raw" in
        off|"")
            resolved="off"; source="default"
            log_info "ICH9_PROFILE=off — stock QEMU ICH9 디바이스 ID 유지 (업스트림 동일)"
            ;;
        auto)
            source="auto"
            local vendor="${CPUID_VENDOR:-}" declared="${STEALTHVM_PROFILE:-}"
            declared="$(printf '%s' "$declared" | tr '[:upper:]' '[:lower:]')"
            if [[ "$vendor" != "GenuineIntel" ]]; then
                resolved="off"
                log_info "ICH9_PROFILE=auto — CPUID_VENDOR='$vendor' 가 GenuineIntel 이 아님 → off (q35 ICH9 테이블은 Intel PCH 전용; AMD FCH 는 매핑하지 않음)"
            elif [[ -z "$declared" ]]; then
                die "ICH9_PROFILE=auto 인데 STEALTHVM_PROFILE 가 비어 있음 — 유도할 프로파일이 없음(fail-closed). STEALTHVM_ICH9_PROFILE 를 명시하거나 off 로 두십시오."
            elif ich9_profile_known "$declared"; then
                resolved="$declared"
                log_info "ICH9_PROFILE=auto — 선언된 STEALTHVM_PROFILE='$declared' 를 ICH9 프로파일로 채택"
            else
                die "ICH9_PROFILE=auto 인데 STEALTHVM_PROFILE='$declared' 가 v20 ICH9 매핑에 없음(지원: $STEALTHVM_ICH9_PROFILES) — 조용히 추정하지 않고 중단(fail-closed). STEALTHVM_ICH9_PROFILE 를 명시하거나 off 로 두십시오."
            fi
            ;;
        *)
            if ich9_profile_known "$raw"; then
                resolved="$raw"
                log_info "ICH9_PROFILE=$raw — v20 매핑의 명시 프로파일 사용"
            else
                die "지원하지 않는 STEALTHVM_ICH9_PROFILE='$raw' — off|auto|{$STEALTHVM_ICH9_PROFILES} 중 하나여야 함(fail-closed)."
            fi
            ;;
    esac

    if [[ "$resolved" != "off" && "${QEMU_ACPI_BUILD:-false}" != "true" ]]; then
        log_warn "⚠ ICH9_PROFILE=$resolved 는 v20 패치된 QEMU 에서만 적용됨 — QEMU_ACPI_BUILD!=true 이면 stock ICH9 ID 가 그대로 노출됨."
    fi

    # Persist for module 06 (0600; same treatment as the other *-env files).
    local tmp
    install -d -m 0755 "$STEALTHVM_PREFIX" 2>/dev/null || sudo mkdir -p "$STEALTHVM_PREFIX"
    tmp="$(mktemp "${ICH9_PROFILE_ENV_FILE}.XXXXXX")" || die "ICH9 프로파일 env 임시파일 생성 실패"
    {
        printf '# Generated by modules/09-qemu-acpi-hardening.sh @ %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf 'STEALTHVM_ICH9_PROFILE=%s\n'        "$resolved"
        printf 'STEALTHVM_ICH9_PROFILE_SOURCE=%s\n' "$source"
    } > "$tmp"
    if ! install -m 0600 "$tmp" "$ICH9_PROFILE_ENV_FILE" 2>/dev/null; then
        sudo install -m 0600 "$tmp" "$ICH9_PROFILE_ENV_FILE" || die "ICH9 프로파일 env 설치 실패: $ICH9_PROFILE_ENV_FILE"
    fi
    rm -f "$tmp"
    log_ok "ICH9 프로파일 env 기록: $ICH9_PROFILE_ENV_FILE (profile=$resolved source=$source)"
}

install_build_deps() {
    detect_distro
    log_step "QEMU 빌드 의존성 설치"

    case "$DISTRO" in
        arch)
            # iasl 은 extra/acpica 에 있고, vim-common 은 Arch 에 없다 (Debian/Fedora 이름).
            # xxd 는 gvim·tinyxxd·vim 이 제공하는 가상 이름이라 --noconfirm 이 첫 제공자(gvim)를 고른다.
            # 이미 있으면 그대로 쓰고, 없을 때만 독립 패키지 tinyxxd 를 넣는다 (vim 이 있으면 tinyxxd 와 충돌).
            local -a pkgs=(base-devel ninja meson python acpica glib2 pixman zlib bzip2 libaio libcap-ng)
            command -v xxd >/dev/null 2>&1 || pkgs+=(tinyxxd)
            stealthvm_pkg_install "QEMU 빌드 의존성" "${pkgs[@]}"
            ;;
        debian)
            stealthvm_pkg_install "QEMU 빌드 의존성" build-essential ninja-build meson python3 iasl \
                         libglib2.0-dev libpixman-1-dev zlib1g-dev \
                         libbz2-dev libaio-dev libcap-ng-dev xxd
            ;;
        fedora)
            stealthvm_pkg_install "QEMU 빌드 의존성" gcc gcc-c++ make ninja-build meson python3 iasl \
                         glib2-devel pixman-devel zlib-devel bzip2-devel \
                         libaio-devel libcap-ng-devel xxd
            ;;
    esac
}

fetch_qemu_source() {
    log_step "QEMU ${QEMU_VERSION} 소스 받기"
    sudo mkdir -p "$BUILD_DIR"
    sudo chown "$(id -u):$(id -g)" "$BUILD_DIR"
    # One run at a time, because each may replace the tree. The lock is held until this
    # run and all that it started have ended.
    exec 9<"$BUILD_DIR"
    flock -n 9 || die "다른 모듈 09 실행(또는 그 실행이 남긴 프로세스)이 아직 끝나지 않음: $BUILD_DIR"

    # A patched tree is used again only if it holds the patches of this run and the files
    # they change are as the last run left them. The record is a regular file (SV-061).
    if [[ -e "$QEMU_DIR/.autovirt-applied" \
          && "$(<"$QEMU_DIR/.autovirt-applied")" == "$(qemu_tree_record "$QEMU_DIR")" ]]; then
        log_info "기존 소스 재사용: $QEMU_DIR"
        return 0
    fi
    # With STEALTHVM_QEMU_SRC the series and the record go into that tree, not into this one.
    [[ -z "${STEALTHVM_QEMU_SRC:-}" || ! -d "$QEMU_DIR" ]] || return 0

    local tarball="qemu-${QEMU_VERSION}.tar.xz"
    local url="https://download.qemu.org/${tarball}"
    cd "$BUILD_DIR"

    if [[ ! -f "$tarball" ]]; then
        log_info "다운로드: $url"
        wget -q "$url" -O "$tarball" || die "QEMU ${QEMU_VERSION} 다운로드 실패"
    fi

    # SV-062: verify the downloaded archive against a pinned SHA-256 BEFORE
    # unpacking. fail-closed on mismatch (no bypass); when no pin is available
    # the operator must pin it (patches/pinned-sources.sha256 or
    # STEALTHVM_QEMU_SHA256) or set STEALTHVM_ALLOW_UNVERIFIED_SRC=1. This runs
    # on a freshly-downloaded OR pre-existing tarball, so a tampered cached
    # tarball is caught on re-run too.
    local qemu_pin
    qemu_pin=$(resolve_pinned_sha256 "$tarball" STEALTHVM_QEMU_SHA256)
    verify_source_sha256 "$BUILD_DIR/$tarball" "$qemu_pin" "$tarball"

    # What is in any other tree is unknown: another series, an interrupted run, sources
    # unpacked over it. patch(1) cannot tell (see apply_stealthvm_acpi), so it is moved
    # aside, never patched further and never deleted. That is done last: until the new
    # tree is complete (full disk, Ctrl-C), the old one stays in place.
    local new="$QEMU_DIR.new" old="$QEMU_DIR.old-$(date +%Y%m%d-%H%M%S)"
    rm -rf -- "$new"
    mkdir -- "$new"
    tar xf "$tarball" -C "$new" --strip-components=1 \
        || { rm -rf -- "$new"; die "압축 해제 실패"; }
    if [[ -e "$QEMU_DIR" || -L "$QEMU_DIR" ]]; then
        # The AML seed outlives the tree. The stamp next to it must not: it vouches for
        # edits that spoof_acpi made to the old sources.
        if [[ -f "$QEMU_DIR/.spoof_acpi.state/aml_seed" ]]; then
            mkdir "$new/.spoof_acpi.state"
            cp "$QEMU_DIR/.spoof_acpi.state/aml_seed" "$new/.spoof_acpi.state/"
        fi
        # Before the two moves, not between them: a run whose output is gone stops here.
        log_warn "기존 소스가 이번 패치 시리즈와 일치하지 않아 새로 푼 소스로 바꿉니다. 이전 소스: $old (필요 없으면 삭제)"
        mv -T -- "$QEMU_DIR" "$old"
    fi
    mv -T -- "$new" "$QEMU_DIR"

    log_ok "QEMU 소스 준비: $QEMU_DIR"
}

apply_autovirt_base() {
    # AutoVirt의 Intel-v11.0.3.patch는 third-party 라이선스가 걸려 StealthVM에
    # 직접 포함하지 않는다. 사용자가 ACPI_AUTOVIRT_BASE_PATCH 를 통해 경로를
    # 지정했거나, 저장소에 patches/qemu-acpi/autovirt-base.patch 가 있을 때만
    # 적용한다. R22 F1 이후: v3-delta 이하 모든 v*-patch 는 이 베이스 위에 쌓인다
    # (v2-cumulative.patch 는 R22 F1 에서 autovirt-base 와 완전 중복되어 제거됨).
    #
    # R18 F3: wire ACPI_AUTOVIRT_BASE_PATCH env-var into module 09
    # (see patches/qemu-acpi/README.md, "AutoVirt base"). The env-var path uses
    # `patch -F3` + soft-warn (so a fuzzy re-anchor does NOT abort the whole
    # install); the repo-local fallback keeps the strict `die` contract.
    #
    # R21 F3 (finalized now that R21 F1 ships patches/qemu-acpi/autovirt-base.patch):
    # the two resolution paths differ ON PURPOSE —
    #   - env-var  (operator BYO AutoVirt diff): soft-warn `patch -F3`. The
    #     operator owns an arbitrary patch that may not line up with pinned
    #     11.0.3, so a fuzzy re-anchor must NOT abort the whole install.
    #   - repo-local (our SHIPPED, verified artifact): `die` on hard failure.
    #     It is pinned to 11.0.3 and verified to apply — `git apply` first
    #     (exact), else a fuzzy `patch --forward` re-anchor, since the shipped
    #     diff carries small context offsets vs pristine that git apply rejects.
    #     A genuine reject (even fuzzy) is a real error — failing fast here beats
    #     a downstream pile of confusing v2..v17 rejects in
    #     apply_stealthvm_acpi() (which hard-dies anyway).
    log_step "AutoVirt 베이스 패치 (선택)"
    cd "$QEMU_DIR"

    # Idempotency grep-guard: on install.sh re-run the sentinel skips re-patch
    # (patch(1) without --forward would otherwise prompt "Assume -R?" and fail).
    # Both resolution paths below (env-var and repo-local) touch this sentinel
    # on success, so a second module-09 run short-circuits here for either one.
    local sentinel="$QEMU_DIR/.autovirt-base-applied"
    if [[ -f "$sentinel" ]]; then
        log_info "AutoVirt base patch 이미 적용됨 (sentinel: $sentinel) — skip"
        return 0
    fi

    # R18 F3 env-var wiring — takes precedence over the repo-local fallback.
    if [[ -n "${ACPI_AUTOVIRT_BASE_PATCH:-}" && -r "${ACPI_AUTOVIRT_BASE_PATCH}" ]]; then
        log_info "Applying AutoVirt base patch: ${ACPI_AUTOVIRT_BASE_PATCH}"
        patch -p1 -d "${QEMU_DIR}" -F3 < "${ACPI_AUTOVIRT_BASE_PATCH}" || log_warn "AutoVirt base patch had fuzz/rejects"
        touch "$sentinel"
    elif [[ -n "${ACPI_AUTOVIRT_BASE_PATCH:-}" ]]; then
        log_warn "ACPI_AUTOVIRT_BASE_PATCH set but unreadable: ${ACPI_AUTOVIRT_BASE_PATCH}"
    elif [[ -f "$PATCH_DIR/autovirt-base.patch" ]]; then
        # Repo-local fallback — SHIPPED, verified artifact (R21 F1), pinned to
        # QEMU 11.0.3. Tries `git apply` first (exact); the shipped base normally
        # lands via the `patch --forward` fallback (small context offsets vs
        # pristine), and dies only if even the fuzzy apply rejects (R21 F3
        # decision; rationale in the header comment above). Preserves the pre-R18
        # `die`-on-hard-failure contract.
        log_info "베이스 패치 적용: $PATCH_DIR/autovirt-base.patch"
        git apply --check "$PATCH_DIR/autovirt-base.patch" 2>/dev/null && git apply "$PATCH_DIR/autovirt-base.patch" || \
            patch -p1 --forward < "$PATCH_DIR/autovirt-base.patch" || \
            die "AutoVirt 베이스 패치 실패"
        log_ok "AutoVirt 베이스 적용 완료"
        touch "$sentinel"
    else
        log_warn "AutoVirt 베이스 패치 없음 — v2 패치가 베이스 심볼을 못 찾으면 실패할 수 있음"
        log_warn "  (ACPI_AUTOVIRT_BASE_PATCH=<경로> 로 지정하거나 patches/qemu-acpi/autovirt-base.patch 배치)"
    fi
}

# The patches of this run in the order they are applied; the SHA-256 of these, the base
# and spoof_acpi.sh, which edits the same files; the files that the patches change.
# Set by select_qemu_patches without a tree.
QEMU_PATCHES=()
QEMU_SERIES=""
QEMU_FILES=()

# What .autovirt-applied holds for a finished tree: the series, and the state in which
# patches and spoof_acpi left each file of it. An operator's base may name files that
# this QEMU does not have; they are left out.
qemu_tree_record() (   # TREE
    printf '%s\n' "$QEMU_SERIES"
    cd "$1" && for f in "${QEMU_FILES[@]}"; do [[ ! -f "$f" ]] || sha256sum -- "$f"; done
)

select_qemu_patches() {
    # R13 B6 fix: sentinel-driven loop over every shipped QEMU patch
    # across patches/qemu-acpi/ + qemu-smbios/ + qemu-amd-pci/ + qemu-memory/.
    # Pre-R13 this function only applied v2-cumulative + v3-delta, orphaning
    # v4..v17 (14 ACPI patches), the AMD SMBIOS (v1-amd-genoa), the AMD-PCI
    # pair (v1-amd-root-complex, v2-amd-psp), and both qemu-memory patches.
    # The sentinels emitted by m18/m22/m31/m33/m35/m36 now gate per-patch
    # application so unrelated patches are skipped (not failed) when their
    # orchestrator module hasn't been run yet.
    #
    # R22 F1: v2-cumulative.patch was removed from patches/qemu-acpi/.  Its
    # payload (fw_cfg_set_pio_signature hook, FADT/DSDT/SMBIOS OEMID plumbing,
    # PDRC rename, _OSI/OSYS block, get_mimic_pci_name helper) is now carried
    # wholesale by patches/qemu-acpi/autovirt-base.patch (shipped R21 F1 and
    # applied by apply_autovirt_base() before the series). v3-delta is the
    # first qemu-acpi patch to land on top of the base.
    log_step "StealthVM QEMU 패치 선택 (sentinel-driven loop: qemu-acpi / smbios / amd-pci / memory)"

    # Sentinel/env file prefix (m18/m22/m31/m35/m36 all write under this).
    local prefix="${STEALTHVM_PREFIX:-/opt/stealthvm}"

    # Per-patch gate map: basename -> sentinel path ("-" = always apply).
    # Sources of truth:
    #   iommu-env               : modules/18-iommu-acpi.sh:302 (write_env_file)
    #   .pcihp-cleanup-apply    : modules/22-pcihp-hardening.sh:128 (pcihp_delegate_qemu)
    #   acpi-deep-env           : modules/31-acpi-deep-tables.sh:40 (acpi_write_env)
    #   profile-env             : modules/33-amd-smbios.sh (profile-env SMBIOS extension)
    #   .amd-acpi-apply         : modules/35-amd-acpi-deep.sh:232 (ad_sentinel)
    #   .amd-platform-apply     : modules/36-amd-platform.sh:193 (ap_sentinel)
    declare -A gate_for=(
        # AR-61: autovirt-base.patch is applied by apply_autovirt_base() BEFORE
        # the series. It is in the qemu-acpi/ glob, so it must be mapped -- but to
        # the sentinel "@base", which tells the loop to SKIP it (re-applying the
        # base here would double-apply / reject). Previously it fell through to
        # the warn-and-try "unknown patch" path.
        ["autovirt-base.patch"]="@base"
        # qemu-acpi: v3-delta sits on top of the shipped autovirt-base.patch
        # (R22 F1: v2-cumulative.patch was removed from the tree -- every
        # hunk it carried is now a strict subset of autovirt-base.patch
        # (shipped R21 F1), and keeping it caused duplicate
        # fw_cfg_set_pio_signature declarations plus a PDRC/DRAC ACPI
        # device-name collision on top of the base).  See
        # patches/qemu-acpi/autovirt-requirements.md for the per-symbol
        # list of what the shipped base now provides.
        ["v3-delta.patch"]="-"
        # R23 F7: v18 makes the pristine WAET emission conditional on the
        # STEALTHVM_ACPI_WAET_MODE process-env var (resolve_waet_policy below
        # populates it; module 06 wires it per-domain via <qemu:env>).  Gate
        # "-" (always apply): with the env unset the acpi_build() output is
        # byte-identical to upstream, so landing it unconditionally preserves
        # the default behaviour while making "omit"/"native" selectable.  It
        # is self-contained (own static helper in acpi-build.c, no dependency
        # on the v12a stealthvm.c TU), so it needs no orchestrator sentinel.
        ["v18-waet-mode.patch"]="-"
        # R23 F8: v19 makes DMAR (Intel VT-d) and IVRS (AMD-Vi) IOMMU ACPI
        # emission conditional on STEALTHVM_ACPI_DMAR_MODE / STEALTHVM_ACPI_IVRS_MODE
        # (resolve_iommu_acpi_policy below populates them; module 06 wires them
        # per-domain via <qemu:env>).  Same rationale as v18: gate "-" (always
        # apply) because with both env vars unset the acpi_build() output is
        # byte-identical to upstream (the self-contained static helper only
        # suppresses a table when its mode env == "omit").  No orchestrator
        # sentinel -- it owns its helper in acpi-build.c and touches no other TU.
        ["v19-dmar-mode.patch"]="-"
        # R23 F8: v20 remaps the q35 ICH9/PCH SMBus PCI device-id to a declared
        # Intel PCH generation via STEALTHVM_ICH9_PROFILE (resolve_ich9_profile
        # below; module 06 wires it per-domain).  Gate "-": the shipped header
        # returns the stock device-id when the env is unset/off/unknown, so an
        # unconditional landing is byte-identical to upstream by default.  It
        # adds a new header (include/hw/stealthvm-ich9-profile.h) and only widens
        # three class_init device_id literals, so no orchestrator sentinel.
        ["v20-ich9-profile.patch"]="-"
        # R25: v21 remaps the remaining QEMU-only PCI identities (qemu-xhci,
        # pcie-root-port) to the host's Intel/Lenovo profile and suppresses
        # the fw_cfg ACPI device QEMU0002.  Gate "-": env unset/off keeps
        # stock QEMU; module 06 injects STEALTHVM_ICH9_PROFILE=arl-hx.
        ["v21-pci-id-profile.patch"]="-"
        # R25: v22 injects the host APIC-ID map and per-P/E CPUID 0x1A/0x1F
        # values for the 24c/24t Arrow Lake-HX hybrid profile.  Gate "-":
        # only active when STEALTHVM_HYBRID_PROFILE=arl-hx is in qemu:env.
        ["v22-hybrid-profile.patch"]="-"
        # v4/v5 need m18 iommu-env (vendor-aware DMAR flags + DSDT IOMMU HID)
        ["v4-iommu.patch"]="$prefix/iommu-env"
        ["v5-dsdt-iommu.patch"]="$prefix/iommu-env"
        # v6 needs m22 pcihp cleanup sentinel
        ["v6-pcihp-cleanup.patch"]="$prefix/.pcihp-cleanup-apply"
        # v7..v12: m31 ACPI deep (MADT x2APIC, SRAT x2APIC, MCFG base,
        # OEM uniformity, DMAR cap-mask, BERT+PPTT)
        ["v7-madt-x2apic.patch"]="$prefix/acpi-deep-env"
        ["v8-srat-x2apic-affinity.patch"]="$prefix/acpi-deep-env"
        ["v12b-mcfg-base.patch"]="$prefix/acpi-deep-env"
        ["v10-oem-uniformity.patch"]="$prefix/acpi-deep-env"
        ["v11-dmar-cap-mask.patch"]="$prefix/acpi-deep-env"
        ["v12-bert-pptt.patch"]="$prefix/acpi-deep-env"
        # AR-61 / AR-37 / R24 F7: v12a creates the shared env + ACPI helper TU
        # (hw/acpi/stealthvm.{c,h}) consumed by BOTH the acpi-deep v12b edit
        # (stealthvm_mcfg_base chipset extension, gated acpi-deep-env) AND the
        # v13/v14/v15/v17 AMD patches (gated .amd-acpi-apply).  It MUST land
        # whenever EITHER consumer set is selected -- otherwise v12b (or v13..)
        # hit "can't find file to patch" on the not-yet-created stealthvm.c and
        # the run hard-fails.  Gate it on EITHER sentinel ("|"-separated = OR):
        # if the operator ran m31 (acpi-deep-env) and/or m35 (.amd-acpi-apply),
        # v12a applies; if BOTH orchestrators were disabled, nothing needs it and
        # it is skipped.  Its filename sorts before v12b/v13 (R24 F1 rename) under
        # both bash glob and `sort -V`, so it always lands first.
        ["v12a-env-helpers.patch"]="$prefix/acpi-deep-env|$prefix/.amd-acpi-apply"
        # v13..v17: m35 AMD ACPI deep (SRAT-CCD, HMAT-CCD, PPTT,
        # IVRS cap-mask, AMD MCFG+IVRS)
        ["v13-amd-srat-ccd.patch"]="$prefix/.amd-acpi-apply"
        ["v14-amd-hmat-ccd.patch"]="$prefix/.amd-acpi-apply"
        ["v15-amd-pptt.patch"]="$prefix/.amd-acpi-apply"
        ["v16-ivrs-cap-mask.patch"]="$prefix/.amd-acpi-apply"
        ["v17-amd-mcfg-ivrs.patch"]="$prefix/.amd-acpi-apply"
        # qemu-smbios: v1-amd-genoa needs m33 profile-env SMBIOS extension
        ["v1-amd-genoa.patch"]="$prefix/profile-env"
        # qemu-smbios: v2 adds optional exact Type 4 fields. It is
        # self-contained and leaves stock QEMU output unchanged unless the
        # new -smbios type=4 options are passed by module 10, so it is
        # always applied (the v1 AMD persona patch may land before it).
        ["v2-type4-fidelity.patch"]="-"
        # qemu-smbios: v3 selects the 64-bit SMBIOS anchor by default and
        # reports anchor version 3.6. The host-original Type 4/7/16/17/19/20/22
        # blobs are supplied by module 10 through QEMU's -smbios file=, so
        # this patch only changes the anchor; it is self-contained and safe
        # to apply unconditionally.
        ["v3-smbios-36.patch"]="-"
        # qemu-amd-pci: AMD root complex + PSP both gated by m36
        ["v1-amd-root-complex.patch"]="$prefix/.amd-platform-apply"
        ["v2-amd-psp.patch"]="$prefix/.amd-platform-apply"
        # qemu-memory: m14 also applies these (idempotent with --forward)
        ["e820-normalize.patch"]="-"
        ["pci-hole-randomize.patch"]="-"
    )

    local -a gated=() inputs=()
    local -a dirs=(qemu-acpi qemu-smbios qemu-amd-pci qemu-memory)
    local d pdir p base gate gate_ok _sent
    local -a _sentinels=()

    for d in "${dirs[@]}"; do
        pdir="$SCRIPT_DIR/patches/$d"
        [[ -d "$pdir" ]] || { log_info "  디렉토리 없음: patches/$d (skip)"; continue; }

        shopt -s nullglob
        local -a patches=("$pdir"/*.patch)
        shopt -u nullglob
        (( ${#patches[@]} > 0 )) || continue

        # F3: apply in version-sorted (`sort -V`) order, NOT bare bash glob
        # (lexicographic) order. Lexicographic glob places v3-delta AFTER
        # v18/v19/v20 ('v1' < 'v3'), which contradicts the documented order in
        # patches/qemu-acpi/README.md ("v3-delta is the first patch on the base,
        # everything stacks on it") and leaves correct application of the three
        # acpi-build.c patches (v3-delta/v18/v19) to depend entirely on fuzz-3
        # anchor non-overlap. `sort -V` gives v3 < v4 < ... < v18 < v19 < v20 so
        # the runtime order matches the README and the `sort -V` collation that
        # tests/check-qemu-apply-order.sh already verifies clean.
        local -a sorted_patches=()
        local _sp
        while IFS= read -r _sp; do
            [[ -n "$_sp" ]] && sorted_patches+=("$_sp")
        done < <(printf '%s\n' "${patches[@]}" | sort -V)
        patches=("${sorted_patches[@]}")

        for p in "${patches[@]}"; do
            base="$(basename "$p")"
            gate="${gate_for[$base]:-}"

            # AR-61: a patch handled OUTSIDE this loop (the autovirt base) is
            # skipped here -- apply_autovirt_base() applies it.
            if [[ "$gate" == "@base" ]]; then
                log_info "  base:   $d/$base (applied by apply_autovirt_base; skip in loop)"
                inputs+=("$d/$base")
                continue
            fi
            # AR-61: reject UNREGISTERED inputs (fail closed). The curated
            # gate_for map IS the approved patch set; a .patch present in the
            # tree but absent from the map is an unapproved/stale input and must
            # NOT be silently attempted. The pre-R23 code warned once and applied
            # it anyway ("future patch?"), so an unvetted or dropped-in patch (and
            # the then-unmapped v12a/base) landed without an approval entry. To
            # approve a new patch, add it to gate_for with its gating sentinel.
            if [[ -z "$gate" ]]; then
                die "미등록 패치 $d/$base — gate_for 매핑에 없음(승인되지 않은 입력). patches/$d 에서 제거하거나 gate_for 에 센티넬과 함께 등록하십시오."
            fi
            # Gate check: "-" = always apply; otherwise the gate is one or more
            # "|"-separated sentinel paths and the patch applies when AT LEAST
            # ONE of them exists on disk (OR semantics).  Single-sentinel gates
            # (no "|") are the common case and parse as a one-element list.  The
            # OR form lets a shared-prerequisite patch (v12a, whose stealthvm.c
            # is consumed by BOTH the acpi-deep-env v12b edit and the
            # .amd-acpi-apply v13..v17 set) land whenever ANY consumer gate is
            # active, while still being skipped when every consumer is disabled.
            if [[ "$gate" != "-" ]]; then
                gate_ok=0
                IFS='|' read -r -a _sentinels <<< "$gate"
                for _sent in "${_sentinels[@]}"; do
                    [[ -e "$_sent" ]] && { gate_ok=1; break; }
                done
                if (( ! gate_ok )); then
                    log_info "  gated:  $d/$base (sentinel(s) absent: $gate)"
                    gated+=("$d/$base")
                    continue
                fi
            fi

            QEMU_PATCHES+=("$d/$base")
            inputs+=("$d/$base")
        done
    done

    if [[ -n "${ACPI_AUTOVIRT_BASE_PATCH:-}" ]]; then
        # Absolute, because apply_autovirt_base reads it from another directory.
        [[ -f "$ACPI_AUTOVIRT_BASE_PATCH" && -r "$ACPI_AUTOVIRT_BASE_PATCH" ]] \
            || die "ACPI_AUTOVIRT_BASE_PATCH 로 지정한 파일을 읽을 수 없음: $ACPI_AUTOVIRT_BASE_PATCH"
        ACPI_AUTOVIRT_BASE_PATCH="$(realpath -- "$ACPI_AUTOVIRT_BASE_PATCH")"
        inputs+=("$ACPI_AUTOVIRT_BASE_PATCH")
    fi
    if (( ${#inputs[@]} > 0 )); then
        QEMU_SERIES="$(cd "$SCRIPT_DIR/patches" \
            && sha256sum -- "${inputs[@]}" ../scripts/acpi/spoof_acpi.sh)"
        mapfile -t QEMU_FILES < <(cd "$SCRIPT_DIR/patches" \
            && sed -nE 's|^\+\+\+ b/([^[:space:]]+).*|\1|p' "${inputs[@]}" | LC_ALL=C sort -u)
    fi
    log_ok "QEMU 패치 선택: ${#QEMU_PATCHES[@]}개, gated=${#gated[@]}"
}

apply_stealthvm_acpi() {
    log_step "StealthVM QEMU 패치 적용"

    local qemu_src="${STEALTHVM_QEMU_SRC:-$QEMU_DIR}"
    [[ -d "$qemu_src" ]] || die "QEMU 소스 트리 없음: $qemu_src"
    cd "$qemu_src"

    # A tree is patched once; `patch --forward` does not make a second pass safe.
    # spoof_acpi rewrites a line that v3-delta adds, so patch(1) no longer recognises
    # that hunk and, with its usual fuzz, inserts it again (fw_cfg_dma_signature was
    # defined twice). v15 goes in again even if nothing has touched the tree.
    if [[ -e "$qemu_src/.autovirt-applied" ]]; then
        [[ "$(<"$qemu_src/.autovirt-applied")" == "$(qemu_tree_record "$qemu_src")" ]] \
            || die "이번 시리즈로 끝까지 패치된 상태가 아닌 소스: $qemu_src — 베이스 패치만 적용된 소스로 바꾸십시오"
        log_info "이미 이번 시리즈로 패치된 소스 — 다시 적용하지 않음"
        QEMU_PATCHES=()
    else
        : >"$qemu_src/.autovirt-applied"   # patched from here on, but not finished
    fi

    local -a applied=() idempotent=() skipped=()
    local p patch_out patch_rc
    for p in "${QEMU_PATCHES[@]}"; do
        log_info "  적용: $p"
        patch_out=$(patch -p1 --forward --fuzz=3 -r - --no-backup-if-mismatch \
                          < "$SCRIPT_DIR/patches/$p" 2>&1) && patch_rc=0 || patch_rc=$?

        if (( patch_rc == 0 )); then
            applied+=("$p")
        elif grep -qiE "can't find file to patch|No file to patch" <<<"$patch_out"; then
            # SV-032: a MISSING target file (renamed/dropped upstream or a
            # truncated tree) makes patch(1) emit "... Skipping patch." with
            # rc!=0 — the hardening silently did nothing. That is a failure,
            # not idempotency. The old regex matched bare "Skipping patch",
            # which patch also prints on the legitimate already-applied path,
            # so a dropped target was reported as success. Classify the
            # missing-file case as skipped so the hard-fail below fires.
            skipped+=("$p")
            log_warn "    실패 (대상 파일 없음, rc=$patch_rc): $p"
            local miss_err
            miss_err=$(printf '%s\n' "$patch_out" \
                       | grep -m1 -iE "can't find file to patch|No file to patch" || true)
            [[ -n "$miss_err" ]] && log_warn "    → $miss_err"
        elif grep -qiE 'Reversed \(or previously applied\)|already applied' \
                <<<"$patch_out" && ! grep -q 'FAILED' <<<"$patch_out"; then
            # AR-53: a reject in one file wins over "already applied" in another.
            idempotent+=("$p")
            log_info "    (이미 적용됨 — idempotent)"
        else
            skipped+=("$p")
            log_warn "    실패 (rc=$patch_rc): $p"
            # Emit first non-empty failure line for operator triage.
            local first_err
            first_err=$(printf '%s\n' "$patch_out" \
                        | grep -m1 -E 'FAILED|rejected|No such file|patch:' \
                        || true)
            [[ -n "$first_err" ]] && log_warn "    → $first_err"
        fi
    done

    # AR-33: judge failures BEFORE emitting any completion marker or staging
    # post-process artifacts. Previously `.autovirt-applied` was touched (and the
    # DSL templates copied) ABOVE this hard-fail check, so a run with failed
    # patches still left a "complete" sentinel that a later run -- and
    # fetch_qemu_source's `-e .autovirt-applied` reuse short-circuit -- then
    # accepted as success. The record is now written LAST, by run_spoof_acpi.
    log_ok "QEMU applied=${#applied[@]} idempotent=${#idempotent[@]} skipped=${#skipped[@]}"
    local s
    for s in "${skipped[@]}"; do log_warn "  skipped: $s"; done
    # Hard-fail when a known/un-gated patch failed to apply — a gated skip is
    # legitimate (operator chose not to run that orchestrator).
    if (( ${#skipped[@]} > 0 )); then
        die "QEMU 패치 ${#skipped[@]}개 적용 실패 — 위 로그 확인 (완료 표식 미발행)"
    fi

    # AR-38: the ACPI post-process (run_spoof_acpi) consumes these DSL templates
    # from $qemu_src/patches/QEMU. Verify the required inputs exist BEFORE making
    # any change, and abort unchanged if one is missing, instead of letting a
    # bare `cp` fail mid-way with a cryptic error.
    local tmpl
    for tmpl in fake_battery.dsl.tmpl spoofed_devices.dsl.tmpl; do
        [[ -r "$PATCH_DIR/$tmpl" ]] || die "필수 DSL 템플릿 없음: $PATCH_DIR/$tmpl — 중단(무변경)"
    done
    # DSL 템플릿 배치 (spoof_acpi가 host-OEM 센티넬을 치환함)
    sudo mkdir -p "$qemu_src/patches/QEMU"
    cp "$PATCH_DIR/fake_battery.dsl.tmpl"    "$qemu_src/patches/QEMU/fake_battery.dsl.tmpl"
    cp "$PATCH_DIR/spoofed_devices.dsl.tmpl" "$qemu_src/patches/QEMU/spoofed_devices.dsl.tmpl"
}

run_spoof_acpi() {
    log_step "spoof_acpi 실행 (호스트 OEM 이식 + DSL 랜덤화 + iasl 컴파일)"
    # Resolve the QEMU source tree the SAME way apply_stealthvm_acpi() does so
    # spoof_acpi runs in — and reads its staged DSL templates from — the tree
    # the patches were applied to (default: $QEMU_DIR).
    local qemu_src="${STEALTHVM_QEMU_SRC:-$QEMU_DIR}"
    cd "$qemu_src"

    # ── AutoVirt helper integration globals (R24 fix) ───────────────────────
    # scripts/acpi/spoof_acpi.sh (lifted from AutoVirt modules/qemu.sh)
    # references these globals; StealthVM must supply them coherently:
    #   ROOT_DIR : repo root  → Python helpers at $ROOT_DIR/scripts/acpi/*.py
    #   QEMU_SRC : QEMU tree   → DSL templates at $QEMU_SRC/patches/QEMU/*.dsl.tmpl
    #              (staged by apply_stealthvm_acpi) + $QEMU_SRC/.spoof_acpi.state
    #   OUT_DIR  : install root for generated .aml SSDT/payload ($OUT_DIR/firmware)
    #   LOG_FILE : sink for the iasl banner-strip / AML randomizer helper output
    #   ROOT_ESC : privilege-escalation prefix (empty as root, else sudo)
    export ROOT_DIR="$SCRIPT_DIR"
    export QEMU_SRC="$qemu_src"
    export OUT_DIR="$OUTPUT_DIR"
    export LOG_FILE="${LOG_FILE:-$BUILD_DIR/spoof_acpi.log}"
    if [[ $EUID -eq 0 ]]; then export ROOT_ESC=""; else export ROOT_ESC="sudo"; fi
    # Virtualization extension → Creator ID / fallback-OEM skew.  The helper
    # tolerates an unset value (uses ${CPU_VIRTUALIZATION:-}); set it so AMD
    # hosts get the AMD persona rather than the Intel default.
    if grep -qm1 '\bvmx\b' /proc/cpuinfo 2>/dev/null; then
        export CPU_VIRTUALIZATION="vmx"
    elif grep -qm1 '\bsvm\b' /proc/cpuinfo 2>/dev/null; then
        export CPU_VIRTUALIZATION="svm"
    fi
    export AUTOVIRT_STRIP_IASL=1   # iasl Creator ID/Rev 재기입 (기본 켬)

    # bash 함수 import
    source "$SCRIPT_ACPI_DIR/spoof_acpi.sh"

    # ACPI 랜덤화 seed (stealthvm.conf 또는 자동 생성)
    if [[ -n "${ACPI_AML_SEED:-}" ]]; then
        export SPOOF_ACPI_AML_SEED="$ACPI_AML_SEED"
    fi

    # D3: never test this call directly. In `spoof_acpi || die` bash ignores
    # `set -e` for everything inside it, including the function's own `set -e`, so a
    # failed step still came back as 0. `local -` restores our options on return.
    local rc started aml
    started="$(date +%s)"
    local -
    set +e
    spoof_acpi
    rc=$?
    (( rc == 0 )) || die "spoof_acpi 실패 (rc=$rc) — 로그: $LOG_FILE"

    # spoof_acpi skips a table whose template is missing, and an earlier run may
    # have left an .aml in place, so each one must also be from this call.
    for aml in fake_battery spoofed_devices; do
        aml="$OUT_DIR/firmware/$aml.aml"
        [[ -s "$aml" ]] && (( $(stat -c %Y "$aml") >= started )) \
            || die "spoof_acpi 산출물 없음 또는 이번 실행에서 생성되지 않음: $aml — QEMU 빌드 중단"
    done

    # Completion marker LAST: the sources are final now.
    qemu_tree_record "$qemu_src" >"$qemu_src/.autovirt-applied" \
        || die "패치된 소스의 기록을 쓰지 못함: $qemu_src/.autovirt-applied"

    log_ok "spoof_acpi 완료"
}

# AR-39: the record that the deploy step compares path and hash with. "invalid" as
# $1 matches no binary: it stands there while an install replaces files, so one that
# is interrupted leaves no record that still looks valid.
# Modules 09 and 14 install to the same place and carry the same copy of this
# function (compared by tests/check-qemu-memory-rebuild.sh).
write_qemu_manifest() {
    {
        printf 'qemu_acpi_binary=%s\n'  "$OUTPUT_DIR/bin/qemu-system-x86_64"
        printf 'qemu_acpi_sha256=%s\n'  "$1"
        printf 'qemu_acpi_version=%s\n' "$QEMU_VERSION"
        printf 'recorded_at=%s\n'       "$(date -Iseconds)"
    } | sudo tee "$OUTPUT_DIR/.qemu-acpi-manifest" >/dev/null \
        || die "QEMU 설치 기록 작성 실패: $OUTPUT_DIR/.qemu-acpi-manifest"
    sudo chmod 0644 "$OUTPUT_DIR/.qemu-acpi-manifest" 2>/dev/null || true
}

build_qemu() {
    log_step "QEMU 빌드"
    cd "$QEMU_DIR"

    local build_type="${QEMU_BUILD_TYPE:-release}"
    # AR-36: QEMU 11.0.3 `configure` has --enable-debug but NO --enable-release
    # (release is the default, selected by the ABSENCE of --enable-debug;
    # verified against the pinned upstream tree: `grep -c release configure` = 0).
    # The pre-R23 code emitted --enable-"${build_type}" => "--enable-release",
    # which the pinned-version option parser rejects, aborting the build. Map the
    # supported types to the real option contract and reject any type whose
    # contract we have NOT verified against QEMU ${QEMU_VERSION}.
    local -a build_type_args=()
    case "${build_type}" in
        release) ;;                               # default optimization; no flag
        debug)   build_type_args+=(--enable-debug) ;;
        *) die "지원하지 않는 QEMU_BUILD_TYPE='${build_type}' — QEMU ${QEMU_VERSION} configure 는 release(기본)/debug 만 지원하며 --enable-${build_type} 옵션은 존재하지 않습니다";;
    esac
    mkdir -p build
    cd build

    ../configure \
        --prefix="$OUTPUT_DIR" \
        --target-list=x86_64-softmmu \
        --enable-kvm \
        --enable-vhost-net \
        --enable-vhost-user \
        --enable-tpm \
        --enable-slirp \
        --enable-tools \
        --disable-docs \
        --disable-werror \
        ${build_type_args[@]+"${build_type_args[@]}"} \
        2>&1 | tee "$BUILD_DIR/configure.log"

    make -j"$(nproc)" 2>&1 | tee "$BUILD_DIR/build.log"

    # AR-39: generate/check/deploy must agree on ONE binary. The record of the
    # previous install stops being true with the first file that is replaced.
    # Confirm `make install` actually produced the expected executable (fail
    # closed if not), then record its absolute path + sha256 as the authoritative
    # verification record. A deploy step (module 06) can compare the emulator it
    # wires into the domain XML against this manifest and refuse a path/hash
    # mismatch.
    sudo mkdir -p "$OUTPUT_DIR"
    write_qemu_manifest invalid
    sudo make install
    local qemu_bin="$OUTPUT_DIR/bin/qemu-system-x86_64"
    [[ -x "$qemu_bin" ]] || die "QEMU 빌드 산출물 없음/비실행: $qemu_bin — 설치 실패로 간주(배포 금지)"
    local qemu_hash
    qemu_hash=$(sha256sum "$qemu_bin" | awk '{print $1}')
    write_qemu_manifest "$qemu_hash"

    log_ok "QEMU 빌드 완료: $qemu_bin (sha256=${qemu_hash:0:16}…)"
    log_info "verify:  $qemu_bin --version"
    log_info "manifest: $OUTPUT_DIR/.qemu-acpi-manifest (06 배포 시 경로·해시 대조)"
}

main() {
    # R23 F7: resolve + persist the WAET policy FIRST, regardless of whether a
    # custom build runs this invocation.  Module 06 needs the resolved mode to
    # wire <qemu:env> into the per-domain XML even when the patched QEMU was
    # built on a previous run (QEMU_ACPI_BUILD=false this time).  Failures here
    # (e.g. native with no profile) are fail-closed and abort before any build.
    resolve_waet_policy
    # R23 F8: same contract -- resolve + persist the DMAR/IVRS emission policy
    # and the ICH9/PCH profile BEFORE the build gate, so module 06 can wire the
    # per-domain <qemu:env> for a QEMU built on a previous run.  Both are
    # fail-closed on an unusable native/auto request and abort before any build.
    resolve_iommu_acpi_policy
    resolve_ich9_profile

    if [[ "${QEMU_ACPI_BUILD:-false}" != "true" ]]; then
        log_info "QEMU ACPI 커스텀 빌드 비활성 (stealthvm.conf: QEMU_ACPI_BUILD=true 로 변경)"
        log_info "시스템 QEMU 사용 — OVMF 레이어의 ACPI OEM 패치(모듈 03)만 적용됨"
        log_info "깊은 하드닝을 원하면: QEMU_ACPI_BUILD=true 로 재실행"
        return 0
    fi

    # 호스트가 VM이면 거부 (spoof_acpi 자체도 확인하지만 중첩 빌드 방지)
    if command -v systemd-detect-virt >/dev/null 2>&1 \
       && systemd-detect-virt --quiet; then
        die "호스트가 VM인 것으로 감지됨 — 호스트 지문이 바이너리에 각인되므로 중단"
    fi

    install_build_deps
    select_qemu_patches
    fetch_qemu_source
    # Module 14 rebuilds this tree and records the result as valid, so it takes only
    # one that got through every step below. The marker of an earlier run must not
    # stand for a run that fails.
    rm -f "$QEMU_DIR/.stealthvm-ready"
    apply_autovirt_base
    apply_stealthvm_acpi
    run_spoof_acpi
    touch "$QEMU_DIR/.stealthvm-ready"
    build_qemu

    log_step "완료"
    log_warn "⚠ 빌드된 QEMU 바이너리는 호스트 OEMID/배터리 시리얼을 담고 있음"
    log_warn "⚠ 공유 전 반드시 재빌드 또는 바이너리 제거 — docs/research/ACPI-SECURITY-ADDENDUM.md 참조"
    log_info "다음 단계: 06-xml-generate.sh (QEMU 경로를 $OUTPUT_DIR 로 설정)"
}

main "$@"
