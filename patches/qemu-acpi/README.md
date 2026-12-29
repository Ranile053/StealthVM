# patches/qemu-acpi/

QEMU-side patches that shape ACPI tables (FADT, DSDT, DMAR, IVRS, MCFG, MADT,
SRAT, HMAT, PPTT, BERT) and ACPI-adjacent device surfaces (fw_cfg, pcihp,
amd_iommu). Applied by `modules/09-qemu-acpi-hardening.sh` against a
freshly-extracted QEMU **11.0.3** source tree (`$STEALTHVM_PREFIX/build/qemu-acpi/qemu-11.0.3`).

**대상 QEMU 버전 / Target QEMU version**: 11.0.3 (`QEMU_ACPI_VERSION` 환경변수로
오버라이드 가능, 패치들의 `Integrator note:` 블록은 모두 11.0.3 라인 넘버에 정렬).

---

## Base layer: v1 and v2 are absent on purpose (R22 F1)

이 디렉토리에는 `v1-*.patch` 와 `v2-*.patch` 파일이 없습니다. 이건 누락이
아니라 설계 결정입니다.

- **v1 (R1)** -- an earlier abandoned approach that tried to rewrite the
  `fw_cfg` vendor literal in place (`"QEMU"` -> `"QCOM"`). That was
  itself a detection vector (real Qualcomm firmware is ARM-only) and
  broke the SeaBIOS/OVMF probe contract that still looks for `"QEMU"`.
  **v1 was never shipped** -- it existed only in R1 drafts and is
  superseded by the runtime-override design in `autovirt-base.patch`
  (`fw_cfg_set_pio_signature` called by `spoof_acpi` **before** the
  first guest read).

- **v2-cumulative.patch (removed in R22 F1)** -- Previously carried a
  cumulative "v1 FADT/DSDT OEMID + v2 PM_TMR/MCFG coherence + v3 SMBIOS
  vendor passthrough" bundle plus the PIO-signature runtime hook.  Every
  hunk it provided is now a proper subset of the shipped
  `autovirt-base.patch`: the `fw_cfg_set_pio_signature` hook, the `PDRC`
  / `MCHC` ECAM device rename, the `_OSI` / `OSYS` Windows persona block,
  the FADT `plvl2_lat` / `plvl3_lat` adjustments, and the
  `get_mimic_pci_name()` helper all live there now.  Keeping v2-cumulative
  in-tree on top of the base caused duplicate-C-declaration conflicts
  (two `fw_cfg_set_pio_signature` definitions, one at header line 40,
  one at line 97) and ACPI device-name collisions (`DRAC` vs `PDRC`).
  R22 F1 removed the file; the `autovirt-base` payload is authoritative.

- **AutoVirt base (shipped repo-local since R21 F1; sole base since R22 F1)** --
  R21 F1 shipped a StealthVM-authored
  `patches/qemu-acpi/autovirt-base.patch` that provides the base symbols
  the v3..v17 chain expects (the per-symbol contract is catalogued in
  `autovirt-requirements.md`).  After R22 F1 the base is the **only**
  cumulative layer; there is no v2 wrapper.  Module 09's
  `apply_autovirt_base()` resolves the base in this precedence order:
  1. `ACPI_AUTOVIRT_BASE_PATCH=/path/to/patch` env var -- an operator's own
     AutoVirt diff (e.g. the genuine third-party `Intel-v11.0.3.patch`, which a
     third-party license still prevents us from vendoring). Applied with
     `patch -F3` + soft-warn so a fuzzy re-anchor does not abort the install.
  2. `patches/qemu-acpi/autovirt-base.patch` (shipped repo-local) -- applied
     STRICT (`die` on failure): it is pinned to 11.0.3 and verified, so a
     failure is a real error, not something to warn past.
  The env var wins when both are present. Absent the env var, the shipped
  repo-local patch is the default; a re-run is blocked from double-applying by
  the `$QEMU_DIR/.autovirt-base-applied` sentinel.

운영자가 꼭 기억할 것: **v1 과 v2 는 존재하지 않습니다** (R22 F1 에서 v2 가
삭제됨). `autovirt-base.patch` 가 유일한 ACPI 베이스이고, `v3-delta` 이후 모든
패치는 그 위에 쌓입니다.

---

## Apply order (v3 -> v18; v2 retired in R22 F1)

Module 09 iterates `patches/qemu-acpi/*.patch` in alphanumeric filename order
and gates each patch on an orchestrator-written sentinel
(see `modules/09-qemu-acpi-hardening.sh` `gate_for` map).  `autovirt-base.patch`
is applied first by `apply_autovirt_base()` and is **not** part of this loop.

| Patch                              | Round     | Gate sentinel            | 1-line summary |
|------------------------------------|-----------|--------------------------|----------------|
| `v3-delta.patch`                   | R5 D5     | -- (always)              | fw_cfg DMA 8-byte signature hook (symmetric with the PIO override now carried by `autovirt-base.patch`). |
| `v4-iommu.patch`                   | R6.1 D3   | `iommu-env` (m18)        | DMAR Flags + RMRR + ATSR + AMD IVRS Type-1/4 range coverage from env. |
| `v5-dsdt-iommu.patch`              | R7 D2     | `iommu-env` (m18)        | DSDT `Device(IOMU/IOMX/PEHP)` nodes with vendor-correct `_CRS` MMIO. |
| `v6-pcihp-cleanup.patch`           | R8.1 D2b  | `.pcihp-cleanup-apply` (m22) | Strip QEMU's PCNT/_E01/S00..S1F pcihp AML; emit Intel RPxx statics. |
| `v7-madt-x2apic.patch`             | R10 D4    | `acpi-deep-env` (m31)    | MADT: suppress type-0 for x2APIC CPUs, use APIC-ID as ACPI UID. |
| `v8-srat-x2apic-affinity.patch`    | R10 D4    | `acpi-deep-env` (m31)    | SRAT type-2 x2APIC affinity + minimal HMAT stub for multi-die guests. |
| `v12b-mcfg-base.patch`             | R10 D4 (renamed R24 F6) | `acpi-deep-env` (m31)    | MCFG base per chipset persona (consumer / W580 / Z790 / C621 / C741). Renamed from `v9-mcfg-base.patch` to land after `v12a-env-helpers.patch` in both `sort` and `sort -V` collations. |
| `v10-oem-uniformity.patch`         | R10 D4    | `acpi-deep-env` (m31)    | Replace per-table `BOCHS ` fallback with uniform host OEM-ID/Table-ID. |
| `v11-dmar-cap-mask.patch`          | R10 D4    | `acpi-deep-env` (m31)    | VT-d CAP shaped with AND+OR (native FRO/MGAW/SAGAW geometry kept, target bits such as RWBF ORed in); ECAP AND-masked to a real PCH-gen or scalable-server subset. |
| `v12-bert-pptt.patch`              | R10 D4    | `acpi-deep-env` (m31)    | Emit BERT (48-byte header + GESB; hardware_errors region + linker relocation) + Intel PPTT rev 3 with ACPI 6.4 Cache ID and correct Processor lengths. |
| `v12a-env-helpers.patch`           | R13 D1    | `acpi-deep-env` (m31)    | New TU `hw/acpi/stealthvm.c` with env + HMAT/PPTT helpers used by v13-v17.  (R24 F1 renamed from `v12.5-env-helpers.patch` so the filename sorts before `v9`/`v17` under both glob and `sort -V`.) |
| `v13-amd-srat-ccd.patch`           | R11 D4    | `.amd-acpi-apply` (m35)  | AMD per-CCD SRAT type-2 + DIMM memory affinity from `STEALTHVM_AMD_PROFILE`. |
| `v14-amd-hmat-ccd.patch`           | R11 D4    | `.amd-acpi-apply` (m35)  | AMD HMAT (MPDA + 4 SLLBI) + SLIT NxN matrix with Zen4 latency values. |
| `v15-amd-pptt.patch`               | R11 D4    | `.amd-acpi-apply` (m35)  | AMD 4-level PPTT (Package -> CCD -> CCX -> Core -> Thread) with L1/L2/L3, 28-byte Cache structures carrying Cache ID + valid flag. |
| `v16-ivrs-cap-mask.patch`          | R11 N4    | `.amd-acpi-apply` (m35)  | IVHD Type-10h Flags: `0x00` (QEMU tell) -> `0x5E` (real Zen4 silhouette). |
| `v17-amd-mcfg-ivrs.patch`          | R11 D4    | `.amd-acpi-apply` (m35)  | SP5/SP6 default MCFG base + `amd_iommu` BDF pinned to canonical `00:00.2`. |
| `v18-waet-mode.patch`              | R23 F7    | -- (always)              | Make the pristine `build_waet()` emission conditional on `STEALTHVM_ACPI_WAET_MODE` (`omit` drops the WAET table + `acpi_add_table` slot + RSDT ref; unset/`keep`/unknown = upstream emit). Self-contained static helper in `acpi-build.c` (no `stealthvm.c` dependency). Policy resolved by module 09, wired per-domain by module 06 `<qemu:env>`. See "WAET policy" below. |

게이트가 없는 `v3-delta.patch` 와 `v18-waet-mode.patch` 는 언제나 적용됩니다.
`v3-delta` 는 `autovirt-base` 위에 쌓이는 DMA-서명 베이스 오버라이드이고,
`v18` 은 env 미설정 시 업스트림과 바이트 동일한(behavior-preserving) WAET
조건화라서 둘 다 오케스트레이터 모듈을 안 돌려도 반드시 깔립니다 (R22 F1
이전에는 `v2-cumulative.patch` 도 같은 역할이었으나 제거됨, 위의 "Base layer"
섹션 참조). 게이트가 있는 패치는 해당 센티넬 파일 (`/opt/stealthvm/iommu-env`
등) 이 디스크에 있을 때만 적용됩니다. 센티넬이 없으면 "gated" 로 로그되고
스킵 -- 실패(skip)와는 구분됩니다.

---

## WAET policy (`v18-waet-mode.patch`, R23 F7)

Pristine QEMU 11.0.3 emits the Windows ACPI Emulated Devices Table (WAET)
unconditionally in `acpi_build()`:

```c
acpi_add_table(table_offsets, tables_blob);
build_waet(tables_blob, tables->linker, x86ms->oem_id, x86ms->oem_table_id);
```

`acpi_add_table()` records `table_data->len` into `table_offsets` (that
offset becomes an RSDT entry), so neutering `build_waet()` alone would leave
a dangling RSDT slot -- the slot **and** the table bytes must be suppressed
together.  On physical machines WAET is optional and its presence is a
platform-profile attribute, so a QA guest that must byte-match a specific
hardware ACPI dump needs to be able to not carry it.  The pre-R23-F7 queue
only avoided emitting a *duplicate* WAET (`v3-delta` dropped its re-emit
hunk); it never made the pristine emission itself conditional.

**C layer (the patch).** `v18` adds a self-contained static helper
`stealthvm_waet_should_emit()` to `acpi-build.c` that reads the QEMU process
env var `STEALTHVM_ACPI_WAET_MODE` at ACPI build time and wraps the two lines
above in `if (stealthvm_waet_should_emit()) { ... }`:

| `STEALTHVM_ACPI_WAET_MODE` | effect |
|---------------------------|--------|
| unset / `""` / `keep` / unknown | emit WAET (upstream behaviour -- **default**, byte-identical output) |
| `omit` | do **not** emit: no table bytes, no `acpi_add_table` slot, no RSDT reference |
| residual `native` | emit (fail-safe: module 09 should have resolved this to `keep`/`omit` already) |

It deliberately does **not** depend on the `v12a` `hw/acpi/stealthvm.c` TU, so
it applies and works even when the acpi-deep / AMD orchestrators are disabled.
Its gate is `-` (always apply).

**Policy + wiring (bash).** The operator knob is `ACPI_WAET_MODE`
(`native|omit|keep`) in `stealthvm.conf`.  `modules/09`'s
`resolve_waet_policy()` resolves it:

- `keep`/`omit` pass through;
- `native` reads `hardware_profile.acpi.waet` (boolean) from the JSON at
  `STEALTHVM_HW_PROFILE_JSON` (schema `{"hardware_profile":{"acpi":{"waet":true}}}`),
  mapping `true`->`keep`, `false`->`omit`.  A missing path / file / field, a
  non-boolean value, a parse error, or no Python interpreter all
  **fail closed** (`die`) rather than guessing.

The resolved `keep`/`omit` is written to `/opt/stealthvm/acpi-waet-env`.
`modules/06` sources that file and injects a **per-domain** `<qemu:env
name='STEALTHVM_ACPI_WAET_MODE' value='...'/>` into the generated libvirt
XML's `<qemu:commandline>` block.  Because `<qemu:env>` is a property of the
domain XML, the scope is **per-VM, not host-global** (contrast a
host-global `qemu.conf` setting).  The final StealthVM integration renames
the var to `STEALTHVM_ACPI_WAET_MODE`; the sanitized workspace name is
`STEALTHVM_ACPI_WAET_MODE`.

**Trade-off (must be validated on real Windows).** WAET's single flag is
"ACPI PM timer good", which tells Windows the ACPI PM timer can be read once
for a reliable value (avoiding costly re-read VMExits).  Dropping WAET
(`omit`) can make Windows re-read / cross-check / recalibrate the PM timer --
a genuine timing-path change.  This **must** be confirmed with a Windows
boot/load test.  This repository has no built QEMU + Windows guest, so the
coverage shipped here is **static only** (apply-clean + hunk-count +
pristine-symbol + collation + compile-shape); the runtime timing impact of
`omit` is **not** verified here.

`omit` is honoured only by the custom-patched binary; with
`QEMU_ACPI_BUILD=false` the stock system QEMU has no `v18` patch and still
emits WAET, so `resolve_waet_policy()` warns rather than reporting a false
"omitted".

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

# 1. AutoVirt base (R21 F1 ships this repo-local; module 09 applies it strict).
#    Module 09 tries `git apply` first and falls back to the line below:
patch -p1 --forward < ../../../patches/qemu-acpi/autovirt-base.patch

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
- **QEMU 8.2 / 9.x / 10.x** -- untested. v12a helpers (new TU; R24 F1 rename of v12.5) land cleanly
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

---

## R23 F1..F6 - QEMU 11.0.3 apply status (with AutoVirt base applied)

**Status line (R23):** With `patches/qemu-acpi/autovirt-base.patch` applied
first, 13 / 15 scored patches PASS under a strict `sort -V` numeric apply
order and 15 / 15 PASS under module 09's production bash-glob
(alphanumeric) order.  R22 baseline under the same `sort -V` order was
8 / 15; R23 F1..F5 rewrote the five previously-deferred patches
(v3, v7, v8, v12, v15) to apply cleanly against the base + compile
cleanly against pristine 11.0.3 (the new R23 F6 static gate rejects
apply-clean / compile-broken drift).  **No regressions:** every patch
that PASSed under R22 still PASSes under R23.

| Patch | With base (R23 sort -V) | With base (module 09 glob order) | Pristine-only (no base) | Notes |
|-------|-------------------------|----------------------------------|-------------------------|-------|
| `v3-delta.patch`                | **PASS** (R23 F1) | **PASS** | fail | R23 F1: hunk headers re-anchored to post-base layout (`fw_cfg.h` L113, `fw_cfg.c` L86); four subsumed hunks dropped |
| `v4-iommu.patch`                | **PASS** (R21 F2) | **PASS** | fail | R21 pristine rewrite via F2 inline pattern |
| `v5-dsdt-iommu.patch`           | **PASS** | **PASS** | **PASS** | applies against pristine (3 hunks with fuzz) |
| `v6-pcihp-cleanup.patch`        | **PASS** | **PASS** | **PASS** | R20 F1 hunk-count fix |
| `v7-madt-x2apic.patch`          | **PASS** (R23 F2) | **PASS** | fail | R23 F2: stealthvm helper + macros local to acpi-build.c; API-preserving; per-CPU type-0 suppression against `hw/acpi/x86.c` deferred to R24 |
| `v8-srat-x2apic-affinity.patch` | **PASS** (R23 F3) | **PASS** | fail | R23 F3: three hunks re-anchored to pristine 11.0.3; `x86ms->smp.*` -> `machine->smp.*`; HMAT piggy-backed on pristine NUMA guard |
| `v12b-mcfg-base.patch`          | **PASS** (R24 F6 rename) | **PASS** | depends on v12a | R20 F1 retarget to `hw/acpi/stealthvm.c`. Applies after the env-helpers patch creates that TU. Renamed from `v9-mcfg-base.patch` to `v12b-mcfg-base.patch` in R24 F6 so `sort -V` also places it after `v12a` (numeric `v9 < v12a` collation hazard eliminated). PASS under both module-09 glob and `sort -V` collations. |
| `v10-oem-uniformity.patch`      | **PASS** | **PASS** | **PASS** | applies against pristine (3 hunks with fuzz) |
| `v11-dmar-cap-mask.patch`       | **PASS** | **PASS** | **PASS** | R20 F1 pristine-rewrite |
| `v12-bert-pptt.patch`           | **PASS** (R23 F4) | **PASS** | fail | R23 F4: `X86MachineState` -> `MachineState`; dropped imagined `acpi_has_iommu()` / `x86_iommu_get_type()` symbols |
| `v12a-env-helpers.patch`        | PASS (helper)    | PASS (helper) | **PASS** | New files only (no scored toward the /15; helper counted separately).  R24 F1 renamed from `v12.5-env-helpers.patch` so the filename sorts before `v9`/`v17` under both glob and `sort -V`. |
| `v13-amd-srat-ccd.patch`        | **PASS** | **PASS** | **PASS** | R20 F1 scaffold-only rewrite |
| `v14-amd-hmat-ccd.patch`        | **PASS** | **PASS** | **PASS** | R20 F1 hunk-count fix |
| `v15-amd-pptt.patch`            | **PASS** (R23 F5) | **PASS** | fail | R23 F5: BUNDLE strategy; three TU-local helpers inlined; nine stale symbols removed; `STEALTHVM_PPTT_NODE_PROCESSOR` replaced by literal `0` |
| `v16-ivrs-cap-mask.patch`       | **PASS** | **PASS** | **PASS** | R20 F1 pristine body rewrite -- gated on `STEALTHVM_IVHD_FLAGS_SPOOF` |
| `v17-amd-mcfg-ivrs.patch`       | **PASS** (R24 F1) | **PASS** | depends on v12a | R20 F1 retarget to `hw/acpi/stealthvm.c`. Same strict-numeric-order caveat as v9 pre-R24; R24 F1 renamed the helper (`v12.5` -> `v12a`) so `sort -V` now places the helper before v17 and this column flipped to PASS. |
| `v18-waet-mode.patch`           | **PASS** (R23 F7) | **PASS** | **PASS** | R23 F7: anchored to pristine 11.0.3; hunk 2 context is the blank lines bracketing the `acpi_add_table`/`build_waet` pair, so it applies under BOTH collations regardless of whether `v3-delta` (inserts after) or `v15` (inserts before) landed first. Collation-robust despite the `v18`-vs-`v3`/`v15` ordering flip (a `vNN` name cannot sort after both `v3-delta` and `v15` in both collations, so the patch is order-independent by anchor design instead). Pristine-only PASS: emission guard is self-contained. |

**Summary (R23 F1..F5, updated by R24 F1)**: At R23 F1..F5 landing
13 / 15 scored patches applied cleanly under a strict `sort -V` numeric
order against pristine 11.0.3 + autovirt-base (up from R22's 8 / 15;
delta +5, newly passing: v3, v7, v8, v12, v15 -- exactly the five R23
rewrites).  Module 09's production bash-glob order (which placed
`v12.5` before `v9` / `v17`) reported 15 / 15.  The two remaining
`sort -V` FAILs were **order-only**: v9 and v17 patch
`hw/acpi/stealthvm.c`, which the env-helpers patch creates; at the time
`v12.5-env-helpers.patch` was its filename and `sort -V` placed v12.5
after v9 / v17 whereas module 09 put it first.  **R24 F1** then
renamed the helper to `v12a-env-helpers.patch` (taking R23's deferred
Option (B)).  Under `sort -V`, `v12a` now sorts before `v12..v17` so
**v17 flipped from fail to PASS**; `v12a` still sorts AFTER `v9`
(because `v9 < v10 < v11 < v12a` numerically), so **v9 remains
order-only FAIL under `sort -V`** -- the R24 F1 rename closed one
of the two R23 sort -V FAILs, not both.  Module 09's glob column is
unchanged at 15 / 15.  R24 F4 adds a static apply-order gate that
makes this divergence visible (RC=1 on a dev box with a tree); R25
F2 scope is to close the remaining `v9` divergence.

**Pristine-only floor:** 9 / 15 against a pristine 11.0.3 tree with NO
AutoVirt base applied (the `(a)` AutoVirt-base-dependent patches fail
without the base, as their R20 F1 / R23 preamble notes declare).

**R23 F6 pristine-symbol static gate:** All 17 patches
(`autovirt-base.patch` + the 15 scored v* + v12a helper -- renamed
from `v12.5` in R24 F1) pass
`tests/check-qemu-patch-pristine-symbols.sh` against the pinned
R19 tree-wide snapshot: 707 candidate identifiers, 0 stale.  See
`docs/kvm-build-validation.md` section "QEMU patch set --
pristine-symbol static gate (R23 F6)" for the algorithm.

**R24 F3 env-collisions static gate:** Scans every `+line` of
`patches/qemu-acpi/v*.patch` for `STEALTHVM_*` env references and
cross-references against `stealthvm.conf.example` + this README's
env-vars section. As of R24 F7 (inline fix), the 10 `STEALTHVM_AMD_HMAT_*`
env vars are documented in `stealthvm.conf.example`; gate RC=0.
See `docs/kvm-build-validation.md` section "QEMU patch set --
env-collisions static gate (R24 F3)".

**R24 F4 apply-order static gate:** Patches a pristine tree twice
(plain `sort` and `sort -V`) and compares per-patch outcomes.  As of
R24 F6 (inline fix: `v9-mcfg-base.patch` renamed to `v12b-mcfg-base.patch`
so it sorts after its `v12a-env-helpers.patch` dependency in both
collations), both collations apply cleanly; R23 F7 added
`v18-waet-mode.patch` (collation-robust by anchor design) so the gate now
clears 17/17 in both `sort` and `sort -V`; gate RC=0.
See `docs/kvm-build-validation.md` section "QEMU patch set --
apply-order static gate (R24 F4)".

### How to verify locally

```sh
# Extract pristine QEMU 11.0.3 (wherever)
mkdir -p /tmp/r20-qemu-acpi-verify
tar -C /tmp/r20-qemu-acpi-verify --strip-components=1 -xf qemu-11.0.3.tar.xz

# Sequential apply (same order module 09 uses)
for p in patches/qemu-acpi/v*.patch; do
    echo "=== $(basename $p) ==="
    patch -p1 -d /tmp/r20-qemu-acpi-verify -F3 --forward < "$p"
done
```

Patches with the R20 F1 preamble note are expected to fail against
pristine 11.0.3; they need the operator-supplied AutoVirt base.
Patches WITHOUT the preamble note are expected to RC=0 in the
sequential-apply flow.
