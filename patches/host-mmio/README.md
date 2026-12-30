# patches/host-mmio — in-kernel MMIO read-emulation for VFIO test devices

StealthVM R23 ws2b. Opt-in Linux v6.6 KVM patch that serves deterministic,
reproducible **MMIO read** responses for VFIO-assigned QA test devices, so a
test guest observes a known blob (e.g. a 128/256-byte fixture produced by
another StealthVM workstream) at a bounded guest-physical range.

## Contents

| File | Purpose |
|------|---------|
| `0001-kvm-vfio-mmio-read-emulation.patch` | the kernel patch (apply with `git apply -p1` or `patch -p1`) |
| `README.md` | this file |

Target tree: **pristine Linux v6.6** (`upstream/linux-6.6`). The patch is
self-contained — a single file, applied first (there is only one).

## What it adds

A new opt-in Kconfig symbol **`CONFIG_KVM_VFIO_MMIO_EMU`** (default `n`) gates
everything. When set:

* **UAPI** (`include/uapi/linux/kvm.h`): `struct kvm_mmio_read_emu`, the flags
  `KVM_MMIO_READ_EMU_REPEAT` / `KVM_MMIO_READ_EMU_WRITE_PASSTHROUGH`, and three
  VM ioctls — `KVM_REGISTER_MMIO_READ_EMU` (0xd2), `KVM_UNREGISTER_MMIO_READ_EMU`
  (0xd3), `KVM_GET_MMIO_READ_EMU` (0xd4). 0xd2–0xd4 are unused in pristine v6.6
  (the highest stock KVMIO number is `KVM_S390_ZPCI_OP` = 0xd1).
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
use, so the patch anchors only on real, stable v6.6 symbols.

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

## Build / apply

```sh
# 1) apply against a pristine v6.6 tree
cd <linux-6.6>
git apply -p1 .../patches/host-mmio/0001-kvm-vfio-mmio-read-emulation.patch
#   (or: patch -p1 < .../0001-kvm-vfio-mmio-read-emulation.patch)

# 2) enable the opt-in symbol and build kvm.ko
scripts/config --enable CONFIG_KVM_VFIO_MMIO_EMU
make olddefconfig
make -j"$(nproc)" M=virt/kvm      # plus arch/x86/kvm as usual
```

Userspace control + validation: `scripts/host/mmio_emulation_ctl.py`
(staging/manifest) and `modules/39-host-mmio-emulation.sh` (opt-in,
`HOST_MMIO_EMULATION=true`). The actual `KVM_REGISTER_MMIO_READ_EMU` ioctl is
issued by a privileged applier that holds the KVM VM fd.

## Staging files

Rules live as `rule-<handle>.json` plus `manifest.json` in the interface
directory (default `/run/stealthvm/mmio-emu`).

* Module 39 calls `apply`, which replaces its rules and the manifest **all or
  nothing**. If a step fails, the previous files are put back and the command
  fails. If the process is killed, the next command puts them back. If even that
  is impossible, the error names the `.backup-*` directory with the originals.
* `manifest.json` lists under `managed` the rule files that `apply` wrote.
  `apply` and `clean` (used when the module is disabled) only remove those, and
  only while their content is unchanged. Rules added with `register`, or edited
  by hand, stay; a new rule that overlaps one of them is refused.
* All commands take a lock on the directory, so two of them never pick the same
  handle. `interface_dir` in the manifest is the real, absolute location.
* A manifest from an older version has no `managed` list. The tool cannot tell
  whose rules those are, so it refuses to touch them: check the files, then move
  `manifest.json` and the rules that module 39 wrote out of the directory.

The tool and the offline model check the same limits as the kernel, but they
cannot see a running VM. **A staged rule is not a registered rule**: the kernel
can still refuse it, for example for an invalid `vfio_fd` or an overlap with a rule
that is already registered.

## Verification status

* `git apply --check -p1` against a pristine v6.6 copy: checked by
  `tests/check-host-mmio-emulation.sh`, but only if it finds such a tree
  (`STEALTHVM_PRISTINE_LINUX=<path>` or `reference/linux`; the Makefile must say
  6.6.0 and the files must be unmodified). Without one the test exits 77, which
  means **not verified**, not passed. An earlier run was recorded as a pass.
* Kernel **build / module load / runtime** against a guest: **NOT exercised**
  in this environment (no kernel toolchain, no `/dev/kvm`, no GPU/VFIO hardware).
  Treat the C as source-level reviewed, not runtime-verified.

