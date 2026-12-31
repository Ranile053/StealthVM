# patches/kvm/

Kernel-side patches StealthVM stages into the module 08 KVM source tree.

Target kernel: Linux 7.3.11 (Arch `7.3.11-arch1-2`). The series is 7.3.11-only;
older Linux 6.6 trees are no longer a supported apply target.

## R5.1
- `mtrr-shaping.patch`     - MTRR / PAT / SMRR shaping.
- `smm-latency.patch`      - SMM entry/exit latency mixture.
- `pmu-lbr.patch`          - PMU / LBR / PERF_CAPS / PLATFORM_INFO shaping, and
                              fixed counter 3 on request (see "Fixed counter 3").

## R6.1
- `hv-msr-shape.patch`     - Hyper-V enlightenment MSR + CPUID TLFS v5 shaping
                              with per-seed hypercall page assembly.
                              All new behavior gated on kvm.stealthvm_hv_enable=1.
                              Module params stealthvm_hv_partition_salt (0600)
                              and stealthvm_hv_seed (0400) are populated at
                              boot by stealthvm-hv-salt.service, not via
                              /etc/modprobe.d (which is world-readable).

## R7.1
- `rdtsc-flatten.patch`    - RDTSC bimodal jitter flattening. Subtracts
                              host VMEXIT cost from vcpu->arch.l1_tsc_offset
                              on NATURAL exits only; preserves WRMSR(IA32_TSC);
                              RDMSR(IA32_TSC)==X invariant via 2-exit shadow
                              window. Vendor-neutral (VMX + SVM common MSR
                              dispatcher). Gated on kvm.stealthvm_rdtsc_hide_vmexit.
- `tsc-deadline-latency.patch` - WRMSR(0x6E0) arm latency (ndelay in process
                              context) + apic_timer_fn fire latency via
                              VMX preemption-timer slack (NEVER busy-waits
                              in hardirq). Params: stealthvm_tsc_deadline_arm_cycles,
                              stealthvm_tsc_deadline_fire_ns.
- `hv-persona-full.patch`  - Hyper-V complete persona: HvCallGetVpIndexFromApicId,
                              VP_ASSIST_PAGE (0x40000073) full layout,
                              TIME_REF_COUNT (0x40000020) per-VM partition
                              anchor, HvCallSendSyntheticClusterIpi latency,
                              TLFS v8 CPUID 0x40000080-5 override, sgdt
                              self-check in hypercall stub. All VP index
                              sources routed through R6.1 shape_vp_index.
                              Partition anchor seeded per-VM from SHA256
                              (seed|uuid|bootid), not host boot time.

## R8.1
- `preempt-timer-latency.patch`   - VMX preempt-timer VMEXIT (52) + nested handler
                                     fire-latency shaping. Calls stealthvm_tsc_deadline_fire_delay
                                     from R7.1 at handle_preemption_timer /
                                     nested_vmx_preemption_timer_vmexit — closes the gap
                                     where R7.1 fire-shaping only ran on apic_timer_fn
                                     path (which is bypassed when VMX preempt-timer is
                                     primary). Per-vcpu split L1/L2 slack slots.
- `tsc-adjust-multisocket.patch`  - REMOVED in R23. The per-socket
                                     IA32_TSC_ADJUST (0x3B) seed was dead and unsound:
                                     (1) no install path ever passed the seeds to the
                                     kvm.ko module param stealthvm_tsc_adjust_socket (the
                                     modules/16 tsc-adjust.env was produced but never
                                     consumed by the kernel), so the default single
                                     socket always read 0; and (2) it assigned the
                                     ia32_tsc_adjust_msr SHADOW at first vcpu_load without
                                     the matching TSC-offset adjustment, so RDMSR(0x3B)
                                     and RDTSC would disagree -- the opposite of the
                                     architectural invariant. Upstream TSC_ADJUST is
                                     already faithful (a guest WRMSR calls
                                     adjust_tsc_offset_guest() and stores the written
                                     value; RDMSR returns it; a single-socket KVM guest
                                     reads 0) and is preserved as-is. See
                                     tests/msr-arch-fidelity-model.py (tsc_adjust model).
- `stealthvm-uuid-ioctl.patch`    - KVM_SET_STEALTHVM_VM_UUID (per-VM, one-shot EBUSY) +
                                     KVM_QUEUE_STEALTHVM_VM_UUID (/dev/kvm level, 32-slot
                                     pending queue, 60s TTL, keyed by {euid, session_vnr}).
                                     libvirt hook fires at prepare/begin BEFORE QEMU fork;
                                     next KVM_CREATE_VM by same credentials pops the UUID.
                                     Closes hv-persona-full build failure (undefined
                                     stealthvm_vm_uuid reference) and the shared-anchor
                                     fingerprint (every VM gets a unique partition anchor).
                                     Includes stealthvm_derive_salt() with HKDF-shaped
                                     domain separation ("partition-anchor-v1" vs
                                     "vp-index-v1" vs "rdtsc-jitter-v1" vs "tsc-adjust-v1").
- `msr-gp-shaping.patch`          - MSR #GP shaping: HW whitelist + model-specific extensions
                                     (SKX/ICX/ADL/RPL/SPR/CFL). Replaces ignore_msrs=1
                                     silent-zero with selective #GP for MSRs real HW throws
                                     #GP on; retains silent-zero only for allowlisted MSRs.
                                     Plausible return values (RAPL_POWER_UNIT per silicon,
                                     UCODE_REV per family, monotonic energy counters
                                     seeded from stealthvm_vm_uuid). Strict no-op when
                                     stealthvm_msr_gp_shaping=0 (default).

## R23.1
- `cpuid-timing-passthrough.patch` - forward host CPUID basic timing-info
                              leaves 0x15 (TSC / core-crystal clock) and 0x16
                              (processor base/max/bus MHz) to a KVM
                              host-passthrough guest at the final emulation
                              boundary (kvm_cpuid()).  Runs ONLY when no
                              explicit guest entry exists for the leaf
                              (an explicit entry always wins); bounded by the
                              guest max basic leaf (CPUID.0:EAX) and by actual
                              host support (never fabricates a value when the
                              host lacks the leaf).  Gated on the kvm.ko param
                              cpuid_timing_passthrough (default 0 = strict
                              upstream).  Storage in
                              arch/x86/kvm/stealthvm_params.c; consumer in
                              arch/x86/kvm/cpuid.c.  Activated through
                              /etc/modprobe.d/kvm-stealthvm-cpuid16.conf, which
                              modules/08 writes only after a
                              STEALTHVM_KVM_BUILD=1 build + install succeeded and
                              CPUID_TIMING_PASSTHROUGH=true.  A patch-only run
                              never writes it: a stock kvm.ko has no such param.
- `feature-control-init.patch` - present a firmware-like initial value for Intel
                              IA32_FEATURE_CONTROL (MSR 0x3A) instead of the raw
                              VMX reset value 0.  Seeds FEAT_CTL_LOCKED (plus
                              FEAT_CTL_VMX_ENABLED_OUTSIDE_SMX iff nested VMX is
                              exposed, exactly VMXON_NEEDED_FEATURES) at the
                              earliest point guest VMX exposure is known
                              (vmx_vcpu_after_set_cpuid), and re-arms it after the
                              host-initiated reset write of 0 that QEMU sends for
                              a VMX-exposed guest (so nested VMXON keeps working).
                              Idempotent (only while 0x3A==0), fail-closed (stays
                              at upstream 0 if SGX/SGX-LC/LMCE are exposed). Guest
                              post-lock WRMSR keeps upstream #GP; host-initiated
                              migration writes preserved; AMD unaffected (no
                              0x3A).  Gated on the kvm.ko param
                              feature_control_init (default 0 = strict upstream).
                              Storage in arch/x86/kvm/stealthvm_params.c; consumer
                              in arch/x86/kvm/vmx/vmx.c.  Activated through
                              /etc/modprobe.d/kvm-stealthvm-feature-control.conf,
                              which modules/08 writes only after a
                              STEALTHVM_KVM_BUILD=1 build + install succeeded and
                              FEATURE_CONTROL_INIT=true.  A patch-only run never
                              writes it: a stock kvm.ko has no such param.
- `invd-wbinvd-fidelity.patch` - make a guest INVD/WBINVD perform a REAL,
                              host-safe cache writeback+invalidate
                              (wbinvd_on_all_cpus()) instead of upstream's NOP
                              (INVD) / noncoherent-DMA-only flush (WBINVD), so an
                              ordinary VM's cache is actually invalidated.
                              NEVER issues raw invd() (that would drop the host's
                              dirty lines); an INVD is approximated as
                              writeback+invalidate with the residual difference
                              documented.  Sets the per-vCPU
                              stealthvm_rdtsc_special_exit flag (added by
                              rdtsc-flatten.patch) so the RDTSC compensation
                              leaves the real flush cost in the guest TSC instead
                              of folding WBINVD to the ~32-cycle vmexit budget.
                              Covers VMX + SVM via the common
                              kvm_emulate_invd()/kvm_emulate_wbinvd_noskip()
                              helpers; no double-flush (the emulator path also
                              goes through _noskip()).  Gated on the kvm.ko param
                              stealthvm_cache_fidelity (default 0 = strict
                              upstream); file-static in arch/x86/kvm/x86.c
                              (consumed only there, sibling rdtsc-flatten
                              convention).  Activated via module 19's
                              modprobe.d/sysfs path (KVM_PATCH gate,
                              STEALTHVM_CACHE_FIDELITY=true).  Apply AFTER
                              rdtsc-flatten (needs its struct field + the
                              <linux/moduleparam.h> include).
- `vmcall-fallback-ud.patch` - make an unrecognized VMCALL (Intel) / VMMCALL
                              (AMD) raise #UD -- as on bare metal, where the
                              instruction #UDs unless the CPU runs as a VMX/SVM
                              guest -- instead of upstream's -ENOSYS + RIP
                              advance, BUT only on the -ENOSYS fallback and only
                              when the guest has no hypercall backend advertised:
                              Xen and Hyper-V are excluded by kvm_emulate_hypercall()'s
                              early returns, and the KVM PV path is gated on
                              vcpu->arch.kvm_cpuid.base==0 (no KVMKVMKVM CPUID
                              signature). A guest that IS shown a KVM PV interface
                              keeps the upstream -ENOSYS contract (strict no-op).
                              Vendor-neutral: the one common handler serves both
                              EXIT_REASON_VMCALL and SVM_EXIT_VMMCALL. Delivers the
                              fault with kvm_queue_exception(UD_VECTOR)+return 1
                              (no RIP advance, not counted as a hypercall), exactly
                              like kvm_handle_invalid_op(). Gated on the kvm.ko
                              param stealthvm_vmcall_fallback_ud (default 0 = strict
                              upstream); file-static in arch/x86/kvm/x86.c (sibling
                              rdtsc-flatten / invd-wbinvd convention). No apply-order
                              dependency (x86.c already includes <linux/moduleparam.h>
                              and the hypercall region is untouched by other patches).
                              Activated via module 08's modprobe.d path
                              (/etc/modprobe.d/kvm-stealthvm-vmcall.conf, KVM_PATCH +
                              STEALTHVM_KVM_BUILD=1 gate, STEALTHVM_VMCALL_FALLBACK_UD=true).
- `svm-msr-fidelity.patch`   - AMD (kvm_amd.ko / svm.c) guest MSR read/write
                              fidelity for two architectural MSRs, each behind a
                              file-static knob defaulting to 0 (upstream when off):
                              * VM_CR (0xC0010114): svm_get_msr() returns the raw
                                nested.vm_cr_msr (0 at reset = "SVM present,
                                unlocked"), which contradicts a guest shown NO SVM
                                in CPUID (default nested=0). With vm_cr_fidelity=1 a
                                GUEST read OR-s in SVM_LOCK (SVM present) or
                                SVM_LOCK|SVM_DIS (SVM hidden) so VM_CR never
                                advertises a capability the guest CPUID denies;
                                host-initiated reads (migration) keep the raw value,
                                and svm_set_vm_cr() lock semantics are untouched.
                              * IA32_DEBUGCTL (0x1D9): when LBR virtualization is
                                off (!lbrv) upstream svm_set_msr() silently drops the
                                write so RDMSR no longer round-trips. With
                                debugctl_fidelity=1 the !lbrv path validates reserved
                                bits (DEBUGCTL_RESERVED_BITS -> #GP) and keeps the
                                written value in a per-vCPU shadow that RDMSR returns,
                                WITHOUT touching save.dbgctl (no real LBR hw enable).
                                lbrv=on path unchanged; Intel already round-trips via
                                the VMCS, so this patch is AMD-only.
                              File-static knobs in svm.c (single-TU convention, like
                              vmcall/invd); no stealthvm_params.c/header entry. Applies
                              to pristine svm.c/svm.h regions (not touched by other
                              patches). Activated via module 08's modprobe.d path
                              (/etc/modprobe.d/kvm-stealthvm-svm-msr.conf, options
                              kvm_amd; KVM_PATCH + STEALTHVM_KVM_BUILD=1 gate,
                              STEALTHVM_SVM_MSR_FIDELITY=true). Inert on an Intel host
                              (kvm_amd not loaded). NB: the amd-msr-corpus shim does
                              NOT handle VM_CR despite its 0xC001xxxx range comment --
                              VM_CR is handled by svm_{set,get}_msr upstream and never
                              reaches that shim.
- `intel-debugctl-fidelity.patch` - Intel VMX (kvm-intel.ko / vmx.c) counterpart
                              of svm-msr-fidelity's AMD DEBUGCTL shadow, for
                              IA32_DEBUGCTL (0x1D9). Upstream vmx_set_msr() clears
                              BTF|LBR from the value written to GUEST_IA32_DEBUGCTL
                              whenever they are unsupported (BTF is NEVER in
                              vmx_get_supported_debugctl(); LBR only when guest LBR
                              is genuinely enabled), and vmx_get_msr() returns the
                              raw VMCS field -- so a guest WRMSR(0x1D9,3) reads back
                              0 with no #GP. With the gated kvm_intel
                              debugctl_fidelity knob (default 0 = strict upstream) a
                              per-vCPU shadow (struct vcpu_vmx.stealthvm_debugctl_shadow,
                              reset 0) holds the full guest-written value for RDMSR,
                              while only the hw-supported subset reaches the VMCS:
                              BTF is always masked out and LBR/FREEZE_LBRS_ON_PMI
                              reach hardware only when LBR is genuinely enabled -- so
                              no BTF or unsupported-LBR ever touches real hardware
                              and no LBR perf event is armed merely for read-back.
                              Writes of BTF/LBR alone no longer #GP and read back
                              through the shadow; any OTHER unsupported/reserved bit
                              keeps the upstream #GP. All guest-visible
                              GUEST_IA32_DEBUGCTL accesses route through
                              vmx_guest_debugctl_{read,write}() (vmx.c), including the
                              nested prepare_vmcs02 / pre_vmenter save / L2->L1 exit
                              paths and the pmu_intel legacy LBR-freeze, so nested /
                              migration and intel_pmu_lbr_is_enabled stay coherent and
                              a real-LBR guest keeps LBR (no regression). host-initiated
                              GET/SET carry the shadow (migration-safe). The knob is
                              file-static in vmx.c (single-module convention; only the
                              two helpers are non-static, shared via vmx.h); no
                              stealthvm_params.c/header symbol, no EXPORT. Intel-only
                              (AMD uses svm-msr-fidelity). Applies to pristine vmx.c/
                              vmx.h/nested.c/pmu_intel.c regions not touched by other
                              patches. Activated via module 08's modprobe.d path
                              (/etc/modprobe.d/kvm-stealthvm-intel-debugctl.conf,
                              options kvm_intel; KVM_PATCH + STEALTHVM_KVM_BUILD=1
                              gate, STEALTHVM_INTEL_DEBUGCTL_FIDELITY=true).

## Apply order
`modules/08-kvm-patch.sh` applies the full series in this explicit
dependency order (the `priority` array in `apply_r1_r12_patches()`). It is
NOT filename/alphabetical order: R23 tree-repair corrected an alpha-glob
pass that hard-failed `hv-crash-ctl` (sorts before its base
`hv-persona-full`) and `nested-vmx-msr-mask-spr` (the `-spr` suffix sorts
before its base `-mask.patch`) against pristine Linux 7.3.11.

1.  kconfig-hv-stealth            (Kconfig gate + Makefile wiring)
2.  00-stealthvm-params-def       (single-source-of-truth extern TU + header)
3.  hv-nested-fastpath-xmm        (R12 D1a)
4.  hv-evmcs-trace-counter        (R12 D1b)
5.  hv-directhypercall-toggle     (R12 D1c)
6.  hv-enlighten-vmentry-mode     (R12 D1d)
7.  hv-amd-nested-enlightened-tlb (R12 D1e)
8.  mtrr-shaping
9.  smm-latency
10. pmu-lbr
11. hv-msr-shape
12. rdtsc-flatten
13. tsc-deadline-latency
14. hv-persona-full               (after hv-msr-shape)
15. hv-reference-tsc              (adds kvm_hv ref-tsc fields; before crash-ctl)
16. hv-cpuid-40000005-6           (after hv-persona-full)
17. hv-crash-ctl                  (after hv-persona-full + hv-reference-tsc)
18. hv-stimer-defaults            (after hv-msr-shape)
19. hv-synic-simp-siefp           (after hv-persona-full)
20. preempt-timer-latency
    (tsc-adjust-multisocket REMOVED in R23 — was #21; dead + unsound, see entry above)
21. stealthvm-uuid-ioctl
22. msr-gp-shaping
23. amd-rapl                      (depends on msr-gp-shaping)
24. amd-cppc                      (after amd-rapl)
25. amd-microcode-version         (after hv-persona-full)
26. amd-cpuid-persona
27. amd-msr-corpus
28. anchor-migration
29. fastpath-preempt-timer
30. nested-vmx-msr-mask           (R9 D1 base)
31. nested-vmx-msr-mask-spr       (after nested-vmx-msr-mask)
32. nested-vmx-preempt-disable    (after nested-vmx-msr-mask)
33. perf-msrs-gp-shaping          (R23: dead/non-compiling FEATURE_CONTROL 0x3A case removed)
34. sidechan-msrs
35. tsx-ctrl-write-shadow         (before mcu-opt-ctrl-shadow)
36. mcu-opt-ctrl-shadow           (depends on sidechan-msrs + tsx-ctrl-write-shadow)
37. cpuid-timing-passthrough      (R23; extends 00-stealthvm-params-def TU, pristine cpuid.c)
38. feature-control-init          (R23; after cpuid-timing-passthrough — appends 00-stealthvm-params-def TU tail; pristine vmx.c regions)
39. invd-wbinvd-fidelity          (R23; after rdtsc-flatten — needs stealthvm_rdtsc_special_exit + moduleparam.h)
40. vmcall-fallback-ud            (R23; independent — pristine kvm_emulate_hypercall() region, no dep)
41. svm-msr-fidelity              (R23; AMD VM_CR 0xC0010114 + IA32_DEBUGCTL 0x1D9 svm.c fidelity, pristine regions)
42. intel-debugctl-fidelity     (R23; Intel VMX IA32_DEBUGCTL 0x1D9 read-back shadow, pristine vmx/* regions; independent of svm-msr-fidelity)
43. 7.3.11-kvm-port-fixes       (Linux 7.3.11 compile/API fixes: msrs.c/perf/tracepoint exports, HV call-block placement, initcall wiring, KVM helper renames, exported-helper prototypes)

44. host-mmio-read-emulation    (opt-in MMIO read fixtures for VFIO test devices)

The [host-MMIO patch](host-mmio-read-emulation.patch) follows the port fixes
to keep the first 43 entries in place. Its UAPI block precedes
`KVM_PRE_FAULT_MEMORY` so the earlier Hyper-V additions at the end of
`linux/kvm.h` leave its context intact. Module 39 stages rules separately.

## Module parameters: single source of truth, naming policy, static gates (F1/F2)

`include/linux/stealthvm-params.h` + `arch/x86/kvm/stealthvm_params.c`
(`00-stealthvm-params-def.patch`) are the single source of truth for KVM-owned
module parameters. Two static gates keep that registry honest:

**F1 -- no dead knobs (`tests/check-kvm-symbol-collisions.sh`, invariant S7).**
A header-exported symbol that is registered as a `module_param*()` MUST be read
by at least one patch; otherwise it is a silent no-op knob (sysfs exists, but
setting it does nothing). S7 failed CI for these orphans, now fixed:

| Removed / rewired knob | Resolution |
|------------------------|------------|
| `stealthvm_amd_rapl_tdp_w` (watts, dead) | removed from the header + SSOT TU. AMD RAPL package TDP stays the one live knob `stealthvm_amd_rapl_tdp_uw` (**microwatts**), which `amd-rapl.patch` already defines and consumes file-static. One name, one unit -- no W↔µW 10⁶ drift. It is deliberately NOT re-homed to the SSOT (that would drop the prefix): the operator path (`stealthvm.conf.example` `STEALTHVM_AMD_RAPL_TDP_UW` -> module 38) writes the exact prefixed sysfs node `stealthvm_amd_rapl_tdp_uw`, so it is tracked as a legacy-prefixed knob (F2) instead. |
| `stealthvm_amd_microcode_enable` (file-static, prefixed) | removed; `amd-microcode-version.patch` now consumes the header knob `stealthvm_amd_microcode` (sysfs `amd_microcode`), so the formerly dead header knob is live. |
| `stealthvm_intel_msr_ignore` | removed (declared + exported + `module_param`'d, implemented nowhere). |
| `stealthvm_amd_rapl_taskspec` | removed (unimplemented). |
| `stealthvm_amd_rapl_canonical` | removed (unimplemented). |
| `stealthvm_persona_ccds` | removed (the `cpuid.c` persona synthesis reads `cores_per_ccd`/`cores`/`threads`, never a CCD count; the QEMU-ACPI side has its own `STEALTHVM_AMD_CCD_COUNT`). |

The F5 phantom HV externs (`stealthvm_hv_nested_hypercalls`, `…_nested_debug`,
`…_direct_synic`, `…_vp_assist_nested_ctrl`, `stealthvm_hv_evmcs_v2`) -- EXPORT-only
zero-init storage with no consumer -- were removed from both the header and the
TU along with their orphan `STEALTHVM_HV_DIRECT_SYNIC_BIT` /
`HV_VP_ASSIST_NESTED_CTRL_OFFSET` defines.

**F2 -- sysfs naming policy (`tests/check-kvm-param-naming-policy.sh`).**
The R12.1 "drop the `stealthvm_` prefix" rule is applied to SSOT-owned knobs and
the R23-era standalone knobs, but **not** to the 61 legacy per-feature knobs
that predate it (they are consumed by name by module 08/17/19, modprobe.d
fragments, tests and `stealthvm.conf.example`, so a blanket rename is a separate
workstream). The anti-fingerprint carve-out is therefore **partial**, which the
header now states truthfully. The legacy set is frozen in
`tests/kvm-legacy-prefixed-params.txt`; the gate enforces: SSOT knobs must be
unprefixed (INV-A), no new prefixed param outside the frozen list (INV-B), and
the list may only shrink (INV-C). Deliberately-unconsumed knobs (none today)
go in `tests/kvm-unconsumed-param-allowlist.txt`.

## Fixed counter 3 (pmu-lbr.patch)
Stock 7.3.11 KVM backs three fixed counters. When `stealthvm_pmu_fixed_counters` is
above 3 (`STEALTHVM_PMU_FIXED_COUNTERS`, or the icx-sp / spr-sp profile), the
patched KVM also backs counter 3, TOPDOWN.SLOTS: MSR 0x30C, RDPMC 0x40000003, its
control, global and overflow bits, and its PMI. The host must be an Intel CPU with
PMU v5+ that lists the counter in CPUID 0xA.ECX. On any other host an Intel guest
sees three and dmesg has a warning. AMD guests and VMs without a vPMU never get it.

- PERF_METRICS (MSR 0x329) is not emulated, so `topdown-*` events do not work in
  the guest. Clear bit 15 of `STEALTHVM_PERF_CAPS`, which the example config sets:
  with it a Linux guest cannot enable any counter, however many there are.
- A logical CPU has one counter 3. While a host event is using it, the guest's
  counter stays at 0.
- Hosts that migrate VMs to each other need the same parameter value.
- Module 08 refuses a kernel tree that carries an earlier `pmu-lbr.patch`. Unpack
  the kernel source again.
- `tests/test-pmu-fixed-counters.sh` runs the patched KVM code against a model of
  perf. Building and loading the modules, and RDPMC in a KVM guest, are untested.

To check it in a Linux guest: `perf stat -e cpu/event=0x00,umask=0x4/ true`.

## Build
The default install does not patch, build or load KVM: `install.sh --full` (menu
item 1) runs modules 01, 02, 03, 05, 06 and 07. Module 08 is a separate step, menu
item 9 or `install.sh --module 08-kvm-patch.sh`. With the shipped settings
(`KVM_PATCH="true"` and `STEALTHVM_KVM_BUILD="1"` in `stealthvm.conf.example`) it
patches the kernel tree, builds the modules and installs them. With
`STEALTHVM_KVM_BUILD=0` it only patches.

- **The tree is configured from the running kernel** before each build:
  - `.config` from `/proc/config.gz`, else the build tree's `.config` (same release),
    else `/boot/config-$(uname -r)`, with `CONFIG_KVM_HYPERV_STEALTH` on and
    `CONFIG_RUST` and `CONFIG_LOCALVERSION_AUTO` off. The tree that module 08
    unpacked is seeded anew every time. Another tree keeps its own `.config`. One
    that module 08 wrote there (recorded in `stealthvm-config.sha256`) and that you
    have not changed since is seeded anew too.
  - `Module.symvers` from `/lib/modules/$(uname -r)/build`, then `modules_prepare`
    with the `LOCALVERSION` that makes the release `uname -r`.

  Nothing is built if the running kernel's config or symbols are missing, if the
  gate, a KVM module option or module BTF would be dropped, or if the release does
  not match. There is no fallback to a defconfig.

  The running kernel's own build tree is never reconfigured, since DKMS builds
  against it. If it holds the KVM sources, it is built only if it is already
  prepared with `CONFIG_KVM=m` and the gate on. Otherwise copy the sources and name
  the copy with `STEALTHVM_KERNEL_SRC`.
- **Only a complete set is installed:** `kvm.ko` and the vendor module of the host
  CPU (`kvm-intel.ko` or `kvm-amd.ko`), all from one build. Module 08 first deletes
  the modules and objects that earlier builds left in the tree (an `M=` build does not
  recompile when only `.config` changed), then records what the build made,
  with hashes, in `arch/x86/kvm/stealthvm-kvm.sha256`. It refuses to install if a
  required module is missing, if one differs from the record, or if one is for
  another kernel.
- **Modules and settings change together:** the modules in
  `/lib/modules/$(uname -r)/updates`, the depmod index and the five modprobe.d
  fragments that module 08 writes. After an error or a signal all of them are put
  back. The previous files stay in `host-*` under `STEALTHVM_KVM_BACKUP_DIR` (default
  `/opt/stealthvm/build/kvm-patched/kvm-src-backup`). After a power cut or `kill -9`,
  restore them from there by hand.
- **A patch that fails leaves the kernel tree as it was,** the shared header
  included.

To build and install by hand, for example after a patch-only run (not in the
running kernel's own build tree):
```
cd ${KVM_SRC_DIR}
zcat /proc/config.gz >.config   # or /lib/modules/$(uname -r)/build/.config
scripts/config -e KVM_HYPERV -e KVM_HYPERV_STEALTH -d RUST -d LOCALVERSION_AUTO
make olddefconfig syncconfig
cp /lib/modules/$(uname -r)/build/Module.symvers .
rel=$(uname -r) base=$(make -s LOCALVERSION= kernelrelease)
make LOCALVERSION="${rel#"$base"}" modules_prepare
rm -f arch/x86/kvm/kvm*.ko      # nothing from an earlier build
find arch/x86/kvm virt/kvm -name '*.[os]' -delete   # M= misses .config changes
make M=arch/x86/kvm modules -j$(nproc)
ls arch/x86/kvm/kvm*.ko         # kvm.ko and kvm-intel.ko or kvm-amd.ko?
install -D -m 0644 -t /lib/modules/$(uname -r)/updates arch/x86/kvm/kvm*.ko
depmod -a $(uname -r)
```
Install the modules together: the patches change structs that they share. Move a
vendor module that this build did not make out of `updates/`. Then write the
modprobe.d fragments that the patch-only run listed.

`tests/check-kvm-source-tree.sh` and `tests/check-host-rollback.sh` cover the points
above with stand-ins for make and the module tools. They build and load nothing.
The preparation and the build were checked once by hand for Linux 7.3.11 on Arch
`7.3.11-arch1-2` (gcc 16.2.1), up to installing into a scratch directory. Loading
the modules and running a guest were not.

Reboot required; StealthVM never auto-reboots.
