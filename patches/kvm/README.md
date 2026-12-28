# patches/kvm/

Kernel-side patches StealthVM stages into the module 08 KVM source tree.

## R5.1
- `mtrr-shaping.patch`     - MTRR / PAT / SMRR shaping.
- `smm-latency.patch`      - SMM entry/exit latency mixture.
- `pmu-lbr.patch`          - PMU / LBR / PERF_CAPS / PLATFORM_INFO shaping.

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
- `tsc-adjust-multisocket.patch`  - Per-socket MSR_IA32_TSC_ADJUST (0x3B) seeding from
                                     stealthvm_tsc_adjust_socket_N module params
                                     (mode 0600 explicit — seeds not world-readable).
                                     Consumes modules/16 tsc-adjust.env (previously orphan).
                                     Kicked at first kvm_arch_vcpu_load, keyed on
                                     topology_physical_package_id. Multi-socket guest
                                     observes non-zero TSC_ADJUST per socket (matches
                                     real 2S+ HW post-firmware TSC sync).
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

## Apply order
`modules/08-kvm-patch.sh` applies the full series in this explicit
dependency order (the `priority` array in `apply_r1_r12_patches()`). It is
NOT filename/alphabetical order: R23 tree-repair corrected an alpha-glob
pass that hard-failed `hv-crash-ctl` (sorts before its base
`hv-persona-full`) and `nested-vmx-msr-mask-spr` (the `-spr` suffix sorts
before its base `-mask.patch`) against pristine linux-6.6.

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
21. tsc-adjust-multisocket
22. stealthvm-uuid-ioctl
23. msr-gp-shaping
24. amd-rapl                      (depends on msr-gp-shaping)
25. amd-cppc                      (after amd-rapl)
26. amd-microcode-version         (after hv-persona-full)
27. amd-cpuid-persona
28. amd-msr-corpus
29. anchor-migration
30. fastpath-preempt-timer
31. nested-vmx-msr-mask           (R9 D1 base)
32. nested-vmx-msr-mask-spr       (after nested-vmx-msr-mask)
33. nested-vmx-preempt-disable    (after nested-vmx-msr-mask)
34. perf-msrs-gp-shaping
35. sidechan-msrs
36. tsx-ctrl-write-shadow         (before mcu-opt-ctrl-shadow)
37. mcu-opt-ctrl-shadow           (depends on sidechan-msrs + tsx-ctrl-write-shadow)
38. cpuid-timing-passthrough      (R23; extends 00-stealthvm-params-def TU, pristine cpuid.c)
39. invd-wbinvd-fidelity          (R23; after rdtsc-flatten — needs stealthvm_rdtsc_special_exit + moduleparam.h)

## Build
The standard shipped profile (`KVM_PATCH="true"` + `STEALTHVM_KVM_BUILD="1"` in
`stealthvm.conf.example`) runs the steps below automatically from
`modules/08-kvm-patch.sh` during `install.sh`, fail-closed on any build/install
failure (AR-29/AR-31). Run manually only for a review/patch-only
(`STEALTHVM_KVM_BUILD=0`) tree:
```
make -C ${KVM_SRC_DIR} M=arch/x86/kvm modules -j$(nproc)
install -D -m 0644 ${KVM_SRC_DIR}/arch/x86/kvm/kvm.ko \
        /lib/modules/$(uname -r)/updates/kvm.ko
depmod -a $(uname -r)
```
Reboot required; StealthVM never auto-reboots.
