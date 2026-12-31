#!/usr/bin/env bash
# R23-06/07. Exercise only the two cleanup paths in a disposable tree.
# sudo, depmod, modinfo and the service manager never run on this host.
#
#   KVM     install_and_reload() of modules/08 inside its host swap. A step that
#           fails restores modules, index and modprobe.d fragments; a module set
#           that is not proven to be one complete build for this host is refused
#           before anything is touched.
#   anchor  am_uninstall() of modules/27 and the SET path of its libvirt hook.
#
# Exit: 0 pass | 1 fail | 77 the KVM part passed, but the anchor sources are not in
# this copy (NOT a pass)
set -Eeuo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
work=$(mktemp -d "${TMPDIR:-/tmp}/host-rollback.XXXXXX")
trap 'command rm -rf -- "$work"' EXIT
source "$root/tests/sandbox-tools.sh"; deny_host_tools "$work/denied"   # H3
fail() { echo "FAIL: $*" >&2; exit 1; }
log_info() { :; }
log_ok() { :; }
log_step() { :; }
log_warn() { echo "$*" >&2; }
log_err() { echo "$*" >&2; }
log() { echo "$*"; }
die() { echo "$*" >&2; exit 1; }
die_m() { die "$@"; }
have() { [[ $1 == systemctl ]]; }

# Copy definitions only. There is no production path override.
kvm_functions=(arm_rollback disarm_rollback save_host_file restore_host_file begin_host_swap
    rollback_host_swap commit_host_swap verify_kvm_set install_and_reload)
tr -d '\r' < "$root/modules/08-kvm-patch.sh" > "$work/08.sh"
{
    sed -n '/^KVM_[A-Z_]*=/p; /^declare -A KVM_/p' "$work/08.sh"
    for name in "${kvm_functions[@]}"; do sed -n "/^$name() {/,/^}/p" "$work/08.sh"; done
} | sed 's|/lib/modules/|$case_dir/lib/modules/|g' > "$work/install.sh"
source "$work/install.sh"
declare -F "${kvm_functions[@]}" >/dev/null || fail "missing functions"

KERNEL_VERSION=test
resolve_backup_parent() { KVM_BACKUP_PARENT="$case_dir/backup"; }
detect_cpu() { [[ $mode != unknown-cpu ]] || die "unknown CPU"; CPU_TYPE=intel; }
sudo() {
    local cmd=$1 dest=${!#} arg
    shift
    for arg in "$@"; do
        [[ $arg != /* || $arg == "$case_dir/"* ]] || die "outside sandbox: $arg"
    done
    # Everything that changes a file under updates/ leaves a trace.
    [[ $cmd != @(install|cp|rm) || $dest != "$updates/"* ]] || echo "$cmd $dest" >> "$case_dir/touched"
    case $cmd in
        depmod)
            [[ $* == "-a $KERNEL_VERSION" ]] || die "unexpected depmod arguments"
            echo depmod >> "$case_dir/actions"
            if [[ $mode != complete && ( ! -f "$case_dir/attempted" || $mode == index-error ) ]]; then
                touch "$case_dir/attempted"
                echo broken > "$case_dir/index"
                return 1
            fi
            cat "$updates"/*.ko > "$case_dir/index"
            ;;
        install)
            if [[ $dest == "$updates/$mode" ]]; then
                echo truncated > "$dest"
                return 1
            fi
            command install "$@"
            ;;
        cp)
            [[ $mode != restore-error || $dest != "$updates/kvm.ko" ]] || return 1
            command cp "$@"
            ;;
        rm)
            [[ $mode != remove-error ]] || return 1
            command rm "$@"
            ;;
        modinfo)
            case "$*" in
                "-F vermagic "*) [[ $mode != no-vermagic ]] || return 1; echo "$KERNEL_VERSION SMP" ;;
                "-k $KERNEL_VERSION -F filename "*) echo "$updates/$dest.ko" ;;
                *) die "unexpected modinfo arguments" ;;
            esac
            ;;
        mkdir|mktemp|test|cmp|sha256sum) command "$cmd" "$@" ;;
        *) die "unexpected command: $cmd" ;;
    esac
}

# record <module...>: what build_kvm_module leaves behind after building these.
record() { ( cd "$srcdir" && { echo "# release=$KERNEL_VERSION"; sha256sum "$@"; } > "$KVM_BUILD_RECORD" ); }

# A host with an older generation (no kvm-intel.ko, two of the fragments) and a
# tree with a complete new build.
new_case() {
    case_dir="$work/$mode"
    STEALTHVM_KERNEL_SRC="$case_dir/source"
    srcdir="$STEALTHVM_KERNEL_SRC/arch/x86/kvm"
    updates="$case_dir/lib/modules/$KERNEL_VERSION/updates"
    conf="$case_dir/modprobe.d"
    CPUID16_MODPROBE_CONF="$conf/cpuid16.conf"
    VMCALL_UD_MODPROBE_CONF="$conf/vmcall.conf"
    SVM_MSR_FIDELITY_MODPROBE_CONF="$conf/svm-msr.conf"
    FEATCTL_MODPROBE_CONF="$conf/feature-control.conf"
    INTEL_DEBUGCTL_MODPROBE_CONF="$conf/intel-debugctl.conf"
    mkdir -p "$srcdir" "$updates" "$conf"
    for name in kvm.ko kvm-intel.ko kvm-amd.ko; do
        echo "new $name" > "$srcdir/$name"
        [[ $name == kvm-intel.ko ]] || echo "old $name" > "$updates/$name"
    done
    record kvm.ko kvm-intel.ko kvm-amd.ko
    echo "old cpuid16" > "$CPUID16_MODPROBE_CONF"
    echo "old svm-msr" > "$SVM_MSR_FIDELITY_MODPROBE_CONF"
    cp -r "$updates" "$case_dir/original"
    cp -r "$conf" "$case_dir/original.conf"
    cat "$updates"/*.ko > "$case_dir/index"
    cp "$case_dir/index" "$case_dir/index.before"
    : > "$case_dir/actions"
    : > "$case_dir/touched"
}

# The build arm of main() without the build itself: the fragments go first, one of
# them that did not exist is already written again.
swap() {
    rc=0
    (
        begin_host_swap
        command rm -f "$CPUID16_MODPROBE_CONF" "$SVM_MSR_FIDELITY_MODPROBE_CONF"
        echo "new vmcall" > "$VMCALL_UD_MODPROBE_CONF"
        install_and_reload
        commit_host_swap
    ) > "$case_dir/log" 2>&1 || rc=$?
}

for mode in kvm.ko kvm-intel.ko kvm-amd.ko depmod index-error restore-error remove-error; do
    new_case
    swap
    [[ $rc == 1 ]] || fail "$mode: unexpected status $rc"
    if [[ $mode == *.ko ]]; then
        [[ ! -s "$case_dir/actions" ]] || fail "$mode: index was touched"
    elif [[ $mode == restore-error || $mode == remove-error ]]; then
        [[ $(wc -l < "$case_dir/actions") == 1 ]] || fail "$mode: mixed generation indexed"
    else
        [[ $(wc -l < "$case_dir/actions") == 2 ]] || fail "$mode: missing index retry"
    fi
    if [[ $mode == *-error ]]; then
        grep -q 'KVM 모듈·색인 롤백 불완전' "$case_dir/log" || fail "$mode: recovery error hidden"
    else
        diff -r "$case_dir/original" "$updates" || fail "$mode: module mismatch"
        cmp "$case_dir/index.before" "$case_dir/index" || fail "$mode: index mismatch"
        grep -q 'KVM 모듈·색인 롤백 완료' "$case_dir/log" || fail "$mode: rollback missing"
    fi
    # The load options have their own result, whatever became of the modules.
    if [[ $mode == remove-error ]]; then
        grep -q 'modprobe 설정 롤백 불완전' "$case_dir/log" || fail "$mode: fragment left behind silently"
    else
        diff -r "$case_dir/original.conf" "$conf" || fail "$mode: fragment mismatch"
        grep -q 'modprobe 설정 롤백 완료' "$case_dir/log" || fail "$mode: fragment rollback missing"
    fi
    echo "ok: rollback $mode"
done

# No proof of a complete set from one build: refused before the first change.
for mode in no-record no-common no-vendor vanished rebuilt leftover other-release no-vermagic unknown-cpu; do
    new_case
    case $mode in
        no-record) rm "$srcdir/$KVM_BUILD_RECORD" ;;
        no-common) rm "$srcdir/kvm.ko"; record kvm-intel.ko kvm-amd.ko ;;
        no-vendor) rm "$srcdir/kvm-intel.ko"; record kvm.ko kvm-amd.ko ;;
        vanished) rm "$srcdir/kvm-intel.ko" ;;
        rebuilt) echo "from another build" > "$srcdir/kvm-intel.ko" ;;
        leftover) record kvm.ko kvm-intel.ko ;;
        other-release) sed -i 's/^# release=.*/# release=older/' "$srcdir/$KVM_BUILD_RECORD" ;;
    esac
    swap
    [[ $rc == 1 ]] || fail "$mode: unexpected status $rc"
    grep -q '설치 거부' "$case_dir/log" || fail "$mode: refused for another reason"
    [[ ! -s "$case_dir/touched" && ! -s "$case_dir/actions" ]] || fail "$mode: touched the release path"
    diff -r "$case_dir/original" "$updates" || fail "$mode: module mismatch"
    diff -r "$case_dir/original.conf" "$conf" || fail "$mode: fragment mismatch"
    echo "ok: refused $mode"
done

mode=complete
new_case
swap
[[ $rc == 0 ]] || { cat "$case_dir/log"; fail "$mode: unexpected status $rc"; }
for name in kvm.ko kvm-intel.ko kvm-amd.ko; do
    cmp "$srcdir/$name" "$updates/$name" || fail "$mode: $name not installed"
done
cat "$updates"/*.ko | cmp - "$case_dir/index" || fail "$mode: index mismatch"
[[ ! -e "$CPUID16_MODPROBE_CONF" && -e "$VMCALL_UD_MODPROBE_CONF" ]] || fail "$mode: rolled back after the commit"
echo "ok: install $mode"

anchor="$root/modules/27-anchor-migration.sh"
hook="$root/templates/libvirt-hooks/qemu.d/85-stealthvm-anchor.sh"
if [[ ! -r $anchor || ! -r $hook ]]; then
    echo "SKIP: the anchor cases did not run, ${anchor#"$root/"} or ${hook#"$root/"} is missing" >&2
    echo "      (exit 77 = not verified, NOT a pass)" >&2
    exit 77
fi
tr -d '\r' < "$anchor" | sed -n '/^am_uninstall() {/,/^}/p' > "$work/uninstall.sh"
source "$work/uninstall.sh"
declare -F am_uninstall >/dev/null || fail "missing functions"

systemctl() {
    local unit=${!#}
    echo "$*" >> "$case_dir/actions"
    case $1 in
        show)
            if [[ $2 == --property=FragmentPath ]]; then
                [[ $mode != bus-error ]] || return 1
                [[ $mode != foreign ]] || { echo "/foreign/$unit"; return 0; }
                if [[ -e "$case_dir/$unit" ]]; then echo "$case_dir/$unit"; fi
            elif [[ $unit == *.service && $mode == busy ]]; then
                echo deactivating
            else
                echo inactive
            fi
            ;;
        disable) [[ $* == "disable --now gc.timer" && $mode != timer-error ]] ;;
        stop) [[ $* == "stop gc.service" && $mode != service-error ]] ;;
        daemon-reload) [[ $mode != reload-error ]] ;;
        *) die "unexpected systemctl command" ;;
    esac
}
for mode in bus-error foreign timer-error service-error busy pending rm-error reload-error clean; do
    case_dir="$work/$mode"
    HOOK_DIR="$case_dir/hooks"
    HOOK_FILE_NAME=hook
    COOKIE_DIR="$case_dir/cookies"
    HELPER_DST="$case_dir/helper"
    ENV_FILE="$case_dir/env"
    TMPFILES_DST="$case_dir/tmpfiles"
    GC_TIMER_DST="$case_dir/gc.timer"
    GC_SERVICE_DST="$case_dir/gc.service"
    mkdir -p "$HOOK_DIR" "$COOKIE_DIR/send" "$COOKIE_DIR/recv"
    touch "$HOOK_DIR/hook" "$HELPER_DST" "$ENV_FILE" "$TMPFILES_DST" "$GC_TIMER_DST" "$GC_SERVICE_DST"
    [[ $mode != pending ]] || echo pending > "$COOKIE_DIR/recv/keep"
    rc=0
    (
        rm() {
            echo delete >> "$case_dir/actions"
            [[ $mode != rm-error ]] || return 1
            command rm "$@"
        }
        am_uninstall
    ) > "$case_dir/log" 2>&1 || rc=$?
    if [[ $mode == clean ]]; then
        [[ $rc == 0 && ! -e "$HELPER_DST" && ! -e "$HOOK_DIR/hook" && ! -e "$GC_TIMER_DST" &&
           ! -e "$GC_SERVICE_DST" && ! -e "$ENV_FILE" && ! -e "$TMPFILES_DST" &&
           ! -e "$COOKIE_DIR/send" && ! -e "$COOKIE_DIR/recv" ]] || fail "incomplete cleanup"
        grep -E '^(disable|stop|show --property=ActiveState|delete|daemon-reload)' "$case_dir/actions" > "$case_dir/order"
        diff - "$case_dir/order" <<'EXPECTED' || fail "cleanup order"
disable --now gc.timer
show --property=ActiveState --value gc.timer
stop gc.service
show --property=ActiveState --value gc.service
delete
delete
delete
daemon-reload
EXPECTED
        ( am_uninstall ) >/dev/null || fail "second cleanup failed"
    else
        [[ $rc == 1 ]] || fail "$mode: unexpected status $rc"
        ! grep -q uninstalled "$case_dir/log" || fail "$mode: reported success"
        case $mode in
            pending) [[ -s "$COOKIE_DIR/recv/keep" && -f "$HELPER_DST" ]] || fail "pending cookie lost" ;;
            rm-error) [[ -f "$HOOK_DIR/hook" ]] || fail "continued after rm failure" ;;
            reload-error) grep -q 'daemon-reload' "$case_dir/log" || fail "reload failure hidden" ;;
            *) [[ -f "$HOOK_DIR/hook" && -f "$ENV_FILE" && -d "$COOKIE_DIR/send" &&
                  -f "$GC_TIMER_DST" && -f "$GC_SERVICE_DST" ]] || fail "$mode: premature removal" ;;
        esac
    fi
    echo "ok: uninstall $mode"
done

# 실제 이관 훅의 SET 경로만 가져온다. 응답 실패 후에는 자동 재전송하지 않는다.
(
    root="$(cd "$(dirname "$0")/.." && pwd)"
    recv="$(mktemp -d)"; trap 'rm -rf -- "$recv"' EXIT
    RECV_DIR="$recv"; LOG="$recv/log"; HELPER=fake_helper
    get_vm_uuid() { echo 11111111-2222-4333-8444-555555555555; }
    get_qemu_pid() { echo 42; }
    uuid_tag() { echo tag; }
    log() { echo "$*" >>"$LOG"; }
    fake_helper() { echo invocation >>"$LOG"; command rm -f -- "$3"; return 4; }
    source <(sed -n '/^cookie_latest_in_recv()/p; /^do_set() {/,/^}/p' "$root/templates/libvirt-hooks/qemu.d/85-stealthvm-anchor.sh")
    echo fixture >"$recv/$(get_vm_uuid)-1.cookie"
    do_set
    echo newer >"$recv/$(get_vm_uuid)-2.cookie"
    do_set
    grep -q 'OUTCOME_UNKNOWN' "$LOG"
    grep -q 'BLOCKED' "$LOG"
    [[ "$(grep -c invocation "$LOG")" == 1 ]]
    grep -qx fixture "$recv/.$(get_vm_uuid).set-pending/input"
    echo "ok: ambiguous SET quarantined without replay"
)
