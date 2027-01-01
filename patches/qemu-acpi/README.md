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

## Apply order (v3 -> v20; v2 retired in R22 F1)

Module 09 iterates `patches/qemu-acpi/*.patch` in **version-sorted order**
(`sort -V`, F3 fix) and gates each patch on an orchestrator-written sentinel
(see `modules/09-qemu-acpi-hardening.sh` `gate_for` map).  `autovirt-base.patch`
is applied first by `apply_autovirt_base()` and is **not** part of this loop.

Version order (not bash's lexicographic glob) is what makes the runtime order
match this table: `v3-delta` first, `v18`/`v19`/`v20` last. Under a bare glob
`v3-delta` sorts *after* `v18`/`v19`/`v20` (`'v1' < 'v3'`), so the three patches
that all edit `acpi-build.c` (`v3-delta`, `v18`, `v19`) applied in the wrong
order and relied solely on fuzz-3 anchor non-overlap. `sort -V` fixes that;
`check-qemu-apply-order.sh` verifies both `sort` and `sort -V` apply cleanly,
so switching module 09 to `sort -V` is safe.

| Patch                              | Round     | Gate sentinel            | 1-line summary |
|------------------------------------|-----------|--------------------------|----------------|
| `v3-delta.patch`                   | R5 D5     | -- (always)              | fw_cfg DMA 8-byte signature hook (symmetric with the PIO override now carried by `autovirt-base.patch`); TPM2 stub, single-node SRAT/SLIT (real APIC IDs, memory split like `build_srat()`), BGRT and FPDT tables. |
| `v4-iommu.patch`                   | R6.1 D3   | `iommu-env` (m18)        | DMAR Flags (INTR_REMAP follows `intremap`) + RMRR + ATSR from env; AMD IVRS Start/End of Range for 0x0000-0xFFFF. |
| `v5-dsdt-iommu.patch`              | R7 D2     | `iommu-env` (m18)        | DSDT `Device(IOMU/IOMX/PEHP)` nodes with vendor-correct `_CRS` MMIO. |
| `v6-pcihp-cleanup.patch`           | R8.1 D2b  | `.pcihp-cleanup-apply` (m22) | Strip QEMU's PCNT/_E01/S00..S1F pcihp AML; emit Intel RPxx statics. `_OSC` keeps withholding native PCIe hotplug so devices behind root ports stay visible. |
| `v7-madt-x2apic.patch`             | R10 D4    | `acpi-deep-env` (m31)    | MADT helper only. The wrapper discards its result and calls the upstream builder. |
| `v8-srat-x2apic-affinity.patch`    | R10 D4    | `acpi-deep-env` (m31)    | Extra SRAT type-2 affinity for single-socket multi-die guests; optional minimal HMAT stub. |
| `v12b-mcfg-base.patch`             | R10 D4 (renamed R24 F6) | `acpi-deep-env` (m31)    | MCFG base per chipset persona (consumer / W580 / Z790 / C621 / C741); no caller yet, so it does not change the guest MCFG. Renamed from `v9-mcfg-base.patch` to land after `v12a-env-helpers.patch` in both `sort` and `sort -V` collations. |
| `v10-oem-uniformity.patch`         | R10 D4    | `acpi-deep-env` (m31)    | Replace per-table `BOCHS ` fallback with uniform host OEM-ID/Table-ID. |
| `v11-dmar-cap-mask.patch`          | R10 D4    | `acpi-deep-env` (m31)    | VT-d CAP shaped with AND+OR (native FRO/MGAW/SAGAW geometry kept, target bits such as RWBF ORed in); ECAP AND-masked to a real PCH-gen or scalable-server subset. |
| `v12-bert-pptt.patch`              | R10 D4    | `acpi-deep-env` (m31)    | Emit BERT (48-byte header + GESB; hardware_errors region + linker relocation) + Intel PPTT rev 3 with ACPI 6.4 Cache ID and Processor lengths. Cores parent thread leaves numbered like the MADT UIDs; the Intel PPTT is skipped when v15 emits an AMD one. The combined option defaults off. |
| `v12a-env-helpers.patch`           | R13 D1    | `acpi-deep-env` (m31) or `.amd-acpi-apply` (m35) | New TU `hw/acpi/stealthvm.c` with env + HMAT/PPTT helpers used by v13-v17.  (R24 F1 renamed from `v12.5-env-helpers.patch` so the filename sorts before `v9`/`v17` under both glob and `sort -V`.) |
| `v13-amd-srat-ccd.patch`           | R11 D4    | `.amd-acpi-apply` (m35)  | AMD per-CCD / DIMM helper scaffolding (no call site yet). |
| `v14-amd-hmat-ccd.patch`           | R11 D4    | `.amd-acpi-apply` (m35)  | AMD HMAT (MPDA + 4 SLLBI) + SLIT builder (no call site yet). |
| `v15-amd-pptt.patch`               | R11 D4    | `.amd-acpi-apply` (m35)  | AMD 4-level PPTT (Package -> CCD -> CCX -> Core, no Thread nodes) with L1/L2/L3, 28-byte Cache structures carrying Cache ID + valid flag. |
| `v16-ivrs-cap-mask.patch`          | R11 N4    | `.amd-acpi-apply` (m35)  | IVHD Type-10h Flags: `0x00` (QEMU tell) -> `0x5E` (real Zen4 silhouette). |
| `v17-amd-mcfg-ivrs.patch`          | R11 D4    | `.amd-acpi-apply` (m35)  | SP5/SP6 default MCFG base (no caller yet) + QEMU-created `amd_iommu` pinned to `00:00.2` (marks 00:00.0 multifunction). |
| `v18-waet-mode.patch`              | R23 F7    | -- (always)              | Make the pristine `build_waet()` emission conditional on `STEALTHVM_ACPI_WAET_MODE` (`omit` drops the WAET table + `acpi_add_table` slot + RSDT ref; unset/`keep`/unknown = upstream emit). Self-contained static helper in `acpi-build.c` (no `stealthvm.c` dependency). Policy resolved by module 09, wired per-domain by module 06 `<qemu:env>`. See "WAET policy" below. |
| `v19-dmar-mode.patch`              | R23 F8    | -- (always)              | Make the pristine `build_dmar_q35()` (Intel VT-d DMAR) and `build_amd_iommu()` (AMD-Vi IVRS) emission conditional on `STEALTHVM_ACPI_DMAR_MODE` / `STEALTHVM_ACPI_IVRS_MODE` (`omit` drops the table + `acpi_add_table` slot + RSDT ref; unset/`keep`/unknown = upstream emit). Table/device decoupled on purpose. Self-contained static helper in `acpi-build.c` (no `stealthvm.c` dependency). See "DMAR/IVRS policy" below. |
| `v20-ich9-profile.patch`           | R23 F8    | -- (always)              | Map the q35 ICH9-family PCI `device_id` to a target Intel PCH generation via `STEALTHVM_ICH9_PROFILE` (SMBus controller id only; `vendor_id`/`class_id`/`revision`/prog-if unchanged). Header-only helper `include/hw/stealthvm-ich9-profile.h` (static inline, no new TU/meson change); unset/`off`/unknown = stock id. See "ICH9/PCH profile" below. |
| `v21-pci-id-profile.patch`         | R25       | -- (always)              | R25: remap QEMU-only PCI identities to the `arl-hx` host profile: `qemu-xhci` 8086:7f6e (subsystem 8086:7270, rev 10), `pcie-root-port` 8086:7ecc (subsystem 17aa:3810, rev 10); suppress the fw_cfg ACPI device `QEMU0002` when `STEALTHVM_ICH9_PROFILE` is active. Class/prog-if/BAR layout preserved. Unset/`off` = stock. |
| `v22-hybrid-profile.patch`         | R25       | -- (always)              | R25: for `STEALTHVM_HYBRID_PROFILE=arl-hx`, inject the host 24-entry APIC-ID map, CPUID 0x1A P/E core type, per-core-type 0x1F EBX (P=1, E=4), 0xB 24-thread topology, and CPUID.7.0.EDX[15]. Adjusts APIC-ID limit and slot lookup for the non-monotonic host map. Unset/`off` = stock. |

게이트가 없는 `v3-delta.patch`, `v18-waet-mode.patch`, `v19-dmar-mode.patch`,
`v20-ich9-profile.patch` 는 언제나 적용됩니다. `v3-delta` 는 `autovirt-base`
위에 쌓이는 DMA-서명 베이스 오버라이드이고, `v18`/`v19`/`v20` 은 env 미설정 시
업스트림과 바이트 동일한(behavior-preserving) 조건화(WAET / DMAR·IVRS 방출 /
ICH9 device_id)라서 넷 다 오케스트레이터 모듈을 안 돌려도 반드시 깔립니다
(R22 F1 이전에는 `v2-cumulative.patch` 도 같은 역할이었으나 제거됨, 위의 "Base
layer" 섹션 참조). 게이트가 있는 패치는 해당 센티넬 파일
(`/opt/stealthvm/iommu-env` 등) 이 디스크에 있을 때만 적용됩니다. 센티넬이
없으면 "gated" 로 로그되고 스킵 -- 실패(skip)와는 구분됩니다.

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

## DMAR/IVRS policy (`v19-dmar-mode.patch`, R23 F8)

Pristine QEMU 11.0.3 emits the Intel VT-d **DMAR** (`build_dmar_q35`) and the
AMD-Vi **IVRS** (`build_amd_iommu`) unconditionally whenever an IOMMU device
is present in the machine, from the `acpi_build()` dispatch:

```c
if (object_dynamic_cast(OBJECT(iommu), TYPE_AMD_IOMMU_DEVICE)) {
    acpi_add_table(table_offsets, tables_blob);
    build_amd_iommu(tables_blob, tables->linker, ...);
} else if (object_dynamic_cast(OBJECT(iommu), TYPE_INTEL_IOMMU_DEVICE)) {
    acpi_add_table(table_offsets, tables_blob);
    build_dmar_q35(tables_blob, tables->linker, ...);
}
```

As with WAET, `acpi_add_table()` records the offset into an RSDT/XSDT slot, so
dropping a table means suppressing the slot **and** the bytes together. On a
physical machine the presence of a DMAR/IVRS is a platform-profile attribute;
a box whose firmware ships no VT-d/AMD-Vi remapping unit carries no such
table. The pre-R23-F8 queue only *shaped* the DMAR/IVRS bodies (`v4-iommu`
Flags/RMRR/ATSR + IVRS ranges; `v11-dmar-cap-mask` VT-d CAP/ECAP;
`v16-ivrs-cap-mask` IVHD Flags; `v17-amd-mcfg-ivrs` BDF) -- it never made the
emission itself conditional.

**C layer (the patch).** `v19` adds one self-contained static helper
`stealthvm_iommu_acpi_should_emit(const char *mode_var)` to `acpi-build.c` and
wraps each dispatch branch in it:

| mode env (`STEALTHVM_ACPI_DMAR_MODE` / `STEALTHVM_ACPI_IVRS_MODE`) | effect |
|---|---|
| unset / `""` / `keep` / unknown | emit (upstream behaviour -- **default**, byte-identical output) |
| `omit` | do **not** emit: no table bytes, no `acpi_add_table` slot, no RSDT reference |
| residual `native` | emit (fail-safe: module 09 should have resolved it already) |

The Intel branch reads `STEALTHVM_ACPI_DMAR_MODE`, the AMD branch
`STEALTHVM_ACPI_IVRS_MODE`, so the two tables are controlled independently. The
helper does **not** depend on the `v12a` `hw/acpi/stealthvm.c` TU; gate is `-`.

**Policy + wiring (bash).** Operator knobs `ACPI_DMAR_MODE` / `ACPI_IVRS_MODE`
(`native|omit|keep`) in `stealthvm.conf`. `modules/09`'s
`resolve_iommu_acpi_policy()` resolves each via the shared generic
`resolve_acpi_table_mode()`:

- `keep`/`omit` pass through;
- `native` reads the hardware-profile JSON at `STEALTHVM_HW_PROFILE_JSON`,
  trying `acpi.present.DMAR` / `acpi.present.IVRS` first, then the rolled-up
  `acpi.iommu_table_present`, then the legacy `hardware_profile.acpi.dmar` /
  `…ivrs`; `true`->`keep`, `false`->`omit`. All candidates absent, a
  non-boolean value, a parse error, or no Python all **fail closed** (`die`).

Both resolved modes are written to `/opt/stealthvm/acpi-iommu-env`. `modules/06`
sources it and injects per-domain `<qemu:env name='STEALTHVM_ACPI_DMAR_MODE'…>`
/ `STEALTHVM_ACPI_IVRS_MODE` into the `<qemu:commandline>` block (per-VM, not
host-global).

**Trade-off (must be validated on a running guest).** Dropping the DMAR/IVRS
while an `intel-iommu`/`amd-iommu` device is still present means the guest's
IOMMU driver finds no remapping-unit table and will not bind. That is intended
for a byte-match-the-dump QA profile that also has no IOMMU device, but it is a
real, guest-visible change. No built QEMU + guest exists here, so coverage is
**static only** (apply-clean + hunk-count + pristine-symbol + collation +
compile-shape); the runtime driver-bind impact of `omit` is **not** verified
here. As with WAET, `omit`/`native` only take effect under
`QEMU_ACPI_BUILD=true`; otherwise `resolve_iommu_acpi_policy()` warns.

---

## ICH9/PCH profile (`v20-ich9-profile.patch`, R23 F8)

QEMU's q35 machine wires a fixed ICH9 south-bridge whose PCI
configuration-space IDs are 2007/2008-era constants regardless of the
SMBIOS/CPUID persona the rest of StealthVM renders:

| role | device (BDF) | pristine 11.0.3 id | set at |
|------|--------------|--------------------|--------|
| lpc   | ICH9 LPC  00:1f.0 | `8086:2918` (ICH9_8)  | `hw/isa/lpc_ich9.c:898` |
| sata  | ICH9 AHCI 00:1f.2 | `8086:2922` (82801IR) | `hw/ide/ich.c:187` |
| smbus | ICH9 SMB  00:1f.3 | `8086:2930` (ICH9_6)  | `hw/i2c/smbus_ich9.c:122` |
| mch   | P35 MCH   00:00.0 | `8086:29c0` (P35_MCH) | `hw/pci-host/q35.c:687` |

A guest enumerating PCI therefore reads a 2008 chipset while SMBIOS claims a
much newer laptop/desktop -- an internal inconsistency. `v20` rewrites only
`device_id`; `vendor_id`, `class_id`, `revision` and programming interface are
left alone (guest drivers bind on class/prog-if, not `device_id`).

**C layer (the patch).** A header-only helper
`include/hw/stealthvm-ich9-profile.h` (static inline, **no** new TU / meson
change) reads `STEALTHVM_ICH9_PROFILE` at `class_init` and returns the
per-`(profile, role)` `device_id`, or the pristine default when the env is
unset / `off` / unknown. Three class_init sites call it
(`stealthvm_ich9_profile_id("smbus"|"sata"|"lpc", <pristine default>)`).

**Evidence line (UltraCode).** Only the **SMBus** controller IDs are shipped
in the table -- the one ICH9-family tell whose per-PCH-generation value is
verifiable against this toolkit's read-only reference, Linux v6.6
`drivers/i2c/busses/i2c-i801.c`:

| profile | SMBus `device_id` | generation | i2c-i801.c |
|---------|-------------------|------------|------------|
| `cml-h`  | `0x06a3` | Comet Lake-H          | line 209 |
| `tgl-lp` | `0xa0a3` | Tiger Lake-LP/U       | line 249 |
| `tgl-h`  | `0x43a3` | Tiger Lake-H          | line 229 |
| `adl-s`  | `0x7aa3` | Alder Lake-S (Z690)   | line 236 |
| `adl-p`  | `0x51a3` | Alder Lake-P          | line 232 |
| `rpl-s`  | `0x7a23` | Raptor Lake-S (Z790)  | line 235 |
| `mtl-p`  | `0x7e22` | Meteor Lake-P         | line 237 |
| `arl-hx` | `0x7f23` | Arrow Lake-HX / 800 Series (HM870) | line 238 |

`arl-hx` is explicit-only (the `STEALTHVM_PROFILE` corpus has no Arrow Lake
row): Linux v6.6 `i2c-i801.c:238` names 0x7f23 `METEOR_LAKE_PCH_S_SMBUS`, and
the Lenovo Legion 9 / Core Ultra 9 275HX host reports it in `lspci` as
`8086:7f23` ("800 Series Chipset Family SMBus"). The q35 emulated SMBus stays
at 00:1f.3.

The modern **LPC** (00:1f.0 eSPI) and **SATA** (00:1f.2) per-generation IDs
for 500/600/700/800-series PCHs are absent from that reference, so their rows are
intentionally omitted and those two call sites fall through to the pristine
QEMU default (the sites are wired so an operator with the datasheet can add a
row with no code change). The **MCH** (00:00.0) is enumerated but **not**
wired: `hw/pci-host/q35.c` is also edited by the `qemu-amd-pci`/`qemu-memory`
patches and its modern System-Agent host-bridge id is likewise unverifiable
in-repo. See `docs/r23-acpi-chipset-coverage-audit.md`.

**Policy + wiring (bash).** Operator knob `ICH9_PROFILE`
(`auto|off|<profile>`) in `stealthvm.conf`. `modules/09`'s
`resolve_ich9_profile()`:

- `off` (default) -> stock ids;
- `auto` -> adopt the declared `STEALTHVM_PROFILE` **iff** `CPUID_VENDOR` is
  `GenuineIntel` and that profile is in `STEALTHVM_ICH9_PROFILES`; an AMD/other
  vendor resolves to `off` (the q35 table is Intel-PCH-only; AMD FCH is a
  separate chipset, not mapped onto q35's ICH9 by design); an Intel persona
  whose `STEALTHVM_PROFILE` is unmapped **fails closed**;
- an explicit `<profile>` must be one of `STEALTHVM_ICH9_PROFILES`, else
  **fail closed**.

The resolved token is written to `/opt/stealthvm/ich9-profile-env`; `modules/06`
injects it per-domain as `<qemu:env name='STEALTHVM_ICH9_PROFILE' …>` (skipped
for `off`, keeping stock ids). No built QEMU / running guest exists here, so
the guest-visible `lspci` output and driver-binding are **not** runtime-
verified; coverage is **static only** (apply-clean + hunk-count +
pristine-symbol + collation + header compile-shape).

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
# Only for newly unpacked sources: a second pass inserts some hunks twice.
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
- **Re-runs**: module 09 patches a source tree only once. `.autovirt-applied` in
  the tree lists the SHA-256 of the patches in it, of `spoof_acpi.sh` and of the
  files that the patches change. If all of them still match, a run builds from that
  tree as it is. Otherwise (a gate, a patch or `spoof_acpi.sh` changed, a run was
  interrupted while patching, one of those files was edited or unpacked again) a
  new tree is unpacked and the old one is moved to `qemu-<version>.old-<time>`.
  Old trees are never deleted; remove them by hand.
  `patch --forward` alone does not make a second pass safe: `spoof_acpi` rewrites
  a line that `v3-delta` adds to `fw_cfg.c`, so the hunk is no longer recognised
  and, with the usual fuzz, goes in again. `v15` does so even on an unedited tree.
---

## QEMU 11.0.3 port with every gate on (2027-01)

All 27 shipped QEMU patches (`qemu-acpi`, `qemu-smbios`, `qemu-amd-pci`,
`qemu-memory`) apply to pristine 11.0.3 plus `autovirt-base` with
`patch --fuzz=0` in module 09 order for each of the 64 sentinel combinations.
A build with all six sentinels present compiles and links
(`--target-list=x86_64-softmmu`). Module 09 itself still passes `--fuzz=3`.
`autovirt-base` names 00:1f.0 `LPCB`, so it also points ICH9's `PIRQ` field
(`hw/isa/lpc_ich9.c`) at `PCI0.LPCB`; without that the guest fails to evaluate
the `LNKA`..`LNKH` interrupt links.
The R23 table below is historical and was not re-measured hunk by hunk.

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

**R23 F6 pristine-symbol static gate:** All patches pass
`tests/check-qemu-patch-pristine-symbols.sh`.  At R23 F6 the set was 17
patches (`autovirt-base.patch` + the 15 scored v* + v12a helper --
renamed from `v12.5` in R24 F1): 707 candidate identifiers, 0 stale
against the pinned R19 tree-wide snapshot subset.  As of **R23 F8** the
set is **20 patches** (+ v18/v19/v20); scanning their `+line`
identifiers yields **782 candidate identifiers, 0 stale** -- every one
resolves against pristine 11.0.3, `autovirt-base`, or the whitelist
(verified here against the full upstream `qemu-11.0.3` tree, 146
autovirt-added whitelist identifiers).  See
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
`v18-waet-mode.patch` and R23 F8 added `v19-dmar-mode.patch` +
`v20-ich9-profile.patch` (all three collation-robust by anchor/new-file
design) so the gate now clears 19/19 in both `sort` and `sort -V`; gate
RC=0.  See `docs/kvm-build-validation.md` section "QEMU patch set --
apply-order static gate (R24 F4)".

**R23 F8 IOMMU-ACPI / ICH9 emission knobs:** `v19-dmar-mode.patch` and
`v20-ich9-profile.patch` join `v18` as always-apply (`-` gate),
env-gated, behaviour-preserving patches.  They lift the scored chain
(`tests/check-qemu-acpi-chain.sh`) from 16 to **18** scored patches
(threshold `QEMU_ACPI_MIN_PASS` 16 -> 18; `v12a` still counted separately
as the helper) and the apply-order / pristine-symbol gates to **19
`v*.patch`** / **20 total patches** (`autovirt-base` + 18 scored +
`v12a` helper).  New tests `tests/check-qemu-dmar-mode.sh` and
`tests/check-qemu-ich9-profile.sh` cover the policy wiring; see
"DMAR/IVRS policy" and "ICH9/PCH profile" above.

### What runs by default

**Build.** The default install does not build this QEMU: `install.sh --full` runs
modules 01, 02, 03, 05, 06 and 07. Module 09 is a separate step, menu item a or
`install.sh --module 09-qemu-acpi-hardening.sh`, and needs `QEMU_ACPI_BUILD="true"`
(shipped as `"false"`).

**Gates.** `install.sh --self-check` runs 20 gates. The chain gate
(`tests/check-qemu-acpi-chain.sh`, 18 scored patches) is number 21 and only runs
when `QEMU_ACPI_VERIFY_TREE` names a QEMU source tree. A gate that cannot check
what it is for, such as one that needs a pristine tree, exits 77. The self-check
lists it as SKIP and, if no gate fails, ends as INCOMPLETE (exit 2), not as PASS.

These are not part of the self-check, so run them by hand:

- `tests/check-qemu-waet-mode.sh`, `tests/check-qemu-dmar-mode.sh` and
  `tests/check-qemu-ich9-profile.sh`. Without a C compiler they check the wiring
  only and exit 77.
- `tests/check-qemu-patch-rerun.sh`, for module 09 runs on a tree that is already
  patched.
- `tests/check-qemu-memory-rebuild.sh`, for the record below.

### Record of the installed binary

`/opt/stealthvm/qemu-acpi/.qemu-acpi-manifest` holds the path, SHA-256 and version of
the installed QEMU, so that a deploy step can refuse any other binary. Module 14
installs to the same place when it rebuilds QEMU with the `qemu-memory` patches, so
both modules write the record. While an install runs it says
`qemu_acpi_sha256=invalid`, which matches no binary. If module 14 fails, it puts the
previous install back together with its record. If module 09 fails during the
install, the record stays invalid until a later run succeeds. Module 14 rebuilds only
a source tree with the marker `.stealthvm-ready`, which module 09 sets once all of its
source changes are in.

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
