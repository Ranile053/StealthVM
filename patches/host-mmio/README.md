# patches/host-mmio — in-kernel MMIO read-emulation for VFIO test devices

StealthVM R23 ws2b. Opt-in Linux 7.3.11 KVM patch that serves deterministic,
reproducible **MMIO read** responses for VFIO-assigned QA test devices, so a
test guest observes a known blob (e.g. a 128/256-byte fixture produced by
another StealthVM workstream) at a bounded guest-physical range.

Module 08 applies [`patches/kvm/host-mmio-read-emulation.patch`](../kvm/host-mmio-read-emulation.patch)
as patch 44 of 44 in the [Linux 7.3.11 series](../kvm/README.md#apply-order).
This directory contains the guide only. Do not apply another copy.

## Changed in the rebase from v6.6

| What | v6.6 patch | 7.3.11 patch | Why |
|------|------------|--------------|-----|
| ioctl numbers | 0xd2 / 0xd3 / 0xd4 | **0xf0 / 0xf1 / 0xf2** | 7.3.11 uses 0xd2 for `KVM_SET_MEMORY_ATTRIBUTES` and 0xd4 for `KVM_CREATE_GUEST_MEMFD` |
| `vfio_fd` check | `fdget()`, `f.file`, `fdput()` | `CLASS(fd, f)()`, `fd_empty()` | `struct fd` has no `.file` member any more, so the old code does not compile |
| UAPI hunk | after `struct kvm_s390_zpci_op` | before `KVM_PRE_FAULT_MEMORY` | keeps the insertion independent of the Hyper-V blocks at the end of `kvm.h` |
| Build command | `make M=virt/kvm` | full build, then `make M=arch/x86/kvm` | `virt/kvm` has no `Makefile`, so the old command fails |
| Other hunks | | new offsets, contexts and index lines | surrounding code moved |

**The ioctl numbers are an ABI break.** Rebuild every program that issues these
ioctls against the patched `linux/kvm.h`. On x86, a binary built for the v6.6
patch gets `ENOTTY` (`EINVAL` on arm64 and riscv). `struct kvm_mmio_read_emu`, the
flags and the behaviour are unchanged.

## What it adds

The patch adds the UAPI definitions to the header. The Kconfig symbol
**`CONFIG_KVM_VFIO_MMIO_EMU`** (default `n`) gates the implementation.

* **UAPI** (`include/uapi/linux/kvm.h`): `struct kvm_mmio_read_emu`, the flags
  `KVM_MMIO_READ_EMU_REPEAT` / `KVM_MMIO_READ_EMU_WRITE_PASSTHROUGH`, and three
  VM ioctls — `KVM_REGISTER_MMIO_READ_EMU` (0xf0), `KVM_UNREGISTER_MMIO_READ_EMU`
  (0xf1), `KVM_GET_MMIO_READ_EMU` (0xf2). No architecture uses 0xe4–0xff in
  pristine 7.3.11. The block is kept away from 0xd6, the next number after
  `KVM_PRE_FAULT_MEMORY` (0xd5), because new stock ioctls are likely to land there.
* **Core** (`virt/kvm/mmio_emu.c`, new): a per-VM rule list. Each rule is a
  `struct kvm_io_device` installed on `KVM_MMIO_BUS` via the stock
  `kvm_io_bus_register_dev()`. The read handler returns the blob bytes; lifetime
  mirrors `virt/kvm/coalesced_mmio.c`.
* **struct kvm** (`include/linux/kvm_host.h`): `mmio_emu_list` + a handle
  counter, guarded by the Kconfig symbol.
* **Wiring** (`virt/kvm/kvm_main.c`, `virt/kvm/Kconfig`, `virt/kvm/Makefile.kvm`):
  the ioctl dispatch cases, the per-VM init call, the Kconfig symbol, and the
  object build rule.

## Why this anchor point

On an x86 EPT/NPT MMIO fault, `arch/x86/kvm/x86.c:vcpu_mmio_read()` consults
`kvm_io_bus_read(vcpu, KVM_MMIO_BUS, …)` **before** handing the access to the
userspace VMM. A device registered on that bus therefore serves a registered
read entirely in-kernel and deterministically — no userspace round-trip, no
device access. This is the same mechanism in-kernel ioapic/pit/coalesced-MMIO
use, so the patch anchors only on symbols that exist in 7.3.11.

## Read / write semantics

* **Reads** of 1/2/4/8 bytes anywhere **fully inside** a registered range return
  `blob[offset …]` byte-for-byte (KVM's emulator assembles the little-endian
  scalar from those raw bytes).
* A read that **straddles** the range boundary is refused (`-EOPNOTSUPP`), so the
  whole transaction falls through to the stock path — never half-emulated.
* **Length overflow** (range longer than the blob): bytes past `blob_len` read as
  `0` (zero-fill), or wrap modulo `blob_len` with `KVM_MMIO_READ_EMU_REPEAT`.
* **Writes** to a registered range are accepted and discarded by default
  (deterministic read-only fixture), or fall through to the stock path with
  `KVM_MMIO_READ_EMU_WRITE_PASSTHROUGH`.

## Safety (fail-closed)

Registration rejects: zero length / zero blob, `blob_len > size`, `size` over
16 MiB or `blob_len` over 64 KiB, `gpa`/`size` not 8-byte aligned, `gpa+size`
wrap, unknown flag bits, nonzero `reserved[]`, and any **overlap** with an
existing rule (`-EEXIST`). `vfio_fd` (when ≥ 0) is sanity-checked as an open fd
but **no reference is held** (holding one would pin the device open); it and
`bar_index`/`bar_offset` are operator bookkeeping only. No blob bytes are
written to the kernel log. The rule list is mutated only under `kvm->slots_lock`;
`kvm_io_bus_unregister_dev()` waits an SRCU grace period before the device
destructor frees the rule, so the hot path cannot touch freed memory. All rules
are destroyed with the MMIO bus in `kvm_destroy_vm()` (VM-close auto-cleanup).

## Scope / preconditions (MVP)

Only guest-physical ranges that actually **trap** to KVM as MMIO are served —
e.g. a VFIO PCI BAR the VMM maps with `x-no-mmap=on`, or a region whose
`VFIO_REGION_INFO_FLAG_MMAP` is not set. An **mmap'd BAR** is reached by the CPU
directly through EPT/NPT, so neither KVM nor the VFIO driver sees the individual
reads — such a region is out of scope (document it, do not expect interception).
Rule lifetime is tied to the **VM** and to explicit unregister, **not** to VFIO
device close. The alternative anchor — the VFIO BAR read path
(`drivers/vfio/pci/vfio_pci_core.c:vfio_pci_core_read`) — is discussed in
`docs/r23-host-mmio-emulation.md`.

## Build and apply

Use a **writable, prepared Linux 7.3.11 x86_64 build tree** matching the host.
Set `STEALTHVM_KERNEL_SRC` to its absolute path. Start with a regular in-tree
`.config` for `CONFIG_KVM=m` and the host vendor module, with `CONFIG_KVM_MMIO=y`.
Set the following in the trusted `stealthvm.conf` for a module 08 build.

```sh
KVM_PATCH=true
STEALTHVM_KVM_BUILD=1
HOST_MMIO_EMULATION=true
```

Run `sudo bash modules/08-kvm-patch.sh` separately from the base install.
It applies the required series, enables `CONFIG_KVM_VFIO_MMIO_EMU` with
`scripts/config`, runs `make olddefconfig` and verifies the option survived
dependency resolution. It runs `make syncconfig` and checks both
`include/config/auto.conf` and `include/generated/autoconf.h` because
`make M=arch/x86/kvm modules` can reuse stale generated configuration.
Missing tools, a dropped setting or a failed sync stop the run before
module installation; the patched source tree and any configuration change
remain in place for inspection.
The legacy sed path skips this patch and is incompatible with the opt-in.

With `STEALTHVM_KVM_BUILD=0`, module 08 applies the series and prints
configuration guidance without editing `.config`. For a manual full kernel
build on that patched tree, run the following from its root.

```sh
set -e
scripts/config --enable CONFIG_KVM_VFIO_MMIO_EMU
make olddefconfig
grep -Fx CONFIG_KVM_VFIO_MMIO_EMU=y .config
make -j"$(nproc)"
```

Load the matching KVM modules or reboot into the matching kernel before
using module 39. Preflight does not verify the build or loaded modules.

With `HOST_MMIO_EMULATION=false`, module 08 leaves configuration alone.
It refuses to build if a reused tree still has the option enabled. To clear
that setting, run `scripts/config --disable CONFIG_KVM_VFIO_MMIO_EMU` in
the build tree, then `make olddefconfig && make syncconfig` before rebuilding.
Removing the running rules and hook is a separate operation described below.

## Host integration

The opt-in **module 39** stages rules using `scripts/host/mmio_emulation_ctl.py`.
It installs the Python 3 applier at `/usr/local/sbin/stealthvm-mmio-applier`
(0755), a literal settings file at `/opt/stealthvm/mmio-applier-env` (0600) and
`/etc/libvirt/hooks/qemu.d/90-stealthvm-mmio.sh` (0755). Use a trusted
`stealthvm.conf` and an actual test BAR that traps to KVM. For example, for
a 128-byte fixture in the checkout, set the following values.

```bash
VM_NAME="qa-mmio"
HOST_MMIO_EMULATION=true
HOST_MMIO_EMULATION_HOOK_POLICY=fail-safe
HOST_MMIO_EMULATION_RULES=(
  "gpa=0xfe000000 size=256 blob=fixtures/dev-id-128.bin blob_len=128 bar=0 flags=repeat,write-passthrough"
)
```

Run `sudo bash modules/39-host-mmio-emulation.sh` from the checkout. It
checks paths, backs up the installation, publishes the rules and validates them
again. Existing administrator hooks stay in place. Repeating the installation
keeps identical files. Ensure libvirt detects the first QEMU hook on this host.
Re-run the module after a reboot if using the default staging path under `/run`.
The module leaves running VMs alone.

### VM access

Linux 7.3.11 `kvm_vm_ioctl()` checks `kvm->mm != current->mm` and returns
`EIO` on a mismatch. Duplicating the fd into a separate process cannot satisfy
that check. The existing x86_64 applier uses `ptrace` to request the ioctls
in the QEMU main thread's address space. It needs root, permission to trace
the VM, and `/usr/bin/python3` (3.8 or later). No QEMU rebuild is required.

For `--domain` the applier checks a trusted `/run/libvirt/qemu/NAME.pid`,
the QEMU executable and the exact guest name. Only a missing pidfile permits
a unique match outside a user session via `/proc`. `--pid` explicitly selects
a VMM. Both paths check process identity, PID namespace and a single exact
`anon_inode:kvm-vm` link. The helper checks `KVM_CHECK_EXTENSION` and the
response to `GET` for the invalid handle 0 before modifying rules.

The 72-byte structure uses the 7.3.11 VM ioctl numbers `0xf0` (register),
`0xf1` (unregister) and `0xf2` (get). The applier passes **`vfio_fd=-1`**
because a number staged before startup could identify an unrelated open file.
It keeps the BAR index and offset. `repeat` is bit 0 and `write-passthrough`
is bit 1. Reserved fields are zero.

### Staging, ownership and recovery

* The interface directory defaults to `/run/stealthvm/mmio-emu`. Both
  `manifest.json` and `rule-<handle>.json` contain the blob and are written
  with mode 0600. The control tool locks `.lock`, journals changes and
  restores the old files on a failed publish. Its next command recovers
  interrupted publications. The applier refuses a pending backup.
* `rules` is the complete set to apply. `managed` identifies which unchanged
  files module 39 may replace or delete. The default reset leaves separate
  operator registrations out of the manifest. Setting
  `HOST_MMIO_EMULATION_RESET=false` appends and includes the operator's
  rules too. A missing ownership list is rejected. Running `register` alone
  does not republish a manifest.
* Before touching the VM, the applier checks ownership and path components,
  the schema and directory, unique handles, the managed subset, exact
  rule-file contents, numeric limits, flag names and mask, overlap, decoded
  length and SHA-256. The manifest may contain at most 1,000 rules
  (`NR_IOBUS_DEVS`). Other devices consume slots on the same bus. A
  validation failure rejects the entire set.
* `/run/stealthvm/mmio-applier/vm-PID.json` (0600 in a 0700 directory)
  records boot ID, PID, start time, domain, kernel handles and rule metadata.
  The state and hook log omit response bytes. A staging handle has no meaning
  in the kernel. A repeat apply checks kernel handles with `GET`, retains
  matches and changes only the delta. A new process cannot inherit the old
  process's handles.
* The applier records an interrupted plan before changes, checks readback
  and atomically replaces the state on success. It tries to undo and verify
  known changes on failure. vCPUs may observe intermediate states.
  An uncertain result, including a lost registration handle, leaves recovery
  work for the next run. Treat exit 7 as requiring investigation.
* There is no list ioctl. With missing or interrupted state, recovery checks
  known handles and bounded windows from 1 and after the last recorded handle
  (normally 256 handles each). Identical rules with `vfio_fd=-1` can be adopted. Unrelated
  registrations with identical contents cannot be distinguished. High or
  sparse handles can be missed, and an overlap can still cause `EEXIST`.
  Use one manager per VM. `remove --all` also removes other registrations
  found by this limited scan.

### Hook and operator commands

The hook reads settings as data, selects only the exact `VM_NAME` and leaves
stdout empty to preserve chained XML. Absent, ambiguous or untrusted settings
select no domain. It runs `apply` at `started/begin` and `reconnect/begin`.
At `release/end` it only cleans up state for exited or replaced processes.
It never calls back into libvirt.

By default `fail-safe` logs failures and returns success so a QA fixture
error does not take down the VM. With `fail-closed`, a failed apply at
`started/begin` returns 1 to libvirt. Reconnect and release always return 0
to avoid terminating a running guest or blocking teardown. Inspect
`/var/log/stealthvm/mmio-hook.log` (0600) and verified status. A failed
application can leave old, partial or no rules. The hook cannot guarantee
coverage of the guest's first access.

```sh
tool=/usr/local/sbin/stealthvm-mmio-applier
"$tool" abi
sudo "$tool" check
sudo "$tool" apply --domain qa-mmio --dry-run
sudo "$tool" apply --domain qa-mmio
sudo "$tool" status --domain qa-mmio --verify --json
sudo "$tool" remove --domain qa-mmio
sudo "$tool" cleanup
```

Pass `--interface-dir DIR` or `--state-dir DIR` before the subcommand.
Use `--pid PID` in place of `--domain NAME` for a known VMM. Dry runs and
ordinary status use recorded state. `status --verify` queries the VM.
The global `--timeout` bounds lock and attach waits, not an in-progress ioctl.
Forced termination while the main thread is borrowed can damage the guest.
Debuggers and host access policy may prevent attachment.

| Applier exit | Meaning |
|---|---|
| 0 | Done or no change needed |
| 1 | Validation, path or local I/O failure |
| 2 | Usage error |
| 3 | Missing, ambiguous, exited or unsuitable target |
| 4 | Privilege, attachment or ioctl refusal, or verified rollback |
| 5 | Unsupported platform or kernel ABI |
| 6 | Busy, suspended or timed out waiting for readiness |
| 7 | Incomplete or uncertain result |
| 8 | Status mismatch or unusable staging |

To disable, set `HOST_MMIO_EMULATION=false` and rerun module 39. It removes
its own installation and managed staging. Existing rules last until explicit
removal or VM teardown, including after VFIO device close. Use `remove` before
disabling if immediate removal is required. See the [operator guide](../../docs/r23-host-mmio-emulation.md).

## Known limitations

* **TDX guests (new in 7.3.11)**: do not register rules for them without fixing the
  stock function `tdx_mmio_read()` (`arch/x86/kvm/vmx/tdx.c`) first. It hands all 8
  bytes of an uninitialised variable to the guest, and a rule makes that path
  reachable. A 1/2/4-byte read can then expose host stack bytes if the kernel has
  `CONFIG_INIT_STACK_NONE=y`. Initialising `val` to 0 fixes it. Found by reading the
  source, not by a test.
* **32-bit x86 (also in the v6.6 patch)**: with the option on, `mmio_emu.o` needs
  `__umoddi3` (a 64-bit modulo in `mmio_emu_fill()`), which x86 kernels do not
  provide, so `kvm.ko` cannot link.

## Verification status

From the checkout, set `pristine_tree` to the unmodified Linux 7.3.11 or
7.3.11-arch1 source tree and run the offline gates.

```sh
STEALTHVM_PRISTINE_LINUX="$pristine_tree" bash tests/check-host-mmio-emulation.sh
STEALTHVM_PRISTINE_LINUX="$pristine_tree" bash tests/check-kvm-source-tree.sh
bash tests/check-host-mmio-staging.sh
bash tests/check-host-mmio-applier.sh
```

The first gate checks the model, staging tool, patch symbols, ioctl directions
and numbers, then runs `git apply --check -p1` on copies of the affected files.
Missing prerequisites for the pristine check give exit 77. The source-tree
gate replays all 44 patches on copied files, verifies the host-MMIO hunks at
zero fuzz and repeats the run to check idempotence. The other gates
exercise transactional staging, the compiled UAPI layout, a synthetic process
tree, model-backed ioctls, ordinary child processes, and sandboxed hook and
module operations. Check the output for individually skipped tests.

The patch's original verification notes describe an earlier x86_64 build and
emulated kernel test on `v7.3.11-arch1`. Those are historical kernel results.
This integration pass used the offline gates only. It did not build or boot
the kernel, issue the new ioctls on live KVM, exercise a libvirt daemon, or
verify hardware, VFIO BARs, TDX or other architectures. The separate
`tests/live-host-mmio-applier.py` needs a patched host and tests a small VMM
and optionally QEMU. It does not test libvirt or a physical VFIO device.
