# StealthVM qemu-acpi: AutoVirt Base Patch Requirements (R20 F1 / R22 F1 / R23 F1..F5 / R24 F1 / R24 F6 / R25 F5)

> **Status (R23 F1..F5):** R21 F1 produced `patches/qemu-acpi/autovirt-base.patch`
> to the symbol contract below, and module 09 ships it repo-local.  R22 F1
> deleted `v2-cumulative.patch`: every hunk it carried is a strict subset of
> the shipped base.  R23 F1..F5 then rewrote the five remaining
> AutoVirt-base-dependent patches (v3, v7, v8, v12, v15) to apply cleanly
> against `autovirt-base.patch + pristine QEMU 11.0.3` AND to compile against
> the same tree (the R23 F6 pristine-symbol static gate catches
> apply-clean / compile-broken drift before `make` is ever invoked).  With
> R23 the shipped base + the 15 scored v* patches apply as a full chain in
> module-09 glob order; `sort -V` numeric-order verification initially
> reported 13/15 PASS (up from the R22 baseline of 8/15; the two remaining
> FAILs were v9 and v17, which need the env-helpers patch applied first
> because they patch the TU it creates).  R24 F1 subsequently renamed
> `v12.5-env-helpers.patch` to `v12a-env-helpers.patch`, and R24 F6
> renamed `v9-mcfg-base.patch` to `v12b-mcfg-base.patch`, so every
> collation (`sort`, `sort -V`, module-09 glob) places both consumer
> files after the helper and both flipped to PASS; the chain is now
> 15/15 under every collation.  This file therefore remains the
> **design record** of
> what the shipped base provides and why; the "Deferred-to-R23 rescue work"
> block at the bottom records what R23 landed and what moved to R24.
> An operator can still substitute the genuine third-party AutoVirt diff via
> `ACPI_AUTOVIRT_BASE_PATCH`; see `README.md` ("AutoVirt base") for precedence.
>
> **Status (R25 F5):** R25 F4's new `check-qemu-patch-apply-idempotent.sh`
> gate found that six existing patches (`v5-dsdt-iommu`, `v6-pcihp-cleanup`,
> `v12b-mcfg-base`, `v13-amd-srat-ccd`, `v15-amd-pptt`, `v17-amd-mcfg-ivrs`)
> have at least one hunk whose pre-image context is repeated elsewhere in the
> target file closely enough that `patch -F3 --forward` re-anchors against the
> duplicate on re-apply -- silently doubling struct members, ACPI table entries,
> or DSDT/SRAT/PPTT/IVRS bytes.  R25 F5 adds an entry-level
> `.autovirt-applied` sentinel check to `apply_stealthvm_acpi()` in
> `modules/09-qemu-acpi-hardening.sh`: the function short-circuits on any
> re-invocation before the per-patch `--fuzz=3` loop runs, so the six baseline
> patches cannot double-apply in production.  The sentinel path is
> `$qemu_src/.autovirt-applied` (regular file, created by `touch` at the
> end of the function; R25 F5 also fixed a `-d` -> `-f` typo in
> `fetch_qemu_source()` at module line 55 that made the earlier check
> always evaluate false).  Operators who deliberately want to re-apply
> must `rm $QEMU_DIR/.autovirt-applied` first; the module log line now
> documents the override path.  The six patches themselves remain on the
> R26 deferment list for a proper context-uniqueness rewrite that removes
> them from `BASELINE_DOUBLE_APPLY`.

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
   `include/hw/acpi/stealthvm.h`, defined by `v12a-env-helpers` --
   renamed from `v12.5-env-helpers` in R24 F1).
2. Branch on `stealthvm_srat_x2apic_forced()` to pick Type 0 vs. Type 2
   per-CPU affinity records.
3. Expose `apic_id`, `prox_dom`, and `prox_dom_cnt` locals in a shape
   compatible with the context lines v13 adds at the `@@ -2184,6 +2256,7 @@`
   and `@@ -2201,8 +2274,14 @@` hunks of `v13-amd-srat-ccd.patch`.

### `hw/i386/acpi-build.c` -- build_mcfg() signature / call site

AutoVirt v2 is expected to have `build_mcfg()` take a `uint64_t base`
parameter (not a `const AcpiMcfgInfo *mcfg`) so `v12b-mcfg-base` can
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

## Fail-Mode Summary Per Patch (after R23 F1..F5)

R22 F1 note (carried): `v2-cumulative.patch` was deleted from the tree because
its entire payload became a strict subset of the shipped
`autovirt-base.patch`.  The "/15" scored denominator below replaces R20/R21's
"/16".

R23 F1..F5 update (R24 F1 + F6 postscript): the five AutoVirt-base-dependent
patches that R22 F4 deferred have been rewritten against pristine QEMU
11.0.3 + the shipped base.  Every "fail" row in the R22 table flipped
to **PASS**; at R23 landing v9 and v17 still FAILed under a strict
`sort -V` numeric harness (because it placed `v12.5` after v9 / v17),
R24 F1 renamed the helper to `v12a-env-helpers.patch`, then R24 F6
renamed `v9-mcfg-base.patch` to `v12b-mcfg-base.patch` so both
consumer files sort between `v12` and `v13` in every collation (`sort`
and `sort -V` now agree 16/16). The AutoVirt-dep column records the
original dependency and whether R23 preserved, inlined, or dropped it.

| Patch                           | Base-applied status (`patch -F3 --forward`) | Original AutoVirt dep | Notes |
|---------------------------------|---------------------------------------------|-----------------------|-------|
| `v3-delta.patch`                | **PASS** (R23 F1 rewrite)                   | yes (preserved)       | R23 F1: hunk headers re-anchored to post-base `fw_cfg.h` L113 + `fw_cfg.c` L86; four hunks subsumed by `autovirt-base.patch` dropped (PDRC rename, WAET re-emit that would duplicate pristine `build_waet()`, pcihp comment refresh). Five hunks remain: fw_cfg DMA sig prototype, DMA sig helper, fw_cfg snapshot rewrite, TPM2/BGRT/SRAT/SLIT/FPDT helper block, table-emission block. |
| `v4-iommu.patch`                | **PASS** (R21 F2 rewrite)                   | yes (preserved)       | R21 rewrite against pristine via F2 inline pattern; no R23 change. |
| `v5-dsdt-iommu.patch`           | **PASS** (3 fuzzy hunks)                    | no                    | Preserved - applies against pristine |
| `v6-pcihp-cleanup.patch`        | **PASS** (R20 F1 hunk-count fix)            | no                    | |
| `v7-madt-x2apic.patch`          | **PASS** (R23 F2 rewrite)                   | yes (API-preserving)  | R23 F2: dropped bogus `#include <stdlib.h>` hunk + stale MADT-body hunk that edited a `build_madt()` the local TU does not carry. Stealthvm helper + `STEALTHVM_MADT_TYPE_*` macros land local to `hw/i386/acpi-build.c`; a compile-time reference threaded through pristine `acpi_build_madt_standalone()` keeps `-Wunused-function` silent under `-Werror`. Per-CPU type-0 suppression against `hw/acpi/x86.c` moved to R24 (see release notes). |
| `v8-srat-x2apic-affinity.patch` | **PASS** (R23 F3 rewrite)                   | yes (rewritten)       | R23 F3: all three hunks re-anchored to pristine 11.0.3 line ranges; helpers + `stealthvm_build_hmat_stub` land before `build_srat` comment header; the x2APIC-affinity loop lands inside `build_srat` just before `acpi_table_end`; synthetic HMAT call piggy-backs on the pre-existing `if (machine->numa_state->num_nodes)` guard. Every `x86ms->smp.*` rewritten to `machine->smp.*`. |
| `v12b-mcfg-base.patch`          | **PASS** (R20 F1 retarget to stealthvm.c; R24 F6 rename) | no                    | Applies after the env-helpers patch creates `hw/acpi/stealthvm.c`. Historically shipped as `v9-mcfg-base.patch`; R23 strict `sort -V` placed `v9` before the helper (named `v12.5` then) and the hunk failed because `stealthvm.c` did not exist yet. R24 F1 flipped the helper to `v12a` and R24 F6 flipped this patch to `v12b-mcfg-base.patch` so both filenames sort between `v12-bert-pptt` and `v13-amd-srat-ccd` in every collation. |
| `v10-oem-uniformity.patch`      | **PASS** (3 fuzzy hunks)                    | no                    | Preserved |
| `v11-dmar-cap-mask.patch`       | **PASS** (R20 F1 pristine-rewrite)          | no                    | SID masking moved to pristine call sites; cap/ecap masks before vtd_define_quad |
| `v12-bert-pptt.patch`           | **PASS** (R23 F4 rewrite)                   | yes (rewritten)       | R23 F4: hunk 1 re-anchored to the `/* Intel VT-d */` comment block immediately before `build_dmar_q35()`; `stealthvm_build_pptt` signature changed from `X86MachineState *x86ms` to `MachineState *ms`; every `x86ms->smp.*` rewritten to `ms->smp.*`. Hunk 2's post-context is now the pristine `if (object_dynamic_cast(OBJECT(iommu), TYPE_AMD_IOMMU_DEVICE))` dispatch -- the R10 version used `acpi_has_iommu()` and `x86_iommu_get_type()`, both imagined symbols pristine 11.0.3 does not carry. |
| `v12a-env-helpers.patch`        | **PASS** (new files only)                   | no                    | Preserved.  R24 F1 renamed from `v12.5-env-helpers.patch` so the filename sorts before `v9`/`v17` under both glob and `sort -V`. |
| `v13-amd-srat-ccd.patch`        | **PASS** (R20 F1 scaffold-only)             | no*                   | Scaffold applies; wire-up hunks moved behind AutoVirt |
| `v14-amd-hmat-ccd.patch`        | **PASS** (R20 F1 hunk-count fix)            | no                    | |
| `v15-amd-pptt.patch`            | **PASS** (R23 F5 rewrite)                   | yes (inlined)         | R23 F5: BUNDLE strategy inlines three TU-local `static` helpers (`stealthvm_v15_env_u32`, `stealthvm_v15_pptt_cache`, `stealthvm_build_amd_pptt`) into hunk 1 and the env-gate check via `getenv()` into hunk 2. Nine previously-stale symbols (`stealthvm_pptt_emit_cache`, `stealthvm_env_u32`, `stealthvm_amd_ccd_count`, `stealthvm_amd_cores_per_ccd`, `stealthvm_env_flag`, `stealthvm_amd_profile_set`, `STEALTHVM_PPTT_NODE_PROCESSOR`, `stealthvm_build_pptt`, `stealthvm_build_bert`) are gone; `STEALTHVM_PPTT_NODE_PROCESSOR` replaced by the literal byte `0` (ACPI 6.5 Processor Hierarchy Node Type). |
| `v16-ivrs-cap-mask.patch`       | **PASS** (R20 F1 pristine body rewrite)     | no                    | Gated on STEALTHVM_IVHD_FLAGS_SPOOF |
| `v17-amd-mcfg-ivrs.patch`       | **PASS** (R20 F1 retarget to stealthvm.c)   | no                    | Applies after the env-helpers patch adds `hw/acpi/stealthvm.c`. Had the same strict-numeric-order caveat as v9 at R23 landing; the R24 F1 helper rename (`v12.5` -> `v12a`) made this row PASS under both module-09 glob and `sort -V`. |

*v13 scaffold-only: helpers defined but not wired into build_srat; the
AutoVirt base contributes the call sites that reference them.

## Deferred-to-R23 rescue work -- R23 F1..F5 outcome

The R22 scope review classified two AutoVirt-dependent patches as "small
rescue" candidates (v3-delta, v15-amd-pptt) and left the remaining three
(v7, v8, v12) as explicit backlog items.  R23 landed all five rewrites;
the outcome of each R22 F4 design note is recorded below.

1. **`v3-delta.patch` rescue (R23 F1) -- LANDED.**  R23 F1 re-anchored
   hunk headers against the shipped base's offsets exactly as the R22
   design note specified: the DMA-signature hook
   (`fw_cfg_set_dma_signature`) now lands next to the PIO one at
   `fw_cfg.h` line 113 and `fw_cfg.c` line 86 (not `line 40` / `line 82`
   where v2-cumulative had anchored them).  Four hunks were dropped as
   strictly subsumed by `autovirt-base.patch` (the PDRC rename hunk --
   the base already carries it; the WAET re-emit hunk -- pristine
   `build_waet()` already emits the same 0x00000002 flags; the two
   `.dsl` rename stanzas -- targeted the stealthvm-pr tree rather than
   the QEMU source tree; and a comment refresh in `pcihp.c`
   `get_mimic_pci_name()` whose autovirt-base shorter comment is
   functionally correct).  Five hunks remain with the original intent
   preserved.

2. **`v15-amd-pptt.patch` rescue (R23 F5) -- LANDED, with a different
   strategy.**  The R22 design note proposed hoisting the v12 PPTT
   scaffold into `autovirt-base.patch`.  R23 F5 chose the BUNDLE
   alternative instead: inline three TU-local `static` helpers
   (`stealthvm_v15_env_u32`, `stealthvm_v15_pptt_cache`,
   `stealthvm_build_amd_pptt`) into v15's hunk 1 and the env-gate check
   via `getenv()` into hunk 2.  Advantages of BUNDLE over hoist: v15
   became fully self-contained (zero cross-patch symbol dependency on
   v12, v12.5, or v13); the `autovirt-base.patch` surface area did not
   grow; the nine previously-stale symbols
   (`stealthvm_pptt_emit_cache`, `stealthvm_env_u32`,
   `stealthvm_amd_ccd_count`, `stealthvm_amd_cores_per_ccd`,
   `stealthvm_env_flag`, `stealthvm_amd_profile_set`,
   `STEALTHVM_PPTT_NODE_PROCESSOR`, `stealthvm_build_pptt`,
   `stealthvm_build_bert`) were removed outright rather than routed
   through a scaffold layer.  `STEALTHVM_PPTT_NODE_PROCESSOR` was
   replaced by the literal byte `0` (ACPI 6.5 Processor Hierarchy Node
   Type) at every emission site.

3. **`v7-madt-x2apic.patch` rescue (R23 F2) -- LANDED, API-preserving.**
   R23 F2 dropped the bogus `#include <stdlib.h>` hunk (`g_getenv` is
   glib, already pulled in by `osdep.h`) and the stale body hunk that
   tried to edit a local `build_madt()` the real pristine tree does
   not carry (the per-CPU MADT loop lives in `hw/acpi/x86.c`, outside
   the acpi-build.c TU).  The stealthvm helper +
   `STEALTHVM_MADT_TYPE_*` macros now land local to
   `hw/i386/acpi-build.c`; a compile-time reference threaded through
   the pristine `acpi_build_madt_standalone()` wrapper keeps
   `-Wunused-function` silent under `-Werror`.  The per-CPU type-0
   suppression against `hw/acpi/x86.c` is explicitly R24 scope.

4. **`v8-srat-x2apic-affinity.patch` rescue (R23 F3) -- LANDED.**
   R23 F3 re-anchored all three hunks to pristine 11.0.3 line ranges.
   The helpers + `stealthvm_build_hmat_stub` land before `build_srat`'s
   ACPI-spec comment header; the x2APIC-affinity emission loop lands
   inside `build_srat` just before `acpi_table_end`, reusing the
   pre-existing `const CPUArchIdList *apic_ids` + `int i` locals; the
   synthetic HMAT call is piggy-backed on the pre-existing
   `if (machine->numa_state->num_nodes)` guard immediately after the
   upstream `build_hmat()` call.  Every `x86ms->smp.*` reference was
   rewritten to `machine->smp.*` (`MachineState->smp` exists in
   pristine; the alternative does not).

5. **`v12-bert-pptt.patch` rescue (R23 F4) -- LANDED.**  R23 F4
   re-anchored hunk 1 to the `/* Intel VT-d */` comment block
   immediately before `build_dmar_q35()` (the R10 version pretended
   there was a local `build_mcfg()` body at pristine ~2470; pristine
   declares `build_mcfg` externally and has no local body).  The
   `stealthvm_build_pptt` signature was changed from
   `X86MachineState *x86ms` to `MachineState *ms`, and every
   `x86ms->smp.*` reference became `ms->smp.*`
   (`X86MachineState` has no `.smp` sub-struct in pristine).  Hunk 2's
   post-context is now the pristine
   `if (object_dynamic_cast(OBJECT(iommu), TYPE_AMD_IOMMU_DEVICE))`
   dispatch -- the R10 version used `acpi_has_iommu()` and
   `x86_iommu_get_type()`, neither of which exists in pristine QEMU
   11.0.3 (both were imagined symbols; this is the exact R21 regression
   class the new R23 F6 static gate catches).

### R23 F6 regression firewall

To prevent the apply-clean / compile-broken class from recurring,
R23 F6 added `tests/check-qemu-patch-pristine-symbols.sh`.  The gate
scans every `+line` of `patches/qemu-acpi/{v*.patch, autovirt-base.patch}`
for field accesses `x->Y` and function calls `Y(`, drops the
`stealthvm_*` namespace plus a built-in C / libc / glib / QEMU
cross-TU whitelist, and reports any identifier that does not exist
in the pinned R19 tree-wide snapshot of QEMU 11.0.3.  CI-safe
self-skip when the snapshot is not reachable; hard fail otherwise.
`install.sh --self-check` runs it unconditionally alongside the KVM
symbol-collision checker (R19 F7 / R20 F6 S6) and the QEMU hunk-count
checker (R20 F6).  See `docs/kvm-build-validation.md` section
"QEMU patch set -- pristine-symbol static gate (R23 F6)" for the
per-identifier algorithm and the whitelist contents.

### R24 status overlay

R24 added two further static gates that `install.sh --self-check`
runs alongside the R23 F6 pristine-symbol gate:

- **R24 F3 env-collisions gate**
  (`tests/check-stealthvm-env-collisions.sh`) -- scans
  `patches/qemu-acpi/v*.patch` for `STEALTHVM_*` env consumption
  and cross-references against `stealthvm.conf.example` + the
  `patches/qemu-acpi/README.md` env-vars table. Mandatory tree-free
  tier. Current tree: 0 collisions, 11 `UNDOCUMENTED_ENV` findings
  against the R23 corpus (the `STEALTHVM_AMD_HMAT_*` family + the
  single `STEALTHVM_HMAT` consumed by the helper). The vars
  themselves pre-date R24; the gate surfaces them. Closing them
  out in `stealthvm.conf.example` / this README is **R25 F1**
  scope.

- **R24 F4 apply-order gate**
  (`tests/check-qemu-apply-order.sh`) -- patches a pristine tree
  twice (plain `sort` / glob and `sort -V` / numeric) and compares
  per-patch outcomes. Optional dynamic tier under the same
  `QEMU_ACPI_VERIFY_TREE` env gate as the chain-apply smoke.
  Current tree (R24 F6 shipped): `sort` PASS=16, `sort -V` PASS=16
  (both collations align now that `v9-mcfg-base.patch` has been
  renamed to `v12b-mcfg-base.patch`; the hunk no longer predates
  the `hw/acpi/stealthvm.c` TU that `v12a-env-helpers.patch`
  creates). Gate RC=0 under both collations.

R24 F1 also renamed `v12.5-env-helpers.patch` to
`v12a-env-helpers.patch`; see `patches/qemu-acpi/README.md` R24 F1
notes for the collation reasoning. R24 F2 raised
`tests/check-qemu-acpi-chain.sh`'s default `MIN_PASS` from 12 to 15
to track R23's full observed baseline. R24 F7 (inline fix) documented
the 10 `STEALTHVM_AMD_HMAT_*` env vars in `stealthvm.conf.example`
so the env-collisions gate reports RC=0 on the shipped tree.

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
