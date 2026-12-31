# patches/qemu-smbios/

QEMU 11.0.3 SMBIOS patches applied by `modules/09-qemu-acpi-hardening.sh`
when `QEMU_ACPI_BUILD=true`.  `modules/09` iterates every `*.patch` in
version-sorted order; the per-patch gate is declared in its `gate_for` map.

| Patch | Gate | Purpose |
| --- | --- | --- |
| `v1-amd-genoa.patch` | `profile-env` | AMD EPYC Genoa/Bergamo/Siena/Turin Type 4 persona |
| `v2-type4-fidelity.patch` | `-` (always) | Optional exact Type 4 fields |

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

## Limits

- QEMU still does not generate Type 7 Cache Information tables.  The
  Type 4 cache handles can now match a host, but `dmidecode -t 7` has no
  corresponding cache structures unless a separate patch adds them.
- QEMU's SMBIOS entry point remains 3.0 with a 48-byte Type 4 table;
  SMBIOS 3.6's Thread Enabled field and the larger table length are not
  added here.
