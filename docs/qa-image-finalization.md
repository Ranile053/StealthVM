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
| `guest/lib/GuestMaintenance.ps1` | guest | Event log, WMI and Setup log actions. Separate options only, with backup and approval reference. |
| `guest/finalize-qa-image.ps1` | guest | **Default image-build entry point.** Always applies cleanup, runs strict verify, writes a JSON report, exits non-zero on residue or an incomplete observation. |
| `guest/cleanup.ps1` | guest | Interactive cleanup. Read-only by default; `-Apply` to remove the listed residue. Uses the shared model. |
| `guest/verify.ps1` | guest | Interactive broad scan (default) **plus** `-ResidueStrict` machine gate over the shared residue set. |
| `guest/sysprep-generalize.ps1` | guest | Identity reset: runs `sysprep /generalize`. Can require a clean finalize report first. Keeps all logs unless asked. |
| `guest/unattend.xml.template` | guest | Specialize-time new ComputerName + product key; generalize-time device re-detect; OOBE skip. |
| `modules/07-deploy.sh` | host | Deploy module with the **finalization gate** (`require_finalization_report`). |
| `stealthvm.conf.example` | host | Gate knobs (default-on + documented opt-out). |
| `tests/check-guest-finalize-pipeline.sh` | host | Static + functional gate (wired into `install.sh --self-check`). |
| `tests/check-guest-residue-model.sh` | Windows | Runs the guest scripts on a simulated guest (Windows PowerShell 5.1). |
| `tests/check-finalize-report-schema.py` | host | Report schema, counts, no-secret, independent sha recompute. |

The same `Get-VmcResidueInventory` function backs cleanup's apply set **and**
strict verify's pass/fail set, so "what is removed" and "what is checked" are
provably identical.

## Build-time usage (inside the guest, elevated)

```powershell
# Default: ALWAYS applies cleanup, strict-verifies, writes a report, fails on residue.
powershell -NoProfile -ExecutionPolicy RemoteSigned -File guest\finalize-qa-image.ps1 `
    -ReportDir C:\StealthVM\reports `
    -VmName    "win11-qa" `
    -VmUuid    "12345678-90ab-cdef-1234-567890abcdef"   # = host SMBIOS_SYS_UUID (binding)

# exit 0 = clean (image finalized) | 1 = residue remains
# exit 2 = could not run, report not saved, or an observation was incomplete
# prints: REPORT_PATH=C:\StealthVM\reports\qa-finalize-win11-qa-YYYYMMDD-HHMMSS-<8 hex>.json
```

A run never replaces an existing report. An exit code of 2 after the `[APPLY]`
line means that residue may already have been removed; the message says so.

Then copy that JSON to the host path configured in `STEALTHVM_QA_FINALIZE_REPORT`.

Interactive/manual use is still supported:

```powershell
powershell -NoProfile -ExecutionPolicy RemoteSigned -File guest\cleanup.ps1            # read-only inventory
powershell -NoProfile -ExecutionPolicy RemoteSigned -File guest\cleanup.ps1 -Apply     # remove
powershell -NoProfile -ExecutionPolicy RemoteSigned -File guest\verify.ps1 -ResidueStrict   # pass/fail, exit!=0 on residue
```

`cleanup.ps1` exits 1 if a removal failed and 2 if something could not be
observed. `-Apply` changes only the residue it lists; see `guest/README.md` for
the separate event log and WMI options.

A documented allowlist excuses specific residue (one entry per line; `#` starts a
comment at the start of a line or after a space):

| Entry | Keeps |
|---|---|
| service name | the service and its driver file |
| driver file name or full path, `oemN.inf`, ProductCode | that item |
| `vendor:<name>` | everything of `virtio`, `qemu`, `vmware`, `virtualbox`, `parallels` or `hyperv` |
| full registry path (`HKLM\...`, `HKLM:\...`, `HKEY_LOCAL_MACHINE\...`) | the key with everything below it. The path of a parent key or of a subkey also keeps the key. `*` stands for part of one path segment. |
| device instance ID (`PCI\VEN_...`) | the ghost device and its key under `Enum` |

Registry entries are compared with the actual key that would be deleted. If an
entry might mean a key but that is not certain, for example only `VEN_15AD&DEV_0740`,
the key is kept and reported as an incomplete observation, so the image is not
finalized until the entry has the full path.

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
  `SOFTWARE\Parallels\Tools`. An `Enum` key that holds a present device is not
  removed (see "Present devices" below).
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
3. Services behind every NIC, unless its status is `Disconnected`, `Disabled`,
   `Not Present` or `Down`.
4. The drivers of all devices above that disk and those NICs, and the registry
   keys of these devices.
5. **Fail-safe:** if a lookup for 1-3 fails or returns an empty device ID or
   service name, **nothing at all is removed**. The candidates are recorded as
   `kept-undeterminable`, the reasons are listed in `incomplete_observations`,
   `detection_uncertain` and `mode.cleanup_applied` show it, and finalize exits 2.

A driver file is kept as long as its service is still installed. Uninstalling a
product runs the vendor's uninstaller, which decides itself which drivers it
removes.

The `VEN_1AF4` PCI enum key is preserved whole when virtio storage is
boot-critical (the boot subkey cannot be isolated safely).

### Present devices (identities set by the host)

The `Enum` rules match vendor IDs, so they also match devices the VM has right
now, for example the QEMU xHCI controller (`PCI\VEN_1B36&DEV_000D`) or fw_cfg
(`ACPI\QEMU0002`). Such a key is not residue: the host presents the device, and
deleting its key inside the guest would not take the device away. This repository
does not currently remove or rename either of these two, so they are expected to
stay listed.

- A key that holds at least one present device (`Get-PnpDevice -PresentOnly`,
  which includes disabled devices and devices without a driver) is not deleted.
  It is listed in `protected_items` with the reason
  `key of a present device (identity set by the host/hypervisor)` and recorded as
  `kept-protected`; the device is also listed in `host_controlled_devices`. A key
  already kept for another reason above shows that reason.
- A passing report therefore **does not** mean that the guest shows no VM device
  identity. It means that no removable residue remains.
- The whole key is kept even if it also holds nodes that are no longer present.
  Those nodes are still handled as ghost devices.
- A key that holds no present device is residue as before.
- If the present devices cannot be listed, or none is listed, the registry step
  removes no `Enum` key, the failure is in `incomplete_observations`, and
  finalize exits 2. Other residue is still removed in that run, including ghost
  devices.
- A removal that fails is still recorded as `failed`; nothing is retried with
  more rights and no permission is changed.

## Report: schema, binding, and excluded secrets

Fixed schema `stealthvm.qa-finalize` v1.0 (see
`tests/fixtures/sample-finalize-report.json`). Key fields: `generated_utc`,
`host` (hostname, os_caption/version/build/arch, ps_version), `image_identity`
(vm_name, vm_uuid, image_id, identity_source), `mode`, `checks[]`,
`incomplete_observations[]`, `cleanup_summary`,
`residue_items[]`, `protected_items[]`, `cleanup_actions[]`, `protected_devices`,
`host_controlled_devices[]`, `summary`, `overall_pass`, and `evidence_sha256`.

`overall_pass` is true only if no residue remains **and** `summary.unknown` is 0.
A lookup that failed is listed in `incomplete_observations`, and its category has
the result `unknown` instead of `clean`. `cleanup_actions` and `cleanup_summary`
record what the removal step reported, including failed commands; the verdict
comes from the scan after it. `sysprep-generalize.ps1 -RequireFinalizeReport`
accepts only a report with these fields, the right types and a clean result.
Reports written before these fields existed always say `unknown: 0`, so create
a new one instead of relying on an old one.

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

- `tests/check-guest-finalize-pipeline.sh` — static checks (defaults, coverage,
  the list of places that may change the guest, execution policy, no-secret
  reads, host-gate wiring) **plus** functional tests: the Python schema gate on
  the fixture and on damaged copies of it, and 14 host deploy-gate scenarios
  (clean/missing/empty/not-clean/stale/wrong-name/wrong-uuid/bad-schema/
  name-only-refused/name-only-allowed/identity-bound/identity-mismatch/two opt-outs).
  A gate that crashes does not count as a refusal. Wired into
  `install.sh --self-check`. Exit 2 = an input file is missing, 77 = no Python.
- `tests/check-guest-residue-model.sh` — runs copies of all guest scripts with
  Windows PowerShell 5.1 on a simulated guest: failed and empty lookups, the
  registry allowlist, keys of present devices, failed removals, exit codes, report files, log and WMI
  options, sysprep preconditions. Also starts the first-boot command of the
  unattend template. Exits 77 where Windows PowerShell 5.1 is not available, so
  run it on a Windows machine before a release.
- `tests/check-finalize-report-schema.py` — types of all fields, agreement of
  lists, counts and verdict, forbidden secret-key/value scan, and an independent
  `evidence_sha256` recompute.
- `tests/gen-sample-finalize-report.ps1` — regenerates the committed fixture from
  the pure report builder.

### What is not verified

The simulated guest replaces the registry, PnP, `pnputil`, `sc.exe`, `wevtutil`,
`winmgmt`, `mofcomp`, the uninstallers and Sysprep. Their real behaviour, a
reboot after cleanup and the first boot after `/generalize` need a run on an
actual Windows guest before production use.

This includes `Enum` keys that hold no present device. A real guest refused to
delete the keys of two present devices with "Cannot delete a subkey tree because
the subkey does not exist", a message .NET also gives when a key cannot be opened
for writing. It may therefore refuse stale keys too: the registry step would then
record `failed`, and the removal would rest on `pnputil /remove-device`. Whether
`pnputil` also drops the emptied device ID key is not verified. If that key stays,
it keeps being reported as residue; an allowlist entry with its full `HKLM` path
excuses it and is recorded in the report.
