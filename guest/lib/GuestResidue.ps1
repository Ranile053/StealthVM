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

# ---------------------------------------------------------------
# 2. Protection layer. Determines which service names must NEVER be
#    removed because they currently back the system/boot volume or an
#    active NIC. FAIL-SAFE: if detection is uncertain, every
#    storage+net service is treated as protected and the uncertainty
#    is surfaced (recorded in the report), so the pipeline can never
#    silently delete a boot/active driver.
# ---------------------------------------------------------------

function Test-VmcBootStartService {
    # Boot (0) / System (1) start => loaded by boot loader / early kernel.
    param([string]$Name)
    try {
        $start = (Get-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Services\$Name" -Name Start -ErrorAction Stop).Start
        return ($start -eq 0 -or $start -eq 1)
    } catch { return $false }
}

function Get-VmcProtectedServiceSet {
    # Returns [ordered]@{ services = @{svc=reason}; boot_storage=@();
    #   active_nic=@(); detection_uncertain = $bool }
    $prot = @{}
    $bootStorage = New-Object System.Collections.Generic.List[string]
    $activeNic   = New-Object System.Collections.Generic.List[string]
    $uncertain = $false

    function _add($map, $name, $reason) {
        if (-not $name) { return }
        $k = $name.ToString().ToLowerInvariant()
        if (-not $map.ContainsKey($k)) { $map[$k] = $reason }
    }

    # (a) Explicit boot-start virtio/Hyper-V storage: unconditional guard.
    foreach ($svc in @("viostor","vioscsi","storvsc")) {
        if (Test-VmcBootStartService $svc) {
            _add $prot $svc "boot-start storage service (Start=0/1)"
            $bootStorage.Add($svc.ToLowerInvariant())
        }
    }

    # (b) Service that actually backs the system/boot volume, resolved
    #     from the system drive -> physical disk -> PnP parent -> service.
    try {
        $sysLetter = ($env:SystemDrive).TrimEnd(':')
        $part = Get-Partition -DriveLetter $sysLetter -ErrorAction Stop
        $diskNo = $part.DiskNumber
        $disk = Get-CimInstance Win32_DiskDrive -ErrorAction Stop |
            Where-Object { $_.Index -eq $diskNo }
        if ($disk -and $disk.PNPDeviceID) {
            $dev = Get-PnpDevice -InstanceId $disk.PNPDeviceID -ErrorAction Stop
            # the disk's own service, then its parent controller's service
            foreach ($svcName in @($dev.Service)) { _add $prot $svcName "service backing system/boot disk"; if ($svcName){$bootStorage.Add($svcName.ToLowerInvariant())} }
            try {
                $parentId = (Get-PnpDeviceProperty -InstanceId $disk.PNPDeviceID -KeyName 'DEVPKEY_Device_Parent' -ErrorAction Stop).Data
                if ($parentId) {
                    $pdev = Get-PnpDevice -InstanceId $parentId -ErrorAction Stop
                    foreach ($svcName in @($pdev.Service)) { _add $prot $svcName "storage controller backing system/boot disk"; if ($svcName){$bootStorage.Add($svcName.ToLowerInvariant())} }
                }
            } catch { }
        } else { $uncertain = $true }
    } catch { $uncertain = $true }

    # (c) Services backing any currently-active NIC (link up).
    try {
        $ups = Get-NetAdapter -ErrorAction Stop | Where-Object { $_.Status -eq 'Up' }
        if ($ups) {
            foreach ($a in $ups) {
                try {
                    $pdev = Get-PnpDevice -InstanceId $a.PnPDeviceID -ErrorAction Stop
                    foreach ($svcName in @($pdev.Service)) { _add $prot $svcName "driver backing active NIC '$($a.Name)'"; if ($svcName){$activeNic.Add($svcName.ToLowerInvariant())} }
                } catch { $uncertain = $true }
            }
        }
    } catch { $uncertain = $true }

    # (d) FAIL-SAFE: on any uncertainty, protect every storage+net service
    #     in the signature set so an undetectable boot/active driver cannot
    #     be deleted.
    if ($uncertain) {
        foreach ($s in $script:VmcServices) {
            if ($s.role -eq 'storage' -or $s.role -eq 'net') {
                _add $prot $s.name "fail-safe: boot/NIC detection uncertain, storage/net preserved"
            }
        }
    }

    $out = [ordered]@{
        services            = $prot
        boot_storage        = @($bootStorage | Select-Object -Unique)
        active_nic          = @($activeNic   | Select-Object -Unique)
        detection_uncertain = $uncertain
    }
    return $out
}

# ---------------------------------------------------------------
# 3. Enumeration. Produces residue items (present artifacts) with the
#    protection verdict already applied. Allowlist entries (by target
#    or vendor) are marked allowlisted => not residue, not removed.
# ---------------------------------------------------------------

function _VmcItem {
    param($Category,$Vendor,$Role,$Name,$Target,$Evidence,$Protected,$Reason,$Allowlisted)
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
    }
}

function Test-VmcAllowlisted {
    param([string[]]$Allowlist,[string]$Target,[string]$Vendor)
    if (-not $Allowlist) { return $false }
    foreach ($a in $Allowlist) {
        if ([string]::IsNullOrWhiteSpace($a)) { continue }
        $x = $a.Trim()
        if ($x -like 'vendor:*') { if ($Vendor -and ($Vendor -eq $x.Substring(7).Trim())) { return $true } ; continue }
        if ($Target -and ($Target.ToLowerInvariant() -eq $x.ToLowerInvariant())) { return $true }
    }
    return $false
}

function Get-VmcResidueInventory {
    <#
      .SYNOPSIS  Enumerate present VM-tool residue with protection applied.
      .OUTPUTS   [pscustomobject] with .items (residue objects), .protection
                 (protected service set), .allowlist_used, .allowlist.
      This is the ONE function both cleanup (-Apply target selection) and
      strict verify (pass/fail) call, guaranteeing an identical residue set.
    #>
    param([string[]]$Allowlist = @())

    $prot = Get-VmcProtectedServiceSet
    $protSvc = $prot.services
    $items = New-Object System.Collections.Generic.List[object]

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

    # 3a. Installed product suites (read-only Uninstall hive).
    $uninstallRoots = @(
        "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*",
        "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*"
    )
    $installed = @(Get-ItemProperty $uninstallRoots -ErrorAction SilentlyContinue |
        Where-Object { $_.DisplayName })
    foreach ($suite in $script:VmcProductSuites) {
        foreach ($p in $installed) {
            if ($p.DisplayName -like "*$($suite.pattern)*") {
                $code = $p.PSChildName
                $al = Test-VmcAllowlisted -Allowlist $Allowlist -Target $code -Vendor $suite.vendor
                $items.Add( (_VmcItem "product" $suite.vendor "other" $p.DisplayName $code `
                    "Uninstall key $code" $false "" $al) )
            }
        }
    }

    # 3b. Services.
    foreach ($s in $script:VmcServices) {
        $key = "HKLM:\SYSTEM\CurrentControlSet\Services\$($s.name)"
        if (Test-Path $key) {
            $start = $null
            try { $start = (Get-ItemProperty -Path $key -Name Start -ErrorAction Stop).Start } catch {}
            $pv = & $isProt $s.name $s.role
            $al = Test-VmcAllowlisted -Allowlist $Allowlist -Target $s.name -Vendor $s.vendor
            $items.Add( (_VmcItem "service" $s.vendor $s.role $s.name $s.name `
                "Services\$($s.name) (Start=$start)" $pv[0] $pv[1] $al) )
        }
    }

    # 3c. Driver binaries.
    foreach ($d in $script:VmcDriverFiles) {
        $path = Join-Path $env:SystemRoot "System32\drivers\$($d.file)"
        if (Test-Path $path) {
            $pv = & $isProt $d.svc $d.role
            $al = Test-VmcAllowlisted -Allowlist $Allowlist -Target $d.file -Vendor $d.vendor
            $items.Add( (_VmcItem "driver" $d.vendor $d.role $d.file $path `
                "driver binary $path (svc=$($d.svc))" $pv[0] $pv[1] $al) )
        }
    }

    # 3d. Registry keys.
    foreach ($r in $script:VmcRegistryKeys) {
        $hits = @(Get-Item $r.path -ErrorAction SilentlyContinue)
        foreach ($h in $hits) {
            $pv = & $isProt $null $r.role
            # VirtIO PCI enum may hold the boot controller subkey -> if any
            # virtio storage is protected, preserve the whole VEN_1AF4 enum.
            if (($r.vendor -eq 'virtio') -and ($h.PSPath -match 'VEN_1AF4') -and (($prot.boot_storage.Count -gt 0) -or $prot.detection_uncertain)) {
                $pv = @($true, "boot-critical VirtIO storage enum (cannot isolate boot subkey)")
            }
            $al = Test-VmcAllowlisted -Allowlist $Allowlist -Target $r.path -Vendor $r.vendor
            $items.Add( (_VmcItem "registry" $r.vendor $r.role $r.note $h.PSPath `
                "registry $($h.PSPath)" $pv[0] $pv[1] $al) )
        }
    }

    # 3e. DriverStore packages (pnputil). Protect any storage/net-looking
    #     package when boot/NIC is protected or detection is uncertain.
    try {
        $blocks = pnputil /enum-drivers 2>$null | Select-String -Pattern $script:VmcDriverStorePattern -Context 4,8
        foreach ($m in @($blocks)) {
            $block = (@($m.Context.PreContext) + @($m.Line) + @($m.Context.PostContext)) -join "`n"
            $oem = ([regex]::Match($block, "oem\d+\.inf")).Value
            if (-not $oem) {
                $items.Add( (_VmcItem "driverstore" "unknown" "other" "unresolved INF" "unknown" `
                    "pnputil block without resolvable oem*.inf" $true "unresolved INF -> preserved (status undeterminable)" $false) )
                continue
            }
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
    } catch { }

    # 3f. Ghost (non-present) device nodes matching VM vendor IDs.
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
            $items.Add( (_VmcItem "ghost" $vendor "other" $g.FriendlyName $id `
                "non-present PnP node $id" $pv[0] $pv[1] $al) )
        }
    } catch { }

    [pscustomobject][ordered]@{
        items          = $items.ToArray()
        protection     = $prot
        allowlist      = @($Allowlist)
        allowlist_used = (@($Allowlist | Where-Object { $_ -and $_.Trim() }).Count -gt 0)
    }
}

# ---------------------------------------------------------------
# 4. Host-controlled device naming report (cannot be changed from the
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
    } catch { }
    return $out.ToArray()
}

# ---------------------------------------------------------------
# 5. PURE helpers (no host access): allowlist parsing, report build,
#    canonical evidence, sha256. Unit-testable off-guest.
# ---------------------------------------------------------------

function Read-VmcAllowlist {
    # Reads an allowlist file: one entry per line, '#' comments, blanks
    # ignored. Entry = a target (service/inf/path/code/instanceid) or
    # 'vendor:<name>'. Returns string[].
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return @() }
    if (-not (Test-Path $Path)) { throw "allowlist not found: $Path" }
    $lines = Get-Content -LiteralPath $Path -ErrorAction Stop
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($l in $lines) {
        $t = $l
        $hash = $t.IndexOf('#'); if ($hash -ge 0) { $t = $t.Substring(0,$hash) }
        $t = $t.Trim()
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
        [string]$ToolVersion = "R23"
    )

    $vendors = Get-VmcVendorList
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
        $result = if ($residue.Count -gt 0) { "residue" } else { "clean" }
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
        unknown            = 0
    }

    $overallPass = ($residueTotal -eq 0)

    $residueItemsOut = @($Items | Where-Object { $_.present -and $_.removable } | ForEach-Object {
        [ordered]@{ category=$_.category; vendor=$_.vendor; name=$_.name; target=$_.target; evidence=$_.evidence }
    })
    $protectedItemsOut = @($Items | Where-Object { $_.present -and $_.protected } | ForEach-Object {
        [ordered]@{ category=$_.category; vendor=$_.vendor; name=$_.name; target=$_.target; reason=$_.reason }
    })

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
    $detUncertain  = [bool]$Protection.detection_uncertain
    $bootStorageSvc = @($Protection.boot_storage)
    $activeNicSvc   = @($Protection.active_nic)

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
        residue_items     = @($residueItemsOut)
        protected_items   = @($protectedItemsOut)
        cleanup_actions   = @($Actions)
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
# 6. Removal engine. Used by BOTH cleanup.ps1 -Apply and
#    finalize-qa-image.ps1 so the apply path and the finalize path
#    remove the exact same residue set under the exact same
#    protection rules. Returns action records for the report.
#      action: removed | would-remove | failed | kept-protected |
#              kept-allowlisted | kept-undeterminable
#    -Apply:$false  => dry-run (would-remove), changes nothing.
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

    # Order: products -> services -> driver binaries -> driverstore ->
    # registry -> ghost. (Uninstall products first so their services/files
    # are gone; delete binaries only after services are removed.)
    $order = @("product","service","driver","driverstore","registry","ghost")
    $byCat = @{}
    foreach ($c in $order) { $byCat[$c] = @($Inventory.items | Where-Object { $_.category -eq $c }) }

    foreach ($cat in $order) {
        foreach ($it in $byCat[$cat]) {
            if ($it.protected)   { _act $cat $it.target "kept-protected"   $it.reason; continue }
            if ($it.allowlisted) { _act $cat $it.target "kept-allowlisted" "operator allowlist"; continue }
            if (-not $it.removable) { _act $cat $it.target "kept-undeterminable" $it.reason; continue }

            if (-not $Apply) { _act $cat $it.target "would-remove" $it.evidence; continue }

            try {
                switch ($cat) {
                    "product" {
                        # Prefer a quiet uninstall string; fall back to msiexec
                        # when the target looks like an MSI ProductCode GUID.
                        $done = $false
                        $uq = $null
                        try { $uq = (Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\$($it.target)" -ErrorAction Stop).QuietUninstallString } catch {}
                        if (-not $uq) { try { $uq = (Get-ItemProperty "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\$($it.target)" -ErrorAction Stop).QuietUninstallString } catch {} }
                        if ($uq) {
                            Start-Process -FilePath "cmd.exe" -ArgumentList "/c", $uq -Wait -NoNewWindow -ErrorAction Stop
                            _act $cat $it.target "removed" "QuietUninstallString"; $done = $true
                        }
                        if (-not $done -and ($it.target -match '^\{[0-9A-Fa-f-]+\}$')) {
                            $p = Start-Process -FilePath "msiexec.exe" -ArgumentList "/x", $it.target, "/qn", "/norestart" -Wait -PassThru -NoNewWindow -ErrorAction Stop
                            if ($p.ExitCode -eq 0 -or $p.ExitCode -eq 3010) { _act $cat $it.target "removed" "msiexec /x (rc=$($p.ExitCode))" }
                            else { _act $cat $it.target "failed" "msiexec rc=$($p.ExitCode)" }
                            $done = $true
                        }
                        if (-not $done) { _act $cat $it.target "failed" "no QuietUninstallString and target is not an MSI ProductCode" }
                    }
                    "service" {
                        try { Stop-Service $it.target -Force -ErrorAction Stop } catch {}
                        $o = sc.exe delete $it.target 2>&1
                        if ($LASTEXITCODE -eq 0) { _act $cat $it.target "removed" "sc delete" }
                        else { _act $cat $it.target "failed" "sc delete: $o" }
                    }
                    "driver" {
                        Remove-Item -LiteralPath $it.target -Force -ErrorAction Stop
                        _act $cat $it.target "removed" "driver binary deleted"
                    }
                    "driverstore" {
                        $o = pnputil /delete-driver $it.target /uninstall /force 2>&1
                        if ($LASTEXITCODE -eq 0) { _act $cat $it.target "removed" "pnputil /delete-driver /uninstall" }
                        else { _act $cat $it.target "failed" "pnputil: $o" }
                    }
                    "registry" {
                        Remove-Item -LiteralPath $it.target -Recurse -Force -ErrorAction Stop
                        _act $cat $it.target "removed" "registry key deleted"
                    }
                    "ghost" {
                        $o = pnputil /remove-device "$($it.target)" 2>&1
                        if ($LASTEXITCODE -eq 0) { _act $cat $it.target "removed" "pnputil /remove-device" }
                        else { _act $cat $it.target "failed" "pnputil /remove-device (needs Win10 1903+/devcon): $o" }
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
# 7. JSON writer. Windows PowerShell 5.1 Set-Content -Encoding UTF8
#    emits a UTF-8 BOM, which standard JSON parsers (incl. the host
#    gate's python json.load) reject. Write UTF-8 WITHOUT BOM.
# ---------------------------------------------------------------
function Write-VmcJsonFile {
    param(
        [Parameter(Mandatory)] $Object,
        [Parameter(Mandatory)] [string]$Path,
        [int]$Depth = 12
    )
    $json = $Object | ConvertTo-Json -Depth $Depth
    $enc = New-Object System.Text.UTF8Encoding($false)   # $false => no BOM
    [System.IO.File]::WriteAllText($Path, $json, $enc)
}
