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

## Apply order (v3 -> v17; v2 retired in R22 F1)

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

게이트가 없는 `v3-delta.patch` 는 언제나 적용됩니다 -- `autovirt-base` 위에
쌓이는 DMA-서명 베이스 오버라이드라서 오케스트레이터 모듈을 안 돌려도 반드시
깔립니다 (R22 F1 이전에는 `v2-cumulative.patch` 도 같은 역할이었으나 제거됨,
위의 "Base layer" 섹션 참조). 게이트가 있는 패치는 해당 센티넬 파일
(`/opt/stealthvm/iommu-env` 등) 이 디스크에 있을 때만 적용됩니다.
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

---

## R22 F1 / R20 F1 - QEMU 11.0.3 apply status (without AutoVirt base)

Verified with `patch -p1 -F3 --forward` applied sequentially in
module 09's alphanumeric order against a pristine QEMU 11.0.3 source
tree (no AutoVirt base applied).  R22 F1 removed `v2-cumulative.patch`
because `autovirt-base.patch` now carries its entire payload (fw_cfg
PIO hook, `PDRC` / `MCHC` rename, `OSYS` / `_OSI` block, FADT
`plvl2/3_lat`, `get_mimic_pci_name` helper); the scored denominator
drops from 16 to 15:

| Patch | Sequential | Independent dry-run | Notes |
|-------|------------|---------------------|-------|
| `v3-delta.patch`                | fail     | fail   | (a) AutoVirt-dependent - depends on `fw_cfg_set_pio_signature` + PCI0 `PDRC` rename (both now in `autovirt-base.patch`) |
| `v4-iommu.patch`                | fail     | fail   | (a) AutoVirt-dependent - build_dmar_q35() header shape differs from pristine |
| `v5-dsdt-iommu.patch`           | **PASS** | **PASS** | applies against pristine (3 hunks with fuzz) |
| `v6-pcihp-cleanup.patch`        | **PASS** | **PASS** | R20 F1 hunk-count fix |
| `v7-madt-x2apic.patch`          | fail     | fail   | (a) AutoVirt-dependent - pristine has acpi_build_madt in external TU, not build_madt |
| `v8-srat-x2apic-affinity.patch` | fail     | fail   | (a) AutoVirt-dependent - build_srat loop shape differs (pristine uses node_id, patch uses prox_dom) |
| `v9-mcfg-base.patch`            | **PASS** | depends on v12.5 | R20 F1 rewrite to target hw/acpi/stealthvm.c (needs v12.5 pre-applied) |
| `v10-oem-uniformity.patch`      | **PASS** | **PASS** | applies against pristine (3 hunks with fuzz) |
| `v11-dmar-cap-mask.patch`       | **PASS** | **PASS** | R20 F1 pristine-rewrite - SID masking at both call sites + cap/ecap masks before vtd_define_quad |
| `v12-bert-pptt.patch`           | fail     | fail   | (a) AutoVirt-dependent - needs v3 scaffolding (TPM2/BGRT/FPDT) |
| `v12.5-env-helpers.patch`       | **PASS** | **PASS** | new files only (no AutoVirt dep) |
| `v13-amd-srat-ccd.patch`        | **PASS** | **PASS** | R20 F1 scaffold-only rewrite (hunks 4-6 moved behind AutoVirt base) |
| `v14-amd-hmat-ccd.patch`        | **PASS** | **PASS** | R20 F1 hunk-count fix |
| `v15-amd-pptt.patch`            | fail     | fail   | (a) AutoVirt-dependent - needs v12 PPTT scaffold for hunk 2 |
| `v16-ivrs-cap-mask.patch`       | **PASS** | **PASS** | R20 F1 pristine body rewrite - gated on STEALTHVM_IVHD_FLAGS_SPOOF |
| `v17-amd-mcfg-ivrs.patch`       | **PASS** | depends on v12.5 | R20 F1 rewrite to target hw/acpi/stealthvm.c (needs v12.5 pre-applied) |

**Summary (R22 F1)**: 9 / 15 scored patches apply cleanly in module 09's
sequential flow against a pristine (no-base) tree, up from R20's 7 / 16 (the
denominator dropped because R22 F1 deleted `v2-cumulative.patch` -- its
payload moved into `autovirt-base.patch`).  The remaining 6 failing patches
are `(a)` AutoVirt-base-dependent and carry the R20 F1 preamble note
`# Requires ACPI_AUTOVIRT_BASE_PATCH applied first`.  See
`patches/qemu-acpi/autovirt-requirements.md` for the per-symbol list of
expected AutoVirt-base additions.

> **R22 F1 status -- full chain with the shipped base.** The table above is
> the "pristine, no base" floor (what applies on a bare 11.0.3 tree).  With
> `patches/qemu-acpi/autovirt-base.patch` shipped repo-local (R21 F1) and
> applied first by `apply_autovirt_base()`, the 6 AutoVirt-dependent patches
> (v3, v4, v7, v8, v12, v15 -- minus v2 which R22 F1 deleted) resolve their
> base symbols, so the full **v3 -> v17 chain applies against pristine
> 11.0.3**.  To re-verify, run the loop in "How to verify locally" below
> but apply the base first:
> `patch -p1 -d <tree> --forward < patches/qemu-acpi/autovirt-base.patch`.
> The per-symbol contract the base satisfies is in `autovirt-requirements.md`.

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
