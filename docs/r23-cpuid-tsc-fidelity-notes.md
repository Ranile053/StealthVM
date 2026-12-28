# R23 CPUID-TSC Fidelity Notes -- CPUID 0x15/0x16/0x1F, HV reference-TSC, RDTSC exit-class, INVD/WBINVD

Branch: `fix/r23-default-kernel-on` (base `feat/stealth-r23`,
`38aaae3eda949294d64246b9d9dc75a8338bd416`, which already carries PR #30
build-conformance/AR-34/AR-37 repairs and PR #31 SKU-registry APIC topology /
`CPUID_1F_MODE` model). This note covers the CPUID-visible + TSC/timing fidelity
workstream and its promotion to the **standard shipped default** (patched kvm.ko
built at install time). It does not change the scope or the "RC=0" claims of
`r23-release-notes.md` (qemu-acpi) or `r24-release-notes.md`.

Guiding rule: a fix must **actually take effect in the standard profile**. Where
no kernel rebuild is needed the fix is active with a stock kvm.ko; where a kernel
rebuild is intrinsically required, the standard profile now **builds and installs
the patched kvm.ko during install**, and that build is fail-closed (a failure
`die`s, never a silent stock-kvm.ko fallback, never a success report on a broken
build). Everything below reports only observed results; the kernel build/boot and
hardware-timing boundary is stated honestly.

## TL;DR -- what this changes

### Active with a stock kvm.ko (QEMU/libvirt-side, no kernel rebuild)

- **CPUID 0x1F emission (PR #31 model, preserved).** `modules/06-xml-generate.sh`
  emits CPUID 0x1F (v2 Extended Topology) on the single libvirt `<cpu>` via
  `-global host-x86_64-cpu.x-force-cpuid-0x1f=on` (a stock QEMU 11.0.3 property).
  The decision comes from `sku_cpuid_1f_decision()` in `lib/sku-topology.sh`
  (the same registry module 11 uses): `CPUID_1F_MODE=auto` emits only for a
  0x1F-capable SKU (Intel 12th-gen+ client), `force|on` forces it, `off|no`
  suppresses it, and an AMD `force` is **fail-closed** (`die`). It does **not**
  inflate dies/clusters -- 0x1F stays consistent with 0x0B. The prior timing
  patch's separate vendor-only `resolve_cpuid_1f()` was intentionally **dropped**
  so it does not overwrite or duplicate the PR #31 registry model. The PR #26/#28
  contract is preserved: still a single `<cpu>`, no raw `-cpu` `qemu:arg`, and
  `kvm-pv-enforce-cpuid` / `enforce` / `model-id` still go through `-global`.

- **HV reference-TSC soundness.** The shipped default is
  `HV_POLICY="${HV_POLICY:-hidden}"`. A Hyper-V persona that advertises the
  VM-shared reference-TSC page is fundamentally incompatible with the per-vCPU
  TSC-offset RDTSC compensation (the page lets a guest reconstruct a VM-shared
  timestamp that bypasses the per-vCPU offset), so `hidden` both makes the RDTSC
  compensation sound and removes the Hyper-V vendor signature. `resolve_hv_policy`
  still accepts `features` (legacy) and falls back to it when `HV_POLICY` is
  unset; the kernel-side HV reference-TSC safety gate is retained.

### Standard profile default = ON (patched kvm.ko, built during install)

`stealthvm.conf.example` now ships `KVM_PATCH="true"` + `STEALTHVM_KVM_BUILD="1"`,
so `install.sh` -> `modules/08-kvm-patch.sh` applies the full 39-patch KVM series,
builds `kvm.ko`, installs it under `/lib/modules/.../updates/` (vermagic-checked),
runs `depmod`, and writes the modprobe.d activation; `modules/19-rdtsc-shaping.sh`
writes the RDTSC + cache-fidelity params. The three kernel-side vectors:

- **CPUID 0x15/0x16 forwarding** (`patches/kvm/cpuid-timing-passthrough.patch`).
  Module 08 writes `options kvm cpuid_timing_passthrough=1` only after a
  successful patched build+install.

- **RDTSC/VMEXIT exit-class** (`patches/kvm/rdtsc-flatten.patch`). Keeps PR #29's
  host-gap accounting and adds a per-vCPU `stealthvm_rdtsc_special_exit` field +
  consume logic in `stealthvm_rdtsc_pre_enter()`: an expensive cache-flush exit
  is **excluded** from compensation so it is not folded to the ~32-cycle vmexit
  budget (which would make WBINVD look instantaneous). Guest TSC stays monotonic.

- **INVD/WBINVD cache fidelity** (`patches/kvm/invd-wbinvd-fidelity.patch`, new).
  A guest INVD/WBINVD performs a real, **host-safe** writeback+invalidate via
  `wbinvd_on_all_cpus()` -- it **never** issues raw `invd()` (which would discard
  the host's dirty lines). It runs the flush **before** upstream's
  `need_emulate_wbinvd()` early-return, so an ordinary (non-noncoherent-DMA) VM
  flushes too; it distinguishes INVD (`writeback=false`) from WBINVD
  (`writeback=true`) via `pr_debug_ratelimited`; it sets the rdtsc-flatten
  exit-class flag; and it is gated on `READ_ONCE(stealthvm_cache_fidelity)`
  (default 0 = strict upstream, so an off build is byte-for-byte upstream).
  Residual, documented difference: an INVD's modified lines are written back
  rather than dropped (no host-safe way to selectively discard only the guest's
  dirty lines).

Module 08 fail-closes (`die`, AR-29/AR-31) on a build failure, vermagic mismatch,
or missing toolchain. `modules/19-rdtsc-shaping.sh` plumbs
`stealthvm_rdtsc_hide_vmexit=1` (+ `stealthvm_cache_fidelity=1` when
`STEALTHVM_CACHE_FIDELITY=true`) via modprobe.d + sysfs, both self-guarding on
parameter presence.

## Preflight gate policy (why `KVM_PATCH=true` no longer bricks the install)

`install.sh` runs `self_check()` as a preflight and `die`s the whole install on
`self_check` rc 1. The Astra2 deploy gate
`tests/check-build-unverified-artifacts.sh` previously returned rc 1 for any
`KVM_PATCH=true` without a pre-build evidence record, so merely flipping the
default would have aborted even the base-VM install. The gate was reworked to a
per-lane policy that keeps fail-closed honesty while allowing the standard
install-time build:

- **Statically decidable structural defects (AR-34 / AR-37) and unreadable
  inputs ALWAYS block** the selected lane and can **never** be bypassed by an
  evidence record. (AR-34 was already repaired by PR #30 -- `detect_ar34` no
  longer fires on the shipped `stealthvm-uuid-ioctl.patch`; AR-37 include
  relocation was repaired by PR #30.)
- **KVM lane, no static defect, `STEALTHVM_KVM_BUILD=1`** (the shipped default):
  preflight PASSES with no pre-build record -- the patched kvm.ko is built
  in-install and build/link success is judged by module 08's real `make`
  (fail-closed). `STEALTHVM_KVM_BUILD=0` (review-only) still requires a readable
  `STEALTHVM_BUILD_VERIFIED_RECORD`.
- **AR-35** (the separate-process cross-mm helper, `-EIO`) is an **unresolved,
  separate design issue**, now **decoupled** from the KVM kernel-build lane: the
  default install is never blocked by AR-35 alone. It is surfaced as an
  unresolved, non-blocking note and only hard-gated (record required) when the
  operator opts the helper deploy in via `STEALTHVM_UUID_HELPER_DEPLOY=true`.

`QEMU_ACPI_BUILD` stays `false` (out of this scope); when selected it remains
record-gated and its AR-37 static defects still block.

## Changed files (this workstream, on top of base `38aaae3`)

| file | change |
|------|--------|
| `docs/DETECTION-VECTORS.md` | conflict resolved: PR #30 R13-R14 rows kept; R23 vector table + "패치된 kvm.ko 빌드 (표준 프로필 기본)" section reflecting the new default + gate policy + AR-34/35/37 status |
| `modules/06-xml-generate.sh` | conflict resolved to the PR #31 `sku_cpuid_1f_decision` model (prior `resolve_cpuid_1f()`/`cpuid_1f_global_frag` dropped) |
| `stealthvm.conf.example` | `KVM_PATCH="true"`, `STEALTHVM_KVM_BUILD="1"`, `HV_POLICY` default `hidden`, `CPUID_TIMING_PASSTHROUGH="true"`, `STEALTHVM_CACHE_FIDELITY="true"`; duplicate `CPUID_1F_MODE` removed (PR #31 registry block kept); new-default rationale + `STEALTHVM_UUID_HELPER_DEPLOY` documented |
| `modules/08-kvm-patch.sh` | `invd-wbinvd-fidelity.patch` in the `priority` apply array; "default" wording corrected to the new true/1 defaults |
| `modules/19-rdtsc-shaping.sh` | `STEALTHVM_CACHE_FIDELITY` -> `stealthvm_cache_fidelity` modprobe/sysfs plumbing |
| `patches/kvm/rdtsc-flatten.patch` | `stealthvm_rdtsc_special_exit` field + exit-class consume in `pre_enter` |
| `patches/kvm/invd-wbinvd-fidelity.patch` | **new**: host-safe INVD/WBINVD flush + module param + exit-class |
| `patches/kvm/README.md` | new patch described + placed in apply order after rdtsc-flatten |
| `README.md` | module-06 0x1F note updated to the SKU registry + standard-default build pointer |
| `tests/check-build-unverified-artifacts.sh` | per-lane policy: static defects always block; KVM+build=1 passes; review-only needs record; AR-35 decoupled opt-in |
| `tests/build-unverified-artifacts-test.sh` | synthetic scenarios for the new policy (22 cases) |
| `tests/check-invd-wbinvd-fidelity.sh` | **new** gate (wiring + logic + pristine symbols + apply) |
| `tests/check-cpu-single.sh` | base version (PR #31 consistent) + shipped `HV_POLICY=hidden` default check |
| `tests/rdtsc-flatten-accounting.c`, `tests/rdtsc-flatten-accounting-test.sh` | exit-class model + static checks |

Note: the prior timing patch's `tests/check-cpuid-1f.sh` (which tested the dropped
vendor-only `resolve_cpuid_1f()`) was removed -- PR #31's 0x1F coverage lives in
`tests/check-apic-topology-model.sh` and `tests/check-sku-topology-registry.sh`.

## Verification (observed in this environment)

- Full 39-patch KVM series applies cleanly (`patch -p1 -F3 -N`) to a pristine
  linux-6.6 copy in `modules/08-kvm-patch.sh` priority order: `applied=39
  already=0 reject=0 missing=0`.
- `tests/build-unverified-artifacts-test.sh` -- rc 0 (22/22 synthetic scenarios,
  incl. static-defect-blocks-even-with-build=1, build=1-passes, review-only-needs-
  record, helper opt-in record-gated, error paths).
- `tests/check-build-unverified-artifacts.sh` in the default env (reads the
  shipped conf: `KVM_PATCH=true`, `STEALTHVM_KVM_BUILD=1`) -- rc 0 (KVM lane
  allowed via in-install build; AR-35 unresolved note printed, non-blocking).
- `install.sh --self-check` (no pristine trees) -- rc 2 INCOMPLETE: all static
  gates PASS incl. `check-build-unverified-artifacts.sh`; only tree-dependent
  gates SKIP (77). rc 2 is a warning in `run_preflight_gate`, not a `die`, so the
  default install is not blocked.
- `rdtsc-flatten-accounting-test.sh`, `check-invd-wbinvd-fidelity.sh` (tree),
  `check-kvm-cpuid16-forward.sh` (tree), `check-cpu-single.sh`,
  `check-apic-topology-model.sh`, `check-sku-topology-registry.sh`,
  `check-hv-policy-preflight.sh`, `check-kvm-symbol-collisions.sh`,
  `check-kvm-r23-wiring.sh`, `check-shell-safety.sh`, `conf-example-lint.sh` --
  all PASS.
- `check-kvm-struct-anchor-apply.sh` with a tree -- FAIL (rc 1), pre-existing:
  `hv-persona-full.patch` does not zero-fuzz `git apply` against pristine v6.6.
  Proven identical at base `38aaae3` (worktree run, same rc/message); the patch,
  `hv-reference-tsc.patch`, and the test are byte-identical to base (this change
  touches none). Tree-less `--self-check` self-skips it (77), so it does not
  block a default install.

## NOT verified here (kernel/hardware boundary -- stated honestly)

- Compilation/link of the patched `kvm.ko` (no kernel build capability here); the
  in-install `make` runs only on the operator's Linux build host.
- Boot of a guest on the patched module and the **runtime** cache effect of
  `wbinvd_on_all_cpus()` on a guest INVD/WBINVD.
- The actual hardware RDTSC/RDTSCP delta around WBINVD being a realistic,
  cache-miss-dominated value (the exit-class design targets this; only a
  hardware measurement can confirm the magnitude).
- That a guest observes the forwarded 0x15/0x16 / emitted 0x1F on real silicon
  (the QEMU 0x1F path is stock-property-driven and verified statically; the
  kernel 0x15/0x16 path is verified by the algorithmic model + apply, not boot).
