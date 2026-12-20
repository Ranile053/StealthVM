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
  - MCFG ECAM base 하드코딩 (0xB0000000) 제거, env `STEALTHVM_ECAM_BASE` 로 override
  - pci-hole64 크기도 env `STEALTHVM_PCI_HOLE64_SIZE` (R5.1: power-of-2 {32,64,128} GiB)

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
