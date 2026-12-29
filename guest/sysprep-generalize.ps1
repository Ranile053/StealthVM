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
#  script clears Setup/provisioning logs for cleanliness, then calls
#  sysprep to do the actual generalize.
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
    # unless this finalize report exists and has overall_pass = true. This
    # enforces ordering step 1 -> step 2.
    [string]$RequireFinalizeReport = "",

    # Use /quit instead of /shutdown (for pipeline testing without powering off).
    [switch]$NoShutdown,

    # Clear Setup/provisioning + a small set of event logs before generalize.
    [switch]$ClearSetupLogs
)

$ErrorActionPreference = "Stop"

function Fail([int]$code,[string]$msg) { Write-Host "[ERROR] $msg" -ForegroundColor Red; exit $code }

Write-Host ""
Write-Host "================================================" -ForegroundColor Cyan
Write-Host "  StealthVM sysprep generalize (identity reset)" -ForegroundColor Cyan
Write-Host "================================================" -ForegroundColor Cyan

# --- fail-closed: require a clean finalize report first ----------
if ($RequireFinalizeReport) {
    if (-not (Test-Path $RequireFinalizeReport)) { Fail 2 "finalize report not found: $RequireFinalizeReport (run finalize-qa-image.ps1 first)" }
    try { $rep = Get-Content -Raw -LiteralPath $RequireFinalizeReport | ConvertFrom-Json } catch { Fail 2 "finalize report is not valid JSON: $RequireFinalizeReport" }
    if ($rep.schema -ne "stealthvm.qa-finalize") { Fail 2 "not a StealthVM finalize report: $RequireFinalizeReport" }
    if (-not $rep.overall_pass) { Fail 1 "finalize report is NOT clean (overall_pass=false) — refusing to generalize a dirty image" }
    Write-Host "[OK] finalize report is clean — proceeding." -ForegroundColor Green
}

if (-not (Test-Path $UnattendPath)) {
    Write-Host "[WARN] unattend file not found: $UnattendPath" -ForegroundColor Yellow
    Write-Host "       Copy guest\unattend.xml.template -> unattend.xml and fill placeholders," -ForegroundColor Yellow
    Write-Host "       or pass -UnattendPath. Continuing without /unattend is allowed but not recommended." -ForegroundColor Yellow
    $useUnattend = $false
} else {
    $useUnattend = $true
}

# --- optional: clear Setup/provisioning logs (cleanliness only) --
if ($ClearSetupLogs) {
    Write-Host "[LOGS] clearing Setup/provisioning logs (cleanliness; NOT an identity reset)..." -ForegroundColor Yellow
    $panther = @("$env:SystemRoot\Panther", "$env:SystemRoot\System32\Sysprep\Panther")
    foreach ($d in $panther) {
        if (Test-Path $d) { Get-ChildItem $d -Recurse -ErrorAction SilentlyContinue | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue }
    }
    foreach ($log in @("Setup","Application","System")) {
        try { wevtutil cl $log 2>$null } catch {}
    }
}

# --- run sysprep /generalize -------------------------------------
$sysprep = Join-Path $env:SystemRoot "System32\Sysprep\Sysprep.exe"
if (-not (Test-Path $sysprep)) { Fail 2 "sysprep.exe not found at $sysprep" }

$modeArg = if ($NoShutdown) { "/quit" } else { "/shutdown" }
$args = @("/generalize", "/oobe", $modeArg)
if ($useUnattend) { $args += "/unattend:$UnattendPath" }

Write-Host ("[SYSPREP] {0} {1}" -f $sysprep, ($args -join " ")) -ForegroundColor Cyan
Write-Host "          (generalize produces a NEW machine SID/GUID on next boot)" -ForegroundColor DarkGray

& $sysprep @args
$rc = $LASTEXITCODE
if ($rc -ne 0) { Fail $rc "sysprep exited $rc — check $env:SystemRoot\System32\Sysprep\Panther\setupact.log" }
Write-Host "[OK] sysprep generalize started." -ForegroundColor Green
exit 0
