#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════
#  모듈 07: VM 배포 (디스크 생성 + 정의 + 시작)
# ═══════════════════════════════════════════════════════════════
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$SCRIPT_DIR/lib/common.sh"
load_config "$SCRIPT_DIR/stealthvm.conf"
# passthrough 장치 검사(check_vfio_devices)는 02 와 같은 것을 쓴다.
source "$SCRIPT_DIR/lib/resource-checks.sh"

DOMAIN_XML="/opt/stealthvm/${VM_NAME}.xml"
# 설정대로면 VM 이 쓸 디스크 파일. NVMe 를 통째로 넘기면 없다.
DISK_IMAGE="/var/lib/libvirt/images/${VM_NAME}.qcow2"

# ── R23: QA 이미지 finalization 게이트 (default-on) ─────────────────────────
# A normal QA deployment REQUIRES a clean guest finalization report produced by
# guest/finalize-qa-image.ps1 (cleanup applied + strict residue verify passed).
# The gate refuses to deploy when the configured report is missing, incomplete,
# contradictory, stale, not clean, or bound to a DIFFERENT VM/host — so a report
# from another VM can never be silently accepted. Opt-out for legacy/manual images is explicit and
# documented (STEALTHVM_QA_FINALIZE_GATE=0 or STEALTHVM_ALLOW_UNFINALIZED_IMAGE=1);
# disabling the report never disables the independent domain checks.
#
# Knobs (see stealthvm.conf.example):
#   STEALTHVM_QA_FINALIZE_GATE           default 1 (on)
#   STEALTHVM_QA_FINALIZE_REPORT         path to the JSON report (required when on)
#   STEALTHVM_QA_FINALIZE_MAX_AGE_HOURS  default 168 (7d); report older than this = stale
#   STEALTHVM_QA_IMAGE_IDENTITY          optional image-identity string to bind to
#   STEALTHVM_QA_ALLOW_NAME_ONLY_BINDING default 0; allow name-only when no UUID/identity
#   STEALTHVM_ALLOW_UNFINALIZED_IMAGE    legacy/manual opt-out (same effect as GATE=0)

# >>>STEALTHVM_FINALIZE_GATE_BEGIN (tests/check-finalize-gate.sh runs this block)
# Emit KEY=VALUE facts parsed from a finalize report (always exits 0; errors are
# reported as error=... lines so `set -e` never aborts the caller).
# M15: the required structure and the evidence value are those of
# tests/check-finalize-report-schema.py. The evidence value reveals a report that was
# edited or put together from two runs. It does not show who wrote the report.
_finalize_report_facts() {
    local report="$1"
    local py=""
    if command -v python3 >/dev/null 2>&1; then py="python3"
    elif command -v python >/dev/null 2>&1; then py="python"; fi
    [[ -n "$py" ]] || { echo "error=no-python"; return 0; }
    "$py" -I - "$report" <<'PY' 2>/dev/null || echo "error=python-failed"
import datetime, hashlib, json, sys

TOP = {
    "schema": str, "schema_version": str, "generated_utc": str, "tool": str, "tool_version": str,
    "host": dict, "image_identity": dict, "mode": dict, "checks": list, "residue_items": list,
    "protected_items": list, "cleanup_actions": list, "protected_devices": dict,
    "host_controlled_devices": list, "host_controlled_notes": list, "summary": dict,
    "overall_pass": bool, "canonicalization": str, "evidence_sha256": str,
}
FIELDS = {
    "host": "hostname os_caption os_version os_build os_arch ps_version",
    "image_identity": "vm_name vm_uuid image_id identity_source",
    "mode": "cleanup_applied strict_verify allowlist_used allowlist_entries detection_uncertain",
    "protected_devices": "boot_storage_services active_nic_services detection_uncertain",
    "summary": "categories_total categories_clean categories_residue residue_items protected_items unknown",
}
COUNTS = "present_count residue_count protected_count"

def emit(key, value):
    print(f"{key}={value}")

def refuse(why):
    emit("error", why)
    sys.exit(0)

def require(obj, names, where):
    if not isinstance(obj, dict):
        refuse(f"{where} is not an object")
    for name in names.split():
        if name not in obj:
            refuse(f"{where}.{name} missing")

def counts(obj, names, where):
    for name in names.split():
        if type(obj[name]) is not int or obj[name] < 0:   # a JSON true is also an int here
            refuse(f"{where}.{name} is not a count")

sys.stdout.reconfigure(encoding="utf-8")
try:
    with open(sys.argv[1], encoding="utf-8-sig") as fh:
        d = json.load(fh)
except Exception:
    refuse("not valid JSON")
if not isinstance(d, dict):
    refuse("not a JSON object")
emit("schema", str(d.get("schema")).partition("\n")[0])
if d.get("schema") != "stealthvm.qa-finalize":
    sys.exit(0)
for name, kind in TOP.items():
    if type(d.get(name)) is not kind:
        refuse(f"{name} missing or not of type {kind.__name__}")
if d["schema_version"] != "1.0":
    refuse("unsupported schema_version")
for name, names in FIELDS.items():
    require(d[name], names, name)
identity, summary, checks = d["image_identity"], d["summary"], d["checks"]
counts(summary, FIELDS["summary"], "summary")
for i, check in enumerate(checks):
    require(check, "id category result " + COUNTS, f"checks[{i}]")
    counts(check, COUNTS, f"checks[{i}]")
for name in ("vm_name", "vm_uuid", "image_id"):
    identity[name] = value = "" if identity[name] is None else identity[name]
    if not isinstance(value, str) or any(ord(c) < 32 for c in value):
        refuse(f"image_identity.{name} is not plain text")

rows = [["identity", identity["vm_name"], identity["vm_uuid"], identity["image_id"]]]
rows += [["check"] + [c[k] for k in ("id", "category", "result", "residue_count", "protected_count")] for c in checks]
rows += [["summary"] + [summary[k] for k in FIELDS["summary"].split()]]
text = "\n".join("\x1f".join(map(str, row)) for row in rows)
if hashlib.sha256(text.encode()).hexdigest() != d["evidence_sha256"]:
    refuse("evidence_sha256 does not match the content")
if d["overall_pass"] and (not checks or d["residue_items"] or summary["residue_items"]
                          or summary["categories_residue"] or any(c["residue_count"] for c in checks)):
    refuse("overall_pass contradicts the listed residue")
try:
    made = datetime.datetime.strptime(d["generated_utc"], "%Y-%m-%dT%H:%M:%SZ")
except ValueError:
    refuse("generated_utc is not a UTC time")
age = datetime.datetime.now(datetime.timezone.utc) - made.replace(tzinfo=datetime.timezone.utc)

emit("overall_pass", "true" if d["overall_pass"] else "false")
for name in ("vm_name", "vm_uuid", "image_id"):
    emit(name, identity[name])
emit("generated_utc", d["generated_utc"])
emit("age_hours", "%.3f" % (age.total_seconds() / 3600))
PY
}

require_finalization_report() {
    # Opt-out covers only the report. Domain ownership checks still apply.
    if [[ "${STEALTHVM_QA_FINALIZE_GATE:-1}" == "0" || "${STEALTHVM_ALLOW_UNFINALIZED_IMAGE:-0}" == "1" ]]; then
        log_warn "QA finalization 게이트 비활성 — 클린 이미지 검증 없이 배포합니다 (legacy/manual opt-out)."
        return 0
    fi

    local report="${STEALTHVM_QA_FINALIZE_REPORT:-}"
    [[ -n "$report" ]] || die "QA finalization 게이트 활성인데 STEALTHVM_QA_FINALIZE_REPORT 가 비어 있습니다 — guest/finalize-qa-image.ps1 로 리포트를 생성하거나, legacy 이미지면 STEALTHVM_QA_FINALIZE_GATE=0 으로 opt-out 하세요. OS 를 처음 설치한다면 '07-deploy.sh install <iso>' 를 쓰세요."
    [[ -f "$report" ]] || die "finalization 리포트 없음: $report — guest 에서 finalize-qa-image.ps1 실행 후 host로 복사하세요. OS 를 처음 설치한다면 '07-deploy.sh install <iso>' 를 쓰세요."

    local facts schema overall vm_name vm_uuid image_id generated age err
    facts="$(_finalize_report_facts "$report")"
    err="$(printf '%s\n'     "$facts" | sed -n 's/^error=//p' | head -1)"
    [[ -z "$err" ]] || die "finalization 리포트를 인정할 수 없음($err): $report — guest 에서 finalize-qa-image.ps1 로 다시 만들고 끝까지 복사하세요 (host 에는 python3 가 필요합니다)"
    schema="$(printf '%s\n'    "$facts" | sed -n 's/^schema=//p'       | head -1)"
    overall="$(printf '%s\n'   "$facts" | sed -n 's/^overall_pass=//p' | head -1)"
    vm_name="$(printf '%s\n'   "$facts" | sed -n 's/^vm_name=//p'      | head -1)"
    vm_uuid="$(printf '%s\n'   "$facts" | sed -n 's/^vm_uuid=//p'      | head -1)"
    image_id="$(printf '%s\n'  "$facts" | sed -n 's/^image_id=//p'     | head -1)"
    generated="$(printf '%s\n' "$facts" | sed -n 's/^generated_utc=//p'| head -1)"
    age="$(printf '%s\n'       "$facts" | sed -n 's/^age_hours=//p'    | head -1)"

    [[ "$schema" == "stealthvm.qa-finalize" ]] || die "리포트 스키마 불일치($schema) — StealthVM finalize 리포트가 아닙니다: $report"
    [[ "$overall" == "true" ]] || die "finalization 리포트가 CLEAN 이 아님(overall_pass=$overall) — 잔여물 제거 후 재검증 필요: $report"

    # Staleness (authoritative timestamp travels inside the report).
    local max_age="${STEALTHVM_QA_FINALIZE_MAX_AGE_HOURS:-168}"
    [[ "$max_age" =~ ^[0-9]+([.][0-9]+)?$ ]] || die "STEALTHVM_QA_FINALIZE_MAX_AGE_HOURS='$max_age' — 시간 수를 숫자로 지정하세요"
    [[ -n "$age" ]] || die "리포트 생성시각을 알 수 없음 — 신선도 검증 불가: $report"
    # float compare via awk
    if awk -v a="$age" -v m="$max_age" 'BEGIN{exit !(a>m)}'; then
        die "finalization 리포트가 오래됨(${age}h > ${max_age}h) — 이미지 재-finalize 필요: $report"
    fi
    # Five minutes cover clock drift. A later time would keep the report "fresh" for longer than max_age.
    if awk -v a="$age" 'BEGIN{exit !(a*60 < -5)}'; then
        die "리포트 생성시각이 미래입니다(generated_utc=$generated) — guest 의 시간대와 host·guest 시계를 맞추고 다시 finalize 하세요: $report"
    fi

    # Identity binding: never accept a report from another VM/host.
    [[ -n "$VM_NAME" ]] || die "VM_NAME 비어 있음 — finalization 리포트 바인딩 불가"
    if [[ "${vm_name,,}" != "${VM_NAME,,}" ]]; then
        die "리포트 VM 이름 불일치: 리포트='$vm_name' vs 배포='$VM_NAME' — 다른 VM 의 리포트일 수 있어 거부합니다: $report"
    fi

    local bound=0
    if [[ -n "${SMBIOS_SYS_UUID:-}" && -n "$vm_uuid" ]]; then
        if [[ "${vm_uuid,,}" != "${SMBIOS_SYS_UUID,,}" ]]; then
            die "리포트 VM UUID 불일치: 리포트='$vm_uuid' vs 설정='$SMBIOS_SYS_UUID' — 거부합니다: $report"
        fi
        bound=1
    fi
    if [[ -n "${STEALTHVM_QA_IMAGE_IDENTITY:-}" ]]; then
        if [[ "$image_id" != "${STEALTHVM_QA_IMAGE_IDENTITY}" ]]; then
            die "리포트 image identity 불일치: 리포트='$image_id' vs 설정='${STEALTHVM_QA_IMAGE_IDENTITY}' — 거부합니다: $report"
        fi
        bound=1
    fi
    if [[ "$bound" -eq 0 ]]; then
        # No strong binding token available — fail closed unless explicitly allowed.
        if [[ "${STEALTHVM_QA_ALLOW_NAME_ONLY_BINDING:-0}" == "1" ]]; then
            log_warn "finalization 리포트가 이름(${VM_NAME})만으로 바인딩됨 — UUID/identity 미검증(STEALTHVM_QA_ALLOW_NAME_ONLY_BINDING=1). 더 강한 바인딩 권장(SMBIOS_SYS_UUID 또는 STEALTHVM_QA_IMAGE_IDENTITY)."
        else
            die "finalization 리포트가 VM 이름만 일치하고 UUID/identity 바인딩 토큰이 없습니다 — 다른 VM 리포트 오용 방지를 위해 거부합니다. SMBIOS_SYS_UUID 를 게스트에 -VmUuid 로 전달하거나 STEALTHVM_QA_IMAGE_IDENTITY 를 설정하세요(또는 명시적으로 STEALTHVM_QA_ALLOW_NAME_ONLY_BINDING=1)."
        fi
    fi

    log_ok "QA finalization 게이트 통과 — clean 이미지(리포트 ${generated}, ${age}h, VM='$vm_name'$([[ $bound -eq 1 ]] && echo ', UUID/identity 바인딩됨'))"
}
# <<<STEALTHVM_FINALIZE_GATE_END

# ── 도메인 XML 검사 ─────────────────────────────────────────
# `virsh define` 은 $DOMAIN_XML 파일을, `virsh start` 는 libvirt 에 저장된 정의나 managed save
# 이미지에 든 XML 을 쓴다. 파일이나 설정만 고쳤거나, virsh edit 으로 바꿨거나, 예전 정의가 남아
# 있으면 서로 다르므로 각 명령이 실제로 쓰는 쪽을 검사한다 (M13).
definition=""         # libvirt 가 시작할 정의의 사본
definition_label=""   # 메시지에 적을 출처
read_start_definition() {
    local saved
    local -a dump=(dumpxml --inactive "$VM_NAME")
    definition_label="libvirt 에 저장된 '$VM_NAME' 정의"
    saved="$(sudo virsh list --all --name --with-managed-save)" \
        || die "managed save 목록 조회 실패 — '$VM_NAME' 을 무엇으로 시작할지 몰라 검증 불가"
    if grep -Fxq -- "$VM_NAME" <<< "$saved"; then
        dump=(managedsave-dumpxml "$VM_NAME")
        definition_label="'$VM_NAME' managed save 이미지"
    fi
    definition="$(mktemp "${TMPDIR:-/tmp}/stealthvm-definition.XXXXXX")" || die "임시 파일 생성 실패 — 검증 불가"
    sudo virsh "${dump[@]}" > "$definition" || die "XML 을 읽지 못해 검증 불가 — ${definition_label}"
}

# R23: hidden KVM PV enforcement 가드 (끄는 옵션 없음). 규칙: lib/common.sh stealthvm_pv_enforce_check_xml.
# 복구 절차: docs/pv-msr-enforce-checklist.md.
require_pv_enforce_file() {
    stealthvm_pv_enforce_require_knob
    stealthvm_pv_enforce_check_xml "$DOMAIN_XML" \
        || die "hidden KVM PV enforcement 가드 실패 — define 하지 않음: $DOMAIN_XML. 직접 고치지 말고 06-xml-generate.sh 로 다시 생성하세요."
}

require_pv_enforce_defined() {
    stealthvm_pv_enforce_require_knob
    read_start_definition
    stealthvm_pv_enforce_check_xml "$definition" "$definition_label" \
        || die "hidden KVM PV enforcement 가드 실패 — '$VM_NAME' 을 시작하지 않음 (검사 대상: ${definition_label}). 복구 절차: docs/pv-msr-enforce-checklist.md"
}

# M14: 쓰기와 같은 권한(sudo)으로 경로가 있는지 확인한다: 0 = 있음, 1 = 없음.
# 어느 쪽인지 확인할 수 없으면 중단한다. 볼 수 없는 것을 없는 것으로 보지 않는다.
# 결과는 path_state(present, link, absent)에도 남는다.
path_state=""
root_path_exists() {
    path_state="$(stealthvm_path_state "$1")" || die "$1 이 있는지 확인할 수 없습니다 — sudo 권한과 파일 시스템을 확인하세요"
    [[ "$path_state" != absent ]]
}

# XML 을 현재 설정과 대조한다 (H1). ROLE 에 따라 출력이 다르다.
#   candidate  define 할 파일. PCI 장치가 설정과 정확히 같아야 한다. 디스크를 출력한다.
#   start      시작할 정의. 설정한 PCI 장치가 모두 있어야 한다. virsh edit 으로 더한 장치는 받아들이고,
#              host 가 쓰는지는 check_host_devices 가 본다. 디스크를 출력한다.
#   backup     교체할 정의. 디스크와 장치는 바뀔 수 있다. NVRAM 경로를 출력한다.
#   devices    신원만 확인하고 PCI 장치의 주소를 출력한다.
check_domain_xml() {
    python3 -I - "$1" "$2" "$VM_NAME" "$SMBIOS_SYS_UUID" \
        "${TPM_TYPE:-swtpm}" "${STEALTHVM_TPM_EXTERNAL:-0}" "${STEALTHVM_ALLOW_TPM_PASSTHROUGH:-0}" \
        "GPU_PCI=${GPU_PCI:-}" "GPU_AUDIO_PCI=${GPU_PCI:+${GPU_AUDIO_PCI:-}}" "NVME_PCI=${NVME_PCI:-}" \
        "NIC_PCI=${NIC_PCI:-}" "USB_PCI=${USB_PCI:-}" <<'PY'
import re, sys, uuid, xml.etree.ElementTree as ET
path, role, name, expected, tpm, external, allow, *settings = sys.argv[1:]
root = ET.parse(path).getroot()
if root.tag != "domain" or len(root.findall("name")) != 1 or root.findtext("name") != name:
    sys.exit("domain name mismatch")
if len(root.findall("uuid")) != 1 or uuid.UUID(root.findtext("uuid")) != uuid.UUID(expected):
    sys.exit("domain UUID mismatch")

# <hostdev>, <interface type='hostdev'> and <disk type='nvme'> all name the host device like this.
devices = {"%04x:%02x:%02x.%x" % tuple(int(a.get(k, "0"), 16) for k in ("domain", "bus", "slot", "function"))
           for a in root.findall("devices/*/source/address[@slot]")}
if role == "devices":
    print(*sorted(devices))
    sys.exit(0)

backends = root.findall("devices/tpm/backend")
if tpm == "swtpm" and external == "0":
    owner = "emulator"
elif tpm == "passthrough" and allow == "1":
    owner = "passthrough"
else:
    sys.exit("TPM owner unverified: external or unauthorized backend")
if len(root.findall("devices/tpm")) != 1 or len(backends) != 1 or backends[0].get("type") != owner:
    sys.exit("TPM backend mismatch")
if owner == "passthrough" and backends[0].find("device[@path='/dev/tpm0']") is None:
    sys.exit("TPM device mismatch")

if role == "backup":
    stores = root.findall("os/nvram")
    if stores:
        node = stores[0]
        value = node.text or ""
        if (len(stores) != 1 or node.get("type", "file") != "file" or len(node)
                or not value.startswith("/") or any(ord(c) < 32 for c in value)):
            sys.exit("unsupported NVRAM storage")
        print(value)
    sys.exit(0)

wanted = {}
for setting in settings:
    key, _, addr = setting.partition("=")
    if addr:
        m = re.fullmatch(r"(?:([\da-f]{1,4}):)?([\da-f]{1,2}):([\da-f]{1,2})\.([0-7])", addr.lower(), re.ASCII)
        if not m:
            sys.exit(f"invalid PCI address: {setting}")
        wanted["%04x:%02x:%02x.%x" % tuple(int(part or "0", 16) for part in m.groups())] = key
missing = [f"{wanted[addr]}={addr}" for addr in wanted if addr not in devices]
if missing:
    sys.exit("configured but not in the definition: " + ", ".join(missing))
if role == "candidate" and devices - wanted.keys():
    sys.exit("in the definition but not configured: " + ", ".join(sorted(devices - wanted.keys())))
for disk in root.findall("devices/disk"):
    if disk.get("device", "disk") not in ("cdrom", "floppy"):
        source = disk.find("source")
        print((source is not None and source.get("file")) or f"<{disk.get('type')} disk>")
PY
}

# 설정만 file 디스크와 NVMe 사이에서 바꾸거나 주소만 바꾸면 예전 정의의 디스크에 설치하거나 부팅하게
# 된다. 디스크를 만들고, 정의하고, 시작하기 전에 거부한다 (H1).
check_candidate() {
    local disks want="$DISK_IMAGE"
    [[ -z "${NVME_PCI:-}" ]] || want=""
    disks="$(check_domain_xml "$DOMAIN_XML" candidate)" \
        || die "$DOMAIN_XML 이 현재 설정과 다릅니다 — 06-xml-generate.sh 를 다시 실행하세요"
    [[ "$disks" == "$want" ]] \
        || die "$DOMAIN_XML 의 디스크(${disks:-없음})가 현재 설정(${want:-NVMe $NVME_PCI})과 다릅니다 — 06-xml-generate.sh 를 다시 실행하세요"
}

check_start_definition() {
    local disks has=0 want=1
    if (( ! installing )) && grep -Fq -- "$INSTALL_MARK" "$definition"; then
        die "${definition_label}는 최초 설치용입니다 — '07-deploy.sh all' 로 최종 정의를 적용하세요"
    fi
    disks="$(check_domain_xml "$definition" start)" \
        || die "${definition_label}가 현재 설정과 다릅니다 — 06-xml-generate.sh 와 07-deploy.sh all 로 다시 적용하세요"
    if grep -Fxq -- "$DISK_IMAGE" <<< "$disks"; then has=1; fi
    [[ -z "${NVME_PCI:-}" ]] || want=0
    (( has == want )) \
        || die "${definition_label}의 디스크(${disks:-없음})가 현재 설정과 다릅니다 — 06-xml-generate.sh 와 07-deploy.sh all 로 다시 적용하세요"
}

# H2: managed='yes' 라서 VM 을 시작하면 libvirt 가 PCI 장치를 host 에서 떼어 낸다. 주소나 host 상태는
# 02 와 06 을 실행한 뒤에도 바뀌므로 인자로 받은 XML 의 장치를 02 와 같은 검사로 다시 확인한다.
check_host_devices() {
    local devices rc=0
    devices="$(check_domain_xml "$1" devices)" || die "XML 에서 passthrough 장치를 읽을 수 없습니다: $1"
    [[ -n "$devices" ]] || return 0
    # shellcheck disable=SC2086  # 공백으로 나눈 PCI 주소
    check_vfio_devices $devices || rc=$?
    case "$rc" in
        0) ;;
        3) die "IOMMU 그룹이 없습니다 — BIOS 와 커널에서 IOMMU 를 켜야 합니다 (modules/02-iommu-vfio.sh)" ;;
        *) die "passthrough 장치를 넘길 수 없습니다 — 배포 차단" ;;
    esac
}

# 이름 조회 실패를 "도메인 없음"으로 해석하지 않는다. 기존 도메인은
# 비활성 정의와 실제 파일 기반 NVRAM을 모두 확보한 뒤에만 재정의한다.
existing_domain() {
    local names ids state current
    names="$(sudo virsh list --all --name)" || die "도메인 목록 조회 실패"
    ids="$(sudo virsh list --all --uuid)" || die "UUID 목록 조회 실패"
    if [[ $'\n'"$names"$'\n' == *$'\n'"$VM_NAME"$'\n'* ]]; then
        current="$(sudo virsh domuuid "$VM_NAME")" || die "도메인 UUID 조회 실패"
        [[ "${current,,}" == "${SMBIOS_SYS_UUID,,}" ]] || die "동명 도메인 UUID 충돌"
        state="$(sudo env LC_ALL=C virsh domstate "$VM_NAME")" || die "도메인 상태 조회 실패"
        [[ "$state" == "shut off" ]] || die "비활성 도메인만 허용: $state"
        return 0
    fi
    if [[ $'\n'"${ids,,}"$'\n' == *$'\n'"${SMBIOS_SYS_UUID,,}"$'\n'* ]]; then
        die "다른 도메인에서 UUID 사용 중"
    fi
    return 1
}

backup_domain() {
    local bdir vars_fd
    sudo mkdir -p /opt/stealthvm/backups || die "백업 루트 생성 실패"
    bdir="$(sudo mktemp -d "/opt/stealthvm/backups/${VM_NAME}.XXXXXXXX")" || die "백업 디렉터리 생성 실패"
    if ! sudo virsh dumpxml --inactive "$VM_NAME" | sudo tee "$bdir/domain.xml" >/dev/null; then
        die "비활성 정의 백업 실패: $bdir"
    fi
    local copy
    copy="$(mktemp)" || die "백업 확인용 파일 생성 실패"
    if ! sudo cat "$bdir/domain.xml" >"$copy" || ! vars_fd="$(check_domain_xml "$copy" backup)"; then
        rm -f "$copy"
        die "기존 정의/저장소 확인 실패: $bdir"
    fi
    rm -f "$copy"
    local requested
    requested="$(check_domain_xml "$DOMAIN_XML" backup)" || die "후보 NVRAM 경로 확인 실패"
    [[ "$vars_fd" == "$requested" ]] || die "기존 NVRAM 경로 변경 거부"
    if [[ -n "$vars_fd" ]]; then
        if root_path_exists "$vars_fd"; then
            sudo test -s "$vars_fd" && sudo test -f "$vars_fd" &&
                sudo cp -p -- "$vars_fd" "$bdir/nvram.fd" &&
                sudo cmp -s -- "$vars_fd" "$bdir/nvram.fd" || die "NVRAM 사본 확인 실패: $bdir"
        else
            # NVRAM 파일은 libvirt 가 첫 시작 때 만든다.
            log_warn "NVRAM 파일이 없습니다: $vars_fd — 시작한 적 없는 도메인으로 보고 정의만 백업합니다"
        fi
    fi
    log_info "비활성 정의 백업 완료: $bdir"
}

# ── 최초 설치 (M-25) ────────────────────────────────────────
# finalize 리포트는 설치가 끝난 guest 에서만 만들 수 있다. 'install <iso>' 는 리포트 없이
# 진행하는 대신 아직 배포하지 않은 VM 에만 허용한다. 설치용 정의에는 표시를 남기고,
# 'start' 는 그 정의를 거부한다. 설치와 finalize 뒤에는 'all' 이 06 의 XML 로 바꾼다.
INSTALL_MARK="<stealthvm:phase>install</stealthvm:phase>"
installing=0
install_file=""

# 06 의 XML 에 설치에 필요한 것만 더한다: SATA CD, CD 우선 부팅, 설치 표시. GPU 를 넘기지
# 않으면 화면이 없으므로 localhost VNC 와 VGA 도 넣는다. VGA 는 고정 슬롯(00:10.0)이라
# 나중에 빠져도 libvirt 가 정하는 다른 장치의 PCI 주소는 그대로다.
install_xml() {
    python3 -I - "$DOMAIN_XML" "$1" "$INSTALL_MARK" "${GPU_PCI:+gpu}" <<'PY'
import sys
from xml.sax.saxutils import quoteattr
path, iso, mark, gpu = sys.argv[1:]
with open(path, encoding="utf-8") as f:
    text = f.read()
devices = f"""    <disk type='file' device='cdrom'>
      <driver name='qemu' type='raw'/>
      <source file={quoteattr(iso)}/>
      <target dev='sdb' bus='sata'/>
      <readonly/>
    </disk>
"""
if not gpu:
    devices += """    <input type='tablet' bus='usb'/>
    <graphics type='vnc' port='-1' autoport='yes' listen='127.0.0.1'/>
    <video>
      <model type='vga' primary='yes'/>
      <address type='pci' domain='0x0000' bus='0x00' slot='0x10' function='0x0'/>
    </video>
"""
for line, new in (("    </stealthvm:config>\n", f"      {mark}\n"),
                  ("    <boot dev='hd'/>\n", "    <boot dev='cdrom'/>\n"),
                  ("  </devices>\n", devices)):
    if text.count(line) != 1:
        sys.exit(f"unexpected domain XML, need one line: {line.strip()}")
    text = text.replace(line, new + line)
sys.stdout.buffer.write(text.encode("utf-8"))
PY
}

prepare_install() {
    [[ -f "$DOMAIN_XML" ]] || die "도메인 XML 없음: $DOMAIN_XML — 06-xml-generate.sh 를 먼저 실행하세요"
    installing=1
    install_file="$(mktemp "${TMPDIR:-/tmp}/stealthvm-install.XXXXXX")" || die "임시 파일 생성 실패"
    install_xml "$1" > "$install_file" || die "설치용 XML 생성 실패"
    DOMAIN_XML="$install_file"
}

# 설치는 디스크에 새로 쓴다. 이어서 하는 설치라도 그 설치의 정의에 없던 디스크 파일은 쓰지 않는다.
require_first_install() {
    local stored=""
    if (( was_defined )); then
        stored="$(sudo virsh dumpxml --inactive "$VM_NAME")" || die "저장된 정의 조회 실패"
        [[ "$stored" == *"$INSTALL_MARK"* ]] \
            || die "'$VM_NAME' 은 이미 배포한 도메인입니다 — install 은 최초 설치에만 쓸 수 있습니다"
    fi
    if [[ -z "${NVME_PCI:-}" && "$stored" != *"<source file='$DISK_IMAGE'"* ]] && root_path_exists "$DISK_IMAGE"; then
        die "디스크가 이미 있습니다: $DISK_IMAGE — 다시 설치하려면 먼저 직접 옮기거나 지우세요"
    fi
}

was_defined=0
preflight_domain() {
    [[ "$VM_NAME" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]*$ ]] || die "안전하지 않은 VM_NAME"
    [[ -f "$DOMAIN_XML" ]] || die "도메인 XML 없음: $DOMAIN_XML"
    require_sgx_ready "$DOMAIN_XML"
    require_pv_enforce_file
    check_candidate
    virt-xml-validate "$DOMAIN_XML" domain || die "후보 XML 스키마 확인 실패"
    [[ "$1" == disk ]] || check_host_devices "$DOMAIN_XML"
    if existing_domain; then was_defined=1; fi
    if (( installing )); then require_first_install; fi
    if (( was_defined )); then
        local saved
        saved="$(sudo virsh list --all --name --with-managed-save)" || die "managed save 조회 실패"
        if grep -Fxq -- "$VM_NAME" <<<"$saved"; then die "managed save 보유 도메인 재정의 거부"; fi
        [[ "$1" == disk ]] || backup_domain
    fi
}

# 새 디스크는 같은 디렉터리에 완성하고 기존 경로를 덮어쓰지 않는다.
# 정의가 존재하거나 조회가 불확실하면 참조 중일 수 있으므로 삭제하지 않는다.
disk_stage=""
disk_committed=0
cleanup() {
    local rc=$? names ids
    trap - EXIT
    rm -f -- ${install_file:+"$install_file"} ${definition:+"$definition"}
    if [[ -n "$disk_stage" ]]; then
        if (( rc != 0 && disk_committed == 0 )) && sudo test "$disk_stage" -ef "$DISK_IMAGE"; then
            if names="$(sudo virsh list --all --name)" && ids="$(sudo virsh list --all --uuid)" &&
               [[ $'\n'"$names"$'\n' != *$'\n'"$VM_NAME"$'\n'* &&
                  $'\n'"${ids,,}"$'\n' != *$'\n'"${SMBIOS_SYS_UUID,,}"$'\n'* ]]; then
                sudo rm -f -- "$DISK_IMAGE" || log_err "신규 디스크 회수 실패: $DISK_IMAGE"
            else
                log_warn "도메인 정의 확인 필요 — 디스크 보존: $DISK_IMAGE"
            fi
        fi
        sudo rm -f -- "$disk_stage" || { log_err "임시 디스크 회수 실패"; rc=1; }
    fi
    exit "$rc"
}

# QEMU 실행 계정을 "사용자:그룹"으로 출력한다. 배포판마다 다르므로(Debian 계열
# libvirt-qemu, Fedora 계열 qemu) libvirt 가 보고한 값, qemu.conf, 있는 계정 순으로 찾는다.
qemu_account() {
    local caps conf user group
    caps="$(sudo virsh capabilities)" || caps=""
    # <secmodel><model>dac</model> … <baselabel type='kvm'>+64055:+108</baselabel>
    user="$(awk '/<model>/ { dac = ($0 ~ /<model>dac</) }
        dac && match($0, /type=.kvm.>\+[0-9]+:\+[0-9]+</) {
            s = substr($0, RSTART, RLENGTH); gsub(/[^0-9:]/, "", s); print s; exit }' <<< "$caps")"
    if [[ -n "$user" ]]; then
        printf '%s\n' "$user"
        return 0
    fi
    conf="$(sudo cat /etc/libvirt/qemu.conf)" || conf=""
    user="$(sed -n 's/^[[:space:]]*user[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' <<< "$conf" | tail -1)"
    group="$(sed -n 's/^[[:space:]]*group[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' <<< "$conf" | tail -1)"
    for user in ${user:-libvirt-qemu qemu}; do
        id "$user" >/dev/null 2>&1 || continue
        printf '%s:%s\n' "$user" "${group:-$(id -gn "$user")}"
        return 0
    done
    return 1
}

create_disk() {
    [[ -z "${NVME_PCI:-}" ]] || return 0
    if root_path_exists "$DISK_IMAGE"; then
        [[ "$path_state" != link ]] || die "디스크 심볼릭 링크 거부: $DISK_IMAGE"
        sudo test -f "$DISK_IMAGE" || die "디스크 경로가 일반 파일이 아닙니다: $DISK_IMAGE"
        log_info "기존 디스크 유지: $DISK_IMAGE"
        return 0
    fi
    (( was_defined == 0 )) || die "기존 도메인의 디스크 누락 — 자동 재생성 거부"
    local size="${STEALTHVM_DISK_SIZE:-128G}" owner
    [[ "$size" =~ ^[1-9][0-9]*[MGT]$ ]] || die "STEALTHVM_DISK_SIZE='$size' — <정수>M, G 또는 T 로 지정하세요 (예: 128G)"
    owner="$(qemu_account)" || die "QEMU 실행 계정을 찾을 수 없습니다 — /etc/libvirt/qemu.conf 에 user 와 group 을 지정하세요"
    disk_stage="$(sudo mktemp "${DISK_IMAGE}.XXXXXXXX")" || die "임시 디스크 생성 실패"
    sudo qemu-img create -f qcow2 -o preallocation=metadata "$disk_stage" "$size" || die "이미지 생성 실패"
    sudo chown "$owner" "$disk_stage" || die "이미지 소유자 설정 실패"
    sudo ln -T -- "$disk_stage" "$DISK_IMAGE" || die "이미지 경로 충돌"
    log_ok "디스크 생성 완료: $DISK_IMAGE ($size, 소유자 $owner)"
}

# ── R23: SGX 배포 게이트 ────────────────────────────────────
# 인자로 받은 XML 이 현재 SGX_MODE 로 생성됐는지, passthrough 면 host 와 libvirt 가 지금도 지원하는지
# 확인한다. 디스크를 만들기 전에는 06 의 파일로, 시작하기 전에는 시작할 정의로 부른다.
SGX_HOST_READY=""   # host 검사를 통과한 에뮬레이터
require_sgx_ready() {
    local file="$1" label="${2:-$1}"
    if ! declare -F stealthvm_sgx_mode >/dev/null 2>&1; then
        [[ "${SGX_MODE:-off}" == "off" ]] || die "lib/sgx-policy.sh 가 없어 SGX_MODE='${SGX_MODE}' 를 검증할 수 없음"
        return 0
    fi

    local mode state emulator caps rc=0
    mode="$(stealthvm_sgx_mode)" || die "SGX_MODE 값 오류 — 배포 차단"
    state="$(stealthvm_sgx_xml_state "$file")" || state="missing"
    case "$mode:$state" in
        off:hidden|off:missing) ;;
        off:none)
            if stealthvm_sgx_host_has_flag sgx; then
                log_warn "XML 이 host 의 SGX CPUID 를 숨기지 않음 — 06-xml-generate.sh 를 다시 실행하세요"
            fi
            ;;
        passthrough:passthrough)
            emulator="$(sed -n 's|^ *<emulator>\(.*\)</emulator>.*|\1|p' "$file")"
            [[ -z "$emulator" || "$SGX_HOST_READY" != "$emulator" ]] || return 0
            stealthvm_sgx_host_preflight || rc=$?
            case "$rc" in
                0) ;;
                2) die "INCOMPLETE: host 의 SGX 지원을 확인할 수 없음 — 배포 차단" ;;
                *) die "host 가 SGX passthrough 를 지원하지 않음 — 배포 차단" ;;
            esac
            # libvirt 는 QEMU 를 자기 실행 계정으로 probe 하므로, 그 계정이 /dev/sgx_vepc 를
            # 열 수 없으면 host 검사를 통과해도 sgx-epc 를 미지원으로 판단한다.
            caps="$(sudo virsh domcapabilities --virttype kvm --emulatorbin "$emulator")" \
                || die "virsh domcapabilities 실패 — libvirt 의 SGX 지원을 확인할 수 없음"
            [[ "$caps" == *"<sgx supported='yes'>"* ]] \
                || die "libvirt 가 '$emulator' 의 SGX EPC 를 지원하지 않음으로 보고함 — QEMU 실행 계정의 /dev/sgx_vepc 권한과 libvirt capabilities 캐시를 확인하세요 (docs/sgx-passthrough.md)"
            ;;
        *)
            die "도메인 XML(SGX=$state)과 SGX_MODE=$mode 불일치 — 06-xml-generate.sh 로 다시 생성해 배포하세요: $label"
            ;;
    esac
    SGX_HOST_READY="${emulator:-}"
}

define_vm() {
    require_pv_enforce_file
    check_candidate
    local present=0
    if existing_domain; then present=1; fi
    (( present == was_defined )) || die "검사 중 도메인 변경 감지"
    sudo virsh define --validate "$DOMAIN_XML" || die "VM 정의 실패 — 기존 정의 및 백업 확인 필요"
    disk_committed=1
    log_ok "VM 정의 완료: $VM_NAME"
}

# 실행 중인 libvirt 데몬을 다시 시작한다. 실행 중인 VM 은 멈추지 않는다.
restart_libvirt() {
    local unit
    for unit in virtqemud libvirtd; do
        if systemctl is-active --quiet "$unit"; then
            sudo systemctl restart "$unit" || die "$unit 재시작 실패 — 훅은 설치했지만 아직 적용되지 않았습니다"
            return 0
        fi
    done
    log_info "실행 중인 libvirt 데몬이 없습니다 — 다음에 시작할 때 훅을 읽습니다"
}

# 'hook' 동작으로만 설치하며 'all' 은 설치하지 않는다. 이 훅은 기존 관리자 훅을 이어
# 부를 뿐 host 설정을 바꾸지 않는다.
setup_hook() {
    log_step "libvirt QEMU 훅 설정"

    local hook_dir="/etc/libvirt/hooks"
    local hook="$hook_dir/qemu"
    local preserved="$hook_dir/qemu.stealthvm-preserved"
    local stage text active=0 path
    sudo mkdir -p "$hook_dir"
    for path in "$hook" "$preserved"; do
        if root_path_exists "$path" && [[ "$path_state" == link ]]; then die "훅 심볼릭 링크 교체 거부: $path"; fi
    done

    # AR-05: (a) preserve a pre-existing non-StealthVM hook once and chain-invoke
    # it, so admin automation keeps running for all guests exactly as before, and
    # (b) gate the StealthVM actions on GUEST_NAME == our VM_NAME. Re-running
    # replaces only our own hook.
    # H-08: every check below runs with sudo, like the write. Where /etc/libvirt
    # is 0700 the calling user cannot see an existing hook at all.
    if root_path_exists "$hook"; then
        if sudo test -x "$hook"; then active=1; fi
        text="$(sudo cat -- "$hook" | tr -d '\0')" || die "기존 훅을 읽을 수 없음 — 덮어쓰지 않음: $hook"
        if [[ "$text" != *"StealthVM libvirt QEMU 훅"* ]]; then
            if root_path_exists "$preserved"; then
                sudo cmp -s -- "$hook" "$preserved" || die "기존 관리자 훅이 보존본과 다름 — 덮어쓰기 거부"
            else
                sudo cp -p -- "$hook" "$preserved" && sudo cmp -s -- "$hook" "$preserved" \
                    || die "기존 관리자 훅을 보존하지 못함 — 덮어쓰지 않음: $hook"
                log_warn "기존 관리자 훅 보존: $preserved (새 훅이 그대로 체인 호출)"
            fi
        fi
    fi

    # The name for (b) is baked in here, where stealthvm.conf is already
    # resolved. The hook used to source /opt/stealthvm/stealthvm.conf for it, but
    # nothing installs that file, so the name stayed empty and the gate let every
    # guest through. %q keeps any name a single literal word in the hook.
    local vm_name_q
    printf -v vm_name_q '%q' "$VM_NAME"
    [[ -n "$VM_NAME" ]] || log_warn "VM_NAME 이 비어 있음 — 훅은 기존 관리자 훅만 호출하고 StealthVM 동작은 어떤 VM 에도 하지 않습니다. stealthvm.conf 의 VM_NAME 설정 후 다시 실행하세요."

    # 같은 디렉터리에서 완성한 뒤 바꿔, 중간에 실패해도 기존 훅이 남게 한다.
    stage="$(sudo mktemp "$hook_dir/.qemu.XXXXXXXX")" || die "임시 훅 생성 실패"
    if ! sudo tee "$stage" >/dev/null <<HOOKSCRIPT
#!/usr/bin/env bash
# StealthVM libvirt QEMU 훅
# AR-05: 기존 관리자 훅을 체인 호출하고, StealthVM 동작은 대상 VM 에만 적용.

GUEST_NAME="\$1"
ACTION="\$2"

# 대상 VM: 훅 생성 시점의 VM_NAME. 이름을 바꾸면 '07-deploy.sh hook' 재실행.
VM_NAME=${vm_name_q}

# 보존된 기존 관리자 훅을 먼저, 모든 게스트 대상으로 원래대로 호출.
PRESERVED="${preserved}"
if [[ -x "\$PRESERVED" ]]; then
    "\$PRESERVED" "\$@" || exit \$?
fi

# StealthVM 동작은 이 도구가 관리하는 VM 에 한정 (이웃 VM 부작용 방지).
# 대상 이름이 비어 있으면 어떤 게스트도 대상이 아니다 (fail closed).
if [[ -z "\$VM_NAME" || "\$GUEST_NAME" != "\$VM_NAME" ]]; then
    exit 0
fi

# TPM 수명주기는 libvirt가 관리한다. 훅은 호스트 정책이나 프로세스를 변경하지 않는다.
exit 0
HOOKSCRIPT
    then
        sudo rm -f -- "$stage"
        die "훅 작성 실패 — 기존 훅은 그대로입니다"
    fi
    if (( active )) && sudo cmp -s -- "$stage" "$hook"; then
        sudo rm -f -- "$stage"
        log_ok "QEMU 훅이 이미 최신입니다"
        return 0
    fi
    if ! sudo chmod 0755 "$stage" || ! sudo mv -fT -- "$stage" "$hook"; then
        sudo rm -f -- "$stage"
        die "훅 설치 실패 — 기존 훅은 그대로입니다"
    fi
    # libvirt 는 시작할 때만 훅이 있는지 확인한다. 이미 쓰던 훅은 내용만 바뀌므로 그대로 둔다.
    if (( ! active )); then restart_libvirt; fi
    log_ok "QEMU 훅 설치 완료 (대상 VM 한정, 기존 훅 보존·체인)"
}

attach_windows_iso() {
    log_step "Windows ISO 연결: $1"
    sudo virsh attach-disk "$VM_NAME" "$1" sdb --targetbus sata \
        --type cdrom --mode readonly --config || die "ISO 연결 실패: $1"
    log_ok "ISO 연결 완료"
}

check_legacy_hook() {
    local hook=/etc/libvirt/hooks/qemu text
    root_path_exists "$hook" || return 0
    text="$(sudo cat "$hook")" || die "libvirt 훅을 읽을 수 없습니다: $hook"
    if [[ "$text" == *StealthVM* ]] && grep -Eq 'start-swtpm|pkill|cpupower' <<< "$text"; then
        die "기존 전역 변경 훅 감지 — 관리자 검토 전 시작 금지"
    fi
}

# 시작할 때 쓰일 정의 하나로 모든 검사를 하고, host 장치는 시작하기 바로 전에 본다. define 한 뒤에도
# 정의와 host 의 상태는 바뀐다.
start_vm() {
    check_legacy_hook
    log_step "VM 시작: $VM_NAME"
    require_pv_enforce_defined
    check_start_definition
    require_sgx_ready "$definition" "$definition_label"
    check_host_devices "$definition"
    sudo virsh start "$VM_NAME" || die "VM 시작 실패 — 정의와 디스크 보존"

    # virsh start can return while QEMU is still paused for VFIO/GPU setup.
    # Poll instead of checking once. LC_ALL must be set after sudo: sudo's
    # default env_reset removes it, and virsh then localizes "State: running".
    local state="" i
    for i in {1..60}; do
        state="$(sudo env LC_ALL=C virsh dominfo "$VM_NAME" 2>/dev/null)" || state=""
        grep -q '^State:[[:space:]]*running' <<<"$state" && break
        sleep 0.5
    done
    if grep -q '^State:[[:space:]]*running' <<<"$state"; then
        log_ok "VM 실행 중!"
        if (( installing )); then
            [[ -n "${GPU_PCI:-}" ]] || log_info "설치 화면: sudo virsh domdisplay $VM_NAME (host 의 localhost VNC)"
            log_info "설치 중 VM 이 꺼지면 같은 install 명령을 다시 실행하세요"
            log_info "설치 뒤: guest 에서 finalize-qa-image.ps1 실행 → 리포트를 host 로 복사 → VM 종료 → 07-deploy.sh all"
        elif [[ "${LOOKING_GLASS:-false}" == "true" ]]; then
            log_info "화면: looking-glass-client"
        fi
    else
        log_err "VM 시작 후 30초 안에 실행 중으로 확인되지 않음 — 'sudo virsh dominfo $VM_NAME'와 libvirt/QEMU 로그 확인"
        return 1   # AR-51: propagate failure instead of returning 0 (false success)
    fi
}

usage() {
    cat >&2 <<EOF
사용법: $0 [all [iso] | disk | define | start | iso <iso> | install <iso> | hook]
  all      finalize 리포트를 확인하고 06 의 XML 로 정의한 뒤 시작한다 (기본값)
  install  OS 최초 설치. 리포트 없이 ISO 로 부팅하며, 아직 배포하지 않은 VM 에만 쓸 수 있다
  hook     libvirt QEMU 훅 설치 (선택 사항, all 은 설치하지 않는다)
EOF
    exit 2
}

main() {
    local action="${1:-all}"
    local iso="${2:-}"

    if [[ -n "$iso" ]]; then
        [[ -f "$iso" ]] || die "ISO 파일 없음: $iso"
        iso="$(realpath -- "$iso")" || die "ISO 경로 확인 실패"
    fi
    trap cleanup EXIT
    case "$action" in   # UUID 는 06 이 정해 저장한 값을 쓴다 (M11)
        all|install|disk|define|start|iso) stealthvm_resolve_vm_uuid ;;
    esac
    case "$action" in
        all)
            require_finalization_report
            preflight_domain all
            check_legacy_hook
            create_disk
            define_vm
            if [[ -n "$iso" ]]; then attach_windows_iso "$iso"; fi
            start_vm
            ;;
        install)
            [[ -n "$iso" ]] || usage
            prepare_install "$iso"
            preflight_domain install
            check_legacy_hook
            create_disk
            define_vm
            start_vm
            ;;
        disk)    require_finalization_report; preflight_domain disk; create_disk ;;
        define)  require_finalization_report; preflight_domain define; define_vm ;;
        hook)    setup_hook ;;
        start)   require_finalization_report; start_vm ;;
        iso)
            [[ -n "$iso" ]] || usage
            require_finalization_report
            require_pv_enforce_defined
            check_start_definition
            attach_windows_iso "$iso"
            ;;
        *) usage ;;
    esac
}

main "$@"
