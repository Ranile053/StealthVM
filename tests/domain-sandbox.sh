# shellcheck shell=bash
# tests/domain-sandbox.sh -- runs modules 06 and 07 without touching the host.
# Sourced by check-domain-xml-schema.sh and check-deploy-paths.sh.
#
# Every run has its own root directory ($R, $T_ROOT inside the modules). Copies of
# the modules read and write /opt/stealthvm, /etc/libvirt, /var/lib/libvirt and the
# firmware and QEMU paths below it. sudo refuses any other absolute path; virsh,
# qemu-img, id and systemctl are stubs that keep their state in the root.
#
# Sets ROOT, MODEL, PY, SB (temp directory), T (template root) and the functions
# below. The caller passes the module files to load_module.
set -u

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
MODEL="$ROOT/tests/domain_xml_model.py"
JOBS="$(nproc 2>/dev/null || echo 4)"
(( JOBS <= 8 )) || JOBS=8
passed=0
failed=0
pass() { printf 'ok  : %s\n' "$1"; passed=$((passed + 1)); }
fail() { printf 'FAIL: %s\n' "$1" >&2; failed=$((failed + 1)); }
setup_error() { printf 'FAIL: setup: %s\n' "$1" >&2; exit 2; }
# finish LABEL: print the total and exit
finish() {
    if compgen -G "$SB/run/*/sudo-refused" >/dev/null; then
        fail "sudo was used outside the sandbox: $(cat "$SB"/run/*/sudo-refused | sort -u | head -3)"
    fi
    echo
    if (( failed > 0 )); then
        echo "FAIL: $1: $failed failed, $passed passed" >&2
        exit 1
    fi
    echo "ok  : $1: $passed checks passed"
    exit 0
}

PY=""
for candidate in python3 python; do
    # The Windows Store stub is on PATH as python3 but cannot run anything.
    if "$candidate" -I -c 'import sys; sys.exit(sys.version_info < (3, 8))' >/dev/null 2>&1; then
        PY="$(command -v "$candidate")"
        break
    fi
done
[[ -n "$PY" ]] || { echo "SKIP: python 3.8 or later is required" >&2; exit 77; }
for f in "$MODEL" "$ROOT/stealthvm.conf.example" "$ROOT/templates/profile-corpus.sh"; do
    [[ -r "$f" ]] || setup_error "missing $f"
done

SB="$(mktemp -d "${TMPDIR:-/tmp}/domain-sandbox.XXXXXX")" || setup_error "mktemp failed"
trap 'rm -rf -- "$SB"' EXIT
T="$SB/template"
mkdir -p "$SB"/{repo/lib,repo/modules,bin,run} \
         "$T"/{opt/ovmf,etc/libvirt,libvirt/images,libvirt/qemu/nvram,usr/share,usr/bin,proc,tmp,domain}

# lib/sgx-policy.sh has its own test root, STEALTHVM_SGX_SYSROOT.
# shellcheck disable=SC2016  # expanded when the copies run
redirect() {
    tr -d '\r' < "$1" | sed \
        -e 's#/opt/stealthvm#${T_ROOT}/opt#g' -e 's#/var/lib/libvirt#${T_ROOT}/libvirt#g' \
        -e 's#/etc/libvirt#${T_ROOT}/etc/libvirt#g' \
        -e 's#/usr/share/\(OVMF\|edk2\)#${T_ROOT}/usr/share/\1#g' \
        -e 's#/usr/bin/qemu-system#${T_ROOT}/usr/bin/qemu-system#g' \
        -e 's#\([ "]\)/proc/cpuinfo#\1${T_ROOT}/proc/cpuinfo#g' \
        -e 's#/sys/devices/system/cpu/online#${T_ROOT}/online#g'
}
# load_module FILE NAME: put a module into the sandbox as modules/NAME
load_module() {
    [[ -r "$1" ]] || setup_error "missing $1"
    redirect "$1" > "$SB/repo/modules/$2"
}
for f in "$ROOT"/lib/*.sh; do redirect "$f" > "$SB/repo/lib/${f##*/}"; done
cp -r "$ROOT/templates" "$SB/repo/"
# The shipped configuration, then the lines of the run
{ redirect "$ROOT/stealthvm.conf.example"; printf '\n. "$T_ROOT/case.conf"\n'; } > "$SB/repo/stealthvm.conf"

# ── stubs ──────────────────────────────────────────────────────────────────
cat > "$SB/bin/sudo" <<'EOF'
#!/usr/bin/env bash
for arg in "$@"; do
    [[ "$arg" != /* || "$arg" == "$T_ROOT"/* ]] || { printf '%s\n' "$*" >> "$T_ROOT/sudo-refused"; exit 99; }
done
case "$1" in
    # A path listed in "blind" models sudo that cannot answer.
    test) ! grep -qxF -- "${!#}" "$T_ROOT/blind" 2>/dev/null || exit 1 ;;
    chown) printf '%s\n' "$2" >> "$T_ROOT/domain/owner"; exit 0 ;;
esac
exec "$@"
EOF
# defined.xml is the stored definition. define refuses what libvirt would refuse.
{ printf '#!/usr/bin/env bash\nPY="%s" MODEL="%s"\n' "$PY" "$MODEL"; cat <<'EOF'; } > "$SB/bin/virsh"
D="$T_ROOT/domain"
field() { sed -n "s:.*<$1>\(.*\)</$1>.*:\1:p" "$D/defined.xml" | head -1; }
[[ "$1" == --version ]] && { echo 10.0.0; exit 0; }
printf '%s\n' "$*" >> "$D/calls"
case "$1" in
    list)
        [[ -f "$D/defined.xml" && "$*" != *--with-managed-save* ]] || exit 0
        if [[ "$*" == *--uuid* ]]; then field uuid; else field name; fi ;;
    domuuid) field uuid ;;
    domstate) if [[ -f "$D/running" ]]; then echo running; else echo "shut off"; fi ;;
    dominfo) echo "State: running" ;;
    dumpxml) cat "$D/defined.xml" ;;
    capabilities) cat "$D/capabilities" ;;
    define) "$PY" -I "$MODEL" check "${!#}" >&2 && cp -- "${!#}" "$D/defined.xml" ;;
    start) : > "$D/running" ;;
    attach-disk) ;;
    *) echo "virsh stub: unexpected: $*" >&2; exit 98 ;;
esac
EOF
cat > "$SB/bin/qemu-img" <<'EOF'
#!/usr/bin/env bash
echo disk > "${*: -2:1}"
printf '%s\n' "${!#}" > "$T_ROOT/domain/disk-size"
EOF
# "users" lists the accounts that exist: name group
cat > "$SB/bin/id" <<'EOF'
#!/usr/bin/env bash
group="$(sed -n "s/^${!#} //p" "$T_ROOT/users" 2>/dev/null)"
[[ -n "$group" ]] && echo "$group"
EOF
printf '#!/usr/bin/env bash\n[[ "$2" == domain ]] && exec "%s" -I "%s" schema "$1"\n' \
    "$PY" "$MODEL" > "$SB/bin/virt-xml-validate"
# On Windows, python needs native paths for the files it opens but must get every
# other argument unchanged, and it writes CR LF.
{ printf '#!/usr/bin/env bash\nPY="%s"\n' "$PY"; cat <<'EOF'; } > "$SB/bin/python3"
set -o pipefail
command -v cygpath >/dev/null || exec "$PY" "$@"
args=()
for arg in "$@"; do
    if [[ "$arg" == /*.xml || "$arg" == "$TMPDIR"/* || "$arg" == *.json ]]; then arg="$(cygpath -m "$arg")"; fi
    args+=("$arg")
done
MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' "$PY" "${args[@]}" | tr -d '\r'
EOF
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "$T_ROOT/domain/systemctl"\n' > "$SB/bin/systemctl"

# ── template root ──────────────────────────────────────────────────────────
# The identity store fixes the VM name and UUID.
cat > "$T/machines" <<'EOF'
Supported machines are:
microvm              microvm (i386)
pc                   Standard PC (i440FX + PIIX, 1996) (alias of pc-i440fx-9.0)
pc-i440fx-9.0        Standard PC (i440FX + PIIX, 1996) (default)
q35                  Standard PC (Q35 + ICH9, 2009) (alias of pc-q35-9.0)
pc-q35-9.0           Standard PC (Q35 + ICH9, 2009)
pc-q35-8.2           Standard PC (Q35 + ICH9, 2009)
EOF
printf '#!/usr/bin/env bash\n[[ "$*" == "-machine help" ]] && cat "$T_ROOT/machines"\n' \
    > "$T/usr/bin/qemu-system-x86_64"
UUID=11111111-2222-4333-8444-555555555555
printf 'VM_NAME=qa-xml\nSMBIOS_SYS_UUID=%s\n' "$UUID" > "$T/identity.env"
printf 'processor\t: 0\nvendor_id\t: GenuineIntel\nmodel name\t: synthetic\nflags\t\t: fpu vmx\n\n' > "$T/proc/cpuinfo"
printf '0-31\n' > "$T/online"
printf 'code\n' > "$T/opt/ovmf/OVMF_CODE.fd"
printf 'vars\n' > "$T/opt/ovmf/OVMF_VARS.fd"
chmod +x "$SB"/bin/* "$T/usr/bin/qemu-system-x86_64"

unset HV_POLICY SGX_MODE VM_NAME STEALTHVM_PROFILE STEALTHVM_ROOT
# fixture NAME [FROM]: create the root of a run, a copy of the template or of
# another run, and set $R to it. Generated XML contains the path of its root.
fixture() {
    local file
    R="$SB/run/$1"
    cp -r "${2:+$SB/run/}${2:-$T}" "$R"
    for file in "$R/opt/qa-xml.xml" "$R/domain/defined.xml"; do
        [[ -z "${2:-}" || ! -f "$file" ]] || sed -i "s#$SB/run/$2/#$R/#g" "$file"
    done
}
# conf LINE...: configuration lines of the run in $R
conf() { printf '%s\n' "$@" > "$R/case.conf"; }
# start_module NAME MODULE [ARGUMENT...]: run a module in the background in the
# root of NAME. Leaves rc and log there. A timeout is reported as rc 124.
start_module() {
    local dir="$SB/run/$1" module="$2"
    shift 2
    [[ -e "$dir/case.conf" ]] || : > "$dir/case.conf"
    while (( $(jobs -rp | wc -l) >= JOBS )); do wait -n; done
    (
        T_ROOT="$dir" TMPDIR="$dir/tmp" STEALTHVM_IDENTITY_FILE="$dir/identity.env" \
            STEALTHVM_SGX_SYSROOT="$dir" STEALTHVM_HOST_ROOT="$dir/host" PATH="$SB/bin:$PATH" \
            timeout 120 bash "$SB/repo/modules/$module" "$@" > "$dir/log" 2>&1
        echo "$?" > "$dir/rc"
    ) &
}
rc_of() { cat "$SB/run/$1/rc" 2>/dev/null || echo "no result"; }
log_tail() { grep -aE 'ERROR|: ' "$SB/run/$1/log" | tail -4 | sed 's/^/        | /' >&2; }
get() { "$PY" -I "$MODEL" get "$1" "$2" 2>&1 | tr -d '\r'; }
