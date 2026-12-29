#!/usr/bin/env bash
# ===============================================================
#  StealthVM gate: guest QA image-finalization pipeline
#
#  Pure-static assertions (always run) PLUS functional tests of the
#  host-side finalization gate and the report schema (run when a
#  working python is available; otherwise noted, never a false pass).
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
#     not-clean/foreign reports; python schema gate passes on the fixture
#
#  Exit 0 = pass, 1 = fail. (Real Windows guest execution is NOT available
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
for f in "$MODEL" "$FINAL" "$CLEAN" "$VERIFY" "$SYSPREP" "$UNATTEND" "$DEPLOY" "$CONF" "$INSTALL" "$FIXTURE" "$SCHEMA_PY"; do exists "$f"; done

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
want "$MODEL" 'Test-VmcBootStartService' "boot-start (Start=0/1) detection"
want "$MODEL" 'system/boot disk' "detects service backing system/boot volume"
want "$MODEL" 'Get-NetAdapter' "detects active NIC driver"
want "$MODEL" 'active NIC' "active NIC protection reason"
want "$MODEL" 'fail-safe' "fail-safe: preserve storage/net when detection uncertain"
want "$MODEL" 'detection_uncertain' "uncertainty surfaced in report"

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
# Functional tests (need a working python). Never a false pass:
# if python is unavailable they are NOTE-skipped, static still gates.
# ---------------------------------------------------------------
echo "== functional: report schema gate + host deploy-gate scenarios =="
PY=""
if python3 -I -c 'pass' >/dev/null 2>&1; then PY=python3
elif python -I -c 'pass' >/dev/null 2>&1; then PY=python; fi

if [[ -z "$PY" ]]; then
  note "no working python -> functional tests skipped (static assertions still gate)"
else
  # python schema + no-secret + sha-recompute gate on the committed fixture
  if "$PY" -I "$SCHEMA_PY" "$FIXTURE" >/dev/null 2>&1; then ok "python schema gate passes on fixture"
  else bad "python schema gate FAILED on fixture"; "$PY" -I "$SCHEMA_PY" "$FIXTURE" 2>&1 | sed 's/^/      /'; fi

  TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
  # Normalize python3 for the extracted gate (this Windows env may ship a
  # non-functional python3 shim; Linux build hosts keep their real python3).
  if ! python3 -I -c 'pass' >/dev/null 2>&1; then
    mkdir -p "$TMP/bin"; printf '#!/usr/bin/env bash\nexec %s "$@"\n' "$PY" > "$TMP/bin/python3"; chmod +x "$TMP/bin/python3"
    export PATH="$TMP/bin:$PATH"
  fi

  # extract the gate block between markers; strip CR for clean sourcing
  GATEFILE="$TMP/gate.sh"
  awk '/>>>STEALTHVM_FINALIZE_GATE_BEGIN/{f=1;next} /<<<STEALTHVM_FINALIZE_GATE_END/{f=0} f' "$DEPLOY" | tr -d '\r' > "$GATEFILE"
  if ! grep -q 'require_finalization_report()' "$GATEFILE"; then bad "could not extract gate block from 07-deploy.sh"; fi

  # report generator
  GEN="$TMP/gen.py"
  cat > "$GEN" <<'PYEOF'
import json,sys,datetime
vm_name,vm_uuid,image_id,overall,age_h,schema,out=sys.argv[1:8]
gen=datetime.datetime.now(datetime.timezone.utc)-datetime.timedelta(hours=float(age_h))
json.dump({"schema":schema,"generated_utc":gen.strftime("%Y-%m-%dT%H:%M:%SZ"),
          "image_identity":{"vm_name":vm_name,"vm_uuid":vm_uuid,"image_id":image_id},
          "overall_pass":(overall=="true")}, open(out,"w",encoding="utf-8"))
PYEOF
  mkreport() { # vm_name vm_uuid image_id overall age_h schema -> prints path
    local p="$TMP/r_$RANDOM$RANDOM.json"; "$PY" -I "$GEN" "$1" "$2" "$3" "$4" "$5" "$6" "$p"; echo "$p"; }

  UUID="12345678-90ab-cdef-1234-567890abcdef"
  # run_gate <label> <expect pass|fail> <env assignments...>
  run_gate() {
    local label="$1" expect="$2"; shift 2
    local rc
    env "$@" GATEFILE="$GATEFILE" bash -c '
      set -uo pipefail
      log_info(){ :; }; log_ok(){ :; }; log_warn(){ echo "WARN:$*" >&2; }
      die(){ echo "DIE:$*" >&2; exit 1; }
      # shellcheck disable=SC1090
      source "$GATEFILE"
      require_finalization_report
    ' >/dev/null 2>&1
    rc=$?
    if [[ "$expect" == "pass" && $rc -eq 0 ]]; then ok "deploy-gate: $label -> accept"
    elif [[ "$expect" == "fail" && $rc -ne 0 ]]; then ok "deploy-gate: $label -> refuse"
    else bad "deploy-gate: $label expected $expect but rc=$rc"; fi
  }

  R_ok="$(mkreport win11-qa "$UUID" "" true 1 stealthvm.qa-finalize)"
  R_notclean="$(mkreport win11-qa "$UUID" "" false 1 stealthvm.qa-finalize)"
  R_stale="$(mkreport win11-qa "$UUID" "" true 1000 stealthvm.qa-finalize)"
  R_wrongname="$(mkreport other-vm "$UUID" "" true 1 stealthvm.qa-finalize)"
  R_wronguuid="$(mkreport win11-qa deadbeef-0000-0000-0000-000000000000 "" true 1 stealthvm.qa-finalize)"
  R_nameonly="$(mkreport win11-qa "" "" true 1 stealthvm.qa-finalize)"
  R_badschema="$(mkreport win11-qa "$UUID" "" true 1 some-other-schema)"
  R_imgid="$(mkreport win11-qa "" gold-1 true 1 stealthvm.qa-finalize)"
  R_imgid_bad="$(mkreport win11-qa "" gold-2 true 1 stealthvm.qa-finalize)"

  run_gate "clean + UUID-bound + fresh"      pass VM_NAME=win11-qa SMBIOS_SYS_UUID="$UUID" STEALTHVM_QA_FINALIZE_REPORT="$R_ok"
  run_gate "missing report"                  fail VM_NAME=win11-qa SMBIOS_SYS_UUID="$UUID" STEALTHVM_QA_FINALIZE_REPORT="$TMP/nope.json"
  run_gate "empty report path"               fail VM_NAME=win11-qa SMBIOS_SYS_UUID="$UUID" STEALTHVM_QA_FINALIZE_REPORT=""
  run_gate "not clean (overall_pass=false)"  fail VM_NAME=win11-qa SMBIOS_SYS_UUID="$UUID" STEALTHVM_QA_FINALIZE_REPORT="$R_notclean"
  run_gate "stale report"                    fail VM_NAME=win11-qa SMBIOS_SYS_UUID="$UUID" STEALTHVM_QA_FINALIZE_MAX_AGE_HOURS=168 STEALTHVM_QA_FINALIZE_REPORT="$R_stale"
  run_gate "wrong VM name"                   fail VM_NAME=win11-qa SMBIOS_SYS_UUID="$UUID" STEALTHVM_QA_FINALIZE_REPORT="$R_wrongname"
  run_gate "wrong VM UUID"                   fail VM_NAME=win11-qa SMBIOS_SYS_UUID="$UUID" STEALTHVM_QA_FINALIZE_REPORT="$R_wronguuid"
  run_gate "bad schema"                      fail VM_NAME=win11-qa SMBIOS_SYS_UUID="$UUID" STEALTHVM_QA_FINALIZE_REPORT="$R_badschema"
  run_gate "name-only binding refused"       fail VM_NAME=win11-qa STEALTHVM_QA_FINALIZE_REPORT="$R_nameonly"
  run_gate "name-only binding allowed"       pass VM_NAME=win11-qa STEALTHVM_QA_ALLOW_NAME_ONLY_BINDING=1 STEALTHVM_QA_FINALIZE_REPORT="$R_nameonly"
  run_gate "image-identity bound ok"         pass VM_NAME=win11-qa STEALTHVM_QA_IMAGE_IDENTITY=gold-1 STEALTHVM_QA_FINALIZE_REPORT="$R_imgid"
  run_gate "image-identity mismatch"         fail VM_NAME=win11-qa STEALTHVM_QA_IMAGE_IDENTITY=gold-1 STEALTHVM_QA_FINALIZE_REPORT="$R_imgid_bad"
  run_gate "opt-out: ALLOW_UNFINALIZED"      pass VM_NAME=win11-qa STEALTHVM_ALLOW_UNFINALIZED_IMAGE=1 STEALTHVM_QA_FINALIZE_REPORT="$TMP/nope.json"
  run_gate "opt-out: GATE=0"                 pass VM_NAME=win11-qa STEALTHVM_QA_FINALIZE_GATE=0 STEALTHVM_QA_FINALIZE_REPORT="$TMP/nope.json"
fi

echo ""
if [[ $FAIL -eq 0 ]]; then echo "RESULT: PASS (all guest-finalize-pipeline checks)"; exit 0
else echo "RESULT: FAIL ($FAIL problem(s))"; exit 1; fi
