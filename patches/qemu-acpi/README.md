# QEMU ACPI 하드닝 패치 (StealthVM 모듈 09)

AutoVirt ACPI 분석을 기반으로 3라운드(R1→R2→R3)에 걸쳐 설계·검증·하드닝된 ACPI 스푸핑 번들입니다. QEMU v11.0.3 소스 트리에 적용하면 ACPI 표면의 주요 VM 지문을 제거·교란합니다.

## 적용 순서

1. **AutoVirt 베이스 (선택)**: `autovirt-base.patch`를 이 폴더에 두거나 `ACPI_AUTOVIRT_BASE_PATCH` 환경변수로 경로 지정. 베이스가 없어도 v2가 베이스 심볼을 못 찾으면 실패하지만, 핵심 신규 테이블(TPM2/BGRT 등)은 적용 가능.
2. **`v2-cumulative.patch`**: R1(14개 결함 패치) + R2(검증자 지적 10개 cross-group + 13개 새 지문 + 25개 세부 교정) 통합 패치.
3. **`v3-delta.patch`**: R3 증분 — AML 바이트 랜덤화, 누락 표준 테이블 6개, fw_cfg DMA 서명, iasl 배너 스트립, MCHC/PDRC 분리.

## 파일

| 파일 | 용도 |
|---|---|
| `v2-cumulative.patch` | v1+v2 통합 (AutoVirt Intel-v11.0.3.patch 위에 적용) |
| `v3-delta.patch` | v3 증분 (v2 위에 적용) |
| `fake_battery.dsl.tmpl` | 가짜 배터리 SSDT 템플릿 (sentinel: `__OEMID__`, `__BATT_MODEL__` 등) |
| `spoofed_devices.dsl.tmpl` | EC/FAN/TZ/LID/PWRB/SLPB 템플릿 |

## 센티넬

DSL 템플릿은 `scripts/acpi/spoof_acpi.sh`에 의해 호스트 FACP 값 또는 per-build 랜덤값으로 치환됩니다:

- `__OEMID__` (6 바이트) — 호스트 FACP offset 10
- `__OEMTABLEID__` (8 바이트) — 호스트 FACP offset 16
- `__SSDT_REV__` — oem_rev XOR 'BAT\0' / 'DEV\0' (파일별 distinct)
- `__BATT_MODEL__`, `__BATT_SERIAL__`, `__BATT_OEM__` — 48-엔트리 풀에서 월별 로테이션
- `__BATT_DESIGN__`, `__BATT_LFC__`, `__BATT_DVOLT__` 등 — 현실적 범위에서 per-build 랜덤

## 적용 후 pipeline

```
.dsl.tmpl → (spoof_acpi sentinel substitute) → .dsl
          → (aml_randomizer.py 시드 랜덤화) → .dsl (post-random)
          → iasl -oa -vs -vr → .aml
          → (strip_iasl_banner.py 배너 재기입 + 체크섬) → .aml (clean)
          → $OUT_DIR/firmware/
```

## 적용 실패 시

v2 패치는 AutoVirt 베이스 위에 쌓이도록 설계되어 있어 `hunk failed`가 뜨면 베이스를 먼저 적용했는지 확인하세요. v3는 v2 상태를 anchor로 쓰므로 v2 성공 후에만 적용됩니다.

## 라이선스 및 출처

StealthVM(GPL-3.0) 산하 모듈. 패치 내용은 QEMU(GPL-2.0)와 호환되며 QEMU 라이선스 조건을 따릅니다. AutoVirt(GPL-2.0)의 Intel-v11.0.3.patch는 포함되지 않음 — 사용자가 별도로 다운로드하여 베이스로 사용합니다.

## 더 읽을거리

- `docs/research/AUTOVIRT-ACPI-ANALYSIS.md` — 52개 탐지 벡터 상세 매트릭스
- `docs/research/ACPI-HARDENING-CHANGELOG.md` — R1→R2→R3 변경 이력
- `docs/research/ACPI-SECURITY-ADDENDUM.md` — 호스트 지문 유출 경고
