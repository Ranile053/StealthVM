# ===============================================================
#  StealthVM — sysprep generalize helper (identity reset)
#  Runs INSIDE the Windows guest, elevated, as the LAST build-time
#  step, AFTER finalize-qa-image.ps1 reports a clean image.
#
#  Correct whole-image ordering (do not reorder):
#    1. build-time cleanup + strict verify  (finalize-qa-image.ps1)  <-- must PASS
#    2. sysprep /generalize /oobe /shutdown  (THIS script)
#    3. on next deploy: unattend specialize -> new ComputerName + new
#       machine SID/GUID (from /generalize) + product key (specialize)
#       -> SetupComplete first-boot finalize/verify
#
#  IMPORTANT (item 4): a new machine GUID / SID is produced by
#  `sysprep /generalize`, NOT by deleting event logs. Clearing logs
#  only removes history; it does not re-identify the machine. This
#  script calls sysprep to do the actual generalize. Logs stay as they
#  are unless -ClearSetupLogs or -ClearEventLog asks for it; both need
#  -MaintenanceBackupDir and -ApprovalRef.
#
#  Order: every check (Sysprep.exe, finalize report, backup folder) comes
#  before the first log is removed. A failed log step stops the script
#  before sysprep runs.
#
#  Exit codes: 0 sysprep finished | 1 finalize report is not clean |
#              2 could not run | otherwise the exit code of sysprep
#
#  Runtime: Windows PowerShell 5.1+. Encoding: UTF-8 WITH BOM (AR-67).
# ===============================================================

#Requires -RunAsAdministrator

[CmdletBinding()]
param(
    # unattend answer file applied by sysprep (ProductKey + ComputerName=*
    # live in its specialize pass). Defaults to the shipped template copy.
    [string]$UnattendPath = (Join-Path (Split-Path -Parent $MyInvocation.MyCommand.Path) "unattend.xml"),

    # Fail-closed tie to the finalize gate: when given, generalize is REFUSED
    # unless this finalize report exists, is complete and has
    # overall_pass = true. This enforces ordering step 1 -> step 2.
    [string]$RequireFinalizeReport = "",

    # Use /quit instead of /shutdown (for pipeline testing without powering off).
    [switch]$NoShutdown,

    # Back up and remove the log files of Windows Setup and Sysprep
    # (setupact.log, setuperr.log, setup.etl, diagerr.xml, diagwrn.xml).
    # Other files in the Panther folders are kept.
    [switch]$ClearSetupLogs,

    # Names of event logs to back up and clear.
    [string[]]$ClearEventLog = @(),

    # Required by the two options above. Use a folder outside the image.
    [string]$MaintenanceBackupDir = "",
    [string]$ApprovalRef = ""
)

$ErrorActionPreference = "Stop"
trap { Write-Host "[ERROR] $($_.Exception.Message)" -ForegroundColor Red; exit 2 }

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $here "lib\GuestResidue.ps1")
. (Join-Path $here "lib\GuestMaintenance.ps1")

function Fail([int]$code,[string]$msg) { Write-Host "[ERROR] $msg" -ForegroundColor Red; exit $code }

Write-Host ""
Write-Host "================================================" -ForegroundColor Cyan
Write-Host "  StealthVM sysprep generalize (identity reset)" -ForegroundColor Cyan
Write-Host "================================================" -ForegroundColor Cyan

$sysprep = Join-Path $env:SystemRoot "System32\Sysprep\Sysprep.exe"
if (-not (Test-Path -LiteralPath $sysprep -PathType Leaf)) { Fail 2 "sysprep.exe not found at $sysprep" }

# --- fail-closed: require a clean finalize report first ----------
if ($RequireFinalizeReport) {
    if (-not (Test-Path -LiteralPath $RequireFinalizeReport)) { Fail 2 "finalize report not found: $RequireFinalizeReport (run finalize-qa-image.ps1 first)" }
    try { $rep = Get-Content -Raw -LiteralPath $RequireFinalizeReport | ConvertFrom-Json } catch { Fail 2 "finalize report is not valid JSON: $RequireFinalizeReport" }
    $problems = @(Get-VmcReportProblems $rep)
    if ($problems.Count -gt 0) { Fail 1 "refusing to generalize, finalize report is not clean: $($problems -join '; ')" }
    Write-Host "[OK] finalize report is clean — proceeding." -ForegroundColor Green
}

if (-not (Test-Path -LiteralPath $UnattendPath)) {
    Write-Host "[WARN] unattend file not found: $UnattendPath" -ForegroundColor Yellow
    Write-Host "       Copy guest\unattend.xml.template -> unattend.xml and fill placeholders," -ForegroundColor Yellow
    Write-Host "       or pass -UnattendPath. Continuing without /unattend is allowed but not recommended." -ForegroundColor Yellow
    $useUnattend = $false
} else {
    $useUnattend = $true
}

# --- optional log removal (cleanliness only, NOT an identity reset)
# "powershell -File" passes a,b as one string.
$ClearEventLog = @($ClearEventLog | ForEach-Object { "$_".Split(',') } | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Select-Object -Unique)
if ($ClearSetupLogs -or $ClearEventLog.Count -gt 0) {
    $dir = New-VmcMaintenanceDir -BackupDir $MaintenanceBackupDir -ApprovalRef $ApprovalRef
    Write-Host "[LOGS] backups go to $dir" -ForegroundColor Yellow
    if ($ClearSetupLogs) { Write-Host ("[LOGS] Setup log files removed: {0}" -f (Clear-VmcSetupLogs -Dir $dir)) -ForegroundColor Yellow }
    foreach ($log in $ClearEventLog) {
        $null = Clear-VmcEventLog -Name $log -Dir $dir
        Write-Host "[LOGS] event log cleared: $log" -ForegroundColor Yellow
    }
}

# --- run sysprep /generalize -------------------------------------
$modeArg = if ($NoShutdown) { "/quit" } else { "/shutdown" }
$sysprepArgs = "/generalize /oobe $modeArg"
if ($useUnattend) { $sysprepArgs += " /unattend:`"$((Resolve-Path -LiteralPath $UnattendPath).ProviderPath)`"" }

Write-Host "[SYSPREP] $sysprep $sysprepArgs" -ForegroundColor Cyan
Write-Host "          (generalize produces a NEW machine SID/GUID on next boot)" -ForegroundColor DarkGray

# Sysprep is a windowed program: "&" would return before it is done.
$rc = (Start-Process -FilePath $sysprep -ArgumentList $sysprepArgs -Wait -PassThru).ExitCode
if ($rc -ne 0) { Fail $rc "sysprep exited $rc — check $env:SystemRoot\System32\Sysprep\Panther\setupact.log" }
Write-Host "[OK] sysprep finished." -ForegroundColor Green
exit 0
