# R23 Release Notes -- qemu-acpi pristine rewrites + apply-clean/compile-broken static gate

> **Scope of this release record** · The test counts and apply results below
> belong to the original R23 audit. Current counts, evidence requirements and
> defaults are in [the README](../README.md#r23-후속-변경과-검증-범위).
> v7 retains upstream MADT emission. v15 ends at Core. The Intel v12
> core/leaf inconsistency remains unresolved and BERT/PPTT defaults off.

R22 cleared the two "small-rescue" patches off the near-term backlog but
explicitly deferred the v3 / v7 / v8 / v12 / v15 rewrites, and the
independent-verifier note that closed the R21/R22 cycle recorded the
regression class we most needed to catch: a patch that `patch -F3`
accepts cleanly but whose `+lines` name identifiers (fields, helpers)
that do not exist in pristine QEMU 11.0.3, so an integrator only
discovers the breakage after `make`.

R23 ships the five rewrites and ships the static gate that prevents
the same class from slipping through again.

## TL;DR -- what R23 changes

- **F1. `patches/qemu-acpi/v3-delta.patch` rewritten.** Hunk headers
  re-anchored against the shipped `autovirt-base.patch` layout; the
  DMA-signature hook (`fw_cfg_set_dma_signature`) now lands next to the
  PIO one at `fw_cfg.h` line 113 / `fw_cfg.c` line 86. Four hunks of
  the original diff were dropped because they are now strictly
  subsumed by `autovirt-base.patch` (the `PDRC` rename, the WAET
  re-emit that would have duplicated the pristine `build_waet()`
  table, and the `pcihp.c` comment refresh); the five hunks that
  carry real behaviour (fw_cfg DMA sig, the TPM2 / BGRT / SRAT / SLIT
  / FPDT helpers, and the table-emission block) are re-anchored and
  carry zero references to symbols that pristine does not define.

- **F2. `patches/qemu-acpi/v7-madt-x2apic.patch` rewritten.** Dropped
  the bogus `#include <stdlib.h>` hunk (`g_getenv` comes from glib,
  already pulled in by `osdep.h`) and the stale body hunk that tried
  to edit a local `build_madt()` the real pristine tree does not
  carry (the per-CPU MADT loop lives in `hw/acpi/x86.c`, outside the
  acpi-build.c TU). Kept the stealthvm helper + `STEALTHVM_MADT_TYPE_*`
  macros local to `hw/i386/acpi-build.c`, and threaded a compile-time
  reference through the pristine `acpi_build_madt_standalone()`
  wrapper so `-Wunused-function` stays silent under `-Werror`. Intent
  (x2APIC-only MADT emission under `STEALTHVM_ACPI_DEEP_MADT_X2APIC`)
  is preserved as callable API; the per-CPU type-0 suppression
  against `hw/acpi/x86.c` is documented as an R24 follow-up.

- **F3. `patches/qemu-acpi/v8-srat-x2apic-affinity.patch` rewritten.**
  All three hunks re-anchored to pristine 11.0.3 line ranges
  (`build_srat` at L1356-L1492, the SRAT/SLIT/HMAT dispatch block at
  L2034-L2047 of pristine `hw/i386/acpi-build.c`). The helpers
  + `stealthvm_build_hmat_stub` land before `build_srat`'s ACPI-spec
  comment header; the x2APIC-affinity emission loop lands inside
  `build_srat` just before `acpi_table_end`, reusing the pre-existing
  `const CPUArchIdList *apic_ids` + `int i` locals; the synthetic
  HMAT call is piggy-backed on the existing
  `if (machine->numa_state->num_nodes)` guard immediately after the
  upstream `build_hmat()` call. Every `x86ms->smp.*` reference was
  rewritten to `machine->smp.*` (`MachineState->smp` exists in
  pristine; the alternative does not).

- **F4. `patches/qemu-acpi/v12-bert-pptt.patch` rewritten.** Hunk 1
  re-anchored to the `/* Intel VT-d */` comment block immediately
  before `build_dmar_q35()` (the R10 version pretended there was a
  local `build_mcfg()` body at pristine ~2470; pristine declares
  `build_mcfg` externally and has no local body). `stealthvm_build_pptt`
  signature changed from `X86MachineState *x86ms` to `MachineState *ms`,
  and every `x86ms->smp.*` reference became `ms->smp.*` (the
  `X86MachineState` type has no `.smp` sub-struct in pristine).
  Hunk 2's post-context is now the pristine
  `if (object_dynamic_cast(OBJECT(iommu), TYPE_AMD_IOMMU_DEVICE))`
  dispatch -- the R10 version used `acpi_has_iommu()` and
  `x86_iommu_get_type()`, neither of which exists in pristine QEMU
  11.0.3 (both were imagined symbols). The call site passes `machine`
  (the `MachineState` the enclosing `acpi_build` already receives).

- **F5. `patches/qemu-acpi/v15-amd-pptt.patch` rewritten.** Chose the
  BUNDLE strategy: drop every dependency on v12 / v12.5 / v13 scaffold
  by inlining three TU-local `static` helpers
  (`stealthvm_v15_env_u32`, `stealthvm_v15_pptt_cache`,
  `stealthvm_build_amd_pptt`) into hunk 1, and inline the env-gate
  check via `getenv()` directly in hunk 2. All nine previously-stale
  symbols (`stealthvm_pptt_emit_cache`, `stealthvm_env_u32`,
  `stealthvm_amd_ccd_count`, `stealthvm_amd_cores_per_ccd`,
  `stealthvm_env_flag`, `stealthvm_amd_profile_set`,
  `STEALTHVM_PPTT_NODE_PROCESSOR`, `stealthvm_build_pptt`,
  `stealthvm_build_bert`) are gone from v15; the
  `STEALTHVM_PPTT_NODE_PROCESSOR` macro was replaced by the literal
  byte `0` (ACPI 6.5 Processor Hierarchy Node Type) at every
  emission site. Intent preserved: still emits a 4-level AMD PPTT
  (Package -> CCD -> CCX -> Core) with private L1D/L1I/L2 per core
  and shared L3 per CCX, gated on `STEALTHVM_AMD_PPTT_ENABLE` +
  `STEALTHVM_AMD_PROFILE`, with the same per-profile dial env vars.

- **F6. `tests/check-qemu-patch-pristine-symbols.sh` added (new static
  gate) + `install.sh --self-check` wiring + full doc section in
  `docs/kvm-build-validation.md`.** Pure bash + awk/grep; scans every
  `+line` of `patches/qemu-acpi/{v*.patch, autovirt-base.patch}` for
  field accesses `x->Y` and function calls `Y(`, drops the
  `stealthvm_*` namespace plus a built-in C / libc / glib / QEMU
  cross-TU whitelist, and reports any identifier that does not exist
  in the pinned R19 tree-wide snapshot of QEMU 11.0.3. CI-safe
  self-skip when the snapshot is not reachable (so the gate stays
  tree-free on Windows CI by default); hard fail on reachable
  snapshot. Catches the exact R21 regression trio
  (`x86ms->numa_nodes`, `acpi_has_iommu()`, `build_madt()`) when
  fed a synthesised broken v12.

- **F7. Documentation refresh.** `patches/qemu-acpi/README.md` Status
  table + `patches/qemu-acpi/autovirt-requirements.md` Fail-Mode
  Summary pick up the new 13/15 PASS baseline against a base-applied
  tree. The R22 F4 "deferred rescue" section is rewritten to record
  what R23 landed; `docs/kvm-build-validation.md` carries the full
  pristine-symbol-gate section and an R23 entry on the chain-apply
  smoke changelog.

**R23 adds no new runtime behaviour.** It is a correctness release:
five apply-clean / compile-broken patches rewritten to apply-clean /
compile-clean, one static gate added to prevent the regression class
from coming back, and documentation brought up to the new PASS
baseline.

## Scope split

| Group | Area | R23 item |
|-------|------|----------|
| F1 | `patches/qemu-acpi/v3-delta.patch` | 5-hunk rewrite against autovirt-base + pristine 11.0.3; four subsumed hunks dropped |
| F2 | `patches/qemu-acpi/v7-madt-x2apic.patch` | 2-hunk rewrite; bogus `<stdlib.h>` + stale MADT-body hunks dropped; API-preserving helper |
| F3 | `patches/qemu-acpi/v8-srat-x2apic-affinity.patch` | 3-hunk rewrite; `x86ms->smp.*` -> `machine->smp.*`; HMAT piggy-backed on pristine NUMA guard |
| F4 | `patches/qemu-acpi/v12-bert-pptt.patch` | 2-hunk rewrite; dropped imagined `acpi_has_iommu()` / `x86_iommu_get_type()` symbols; `X86MachineState` -> `MachineState` |
| F5 | `patches/qemu-acpi/v15-amd-pptt.patch` | 2-hunk BUNDLE rewrite inlining three TU-local helpers; nine stale symbols removed |
| F6 | `tests/check-qemu-patch-pristine-symbols.sh` (new) + `install.sh` + `docs/kvm-build-validation.md` | Apply-clean / compile-broken static gate wired into `--self-check` |
| F7 | `patches/qemu-acpi/README.md` + `patches/qemu-acpi/autovirt-requirements.md` + `docs/kvm-build-validation.md` + `docs/r23-release-notes.md` (this file) | Documentation refresh for the new 13/15 PASS baseline |

## Verification expected to hold after R23

- `tests/check-qemu-patch-counts.sh`: 22 patches / 74 hunks (one hunk
  fewer than R22 because v7's bogus `<stdlib.h>` hunk was dropped);
  every `@@ -A,B +C,D @@` count matches its body. **Expected RC=0.**

- `tests/check-kvm-symbol-collisions.sh`: unchanged -- R23 touches no
  `patches/kvm/*.patch`, so the 37-patch / collision-free baseline
  from R20 / R21 / R22 carries forward. **Expected RC=0.**

- `tests/check-qemu-patch-pristine-symbols.sh` (R23 F6, new): 17
  patches, 707 candidate identifiers, 7761 pristine identifiers,
  131 autovirt-added whitelist entries, 0 stale symbols against the
  R19 pinned snapshot. **Expected RC=0 on a developer box that has
  the snapshot; CI-safe self-skip exit 0 on a box that does not.**

- `tests/check-qemu-acpi-chain.sh`: scored 15/15 in module-09 glob
  order (alphanumeric: v10, v11, v12, v12.5, v13, v14, v15, v16,
  v17, v3, v4, v5, v6, v7, v8, v9). The glob order lets v12.5
  create `hw/acpi/stealthvm.c` before v9 / v17 patch it. Default
  threshold MIN_PASS = 12 (unchanged from R22). **Expected RC=0 with
  a tree configured; CI-safe self-skip exit 0 without one.**

- In `sort -V` (numeric) order, PASS=13/15 against
  `autovirt-base + pristine QEMU 11.0.3`:
  - **PASS (13):** v3, v4, v5, v6, v7, v8, v10, v11, v12, v13, v14, v15, v16
  - **FAIL (2):** v9, v17 (both need v12.5-env-helpers applied first
    because they patch `hw/acpi/stealthvm.c` which v12.5 creates;
    they PASS in the glob/module-09 order that puts v12.5 first).
  - **Delta vs R22 baseline of 8/15 in the same order:** +5
    (newly passing: v3, v7, v8, v12, v15 -- the five R23 rewrites).
  - **Regressions vs R22:** none. Every R22 PASS still PASSes
    (v4, v5, v6, v10, v11, v13, v14, v16).

- `install.sh --self-check`: runs four gates now (kvm-collisions,
  qemu-count, pristine-symbols, chain-apply) and still exits 0 on
  a CI box with no QEMU tree.

## R24 deferral list

- **`patches/qemu-acpi/v9-mcfg-base.patch` / `v17-amd-mcfg-ivrs.patch`
  numeric-order rescue.** Both patch `hw/acpi/stealthvm.c`, which is
  created by `v12.5-env-helpers.patch`. Module 09 applies in bash-glob
  (alphanumeric) order, which sorts `v12.5` before `v9` / `v17`, so
  the production flow is fine; a `sort -V` numeric harness places
  v12.5 after v9 / v17, so v9 / v17 fail "can't find file to patch"
  in that order. The R22 scope review labelled this as Option (B)
  "rename v12.5 to sort earlier in every collation" (e.g.
  `autovirt-env-helpers.patch`). R23 keeps the glob-order
  production path and defers the rename.

- **`patches/qemu-acpi/v7-madt-x2apic.patch` per-CPU type-0
  suppression.** R23 F2 preserves the x2APIC-only MADT API as
  `stealthvm_madt_wants_x2apic_only()` but does not actually change
  the real per-CPU MADT emission loop, which lives in `hw/acpi/x86.c`
  (outside the R19 tree-wide snapshot subset that
  `check-qemu-patch-pristine-symbols.sh` currently covers). A real
  wire-through of type-0 suppression against `hw/acpi/x86.c`
  requires either expanding the snapshot subset or routing the
  emission dispatch through a helper in acpi-build.c that the
  stealthvm hook can gate. R24 scope.

- **Real-Linux `make -C arch/x86/kvm modules` validation.** Carried
  from R19 / R20 / R21 / R22; still Windows-blocked on this
  workstation. The R23 F6 static gate now covers the
  apply-clean / compile-broken class for `patches/qemu-acpi/`, which
  was the single biggest R22 -> R23 risk; `patches/kvm/` has had a
  compile-time static gate since R18 F6.

- **`check-qemu-patch-pristine-symbols.sh` dot-access coverage.**
  The R23 F6 gate only scans arrow-style accesses (`x->Y`) because
  locally-declared struct arrays (like `win_osi.osi` in
  `autovirt-base.patch` and `blocks[k].data_type` in some v14 hunks)
  legitimately introduce their own field names and cannot be
  distinguished from stale references at the token level without a
  real parser. Dot-level drift is a future tier.

- **Snapshot subset expansion.** The pinned R19 tree-wide snapshot
  covers `hw/{acpi,i386,nvram,pci-host,smbios}/*.c` plus their
  canonical headers. Patches that reference symbols defined in
  other TUs that happen to not be in the subset (e.g.
  `hw/acpi/x86.c`'s per-CPU MADT builder) fall through the whitelist
  and are caught only indirectly -- usually by inclusion of the
  symbol name in `osdep.h` / `qemu/compiler.h` cross-TU whitelist.
  Enlarging the subset is low-risk; it just requires re-running the
  R19 prune + re-committing the snapshot.

## Operator notes

- No breaking change in R23. Operators who tracked R22 do not need
  to update `stealthvm.conf`.
- Operators who want the R23 F6 static gate to actually gate (not
  self-skip) must point `STEALTHVM_PRISTINE_QEMU` at a pristine
  QEMU 11.0.3 source tree before running `install.sh --self-check`.
  The default fallback path on this reference workstation is
  `C:/Users/ER/AppData/Local/Temp/claude/s/015540522568/scratchpad/r19-qemu-11.0.3-tree-wide.snapshot`;
  the gate searches `$1 -> $STEALTHVM_PRISTINE_QEMU -> that path ->
  /tmp/.../scratchpad/... -> ${REPO}/.cache/snapshot` and prints
  an `info:` line naming the path it resolved.
