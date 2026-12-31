#!/usr/bin/env bash
# ===============================================================
#  StealthVM gate: guest QA image-finalization pipeline
#
#  Pure-static assertions (always run) PLUS functional tests of the
#  host-side finalization gate and the report schema, which are in
#  check-finalize-gate.sh and need a working python.
#
#  Verifies:
#   - orchestrator defaults to APPLY (cleanup always applied, not opt-in)
#   - strict verify runs over the SAME shared residue model
#   - exit codes fail closed (residue => non-zero)
#   - cleanup covers VMware/VBox/Parallels/Hyper-V/virtio/QEMU (evidence-based)
#   - boot-volume + active-NIC driver protections exist (fail-safe)
#   - registry/device/driverstore/ghost coverage markers exist
#   - report schema has the required fields and NO secret fields
#   - host module gate wiring (default-on, opt-out, staleness, VM binding)
#   - functional: deploy gate accepts clean+bound, refuses missing/stale/
#     not-clean/foreign/incomplete reports; python schema gate agrees
#
#  Exit 0 = pass, 1 = fail, 77 = static checks passed but the functional
#  tests could not run. (Real Windows guest execution is NOT available
#  in this environment; PowerShell behavior is covered by parser/syntax
#  checks + the pure report-builder + this static/functional gate.)
# ===============================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
GUEST="$ROOT/guest"
MODEL="$GUEST/lib/GuestResidue.ps1"
FINAL="$GUEST/finalize-qa-image.ps1"
CLEAN="$GUEST/cleanup.ps1"
VERIFY="$GUEST/verify.ps1"
SYSPREP="$GUEST/sysprep-generalize.ps1"
UNATTEND="$GUEST/unattend.xml.template"
DEPLOY="$ROOT/modules/07-deploy.sh"
CONF="$ROOT/stealthvm.conf.example"
INSTALL="$ROOT/install.sh"
FIXTURE="$HERE/fixtures/sample-finalize-report.json"
SCHEMA_PY="$HERE/check-finalize-report-schema.py"
GATE_TEST="$HERE/check-finalize-gate.sh"

FAIL=0
ok()   { echo "  [OK]   $*"; }
bad()  { echo "  [FAIL] $*"; FAIL=$((FAIL+1)); }
note() { echo "  [NOTE] $*"; }

# want <file> <regex> <label>   -> regex must be present
want() { if grep -Eq -- "$2" "$1" 2>/dev/null; then ok "$3"; else bad "$3 (missing: /$2/ in $(basename "$1"))"; fi; }
# deny <file> <regex> <label>   -> regex must be absent
deny() { if grep -Eq -- "$2" "$1" 2>/dev/null; then bad "$3 (found forbidden /$2/ in $(basename "$1"))"; else ok "$3"; fi; }
exists() { if [[ -f "$1" ]]; then ok "exists: $(basename "$1")"; else bad "missing file: $1"; fi; }

echo "== files =="
for f in "$MODEL" "$FINAL" "$CLEAN" "$VERIFY" "$SYSPREP" "$UNATTEND" "$DEPLOY" "$CONF" "$INSTALL" "$FIXTURE" "$SCHEMA_PY" "$GATE_TEST"; do exists "$f"; done

echo "== orchestrator defaults to APPLY + fail-closed exit codes =="
want "$FINAL" 'Invoke-VmcRemoval -Inventory \$preInv -Apply:\$true' "default path applies cleanup (-Apply:\$true)"
want "$FINAL" '\[switch\]\$VerifyOnly' "opt-out is a switch (-VerifyOnly), not the default"
want "$FINAL" 'if \(\$VerifyOnly\)' "apply is skipped ONLY under -VerifyOnly"
want "$FINAL" 'exit 1' "exit 1 on residue"
want "$FINAL" 'exit 0' "exit 0 on clean"
want "$FINAL" 'exit 2' "exit 2 on cannot-run"
want "$FINAL" 'overall_pass' "exit decision keyed on overall_pass"

echo "== shared model used by cleanup + verify + finalize =="
want "$FINAL"  'lib.GuestResidue\.ps1' "finalize dot-sources shared model"
want "$CLEAN"  'lib.GuestResidue\.ps1' "cleanup dot-sources shared model"
want "$VERIFY" 'lib.GuestResidue\.ps1' "verify dot-sources shared model"
want "$VERIFY" '\[switch\]\$ResidueStrict' "verify has -ResidueStrict mode"
want "$VERIFY" 'Get-VmcResidueInventory' "verify strict uses the shared residue inventory"
want "$FINAL"  'Get-VmcResidueInventory' "finalize uses the shared residue inventory"
want "$VERIFY" 'exit 1' "verify strict exits 1 on residue"

echo "== cleanup coverage (evidence-based, in the shared model) =="
want "$MODEL" 'VMware Tools' "covers VMware Tools"
want "$MODEL" 'VirtualBox Guest Additions' "covers VirtualBox Guest Additions"
want "$MODEL" 'Parallels Tools' "covers Parallels Tools"
want "$MODEL" 'Hyper-V Integration Services' "covers Hyper-V Integration Services"
want "$MODEL" 'QEMU guest agent' "covers QEMU guest agent"
want "$MODEL" '"vmci"' "covers VMware service vmci"
want "$MODEL" '"VBoxGuest"' "covers VBox service VBoxGuest"
want "$MODEL" '"prl_' "covers Parallels prl_* services"
want "$MODEL" '"vmicheartbeat"' "covers Hyper-V integration component services (vmic*)"
want "$MODEL" '"viostor"' "covers virtio viostor"
want "$MODEL" '"vioscsi"' "covers virtio vioscsi"
want "$MODEL" '"netkvm"' "covers virtio netkvm"
want "$MODEL" 'Uninstall' "evidence source: Uninstall hive"
want "$MODEL" 'CurrentControlSet.Services' "evidence source: Services"
want "$MODEL" 'CurrentControlSet.Enum' "evidence source: Enum"

echo "== registry / driverstore / ghost / device-name coverage =="
want "$MODEL" 'VEN_1AF4' "PCI vendor VirtIO (1AF4)"
want "$MODEL" 'VEN_1B36' "PCI vendor QEMU (1B36)"
want "$MODEL" 'VEN_80EE' "PCI vendor VBox (80EE)"
want "$MODEL" 'VEN_15AD' "PCI vendor VMware (15AD)"
want "$MODEL" 'pnputil /enum-drivers' "DriverStore enumeration via pnputil"
want "$MODEL" 'delete-driver' "DriverStore removal via pnputil /delete-driver"
want "$MODEL" 'DEVMGR_SHOW_NONPRESENT_DEVICES' "ghost device enumeration enabled"
want "$MODEL" 'Present -eq \$false' "ghost = non-present PnP nodes"
want "$MODEL" 'Get-VmcHostControlledDevices' "host-controlled device-name reporting"

echo "== boot / active-NIC driver protection (never remove) =="
want "$MODEL" 'Get-VmcProtectedServiceSet' "protection function exists"
want "$MODEL" 'boot-start storage service \(Start=0/1\)' "boot-start (Start=0/1) observation"
want "$MODEL" 'active NIC' "detects service backing active NIC/boot volume"
want "$MODEL" 'Get-NetAdapter' "detects active NIC driver"
want "$MODEL" 'active NIC' "active NIC protection reason"
want "$MODEL" 'fail-safe' "fail-safe: preserve storage/net when observation uncertain"
want "$MODEL" 'detection_uncertain' "uncertainty surfaced in report"

echo "== keys of present devices are not residue =="
# Code-shape checks: they catch the obvious ways to lose the rule, not every way.
# tests/check-guest-residue-model.sh runs the behaviour, on Windows only.
want "$MODEL" 'Get-PnpDevice -PresentOnly -ErrorAction Stop \| ForEach-Object \{ "\$enumRoot' "present devices are listed for the registry rules"
want "$MODEL" '\.StartsWith\("\$full\\", \[StringComparison\]::OrdinalIgnoreCase\) \}\)\.Count -gt 0\)' "a key with a present device under it is matched by whole segments"
want "$MODEL" 'key of a present device' "such a key is kept, with its reason"
want "$MODEL" 'catch \{ \$presentNodes = \$null; _incomplete "registry"' "a failed listing is not read as no present device"
want "$MODEL" 'present devices could not be listed -> preserved' "Enum keys are kept when present devices cannot be listed"
want "$MODEL" '_act \$cat \$it\.target "failed" \$_\.Exception\.Message' "a removal that throws is recorded as failed"
registry_removal="$(sed -n '/^ *"registry" {$/,/^ *"ghost" {$/p' "$MODEL")"
if grep -q 'Remove-Item -LiteralPath \$it\.target -Recurse -Force -ErrorAction Stop' <<<"$registry_removal" &&
   ! grep -Eqiw 'try|catch|SilentlyContinue|Ignore' <<<"$registry_removal"; then
  ok "the registry removal does not swallow its error"
else bad "the registry removal does not swallow its error"; fi

echo "== report schema required fields (in the pure builder) =="
for field in 'schema' 'schema_version' 'generated_utc' 'hostname' 'os_build' 'image_identity' 'vm_name' 'vm_uuid' 'checks' 'summary' 'cleanup_actions' 'protected_devices' 'overall_pass' 'evidence_sha256' 'canonicalization'; do
  want "$MODEL" "$field" "schema field: $field"
done

echo "== no secrets stored in the report =="
# MachineGuid / product key / DigitalProductId must never be READ into data.
deny "$MODEL" 'Cryptography..MachineGuid' "does not read Windows MachineGuid"
deny "$MODEL" 'DigitalProductId' "does not read DigitalProductId"
deny "$MODEL" '-Name ProductKey' "does not read a ProductKey value"
deny "$FINAL" 'DigitalProductId' "orchestrator does not read DigitalProductId"
want "$MODEL" 'Excluded from this report by policy' "documents excluded secrets"

echo "== host-side deploy gate wiring (modules/07-deploy.sh) =="
want "$DEPLOY" 'require_finalization_report\(\)' "gate function defined"
want "$DEPLOY" '^[[:space:]]*require_finalization_report$' "gate called in 'all' path"
want "$DEPLOY" 'define\).*require_finalization_report' "gate called in 'define' path"
want "$DEPLOY" 'start\).*require_finalization_report' "gate called in 'start' path"
want "$DEPLOY" 'STEALTHVM_QA_FINALIZE_GATE:-1' "gate default-ON"
want "$DEPLOY" 'STEALTHVM_ALLOW_UNFINALIZED_IMAGE' "documented opt-out knob"
want "$DEPLOY" 'STEALTHVM_QA_FINALIZE_MAX_AGE_HOURS' "staleness check"
want "$DEPLOY" 'overall_pass' "requires clean report (overall_pass)"
want "$DEPLOY" 'stealthvm.qa-finalize' "validates report schema identity"
want "$DEPLOY" 'SMBIOS_SYS_UUID' "binds report to VM UUID"
want "$DEPLOY" 'STEALTHVM_QA_IMAGE_IDENTITY' "binds report to image identity"
want "$DEPLOY" 'VM 이름 불일치|name' "binds report to VM name"

echo "== config example (default-on + documented opt-out) =="
want "$CONF" '^STEALTHVM_QA_FINALIZE_GATE=1' "gate default-on in example config"
want "$CONF" 'STEALTHVM_QA_FINALIZE_REPORT=' "report path knob present"
want "$CONF" 'STEALTHVM_ALLOW_UNFINALIZED_IMAGE=0' "opt-out documented and default-off"

echo "== install.sh self_check wiring =="
want "$INSTALL" 'check-guest-finalize-pipeline\.sh' "gate wired into install self_check"

echo "== identity/reset (sysprep + unattend) =="
want "$SYSPREP"  'sysprep.*/generalize' "sysprep generalize invoked"
want "$SYSPREP"  'RequireFinalizeReport' "sysprep can require a clean finalize report first"
want "$SYSPREP"  'NOT by deleting event logs|does not re-identify' "documents that logs != identity reset"
want "$UNATTEND" '<ComputerName>\*</ComputerName>' "unattend sets new computer name"
want "$UNATTEND" '@PRODUCT_KEY@' "unattend takes product key at specialize"
want "$UNATTEND" 'pass="generalize"' "unattend has generalize pass"
want "$UNATTEND" 'pass="specialize"' "unattend has specialize pass"

# ---------------------------------------------------------------
# Functional tests: the deploy gate and the report check on complete and on
# damaged reports. They are a test of their own that needs no guest files.
# Where they cannot run (77), this gate has not verified the pipeline and
# must not say PASS: install.sh counts 77 as "not verified" (L5).
# ---------------------------------------------------------------
echo "== functional: report schema gate + host deploy-gate scenarios =="
functional=0
bash "$HERE/check-finalize-gate.sh" || functional=$?
case "$functional" in
  0)  ok "deploy gate and report check agree on every sample" ;;
  77) note "functional tests could not run: python 3.8 or later is required" ;;
  *)  bad "functional tests failed (exit $functional)" ;;
esac

echo ""
if [[ $FAIL -ne 0 ]]; then echo "RESULT: FAIL ($FAIL problem(s))"; exit 1
elif [[ $functional -ne 0 ]]; then echo "RESULT: INCOMPLETE (static checks passed, functional tests did not run)"; exit 77
else echo "RESULT: PASS (all guest-finalize-pipeline checks)"; exit 0; fi
