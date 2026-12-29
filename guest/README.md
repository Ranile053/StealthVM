# StealthVM guest-side QA image finalization

Scripts that run **inside the Windows QA guest** to produce a clean, reusable
image. Full design: [`../docs/qa-image-finalization.md`](../docs/qa-image-finalization.md).

## Default entry point

```powershell
# elevated. ALWAYS applies cleanup, strict-verifies, writes a JSON report,
# exits non-zero if residue remains.
powershell -ExecutionPolicy Bypass -File guest\finalize-qa-image.ps1 `
    -ReportDir C:\StealthVM\reports -VmName "<VM_NAME>" -VmUuid "<SMBIOS_SYS_UUID>"
```

Copy the printed `REPORT_PATH=...` JSON to the host's
`STEALTHVM_QA_FINALIZE_REPORT` path; `modules/07-deploy.sh` requires it clean and
VM-bound before deploying (default-on).

## Files

- `finalize-qa-image.ps1` — orchestrator (default-on, fail-closed).
- `lib/GuestResidue.ps1` — shared residue model (cleanup + strict verify + report).
- `cleanup.ps1` — interactive cleanup; read-only by default, `-Apply` to remove.
- `verify.ps1` — broad interactive scan; `-ResidueStrict` for the machine gate.
- `sysprep-generalize.ps1` — identity reset (`sysprep /generalize`), run AFTER a
  clean finalize (`-RequireFinalizeReport <json>` enforces the order).
- `unattend.xml.template` — copy to `unattend.xml`, fill `@PLACEHOLDER@`s
  (product key supplied at specialize time; new `ComputerName=*`).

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
