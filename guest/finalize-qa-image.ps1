# ===============================================================
#  StealthVM — Windows QA image finalization orchestrator
#  DEFAULT image-build entry point (unattended, non-interactive).
#
#  Flow (fail-closed):
#    1. ALWAYS applies cleanup (removal engine, -Apply) — not a dry run.
#    2. Runs STRICT residue verification over the SAME residue set.
#    3. Writes a machine-readable JSON report to -ReportDir and prints
#       its path.
#    4. Exits NON-ZERO if any non-allowlisted residue remains.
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
#    0  clean: cleanup applied, strict verify found no residue
#    1  residue remains after cleanup (image NOT finalized)
#    2  could not run (missing dependency / report dir unwritable / not admin)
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

function Die2([string]$msg) { Write-Error $msg; exit 2 }

# --- locate and load the shared residue model -------------------
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$model = Join-Path $here "lib\GuestResidue.ps1"
if (-not (Test-Path $model)) { Die2 "shared model not found: $model" }
. $model

# --- prepare report dir -----------------------------------------
try {
    if (-not (Test-Path $ReportDir)) { New-Item -ItemType Directory -Path $ReportDir -Force -ErrorAction Stop | Out-Null }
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
    $actions = Invoke-VmcRemoval -Inventory $preInv -Apply:$true
    $applied = $true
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
    -ToolVersion $ToolVersion

$stamp = (Get-Date).ToUniversalTime().ToString("yyyyMMdd-HHmmss")
$safeVm = ($VmName -replace '[^0-9A-Za-z_.-]', '_')
$reportPath = Join-Path $ReportDir ("qa-finalize-{0}-{1}.json" -f $safeVm, $stamp)
# ConvertTo-Json depth must cover nested arrays/objects.
Write-VmcJsonFile -Object $report -Path $reportPath -Depth 12

Write-Host ""
Write-Host ("[SUMMARY] residue_items={0} protected_items={1} categories_residue={2} detection_uncertain={3}" -f `
    $report.summary.residue_items, $report.summary.protected_items, $report.summary.categories_residue, $report.mode.detection_uncertain) -ForegroundColor Gray
if ($report.protected_devices.detection_uncertain) {
    Write-Host "[WARN] boot/NIC detection was uncertain — storage/net drivers were PRESERVED (fail-safe). Verify identity manually." -ForegroundColor Yellow
}

# Machine-readable path line (stable prefix for callers/log scrapers).
Write-Host ("REPORT_PATH={0}" -f $reportPath)
Write-Output $reportPath

# --- 4. fail-closed exit ----------------------------------------
if ($report.overall_pass) {
    Write-Host "[PASS] no residue remains — image finalized." -ForegroundColor Green
    exit 0
} else {
    Write-Host "[FAIL] residue remains after cleanup — image NOT finalized (see report)." -ForegroundColor Red
    exit 1
}
