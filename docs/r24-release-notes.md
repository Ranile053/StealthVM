# R24 Release Notes -- qemu-acpi helper + consumer rename, chain-smoke floor raise, two new static gates (all RC=0)

R23 brought every scored `patches/qemu-acpi/v*.patch` to PASS against
pristine QEMU 11.0.3 + `autovirt-base.patch` in module-09 glob order
(15 / 15 scored + 1 / 1 helper) and added the pristine-symbol static
gate that catches apply-clean / compile-broken regressions. R23 left
three risks on the table:

1. The env-helpers helper was still named `v12.5-env-helpers.patch`.
   Under module 09's bash-glob order the dot-spelling sorted before
   `v9` / `v17` (good -- the helper creates `hw/acpi/stealthvm.c`
   which v9 / v17 patch), but under a strict `sort -V` numeric order
   the dot-spelling sorted *after* v9 / v17, so a numeric harness
   reported FAIL on both. More fundamentally, `v9-mcfg-base.patch`
   had a lexical slot earlier than its real dependency (`v9 < v12*`
   in every collation), so even renaming the helper to `v12a` left
   `v9` out of order under `sort -V`.

2. The chain-smoke threshold was still `MIN_PASS=12`, i.e. the pre-R22
   floor, which meant three scored patches could silently regress to
   FAIL without tripping CI even though all 15 are now expected to
   PASS.

3. Two R20-era invariants had no static gate at all: (a) every env
   var a qemu-acpi patch consumes should be documented in
   `patches/qemu-acpi/README.md` or `stealthvm.conf.example`, and
   (b) `patches/qemu-acpi/*.patch` should apply with the same
   pass / fail outcome under every sane filename collation (glob,
   `sort`, `sort -V`) so the production module-09 flow is portable.

R24 closes 1 (two renames), closes 2 (threshold raise), adds static
gates for 3 (F3 env-collisions, F4 apply-order), and resolves the
drift those gates surface with inline F6 + F7 doc work so every gate
reports RC=0 on the shipped tree.

## TL;DR -- what R24 changes

- **F1. `patches/qemu-acpi/v12.5-env-helpers.patch` renamed to
  `v12a-env-helpers.patch`.** Takes R23's deferred Option (B). Under
  bash-glob and plain `sort` the new filename sorts between
  `v12-bert-pptt` and `v13-amd-srat-ccd`; under `sort -V` it sorts just
  before `v12-bert-pptt` (version order ranks `v12a` ahead of the
  `v12-` spelling). In all three collations it still precedes its
  consumers `v12b-mcfg-base` and `v17-amd-mcfg-ivrs` -- the ordering
  invariant that matters. Shipped source bytes inside `hw/acpi/stealthvm.c` and
  `include/hw/acpi/stealthvm.h` retain their original `R13 v12.5:`
  attribution tags (historical source-code metadata; editing them
  would change shipped bytes).

- **F2. `tests/check-qemu-acpi-chain.sh` threshold tightened from
  `MIN_PASS=12` to `MIN_PASS=15`.** With R23's five rewrites and
  R24 F1/F6's two renames the scored chain is 15 / 15 PASS in every
  collation against `autovirt-base + pristine 11.0.3`. Keeping the
  floor at 12 would let any three scored patches silently regress to
  FAIL without tripping CI. R24 F2 raises the floor to the full
  observed baseline. `install.sh --self-check` picks the new
  threshold up automatically (it defers to `QEMU_ACPI_MIN_PASS`); the
  dynamic tier runs only when `QEMU_ACPI_VERIFY_TREE` is exported, so
  tree-less CI stays unaffected.

- **F3. `tests/check-stealthvm-env-collisions.sh` added (new static
  gate, 293 lines).** Scans every `+line` of
  `patches/qemu-acpi/v*.patch` for `stealthvm_env_{flag,u32,u64}` and
  `getenv("STEALTHVM_*")` references, and cross-references the
  extracted name set against two documented-env corpora:
  `stealthvm.conf.example` and the "env vars" sections of
  `patches/qemu-acpi/README.md`. Reports two failure classes: (i)
  COLLISION -- the same env var read with different default values in
  different patches, and (ii) UNDOCUMENTED_ENV -- a patch body
  consumes a `STEALTHVM_*` env var that neither doc mentions. Wired
  into `install.sh --self-check` as a mandatory static tier (no tree
  required). **Current shipped-tree RC=0** after R24 F7 documents the
  10 outstanding undocumented env vars.

- **F4. `tests/check-qemu-apply-order.sh` added (new static gate, 222
  lines).** Patches a pristine QEMU 11.0.3 tree twice -- once with
  patches iterated in plain `sort` (glob / alphanumeric) order and
  once in `sort -V` (numeric) order -- then compares the per-patch
  PASS / FAIL outcome. A divergence is the latent portability bug
  the R22 scope review flagged: `patch -F3` accepting a different
  subset of the chain depending on which collation the invoking shell
  / module picks means a well-meaning rewrite from `for p in
  v*.patch` to `for p in $(ls v*.patch | sort -V)` in install.sh, CI
  scripts, or a packager's post-extract hook would silently break
  scored patches. Pure bash + `patch -F3 --silent --forward`; CI-safe
  self-skip when no QEMU tree is configured. Wired into `install.sh
  --self-check` as an optional dynamic tier under the same
  `QEMU_ACPI_VERIFY_TREE` env gate as the chain-apply smoke, so
  tree-less CI stays unaffected. **Current shipped-tree RC=0** after
  R24 F6 renames `v9` to `v12b` and both collations align 16/16.

- **F5. v3-delta pristine-signature re-audit.** All six R24-scope
  ACPI signatures (WAET, SRAT, SLIT, TPM2, BGRT, FPDT) audited
  against pristine 11.0.3 (`hw/i386/acpi-build.c` +
  `hw/acpi/aml-build.c`). No duplicate-table collisions. WAET is
  explicitly dropped from v3-delta (pristine already emits
  byte-identical Flags=0x02); TPM2 / SRAT / SLIT helpers in
  v3-delta are gated on the exact complement of pristine's call-site
  guard (mutex); BGRT and FPDT have zero pristine emitter so the
  unconditional v3-delta emitters are safe. Scope: no patch-body
  edits; this is the audit that confirms R23's v3-delta rewrite
  holds.

- **F6. `patches/qemu-acpi/v9-mcfg-base.patch` renamed to
  `v12b-mcfg-base.patch`.** Closes the last apply-order divergence
  that F1 alone left behind. Under `sort -V` (numeric collation), `v9
  < v10 < v11 < v12 < v12a`, so `v9-mcfg-base.patch` would run before
  `v12a-env-helpers.patch` and fail because its hunk targets
  `hw/acpi/stealthvm.c`, a file v12a creates. Renaming `v9` to
  `v12b-mcfg-base.patch` places it strictly after `v12a` in every
  collation (`v12 < v12a < v12b < v13`). Consumer updates: module 09
  gate_for map, module 31 patch-list array, install.sh log string,
  docs/README/DETECTION-VECTORS/kvm-build-validation/patches READMEs
  all point at the new filename. Historical release notes
  (r10..r23) and the patch body's own `R10 D4 v9-mcfg-base` header
  attribution tag are preserved (editing them would rewrite history).

- **F7. Document the `STEALTHVM_AMD_HMAT_*` family (10 vars) in
  `stealthvm.conf.example`.** The 10 AMD HMAT latency/bandwidth dials
  consumed by `v14-amd-hmat-ccd.patch` were shipped in R13 but never
  made it into the conf.example or the README env-vars table. R24 F7
  adds a dedicated section after the AMD RAPL block with reference
  values (Zen 4 defaults inline as comments; the vars themselves
  default to empty so the patch's hard-coded fallbacks apply). This
  flips `tests/check-stealthvm-env-collisions.sh` to RC=0.

- **F8. Documentation refresh.** `patches/qemu-acpi/README.md` Status
  table + `patches/qemu-acpi/autovirt-requirements.md` Fail-Mode
  Summary + `docs/kvm-build-validation.md` changelog all pick up F1
  / F2 / F6. `README.md` linkage bullet (section 6) + Apply-order
  block pick up the new filenames. `docs/DETECTION-VECTORS.md` row
  for the ACPI deep-tables shaping mechanism re-anchors to the new
  filenames. This file (`docs/r24-release-notes.md`) is the
  breaking-change advisory for anyone tracking the chain-apply floor
  or the two renames.

## Scope split

| Group | Area | R24 item |
|-------|------|----------|
| F1 | `patches/qemu-acpi/` | Rename `v12.5-env-helpers.patch` -> `v12a-env-helpers.patch`; `git mv`; header-only edits across dependents |
| F2 | `tests/check-qemu-acpi-chain.sh` + `install.sh` + `docs/kvm-build-validation.md` | `MIN_PASS` default raised 12 -> 15 |
| F3 | `tests/check-stealthvm-env-collisions.sh` (new, 293 lines) + `install.sh` --self-check wiring | Env-collision / undocumented-env static gate |
| F4 | `tests/check-qemu-apply-order.sh` (new, 222 lines) + `install.sh` --self-check wiring | Collation-divergence static gate |
| F5 | `patches/qemu-acpi/v3-delta.patch` (audit, no edits) | WAET / SRAT / SLIT / TPM2 / BGRT / FPDT pristine-collision audit |
| F6 | `patches/qemu-acpi/`, `modules/{09,31}`, `install.sh`, `README.md`, `docs/`, `patches/qemu-acpi/*.md` | Rename `v9-mcfg-base.patch` -> `v12b-mcfg-base.patch` + consumer updates |
| F7 | `stealthvm.conf.example` | Document 10 `STEALTHVM_AMD_HMAT_*` env vars (closes R24 F3 UNDOCUMENTED_ENV findings) |
| F8 | `README.md` + `patches/qemu-acpi/README.md` + `patches/qemu-acpi/autovirt-requirements.md` + `docs/kvm-build-validation.md` + `docs/DETECTION-VECTORS.md` + `docs/r24-release-notes.md` (this file) | Documentation refresh |

## Verification expected to hold after R24 (all shipped-tree RC=0)

<!-- AR-63: HISTORICAL SNAPSHOT. The aggregate wording in this section
     ("runs six gates", "RC=0 on both tree-less and tree-configured boxes",
     per-gate "self-skip exit 0") describes install.sh --self-check as it was
     WORDED at the R24 release. Two points are now known to be imprecise:
     (1) self_check() wires more than six gates (see below), and (2) the
     tree-dependent gates self-skip with exit 77 (could-not-verify), which
     self_check() aggregates to exit 2 (INCOMPLETE) on a tree-less box -- NOT
     exit 0. The authoritative present-day contract is in the "Current
     --self-check contract (present state)" section that follows this one;
     consult it, not this snapshot, for the gate list and exit codes. The
     individual per-gate RC=0 expectations below (each checker in isolation)
     remain accurate. -->

> **Historical (R24 release snapshot -- AR-63).** This section is retained
> as the R24-release record. Its aggregate "six gates" count and its "RC=0
> on a tree-less box" / "self-skip exit 0" wording have been superseded; see
> **"Current `--self-check` contract (present state)"** below for the
> reconciled gate list and exit-code table. The per-checker expectations in
> this section (e.g. "`@@` counts still match", "no `patches/kvm` touched")
> remain valid.

- `tests/check-qemu-patch-counts.sh`: unchanged -- F6 is a `git mv`
  with no body edits; the apply-order gate is a brand-new .sh. Every
  `@@ -A,B +C,D @@` count still matches its body. **Expected RC=0.**

- `tests/check-kvm-symbol-collisions.sh`: unchanged -- R24 touches
  no `patches/kvm/*.patch`. **Expected RC=0.**

- `tests/check-qemu-patch-pristine-symbols.sh`: unchanged -- F6 is
  rename-only; identifier set of the `+lines` is bit-identical to
  R23. **Expected RC=0 on a developer box with the R19 snapshot;
  CI-safe self-skip exit 0 on a box without one.**

- `tests/check-stealthvm-env-collisions.sh` (R24 F3, new): all 10
  previously undocumented `STEALTHVM_AMD_HMAT_*` env vars now declared
  in `stealthvm.conf.example`. **Expected RC=0.**

- `tests/check-qemu-apply-order.sh` (R24 F4, new): both collations
  (`sort` and `sort -V`) apply 16/16 patches cleanly to pristine +
  autovirt-base. **Expected RC=0 with a tree configured; CI-safe
  self-skip exit 0 without one.**

- `tests/check-qemu-acpi-chain.sh`: scored 15 / 15 in module-09 glob
  order against `autovirt-base + pristine QEMU 11.0.3`, helper 1 / 1.
  Default threshold **MIN_PASS = 15** (R24 F2; up from 12).
  **Expected RC=0 with a tree configured; CI-safe self-skip exit 0
  without one.**

- `install.sh --self-check`: *(R24 release snapshot; corrected below --
  AR-63)* at R24 this was described as running six gates (kvm-collisions,
  qemu-count, pristine-symbols, env-collisions, apply-order, chain-apply).
  The present `self_check()` wires more gates, and on a **tree-less box the
  tree-dependent gates self-skip with exit 77**, so `--self-check` returns
  aggregate **exit 2 (INCOMPLETE), not RC=0** there; RC=0 is reached only
  when every prerequisite tree/snapshot is present (so no gate self-skips).
  See "Current `--self-check` contract (present state)" below for the
  authoritative gate list and exit-code table.

## Current `--self-check` contract (present state)

*AR-63: this section is the authoritative, present-day description of
`install.sh --self-check`, reconciled against the `self_check()` function in
`install.sh` and `ls tests/` on the current branch
(`fix/r23-astra2-remediation`). Where it disagrees with the R24-release
"six gates / RC=0 tree-less" snapshot above, this section is correct.*

### Gates actually wired into `self_check()`

`self_check()` invokes the gates below in this tally order (the `for entry in
...` list in `install.sh`). Thirteen are always invoked; the fourteenth
(chain-apply) is an opt-in dynamic smoke:

| # | gate (`tests/`) | kind | self-skip behaviour |
|---|-----------------|------|---------------------|
| 1 | `check-kvm-symbol-collisions.sh` | static | never (0/1; AR-54 adds 2 = INCOMPLETE on an unparsed in-scope file) |
| 2 | `check-qemu-patch-counts.sh` | static | never (0/1; AR-55 adds 2 = INCOMPLETE on an empty/unparseable patch) |
| 3 | `check-qemu-patch-pristine-symbols.sh` | static + snapshot | **exit 77** if the pristine QEMU snapshot is absent |
| 4 | `check-stealthvm-env-collisions.sh` | static | **exit 77** only if `patches/qemu-acpi/` is absent |
| 5 | `check-qemu-apply-order.sh` | dynamic (patches a tree) | **exit 77** if no pristine QEMU tree is reachable |
| 6 | `check-kvm-struct-anchor-apply.sh` (SV-048) | dynamic (git-apply) | **exit 77** if no pristine Linux 6.6 tree is reachable |
| 7 | `check-profile-tsx-ctrl.sh` | static | never (pure static) |
| 8 | `check-amd-persona-coverage.sh` | static | never |
| 9 | `check-anchor-migration-cohesion.sh` | static | never |
| 10 | `check-kvm-r23-wiring.sh` | static | never |
| 11 | `check-qemu-acpi-r23-fixes.sh` | static | never |
| 12 | `check-shell-safety.sh` (AR-64) | static | never (pure static; scans every tracked `*.sh` + extensionless shell helpers + `conf.example`) |
| 13 | `check-build-unverified-artifacts.sh` (AR-34/35/37) | static, config-aware | never self-skips; PASSES (rc 0) on a default install (`KVM_PATCH`/`QEMU_ACPI_BUILD`=false) and FAILS CLOSED (rc 1) only when the operator opts into deploying the build-unverifiable KVM/QEMU artifacts |
| 14 | `check-qemu-acpi-chain.sh` | dynamic, opt-in | runs only when `QEMU_ACPI_VERIFY_TREE` is exported; otherwise recorded NOT_REQUESTED (rc 201) and excluded from the tally |

AR-64: `check-shell-safety.sh` is wired into `self_check()` (row 12 above) so a
shell-safety regression in a post-install-only input (e.g. `scripts/acpi/*.sh`,
the extensionless apply helpers/hooks under `templates/`, or the shell-sourced
`conf.example`) is tallied rather than living outside the self-check corpus.
`tests/` also ships `conf-example-lint.sh` and the `anchor-helper-abi-test.sh`
ABI harness; these are **not** part of `--self-check` (the ABI preflight runs
separately inside the R10 bundle).

AR-34/35/37: `check-build-unverified-artifacts.sh` is wired into `self_check()`
(row 13 above) as a fail-closed deploy gate for the build-dependent KVM/QEMU
artifacts the Astra2 audit flagged as unverifiable in this toolkit's environment
(no WSL/compiler/iasl): the `stealthvm-uuid-ioctl.patch` hunk that defines
functions inside `kvm_vm_ioctl()` (AR-34), the cross-mm anchor-helper VM-ioctl
path the kernel rejects with `-EIO` (AR-35), and the QEMU patches whose
`#include` paths QEMU 11.0.3 relocated (AR-37). The gate is config-aware: with
`KVM_PATCH`/`QEMU_ACPI_BUILD` at their shipped `false` defaults none of these
artifacts is deployed, so it prints the detected defects for visibility and
**passes** (does not block a default install); it **fails closed** only when the
operator opts into deploying them. The underlying artifact fixes are deferred —
they require an approved isolated build (preprocess/type/link, kernel build +
scope check, boot) that this environment cannot produce, and the artifacts are
part of the guest-identity surface the maintenance scope must not complete.

### Exit codes

Per-gate result, as classified by `self_check()` (AR-52):

| gate rc | meaning | tally effect |
|---------|---------|--------------|
| `0` | PASS -- ran and verified | counted (ran + expected) |
| `77` | SKIP -- ran but a prerequisite (pristine tree/snapshot) was absent, so it verified nothing | counted (ran + expected), surfaced loudly as SKIP |
| `200` | NOT_RUN -- a required gate file was missing | expected but not ran; fails closed |
| `201` | NOT_REQUESTED -- optional gate the operator did not enable (chain-apply without `QEMU_ACPI_VERIFY_TREE`) | excluded from the tally |
| any other non-zero | FAIL | counted (ran + expected) |

A gate's own `2` (INCOMPLETE -- e.g. AR-53 incomplete scored set, AR-54
unparsed in-scope file, AR-55 empty/unparseable patch) is not one of the
`0/77/200/201` codes, so `self_check()` routes it through the "any other
non-zero" row to **FAIL** (fail-closed: a patch that could not be verified
does not pass).

Aggregate `self_check()` / `--self-check` exit:

| exit | meaning |
|------|---------|
| `0` | all gates ran and passed |
| `1` | at least one gate FAILED, **or** a required gate did not run (missing file) |
| `2` | no failure, but one or more gates SKIPPED (prerequisite tree absent) -- INCOMPLETE, explicitly "NOT a full pass" |

Consequently, on a box with **no pristine QEMU/Linux trees**, gates 3/5/6
self-skip (exit 77), so `--self-check` returns **exit 2 (INCOMPLETE)**, not
`0`. `RC=0` is reached only when every prerequisite is present so that no
gate self-skips. (This corrects the R24-era "RC=0 on both tree-less and
tree-configured boxes" wording above.)

Full-install coupling (`run_preflight_gate`, shared by `--full` and the
interactive "1) 전체 자동 설치" path): a self-check exit of **1 aborts** the
install; exit **2 warns and continues** (base-VM modules 01-07 need no QEMU
patch tree). `--module <one>` is exempt (explicit single-step escape hatch).

### Gate-script note (AR-53/54/55)

The three static gates hardened in this remediation keep the individual-gate
`0/1/2(/77)` convention: `check-qemu-acpi-chain.sh` now returns `1` for a
rejected/mixed scored patch or a failed-but-present AutoVirt base, and `2`
when the required scored set is incomplete (AR-53); `check-qemu-patch-counts.sh`
(AR-55) and `check-kvm-symbol-collisions.sh` (AR-54) now return `2` when a
patch could not be parsed/validated rather than reporting it as a
zero-violation pass. Each still reports shipped-tree `RC=0`.

## R24 breaking-change advisory

**Operators who tracked R23 need to update exactly two paths:** any
local script, wrapper, or cached manifest that referred to
`patches/qemu-acpi/v12.5-env-helpers.patch` by name must switch to
`v12a-env-helpers.patch`, and any that referred to
`patches/qemu-acpi/v9-mcfg-base.patch` must switch to
`v12b-mcfg-base.patch`. Module 09
(`modules/09-qemu-acpi-hardening.sh`) iterates `"$pdir"/*.patch`, so
the module itself picks the new names up automatically -- the
advisory is for anyone who pinned the old filenames in their own
tooling. Module 31 (`modules/31-acpi-deep-tables.sh`) has an explicit
patch-list array which R24 F6 updates in place.

**No runtime behaviour change in R24.** It is a plumbing release:
two renames, one threshold raise, two static gates, one audit, one
env-var doc landing, no changes to shipped `hw/acpi/*.c` bytes other
than the historical `R10 D4 v9-mcfg-base` attribution tag carried
through F6's rename.

## R25 deferral list

- **Real-Linux `make -C arch/x86/kvm modules` validation.** Carried
  from R19 / R20 / R21 / R22 / R23; still Windows-blocked on this
  workstation. The R23 F6 pristine-symbol gate + R24 F3 env-collisions
  gate + R24 F4 apply-order gate between them cover apply-clean /
  compile-broken, env-contract drift, and collation-portability as
  static tiers.

- **`check-qemu-patch-pristine-symbols.sh` dot-access coverage.**
  Carried from R23. The R23 F6 gate only scans arrow-style accesses
  (`x->Y`); dot-level drift (`foo.bar`) is a future tier because
  locally-declared struct arrays legitimately introduce field names
  and cannot be distinguished from stale references at the token
  level without a real parser.

- **Snapshot subset expansion.** Carried from R23. The pinned R19
  tree-wide snapshot covers `hw/{acpi,i386,nvram,pci-host,smbios}/*.c`
  plus their canonical headers. Patches that reference symbols
  defined elsewhere (e.g. `hw/acpi/x86.c`'s per-CPU MADT builder)
  fall through the whitelist and are caught only indirectly.

- **v7 per-CPU type-0 suppression against `hw/acpi/x86.c`.** Carried
  from R23. The current v7 helper is callable but the actual MADT
  body edit was dropped (pristine's loop lives in `hw/acpi/x86.c`,
  which the R19 snapshot doesn't carry). R25+ can land the body edit
  once the snapshot is extended.

## Operator notes

- No `stealthvm.conf` changes required beyond the two filename
  updates above. The 10 new `STEALTHVM_AMD_HMAT_*` entries in
  `stealthvm.conf.example` default to empty strings, keeping R13+
  behaviour byte-identical for operators who do not set them.
- R24 touches tooling and documentation; no changes to any shipped
  binary or any KVM / QEMU `.c` source byte beyond the two patch
  filenames (`git mv`).
- `install.sh --self-check` gate inventory: see the
  "Current `--self-check` contract (present state)" section above for the
  authoritative present-day list (thirteen always-invoked gates plus the
  opt-in chain-apply smoke) and the exit-code table. *(AR-63: the earlier
  "6 static gates ... all report RC=0" wording was an R24-release snapshot --
  it undercounted the gates `self_check()` now runs and omitted that a
  tree-less box self-skips the tree-dependent gates with exit 77, yielding
  aggregate exit 2 (INCOMPLETE), not RC=0.)*
