# Regenerates tests/fixtures/sample-finalize-report.json from the shared
# residue model's PURE report builder (New-VmcFinalizeReport), using synthetic
# data that represents a CLEAN finalized image. No host access. Run:
#   powershell -NoProfile -ExecutionPolicy RemoteSigned -File tests\gen-sample-finalize-report.ps1
$ErrorActionPreference = "Stop"
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $here "..\guest\lib\GuestResidue.ps1")

function NewItem($category,$vendor,$role,$name,$target,$evidence,$protected,$reason) {
    [pscustomobject][ordered]@{
        category=$category; vendor=$vendor; role=$role; name=$name; target=$target
        evidence=$evidence; present=$true; protected=[bool]$protected; allowlisted=$false
        reason=$reason; removable=(-not $protected)
    }
}

# Post-clean inventory: only a protected boot driver remains present. No
# removable residue -> overall_pass = true.
$items = @(
    NewItem "service" "virtio" "storage" "viostor" "viostor" "Services\viostor (start: boot)" $true "boot-start storage service (Start=0/1)"
    NewItem "service" "virtio" "net"     "netkvm"  "netkvm"  "Services\netkvm (start: later)"  $true "driver backing active NIC"
)

$actions = @(
    [ordered]@{ category="product";  target="{90F8-VMwareTools}"; action="removed"; detail="QuietUninstallString" }
    [ordered]@{ category="service";  target="vmci";               action="removed"; detail="sc delete" }
    [ordered]@{ category="registry"; target="HKLM:\SYSTEM\CurrentControlSet\Enum\PCI\VEN_15AD..."; action="removed"; detail="registry key deleted" }
    [ordered]@{ category="service";  target="viostor";            action="kept-protected"; detail="boot-start storage service (Start=0/1)" }
)

$report = New-VmcFinalizeReport `
    -HostInfo @{ hostname="WIN-QA-GOLD"; os_caption="Windows 11 Enterprise"; os_version="10.0.22631"; os_build="22631"; os_arch="64-bit"; ps_version="5.1.19041.6456" } `
    -Identity @{ vm_name="win11-qa"; vm_uuid="12345678-90ab-cdef-1234-567890abcdef"; image_id="win11-qa-gold-2026Q4"; identity_source="caller-supplied" } `
    -Items $items `
    -Actions $actions `
    -Protection @{ boot_storage=@("viostor"); active_nic=@("netkvm"); detection_uncertain=$false } `
    -HostControlled @( [ordered]@{ name="Red Hat VirtIO Ethernet Adapter"; instance_id="PCI\VEN_1AF4&DEV_1000&SUBSYS_00011AF4&REV_00\3&..."; note="host/hypervisor-controlled PCI/ACPI identity; hardware IDs not changeable from inside the guest" } ) `
    -Allowlist @() `
    -CleanupApplied $true `
    -StrictVerify $true `
    -ToolVersion "R23"

$out = Join-Path $here "fixtures\sample-finalize-report.json"
New-Item -ItemType Directory -Path (Split-Path -Parent $out) -Force | Out-Null
Write-VmcJsonFile -Object $report -Path $out -Depth 12
Write-Output ("wrote {0}" -f $out)
Write-Output ("overall_pass={0} evidence_sha256={1}" -f $report.overall_pass, $report.evidence_sha256)
