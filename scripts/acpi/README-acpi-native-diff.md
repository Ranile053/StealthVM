# `acpi-native-diff.py` — native-vs-guest ACPI parity check

Compares two ACPI table dumps (a real-machine **native** reference and a
QA **guest**/VM) and reports tables that are **missing**, **extra**, or
**differing**, so a guest can be validated against a real hardware profile
instead of silently carrying QEMU's generic set. WAET is compared like any
other table, so an `ACPI_WAET_MODE=omit` guest shows up immediately against
a native dump that carries WAET (and matches a native dump that does not).

See `patches/qemu-acpi/README.md` → "WAET policy" for how the guest's WAET
emission is controlled.

## Capturing dumps

Run each capture **on the machine whose firmware you want** (native = the
real host; guest = inside the running VM).

### Option A — sysfs (no tools, Linux)

```sh
# One raw binary per table, named by signature; dynamic/ holds runtime SSDTs.
dst=./acpi-native            # or ./acpi-guest inside the VM
mkdir -p "$dst"
cp -r /sys/firmware/acpi/tables/* "$dst"/     # needs root for some tables
# (the dynamic/ subdir is copied along; the tool walks it recursively)
```

### Option B — acpidump (acpica-tools; Arch: acpica)

```sh
dst=./acpi-native
mkdir -p "$dst" && cd "$dst"
sudo acpidump -b          # writes one <sig>.dat raw binary per table here
# (acpidump without -b writes a single text file; this tool wants the -b
#  raw binaries, one file per table)
```

Either layout works: the tool parses each regular file's 36-byte ACPI
header and keys on the signature **inside** the table, so filename suffixes
(`SSDT1`, `*.dat`, …) do not matter.

## Running

```sh
# text report (default)
python3 -I scripts/acpi/acpi-native-diff.py ./acpi-native ./acpi-guest

# machine-readable
python3 -I scripts/acpi/acpi-native-diff.py --json ./acpi-native ./acpi-guest

# widen/replace the dynamic-table allowlist (prefixes; '' disables it)
python3 -I scripts/acpi/acpi-native-diff.py --dynamic SSDT,OEM,FACS,BERT \
        ./acpi-native ./acpi-guest
```

Run with `python3 -I` (isolated): the tool reads untrusted dump bytes but
imports only the standard library, and `-I` stops a planted module beside
the dump from being imported.

## Exit codes

| code | meaning |
|------|---------|
| `0`  | clean match — every non-dynamic table matches, both dumps valid |
| `1`  | mismatch — ≥1 missing / extra / differing non-dynamic table |
| `2`  | usage/data error — bad args, or a dump dir missing / empty / with no parseable ACPI table (**never** reported as a pass) |

## Dynamic-table normalization

Signatures in the `--dynamic` allowlist (default `SSDT,OEM,FACS`) are
matched by **prefix**; their presence/count/field differences are printed
under `NORMALIZED` but do **not** affect the verdict — these legitimately
vary between machines/boots (dynamically-loaded SSDTs, the FACS hardware
signature/waking vector, OEMx overlays). Everything else (APIC/MADT, DMAR,
IVRS, SRAT, PPTT, FACP, WAET, …) is compared strictly on signature, length,
checksum, revision, OEM ID, OEM Table ID, OEM revision, and a sha256 of the
whole table.

## Tests

`tests/check-acpi-native-diff.sh` builds synthetic fixtures (valid headers +
checksums) covering WAET present/absent, DMAR/IVRS/APIC/PPTT/SRAT diffs,
dynamic normalization, the error cases above, and the JSON output.
