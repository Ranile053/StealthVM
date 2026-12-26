# StealthVM qemu-acpi: AutoVirt Base Patch Requirements (R20 F1 / R22 F1)

> **Status (R22 F1):** R21 F1 produced `patches/qemu-acpi/autovirt-base.patch`
> to the symbol contract below, and module 09 ships it repo-local.  R22 F1
> deleted `v2-cumulative.patch`: every hunk it carried is a strict subset of
> the shipped base, and keeping it caused duplicate C declarations
> (`fw_cfg_set_pio_signature` defined in both at different line numbers) and
> ACPI device-name collisions (`DRAC` / `PDRC` fighting for the MCFG
> reservation device role).  This file therefore remains the **design record**
> of what the shipped base provides and why -- no longer an open TODO for a
> future base-patch author, and no longer paired with a v2 wrapper.  An
> operator can still substitute the genuine third-party AutoVirt diff via
> `ACPI_AUTOVIRT_BASE_PATCH`; see `README.md` ("AutoVirt base") for precedence.

## Overview

Several patches in `patches/qemu-acpi/` cannot be applied cleanly against
the pristine `QEMU 11.0.3` source tree because they assume that an
upstream-adjacent "AutoVirt base" patch has already been applied first.
Module `09-qemu-acpi-hardening.sh` wires this in via the
`ACPI_AUTOVIRT_BASE_PATCH` env variable (R18 F3), or picks up
`patches/qemu-acpi/autovirt-base.patch` when present.

With the repo-local `autovirt-base.patch` now shipped (R21 F1), the default
install applies the base automatically. Only if an operator deletes that file
*and* leaves `ACPI_AUTOVIRT_BASE_PATCH` unset does module 09 log a warning and
proceed base-less; the AutoVirt-dependent patches below then fail with
"malformed patch" or hunk-mismatch rejects -- the intended fail-open behaviour
for a base-less tree.

This document lists which patches depend on which AutoVirt base symbols. It was
originally the spec the base-patch author built to; it is now the design record
of what the shipped `autovirt-base.patch` provides.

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

## Fail-Mode Summary Per Patch (after R22 F1)

R22 F1 note: `v2-cumulative.patch` was deleted from the tree because its entire
payload became a strict subset of the shipped `autovirt-base.patch`.  The
"/15" scored denominator below replaces R20/R21's "/16".

| Patch                           | Sequential status (`patch -F3 --forward`) | AutoVirt dep | Notes |
|---------------------------------|-------------------------------------------|--------------|-------|
| `v3-delta.patch`                | fail                                      | yes          | Needs `fw_cfg_set_pio_signature` + `build_q35_dram_controller` rename (both in `autovirt-base.patch`).  R22 F4: deferred to R23 -- v3's hunk contexts still anchor at the old `v2-cumulative` offsets (line 40 vs base's line 97); the rebase touches every hunk header and is larger than R22's surgical bar. |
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
| `v15-amd-pptt.patch`            | fail                                      | yes          | Needs v12 PPTT scaffold (`STEALTHVM_PPTT_NODE_PROCESSOR`, `stealthvm_pptt_emit_cache`).  R22 F4: deferred to R23 -- the clean rescue is to land the v12 PPTT scaffold inside `autovirt-base.patch` so v15's hunk-2 context resolves against the base; that is a v12-sized scaffold change rather than a surgical one-liner. |
| `v16-ivrs-cap-mask.patch`       | **PASS** (R20 F1 pristine body rewrite)   | no           | Gated on STEALTHVM_IVHD_FLAGS_SPOOF |
| `v17-amd-mcfg-ivrs.patch`       | **PASS** (R20 F1 retarget to stealthvm.c) | no           | Applies after v12.5 adds hw/acpi/stealthvm.c |

*v13 scaffold-only: helpers defined but not wired into build_srat; the
AutoVirt base contributes the call sites that reference them.

## Deferred-to-R23 rescue work (R22 F4)

The R22 scope review classified two AutoVirt-dependent patches as "small
rescue" candidates -- they could in principle be rebased against the shipped
`autovirt-base.patch` instead of relying on still-missing upstream AutoVirt
hunks.  Neither rescue fits inside R22 F4's "surgical one-liner" bar, so both
are explicitly deferred to R23.  The rescue strategy for each, recorded here
as the R22 F4 design note:

1. **`v3-delta.patch` rescue (R23).**  The patch's first two hunks still
   anchor at the `v2-cumulative.patch` offsets (`fw_cfg.h` line 40,
   `fw_cfg.c` line 82) -- that is where v2-cumulative added
   `fw_cfg_set_pio_signature`.  R21's `autovirt-base.patch` moved the hook
   to `fw_cfg.h` line 97 and `fw_cfg.c` line 82 (post `FW_CFG_DMA_CTL_*`
   macros), so after R22 F1 v3-delta's unified-diff headers no longer match
   the shipped base.  The R23 rescue is a mechanical rebase: re-cut
   v3-delta's hunk headers against the post-base file layout so its DMA-
   signature hook (`fw_cfg_set_dma_signature`) lands next to the PIO one.
   No semantic change; it is an offset refresh.
2. **`v15-amd-pptt.patch` rescue (R23).**  v15's hunk 2 at `acpi_build()`
   references `STEALTHVM_PPTT_NODE_PROCESSOR` and
   `stealthvm_pptt_emit_cache` -- helpers whose Intel scaffold lives in
   `v12-bert-pptt.patch`, which is itself AutoVirt-base-dependent.  The
   clean rescue is to hoist the v12 PPTT scaffold (the
   `STEALTHVM_PPTT_NODE_*` enum, `stealthvm_pptt_emit_cache()` definition,
   and the BERT / PPTT `acpi_add_table` wiring) into `autovirt-base.patch`,
   which already carries the OEM-id and `aml-build.c` groundwork.  Once the
   base provides those symbols, v15's hunk-2 context resolves without
   touching v15 itself.  This is a v12-sized scaffold edit, not a surgical
   one, so it is explicitly a v12-and-v15 bundle for R23.

R22 F4 made no patch-body changes for either rescue; the scope-review
`YES_SMALL` label was relative to a *post-R22* workload estimate, not the
within-R22 surgical bar.

## Operator Checklist

Before running `install.sh` with `QEMU_PATCH=true`:

1. Default: nothing to do -- the shipped `patches/qemu-acpi/autovirt-base.patch`
   (R21 F1) is applied automatically. To substitute your own AutoVirt diff,
   export `ACPI_AUTOVIRT_BASE_PATCH=<path>` (it takes precedence) before invoking.
2. The base now ships by default; you only opt out deliberately. To build with
   no AutoVirt base, remove the repo-local `autovirt-base.patch` and leave
   `ACPI_AUTOVIRT_BASE_PATCH` unset -- module 09 then applies only the base-less
   RC=0 patches (the `no` rows in the table above) and the AutoVirt-dependent
   ones fail-open. To skip C-side QEMU patching entirely, set `QEMU_PATCH=false`.
3. Report any new upstream QEMU version that breaks the RC=0 set so
   the pristine-applicable rewrite set can be extended.
