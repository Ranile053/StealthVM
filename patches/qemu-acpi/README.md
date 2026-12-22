# patches/qemu-acpi/

QEMU-side patches that shape ACPI tables (DMAR, IVRS, FADT) and device surfaces.

## R5.x
- `v1-fadt-oem.patch`      - FADT / DSDT OEMID + CreatorID rewrites.
- `v2-pm-mcfg.patch`       - PM_TMR_BLK / MCFG coherence (also shapes ACPI PM timer,
                              which cannot be expressed via libvirt <timer> and must
                              be shaped here instead).
- `v3-smbios-pass.patch`   - SMBIOS vendor-string sanitation.

## R6.1
- `v4-iommu.patch`         - D3 IOMMU/ACPI hardening:
                              DMAR Flags from STEALTHVM_DMAR_FLAGS env (per-seed,
                              per-SKU; replaces hardcoded INTR_REMAP|=1 constant);
                              RMRR emission from STEALTHVM_RMRR_RANGES (per-seed
                              base/size, vendor-aware BDFs);
                              unconditional ATSR;
                              AMD IVRS Type-1/Type-4 range coverage.

## Apply order
v1 -> v2 -> v3 -> v4.  Module 09 iterates the directory in that order; module 18
only asserts QEMU advertises intel-iommu or amd-iommu and never applies patches itself.

## Build
```
./configure --target-list=x86_64-softmmu --prefix=/opt/stealthvm/qemu
make -j$(nproc) && make install
```
Set `STEALTHVM_QEMU_BIN=/opt/stealthvm/qemu/bin/qemu-system-x86_64`.
