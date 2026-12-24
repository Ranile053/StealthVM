# patches/qemu-acpi/

QEMU-side patches that shape ACPI tables (FADT, DSDT, DMAR, IVRS, MCFG, MADT,
SRAT, HMAT, PPTT, BERT) and ACPI-adjacent device surfaces (fw_cfg, pcihp,
amd_iommu). Applied by `modules/09-qemu-acpi-hardening.sh` against a
freshly-extracted QEMU **11.0.3** source tree (`$STEALTHVM_PREFIX/build/qemu-acpi/qemu-11.0.3`).

**대상 QEMU 버전 / Target QEMU version**: 11.0.3 (`QEMU_ACPI_VERSION` 환경변수로
오버라이드 가능, 패치들의 `Integrator note:` 블록은 모두 11.0.3 라인 넘버에 정렬).

---

## Base layer: v1 is absent on purpose

이 디렉토리에는 `v1-*.patch` 파일이 없습니다. 이건 누락이 아니라 설계 결정입니다.

- **v1 (R1)** -- an earlier abandoned approach that tried to rewrite the
  `fw_cfg` vendor literal in place (`"QEMU"` -> `"QCOM"`). That was
  itself a detection vector (real Qualcomm firmware is ARM-only) and
  broke the SeaBIOS/OVMF probe contract that still looks for `"QEMU"`.
  See the preamble of `v2-cumulative.patch` for the full postmortem.
  **v1 was never shipped** -- it existed only in R1 drafts and is
  superseded by v2's runtime-override design (`fw_cfg_set_pio_signature`
  called by `spoof_acpi` **before** the first guest read).

- **v2-cumulative.patch (R5 D5)** is the **cumulative base** for this
  directory. It applies against vanilla QEMU 11.0.3 (optionally on top
  of the AutoVirt `Intel-v11.0.3.patch` third-party base; see below).
  It bundles what earlier drafts split as "v1 FADT/DSDT OEMID" +
  "v2 PM_TMR/MCFG coherence" + "v3 SMBIOS vendor passthrough" into one
  reviewable hunk, and adds the PIO-signature runtime hook.

- **Optional AutoVirt base** -- AutoVirt ships `Intel-v11.0.3.patch`
  under a third-party license that prevents direct inclusion here.
  Module 09's `apply_autovirt_base()` applies it automatically when
  either of these is present:
  - `patches/qemu-acpi/autovirt-base.patch` (drop-in file), or
  - `ACPI_AUTOVIRT_BASE_PATCH=/path/to/patch` env var.
  Absent either, module 09 logs a warning and continues; v2 may still
  apply cleanly against vanilla 11.0.3 if the AutoVirt-specific anchors
  aren't touched by v2's hunks (dry-run with `git apply --check` first).

운영자가 꼭 기억할 것: **v1은 존재하지 않습니다**. v2-cumulative가 R5 D5 시점의
전체 ACPI 베이스이고, v3-delta 이후 모든 패치는 그 위에 쌓입니다.

---

## Apply order (v2 -> v17)

Module 09 iterates `patches/qemu-acpi/*.patch` in alphanumeric filename order
and gates each patch on an orchestrator-written sentinel
(see `modules/09-qemu-acpi-hardening.sh` `gate_for` map).

| Patch                              | Round     | Gate sentinel            | 1-line summary |
|------------------------------------|-----------|--------------------------|----------------|
| `v2-cumulative.patch`              | R5 D5     | -- (always)              | fw_cfg PIO signature hook + FADT/DSDT/SMBIOS R1+R2 cumulative base. |
| `v3-delta.patch`                   | R5 D5     | -- (always)              | fw_cfg DMA 8-byte signature hook (symmetric with v2's PIO override). |
| `v4-iommu.patch`                   | R6.1 D3   | `iommu-env` (m18)        | DMAR Flags + RMRR + ATSR + AMD IVRS Type-1/4 range coverage from env. |
| `v5-dsdt-iommu.patch`              | R7 D2     | `iommu-env` (m18)        | DSDT `Device(IOMU/IOMX/PEHP)` nodes with vendor-correct `_CRS` MMIO. |
| `v6-pcihp-cleanup.patch`           | R8.1 D2b  | `.pcihp-cleanup-apply` (m22) | Strip QEMU's PCNT/_E01/S00..S1F pcihp AML; emit Intel RPxx statics. |
| `v7-madt-x2apic.patch`             | R10 D4    | `acpi-deep-env` (m31)    | MADT: suppress type-0 for x2APIC CPUs, use APIC-ID as ACPI UID. |
| `v8-srat-x2apic-affinity.patch`    | R10 D4    | `acpi-deep-env` (m31)    | SRAT type-2 x2APIC affinity + minimal HMAT stub for multi-die guests. |
| `v9-mcfg-base.patch`               | R10 D4    | `acpi-deep-env` (m31)    | MCFG base per chipset persona (consumer / W580 / Z790 / C621 / C741). |
| `v10-oem-uniformity.patch`         | R10 D4    | `acpi-deep-env` (m31)    | Replace per-table `BOCHS ` fallback with uniform host OEM-ID/Table-ID. |
| `v11-dmar-cap-mask.patch`          | R10 D4    | `acpi-deep-env` (m31)    | VT-d CAP/ECAP bits AND-masked to real PCH-gen or scalable-server silhouette. |
| `v12-bert-pptt.patch`              | R10 D4    | `acpi-deep-env` (m31)    | Emit BERT (48-byte header + GESB) + Intel 3-level PPTT. |
| `v12.5-env-helpers.patch`          | R13 D1    | `acpi-deep-env` (m31)    | New TU `hw/acpi/stealthvm.c` with env + HMAT/PPTT helpers used by v13-v17. |
| `v13-amd-srat-ccd.patch`           | R11 D4    | `.amd-acpi-apply` (m35)  | AMD per-CCD SRAT type-2 + DIMM memory affinity from `STEALTHVM_AMD_PROFILE`. |
| `v14-amd-hmat-ccd.patch`           | R11 D4    | `.amd-acpi-apply` (m35)  | AMD HMAT (MPDA + 4 SLLBI) + SLIT NxN matrix with Zen4 latency values. |
| `v15-amd-pptt.patch`               | R11 D4    | `.amd-acpi-apply` (m35)  | AMD 4-level PPTT (Package -> CCD -> CCX -> Core -> Thread) with L1/L2/L3. |
| `v16-ivrs-cap-mask.patch`          | R11 N4    | `.amd-acpi-apply` (m35)  | IVHD Type-10h Flags: `0x00` (QEMU tell) -> `0x5E` (real Zen4 silhouette). |
| `v17-amd-mcfg-ivrs.patch`          | R11 D4    | `.amd-acpi-apply` (m35)  | SP5/SP6 default MCFG base + `amd_iommu` BDF pinned to canonical `00:00.2`. |

게이트가 없는 두 패치(v2, v3)는 언제나 적용됩니다 -- 베이스 오버라이드라서
오케스트레이터 모듈을 안 돌려도 반드시 깔립니다. 게이트가 있는 패치는 해당
센티넬 파일(`/opt/stealthvm/iommu-env` 등)이 디스크에 있을 때만 적용됩니다.
센티넬이 없으면 "gated" 로 로그되고 스킵 -- 실패(skip)와는 구분됩니다.

---

## Templates

| File                          | Consumer                | Purpose |
|-------------------------------|-------------------------|---------|
| `fake_battery.dsl.tmpl`       | `scripts/acpi/spoof_acpi.sh` | EC0 `_BIX` battery SSDT with host-OEMID sentinel. |
| `spoofed_devices.dsl.tmpl`    | `scripts/acpi/spoof_acpi.sh` | Real-hardware PCI/EC device names (MCHC/PDRC/pcihp replacement). |

Both are copied to `$QEMU_DIR/patches/QEMU/` by module 09 and processed by
`spoof_acpi` after the C patches land. Sentinels (`__HOST_OEM_ID__` etc.)
are replaced with values derived from the running host's FACP/SMBIOS.

---

## Build (manual)

```sh
# Module 09 does this automatically; this block is for manual reproduction.
cd /opt/stealthvm/build/qemu-acpi/qemu-11.0.3

# 1. Optional AutoVirt base (third-party, not shipped here)
#    patch -p1 --forward < ../../../patches/qemu-acpi/autovirt-base.patch

# 2. StealthVM ACPI stack (v2 -> v17; module 09 does this in one loop)
for p in ../../../patches/qemu-acpi/v*.patch; do
    patch -p1 --forward --fuzz=3 < "$p"
done

# 3. Configure + build
./configure --target-list=x86_64-softmmu --prefix=/opt/stealthvm/qemu-acpi \
            --enable-kvm --enable-tpm --disable-werror
make -j"$(nproc)" && sudo make install
```

Point libvirt / `stealthvm.conf` at the built binary:
```sh
export STEALTHVM_QEMU_BIN=/opt/stealthvm/qemu-acpi/bin/qemu-system-x86_64
```

---

## Compatibility notes

- **QEMU 11.0.3** is the pinned upstream. 모든 `Integrator note:` 블록이
  이 버전의 라인 넘버에 맞춰져 있어, 다른 QEMU 메이저로 포팅하려면
  dry-run (`git apply --check`) 후 fuzz-3 적용 결과를 로그에서 확인해야
  합니다. 보통 v4/v5/v6의 `acpi-build.c` 앵커가 가장 먼저 틀어집니다.
- **QEMU 8.2 / 9.x / 10.x** -- untested. v12.5 helpers (new TU) land cleanly
  on any QEMU with the meson acpi source-set; v2/v3 PIO/DMA signature hooks
  depend on upstream `fw_cfg.c` keeping `FW_CFG_SIGNATURE` / `FW_CFG_DMA_SIGNATURE`
  constants, which have been stable since 2.x.
- **Vendor split**: v4/v5 cover both Intel VT-d and AMD-Vi via env;
  v7/v8/v9/v10/v11/v12 are Intel-persona-focused but no-op on AMD when
  the relevant env vars are unset; v13-v17 are AMD-only (gated on
  `STEALTHVM_AMD_PROFILE` presence).
- **Idempotency**: all patches are applied with `patch --forward`, so a
  second module 09 run logs `Reversed (or previously applied)` and
  reports `idempotent` instead of `skipped`.
- **v1 references in older docs**: the preamble of `v5-dsdt-iommu.patch`
  still names the historical chain `v1-fadt-oem -> v2-pm-mcfg -> v3-smbios-pass`.
  This is kept verbatim as part of the committed patch bytes (for audit
  reproducibility) and is **not** a live file reference. The real apply
  chain starts at `v2-cumulative.patch`.
