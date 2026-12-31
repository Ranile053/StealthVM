#!/usr/bin/env bash
# tests/check-pv-enforce-cpuid-guard.sh -- hidden KVM PV enforcement guard.
#
# RDMSR 0x4b564d00 only raises #GP in the guest while the domain XML keeps both
# <kvm><hidden state='on'/></kvm> and kvm-pv-enforce-cpuid=on, and a VM without
# them still boots normally. This gate checks the guard that catches the loss:
#   validator  lib/common.sh on synthetic valid/invalid domain XML
#   knob       KVM_PV_ENFORCE_CPUID cannot switch enforcement off
#   module06   the rendered XML passes; a damaged candidate is refused and the
#              previous XML is kept
#   module07   each virsh command is preceded by a check of what it really uses:
#              the file for define, libvirt's stored definition or managed save
#              image for start
#   module29   violation is fatal, absent XML is INCOMPLETE (fatal if strict)
#   docs       operator checklist and conf example
#
# Usage: tests/check-pv-enforce-cpuid-guard.sh [section...]
# No argument runs every section. Each run has its own sandbox, so sections can
# also be run in parallel.
#
# Modules 06/07 run from a sandbox copy with /opt/stealthvm, /etc/libvirt and
# /var/lib/libvirt redirected into it and sudo/virsh stubbed, so the host is not
# changed and neither root nor libvirt is needed. The stubs only model the virsh
# subcommands module 07 uses; real libvirt/QEMU behaviour is out of scope.
#
# Exit codes:  0 clean | 1 violation | 2 setup error
set -u

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd -P)"
passed=0
failed=0
RC=0
OUT=""

# These must be called from the main shell: a counter changed inside a pipeline
# or $(...) is lost, and a failure would not reach the exit code.
pass() { printf 'ok  : %s\n' "$1"; passed=$((passed + 1)); }
fail() { printf 'FAIL: %s\n' "$1" >&2; failed=$((failed + 1)); }
# fail() plus the captured output
fail_out() { fail "$1"; printf '%s\n' "$OUT" | sed 's/^/        | /' >&2; }
setup_error() { printf 'FAIL: setup: %s\n' "$1" >&2; exit 2; }

PY=""
for cand in python3 python; do
    if "$cand" -I -c 'import xml.etree.ElementTree' >/dev/null 2>&1; then PY="$(command -v "$cand")"; break; fi
done
[[ -n "$PY" ]] || setup_error "a working python3 (xml.etree) is required"

for f in lib/common.sh modules/06-xml-generate.sh modules/07-deploy.sh \
         modules/11-cpuid-hardening.sh modules/29-profile-coherence.sh stealthvm.conf.example; do
    [[ -r "$ROOT/$f" ]] || setup_error "missing $f"
done

SB="$(mktemp -d "${TMPDIR:-/tmp}/pv-enforce-guard.XXXXXX")" || setup_error "mktemp failed"
trap 'rm -rf -- "$SB"' EXIT
source "$ROOT/tests/sandbox-tools.sh"; deny_host_tools "$SB/denied"   # H3
mkdir -p "$SB/repo/lib" "$SB/repo/modules" "$SB/opt" "$SB/bin" "$SB/tmp"

# Copy source files with CR removed (Windows checkouts) and host paths
# redirected into the sandbox.
for f in "$ROOT"/lib/*.sh "$ROOT"/modules/{06-xml-generate,07-deploy,11-cpuid-hardening,29-profile-coherence}.sh; do
    tr -d '\r' < "$f" \
        | sed -e "s#/opt/stealthvm#$SB/opt#g" \
              -e "s#/etc/libvirt#$SB/etc-libvirt#g" \
              -e "s#/var/lib/libvirt#$SB/var-libvirt#g" > "$SB/repo/${f#"$ROOT"/}"
done
M06="$SB/repo/modules/06-xml-generate.sh"
M07="$SB/repo/modules/07-deploy.sh"
M11="$SB/repo/modules/11-cpuid-hardening.sh"
M29="$SB/repo/modules/29-profile-coherence.sh"
XML="$SB/opt/pvguard.xml"

# shellcheck source=../lib/common.sh
. "$SB/repo/lib/common.sh"
set +e +o pipefail   # turned on by common.sh; exit codes are checked explicitly here

# ── domain XML fixtures (module 06 syntax) ───────────────────────────────────
ON="host-x86_64-cpu.kvm-pv-enforce-cpuid=on"
NS="xmlns:qemu='http://libvirt.org/schemas/domain/qemu/1.0'"
CPU="<cpu mode='host-passthrough' check='partial' migratable='off'/>"
KVM="<kvm><hidden state='on'/><hint-dedicated state='on'/><poll-control state='on'/></kvm>"
NO_HIDDEN="<kvm><hidden state='off'/></kvm>"

# qemu:arg elements for the given values
qargs() { local a; for a in "$@"; do printf "    <qemu:arg value='%s'/>\n" "$a"; done; }
CMD="$(qargs -nodefaults -global "$ON" -global host-x86_64-cpu.enforce=on)"

# $1=namespace declaration $2=<cpu> $3=<kvm> $4=content of <qemu:commandline>
domain() {
    printf '%s\n' "<domain type='kvm' $1>" "  <name>pvguard</name>" \
        "  <uuid>11111111-2222-3333-4444-555555555555</uuid>" "  $2" \
        "  <devices><disk type='file' device='disk'><source file='$SB/var-libvirt/images/pvguard.qcow2'/></disk>" \
        "    <tpm><backend type='emulator'/></tpm></devices>" \
        "  <features>" "    <acpi/>" "    $3" "  </features>" \
        "  <qemu:commandline>" "$4" "  </qemu:commandline>" "</domain>"
}

line_of() { grep -nE -- "$2" "$1" | head -1 | cut -d: -f1; }

# ── validator ────────────────────────────────────────────────────────────────
run_validator() { OUT="$(set -e; stealthvm_pv_enforce_check_xml "$@" 2>&1)"; RC=$?; }

# $1=label $2=wanted rc $3=text the diagnostic must contain; XML on stdin.
# Feed it with < <(...), not with a pipe (see pass/fail above).
expect_xml() {
    cat > "$SB/case.xml"
    run_validator "$SB/case.xml"
    if [[ "$RC" -eq "$2" && "$OUT" == *"$3"* ]]; then
        pass "$1 -> rc=$2"
    else
        fail_out "$1: rc=$RC (want $2), diagnostic must contain [$3]"
    fi
}
# $1=label $2=PATH to use; a valid XML must end as "cannot verify"
expect_unverifiable() {
    domain "$NS" "$CPU" "$KVM" "$CMD" > "$SB/case.xml"
    OUT="$(PATH="$2"; set -e; stealthvm_pv_enforce_check_xml "$SB/case.xml" 2>&1)"; RC=$?
    if [[ "$RC" -eq 2 && "$OUT" == *"검증 불가"* ]]; then pass "$1 -> rc=2"
    else fail_out "$1: rc=$RC (want 2)"; fi
}

section_validator() {
    local v
    expect_xml "valid: module 06 syntax" 0 "가드 통과" < <(domain "$NS" "$CPU" "$KVM" "$CMD")
    expect_xml "valid: double-quoted attributes" 0 "가드 통과" \
        < <(domain "$NS" "$CPU" "$KVM" "$CMD" | tr "'" '"')
    expect_xml "valid: other prefix, same namespace URI" 0 "가드 통과" \
        < <(domain "${NS/xmlns:qemu/xmlns:q}" "$CPU" "$KVM" "$CMD" | sed 's/qemu:/q:/g')
    expect_xml "valid: whitespace inside the element" 0 "가드 통과" \
        < <(domain "$NS" "$CPU" $'<kvm>\n      <hidden\n        state = "on" />\n    </kvm>' "$CMD")

    # <kvm><hidden state='on'/></kvm>
    expect_xml "missing <kvm>" 1 "missing <kvm>" < <(domain "$NS" "$CPU" "" "$CMD")
    expect_xml "missing <hidden>" 1 "missing <hidden>" \
        < <(domain "$NS" "$CPU" "<kvm><poll-control state='on'/></kvm>" "$CMD")
    expect_xml "hidden state='off'" 1 "state='off'" < <(domain "$NS" "$CPU" "$NO_HIDDEN" "$CMD")
    expect_xml "hidden without state" 1 "state=None" < <(domain "$NS" "$CPU" "<kvm><hidden/></kvm>" "$CMD")
    expect_xml "hidden on followed by hidden off" 1 "state='off'" \
        < <(domain "$NS" "$CPU" "<kvm><hidden state='on'/><hidden state='off'/></kvm>" "$CMD")
    expect_xml "<kvm> only in a comment" 1 "missing <kvm>" < <(domain "$NS" "$CPU" "<!-- $KVM -->" "$CMD")
    expect_xml "<kvm> outside <features>" 1 "missing <kvm>" \
        < <(domain "$NS" "$CPU" "</features><metadata>$KVM</metadata><features>" "$CMD")

    # -global host-x86_64-cpu.kvm-pv-enforce-cpuid=on
    expect_xml "missing enforce qemu:arg" 1 "missing qemu:arg" \
        < <(domain "$NS" "$CPU" "$KVM" "$(qargs -nodefaults -global host-x86_64-cpu.enforce=on)")
    for v in off 0 false OFF no "" 1 true ON "on "; do
        expect_xml "enforce qemu:arg =[$v]" 1 "the only accepted form" \
            < <(domain "$NS" "$CPU" "$KVM" "$(qargs -global "${ON%on}$v")")
    done
    expect_xml "=on overridden by a later =off" 1 "kvm-pv-enforce-cpuid=off" \
        < <(domain "$NS" "$CPU" "$KVM" "$(qargs -global "$ON" -global "${ON%on}off")")
    expect_xml "=on overridden through the parent CPU class" 1 "'x86_64-cpu.kvm-pv-enforce-cpuid=off'" \
        < <(domain "$NS" "$CPU" "$KVM" "$(qargs -global "$ON" -global x86_64-cpu.kvm-pv-enforce-cpuid=off)")
    expect_xml "=on overridden through the long -global form" 1 "value=off" \
        < <(domain "$NS" "$CPU" "$KVM" \
            "$(qargs -global "$ON" -global driver=host-x86_64-cpu,property=kvm-pv-enforce-cpuid,value=off)")
    expect_xml "enforce on another CPU class" 1 "the only accepted form" \
        < <(domain "$NS" "$CPU" "$KVM" "$(qargs -global qemu64-x86_64-cpu.kvm-pv-enforce-cpuid=on)")
    expect_xml "enforce value without -global" 1 "not directly preceded by '-global'" \
        < <(domain "$NS" "$CPU" "$KVM" "$(qargs -nodefaults "$ON")")
    expect_xml "enforce qemu:arg only in a comment" 1 "missing qemu:arg" \
        < <(domain "$NS" "$CPU" "$KVM" "<!-- $CMD -->")

    # Settings that make both properties ineffective although they are present
    expect_xml "raw -cpu replaces libvirt's -cpu" 1 "raw qemu:arg '-cpu'" \
        < <(domain "$NS" "$CPU" "$KVM" "$CMD$(qargs -cpu host)")
    expect_xml "cpu mode host-model" 1 "host-model" \
        < <(domain "$NS" "<cpu mode='host-model'/>" "$KVM" "$CMD")
    expect_xml "no <cpu>" 1 "<cpu> mode is missing" < <(domain "$NS" "" "$KVM" "$CMD")

    # Namespace and document structure
    expect_xml "xmlns:qemu not declared" 1 "unbound prefix" < <(domain "" "$CPU" "$KVM" "$CMD")
    expect_xml "wrong qemu namespace URI" 1 "missing qemu:arg" \
        < <(domain "xmlns:qemu='http://example.invalid/qemu'" "$CPU" "$KVM" "$CMD")
    expect_xml "qemu:commandline not a child of <domain>" 1 "missing qemu:arg" \
        < <(domain "$NS" "$CPU" "$KVM" "$CMD" \
            | sed -e 's#<qemu:commandline>#<metadata>&#' -e 's#</qemu:commandline>#&</metadata>#')
    expect_xml "malformed: unclosed element" 1 "not well-formed" \
        < <(domain "$NS" "$CPU" "$KVM" "$CMD" | sed 's#</features>##')
    expect_xml "malformed: truncated file" 1 "not well-formed" \
        < <(domain "$NS" "$CPU" "$KVM" "$CMD" | head -n 9)
    expect_xml "empty file" 1 "not well-formed" < /dev/null
    expect_xml "root element is not <domain>" 1 "expected <domain>" \
        < <(domain "$NS" "$CPU" "$KVM" "$CMD" | sed 's#<domain type#<network type#; s#</domain>#</network>#')

    # Every violation is listed, not only the first one
    domain "$NS" "$CPU" "$NO_HIDDEN" "" > "$SB/case.xml"
    run_validator "$SB/case.xml"
    if [[ "$RC" -eq 1 && "$OUT" == *"state='off'"* && "$OUT" == *"missing qemu:arg"* && "$OUT" == *"0x4b564d00"* ]]; then
        pass "all violations and the guest symptom are reported together"
    else
        fail_out "combined diagnostic incomplete (rc=$RC)"
    fi

    # "Cannot verify" is never a pass
    run_validator "$SB/no-such-file.xml"
    if [[ "$RC" -eq 2 && "$OUT" == *"검증 불가"* ]]; then pass "missing file -> rc=2"
    else fail_out "missing file: rc=$RC (want 2)"; fi
    run_validator
    if [[ "$RC" -eq 2 && "$OUT" == *"검증 불가"* ]]; then pass "no argument -> rc=2"
    else fail_out "no argument: rc=$RC (want 2)"; fi

    mkdir -p "$SB/py-none" "$SB/py-noop" "$SB/py-stub"
    expect_unverifiable "no python on PATH" "$SB/py-none"
    printf '#!/bin/sh\nexit 0\n' > "$SB/py-noop/python3"
    chmod +x "$SB/py-noop/python3"
    expect_unverifiable "python3 that exits 0 without checking" "$SB/py-noop"
    # Broken python3 next to a working python (e.g. the Windows Store stub)
    printf '#!/bin/sh\necho Python\nexit 49\n' > "$SB/py-stub/python3"
    printf '#!/bin/sh\nexec "%s" "$@"\n' "$PY" > "$SB/py-stub/python"
    chmod +x "$SB/py-stub/python3" "$SB/py-stub/python"
    domain "$NS" "$CPU" "$KVM" "$CMD" > "$SB/case.xml"
    OUT="$(PATH="$SB/py-stub:$PATH"; stealthvm_pv_enforce_check_xml "$SB/case.xml" 2>&1)"; RC=$?
    if [[ "$RC" -eq 0 ]]; then pass "broken python3 falls back to python"
    else fail_out "broken python3 with a working python: rc=$RC (want 0)"; fi
}

# ── knob ─────────────────────────────────────────────────────────────────────
run_knob() {
    OUT="$(unset KVM_PV_ENFORCE_CPUID
           [[ $# -eq 0 ]] || KVM_PV_ENFORCE_CPUID="$1"
           stealthvm_pv_enforce_require_knob 2>&1)"
    RC=$?
}
section_knob() {
    local v
    run_knob
    if [[ "$RC" -eq 0 ]]; then pass "knob unset accepted"; else fail_out "knob unset: rc=$RC (want 0)"; fi
    for v in "" on ON 1 true yes; do
        run_knob "$v"
        if [[ "$RC" -eq 0 ]]; then pass "knob [$v] accepted"; else fail_out "knob [$v]: rc=$RC (want 0)"; fi
    done
    for v in off OFF 0 false no disable "on off"; do
        run_knob "$v"
        if [[ "$RC" -ne 0 && "$OUT" == *"KVM_PV_ENFORCE_CPUID='$v'"* ]]; then
            pass "knob [$v] rejected with a message"
        else
            fail_out "knob [$v]: rc=$RC (want nonzero and a message naming the value)"
        fi
    done
    if grep -qE '^[[:space:]]*stealthvm_pv_enforce_require_knob' "$M11"; then
        pass "static: module 11 preflight rejects a disabling knob"
    else
        fail "static: module 11 does not call stealthvm_pv_enforce_require_knob"
    fi
}

# ── sandbox for modules 06/07 ────────────────────────────────────────────────
prepare_modules() {
    cat > "$SB/repo/stealthvm.conf" <<EOF
VM_NAME="pvguard"
SMBIOS_SYS_UUID="11111111-2222-3333-4444-555555555555"
OVMF_BUILD_CUSTOM="true"
OVMF_VARS="$SB/vars.fd"
USB_DEVICES=()
HV_POLICY="hidden"
STEALTHVM_QA_FINALIZE_GATE="0"
KVM_PV_ENFORCE_CPUID="\${PVG_KNOB:-on}"
EOF
    # The disk of the fixture domain exists, so that a call of qemu-img is a side effect of a refused run.
    mkdir -p "$SB/opt/ovmf" "$SB/var-libvirt/images"
    : > "$SB/var-libvirt/images/pvguard.qcow2"
    : > "$SB/vars.fd"
    : > "$SB/opt/ovmf/OVMF_CODE.fd"
    : > "$SB/opt/ovmf/OVMF_VARS.fd"
    # The modules call python3, which on Windows can be the Store stub and writes CR LF.
    printf '#!/usr/bin/env bash\nset -o pipefail\n"%s" "$@" | tr -d "\\r"\n' "$PY" > "$SB/bin/python3"
    cat > "$SB/bin/sudo" <<'EOF'
#!/usr/bin/env bash
# sudo's default env_reset drops LC_ALL/LANG. Reproduce that so a module that
# relies on sudo preserving LC_ALL cannot pass this test.
unset LC_ALL LANG LC_MESSAGES
# Run the command, but never with an absolute path outside the sandbox.
for a in "$@"; do
    [[ "$a" != /* || "$a" == "$PVG_SB"/* ]] || { echo "sudo stub: refusing $a" >&2; exit 99; }
done
exec "$@"
EOF
    cat > "$SB/bin/virsh" <<'EOF'
#!/usr/bin/env bash
# defined.xml = stored definition, saved.xml = managed save image
echo "$1" >> "$PVG_SB/virsh.log"
case "$1" in
    dominfo) [[ -f "$PVG_SB/defined.xml" ]] || exit 1
             if [[ -f "$PVG_SB/running" ]]; then
                 # First report paused after start: virsh start can return before
                 # a VFIO/GPU-backed domain reaches running. The module must poll.
                 if [[ -f "$PVG_SB/starting" ]]; then
                     rm -f "$PVG_SB/starting"
                     if [[ "${LC_ALL:-}" == C ]]; then echo "State: paused"; else echo "상태: 일시 중지"; fi
                 # A localized state line must still be usable after `sudo env
                 # LC_ALL=C`; a bare `LC_ALL=C sudo` is not enough.
                 elif [[ "${LC_ALL:-}" == C ]]; then
                     echo "State: running"
                 else
                     echo "상태: 실행 중"
                 fi
             else
                 if [[ "${LC_ALL:-}" == C ]]; then echo "State: shut off"; else echo "상태: 종료"; fi
             fi ;;
    domuuid) echo "11111111-2222-3333-4444-555555555555" ;;
    list)    [[ ! -f "$PVG_SB/list-fails" ]] || exit 1
             [[ ! -f "$PVG_SB/saved.xml" ]] || echo "pvguard"
             echo ;;
    dumpxml) cat "$PVG_SB/defined.xml" ;;
    managedsave-dumpxml) cat "$PVG_SB/saved.xml" ;;
    define)  cp -- "${!#}" "$PVG_SB/defined.xml" ;;
    start)   : > "$PVG_SB/running"; : > "$PVG_SB/starting" ;;
    *)       echo "virsh stub: unexpected: $*" >&2; exit 98 ;;
esac
EOF
    printf '#!/usr/bin/env bash\necho disk >> "$PVG_SB/side.log"\n' > "$SB/bin/qemu-img"
    printf '#!/usr/bin/env bash\necho tpm >> "$PVG_SB/side.log"\n' > "$SB/opt/start-swtpm.sh"
    printf '#!/usr/bin/env bash\nexit 0\n' > "$SB/bin/systemctl"
    printf '#!/usr/bin/env bash\n[[ -s "$1" && "$2" == domain && "${SCHEMA_FAIL:-0}" == 0 ]]\n' >"$SB/bin/virt-xml-validate"
    chmod +x "$SB/bin/"* "$SB/opt/start-swtpm.sh"
}
# $1=module file, rest=arguments. Stubs come first on PATH.
run_module() {
    OUT="$(PATH="$SB/bin:$PATH" TMPDIR="$SB/tmp" PVG_SB="$SB" \
        bash "$SB/repo/modules/$1" "${@:2}" 2>&1)"
    RC=$?
}

# ── module 06 ────────────────────────────────────────────────────────────────
# $1=label $2=text the output must contain. The previous XML must survive.
expect_06_refuses() {
    echo "previous definition" > "$XML"
    run_module 06-xml-generate.sh
    if [[ "$RC" -ne 0 && "$OUT" == *"$2"* && "$OUT" != *"XML 생성 완료"* ]] \
       && [[ "$(cat "$XML")" == "previous definition" ]] \
       && ! compgen -G "$SB/tmp/stealthvm-xml.*" >/dev/null; then
        pass "$1 -> refused, previous XML kept, no temp file left"
    else
        fail_out "$1: rc=$RC, XML=[$(head -c 60 "$XML")]"
    fi
}
# $1=label $2=sed script applied to module 06 $3=expected text
expect_damaged_template_refused() {
    sed -e "$2" "$SB/06.orig" > "$M06"
    if cmp -s "$M06" "$SB/06.orig"; then
        fail "$1: sed script did not change module 06 (template line moved?)"
    else
        expect_06_refuses "$1" "$3"
    fi
    cp -- "$SB/06.orig" "$M06"
}
section_module06() {
    local l_body l_guard l_install l_success
    prepare_modules
    cp -- "$M06" "$SB/06.orig"
    # Module 06 runs module 11 as a preflight; host CPU checks are not under test.
    printf '#!/usr/bin/env bash\nexit 0\n' > "$M11"
    if [[ ! -r "$SB/repo/lib/sku-topology.sh" ]]; then
        echo "info: lib/sku-topology.sh not in this tree; module 06 runs with a stub"
        printf 'sku_cpuid_1f_decision() { echo off; }\n' > "$SB/repo/lib/sku-topology.sh"
    fi

    l_body="$(line_of "$M06" '^XMLEOF$')"
    l_guard="$(line_of "$M06" '^[[:space:]]*if ! stealthvm_pv_enforce_check_xml "\$tmp_xml"')"
    l_install="$(line_of "$M06" 'sudo mv .*"\$OUTPUT_XML"')"
    l_success="$(line_of "$M06" 'log_ok "XML 생성 완료')"
    if [[ -n "$l_body" && -n "$l_guard" && -n "$l_install" && -n "$l_success" ]] \
       && (( l_body < l_guard && l_guard < l_install && l_install < l_success )); then
        pass "static: guard sits between rendering and install/success"
    else
        fail "static: guard order wrong (render=$l_body guard=$l_guard install=$l_install success=$l_success)"
    fi

    run_module 06-xml-generate.sh
    if [[ "$RC" -eq 0 && -s "$XML" && "$OUT" == *"가드 통과"* && "$OUT" == *"XML 생성 완료"* ]]; then
        pass "unmodified template generates an XML that passes"
    else
        fail_out "unmodified template: rc=$RC"
    fi

    expect_damaged_template_refused "template without <hidden>" \
        "/^ *<hidden state='on'\/>/d" "missing <hidden>"
    expect_damaged_template_refused "template with hidden off" \
        "s/<hidden state='on'\/>/<hidden state='off'\/>/" "state='off'"
    expect_damaged_template_refused "template without the enforce qemu:arg" \
        "/^ *<qemu:arg value='$ON'\/>/d" "missing qemu:arg"
    expect_damaged_template_refused "template with enforce=off" \
        "s/value='$ON'/value='${ON%on}off'/" "kvm-pv-enforce-cpuid=off"

    SCHEMA_FAIL=1 expect_06_refuses "schema rejection" "스키마 검증 실패"
    qargs -global "${ON%on}off" > "$SB/opt/smbios-extra-args.xml"
    expect_06_refuses "orphan SMBIOS args" "산출물 쌍 누락"
    printf 'STEALTHVM_OVERRIDES_VM="other"\nSMBIOS_SYS_UUID="11111111-2222-3333-4444-555555555555"\nSTEALTHVM_ARGS_SHA256="bad"\n' >"$SB/opt/smbios-overrides.env"
    expect_06_refuses "foreign SMBIOS args" "조각 불일치"
    sed -i 's/"other"/"pvguard"/' "$SB/opt/smbios-overrides.env"
    expect_06_refuses "stale SMBIOS args" "조각 불일치"
    digest="$(printf '%s' "$(cat "$SB/opt/smbios-extra-args.xml")" | sha256sum | cut -d' ' -f1)"
    sed -i "s/bad/$digest/" "$SB/opt/smbios-overrides.env"
    expect_06_refuses "injected fragment overriding =on with =off" "kvm-pv-enforce-cpuid=off"
    rm -f "$SB/opt/smbios-extra-args.xml" "$SB/opt/smbios-overrides.env"

    export PVG_KNOB=off
    expect_06_refuses "KVM_PV_ENFORCE_CPUID=off" "KVM_PV_ENFORCE_CPUID='off'"
    unset PVG_KNOB
}

# ── module 07 ────────────────────────────────────────────────────────────────
# $1=XML file for module 07 ("" = none) $2=stored definition $3=managed save image
state07() {
    rm -f "$XML" "$SB/defined.xml" "$SB/saved.xml" "$SB/running" "$SB/starting" "$SB/list-fails"
    : > "$SB/virsh.log"
    : > "$SB/side.log"
    [[ -z "${1:-}" ]] || cp -- "$SB/$1" "$XML"
    [[ -z "${2:-}" ]] || cp -- "$SB/$2" "$SB/defined.xml"
    [[ -z "${3:-}" ]] || cp -- "$SB/$3" "$SB/saved.xml"
}
ran() { grep -qx -- "$1" "$SB/virsh.log"; }
# $1=label $2=action $3=text the output must contain. Refused means: nonzero
# exit, no define/start, and no disk or TPM side effect.
expect_07_refuses() {
    run_module 07-deploy.sh "$2"
    if [[ "$RC" -ne 0 && "$OUT" == *"$3"* && ! -s "$SB/side.log" ]] && ! ran define && ! ran start \
       && ! compgen -G "$SB/tmp/stealthvm-pv-enforce.*" >/dev/null; then
        pass "$1 -> refused"
    else
        fail_out "$1: rc=$RC virsh=[$(tr '\n' ' ' < "$SB/virsh.log")] side=[$(tr '\n' ' ' < "$SB/side.log")]"
    fi
}
section_module07() {
    local unguarded
    prepare_modules
    unguarded="$(awk '
        /^[A-Za-z_][A-Za-z0-9_]*\(\) \{/ { guarded = 0 }
        /^[[:space:]]*#/ { next }
        /^[[:space:]]*require_pv_enforce_(file|defined)[[:space:]]*$/ { guarded = 1 }
        /virsh[[:space:]]+(define|create|start|restore)[[:space:]]/ {
            seen++
            if (!guarded) print NR ": " $0
        }
        END { if (seen < 2) print "expected virsh define and start, found " seen + 0 }
    ' "$M07")"
    if [[ -z "$unguarded" ]]; then
        pass "static: no virsh define/create/start/restore without a preceding guard"
    else
        fail "static: unguarded virsh call(s) in module 07: $unguarded"
    fi

    domain "$NS" "$CPU" "$KVM" "$CMD" > "$SB/good.xml"
    domain "$NS" "$CPU" "$NO_HIDDEN" "$CMD" > "$SB/bad-hidden.xml"
    domain "$NS" "$CPU" "$KVM" "$(qargs -nodefaults)" > "$SB/bad-arg.xml"

    state07 good.xml
    run_module 07-deploy.sh define
    if [[ "$RC" -eq 0 ]] && ran define && ! ran start; then pass "define: valid file is defined"
    else fail_out "define with a valid file: rc=$RC"; fi

    state07 good.xml
    run_module 07-deploy.sh all
    if [[ "$RC" -eq 0 ]] && ran define && ran start; then pass "all: valid file is defined and started"
    else fail_out "all with a valid file: rc=$RC"; fi

    # start is judged by what libvirt stored; a bad file it never reads is irrelevant
    state07 bad-arg.xml good.xml
    run_module 07-deploy.sh start
    if [[ "$RC" -eq 0 ]] && ran start; then pass "start: valid stored definition is started"
    else fail_out "start with a valid stored definition: rc=$RC"; fi

    state07 bad-hidden.xml
    expect_07_refuses "define: file with hidden off" define "state='off'"
    state07 bad-arg.xml
    expect_07_refuses "define: file without the enforce qemu:arg" define "missing qemu:arg"
    state07 bad-arg.xml good.xml
    expect_07_refuses "all: bad file, before disk/TPM are created" all "missing qemu:arg"
    state07 good.xml bad-arg.xml
    expect_07_refuses "start: good file but stale/edited stored definition" start "missing qemu:arg"
    state07 good.xml good.xml bad-arg.xml
    expect_07_refuses "start: good definition but stale managed save image" start "missing qemu:arg"
    state07 good.xml
    expect_07_refuses "start: domain not defined" start "검증 불가"
    state07 good.xml good.xml
    : > "$SB/list-fails"
    expect_07_refuses "start: managed save state unknown" start "검증 불가"

    export PVG_KNOB=off
    state07 good.xml good.xml
    expect_07_refuses "define: KVM_PV_ENFORCE_CPUID=off" define "KVM_PV_ENFORCE_CPUID='off'"
    state07 good.xml good.xml
    expect_07_refuses "start: KVM_PV_ENFORCE_CPUID=off" start "KVM_PV_ENFORCE_CPUID='off'"
    unset PVG_KNOB
}

# ── module 29 ────────────────────────────────────────────────────────────────
extract_fn() {
    awk -v fn="$1" '$0 ~ "^" fn "\\(\\) \\{" { grab = 1 } grab { print } grab && $0 == "}" { exit }' "$M29"
}
# $1=label $2=strict $3=conf $4="ok"|"fatal" $5=text the output must contain.
# INCOMPLETE=<count> is printed when the check returns.
expect_29() {
    OUT="$(
        exec 2>&1
        unset VM_NAME
        log()   { echo "LOG $*"; }
        warn()  { echo "WARN $*"; }
        die_m() { echo "FATAL $*"; exit 1; }
        declare -a CO_INCOMPLETE=()
        STEALTHVM_ROOT="$ROOT" STEALTHVM_PREFIX="$SB/opt"
        STEALTHVM_COHERENCE_STRICT="$2" STEALTHVM_CONF="$SB/$3"
        . "$SB/fn29.sh"
        set -Eeuo pipefail
        co_check_pv_enforce_xml
        echo "INCOMPLETE=${#CO_INCOMPLETE[@]}"
    )"
    RC=$?
    if [[ "$4" == ok && "$RC" -eq 0 && "$OUT" == *"$5"* ]] \
       || [[ "$4" == fatal && "$RC" -ne 0 && "$OUT" == *FATAL*"$5"* ]]; then
        pass "$1"
    else
        fail_out "$1: rc=$RC (want $4 with [$5])"
    fi
}
section_module29() {
    local l_check l_hw l_write
    { extract_fn co_incomplete; extract_fn co_check_pv_enforce_xml; } > "$SB/fn29.sh"
    if ! grep -q '^co_incomplete()' "$SB/fn29.sh" || ! grep -q '^co_check_pv_enforce_xml()' "$SB/fn29.sh" \
       || ! bash -n "$SB/fn29.sh"; then
        fail "could not extract the module 29 check"
        return
    fi
    # The conf sets strict=0 like the shipped example; the caller's value must win.
    printf 'VM_NAME="pvguard"\nSTEALTHVM_COHERENCE_STRICT="0"\n' > "$SB/29.conf"
    printf 'STEALTHVM_COHERENCE_STRICT="0"\n' > "$SB/29-noname.conf"

    domain "$NS" "$CPU" "$KVM" "$CMD" > "$XML"
    expect_29 "valid XML -> verified" 1 29.conf ok "INCOMPLETE=0"
    domain "$NS" "$CPU" "$NO_HIDDEN" "$CMD" > "$XML"
    expect_29 "hidden off -> FATAL without strict" 0 29.conf fatal "violates hidden KVM PV enforcement"
    domain "$NS" "$CPU" "$KVM" "$(qargs -nodefaults)" > "$XML"
    expect_29 "missing enforce qemu:arg -> FATAL without strict" 0 29.conf fatal "violates hidden KVM PV enforcement"
    rm -f "$XML"
    expect_29 "absent XML -> INCOMPLETE, not a silent pass" 0 29.conf ok "INCOMPLETE=1"
    expect_29 "absent XML + strict -> FATAL" 1 29.conf fatal "INCOMPLETE (strict)"
    expect_29 "VM_NAME unknown -> INCOMPLETE" 0 29-noname.conf ok "INCOMPLETE=1"

    l_check="$(line_of "$M29" '^    co_check_pv_enforce_xml$')"
    l_hw="$(line_of "$M29" '^    co_check_hardware_profile$')"
    l_write="$(line_of "$M29" '^    co_write_env$')"
    if [[ -n "$l_check" && -n "$l_hw" && -n "$l_write" ]] && (( l_check < l_hw && l_hw < l_write )); then
        pass "static: main() runs the check before the conf reload and the verdict"
    else
        fail "static: main() order wrong (check=$l_check hardware=$l_hw write=$l_write)"
    fi
}

# ── docs ─────────────────────────────────────────────────────────────────────
section_docs() {
    local doc="$ROOT/docs/pv-msr-enforce-checklist.md" s
    if [[ -r "$doc" ]]; then
        for s in "<kvm><hidden state='on'/></kvm>" "$ON" "ignore_msrs=0" "RDMSR 0x4b564d00" "#GP" \
                 "stealthvm_pv_enforce_check_xml" "직접 고치거나 지우지 않는다"; do
            if grep -qF -- "$s" "$doc"; then pass "checklist mentions: $s"
            else fail "checklist does not mention: $s"; fi
        done
    else
        fail "missing docs/pv-msr-enforce-checklist.md"
    fi
    if tr -d '\r' < "$ROOT/stealthvm.conf.example" | grep -qx 'KVM_PV_ENFORCE_CPUID="on"'; then
        pass "conf example ships KVM_PV_ENFORCE_CPUID=on"
    else
        fail "conf example must ship KVM_PV_ENFORCE_CPUID=\"on\""
    fi
}

sections=("$@")
(( ${#sections[@]} > 0 )) || sections=(validator knob module06 module07 module29 docs)
for s in "${sections[@]}"; do
    declare -F "section_$s" >/dev/null || setup_error "unknown section: $s"
done
for s in "${sections[@]}"; do
    printf '── %s ──\n' "$s"
    "section_$s"
    echo
done

if (( failed == 0 && passed > 0 )); then
    echo "ok  : pv-enforce-cpuid guard gate passed ($passed checks: ${sections[*]})"
    exit 0
fi
echo "FAIL: pv-enforce-cpuid guard gate: $failed failure(s), $passed passed (${sections[*]})" >&2
exit 1
