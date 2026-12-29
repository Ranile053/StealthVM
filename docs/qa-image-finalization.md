# StealthVM QA Windows image finalization pipeline (R23)

Turns the interactive guest cleanup/verify scripts into a deterministic,
default-on, non-interactive image-finalization pipeline and gates host-side
deployment on a clean, VM-bound finalization report.

> R23 context: KVM/QEMU cannot clean a guest's registry keys, installed guest
> tools, drivers, or stale devices from the host. Those must be removed **inside
> the guest** before an image is reused. This pipeline does that, proves it, and
> refuses to deploy an image that hasn't been proven clean.

## Components

| File | Side | Role |
|------|------|------|
| `guest/lib/GuestResidue.ps1` | guest | Single source of truth: vendor signatures, enumeration, boot/NIC protection, removal engine, pure report builder + canonical sha256. |
| `guest/finalize-qa-image.ps1` | guest | **Default image-build entry point.** Always applies cleanup, runs strict verify, writes a JSON report, exits non-zero on residue. |
| `guest/cleanup.ps1` | guest | Interactive cleanup. Read-only by default; `-Apply` to remove. Uses the shared model. |
| `guest/verify.ps1` | guest | Interactive broad scan (default) **plus** `-ResidueStrict` machine gate over the shared residue set. |
| `guest/sysprep-generalize.ps1` | guest | Identity reset: clears Setup/provisioning logs, runs `sysprep /generalize`. Can require a clean finalize report first. |
| `guest/unattend.xml.template` | guest | Specialize-time new ComputerName + product key; generalize-time device re-detect; OOBE skip. |
| `modules/07-deploy.sh` | host | Deploy module with the **finalization gate** (`require_finalization_report`). |
| `stealthvm.conf.example` | host | Gate knobs (default-on + documented opt-out). |
| `tests/check-guest-finalize-pipeline.sh` | host | Static + functional gate (wired into `install.sh --self-check`). |
| `tests/check-finalize-report-schema.py` | host | Report schema + no-secret + independent sha recompute. |

The same `Get-VmcResidueInventory` function backs cleanup's apply set **and**
strict verify's pass/fail set, so "what is removed" and "what is checked" are
provably identical.

## Build-time usage (inside the guest, elevated)

```powershell
# Default: ALWAYS applies cleanup, strict-verifies, writes a report, fails on residue.
powershell -ExecutionPolicy Bypass -File guest\finalize-qa-image.ps1 `
    -ReportDir C:\StealthVM\reports `
    -VmName    "win11-qa" `
    -VmUuid    "12345678-90ab-cdef-1234-567890abcdef"   # = host SMBIOS_SYS_UUID (binding)

# exit 0 = clean (image finalized) | 1 = residue remains | 2 = could not run
# prints: REPORT_PATH=C:\StealthVM\reports\qa-finalize-win11-qa-YYYYMMDD-HHMMSS.json
```

Then copy that JSON to the host path configured in `STEALTHVM_QA_FINALIZE_REPORT`.

Interactive/manual use is still supported:

```powershell
powershell -ExecutionPolicy Bypass -File guest\cleanup.ps1            # read-only inventory
powershell -ExecutionPolicy Bypass -File guest\cleanup.ps1 -Apply     # remove
powershell -ExecutionPolicy Bypass -File guest\verify.ps1 -ResidueStrict   # pass/fail, exit!=0 on residue
```

A documented allowlist excuses specific residue (one entry per line, `#`
comments; entry = service/INF/key/instance-id/ProductCode, or `vendor:<name>`):

```powershell
guest\finalize-qa-image.ps1 -ReportDir ... -AllowlistPath C:\StealthVM\allow.txt
```

Using an allowlist is recorded in the report (`mode.allowlist_used`,
`mode.allowlist_entries`).

## Correct whole-image ordering

```
1. build-time cleanup + strict verify     guest\finalize-qa-image.ps1   (must PASS)
2. sysprep generalize + shutdown           guest\sysprep-generalize.ps1  (-RequireFinalizeReport ties to step 1)
3. deploy / first boot:
     unattend specialize  -> new ComputerName (*), product key, new machine SID/GUID (from generalize)
     SetupComplete        -> first-boot strict verify (unattend RunSynchronous)
4. host deploy gate                        modules/07-deploy.sh verifies the step-1 report before start
```

**Identity reset is done by `sysprep /generalize`, not by deleting event logs.**
Clearing logs only removes history; a new machine SID / machine GUID is produced
by generalize on the next boot. The template sets `ComputerName=*` (new random
name) and supplies the product key at specialize time.

## Cleanup coverage (evidence-based only)

- **Installed products** (read-only `Uninstall` hive, never `Win32_Product`):
  VMware Tools, VirtualBox Guest Additions, Parallels Tools, Hyper-V Integration
  Services (downloadable package), QEMU guest agent, SPICE guest tools.
- **Services** (`...\CurrentControlSet\Services`): virtio (`viostor`, `vioscsi`,
  `netkvm`, `vioser`, `balloon`, `pvpanic`, …), VMware (`vmci`, `vmhgfs`,
  `VMTools`, `vmxnet3`, …), VBox (`VBoxGuest/Mouse/SF/Service/Video`), Parallels
  (`prl_*`), Hyper-V integration components (`vmicheartbeat`, `vmickvpexchange`,
  `vmicshutdown`, `vmictimesync`, `vmicvss`, `vmicrdv`, `vmicguestinterface`),
  QEMU/SPICE agents.
- **Driver binaries** under `System32\drivers` for the above.
- **DriverStore** packages via `pnputil /enum-drivers` → `/delete-driver … /uninstall /force`.
- **Registry** (Enum/Services/vendor Software hives): `Enum\PCI\VEN_1AF4` (VirtIO),
  `VEN_1B36` (QEMU), `VEN_80EE` (VBox), `VEN_15AD` (VMware), `Enum\ACPI\QEMU*`,
  `VBOX*`, `SOFTWARE\Oracle\VirtualBox Guest Additions`, `SOFTWARE\VMware, Inc.\VMware Tools`,
  `SOFTWARE\Parallels\Tools`.
- **Ghost devices**: non-present PnP nodes (`DEVMGR_SHOW_NONPRESENT_DEVICES`) whose
  instance IDs match VM vendor IDs, removed via `pnputil /remove-device`.
- **Host-controlled device names**: reported only. PCI/ACPI identities (names,
  hardware IDs) are set by the hypervisor and **cannot be changed from inside the
  guest** — change them host-side (`modules/10-smbios-hardening.sh`,
  `modules/12-nic-hardening.sh`).

### Boot / active-NIC protection (never removed)

The removal engine refuses to delete the storage driver backing the system/boot
volume or the driver backing an active NIC:

1. Boot-start services (`Start=0/1`) for `viostor`/`vioscsi`/`storvsc`.
2. The service resolved from the system drive → physical disk → PnP parent
   controller.
3. Services behind any NIC with link **Up**.
4. **Fail-safe:** if any of the above cannot be determined, *every* storage/net
   service in the signature set is preserved and `detection_uncertain=true` is
   recorded in the report. The pipeline can never silently delete a boot/active
   driver.

The `VEN_1AF4` PCI enum key is preserved whole when virtio storage is
boot-critical (the boot subkey cannot be isolated safely).

## Report: schema, binding, and excluded secrets

Fixed schema `stealthvm.qa-finalize` v1.0 (see
`tests/fixtures/sample-finalize-report.json`). Key fields: `generated_utc`,
`host` (hostname, os_caption/version/build/arch, ps_version), `image_identity`
(vm_name, vm_uuid, image_id, identity_source), `mode`, `checks[]`,
`residue_items[]`, `protected_items[]`, `cleanup_actions[]`, `protected_devices`,
`host_controlled_devices[]`, `summary`, `overall_pass`, and `evidence_sha256`.

`evidence_sha256` = SHA-256 (UTF-8) of newline-joined records of identity +
per-check structured verdicts (id, category, result, residue_count,
protected_count) + summary counts (US = U+001F). The exact algorithm is in the
report's `canonicalization` field and is recomputed independently by the Python
gate, so PowerShell and Python agree byte-for-byte.

**Intentionally excluded (never stored):** Windows product key, account
passwords, the Windows **MachineGuid** (`HKLM\SOFTWARE\Microsoft\Cryptography\
MachineGuid`), `DigitalProductId`, and other secrets. `image_identity.vm_uuid`
is the **caller-supplied** VM/libvirt domain UUID used only for host-gate binding
— it is *not* the Windows MachineGuid and is not harvested from inside the guest.
(Binding to VM name/UUID satisfies "do not accept a report from another VM/host";
the Windows machine GUID is a different value and is deliberately not recorded.)

## Host deploy gate (`modules/07-deploy.sh`)

`require_finalization_report` runs before any disk/TPM/define/start work on the
`all`, `disk`, `define`, `start` and `iso` paths. It refuses deployment (fail-closed, `die`)
when the configured report is missing, not valid JSON, the wrong schema, not
clean (`overall_pass != true`), stale (older than
`STEALTHVM_QA_FINALIZE_MAX_AGE_HOURS`, default 168h), or bound to a different VM.

The gate uses the following report fields. It does not authenticate the host.

- report `vm_name` **must** equal `VM_NAME` (case-insensitive);
- if `SMBIOS_SYS_UUID` is set and the report carries a `vm_uuid`, they **must** match;
- if `STEALTHVM_QA_IMAGE_IDENTITY` is set, the report `image_id` **must** match;
- if no UUID/identity token is available, deployment is refused unless
  `STEALTHVM_QA_ALLOW_NAME_ONLY_BINDING=1` (name-only, explicitly opted in).

### Knobs (`stealthvm.conf.example`, default-on)

```sh
STEALTHVM_QA_FINALIZE_GATE=1                       # default ON
STEALTHVM_QA_FINALIZE_REPORT="/opt/stealthvm/qa-reports/${VM_NAME}-finalize.json"
STEALTHVM_QA_FINALIZE_MAX_AGE_HOURS=168            # staleness
#STEALTHVM_QA_IMAGE_IDENTITY="win11-qa-gold-2026Q4"
STEALTHVM_QA_ALLOW_NAME_ONLY_BINDING=0
# Opt-out for the report only
STEALTHVM_ALLOW_UNFINALIZED_IMAGE=0
#STEALTHVM_QA_FINALIZE_GATE=0
```

Disabling the report gate leaves domain, storage, schema and TPM checks
in place. The report parser requires Python. Module 07 separately requires
Python 3 for domain XML and a configured UUID even when a report was
accepted by image ID or by name alone. Existing domains with managed save
are refused for redefinition. The start path checks the saved image if present.

## Tests

- `tests/check-guest-finalize-pipeline.sh` — static coverage (defaults→Apply,
  strict verify, fail-closed exit codes, registry/device/boot-protection markers,
  schema fields, no-secret reads, host-gate wiring) **plus** functional tests:
  the Python schema gate on the fixture and 14 host deploy-gate scenarios
  (clean/missing/empty/not-clean/stale/wrong-name/wrong-uuid/bad-schema/
  name-only-refused/name-only-allowed/identity-bound/identity-mismatch/two opt-outs).
  Wired into `install.sh --self-check`.
- `tests/check-finalize-report-schema.py` — schema + type validation, forbidden
  secret-key/value scan, and an independent `evidence_sha256` recompute.
- `tests/gen-sample-finalize-report.ps1` — regenerates the committed fixture from
  the pure report builder.

### What is verified here vs. on a real guest

Verified in this environment: PowerShell 5.1 **parser/syntax** checks on every
`.ps1`; the **pure** report builder, canonicalization and SHA-256 (executed);
the Python schema/secret/sha gate; the host deploy-gate logic (executed against
synthetic reports); Bash/Python syntax.

**Not verified here (requires a real Windows guest):** actual device/registry/
DriverStore enumeration and removal, product uninstall, `pnputil`/`sysprep`
execution, and boot/active-NIC detection against real hardware. Those paths are
written defensively (fail-safe preservation) but must be validated on a Windows
guest before production use. `pwsh` (PowerShell 7) is not installed here; checks
used Windows PowerShell 5.1, the documented runtime.
