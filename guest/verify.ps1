# ═══════════════════════════════════════════════════════════════
#  StealthVM 게스트 검증 스크립트
#  Windows 게스트 내에서 실행 — VM 탐지 벡터 점검
#  관리자 권한으로 실행: powershell -NoProfile -ExecutionPolicy RemoteSigned -File verify.ps1
# ═══════════════════════════════════════════════════════════════

# AR-67: Runtime = Windows PowerShell 5.1+ (Desktop). File encoding = UTF-8 WITH
# BOM, required so the Windows PowerShell loader reads the non-ASCII (Korean /
# box-drawing) text in this file correctly on every system locale.

param(
    # -ResidueStrict runs a focused pass/fail scan over the SAME residue set the
    # cleanup/finalize pipeline removes (lib\GuestResidue.ps1), and exits
    # non-zero if any non-allowlisted residue remains. This is the machine
    # gate used by the finalize orchestrator. Without it, the script keeps its
    # original broad "looks-like-bare-metal" interactive scan unchanged.
    [switch]$ResidueStrict,
    # Optional documented residue allowlist (one entry/line, '#' comments).
    [string]$AllowlistPath = "",
    # Optional: also emit the strict result as a JSON report to this path.
    [string]$JsonOut = ""
)

$ErrorActionPreference = "SilentlyContinue"

# ── Strict residue mode (item 3): same residue set as cleanup ──────────────
# Returns 0 = clean, 1 = residue remains, 2 = could not run, an observation was
# incomplete, or the requested JSON report could not be saved. An explicit,
# documented allowlist (-AllowlistPath) is the ONLY way residue is excused;
# using it is recorded (mode.allowlist_used) in the JSON report when -JsonOut.
if ($ResidueStrict) {
    $ErrorActionPreference = "Stop"
    trap { Write-Host "[ERROR] $($_.Exception.Message)" -ForegroundColor Red; exit 2 }
    $here = Split-Path -Parent $MyInvocation.MyCommand.Path
    $model = Join-Path $here "lib\GuestResidue.ps1"
    if (-not (Test-Path $model)) { Write-Host "[ERROR] shared model not found: $model" -ForegroundColor Red; exit 2 }
    . $model

    $allow = @()
    try { $allow = @(Read-VmcAllowlist -Path $AllowlistPath) } catch { Write-Host "[ERROR] $($_.Exception.Message)" -ForegroundColor Red; exit 2 }

    Write-Host ""
    Write-Host "================================================" -ForegroundColor Cyan
    Write-Host "  StealthVM STRICT residue verification" -ForegroundColor Cyan
    Write-Host "================================================" -ForegroundColor Cyan
    if ($allow.Count -gt 0) { Write-Host ("  Allowlist: {0} entry(ies)" -f $allow.Count) -ForegroundColor DarkCyan }

    $inv = Get-VmcResidueInventory -Allowlist $allow
    $residue = @($inv.items | Where-Object { $_.present -and $_.removable })
    $protected = @($inv.items | Where-Object { $_.present -and $_.protected })

    Write-Host ("  protected (kept): {0}" -f $protected.Count) -ForegroundColor DarkYellow
    foreach ($p in $protected) { Write-Host ("    [KEPT] {0}: {1} — {2}" -f $p.category, $p.target, $p.reason) -ForegroundColor DarkYellow }

    foreach ($o in $inv.incomplete) { Write-Host ("    [UNKNOWN] {0}: {1}" -f $o.category, $o.detail) -ForegroundColor Magenta }

    if ($residue.Count -eq 0 -and $inv.incomplete.Count -eq 0) {
        Write-Host "  [PASS] no residue remains" -ForegroundColor Green
    } elseif ($residue.Count -eq 0) {
        Write-Host ("  [INCOMPLETE] no residue seen, but {0} observation(s) failed" -f $inv.incomplete.Count) -ForegroundColor Red
    } else {
        Write-Host ("  [FAIL] {0} residue item(s) remain:" -f $residue.Count) -ForegroundColor Red
        foreach ($r in $residue) { Write-Host ("    [RESIDUE] {0}: {1} ({2})" -f $r.category, $r.target, $r.evidence) -ForegroundColor Red }
    }

    if ($JsonOut) {
        try {
            $rep = New-VmcFinalizeReport -HostInfo (Get-VmcHostInfo) `
                -Identity @{ vm_name=$env:COMPUTERNAME; vm_uuid=""; image_id=""; identity_source="verify-strict" } `
                -Items $inv.items -Actions @() -Protection $inv.protection `
                -HostControlled @() -Allowlist $allow -CleanupApplied $false -StrictVerify $true `
                -Incomplete $inv.incomplete
            Write-VmcJsonFile -Object $rep -Path $JsonOut -Depth 12
            Write-Host ("  JSON: {0}" -f $JsonOut) -ForegroundColor DarkCyan
        } catch { Write-Host "[ERROR] JSON report was not saved: $($_.Exception.Message)" -ForegroundColor Red; exit 2 }
    }

    Write-Host "================================================" -ForegroundColor Cyan
    if ($inv.incomplete.Count -gt 0) { exit 2 }
    if ($residue.Count -eq 0) { exit 0 } else { exit 1 }
}
# ── end strict mode; the original broad interactive scan follows ───────────

function Write-Check {
    param([string]$Name, [string]$Value, [bool]$IsClean)
    $status = if ($IsClean) { "[OK]  " } else { "[FAIL]" }
    $color = if ($IsClean) { "Green" } else { "Red" }
    Write-Host "$status " -ForegroundColor $color -NoNewline
    Write-Host "$Name = " -NoNewline
    Write-Host "$Value" -ForegroundColor Yellow
}

# AR-57: a check whose source data could not be collected is recorded as an
# explicit UNKNOWN (distinct from pass/fail) so missing data never counts as a
# silent pass and can be propagated to the exit code.
function Register-Unknown {
    param([string]$Name, [string]$Detail = "collection failed / no data")
    $script:unknownChecks++
    Write-Host "[UNK] " -ForegroundColor Magenta -NoNewline
    Write-Host "$Name = " -NoNewline
    Write-Host "$Detail" -ForegroundColor DarkYellow
}

# L-dedup: reuse the SAME residue inventory the cleanup / strict-verify pipeline
# uses (lib\GuestResidue.ps1) for the broad scan's registry-key and driver/
# service lists, instead of a second hardcoded copy that silently drifts from the
# shared model. Fall back to the built-in lists if the model is unavailable (e.g.
# verify.ps1 copied out of the guest/ tree) so the broad scan still runs.
$sharedRegChecks = $null
$sharedDrivers   = $null
try {
    $mdl = Join-Path (Split-Path -Parent $MyInvocation.MyCommand.Path) "lib\GuestResidue.ps1"
    if (Test-Path $mdl) {
        . $mdl
        if ($script:VmcRegistryKeys) {
            $sharedRegChecks = @($script:VmcRegistryKeys | ForEach-Object {
                $lbl = if ($_.note) { $_.note } else { $_.path }
                ,@($_.path, $lbl)
            })
        }
        $drvNames = @()
        if ($script:VmcServices)    { $drvNames += ($script:VmcServices    | ForEach-Object { $_.name }) }
        if ($script:VmcDriverFiles) { $drvNames += ($script:VmcDriverFiles | ForEach-Object { $_.svc  }) }
        if ($drvNames.Count -gt 0)  { $sharedDrivers = @($drvNames | Where-Object { $_ } | Sort-Object -Unique) }
    }
} catch { $sharedRegChecks = $null; $sharedDrivers = $null }

Write-Host ""
Write-Host "════════════════════════════════════════════════" -ForegroundColor Cyan
Write-Host "  StealthVM Anti-Detection Verification" -ForegroundColor Cyan
Write-Host "════════════════════════════════════════════════" -ForegroundColor Cyan
Write-Host ""

$totalChecks = 0
$passedChecks = 0
$unknownChecks = 0   # AR-57: count of checks that could not be evaluated

# ── 1. SMBIOS / WMI ────────────────────────────────────────
Write-Host "[ SMBIOS / WMI ]" -ForegroundColor Cyan

$cs = Get-WmiObject Win32_ComputerSystem
$bios = Get-WmiObject Win32_BIOS
$board = Get-WmiObject Win32_BaseBoard
$chassis = Get-WmiObject Win32_SystemEnclosure

# AR-57: these SMBIOS classes are required inputs. If a class cannot be read it
# is recorded as UNKNOWN (never silently treated as a clean/passing result), and
# the checks that depend on it are skipped rather than evaluated against null.
if ($null -eq $cs)      { Register-Unknown "Win32_ComputerSystem" }
if ($null -eq $bios)    { Register-Unknown "Win32_BIOS" }
if ($null -eq $board)   { Register-Unknown "Win32_BaseBoard" }
if ($null -eq $chassis) { Register-Unknown "Win32_SystemEnclosure" }

# R4-D1: 확장된 VM/placeholder 블랙리스트 (OVMF/SeaBIOS 기본값 포함)
$vmStrings = @("QEMU", "Virtual", "VMware", "VirtualBox", "Bochs", "Hyper-V",
               "KVM", "Xen", "Parallels", "VBOX", "innotek", "Standard PC",
               "Default string", "To be filled by O.E.M.", "System manufacturer",
               "System Product Name", "None", "OVMF", "SeaBIOS")

# AR-57: only evaluate the identity strings when every source class is present;
# otherwise a null source would yield a false "clean" pass. Missing sources are
# already recorded as UNKNOWN above.
if ($cs -and $bios -and $board) {
    $smbiosClean = $true
    foreach ($s in $vmStrings) {
        if ($cs.Model -match $s -or $cs.Manufacturer -match $s -or
            $bios.Manufacturer -match $s -or $bios.SMBIOSBIOSVersion -match $s -or
            $board.Product -match $s -or $board.Manufacturer -match $s) {
            $smbiosClean = $false
            break
        }
    }

    $totalChecks++; if ($smbiosClean) { $passedChecks++ }
    Write-Check "System Model" $cs.Model $smbiosClean
    Write-Check "System Manufacturer" $cs.Manufacturer $smbiosClean
}
# AR-57: skip when $bios is null (already recorded UNKNOWN); a null Manufacturer
# would otherwise pass the -notmatch test and count as a false clean result.
if ($bios) {
    Write-Check "BIOS Vendor" $bios.Manufacturer ($bios.Manufacturer -notmatch "EFI Development|OVMF|SeaBIOS|BOCHS|QEMU")
    $totalChecks++; if ($bios.Manufacturer -notmatch "EFI Development|OVMF|SeaBIOS|BOCHS|QEMU") { $passedChecks++ }
    Write-Check "BIOS Version" $bios.SMBIOSBIOSVersion $true
}
Write-Check "Board Product" $board.Product ($board.Product -ne "" -and $board.Product -ne $null)
Write-Check "Board Manufacturer" $board.Manufacturer ($board.Manufacturer -ne "" -and $board.Manufacturer -ne $null)
$totalChecks += 2
if ($board.Product -ne "" -and $board.Product -ne $null) { $passedChecks++ }
if ($board.Manufacturer -ne "" -and $board.Manufacturer -ne $null) { $passedChecks++ }

# R4-D1: 추가 WMI 클래스 교차검증 — Types 7/8/9/22
$chassisTypes = @($chassis.ChassisTypes)
$chassisOk = ($chassisTypes -contains 9) -or ($chassisTypes -contains 10) -or ($chassisTypes -contains 14)
Write-Check "ChassisType" ("[{0}]" -f ($chassisTypes -join ",")) $chassisOk
$totalChecks++; if ($chassisOk) { $passedChecks++ }

$sku = $cs.SystemSKUNumber
$skuOk = ($sku -ne "" -and $sku -ne $null -and $sku -notmatch "Default string")
Write-Check "SystemSKUNumber" "$sku" $skuOk
$totalChecks++; if ($skuOk) { $passedChecks++ }

$proc = Get-WmiObject Win32_Processor | Select-Object -First 1
# AR-57: a missing processor object would make ($null -ne 2000) a false pass.
if ($proc) {
    $procSpeedOk = ($proc.CurrentClockSpeed -ne 2000)
    Write-Check "Processor CurrentClockSpeed" ("{0} MHz" -f $proc.CurrentClockSpeed) $procSpeedOk
    $totalChecks++; if ($procSpeedOk) { $passedChecks++ }
} else {
    Register-Unknown "Win32_Processor"
}

$portCount = @(Get-WmiObject Win32_PortConnector -ErrorAction SilentlyContinue).Count
$slotCount = @(Get-WmiObject Win32_SystemSlot -ErrorAction SilentlyContinue).Count
$cacheCount = @(Get-WmiObject Win32_CacheMemory -ErrorAction SilentlyContinue).Count
Write-Check "Port Connectors" "$portCount" ($portCount -gt 0)
Write-Check "System Slots"    "$slotCount" ($slotCount -gt 0)
Write-Check "Cache Memory"    "$cacheCount" ($cacheCount -ge 3)
$totalChecks += 3
if ($portCount -gt 0) { $passedChecks++ }
if ($slotCount -gt 0) { $passedChecks++ }
if ($cacheCount -ge 3) { $passedChecks++ }

# DIMM SN 이 '00000000' 아닌지
$dimms = Get-WmiObject Win32_PhysicalMemory -ErrorAction SilentlyContinue
# AR-57: an empty/failed memory query must not pass by default ($dimmSnOk stays
# true when the loop body never runs); record it as UNKNOWN instead.
if (@($dimms).Count -gt 0) {
    $dimmSnOk = $true
    foreach ($dimm in $dimms) {
        if ($dimm.SerialNumber -eq "00000000" -or $dimm.SerialNumber -eq $null -or $dimm.SerialNumber -eq "") {
            $dimmSnOk = $false; break
        }
    }
    Write-Check "DIMM Serials" ("{0} DIMMs" -f @($dimms).Count) $dimmSnOk
    $totalChecks++; if ($dimmSnOk) { $passedChecks++ }
} else {
    Register-Unknown "Win32_PhysicalMemory" "no DIMMs returned"
}

# ── 2. ACPI 테이블 ─────────────────────────────────────────
Write-Host ""
Write-Host "[ ACPI Tables ]" -ForegroundColor Cyan

$acpiKeys = @(
    "HKLM:\HARDWARE\ACPI\DSDT",
    "HKLM:\HARDWARE\ACPI\FADT",
    "HKLM:\HARDWARE\ACPI\RSDT"
)

foreach ($key in $acpiKeys) {
    $subkeys = Get-ChildItem $key -ErrorAction SilentlyContinue | Select-Object -ExpandProperty PSChildName
    foreach ($sub in $subkeys) {
        $isClean = ($sub -notmatch "BOCHS|BXPC|QEMU|VBOX|VRTUAL")
        $totalChecks++; if ($isClean) { $passedChecks++ }
        Write-Check "$(Split-Path $key -Leaf)/$sub" $sub $isClean
    }
}

# ── 3. PCI 디바이스 ────────────────────────────────────────
Write-Host ""
Write-Host "[ PCI Devices ]" -ForegroundColor Cyan

$pciDevices = Get-WmiObject Win32_PnPEntity | Where-Object {
    $_.DeviceID -match "PCI\\VEN_"
}

$vmVendors = @("VEN_1AF4", "VEN_1B36", "VEN_80EE", "VEN_15AD")  # VirtIO, QEMU, VBox, VMware
$vmPciFound = @()

foreach ($dev in $pciDevices) {
    foreach ($v in $vmVendors) {
        if ($dev.DeviceID -match $v) {
            $vmPciFound += "$($dev.Name) [$($dev.DeviceID)]"
        }
    }
}

$pciClean = ($vmPciFound.Count -eq 0)
$totalChecks++; if ($pciClean) { $passedChecks++ }
if ($pciClean) {
    Write-Check "VM PCI Devices" "None found" $true
} else {
    foreach ($d in $vmPciFound) {
        Write-Check "VM PCI Device" $d $false
    }
}

# ── 4. 디스크 ──────────────────────────────────────────────
Write-Host ""
Write-Host "[ Storage ]" -ForegroundColor Cyan

$disks = Get-WmiObject Win32_DiskDrive
# AR-57: a system with no disk drives means the query failed; record UNKNOWN
# rather than silently evaluating zero checks.
if (@($disks).Count -gt 0) {
    foreach ($disk in $disks) {
        $diskClean = ($disk.Model -notmatch "QEMU|VBOX|Virtual|VMware|VirtIO")
        $totalChecks++; if ($diskClean) { $passedChecks++ }
        Write-Check "Disk Model" $disk.Model $diskClean
        Write-Check "Disk Serial" $disk.SerialNumber $true
    }
} else {
    Register-Unknown "Win32_DiskDrive" "no disks returned"
}

# ── 5. 네트워크 ────────────────────────────────────────────
Write-Host ""
Write-Host "[ Network ]" -ForegroundColor Cyan

$nics = Get-WmiObject Win32_NetworkAdapter | Where-Object { $_.MACAddress -ne $null -and $_.PhysicalAdapter -eq $true }
$vmMacPrefixes = @("52:54:00", "00:16:3E", "08:00:27", "00:0C:29", "00:50:56", "00:1C:14")

foreach ($nic in $nics) {
    $mac = $nic.MACAddress
    $nicClean = $true
    foreach ($prefix in $vmMacPrefixes) {
        if ($mac -like "$prefix*") { $nicClean = $false; break }
    }
    $nameClean = ($nic.Name -notmatch "VirtIO|VMware|VirtualBox|Hyper-V|Virtual")
    $totalChecks += 2
    if ($nicClean) { $passedChecks++ }
    if ($nameClean) { $passedChecks++ }
    Write-Check "NIC Name" $nic.Name $nameClean
    Write-Check "MAC Address" $mac $nicClean
}

# ── 6. 레지스트리 아티팩트 ─────────────────────────────────
Write-Host ""
Write-Host "[ Registry Artifacts ]" -ForegroundColor Cyan

# L-dedup: shared model's registry keys when available; else the built-in list.
$regChecks = if ($sharedRegChecks) { $sharedRegChecks } else { @(
    @("HKLM:\SOFTWARE\Oracle\VirtualBox Guest Additions", "VBox GA"),
    @("HKLM:\SOFTWARE\VMware, Inc.\VMware Tools", "VMware Tools"),
    @("HKLM:\SYSTEM\CurrentControlSet\Services\VBoxGuest", "VBox Guest Service"),
    @("HKLM:\SYSTEM\CurrentControlSet\Services\VBoxMouse", "VBox Mouse"),
    @("HKLM:\SYSTEM\CurrentControlSet\Services\VBoxSF", "VBox Shared Folders"),
    @("HKLM:\SYSTEM\CurrentControlSet\Services\VBoxVideo", "VBox Video"),
    @("HKLM:\SYSTEM\CurrentControlSet\Services\vmci", "VMware VMCI"),
    @("HKLM:\SYSTEM\CurrentControlSet\Services\vmhgfs", "VMware HGFS"),
    @("HKLM:\SYSTEM\CurrentControlSet\Enum\PCI\VEN_1AF4*", "VirtIO PCI"),
    @("HKLM:\SYSTEM\CurrentControlSet\Enum\ACPI\QEMU*", "QEMU ACPI")
) }

foreach ($check in $regChecks) {
    $exists = Test-Path $check[0]
    $isClean = -not $exists
    $totalChecks++; if ($isClean) { $passedChecks++ }
    Write-Check $check[1] $(if ($exists) { "FOUND" } else { "Clean" }) $isClean
}

# ── 7. 드라이버 ────────────────────────────────────────────
Write-Host ""
Write-Host "[ Drivers ]" -ForegroundColor Cyan

# L-dedup: shared model's service/driver names when available; else built-in.
$vmDrivers = if ($sharedDrivers) { $sharedDrivers } else {
    @("viostor", "vioscsi", "vioser", "balloon", "netkvm", "pvpanic",
      "VBoxGuest", "VBoxMouse", "VBoxSF", "vmci", "vmhgfs", "vm3dmp")
}

foreach ($drv in $vmDrivers) {
    $loaded = Get-Service $drv -ErrorAction SilentlyContinue
    $isClean = ($loaded -eq $null -or $loaded.Status -ne "Running")
    $totalChecks++; if ($isClean) { $passedChecks++ }
    Write-Check "Driver: $drv" $(if ($loaded) { $loaded.Status } else { "Not loaded" }) $isClean
}

# ── 8. TPM ─────────────────────────────────────────────────
Write-Host ""
Write-Host "[ TPM ]" -ForegroundColor Cyan

try {
    $tpm = Get-Tpm
    $tpmPresent = $tpm.TpmPresent
    $tpmReady = $tpm.TpmReady
    Write-Check "TPM Present" $tpmPresent $tpmPresent
    Write-Check "TPM Ready" $tpmReady $tpmReady
    $totalChecks += 2
    if ($tpmPresent) { $passedChecks++ }
    if ($tpmReady) { $passedChecks++ }

    # TPM 제조사 확인 (PowerShell 에서 직접 확인)
    $tpmWmi = Get-WmiObject -Namespace "root\cimv2\Security\MicrosoftTpm" -Class Win32_Tpm
    if ($tpmWmi) {
        $mfrId = $tpmWmi.ManufacturerIdTxt
        $mfrClean = ($mfrId -ne "SW  " -and $mfrId -ne "IBM " -and $mfrId -ne $null)
        $totalChecks++; if ($mfrClean) { $passedChecks++ }
        Write-Check "TPM Manufacturer" $mfrId $mfrClean
        Write-Check "TPM Version" $tpmWmi.SpecVersion $true
    }
} catch {
    Write-Check "TPM" "Not accessible" $false
    $totalChecks++
}

# ── 9. Secure Boot ─────────────────────────────────────────
Write-Host ""
Write-Host "[ Secure Boot ]" -ForegroundColor Cyan

try {
    $sb = Confirm-SecureBootUEFI
    $totalChecks++; if ($sb) { $passedChecks++ }
    Write-Check "Secure Boot" $(if ($sb) { "Enabled" } else { "Disabled" }) $sb
} catch {
    Write-Check "Secure Boot" "Cannot determine" $false
    $totalChecks++
}

# ── 10. 타이밍 테스트 (R4-D4: RDTSC/QPC 기반 지터 분석) ────
Write-Host ""
Write-Host "[ Timing ]" -ForegroundColor Cyan
Write-Host "  (Add-Type inline C# + QPC 기반 — 10000 샘플 지터 분석)" -ForegroundColor DarkGray

$src = @'
using System;
using System.Runtime.InteropServices;
using System.Runtime.CompilerServices;

public static class TscProbe {
    [DllImport("kernel32.dll")] public static extern bool QueryPerformanceCounter(out long x);
    [DllImport("kernel32.dll")] public static extern bool QueryPerformanceFrequency(out long x);

    public static long Qpc() { long v; QueryPerformanceCounter(out v); return v; }
    public static long QpcFreq() { long v; QueryPerformanceFrequency(out v); return v; }

    public static long[] SampleTight(int n) {
        long[] s = new long[n];
        long a, b;
        for (int i = 0; i < n; i++) {
            QueryPerformanceCounter(out a);
            QueryPerformanceCounter(out b);
            s[i] = b - a;
        }
        return s;
    }

    public static long[] SampleFence(int n) {
        long[] s = new long[n];
        long a, b;
        for (int i = 0; i < n; i++) {
            QueryPerformanceCounter(out a);
            System.Threading.Thread.MemoryBarrier();
            QueryPerformanceCounter(out b);
            s[i] = b - a;
        }
        return s;
    }
}
'@

# AR-57: record a probe-compile failure as UNKNOWN and keep running, instead of
# 'return', which aborted the script before the result summary was printed.
$rdtscCompiled = $true
try {
    Add-Type -TypeDefinition $src -ErrorAction Stop
} catch {
    Register-Unknown "RDTSC probe compile" "$_"
    $rdtscCompiled = $false
}

# AR-57: guard the probe-dependent timing block (body left un-indented to keep
# the diff minimal); it is closed with a matching brace before section 10b.
if ($rdtscCompiled) {

$freq = [TscProbe]::QpcFreq()
Write-Host ("  QPC frequency: {0:N0} Hz" -f $freq) -ForegroundColor DarkGray

[void][TscProbe]::SampleTight(1000)

$tight = [TscProbe]::SampleTight(10000)
$fence = [TscProbe]::SampleFence(10000)

function Pctl($arr, $p) {
    $sorted = $arr | Sort-Object
    $idx = [Math]::Min($sorted.Count - 1, [int][Math]::Floor($sorted.Count * $p / 100))
    return $sorted[$idx]
}

$tightP50 = Pctl $tight 50
$tightP99 = Pctl $tight 99
$fenceP50 = Pctl $fence 50
$fenceP99 = Pctl $fence 99
$fenceMax = ($fence | Measure-Object -Maximum).Maximum

$toNs = 1e9 / [double]$freq
$tP50_ns = $tightP50 * $toNs
$fP50_ns = $fenceP50 * $toNs
$fP99_ns = $fenceP99 * $toNs

# 베어메탈 참고: tight P50 < 50 ns / fence P50 < 100 ns / fence P99 < 500 ns
# KVM 기본 (cpu-pm=off): fence P50 ~1000 ns, P99 ~3000 ns
# KVM + cpu-pm=on: fence P50 ~100-300 ns, P99 ~500-1500 ns
$tightOk = ($tP50_ns -lt 150)
$fenceOk = ($fP50_ns -lt 400 -and $fP99_ns -lt 2000)

Write-Check ("RDTSC tight P50") ("{0:F1} ns" -f $tP50_ns) $tightOk
Write-Check ("RDTSC fence P50") ("{0:F1} ns" -f $fP50_ns) $fenceOk
Write-Check ("RDTSC fence P99") ("{0:F1} ns" -f $fP99_ns) ($fP99_ns -lt 2000)
Write-Check ("RDTSC fence max") ("{0:F0} ticks" -f $fenceMax) $true
$totalChecks += 3
if ($tightOk) { $passedChecks++ }
if ($fenceOk) { $passedChecks++ }
if ($fP99_ns -lt 2000) { $passedChecks++ }

if (-not $fenceOk) {
    Write-Host ("  ! RDTSC fence 지터가 가상화 특유의 ~1000ns 이상 — -overcommit cpu-pm=on 확인") -ForegroundColor Yellow
}

# ── 10b. KVM/HV 광고 간접 확인 ─────────────────────────────
}   # AR-57: end probe-dependent timing block; checks below run regardless

$hvCounters = Get-WmiObject -Class Win32_PerfRawData_Counters_HyperVHypervisorPartition -ErrorAction SilentlyContinue
if ($hvCounters) {
    Write-Check "HV Enlightenment counters" "present (expected on Win11+HV)" $true
    $totalChecks++; $passedChecks++
} else {
    Write-Check "HV Enlightenment counters" "absent" $true
    $totalChecks++; $passedChecks++
}

# ── 결과 요약 ──────────────────────────────────────────────
Write-Host ""
Write-Host "════════════════════════════════════════════════" -ForegroundColor Cyan
# AR-57: never divide by zero. If nothing could be evaluated the run is a
# failure, not a silent 0%/100% result.
if ($totalChecks -gt 0) {
    $pct = [Math]::Round(($passedChecks / $totalChecks) * 100)
} else {
    $pct = 0
}
$color = if ($pct -ge 90) { "Green" } elseif ($pct -ge 70) { "Yellow" } else { "Red" }
Write-Host "  Result: $passedChecks / $totalChecks checks passed ($pct%)" -ForegroundColor $color
if ($unknownChecks -gt 0) {
    # AR-57: UNKNOWN is reported separately from the pass/fail tally.
    Write-Host "  UNKNOWN: $unknownChecks check(s) could not be evaluated (missing/failed data)" -ForegroundColor Magenta
}
Write-Host "════════════════════════════════════════════════" -ForegroundColor Cyan
Write-Host ""

if ($pct -lt 70) {
    Write-Host "  ⚠ 다수의 VM 아티팩트가 발견됨 — cleanup.ps1 실행 및 설정 재검토 필요" -ForegroundColor Red
} elseif ($pct -lt 90) {
    Write-Host "  ⚠ 일부 VM 아티팩트 존재 — FAIL 항목 확인 후 대응" -ForegroundColor Yellow
} else {
    Write-Host "  VM 탐지 벡터 대부분 차단됨" -ForegroundColor Green
}

# AR-57: propagate collection failure / detected artifacts to the process exit
# code so automated callers never read a silent success. The summary above is
# always printed before this point.
#   exit 2 = required data missing or collection failed (UNKNOWN / no checks)
#   exit 1 = one or more evaluated checks failed (VM artifacts detected)
#   exit 0 = all evaluated checks clean
if ($unknownChecks -gt 0 -or $totalChecks -eq 0) {
    exit 2
} elseif ($passedChecks -lt $totalChecks) {
    exit 1
} else {
    exit 0
}
