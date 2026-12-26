# R22 Release Notes -- qemu-acpi v2 retirement + module-17 legacy fallback removal

R21 shipped the authoritative repo-local `patches/qemu-acpi/autovirt-base.patch`
and the full-chain apply smoke `tests/check-qemu-acpi-chain.sh`.  Chain
verification against pristine QEMU 11.0.3 (plus base) surfaced three stale
items that R22 cleans up: the orphaned `v2-cumulative.patch` whose payload had
been absorbed into `autovirt-base.patch`, the chain-order documentation gap
for `v9-mcfg-base.patch` / `v17-amd-mcfg-ivrs.patch` when harnesses sort
numerically, and the one-release legacy-name fallback in
`modules/17-hv-msr-hardening.sh` that R20 F3 kept as a transitional aid.

**R22 adds no new runtime behaviour.**  It is a tree-hygiene release:
patch-set composition tightened, documentation brought up to date, one
legacy-name fallback retired (with an operator-visible breaking change
documented below).

## TL;DR -- what R22 changes

- **F1. `patches/qemu-acpi/v2-cumulative.patch` deleted.** Every hunk it
  carried is now a strict subset of `patches/qemu-acpi/autovirt-base.patch`
  (shipped R21 F1).  Keeping it in-tree caused duplicate C declarations
  (`fw_cfg_set_pio_signature` at two different header offsets) and ACPI
  device-name collisions (`DRAC` / `PDRC` fighting for the MCFG reservation
  role).  Scored denominator drops from "/16" to "/15" across the status
  tables and in `tests/check-qemu-acpi-chain.sh`'s helper note.
  - `modules/09-qemu-acpi-hardening.sh`: `gate_for` map no longer lists
    `v2-cumulative.patch`; header comment and `apply_autovirt_base()` /
    `apply_stealthvm_acpi()` preambles updated.
  - `patches/qemu-acpi/README.md`: "Base layer" section updated,
    apply-order table starts at `v3-delta.patch`, R20 F1 status table
    collapsed to 15 rows, summary + R21 F3 follow-up note rephrased for the
    post-R22 chain.
  - `patches/qemu-acpi/autovirt-requirements.md`: Fail-Mode Summary
    rewritten against the 15-patch set; new "Deferred-to-R23 rescue work
    (R22 F4)" section records the v3-delta and v15-amd-pptt rescue designs.

- **F2 / F3. `v9-mcfg-base.patch` + `v17-amd-mcfg-ivrs.patch` chain-order
  decision recorded.**  The R22 scope review classified the chain-test
  failure as a harness-ordering artifact: `v12.5-env-helpers.patch` creates
  `hw/acpi/stealthvm.c`, and `v9` / `v17` both patch that new file.  In bash
  glob (alphanumeric) order `v12.5` sorts before `v9` / `v17`, so module
  09's production apply loop works; a harness that sorts v2..v17 numerically
  (and excludes v12.5 from its scored set) reproduces the "v9 / v17 can't
  find file to patch" symptom.  R22 F2 / F3 kept the existing glob-order
  harness (`tests/check-qemu-acpi-chain.sh`) and added a block comment to
  the script spelling out the decision, deferring the v12.5 rename to R23.
  **No patch-body changes.**

- **F4. `v3-delta.patch` and `v15-amd-pptt.patch` rescue deferred to R23.**
  The R22 scope review labelled both as "small" rescue candidates.  On
  inspection, v3-delta needs its hunk headers rebased against the shipped
  base's offsets (v2-cumulative's line 40 vs `autovirt-base`'s line 97),
  and v15 needs the v12 PPTT scaffold hoisted into `autovirt-base.patch`.
  Both are tracked under a new "Deferred-to-R23 rescue work (R22 F4)"
  section in `patches/qemu-acpi/autovirt-requirements.md`.

- **F5. `modules/17-hv-msr-hardening.sh` legacy-name fallback removed.**
  R20 F3 renamed the env knobs `STEALTHVM_HV_IPI_LATENCY_NS_{MIN,MAX}`
  (R7.1 spelling) to `STEALTHVM_HV_IPI_LAT_NS_{MIN,MAX}` to match the
  kernel module_param names in `patches/kvm/hv-persona-full.patch`.  The
  R20 F3 release note promised the legacy spelling would stay honoured
  for one release as an in-place upgrade aid; R22 F5 ends that transitional
  window.  **See the breaking-change note below.**

- **F6. Documentation refresh.**  `patches/qemu-acpi/README.md` Status
  table + `docs/kvm-build-validation.md` pick up the new 15-patch
  denominator, the new default threshold of 12, and the R22 F2 / F3
  chain-order note.

## Breaking change -- operator action required

> **If and only if** your `stealthvm.conf` (hand-rolled, not refreshed from
> `stealthvm.conf.example` since R20) still carries
> `STEALTHVM_HV_IPI_LATENCY_NS_MIN` or `STEALTHVM_HV_IPI_LATENCY_NS_MAX`,
> those names **no longer take effect** in R22.  Rename to the current
> keys:
>
> ```
> STEALTHVM_HV_IPI_LATENCY_NS_MIN=500     -> STEALTHVM_HV_IPI_LAT_NS_MIN=500
> STEALTHVM_HV_IPI_LATENCY_NS_MAX=2000    -> STEALTHVM_HV_IPI_LAT_NS_MAX=2000
> ```
>
> If you leave the legacy names in place, `modules/17` silently falls
> through to the kernel `module_param_named` defaults
> (`stealthvm_hv_ipi_lat_ns_min=500`, `stealthvm_hv_ipi_lat_ns_max=2000`)
> as declared in `patches/kvm/hv-persona-full.patch`.  Functionally
> harmless **unless** you were overriding those defaults; in that case
> module 17 will quietly use 500 ns / 2000 ns instead of your intended
> values.  There is no warning for the stale names because they are
> ordinary env-var reads with no sentinel to grep on.
>
> `stealthvm.conf.example` has shipped the new names since R20 F3;
> refreshing from it is the recommended fix.

No other breaking changes: the kernel sysfs-param names, the kvm module
options file layout, and every other R20 / R21 contract are unchanged.

## Scope split

| Group | Area | R22 item |
|-------|------|----------|
| F1 | `patches/qemu-acpi/` + `modules/09` + `patches/qemu-acpi/README.md` + `patches/qemu-acpi/autovirt-requirements.md` | v2-cumulative.patch deletion |
| F2 / F3 | `tests/check-qemu-acpi-chain.sh` | chain-order decision comment (no body edits) |
| F4 | `patches/qemu-acpi/autovirt-requirements.md` | v3-delta + v15-amd-pptt rescue deferred to R23 |
| F5 | `modules/17-hv-msr-hardening.sh` + `stealthvm.conf.example` | legacy IPI-latency env-name fallback removed |
| F6 | `patches/qemu-acpi/README.md` + `docs/kvm-build-validation.md` | documentation refresh (denominator, threshold, chain-order note) |

## Verification expected to hold after R22

- `tests/check-qemu-patch-counts.sh`: 22 patches (down from 23) / fewer
  hunks, same pass status -- every remaining `@@ -A,B +C,D @@` count
  matches its body.
- `tests/check-kvm-symbol-collisions.sh`: unchanged -- R22 touches no
  `patches/kvm/*.patch`, so the 37-patch / collision-free baseline from
  R21 carries forward.
- `tests/check-qemu-acpi-chain.sh`: `scored_total` drops from 16 to 15
  with v2's deletion.  Against a pristine tree with the shipped
  `patches/qemu-acpi/autovirt-base.patch` applied, expected
  `scored_pass` = 9 / 15 against the R20-verified pristine floor
  (unchanged pass set, minus the deleted v2).  Default MIN_PASS = 12
  (R22 F1; was 13 pre-R22) and still reachable with the full base
  contract satisfied.
- `install.sh --self-check`: unchanged -- the three gates above are the
  only ones it runs.

## Deferred to R23

- v3-delta header rebase against the shipped `autovirt-base.patch`
  offsets (F4 design note).
- v12 PPTT scaffold hoist into `autovirt-base.patch` to unblock v15-amd-
  pptt (F4 design note).
- Option-B of the scope review: rename `v12.5-env-helpers.patch` to a
  filename that sorts earlier in every collation (e.g.
  `autovirt-env-helpers.patch`) so a strict-numeric chain harness also
  applies it before v9 / v17.
- Real-Linux `make -C arch/x86/kvm modules` validation (still
  Windows-blocked, carried from R19..R21).
