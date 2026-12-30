#!/usr/bin/env bash
# 호스트 명령을 전부 대역으로 바꾼 뒤 실제 07의 all 경로를 검증한다.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
PY=""
for c in python3 python; do   # Windows 의 python3 은 실행되지 않는 Store 대역일 수 있다
    if "$c" -I -c '' >/dev/null 2>&1; then PY="$(command -v "$c")"; break; fi
done
[[ -n "$PY" ]] || { echo "SKIP: python3 이 필요합니다" >&2; exit 77; }
S="$(mktemp -d)"
trap 'rm -rf -- "$S"' EXIT
export S PY
mkdir -p "$S"/{images,opt,modules,lib,tmp}
# 아래의 대역 함수 말고는 host 를 바꾸는 명령이 보이지 않는다 (H3).
source "$root/tests/sandbox-tools.sh"
strict_tools "$S"
tr -d '\r' <"$root/lib/resource-checks.sh" >"$S/lib/resource-checks.sh"
tr -d '\r' <"$root/modules/07-deploy.sh" | sed -e "s#/opt/stealthvm#$S/opt#g" -e "s#/etc/libvirt#$S/etc#g" \
    -e "s#/var/lib/libvirt/images#$S/images#g" >"$S/modules/07.sh"
cat >"$S/lib/common.sh" <<'LIB'
set -euo pipefail
load_config() { VM_NAME=lab; SMBIOS_SYS_UUID=11111111-2222-4333-8444-555555555555; STEALTHVM_QA_FINALIZE_GATE=0; }
log_ok() { :; }
log_info() { :; }
log_step() { :; }
log_warn() { echo "$*" >&2; }
log_err() { echo "$*" >&2; }
die() { log_err "$*"; exit 1; }
stealthvm_pv_enforce_require_knob() { :; }
stealthvm_pv_enforce_check_xml() { :; }
stealthvm_resolve_vm_uuid() { :; }
stealthvm_path_state() {
    [[ "$1" == "$S/"* ]] || exit 97
    if [[ -L "$1" ]]; then echo link; elif [[ -e "$1" ]]; then echo present; else echo absent; fi
}
python3() { "$PY" "$@" | tr -d '\r'; }
virt-xml-validate() { [[ "$CASE" != schema ]]; }
sudo() {
    local arg
    for arg in "$@"; do
        [[ "$arg" != /* || "$arg" == "$S/"* ]] || exit 97
    done
    case "$1" in
        env) shift 2; [[ "$1" == virsh ]] || exit 98; fake_virsh "${@:2}" ;;
        virsh) fake_virsh "${@:2}" ;;
        qemu-img) echo create >>"$S/actions"; echo new >"${@: -2:1}"; [[ "$CASE" != create ]] ;;
        chown) [[ "$2" == 107:108 && "$CASE" != chown ]] ;;
        cp) [[ "$CASE" != copy ]] && command cp "${@:2}" ;;
        test|grep|cmp|cat|mkdir|mktemp|tee|ln|rm) "$@" ;;
        *) echo "unknown sudo: $*" >&2; exit 98 ;;
    esac
}
fake_virsh() {
    case "$1" in
        list)
            [[ "$CASE" != list ]] || return 1
            if [[ "$*" == *--with-managed-save* ]]; then
                if [[ "$CASE" == saved ]]; then echo lab; fi
            elif [[ -e "$S/defined" ]]; then
                if [[ "$*" == *--uuid* ]]; then echo "$SMBIOS_SYS_UUID"; else echo lab; fi
            elif [[ "$CASE" == othername && "$*" == *--uuid* ]]; then echo "$SMBIOS_SYS_UUID"; fi ;;
        domuuid) if [[ "$CASE" == conflict ]]; then echo wrong; else echo "$SMBIOS_SYS_UUID"; fi ;;
        domstate) if [[ "$CASE" == active ]]; then echo running; else echo 'shut off'; fi ;;
        dumpxml) [[ "$CASE" != dump ]] && cat "$S/defined" ;;
        define) echo define >>"$S/actions"; [[ "$CASE" != define ]] && cp "$3" "$S/defined" ;;
        start) echo start >>"$S/actions"; [[ "$CASE" != start ]] ;;
        dominfo) echo running ;;
        capabilities) printf '%s\n' '<model>dac</model>' "<baselabel type='kvm'>+107:+108</baselabel>" ;;
        *) exit 98 ;;
    esac
}
LIB
cat >"$S/domain" <<EOF
<domain><name>lab</name><uuid>11111111-2222-4333-8444-555555555555</uuid>
<os><nvram>$S/original.fd</nvram></os>
<devices><tpm><backend type='emulator'/></tpm><disk type='file' device='disk'><source file='$S/images/lab.qcow2'/></disk></devices></domain>
EOF
echo preserved >"$S/original.fd"
for c in list othername wrongname wronguuid wrongdisk external schema conflict active saved drift dump copy create chown define start nonvram ok; do
    rm -f "$S/defined" "$S/images/lab.qcow2"
    cp "$S/domain" "$S/opt/lab.xml"
    : >"$S/actions"
    case "$c" in
        conflict|active|saved|dump|copy|ok) cp "$S/domain" "$S/defined"; echo old >"$S/images/lab.qcow2" ;;
        nonvram)
            # 한 번도 시작하지 않은 도메인에는 NVRAM 파일이 없다.
            sed -i 's/original.fd/never.fd/' "$S/opt/lab.xml"
            cp "$S/opt/lab.xml" "$S/defined"; echo old >"$S/images/lab.qcow2" ;;
        drift) cp "$S/domain" "$S/defined"; sed -i 's/original.fd/different.fd/' "$S/opt/lab.xml" ;;
        wrongdisk) sed -i 's/lab.qcow2/other.qcow2/' "$S/opt/lab.xml" ;;
        wrongname) sed -i 's/>lab</>other</' "$S/opt/lab.xml" ;;
        wronguuid) sed -i 's/11111111/00000000/' "$S/opt/lab.xml" ;;
        external) sed -i 's/emulator/external/' "$S/opt/lab.xml" ;;
    esac
    rc=0
    CASE="$c" TMPDIR="$S/tmp" PATH="$S/bin:$S/tools" BASH_ENV="$S/bash_env" \
        bash "$S/modules/07.sh" all >"$S/log" 2>&1 || rc=$?
    actual="$(paste -sd, "$S/actions")"
    expected=""
    case "$c" in
        create|chown) expected=create ;;
        define) expected=create,define ;;
        start) expected=create,define,start ;;
        nonvram|ok) expected=define,start ;;
    esac
    case "$c" in nonvram|ok) want=0 ;; *) want=1 ;; esac
    if [[ "$actual" != "$expected" || "$rc" != "$want" ]]; then
        cat "$S/log"; echo "FAIL $c: rc=$rc actions=$actual"; exit 1
    fi
    case "$c" in
        conflict|active|saved|dump|copy|nonvram|ok) grep -qx old "$S/images/lab.qcow2" ;;
        start) grep -qx new "$S/images/lab.qcow2" ;;
        *) [[ ! -e "$S/images/lab.qcow2" ]] ;;
    esac
    if compgen -G "$S/images/lab.qcow2.*" >/dev/null || compgen -G "$S/tmp/*" >/dev/null; then echo "staging leak: $c"; exit 1; fi
    echo "ok: $c"
done
cmp "$S/original.fd" "$S"/opt/backups/*/nvram.fd   # 사본은 ok 하나뿐이어야 한다
echo "ok: previous domain NVRAM backed up"
if calls="$(strict_violations)"; then echo "FAIL: called outside the sandbox: $calls"; exit 1; fi
