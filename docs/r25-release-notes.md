# R25 Release Notes -- dot-access coverage, module-wiring gate, apply-idempotent gate at production fuzz, module-09 entry sentinel

R24 brought the full `patches/qemu-acpi/v*.patch` chain to 16 / 16 PASS
under both `sort` and `sort -V` collations, raised the chain-smoke
floor to 15, and added two new static gates (env-collisions,
apply-order). R24 left three risks on the table:

1. The pristine-symbol gate (R23 F6) only covered arrow (`x->Y`) and
   function-call (`Y(`) access styles. Dot access (`x.Y`) was marked
   "out of scope" in the header comment because of locally-declared
   anonymous-struct idioms that legitimately introduce their own field
   names (autovirt-base `win_osi[n].osi` / `.osys`, v14 `blocks[k]
   .data_type` / `.local_v` / `.xccd_v` / `.xsock_v` / `.xboth_v`). The
   coverage gap meant a patch that referenced a non-existent dot-
   accessed field would apply cleanly and only break at compile time.

2. Module 09's `gate_for[...]` associative array had no entry for
   `v12a-env-helpers.patch` (R24 F1 renamed `v12.5-env-helpers.patch`
   to `v12a-env-helpers.patch` but did not add the matching gate_for
   row). The glob loop over `*.patch` still picked the file up, but
   module 09 emitted a `gate_for[v12a-env-helpers.patch] 미정의` warning
   on every run, and there was no static check to catch an actual
   dangling or missing wiring the next time the patch set was
   restructured.

3. R24's `check-qemu-apply-order.sh` verified the chain applies in
   either filename collation, but did NOT exercise the production-
   hazard class of "same patch re-applied silently via `--fuzz=3`
   slop". Module 09 applies qemu-acpi patches with `patch -p1
   --forward --fuzz=3`. A sentinel-logic bug or orchestrator retry
   could re-run `apply_stealthvm_acpi()`, and six existing patches
   have at least one hunk whose pre-image context is repeated
   elsewhere in the target file closely enough that `--fuzz=3`
   re-anchors against the duplicate -- silently doubling struct
   members, ACPI table entries, and DSDT/SRAT/PPTT/IVRS bytes.

R25 closes 1 (F1 extends the pristine-symbol gate with conservative
dot-access coverage), closes 2 (F2 adds the gate_for row + F3 adds a
static module-wiring gate), and closes 3 (F4 adds an apply-idempotent
gate running at the production fuzz level, plus F5 adds the entry-
level `.autovirt-applied` sentinel to `apply_stealthvm_acpi()` so the
six baseline double-apply patches cannot actually fire twice in
production).

## TL;DR -- what R25 changes

- **F1. `tests/check-qemu-patch-pristine-symbols.sh` extended with
  conservative dot-access coverage (+249 lines).** A third scan in
  `extract_candidates()` emits `DOT_FIELD` candidates for `.ident`
  where the character before the dot is alnum / `)` / `]` (member
  access on a RHS expression). Designated-init LHS (`.sig = ...`),
  float literals (`0.5`), and comment / string content are all
  skipped by the prev-char gate and the existing string / comment
  hygiene. A new `harvest_patch_fields()` helper runs a two-state
  awk machine over the patch to build `PATCH_FIELDS`: a per-patch
  whitelist of identifiers legitimately introduced by (a)
  designated-initializer LHS, (b) `+typedef struct { ... TYPE ident;
  ... } NAME;` field decls, (c) `+struct NAME { ... TYPE ident;
  ...};` field decls, and (d) `+static (const)? struct { ... TYPE
  ident; ... } ...[N] = ...` anonymous-struct field decls. Both the
  single-line idiom (v14's `struct { uint8_t data_type; uint32_t
  local_v, xccd_v, xsock_v, xboth_v; } blocks[4]`) and the multi-line
  idiom (autovirt-base's `win_osi` array) are handled. Allow order:
  stealthvm_* / WL / PR / AV / `is_autovirt` guards get first bite,
  then `PATCH_FIELDS` handles patch-introduced names only. The arrow
  / CALL checks are untouched. Exit codes unchanged (0 clean, 1 on
  violation, 2 on setup error, CI-safe skip when no snapshot).

- **F2. `modules/09-qemu-acpi-hardening.sh` gate_for map adds a row
  for `v12a-env-helpers.patch` (+9 lines of comment + 1 entry).**
  Marked "-" (always apply). Closes the "gate_for[...]: 미정의"
  warning R24 F1 left open. The helper runs strictly after v3-delta
  (which doesn't call its helpers) and strictly before every consumer
  (v12b / v13 / v14 / v15 / v16 / v17), so no sentinel gate is
  needed.

- **F3. `tests/check-qemu-patch-module-wiring.sh` added (new static
  gate, 310 lines).** Parses the `declare -A gate_for=(...)` block
  in `modules/09-qemu-acpi-hardening.sh` via an awk state machine
  and cross-checks every row against the on-disk patches under
  `patches/{qemu-acpi,qemu-amd-pci,qemu-smbios,qemu-memory}`. Flags
  `MISSING_WIRING` (patch file exists but no gate_for row --
  excluding `autovirt-base.patch` which has its own `.autovirt-base-
  applied` sentinel path), `DANGLING_WIRING` (gate_for row references
  a patch file that doesn't exist), and `DUPLICATE_WIRING` (same
  basename appears twice in gate_for). Exits 0 clean, 1 on any
  violation, 2 on setup error. Overrides `MODULE_09_FILE` and
  `PATCH_ROOT_OVERRIDE` for adversarial plumbing. Verified green on
  the R25 shipping tree after F2.

- **F4. `tests/check-qemu-patch-apply-idempotent.sh` added (new
  static gate, 359 lines).** Copies the pristine tree to a scratch
  dir, applies the full chain at `--fuzz=3` (production parity with
  module 09 / apply-order.sh), then re-applies each eligible patch
  at `--fuzz=3 --dry-run` and classifies the outcome as `IDEM_CLEAN`
  (reversed-detected), `REJECT_CLEAN` (non-zero exit with rejection
  markers), or `DOUBLE_APPLY` (zero exit, no reversed marker). The
  real-tree sweep surfaces six patches whose hunks silently re-anchor
  under fuzz slop: `v5-dsdt-iommu`, `v6-pcihp-cleanup`, `v12b-mcfg-
  base`, `v13-amd-srat-ccd`, `v15-amd-pptt`, `v17-amd-mcfg-ivrs`.
  These are tracked in a hard-coded `BASELINE_DOUBLE_APPLY` array
  with explicit rationale citing the m09 F5 sentinel mitigation.
  Exit 0 if every observed DOUBLE_APPLY is in the baseline; exit 1
  only on a *new* DOUBLE_APPLY outside the baseline. Snapshot
  resolution and CI-safe skip mirror the other gates. Adversarially
  verified: a synthetic patch with duplicated context trips the
  gate with `DOUBLE_APPLY(new)` and RC=1.

- **F5. `modules/09-qemu-acpi-hardening.sh` entry-level `.autovirt-
  applied` sentinel added to `apply_stealthvm_acpi()`, plus `-d` ->
  `-f` typo fix in `fetch_qemu_source()` (+22 lines of comment + 7
  lines of logic).** This is the actual production mitigation for
  the six F4 baseline patches. The sentinel path (`$qemu_src/.
  autovirt-applied`) is created by `touch` at the end of the apply
  function; R25 F5 adds the matching `-f` check at the function
  entry so a second invocation (operator retry, nested install flow,
  orchestrator bug) short-circuits before the per-patch `--fuzz=3`
  loop. The `fetch_qemu_source()` branch at module line 55 tested
  the sentinel with `-d` (directory test), which always evaluated
  false because `touch` creates a regular file; R25 F5 fixes this to
  `-f`. Operators who deliberately want to re-apply (fresh tarball,
  patch-set rework) must `rm $QEMU_DIR/.autovirt-applied` first;
  the log line now spells that out.

- **F6. Doc sweep.** `docs/r25-release-notes.md` added (this
  document). `README.md`, `docs/DETECTION-VECTORS.md`, `docs/kvm-
  build-validation.md`, `patches/qemu-acpi/README.md`, and
  `patches/qemu-acpi/autovirt-requirements.md` swept to reflect: the
  F1 dot-access extension, the 8-gate static tier (counts + kvm-
  symbol-collisions + pristine-symbols + env-collisions + apply-order
  + module-wiring + apply-idempotent + acpi-chain), the F5 sentinel's
  role in the install flow, and the F4 baseline allowlist.

## Independent verification on R25 shipping tree

| Gate                                         | R24    | R25        | Notes                                                                    |
| -------------------------------------------- | ------ | ---------- | ------------------------------------------------------------------------ |
| `check-qemu-patch-counts.sh`                 | RC=0   | RC=0       | 22 patches, 74 hunks, every header matches body                          |
| `check-kvm-symbol-collisions.sh`             | RC=0   | RC=0       | 37 patches, no collisions                                                |
| `check-qemu-patch-pristine-symbols.sh`       | RC=0   | **RC=0**   | 743 candidates (vs R24's 707); **36 new dot-field candidates**, all resolve |
| `check-stealthvm-env-collisions.sh`          | RC=0   | RC=0       | 16 env vars, all documented                                              |
| `check-qemu-apply-order.sh`                  | RC=0   | RC=0       | 16/16 in both `sort` and `sort -V` at `-F3`                              |
| `check-qemu-patch-module-wiring.sh` (NEW)    | --     | **RC=0**   | 20 gate_for rows, 16 scored patches, 0 missing / 0 dangling / 0 duplicate |
| `check-qemu-patch-apply-idempotent.sh` (NEW) | --     | **RC=0**   | fuzz=3; IDEM=8, REJECT=2, DOUBLE_APPLY(baseline)=6, DOUBLE_APPLY(new)=0  |
| `check-qemu-acpi-chain.sh`                   | RC=0   | RC=0       | CI-safe skip without QEMU tree                                           |

The static tier is now **8 gates, all RC=0** on the shipping R25 tree.

## Why F4 ships with a non-zero DOUBLE_APPLY baseline

The gate's **purpose** is to detect patches whose context lets
`patch -p1 --forward --fuzz=3` silently land twice. Six existing
patches meet that definition. The **production hazard** they would
otherwise create is mitigated by R25 F5's entry-level sentinel in
`apply_stealthvm_acpi()`: the function cannot run twice unless an
operator deliberately deletes the sentinel first (and the log line
documents this). This mitigation is defence-in-depth around a module
layer, not a property of the patches themselves, so the gate is
designed to **surface** the hazard class (baseline count visible on
every run) while **passing** as long as no new patch joins the
baseline. Rewriting the six patches to have unique pre-image context
is tracked as an R26 deferment; adding the sentinel was the lower-
risk ship for R25.

## R26 deferments

- F4 baseline reduction: rework `v5-dsdt-iommu` / `v6-pcihp-cleanup`
  / `v12b-mcfg-base` / `v13-amd-srat-ccd` / `v15-amd-pptt` /
  `v17-amd-mcfg-ivrs` so their hunks have unique pre-image anchors.
  A rewritten patch becomes `IDEM_CLEAN` or `REJECT_CLEAN` under
  fuzz=3 and leaves `BASELINE_DOUBLE_APPLY` -- which shrinks on each
  round. Target state is `BASELINE_DOUBLE_APPLY=()` and a lower-
  variance gate.
- Dot-access coverage of pointer-deref idioms (`(&foo)->bar` style
  mixed with `foo.bar` in struct-member chains). F1 handles the
  arrow and dot halves independently; a mixed-chain adversarial case
  is not yet in the regression corpus.
- A real-Linux-host `make` validation tier for the fully-patched
  tree. Windows-blocked: pristine QEMU 11.0.3's `configure` /
  `meson.build` toolchain assumes POSIX. The R25 static tier is a
  byte-level proxy for compilability, not a compile smoke test.
- Audit `hw/i386/acpi-build.c` per-CPU MADT type-0 suppression
  (v7-madt-x2apic.patch) against a widened pristine snapshot. The
  current r19 snapshot includes `hw/i386/*` but the type-0 branch
  needs richer control-flow context than the arrow / dot /
  CALL-level sampling that the pristine-symbol gate reads.

## Chain delta vs prior rounds

```
R22  : 8 / 15 scored + 1 / 1 helper (glob)       | 4 static gates
R23  : 15 / 15 scored + 1 / 1 helper (glob)      | 5 static gates
R24  : 15 / 15 scored + 1 / 1 helper (both!)     | 7 static gates (chain-smoke retitled)
R25  : 15 / 15 scored + 1 / 1 helper (both!)     | 8 static gates
       + 6-patch DOUBLE_APPLY baseline tracked, mitigated at m09 entry
```

## Files touched in R25

```
docs/r25-release-notes.md                            [NEW]
modules/09-qemu-acpi-hardening.sh                    [EDIT: F2 gate_for + F5 sentinel + -d→-f]
patches/qemu-acpi/README.md                          [EDIT: F6 doc sweep]
patches/qemu-acpi/autovirt-requirements.md           [EDIT: F6 doc sweep (F5 sentinel)]
docs/DETECTION-VECTORS.md                            [EDIT: F6 doc sweep (8 gates)]
docs/kvm-build-validation.md                         [EDIT: F6 doc sweep (8 gates)]
README.md                                            [EDIT: F6 doc sweep]
install.sh                                           [EDIT: F4 self-check wiring]
tests/check-qemu-patch-pristine-symbols.sh           [EDIT: F1 dot-access + PATCH_FIELDS]
tests/check-qemu-patch-apply-idempotent.sh           [NEW: F4 fuzz=3 + baseline allowlist]
tests/check-qemu-patch-module-wiring.sh              [NEW: F3 gate]
```
