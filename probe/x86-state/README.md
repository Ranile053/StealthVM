# StealthVM x86 state probe

Records how a set of x86 instructions and registers behave inside a Linux x86-64
guest, as JSON Lines. Each instruction runs at CPL3 (a userspace tool) and at CPL0
(a kernel module). Faults are caught and recorded, and the result is written next to
what CPUID says about the feature.

The probe only reads CPU state. It is not a benchmark, and it does not decide whether
a guest is right or wrong; the tables below help with that.

**Not yet run on KVM or on real hardware.** See [Validation status](#validation-status).

## Quick start

In the guest, as root:

```sh
bash tools/run-x86-state-probe.sh --output probe.jsonl
```

This builds both parts, records CPL3, loads the module, records CPL0, and unloads it.
To check the file afterwards, on any machine with Python 3:

```sh
python3 tests/validate_output.py probe.jsonl
```

| Records | Needs |
|---|---|
| CPL3 | `bash`, `make`, a C compiler and the Linux UAPI headers. Root is optional, but without it the counter test may be refused and MSRs are not readable. |
| CPL0 | Root, build files for the running kernel (`/lib/modules/$(uname -r)/build`), and a kernel that accepts unsigned modules (Secure Boot usually does not). |

Useful options: `--cpu N` (default 0), `--user-only`, `--no-build`, `--kdir DIR`.

| Exit status | Meaning |
|---|---|
| 0 | All requested records were collected |
| 1 | Error; records are missing or incomplete |
| 2 | Invalid arguments |
| 3 | CPL3 records only; the last record says why |
| 4 | The runner could not unload the module it loaded. Check whether it is still in use before retrying. |

### No compiler in the guest

Build elsewhere, copy `tools/` over, and run with `--no-build`:

```sh
make -C tools user LDFLAGS=-static
make -C tools module KDIR=/path/to/the/guest/kernel/build
```

### By hand

```sh
make -C tools
tools/x86_state_probe_user --cpu 0                                # CPL3 records
insmod tools/x86_state_probe.ko
tools/x86_state_probe_user --cpu 0 --read /proc/x86_state_probe   # CPL0 records
rmmod x86_state_probe
```

Every open of `/proc/x86_state_probe` runs the probes once, on the reader's CPU.

If the module cannot be loaded, `modprobe msr` still lets the userspace tool read the
MSRs as root. Control registers are only available through the module.

## Output

One JSON object per line. Every record starts with `schema`, `source` (`user`,
`kernel` or `runner`), `cpl` (read from CS), `cpu` and `probe`. A field that does not
apply is `null`, never missing. Registers are hex strings, because JSON numbers cannot
hold 64 bits.

The validator requires one complete CPL3 set, a complete CPL0 set only when
`kernel_module.status` is `ok`, one CPU number, and exactly one final runner record.
It rejects duplicate measurements and checks RDPMC targets per source. An
interrupted or failed collection can leave an incomplete file. The validator
checks the recorded data, not whether the cleanup succeeded.

### Fields every instruction has

`<name>` is the instruction or MSR, for example `vmread.status`.

| Field | Meaning |
|---|---|
| `<name>.status` | `ok`: completed. `fault`: raised an exception, which was caught. `unavailable`: not executed. A few probes have more values, listed below. |
| `<name>.fault`, `<name>.vector` | The exception, for example `#GP` and `13` |
| `<name>.signal` | CPL3 only: how the exception arrived. `#UD` is `SIGILL`, `#GP` is `SIGSEGV`. |
| `<name>.reason` | Why the instruction is unavailable |

### Records

| `probe` | Fields |
|---|---|
| `meta` | `meta.kernel_release` |
| `cpuid` | `cpuid.max_basic_leaf`, `cpuid.vendor`; raw `cpuid.1.eax`, `cpuid.1.ecx`, `cpuid.1.edx`, `cpuid.7_0.ebx`, `cpuid.7_0.ecx`, `cpuid.7_0.edx`, `cpuid.0xa.eax`, `cpuid.0xa.ebx`, `cpuid.0xa.ecx`, `cpuid.0xa.edx`; bits `cpuid.1.ecx.vmx`, `cpuid.1.ecx.xsave`, `cpuid.1.ecx.osxsave`, `cpuid.1.ecx.hypervisor`, `cpuid.7_0.ebx.hle`, `cpuid.7_0.ebx.rtm`, `cpuid.7_0.ecx.umip`, `cpuid.7_0.edx.rtm_always_abort`, `cpuid.7_0.edx.tsx_force_abort`, `cpuid.7_0.edx.arch_capabilities` |
| `pmu` | CPUID leaf 0xA decoded: `pmu.version`, `pmu.gp_count`, `pmu.gp_width`, `pmu.gp_value_mask`, `pmu.fixed_count`, `pmu.fixed_width`, `pmu.fixed_value_mask`, `pmu.fixed_counter_mask` (which fixed counters exist). `pmu.sysfs_rdpmc_policy` is the kernel's setting for RDPMC at CPL3: 0 never, 1 only while a process has a perf event mapped (default), 2 always; only the CPL3 tool reads it, and only as root. |
| `mov_cr0`, `mov_cr3`, `mov_cr4` | The value under the same name, and `mov_cr4.pce`, `mov_cr4.umip`, `mov_cr4.vmxe`, `mov_cr4.osxsave` |
| `sidt`, `sgdt` | `sidt.base`, `sidt.limit`, `sgdt.base`, `sgdt.limit`; `sidt.umip_dummy` and `sgdt.umip_dummy` are true when the kernel emulated the instruction (see UMIP below) |
| `sldt`, `str`, `smsw` | `sldt.selector`, `str.selector`, `smsw.value`, `smsw.matches_cr0` |
| `xgetbv` | `xgetbv.ecx` (always 0, for XCR0), `xgetbv.eax`, `xgetbv.edx`, and the two CPUID preconditions |
| `rdpmc` | One record per `rdpmc.target`: `gp0`, `fixed0`, each of `fixed1` through `fixed7` listed in `pmu.fixed_counter_mask`, `invalid` (a counter that cannot exist, expected to fault), and `event`. Fields: `rdpmc.ecx`, `rdpmc.enumerated`, `rdpmc.value`, `mov_cr4.pce`. |
| `rdpmc`, target `event` | A counter that perf set up for `rdpmc.event`, read before and after a loop: `rdpmc.first`, `rdpmc.second`, `rdpmc.delta`, `rdpmc.loop_instructions`. `rdpmc.errno` is set if perf refused. |
| `vmread` | `vmread.field` (VM-instruction error), `vmread.value`, `vmread.cf`, `vmread.zf`, `cpuid.1.ecx.vmx`, `mov_cr4.vmxe`. Extra statuses: `vmfail_invalid` (no current VMCS) and `vmfail_valid`. |
| `ia32_arch_capabilities`, `ia32_tsx_ctrl`, `tsx_force_abort`, `ia32_fixed_ctr_ctrl`, `ia32_perf_global_ctrl` | `<msr>.index`, `<msr>.enumerated`, `<msr>.value`; also `ia32_tsx_ctrl.rtm_disable`, `ia32_tsx_ctrl.tsx_cpuid_clear` |
| `xbegin` | Up to 256 empty transactions: `xbegin.attempts`, `xbegin.commits`, `xbegin.aborts`, `xbegin.first_abort_eax`, `xbegin.last_abort_eax`. Extra statuses: `aborted` (none committed) and `no_transaction` (XBEGIN completed but XEND faulted). `xend.*` is the XEND that commits (`not_reached` if none did); `xend_outside.*` is an XEND with no transaction open. The relevant CPUID bits, `ia32_tsx_ctrl.enumerated` and `ia32_tsx_ctrl.rtm_disable` are repeated here. Summary: `rtm.assessment`, `rtm.cpuid_matches_execution`. |
| `kernel_module` | `kernel_module.status` (`ok` or `unavailable`) and `kernel_module.reason` describe collection. `kernel_module.cleanup` reports `unloaded`, `failed`, `preexisting` (left loaded) or `not_loaded`. Older v1 records without this field give no cleanup evidence. |

Nothing is skipped because CPUID says it is absent, so a mismatch shows up as, for
example, `rdpmc.enumerated` true with status `fault`.

`mov_cr3`, `sgdt.base`, counter values and transaction counts change between runs.
Leave them out when comparing two files.

## Expected on native Linux 6.6

| Probe | CPL0 | CPL3 |
|---|---|---|
| `mov_cr0` | `0x80050033` | Never executed: `requires_cpl0` |
| `mov_cr3`, `mov_cr4` | `ok`; the value depends on the process and CPU | Never executed: `requires_cpl0` |
| `sidt` | Base `0xfffffe0000000000`, limit `0x0fff` | Same, or the UMIP value |
| `sgdt` | A per-CPU base, randomised at boot; limit `0x007f` | Same, or the UMIP value |
| `sldt` | `0x0000`, unless the process has an LDT | Same |
| `str` | `0x0040` | Same |
| `smsw` | `0x0033`, the low 16 bits of CR0 | Same |
| `xgetbv` | `ok` if `cpuid.1.ecx.osxsave`, otherwise `#UD` | Same |
| `rdpmc`, existing counter | `ok` | `#GP` while CR4.PCE is clear, which is the default |
| `rdpmc`, `invalid` | `#GP` | `#GP` |
| `rdpmc`, `event` | `ok`; delta a little above `rdpmc.loop_instructions` | Same |
| `vmread` | `#UD` outside VMX operation. With KVM active on that CPU: `ok` or `vmfail_invalid`. | `#UD`, or `#GP` with KVM active |
| MSRs | `ok` if enumerated, otherwise `#GP` | `no_msr_device_access`, or as CPL0 with the `msr` driver and root |
| `xbegin` | See the RTM table | Same as CPL0 |
| `xend_outside` | `#GP` with RTM, `#UD` without | Same as CPL0 |

AMD CPUs do not define CPUID leaf 0xA, so `pmu.version` is 0 and `rdpmc.enumerated` is
`null` there. They have no fixed counters and no VMX; use the `gp0` and `event` targets.

**UMIP.** With UMIP on, SGDT, SIDT, SLDT, STR and SMSW raise `#GP` at CPL3, but Linux
catches it and returns fixed values, so the status is still `ok`. The bases are then
`0xfffffffffffe0000` (GDT) and `0xffffffffffff0000` (IDT) with limit 0. If
`sidt.umip_dummy` is true, read all five CPL3 results as the kernel's, not the CPU's.
CPL0 results are never affected.

## Reading the results under KVM

These follow from the KVM sources in Linux 6.6; the first three describe Intel hosts.

- **`rdpmc` faults with `#GP` everywhere, `event` unavailable:** the guest has no
  virtual PMU (`pmu.version` 0). KVM also injects `#GP` for a counter that does not
  exist, and at CPL3 while CR4.PCE is clear.
- **`vmread` is `#UD` although `cpuid.1.ecx.vmx` is true:** normal until something in
  the guest, such as its own KVM, has executed VMXON on that CPU.
- **`ia32_tsx_ctrl` is KVM's copy for this guest.** It reads with `#GP` unless
  IA32_ARCH_CAPABILITIES lists it. On a host booted with `tsx=off`, `rtm_disable` can
  be false while every transaction aborts.
- **An MSR has `enumerated` false but status `ok`:** the host probably runs with
  `kvm.ignore_msrs=1`, and the value means nothing.

| `rtm.assessment` | Usual cause |
|---|---|
| `enumerated_and_commits` | RTM works as advertised |
| `enumerated_but_always_aborts` | CPUID offers RTM but it is switched off, by the host or by `rtm_disable` |
| `enumerated_but_faults` | The guest CPU model offers RTM on hardware without it: a configuration error |
| `not_enumerated_and_faults` | No RTM. Normal. |
| `not_enumerated_and_always_aborts` | RTM is hidden and disabled through IA32_TSX_CTRL. Normal. |
| `not_enumerated_but_commits` | RTM is only hidden. XBEGIN cannot be intercepted, so it still runs on a CPU that has no IA32_TSX_CTRL to disable it. |

`rtm.cpuid_matches_execution` is true when CPUID offers RTM and a transaction
committed, or when it does not and none did.

### Reasons

| Reason | Meaning |
|---|---|
| `requires_cpl0` | A control register, asked for at CPL3 |
| `no_msr_device_access` | `/dev/cpu/N/msr` is missing or not permitted |
| `msr_device_eio` | The `msr` driver's RDMSR faulted (it does not report the vector) |
| `msr_device_read_failed` | The `msr` device failed in another way |
| `perf_event_open_failed`, `perf_event_create_failed` | perf refused the event; see `rdpmc.errno`. 2 (ENOENT) means there is no usable PMU, 1 or 13 a permission problem. |
| `perf_mmap_failed` | The perf event could not be mapped |
| `user_rdpmc_not_allowed` | The kernel's policy forbids RDPMC at CPL3 |
| `event_not_on_counter` | perf accepted the event but had no free counter |
| `user_only_requested`, `not_root` | The runner did not try to load the module |
| `no_kernel_build_dir`, `module_build_failed` | The module could not be built |
| `no_module_file`, `insmod_failed` | The module could not be loaded |

## Safety

- The module changes no control register, MSR or VMCS field. For RDPMC it asks perf for
  one counter and releases it again.
- Every probed instruction has a recovery entry. At CPL3, a fault anywhere else still
  ends the process normally.
- **Do not run it with kgdb attached.** The kernel offers an in-kernel `#UD` to the
  debugger before recovering from it, so the expected faults would stop the machine.
- Loading the module taints the kernel as out-of-tree and unsigned. With UMIP on, the
  CPL3 tool also causes `umip:` lines in the kernel log. Both are expected.
- `mov_cr3` and the descriptor-table bases are kernel addresses. The `/proc` file is
  readable by root only, and `--output` creates its file with mode 0600.
- Not recorded: hostname, network or DMI data, the CPU brand string, and CPUID.1:EBX,
  which contains the APIC ID.

## Validation status

| | Status |
|---|---|
| Module build | Built with the stock build system of Linux 6.6.142 (Alpine `linux-virt`, GCC 13.2, `W=1`, objtool): no warnings |
| Userspace build | GCC 13.2 with musl, and clang 20 with glibc and musl: no warnings |
| Load, run, unload | Run on that kernel under **QEMU TCG emulation**, with five CPU models. Recovery from `#UD` and `#GP` worked at both privilege levels; at CPL0, `#GP` was only seen in a test module built from the same header. |
| KVM guest, bare metal | **Not run.** No KVM host was available. |

TCG has no PMU, RTM or VMX. It raises `#UD` for RDPMC at CPL0 and returns 0 for unknown
MSRs, which KVM and real CPUs do not. The following have therefore **never run on real
hardware**. They were only exercised in that guest with a temporary test module (not
included here) that emulated the instructions and gave perf a stand-in counter:

- RDPMC returning a value, including the whole `event` measurement
- transactions that start, commit or abort
- VMREAD completing instead of faulting

MSRs with real contents have not been seen at all. Check these four first on the first
KVM run. TCG results are not a reference for KVM.

`python3 tests/run_tests.py` runs the checks that need neither Linux nor special
hardware.
