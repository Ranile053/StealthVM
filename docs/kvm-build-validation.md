# KVM and QEMU patch validation

## What the results establish

The checks below measure patch text, selected identifiers and application
outcomes. None compiles or links the Linux 7.3.11 kernel modules or QEMU
11.0.3. ASL compilation, boot and guest behavior remain **UNVERIFIABLE**
in the Windows review environment.

The current inventory covers 44 KVM patches and 29 QEMU patches (22 ACPI,
two AMD PCI, two memory, three SMBIOS) with 127 QEMU hunks. Earlier audit
counts below are historical.

## Module 08 and host-MMIO

[Module 08](../modules/08-kvm-patch.sh) applies
[`host-mmio-read-emulation.patch`](../patches/kvm/host-mmio-read-emulation.patch)
last in the [KVM series](../patches/kvm/README.md#apply-order). The source
patch is required even when `CONFIG_KVM_VFIO_MMIO_EMU` takes its default `n`.
An explicit `HOST_MMIO_EMULATION=true` build uses `scripts/config`,
`make olddefconfig` and `make syncconfig`. It must find the setting enabled
in `.config`, `include/config/auto.conf` and `include/generated/autoconf.h`
before building. The external module build reads the generated files.
See the [host-MMIO guide](../patches/host-mmio/README.md#build-and-apply)
for review-only runs and reused trees.

Run these gates with `linux_tree` pointing to pristine Linux 7.3.11.

```sh
python3 -B tests/check-release-inventory.py
STEALTHVM_PRISTINE_LINUX="$linux_tree" bash tests/check-kvm-source-tree.sh
STEALTHVM_PRISTINE_LINUX="$linux_tree" bash tests/check-host-mmio-emulation.sh
```

The inventory compares every numbered entry with `priority`. The source-tree
gate uses scratch copies, tests the complete forward apply and unchanged
rerun, and checks the MMIO patch in reverse with zero fuzz. Its configuration
and host tests use stand-ins. The MMIO gate checks the standalone patch on
pristine files. Passing these gates or installer preflight supplies no
evidence that a kernel module was compiled, installed or loaded.


## How self-check reports coverage

`install.sh --self-check` schedules 20 gates unconditionally, including
pristine-symbols, apply-order, the KVM struct-anchor check and the
build-unverified gate. Only the ACPI chain smoke is optional. It runs
when `QEMU_ACPI_VERIFY_TREE` is nonempty. The installer passes that value
to the chain as its positional tree argument. Other checks resolve their
own prerequisites independently.

| Gate outcome | Effect on `--self-check` |
| --- | --- |
| All requested checks return 0 | 0, PASS |
| At least one 77 (missing prerequisite), no failures | 2, INCOMPLETE. A skipped check supplies no verification. |
| Required or requested script missing (internal 200), or a failing gate including a standalone exit 2 | 1, FAIL. This takes precedence over skips. |
| Chain not requested (internal 201) | Excluded from the tally |

The full-install preflight stops on 1. On 2 it warns and continues
with modules 01–03 and 05–07. It skips 04 and never invokes 08, 09, 16 or 19. The CLI `--self-check` returns the aggregate
status unchanged. A standalone chain skip with no tree returns 0, unlike
pristine-symbols, apply-order and the KVM struct-anchor check.
The QEMU symbol snapshot, QEMU source tree and Linux source tree are
independent prerequisites. The CPUID, VMCALL and MSR checks return 77
when their behavioral model or interpreter is unavailable. A prior
failure takes precedence. The alias `--consistency check` uses the same tally.

## Deployment gate and outstanding build evidence

`tests/check-build-unverified-artifacts.sh` is a separate refusal check.
It scans patch text for every run, regardless of which lanes are selected.
Since R23 default-kernel-on it uses a **per-lane** policy over three
independently selected lanes: `KVM_PATCH=true` (AR-34 kernel patch),
`QEMU_ACPI_BUILD=true` (AR-37 bundle) and `STEALTHVM_UUID_HELPER_DEPLOY=true`
(AR-35 cross-mm helper, opt-in). It also reads `STEALTHVM_KVM_BUILD`.

| Finding | What the gate checks | Review status |
| --- | --- | --- |
| AR-34 | A function definition or spinlock marker and an ioctl switch in the same UUID patch hunk | PR #30 repaired it (function/file-scope constructs moved out of `kvm_vm_ioctl()`); `detect_ar34` no longer fires on the shipped patch. Module 08 has 42 priority entries. Application, linkage and compilation require separate evidence. |
| AR-35 | The two userspace helpers (opt-in lane) | Cross-process ioctl behavior (`-EIO`) remains an UNRESOLVED, separate design issue, now **decoupled** from the KVM kernel-build lane: it never blocks the default install. Surfaced as a non-blocking note unless `STEALTHVM_UUID_HELPER_DEPLOY=true`, which then requires an isolated build+boot attestation record. The gate performs no runtime test. |
| AR-37 | Added includes using four known obsolete paths across `patches/qemu-*/*.patch` | PR #30 repaired all to the actual QEMU 11.0.3 headers. The gate reports no obsolete include paths in the shipped QEMU patches. `QEMU_ACPI_BUILD` ships `false`; when selected, AR-37 findings still block. Compile and Meson execution remain unverified. |

Selected static defects and unreadable inputs block preflight. With
`STEALTHVM_KVM_BUILD=1`, the KVM check allows preflight without a prior record.
This does not execute module 08. Review-only KVM, selected QEMU and the
opt-in helper require evidence for the corresponding target.

Set `STEALTHVM_BUILD_VERIFIED_RECORD` to a UTF-8 JSON file with `commit`
equal to the full Git HEAD and a `targets` object indexed by `kvm`, `qemu`
or `helper`. Each required record needs `result` equal to `pass`,
`completed_at` in ISO 8601 with a timezone between the commit time and now,
and `artifact_sha256` equal to the lowercase digest of the supplied file.
The helper additionally requires `boot` equal to `pass`. Supply the actual
artifact through `STEALTHVM_KVM_ARTIFACT`, `STEALTHVM_QEMU_ARTIFACT` or
`STEALTHVM_HELPER_ARTIFACT` as appropriate. Duplicate fields are rejected.
The check requires a Git root with unchanged tracked files. Untracked inputs
and the operator's statement are unauthenticated. Build, installation,
loaded binary, boot ID and guest results each need independent evidence.
`tests/build-unverified-artifacts-test.sh` exercises synthetic fixtures.

### Diagnosing a QEMU evidence refusal

The gate checks the record first and the artifact second. Both paths come
from the gate's environment. There is no default evidence location. Relative
paths resolve from the repository root. Standalone `--self-check` reads the
lane switches through the gate's simple config reader. It does not run the
full installer's config loader. The `(conf: ...)` label alone does not show
which values the child process received.

Read the first `qemu:` diagnostic before the final refusal. It identifies an
unset or empty variable, a path that cannot be resolved to a regular file,
an unreadable file, or a zero-byte file. A failure on the record leaves the
artifact, Git revision and JSON contents unchecked. Older versions were
silent at this first check. A refusal alone cannot establish a build failure.

The full installation runs preflight before its modules and never invokes
module 09. Module 09 writes a local installation manifest
(`.qemu-acpi-manifest`) in key/value format. It carries no operator approval
for a Git revision. The gate does not import it or check which executable
module 06 ultimately selects.

Run `bash tests/build-evidence-inputs-test.sh` from the repository root to
check these refusals without producing an approval record. It reports a
skip for the permission cases if the account can still read a mode 000 file.

### Reproducing the log's `QEMU_ACPI_BUILD=true` refusal

The failing self-check in `error-log.txt:116-124` ran with the QEMU lane
selected (`QEMU_ACPI_BUILD=true`) and no evidence variables set, so the gate
refused it fail-closed:

```
check-build-unverified-artifacts: ... QEMU_ACPI_BUILD=true ...
check-build-unverified-artifacts: selected: QEMU_ACPI_BUILD=true selects the AR-37 QEMU bundle (scanned 29 patches)
FAIL: QEMU lane: no approved isolated-build evidence matching HEAD and STEALTHVM_QEMU_ARTIFACT.
```

This is the intended policy, not a defect: there is no in-install QEMU build
path, so a selected QEMU lane with no static defect still requires a matching
operator record (`tests/check-build-unverified-artifacts.sh:54-55,295-307`).
The gate is never relaxed. There are exactly two supported ways to clear the
refusal, depending on whether a module-09 QEMU rebuild is actually wanted.

**(a) The QEMU rebuild is not needed — change one setting.** The committed
default is already `QEMU_ACPI_BUILD="false"` (`stealthvm.conf.example:302-311`);
the log's run came from a `stealthvm.conf` that set it to `true`. Set it back
to `false` in `stealthvm.conf`:

```
QEMU_ACPI_BUILD="false"
```

With the lane deselected the gate reports it as present-but-not-selected and
does not block (`:188-193`). This does **not** drop any ACPI patch or weaken
any check — it only means the install deploys without module 09's separately
built, separately attested QEMU. The full install never runs module 09 on its
own (`README.md`, and `docs/kvm-build-validation.md` above), so `false` is the
correct value unless you are deliberately deploying a custom-built QEMU.

**(b) The QEMU rebuild is wanted — supply isolated-build approval evidence.**
Keep `QEMU_ACPI_BUILD="true"` and give the gate the two inputs it reads from
its own environment (`:195,218-221`): an approval record in
`STEALTHVM_BUILD_VERIFIED_RECORD` and the actual built artifact in
`STEALTHVM_QEMU_ARTIFACT`. Neither has a default path; a relative path resolves
from the repository root. Prepare them like this:

1. Build the AR-37 QEMU bundle (the four `patches/qemu-*` directories applied
   onto QEMU 11.0.3) in your approved isolated build environment and keep the
   resulting artifact — e.g. the packaged `qemu-system-x86_64` or the build
   tarball. The gate hashes exactly the bytes you point it at; it does not
   build, install or boot anything itself (`:330`).
2. Commit the tree you built from. The gate attributes evidence only to a
   clean, fully tracked checkout: it runs `git rev-parse --verify HEAD` and
   requires `git diff` against HEAD to be empty, and it must run from the
   repository root (`:223-229`). Record the HEAD and the lowercase artifact
   digest:

   ```bash
   HEAD=$(git rev-parse --verify HEAD)
   SHA=$(sha256sum /path/to/qemu-artifact | cut -d' ' -f1)
   DATE=$(date -u +%Y-%m-%dT%H:%M:%SZ)   # must be >= the HEAD commit time and <= now
   ```

3. Write a UTF-8 JSON record (no duplicate keys) whose top-level `commit`
   equals `$HEAD` and whose `targets.qemu` row has `result: "pass"`,
   `completed_at` in ISO 8601 **with a timezone** inside the interval
   [commit time, now], and `artifact_sha256` equal to `$SHA`
   (`:241-256`). The `qemu` lane needs no `boot` field (only the `helper` lane
   does):

   ```json
   {
     "commit": "<full 40-hex HEAD>",
     "targets": {
       "qemu": {
         "result": "pass",
         "completed_at": "2026-12-31T00:00:00Z",
         "artifact_sha256": "<lowercase sha256 of the artifact>"
       }
     }
   }
   ```

4. Point the gate at both files and run it from the repository root:

   ```bash
   STEALTHVM_BUILD_VERIFIED_RECORD=/path/to/record.json \
   STEALTHVM_QEMU_ARTIFACT=/path/to/qemu-artifact \
   QEMU_ACPI_BUILD=true \
   bash tests/check-build-unverified-artifacts.sh
   ```

   On a match the QEMU lane prints `ok  : QEMU lane allowed: ... operator
   isolated-build attestation` and the gate exits 0. The `(conf: ...)` label
   does not prove the child saw the same values; when driving the full
   installer, confirm the same environment reaches the gate's child process.
   The record binds an operator statement to a revision and a byte digest; it
   does not by itself certify the build ran, the binary was installed, or a
   guest booted (`check-build-unverified-artifacts.sh:4-8,330`).

### Recovery after changes to host state

For module 08, index failure triggers reverse file recovery and a second
`depmod` only after successful file recovery. Failure of either recovery
step requires manual reconciliation with the logged backup.

An anchor SET response can fail after state has changed. An ambiguous
helper outcome leaves a private pending copy under the receive directory
and blocks automatic SET retries for that UUID. The hook logs
`OUTCOME_UNKNOWN`. Reconcile the destination with authoritative external
evidence before clearing pending state. GET alone does not include the
generation. This does not resolve the kernel ABI ambiguity. The pending
copy is volatile and may be lost on restart.

### Historical inventory

The separate source inventory counted 38 added include directives across
22 patches. Of these, 29 reference existing QEMU 11.0.3 headers, three
reference patch-created headers, six use system or GLib headers, and none
use the four AR-37-relocated paths. These are occurrences, including
repeated paths. File presence does not establish compiler search paths or
dependency availability.

## KVM symbol checks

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

`tests/check-kvm-symbol-collisions.sh` looks for these patterns in added
lines. The historical diagnostics above are examples, not build output
from this review.

## Invariants it enforces

The checker reads every `patches/kvm/*.patch` file, isolates
each patch's `+target = arch/x86/kvm/*.c` files, and emits a record per
file-scope declaration / registration / export seen inside those `+`
hunks. It then applies six checks.

### S1. No duplicate variable definition per TU

Within a single translation unit (= single `+target .c` file), the
checker reports repeated variable definitions within or across patches.
It also flags a non-static definition paired with an extern declaration
in the same target, even when the compiler would accept the pair.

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
multiple lines) recognized in an in-scope C target, the checker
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
  etc. are in scope). Headers and `virt/kvm/kvm_main.c` are outside this scan.
- `+target` file granularity: "same TU" for S1/S2/S3 means "same
  target path recognized from `diff --git` or `+++`". Patches that split an edit
  across `arch/x86/kvm/hyperv.c` and `arch/x86/include/asm/kvm_host.h`
  contribute only the C file to the symbol scan.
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
| 0 | no findings in the recognized input |
| 1 | at least one invariant violated (diagnostics on stderr) |
| 2 | setup error or an in-scope target was declared but not tracked (AR-54), absent other findings |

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
  accidentally indented can be missed.
- Function-sig detection recognises a defined set of type leaders
  (`u8`/`u16`/…`u64`, `int`/`uint`/…, `void`, `bool`, `struct NAME`,
  `enum NAME`, `union NAME`). An exotic type keyword (e.g. a typedef
  the kernel introduces but that is not in the keyword set) can
  bypass detection. Add it to the type-leader regex in `parse_patch()`
  as needed.
- A function defined through a macro expansion is not detected (no
  `+TYPE NAME(args)` line exists).
- S5 matches names across scanned files. It does not compare function
  signatures or prove that a symbol is available to the linker.
- The separate `tests/check-kvm-struct-anchor-apply.sh` check (SV-048)
  examines only two patches' `kvm_host.h` hunks and field markers.
  It returns 77 without a usable Linux header. Lookup order is `$1`,
  `STEALTHVM_PRISTINE_LINUX`, `KVM_TREE`, then `.cache/linux-7.3.11`.
  It does not exercise the UUID patch or the full current KVM patch series.

## Changelog

- R19 F7: initial drop. Validates the four R18 F6 regressions
  statically (37 patches scanned, 0 issues). Simulated regressions
  of each pre-R18 duplicate / undefined-extern seed are detected.
- R20 F6: added S6 (`MODULE_PARM_DESC` without a sibling
  `module_param*()` in the same patch). 37 patches still scan clean.
  Simulated regressions where DESC migrates to a feature patch while
  `module_param*()` lives in `00-stealthvm-params-def.patch` are
  detected. See [QEMU hunk counts](#qemu-hunk-counts) for the companion check.

# QEMU hunk counts

`tests/check-qemu-patch-counts.sh` checks the internal arithmetic of
unified diffs without opening a QEMU source tree. A matching count
says nothing about where the hunk would land.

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
| truly empty | buffered | counted as context unless discarded at a recognized boundary |

Hunk-body termination:

- next `@@` header → end current hunk, start next
- next `diff --git ` → end current hunk, move on to next file
- a line of exactly `-- ` or `--` while in a hunk → end of patch
  (git format-patch mbox signature marker)
- any other non-body prefix → end current hunk

The parser discards pending empty lines at a new hunk, a `diff --git`
header, an mbox signature or EOF. Other non-body prefixes flush the
pending lines as context before closing the hunk.

## Scope

- Every `*.patch` under `patches/qemu-acpi/`, `patches/qemu-memory/`,
  `patches/qemu-smbios/`, `patches/qemu-amd-pci/` (overrideable via
  `QEMU_SUBDIRS=" …"` and `PATCH_ROOT_OVERRIDE=…`).
- The count excludes KVM patches.

## Exit codes

| Code | Meaning |
| --- | --- |
| 0 | every hunk's declared counts match its body |
| 1 | A count mismatch, malformed hunk header or missing configured directory when other patches were found. The summary groups missing-directory errors with mismatches. |
| 2 | No input directories or patches, or a parser failure or empty patch (AR-55) without a higher-priority finding. |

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

## Observed coverage

The four directories contain 17 ACPI patches, two memory patches, one
SMBIOS patch and two AMD PCI patches. The count gate reported **22 patches
and 81 hunks**. This includes the ACPI base and helper.

# QEMU ACPI chain smoke

`tests/check-qemu-acpi-chain.sh` tests the ACPI directory on a scratch
copy using GNU patch with `-F3 --forward`. It does not test the other
QEMU directories, reproduce module 09's per-file selection rules, compile
the new sources or verify Meson registration.

## Inputs and scoring

| Input | Resolution |
| --- | --- |
| Tree | `$1`, then `QEMU_ACPI_TREE`. No value gives a standalone skip with exit 0. |
| Patch directory | `QEMU_ACPI_PATCH_DIR` or `patches/qemu-acpi` |
| Unscored base | `ACPI_AUTOVIRT_BASE_PATCH` if specified, otherwise the readable `autovirt-base.patch` in the patch directory. An unreadable explicit override causes a warning without falling back. |
| Threshold | `QEMU_ACPI_MIN_PASS`, default **15** |

The script processes `v*.patch` in shell glob order. The 16 files comprise
15 scored patches, including `v12b-mcfg-base.patch`, and one helper,
`v12a-env-helpers.patch`. Names containing `env-helpers` and dotted
versions matching `v<digits>.<digits>-` are helpers. The base is handled
separately before the glob. The helper result is printed separately and
does not enter the threshold decision.

A zero patch exit gives PASS, possibly with fuzz or offsets. The smoke
also counts IDEM (already-applied diagnostics without a recognized
reject) as covered. Reject markers take precedence over idempotence
markers in mixed output. Inspect the helper and base rows separately
from the score. A synthetic helper failure with 15 scored passes returned
0 in the smoke and 1 in the apply-order check.

| Standalone exit | Meaning |
| --- | --- |
| 0 | No tree configured, or the score meets the threshold without a failed base |
| 1 | A present base failed, or coverage fell below a reachable threshold |
| 2 | Setup error or threshold above the number of scored patches present. With 15 present, a threshold of 16 is INCOMPLETE. |

A failed base takes precedence over the threshold comparison. The
standalone exit 2 is a failing gate in the aggregate self-check.

## Observed coverage

The conformance audit at `6ab4e89` recorded the following results on
copies of the QEMU 11.0.3 `hw/` and `include/` trees. These are historical
observations, not a new application run or a guarantee for another
snapshot. A pristine source directory alone does not imply a no-base
test because the script also looks in the patch directory.

| Audit input | Scored | Default threshold | Exit |
| --- | ---: | ---: | ---: |
| With AutoVirt base | 15/15 | 15 | 0 |
| Without base | 13/15 | 15 | 1 |

The audit recorded helper coverage of 1/1 with the base. The no-base
failures were v3 and v10. Those historical scores were not evidence that
the helper's `hw/acpi/meson.build` hunk applied without fuzz. In this
remediation, the hunk was rebased onto the actual QEMU 11.0.3 Meson file;
the helper applied with `patch -F0` and `git apply --check` on isolated
copies. `tests/check-qemu-acpi-chain.sh` on a fresh QEMU 11.0.3 `hw/` and
`include/` copy returned 15/15 scored, helper 1/1, exit 0. This is
apply-only evidence; build and Meson execution remain unverified.

# QEMU ACPI pristine identifiers

`tests/check-qemu-patch-pristine-symbols.sh` scans added lines in
`patches/qemu-acpi/v*.patch` and the base when present. The other QEMU
patch directories are outside this check.

## What it does

1. Extracts occurrences of arrow fields (`x->Y`) and names immediately
   followed by `(`. These are candidates, not unique symbols.
2. Filters the project namespace, built-in allowlist and whole-word
   identifiers found anywhere in the snapshot's `.c` and `.h` files.
   Non-base patches may also reference identifiers added by the base.
   Calls can match a definition recognized in the same patch. Fields
   do not use that fallback.
3. Reports remaining candidates as `STALE_SYMBOL` and returns 1. A clean
   scan returns 0. A missing patch directory or empty input set returns 2.

String and comment handling is heuristic. The checker does not resolve
types, signatures, dot fields, include paths, build rules or linkage.
Names from unrelated files may mask a stale reference. Pruning the
snapshot may also exclude a valid name.

## Snapshot and observed coverage

The lookup order is `$1`, `STEALTHVM_PRISTINE_QEMU`, then
`.cache/r19-qemu-11.0.3-tree-wide.snapshot` at the repository root.
An unavailable snapshot returns **77**. With no other failure the
aggregate `--self-check` result is **INCOMPLETE (2)**.

For QEMU 11.0.3, the review used a temporary subset of 148 C files
under `hw/{acpi,i386,nvram,pci-host,smbios}` and 831 headers under
`include/hw`, including subdirectories.

| Patches | Candidate occurrences | Unique snapshot identifiers | AutoVirt identifiers | `STALE_SYMBOL` |
| ---: | ---: | ---: | ---: | ---: |
| 17 | 746 | 54,530 | 146 | 0 |

The snapshot count depends on the exact files included. The other
counts describe the patch set scanned here.

# QEMU ACPI environment names

`tests/check-stealthvm-env-collisions.sh` scans added lines in **all**
ACPI `*.patch` files for literal `STEALTHVM_*` names passed to
`stealthvm_env_flag`, `stealthvm_env_u32` or `stealthvm_env_u64`.
It does not search arbitrary `getenv` calls.

- `DEFAULT_COLLISION` means a name has multiple distinct default tokens
  after whitespace normalization. Flags use a separate marker.
- `UNDOCUMENTED_ENV` means the name is missing as a whole word from
  `stealthvm.conf.example`, `patches/qemu-acpi/README.md` and the text
  before the first `diff --git` line in every ACPI patch.

The review found **16 names across 17 patches, 0 default collisions
and 0 undocumented names**. Findings return 1. A missing or empty patch
directory returns 77. The installer schedules this gate unconditionally.

# QEMU ACPI apply order

`tests/check-qemu-apply-order.sh` uses two scratch copies, one for
`sort` and one for `sort -V`. It tries the local base when available
and counts **all 16** `v*.patch` files, including the helper. Both
orders must have zero failures. Equal nonzero failure counts still
return 1. The divergence message is printed only when the failure
counts differ. There is no score threshold or per-file equality test.

The base result is printed separately. In a synthetic test with a
failed base and all 16 versioned files accepted, this gate returned 0.
The chain smoke returned 1 for the same inputs. The order check
accepts reverse/already-applied diagnostics without the chain smoke's
mixed-reject check. A bare skip message alone is insufficient.

The gate runs as part of `--self-check` even when the chain smoke was
not requested. Tree lookup uses `$1`, `STEALTHVM_PRISTINE_QEMU`,
`QEMU_ACPI_TREE`, then `.cache/r19-qemu-11.0.3-tree-wide.snapshot`.
Missing tree returns 77. Missing patch tools or inputs return 2.

The conformance audit at `6ab4e89` recorded 16 passes and zero failures
under each ordering on its QEMU 11.0.3 copy. In this remediation, the
same check returned 16/16 for both `sort` and `sort -V`, and a separate
module-09-order replay of all 22 QEMU patches (base first, then the four
directories' glob order) returned 22/22 PASS with `patch -F3`, no rejects.
The replay also required rebasing the stale `v1-amd-genoa.patch` SMBIOS
hunks; added code was preserved. These are apply-only results, not compile
or runtime evidence.
