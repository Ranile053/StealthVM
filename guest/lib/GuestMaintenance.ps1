# ===============================================================
#  StealthVM guest maintenance (shared)
#  Dot-sourced by cleanup.ps1 and sysprep-generalize.ps1 after
#  GuestResidue.ps1 (it uses Invoke-VmcNative).
#
#  Event logs, the WMI repository and Setup logs are general Windows
#  state, not VM-tool residue. No default and no -Apply run touches
#  them: every action here has its own option and needs a backup folder
#  and an approval reference.
#
#  Runtime: Windows PowerShell 5.1+. Encoding: UTF-8 WITH BOM (AR-67).
#  This file only DEFINES functions.
# ===============================================================

function New-VmcMaintenanceDir {
    # Checks the request and creates a new folder for its backups. Throws
    # before anything is changed. Use a location outside the image: a backup
    # on the system drive becomes part of the image.
    param([string]$BackupDir,[string]$ApprovalRef)
    if ([string]::IsNullOrWhiteSpace($BackupDir) -or [string]::IsNullOrWhiteSpace($ApprovalRef)) {
        throw "event log, WMI and Setup log maintenance needs both -MaintenanceBackupDir and -ApprovalRef"
    }
    $root = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($BackupDir)
    foreach ($d in Get-VmcPantherDirs) {
        if (($root.TrimEnd('\') + '\').StartsWith("$d\", [StringComparison]::OrdinalIgnoreCase)) { throw "the backup folder must not be inside $d" }
    }
    $dir = Join-Path $root ("stealthvm-maintenance-{0}-{1}" -f (Get-Date).ToUniversalTime().ToString("yyyyMMdd-HHmmss"), [guid]::NewGuid().ToString("N").Substring(0, 8))
    $null = New-Item -ItemType Directory -Path $dir -Force -ErrorAction Stop
    Add-VmcMaintenanceRecord $dir "approval: $ApprovalRef"
    return $dir
}

function Add-VmcMaintenanceRecord {
    param([string]$Dir,[string]$Text)
    $line = "{0} {1}{2}" -f (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ"), $Text, [Environment]::NewLine
    [System.IO.File]::AppendAllText((Join-Path $Dir "maintenance.txt"), $line)
}

function Test-VmcFileHasData {
    param([string]$Path)
    return ([System.IO.File]::Exists($Path) -and (New-Object System.IO.FileInfo $Path).Length -gt 0)
}

function Clear-VmcEventLog {
    # The event log service saves and clears in one step (/bu), so nothing
    # written in between is lost. Without a usable backup it does not clear.
    param([Parameter(Mandatory)][string]$Name,[Parameter(Mandatory)][string]$Dir)
    $file = Join-Path $Dir ("eventlog-{0}.evtx" -f ($Name -replace '[^0-9A-Za-z_.-]', '_'))
    if ([System.IO.File]::Exists($file)) { throw "backup already exists, log not cleared: $file" }
    $r = Invoke-VmcNative "wevtutil" @("cl", $Name, "/bu:$file")
    if ($r.rc -ne 0) { throw "event log $Name was not cleared (rc=$($r.rc)): $($r.text)" }
    if (-not (Test-VmcFileHasData $file) -or (Invoke-VmcNative "wevtutil" @("gli", $file, "/lf:true")).rc -ne 0) {
        throw "event log $Name was cleared but its backup is not readable: $file"
    }
    Add-VmcMaintenanceRecord $Dir "cleared event log $Name, backup $file"
    return $file
}

function Update-VmcWmiMof {
    # Returns the names of the MOF files that failed. MOFs that remove classes
    # are never compiled.
    param([Parameter(Mandatory)][string]$Dir)
    $file = Join-Path $Dir "wmi-repository.bak"
    $r = Invoke-VmcNative "winmgmt" @("/backup", $file)
    if ($r.rc -ne 0 -or -not (Test-VmcFileHasData $file)) { throw "WMI repository backup failed, nothing was recompiled (rc=$($r.rc)): $($r.text)" }
    Add-VmcMaintenanceRecord $Dir "recompiling WMI MOF files, repository backup $file"
    $mofs = @(Get-ChildItem -LiteralPath "$env:SystemRoot\System32\wbem" -Filter *.mof -ErrorAction Stop |
        Where-Object { $_.Name -notmatch 'uninstall|remove' })
    foreach ($m in $mofs) {
        $r = Invoke-VmcNative "mofcomp.exe" @($m.FullName)
        if ($r.rc -ne 0) {
            Add-VmcMaintenanceRecord $Dir "mofcomp failed for $($m.Name) (rc=$($r.rc))"
            $m.Name
        }
    }
}

function Get-VmcPantherDirs { return @("$env:SystemRoot\Panther", "$env:SystemRoot\System32\Sysprep\Panther") }

function Clear-VmcSetupLogs {
    # Removes only the log files that Windows Setup and Sysprep write, and only
    # after all of them were copied and compared. Everything else in the
    # Panther folders stays (answer files, migration data, other logs).
    # Returns the number of files removed.
    param([Parameter(Mandatory)][string]$Dir)
    $done = @()
    $n = 0
    foreach ($d in Get-VmcPantherDirs) {
        $n++
        foreach ($name in @("setupact.log","setuperr.log","setup.etl","diagerr.xml","diagwrn.xml")) {
            $src = Join-Path $d $name
            if (-not (Test-Path -LiteralPath $src -PathType Leaf -ErrorAction Stop)) { continue }
            $dst = Join-Path $Dir "setup-$n-$name"
            Copy-Item -LiteralPath $src -Destination $dst -ErrorAction Stop
            if ((Get-FileHash -LiteralPath $src -ErrorAction Stop).Hash -ne (Get-FileHash -LiteralPath $dst -ErrorAction Stop).Hash) {
                throw "backup differs from $src, no Setup log was removed"
            }
            Add-VmcMaintenanceRecord $Dir "copied $src to $dst"
            $done += $src
        }
    }
    foreach ($src in $done) {
        Remove-Item -LiteralPath $src -Force -ErrorAction Stop
        Add-VmcMaintenanceRecord $Dir "removed $src"
    }
    return $done.Count
}
