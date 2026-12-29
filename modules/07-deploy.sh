#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════
#  모듈 07: VM 배포 (디스크 생성 + 정의 + 시작)
# ═══════════════════════════════════════════════════════════════
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$SCRIPT_DIR/lib/common.sh"
load_config "$SCRIPT_DIR/stealthvm.conf"

DOMAIN_XML="/opt/stealthvm/${VM_NAME}.xml"

# ── R23: QA 이미지 finalization 게이트 (default-on) ─────────────────────────
# A normal QA deployment REQUIRES a clean guest finalization report produced by
# guest/finalize-qa-image.ps1 (cleanup applied + strict residue verify passed).
# The gate refuses to deploy when the configured report is missing, stale, not
# clean, or bound to a DIFFERENT VM/host — so a report from another VM can never
# be silently accepted. Opt-out for legacy/manual images is explicit and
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

# >>>STEALTHVM_FINALIZE_GATE_BEGIN (tests/check-guest-finalize-pipeline.sh sources this block)
# Emit KEY=VALUE facts parsed from a finalize report (always exits 0; errors are
# reported as error=... lines so `set -e` never aborts the caller).
_finalize_report_facts() {
    local report="$1"
    local py=""
    if command -v python3 >/dev/null 2>&1; then py="python3"
    elif command -v python >/dev/null 2>&1; then py="python"; fi
    [[ -n "$py" ]] || { echo "error=no-python"; return 0; }
    "$py" -I -c '
import json,sys,datetime
p=sys.argv[1]
def emit(k,v): print("%s=%s"%(k,v))
try:
    with open(p,encoding="utf-8") as fh: d=json.load(fh)
except Exception:
    emit("error","parse"); sys.exit(0)
if not isinstance(d,dict): emit("error","notobj"); sys.exit(0)
emit("schema", d.get("schema",""))
emit("overall_pass", str(d.get("overall_pass",False)).lower())
ii=d.get("image_identity",{}) or {}
emit("vm_name", ii.get("vm_name",""))
emit("vm_uuid", ii.get("vm_uuid",""))
emit("image_id", ii.get("image_id",""))
g=d.get("generated_utc","")
emit("generated_utc", g)
try:
    gt=datetime.datetime.strptime(g,"%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=datetime.timezone.utc)
    age=(datetime.datetime.now(datetime.timezone.utc)-gt).total_seconds()/3600.0
    emit("age_hours", "%.3f"%age)
except Exception:
    emit("age_hours","-1")
' "$report" 2>/dev/null || echo "error=python-failed"
}

require_finalization_report() {
    # Opt-out covers only the report. Domain ownership checks still apply.
    if [[ "${STEALTHVM_QA_FINALIZE_GATE:-1}" == "0" || "${STEALTHVM_ALLOW_UNFINALIZED_IMAGE:-0}" == "1" ]]; then
        log_warn "QA finalization 게이트 비활성 — 클린 이미지 검증 없이 배포합니다 (legacy/manual opt-out)."
        return 0
    fi

    local report="${STEALTHVM_QA_FINALIZE_REPORT:-}"
    [[ -n "$report" ]] || die "QA finalization 게이트 활성인데 STEALTHVM_QA_FINALIZE_REPORT 가 비어 있습니다 — guest/finalize-qa-image.ps1 로 리포트를 생성하거나, legacy 이미지면 STEALTHVM_QA_FINALIZE_GATE=0 으로 opt-out 하세요."
    [[ -f "$report" ]] || die "finalization 리포트 없음: $report — guest 에서 finalize-qa-image.ps1 실행 후 호스트로 복사하세요."

    local facts schema overall vm_name vm_uuid image_id generated age err
    facts="$(_finalize_report_facts "$report")"
    err="$(printf '%s\n'     "$facts" | sed -n 's/^error=//p' | head -1)"
    [[ -z "$err" ]] || die "finalization 리포트 파싱 실패($err): $report (python3 필요 또는 JSON 손상)"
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
    if [[ "$age" == "-1" || -z "$age" ]]; then
        die "리포트 생성시각 파싱 실패(generated_utc=$generated) — 신선도 검증 불가: $report"
    fi
    # float compare via awk
    if awk -v a="$age" -v m="$max_age" 'BEGIN{exit !(a>m)}'; then
        die "finalization 리포트가 오래됨(${age}h > ${max_age}h) — 이미지 재-finalize 필요: $report"
    fi
    if awk -v a="$age" 'BEGIN{exit !(a<-0.05)}'; then
        log_warn "리포트 생성시각이 미래($generated) — 호스트/게스트 시계 확인"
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

# ── R23: hidden KVM PV enforcement 가드 (끄는 옵션 없음) ────────────────────
# `virsh define` 은 $DOMAIN_XML 파일을, `virsh start` 는 libvirt 에 저장된 정의를
# 쓴다. 파일만 고쳤거나, virsh edit 으로 바꿨거나, 예전 정의가 남아 있으면 둘이
# 다르므로 각 명령이 실제로 쓰는 쪽을 검사한다. 규칙: lib/common.sh
# stealthvm_pv_enforce_check_xml. 복구 절차: docs/pv-msr-enforce-checklist.md.
require_pv_enforce_file() {
    stealthvm_pv_enforce_require_knob
    stealthvm_pv_enforce_check_xml "$DOMAIN_XML" \
        || die "hidden KVM PV enforcement 가드 실패 — define 하지 않음: $DOMAIN_XML. 직접 고치지 말고 06-xml-generate.sh 로 다시 생성하세요."
}

require_pv_enforce_defined() {
    stealthvm_pv_enforce_require_knob
    local live saved label="libvirt 에 저장된 '$VM_NAME' 정의" rc=0
    local -a dump=(dumpxml --inactive "$VM_NAME")
    # managed save 이미지가 있으면 virsh start 는 저장된 정의가 아니라 이미지에
    # 들어 있는 XML 로 복원한다.
    saved="$(sudo virsh list --all --name --with-managed-save)" \
        || die "managed save 목록 조회 실패 — PV enforce 검증 불가, '$VM_NAME' 을 시작하지 않음"
    if grep -Fxq -- "$VM_NAME" <<< "$saved"; then
        dump=(managedsave-dumpxml "$VM_NAME")
        label="'$VM_NAME' managed save 이미지"
    fi
    live="$(mktemp "${TMPDIR:-/tmp}/stealthvm-pv-enforce.XXXXXX")" || die "임시 파일 생성 실패 — PV enforce 검증 불가"
    if sudo virsh "${dump[@]}" > "$live"; then
        stealthvm_pv_enforce_check_xml "$live" "$label" || rc=$?
        if (( rc == 0 )); then check_domain_xml "$live" active || rc=$?; fi
    else
        rc=2
        log_err "PV enforce 가드: XML 을 읽지 못해 검증 불가 — ${label}"
    fi
    rm -f "$live"
    (( rc == 0 )) || die "hidden KVM PV enforcement 가드 실패 — '$VM_NAME' 을 시작하지 않음 (검사 대상: ${label}). 복구 절차: docs/pv-msr-enforce-checklist.md"
}

# 이름 조회 실패를 "도메인 없음"으로 해석하지 않는다. 기존 도메인은
# 비활성 정의와 실제 파일 기반 NVRAM을 모두 확보한 뒤에만 재정의한다.
check_domain_xml() {
    local xml="$1" role="$2"
    [[ "${SMBIOS_SYS_UUID:-}" =~ ^[a-fA-F0-9]{8}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{12}$ ]] || return 1
    python3 -I - "$xml" "$role" "$VM_NAME" "${SMBIOS_SYS_UUID:-}" "${NVME_PCI:-}" \
        "${TPM_TYPE:-swtpm}" "${STEALTHVM_TPM_EXTERNAL:-0}" "${STEALTHVM_ALLOW_TPM_PASSTHROUGH:-0}" <<'PY'
import sys, uuid, xml.etree.ElementTree as ET
path, role, name, expected, nvme, tpm, external, allow = sys.argv[1:]
root = ET.parse(path).getroot()
if root.tag != "domain" or len(root.findall("name")) != 1 or root.findtext("name") != name:
    sys.exit("domain name mismatch")
if len(root.findall("uuid")) != 1 or uuid.UUID(root.findtext("uuid")) != uuid.UUID(expected):
    sys.exit("domain UUID mismatch")
if role == "candidate" and not nvme:
    disks = root.findall("devices/disk[@device='disk']/source")
    if len(disks) != 1 or not disks[0].get("file"):
        sys.exit("configured disk path mismatch")
    print(disks[0].get("file"))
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
devices = root.findall("devices/tpm")
backends = root.findall("devices/tpm/backend")
if tpm == "swtpm" and external == "0":
    owner = "emulator"
elif tpm == "passthrough" and allow == "1":
    owner = "passthrough"
else:
    sys.exit("TPM owner unverified: external or unauthorized backend")
if len(devices) != 1 or len(backends) != 1 or backends[0].get("type") != owner:
    sys.exit("TPM backend mismatch")
if owner == "passthrough" and backends[0].find("device[@path='/dev/tpm0']") is None:
    sys.exit("TPM device mismatch")
PY
}

check_candidate() {
    local image
    image="$(check_domain_xml "$DOMAIN_XML" candidate)" || die "후보 XML 식별자 또는 TPM 소유권 오류"
    [[ -n "${NVME_PCI:-}" || "$image" == "/var/lib/libvirt/images/${VM_NAME}.qcow2" ]] || die "디스크 경로 불일치"
}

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
    if ! sudo cat "$bdir/domain.xml" >"$copy" || ! check_domain_xml "$copy" active || ! vars_fd="$(check_domain_xml "$copy" backup)"; then
        rm -f "$copy"
        die "기존 정의/저장소 확인 실패: $bdir"
    fi
    rm -f "$copy"
    local requested
    requested="$(check_domain_xml "$DOMAIN_XML" backup)" || die "후보 NVRAM 경로 확인 실패"
    [[ "$vars_fd" == "$requested" ]] || die "기존 NVRAM 경로 변경 거부"
    if [[ -n "$vars_fd" ]]; then
        sudo test -s "$vars_fd" && sudo test -f "$vars_fd" &&
            sudo cp -p -- "$vars_fd" "$bdir/nvram.fd" &&
            sudo cmp -s -- "$vars_fd" "$bdir/nvram.fd" || die "NVRAM 사본 확인 실패: $bdir"
    fi
    log_info "비활성 정의 백업 완료: $bdir"
}

was_defined=0
preflight_domain() {
    [[ "$VM_NAME" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]*$ ]] || die "안전하지 않은 VM_NAME"
    [[ -f "$DOMAIN_XML" ]] || die "도메인 XML 없음: $DOMAIN_XML"
    require_sgx_ready
    require_pv_enforce_file
    check_candidate
    virt-xml-validate "$DOMAIN_XML" domain || die "후보 XML 스키마 확인 실패"
    if existing_domain; then
        was_defined=1
        local saved
        saved="$(sudo virsh list --all --name --with-managed-save)" || die "managed save 조회 실패"
        if grep -Fxq -- "$VM_NAME" <<<"$saved"; then die "managed save 보유 도메인 재정의 거부"; fi
        [[ "$1" == disk ]] || backup_domain
    fi
}

# 새 디스크는 같은 디렉터리에 완성하고 기존 경로를 덮어쓰지 않는다.
# 정의가 존재하거나 조회가 불확실하면 참조 중일 수 있으므로 삭제하지 않는다.
disk_stage=""
disk_path=""
disk_committed=0
cleanup_disk() {
    local rc=$? names ids
    trap - EXIT
    if [[ -n "$disk_stage" ]]; then
        if (( rc != 0 && disk_committed == 0 )) && sudo test "$disk_stage" -ef "$disk_path"; then
            if names="$(sudo virsh list --all --name)" && ids="$(sudo virsh list --all --uuid)" &&
               [[ $'\n'"$names"$'\n' != *$'\n'"$VM_NAME"$'\n'* &&
                  $'\n'"${ids,,}"$'\n' != *$'\n'"${SMBIOS_SYS_UUID,,}"$'\n'* ]]; then
                sudo rm -f -- "$disk_path" || log_err "신규 디스크 회수 실패: $disk_path"
            else
                log_warn "도메인 정의 확인 필요 — 디스크 보존: $disk_path"
            fi
        fi
        sudo rm -f -- "$disk_stage" || { log_err "임시 디스크 회수 실패"; rc=1; }
    fi
    exit "$rc"
}

create_disk() {
    [[ -z "${NVME_PCI:-}" ]] || return 0
    disk_path="/var/lib/libvirt/images/${VM_NAME}.qcow2"
    if sudo test -L "$disk_path"; then die "디스크 심볼릭 링크 거부"; fi
    if sudo test -f "$disk_path"; then
        log_info "기존 디스크 유지: $disk_path"
        return 0
    fi
    (( was_defined == 0 )) || die "기존 도메인의 디스크 누락 — 자동 재생성 거부"
    trap cleanup_disk EXIT
    disk_stage="$(sudo mktemp "${disk_path}.XXXXXXXX")" || die "임시 디스크 생성 실패"
    sudo qemu-img create -f qcow2 -o preallocation=metadata "$disk_stage" "${1:-128G}" || die "이미지 생성 실패"
    sudo chown libvirt-qemu:kvm "$disk_stage" || die "이미지 소유자 설정 실패"
    sudo ln -T -- "$disk_stage" "$disk_path" || die "이미지 경로 충돌"
    log_ok "디스크 생성 완료"
}

# ── R23: SGX 배포 게이트 ────────────────────────────────────
# XML 이 현재 SGX_MODE 로 생성됐는지, passthrough 면 host 와 libvirt 가 지금도
# 지원하는지 확인한다. 'all' 은 디스크/TPM 을 만들기 전에 먼저 호출한다.
SGX_READY=0
require_sgx_ready() {
    (( SGX_READY == 0 )) || return 0
    if ! declare -F stealthvm_sgx_mode >/dev/null 2>&1; then
        [[ "${SGX_MODE:-off}" == "off" ]] || die "lib/sgx-policy.sh 가 없어 SGX_MODE='${SGX_MODE}' 를 검증할 수 없음"
        return 0
    fi

    local mode state rc=0
    mode="$(stealthvm_sgx_mode)" || die "SGX_MODE 값 오류 — 배포 차단"
    state="$(stealthvm_sgx_xml_state "$DOMAIN_XML")" || state="missing"
    case "$mode:$state" in
        off:hidden|off:missing) ;;
        off:none)
            if stealthvm_sgx_host_has_flag sgx; then
                log_warn "XML 이 host 의 SGX CPUID 를 숨기지 않음 — 06-xml-generate.sh 를 다시 실행하세요"
            fi
            ;;
        passthrough:passthrough)
            stealthvm_sgx_host_preflight || rc=$?
            case "$rc" in
                0) ;;
                2) die "INCOMPLETE: host 의 SGX 지원을 확인할 수 없음 — 배포 차단" ;;
                *) die "host 가 SGX passthrough 를 지원하지 않음 — 배포 차단" ;;
            esac
            # libvirt 는 QEMU 를 자기 실행 계정으로 probe 하므로, 그 계정이 /dev/sgx_vepc 를
            # 열 수 없으면 host 검사를 통과해도 sgx-epc 를 미지원으로 판단한다.
            local emulator caps
            emulator="$(sed -n 's|^ *<emulator>\(.*\)</emulator>.*|\1|p' "$DOMAIN_XML")"
            caps="$(sudo virsh domcapabilities --virttype kvm --emulatorbin "$emulator")" \
                || die "virsh domcapabilities 실패 — libvirt 의 SGX 지원을 확인할 수 없음"
            [[ "$caps" == *"<sgx supported='yes'>"* ]] \
                || die "libvirt 가 '$emulator' 의 SGX EPC 를 지원하지 않음으로 보고함 — QEMU 실행 계정의 /dev/sgx_vepc 권한과 libvirt capabilities 캐시를 확인하세요 (docs/sgx-passthrough.md)"
            ;;
        *)
            die "도메인 XML(SGX=$state)과 SGX_MODE=$mode 불일치 — 06-xml-generate.sh 를 다시 실행하세요: $DOMAIN_XML"
            ;;
    esac
    SGX_READY=1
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

setup_hook() {
    log_step "libvirt QEMU 훅 설정"

    local hook_dir="/etc/libvirt/hooks"
    local hook="$hook_dir/qemu"
    local preserved="$hook_dir/qemu.stealthvm-preserved"
    sudo mkdir -p "$hook_dir"
    [[ ! -L "$hook" && ! -L "$preserved" ]] || die "훅 심볼릭 링크 교체 거부"

    # AR-05: the pre-R23 code `tee`'d a monolithic hook over $hook_dir/qemu,
    # TRUNCATING any administrator hook already there, and the body ran its
    # host-wide actions (CPU governor) for EVERY guest, not just ours. We now
    # (a) preserve a pre-existing non-StealthVM hook once and chain-invoke it so
    # admin automation keeps running for all guests exactly as before, and
    # (b) gate the StealthVM actions on GUEST_NAME == our VM_NAME so neighbour
    # VMs are unaffected. Re-running replaces only our own hook (idempotent).
    if [[ -f "$hook" ]] && ! grep -q 'StealthVM libvirt QEMU 훅' "$hook" 2>/dev/null; then
        if [[ -e "$preserved" ]]; then
            sudo cmp -s -- "$hook" "$preserved" || die "기존 관리자 훅이 보존본과 다름 — 덮어쓰기 거부"
        else
            sudo cp -p "$hook" "$preserved"
            sudo chmod +x "$preserved" 2>/dev/null || true
            log_warn "기존 관리자 훅 보존: $preserved (새 훅이 그대로 체인 호출)"
        fi
    fi

    # The name for (b) is baked in here, where stealthvm.conf is already
    # resolved. The hook used to source /opt/stealthvm/stealthvm.conf for it, but
    # nothing installs that file, so the name stayed empty and the gate let every
    # guest through. %q keeps any name a single literal word in the hook.
    local vm_name_q
    printf -v vm_name_q '%q' "$VM_NAME"
    [[ -n "$VM_NAME" ]] || log_warn "VM_NAME 이 비어 있음 — 훅은 기존 관리자 훅만 호출하고 StealthVM 동작은 어떤 VM 에도 하지 않습니다. stealthvm.conf 의 VM_NAME 설정 후 다시 실행하세요."

    cat <<HOOKSCRIPT | sudo tee "$hook" >/dev/null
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

    sudo chmod +x "$hook"
    sudo systemctl restart libvirtd
    log_ok "QEMU 훅 설치 완료 (대상 VM 한정, 기존 훅 보존·체인)"
}

attach_windows_iso() {
    local iso_path="${1:-}"
    if [[ -z "$iso_path" ]]; then
        log_info "Windows ISO 연결: sudo virsh attach-disk $VM_NAME /path/to/win11.iso sdb --type cdrom --mode readonly"
        return 0
    fi

    if [[ -f "$iso_path" ]]; then
        log_step "Windows ISO 연결: $iso_path"
        sudo virsh attach-disk "$VM_NAME" "$iso_path" sdb \
            --type cdrom --mode readonly --config
        log_ok "ISO 연결 완료"
    else
        log_warn "ISO 파일 없음: $iso_path"
    fi
}

check_legacy_hook() {
    local hook=/etc/libvirt/hooks/qemu
    if sudo test -f "$hook" && sudo grep -q 'StealthVM' "$hook" &&
       sudo grep -Eq 'start-swtpm|pkill|cpupower' "$hook"; then
        die "기존 전역 변경 훅 감지 — 관리자 검토 전 시작 금지"
    fi
}

start_vm() {
    check_legacy_hook
    require_sgx_ready
    log_step "VM 시작: $VM_NAME"
    require_pv_enforce_defined
    sudo virsh start "$VM_NAME" || die "VM 시작 실패 — 정의와 디스크 보존"

    if LC_ALL=C sudo virsh dominfo "$VM_NAME" 2>/dev/null | grep -q "running"; then
        log_ok "VM 실행 중!"
        echo ""
        log_info "virt-manager 로 콘솔 연결: virt-manager"
        log_info "Looking Glass 사용 시: looking-glass-client"
    else
        log_err "VM 시작 실패 — 로그 확인: sudo virsh domblkerror $VM_NAME"
        return 1   # AR-51: propagate failure instead of returning 0 (false success)
    fi
}

main() {
    local action="${1:-all}"
    local iso="${2:-}"

    case "$action" in
        all)
            [[ -z "$iso" || -f "$iso" ]] || die "ISO 파일 없음: $iso"
            require_finalization_report
            preflight_domain all
            check_legacy_hook
            create_disk
            define_vm
            [[ -n "$iso" ]] && attach_windows_iso "$iso"
            start_vm
            ;;
        disk)    require_finalization_report; preflight_domain disk; create_disk ;;
        define)  require_finalization_report; preflight_domain define; define_vm ;;
        hook)    setup_hook ;;
        start)   require_finalization_report; start_vm ;;
        iso)     require_finalization_report; require_pv_enforce_defined; attach_windows_iso "$iso" ;;
        *)
            echo "사용법: $0 [all|disk|define|hook|start|iso] [iso_path]"
            ;;
    esac
}

main "$@"
