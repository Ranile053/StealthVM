#!/usr/bin/env bash
# tests/check-host-mmio-applier.sh -- StealthVM R23 ws2b
#
# Offline gate for the applier (scripts/host/mmio_emulation_applier.py), the libvirt hook
# (templates/libvirt-hooks/qemu.d/90-stealthvm-mmio.sh) and their installation by module 39:
#   unit     tests/mmio_applier_test.py: rule validation, PID/fd lookup, state, rollback, ptrace
#   abi      ioctl numbers and structure layout, compiled from the UAPI block of the patch
#   hook     which guest and events count, arguments, failure policies, silence on stdout
#   module   install, reinstall, removal, files of others, rollback of a failed run
# No KVM, libvirt or root is used. NOT covered here: the real ioctls and a guest that reads
# MMIO (tests/live-host-mmio-applier.py), a real libvirt daemon, a real VFIO device.
#
# Exit codes: 0 pass, 1 failure, 2 setup error, 77 no Python 3.8+ (nothing was tested)
. "$(dirname -- "${BASH_SOURCE[0]}")/module-sandbox.sh"
umask 022
sections unit abi hook module

APPLIER_PY="$ROOT/scripts/host/mmio_emulation_applier.py"
PATCH="$ROOT/patches/kvm/host-mmio-read-emulation.patch"
MODULE=modules/39-host-mmio-emulation.sh
HOOK_FILE=templates/libvirt-hooks/qemu.d/90-stealthvm-mmio.sh

# ── unit ──
if in_section unit; then
    rc=0
    "$PYTHON" -I -B -c 'from pathlib import Path
import sys
for filename in sys.argv[1:]:
    compile(Path(filename).read_bytes(), filename, "exec")' \
        "$APPLIER_PY" "$ROOT/scripts/host/mmio_emulation_ctl.py" "$ROOT/tests/live-host-mmio-applier.py" \
        >"$S/out" 2>&1 || rc=$?
    is "the applier, control tool and optional live test compile" '(( rc == 0 ))'
    is "the module and hook parse as Bash" 'bash -n "$ROOT/$MODULE" && bash -n "$ROOT/$HOOK_FILE"'
    rc=0; "$PYTHON" -I "$ROOT/tests/mmio_applier_test.py" -v >"$S/out" 2>&1 || rc=$?
    is "mmio_applier_test.py ($(grep -E '^Ran ' "$S/out"))" '(( rc == 0 )) && said "^Ran [0-9]+ tests"'
    if grep -E 'skipped' "$S/out"; then echo "note: the tests above were skipped, so they were NOT verified"; fi
fi

# ── abi ──
if in_section abi; then
    "$PYTHON" -I "$APPLIER_PY" abi >"$S/abi" 2>&1
    is "the applier uses the 7.3.11 numbers 0xf0, 0xf1, 0xf2" \
        '[[ "$(cat "$S/abi")" == "ABI-TAG=kvm-mmio-read-emu size=72 register=0xc048aef0 unregister=0x4048aef1 get=0xc048aef2" ]]'
    if type -P cc >/dev/null; then
        # The lines that the patch adds to include/uapi/linux/kvm.h, compiled as they are.
        { printf '#include <stdio.h>\n#include <stddef.h>\n#include <linux/types.h>\n#include <linux/ioctl.h>\n#define KVMIO 0xAE\n'
          awk '/^\+\+\+ /{on = ($2 == "b/include/uapi/linux/kvm.h"); next} on && /^\+/{print substr($0, 2)}' "$PATCH"
          cat <<'C'
int main(void)
{
    struct kvm_mmio_read_emu *e = 0;
    printf("ABI-TAG=kvm-mmio-read-emu size=%zu register=0x%08lx unregister=0x%08lx get=0x%08lx\n", sizeof(*e),
           (unsigned long)KVM_REGISTER_MMIO_READ_EMU, (unsigned long)KVM_UNREGISTER_MMIO_READ_EMU,
           (unsigned long)KVM_GET_MMIO_READ_EMU);
#define O(f) printf(" %s=%zu+%zu", #f, offsetof(struct kvm_mmio_read_emu, f), sizeof(e->f))
    O(gpa); O(size); O(blob_addr); O(blob_len); O(bar_offset); O(vfio_fd); O(bar_index); O(flags); O(handle); O(reserved);
    printf(" repeat=%d passthrough=%d\n", KVM_MMIO_READ_EMU_REPEAT, KVM_MMIO_READ_EMU_WRITE_PASSTHROUGH);
    return 0;
}
C
        } >"$S/abi.c"
        rc=0; cc -Wall -Werror -o "$S/abi.bin" "$S/abi.c" >"$S/out" 2>&1 && "$S/abi.bin" >"$S/abi.c.out" 2>>"$S/out" || rc=1
        is "the UAPI block of the patch compiles on its own" '(( rc == 0 ))'
        is "... and gives the same numbers and size" '[[ "$(head -n 1 "$S/abi.c.out")" == "$(cat "$S/abi")" ]]'
        "$PYTHON" -I - "$APPLIER_PY" >"$S/abi.py.out" 2>"$S/out" <<'PY'
import importlib.util, sys
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("applier", sys.argv[1])
ap = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ap)
offset, names = 0, "gpa size blob_addr blob_len bar_offset vfio_fd bar_index flags handle".split()
for name, code in zip(names, "QQQQQiIII"):
    assert ap.EMU.format in ("<5Qi3I2Q",)
    width = 8 if code == "Q" else 4
    print(" %s=%d+%d" % (name, offset, width), end="")
    offset += width
print(" reserved=%d+16 repeat=%d passthrough=%d" % (offset, ap.FLAG_BITS["repeat"], ap.FLAG_BITS["write-passthrough"]))
PY
        is "... and the same field offsets and flags" '[[ -s "$S/abi.py.out" && "$(tail -n 1 "$S/abi.c.out")" == "$(cat "$S/abi.py.out")" ]]'
    else
        echo "note: no C compiler, so the layout was NOT compared with the patch"
    fi
    limits() { grep -E "$2" "$1" | grep -oE '\([0-9]+(UL)? *<< *[0-9]+\)|[0-9]+ << [0-9]+' | tr -d '()UL ' | tr '\n' ' '; }
    is "the limits are the ones in the patch" \
        '[[ "$(limits "$PATCH" "define KVM_MMIO_EMU_MAX_(SIZE|BLOB)")" == "16<<20 64<<10 " && "$(limits "$APPLIER_PY" "^MAX_(SIZE|BLOB) =")" == "16<<20 64<<10 " ]]'
fi

# ── hook ──
if in_section hook; then
    install_module "$HOOK_FILE"
    ENV_FILE="$H/opt/stealthvm/mmio-applier-env" LOG="$H/var/log/stealthvm/mmio-hook.log" HELPER="$H/usr/local/sbin/stealthvm-mmio-applier"
    for path in "$ENV_FILE" "$LOG" "$HELPER"; do
        grep -qF "=\"$path\"" "$R/$HOOK_FILE" || setup_error "hook path was not redirected: $path"
    done
    printf '#!%s\nprintf "%%s\\n" "$*" >>"%s/calls"\nprintf "%%s\\n" "$@" >"%s/args"\necho "helper output"; echo "helper error" >&2\nexit "$(cat "%s/helper.rc")"\n' \
        "$REAL_BASH" "$S" "$S" "$S" >"$HELPER"
    chmod 755 "$HELPER"
    config() { printf '# StealthVM R23 ws2b\nVM_NAME=%s\nINTERFACE_DIR=%s\nPOLICY=%s\n' "$1" "${3:-/run/x y}" "$2" >"$ENV_FILE"; chmod 600 "$ENV_FILE"; }
    # hook HELPER_RC ARG...: stdout goes to $S/stdout, because libvirt takes it as the new domain XML
    hook() {
        echo "$1" >"$S/helper.rc"; shift
        : >"$S/calls"; : >"$S/args"; rm -rf -- "${LOG%/*}"; rc=0
        if [[ -n "${log_target:-}" ]]; then mkdir -p "${LOG%/*}"; link "$log_target" "$LOG"; fi
        echo '<domain><name>x</name></domain>' >"$S/xml"
        in_sandbox "$REAL_BASH" "$R/$HOOK_FILE" "$@" >"$S/stdout" 2>"$S/out" <"$S/xml" || rc=$?
    }
    calls() { cat "$S/calls"; }
    quiet() { (( rc == 0 )) && [[ ! -s "$S/stdout" && ! -s "$S/out" && ! -s "$S/calls" && ! -e "$LOG" ]]; }
    APPLY="--interface-dir /run/x y apply --domain=vm1"

    config vm1 fail-safe
    for event in "started begin" "reconnect begin"; do
        hook 0 vm1 $event -
        is "$event applies the rules to the configured guest" '(( rc == 0 )) && [[ "$(calls)" == "$APPLY" && ! -s "$S/stdout" ]]'
    done
    is "interface path with a space is one argument" '[[ "$(cat "$S/args")" == "$(printf "%s\n" --interface-dir "/run/x y" apply --domain=vm1)" ]]'
    is "the log is private and has the result" '[[ "$(stat -c %a "$LOG")" == 600 ]] && grep -q "vm1 reconnect/begin: applier .* rc=0: helper output | helper error" "$LOG"'
    printf 'unchanged\n' >"$S/log-target"
    log_target="$S/log-target" hook 0 vm1 started begin -
    is "a log symlink is never followed" '(( rc == 0 )) && [[ "$(calls)" == "$APPLY" && "$(cat "$S/log-target")" == unchanged && ! -s "$S/stdout" ]]'
    hook 0 vm1 release end shutdown
    is "release end only cleans up" '(( rc == 0 )) && [[ "$(calls)" == cleanup && ! -s "$S/stdout" ]]'
    for args in "vm1 prepare begin -" "vm1 start begin -" "vm1 stopped end -" "vm1 migrate begin -" "vm1 restore begin -" "vm1 attach begin -" \
                "vm1 started end -" "vm1" "" "vm10 started begin -" "vm started begin -" "VM1 started begin -" "* started begin -" "vm10 release end -"; do
        set -f; hook 1 $args; set +f
        is "nothing happens for: ${args:-no arguments}" quiet
    done
    hook 1 "" started begin -; is "nothing happens for an empty name" quiet

    for event in "started begin" "reconnect begin" "release end"; do
        hook 4 vm1 $event -
        is "fail-safe: $event succeeds although the applier fails" '(( rc == 0 )) && [[ -s "$S/calls" ]] && grep -q "rc=4" "$LOG"'
    done
    config vm1 fail-closed
    hook 4 vm1 started begin -
    is "fail-closed: started begin fails, with a reason and an empty stdout" '(( rc == 1 )) && said "could not be applied to vm1" && [[ ! -s "$S/stdout" ]]'
    for event in "reconnect begin" "release end"; do
        hook 4 vm1 $event -
        is "fail-closed: $event still succeeds, because libvirt would kill the guest" '(( rc == 0 )) && [[ -s "$S/calls" ]]'
    done
    hook 0 vm1 started begin -; is "fail-closed: a good run succeeds" '(( rc == 0 ))'
    hook 4 vm2 started begin -; is "fail-closed: another guest is not affected" quiet
    mv "$HELPER" "$HELPER.off"
    hook 0 vm1 started begin -; is "fail-closed: a missing applier stops the guest" '(( rc == 1 )) && grep -q "not executable" "$LOG"'
    config vm1 fail-safe
    hook 0 vm1 started begin -; is "fail-safe: a missing applier is logged" '(( rc == 0 )) && grep -q "not executable" "$LOG"'
    mv "$HELPER.off" "$HELPER"
    chmod 777 "$HELPER"
    hook 0 vm1 started begin -; is "a writable helper is never executed" '(( rc == 0 )) && [[ ! -s "$S/calls" ]] && grep -q untrusted "$LOG"'
    chmod 755 "$HELPER"
    chmod 666 "$ENV_FILE"
    hook 0 vm1 started begin -; is "writable settings are refused" quiet
    config vm1 fail-closed; printf 'VM_NAME=vm2\n' >>"$ENV_FILE"
    hook 0 vm1 started begin -; is "ambiguous settings select no guest" quiet

    config 'a b$(touch '"$S"'/pwned)*' fail-safe '/run/$(id)'
    hook 0 'a b$(touch '"$S"'/pwned)*' started begin -
    is "values are used as text, never run" '[[ ! -e "$S/pwned" && "$(calls)" == "--interface-dir /run/\$(id) apply --domain=a b\$(touch $S/pwned)*" ]]'
    config "" fail-closed; hook 1 "" started begin -; is "an empty VM_NAME matches nobody" quiet
    rm -f "$ENV_FILE"; hook 1 vm1 started begin -; is "without the settings no guest is touched" quiet
    config vm1 fail-closed; mv "$ENV_FILE" "$ENV_FILE.real"; link "$ENV_FILE.real" "$ENV_FILE"
    hook 1 vm1 started begin -; is "settings behind a symlink are not used" quiet
    is "the hook does not call virsh or source its settings" '! grep -vE "^[[:space:]]*#" "$ROOT/$HOOK_FILE" | grep -qE "virsh|(^|[[:space:]])(source|\.)[[:space:]]"'
fi

# ── module ──
if in_section module; then
    install_module lib/common.sh lib/file-txn.sh "$MODULE" "$HOOK_FILE"
    install_mmio_tools
    mkdir -p "$S/blobs" "$H/etc/libvirt/hooks/qemu.d"
    chmod 700 "$H/etc/libvirt/hooks"
    printf 'admin hook\n' >"$H/etc/libvirt/hooks/qemu"; printf 'admin hook 2\n' >"$H/etc/libvirt/hooks/qemu.d/10-admin"
    printf '\x01\x02\x03\x04\x05\x06\x07\x08' >"$S/blobs/a.bin"
    IFACE="$H/run/stealthvm/mmio-emu" APPLIER="$H/usr/local/sbin/stealthvm-mmio-applier"
    HOOK="$H/etc/libvirt/hooks/qemu.d/90-stealthvm-mmio.sh" ENV_FILE="$H/opt/stealthvm/mmio-applier-env"
    RULE="gpa=0xf0000000 size=0x1000 blob=$S/blobs/a.bin"
    module() {   # ENABLED [LINE...]
        { printf 'HOST_MMIO_EMULATION=%s\nHOST_MMIO_EMULATION_INTERFACE_DIR=%q\nVM_NAME=vm1\nHOST_MMIO_EMULATION_RULES=(%q)\n' "$1" "$IFACE" "$RULE"
          (( $# < 2 )) || printf '%s\n' "${@:2}"; } >"$R/stealthvm.conf"
        run "$MODULE"
    }
    others() { snap "$H/etc" | grep -v "/90-stealthvm-mmio.sh$"; }
    installed() { snap "$APPLIER" "$HOOK" "$ENV_FILE"; stat -c '%i' "$APPLIER" "$HOOK" "$ENV_FILE"; }
    no_leftovers() { [[ -z "$(find "$H" -name '.stealthvm-mmio*' -o -name '*.txn.*')" ]]; }
    before_etc="$(others)"

    module false
    is "disabled and never enabled: nothing is created" '(( rc == 0 )) && [[ ! -e "$APPLIER" && ! -e "$HOOK" && ! -e "$ENV_FILE" && ! -e "$IFACE" ]]'
    module true
    is "enabling installs the applier, the hook and its settings" '(( rc == 0 )) && [[ "$(stat -c %a "$APPLIER" "$HOOK" "$ENV_FILE" | tr "\n" " ")" == "755 755 600 " ]]'
    is "... with the right contents" 'cmp -s "$R/scripts/host/mmio_emulation_applier.py" "$APPLIER" && cmp -s "$R/$HOOK_FILE" "$HOOK" && [[ "$(tail -n +2 "$ENV_FILE")" == "VM_NAME=vm1"$'"'\n'"'"INTERFACE_DIR=$IFACE"$'"'\n'"'"POLICY=fail-safe" ]]'
    is "... and leaves nothing behind" no_leftovers
    is "... and says that libvirt must notice the first hook" 'said "libvirtd"'
    is "the hooks of the administrator are untouched" '[[ "$(others)" == "$before_etc" && "$(stat -c %a "$H/etc/libvirt/hooks")" == 700 ]]'
    before="$(installed)"; module true
    is "a second run changes no installed file" '(( rc == 0 )) && [[ "$(installed)" == "$before" ]] && ! said "libvirtd"'
    chmod 777 "$HOOK"; echo "# old version" >>"$APPLIER"; module true 'VM_NAME="other vm"' HOST_MMIO_EMULATION_HOOK_POLICY=fail-closed
    is "a changed file, mode, name or policy is brought up to date" '(( rc == 0 )) && cmp -s "$R/scripts/host/mmio_emulation_applier.py" "$APPLIER" && [[ "$(stat -c %a "$HOOK")" == 755 ]] && grep -qx "VM_NAME=other vm" "$ENV_FILE" && grep -qx "POLICY=fail-closed" "$ENV_FILE"'

    # Exercise the installed hook with a recorder, then restore the managed
    # executable. The recorder has no ownership marker and must not be adopted.
    mv -- "$APPLIER" "$S/saved-applier"
    printf '#!%s\nprintf "%%s\\n" "$*" >>"%s/calls"\n' "$REAL_BASH" "$S" >"$APPLIER"; : >"$S/calls"
    chmod 755 "$APPLIER"
    run_installed /etc/libvirt/hooks/qemu.d/90-stealthvm-mmio.sh "other vm" started begin -
    run_installed /etc/libvirt/hooks/qemu.d/90-stealthvm-mmio.sh vm1 started begin -
    is "the installed hook reads the installed settings" '[[ "$(cat "$S/calls")" == "--interface-dir $IFACE apply --domain=other vm" ]]'
    mv -f -- "$S/saved-applier" "$APPLIER"

    module true
    is "the original target and default policy can be restored" '(( rc == 0 )) && grep -qx VM_NAME=vm1 "$ENV_FILE" && grep -qx POLICY=fail-safe "$ENV_FILE"'
    contents() { snap "$APPLIER" "$HOOK" "$ENV_FILE" "$IFACE" | grep -v '/\.lock$'; }
    before="$(contents)"
    inodes="$(stat -c '%i' "$APPLIER" "$HOOK" "$ENV_FILE")"
    same() { [[ "$(contents)" == "$before" && "$(stat -c '%i' "$APPLIER" "$HOOK" "$ENV_FILE")" == "$inodes" ]] && no_leftovers; }
    for bad in 'VM_NAME=' 'VM_NAME=../x' "VM_NAME=\$'a\nPOLICY=x'" 'HOST_MMIO_EMULATION_HOOK_POLICY=open' 'HOST_MMIO_EMULATION_INTERFACE_DIR=run/x'; do
        module true "$bad"; is "refused without a change: $bad" '(( rc != 0 )) && same'
    done
    module true VM_NAME=vm2 'HOST_MMIO_EMULATION_RULES=("gpa=1 size=8 blob=x")'
    is "bad rules also undo the installation" '(( rc != 0 )) && said "cannot read blob file|not 8-byte" && [[ "$(contents)" == "$before" ]] && no_leftovers'
    module true; before="$(installed)"
    stub mv '[[ "${!#}" != */90-stealthvm-mmio.sh ]] || exit 1; exec "$(type -P -a mv | tail -n 1)" "$@"'; echo "# old" >>"$HOOK"
    echo "# old" >>"$APPLIER"; old="$(snap "$APPLIER" "$HOOK" "$ENV_FILE")"; module true VM_NAME=vm3; unstub mv
    is "if the hook cannot be installed, the other files go back too" '(( rc != 0 )) && [[ "$(snap "$APPLIER" "$HOOK" "$ENV_FILE")" == "$old" ]]'

    module true; chmod 777 "$IFACE"; module true; chmod 755 "$IFACE"
    is "a directory that others can write to is refused" '(( rc != 0 )) && said "can be written by group or others"'
    before="$(contents)"
    mkdir "$S/other"; link "$S/other" "$H/run/alias"
    module true "HOST_MMIO_EMULATION_INTERFACE_DIR=$H/run/alias/new"
    is "a symlink above a new interface is refused before any writes" '(( rc != 0 )) && [[ ! -e "$S/other/new" && "$(contents)" == "$before" ]]'
    chmod 777 "$H/etc/libvirt/hooks/qemu.d"
    module true VM_NAME=vm2
    is "a writable hook directory prevents installation" '(( rc != 0 )) && [[ "$(contents)" == "$before" ]]'
    chmod 755 "$H/etc/libvirt/hooks/qemu.d"
    module true
    : >"$S/none"; mkdir -p "$H/run/stealthvm/mmio-applier"; echo '{}' >"$H/run/stealthvm/mmio-applier/vm-5.json"
    module false
    is "disabling removes the three files and the staged rules" '(( rc == 0 )) && [[ ! -e "$APPLIER" && ! -e "$HOOK" && ! -e "$ENV_FILE" && ! -e "$IFACE/manifest.json" ]]'
    is "... tells how to take the rules out of a running guest" 'said "remove --domain" && [[ -e "$H/run/stealthvm/mmio-applier/vm-5.json" ]]'
    is "... and leaves the hooks of the administrator" '[[ "$(others)" == "$before_etc" ]]'
    module false; is "disabling again succeeds" '(( rc == 0 ))'

    for file in "$APPLIER" "$HOOK" "$ENV_FILE"; do
        printf "somebody else's\\n# StealthVM R23 ws2b\\n" >"$file"
        module true; is "a file of somebody else is not overwritten: ${file##*/}" '(( rc != 0 )) && said "덮어쓰지 않음" && [[ "$(cat "$file")" == "somebody else"* && ! -e "$IFACE/manifest.json" ]]'
        module false; is "... nor removed" '(( rc == 0 )) && [[ "$(cat "$file")" == "somebody else"* ]]'
        rm -f -- "$file"
    done
    echo target >"$S/target"; link "$S/target" "$HOOK"
    module true; is "a symlink in place of the hook is refused" '(( rc != 0 )) && [[ -L "$HOOK" && "$(cat "$S/target")" == target ]]'
    rm -f -- "$HOOK"
    is "no command that reaches a guest or a service was called" '! logged "^(virsh|systemctl|modprobe) "'
fi
finish
