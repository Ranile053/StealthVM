# Hardware profile manifests

`scripts/hardware_profile.py` reads the hardware inventory of a Linux host from sysfs and
procfs into a JSON manifest, checks the manifest, and prints selected fields as shell
assignments. `lib/hardware-profile.sh` wraps the last two steps for Bash scripts. Python 3.8+
(standard library only) and, for the helper, Bash 4.4+ are required.

```sh
sudo scripts/hardware_profile.py dump --output host.json
scripts/hardware_profile.py validate host.json
scripts/hardware_profile.py env host.json --map examples/hardware-profile.map.json
```

Without root, serial numbers, the system UUID and the ACPI table headers are unreadable and
become null. [`examples/hardware-profile.example.json`](../examples/hardware-profile.example.json)
is a complete manifest; it was dumped from the synthetic tree in the tests, not from a machine.

## Commands

| Command | Purpose |
|---|---|
| `dump --output FILE [--sysroot DIR] [--tools-dir DIR] [--identifiers raw\|hash\|redact]` | Collect a manifest. `--sysroot` reads a copied or mounted tree instead of `/`. Symbolic links that leave it are refused. |
| `validate FILE [--json]` | Check a manifest and print the findings. |
| `env FILE --map MAPPING.json` | Validate, then print `NAME='value'` lines. |

| Exit status | Meaning |
|---|---|
| 0 | Success. For `validate`, no errors; warnings are allowed. |
| 1 | The manifest is malformed or invalid, or `env` cannot supply a mapped value. |
| 2 | Wrong usage, a bad mapping file, unreadable input or unwritable output. |

`env` prints nothing to stdout unless it succeeds completely.

## Missing values

The tool runs no other program and does not guess. A value that cannot be read is `null`, and
`meta.warnings` has an entry with the `field`, the `source` that was tried and the `reason`. The
entry can name the containing object (`tpm`, `acpi.tables`) instead of every field in it.

- `null` means unknown. `false`, `0` and `[]` are observations: `disks: []` means that sysfs was
  readable and lists no disk.
- When several candidates fit, for example two network ports and no default route, the answer is
  `null`, not a pick.
- Surrounding whitespace is removed. Text that is not printable UTF-8 is treated as unreadable.

These fields must not be null in a valid manifest: `cpu.vendor`, `brand`, `family`, `model`,
`stepping` and the topology counts, `smbios.system_manufacturer` and `smbios.system_product`.
Everything else is optional. A host without these values (most non-x86 systems, some containers)
can be dumped, but its manifest does not validate.

## Schema (version 1)

`schema_version` is 1. Every key is always present, and unknown keys are errors. Paths below are
relative to the sysroot.

### `meta`

| Field | Content |
|---|---|
| `tool_version` | Version of the script. |
| `source` | `live` for `/`, otherwise `sysroot`. |
| `identifiers` | `raw`, `hash` or `redact`; see [Privacy](#privacy). |
| `warnings` | List of `{field, source, reason}`. |
| `content_digest` | `sha256:<hex>` over the rest of the document. |

There is no timestamp, so two dumps of an unchanged tree are byte-identical. The digest covers
canonical JSON without `meta.content_digest`. To recompute it after a deliberate edit:

```python
import hashlib, json
m = json.load(open("host.json"))
del m["meta"]["content_digest"]
text = json.dumps(m, sort_keys=True, separators=(",", ":"))
print("sha256:" + hashlib.sha256(text.encode()).hexdigest())
```

The digest detects corruption and forgotten edits. It is not a signature: anyone who can change
the file can also recompute it.

### `cpu`

| Field | Source |
|---|---|
| `vendor`, `brand`, `family`, `model`, `stepping` | `proc/cpuinfo`, first processor |
| `sockets`, `physical_cores`, `threads_per_core`, `logical_cpus` | `sys/devices/system/cpu/cpu*/topology`, else `proc/cpuinfo`. Totals over all sockets, online CPUs only. |
| `threads_per_core_uniform` | `false` when cores differ, as on hybrid CPUs; `threads_per_core` is then the maximum. |
| `tsc_frequency_khz` | `cpu0/tsc_freq_khz`. Mainline kernels do not provide this file, so expect null. |
| `nominal_frequency_khz` | `cpu0/cpufreq/base_frequency`, else `cpu0/acpi_cppc/nominal_freq` |

### `smbios`

From `sys/class/dmi/id`.

| Fields | Files |
|---|---|
| `bios_vendor`, `bios_version`, `bios_date` | same names |
| `system_manufacturer`, `system_product`, `system_version`, `system_serial`, `system_uuid` | `sys_vendor`, `product_name`, `product_version`, `product_serial`, `product_uuid` |
| `board_manufacturer`, `board_product`, `board_version`, `board_serial`, `board_asset_tag` | `board_vendor`, `board_name`, `board_version`, `board_serial`, `board_asset_tag` |
| `chassis_manufacturer`, `chassis_type`, `chassis_version`, `chassis_serial`, `chassis_asset_tag` | `chassis_vendor`, `chassis_type` (SMBIOS number), `chassis_version`, `chassis_serial`, `chassis_asset_tag` |

### `acpi`

From `sys/firmware/acpi/tables`. Only the 36-byte header of each table is read, never its body.

| Field | Content |
|---|---|
| `oem_id`, `oem_table_id`, `oem_revision`, `creator_id`, `creator_revision` | Header of the FADT. Padding is removed from the IDs; revisions are integers. |
| `tables` | One entry per firmware table: `name`, `signature`, `length`, `revision` and the header fields above. |
| `present` | `true`/`false` for `FACP` (FADT), `APIC` (MADT), `MCFG`, `HPET`, `WAET`, `DMAR`, `IVRS`, `PPTT`, `SRAT`, `SLIT`, `TPM2`. |
| `iommu_table_present` | A DMAR (Intel) or IVRS (AMD) table exists. |
| `iommu_units` | Names in `sys/class/iommu`; `[]` if the kernel uses no IOMMU. |

### `nic`

| Field | Source |
|---|---|
| `interface`, `selected_by` | `default_route`: the hardware port under the best IPv4 default route in `proc/net/route`, followed through bridges, bonds and VLANs. `only_physical_interface`: there is no such route but only one port. |
| `permanent_mac` | `address`, only if `addr_assign_type` is 0. sysfs does not show the permanent address once another one is set. |
| `oui` | First three bytes of `permanent_mac`; null if it is locally administered. |
| `pci` | [PCI function](#pci-functions), null for USB adapters. |

### `tpm`

| Field | Source |
|---|---|
| `present`, `version` | `sys/class/tpm` |
| `manufacturer_id`, `manufacturer` | TPM 1.2: `device/caps`. TPM 2.0: `tpm2_getcap`. The name is the ID read as ASCII. |
| `model` | `tpm2_getcap` vendor string |
| `firmware` | TPM 1.2: as printed in `device/caps`. TPM 2.0: the raw 64-bit value in hex, because its layout is vendor-specific. |
| `ek_nv_indices` | EK certificate indices listed by `tpm2_nvreadpublic` |
| `ek_certificate` | `path`, `sha256` fingerprint and the `manufacturer_id` named in the certificate |

### `disks`

Whole disks from `sys/block`, without loop, RAM, device-mapper, RAID, optical and floppy devices.
The primary disk, if known, is `disks.0`.

| Field | Source |
|---|---|
| `name` | Kernel name |
| `primary` | The disk under the filesystem mounted at `/`, followed through partitions, LVM, LUKS and RAID. Null on all disks if it is unknown or `/` spans several. |
| `model`, `serial` | `device/model`, `device/serial`, SCSI VPD page 0x80 |
| `wwid` | `wwid` or `device/wwid` |
| `bus` | `nvme`, `ata` (also SATA), `sas`, `usb`, `virtio`, `mmc`, `xen`, `fc`, `iscsi`, or `scsi` if the transport is not visible |
| `size_bytes` | `size` times 512 |
| `pci` | [PCI function](#pci-functions) of the storage controller |

### `controllers`

`gpu` (class 0x03), `audio` (0x0401, 0x0403) and `usb` (0x0c03): lists of PCI functions from
`sys/bus/pci/devices`.

### PCI functions

`address`, `class`, `vendor`, `device`, `subsystem_vendor`, `subsystem_device` in lowercase hex as
in sysfs, and `description`, the name from `lspci`.

## Saved tool output

`--tools-dir` adds what sysfs does not show. Every file is optional; the script never runs these
commands itself.

```sh
mkdir -m 700 tools
lspci -nn                          > tools/lspci.txt
lsblk -J -O                        > tools/lsblk.json
sudo tpm2_getcap properties-fixed  > tools/tpm2_getcap.txt
sudo tpm2_nvreadpublic             > tools/tpm2_nvreadpublic.txt
sudo tpm2_nvread 0x1c00002        -o tools/ek_cert.der   # DER or PEM
```

sysfs wins where both have a value. `lsblk` fills missing disk fields and completes model names
that SCSI cuts to 16 characters. If sysfs is unreadable, disks and controllers come from these
files. The files must come from the same host as the sysroot.

## Validation

Errors make a manifest invalid:

| Code | Rule |
|---|---|
| `malformed_json` | UTF-8 JSON without duplicate keys, `NaN` or `Infinity` |
| `missing`, `unknown`, `required`, `type`, `value` | Schema, types, ranges, non-empty text |
| `digest_mismatch` | `content_digest` matches the content |
| `cpu_topology` | Cores × threads = logical CPUs; on hybrid CPUs, a count between the two extremes |
| `cpu_vendor_conflict`, `cpu_smbios_conflict` | The brand does not name the other CPU maker. Intel and Apple machines have Intel CPUs, AMD machines AMD CPUs. |
| `acpi_table_conflict` | Flags and OEM fields agree with `tables` |
| `acpi_iommu_conflict` | `iommu_table_present` agrees with DMAR/IVRS (WAET is not an IOMMU table), the table fits the CPU vendor, and active IOMMU units have their table |
| `nic_mac`, `nic_oui_conflict`, `nic_pci_conflict` | Unicast MAC; OUI from the MAC; PCI class is network; OUI of a network chip maker fits the PCI vendor |
| `tpm_conflict`, `tpm_ek_conflict`, `tpm_cpu_conflict` | Name spells the ID; EK certificate names the same manufacturer; Intel and AMD firmware TPMs sit beside their own CPU |
| `disk_conflict` | At most one primary; unique names; bus fits the name; storage PCI class; serial embedded in the WWID matches; one WWID means one disk |
| `identifier_mode` | Identifiers are stored as `meta.identifiers` says |

Warnings (`placeholder`, `bios_date`, `disk_identity`, locally administered `nic_mac`) point at
real but weak data, such as `To be filled by O.E.M.`

The OUI rule covers only the few Intel, Realtek, Broadcom and Mellanox prefixes in `CHIP_MAKERS`
(checked against the IEEE registry). Onboard adapters usually carry the board maker's OUI, which
says nothing about the chip, so other prefixes are not judged. A maker's own boards are exempt.

`validate --json` prints
`{"valid": …, "errors": n, "warnings": n, "findings": [{"severity", "path", "code", "message"}]}`.

## Mapping file

A JSON object from dotted manifest paths to variable names. List items use their index.

```json
{
  "cpu.brand": "CPUID_BRAND",
  "smbios.system_manufacturer": "SMBIOS_SYS_MANUFACTURER",
  "cpu.model": {"name": "CPUID_MODEL", "transform": "hex"},
  "disks.0.model": "DISK_MODEL"
}
```

| Transform | Effect |
|---|---|
| `upper`, `lower` | Change the case of a string |
| `hex` | Integer to `0x…` |

Booleans become `true` or `false`. A mapping is refused (status 2) if it is empty or has duplicate
keys, duplicate or invalid variable names, or names that would affect the loading shell, such as
`PATH`, `IFS`, `BASH_ENV`, `LD_*` and `HWPROFILE_*`. A path that is absent, null, redacted or not
a single value is refused with status 1, as is any value with a line break or control character.

## Bash helper

```bash
. lib/hardware-profile.sh

hwprofile_export host.env host.json mapping.json || exit
hwprofile_validate_env host.json --expect "CPUID_BRAND=$CPUID_BRAND" || exit
hwprofile_reject_override CPUID_BRAND "$CPUID_BRAND" "${USER_BRAND:-}" || exit
```

- `hwprofile_export ENV_FILE MANIFEST [MAPPING]` validates, writes the assignments to `ENV_FILE`
  (mode 0600; `-` writes no file) and exports them. If anything fails, nothing is exported. It
  accepts the same variables and files as `hwprofile_apply_env`, but needs an existing directory.
- `hwprofile_validate_env MANIFEST [--map MAPPING] --expect NAME=VALUE ...` compares `VALUE` and,
  if `NAME` is set, its current value with the manifest field mapped to `NAME`.
- `hwprofile_reject_override NAME EXPECTED ACTUAL` fails if `ACTUAL` is non-empty and different.
- `hwprofile_apply_env MANIFEST MAPPING ENV_OUT` is the export for unattended scripts; see
  [below](#applying-a-manifest-from-a-config-hook). It has no default mapping, creates the directory
  of `ENV_OUT` and takes its arguments in a different order.
- `hwprofile_resolve_from_env` calls it with the files that the environment names.
- `hwprofile_strict_check MANIFEST MAPPING NAME...` is the final gate before the values are used.

They return 0, 1 (invalid or mismatch) or 2 (misuse, I/O). Without a mapping argument,
`hwprofile_validate_env` uses the mapping that was last exported or applied, even after a `cd`;
otherwise it and `hwprofile_export` use `HWPROFILE_MAP` or `examples/hardware-profile.map.json`.
`HWPROFILE_PYTHON` selects the interpreter. Sourcing and calling the functions changes no shell option
and no trap.

### Applying a manifest from a config hook

```bash
# Sourced by the configuration script. STEALTHVM_ROOT holds lib/ and examples/.
. "$STEALTHVM_ROOT/lib/hardware-profile.sh" || exit
: "${STEALTHVM_HW_PROFILE_MAP:=$STEALTHVM_ROOT/examples/hardware-profile.map.json}"

hwprofile_resolve_from_env || exit

# ... other hooks ...

if [[ -n ${STEALTHVM_HW_PROFILE_JSON:-} ]]; then
    hwprofile_strict_check "$STEALTHVM_HW_PROFILE_JSON" "$STEALTHVM_HW_PROFILE_MAP" \
        CPUID_BRAND CPUID_MODEL SMBIOS_SYS_PRODUCT || exit
fi
```

`hwprofile_resolve_from_env` takes no arguments and reads these variables:

| Variable | Meaning | Default |
|---|---|---|
| `STEALTHVM_HW_PROFILE_JSON` | Manifest to apply | None: if unset or empty, nothing happens and the status is 0. |
| `STEALTHVM_HW_PROFILE_MAP` | Mapping file | `templates/hardware-profile.map.json` in `STEALTHVM_ROOT`, or in the tree of `lib/hardware-profile.sh` if that is unset |
| `STEALTHVM_HW_PROFILE_ENV` | Env file to write, or `-` | `hardware-profile.env` in `STEALTHVM_PREFIX`, or in `/opt/stealthvm` if that is unset |

Once a manifest is named, every problem is an error: a missing mapping, for example, is reported and
returned, and a mapping that was set but is missing is not replaced by the default. The caller has to
check the status, as above.

`hwprofile_apply_env` validates the manifest, writes the assignments to `ENV_OUT` and exports them.

- `ENV_OUT` is replaced atomically by a file with mode 0600. It must be new or a regular file; links,
  directories and devices are refused. A missing directory is created without write access for others.
- `-` keeps no file: the assignments pass through a temporary file in `TMPDIR` that is unlinked while
  still empty, so no file with values can remain, even if the shell is killed.
- Mapped variables that would not take the value as it is are refused: readonly variables, arrays and
  those declared with `-i`, `-l`, `-u` or `-n`.
- If anything fails, the variables and an existing `ENV_OUT` stay as they were. That file then holds
  the values of an earlier run, so do not source it after a failure.

`hwprofile_strict_check` requires every `NAME` to be mapped, set and equal to the manifest value. An
unset variable is a mismatch (1); a name outside the mapping is misuse (2). It reports all problems,
and shows where values differ but never the values:

```text
hwprofile: mismatch: CPUID_BRAND differs from the manifest at character 11 (length 40, manifest 40)
hwprofile: mismatch: CPUID_MODEL is not set in this shell
```

## Privacy

- Manifests and env files are created with mode 0600. On Windows, which has no such modes, they
  inherit the permissions of the directory.
- Serial numbers, asset tags, UUID, MAC, WWIDs and the EK fingerprint identify one machine.
  `--identifiers redact` stores them as `{"redacted": true}` and `hash` as `{"sha256": …}`. Neither
  can be exported under its original path.
- A hash allows comparing manifests; it does not anonymize, since short serial numbers can be
  found by trial. It is reproducible, with list indexes left out of the path:
  `printf %s 'disks.serial=ABC123' | sha256sum`.
- Messages on stderr and in reports name fields, never identifier values. The helper turns off
  `set -x` and `set -v` inside its functions, but the caller's own trace still shows arguments such
  as `--expect NAME=VALUE`. `hwprofile_strict_check` takes only names, so it has no such arguments.

## Limits

- The tests use synthetic trees. No dump of a real host has been verified yet.
- IPv6-only hosts have no IPv4 default route, so their adapter is found only if it is the only one.
- The root disk is found through the mount table of the process, so run the tool outside
  containers.
- If the shell is killed while `ENV_OUT` or `ENV_FILE` is being written, a file with that name plus a
  random suffix can remain. It has mode 0600.

## Tests

```sh
python3 -m unittest discover -s tests
```

## StealthVM integration

- Project mapping: `templates/hardware-profile.map.json` maps manifest paths to the
  variables consumed by modules 00/04/06/10/11/12 (`CPUID_*`, `VM_SOCKETS`,
  `VM_CORES`, `VM_THREADS`, `SMBIOS_*`, `NIC_MAC_OUI`, `TPM_*`) plus
  `STEALTHVM_HW_*` provenance values for disk and ACPI.
- Set `STEALTHVM_HW_PROFILE_JSON` in `stealthvm.conf` (after running
  `scripts/hardware_profile.py dump --output FILE` and `validate FILE`).
  `STEALTHVM_HW_PROFILE_MAP` defaults to
  `${STEALTHVM_ROOT}/templates/hardware-profile.map.json`; `STEALTHVM_HW_PROFILE_ENV`
  defaults to `/opt/stealthvm/hardware-profile.env` (0600).
- `lib/common.sh` sources `lib/hardware-profile.sh`; `load_config()` applies the
  manifest **after** sourcing the config file and its `conf.d` fragments, so config
  defaults cannot silently override the authoritative identity. It sets the values
  in memory only. Module 00, which runs as root, is the only one that writes
  `STEALTHVM_HW_PROFILE_ENV`; it replaces that file together with `profile-env`, or
  leaves both as they were.
- Module 29 calls `hwprofile_strict_check` for CPUID/SMBIOS/NIC/TPM/disk/ACPI
  WAET·DMAR·IVRS provenance and fails closed on a missing/tampered value.
  With `STEALTHVM_HW_PROFILE_JSON` empty, behavior is identical to the legacy
  profile-only configuration.
- `ACPI_WAET_MODE=native` (module 09) also reads `STEALTHVM_HW_PROFILE_JSON`
  and consumes `acpi.present.WAET`.
- Tests: `tests/test_hardware_profile.py` (standalone utility) and
  `tests/check-hardware-profile-integration.sh` (project wiring, synthetic
  manifest, override/fail-closed cases).
