# ═══════════════════════════════════════════════════════════════
#  StealthVM 게스트 클린업 스크립트
#  Windows 게스트 내에서 실행 — VM 아티팩트 제거
#  관리자 권한 필수: powershell -ExecutionPolicy Bypass -File cleanup.ps1
# ═══════════════════════════════════════════════════════════════

#Requires -RunAsAdministrator
#
# AR-67: Runtime = Windows PowerShell 5.1+ (Desktop). File encoding = UTF-8 WITH
# BOM, required so the Windows PowerShell loader reads the non-ASCII (Korean /
# box-drawing) text in this file correctly on every system locale.

param(
    # AR-08 / AR-09: destructive cleanup is OPT-IN. The DEFAULT run performs a
    # read-only inventory / diagnosis and changes NOTHING on the guest. Pass
    # -Apply to actually remove artifacts. Even with -Apply, boot-critical or
    # undeterminable storage items are preserved on every code path.
    [switch]$Apply
)

$ErrorActionPreference = "SilentlyContinue"

Write-Host ""
Write-Host "════════════════════════════════════════════════" -ForegroundColor Cyan
Write-Host "  StealthVM Guest Cleanup" -ForegroundColor Cyan
Write-Host "════════════════════════════════════════════════" -ForegroundColor Cyan

# AR-08 / AR-09: announce the active mode so an operator can see at a glance that
# the default run makes no changes.
if ($Apply) {
    Write-Host "  MODE: APPLY (destructive) - opt-in enabled" -ForegroundColor Red
} else {
    Write-Host "  MODE: INVENTORY (read-only) - pass -Apply to remove artifacts" -ForegroundColor Green
}
Write-Host ""

function Remove-IfExists {
    param([string]$Path, [string]$Description)
    if (-not (Test-Path $Path)) { return }
    # AR-08: default path is read-only; only -Apply actually deletes.
    if (-not $Apply) {
        Write-Host "[WOULD REMOVE] $Description" -ForegroundColor DarkCyan
        return
    }
    try {
        Remove-Item -Path $Path -Recurse -Force -ErrorAction Stop
        Write-Host "[REMOVED] $Description" -ForegroundColor Yellow
    } catch {
        # AR-09: report failures explicitly instead of swallowing them.
        Write-Host "[FAILED]  $Description : $($_.Exception.Message)" -ForegroundColor Red
    }
}

# ── SV-001 guard: never remove a boot-critical storage driver ───────────────
# viostor (virtio-blk) and vioscsi (virtio-scsi) are the VirtIO *storage*
# controllers. On a guest that boots from a virtio disk these are boot-start
# drivers; deleting the .sys file or its service bricks the guest with
# INACCESSIBLE_BOOT_DEVICE on the next reboot (unrecoverable without rescue
# media). Only skip removal when the driver is actually boot-critical on THIS
# machine: a service whose Start type is Boot (0) or System (1) is loaded by
# the boot loader / early kernel. Drivers that are merely installed-but-unused
# (Start = Automatic/Manual/Disabled, e.g. a SATA/NVMe-booted guest carrying a
# leftover virtio INF) are still removed, so the cleanup's intent is preserved
# everywhere it is safe.
$bootCriticalStorage = @("viostor", "vioscsi")

function Test-BootCriticalService {
    param([string]$Name)
    try {
        $start = (Get-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Services\$Name" -Name Start -ErrorAction Stop).Start
        return ($start -eq 0 -or $start -eq 1)
    } catch {
        # No such service (or no Start value) -> not boot-critical.
        return $false
    }
}

# ── 1. VirtIO 드라이버 잔여물 ──────────────────────────────
Write-Host "[ VirtIO / QEMU Artifacts ]" -ForegroundColor Cyan

$virtioServices = @("viostor", "vioscsi", "vioser", "BalloonService", "netkvm", "pvpanic-pci")
foreach ($svc in $virtioServices) {
    if (($bootCriticalStorage -contains $svc) -and (Test-BootCriticalService $svc)) {
        Write-Host "[KEPT] Boot-critical storage service: $svc (removal would make the guest unbootable)" -ForegroundColor DarkYellow
        continue
    }
    $service = Get-Service $svc -ErrorAction SilentlyContinue
    if ($service) {
        # AR-08: removal is opt-in; default run only reports the candidate.
        if (-not $Apply) {
            Write-Host "[WOULD REMOVE] Service: $svc" -ForegroundColor DarkCyan
            continue
        }
        try {
            Stop-Service $svc -Force -ErrorAction Stop
        } catch {
            Write-Host "[FAILED]  Stop service: $svc : $($_.Exception.Message)" -ForegroundColor Red  # AR-09
        }
        $scOut = sc.exe delete $svc 2>&1
        if ($LASTEXITCODE -eq 0) {
            Write-Host "[REMOVED] Service: $svc" -ForegroundColor Yellow
        } else {
            Write-Host "[FAILED]  Delete service: $svc : $scOut" -ForegroundColor Red  # AR-09
        }
    }
}

# VirtIO 드라이버 파일
$virtioDriverPaths = @(
    "$env:SystemRoot\System32\drivers\viostor.sys",
    "$env:SystemRoot\System32\drivers\vioscsi.sys",
    "$env:SystemRoot\System32\drivers\netkvm.sys",
    "$env:SystemRoot\System32\drivers\balloon.sys",
    "$env:SystemRoot\System32\drivers\pvpanic.sys",
    "$env:SystemRoot\System32\drivers\vioinput.sys",
    "$env:SystemRoot\System32\drivers\viorng.sys"
)
foreach ($path in $virtioDriverPaths) {
    $leaf = Split-Path $path -Leaf
    $svcName = [System.IO.Path]::GetFileNameWithoutExtension($leaf)   # viostor.sys -> viostor
    if (($bootCriticalStorage -contains $svcName) -and (Test-BootCriticalService $svcName)) {
        Write-Host "[KEPT] Boot-critical storage driver: $leaf (removal would make the guest unbootable)" -ForegroundColor DarkYellow
        continue
    }
    Remove-IfExists $path "VirtIO driver: $leaf"
}

# ── 2. 레지스트리 클린업 ───────────────────────────────────
Write-Host ""
Write-Host "[ Registry Cleanup ]" -ForegroundColor Cyan

$regPaths = @(
    # VirtIO PCI 디바이스 열거
    "HKLM:\SYSTEM\CurrentControlSet\Enum\PCI\VEN_1AF4*",
    # QEMU PCI 디바이스
    "HKLM:\SYSTEM\CurrentControlSet\Enum\PCI\VEN_1B36*",
    # QEMU ACPI
    "HKLM:\SYSTEM\CurrentControlSet\Enum\ACPI\QEMU*",
    # VirtualBox
    "HKLM:\SOFTWARE\Oracle\VirtualBox*",
    "HKLM:\SYSTEM\CurrentControlSet\Services\VBox*",
    # VMware
    "HKLM:\SOFTWARE\VMware, Inc.\VMware Tools",
    "HKLM:\SYSTEM\CurrentControlSet\Services\vmci",
    "HKLM:\SYSTEM\CurrentControlSet\Services\vmhgfs",
    "HKLM:\SYSTEM\CurrentControlSet\Services\VMTools",
    # SPICE
    "HKLM:\SYSTEM\CurrentControlSet\Services\spice-agent",
    "HKLM:\SYSTEM\CurrentControlSet\Enum\PCI\VEN_1B36&DEV_0100*"
)

# AR-08: extend boot-critical protection to registry deletion. The VirtIO PCI
# enumeration key (VEN_1AF4*) contains the subkey for the boot storage
# controller; when viostor/vioscsi are boot-critical we cannot safely tell which
# subkey is the boot device, so the whole VEN_1AF4 enum is preserved. Deletion
# is also opt-in (-Apply); the default path only inventories.
$virtioStorageLocked = (Test-BootCriticalService "viostor") -or (Test-BootCriticalService "vioscsi")

foreach ($path in $regPaths) {
    $items = Get-Item $path -ErrorAction SilentlyContinue
    if (-not $items) { continue }
    foreach ($item in $items) {
        # AR-08: never delete a registry item we cannot prove is safe to remove.
        if ($virtioStorageLocked -and ($item.PSPath -match "VEN_1AF4")) {
            Write-Host "[KEPT] Registry (boot-critical VirtIO storage enum): $($item.PSPath)" -ForegroundColor DarkYellow
            continue
        }
        if (-not $Apply) {
            Write-Host "[WOULD REMOVE] Registry: $($item.PSPath)" -ForegroundColor DarkCyan
            continue
        }
        try {
            Remove-Item -Path $item.PSPath -Recurse -Force -ErrorAction Stop
            Write-Host "[REMOVED] Registry: $($item.PSPath)" -ForegroundColor Yellow
        } catch {
            # AR-09: surface failures rather than swallowing them.
            Write-Host "[FAILED]  Registry: $($item.PSPath) : $($_.Exception.Message)" -ForegroundColor Red
        }
    }
}

# ── 3. QEMU Guest Agent 제거 ──────────────────────────────
Write-Host ""
Write-Host "[ Guest Agents ]" -ForegroundColor Cyan

$agents = @("QEMU Guest Agent", "QEMU-GA", "Spice Agent", "spice-webdavd")

# AR-08 / R23: detect installed products via the READ-ONLY Uninstall registry
# hive. Enumerating Win32_Product triggers an MSI self-heal / consistency check
# on EVERY installed product (a real side effect), so it must never run on the
# default read-only path -- it is deferred to the -Apply branch below, where
# its .Uninstall() method is actually required.
$uninstallRoots = @(
    "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*",
    "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*"
)
$installedNames = @(Get-ItemProperty $uninstallRoots -ErrorAction SilentlyContinue |
    Where-Object { $_.DisplayName } |
    Select-Object -ExpandProperty DisplayName)

foreach ($agent in $agents) {
    if (-not $Apply) {
        # Read-only default run: report by name from the registry, no WMI.
        if ($installedNames -match $agent) {
            Write-Host "[WOULD REMOVE] Product: $agent" -ForegroundColor DarkCyan
        }
        continue
    }
    # -Apply only: Win32_Product yields the WMI object whose .Uninstall() we call.
    $app = Get-WmiObject Win32_Product | Where-Object { $_.Name -match $agent }
    if ($app) {
        try {
            $rc = $app.Uninstall()
            if ($rc -and $rc.ReturnValue -ne 0) {
                Write-Host "[FAILED]  $agent (MSI return $($rc.ReturnValue))" -ForegroundColor Red  # AR-09
            } else {
                Write-Host "[REMOVED] $agent" -ForegroundColor Yellow
            }
        } catch {
            Write-Host "[FAILED]  $agent : $($_.Exception.Message)" -ForegroundColor Red  # AR-09
        }
    }
}

$agentServices = @("QEMU-GA", "qemu-ga", "spice-agent", "spice-webdavd")
foreach ($svc in $agentServices) {
    $service = Get-Service $svc -ErrorAction SilentlyContinue
    if ($service) {
        # AR-08: removal is opt-in; default run only reports the candidate.
        if (-not $Apply) {
            Write-Host "[WOULD REMOVE] Agent service: $svc" -ForegroundColor DarkCyan
            continue
        }
        try {
            Stop-Service $svc -Force -ErrorAction Stop
        } catch {
            Write-Host "[FAILED]  Stop service: $svc : $($_.Exception.Message)" -ForegroundColor Red  # AR-09
        }
        $scOut = sc.exe delete $svc 2>&1
        if ($LASTEXITCODE -eq 0) {
            Write-Host "[REMOVED] Agent service: $svc" -ForegroundColor Yellow
        } else {
            Write-Host "[FAILED]  Delete service: $svc : $scOut" -ForegroundColor Red  # AR-09
        }
    }
}

# ── 4. 디바이스 관리자 유령 디바이스 제거 ──────────────────
Write-Host ""
Write-Host "[ Ghost Devices ]" -ForegroundColor Cyan

# 환경변수 설정으로 유령 디바이스 표시
$env:DEVMGR_SHOW_NONPRESENT_DEVICES = 1

# pnputil 로 VirtIO/QEMU 드라이버 패키지 제거
# AR-08: extend boot-critical protection to driver-package deletion. Context is
# widened so the surrounding INF / class lines are visible; a package that looks
# like the boot storage controller (viostor/vioscsi/SCSIAdapter) is preserved
# when that storage is boot-critical, and packages we cannot identify are never
# auto-deleted. Deletion is opt-in (-Apply); the default path only inventories.
$driverPackages = pnputil /enum-drivers 2>$null | Select-String -Pattern "VirtIO|Red Hat|QEMU|qemu" -Context 3,6
if ($driverPackages) {
    foreach ($match in $driverPackages) {
        $block = (@($match.Context.PreContext) + @($match.Line) + @($match.Context.PostContext)) -join "`n"
        $oemInf = ([regex]::Match($block, "oem\d+\.inf")).Value
        if (-not $oemInf) {
            # AR-08: cannot resolve the published INF -> status undeterminable -> preserve.
            Write-Host "[KEPT] Driver package (unresolved INF, status undeterminable)" -ForegroundColor DarkYellow
            continue
        }
        $looksStorage = ($block -match "viostor|vioscsi|SCSIAdapter|Storage")
        if ($virtioStorageLocked -and $looksStorage) {
            Write-Host "[KEPT] Driver package (boot-critical VirtIO storage): $oemInf" -ForegroundColor DarkYellow
            continue
        }
        if (-not $Apply) {
            Write-Host "[WOULD REMOVE] Driver package: $oemInf" -ForegroundColor DarkCyan
            continue
        }
        $delOut = pnputil /delete-driver $oemInf /force 2>&1
        if ($LASTEXITCODE -eq 0) {
            Write-Host "[REMOVED] Driver package: $oemInf" -ForegroundColor Yellow
        } else {
            # AR-09: report failures rather than swallowing them.
            Write-Host "[FAILED]  Driver package: $oemInf : $delOut" -ForegroundColor Red
        }
    }
}

# ── 5. 이벤트 로그 클린업 ─────────────────────────────────
Write-Host ""
Write-Host "[ Event Log Cleanup ]" -ForegroundColor Cyan

# AR-09: event-log channels carry general forensic/operational history, so they
# are NOT wiped by default. The default path reports each channel read-only; a
# channel is cleared only under -Apply, and any failure is reported (not
# swallowed with an empty catch).
$logsToInspect = @(
    "Microsoft-Windows-Hyper-V-VmSwitch-Operational",
    "Microsoft-Windows-Kernel-PnP/Configuration"
)

foreach ($logName in $logsToInspect) {
    if (-not $Apply) {
        try {
            $info = [System.Diagnostics.Eventing.Reader.EventLogSession]::GlobalSession.GetLogInformation(
                $logName, [System.Diagnostics.Eventing.Reader.PathType]::LogName)
            Write-Host ("[INVENTORY] Event log: {0} ({1} records)" -f $logName, $info.RecordCount) -ForegroundColor DarkCyan
        } catch {
            Write-Host "[UNKNOWN] Event log: $logName : $($_.Exception.Message)" -ForegroundColor DarkYellow  # AR-09: report, don't swallow
        }
        continue
    }
    try {
        [System.Diagnostics.Eventing.Reader.EventLogSession]::GlobalSession.ClearLog($logName)
        Write-Host "[CLEARED] Event log: $logName" -ForegroundColor Yellow
    } catch {
        Write-Host "[FAILED]  Event log: $logName : $($_.Exception.Message)" -ForegroundColor Red  # AR-09
    }
}

# ── 6. WMI 캐시 갱신 ──────────────────────────────────────
Write-Host ""
Write-Host "[ WMI Rebuild ]" -ForegroundColor Cyan

# AR-09: recompiling every *.mof touches general (non-VM) WMI state, so it is
# NOT done by default. The default path runs a read-only repository health check;
# the global recompile happens only under -Apply, with per-file failures reported.
if (-not $Apply) {
    $verify = winmgmt /verifyrepository 2>&1
    Write-Host ("[INVENTORY] WMI repository: {0}" -f (($verify | Out-String).Trim())) -ForegroundColor DarkCyan
} else {
    Write-Host "  WMI MOF 재컴파일 중... (opt-in)" -ForegroundColor DarkGray
    $mofFailures = 0
    Get-ChildItem "$env:SystemRoot\System32\wbem\*.mof" -ErrorAction SilentlyContinue | ForEach-Object {
        $mofOut = mofcomp.exe $_.FullName 2>&1
        if ($LASTEXITCODE -ne 0) {
            $mofFailures++
            Write-Host "[FAILED]  mofcomp: $($_.Name) : $mofOut" -ForegroundColor Red  # AR-09
        }
    }
    if ($mofFailures -eq 0) {
        Write-Host "[OK] WMI 재컴파일 완료" -ForegroundColor Green
    } else {
        Write-Host "[WARN] WMI 재컴파일 완료 ($mofFailures failure(s) reported above)" -ForegroundColor Red
    }
}

# ── 완료 ───────────────────────────────────────────────────
Write-Host ""
Write-Host "════════════════════════════════════════════════" -ForegroundColor Cyan
# AR-08 / AR-09: make the outcome unambiguous for each mode.
if ($Apply) {
    Write-Host "  Cleanup complete. Reboot recommended." -ForegroundColor Green
    Write-Host "  재부팅 후 verify.ps1 로 결과 확인" -ForegroundColor Green
} else {
    Write-Host "  Inventory complete. No changes were made (read-only)." -ForegroundColor Green
    Write-Host "  Re-run with -Apply to remove the items listed above." -ForegroundColor Green
}
Write-Host "════════════════════════════════════════════════" -ForegroundColor Cyan
