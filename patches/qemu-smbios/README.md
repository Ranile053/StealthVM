# patches/qemu-smbios/

QEMU 11.0.3 SMBIOS patches applied by `modules/09-qemu-acpi-hardening.sh`
when `QEMU_ACPI_BUILD=true`.  `modules/09` iterates every `*.patch` in
version-sorted order; the per-patch gate is declared in its `gate_for` map.

| Patch | Gate | Purpose |
| --- | --- | --- |
| `v1-amd-genoa.patch` | `profile-env` | AMD EPYC Genoa/Bergamo/Siena/Turin Type 4 persona (processor family `0x6B`, AMD Zen) |
| `v2-type4-fidelity.patch` | `-` (always) | Optional exact Type 4 fields |
| `v3-smbios-36.patch` | `-` (always) | 64-bit SMBIOS anchor by default, anchor version 3.6 |

## `v2-type4-fidelity.patch` (QEMU Type 4 fidelity)

QEMU 11.0.3 builds the Type 4 processor table from a fixed subset of
fields.  Socket designation is always `sock_pfx` plus a two-digit
instance suffix, and voltage, external clock, processor upgrade, the
three cache handles, and processor characteristics are hardcoded.

The patch adds these optional `-smbios type=4` options:

| Option | Meaning |
| --- | --- |
| `socket-designation=STR` | Exact socket designation; replaces the generated `sock_pfx` suffix |
| `voltage=N` | SMBIOS Type 4 Voltage byte (`0x80` = tenths-of-volt encoding; e.g. `0x8A` = 1.0 V) |
| `external-clock=N` | External clock in MHz |
| `processor-upgrade=N` | SMBIOS Type 4 Processor Upgrade enum value |
| `l1-cache-handle=N` | L1 cache handle (`0xFFFF` = not provided) |
| `l2-cache-handle=N` | L2 cache handle |
| `l3-cache-handle=N` | L3 cache handle |
| `processor-characteristics=N` | Processor Characteristics bitmask |

All options are optional. Without them QEMU keeps its upstream values,
so the patch is safe to apply unconditionally.  It is written to apply
both to pristine QEMU 11.0.3 and after `v1-amd-genoa.patch`; if both are
present, the explicit options win over the AMD persona's defaults.

The Lenovo Legion 9 profile uses:

```
socket-designation=U3E1,voltage=0x8A,external-clock=100,
processor-upgrade=0x56,l1-cache-handle=0x000A,l2-cache-handle=0x000B,
l3-cache-handle=0x000C,processor-characteristics=0xEC
```

`modules/10-smbios-hardening.sh` emits these arguments only when the
resolved `STEALTHVM_QEMU_BIN` contains the new option names (that is, the
patched QEMU is actually installed).  Stock QEMU rejects unknown
`-smbios` options, so the module omits them and warns instead.

## `v3-smbios-36.patch` (anchor version)

The stock machine class leaves `smbios-entry-point-type` at `auto`, which
prefers the 32-bit SMBIOS 2.8 anchor.  The v3 patch selects the 64-bit
anchor by default and changes its reported version from 3.0 to 3.6.
This is the anchor-level half of the host match; the Type 4 structure
length and Thread Enabled field are supplied by the host's own Type 4
blob (see below).

## Host-original SMBIOS tables (module 10)

QEMU's existing `-smbios file=` interface accepts a raw SMBIOS structure.
When the selected profile sets `PROF_HOST_SMBIOS_RAW=1` (the Lenovo
Legion 9 profile does), modules/10:

1. reads `/sys/firmware/dmi/tables/DMI` with `sudo`;
2. extracts the host's Type 4, 7, 16, 17, 19, 20 and 22 structures via
   `scripts/extract_smbios_tables.py` into `/opt/stealthvm/smbios-host/`,
   fitting the Type 16/17/19/20 memory inventory to `VM_RAM`;
3. passes each structure as `-smbios file=<path>`;
4. omits its generated Type 4 and Type 17 arguments, because QEMU
   rejects fields for a type whose binary blob is already loaded.

This is what makes the remaining details exact rather than approximated:

- the host's Type 4 already has the 51-byte SMBIOS 3.6 layout, Thread
  Enabled, the original handle and cache handles;
- the host's Type 7 tables are present at the handles referenced by
  Type 4 (including split L1 instruction/data entries and any hybrid
  per-core tables present in firmware);
- the host's Type 16/17/19/20 memory inventory keeps the host's
  manufacturer, serial, part number, locator and slot layout.  Installed
  memory follows `VM_RAM`: populated devices stay in host order, the last
  kept device is trimmed to the remaining budget, and the rest are marked
  "No Module Installed".  Type 19's mapped range, Type 19's partition
  width, and the surviving Type 20 device ranges are updated; a Type 20
  entry is dropped when its Type 17 device becomes empty.
- the host's Type 22 portable battery is passed through as a raw blob.
  QEMU's `-smbios type=22,...` field parser has no Type 22 builder and
  aborts the domain with "Don't know how to build fields for SMBIOS
  type 22", so module 10 never emits Type 22 fields.

For the 64 GiB host used here with `VM_RAM=32`, the first populated
32 GiB device stays populated, the second becomes "No Module Installed",
Type 19 maps 32 GiB with partition width 1, and only the first Type 20
device mapping remains.

QEMU's built-in Type 4/16/17/19 builders skip those types when the
corresponding blob is present.  The static profile values and the v2
Type 4 options remain the fallback when the host DMI table cannot be
read (for example a non-root run or a non-x86 host).  Type 22 has no
QEMU field-builder fallback; without a host raw Type 22 blob, the type
is omitted.

## Limits

- The raw-table path needs a privileged read of the host DMI table.  If
  that is unavailable, the static fallback still has QEMU's 48-byte
  Type 4, no Type 7 tables, and the single global Type 17 state.
- The host's raw tables still must be copied before the domain starts;
  module 10 installs the files with mode 0644 under
  `/opt/stealthvm/smbios-host/`.
- The memory fit assumes one populated memory array, exactly one Type 19
  range starting at address 0, and devices without non-volatile, cache or
  logical sizing.  A host with a more complex layout keeps the raw
  Type 16/17/19/20 tables exactly as reported.  Type 16 is never changed:
  its maximum capacity and slot count describe the host array, not the
  installed total.
- `VM_RAM` larger than the host's installed memory cannot be represented
  with host-original Type 17 entries.  In that case the memory tables stay
  host-original and the guest's configured RAM remains larger.
- Type 22 is host-raw only.  If the host DMI table has no Type 22
  structure, no battery structure is supplied to the guest, because QEMU
  cannot build the fields itself.
