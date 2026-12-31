# StealthVM guest-side QA image finalization

Scripts that run **inside the Windows QA guest** to produce a clean, reusable
image. Full design: [`../docs/qa-image-finalization.md`](../docs/qa-image-finalization.md).

## Default entry point

```powershell
# elevated. ALWAYS applies cleanup, strict-verifies, writes a JSON report.
# exit 0 = clean | 1 = residue remains | 2 = could not run, could not save the
# report, or could not observe everything
powershell -NoProfile -ExecutionPolicy RemoteSigned -File guest\finalize-qa-image.ps1 `
    -ReportDir C:\StealthVM\reports -VmName "<VM_NAME>" -VmUuid "<SMBIOS_SYS_UUID>"
```

`RemoteSigned` applies to this process only, and a Group Policy setting overrides
it. Scripts that still carry a download mark are refused: sign them, or review
them and run `Unblock-File`.

Copy the printed `REPORT_PATH=...` JSON to the host's
`STEALTHVM_QA_FINALIZE_REPORT` path; `modules/07-deploy.sh` requires it clean and
VM-bound before deploying (default-on).

## Files

- `finalize-qa-image.ps1` — orchestrator (default-on, fail-closed).
- `lib/GuestResidue.ps1` — shared residue model (cleanup + strict verify + report).
- `lib/GuestMaintenance.ps1` — event log, WMI and Setup log actions with backup.
- `cleanup.ps1` — interactive cleanup; read-only by default, `-Apply` to remove.
- `verify.ps1` — broad interactive scan; `-ResidueStrict` for the machine gate.
- `sysprep-generalize.ps1` — identity reset (`sysprep /generalize`), run AFTER a
  clean finalize (`-RequireFinalizeReport <json>` enforces the order).
- `unattend.xml.template` — copy to `unattend.xml`, fill `@PLACEHOLDER@`s
  (product key supplied at specialize time; new `ComputerName=*`).

## What each option changes

| Command | Changes | Leaves alone |
|---|---|---|
| `finalize-qa-image.ps1` | the residue it lists (products, services, driver files, DriverStore packages, registry keys, ghost devices) | event logs, WMI, Setup logs |
| `cleanup.ps1` | nothing | everything |
| `cleanup.ps1 -Apply` | the same residue as finalize | event logs, WMI, Setup logs |
| `cleanup.ps1 -Apply -ClearEventLog <names>` | also clears the named event logs | other logs |
| `cleanup.ps1 -Apply -RecompileWmiMof` | also runs `mofcomp` on `System32\wbem\*.mof`, except `*uninstall*` and `*remove*` | |
| `sysprep-generalize.ps1` | runs `sysprep /generalize` | all logs |
| `sysprep-generalize.ps1 -ClearSetupLogs` | also removes `setupact.log`, `setuperr.log`, `setup.etl`, `diagerr.xml` and `diagwrn.xml` from the two Panther folders | every other file there, for example `unattend.xml` |
| `sysprep-generalize.ps1 -ClearEventLog <names>` | also clears the named event logs | other logs |

The log and WMI options destroy or rewrite general operating history, so they
are never part of a default run. Each one needs `-MaintenanceBackupDir <folder>`
and `-ApprovalRef <ticket>`; without both the script exits 2 before it changes
anything. Backups and a record (`maintenance.txt`) go to a new subfolder. Choose
a folder outside the image, or the backups become part of it.

Nothing is removed while the services of the system disk or of an active NIC
are unknown. See "Boot / active-NIC protection" in the design document.

A registry key under `Enum` that holds a present device is not residue: it is
reported as kept, because the host supplies that device. See "Present devices"
in the design document.

## Ordering

build-time `finalize-qa-image.ps1` (PASS) → `sysprep-generalize.ps1`
(`/generalize /shutdown`) → deploy: unattend specialize (new name, key, new
machine SID/GUID) → first-boot strict verify. Deleting event logs does **not**
reset the machine GUID; `sysprep /generalize` does.

## Secrets

Reports never store product keys, passwords, or the Windows MachineGuid. The
`vm_uuid` in a report is the caller-supplied VM identity used for host-gate
binding, not the Windows machine GUID.

## Runtime / boundary

Windows PowerShell 5.1+ (Desktop), elevated; files are UTF-8 **with BOM**
(AR-67). Real device/registry/sysprep actions require an actual Windows guest and
are not exercised by the host-side test gates.
