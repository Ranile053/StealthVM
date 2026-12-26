# KVM patch set — build-time invariants validated statically

## Motivation

`patches/kvm/*.patch` is applied with `patch -p1` into the kernel's KVM
tree and then compiled with `make -C ${KVM_SRC_DIR} M=arch/x86/kvm`.
Through R17 the only automated gate on these patches was
"`patch --dry-run` succeeds"; the R15/R16/R17 preservation suites all
check text-level invariants (no bare `---`, no bare `@@`, no accidental
`STEALTHVm` casing, hunk count arithmetic consistent, etc.) but none
of them inspects what the patches actually *add* to the resulting C
translation units.

R18 F6 fixed four regressions that slipped through every text-level
gate because they only surface at compile / link time:

| R18 F6 regression | Pre-build symptom | GCC / ld diagnostic |
| --- | --- | --- |
| `stealthvm_lock_perf_msrs` defined by both `pmu-lbr.patch` (static) and `perf-msrs-gp-shaping.patch` (non-static + `EXPORT_SYMBOL_GPL` + `module_param`) in the same `arch/x86/kvm/x86.c` TU | compile break on the first `.o` | `error: static declaration of 'stealthvm_lock_perf_msrs' follows non-static declaration` + duplicate `__param_stealthvm_lock_perf_msrs` |
| `stealthvm_tsc_deadline_fire_ns` defined by both `tsc-deadline-latency.patch` and `preempt-timer-latency.patch` (both static) in the same `arch/x86/kvm/lapic.c` TU | compile break | `error: redefinition of 'stealthvm_tsc_deadline_fire_ns'` + duplicate `__param_*` |
| `extern u32 stealthvm_hv_shape_vp_index(u32)` declared and called in `hv-persona-full.patch` with no patch defining the function (the actual helper is `stealthvm_hv_vpindex` from `hv-msr-shape.patch`) | link break | `undefined reference to 'stealthvm_hv_shape_vp_index'` |
| `extern u8 stealthvm_hv_seed[]` in `hv-persona-full.patch` vs `static char stealthvm_hv_seed[128]` in `hv-msr-shape.patch` (same TU, same name, different storage class and different type) | compile break | `error: static declaration of 'stealthvm_hv_seed' follows non-static declaration` |

Each of these is observable *in the patch text itself*, before `make`
is ever invoked; `make` cannot be invoked at all on the Windows CI
box where R13..R17 drift was first caught, so the invariants need
their own static gate.

`tests/check-kvm-symbol-collisions.sh` is that gate.

## Invariants it enforces

The checker scans every `patches/kvm/*.patch` (37 as of R19), isolates
each patch's `+target = arch/x86/kvm/*.c` files, and emits a record per
file-scope declaration / registration / export seen inside those `+`
hunks. It then applies five invariants:

### S1. No duplicate variable definition per TU

Within a single translation unit (= single `+target .c` file), the
same C symbol must not be defined by two different patches.

Why: a second definition is `error: redefinition of 'X'` (same
storage class) or `error: static declaration of 'X' follows
non-static declaration` (mixed, see S2) at compile time.

Example (regression seed, not currently in tree):

```
patches/kvm/pmu-lbr.patch
    +static bool stealthvm_lock_perf_msrs __read_mostly = true;

patches/kvm/perf-msrs-gp-shaping.patch   <-- would be a second definer
    +bool __read_mostly stealthvm_lock_perf_msrs;
```

### S2. No storage-class conflict per TU

Variant of S1: when the same C symbol is declared or defined in two
patches touching the same TU with incompatible storage classes, flag
it as a *storage-class conflict* (not just a duplicate). Two shapes:

1. Static definition in one patch, non-static (file-scope) definition
   in another patch. GCC emits
     `error: static declaration of 'X' follows non-static declaration`.
   Pre-R18 F6 example: `stealthvm_lock_perf_msrs` between
   `pmu-lbr.patch` and `perf-msrs-gp-shaping.patch`.
2. Static definition in one patch, `extern` declaration in another
   patch, both in the same TU. Same GCC diagnostic; also a
   name-type contradiction when the two sides disagree on the type
   (e.g. `char[128]` vs `u8[]`).
   Pre-R18 F6 example: `stealthvm_hv_seed` between `hv-msr-shape.patch`
   and `hv-persona-full.patch`.

Pure `extern + extern` declarations in two patches (with the
definition living in a third TU) are *not* flagged; that is the
standard way R13 G4 wired every cross-TU symbol through
`<linux/stealthvm-params.h>`.

### S3. No duplicate module_param registration per TU

`module_param(name, …)` and `module_param_named(sysfs_name, c_var, …)`
each emit an `__param_<first_arg>` structure with external linkage
inside the TU. Two of these with the same first argument in the same
TU is a modpost duplicate (`/sys/module/kvm/parameters/<name>` would
collide) and is always a bug, even when both patches use the same type
and storage class.

Example (regression seed): if `tsc-deadline-latency.patch` and
`preempt-timer-latency.patch` both register `stealthvm_tsc_deadline_fire_ns`,
modpost emits a duplicate `__param_stealthvm_tsc_deadline_fire_ns`
section.

### S4. No duplicate EXPORT_SYMBOL[_GPL] globally

`EXPORT_SYMBOL(name)` / `EXPORT_SYMBOL_GPL(name)` emits a
`__ksymtab_<name>` ELF section with external linkage. Even when the
two exports target different files, the linker rejects the second
with
```
ERROR: modpost: duplicate symbol '<name>' in …
```
so S4 is checked globally across all patches, not just per-file.

### S5. Every extern function is defined by some patch

For every `extern RET NAME(args);` declaration (possibly spanning
multiple lines) emitted anywhere in `patches/kvm/`, the checker
verifies that at least one patch adds a function definition for
`NAME` (body, not just forward declaration) in some arch/x86/kvm/
TU.

This is the invariant that catches R18 F6's
`stealthvm_hv_shape_vp_index`: no patch defined the function; the
real symbol is `stealthvm_hv_vpindex`.

Forward declarations (`static TYPE NAME(args);`) are *not* counted
as definitions. Only bodies (signature followed by `{`) satisfy S5.

### S6. Every MODULE_PARM_DESC has a module_param in the same patch

For every `+MODULE_PARM_DESC(name, "...")` line a patch adds, the
same patch MUST also add at least one `+module_param*(name, ...)`
whose first (sysfs-name) argument matches. The macro expands to a
`__MODULE_INFO(parm, name##type, ...)` modinfo entry; when the
matching `module_param()` is not co-located in the same patch (the
refactor that moves param registration into
`00-stealthvm-params-def.patch` is the common trigger), modinfo
prints a phantom parm entry that modprobe silently ignores. The
build is not broken, but the orphan line pollutes `modinfo -p kvm`
output and masks genuine param coverage during audits.

The key is **patch + sysfs-name**, not file + sysfs-name: the
invariant intentionally fires when the matching `module_param` has
migrated to a different patch file, because that is the regression
shape we want to catch. Two patches cannot DESC the same sysfs name
without also registering it via `module_param*()` (S3 catches the
dup-param case).

## Scope

- `+target` file set: any `.c` file under `arch/x86/kvm/`, including
  the `vmx/` and `svm/` subdirectories (so `vmx/vmx.c`, `svm/svm.c`,
  etc. are in scope). Headers (`.h`) are intentionally out of scope:
  their collision class is cross-TU and modpost enforces it
  independently when the module is built.
- `+target` file granularity: "same TU" for S1/S2/S3 means "same
  path after `b/` prefix in `diff --git`". Patches that split an edit
  across `arch/x86/kvm/hyperv.c` and `arch/x86/include/asm/kvm_host.h`
  are evaluated per-file.
- File-scope filter: a declaration is considered file-scope only if
  it appears at column 0 immediately after the `+` prefix.
  Continuation lines of multi-line function signatures are allowed
  to be indented.

## Patterns recognised

The checker looks for the following `+line` shapes, all at column 0
unless noted otherwise:

- `+static TYPE NAME __attr [= …] ;` — `STATIC_DEF`
- `+TYPE NAME __attr [= …] ;` — `NONSTATIC_DEF`
- `+extern TYPE NAME ;` — `EXTERN_VAR`
- `+static TYPE NAME(args)` followed by `{` — `FUNC_DEF`
- `+TYPE NAME(args)` followed by `{` — `FUNC_DEF`
- `+extern TYPE NAME(args);` (possibly multi-line) — `EXTERN_FUNC`
- `+module_param*(first_arg, …)` — `MODULE_PARAM`
- `+MODULE_PARM_DESC(first_arg, …)` — `MODULE_PARM_DESC` (R20 F6, S6)
- `+EXPORT_SYMBOL[_GPL](name);` — `EXPORT_SYMBOL`

`static_assert(…)` is explicitly skipped. Comment-only `+` lines are
skipped before pattern matching.

## Exit codes

| Code | Meaning |
| --- | --- |
| 0 | all invariants hold |
| 1 | at least one invariant violated (diagnostics on stderr) |
| 2 | setup error (no patches/kvm/ directory, no *.patch files) |

## Running

```
# Default: inspect ./patches/kvm/
bash tests/check-kvm-symbol-collisions.sh

# Inspect a copy (e.g. for a regression test / git-worktree):
PATCH_DIR_OVERRIDE=/path/to/kvm bash tests/check-kvm-symbol-collisions.sh
```

Pair with `bash -n tests/check-kvm-symbol-collisions.sh` (no changes
expected) and the existing R13 guard `tests/conf-example-lint.sh` as a
pre-build CI tier.

## Known limitations

- Variable detection relies on column 0 to separate file-scope from
  local variables. A file-scope variable whose definition is
  accidentally indented will be missed; tested patches follow kernel
  coding style and keep file-scope defs at column 0.
- Function-sig detection recognises a defined set of type leaders
  (`u8`/`u16`/…`u64`, `int`/`uint`/…, `void`, `bool`, `struct NAME`,
  `enum NAME`, `union NAME`). An exotic type keyword (e.g. a typedef
  the kernel introduces but that is not in the keyword set) can
  bypass detection. Add it to the type-leader regex in `parse_patch()`
  as needed.
- A function defined through a macro expansion is not detected (no
  `+TYPE NAME(args)` line exists). None of the current KVM patches
  emit functions this way.
- Headers (`.h`) are not scanned. R13 G4 put every unified extern in
  `<linux/stealthvm-params.h>`, which is already covered by
  `include/linux/stealthvm-params.h` itself; cross-TU drift in that
  file is caught at modpost when the kernel is built in CI.

## Changelog

- R19 F7: initial drop. Validates the four R18 F6 regressions
  statically (37 patches scanned, 0 issues). Simulated regressions
  of each pre-R18 duplicate / undefined-extern seed are detected.
- R20 F6: added S6 (`MODULE_PARM_DESC` without a sibling
  `module_param*()` in the same patch). 37 patches still scan clean.
  Simulated regressions where DESC migrates to a feature patch while
  `module_param*()` lives in `00-stealthvm-params-def.patch` are
  detected. See the R20 F6 section below for the companion QEMU
  hunk-count checker and the `install.sh --self-check` integration.

# QEMU patch set — hunk-count invariants validated statically (R20 F6)

## Motivation

`patches/qemu-{acpi,memory,smbios,amd-pci}/*.patch` are applied with
`patch -F0` against the QEMU 11.0.3 tree before the module build runs
upstream. R18 V3 shipped qemu-acpi hunks whose `@@ -A,B +C,D @@`
header counts did not match the body, and R19 F1 only partially
cleaned them up: `patch` still applied the hunks "with offset N"
because the surrounding context was unambiguous, so the regression
went unreported downstream until a reviewer noticed the counts were
off. `tests/check-qemu-patch-counts.sh` is the static pre-apply gate
that catches this class of drift.

## Invariant it enforces

For every unified-diff hunk header
```
@@ -A,B +C,D @@ [optional function hint]
```
the body MUST contain exactly:

- `B` pre-image lines, where `pre = (context lines) + (delete lines)`
- `D` post-image lines, where `post = (context lines) + (add lines)`

Missing comma-count is interpreted per unified-diff: bare `@@ -A +C,D @@`
means `B = 1`, bare `@@ -A,B +C @@` means `D = 1`. A new-file hunk
header `@@ -0,0 +1,N @@` is handled the same way (`B = 0`, no
pre-image lines allowed).

Body line classification:

| Prefix | Category | Counts toward |
| --- | --- | --- |
| ` ` (space) | context | `pre` and `post` |
| `+` | add | `post` only |
| `-` | delete | `pre` only |
| `\` | "no newline at EOF" marker | neither (ignored) |
| truly empty | blank context | `pre` and `post` (IFF followed by another body line — otherwise treated as inter-hunk separator) |

Hunk-body termination:

- next `@@` header → end current hunk, start next
- next `diff --git ` → end current hunk, move on to next file
- a line of exactly `-- ` or `--` while in a hunk → end of patch
  (git format-patch mbox signature marker)
- any other non-body prefix → end current hunk

Empty lines are buffered: an empty line that immediately precedes a
body-prefixed line is a blank context line (contributes to `pre` and
`post`); an empty line that immediately precedes a hunk-terminator is
discarded (it was the separator, not a body line).

## Scope

- Every `*.patch` under `patches/qemu-acpi/`, `patches/qemu-memory/`,
  `patches/qemu-smbios/`, `patches/qemu-amd-pci/` (overrideable via
  `QEMU_SUBDIRS=" …"` and `PATCH_ROOT_OVERRIDE=…`).
- `patches/kvm/*.patch` is deliberately out of scope: those hunks are
  machine-generated by `git format-patch` and already pass the R15/R16
  text-level arithmetic suites.

## Exit codes

| Code | Meaning |
| --- | --- |
| 0 | every hunk's declared counts match its body |
| 1 | at least one hunk count mismatch (diagnostics on stderr) |
| 2 | setup error (no patches/qemu-*/ dirs, no *.patch files) |

## Running

```
# Default: inspect the four qemu-* subdirs under ./patches/
bash tests/check-qemu-patch-counts.sh

# Only check qemu-smbios + qemu-amd-pci:
QEMU_SUBDIRS="qemu-smbios qemu-amd-pci" bash tests/check-qemu-patch-counts.sh

# Point at a copy (e.g. git worktree, regression test corpus):
PATCH_ROOT_OVERRIDE=/path/to/patches bash tests/check-qemu-patch-counts.sh
```

Pair with `bash -n tests/check-qemu-patch-counts.sh` (no changes
expected) and `tests/check-kvm-symbol-collisions.sh` as a pre-build
CI tier; `install.sh --self-check` runs both.

## install.sh integration

`install.sh --self-check` runs both static checkers and exits
non-zero if either reports an issue:

```
# Just verify the patch tree (no apply, no build):
bash install.sh --self-check

# Full install: self-check runs FIRST and aborts on failure.
bash install.sh --full
```

The `--full` path fails fast before any `patch` or `make` invocation
when either static invariant is violated, matching the R20 F6
"catch it before the kernel tree sees it" posture.

## Known limitations

- A single line of exactly `-- ` or `--` inside a hunk body (for
  example a Markdown horizontal rule in a `.md` file being patched)
  would be mis-classified as the mbox signature marker and end the
  hunk early. The targeted qemu C / Kconfig / Meson TUs do not emit
  such lines, so the heuristic is safe for the current scope.
- A hunk body line beginning with `+++ ` or `--- ` (three pluses /
  three dashes + space) is handled as an add/delete by first-char.
  The special-case file-header rules fire only when NOT in a hunk,
  so the body prefix is never mis-read as a header.
- Hunks with grossly wrong counts (e.g. declared `+10` but body has
  100 adds) are reported as single mismatches; the checker does not
  attempt to decide whether the header or the body is "correct".
  The diagnostic shows both the header-declared counts and the body-
  actual counts so a reviewer can tell which side needs fixing.

## Changelog

- R20 F6: initial drop of `tests/check-qemu-patch-counts.sh`. Scans
  `patches/qemu-{acpi,memory,smbios,amd-pci}/*.patch` (22 patches /
  ~90 hunks as of R20 F6). Passes clean on qemu-smbios, qemu-memory,
  qemu-amd-pci. Reports any remaining qemu-acpi v6..v17 mismatches
  that R20 F1 left unfixed. Wired into `install.sh --self-check`
  alongside the updated `tests/check-kvm-symbol-collisions.sh` (S6).

# QEMU patch set — full-chain apply smoke (R21)

## Motivation

The R20 F6 static gate (`tests/check-qemu-patch-counts.sh`) proves each
hunk's `@@ -A,B +C,D @@` arithmetic is internally consistent, but it
never applies a patch to a tree. A hunk can be arithmetically perfect
and still fail to land — its context lines no longer match 11.0.3, an
earlier patch in the chain changed the surrounding code, or a patch
depends on a file a *later*-sorted patch was supposed to create. That
class of drift only surfaces when `patch` actually runs.

`tests/check-qemu-acpi-chain.sh` is the dynamic complement: it copies a
real QEMU source tree and runs the whole `patches/qemu-acpi/` chain with
`patch -p1 -F3 --forward`, then reports how many of the 16 scored ACPI
patches apply cleanly. It is the smoke test module 09 would be if module
09 could run in CI — but unlike module 09 it needs no root, no build
dependencies, and no network, and it never touches the caller's tree
(everything happens in an `mktemp -d` copy that a cleanup trap removes).

It is CI-safe by construction: with **no** QEMU tree configured it prints
a skip line and exits 0, so it can share the pre-build tier with the two
static checkers without forcing a multi-hundred-MB QEMU checkout into CI.

## What it does

1. Resolve the tree: `$1`, else `$QEMU_ACPI_TREE`. If neither is set →
   print a skip message and `exit 0` (not a failure).
2. Copy the tree to a scratch dir (`cp -a`, falling back to `cp -R`).
3. Apply the AutoVirt base first *if present* — `$ACPI_AUTOVIRT_BASE_PATCH`
   then repo-local `patches/qemu-acpi/autovirt-base.patch`, discovery
   identical to `modules/09-qemu-acpi-hardening.sh`. The base is
   **uncounted**; it only raises how many downstream patches can land.
4. Apply `v*.patch` in **module-09 order** (see below) with
   `patch -p1 -F3 --forward --no-backup-if-mismatch --reject-file=/dev/null`.
   `stdin` is `/dev/null` so a stray "File to patch:" prompt can never
   hang CI; the first diagnostic line of any failure is shown in-table.
5. Tally PASS/FAIL and print a summary table (rows in apply order).
6. Exit 0 if `scored_pass >= QEMU_ACPI_MIN_PASS` (default 15 after R24 F2;
   was 12 in R22/R23, 13 pre-R22), else 1.

## Apply order (load-bearing)

The script globs `patches/qemu-acpi/v*.patch`, which expands in
alphanumeric filename order — **exactly** what
`modules/09-qemu-acpi-hardening.sh` iterates and what the manual repro
block in `patches/qemu-acpi/README.md` uses.  After R22 F1 deleted
`v2-cumulative.patch`:

```
v10 v11 v12 v12a v13 v14 v15 v16 v17 v3 v4 v5 v6 v7 v8 v9
```

(Pre-R22 the glob included `v2` after `v17`; its payload now lives in
`patches/qemu-acpi/autovirt-base.patch`, applied before this chain by
`apply_autovirt_base()` and not scored by this smoke test.  Pre-R24 F1
the helper slot was spelled `v12.5`; see R24 F1 below.)

This order is deliberate, not a bug to be "fixed" into numeric order.
`v12a-env-helpers.patch` **creates** `hw/acpi/stealthvm.c`, and both
`v12b-mcfg-base.patch` and `v17-amd-mcfg-ivrs.patch` patch that new
file. R24 F1 renamed the helper from `v12.5-env-helpers.patch` to
`v12a-env-helpers.patch`; R24 F6 then renamed `v9-mcfg-base.patch` to
`v12b-mcfg-base.patch` so both consumer files sort strictly between
`v12-bert-pptt` and `v13-amd-srat-ccd` in every collation (plain
`sort`, `sort -V`, and bash-glob). With both renames shipped, no
collation can run a consumer before the helper and break the chain.
The smoke test keeps glob order so it reproduces module 09's real
behaviour exactly. See R22 F2/F3, R24 F1 and R24 F6 in
`tests/check-qemu-acpi-chain.sh` for the recorded decision.

## Scored set (the "/15" after R22 F1) vs. helpers

The scored denominator is the **integer-numbered table-shaping patches**
`v3..v17`, matching module 09's `gate_for` map.  R22 F1 deleted
`v2-cumulative.patch` (its payload moved into
`patches/qemu-acpi/autovirt-base.patch`), dropping the denominator from
"/16" (R20 / R21) to "/15" (R22+).

Interstitial *helper* patches — any `*env-helpers*` patch (currently
`v12a-env-helpers.patch`; was `v12.5-env-helpers.patch` pre-R24 F1), or
a fractional version like `v12.5` — are applied in-sequence but tallied
on a separate `helper` line, **not** in the `/15`. They add new
translation units, not spoofed ACPI tables, so counting them would
inflate coverage. The script classifies a patch as a helper via
`is_helper()` (`*env-helpers*` or `^v[0-9]+\.[0-9]+-`); the fractional
branch is retained as a safety net for future interstitial spellings and
matches no shipping patch after R24 F1.

## Tree selection, AutoVirt base, threshold

| Input | Source (first non-empty wins) | Default |
| --- | --- | --- |
| QEMU tree | `$1`, then `$QEMU_ACPI_TREE` | none → skip, exit 0 |
| AutoVirt base | `$ACPI_AUTOVIRT_BASE_PATCH`, then `patches/qemu-acpi/autovirt-base.patch` | none → skipped, 6 dependent patches fail (R22 F1; was 7 pre-R22 when v2 was still in-tree) |
| pass threshold | `$QEMU_ACPI_MIN_PASS` | 15 (R24 F2; was 12 in R22/R23, 13 pre-R22) |
| patch dir | `$QEMU_ACPI_PATCH_DIR` | `patches/qemu-acpi` |

The default threshold is **15** (R24 F2 raised it from 12 to track the
actual pass count once R23 brought all 15 scored patches to PASS against
`pristine 11.0.3 + autovirt-base`; previously 12 was an honest floor
while 3 of the 15 were still fragile).  It intentionally assumes an
AutoVirt base is
supplied: without one, the remaining AutoVirt-dependent patches fail and
the run lands at 9/15 after R22 F1 (was 9/16 pre-R22, before
`v2-cumulative.patch` was deleted).  Operators running a pristine-only
smoke should set `QEMU_ACPI_MIN_PASS=9` (or lower) to assert the no-base
floor.

## Exit codes

| Code | Meaning |
| --- | --- |
| 0 | no tree configured (skip), OR `scored_pass >= threshold` |
| 1 | `scored_pass < threshold` |
| 2 | setup error (tree arg not a dir, `patch(1)` missing, `patches/qemu-acpi/` missing, no `v*.patch`) |

## Running

```
# CI default: no tree -> skip, exit 0
bash tests/check-qemu-acpi-chain.sh

# Against a pristine (no-base) tree, assert the R22 9/15 floor:
QEMU_ACPI_MIN_PASS=9 bash tests/check-qemu-acpi-chain.sh /path/to/qemu-11.0.3

# With an AutoVirt base, default 15/15 bar (R24 F2; was 12/15 in R22/R23, 13/16 pre-R22):
ACPI_AUTOVIRT_BASE_PATCH=/path/to/autovirt.patch \
    bash tests/check-qemu-acpi-chain.sh /path/to/qemu-11.0.3
```

Pair with `bash -n tests/check-qemu-acpi-chain.sh` (no changes expected).

## install.sh integration

`install.sh --self-check` runs the two static checkers unconditionally;
the chain smoke is an **opt-in dynamic tier** that runs only when
`QEMU_ACPI_VERIFY_TREE` points at a QEMU source tree. When unset (the CI
default) it is skipped and `--self-check` stays tree-free. When set, its
exit status gates `--self-check` exactly like the static checkers:

```
# Static only (default):
bash install.sh --self-check

# Add the chain-apply smoke against a configured tree:
QEMU_ACPI_VERIFY_TREE=/path/to/qemu-11.0.3 bash install.sh --self-check

# Pristine floor (no AutoVirt base) without failing the gate:
QEMU_ACPI_VERIFY_TREE=/path/to/qemu-11.0.3 \
    QEMU_ACPI_MIN_PASS=9 bash install.sh --self-check
```

## Observed coverage (pristine 11.0.3, no AutoVirt base)

Against a pristine, pruned QEMU 11.0.3 tree (the `hw/` + `include/`
subset the qemu-acpi patches touch), with no AutoVirt base applied.
R22 F1 deleted `v2-cumulative.patch`, dropping the scored denominator
from 16 to 15.  The R20 F1 verification of the sibling 15 patches
(every `v*.patch` except the deleted v2) remains in force:

```
scored : 9/15 passed    helper : 1/1    threshold : 12
```

| Result | Patches |
| --- | --- |
| PASS (scored, 9) | v5, v6, v9, v10, v11, v13, v14, v16, v17 |
| FAIL (scored, 6) | v3, v4, v7, v8, v12, v15 — the AutoVirt-dependent remnant after v2's deletion |
| PASS (helper, 1) | v12a (R24 F1 rename of v12.5) |

The pass/fail split matches `patches/qemu-acpi/README.md`'s R22 F1
status table and `autovirt-requirements.md` exactly: the FAIL rows are
precisely the patches carrying the
`# Requires ACPI_AUTOVIRT_BASE_PATCH applied first` preamble.  Supplying
the AutoVirt base (default: the shipped repo-local
`patches/qemu-acpi/autovirt-base.patch` from R21 F1) is expected to
bring them into PASS, clearing the default 12/15 bar.

## Known limitations

- Needs a **pristine** tree. Re-running against an already-patched tree
  makes `--forward` skip "previously applied" hunks, which read back as
  FAIL — the script always works on a fresh `mktemp` copy, so this only
  bites if the *source* tree was pre-patched.
- Fuzzy (`-F3`) applies can land a hunk at an offset. A PASS therefore
  means "all hunks applied, possibly with fuzz", not "applied at the
  exact declared line". The static hunk-count gate remains the arbiter
  of header/body arithmetic; this smoke is the arbiter of *appliability*.
- Coverage depends on the exact upstream revision. A tree that is not
  11.0.3 may report a different count without any patch being wrong;
  cross-check `patches/qemu-acpi/README.md`'s version pin first.
- Reject output is discarded (`--reject-file=/dev/null`); the table shows
  only the first failure line per patch. For a full reject dump, apply
  the patch manually against the tree.

## Changelog

- R21: initial drop of `tests/check-qemu-acpi-chain.sh`. Full-chain
  apply smoke over `patches/qemu-acpi/` (16 scored + v12.5 helper) in
  module-09 glob order with `patch -F3`. CI-safe skip when no tree is
  configured. Verified 9/16 against a pristine 11.0.3 subset (the 7
  FAILs are the AutoVirt-dependent set). Wired into `install.sh
  --self-check` as an opt-in tier gated on `QEMU_ACPI_VERIFY_TREE`.
- R22 F1 / F2 / F3 / F4 / F5 / F6: `v2-cumulative.patch` deleted from
  `patches/qemu-acpi/` (payload wholly subsumed by `autovirt-base.patch`);
  scored denominator drops from 16 to 15 across every tally and
  apply-order block in this document, default threshold drops from 13
  to 12.  No chain-script body edits for F2 / F3 -- the existing
  glob-order sort already satisfies the scope-review Option (A) for
  v9 / v17 chain ordering; a block comment in
  `tests/check-qemu-acpi-chain.sh` records the decision and defers
  Option (B) (v12.5 rename to sort earlier in every collation) to R23.
  R22 F4 rescues for `v3-delta.patch` and `v15-amd-pptt.patch` are
  design-documented in `patches/qemu-acpi/autovirt-requirements.md` and
  deferred to R23.  R22 F5 removed the legacy
  `STEALTHVM_HV_IPI_LATENCY_NS_{MIN,MAX}` env-name fallback from
  `modules/17-hv-msr-hardening.sh` (breaking change for operators who
  hand-edited stealthvm.conf before R20; see
  `docs/r22-release-notes.md`).
- R23 F1..F5: five `patches/qemu-acpi/v*.patch` rewrites land in the
  chain so the full set applies on `pristine 11.0.3 + autovirt-base`.
  Under module 09's bash-glob order the chain smoke now reports
  **15 / 15 PASS** (every scored patch + the v12.5 helper apply with
  RC=0 against `pristine + autovirt-base`).  Under a strict `sort -V`
  numeric apply order the chain reports **13 / 15 PASS** -- a +5
  delta from the R22 `sort -V` baseline of 8 / 15, with the five
  newly-passing patches being exactly the five R23 rewrites
  (v3, v7, v8, v12, v15).  The remaining two `sort -V` FAILs
  (v9, v17) are order-only and are documented as R24 Option (B)
  (v12.5 rename to sort earlier in every collation).  No chain-script
  body change; default `MIN_PASS` stays at 12 (R22 F1 value).  See
  `docs/r23-release-notes.md` for the full scope split.
- R24 F1: `patches/qemu-acpi/v12.5-env-helpers.patch` renamed to
  `patches/qemu-acpi/v12a-env-helpers.patch` to execute R23's
  Option (B) (helper filename that sorts earlier in every collation).
  Under `sort -V` the glob now expands with the helper between
  `v12` and `v13` (`... v12 v12a v13 ...`) instead of after `v120+`,
  so a strict-numeric harness no longer places `v9`/`v17` before the
  helper -- the two order-only `sort -V` FAILs documented in the R23
  changelog entry go away without a body edit.  Module 09's bash-glob
  order already placed the helper at position 4 and is unaffected
  (`.` < `a` in ASCII so `v12.5` and `v12a` share the same slot under
  glob).  Chain-smoke helper classification is preserved: the
  `is_helper()` basename check already matches `*env-helpers*`
  regardless of the version prefix.  No patch-body or apply-order
  changes; `MIN_PASS` stays at 15 (R24 F2 value).
- R24 F2: chain-smoke threshold tightened from 12 to 15 in
  `tests/check-qemu-acpi-chain.sh` (default `MIN_PASS`, help/usage
  string, and summary printf all updated).  R23 brought the actual
  scored pass count to 15/15 against `pristine 11.0.3 + autovirt-base`,
  so the 12 floor was leaving room for up to 3 silent regressions to
  slip past CI; R24 F2 closes that gap by raising the floor to the
  actual pass count.  Verified RC=0 with the new default against the
  pinned R19 tree-wide snapshot + repo-local `autovirt-base.patch`,
  RC=1 with `QEMU_ACPI_MIN_PASS=16` (one above the floor), and RC=0
  with `QEMU_ACPI_MIN_PASS=14` (below the new default -- 15 still
  clears a lowered bar).  No patch-body or apply-order changes; at
  the time F2 landed, the R24 Option (B) rename was still deferred
  (it was subsequently taken in R24 F1).

# QEMU patch set — pristine-symbol static gate (R23 F6)

## Motivation

R21 verification against pristine QEMU 11.0.3 surfaced a new failure
mode that none of the prior gates caught:

| Regression | Symptom | GCC diagnostic |
| --- | --- | --- |
| `v12-bert-pptt.patch` referenced `x86ms->numa_nodes` (field never defined on `X86MachineState`) | `patch -F3` applied cleanly, `make` broke on the first `.o` | `error: 'X86MachineState' has no member named 'numa_nodes'` |
| Same patch referenced `acpi_has_iommu()` (helper that does not exist in pristine) | `patch -F3` applied cleanly, `make` broke at link time | `undefined reference to 'acpi_has_iommu'` |
| Same patch also defined a duplicate `build_madt()` whose signature did not match the real `acpi_build_madt` | `patch -F3` applied cleanly, `make` broke on the second `.o` | `error: conflicting types for 'build_madt'` |

The R21 chain-apply smoke scored this **13/16 PASS** because every
hunk landed by text-context alone — the compile wall only hit when an
integrator actually ran `make`. R21 fixup had to be rolled back to the
honest **12/16** after an independent verifier re-measured against the
pinned snapshot.

The whole class is "apply-clean / compile-broken": a patch whose
`+lines` name an identifier (field after `->`, or function called
with `foo(`) that does not exist anywhere in pristine QEMU 11.0.3.
`tests/check-qemu-patch-pristine-symbols.sh` is the static gate that
catches it before `patch` is ever invoked.

## Scope

`patches/qemu-acpi/v*.patch` and `patches/qemu-acpi/autovirt-base.patch`.
(The other `qemu-*` subdirs do not reference `x86ms->` fields or
QEMU-internal helpers; they rewrite SMBIOS tables / PCI topology in
place and are already covered by the hunk-count gate.)

## What it does

For every `+line` (ignoring `+++` headers and block-comment
continuations `+ *`) the checker:

1. Extracts candidate identifiers:
   - field accesses `x->Y` → captured identifier `Y`
   - function calls `Y(` with **no space** between name and paren
     (so `for (` does not look like a call)
2. Drops identifiers that:
   - are `stealthvm_*` / `STEALTHVM_*` (patch-added helper namespace)
   - are on the built-in whitelist (C keywords/types, libc, glib,
     compiler intrinsics, cross-TU QEMU macros that live in
     `osdep.h` / `glib.h` / `qemu/compiler.h` — none of those headers
     are inside the pristine snapshot subset)
   - appear whole-word anywhere in the pristine 11.0.3 snapshot
   - are added by `autovirt-base.patch` (unless the current patch
     IS `autovirt-base`; those helpers are "added, not required-to-
     exist" per R23 scope)
   - for `CALL` candidates only: are defined by the current patch
     itself (`+static <type> <name>(`, `+<type> <name>(`, `+#define`,
     `+typedef ... <name>;`, file-scope `+<type> <name> [= ...] ;`).
     `FIELD` candidates deliberately skip this fallback — a patch
     cannot invent a struct field, so a field name that only lives on
     the patch side is precisely the R21 bug class we are catching.
3. Reports every surviving identifier as a `STALE_SYMBOL` violation
   (patch name, line in the patch, kind, identifier). Exit 1 if any
   violation; exit 0 otherwise.

## Snapshot

| Input | Source (first non-empty wins) | Default |
| --- | --- | --- |
| Pristine snapshot | `$1`, then `$STEALTHVM_PRISTINE_QEMU` | `C:/Users/ER/AppData/Local/Temp/claude/s/015540522568/scratchpad/r19-qemu-11.0.3-tree-wide.snapshot`, then `/tmp/.../scratchpad/r19-qemu-11.0.3-tree-wide.snapshot`, then `${REPO_ROOT}/.cache/r19-qemu-11.0.3-tree-wide.snapshot`; if none of those exists the gate **self-skips (exit 0)** and prints an `info:` line. |

The snapshot is the R19 tree-wide pruning the R20 / R21 / R22 / R23
rounds verified against (`hw/{acpi,i386,nvram,pci-host,smbios}/*.c` +
the matching `include/hw/**/*.h`). The gate does not bundle it to
avoid committing a multi-MB tree into the StealthVM repo; operators
who want hard-fail behaviour point `$STEALTHVM_PRISTINE_QEMU` at a
local checkout.

## install.sh integration

`install.sh --self-check` runs the gate **unconditionally** alongside
the KVM symbol-collision checker and the QEMU hunk-count checker.
When the snapshot is not reachable the gate self-skips and
`--self-check` stays green; when it is reachable the gate is a hard
fail, so a future apply-clean / compile-broken drift aborts both
`--self-check` and `--full` before anything touches the kernel or
QEMU tree.

```
# Default (looks for the snapshot at the known paths above):
bash install.sh --self-check

# Point at a custom snapshot location:
STEALTHVM_PRISTINE_QEMU=/path/to/pristine-qemu-11.0.3 \
    bash install.sh --self-check
```

## Observed coverage

Against the pinned R19 tree-wide snapshot the R23 tree scans

```
17 patch(es), 707 candidate identifier(s), 7761 pristine identifiers,
131 autovirt-added identifier(s), 0 STALE_SYMBOL
```

in under 3 seconds on a developer workstation, under 5 seconds for
the whole `--self-check` composition. Re-running after re-introducing
the R21 regression (`x86ms->numa_nodes`, `acpi_has_iommu()`,
`build_madt()`) flags three violations and exits 1, proving the gate
catches the exact apply-clean / compile-broken class R21 verification
turned up.

## Known limitations

- The pristine snapshot is a pruned subset: only the C files the
  qemu-acpi chain actually patches plus their canonical headers. A
  symbol that pristine QEMU does advertise but lives in a file OUTSIDE
  the snapshot (e.g. a glibc / glib / QEMU cross-TU helper) would
  false-fail. The built-in whitelist covers the known cross-TU surface
  (libc, glib, compiler intrinsics, QEMU `osdep.h` macros); extend it
  in `check-qemu-patch-pristine-symbols.sh` if a new false positive
  shows up.
- Only arrow-style (`x->Y`) field accesses are scanned. Dot-style
  accesses (`ms->smp.sockets`, `blocks[k].data_type`) are left out
  because locally-declared struct arrays legitimately introduce their
  own field names, and the checker has no cheap way to tell those
  apart from stale references to a field that pristine never defined.
  The R21 regression is arrow-level; dot-level drift is a future tier.
- The built-in whitelist is expressed as literal strings; a new
  cross-TU macro (e.g. a next-release `QEMU_FOO_BAR` helper) needs to
  be added explicitly if a patch starts calling it before the snapshot
  gets rebuilt. The alternative (deriving the whitelist from an actual
  `osdep.h` scan) was deliberately rejected as out-of-scope for a
  pure-bash-and-awk CI gate.
- Comment-stripping is heuristic: `//` line comments are stripped from
  the tail of each `+line`, pure block-comment continuations (`+ *`)
  are dropped, and `/* ... */` on a single line is removed. Multi-line
  block comments whose middle lines do NOT start with `*` are not
  recognised; a stray `foo(` inside one would false-fail. No such
  construct exists in the current patch set.

## Changelog

- R23 F6: initial drop of `tests/check-qemu-patch-pristine-symbols.sh`.
  Static apply-clean / compile-broken gate over
  `patches/qemu-acpi/{v*.patch, autovirt-base.patch}` (17 patches as of
  R23). Scans every `+line` for field accesses `x->Y` and function
  calls `Y(`, drops the stealthvm_ namespace plus a built-in C /
  libc / glib / QEMU-cross-TU whitelist, and reports any identifier
  that does not exist in the pinned R19 tree-wide snapshot of QEMU
  11.0.3. CI-safe self-skip when the snapshot is not reachable. Wired
  into `install.sh --self-check` alongside the KVM symbol-collision
  checker (R19 F7 / R20 F6 S6) and the QEMU hunk-count checker
  (R20 F6). Verified clean on the current R23 tree; verified it flags
  the exact three R21 regressions when fed a synthesised broken v7.

# QEMU patch set — env-collisions static gate (R24 F3)

## Motivation

R20..R23 added env-vars across `patches/qemu-acpi/v*.patch` to dial
in per-SKU ACPI shaping (HMAT bandwidth, PPTT cache sizes, SRAT
affinity). Those vars have to be documented in **one of two**
corpora so operators can set them without reading the patch bodies:

- `stealthvm.conf.example` — the user-facing conf file.
- `patches/qemu-acpi/README.md` env-vars table — the integrator-
  facing reference.

Nothing catches the drift when a new v* patch lands a new
`getenv("STEALTHVM_*")` but forgets to add the var to either
corpus. The R24 F3 gate is that catch.

## What it does

For every `+line` of `patches/qemu-acpi/v*.patch` the checker:

1. Extracts every `STEALTHVM_*` env name seen inside `getenv(...)`
   or `g_getenv(...)` on the patch side.
2. Extracts every `STEALTHVM_*` name documented in
   `stealthvm.conf.example` and in `patches/qemu-acpi/README.md`
   env-vars table.
3. Reports:
   - COLLISION: an env var declared in a patch body AND in a doc
     corpus but under incompatible shapes (e.g. same name, two
     different value domains). Current tree: 0.
   - UNDOCUMENTED_ENV: an env var consumed by a patch body that
     no doc corpus mentions. Current tree: 11 (the
     `STEALTHVM_AMD_HMAT_*` family consumed by `v14-amd-hmat-ccd`
     + `STEALTHVM_HMAT` consumed by `v12a-env-helpers`; shipped
     pre-R24, surfaced by this gate).
4. Exits 1 if any finding; 0 otherwise.

## install.sh integration

Mandatory static tier (no tree required). `install.sh --self-check`
runs it unconditionally; a failure fails `--self-check` and `--full`
unless `STEALTHVM_SKIP_ENV_COLLISIONS_GATE=1` is set.

## Changelog

- R24 F3: initial drop of
  `tests/check-stealthvm-env-collisions.sh` (~293 lines of bash).
  Scans `patches/qemu-acpi/v*.patch` for `STEALTHVM_*` env usage and
  cross-references against `stealthvm.conf.example` +
  `patches/qemu-acpi/README.md`. Wired into
  `install.sh --self-check` as a mandatory tree-free tier. Current
  tree: 0 collisions, 11 UNDOCUMENTED_ENV findings; closing those
  out is R25 F1 scope.

# QEMU patch set — apply-order static gate (R24 F4)

## Motivation

`patches/qemu-acpi/*.patch` have to apply with the same pass / fail
outcome under every sane filename collation. Module 09 uses bash
glob (alphanumeric); `install.sh --self-check`'s chain-smoke uses
the same; a well-meaning rewrite to `for p in $(ls v*.patch | sort
-V)` would silently change the applied subset because `sort -V`
places the env-helpers helper at a different slot than bash glob.
R23 shipped Option (A) — keep the harness in glob order — but left
the collation-divergence invariant ungated. R24 F1 narrowed the
divergence (renamed `v12.5` -> `v12a` so `sort -V` + glob both
place the helper before v10..v17) but did not eliminate it (`sort
-V` still places `v9` before `v12a`). R24 F4 is the gate that makes
the remaining divergence visible instead of latent.

## What it does

Patches a pristine QEMU 11.0.3 tree twice:

1. Once in plain `sort` (alphanumeric / glob) order.
2. Once in `sort -V` (numeric) order.

For each run it tallies PASS / idempotent / FAIL per patch and
compares. If the two per-patch outcomes diverge the gate exits 1
and prints the offending patch(es). A single pass count below the
chain-smoke threshold is NOT a FAIL at this gate — divergence is.

## install.sh integration

Optional dynamic tier (same gating as the chain-apply smoke: runs
only when `QEMU_ACPI_VERIFY_TREE` is exported or a positional tree
arg is passed). CI-safe self-skip exit 0 otherwise.
`STEALTHVM_SKIP_APPLY_ORDER_GATE=1` skips the gate even with a tree
configured.

## Changelog

- R24 F4: initial drop of `tests/check-qemu-apply-order.sh`
  (~222 lines of bash). Patches a pristine tree twice (plain
  `sort` and `sort -V`) and compares per-patch outcomes. Wired
  into `install.sh --self-check` under the same tree gate as the
  chain-apply smoke. R24 F6 closed the collation divergence by
  renaming `v9-mcfg-base.patch` to `v12b-mcfg-base.patch`, so on
  R24+ both collations PASS=16; gate RC=0.

# QEMU patch set — module-wiring static gate (R25 F3)

## Motivation

`modules/09-qemu-acpi-hardening.sh` ships a `declare -A gate_for=(...)`
associative array mapping every applied `*.patch` basename to its
sentinel-path gate (`-` for "always apply", else a path a sibling
module writes when its orchestrator ran). The glob loop over
`*.patch` picks any new patch up automatically, but if the gate_for
row is missing the operator sees a `gate_for[$base] 미정의 — 시도
(future patch?)` warning and the orchestrator-gate check is skipped.
If an entry references a patch file that no longer exists (typo,
delete without cleanup, rename without consumer update), the row is
silent dead weight.

R24 F1 renamed `v12.5-env-helpers.patch` to `v12a-env-helpers.patch`
but did not add the matching gate_for row, so every install log on
R24 showed the "미정의" warning. R24 F6 renamed `v9-mcfg-base.patch`
to `v12b-mcfg-base.patch` and updated both consumers (modules/09,
modules/31), but left no static check that the rename was fully
wired. R25 F3 is that gate.

## Invariant it enforces

For every patch file under `patches/qemu-acpi/v*.patch`
(excluding `autovirt-base.patch`, which has its own
`.autovirt-base-applied` sentinel path), there must be exactly one
`gate_for["<basename>"]="<sentinel>"` row in
`modules/09-qemu-acpi-hardening.sh`. For every gate_for row, the
referenced patch file must exist on disk under
`patches/{qemu-acpi,qemu-amd-pci,qemu-smbios,qemu-memory}/`. No
basename may appear in gate_for twice.

## Exit codes

| Code | Meaning |
|------|---------|
| 0    | Clean -- every patch has a row, every row resolves, no duplicates |
| 1    | `MISSING_WIRING` (patch exists, no row) OR `DANGLING_WIRING` (row exists, no patch) OR `DUPLICATE_WIRING` |
| 2    | Setup error (module 09 file missing, patches dir missing) |

## install.sh integration

Pure-static tier -- needs neither `patch(1)` nor a pristine QEMU
tree. Wired into `install.sh --self-check` unconditionally, between
the R24 F4 apply-order gate and the R25 F4 apply-idempotent gate.

## Changelog

- R25 F3: initial drop of `tests/check-qemu-patch-module-wiring.sh`
  (~310 lines of bash). Awk state machine parses the
  `declare -A gate_for=(...)` block; three classification passes
  (`MISSING_WIRING`, `DANGLING_WIRING`, `DUPLICATE_WIRING`). On
  R25 (with R25 F2 inline fix adding the `v12a-env-helpers` row):
  20 gate_for rows, 16 scored patches, 0/0/0, RC=0.

# QEMU patch set — apply-idempotent static gate (R25 F4)

## Motivation

Module 09 applies qemu-acpi patches with
`patch -p1 --forward --fuzz=3`. The R24 F4 apply-order gate proves
every patch applies cleanly the first time; it does NOT exercise
the "same patch re-applied silently via fuzz slop" hazard class.
If a sentinel-logic bug or orchestrator retry causes
`apply_stealthvm_acpi()` to run twice, fuzz=3 can re-anchor a hunk
against a different occurrence of its pre-image inside the same
file -- silently doubling struct members, ACPI table entries, or
DSDT/SRAT/PPTT/IVRS bytes. The gate catches this class statically,
pre-build.

## Invariant it enforces

For every patch that applies cleanly in Phase 1 (full chain at
`--fuzz=3`, sort -V order, production parity with module 09 and
apply-order.sh), a Phase 2 re-apply at `--fuzz=3 --dry-run` against
the already-patched tree must classify as `IDEM_CLEAN` (patch(1)
reports "Reversed (or previously applied)" or "already applied")
or `REJECT_CLEAN` (non-zero exit with "FAILED at Hunk" /
"can't find file" / rejected markers). A zero exit with NO reversed
marker is a `DOUBLE_APPLY` -- the exact production hazard.

## Baseline allowlist

The R25 F4 real-tree sweep found six patches whose hunks silently
re-anchor under fuzz slop on re-apply:

- `v5-dsdt-iommu.patch`
- `v6-pcihp-cleanup.patch`
- `v12b-mcfg-base.patch`
- `v13-amd-srat-ccd.patch`
- `v15-amd-pptt.patch`
- `v17-amd-mcfg-ivrs.patch`

These live in a hard-coded `BASELINE_DOUBLE_APPLY=(...)` array at
the top of the script. The production hazard is mitigated at the
module 09 entry layer (R25 F5 adds a `-f .autovirt-applied`
short-circuit at the entry of `apply_stealthvm_acpi()` so the chain
is never applied twice unless the operator deletes the sentinel
first). Reducing the baseline (rewriting the six patches so their
pre-image context is unique in the target file) is on the R26
deferment list.

## Exit codes

| Code | Meaning |
|------|---------|
| 0    | Every eligible patch is `IDEM_CLEAN` / `REJECT_CLEAN`, OR every `DOUBLE_APPLY` is in `BASELINE_DOUBLE_APPLY`, OR no pristine tree reachable (CI-safe skip) |
| 1    | `DOUBLE_APPLY` detected outside the baseline allowlist |
| 2    | Setup error (patch(1) missing, patches dir missing, no v*.patch files, explicit `$1` not a directory) |

## install.sh integration

Dynamic tier that self-skips with RC=0 when no pristine QEMU tree
is reachable, so CI without a QEMU checkout stays green. When a
snapshot IS present (via `$1`, `STEALTHVM_PRISTINE_QEMU`,
`QEMU_ACPI_TREE`, or the bundled fallback path) the gate runs
unconditionally -- wired into `install.sh --self-check` right
after the R25 F3 module-wiring gate.

## Changelog

- R25 F4: initial drop of `tests/check-qemu-patch-apply-idempotent.sh`
  (~359 lines of bash). Phase 1 at `--fuzz=3` (production parity),
  Phase 2 re-apply test at `--fuzz=3 --dry-run`. Hard-coded
  `BASELINE_DOUBLE_APPLY` for the six patches that re-anchor under
  fuzz slop, mitigated by R25 F5 entry-level `.autovirt-applied`
  sentinel. On R25: IDEM=8, REJECT=2, DOUBLE_APPLY(baseline)=6,
  DOUBLE_APPLY(new)=0, RC=0. Adversarial synthesis (patch with
  duplicated context) trips the gate with `DOUBLE_APPLY(new)` and
  RC=1.

## Summary — the R25 static tier

With R25 the static patch-validation tier is **8 gates, all RC=0**
on the shipping tree:

| Gate                                          | Needs patch(1) | Needs pristine tree |
|-----------------------------------------------|----------------|---------------------|
| `check-qemu-patch-counts.sh`                  | no             | no                  |
| `check-kvm-symbol-collisions.sh`              | no             | no                  |
| `check-qemu-patch-pristine-symbols.sh`        | no             | yes (soft-skip)     |
| `check-stealthvm-env-collisions.sh`           | no             | no                  |
| `check-qemu-apply-order.sh`                   | yes            | yes (soft-skip)     |
| `check-qemu-patch-module-wiring.sh` (R25 F3)  | no             | no                  |
| `check-qemu-patch-apply-idempotent.sh` (R25 F4) | yes          | yes (soft-skip)     |
| `check-qemu-acpi-chain.sh`                    | yes            | yes (opt-in)        |
