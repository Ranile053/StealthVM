# ===============================================================
#  StealthVM 게스트 클린업 스크립트 (guest cleanup)
#  Windows 게스트 내에서 실행 — VM 게스트 도구/드라이버 잔여물 제거
#  관리자 권한 필수: powershell -NoProfile -ExecutionPolicy RemoteSigned -File cleanup.ps1
#
#  기본 동작은 읽기 전용 인벤토리(아무것도 바꾸지 않음). 실제 제거는
#  -Apply 를 명시해야 수행. 무인 이미지 빌드에서는 cleanup 을 직접 쓰지
#  말고 finalize-qa-image.ps1 (항상 -Apply) 를 사용하세요.
#
#  -Apply 는 아래 목록에 표시된 잔여물만 제거합니다. 일반 이벤트 로그와 WMI 는
#  잔여물이 아니므로 별도 옵션(-ClearEventLog, -RecompileWmiMof)으로만 바뀌고,
#  이때 백업 폴더와 승인 번호가 필요합니다.
#
#  종료 코드: 0 완료 | 1 일부 작업 실패 | 2 실행 불가 또는 일부 항목을 확인하지 못함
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
    [string]$AllowlistPath = "",

    # General Windows maintenance, not residue removal. Each action needs its
    # own option together with -Apply, -MaintenanceBackupDir and -ApprovalRef.
    # -ClearEventLog takes the names of the logs to back up and clear;
    # -RecompileWmiMof backs up the WMI repository and runs mofcomp on
    # System32\wbem\*.mof.
    [string[]]$ClearEventLog = @(),
    [switch]$RecompileWmiMof,
    [string]$MaintenanceBackupDir = "",
    [string]$ApprovalRef = ""
)

$ErrorActionPreference = "Stop"
trap { Write-Host "[ERROR] $($_.Exception.Message)" -ForegroundColor Red; exit 2 }

# Load the shared residue model (single source of truth).
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $here "lib\GuestResidue.ps1")
. (Join-Path $here "lib\GuestMaintenance.ps1")

# "powershell -File" passes a,b as one string.
$ClearEventLog = @($ClearEventLog | ForEach-Object { "$_".Split(',') } | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Select-Object -Unique)
$maintenanceDir = ""
if ($Apply -and ($ClearEventLog.Count -gt 0 -or $RecompileWmiMof)) {
    $maintenanceDir = New-VmcMaintenanceDir -BackupDir $MaintenanceBackupDir -ApprovalRef $ApprovalRef   # refuses before any change
}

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
if (-not (Test-VmcProtectionComplete $prot)) {
    Write-Host "  [BLOCKED] services of the system disk or an active NIC were not determined; nothing is removed (fail-safe)" -ForegroundColor Red
}
foreach ($o in $inv.incomplete) { Write-Host ("  [UNKNOWN] {0}: {1}" -f $o.category, $o.detail) -ForegroundColor Red }
Write-Host ""

# ── VM 게스트 도구/드라이버 잔여물 (VMware/VBox/Parallels/Hyper-V/virtio/QEMU) ──
# Uninstall 키 / Services / driver binary / DriverStore / Enum·Class 레지스트리
# / ghost(비존재) 디바이스를 근거 기반으로만 대상화. 임의 키 삭제 없음.
Write-Host "[ VM guest-tool residue ]" -ForegroundColor Cyan
$present = @($inv.items | Where-Object { $_.present })
if ($present.Count -eq 0) {
    Write-Host "  (none found)" -ForegroundColor Green
}

$actions = @(Invoke-VmcRemoval -Inventory $inv -Apply:$Apply)
$failed = @($actions | Where-Object { $_.action -eq "failed" }).Count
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
$hostCtl = @(Get-VmcHostControlledDevices)
if ($hostCtl.Count -eq 0) {
    Write-Host "  (none detected)" -ForegroundColor Green
} else {
    foreach ($d in $hostCtl) { Write-Host ("  [HOST] {0} [{1}]" -f $d.name, $d.instance_id) -ForegroundColor DarkYellow }
    Write-Host "  (PCI/ACPI identities are set by the hypervisor; change them on the host side — e.g. modules/10/12.)" -ForegroundColor DarkGray
}
Write-Host ""

# ── 일반 유지보수 (잔여물 아님 — 별도 옵션으로만 실행) ─────────
# AR-09: event logs carry general forensic/operational history and the MOF
# files general WMI state, so -Apply alone never changes them.
# NOTE (item 4): clearing logs does NOT reset the machine GUID. Identity reset
# is done by sysprep /generalize — see guest/sysprep-generalize.ps1.
Write-Host "[ General maintenance (not residue; preserved by default) ]" -ForegroundColor Cyan
if ($ClearEventLog.Count -eq 0 -and -not $RecompileWmiMof) {
    Write-Host "  (not requested: event logs and WMI are left as they are)" -ForegroundColor Green
}
foreach ($logName in $ClearEventLog) {
    if (-not $Apply) { Write-Host "[WOULD CLEAR] Event log: $logName (backup first)" -ForegroundColor DarkCyan; continue }
    try {
        $backup = Clear-VmcEventLog -Name $logName -Dir $maintenanceDir
        Write-Host "[CLEARED] Event log: $logName (backup: $backup)" -ForegroundColor Yellow
    } catch { $failed++; Write-Host "[FAILED]  $($_.Exception.Message)" -ForegroundColor Red }
}
if ($RecompileWmiMof -and -not $Apply) {
    Write-Host "[WOULD RECOMPILE] WMI MOF files (repository backup first)" -ForegroundColor DarkCyan
} elseif ($RecompileWmiMof) {
    try {
        $mofFailures = @(Update-VmcWmiMof -Dir $maintenanceDir)
        $failed += $mofFailures.Count
        foreach ($m in $mofFailures) { Write-Host "[FAILED]  mofcomp: $m" -ForegroundColor Red }
        if ($mofFailures.Count -eq 0) { Write-Host "[OK] WMI recompile complete" -ForegroundColor Green }
    } catch { $failed++; Write-Host "[FAILED]  $($_.Exception.Message)" -ForegroundColor Red }
}

# ── 결과 ───────────────────────────────────────────────────
$removed = @($actions | Where-Object { $_.action -eq "removed" }).Count
Write-Host ""
Write-Host "================================================" -ForegroundColor Cyan
if ($Apply) { Write-Host ("  Removed: {0}, failed: {1}, not observed: {2}" -f $removed, $failed, $inv.incomplete.Count) -ForegroundColor Gray }
else { Write-Host ("  Inventory only, no changes were made. Not observed: {0}" -f $inv.incomplete.Count) -ForegroundColor Gray }
if ($failed -gt 0) {
    Write-Host "  [FAIL] cleanup is NOT complete; see the FAILED lines above" -ForegroundColor Red
} elseif ($inv.incomplete.Count -gt 0) {
    Write-Host "  [INCOMPLETE] see the UNKNOWN lines above" -ForegroundColor Red
} elseif ($Apply) {
    Write-Host "  Cleanup complete. Reboot recommended." -ForegroundColor Green
    Write-Host "  재부팅 후 verify.ps1 -ResidueStrict 로 결과 확인" -ForegroundColor Green
} else {
    Write-Host "  Re-run with -Apply to remove the items listed above." -ForegroundColor Green
}
Write-Host "================================================" -ForegroundColor Cyan
if ($failed -gt 0) { exit 1 }
if ($inv.incomplete.Count -gt 0) { exit 2 }
exit 0
