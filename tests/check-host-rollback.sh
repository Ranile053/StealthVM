#!/usr/bin/env bash
# R23-06/07. Exercise only the two cleanup paths in a disposable tree.
# sudo, depmod, modinfo and the service manager never run on this host.
set -Eeuo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
work=$(mktemp -d "${TMPDIR:-/tmp}/host-rollback.XXXXXX")
trap 'command rm -rf -- "$work"' EXIT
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

# Copy function definitions only. There is no production path override.
tr -d '\r' < "$root/modules/08-kvm-patch.sh" |
    sed -n '/^install_and_reload() {/,/^}/p' |
    sed 's|/lib/modules/|$case_dir/lib/modules/|g' > "$work/install.sh"
tr -d '\r' < "$root/modules/27-anchor-migration.sh" |
    sed -n '/^am_uninstall() {/,/^}/p' > "$work/uninstall.sh"
source "$work/install.sh"
source "$work/uninstall.sh"
declare -F install_and_reload am_uninstall >/dev/null || fail "missing functions"

KERNEL_VERSION=test
modinfo() { echo "$KERNEL_VERSION"; }
resolve_backup_parent() { KVM_BACKUP_PARENT="$case_dir/backup"; }
sudo() {
    local cmd=$1 dest=${!#} arg
    shift
    for arg in "$@"; do
        [[ $arg != /* || $arg == "$case_dir/"* ]] || die "outside sandbox: $arg"
    done
    case $cmd in
        depmod)
            [[ $* == "-a $KERNEL_VERSION" ]] || die "unexpected depmod arguments"
            echo depmod >> "$case_dir/actions"
            if [[ ! -f "$case_dir/attempted" || $mode == index-error ]]; then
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
        mkdir|mktemp) command "$cmd" "$@" ;;
        *) die "unexpected command: $cmd" ;;
    esac
}

for mode in kvm.ko kvm-intel.ko kvm-amd.ko depmod index-error restore-error remove-error; do
    case_dir="$work/$mode"
    STEALTHVM_KERNEL_SRC="$case_dir/source"
    srcdir="$STEALTHVM_KERNEL_SRC/arch/x86/kvm"
    updates="$case_dir/lib/modules/$KERNEL_VERSION/updates"
    mkdir -p "$srcdir" "$updates"
    for name in kvm.ko kvm-intel.ko kvm-amd.ko; do
        echo "new $name" > "$srcdir/$name"
        [[ $name == kvm-intel.ko ]] || echo "old $name" > "$updates/$name"
    done
    cp -r "$updates" "$case_dir/original"
    cat "$updates"/*.ko > "$case_dir/index"
    cp "$case_dir/index" "$case_dir/index.before"
    : > "$case_dir/actions"
    rc=0
    ( install_and_reload ) > "$case_dir/log" 2>&1 || rc=$?
    [[ $rc == 1 ]] || fail "$mode: unexpected status $rc"
    if [[ $mode == *.ko ]]; then
        [[ ! -s "$case_dir/actions" ]] || fail "$mode: index was touched"
    elif [[ $mode == restore-error || $mode == remove-error ]]; then
        [[ $(wc -l < "$case_dir/actions") == 1 ]] || fail "$mode: mixed generation indexed"
    else
        [[ $(wc -l < "$case_dir/actions") == 2 ]] || fail "$mode: missing index retry"
    fi
    if [[ $mode == *-error ]]; then
        grep -q '롤백 불완전' "$case_dir/log" || fail "$mode: recovery error hidden"
    else
        diff -r "$case_dir/original" "$updates" || fail "$mode: module mismatch"
        cmp "$case_dir/index.before" "$case_dir/index" || fail "$mode: index mismatch"
        grep -q '롤백 완료' "$case_dir/log" || fail "$mode: rollback missing"
    fi
    echo "ok: rollback $mode"
done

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
