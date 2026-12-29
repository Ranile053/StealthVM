# ===============================================================
#  StealthVM 게스트 클린업 스크립트 (guest cleanup)
#  Windows 게스트 내에서 실행 — VM 게스트 도구/드라이버 잔여물 제거
#  관리자 권한 필수: powershell -ExecutionPolicy Bypass -File cleanup.ps1
#
#  기본 동작은 읽기 전용 인벤토리(아무것도 바꾸지 않음). 실제 제거는
#  -Apply 를 명시해야 수행. 무인 이미지 빌드에서는 cleanup 을 직접 쓰지
#  말고 finalize-qa-image.ps1 (항상 -Apply) 를 사용하세요.
# ===============================================================

#Requires -RunAsAdministrator
#
# AR-67: Runtime = Windows PowerShell 5.1+ (Desktop). File encoding = UTF-8 WITH
# BOM, required so the Windows PowerShell loader reads the non-ASCII (Korean /
# box-drawing) text in this file correctly on every system locale.

param(
    # AR-08 / AR-09: destructive cleanup is OPT-IN for interactive use. The
    # DEFAULT run performs a read-only inventory / diagnosis and changes NOTHING
    # on the guest. Pass -Apply to actually remove artifacts. Even with -Apply,
    # boot-critical storage and active-NIC drivers are preserved on every code
    # path (the protection lives in lib\GuestResidue.ps1, shared with strict
    # verify and the finalize orchestrator so all three agree on the set).
    [switch]$Apply,

    # Optional documented residue allowlist (one entry per line, '#' comments;
    # entry = target name/INF/key/instance-id, or 'vendor:<name>'). Allowlisted
    # residue is reported but never removed.
    [string]$AllowlistPath = ""
)

$ErrorActionPreference = "SilentlyContinue"

# Load the shared residue model (single source of truth).
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $here "lib\GuestResidue.ps1")

Write-Host ""
Write-Host "================================================" -ForegroundColor Cyan
Write-Host "  StealthVM Guest Cleanup" -ForegroundColor Cyan
Write-Host "================================================" -ForegroundColor Cyan

if ($Apply) {
    Write-Host "  MODE: APPLY (destructive) - opt-in enabled" -ForegroundColor Red
} else {
    Write-Host "  MODE: INVENTORY (read-only) - pass -Apply to remove artifacts" -ForegroundColor Green
}

$allow = @()
try { $allow = @(Read-VmcAllowlist -Path $AllowlistPath) } catch { Write-Host "[ERROR] $($_.Exception.Message)" -ForegroundColor Red; exit 2 }
if ($allow.Count -gt 0) { Write-Host ("  Allowlist: {0} entry(ies) from {1}" -f $allow.Count, $AllowlistPath) -ForegroundColor DarkCyan }
Write-Host ""

# ── 보호 대상 (boot/active) 요약 ────────────────────────────
# 시스템/부팅 볼륨을 받치는 스토리지 드라이버와 활성 NIC 드라이버는 절대
# 제거하지 않는다. 탐지가 불확실하면 storage/net 전체를 보존(fail-safe).
$inv = Get-VmcResidueInventory -Allowlist $allow
$prot = $inv.protection
Write-Host "[ Protected drivers (never removed) ]" -ForegroundColor Cyan
Write-Host ("  boot storage services : {0}" -f ((@($prot.boot_storage) -join ", "))) -ForegroundColor DarkYellow
Write-Host ("  active NIC services   : {0}" -f ((@($prot.active_nic)   -join ", "))) -ForegroundColor DarkYellow
if ($prot.detection_uncertain) {
    Write-Host "  [WARN] boot/NIC detection uncertain — all storage/net drivers preserved (fail-safe)" -ForegroundColor Red
}
Write-Host ""

# ── VM 게스트 도구/드라이버 잔여물 (VMware/VBox/Parallels/Hyper-V/virtio/QEMU) ──
# Uninstall 키 / Services / driver binary / DriverStore / Enum·Class 레지스트리
# / ghost(비존재) 디바이스를 근거 기반으로만 대상화. 임의 키 삭제 없음.
Write-Host "[ VM guest-tool residue ]" -ForegroundColor Cyan
$present = @($inv.items | Where-Object { $_.present })
if ($present.Count -eq 0) {
    Write-Host "  (none found)" -ForegroundColor Green
}

$actions = Invoke-VmcRemoval -Inventory $inv -Apply:$Apply
foreach ($a in $actions) {
    switch ($a.action) {
        "would-remove"        { Write-Host ("[WOULD REMOVE] {0}: {1}" -f $a.category, $a.target) -ForegroundColor DarkCyan }
        "removed"             { Write-Host ("[REMOVED] {0}: {1} ({2})" -f $a.category, $a.target, $a.detail) -ForegroundColor Yellow }
        "failed"              { Write-Host ("[FAILED]  {0}: {1} : {2}" -f $a.category, $a.target, $a.detail) -ForegroundColor Red }
        "kept-protected"      { Write-Host ("[KEPT] {0}: {1} — {2}" -f $a.category, $a.target, $a.detail) -ForegroundColor DarkYellow }
        "kept-allowlisted"    { Write-Host ("[KEPT] {0}: {1} — allowlisted" -f $a.category, $a.target) -ForegroundColor DarkYellow }
        "kept-undeterminable" { Write-Host ("[KEPT] {0}: {1} — {2}" -f $a.category, $a.target, $a.detail) -ForegroundColor DarkYellow }
    }
}
Write-Host ""

# ── 호스트가 제어하는 디바이스 이름 (게스트에서 변경 불가) 보고 ─────
Write-Host "[ Host-controlled device names (cannot be changed from the guest) ]" -ForegroundColor Cyan
$hostCtl = Get-VmcHostControlledDevices
if ($hostCtl.Count -eq 0) {
    Write-Host "  (none detected)" -ForegroundColor Green
} else {
    foreach ($d in $hostCtl) { Write-Host ("  [HOST] {0} [{1}]" -f $d.name, $d.instance_id) -ForegroundColor DarkYellow }
    Write-Host "  (PCI/ACPI identities are set by the hypervisor; change them on the host side — e.g. modules/10/12.)" -ForegroundColor DarkGray
}
Write-Host ""

# ── 이벤트 로그 (잔여물 아님 — 기본 보존, 포렌식/운영 이력 유지) ─────
# AR-09: event-log channels carry general forensic/operational history, so they
# are NOT wiped by default. The default path reports each channel read-only; a
# channel is cleared only under -Apply, and any failure is reported.
# NOTE (item 4): clearing logs does NOT reset the machine GUID. Identity reset
# is done by sysprep /generalize — see guest/sysprep-generalize.ps1.
Write-Host "[ Event Log (not residue; preserved by default) ]" -ForegroundColor Cyan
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
            Write-Host "[UNKNOWN] Event log: $logName : $($_.Exception.Message)" -ForegroundColor DarkYellow
        }
        continue
    }
    try {
        [System.Diagnostics.Eventing.Reader.EventLogSession]::GlobalSession.ClearLog($logName)
        Write-Host "[CLEARED] Event log: $logName" -ForegroundColor Yellow
    } catch {
        Write-Host "[FAILED]  Event log: $logName : $($_.Exception.Message)" -ForegroundColor Red
    }
}
Write-Host ""

# ── WMI 저장소 (잔여물 아님 — 기본 건강검진만) ──────────────
# AR-09: recompiling every *.mof touches general (non-VM) WMI state, so it is
# NOT done by default. Default path runs a read-only repository health check;
# the global recompile happens only under -Apply, with per-file failures reported.
Write-Host "[ WMI repository ]" -ForegroundColor Cyan
if (-not $Apply) {
    $verify = winmgmt /verifyrepository 2>&1
    Write-Host ("[INVENTORY] WMI repository: {0}" -f (($verify | Out-String).Trim())) -ForegroundColor DarkCyan
} else {
    Write-Host "  WMI MOF recompile... (opt-in)" -ForegroundColor DarkGray
    $mofFailures = 0
    Get-ChildItem "$env:SystemRoot\System32\wbem\*.mof" -ErrorAction SilentlyContinue | ForEach-Object {
        $mofOut = mofcomp.exe $_.FullName 2>&1
        if ($LASTEXITCODE -ne 0) { $mofFailures++; Write-Host "[FAILED]  mofcomp: $($_.Name) : $mofOut" -ForegroundColor Red }
    }
    if ($mofFailures -eq 0) { Write-Host "[OK] WMI recompile complete" -ForegroundColor Green }
    else { Write-Host "[WARN] WMI recompile ($mofFailures failure(s) above)" -ForegroundColor Red }
}

# ── 완료 ───────────────────────────────────────────────────
Write-Host ""
Write-Host "================================================" -ForegroundColor Cyan
if ($Apply) {
    Write-Host "  Cleanup complete. Reboot recommended." -ForegroundColor Green
    Write-Host "  재부팅 후 verify.ps1 -ResidueStrict 로 결과 확인" -ForegroundColor Green
} else {
    Write-Host "  Inventory complete. No changes were made (read-only)." -ForegroundColor Green
    Write-Host "  Re-run with -Apply to remove the items listed above." -ForegroundColor Green
}
Write-Host "================================================" -ForegroundColor Cyan
