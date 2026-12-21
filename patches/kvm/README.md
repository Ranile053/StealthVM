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

## Apply order
mtrr-shaping -> smm-latency -> pmu-lbr -> hv-msr-shape ->
rdtsc-flatten -> tsc-deadline-latency -> hv-persona-full ->
preempt-timer-latency -> tsc-adjust-multisocket -> stealthvm-uuid-ioctl ->
msr-gp-shaping.

## Build
```
make -C ${KVM_SRC_DIR} M=arch/x86/kvm modules -j$(nproc)
install -D -m 0644 ${KVM_SRC_DIR}/arch/x86/kvm/kvm.ko \
        /lib/modules/$(uname -r)/updates/kvm.ko
depmod -a $(uname -r)
```
Reboot required; StealthVM never auto-reboots.
