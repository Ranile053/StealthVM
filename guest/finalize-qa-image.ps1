# ===============================================================
#  StealthVM — Windows QA image finalization orchestrator
#  DEFAULT image-build entry point (unattended, non-interactive).
#
#  Flow (fail-closed):
#    1. ALWAYS applies cleanup (removal engine, -Apply) — not a dry run.
#    2. Runs STRICT residue verification over the SAME residue set.
#    3. Writes a machine-readable JSON report to -ReportDir and prints
#       its path.
#    4. Exits NON-ZERO if any non-allowlisted residue remains or if
#       anything could not be observed.
#  If the services of the system disk or of an active NIC cannot be
#  determined, step 1 removes NOTHING and the result is exit 2.
#
#  Runtime: Windows PowerShell 5.1+ (Desktop). Encoding: UTF-8 WITH BOM
#  (AR-67). Must run elevated.
#
#  Correct whole-image ordering (see guest/README.md):
#    build-time cleanup/verify (THIS script)
#      -> sysprep /generalize /shutdown (guest/sysprep-generalize.ps1)
#      -> unattend specialize / first-boot finalize + verify
#
#  Exit codes:
#    0  clean: strict verify was complete and found no residue
#    1  residue remains after cleanup (image NOT finalized)
#    2  could not run, could not save the report, or an observation was
#       incomplete (image NOT finalized; residue may remain as well)
# ===============================================================

#Requires -RunAsAdministrator

[CmdletBinding()]
param(
    # Caller-provided report directory (REQUIRED). The JSON report is
    # written here and its path printed to stdout.
    [Parameter(Mandatory = $true)]
    [string]$ReportDir,

    # Identity binding (host-side gate matches these). vm_uuid is the
    # VM/libvirt domain UUID (NOT the Windows MachineGuid). Supplying
    # them lets the host gate reject a report from another VM/host.
    [string]$VmName = $env:COMPUTERNAME,
    [string]$VmUuid = "",
    [string]$ImageId = "",

    # Optional documented residue allowlist file (one entry/line; '#'
    # comments). Using it is recorded in the report (mode.allowlist_used).
    [string]$AllowlistPath = "",

    # Escape hatch for legacy/manual images only: skip the apply step and
    # produce a verify-only report. NOT the default; the default ALWAYS
    # applies cleanup.
    [switch]$VerifyOnly,

    [string]$ToolVersion = "R23"
)

$ErrorActionPreference = "Stop"

# Write-Error would end the script with exit code 1 under "Stop".
function Die2([string]$msg) { [Console]::Error.WriteLine("[ERROR] $msg"); exit 2 }
$stage = "nothing was changed"
trap { Die2 "unexpected error ($stage): $($_.Exception.Message)" }

# --- locate and load the shared residue model -------------------
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$model = Join-Path $here "lib\GuestResidue.ps1"
if (-not (Test-Path $model)) { Die2 "shared model not found: $model" }
. $model

# --- prepare report dir -----------------------------------------
try {
    if (-not (Test-Path -LiteralPath $ReportDir)) { New-Item -ItemType Directory -Path $ReportDir -Force -ErrorAction Stop | Out-Null }
    $probe = Join-Path $ReportDir (".vmc-write-probe-{0}.tmp" -f ([guid]::NewGuid().ToString("N")))
    Set-Content -LiteralPath $probe -Value "probe" -ErrorAction Stop
    Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue
} catch { Die2 "report directory not writable: $ReportDir ($($_.Exception.Message))" }

# --- allowlist ---------------------------------------------------
$allow = @()
try { $allow = @(Read-VmcAllowlist -Path $AllowlistPath) } catch { Die2 $_.Exception.Message }

Write-Host ""
Write-Host "================================================" -ForegroundColor Cyan
Write-Host "  StealthVM QA image finalization" -ForegroundColor Cyan
Write-Host ("  mode: {0}" -f $(if ($VerifyOnly) { "VERIFY-ONLY (legacy opt-out)" } else { "APPLY (default)" })) -ForegroundColor Cyan
Write-Host "================================================" -ForegroundColor Cyan

# --- 1. apply cleanup (DEFAULT, always) -------------------------
$applied = $false
$actions = @()
$preInv = Get-VmcResidueInventory -Allowlist $allow
if ($VerifyOnly) {
    Write-Host "[SKIP] cleanup apply skipped (-VerifyOnly) — producing verify-only report" -ForegroundColor Yellow
    $actions = Invoke-VmcRemoval -Inventory $preInv -Apply:$false   # dry-run record only
} else {
    Write-Host "[APPLY] removing VM-tool residue (boot/active drivers protected)..." -ForegroundColor Yellow
    $applied = Test-VmcProtectionComplete $preInv.protection
    if ($applied) { $stage = "cleanup was applied, its result was not verified" }
    else { Write-Host "[BLOCKED] services of the system disk or an active NIC were not determined; nothing is removed" -ForegroundColor Red }
    $actions = Invoke-VmcRemoval -Inventory $preInv -Apply:$true
}

# --- 2. strict verification over the SAME residue set -----------
Write-Host "[VERIFY] strict residue scan..." -ForegroundColor Cyan
$postInv = Get-VmcResidueInventory -Allowlist $allow
$hostCtl = Get-VmcHostControlledDevices

# --- 3. build + write report ------------------------------------
$hostInfo = Get-VmcHostInfo
$identity = @{
    vm_name         = $VmName
    vm_uuid         = $VmUuid
    image_id        = $ImageId
    identity_source = $(if ($VmUuid) { "caller-supplied" } else { "computer-name-only" })
}

$report = New-VmcFinalizeReport `
    -HostInfo $hostInfo `
    -Identity $identity `
    -Items $postInv.items `
    -Actions $actions `
    -Protection $postInv.protection `
    -HostControlled $hostCtl `
    -Allowlist $allow `
    -CleanupApplied $applied `
    -StrictVerify $true `
    -ToolVersion $ToolVersion `
    -Incomplete $postInv.incomplete

# Two names can become the same safe name within one second, so the file name
# also has a random part and an existing report is never replaced.
$stamp = (Get-Date).ToUniversalTime().ToString("yyyyMMdd-HHmmss")
$safeVm = ($VmName -replace '[^0-9A-Za-z_.-]', '_')
$reportPath = Join-Path $ReportDir ("qa-finalize-{0}-{1}-{2}.json" -f $safeVm, $stamp, [guid]::NewGuid().ToString("N").Substring(0, 8))
# ConvertTo-Json depth must cover nested arrays/objects.
try { Write-VmcJsonFile -Object $report -Path $reportPath -Depth 12 -NoClobber }
catch { Die2 "report was not saved ($stage): $($_.Exception.Message)" }

Write-Host ""
Write-Host ("[SUMMARY] residue_items={0} protected_items={1} unknown={2} removed={3} failed={4} cleanup_applied={5}" -f `
    $report.summary.residue_items, $report.summary.protected_items, $report.summary.unknown, `
    $report.cleanup_summary.removed, $report.cleanup_summary.failed, $report.mode.cleanup_applied) -ForegroundColor Gray
foreach ($o in $report.incomplete_observations) {
    Write-Host ("[UNKNOWN] {0}: {1}" -f $o.category, $o.detail) -ForegroundColor Yellow
}

# Machine-readable path line (stable prefix for callers/log scrapers).
Write-Host ("REPORT_PATH={0}" -f $reportPath)
Write-Output $reportPath

# --- 4. fail-closed exit ----------------------------------------
if ($report.overall_pass) {
    Write-Host "[PASS] no residue remains — image finalized." -ForegroundColor Green
    exit 0
} elseif ($report.summary.unknown -gt 0) {
    Write-Host "[INCOMPLETE] not everything could be observed — image NOT finalized (see report)." -ForegroundColor Red
    exit 2
} else {
    Write-Host "[FAIL] residue remains after cleanup — image NOT finalized (see report)." -ForegroundColor Red
    exit 1
}
