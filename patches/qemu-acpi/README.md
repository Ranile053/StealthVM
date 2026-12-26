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
| `v12b-mcfg-base.patch`             | R10 D4 (renamed R24 F6) | `acpi-deep-env` (m31)    | MCFG base per chipset persona (consumer / W580 / Z790 / C621 / C741). Renamed from `v9-mcfg-base.patch` to land after `v12a-env-helpers.patch` in both `sort` and `sort -V` collations. |
| `v10-oem-uniformity.patch`         | R10 D4    | `acpi-deep-env` (m31)    | Replace per-table `BOCHS ` fallback with uniform host OEM-ID/Table-ID. |
| `v11-dmar-cap-mask.patch`          | R10 D4    | `acpi-deep-env` (m31)    | VT-d CAP/ECAP bits AND-masked to real PCH-gen or scalable-server silhouette. |
| `v12-bert-pptt.patch`              | R10 D4    | `acpi-deep-env` (m31)    | Emit BERT (48-byte header + GESB) + Intel 3-level PPTT. |
| `v12a-env-helpers.patch`           | R13 D1    | `acpi-deep-env` (m31)    | New TU `hw/acpi/stealthvm.c` with env + HMAT/PPTT helpers used by v13-v17.  (R24 F1 renamed from `v12.5-env-helpers.patch` so the filename sorts before `v9`/`v17` under both glob and `sort -V`.) |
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
collations), both collations apply cleanly 16/16; gate RC=0.
See `docs/kvm-build-validation.md` section "QEMU patch set --
apply-order static gate (R24 F4)".

**R25 F1 dot-access coverage extension:** Pristine-symbol gate now
also classifies `x.Y` RHS member access (prev-char-is-alnum/`)`/`]`),
with a per-patch `PATCH_FIELDS` whitelist harvested from designated-
initializer LHS, `+typedef struct`/`+struct NAME`/`+static struct`
field declarations (both the single-line `blocks[4]` idiom and the
multi-line `win_osi` idiom). 743 candidates (36 new dot-field), 0
stale; gate RC=0.

**R25 F2 gate_for wiring (inline fix in m09):** Added
`gate_for["v12a-env-helpers.patch"]="-"` to
`modules/09-qemu-acpi-hardening.sh`, closing the "gate_for 미정의"
warning the R24 F1 rename left behind.  Flagged by the new R25 F3
gate below until this fix landed.

**R25 F3 module-wiring static gate:** Parses the `declare -A
gate_for=(...)` block in `modules/09-qemu-acpi-hardening.sh` and
cross-checks every row against on-disk patches under
`patches/{qemu-acpi,qemu-amd-pci,qemu-smbios,qemu-memory}`.  Flags
`MISSING_WIRING` (patch exists but no gate_for row), `DANGLING_WIRING`
(row references a missing patch), and `DUPLICATE_WIRING`.  Pure-
static -- needs neither patch(1) nor a pristine tree.  20 rows,
16 scored patches, 0/0/0; gate RC=0.  See
`docs/kvm-build-validation.md` section "QEMU patch set --
module-wiring static gate (R25 F3)".

**R25 F4 patch-apply-idempotent static gate:** Copies pristine to
scratch, applies the chain at `--fuzz=3` (production parity with
module 09), then re-applies each patch at `--fuzz=3 --dry-run`.
Classifies `IDEM_CLEAN` / `REJECT_CLEAN` / `DOUBLE_APPLY`.  Six
patches (`v5-dsdt-iommu`, `v6-pcihp-cleanup`, `v12b-mcfg-base`,
`v13-amd-srat-ccd`, `v15-amd-pptt`, `v17-amd-mcfg-ivrs`) re-anchor
elsewhere under fuzz slop on re-apply; these live in a hard-coded
`BASELINE_DOUBLE_APPLY` allowlist with the m09 F5 sentinel as the
production mitigation.  A new DOUBLE_APPLY outside the baseline
fails RC=1.  IDEM=8, REJECT=2, DOUBLE_APPLY(baseline)=6,
DOUBLE_APPLY(new)=0; gate RC=0.  See `docs/kvm-build-validation.md`
section "QEMU patch set -- apply-idempotent static gate (R25 F4)".

**R25 F5 module-09 entry sentinel (inline fix in m09):** Added
`-f "$qemu_src/.autovirt-applied"` short-circuit at the entry of
`apply_stealthvm_acpi()` so the F4 baseline cannot double-apply in
production; also fixed the `-d` -> `-f` typo in `fetch_qemu_source()`
at module line 55.  Operators who deliberately want to re-apply must
delete the sentinel first (the m09 log line now documents this).

As of R25, the static tier is **8 gates, all RC=0**: patch-counts,
kvm-symbol-collisions, pristine-symbols, env-collisions, apply-order,
module-wiring, apply-idempotent, acpi-chain.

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
