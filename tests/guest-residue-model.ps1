# ===============================================================
#  Behaviour test of the guest scripts on a simulated Windows guest.
#  Run by tests/check-guest-residue-model.sh (Windows PowerShell 5.1).
#
#  Works on copies of guest\*.ps1 in which $env:SystemRoot is replaced
#  by a temporary folder. The registry, devices and every command that
#  changes the system are functions defined below. The test refuses to
#  start if one of those commands would still reach the real one.
#
#  -GuestDir selects the scripts under test (default: ..\guest).
#  Exit: 0 = passed, 1 = failed, 2 = setup error.
# ===============================================================
param([string]$GuestDir = "")
$ErrorActionPreference = "Stop"
if (-not $GuestDir) { $GuestDir = Join-Path (Split-Path -Parent $MyInvocation.MyCommand.Path) "..\guest" }

$box = Join-Path ([IO.Path]::GetTempPath()) ("vmc-guest-model-" + [guid]::NewGuid().ToString("N"))
$global:T = @{ box = $box; calls = $null; m = $null }
$pass = 0; $fail = 0

function Check([string]$label, [bool]$ok, $seen = "") {
    if ($ok) { $script:pass++ } else { $script:fail++; Write-Output "  FAIL: $label $(if ("$seen") { "(got: $seen)" })" }
}

# --- simulated guest --------------------------------------------
function RegPath([string]$p) { return ($p -replace '^(Microsoft\.PowerShell\.Core\\)?Registry::', '' -replace '^HKLM:?(?=\\|$)', 'HKEY_LOCAL_MACHINE').TrimEnd('\') }
function IsReg([string]$p) { return $p -match '^(Microsoft\.PowerShell\.Core\\)?(Registry::|HKLM:|HKEY_LOCAL_MACHINE)' }
function RegHas([string]$k) { return @($global:T.m.reg.Keys | Where-Object { $_ -eq $k -or $_.StartsWith("$k\", 'OrdinalIgnoreCase') }).Count -gt 0 }
function RegItem([string]$k) {
    $o = [pscustomobject]@{ PSPath = "Microsoft.PowerShell.Core\Registry::$k"; PSChildName = $k.Substring($k.LastIndexOf('\') + 1) }
    if ($global:T.m.reg.Contains($k)) { foreach ($e in $global:T.m.reg[$k].GetEnumerator()) { $o | Add-Member -NotePropertyName $e.Key -NotePropertyValue $e.Value } }
    return $o
}
function RegChildren([string]$k) {
    $names = @($global:T.m.reg.Keys | Where-Object { $_.StartsWith("$k\", 'OrdinalIgnoreCase') } | ForEach-Object { $_.Substring($k.Length + 1).Split('\')[0] } | Select-Object -Unique)
    foreach ($n in $names) { RegItem "$k\$n" }
}
function Err([string]$msg, [string]$category) { return New-Object System.Management.Automation.ErrorRecord (New-Object Exception $msg), "Sim", $category, $null }
function Change([string]$what) { $global:T.calls.Add($what) }
function Boom([string]$name) { if ($global:T.m.broken -contains $name) { throw "simulated failure: $name" } }

function Test-Path {
    [CmdletBinding()] param([Parameter(Position=0)][string]$Path, [string]$LiteralPath, [string]$PathType = "Any")
    $p = if ($LiteralPath) { $LiteralPath } else { $Path }
    if (IsReg $p) { return (RegHas (RegPath $p)) }
    return Microsoft.PowerShell.Management\Test-Path -LiteralPath $p -PathType $PathType
}
function Get-ItemProperty {
    [CmdletBinding()] param([Parameter(Position=0)][string[]]$Path, [string]$LiteralPath, [string]$Name)
    if ($Path -and $Path.Count -gt 1) { foreach ($one in $Path) { Get-ItemProperty -Path $one -ErrorAction $ErrorActionPreference }; return }
    $p = RegPath $(if ($LiteralPath) { $LiteralPath } else { "$Path" })
    $wild = $p.EndsWith('\*'); if ($wild) { $p = $p.Substring(0, $p.Length - 2) }
    if ($global:T.m.denied -contains $p) { $PSCmdlet.WriteError((Err "access denied: $p" "PermissionDenied")); return }
    if (-not (RegHas $p)) { if (-not $wild) { $PSCmdlet.WriteError((Err "no such key: $p" "ObjectNotFound")) }; return }
    $r = if ($wild) { @(RegChildren $p) } else { RegItem $p }
    if ($Name -and -not $r.PSObject.Properties[$Name]) { $PSCmdlet.WriteError((Err "no such value: $Name" "InvalidArgument")); return }
    return $r
}
function Get-Item {
    [CmdletBinding()] param([Parameter(Position=0)][string]$Path, [string]$LiteralPath)
    if ($LiteralPath) { return Microsoft.PowerShell.Management\Get-Item -LiteralPath $LiteralPath }
    if (-not (IsReg $Path)) { return Microsoft.PowerShell.Management\Get-Item -Path $Path }
    $p = RegPath $Path; $cut = $p.LastIndexOf('\'); $leaf = $p.Substring($cut + 1)
    RegChildren $p.Substring(0, $cut) | Where-Object { $_.PSChildName -like $leaf }
}
function Get-ChildItem {
    [CmdletBinding()] param([Parameter(Position=0)][string]$Path, [string]$LiteralPath, [string]$Filter, [switch]$Recurse)
    $p = if ($LiteralPath) { $LiteralPath } else { $Path }
    if (-not (IsReg $p)) { return Microsoft.PowerShell.Management\Get-ChildItem -Path $p -Filter $Filter -Recurse:$Recurse }
    $p = RegPath $p
    if ($global:T.m.denied -contains $p) { $PSCmdlet.WriteError((Err "access denied: $p" "PermissionDenied")); return }
    if (-not (RegHas $p)) { $PSCmdlet.WriteError((Err "no such key: $p" "ObjectNotFound")); return }
    RegChildren $p
}
function Remove-Item {
    [CmdletBinding()] param([Parameter(Position=0, ValueFromPipelineByPropertyName)][Alias("PSPath")][string]$LiteralPath, [switch]$Recurse, [switch]$Force)
    process {
        if (IsReg $LiteralPath) {
            $k = RegPath $LiteralPath
            Change "remove-key $k"
            # A real guest refused to delete the key of a present device with this
            # message. Whether it also refuses a key with only stale nodes is not
            # known; here that succeeds. "locked" names keys that cannot be deleted.
            $held = @($global:T.m.dev | Where-Object { $_.Present -and "HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Enum\$($_.InstanceId)\".StartsWith("$k\", 'OrdinalIgnoreCase') })
            if ($held.Count -or $global:T.m.locked -contains $k) { throw "Cannot delete a subkey tree because the subkey does not exist." }
            foreach ($x in @($global:T.m.reg.Keys | Where-Object { $_ -eq $k -or $_.StartsWith("$k\", 'OrdinalIgnoreCase') })) { $global:T.m.reg.Remove($x) }
            return
        }
        $full = $LiteralPath -replace '^Microsoft\.PowerShell\.Core\\FileSystem::', ''
        if (-not $full.StartsWith($global:T.box, 'OrdinalIgnoreCase')) { Change "ESCAPE $full"; throw "outside the test folder: $full" }
        if ($full -notlike '*vmc-write-probe*') { Change ("remove-file " + $full.Substring($global:T.box.Length + 1)) }
        Microsoft.PowerShell.Management\Remove-Item -LiteralPath $full -Recurse:$Recurse -Force:$Force
    }
}
function Get-Partition { [CmdletBinding()] param($DriveLetter) Boom "partition"; return [pscustomobject]@{ DiskNumber = 0 } }
function Get-CimInstance {
    [CmdletBinding()] param([Parameter(Position=0)][string]$ClassName)
    if ($ClassName -eq "Win32_DiskDrive") { Boom "disk"; return $global:T.m.disks }
    return [pscustomobject]@{ Caption = "Sim"; Version = "10.0"; BuildNumber = "1"; OSArchitecture = "64-bit" }
}
function Get-NetAdapter { [CmdletBinding()] param() Boom "nics"; return $global:T.m.nics }
function Get-PnpDevice {
    [CmdletBinding()] param([string]$InstanceId, [switch]$PresentOnly)
    if ($InstanceId) {
        Boom "device $InstanceId"
        return ($global:T.m.dev | Where-Object { $_.InstanceId -eq $InstanceId })
    }
    if ($PresentOnly) {
        Boom "present"
        if ($global:T.m.broken -contains "present-empty") { return }
        return @($global:T.m.dev | Where-Object { $_.Present })
    }
    Boom "ghosts"
    return $global:T.m.dev
}
function Get-PnpDeviceProperty {
    [CmdletBinding()] param([string]$InstanceId, [string]$KeyName)
    Boom "parent $InstanceId"
    return [pscustomobject]@{ Data = ($global:T.m.dev | Where-Object { $_.InstanceId -eq $InstanceId }).Parent }
}
function Stop-Service { [CmdletBinding()] param([Parameter(Position=0)][string]$Name, [switch]$Force) Change "stop $Name" }
function sc.exe {
    Change "sc $args"
    $global:LASTEXITCODE = $global:T.m.rc.sc
    if ($global:LASTEXITCODE -eq 0) { $null = $global:T.m.reg.Remove("HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Services\$($args[1])") }
}
function pnputil {
    if ($args[0] -eq "/enum-drivers") { $global:LASTEXITCODE = $global:T.m.rc.enum; return $global:T.m.store }
    Change "pnputil $args"
    $global:LASTEXITCODE = $global:T.m.rc.pnputil
    if ($global:LASTEXITCODE -ne 0) { return }
    $id = $args[1]
    if ($args[0] -eq "/remove-device") { $global:T.m.dev = @($global:T.m.dev | Where-Object { $_.InstanceId -ne $id }) }
    if ($args[0] -eq "/delete-driver") { $global:T.m.store = "Microsoft PnP Utility" }
}
function Start-Process {
    [CmdletBinding()] param([string]$FilePath, $ArgumentList, [switch]$Wait, [switch]$PassThru, [switch]$NoNewWindow, $WindowStyle)
    Change "start $([IO.Path]::GetFileName($FilePath)) $ArgumentList"
    if ($global:T.m.rc.start -eq 0) {
        foreach ($k in @($global:T.m.reg.Keys | Where-Object { $_ -like '*\Uninstall\*' -and $global:T.m.reg[$_].Contains('DisplayName') -and $global:T.m.reg[$_].DisplayName -eq 'VMware Tools' })) { $global:T.m.reg.Remove($k) }
    }
    if ($PassThru) { return [pscustomobject]@{ ExitCode = $global:T.m.rc.start } }
}
function wevtutil {
    if ($args[0] -eq "gli") { $global:LASTEXITCODE = 0; return }
    Change "wevtutil $($args[0]) $($args[1])"
    $global:LASTEXITCODE = $global:T.m.rc.wevtutil
    $bu = @($args | Where-Object { $_ -like '/bu:*' })
    if ($bu.Count -and $global:LASTEXITCODE -eq 0) { [IO.File]::WriteAllText($bu[0].Substring(4), "evtx") }
}
function winmgmt {
    if ($args[0] -eq "/verifyrepository") { $global:LASTEXITCODE = 0; return "ok" }
    Change "winmgmt $($args[0])"
    $global:LASTEXITCODE = $global:T.m.rc.winmgmt
    if ($global:LASTEXITCODE -eq 0) { [IO.File]::WriteAllText($args[1], "repository") }
}
function mofcomp.exe { Change "mofcomp $([IO.Path]::GetFileName($args[0]))"; $global:LASTEXITCODE = 0 }

$mustBeFake = @("Test-Path","Get-ItemProperty","Get-Item","Get-ChildItem","Remove-Item","Get-Partition","Get-CimInstance","Get-NetAdapter",
    "Get-PnpDevice","Get-PnpDeviceProperty","Stop-Service","sc.exe","pnputil","Start-Process","wevtutil","winmgmt","mofcomp.exe")
foreach ($n in $mustBeFake) {
    if ((Get-Command $n).CommandType -ne "Function") { [Console]::Error.WriteLine("SETUP: $n is not simulated"); exit 2 }
}

# --- a healthy guest: virtio system disk, Intel NIC, VMware leftovers
$SVC = "HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Services"
$ENUM = "HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Enum"
$UNINST = "HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall"
$VMW1 = "$ENUM\PCI\VEN_15AD&DEV_0740"; $VMW2 = "$ENUM\PCI\VEN_15AD&DEV_0790"
function Reset {
    $global:T.calls = New-Object System.Collections.Generic.List[string]
    Microsoft.PowerShell.Management\Get-ChildItem -LiteralPath $box | Where-Object { $_.Name -ne "guest" } | Microsoft.PowerShell.Management\Remove-Item -Recurse -Force
    foreach ($d in @("Windows\System32\drivers","Windows\System32\wbem","Windows\System32\Sysprep\Panther","Windows\Panther\sub","reports","backup")) { $null = New-Item -ItemType Directory -Path (Join-Path $box $d) }
    foreach ($f in @("System32\drivers\viostor.sys","System32\drivers\vmci.sys","System32\Sysprep\Sysprep.exe","System32\wbem\a.mof","System32\wbem\a_uninstall.mof",
                     "Panther\setupact.log","Panther\unattend.xml","Panther\other.log","Panther\sub\setupact.log","System32\Sysprep\Panther\setuperr.log")) {
        [IO.File]::WriteAllText((Join-Path "$box\Windows" $f), $f)
    }
    $reg = [ordered]@{}
    $reg["$SVC\viostor"] = @{ Start = 0 }
    $reg["$SVC\vmci"] = @{ Start = 0 }
    $reg["$SVC\VMTools"] = @{ Start = 2 }
    $reg["$ENUM\PCI\VEN_1AF4&DEV_1001\1"] = @{}
    $reg["$VMW1\3&1"] = @{}
    $reg["$VMW2\3&2"] = @{}
    $reg["$UNINST\NoName"] = @{ SystemComponent = 1 }
    $reg["$UNINST\{0000-1}"] = @{ DisplayName = "VMware Tools"; QuietUninstallString = '"C:\x y\un.exe" /S' }
    $global:T.m = @{
        reg = $reg; denied = @(); broken = @(); locked = @()
        rc = @{ sc = 0; pnputil = 0; enum = 0; start = 0; wevtutil = 0; winmgmt = 0 }
        disks = @([pscustomobject]@{ Index = 0; PNPDeviceID = "SCSI\DISK" }, [pscustomobject]@{ Index = 1; PNPDeviceID = "USB\DISK" })
        nics = @([pscustomobject]@{ Name = "Ethernet"; Status = "Up"; PnPDeviceID = "PCI\NIC" }, [pscustomobject]@{ Name = "Old"; Status = "Disconnected"; PnPDeviceID = "PCI\OLD" })
        dev = @(
            [pscustomobject]@{ InstanceId = "SCSI\DISK"; Service = "disk"; Parent = "PCI\VEN_1AF4&DEV_1001\1"; Present = $true; FriendlyName = "Disk" }
            [pscustomobject]@{ InstanceId = "PCI\VEN_1AF4&DEV_1001\1"; Service = "viostor"; Parent = "ACPI\ROOT"; Present = $true; FriendlyName = "Storage" }
            [pscustomobject]@{ InstanceId = "PCI\NIC"; Service = "e1000"; Parent = "ACPI\ROOT"; Present = $true; FriendlyName = "NIC" }
            [pscustomobject]@{ InstanceId = "ACPI\ROOT"; Service = ""; Parent = "HTREE\ROOT\0"; Present = $true; FriendlyName = "Root" }
            [pscustomobject]@{ InstanceId = "PCI\VEN_15AD&DEV_0405\9"; Service = "vm3dmp"; Parent = ""; Present = $false; FriendlyName = "Old display" }
        )
        store = "Microsoft PnP Utility`r`n`r`nPublished Name: oem1.inf`r`nProvider Name: VMware, Inc.`r`nClass Name: System devices`r`nSigner Name: Microsoft`r`n`r`nPublished Name: oem2.inf`r`nProvider Name: Contoso`r`nClass Name: Printers`r`nSigner Name: Contoso"
    }
}
function Dev([string]$id) { return ($global:T.m.dev | Where-Object { $_.InstanceId -eq $id }) }

# One finalize pass on the model level.
function Pass([string[]]$allow = @()) {
    $before = Get-VmcResidueInventory -Allowlist $allow
    $acts = @(Invoke-VmcRemoval -Inventory $before -Apply $true)
    $after = Get-VmcResidueInventory -Allowlist $allow
    $p = @{ HostInfo = (Get-VmcHostInfo); Identity = @{ vm_name="v"; vm_uuid=""; image_id=""; identity_source="t" }; Items = $after.items; Actions = $acts; Protection = $after.protection; Allowlist = $allow }
    if ((Get-Command New-VmcFinalizeReport).Parameters.ContainsKey("Incomplete")) { $p.Incomplete = $after.incomplete }
    return @{ before = $before; acts = $acts; rep = (New-VmcFinalizeReport @p) }
}
# Runs a copied script and returns its exit code; output goes to $script:out.
function Run([string]$name, [hashtable]$params) {
    $global:LASTEXITCODE = 99
    $script:out = (& (Join-Path $box "guest\$name") @params *>&1 | Out-String)
    return $LASTEXITCODE
}

try {
    $null = New-Item -ItemType Directory -Path "$box\guest\lib"
    foreach ($f in Microsoft.PowerShell.Management\Get-ChildItem -Path $GuestDir -Filter *.ps1 -Recurse) {
        $rel = $f.FullName.Substring((Resolve-Path $GuestDir).ProviderPath.Length + 1)
        $text = [IO.File]::ReadAllText($f.FullName) -replace '(?m)^#Requires -RunAsAdministrator', '#' -replace '\$env:SystemRoot', '$env:VMC_SIM_ROOT'
        if ($text -match 'env:(SystemRoot|windir)|EventLogSession|Microsoft\.Win32|(Cim|Wmi)Method|wmiclass|\breg(\.exe)? (add|delete)') {
            [Console]::Error.WriteLine("SETUP: $rel can reach the real system: $($Matches[0])"); exit 2
        }
        [IO.File]::WriteAllText("$box\guest\$rel", $text, (New-Object Text.UTF8Encoding $true))
    }
    $env:VMC_SIM_ROOT = "$box\Windows"
    . "$box\guest\lib\GuestResidue.ps1"

    Write-Output "[1] healthy guest: leftovers go, drivers in use stay"
    Reset
    $r = Pass
    $want = @("start cmd.exe /d /s /c `"`"C:\x y\un.exe`" /S`"", "stop VMTools", "sc delete VMTools", "stop vmci", "sc delete vmci",
              "remove-file Windows\System32\drivers\vmci.sys", "pnputil /delete-driver oem1.inf /uninstall /force",
              "remove-key $VMW1", "remove-key $VMW2", "pnputil /remove-device PCI\VEN_15AD&DEV_0405\9")
    Check "exact list of changes" (($global:T.calls -join "`n") -eq ($want -join "`n")) ($global:T.calls -join " | ")
    Check "report passes" ($r.rep.overall_pass -eq $true -and $r.rep.summary.unknown -eq 0) (($r.rep.incomplete_observations + $r.rep.residue_items) | ConvertTo-Json -Compress)
    Check "viostor protected" (@($r.rep.protected_items | Where-Object { $_.target -eq "viostor" }).Count -eq 1)

    Write-Output "[2] incomplete protection lookup: no change at all"
    $cases = [ordered]@{
        "start type unreadable"       = { $global:T.m.denied = @("$SVC\viostor") }
        "start type missing"          = { $global:T.m.reg["$SVC\vioscsi"] = @{} }
        "partition lookup fails"      = { $global:T.m.broken = @("partition") }
        "disk lookup fails"           = { $global:T.m.broken = @("disk") }
        "system disk not listed"      = { $global:T.m.disks = @($global:T.m.disks[1]) }
        "disk id empty"               = { $global:T.m.disks[0].PNPDeviceID = "" }
        "disk device lookup fails"    = { $global:T.m.broken = @("device SCSI\DISK") }
        "controller id lookup fails"  = { $global:T.m.broken = @("parent SCSI\DISK") }
        "controller id empty"         = { (Dev "SCSI\DISK").Parent = "" }
        "controller lookup fails"     = { $global:T.m.broken = @("device PCI\VEN_1AF4&DEV_1001\1") }
        "controller not found"        = { (Dev "SCSI\DISK").Parent = "PCI\MISSING" }
        "controller service empty"    = { (Dev "PCI\VEN_1AF4&DEV_1001\1").Service = "" }
        "disk service empty"          = { (Dev "SCSI\DISK").Service = $null }
        "bus above controller fails"  = { $global:T.m.broken = @("parent PCI\VEN_1AF4&DEV_1001\1") }
        "NIC list fails"              = { $global:T.m.broken = @("nics") }
        "NIC device lookup fails"     = { $global:T.m.broken = @("device PCI\NIC") }
        "NIC service empty"           = { (Dev "PCI\NIC").Service = "" }
        "NIC id empty"                = { $global:T.m.nics[0].PnPDeviceID = "" }
        "NIC status unknown, no svc"  = { $global:T.m.nics[1].Status = "" }
    }
    foreach ($c in $cases.GetEnumerator()) {
        Reset; & $c.Value
        $r = Pass
        Check "$($c.Key): nothing changed" ($global:T.calls.Count -eq 0) ($global:T.calls -join " | ")
        Check "$($c.Key): not a pass" ($r.rep.overall_pass -eq $false -and $r.rep.summary.unknown -ge 1 -and $r.rep.mode.detection_uncertain -eq $true)
    }
    Reset
    $inv = Get-VmcResidueInventory
    foreach ($v in @($null, "false", 0)) {
        $inv.protection["detection_uncertain"] = $v
        $null = Invoke-VmcRemoval -Inventory $inv -Apply $true
        Check "detection_uncertain='$v' does not allow changes" ($global:T.calls.Count -eq 0)
    }

    Write-Output "[3] drivers in use are kept under any role"
    Reset
    $global:T.m.reg["$SVC\vmbus"] = @{ Start = 3 }; (Dev "PCI\VEN_1AF4&DEV_1001\1").Parent = "VMBUS\1"
    $global:T.m.dev += [pscustomobject]@{ InstanceId = "VMBUS\1"; Service = "vmbus"; Parent = "ACPI\ROOT"; Present = $true; FriendlyName = "Bus" }
    $global:T.m.reg["$SVC\vmxnet3"] = @{ Start = 3 }; (Dev "PCI\NIC").Service = "vmxnet3"
    $null = Pass
    Check "bus driver and active NIC driver kept" (@($global:T.calls | Where-Object { $_ -match 'vmbus|vmxnet3' }).Count -eq 0) ($global:T.calls -join " | ")
    Reset
    (Dev "PCI\NIC").InstanceId = "PCI\VEN_15AD&DEV_0740\3&1"; $global:T.m.nics[0].PnPDeviceID = "PCI\VEN_15AD&DEV_0740\3&1"
    $r = Pass
    Check "registry tree of the NIC in use kept" ($global:T.calls -notcontains "remove-key $VMW1" -and $global:T.calls -contains "remove-key $VMW2")
    # A present device is kept anyway, so the reason shows that this rule applied.
    Check "... as a device in use" (@($r.rep.protected_items | Where-Object { $_.target -like "*VEN_15AD&DEV_0740" -and $_.reason -like "device node in use*" }).Count -eq 1)

    Write-Output "[4] registry allowlist is compared with the key that would be deleted"
    foreach ($a in @("HKLM:\SYSTEM\CurrentControlSet\Enum\PCI\VEN_15AD&DEV_0740", "HKLM\system\currentcontrolset\enum\pci\ven_15ad&dev_0740\", $VMW1,
                     "Registry::$VMW1", "Microsoft.PowerShell.Core\Registry::$VMW1", "HKLM\SYSTEM\ControlSet001\Enum\PCI\VEN_15AD&DEV_0740",
                     "$VMW1\3&1\Device Parameters", "PCI\VEN_15AD&DEV_0740\3&1", "PCI\VEN_15AD&DEV_0740")) {
        Reset; $r = Pass @($a)
        Check "kept: $a" ($global:T.calls -notcontains "remove-key $VMW1" -and $global:T.calls -contains "remove-key $VMW2") ($global:T.calls -join " | ")
        Check "exact entry stays a pass: $a" ($r.rep.overall_pass -eq $true)
    }
    foreach ($a in @("HKLM:\SYSTEM\CurrentControlSet\Enum\PCI\VEN_15AD*", "HKLM:\SYSTEM\CurrentControlSet\Enum")) {
        Reset; $null = Pass @($a)
        Check "both keys kept: $a" (@($global:T.calls | Where-Object { $_ -like 'remove-key*' }).Count -eq 0) ($global:T.calls -join " | ")
    }
    foreach ($a in @("VEN_15AD&DEV_0740", "Enum\PCI\VEN_15AD&DEV_0740", "PCI\VEN_15AD&DEV_0740[")) {
        Reset; $r = Pass @($a)
        Check "unclear entry keeps the tree: $a" ($global:T.calls -notcontains "remove-key $VMW1") ($global:T.calls -join " | ")
        Check "unclear entry is not a pass: $a" ($r.rep.overall_pass -eq $false)
    }
    Reset; $null = Pass @("HKLM:\SOFTWARE\Other", "vmmouse")
    Check "unrelated entries keep nothing" ($global:T.calls -contains "remove-key $VMW1" -and $global:T.calls -contains "remove-key $VMW2")
    Reset; $null = Pass @("vmci")
    Check "an allowlisted service keeps its driver file" (@($global:T.calls | Where-Object { $_ -match 'vmci' }).Count -eq 0) ($global:T.calls -join " | ")
    Reset; $null = Pass @("HKLM\SYSTEM\CurrentControlSet\Services\vmci")
    Check "a service can be named by its key" (@($global:T.calls | Where-Object { $_ -match '(stop|delete) vmci' }).Count -eq 0) ($global:T.calls -join " | ")

    Write-Output "[5] a scan that could not see everything is not a pass"
    $cases = [ordered]@{
        "Uninstall key unreadable"  = { $global:T.m.denied = @($UNINST) }
        "Enum\PCI unreadable"       = { $global:T.m.denied = @("$ENUM\PCI") }
        "pnputil fails"             = { $global:T.m.rc.enum = 5 }
        "driver package without INF"= { $global:T.m.store = "Microsoft PnP Utility`r`n`r`nPublished Name: ?`r`nProvider Name: VMware, Inc." }
        "device list fails"         = { $global:T.m.broken = @("ghosts") }
        "present device list fails" = { $global:T.m.broken = @("present") }
        "no present device listed"  = { $global:T.m.broken = @("present-empty") }
    }
    foreach ($c in $cases.GetEnumerator()) {
        Reset; & $c.Value; $r = Pass
        Check "$($c.Key)" ($r.rep.overall_pass -eq $false -and $r.rep.summary.unknown -ge 1) "unknown=$($r.rep.summary.unknown)"
    }

    Write-Output "[6] a failed removal is recorded as failed"
    foreach ($code in @(1, $null)) {
        Reset; $global:T.m.rc.start = $code; $r = Pass
        Check "uninstaller exit code '$code'" (@($r.acts | Where-Object { $_.category -eq "product" })[0].action -eq "failed")
    }
    Reset; $global:T.m.rc.start = 3010; $r = Pass
    Check "3010 (reboot needed) counts as removed" (@($r.acts | Where-Object { $_.category -eq "product" })[0].action -eq "removed")
    Reset; $global:T.m.rc.sc = 5; $r = Pass
    Check "service still there: its driver file is kept" (@($global:T.calls | Where-Object { $_ -like 'remove-file*' }).Count -eq 0 -and $r.rep.overall_pass -eq $false)
    Reset; $global:T.m.locked = @($VMW1); $r = Pass
    Check "a registry key that cannot be deleted is failed and stays residue" (@($r.acts | Where-Object { $_.category -eq "registry" -and $_.action -eq "failed" }).Count -eq 1 -and $r.rep.overall_pass -eq $false)

    Write-Output "[7] finalize-qa-image.ps1"
    $fin = @{ ReportDir = "$box\reports"; VmName = "a/b"; VmUuid = "u" }
    Reset; $rc = Run "finalize-qa-image.ps1" $fin
    Check "clean guest exits 0" ($rc -eq 0) "$rc $out"
    $rep = @(Microsoft.PowerShell.Management\Get-ChildItem -LiteralPath "$box\reports")
    Check "one report, readable, no temporary file" ($rep.Count -eq 1 -and ([IO.File]::ReadAllText($rep[0].FullName) | ConvertFrom-Json).overall_pass -eq $true)
    1..3 | ForEach-Object { $null = Run "finalize-qa-image.ps1" $fin; $null = Run "finalize-qa-image.ps1" @{ ReportDir = "$box\reports"; VmName = "a_b" } }
    Check "runs within one second keep separate reports" (@(Microsoft.PowerShell.Management\Get-ChildItem -LiteralPath "$box\reports").Count -eq 7)
    Reset; $global:T.m.rc.pnputil = 1; $rc = Run "finalize-qa-image.ps1" $fin
    Check "remaining residue exits 1" ($rc -eq 1) "$rc"
    Reset; $global:T.m.broken = @("nics"); $rc = Run "finalize-qa-image.ps1" $fin
    Check "unknown NIC exits 2 and changes nothing" ($rc -eq 2 -and $global:T.calls.Count -eq 0) "$rc $($global:T.calls -join ' | ')"
    $rep = [IO.File]::ReadAllText(@(Microsoft.PowerShell.Management\Get-ChildItem -LiteralPath "$box\reports")[0].FullName) | ConvertFrom-Json
    Check "its report says cleanup was not applied" ($rep.mode.cleanup_applied -eq $false -and $rep.overall_pass -eq $false)
    Reset; [IO.File]::WriteAllText("$box\file", "x"); $rc = Run "finalize-qa-image.ps1" @{ ReportDir = "$box\file" }
    Check "unusable report folder exits 2 before any change" ($rc -eq 2 -and $global:T.calls.Count -eq 0) "$rc"
    Reset; $rc = Run "finalize-qa-image.ps1" @{ ReportDir = "$box\reports"; AllowlistPath = "$box\missing" }
    Check "missing allowlist exits 2 before any change" ($rc -eq 2 -and $global:T.calls.Count -eq 0) "$rc"

    Write-Output "[8] verify.ps1 -ResidueStrict"
    Reset; $rc = Run "verify.ps1" @{ ResidueStrict = $true }
    Check "residue exits 1" ($rc -eq 1) "$rc"
    Reset; $null = Pass; $rc = Run "verify.ps1" @{ ResidueStrict = $true; JsonOut = "$box\reports\v.json" }
    Check "clean guest exits 0 and writes the report" ($rc -eq 0 -and [IO.File]::Exists("$box\reports\v.json")) "$rc"
    $rc = Run "verify.ps1" @{ ResidueStrict = $true; JsonOut = "$box\no-such-dir\v.json" }
    Check "unsaved report exits 2" ($rc -eq 2) "$rc"
    $global:T.m.broken = @("ghosts"); $rc = Run "verify.ps1" @{ ResidueStrict = $true }
    Check "incomplete scan exits 2" ($rc -eq 2) "$rc"

    Write-Output "[9] cleanup.ps1: logs and WMI only on explicit request"
    $general = { @($global:T.calls | Where-Object { $_ -match '^(wevtutil|winmgmt|mofcomp)' }) }
    Reset; $rc = Run "cleanup.ps1" @{}
    Check "inventory changes nothing" ($rc -eq 0 -and $global:T.calls.Count -eq 0) "$rc $($global:T.calls -join ' | ')"
    Reset; $rc = Run "cleanup.ps1" @{ Apply = $true }
    Check "-Apply removes residue but no log and no WMI state" ($rc -eq 0 -and $global:T.calls.Count -eq 10 -and @(& $general).Count -eq 0) "$rc $($global:T.calls -join ' | ')"
    Reset; $global:T.m.rc.pnputil = 1; $rc = Run "cleanup.ps1" @{ Apply = $true }
    Check "failed removal exits 1" ($rc -eq 1 -and $out -notmatch 'Cleanup complete') "$rc"
    foreach ($p in @(@{ ClearEventLog = "System" }, @{ RecompileWmiMof = $true }, @{ ClearEventLog = "System"; ApprovalRef = "CR-1" }, @{ ClearEventLog = "System"; MaintenanceBackupDir = "$box\backup" })) {
        Reset; $p.Apply = $true; $rc = Run "cleanup.ps1" $p
        Check "refused without backup folder and approval: $($p.Keys -join ',')" ($rc -eq 2 -and $global:T.calls.Count -eq 0) "$rc $($global:T.calls -join ' | ')"
    }
    $ok = @{ Apply = $true; MaintenanceBackupDir = "$box\backup"; ApprovalRef = "CR-1" }
    Reset; $rc = Run "cleanup.ps1" ($ok + @{ ClearEventLog = "System,Setup"; RecompileWmiMof = $true })
    Check "approved request runs, uninstall MOFs are skipped" ($rc -eq 0 -and (@(& $general) -join "|") -eq "wevtutil cl System|wevtutil cl Setup|winmgmt /backup|mofcomp a.mof") (@(& $general) -join "|")
    $bak = @(Microsoft.PowerShell.Management\Get-ChildItem -LiteralPath "$box\backup" -Recurse | ForEach-Object { $_.Name })
    Check "backups and record exist" ($bak -contains "eventlog-System.evtx" -and $bak -contains "eventlog-Setup.evtx" -and $bak -contains "wmi-repository.bak" -and $bak -contains "maintenance.txt") ($bak -join ",")
    Reset; $global:T.m.rc.winmgmt = 1; $rc = Run "cleanup.ps1" ($ok + @{ RecompileWmiMof = $true })
    Check "no WMI backup, no recompile" ($rc -eq 1 -and @($global:T.calls | Where-Object { $_ -like 'mofcomp*' }).Count -eq 0) "$rc"

    Write-Output "[10] sysprep-generalize.ps1"
    $sys = @{ NoShutdown = $true }
    $log = @{ ClearSetupLogs = $true; ClearEventLog = "Setup"; MaintenanceBackupDir = "$box\backup"; ApprovalRef = "CR-1" }
    $sysprepRan = { @($global:T.calls | Where-Object { $_ -like 'start Sysprep.exe*' }).Count -eq 1 }
    Reset; [IO.File]::Delete("$box\Windows\System32\Sysprep\Sysprep.exe"); $rc = Run "sysprep-generalize.ps1" ($sys + $log)
    Check "missing Sysprep.exe: exits 2, logs untouched" ($rc -eq 2 -and $global:T.calls.Count -eq 0) "$rc $($global:T.calls -join ' | ')"
    Reset; $rc = Run "sysprep-generalize.ps1" ($sys + @{ ClearSetupLogs = $true })
    Check "log removal without backup folder: exits 2, nothing changed" ($rc -eq 2 -and $global:T.calls.Count -eq 0) "$rc $($global:T.calls -join ' | ')"
    Reset; $rc = Run "sysprep-generalize.ps1" ($sys + $log)
    Check "only named Setup logs and the named event log go" ((@($global:T.calls | Where-Object { $_ -notlike 'start*' }) -join "|") -eq "remove-file Windows\Panther\setupact.log|remove-file Windows\System32\Sysprep\Panther\setuperr.log|wevtutil cl Setup") ($global:T.calls -join "|")
    Check "then sysprep runs" ($rc -eq 0 -and (& $sysprepRan)) "$rc $out"
    Reset; $global:T.m.rc.wevtutil = 5; $rc = Run "sysprep-generalize.ps1" ($sys + $log)
    Check "failed log step stops before sysprep" ($rc -eq 2 -and -not (& $sysprepRan)) "$rc"
    Reset; $global:T.m.rc.start = 7; $rc = Run "sysprep-generalize.ps1" $sys
    Check "sysprep exit code is passed on" ($rc -eq 7) "$rc"
    $good = '{"schema":"stealthvm.qa-finalize","schema_version":"1.0","overall_pass":true,"mode":{"detection_uncertain":false},"summary":{"residue_items":0,"unknown":0}}'
    $reports = [ordered]@{
        "good"                    = @($good, 0)
        "overall_pass as string"  = @($good.Replace('"overall_pass":true', '"overall_pass":"false"'), 1)
        "overall_pass false"      = @($good.Replace('"overall_pass":true', '"overall_pass":false'), 1)
        "overall_pass missing"    = @($good.Replace('"overall_pass":true,', ''), 1)
        "unknown observations"    = @($good.Replace('"unknown":0', '"unknown":2'), 1)
        "count as string"         = @($good.Replace('"residue_items":0', '"residue_items":"0"'), 1)
        "summary missing"         = @($good.Replace('"summary"', '"x"'), 1)
        "uncertain"               = @($good.Replace('uncertain":false', 'uncertain":true'), 1)
        "other version"           = @($good.Replace('"1.0"', '"9.0"'), 1)
        "other schema"            = @($good.Replace('stealthvm.qa', 'x'), 1)
        "not JSON"                = @('{', 2)
    }
    foreach ($c in $reports.GetEnumerator()) {
        Reset; [IO.File]::WriteAllText("$box\rep.json", $c.Value[0]); $rc = Run "sysprep-generalize.ps1" ($sys + @{ RequireFinalizeReport = "$box\rep.json" })
        Check "report: $($c.Key)" ($rc -eq $c.Value[1] -and ((& $sysprepRan) -eq ($rc -eq 0))) "$rc $out"
    }

    Write-Output "[11] keys of present devices are not residue"
    # QEMU xHCI and fw_cfg: present, and not on the way to the system disk or a NIC.
    $xhci = "PCI\VEN_1B36&DEV_000D&SUBSYS_11001AF4&REV_01"; $fwcfg = "ACPI\QEMU0002"
    function AddNode([string]$id, [bool]$present = $true) {
        $global:T.m.reg["$ENUM\$id"] = @{}
        $global:T.m.dev += [pscustomobject]@{ InstanceId = $id; Service = ""; Parent = "ACPI\ROOT"; Present = $present; FriendlyName = $id }
    }
    Reset; AddNode "$xhci\4&918AF89&0&0009"; AddNode "$fwcfg\3&11583659&0"
    (Dev "$fwcfg\3&11583659&0").InstanceId = "$fwcfg\3&11583659&0".ToLowerInvariant()   # ids ignore case
    $r = Pass
    Check "present devices: nothing of them is touched" (@($global:T.calls | Where-Object { $_ -match 'VEN_1B36|QEMU0002' }).Count -eq 0) ($global:T.calls -join " | ")
    Check "present devices: listed as kept, with the reason" (@($r.rep.protected_items | Where-Object { $_.target -match 'VEN_1B36|QEMU0002' -and $_.reason -like '*present device*' }).Count -eq 2)
    Check "present devices: no failed removal, the report passes" ($r.rep.cleanup_summary.failed -eq 0 -and $r.rep.overall_pass -eq $true) ($r.rep.residue_items | ConvertTo-Json -Compress)
    Check "present devices: leftovers still go" ($global:T.calls -contains "remove-key $VMW1" -and $global:T.calls -contains "remove-key $VMW2")
    Reset; AddNode "$xhci\4&918AF89&0&0009"; AddNode "$fwcfg\3&11583659&0"; $rc = Run "finalize-qa-image.ps1" $fin
    Check "present devices: finalize exits 0" ($rc -eq 0) "$rc $out"
    Reset; AddNode "$fwcfg\3&11583659&0" $false; $r = Pass
    Check "stale node only: its key and node are removed" ($global:T.calls -contains "remove-key $ENUM\$fwcfg" -and $global:T.calls -contains "pnputil /remove-device $fwcfg\3&11583659&0") ($global:T.calls -join " | ")
    Check "stale node only: the report passes" ($r.rep.overall_pass -eq $true)
    Reset; AddNode "$xhci\4&918AF89&0&0009"; AddNode "$xhci\4&918AF89&0&0010" $false; $r = Pass
    Check "present and stale node under one key: only the stale node goes" ($global:T.calls -notcontains "remove-key $ENUM\$xhci" -and $global:T.calls -contains "pnputil /remove-device $xhci\4&918AF89&0&0010" -and $r.rep.overall_pass -eq $true) ($global:T.calls -join " | ")
    Reset; AddNode "ACPI\QEMU00021\0"; $global:T.m.reg["$ENUM\$fwcfg\0"] = @{}; $null = Pass
    Check "a present device does not keep a key whose name only starts its own" ($global:T.calls -contains "remove-key $ENUM\$fwcfg" -and $global:T.calls -notcontains "remove-key $ENUM\ACPI\QEMU00021") ($global:T.calls -join " | ")
    Reset; AddNode "$fwcfg\3&11583659&0"; $global:T.m.broken = @("present"); $r = Pass
    Check "present devices not listed: the registry step removes no Enum key" (@($global:T.calls | Where-Object { $_ -like "remove-key $ENUM\*" }).Count -eq 0) ($global:T.calls -join " | ")
    Check "present devices not listed: the registry result is unknown" (@($r.rep.checks | Where-Object { $_.category -eq "registry" })[0].result -eq "unknown")
    Reset; $global:T.m.broken = @("present"); $rc = Run "finalize-qa-image.ps1" $fin
    Check "present devices not listed: finalize exits 2" ($rc -eq 2) "$rc $out"
} catch {
    Write-Output "  FAIL: test stopped: $($_.Exception.Message) at line $($_.InvocationInfo.ScriptLineNumber)"
    $fail++
} finally {
    if ([IO.Directory]::Exists($box)) { [IO.Directory]::Delete($box, $true) }
}
Write-Output "guest model: $pass passed, $fail failed"
exit $(if ($fail) { 1 } else { 0 })
