# QEMU 메모리 레이아웃 패치 (R5)

**대상**: QEMU v11.0.3 (StealthVM 모듈 09 가 다운로드·추출)
**적용자**: `modules/14-memory-layout-hardening.sh::apply_qemu_patches`
**의존**: `patches/qemu-acpi/` 가 먼저 적용되어 있어야 함 (ACPI blob anchor 재사용)

## 패치 목록

- `e820-normalize.patch` — `hw/i386/pc.c`
  - 레거시 BIOS shadow (0xA0000-0xFFFFF) 노출을 `STEALTHVM_MEMLAYOUT_CSM=on` 때만 유지
  - `etc/reserved-memory-end` fw_cfg 서명을 `STEALTHVM_MEMLAYOUT_NO_RESMEM_END` 로 제어 (tri-state)
  - E820 엔트리 크기에 시드 기반 odd-KiB 지터 추가 (1 MiB 경계 깨기)
- `pci-hole-randomize.patch` — `hw/pci-host/q35.c` + `hw/i386/pc.c`
  - env `STEALTHVM_ECAM_BASE`/`STEALTHVM_ECAM_SIZE` 가 PCIEXBAR 의 reset 값을 바꿈 (`mch_reset()`).
    크기 256/128/64 MiB, base 는 256 MiB 정렬·1 GiB 이상·끝이 0xFEC00000 이하. 어긋나면 경고 후 stock.
    펌웨어가 PCIEXBAR 를 다시 쓰므로 게스트가 보는 ECAM/MCFG 주소는 바뀌지 않음 (OVMF 0xE0000000, SeaBIOS 0xB0000000)
  - `STEALTHVM_PCI_HOLE64_SIZE` 는 q35 host bridge 의 `pci-hole64-size` 기본값을 바꿈 (GiB 배수; R5.1: {32,64,128} GiB)
  - `STEALTHVM_MAX_RAM_BELOW_4G` 는 `pc.c` 의 `max_ram_below_4g` 를 바꿈

## 적용 순서

```bash
# 모듈 09 완료 후 QEMU 소스가 /opt/stealthvm/build/qemu-11.0.3 에 있음
cd /opt/stealthvm/build/qemu-11.0.3
patch -p1 < $STEALTHVM/patches/qemu-memory/e820-normalize.patch
patch -p1 < $STEALTHVM/patches/qemu-memory/pci-hole-randomize.patch
# 재빌드
ninja -C build && ninja -C build install
```

모듈 14 가 위를 자동화합니다 (dry-run → apply → 실패 시 `log_warn` 후 계속).

## 알려진 drift

- QEMU 11.1+: `pc_memory_init` 시그니처 변경 가능 → `--fuzz=3 -F3` 로 흡수
- q35 ECAM 상수 심볼이 재정의되면 패치 리베이스 필요

## R17 분석: `-F0` 적용 가능성 (2026-12-24)

R16 F5 에서 8 개의 `@@` 헤더 A 값을 best-guess 로 수정했으나,
QEMU 소스에 접근하지 못해 실제 라인 번호를 검증하지 못했다.
R17 에서 QEMU 8.2 소스 트리 (`r17-qemu-tree/`) 를 확보하여 각 hunk 의 실제 컨텍스트 라인을 조사했다.

### 조사 결과 요약

| 패치 | Hunk | 헤더 (R16) | 실제 라인 | 적용 가능? |
|------|------|------------|-----------|-----------|
| e820-normalize | 1 | `-85,5` | 886 (AMD_HT_START 정의) | A 값은 복구 가능, 하지만 `-F0` 불가 (아래 참조) |
| e820-normalize | 2 | `-945,9` | ~955 (elision + 다줄 분할) | 불가 (`/* ... stock above-4G alias ... */` 플레이스홀더) |
| e820-normalize | 3 | `-1250,4` | ~1042 (4줄로 분할된 호출) | 불가 (단일줄 vs 다줄 포매팅 불일치) |
| e820-normalize | 4 | `-1450,5` | ~1055 (전혀 다른 구조) | 불가 (QEMU 8.2 는 `if (machine->device_memory)` 블록 구조) |
| pci-hole-randomize (q35.c) | 1 | `-45,3` | 33 (include 순서 다름) | 불가 (include 순서가 다름) |
| pci-hole-randomize (q35.c) | 2 | `-200,8` | 200 (`q35_host_initfn`) | 불가 (`/* ... stock init ... */` 플레이스홀더) |
| pci-hole-randomize (pc.c) | 1 | `-45,1` | 25 (`#include "qemu/osdep.h"`) | A 값은 복구 가능, 하지만 `-F0` 불가 (아래 참조) |
| pci-hole-randomize (pc.c) | 2 | `-1800,7` | 1726 (`pc_machine_initfn`) | 불가 (`/* ... stock body ... */` 플레이스홀더) |

(2027-01-01: `pci-hole-randomize.patch` 는 QEMU 11.0.3 소스에 맞춰 다시 작성되어 `-F0` 로 적용된다. 위 표의 pci-hole 네 행은 이전 판 기준.)

### 구조적 걸림돌

본 패치들은 처음부터 **개념적 (conceptual) diff** 로 설계됨:

1. **엘리젼 마커**: `/* ... stock above-4G alias ... */`, `/* ... stock init ... */`, `/* ... stock body ... */` 같은 리터럴 플레이스홀더가 context 라인에 포함돼 있음 — 실제 소스에는 존재하지 않음.
2. **다줄 함수 호출**: QEMU 8.2 는 `memory_region_add_subregion_overlap(...)`, `e820_add_entry(x86ms->above_4g_mem_start, ..., E820_RAM)` 등이 2–4 줄로 분할됨. 패치는 단일 줄 포매팅 가정.
3. **버전 간 구조 차이**: `res_mem_end` 블록은 QEMU 8.2 에서 `if (machine->device_memory) { ... *val = cpu_to_le64(ROUND_UP(res_mem_end, 1 * GiB)); fw_cfg_add_file(fw_cfg, "etc/reserved-memory-end", val, sizeof(*val)); }` 형태 — 패치가 가정한 `if (res_mem_end) { fw_cfg_add_file(..., g_memdup2(&res_mem_end, ...), ...); }` 패턴과 완전히 다름.
4. **Include 순서 차이**: q35.c 에서 QEMU 8.2 는 `pc.h → q35.h → qdev-properties.h` 순서, 패치는 `qdev-properties.h → pc.h → q35.h` 가정.
5. **GNU patch 2.8.1 쿼크** (Git for Windows 포함): leading-only context (후행 context 없음) 가 있는 hunk 는 `-F0` 실패. 2개 이상의 leading context + 1개 trailing context 는 특정 조건에서 실패.

### R17 결론: `-F0` 적용은 **미래 R 로 연기**

본 패치들을 `-F0` 로 완벽히 적용되게 하려면 "A 값 수정 + body count 수정" 수준이 아닌
**각 hunk 의 context 와 변경 블록을 QEMU 8.2 (또는 11.0.3) 실제 소스에 맞춰 완전히 재작성**해야 함. 구체적으로:

- 모든 `/* ... stock ... */` 엘리젼 마커 제거 및 실제 context 포함
- QEMU 8.2 의 다줄 함수 호출 형식에 맞춰 context 재포매팅
- `res_mem_end` 블록은 완전히 새 패턴으로 재작성
- include 순서는 실제 소스에 맞춤
- 각 hunk 에 적절한 trailing context 추가 (GNU patch 2.8.1 쿼크 회피)

이는 `-F3` (fuzz=3) 로는 여전히 부분 적용 가능하므로 모듈 14 는 `-F3` 사용을 유지한다.
깨끗한 `-F0` 는 R18+ 에서 패치 **전면 재작성 (rewrite)** 과 함께 다룬다.

### R17 조사 결과물

- QEMU 8.2 트리: `scratchpad/r17-qemu-tree/` (확인된 파일: `hw/i386/pc.c`, `hw/pci-host/q35.c`, `hw/i386/e820_memory_layout.c`, `include/hw/i386/pc.h`)
- 각 hunk 검증 로그: `scratchpad/r17-work/*.patch` + `patch -p1 -F0 --dry-run` 결과
- `--fuzz=3` 로 부분 성공한 hunk: pci-hole-randomize q35.c hunk 1 (fuzz 3), pc.c hunk 1 (fuzz 1)
