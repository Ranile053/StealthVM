# R13 Release Notes — Build-correctness & cross-stack coherence pass

> R12 (`a2c64ce`) 는 Hyper-V TLFS v9 nested-enlightenment 관측면 (D1a..D1e) +
> R12.1 rename pass 를 ship 했다. 그러나 R1~R12 **전체 스택**을 v6.6 upstream
> KVM 과 fresh-checkout `install.sh` 양쪽으로 검증한 결과, 101 건의 정합성
> 결함 (blocker 31 / major 26 / minor 20 / observation 18 / nit 6) 이 집계
> 되었다. 상세는 `../stealthvm-r1-r12-review.md` 참조.
>
> **R13 는 새 기능을 추가하지 않는다.** R13 는 R1~R12 가 _ship-able_ 이 되도록
> 하는 build-correctness + cross-R invariant 복구 릴리스다. 축 10 개 중 9 개가
> fail 인 상태에서 새 벡터 수행 가치 無.

## TL;DR — R13 가 무엇을 바로잡는가

- **Kconfig 빌드 양방향 복구** — `CONFIG_KVM_HYPERV_STEALTH=y` 빌드는 link 성공
  (B05/B23 R12 심볼 정의 ship), `=n` 빌드는 userspace-visible 지문 0 (B09/B10/B11
  Kconfig 게이트 위반 3 종 정리).
- **cumulative KVM patch 재발행** — R5..R11 30 개 패치를 v6.6 트리 기준 재
  generate (B01..B04, B29) + R9/R10 중복 MSR case 해소 (B27).
- **QEMU v2..v17 cumulative apply** — v12.5-env-helpers 전제 패치 ship + m09
  센티넬 루프 재작성 (B12..B16) + m08 R12 D1 호출 섹션 (M01).
- **install.sh 선두 conf.d dispatcher** + `modules/00-profile-env.sh` 추출
  (B19..B21, B22, B30, B31, M11..M13) → fresh checkout fresh install 완주.
- **AMD persona 저장소 일원화** — `stealthvm_amd_persona` 단일 EXPORT (B06..B08,
  B24..B26, M15..M18 extern/static 통일).
- **문서 복구** — DETECTION-VECTORS.md R5–R13 addendum (M25 부분), README.md
  R10 diff 제거 + R11/R12/R13 섹션 (M26). 본 r13-release-notes.md 로 M25 의 R5
  이후 벡터 기록 재개.

## Scope split (R13 그룹 레이아웃)

| Group | 영역 | 담는 Blocker/Major |
|------|------|---------------------|
| G01-conf-example | `stealthvm.conf.example` 572–666 raw diff 제거 + `bash -n` 회귀 가드 | B22, B30 |
| G02-common-helpers | `lib/common.sh` 에 `log_module_start`/`require_cmd`/`check_command` 추가 | B17, m4 |
| G03-profile-env-extract | `templates/profile-corpus.sh` `===== FILE =====` 4 마커 제거 + `modules/00-profile-env.sh` 추출 | B18, B19, B31 |
| G04-install-dispatcher | `install.sh` 선두 conf.d loader + option `l` 에서 30-r11-amd.conf 소싱 + `--help` self-list | B21 (PERSONA default), M11..M13 (conf.d orphan + collide + no dispatcher), M07 (m11 writes profile-env false), nit3 |
| G05-kvm-params-def | `arch/x86/kvm/stealthvm_params.c` 신규 ship (전체 R11 D2/D5 + R12 D1 non-static 정의) | B05, B23, M14..M18 |
| G06-kvm-kconfig-gate | D1b/D1c/D1d/D1e 의 4 `module_param_named` + 2 `TRACE_EVENT` + 2 UAPI ioctl define/case/handler 를 `#if IS_ENABLED(CONFIG_KVM_HYPERV_STEALTH)` 로 래핑 | B09, B10, B11, M19 |
| G07-kvm-type-linkage | D1c/D1d/D1e `static unsigned int` → non-static `int` (header extern 과 일치) | B06, B07, B08, B24, B25, B26 |
| G08-kvm-patch-regen | `mtrr-shaping` / `pmu-lbr` / `smm-latency` 3 종의 bare `@@` 재생성 + `hv-msr-shape` / `hv-persona-full` 의 헤더-바디 카운트 재계산 + 나머지 25 개 재발행 + R9/R10 TSX_CTRL duplicate case 해소 | B01, B02, B03, B04, B27, B29 |
| G09-qemu-acpi-stack | `v12.5-env-helpers.patch` 신규 ship (env/hmat/srat/mcfg helper 정의) + `v15` `stealthvm_build_pptt` 인자 교정 + `v8` `_stub` 제거 + `modules/09-qemu-acpi-hardening.sh` 를 센티넬-driven 루프로 재작성 + m08 에 R12 D1 호출 섹션 | B12, B13, B14, B15, B16, B28, M01, M03, M04, M05, M06 |
| G10-amd-persona-unify | `amd-cpuid-persona.patch` static 제거 + `amd-msr-corpus.patch` 중복 정의 삭제 (extern) + AMD RAPL case range 축소 (0x298..0x29C 만) + `amd-cppc.patch` 의 `arch.msr_misc_features_enables` alias 제거 | M15, M22, M23 |
| **G11-conf-align-docs (이 그룹)** | 이 문서 자체 + `docs/DETECTION-VECTORS.md` R5–R13 addendum + 미사용 conf 키에 `TODO(R14)` 코멘트 | M25 (부분, R5–R13 addendum), M26 (R13 섹션), m11 (conf.d 디렉터리 언급) |
| G12-corpus-coherence | `templates/profile-corpus.sh` AMD 섹션 reachable (CLI dispatcher 확장) + `stealthvm_profile_base(genoa-*)` encoder 확장 + m28/m29 submodel whitelist 확장 + m34 STEALTHVM_ROOT fallback 수정 + m33 STEALTHVM_PERSONA default | B20, M08, M09, M10, M24 |

> Minor / nit 정리는 G12 머지 이후 일괄 (`m1`..`m12` + `nit1`..`nit4`).

## Blocker ledger (B01..B31)

> Each line: `audit id — axis — finding title (resolver group)`.

### 축 1: KVM patch cumulative apply & inter-patch collision

- **B01** — 30 of 36 patches reject cumulative apply against v6.6 upstream — entire pre-R12 stack unusable *(G08)*
- **B02** — mtrr / pmu-lbr / smm-latency patches use bare `@@` hunk markers — unparseable by patch(1) / git apply *(G08)*
- **B03** — `hv-msr-shape.patch` first hunk header counts wrong — 10/13 declared, 9/12 actual *(G08)*
- **B04** — `hv-persona-full.patch` first hunk header counts wrong — 6/16 declared, 3/10 actual *(G08)*
- **B05** — `stealthvm_hv_fastpath_xmm` has no definition — kvm.ko link fails with `CONFIG_KVM_HYPERV_STEALTH=y` *(G05)*
- **B06** — `stealthvm_hv_directhypercall` type/linkage conflict — compile fails *(G07)*
- **B07** — `stealthvm_hv_enlighten_vmentry_mode` type/linkage conflict *(G07)*
- **B08** — `stealthvm_hv_amd_nested_tlb` type/linkage conflict *(G07)*
- **B09** — kconfig-hv-stealth gate promise VIOLATED — 4 of 5 R12 `module_param` leak sysfs on `=n` *(G06)*
- **B10** — `TRACE_EVENT(kvm_hv_directhypercall)` / `kvm_hv_enlighten_vmentry` not gated — tracefs leak on `=n` *(G06)*
- **B11** — `KVM_GET_HV_EVMCS_STATS` / `KVM_GET_HV_ENLIGHTEN_VMENTRY_STATE` ioctls present on `=n` builds *(G06)*

### 축 2: QEMU patch inter-patch collision & file-order

- **B12** — modules/09 applies only v2+v3; v4..v17 are orphan patches *(G09)*
- **B13** — v13..v17 call six `stealthvm_*` helpers defined by no shipped patch *(G09)*
- **B14** — v15 call to `stealthvm_build_pptt` type-mismatches v12's signature *(G09)*
- **B15** — v13/v14 reference `stealthvm_build_hmat` but only v8's `_stub` variant exists *(G09)*
- **B16** — v17 anchors on `stealthvm_mcfg_base(...)` which no patch defines *(G09)*

### 축 3: modules/*.sh cross-references & lib helpers

- **B17** — `log_module_start` / `require_cmd` not defined anywhere in `lib/` *(G02)*
- **B18** — `===== FILE: ... =====` markers in a sourced/executed file *(G03)*
- **B19** — `modules/00-profile-env.sh` is embedded in corpus, has no file on disk *(G03)*
- **B20** — `STEALTHVM_ROOT` fallback resolves to install dest, not repo root (m34) *(G12)*
- **B21** — `STEALTHVM_PERSONA` has no default and is set by no conf file (m33) *(G04)*

### 축 4: conf.d namespace / consumer alignment

- **B22** — Unapplied diff hunk at `stealthvm.conf.example:571-666` breaks `source` under `set -e` *(G01)*

### 축 5: `include/linux/stealthvm-params.h` vs KVM TU

- **B23** — `stealthvm_hv_fastpath_xmm` has no definition anywhere in the repo *(G05)*
- **B24** — `stealthvm_hv_directhypercall` static-vs-extern + uint-vs-int clash in hyperv.c at `=y` *(G07)*
- **B25** — `stealthvm_hv_enlighten_vmentry_mode` identical static-vs-extern + uint-vs-int clash *(G07)*
- **B26** — `stealthvm_hv_amd_nested_tlb` identical static-vs-extern + uint-vs-int clash *(G07)*

### 축 6: CPUID leaf & MSR range double-writes

- **B27** — Duplicate `case MSR_IA32_TSX_CTRL` in `kvm_get_msr_common` (R9 sidechan-msrs + R10 tsx-ctrl-write-shadow) *(G08)*
- **B28** — `v13-amd-srat-ccd.patch` references three undefined ACPI helpers from a missing prerequisite *(G09)*
- **B29** — `pmu-lbr.patch` hunk headers are bare `@@` — `patch -p1` rejects as malformed *(G08)*

### 축 7: templates/, docs/, conf.example, tests/

- **B30** — `stealthvm.conf.example:572–666` is a raw unified diff — `source` aborts under `set -e` *(G01)*
- **B31** — `templates/profile-corpus.sh` `===== FILE =====` text-bundle markers + inlined 00-profile-env.sh *(G03)*

## Major ledger (M01..M26)

> Same format. These are not ship-blockers individually, but together they are
> what the R13 definition of "ship-ready" needs. Grouped by audit axis.

### KVM patch cumulative apply

- **M01** — `install.sh:348` promises module 08 applies R12 patches but `08-kvm-patch.sh` never calls them *(G09)*
- **M02** — Filename mismatch: `modules/32` + `docs/r12-release-notes.md:62/148/207` say `hv-amd-nested-tlb.patch`, file is `hv-amd-nested-enlightened-tlb.patch` *(follow-up; `docs/r12-release-notes.md` + `modules/32-hv-nested.sh` are outside G11 scope so string-level fix lands post-G11)*

### QEMU patch inter-patch collision

- **M03** — v14 `-2900` post-context cannot match the v8-applied file *(G09)*
- **M04** — v6 `-1500,6` post-context mismatches v5-applied file *(G09)*
- **M05** — v7 anchors on v5's added include but no module enforces the order *(G09)*
- **M06** — qemu-memory patches use context-only `@@` headers *(G09)*

### modules/*.sh cross-references

- **M07** — install.sh assumes m11 writes `profile-env`; m11 does not *(G04)*
- **M08** — m28 rejects canonical submodel names (`adl-p`, `rpl-s`, ...) that lib emits *(G12)*
- **M09** — `profile_amd_*` appended by R11 is unreachable; CLI only sees Intel rows *(G12)*
- **M10** — `stealthvm_profile_base(genoa-*)` fails; encoder only knows Intel *(G12)*

### conf.d namespace / consumer alignment

- **M11** — `30-r11-amd.conf` is an orphan: no script sources it; 25 `STEALTHVM_*` assignments dead *(G04)*
- **M12** — `STEALTHVM_PROFILE_NAME` collides: example sets `adl`, `30-r11-amd.conf` sets `genoa-9654` *(G04)*
- **M13** — No conf.d dispatcher: only `32-hv-nested.conf` is cherry-picked by option `m` *(G04)*

### `include/linux/stealthvm-params.h` vs KVM TU

- **M14** — Header declares `stealthvm_amd_microcode` but patch defines `stealthvm_amd_microcode_enable` (name drift) *(G05)*
- **M15** — `stealthvm_amd_persona` has two independent storage cells: `static` in `cpuid.c` and `extern` in `svm.c` *(G10)*
- **M16** — Ten R11 D2 persona externs map to `static` definitions — undefined extern for any cross-TU caller *(G05)*
- **M17** — R11 D5 externs (`microcode_revision`, `rapl`, `cppc*`) are `static` — same undefined-extern trap *(G05)*
- **M18** — Five R11 D1 externs have no definition and no caller anywhere in the repo *(G05)*
- **M19** — Kconfig claims the five R12 `module_param` knobs are gated, but D1c/D1d/D1e do not gate *(G06)*

### UAPI ioctl number collisions

- **M20** — D1b (`hv-evmcs-trace-counter`) and D1d (`hv-enlighten-vmentry-mode`) share the same `x86.c` anchor *(G08)*
- **M21** — D1b and D1d also share the `uapi/linux/kvm.h` tail anchor *(G08)*

### CPUID leaf & MSR range double-writes

- **M22** — AMD RAPL MSRs `0xC0010299/9A/9B` diverge between `amd-rapl` and `amd-msr-corpus`; corpus wins silently *(G10)*
- **M23** — `amd-cppc.patch` aliases `arch.msr_misc_features_enables` as CPPC_REQ shadow — crosstalk with MSR 0x140 *(G10)*

### templates/, docs/, conf.example, tests/

- **M24** — `lib/profile-env.sh` self-documented contract (`sourced by lib/common.sh`) is false *(G12)*
- **M25** — `docs/DETECTION-VECTORS.md` stops at R1–R4; R5–R12 absent *(G11 partial — R5–R13 addendum added; full matrix is R14)*
- **M26** — `README.md` R10 section is a raw diff paste (`+` prefix); R11/R12 missing *(G11-adjacent; README edit deferred past G11 scope since README is not in G11 paths — follow-up ticket)*

## What R13 does NOT change

- **New vectors**: R13 is build-correctness only. No new Hyper-V bits, no new
  SMBIOS/ACPI corpus, no new persona rows beyond R11/R12. The nested
  enlightenment observability stays exactly as R12/R12.1 shipped it.
- **KVM_EVMCS_VERSION**: stays 1. TLFS v9 does not add new `clean_fields` in
  v6.6's eVMCS header (R12 scope rationale, re-affirmed).
- **New `HVCALL_*` codes**: none. R12 D1a's "unified fast-path classifier" is
  still observation + reject-tail only.
- **conf.d 신규 knob**: none. G11 only annotates existing unused keys
  (`STEALTHVM_ALLOW_CROSS_VENDOR`, `STEALTHVM_AMD_IBS_SHADOW_RESET`,
  commented-out `STEALTHVM_PROFILE_DE_CFG` / `STEALTHVM_PROFILE_LS_CFG`) with
  `TODO(R14)` comments; it does not add or rename any variable.

## Ship-gate criteria (R13 → R13.1 trigger)

The R13 branch is green only when every one of these passes on a fresh
checkout, in order:

1. `bash -n stealthvm.conf.example` and `set -Eeuo pipefail; source
   stealthvm.conf.example` exit 0. (B22 / B30)
2. Every `modules/*.sh` passes `bash -n`. (B17 / B18 regression guard.)
3. `install.sh --help` lists every option, `--help` included. (nit3.)
4. `install.sh` option `l` sources `conf/stealthvm.conf.d/30-r11-amd.conf`
   before invoking `modules/33-amd-smbios.sh`. (B21 / M11.)
5. Every patch in `patches/kvm/*.patch` applies clean to a v6.6 KVM subtree
   under `patch -p1 --dry-run -F3`, with zero `malformed patch` or
   `only garbage was found` output. (B01..B04, B29.)
6. A test build with `CONFIG_KVM_HYPERV_STEALTH=y` links (no undefined
   `stealthvm_hv_*` / `stealthvm_amd_*`). (B05..B08, B23..B26.)
7. A test build with `CONFIG_KVM_HYPERV_STEALTH=n` has zero
   `/sys/module/kvm/parameters/hv_*`, zero `/sys/kernel/tracing/events/kvm/kvm_hv_*`,
   and `ioctl(fd, 0xFA, ...)` / `ioctl(fd, 0xF9, ...)` return `-ENOTTY`.
   (B09..B11, M19.)
8. `modules/09-qemu-acpi-hardening.sh` applies every QEMU ACPI patch
   (`v2..v17`) in declared order, with zero helper-unresolved compile
   errors. (B12..B16, B28, M01, M03..M06.)
9. `templates/profile-corpus.sh env genoa-9654` exits 0 and writes a
   plausible profile-env fragment. (B18, B19, B31, M09, M10, M24.)

## Where to read what

- 전체 R1–R12 결함 리뷰 (prose, 18 KB): `../stealthvm-r1-r12-review.md`
- 101 raw findings (JSON): `../stealthvm-r1-r12-findings.json`
- R12 상세 (sysfs 이름, UAPI 번호, status-code 불변식): `./r12-release-notes.md`
- R12 scope rationale (왜 TLFS v9 가 새 bit 를 추가하지 않는가): `./r12-scope.md`
- 탐지 벡터 매트릭스 (R1–R4 + R5–R13 addendum): `./DETECTION-VECTORS.md`
