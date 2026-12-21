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

## R7.1
- `v5-dsdt-iommu.patch`    - D2 DSDT IOMMU device nodes:
                              Device(IOMU){_HID "ACPI0030"} / Device(IOMUX){_HID
                              "AMDI0030"} under \_SB with vendor-correct _CRS
                              MMIO windows (Intel VT-d 0x1000 / AMD-Vi 0x80000);
                              Device(PEHP){_HID "ACPI0033"} with empty _CRS
                              (hotplug via per-port PCIe config, not MMIO);
                              reads STEALTHVM_DSDT_IOMMU_HID / SEGMENT from env.
                              No-op when env unset (upstream-identical DSDT).

## R8.1
- `v6-pcihp-cleanup.patch` - D2 pcihp AML cleanup:
                              Suppresses Name(PCNT), Method(_E01), per-slot Device(S00)..
                              (S1F) with DEVNO/PRMV, OperationRegion(PCST) when
                              STEALTHVM_PCIHP_MODE env is set (off/static); replaces with
                              chipset-correct RPxx static template matching real Intel
                              Z490/W480/Q670/Z690/Z790/H670/B660 DSDTs (14-28 RPs based
                              on chipset corpus). No-op when env unset. Closes iasl -d
                              detector for forbidden QEMU-pcihp identifiers.

## Apply order
v1 -> v2 -> v3 -> v4 -> v5 -> v6.  Module 09 iterates the directory in that order; module 18
only asserts QEMU advertises intel-iommu or amd-iommu and never applies patches itself.

## Build
```
./configure --target-list=x86_64-softmmu --prefix=/opt/stealthvm/qemu
make -j$(nproc) && make install
```
Set `STEALTHVM_QEMU_BIN=/opt/stealthvm/qemu/bin/qemu-system-x86_64`.
