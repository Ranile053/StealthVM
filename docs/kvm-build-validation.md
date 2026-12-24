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
