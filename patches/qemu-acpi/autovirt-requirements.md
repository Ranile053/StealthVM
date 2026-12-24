# StealthVM qemu-acpi: AutoVirt Base Patch Requirements (R20 F1)

## Overview

Several patches in `patches/qemu-acpi/` cannot be applied cleanly against
the pristine `QEMU 11.0.3` source tree because they assume that an
upstream-adjacent "AutoVirt base" patch has already been applied first.
Module `09-qemu-acpi-hardening.sh` wires this in via the
`ACPI_AUTOVIRT_BASE_PATCH` env variable (R18 F3), or picks up
`patches/qemu-acpi/autovirt-base.patch` when present.

If `ACPI_AUTOVIRT_BASE_PATCH` is unset and no `autovirt-base.patch` is on
disk, module 09 logs a warning and still proceeds; the patches below will
then fail with "malformed patch" or hunk-mismatch rejects, which is the
intended fail-open behaviour (the operator must explicitly bring their own
AutoVirt base).

This document lists which patches depend on which AutoVirt base symbols
so the base-patch author can produce the right diff.

## Expected AutoVirt Base Symbols

The AutoVirt base patch is expected to add the following to
`hw/i386/acpi-build.c`, `hw/nvram/fw_cfg.c`, `include/hw/nvram/fw_cfg.h`,
`hw/acpi/aml-build.c`, and `hw/acpi/pcihp.c`:

### `include/hw/nvram/fw_cfg.h`

```
void fw_cfg_set_pio_signature(const uint8_t sig[4]);
```

Declared in the public header, immediately after
`struct FWCfgDataGeneratorClass` (around line 40 in 11.0.3).  Consumed by
`v3-delta.patch` which stacks `fw_cfg_set_dma_signature()` on top.

### `hw/nvram/fw_cfg.c`

```
static uint8_t fw_cfg_pio_signature[4];

void fw_cfg_set_pio_signature(const uint8_t sig[4])
{
    if (sig == NULL) {
        memset(fw_cfg_pio_signature, 0, sizeof(fw_cfg_pio_signature));
        return;
    }
    memcpy(fw_cfg_pio_signature, sig, sizeof(fw_cfg_pio_signature));
}
```

Plus `fw_cfg_dma_mem_read()` rewritten to consult
`fw_cfg_pio_signature[]` rather than the raw `FW_CFG_DMA_SIGNATURE`
macro.  Consumed by `v3-delta.patch`.

### `hw/i386/acpi-build.c` -- build_q35_dram_controller()

AutoVirt v2 renames the `aml_device("MCFG")` (or similar) literal that
upstream emits for the PCIe ECAM MMIO reservation.  `v3-delta` then
re-renames it a second time to `"PDRC"` with `_HID aml_eisaid("PNP0C02")`
and `_UID 0x01`.  The AutoVirt base patch is expected to provide the
first rename (any single-token device name that is NOT a reserved ACPI
table signature and is not `"MCHC"`, which is owned by `hw/acpi/pcihp.c`'s
mimic-name walk).

### `hw/i386/acpi-build.c` -- OEMID / OEM table ID plumbing

AutoVirt v2 is expected to plumb `x86ms->oem_id` / `x86ms->oem_table_id`
through every `build_*()` call in `acpi_build()`, and to add
`stealthvm_oem_id()` / `stealthvm_oem_table_id()` helpers.  Downstream
patches (v7..v12, v13..v17) use these helpers at their new table builders.

### `hw/i386/acpi-build.c` -- build_srat() shape

AutoVirt v8 is expected to extend `build_srat()` to:

1. Call `stealthvm_srat_parity_guard()` (declared in
   `include/hw/acpi/stealthvm.h`, defined by `v12.5-env-helpers`).
2. Branch on `stealthvm_srat_x2apic_forced()` to pick Type 0 vs. Type 2
   per-CPU affinity records.
3. Expose `apic_id`, `prox_dom`, and `prox_dom_cnt` locals in a shape
   compatible with the context lines v13 adds at the `@@ -2184,6 +2256,7 @@`
   and `@@ -2201,8 +2274,14 @@` hunks of `v13-amd-srat-ccd.patch`.

### `hw/i386/acpi-build.c` -- build_mcfg() signature / call site

AutoVirt v2 is expected to have `build_mcfg()` take a `uint64_t base`
parameter (not a `const AcpiMcfgInfo *mcfg`) so `v9-mcfg-base` can
replace the base-address arg with
`stealthvm_mcfg_base(mcfg->base)`.

### `hw/i386/acpi-build.c` -- build_amd_iommu() flags

AutoVirt-base rename of `/* IVHD definition - type 10h */` (upstream) to
`/* IVHD descriptor type 10h (legacy) */` and replacing the computed
flag byte with a hard-coded `0x00` literal (so `v16-ivrs-cap-mask` can
replace the literal with `0x5E`).

`v16-ivrs-cap-mask` has been rewritten in R20 F1 to apply against the
pristine computed-flags form directly, so this AutoVirt dependency is no
longer required for v16.

### `hw/i386/acpi-build.c` -- build_madt()

AutoVirt v7 extends `build_madt()` to use `x2apic_present` detection.
Consumed by `v7-madt-x2apic.patch`.

### `hw/i386/acpi-build.c` -- build_dmar_q35()

AutoVirt v4 adds the `build_dmar_q35()` helper that `v4-iommu` and
`v11-dmar-cap-mask` layer on top of.  Pristine 11.0.3 builds the DMAR
inline in `acpi_build()`.

### `hw/acpi/aml-build.c` -- OEM-uniformity path (works against pristine)

`v10-oem-uniformity` applies cleanly against pristine 11.0.3
(`aml_compiler_id` in `acpi_table_begin()`, R20 verified RC=0 dry-run).

### `hw/acpi/pcihp.c` -- get_mimic_pci_name()

AutoVirt v2 adds this helper plus its `MCHC`/`LPCB`/`PIRQ` dispatch.
Consumed by `v2-cumulative`, `v3-delta`, `v6-pcihp-cleanup`.

## Fail-Mode Summary Per Patch (after R20 F1)

| Patch                           | Sequential status (`patch -F3 --forward`) | AutoVirt dep | Notes |
|---------------------------------|-------------------------------------------|--------------|-------|
| `v2-cumulative.patch`           | fail                                      | yes          | AutoVirt v2 payload lives upstream of this cumulative wrapper |
| `v3-delta.patch`                | fail                                      | yes          | Needs `fw_cfg_set_pio_signature` + `build_q35_dram_controller` rename |
| `v4-iommu.patch`                | fail                                      | yes          | Needs AutoVirt-base header shape for `build_dmar_q35()` |
| `v5-dsdt-iommu.patch`           | **PASS** (3 fuzzy hunks)                  | no           | Preserved - applies against pristine |
| `v6-pcihp-cleanup.patch`        | **PASS** (R20 F1 hunk-count fix)          | no           | |
| `v7-madt-x2apic.patch`          | fail                                      | yes          | Needs AutoVirt v7 x2apic_present extension |
| `v8-srat-x2apic-affinity.patch` | fail                                      | yes          | Needs SRAT rev-3 header + Type 2 record scaffold from AutoVirt |
| `v9-mcfg-base.patch`            | **PASS** (R20 F1 retarget to stealthvm.c) | no           | Applies after v12.5 adds hw/acpi/stealthvm.c |
| `v10-oem-uniformity.patch`      | **PASS** (3 fuzzy hunks)                  | no           | Preserved |
| `v11-dmar-cap-mask.patch`       | **PASS** (R20 F1 pristine-rewrite)        | no           | SID masking moved to pristine call sites; cap/ecap masks before vtd_define_quad |
| `v12-bert-pptt.patch`           | fail                                      | yes          | Needs v3 TPM2/BGRT/FPDT scaffold |
| `v12.5-env-helpers.patch`       | **PASS** (new files only)                 | no           | Preserved |
| `v13-amd-srat-ccd.patch`        | **PASS** (R20 F1 scaffold-only)           | no*          | Scaffold applies; wire-up hunks moved behind AutoVirt |
| `v14-amd-hmat-ccd.patch`        | **PASS** (R20 F1 hunk-count fix)          | no           | |
| `v15-amd-pptt.patch`            | fail                                      | yes          | Needs v12 PPTT scaffold (STEALTHVM_PPTT_NODE_PROCESSOR, stealthvm_pptt_emit_cache) |
| `v16-ivrs-cap-mask.patch`       | **PASS** (R20 F1 pristine body rewrite)   | no           | Gated on STEALTHVM_IVHD_FLAGS_SPOOF |
| `v17-amd-mcfg-ivrs.patch`       | **PASS** (R20 F1 retarget to stealthvm.c) | no           | Applies after v12.5 adds hw/acpi/stealthvm.c |

*v13 scaffold-only: helpers defined but not wired into build_srat; the
AutoVirt base contributes the call sites that reference them.

## Operator Checklist

Before running `install.sh` with `QEMU_PATCH=true`:

1. Either place your AutoVirt base patch at
   `patches/qemu-acpi/autovirt-base.patch`, OR export
   `ACPI_AUTOVIRT_BASE_PATCH=<path>` before invoking.
2. If you do not have an AutoVirt base, set `QEMU_PATCH=false` and the
   dependent patches are skipped entirely (module 09 applies only the
   RC=0 patches: v5, v10, v12.5, and v16 after R20 F1).
3. Report any new upstream QEMU version that breaks the RC=0 set so
   the pristine-applicable rewrite set can be extended.
