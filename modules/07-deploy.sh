#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════
#  모듈 07: VM 배포 (디스크 생성 + 정의 + 시작)
# ═══════════════════════════════════════════════════════════════
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$SCRIPT_DIR/lib/common.sh"
load_config "$SCRIPT_DIR/stealthvm.conf"

DOMAIN_XML="/opt/stealthvm/${VM_NAME}.xml"

create_disk() {
    if [[ -n "${NVME_PCI:-}" ]]; then
        log_info "NVMe passthrough 사용 — 가상 디스크 생성 불필요"
        return 0
    fi

    local disk_path="/var/lib/libvirt/images/${VM_NAME}.qcow2"
    local disk_size="${1:-128G}"

    if [[ -f "$disk_path" ]]; then
        log_info "디스크 이미 존재: $disk_path"
        return 0
    fi

    log_step "가상 디스크 생성: $disk_path ($disk_size)"
    sudo qemu-img create -f qcow2 -o preallocation=metadata "$disk_path" "$disk_size"
    sudo chown libvirt-qemu:kvm "$disk_path" 2>/dev/null || true
    log_ok "디스크 생성 완료"
}

start_tpm() {
    if [[ "${TPM_TYPE:-swtpm}" != "swtpm" ]]; then
        return 0
    fi

    log_step "swtpm 시작"
    local tpm_script="/opt/stealthvm/start-swtpm.sh"
    if [[ -x "$tpm_script" ]]; then
        sudo bash "$tpm_script"
        log_ok "swtpm 시작 완료"
    else
        log_warn "swtpm 런처 없음 — 04-tpm-setup.sh 먼저 실행"
    fi
}

define_vm() {
    log_step "VM 도메인 정의"

    if [[ ! -f "$DOMAIN_XML" ]]; then
        die "도메인 XML 없음: $DOMAIN_XML — 06-xml-generate.sh 먼저 실행"
    fi

    # AR-01: validate the candidate XML and protect any existing domain BEFORE
    # touching it. The pre-R23 path force-`destroy`+`undefine --nvram`'d a
    # same-named domain (DELETING its NVRAM/vTPM firmware identity) ignoring all
    # errors, then defined the new XML — so a rejected new definition left the
    # old VM destroyed with its identity gone, and a *different* owner's
    # same-named VM was clobbered too. We now (a) refuse a name collision whose
    # UUID differs from ours, (b) back up the current definition + NVRAM, and
    # (c) redefine in place WITHOUT undefining, so NVRAM/vTPM/UUID persist and a
    # bad XML leaves the original domain intact.
    local xml_uuid
    xml_uuid="$(grep -oE '<uuid>[0-9a-fA-F-]+</uuid>' "$DOMAIN_XML" | head -1 | sed -E 's|</?uuid>||g')"

    if sudo virsh dominfo "$VM_NAME" &>/dev/null; then
        local cur_uuid
        cur_uuid="$(sudo virsh domuuid "$VM_NAME" 2>/dev/null | tr -d '[:space:]')"
        if [[ -n "$cur_uuid" && -n "$xml_uuid" && "${cur_uuid,,}" != "${xml_uuid,,}" ]]; then
            if [[ "${STEALTHVM_ALLOW_VM_REPLACE:-0}" != "1" ]]; then
                die "동명 도메인 '$VM_NAME' 의 UUID($cur_uuid)가 새 정의($xml_uuid)와 다릅니다 — 다른 VM 일 수 있어 중단합니다. 의도한 교체면 STEALTHVM_ALLOW_VM_REPLACE=1 로 재실행하세요."
            fi
            log_warn "동명 도메인 UUID 불일치 — STEALTHVM_ALLOW_VM_REPLACE=1 로 교체 진행"
        fi

        local bdir="/opt/stealthvm/backups/${VM_NAME}-$(date +%Y%m%d-%H%M%S)-$$"
        sudo mkdir -p "$bdir"
        if sudo virsh dumpxml --inactive "$VM_NAME" 2>/dev/null | sudo tee "$bdir/domain.xml" >/dev/null; then
            log_info "기존 정의 백업: $bdir/domain.xml"
        fi
        local vars_fd="${OVMF_VARS:-/var/lib/libvirt/qemu/nvram/${VM_NAME}_VARS.fd}"
        [[ -f "$vars_fd" ]] && sudo cp -p "$vars_fd" "$bdir/$(basename "$vars_fd")" 2>/dev/null \
            && log_info "기존 NVRAM 백업: $bdir/$(basename "$vars_fd")" || true

        if sudo virsh dominfo "$VM_NAME" 2>/dev/null | grep -qi 'running'; then
            log_warn "VM 실행 중 — 정의는 갱신되지만 변경 적용에는 재시작이 필요합니다 (강제 종료하지 않음)"
        fi
    fi

    # --validate fails on a bad XML WITHOUT removing the existing domain, so the
    # original definition survives a rejected redefine.
    if ! sudo virsh define --validate "$DOMAIN_XML"; then
        die "VM 정의 실패 (XML 검증) — 기존 정의는 유지됩니다: $VM_NAME. 백업에서 복구 가능."
    fi
    log_ok "VM 정의 완료: $VM_NAME (NVRAM/vTPM/UUID 보존)"
}

setup_hook() {
    log_step "libvirt QEMU 훅 설정"

    local hook_dir="/etc/libvirt/hooks"
    local hook="$hook_dir/qemu"
    local preserved="$hook_dir/qemu.stealthvm-preserved"
    sudo mkdir -p "$hook_dir"

    # AR-05: the pre-R23 code `tee`'d a monolithic hook over $hook_dir/qemu,
    # TRUNCATING any administrator hook already there, and the body ran its
    # host-wide actions (CPU governor) for EVERY guest, not just ours. We now
    # (a) preserve a pre-existing non-StealthVM hook once and chain-invoke it so
    # admin automation keeps running for all guests exactly as before, and
    # (b) gate the StealthVM actions on GUEST_NAME == our VM_NAME so neighbour
    # VMs are unaffected. Re-running replaces only our own hook (idempotent).
    if [[ -f "$hook" ]] && ! grep -q 'StealthVM libvirt QEMU 훅' "$hook" 2>/dev/null; then
        if [[ ! -e "$preserved" ]]; then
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

case "\$ACTION" in
    prepare)
        [[ -x /opt/stealthvm/start-swtpm.sh ]] && /opt/stealthvm/start-swtpm.sh
        ;;
    started)
        if command -v cpupower &>/dev/null; then
            cpupower frequency-set -g performance 2>/dev/null || true
        fi
        ;;
    stopped)
        pkill -f "swtpm.*\${GUEST_NAME}" 2>/dev/null || true
        ;;
esac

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

start_vm() {
    log_step "VM 시작: $VM_NAME"
    sudo virsh start "$VM_NAME"

    if sudo virsh dominfo "$VM_NAME" 2>/dev/null | grep -q "running"; then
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
            # AR-01/AR-03: confirm the domain XML exists up front, so a missing
            # or identity-mismatched XML fails before we create disk/TPM state
            # (which would otherwise be orphaned under the wrong name).
            [[ -f "$DOMAIN_XML" ]] || die "도메인 XML 없음: $DOMAIN_XML — 06-xml-generate.sh 먼저 실행"
            create_disk
            start_tpm
            define_vm
            setup_hook
            [[ -n "$iso" ]] && attach_windows_iso "$iso"
            start_vm
            ;;
        disk)    create_disk ;;
        define)  define_vm ;;
        hook)    setup_hook ;;
        start)   start_tpm; start_vm ;;
        iso)     attach_windows_iso "$iso" ;;
        *)
            echo "사용법: $0 [all|disk|define|hook|start|iso] [iso_path]"
            ;;
    esac
}

main "$@"
