# ===============================================================
#  StealthVM guest residue model (shared, single source of truth)
#  Dot-sourced by cleanup.ps1, verify.ps1 and finalize-qa-image.ps1
#  so that "what cleanup removes" and "what strict verify checks"
#  are provably the SAME residue set.
#
#  Runtime: Windows PowerShell 5.1+ (Desktop). Encoding: UTF-8 WITH
#  BOM (AR-67) so the loader reads non-ASCII correctly on any locale.
#
#  This file only DEFINES functions. Nothing here enumerates the
#  host or changes state at dot-source time; callers invoke the
#  functions explicitly. Hardware/registry-touching functions are
#  separated from pure functions (report/canonical/sha/allowlist)
#  so the pure ones can be unit-tested off-guest.
# ===============================================================

Set-StrictMode -Version 2.0

# ---------------------------------------------------------------
# 1. Vendor signatures (evidence-based). These are the ONLY things
#    the model will ever flag/remove. Nothing is guessed: every
#    entry maps to a concrete Uninstall key, Service name, driver
#    binary, Enum/Class key or DriverStore INF vendor string.
# ---------------------------------------------------------------

# Installed-product suites (matched by DisplayName in the READ-ONLY
# Uninstall hive; never via Win32_Product which self-heals every MSI).
$script:VmcProductSuites = @(
    @{ vendor = "vmware";    pattern = "VMware Tools" }
    @{ vendor = "virtualbox";pattern = "VirtualBox Guest Additions" }
    @{ vendor = "parallels"; pattern = "Parallels Tools" }
    # Only the DOWNLOADABLE Hyper-V guest package leaves an Uninstall
    # entry; in-box VMBus enlightenments do not and are never touched.
    @{ vendor = "hyperv";    pattern = "Hyper-V Integration Services" }
    @{ vendor = "hyperv";    pattern = "Virtual Machine Additions" }
    @{ vendor = "qemu";      pattern = "QEMU guest agent" }
    @{ vendor = "qemu";      pattern = "Spice Guest Tools" }
    @{ vendor = "qemu";      pattern = "SPICE Agent" }
)

# Services (HKLM\SYSTEM\CurrentControlSet\Services\<name>). Grouped by
# vendor and tagged with a role so the protection layer can refuse to
# remove a storage/net driver that is actually backing boot / active NIC.
#   role: storage | net | agent | device | other
$script:VmcServices = @(
    # virtio / QEMU / SPICE
    @{ name = "viostor";        vendor = "virtio"; role = "storage" }
    @{ name = "vioscsi";        vendor = "virtio"; role = "storage" }
    @{ name = "netkvm";         vendor = "virtio"; role = "net" }
    @{ name = "vioser";         vendor = "virtio"; role = "device" }
    @{ name = "vioinput";       vendor = "virtio"; role = "device" }
    @{ name = "viorng";         vendor = "virtio"; role = "device" }
    @{ name = "viofs";          vendor = "virtio"; role = "device" }
    @{ name = "viogpudo";       vendor = "virtio"; role = "device" }
    @{ name = "balloon";        vendor = "virtio"; role = "device" }
    @{ name = "BalloonService"; vendor = "virtio"; role = "agent" }
    @{ name = "pvpanic";        vendor = "virtio"; role = "device" }
    @{ name = "pvpanic-pci";    vendor = "virtio"; role = "device" }
    @{ name = "qemu-ga";        vendor = "qemu";   role = "agent" }
    @{ name = "QEMU-GA";        vendor = "qemu";   role = "agent" }
    @{ name = "spice-agent";    vendor = "qemu";   role = "agent" }
    @{ name = "vdagent";        vendor = "qemu";   role = "agent" }
    @{ name = "vdservicehost";  vendor = "qemu";   role = "agent" }
    @{ name = "spice-webdavd";  vendor = "qemu";   role = "agent" }
    # VMware
    @{ name = "VMTools";        vendor = "vmware"; role = "agent" }
    @{ name = "vmvss";          vendor = "vmware"; role = "agent" }
    @{ name = "vmci";           vendor = "vmware"; role = "device" }
    @{ name = "vmhgfs";         vendor = "vmware"; role = "device" }
    @{ name = "vmmemctl";       vendor = "vmware"; role = "device" }
    @{ name = "vmrawdsk";       vendor = "vmware"; role = "storage" }
    @{ name = "vmusbmouse";     vendor = "vmware"; role = "device" }
    @{ name = "vmmouse";        vendor = "vmware"; role = "device" }
    @{ name = "vsepflt";        vendor = "vmware"; role = "device" }
    @{ name = "vmxnet";         vendor = "vmware"; role = "net" }
    @{ name = "vmxnet3";        vendor = "vmware"; role = "net" }
    @{ name = "vmx_svga";       vendor = "vmware"; role = "device" }
    @{ name = "vm3dmp";         vendor = "vmware"; role = "device" }
    # VirtualBox
    @{ name = "VBoxGuest";      vendor = "virtualbox"; role = "device" }
    @{ name = "VBoxMouse";      vendor = "virtualbox"; role = "device" }
    @{ name = "VBoxSF";         vendor = "virtualbox"; role = "device" }
    @{ name = "VBoxService";    vendor = "virtualbox"; role = "agent" }
    @{ name = "VBoxVideo";      vendor = "virtualbox"; role = "device" }
    @{ name = "VBoxWddm";       vendor = "virtualbox"; role = "device" }
    # Parallels
    @{ name = "prl_tg";         vendor = "parallels"; role = "device" }
    @{ name = "prl_fs";         vendor = "parallels"; role = "device" }
    @{ name = "prl_eth";        vendor = "parallels"; role = "net" }
    @{ name = "prl_memdev";     vendor = "parallels"; role = "device" }
    @{ name = "prl_pv";         vendor = "parallels"; role = "device" }
    @{ name = "prl_sound";      vendor = "parallels"; role = "device" }
    @{ name = "prl_strg";       vendor = "parallels"; role = "storage" }
    @{ name = "prl_time";       vendor = "parallels"; role = "device" }
    # Hyper-V guest components. storvsc/netvsc/vmbus are ENLIGHTENED
    # boot/active-critical drivers on a genuine Hyper-V guest -> role
    # storage/net/other so the protection layer guards them. Only the
    # Integration-Service satellites (vmic*) are "unnecessary components".
    @{ name = "vmbus";              vendor = "hyperv"; role = "other"   }
    @{ name = "storvsc";            vendor = "hyperv"; role = "storage" }
    @{ name = "netvsc";             vendor = "hyperv"; role = "net" }
    @{ name = "vmicheartbeat";      vendor = "hyperv"; role = "agent" }
    @{ name = "vmickvpexchange";    vendor = "hyperv"; role = "agent" }
    @{ name = "vmicshutdown";       vendor = "hyperv"; role = "agent" }
    @{ name = "vmictimesync";       vendor = "hyperv"; role = "agent" }
    @{ name = "vmicvss";            vendor = "hyperv"; role = "agent" }
    @{ name = "vmicrdv";            vendor = "hyperv"; role = "agent" }
    @{ name = "vmicguestinterface"; vendor = "hyperv"; role = "agent" }
)

# Driver binaries under System32\drivers. svc = owning service name.
$script:VmcDriverFiles = @(
    @{ file = "viostor.sys";  svc = "viostor";   vendor = "virtio"; role = "storage" }
    @{ file = "vioscsi.sys";  svc = "vioscsi";   vendor = "virtio"; role = "storage" }
    @{ file = "netkvm.sys";   svc = "netkvm";    vendor = "virtio"; role = "net" }
    @{ file = "balloon.sys";  svc = "balloon";   vendor = "virtio"; role = "device" }
    @{ file = "pvpanic.sys";  svc = "pvpanic";   vendor = "virtio"; role = "device" }
    @{ file = "vioinput.sys"; svc = "vioinput";  vendor = "virtio"; role = "device" }
    @{ file = "viorng.sys";   svc = "viorng";    vendor = "virtio"; role = "device" }
    @{ file = "vioser.sys";   svc = "vioser";    vendor = "virtio"; role = "device" }
    @{ file = "vmci.sys";     svc = "vmci";      vendor = "vmware"; role = "device" }
    @{ file = "vmhgfs.sys";   svc = "vmhgfs";    vendor = "vmware"; role = "device" }
    @{ file = "vmxnet3.sys";  svc = "vmxnet3";   vendor = "vmware"; role = "net" }
    @{ file = "vm3dmp.sys";   svc = "vm3dmp";    vendor = "vmware"; role = "device" }
    @{ file = "VBoxGuest.sys";svc = "VBoxGuest"; vendor = "virtualbox"; role = "device" }
    @{ file = "VBoxMouse.sys";svc = "VBoxMouse"; vendor = "virtualbox"; role = "device" }
    @{ file = "VBoxSF.sys";   svc = "VBoxSF";    vendor = "virtualbox"; role = "device" }
    @{ file = "VBoxVideo.sys";svc = "VBoxVideo"; vendor = "virtualbox"; role = "device" }
)

# Registry keys (evidence-based: Enum, Services, vendor Software hives).
# Enum PCI vendor IDs: 1AF4=VirtIO 1B36=QEMU 80EE=VBox 15AD=VMware.
$script:VmcRegistryKeys = @(
    @{ path = "HKLM:\SYSTEM\CurrentControlSet\Enum\PCI\VEN_1AF4*"; vendor = "virtio"; role = "device"; note = "VirtIO PCI enum" }
    @{ path = "HKLM:\SYSTEM\CurrentControlSet\Enum\PCI\VEN_1B36*"; vendor = "qemu";   role = "device"; note = "QEMU PCI enum" }
    @{ path = "HKLM:\SYSTEM\CurrentControlSet\Enum\PCI\VEN_80EE*"; vendor = "virtualbox"; role = "device"; note = "VBox PCI enum" }
    @{ path = "HKLM:\SYSTEM\CurrentControlSet\Enum\PCI\VEN_15AD*"; vendor = "vmware"; role = "device"; note = "VMware PCI enum" }
    @{ path = "HKLM:\SYSTEM\CurrentControlSet\Enum\ACPI\QEMU*";    vendor = "qemu";   role = "device"; note = "QEMU ACPI enum" }
    @{ path = "HKLM:\SYSTEM\CurrentControlSet\Enum\ACPI\VBOX*";    vendor = "virtualbox"; role = "device"; note = "VBox ACPI enum" }
    @{ path = "HKLM:\SOFTWARE\Oracle\VirtualBox Guest Additions";  vendor = "virtualbox"; role = "other"; note = "VBox GA software hive" }
    @{ path = "HKLM:\SOFTWARE\VMware, Inc.\VMware Tools";          vendor = "vmware"; role = "other"; note = "VMware Tools software hive" }
    @{ path = "HKLM:\SOFTWARE\Parallels\Tools";                   vendor = "parallels"; role = "other"; note = "Parallels Tools software hive" }
)

# DriverStore INF vendor strings for pnputil /enum-drivers matching.
$script:VmcDriverStorePattern = "VirtIO|Red Hat|Red_Hat|QEMU|qemu|VMware|VMware, Inc\.|Oracle|VirtualBox|Parallels"

# PCI/ACPI vendor-ID fragments used to recognize ghost (non-present)
# device nodes and host-controlled device names.
$script:VmcDeviceIdFragments = @("VEN_1AF4","VEN_1B36","VEN_80EE","VEN_15AD","QEMU","BOCHS","VBOX","VMware","VEN_1234")

function Get-VmcVendorList { return @("virtio","qemu","vmware","virtualbox","parallels","hyperv") }

function Invoke-VmcNative {
    # Runs a native command and returns @{ rc; text }. rc is $null when the
    # command could not be started. Windows PowerShell 5.1 turns redirected
    # stderr into a terminating error under "Stop", so that is relaxed here.
    param([string]$Command,[string[]]$Arguments = @())
    $ErrorActionPreference = "Continue"
    try {
        $text = & $Command @Arguments 2>&1 | Out-String
        return [pscustomobject]@{ rc = $LASTEXITCODE; text = $text.Trim() }
    } catch {
        return [pscustomobject]@{ rc = $null; text = $_.Exception.Message }
    }
}

# ---------------------------------------------------------------
# 2. Protection layer. Finds the services and device nodes in use by the
#    system disk and by active NICs. FAIL-SAFE: a lookup that throws or
#    returns an empty id or service is recorded in uncertain_reasons and
#    sets detection_uncertain. While that is not exactly $false,
#    Invoke-VmcRemoval changes NOTHING.
# ---------------------------------------------------------------

function Get-VmcServiceStartState {
    # boot    : Start 0/1, loaded by the boot loader / early kernel
    # later   : the service exists and starts later
    # absent  : the service key is confirmed missing
    # unknown : the lookup failed or the key has no usable Start value
    param([string]$Name)
    $key = "HKLM:\SYSTEM\CurrentControlSet\Services\$Name"
    try {
        if (-not (Test-Path -LiteralPath $key -ErrorAction Stop)) { return "absent" }
        $start = (Get-ItemProperty -LiteralPath $key -Name Start -ErrorAction Stop).Start
    } catch { return "unknown" }
    if ($start -isnot [int]) { return "unknown" }
    if ($start -eq 0 -or $start -eq 1) { return "boot" }
    return "later"
}

function Add-VmcDeviceChain {
    # Appends @{ id; service } for the device and every parent up to the root
    # to -Chain. Throws when a step fails before the root is reached; what was
    # found until then stays in -Chain.
    param([string]$InstanceId,$Chain)
    $id = $InstanceId
    for ($depth = 0; $depth -lt 32; $depth++) {
        if ([string]::IsNullOrWhiteSpace($id)) { throw "empty device id at level $depth" }
        if ($id -like 'HTREE\*') { return }
        $dev = Get-PnpDevice -InstanceId $id -ErrorAction Stop
        if (-not $dev) { throw "device not found at level $depth" }
        $Chain.Add([pscustomobject]@{ id = $id; service = [string]$dev.Service })
        $id = [string](Get-PnpDeviceProperty -InstanceId $id -KeyName 'DEVPKEY_Device_Parent' -ErrorAction Stop).Data
    }
    throw "device chain does not end"
}

function Get-VmcProtectedServiceSet {
    # Returns [ordered]@{ services = @{svc=reason}; boot_storage = @();
    #   active_nic = @(); in_use_devices = @(instance ids);
    #   detection_uncertain = $bool; uncertain_reasons = @() }
    $prot = @{}
    $bootStorage = New-Object System.Collections.Generic.List[string]
    $activeNic   = New-Object System.Collections.Generic.List[string]
    $inUse       = New-Object System.Collections.Generic.List[string]
    $reasons     = New-Object System.Collections.Generic.List[string]

    function _protect($name, $reason) {
        if ([string]::IsNullOrWhiteSpace($name)) { return }
        $k = ([string]$name).ToLowerInvariant()
        if (-not $prot.ContainsKey($k)) { $prot[$k] = $reason }
    }
    # The first -Required levels must name their service: the device itself and,
    # for a disk, its controller. Bus drivers above may legitimately have none.
    function _use($instanceId, $what, $required, $names) {
        $chain = New-Object System.Collections.Generic.List[object]
        try { Add-VmcDeviceChain -InstanceId $instanceId -Chain $chain }
        catch { $reasons.Add("${what}: $($_.Exception.Message)") }
        for ($i = 0; $i -lt $chain.Count; $i++) {
            $inUse.Add($chain[$i].id)
            $svc = $chain[$i].service
            if ($i -lt $required) {
                if ([string]::IsNullOrWhiteSpace($svc)) { $reasons.Add("${what}: no service name at level $i"); continue }
                $names.Add($svc.ToLowerInvariant())
            }
            _protect $svc "driver in use by $what"
        }
        if ($chain.Count -lt $required) { $reasons.Add("${what}: controller not resolved") }
    }

    # (a) Boot-start virtio/Hyper-V storage: unconditional guard.
    foreach ($svc in @("viostor","vioscsi","storvsc")) {
        switch (Get-VmcServiceStartState $svc) {
            "boot"    { _protect $svc "boot-start storage service (Start=0/1)"; $bootStorage.Add($svc) }
            "unknown" { _protect $svc "fail-safe: start type could not be read"; $reasons.Add("start type of service $svc could not be read") }
        }
    }

    # (b) System volume -> disk -> every device above it.
    try {
        $diskNo = (Get-Partition -DriveLetter ([string]$env:SystemDrive).TrimEnd(':') -ErrorAction Stop).DiskNumber
        $disk = @(Get-CimInstance Win32_DiskDrive -ErrorAction Stop | Where-Object { $null -ne $diskNo -and $_.Index -eq $diskNo })
        if ($disk.Count -ne 1) { throw "system disk not identified" }
        _use $disk[0].PNPDeviceID "system disk" 2 $bootStorage
    } catch { $reasons.Add("system disk: $($_.Exception.Message)") }

    # (c) Every NIC that is not known to be inactive.
    try {
        foreach ($nic in @(Get-NetAdapter -ErrorAction Stop)) {
            if (@("Disconnected","Disabled","Not Present","Down") -contains [string]$nic.Status) { continue }
            _use $nic.PnPDeviceID "active NIC '$($nic.Name)'" 1 $activeNic
        }
    } catch { $reasons.Add("active NIC: $($_.Exception.Message)") }

    # (d) On any uncertainty also label every storage+net service in the
    #     signature set, so the report shows what was preserved and why.
    if ($reasons.Count -gt 0) {
        foreach ($s in $script:VmcServices) {
            if ($s.role -eq 'storage' -or $s.role -eq 'net') {
                _protect $s.name "fail-safe: boot/NIC observation uncertain, storage/net preserved"
            }
        }
    }

    return [ordered]@{
        services            = $prot
        boot_storage        = @($bootStorage | Select-Object -Unique)
        active_nic          = @($activeNic   | Select-Object -Unique)
        in_use_devices      = @($inUse       | Select-Object -Unique)
        detection_uncertain = ($reasons.Count -gt 0)
        uncertain_reasons   = $reasons.ToArray()
    }
}

function Test-VmcProtectionComplete {
    # True only for an explicit detection_uncertain = $false.
    param($Protection)
    if ($Protection -isnot [System.Collections.IDictionary]) { return $false }
    $v = $Protection['detection_uncertain']
    return ($v -is [bool] -and -not $v)
}

# ---------------------------------------------------------------
# 3. Allowlist matching. Registry entries are compared with the key that
#    would be deleted, not with the search rule that found it. Deleting a
#    key deletes everything below it, so an entry for a parent or for a
#    subkey also keeps the key. When an entry may refer to the key but that
#    cannot be decided, the verdict is "unclear" and the tree is preserved.
# ---------------------------------------------------------------

function Test-VmcAllowlisted {
    # Exact comparison with any name of the target, or vendor:<name>.
    param([string[]]$Allowlist,[string[]]$Target,[string]$Vendor)
    foreach ($a in @($Allowlist)) {
        if ([string]::IsNullOrWhiteSpace($a)) { continue }
        $x = $a.Trim().Trim('"')
        if ($x -like 'vendor:*') { if ($Vendor -and ($Vendor -eq $x.Substring(7).Trim())) { return $true } ; continue }
        foreach ($t in @($Target)) { if ($t -and ($t -eq $x)) { return $true } }
    }
    return $false
}

function ConvertTo-VmcRegistryPath {
    # One spelling for HKLM keys: provider prefix removed, long hive name,
    # numbered control sets treated as the current one. '' = not an HKLM path.
    param([string]$Path)
    $p = ([string]$Path).Trim().Trim('"') -replace '^(Microsoft\.PowerShell\.Core\\)?Registry::', ''
    if ($p -notmatch '^(?:HKLM:?|HKEY_LOCAL_MACHINE)(?:\\+(.*))?$') { return "" }
    $rest = if ($Matches.ContainsKey(1)) { $Matches[1] } else { "" }
    $parts = @(@("HKEY_LOCAL_MACHINE") + $rest.Split('\') | Where-Object { $_ })
    if ($parts.Count -gt 2 -and $parts[1] -eq 'SYSTEM' -and $parts[2] -match '^ControlSet\d{3}$') { $parts[2] = 'CurrentControlSet' }
    return ($parts -join '\')
}

function Test-VmcPathOverlap {
    # True when one path contains the other or both are equal. Segments of
    # -Entry may contain wildcards.
    param([string[]]$Key,[string[]]$Entry)
    for ($i = 0; $i -lt [Math]::Min($Key.Count, $Entry.Count); $i++) {
        if ($Key[$i] -ne $Entry[$i] -and $Key[$i] -notlike $Entry[$i]) { return $false }
    }
    return $true
}

function Get-VmcRegistryVerdict {
    # match | none | unclear for deleting the key -Path with this allowlist.
    param([string[]]$Allowlist,[string]$Path)
    $entries = @($Allowlist | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
        ForEach-Object { $_.Trim().Trim('"') } | Where-Object { $_ -notlike 'vendor:*' })
    if ($entries.Count -eq 0) { return "none" }
    $full = ConvertTo-VmcRegistryPath $Path
    if (-not $full) { return "unclear" }
    $key = $full.Split('\')
    $verdict = "none"
    foreach ($e in $entries) {
        try {
            $abs = ConvertTo-VmcRegistryPath $e
            if ($abs) {
                if (Test-VmcPathOverlap $key $abs.Split('\')) { return "match" }
                # '*' for a whole segment may have been meant to span several.
                $head = $abs.Split('*')[0]
                if ($abs -match '\\\*+\\' -and $full.StartsWith($head, [StringComparison]::OrdinalIgnoreCase)) { $verdict = "unclear" }
                continue
            }
            if ($e -match '^(HK|[A-Za-z]:|Registry::|Microsoft\.PowerShell)') { continue }   # another hive or a file
            $parts = @($e.Split('\') | Where-Object { $_ })
            if ($parts.Count -gt 1) {
                # A device instance id, or a path written relative to HKLM.
                foreach ($base in @('HKLM\SYSTEM\CurrentControlSet\Enum\', 'HKLM\')) {
                    if (Test-VmcPathOverlap $key (ConvertTo-VmcRegistryPath ($base + $e)).Split('\')) { return "match" }
                }
            }
            for ($i = 1; $i -lt $key.Count; $i++) {
                if ($parts.Count -eq 1 -and $i -ne $key.Count - 1) { continue }   # a bare name can only be the key itself
                if (Test-VmcPathOverlap $key[$i..($key.Count - 1)] $parts) { $verdict = "unclear" }
            }
        } catch { $verdict = "unclear" }   # e.g. a malformed wildcard
    }
    return $verdict
}

# ---------------------------------------------------------------
# 4. Enumeration. Produces residue items (present artifacts) with the
#    protection verdict already applied. Allowlisted items are neither
#    residue nor removed. Everything that could not be observed is listed
#    in .incomplete, so an empty result is never mistaken for a clean one.
# ---------------------------------------------------------------

function _VmcItem {
    param($Category,$Vendor,$Role,$Name,$Target,$Evidence,$Protected,$Reason,$Allowlisted,$Service = "")
    [pscustomobject][ordered]@{
        category    = $Category
        vendor      = $Vendor
        role        = $Role
        name        = $Name
        target      = $Target
        evidence    = $Evidence
        present     = $true
        protected   = [bool]$Protected
        allowlisted = [bool]$Allowlisted
        reason      = $Reason
        # removable = present AND not protected AND not allowlisted
        removable   = (-not $Protected) -and (-not $Allowlisted)
        service     = $Service
    }
}

function Get-VmcDriverStoreBlocks {
    # One text block per DriverStore package. Throws when pnputil fails.
    $r = Invoke-VmcNative "pnputil" @("/enum-drivers")
    if ($r.rc -ne 0 -and $r.rc -ne 259) { throw "pnputil /enum-drivers exited $($r.rc)" }   # 259 = no more items
    return @([regex]::Split($r.text, '(?:\r?\n[ \t]*){2,}') | Where-Object { $_ })
}

function Get-VmcResidueInventory {
    <#
      .SYNOPSIS  Enumerate present VM-tool residue with protection applied.
      .OUTPUTS   [pscustomobject] with .items (residue objects), .protection
                 (protected service set), .incomplete (what could not be
                 observed), .allowlist_used, .allowlist.
      This is the ONE function both cleanup (-Apply target selection) and
      strict verify (pass/fail) call, guaranteeing an identical residue set.
    #>
    param([string[]]$Allowlist = @())

    $prot = Get-VmcProtectedServiceSet
    $protSvc = $prot.services
    $items = New-Object System.Collections.Generic.List[object]
    $incomplete = New-Object System.Collections.Generic.List[object]
    function _incomplete($cat, $detail) {
        $incomplete.Add([pscustomobject][ordered]@{ category = $cat; detail = [string]$detail })
    }
    function _errors($cat, $what, $errs) {
        foreach ($e in @($errs)) {
            if ($e.CategoryInfo.Category -ne 'ObjectNotFound') { _incomplete $cat "${what}: $($e.Exception.Message)" }
        }
    }
    foreach ($r in $prot.uncertain_reasons) { _incomplete "protection" $r }

    $isProt = {
        param($svcName,$role)
        if ($svcName -and $protSvc.ContainsKey($svcName.ToString().ToLowerInvariant())) {
            return @($true, $protSvc[$svcName.ToString().ToLowerInvariant()])
        }
        if ($prot.detection_uncertain -and ($role -eq 'storage' -or $role -eq 'net')) {
            return @($true, "fail-safe: boot/NIC detection uncertain")
        }
        return @($false, "")
    }
    # Applies the registry verdict for the key behind an item to its
    # protection ($pv) and allowlist state. Returns @(protected, reason, allowlisted).
    $byKey = {
        param($cat,$key,$pv,$al)
        if ($pv[0] -or $al) { return @($pv[0], $pv[1], $al) }
        switch (Get-VmcRegistryVerdict -Allowlist $Allowlist -Path $key) {
            "match"   { return @($false, "", $true) }
            "unclear" {
                _incomplete $cat "cannot tell whether an allowlist entry refers to $key; write the full HKLM path"
                return @($true, "ambiguous allowlist entry -> preserved", $false)
            }
        }
        return @($false, "", $false)
    }

    # 4a. Installed product suites (read-only Uninstall hive).
    $installed = @()
    foreach ($root in @("HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall",
                        "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall")) {
        $errs = @()
        try { $installed += @(Get-ItemProperty -Path "$root\*" -ErrorAction SilentlyContinue -ErrorVariable errs) }
        catch { _incomplete "product" "${root}: $($_.Exception.Message)" }
        _errors "product" $root $errs
    }
    foreach ($p in $installed) {
        # Many entries have no DisplayName; strict mode rejects a direct read.
        $display = $p.PSObject.Properties['DisplayName']
        if (-not $display -or -not $display.Value) { continue }
        foreach ($suite in $script:VmcProductSuites) {
            if ($display.Value -notlike "*$($suite.pattern)*") { continue }
            $code = $p.PSChildName
            $al = Test-VmcAllowlisted -Allowlist $Allowlist -Target $code -Vendor $suite.vendor
            $items.Add( (_VmcItem "product" $suite.vendor "other" $display.Value $code `
                "Uninstall key $code" $false "" $al) )
            break
        }
    }

    # 4b. Services.
    $seen = @{}
    foreach ($s in $script:VmcServices) {
        if ($seen.ContainsKey($s.name)) { continue }   # service names ignore case
        $seen[$s.name] = $true
        $state = Get-VmcServiceStartState $s.name
        if ($state -eq "absent") { continue }
        $pv = & $isProt $s.name $s.role
        $al = Test-VmcAllowlisted -Allowlist $Allowlist -Target $s.name -Vendor $s.vendor
        $pv = & $byKey "service" "HKLM:\SYSTEM\CurrentControlSet\Services\$($s.name)" $pv $al
        if ($state -eq "unknown" -and -not $pv[0] -and -not $pv[2]) {
            _incomplete "service" "start type of $($s.name) could not be read"
            $pv = @($true, "start type could not be read -> preserved", $false)
        }
        $items.Add( (_VmcItem "service" $s.vendor $s.role $s.name $s.name `
            "Services\$($s.name) (start: $state)" $pv[0] $pv[1] $pv[2] $s.name) )
    }

    # 4c. Driver binaries. A binary follows its service: allowlisting the
    #     service keeps the file it needs.
    foreach ($d in $script:VmcDriverFiles) {
        $path = Join-Path $env:SystemRoot "System32\drivers\$($d.file)"
        try { if (-not (Test-Path -LiteralPath $path -ErrorAction Stop)) { continue } }
        catch { _incomplete "driver" "${path}: $($_.Exception.Message)"; continue }
        $pv = & $isProt $d.svc $d.role
        $al = Test-VmcAllowlisted -Allowlist $Allowlist -Target @($d.file, $path, $d.svc) -Vendor $d.vendor
        $items.Add( (_VmcItem "driver" $d.vendor $d.role $d.file $path `
            "driver binary $path (svc=$($d.svc))" $pv[0] $pv[1] $al $d.svc) )
    }

    # 4d. Registry keys. The parent is listed instead of using a wildcard
    #     path, because a wildcard hides "access denied". An Enum key that holds
    #     a present device is the identity the host or hypervisor gave it: it
    #     is not residue and is never deleted. Its non-present nodes stay
    #     candidates of 4f.
    $enumRoot = "HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Enum"
    $presentNodes = $null   # $null: the present devices could not be listed
    try {
        $presentNodes = @(Get-PnpDevice -PresentOnly -ErrorAction Stop | ForEach-Object { "$enumRoot\$($_.InstanceId)\" })
        if ($presentNodes.Count -eq 0) { throw "no present device was listed" }
    } catch { $presentNodes = $null; _incomplete "registry" "present devices could not be listed: $($_.Exception.Message)" }
    foreach ($r in $script:VmcRegistryKeys) {
        $cut = $r.path.LastIndexOf('\')
        $parent = $r.path.Substring(0, $cut); $leaf = $r.path.Substring($cut + 1)
        $errs = @(); $hits = @()
        try {
            $hits = @(Get-ChildItem -LiteralPath $parent -ErrorAction SilentlyContinue -ErrorVariable errs |
                Where-Object { $_.PSChildName -like $leaf })
        } catch { _incomplete "registry" "${parent}: $($_.Exception.Message)" }
        _errors "registry" $parent $errs
        foreach ($h in $hits) {
            $pv = @($false, "")
            $full = ConvertTo-VmcRegistryPath $h.PSPath
            if (-not $full) {
                _incomplete "registry" "unusable path for $($r.path)"
                $pv = @($true, "key path could not be resolved -> preserved")
            }
            foreach ($id in $prot.in_use_devices) {
                if ($full -and (Test-VmcPathOverlap $full.Split('\') "HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Enum\$id".Split('\'))) {
                    $pv = @($true, "device node in use by the system disk or an active NIC"); break
                }
            }
            # VirtIO PCI enum may hold the boot controller subkey -> if any
            # virtio storage is protected, preserve the whole VEN_1AF4 enum.
            if (($r.vendor -eq 'virtio') -and (($prot.boot_storage -contains 'viostor') -or ($prot.boot_storage -contains 'vioscsi') -or $prot.detection_uncertain)) {
                $pv = @($true, "boot-critical VirtIO storage enum (cannot isolate boot subkey)")
            }
            if (-not $pv[0] -and $full -like "$enumRoot\*") {
                if ($null -eq $presentNodes) { $pv = @($true, "present devices could not be listed -> preserved") }
                elseif (@($presentNodes | Where-Object { $_.StartsWith("$full\", [StringComparison]::OrdinalIgnoreCase) }).Count -gt 0) {
                    $pv = @($true, "key of a present device (identity set by the host/hypervisor)")
                }
            }
            $al = Test-VmcAllowlisted -Allowlist $Allowlist -Vendor $r.vendor
            $pv = & $byKey "registry" $h.PSPath $pv $al
            $items.Add( (_VmcItem "registry" $r.vendor $r.role $r.note $h.PSPath `
                "registry $($h.PSPath)" $pv[0] $pv[1] $pv[2]) )
        }
    }

    # 4e. DriverStore packages (pnputil). Protect any storage/net-looking
    #     package when boot/NIC is protected or detection is uncertain.
    try {
        foreach ($block in @(Get-VmcDriverStoreBlocks)) {
            if ($block -notmatch $script:VmcDriverStorePattern) { continue }
            $oem = @([regex]::Matches($block, '(?i)\boem\d+\.inf\b') | ForEach-Object { $_.Value.ToLowerInvariant() } | Select-Object -Unique)
            if ($oem.Count -ne 1) {
                _incomplete "driverstore" "a matching package has no single oem*.inf name"
                $items.Add( (_VmcItem "driverstore" "unknown" "other" "unresolved INF" "unknown" `
                    "pnputil block without resolvable oem*.inf" $true "unresolved INF -> preserved (status undeterminable)" $false) )
                continue
            }
            $oem = $oem[0]
            $vendor = "unknown"
            if ($block -match "VirtIO|Red.?Hat|QEMU|qemu") { $vendor = "virtio" }
            elseif ($block -match "VMware") { $vendor = "vmware" }
            elseif ($block -match "Oracle|VirtualBox") { $vendor = "virtualbox" }
            elseif ($block -match "Parallels") { $vendor = "parallels" }
            $looksStorageNet = ($block -match "viostor|vioscsi|SCSIAdapter|HDC|Storage|netkvm|Net\b|Network")
            $protFlag = $false; $reason = ""
            if ($looksStorageNet -and (($prot.boot_storage.Count -gt 0) -or ($prot.active_nic.Count -gt 0) -or $prot.detection_uncertain)) {
                $protFlag = $true; $reason = "storage/net driver package preserved (boot/active or uncertain)"
            }
            $al = Test-VmcAllowlisted -Allowlist $Allowlist -Target $oem -Vendor $vendor
            $items.Add( (_VmcItem "driverstore" $vendor "other" $oem $oem `
                "DriverStore package $oem" $protFlag $reason $al) )
        }
    } catch { _incomplete "driverstore" $_.Exception.Message }

    # 4f. Ghost (non-present) device nodes matching VM vendor IDs.
    try {
        $env:DEVMGR_SHOW_NONPRESENT_DEVICES = 1
        $ghosts = @(Get-PnpDevice -ErrorAction Stop | Where-Object { $_.Present -eq $false })
        foreach ($g in $ghosts) {
            $id = "$($g.InstanceId)"
            $match = $false
            foreach ($frag in $script:VmcDeviceIdFragments) { if ($id -match [regex]::Escape($frag)) { $match = $true; break } }
            if (-not $match) { continue }
            $vendor = "unknown"
            if ($id -match 'VEN_1AF4|QEMU|BOCHS|VEN_1B36|VEN_1234') { $vendor = "virtio" }
            elseif ($id -match 'VEN_15AD|VMware') { $vendor = "vmware" }
            elseif ($id -match 'VEN_80EE|VBOX') { $vendor = "virtualbox" }
            $al = Test-VmcAllowlisted -Allowlist $Allowlist -Target $id -Vendor $vendor
            # ghosts are non-present by definition -> safe to remove, but a
            # ghost that shares a service with a protected driver is preserved.
            $pv = & $isProt $g.Service "other"
            $pv = & $byKey "ghost" "HKLM:\SYSTEM\CurrentControlSet\Enum\$id" $pv $al
            $items.Add( (_VmcItem "ghost" $vendor "other" $g.FriendlyName $id `
                "non-present PnP node $id" $pv[0] $pv[1] $pv[2]) )
        }
    } catch { _incomplete "ghost" $_.Exception.Message }

    [pscustomobject][ordered]@{
        items          = $items.ToArray()
        protection     = $prot
        incomplete     = $incomplete.ToArray()
        allowlist      = @($Allowlist)
        allowlist_used = (@($Allowlist | Where-Object { $_ -and $_.Trim() }).Count -gt 0)
    }
}

# ---------------------------------------------------------------
# 5. Host-controlled device naming report (cannot be changed from the
#    guest). Device friendly names come from PCI/ACPI IDs set by the
#    hypervisor; the hardware IDs are immutable inside the guest.
# ---------------------------------------------------------------
function Get-VmcHostControlledDevices {
    $out = New-Object System.Collections.Generic.List[object]
    try {
        $present = @(Get-PnpDevice -PresentOnly -ErrorAction Stop)
        foreach ($d in $present) {
            $id = "$($d.InstanceId)"; $nm = "$($d.FriendlyName)"
            $hit = $false
            foreach ($frag in $script:VmcDeviceIdFragments) { if (($id -match [regex]::Escape($frag)) -or ($nm -match [regex]::Escape($frag))) { $hit = $true; break } }
            if ($hit) {
                $out.Add([pscustomobject][ordered]@{
                    name        = $nm
                    instance_id = $id
                    note        = "host/hypervisor-controlled PCI/ACPI identity; hardware IDs not changeable from inside the guest"
                })
            }
        }
    } catch {
        $out.Add([pscustomobject][ordered]@{ name = "(not observed)"; instance_id = ""; note = "listing present devices failed: $($_.Exception.Message)" })
    }
    return $out.ToArray()
}

# ---------------------------------------------------------------
# 6. PURE helpers (no host access): allowlist parsing, report build and
#    check, canonical evidence, sha256. Unit-testable off-guest.
# ---------------------------------------------------------------

function Read-VmcAllowlist {
    # Reads an allowlist file: one entry per line, blanks ignored. '#' starts
    # a comment at the start of a line or after a space; elsewhere it belongs
    # to the entry (device ids contain it). Entry = a target (service/inf/
    # path/key/code/instanceid) or 'vendor:<name>'. Returns string[].
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return @() }
    if (-not (Test-Path -LiteralPath $Path)) { throw "allowlist not found: $Path" }
    $lines = Get-Content -LiteralPath $Path -ErrorAction Stop
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($l in $lines) {
        $t = ($l -replace '(^|\s)#.*$', '').Trim()
        if ($t.Length -gt 0) { $out.Add($t) }
    }
    return $out.ToArray()
}

function Get-VmcSha256Hex {
    param([string]$Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
        $hash = $sha.ComputeHash($bytes)
        return ([System.BitConverter]::ToString($hash)).Replace("-","").ToLowerInvariant()
    } finally { $sha.Dispose() }
}

function ConvertTo-VmcCanonicalEvidence {
    # Deterministic, cross-language-reproducible evidence text. Covers
    # identity + per-check structured verdicts + summary counts. US=0x1f.
    # Documented so the Python gate can recompute byte-for-byte.
    param($Identity,$Checks,$Summary)
    $US = [char]0x1f
    $sb = New-Object System.Text.StringBuilder
    $null = $sb.Append("identity$US$($Identity.vm_name)$US$($Identity.vm_uuid)$US$($Identity.image_id)")
    foreach ($c in $Checks) {
        $null = $sb.Append("`n")
        $null = $sb.Append("check$US$($c.id)$US$($c.category)$US$($c.result)$US$($c.residue_count)$US$($c.protected_count)")
    }
    $null = $sb.Append("`n")
    $null = $sb.Append("summary$US$($Summary.categories_total)$US$($Summary.categories_clean)$US$($Summary.categories_residue)$US$($Summary.residue_items)$US$($Summary.protected_items)$US$($Summary.unknown)")
    return $sb.ToString()
}

function New-VmcFinalizeReport {
    <#
      Build the fixed-schema report object from already-collected data.
      PURE: no host access, so it is unit-testable off-guest with synthetic
      input (the Python gate validates the emitted JSON + recomputes the hash).
      overall_pass needs residue_items = 0 AND unknown = 0. cleanup_actions and
      cleanup_summary say what the removal engine did; they never decide it.
      SECRETS POLICY: this function has no access to and never records product
      keys, passwords, the Windows MachineGuid, or account data. vm_uuid is the
      CALLER-SUPPLIED VM/image identity used purely for host-gate binding.
    #>
    param(
        [hashtable]$HostInfo,        # hostname, os_caption, os_version, os_build, os_arch, ps_version ($Host is a read-only automatic var)
        [hashtable]$Identity,        # vm_name, vm_uuid, image_id, identity_source
        [object[]]$Items = @(),      # residue items (present artifacts)
        [object[]]$Actions = @(),    # cleanup actions
        [hashtable]$Protection,      # boot_storage, active_nic, detection_uncertain
        [object[]]$HostControlled = @(),
        [string[]]$Allowlist = @(),
        [bool]$CleanupApplied = $true,
        [bool]$StrictVerify = $true,
        [string]$ToolVersion = "R23",
        [object[]]$Incomplete = @()  # category + detail of what could not be observed
    )

    $detUncertain = -not (Test-VmcProtectionComplete $Protection)
    $incompleteOut = @($Incomplete | Where-Object { $_ } | ForEach-Object {
        [ordered]@{ category = [string]$_.category; detail = [string]$_.detail }
    })
    if ($detUncertain -and @($incompleteOut | Where-Object { $_.category -eq 'protection' }).Count -eq 0) {
        $incompleteOut += [ordered]@{ category = "protection"; detail = "services of the system disk or an active NIC were not determined" }
    }

    $categories = @("product","service","driver","registry","driverstore","ghost")
    $checks = New-Object System.Collections.Generic.List[object]
    $residueTotal = 0; $protectedTotal = 0
    foreach ($cat in $categories) {
        $catItems = @($Items | Where-Object { $_.category -eq $cat })
        $present = @($catItems | Where-Object { $_.present })
        $residue = @($present | Where-Object { $_.removable })
        $protected = @($present | Where-Object { $_.protected })
        $residueTotal += $residue.Count
        $protectedTotal += $protected.Count
        $missing = @($incompleteOut | Where-Object { $_.category -eq $cat }).Count
        $result = if ($residue.Count -gt 0) { "residue" } elseif ($missing -gt 0) { "unknown" } else { "clean" }
        $ev = (@($residue | ForEach-Object { $_.target }) -join ", ")
        $checks.Add([pscustomobject][ordered]@{
            id              = "residue.$cat"
            category        = $cat
            name            = "$cat residue"
            result          = $result
            present_count   = $present.Count
            residue_count   = $residue.Count
            protected_count = $protected.Count
            evidence        = $ev
        })
    }

    $summary = [ordered]@{
        categories_total   = $categories.Count
        categories_clean   = @($checks | Where-Object { $_.result -eq 'clean' }).Count
        categories_residue = @($checks | Where-Object { $_.result -eq 'residue' }).Count
        residue_items      = $residueTotal
        protected_items    = $protectedTotal
        unknown            = $incompleteOut.Count
    }

    $overallPass = ($residueTotal -eq 0) -and ($incompleteOut.Count -eq 0)

    $residueItemsOut = @($Items | Where-Object { $_.present -and $_.removable } | ForEach-Object {
        [ordered]@{ category=$_.category; vendor=$_.vendor; name=$_.name; target=$_.target; evidence=$_.evidence }
    })
    $protectedItemsOut = @($Items | Where-Object { $_.present -and $_.protected } | ForEach-Object {
        [ordered]@{ category=$_.category; vendor=$_.vendor; name=$_.name; target=$_.target; reason=$_.reason }
    })

    $actionCounts = [ordered]@{}
    foreach ($a in @("removed","failed","would-remove","kept-protected","kept-allowlisted","kept-undeterminable")) {
        $actionCounts[$a.Replace('-','_')] = @($Actions | Where-Object { $_ -and $_.action -eq $a }).Count
    }

    $idObj = [ordered]@{
        vm_name         = [string]$Identity.vm_name
        vm_uuid         = [string]$Identity.vm_uuid
        image_id        = [string]$Identity.image_id
        identity_source = [string]$Identity.identity_source
    }

    $canonText = ConvertTo-VmcCanonicalEvidence -Identity $idObj -Checks $checks -Summary $summary
    $sha = Get-VmcSha256Hex -Text $canonText

    # Precompute scalars so no pipeline/cast runs inside the hashtable literal
    # (keeps error attribution precise and avoids literal-context quirks).
    $allowlistUsed = (@($Allowlist | Where-Object { $_ -and ([string]$_).Trim() }).Count -gt 0)
    $bootStorageSvc = @(); $activeNicSvc = @()
    if ($Protection) { $bootStorageSvc = @($Protection['boot_storage']); $activeNicSvc = @($Protection['active_nic']) }

    $report = [ordered]@{
        schema          = "stealthvm.qa-finalize"
        schema_version  = "1.0"
        generated_utc   = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
        tool            = "StealthVM guest finalize-qa-image"
        tool_version    = $ToolVersion
        host            = [ordered]@{
            hostname    = [string]$HostInfo.hostname
            os_caption  = [string]$HostInfo.os_caption
            os_version  = [string]$HostInfo.os_version
            os_build    = [string]$HostInfo.os_build
            os_arch     = [string]$HostInfo.os_arch
            ps_version  = [string]$HostInfo.ps_version
        }
        image_identity  = $idObj
        mode            = [ordered]@{
            cleanup_applied     = [bool]$CleanupApplied
            strict_verify       = [bool]$StrictVerify
            allowlist_used      = $allowlistUsed
            allowlist_entries   = @($Allowlist)
            detection_uncertain = $detUncertain
        }
        checks            = $checks.ToArray()
        incomplete_observations = @($incompleteOut)
        residue_items     = @($residueItemsOut)
        protected_items   = @($protectedItemsOut)
        cleanup_actions   = @($Actions)
        cleanup_summary   = $actionCounts
        protected_devices = [ordered]@{
            boot_storage_services = $bootStorageSvc
            active_nic_services   = $activeNicSvc
            detection_uncertain   = $detUncertain
        }
        host_controlled_devices = @($HostControlled)
        host_controlled_notes   = @(
            "VM/PCI/ACPI device identities (names, hardware IDs) are set by the host/hypervisor and cannot be changed from inside the guest.",
            "Excluded from this report by policy: Windows product key, account passwords, Windows MachineGuid (HKLM\SOFTWARE\Microsoft\Cryptography\MachineGuid), and other secrets.",
            "image_identity.vm_uuid is the caller-supplied VM/libvirt domain UUID used only for host-gate binding; it is NOT the Windows MachineGuid and is not harvested from inside the guest."
        )
        summary         = $summary
        overall_pass    = [bool]$overallPass
        canonicalization = "evidence_sha256 = sha256(UTF8) of newline-joined records: 'identity'US vm_name US vm_uuid US image_id; per check 'check'US id US category US result US residue_count US protected_count; 'summary'US categories_total US categories_clean US categories_residue US residue_items US protected_items US unknown. US=U+001F."
        evidence_sha256 = $sha
    }
    return $report
}

function Get-VmcReportProblems {
    # Why a parsed finalize report must not authorize the next step. Empty
    # result = clean and complete. Types are checked, because in PowerShell a
    # non-empty string such as "false" counts as true.
    param($Report)
    $get = {
        param($o,$name)
        if ($null -eq $o) { return $null }
        $p = $o.PSObject.Properties[$name]
        if ($p) { return ,$p.Value }
        return $null
    }
    if ((& $get $Report 'schema') -cne 'stealthvm.qa-finalize') { "not a StealthVM finalize report"; return }
    if ((& $get $Report 'schema_version') -cne '1.0') { "unsupported schema_version" }
    $pass = & $get $Report 'overall_pass'
    if ($pass -isnot [bool]) { "overall_pass is not a boolean" }
    elseif (-not $pass) { "overall_pass is false" }
    $summary = & $get $Report 'summary'
    foreach ($n in @('residue_items','unknown')) {
        $v = & $get $summary $n
        if ($v -isnot [int] -and $v -isnot [long]) { "summary.$n is not an integer" }
        elseif ($v -ne 0) { "summary.$n is $v" }
    }
    $u = & $get (& $get $Report 'mode') 'detection_uncertain'
    if ($u -isnot [bool] -or $u) { "mode.detection_uncertain is not false" }
}

function Get-VmcHostInfo {
    $os = $null
    try { $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop } catch {}
    return @{
        hostname   = $env:COMPUTERNAME
        os_caption = if ($os) { $os.Caption } else { "" }
        os_version = if ($os) { $os.Version } else { "" }
        os_build   = if ($os) { $os.BuildNumber } else { "" }
        os_arch    = if ($os) { $os.OSArchitecture } else { "" }
        ps_version = $PSVersionTable.PSVersion.ToString()
    }
}

# ---------------------------------------------------------------
# 7. Removal engine. Used by BOTH cleanup.ps1 -Apply and
#    finalize-qa-image.ps1 so the apply path and the finalize path
#    remove the exact same residue set under the exact same
#    protection rules. Returns action records for the report.
#      action: removed | would-remove | failed | kept-protected |
#              kept-allowlisted | kept-undeterminable
#    -Apply:$false  => dry-run (would-remove), changes nothing.
#    With an incomplete protection result no candidate is touched, in
#    either mode.
# ---------------------------------------------------------------
function Invoke-VmcRemoval {
    param(
        [Parameter(Mandatory)] $Inventory,   # output of Get-VmcResidueInventory
        [bool]$Apply = $false
    )
    $actions = New-Object System.Collections.Generic.List[object]
    function _act($cat,$target,$action,$detail) {
        $actions.Add([pscustomobject][ordered]@{ category=$cat; target=$target; action=$action; detail=$detail })
    }
    # Records a finished uninstall/removal command by its exit code.
    function _byCode($cat,$target,$what,$code,$text = "") {
        if (@(0,3010,1641) -contains $code) { _act $cat $target "removed" "$what (rc=$code)" }   # 3010/1641: reboot needed
        elseif ($null -eq $code) { _act $cat $target "failed" "$what gave no exit code: $text" }
        else { _act $cat $target "failed" "$what rc=${code}: $text" }
    }

    $complete = Test-VmcProtectionComplete $Inventory.protection
    # Services that stay installed. Their binaries must stay too, because a
    # boot-start service without its file can stop Windows from starting.
    $svcKept = @{}

    # Order: products -> services -> driver binaries -> driverstore ->
    # registry -> ghost. (Uninstall products first so their services/files
    # are gone; delete binaries only after services are removed.)
    $order = @("product","service","driver","driverstore","registry","ghost")
    $byCat = @{}
    foreach ($c in $order) { $byCat[$c] = @($Inventory.items | Where-Object { $_.category -eq $c }) }

    foreach ($cat in $order) {
        foreach ($it in $byCat[$cat]) {
            if ($cat -eq "service") { $svcKept[$it.target.ToLowerInvariant()] = $true }
            if ($it.protected)   { _act $cat $it.target "kept-protected"   $it.reason; continue }
            if ($it.allowlisted) { _act $cat $it.target "kept-allowlisted" "operator allowlist"; continue }
            if (-not $it.removable) { _act $cat $it.target "kept-undeterminable" $it.reason; continue }
            if (-not $complete) { _act $cat $it.target "kept-undeterminable" "services of the system disk or an active NIC were not determined"; continue }
            if ($cat -eq "driver" -and $Apply -and $svcKept.ContainsKey($it.service.ToLowerInvariant())) {
                _act $cat $it.target "kept-undeterminable" "service $($it.service) is still installed"; continue
            }

            if (-not $Apply) { _act $cat $it.target "would-remove" $it.evidence; continue }

            try {
                switch ($cat) {
                    "product" {
                        # Prefer a quiet uninstall string; fall back to msiexec
                        # when the target looks like an MSI ProductCode GUID.
                        $uq = $null
                        try { $uq = (Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\$($it.target)" -ErrorAction Stop).QuietUninstallString } catch {}
                        if (-not $uq) { try { $uq = (Get-ItemProperty "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\$($it.target)" -ErrorAction Stop).QuietUninstallString } catch {} }
                        if ($uq) {
                            # /s with outer quotes keeps the quotes inside the command.
                            $p = Start-Process -FilePath "cmd.exe" -ArgumentList ('/d /s /c "' + $uq + '"') -Wait -PassThru -NoNewWindow -ErrorAction Stop
                            _byCode $cat $it.target "QuietUninstallString" $p.ExitCode
                        } elseif ($it.target -match '^\{[0-9A-Fa-f-]+\}$') {
                            $p = Start-Process -FilePath "msiexec.exe" -ArgumentList "/x", $it.target, "/qn", "/norestart" -Wait -PassThru -NoNewWindow -ErrorAction Stop
                            _byCode $cat $it.target "msiexec /x" $p.ExitCode
                        } else { _act $cat $it.target "failed" "no QuietUninstallString and target is not an MSI ProductCode" }
                    }
                    "service" {
                        # An uninstaller above may already have removed it.
                        if ((Get-VmcServiceStartState $it.target) -eq "absent") {
                            _act $cat $it.target "removed" "removed with its product"
                            $svcKept.Remove($it.target.ToLowerInvariant()); break
                        }
                        try { Stop-Service $it.target -Force -ErrorAction Stop } catch {}
                        $r = Invoke-VmcNative "sc.exe" @("delete", $it.target)
                        _byCode $cat $it.target "sc delete" $r.rc $r.text
                        if ($r.rc -eq 0) { $svcKept.Remove($it.target.ToLowerInvariant()) }
                    }
                    "driver" {
                        if (Test-Path -LiteralPath $it.target -ErrorAction Stop) { Remove-Item -LiteralPath $it.target -Force -ErrorAction Stop }
                        _act $cat $it.target "removed" "driver binary deleted"
                    }
                    "driverstore" {
                        $r = Invoke-VmcNative "pnputil" @("/delete-driver", $it.target, "/uninstall", "/force")
                        _byCode $cat $it.target "pnputil /delete-driver /uninstall" $r.rc $r.text
                    }
                    "registry" {
                        if (Test-Path -LiteralPath $it.target -ErrorAction Stop) { Remove-Item -LiteralPath $it.target -Recurse -Force -ErrorAction Stop }
                        _act $cat $it.target "removed" "registry key deleted"
                    }
                    "ghost" {
                        $r = Invoke-VmcNative "pnputil" @("/remove-device", "$($it.target)")
                        _byCode $cat $it.target "pnputil /remove-device (needs Win10 1903+)" $r.rc $r.text
                    }
                }
            } catch {
                _act $cat $it.target "failed" $_.Exception.Message
            }
        }
    }
    return $actions.ToArray()
}

# ---------------------------------------------------------------
# 8. JSON writer. Windows PowerShell 5.1 Set-Content -Encoding UTF8
#    emits a UTF-8 BOM, which standard JSON parsers (incl. the host
#    gate's python json.load) reject. Write UTF-8 WITHOUT BOM.
# ---------------------------------------------------------------
function Write-VmcJsonFile {
    # Writes a temporary file next to -Path, reads it back and moves it into
    # place, so -Path never holds a partial report. Throws on any failure.
    # -NoClobber also fails when -Path already exists.
    param(
        [Parameter(Mandatory)] $Object,
        [Parameter(Mandatory)] [string]$Path,
        [int]$Depth = 12,
        [switch]$NoClobber
    )
    $json = $Object | ConvertTo-Json -Depth $Depth
    $enc = New-Object System.Text.UTF8Encoding($false)   # $false => no BOM
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    $tmp = "$full.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        [System.IO.File]::WriteAllText($tmp, $json, $enc)
        if ([System.IO.File]::ReadAllText($tmp, $enc) -cne $json) { throw "written report differs from its source: $tmp" }
        if ($NoClobber -or -not [System.IO.File]::Exists($full)) { [System.IO.File]::Move($tmp, $full) }
        else { [System.IO.File]::Replace($tmp, $full, [NullString]::Value) }
    } finally {
        if ([System.IO.File]::Exists($tmp)) { [System.IO.File]::Delete($tmp) }
    }
}
