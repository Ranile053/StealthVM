# R23 F8 — ACPI / 칩셋 하드웨어 프로파일 커버리지 감사

StealthVM R23 후속 A (UltraCode). 대상 소스: QEMU 11.0.3 / Linux v6.6 (읽기전용
레퍼런스). 본 문서는 이번 라운드(R23 F8)에서 닫은 칩셋/ACPI 프로파일 갭과,
하드웨어 프로파일 충실도 표면 전체의 축별 상태를 소스 근거(file:line)와 함께
정리한다.

## 0. 실행/미실행 경계 (정직성 선언)

이 워크스페이스에는 **QEMU/커널 빌드 툴체인, libvirt/virsh,
qemu-system-x86_64, 게스트 부팅이 없다.** 따라서 아래 모든 결론은 **소스 수준
정적/모델/렌더 검증**이며, 런타임(실제 ACPI 바이트, `lspci` 출력, 게스트 드라이버
바인드, Windows 타이밍 동작)은 **검증하지 않았다**. 검증한 것과 하지 않은 것을
각 축의 "런타임 미검증" 칸에 명시한다.

- **실행함**: `git apply --check` / `patch --dry-run --fuzz=0` (pristine 11.0.3),
  `bash -n`, C 헬퍼 컴파일(`gcc -Wall -Wextra -Werror -std=c11`) + 동작 단위
  테스트, XML 렌더 하네스 + Python well-formedness, 전 정적 게이트(아래 §5).
- **실행 안 함**: QEMU 구성/빌드, 커널 빌드, ACPI 테이블 덤프 비교(실바이너리),
  `virsh define`/도메인 기동, 게스트 내 PCI 열거/드라이버 바인드.

## 1. 이번 라운드(R23 F8)에서 한 일

세 작업 패키지. 모두 "env 미설정 시 업스트림과 바이트 동일" + "오해석은 조용히
추정하지 않고 fail-closed" 원칙(WAET v18 패턴)을 따른다.

### WP2 — DMAR/IVRS 방출 정책 (`patches/qemu-acpi/v19-dmar-mode.patch`)

- pristine `acpi_build()`는 IOMMU 디바이스가 있으면 Intel VT-d **DMAR**과 AMD-Vi
  **IVRS**를 무조건 방출한다 — 디스패치: `hw/i386/acpi-build.c:2053-2063`
  (AMD cast@2053 → `acpi_add_table`@2054 → `build_amd_iommu`@2055; INTEL
  cast@2057 → `acpi_add_table`@2058 → `build_dmar_q35`@2059). 정의부:
  `build_dmar_q35`@1549, `build_amd_iommu`@1750.
- v19는 자기완결 static 헬퍼 `stealthvm_iommu_acpi_should_emit(const char
  *mode_var)`(규칙: `!(mode && !strcmp(mode,"omit"))`)를 추가하고 두 분기를 각각
  `STEALTHVM_ACPI_DMAR_MODE` / `STEALTHVM_ACPI_IVRS_MODE`로 감싼다. `omit`이면
  테이블 바이트 + `acpi_add_table` 슬롯(=RSDT/XSDT 엔트리) + RSDT 참조를 함께
  생략한다(슬롯만 또는 바디만 지우면 dangling 참조가 남으므로 반드시 동반 생략).
- 테이블과 디바이스를 **의도적으로 분리**: `intel-iommu`/`amd-iommu` 디바이스를
  남긴 채 테이블만 생략할 수 있다(덤프 바이트매칭 QA 프로파일용). 이는 실게스트
  드라이버 바인드에 영향을 주는 변경이므로 런타임 검증 대상.
- helper는 `hw/acpi/stealthvm.c`(v12a TU)에 의존하지 않음 → acpi-deep/AMD
  오케스트레이터가 꺼져 있어도 적용/동작. 게이트 `-`(항상 적용).

### WP1 — ICH9/PCH PCI 프로파일 (`patches/qemu-acpi/v20-ich9-profile.patch`)

- q35가 노출하는 ICH9 계열 PCI vendor/device ID **전수 열거**(LPC/SATA/SMBus/MCH):

  | 역할 | 디바이스(BDF) | pristine 11.0.3 ID | 소스 |
  |------|---------------|--------------------|------|
  | lpc   | ICH9 LPC  00:1f.0 | `8086:2918` (ICH9_8)  | `hw/isa/lpc_ich9.c:898` |
  | sata  | ICH9 AHCI 00:1f.2 | `8086:2922` (82801IR) | `hw/ide/ich.c:187` |
  | smbus | ICH9 SMB  00:1f.3 | `8086:2930` (ICH9_6)  | `hw/i2c/smbus_ich9.c:122` |
  | mch   | P35 MCH   00:00.0 | `8086:29c0` (P35_MCH) | `hw/pci-host/q35.c:687` |

  vendor_id는 전부 `PCI_VENDOR_ID_INTEL`(0x8086).
- 새 헤더 `include/hw/stealthvm-ich9-profile.h`(static inline, 새 TU/meson 변경
  없음)가 `class_init` 시 `STEALTHVM_ICH9_PROFILE`를 읽어 `(profile,role)` →
  `device_id`를 반환한다. `device_id`만 교체하고 `vendor_id`/`class_id`/
  `revision`/prog-if는 그대로 둔다(게스트 드라이버는 class/prog-if로 바인드).
- **근거 라인(UltraCode)**: 이 저장소의 읽기전용 레퍼런스(Linux v6.6
  `drivers/i2c/busses/i2c-i801.c`)로 세대별 값을 검증 가능한 것은 **SMBus
  컨트롤러 ID뿐**이다. 수록(8종):

  | profile | SMBus `device_id` | 세대 | i2c-i801.c |
  |---------|-------------------|------|------------|
  | `cml-h`  | `0x06a3` | Comet Lake-H          | :209 |
  | `tgl-lp` | `0xa0a3` | Tiger Lake-LP/U       | :249 |
  | `tgl-h`  | `0x43a3` | Tiger Lake-H          | :229 |
  | `adl-s`  | `0x7aa3` | Alder Lake-S (Z690)   | :236 |
  | `adl-p`  | `0x51a3` | Alder Lake-P          | :232 |
  | `rpl-s`  | `0x7a23` | Raptor Lake-S (Z790)  | :235 |
  | `mtl-p`  | `0x7e22` | Meteor Lake-P         | :237 |
  | `arl-hx` | `0x7f23` | Arrow Lake-HX / 800 Series (HM870) | :238 |

  `arl-hx`는 Core Ultra 9 275HX/HM870(800 Series) 호스트의 `8086:7f23`을
  매핑한다. Linux v6.6 `i2c-i801.c:238`은 같은 ID를
  `METEOR_LAKE_PCH_S_SMBUS`로 부르며, 호스트 `lspci`는 800 Series SMBus로
  표시한다. 현재 `STEALTHVM_PROFILE` corpus에 Arrow Lake 행이 없어
  explicit-only로 둔다.

- LPC(00:1f.0 eSPI)/SATA(00:1f.2)의 500/600/700/800 시리즈 PCH 세대별 ID는 그
  레퍼런스에 없다 → **행을 싣지 않고** 두 호출 지점만 배선(`"lpc"`/`"sata"`
  역할로 호출, 테이블에 행이 없으면 pristine 기본값 통과). 데이터시트 값을 가진
  운영자는 **코드 변경 없이 행만 추가**하면 된다(확장 지점). 상세: §3, §4.
- MCH(00:00.0)는 **열거했으나 미배선**: `hw/pci-host/q35.c`는 qemu-amd-pci /
  qemu-memory 패치가 이미 편집하고, 현대 System-Agent 호스트브리지 ID도 in-repo
  검증 불가. §4 참조.

### WP3 — WAET end-to-end 감사/수정 (모순 발견 및 수정)

- **발견한 모순**: R23 F7 `resolve_waet_policy`의 native 분기는 프로파일 JSON의
  `hardware_profile.acpi.waet`(수기 미니스키마)를 읽었다. 그러나 이 저장소의
  정식 매니페스트 생산자 `scripts/hardware_profile.py`는 WAET 존재를
  `acpi.present.WAET`로 방출한다(`ACPI_FLAGS`@79, `acpi["present"]`@632,
  `acpi["iommu_table_present"]`@633). 즉 실제 매니페스트에 대해 native는 **항상
  fail-closed**였다(어떤 in-repo 생산자도 레거시 키를 쓰지 않음).
- **수정**: 제너릭 JSON 리더 `acpi_profile_bool_lookup`(모듈 09:74)와 제너릭
  결정기 `acpi_native_decide`(모듈 09:112)를 도입. 후보 dotted 경로를 순서대로
  시도하여 **처음 존재하는 것으로 결정**, 전부 없으면 fail-closed. WAET는
  `acpi.present.WAET`(정식) → `hardware_profile.acpi.waet`(레거시 fallback)
  순으로 읽는다(`resolve_waet_policy`@132). die()가 run 전체를 중단하도록
  `$(...)` 밖(부모 스코프)에서 호출한다.
- 동일 리더/결정기를 DMAR/IVRS native도 공유한다(`resolve_acpi_table_mode`@220).

### 공통 배선 (모듈 09 → 06, WAET/v18 패턴)

- 모듈 09 `resolve_iommu_acpi_policy`@266가 `ACPI_DMAR_MODE`/`ACPI_IVRS_MODE`를
  keep/omit로 해석해 `/opt/stealthvm/acpi-iommu-env`에 기록(0600).
  `resolve_ich9_profile`@335가 `ICH9_PROFILE`(auto|off|<profile>)를 검증된 토큰
  으로 해석해 `/opt/stealthvm/ich9-profile-env`에 기록. 단일 진실원
  `STEALTHVM_ICH9_PROFILES`@42.
- 모듈 06이 두 env 파일을 source(`acpi-iommu-env`@91, `ich9-profile-env`@104)
  하고 도메인 XML `<qemu:commandline>`에 per-domain `<qemu:env>`를 주입
  (`STEALTHVM_ACPI_DMAR_MODE`@325, `STEALTHVM_ACPI_IVRS_MODE`@335,
  `STEALTHVM_ICH9_PROFILE`@352). 호스트 전역이 아니라 **VM별**.
- 패치된 QEMU가 `g_getenv`로 읽는다. env 미설정/off이면 주입하지 않으므로
  업스트림 기본 유지.

## 2. 하드웨어 프로파일 충실도 — 축별 상태표

범례: ✅ 배선·검증(정적) / 🟡 부분·확장지점 / ⬜ 갭(미배선) / ◻︎ 범위외(다른 WS).
"상태"는 R23 F8 시점의 소스 상태.

| # | 축 | 상태 | 구현 위치 | 소스 증거(file:line) | 런타임 미검증 |
|---|----|------|-----------|----------------------|----------------|
| 1 | ACPI DMAR(VT-d) 방출 | ✅ 이번 | v19 + m09:266 + m06:325 | `acpi-build.c:2057-2063`(디스패치), v19 hunk2 | omit 시 게스트 VT-d 드라이버 바인드 |
| 2 | ACPI IVRS(AMD-Vi) 방출 | ✅ 이번 | v19 + m09:266 + m06:335 | `acpi-build.c:2053-2056`, v19 hunk2 | omit 시 게스트 AMD-Vi 바인드 |
| 3 | ACPI WAET 방출 | ✅ 이번(수정) | v18 + m09:132 + m06 | `acpi-build.c:2078-2079` | omit 시 Windows PM타이머 재교정 |
| 4 | DMAR/IVRS/WAET native 해석 | ✅ 이번(수정) | m09:74/112/220 | `hardware_profile.py:79/632/633` | — (스키마 일치 정적 확인) |
| 5 | 칩셋 SMBus device_id (ICH9) | ✅ 이번 | v20 헤더 + m09:335 + m06:352 | `smbus_ich9.c:122`, `i2c-i801.c:209/229/232/235/236/237/238/249` | `lspci` 실열거 |
| 6 | 칩셋 LPC device_id | 🟡 확장지점 | v20 호출지점 배선, 행 없음 | `lpc_ich9.c:898` | 현대 eSPI ID in-repo 검증불가 |
| 7 | 칩셋 SATA device_id | 🟡 확장지점 | v20 호출지점 배선, 행 없음 | `ich.c:187` | 현대 AHCI ID in-repo 검증불가 |
| 8 | 칩셋 MCH/System-Agent | ⬜ 갭 | 열거만(미배선) | `q35.c:687` | q35.c를 amd-pci/memory가 편집; SA ID 검증불가 |
| 9 | AMD FCH SMBus | ⬜ 의도적 제외 | auto→off(비-Intel) | KERNCZ=0x790b/HUDSON2=0x780b(기지) | q35=Intel ICH9; FCH는 별개 칩셋 |
| 10 | DMAR/IVRS 바디 셰이핑 | ✅ 기존 | v4/v11/v16/v17 + m18 | `18-iommu-acpi.sh`(dmar_compose_flags@26) | 실테이블 바이트 |
| 11 | DSDT IOMMU 노드 | ✅ 기존 | v5 + m18 | v5-dsdt-iommu.patch | — |
| 12 | ACPI MADT/SRAT/MCFG/HMAT/PPTT/BERT | ✅ 기존 | v7/v8/v10/v11/v12/v12b + m31 | qemu-acpi README 표 | 실테이블 |
| 13 | ACPI FADT/DSDT OEM·_OSI·_CST | ✅ 기존 | autovirt-base + v3 | autovirt-requirements.md | 실테이블 |
| 14 | AMD SRAT/HMAT/PPTT/MCFG/IVRS | ✅ 기존 | v13/v14/v15/v17 + m35 | qemu-acpi README 표 | 실테이블 |
| 15 | SMBIOS 타입 0/1/2/3/4/11/17/22 | ✅ 기존 | m10 + qemu-smbios + m06:881 | `06-xml-generate.sh`(smbios_extra) | — |
| 16 | PCI 토폴로지/슬롯 | ✅ 기존 | m20 + m06 | pci-topology-env | — |
| 17 | PCI hotplug(pcihp) AML | ✅ 기존 | v6 + m22 | v6-pcihp-cleanup.patch | — |
| 18 | CPUID leaves(표준/HV/0x1F) | ◻︎ 범위외 | m11 + m06:860 + kvm/cpuid-* | `cpuid-timing-passthrough.patch` 등 | 다른 WS |
| 19 | MSR 그룹(GP/perf/sidechan/HV/AMD) | ◻︎ 범위외 | m17/25/28/34 + kvm/msr-* | `msr-gp-shaping.patch` 등 | 다른 WS |
| 20 | 전원/PM 상태(RAPL/CPPC) | ◻︎ 범위외 | m05/38 + kvm/amd-rapl,amd-cppc | `amd-rapl.patch` | 다른 WS |
| 21 | 타이밍/RDTSC | ◻︎ 범위외 | m16/19/21 + kvm/rdtsc-flatten | `rdtsc-flatten.patch:4`(l1_tsc_offset) | 다른 WS |
| 22 | VMCALL/#UD | ◻︎ 범위외 | kvm/vmcall-fallback-ud | `vmcall-fallback-ud.patch:3` | 다른 WS |
| 23 | 하드웨어 매니페스트 생산/검증 | ✅ 기존 | scripts/hardware_profile.py | `:79/632/633/1237/1388` | — |

범위외(◻︎) 축은 이번 작업의 대상이 아니며(과제는 "칩셋/ACPI 프로파일 갭"),
충실도 표면 전체 지도를 위해 구현 위치만 기재한다. 1–9가 이번 라운드가 직접
건드린 칩셋/ACPI 축이다.

## 3. 남은 갭 (정직한 목록)

1. **LPC/SATA device_id 미매핑(축 6,7)** — 호출 지점(`stealthvm_ich9_profile_id
   ("lpc"/"sata", …)`)과 테이블 메커니즘은 배선됐으나 **행이 없다**. 사유:
   500/600/700 시리즈 PCH의 LPC(eSPI)/AHCI device_id가 Linux v6.6 트리에서
   세대별로 열거되지 않는다(`i2c-i801.c`는 SMBus만 포괄; `ahci.c`/`lpc_ich.c`는
   ~7시리즈 레거시까지). UltraCode 근거 규율상 데이터시트 미확인 값을 지어내지
   않는다. 데이터시트를 가진 운영자는 `stealthvm_ich9_ids[]`에 `{ "<profile>",
   "lpc"/"sata", 0x…. }` 행만 추가하면 코드 변경 없이 활성화된다.
2. **MCH/System-Agent 호스트브리지(축 8)** — 열거만 하고 미배선. q35.c는
   qemu-amd-pci / qemu-memory 패치가 이미 편집하므로 동일 파일에 대한 추가 편집은
   충돌/콜레이션 위험이 있고, 현대 SA(00:00.0) device_id도 in-repo 검증 불가.
   별도 라운드에서 q35.c 편집 패치군과 조율 후 진행 권장.
3. **AMD FCH SMBus(축 9)** — q35의 ICH9는 Intel 사우스브리지이고 AMD FCH는 별개
   칩셋이므로 q35 ICH9 테이블에 FCH ID(KERNCZ 0x790b 등)를 섞지 않는다(`auto`는
   비-Intel 벤더를 off로 해석). AMD 칩셋 persona는 qemu-amd-pci 경로의 책임.
4. **native 레거시 스키마** — `hardware_profile.acpi.{waet,dmar,ivrs}`는 fallback
   후보로만 남겨 두었다(어떤 in-repo 생산자도 쓰지 않음). 정식 경로는
   `acpi.present.*` / `acpi.iommu_table_present`. 레거시 제거는 하위호환 판단
   필요하여 보류.
5. **런타임 전면 미검증** — §0, §6.

## 4. 설계 결정 근거 (왜 이렇게 좁혔나)

- **SMBus만 매핑**: 이 저장소가 빌드 대상으로 삼는 읽기전용 레퍼런스에서 세대별
  값을 **검증 가능한 유일한** ICH9 계열 tell이기 때문. "지어내지 않는다"가
  UltraCode 제1원칙.
- **device_id만 변경**: class/prog-if로 드라이버가 바인드하므로 그 외 필드를
  건드리면 바인드 회귀 위험만 커진다. 테스트 tier A가 `vendor_id`/`class_id`/
  `revision`에 대한 `+`/`-` 라인이 없음을 강제한다.
- **always-apply(게이트 `-`)**: env 미설정 시 `g_getenv`가 NULL → 기본값 반환 →
  `acpi_build()`/`class_init` 출력이 업스트림과 바이트 동일. 따라서 오케스트레이터
  없이 무조건 랜딩해도 안전(v18과 동일 논리).
- **table ≠ device**: IOMMU 디바이스 유무와 ACPI 테이블 방출을 분리한 것은 덤프
  바이트매칭 QA 프로파일(디바이스도 테이블도 없는 머신)을 재현하기 위함.

## 5. 테스트 결과 (before / after)

모든 게이트는 이 환경에서 실행 가능. QEMU 트리가 필요한 게이트는 읽기전용
pristine `upstream/qemu-11.0.3`를 레퍼런스로 지정(복사본에만 패치, 원본 불변).

| 게이트 | before(v19/v20 전) | after(이번) | 비고 |
|--------|--------------------|-------------|------|
| check-qemu-patch-counts.sh | PASS | **PASS** | 25 패치 / 92 hunk, @@ 산술 일치 |
| check-qemu-patch-pristine-symbols.sh | PASS(707id/17패치, r19 스냅샷) | **PASS** | 20 패치 / 782 후보식별자 / 0 stale (full pristine 트리) |
| check-qemu-apply-order.sh | 17/17 (sort, sort -V) | **19/19** | 양 콜레이션 pass=19 idem=0 fail=0 |
| check-qemu-acpi-chain.sh | 16/16 scored, thr 16 | **18/18 scored**, helper 1/1, thr 18 | glob 순서 전체 적용 스모크 |
| check-stealthvm-env-collisions.sh | PASS | **PASS** | 20 패치 / 16 env var, 미문서화 0. 단 이 게이트는 `stealthvm_env_{flag,u32,u64}()` 헬퍼 호출만 스캔(:136)하고 `g_getenv`는 안 봄 → v19/v20의 `g_getenv("STEALTHVM_*")`는 범위 밖(회귀 없음). 신규 3개 var의 conf/README 문서화는 전용 WP 게이트가 강제 |
| check-qemu-waet-mode.sh | PASS | **PASS(확장)** | A/B/C; F8 `acpi.present.WAET`+`acpi_native_decide` 체크 추가; 헬퍼 컴파일+동작 OK |
| check-qemu-dmar-mode.sh | (신규) | **PASS** | A/B/C; 헬퍼 컴파일+DMAR·IVRS 동작 OK |
| check-qemu-ich9-profile.sh | (신규) | **PASS** | A/B/C; 헤더 컴파일+매핑 동작 OK |
| check-shell-safety.sh | PASS | **PASS** | 108 shell 입력(tracked *.sh=104) |
| conf-example-lint.sh | PASS | **PASS** | bash -n + diff-scaffold 없음 |
| check-qemu-acpi-r23-fixes.sh | PASS | **PASS** | v11/v12/v15 정적 핀 불변 |
| check-acpi-native-diff.sh | PASS | **PASS** | 12/12 (WAET/DMAR/IVRS diff 포함) |
| check-r23-module-gating.sh | RC=2(선존) | RC=2(선존) | `guest/cleanup.ps1` 부재(이 체크아웃 미추적) — 이번 변경과 무관 |

패치 적용 정적 검증(pristine 11.0.3 신선 scratch):
`git apply --check -p1` 및 `patch -p1 --dry-run --fuzz=0` — v19, v20 각각/동시
모두 clean. CR 바이트 0.

## 6. 런타임 미검증 항목 (명시)

다음은 빌드/부팅 환경 부재로 **검증하지 않았다**. 상위 통합 시 실게스트로 확인
필요:

1. 패치된 QEMU의 실제 ACPI 테이블 바이트(env=keep에서 업스트림과 바이트 동일한지,
   env=omit에서 해당 테이블/RSDT 슬롯이 실제로 빠지는지).
2. `STEALTHVM_ACPI_DMAR_MODE=omit`에서 `intel-iommu` 디바이스를 남긴 게스트의 VT-d
   드라이버 미바인드(IVRS/amd-iommu 동형).
3. `STEALTHVM_ACPI_WAET_MODE=omit`에서 Windows의 PM 타이머 재교정/재확인(타이밍
   경로 변경).
4. `STEALTHVM_ICH9_PROFILE=<profile>`에서 게스트 `lspci`의 00:1f.3 device_id가
   목표 PCH 값으로 보이는지, 기존 드라이버 바인드 무회귀.
5. libvirt가 `<qemu:env>`를 QEMU 프로세스 환경에 per-domain으로 실제 주입하는지
   (XML well-formedness/구조는 §렌더 하네스로 정적 확인, 실 `virsh define` 미실행).

## 7. 재현 커맨드

```sh
# 패치 적용 정적 검증 (pristine, 복사본에만)
tests/check-qemu-patch-counts.sh
STEALTHVM_PRISTINE_QEMU=<pristine-qemu-11.0.3> tests/check-qemu-patch-pristine-symbols.sh
STEALTHVM_PRISTINE_QEMU=<pristine-qemu-11.0.3> tests/check-qemu-apply-order.sh
QEMU_ACPI_TREE=<pristine-qemu-11.0.3>        tests/check-qemu-acpi-chain.sh
# 정책/배선 게이트
tests/check-qemu-waet-mode.sh
tests/check-qemu-dmar-mode.sh
tests/check-qemu-ich9-profile.sh
tests/check-stealthvm-env-collisions.sh
tests/check-shell-safety.sh
```

