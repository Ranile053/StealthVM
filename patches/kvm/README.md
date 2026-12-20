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

## Apply order
mtrr-shaping -> smm-latency -> pmu-lbr -> hv-msr-shape.

## Build
```
make -C ${KVM_SRC_DIR} M=arch/x86/kvm modules -j$(nproc)
install -D -m 0644 ${KVM_SRC_DIR}/arch/x86/kvm/kvm.ko \
        /lib/modules/$(uname -r)/updates/kvm.ko
depmod -a $(uname -r)
```
Reboot required; StealthVM never auto-reboots.
