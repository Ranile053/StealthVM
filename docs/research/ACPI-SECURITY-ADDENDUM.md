# ACPI Spoofing Bundle - v2 Security Addendum

## What this bundle is
A set of C patches, DSL templates, and a shell helper that rebuilds
QEMU with ACPI tables whose fingerprints better resemble a real OEM
laptop than a stock-QEMU guest.  The fingerprint surface is reduced,
not eliminated.

## What it is NOT
It is not a complete VM-detection bypass.  The `remainingKnownIssues`
list in the merge report is not exhaustive.  A competent detector
will still identify guests built with this bundle via:

- CPUID leaves (hypervisor bit, leaf 0x40000000 "KVMKVMKVM")
- SMBIOS Type 0/1/2/3 default strings ("SeaBIOS", "QEMU", "Standard PC")
- Virtio device IDs (vendor 0x1AF4 Red Hat)
- MAC OUI 52:54:00
- Timing side channels (TSC calibration, APIC bus frequency)
- Compiled-AML corpus matching (iasl emits deterministic bytecode)
- Missing laptop firmware tables (TPM2, BGRT, MSDM, SLIC, SRAT, SLIT)
- Fixed guest physical memory layout and E820 map

## Binary redistribution
**Do not redistribute built AML, QEMU binaries, OVMF images, or VM
disk images produced by this bundle.**  The random nameplate values,
SHA-seeded pool rotation, and per-SSDT revision XOR produce per-host
and per-month fingerprints.  Sharing an image shares those
fingerprints and defeats the "blend into noise" strategy.

The `.spoof_acpi.state/` directory the bash helper writes is
hex-encoded fingerprint data; it is gitignored and should NOT ship
with any build artifact.  Likewise for `*.autovirt.orig` backups and
`*.dsl.tmpl` templates created during build.

## Per-sub-patch idempotency
`spoof_acpi` writes a hex-only state file at
`${QEMU_SRC}/.spoof_acpi.state/stamp`.  Each sub-patch (OEMID,
OEMTableID, OEM Rev, Creator Rev, Creator ID, PM Profile, PIO
signature) compares its current fingerprint to the stored value and
runs only on mismatch.  Pass `--force` or set `SPOOF_ACPI_FORCE=1` to
re-apply every sub-patch regardless of state.

## Dry run
`spoof_acpi --dry-run` reports every C/H edit, DSL substitution, and
iasl compile that WOULD happen without touching the QEMU tree, the
patches directory, or `$OUT_DIR`.  Useful when verifying the pool
rotation or host FACP changes against a clean tree.

## Model/OEM pool
The 48-entry battery pool lives in `model_oem_pool.txt.example`
(committed) with an optional `model_oem_pool.txt` override
(gitignored).  A build-time SHA-seeded Fisher-Yates shuffle, seeded
from `machine-id + YYYYMM`, rotates the active pool monthly on any
given host without needing any AutoVirt repo commits -- a detector
watching commits to the public repo sees only the `.example` file and
cannot enumerate the real pool.

To change the pool for a private build, copy
`model_oem_pool.txt.example` to `model_oem_pool.txt` and edit.  The
pool format is pipe-delimited: `MODEL|OEM|DESIGN_VOLT_mV`.

## Idempotency marker removal
R1 wrote a literal `/* spoof_acpi applied */` comment at the top of
`include/hw/acpi/aml-build.h` as its idempotency marker.  That string
could appear in the compiled QEMU binary's debug info or symbol
tables, and it was uniquely AutoVirt.  R2 removes it: the first
re-run of `spoof_acpi` on a previously-R1-patched tree silently
deletes the stray line via `sed -i '/^\/\* spoof_acpi applied \*\/$/d'`
during the self-heal phase.

## Legal
The user is responsible for the legality of running this tool on
their hardware and for what they do with the resulting guest.  This
bundle is intended for authorized security research and personal
VM-hardening, not for defeating software licensing, anti-cheat, or
compliance controls on systems the user does not own and operate.
