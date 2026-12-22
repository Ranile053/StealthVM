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

## Apply order
mtrr-shaping -> smm-latency -> pmu-lbr -> hv-msr-shape ->
rdtsc-flatten -> tsc-deadline-latency -> hv-persona-full.

## Build
```
make -C ${KVM_SRC_DIR} M=arch/x86/kvm modules -j$(nproc)
install -D -m 0644 ${KVM_SRC_DIR}/arch/x86/kvm/kvm.ko \
        /lib/modules/$(uname -r)/updates/kvm.ko
depmod -a $(uname -r)
```
Reboot required; StealthVM never auto-reboots.
