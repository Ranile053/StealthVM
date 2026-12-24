# R12.1 Release Notes -- Hyper-V TLFS v9 nested enlightenments (rename pass)

R11 shipped the AMD Zen4/Zen5 persona bundle but deferred the Hyper-V
nested-enlightenment work (D1) after R11.1 adversarial validation found
three upstream-contradicted premises. R12 rewrote that bundle against
real v6.6 upstream. R12.1 is the **rename pass** that follows R12
adversarial validation findings B9-N1..N5: every `stealthvm` token that
leaked into userspace-visible surface is renamed, the enlighten_vmentry
mode-2 force-slow is dropped, and a new `CONFIG_KVM_HYPERV_STEALTH`
Kconfig gates the whole surface.

## Scope of R12.1

| Area                                              | R12 name                                         | R12.1 name                                 |
|---------------------------------------------------|--------------------------------------------------|--------------------------------------------|
| sysfs: D1a classifier                             | `/sys/module/kvm/parameters/stealthvm_hv_fastpath_xmm` | `/sys/module/kvm/parameters/hv_fastpath_xmm` |
| sysfs: D1b evmcs trace                            | `/sys/module/kvm/parameters/stealthvm_hv_evmcs_trace`  | `/sys/module/kvm/parameters/hv_evmcs_trace`  |
| sysfs: D1c directhypercall                        | `/sys/module/kvm/parameters/hv_directhypercall` (already OK) | `/sys/module/kvm/parameters/hv_directhypercall` |
| sysfs: D1d enlighten_vmentry mode                 | `/sys/module/kvm/parameters/hv_enlighten_vmentry_mode` (already OK) | `/sys/module/kvm/parameters/hv_enlighten_vmentry_mode` |
| sysfs: D1e amd nested TLB                         | `/sys/module/kvm/parameters/hv_amd_nested_tlb` (already OK) | `/sys/module/kvm/parameters/hv_amd_nested_tlb` |
| UAPI ioctl 0xFA                                   | `KVM_GET_STEALTHVM_EVMCS_STATS` / `struct kvm_stealthvm_evmcs_stats` | `KVM_GET_HV_EVMCS_STATS` / `struct kvm_hv_evmcs_stats` |
| UAPI ioctl 0xF9                                   | `KVM_GET_STEALTHVM_ENLIGHTEN_VMENTRY_STATE` / `struct kvm_stealthvm_enlighten_vmentry_state` | `KVM_GET_HV_ENLIGHTEN_VMENTRY_STATE` / `struct kvm_hv_enlighten_vmentry_state` |
| systemd unit                                      | `stealthvm-hv-nested.service`                    | `kvm-hv-nested.service`                    |
| apply script                                      | `/usr/local/sbin/stealthvm-hv-nested-apply`      | `/usr/local/sbin/kvm-hv-nested-apply`      |
| /etc/default/ env file                            | `/etc/default/stealthvm-hv-nested`               | `/etc/default/kvm-hv-nested`               |
| **D1d mode 2 (force-slow)**                       | present                                          | **dropped** (mode 1 observation only)      |
| Kconfig gate                                      | none                                             | `CONFIG_KVM_HYPERV_STEALTH` (default n)    |

Kernel C symbols (`stealthvm_hv_fastpath_xmm`, etc.) **retain** the
`stealthvm_` prefix because they are internal identifiers that never
escape to userspace, and R11.1 C1 pinned them in
`include/linux/stealthvm-params.h`. The sysfs rename is done via
`module_param_named(hv_X, stealthvm_hv_X, ...)`.

Project-internal paths (`/opt/stealthvm/hv-nested-env`,
`/var/lib/stealthvm/run/32-hv-nested.summary`) stay under the project
folder: they are never read by the kernel, never visible to a guest,
and never advertised to a probe.

## What ships in R12.1

Five KVM patches (unchanged from R12 in logic, but the three that
export userspace-visible identifiers switch to `module_param_named`
and the UAPI rename), one new Kconfig patch, five user-space
artifacts. **ALL FIVE KNOBS DEFAULT OFF**. A bare install with
`CONFIG_KVM_HYPERV_STEALTH=y` and every knob 0 is byte-for-byte v6.6
upstream.

A bare install with `CONFIG_KVM_HYPERV_STEALTH=n` is literally v6.6
upstream: the TRACE_EVENT registrations do not land in tracefs, the
five `module_param_named` do not land in `/sys/module/kvm/parameters/`,
and the two new UAPI ioctls return `-ENOTTY` from the default case in
`kvm_arch_vcpu_ioctl`.

| ID   | Patch                                      | module_param_named (sysfs name) | Default |
|------|--------------------------------------------|---------------------------------|---------|
| C1   | `kconfig-hv-stealth.patch`                 | (Kconfig only)                  | n       |
| D1a  | `hv-nested-fastpath-xmm.patch`             | `hv_fastpath_xmm`               | 0       |
| D1b  | `hv-evmcs-trace-counter.patch`             | `hv_evmcs_trace`                | 0       |
| D1c  | `hv-directhypercall-toggle.patch`          | `hv_directhypercall`            | 0       |
| D1d  | `hv-enlighten-vmentry-mode.patch` (R12.1: no mode 2) | `hv_enlighten_vmentry_mode` | 0 |
| D1e  | `hv-amd-nested-enlightened-tlb.patch`                  | `hv_amd_nested_tlb`             | 0       |

## Status-code preservation (R11 B4 rule, reaffirmed)

Every patch in the R12.1 bundle preserves the `u64` HV_STATUS_* return
contract on hypercall-touching functions. In particular:

* `kvm_hv_hypercall` returns `int` (0 / 1 / -errno) unchanged; its
  pre-switch body now may set `ret = HV_STATUS_INVALID_HYPERCALL_INPUT`
  and `goto hypercall_complete` (same tail the switch body uses) for
  D1a's REJECTED outcome. No new return path, no new error code.
* `kvm_hv_flush_tlb` and `kvm_hv_send_ipi` stay `static u64 ... ->
  HV_STATUS_*` in bits [15:0]. D1c's policy dispatcher is a `bool`
  helper with side effects only (trace fire + optional
  `kvm_hv_get_assist_page` refresh).
* `nested_get_evmptr` stays `u64`. D1d mode 1 observes and traces but
  does not change the returned value. (The R12 mode-2 branch that
  returned `EVMPTR_INVALID` even when the guest set
  `enlighten_vmentry = 1` is removed.)
* `stealthvm_hv_evmcs_get_stats_ioctl` and
  `stealthvm_hv_enlighten_vmentry_state_ioctl` are KVM-local ioctl
  handlers returning `int` (`-ENOTTY` / `-EFAULT` / 0); they never flow
  through an HV_STATUS_* path.

## Per-patch commit messages (R12 originals, R12.1 rename notes)

### D1a -- hv-nested-fastpath-xmm.patch  (R12.1: rename sysfs only)

```
KVM: x86: hyperv: unified fast-path classifier for hypercalls

(R12 original body; R12.1 changes only the module_param declaration
from module_param(stealthvm_hv_fastpath_xmm, ...) to
module_param_named(hv_fastpath_xmm, stealthvm_hv_fastpath_xmm, ...) and
wraps the TRACE_EVENT in #ifdef CONFIG_KVM_HYPERV_STEALTH.)
```

### D1b -- hv-evmcs-trace-counter.patch  (R12.1: rename sysfs + UAPI)

```
KVM: x86: vmx: hyperv: evmcs clean_fields trace counter

(R12 original body; R12.1 changes:
  - module_param(stealthvm_hv_evmcs_trace, ...) -> module_param_named(hv_evmcs_trace, ...)
  - struct kvm_stealthvm_evmcs_stats -> struct kvm_hv_evmcs_stats
  - KVM_GET_STEALTHVM_EVMCS_STATS -> KVM_GET_HV_EVMCS_STATS (0xFA stays)
  - TRACE_EVENT kvm_hv_evmcs_dirty wrapped in #ifdef CONFIG_KVM_HYPERV_STEALTH
  - ioctl case guarded by CONFIG_KVM_HYPERV_STEALTH in x86.c)
```

### D1c -- hv-directhypercall-toggle.patch  (R12.1: no rename, Kconfig gate only)

```
KVM: x86: hyperv: DirectHypercall opt-in policy dispatch

(R12 original body; R12.1 wraps the TRACE_EVENT and
module_param_named entry in #ifdef CONFIG_KVM_HYPERV_STEALTH;
the module_param_named name hv_directhypercall was already clean.)
```

### D1d -- hv-enlighten-vmentry-mode.patch  (R12.1: DROP mode 2 + add stats ioctl rename)

```
KVM: x86: vmx: hyperv: enlighten_vmentry mode observation

R12.1 change summary vs R12:
  * Mode 2 (force-slow) DROPPED. The knob is now 0/1 only.
    Rationale: forcing the slow VMENTER path on a guest that opted into
    the fast path changes observable VMENTER cost, which is the very
    thing we are trying to hide. Observation mode (count+trace) is
    sufficient diagnostic coverage.
  * UAPI rename:
      struct kvm_stealthvm_enlighten_vmentry_state ->
      struct kvm_hv_enlighten_vmentry_state
      KVM_GET_STEALTHVM_ENLIGHTEN_VMENTRY_STATE ->
      KVM_GET_HV_ENLIGHTEN_VMENTRY_STATE  (0xF9 stays)
  * module_param(stealthvm_hv_enlighten_vmentry_mode, ...) ->
    module_param_named(hv_enlighten_vmentry_mode,
                       stealthvm_hv_enlighten_vmentry_mode, ...)
  * TRACE_EVENT kvm_hv_enlighten_vmentry wrapped in
    #ifdef CONFIG_KVM_HYPERV_STEALTH.
  * The nested_get_evmptr branch that returned EVMPTR_INVALID when
    mode >= 2 is removed; the helper now only increments counters and
    fires the tracepoint.
```

### D1e -- hv-amd-nested-enlightened-tlb.patch  (R12.1: rename sysfs only)

```
KVM: x86: hyperv: advertise ENLIGHTENED_TLB on AMD personas

(R12 original body; R12.1 changes only the module_param declaration
to module_param_named(hv_amd_nested_tlb, stealthvm_hv_amd_nested_tlb,
...) and guards the OR into ent->eax with an extra IS_ENABLED
check so that CONFIG_KVM_HYPERV_STEALTH=n always leaves the CPUID
unchanged from upstream.)
```

### C1 -- kconfig-hv-stealth.patch  (R12.1 NEW)

```
KVM: x86: Kconfig: gate StealthVM Hyper-V nested shaping

Add CONFIG_KVM_HYPERV_STEALTH (default n, depends on KVM_HYPERV &&
(KVM_INTEL || KVM_AMD)) that controls whether the five R12 D1 patches
compile in their userspace-visible surface:
  * five module_param_named sysfs knobs under /sys/module/kvm/parameters/
  * four diagnostic tracepoints under /sys/kernel/tracing/events/kvm/
  * two read-only UAPI ioctls (0xFA, 0xF9)

When =n, a stealth-aware kvm.ko is binary-indistinguishable from
upstream v6.6 KVM on its userspace-visible interfaces (sysfs listing,
tracefs listing, UAPI ioctl surface). When =y, the knobs exist but
default to 0, so operator intervention is still required to change any
observable behavior.
```

## What R12.1 does NOT do

* Does not bump `KVM_EVMCS_VERSION` (stays 1). TLFS v9 does not add new
  clean_fields in v6.6's eVMCS header.
* Does not add a new `HVCALL_*` code.
* Does not add a new `HV_VMX_ENLIGHTENED_CLEAN_FIELD_*` bit.
* Does not change any hypercall-touching function's `u64` return type.
* Does not force a slow VMENTER path when the guest opted into the fast
  one (R12 D1d mode 2 dropped).
* Does not rename internal C symbols (`stealthvm_hv_*`); only the
  userspace-visible module_param_named spelling and the UAPI struct /
  ioctl names.

## Build & apply order

Strictly after the R11 C1 bundle (which creates
`include/linux/stealthvm-params.h` and `arch/x86/kvm/stealthvm_params.c`):

```
0) R11 C1 (00-stealthvm-params.patch)
...
R11 D1-D5, R11 C2, R11 C3
...
R12.1 C1 (kconfig-hv-stealth.patch)
R12   D1a (hv-nested-fastpath-xmm.patch)
R12   D1b (hv-evmcs-trace-counter.patch)
R12   D1c (hv-directhypercall-toggle.patch)
R12.1 D1d (hv-enlighten-vmentry-mode.patch, with R12.1 edits)
R12   D1e (hv-amd-nested-enlightened-tlb.patch)
```

Enable with `CONFIG_KVM_HYPERV_STEALTH=y` (or `=m` if kvm itself is
modular; the symbol tracks its parent). Leave `=n` for a build that
is, on all userspace-visible surfaces, strict v6.6 upstream.

## Runtime toggles (sysfs, R12.1 renamed)

All five params are writable at `0644` under
`/sys/module/kvm/parameters/` once the patched kvm.ko is loaded and
`CONFIG_KVM_HYPERV_STEALTH=y`:

```
hv_fastpath_xmm              int   D1a   0/1
hv_evmcs_trace               int   D1b   0/1/2
hv_directhypercall           int   D1c   0/1/2
hv_enlighten_vmentry_mode    int   D1d   0/1   (R12.1: no mode 2)
hv_amd_nested_tlb            int   D1e   0/1
```

Flipping back to 0 restores strict upstream behavior for each patch.

## Fingerprint vector coverage (same as R12, with R12.1 D1d caveat)

* D1a -- unified reject: fast=1 on undefined-ABI codes no longer looks
  like a VMEXIT-userspace round-trip (~10us) vs a fast reject (cycles).
* D1b -- evmcs clean_fields visibility: counter + ioctl expose the
  VMware-Tools-in-nested `0xFFFF` signature without changing guest
  behavior.
* D1c -- DirectHypercall policy: mode 2 (force-trap) keeps cache-hit
  timing identical whether the opt-in is set or not.
* D1d -- enlighten_vmentry transitions: R12.1 observation-only. Mode 2
  force-slow was dropped because it altered the very VMENTER cost that
  a fingerprint probe measures.
* D1e -- AMD nested enlightened TLB: advertises CPUID 0x4000000A EAX
  bit 22 on Zen personas to match bare-metal EPYC.
