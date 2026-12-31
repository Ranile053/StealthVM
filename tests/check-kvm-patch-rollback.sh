#!/usr/bin/env bash
# M6: KVM 패치, 빌드, 설치 중 하나라도 실패하면 커널 소스와 설치된 모듈이 원래대로 돌아가야 한다.
# 복원을 확인하지 못했으면 원본이 보존되었다고 하지 않고 백업을 남겨야 한다.
# 작은 가짜 커널 트리에 실제 patch(1) 를 쓰고, make 와 depmod 는 대역을 쓴다.
# 종료 코드: 0 통과, 1 실패, 2 준비 오류
. "$(dirname -- "${BASH_SOURCE[0]}")/module-sandbox.sh"
command -v patch >/dev/null || setup_error "patch(1) 이 필요합니다"

install_module lib/common.sh lib/profile-env.sh lib/tsx-policy.sh lib/file-txn.sh lib/kvm-patch.sh \
    modules/{17-hv-msr-hardening,19-rdtsc-shaping,21-preempt-timer-latency,23-vm-uuid-plumbing}.sh \
    modules/{24-fastpath-nested,27-anchor-migration,28-sidechan-msrs}.sh \
    templates/rdtsc/stealthvm-rdtsc-shape-apply templates/rdtsc/stealthvm-rdtsc-shape.service \
    templates/systemd/stealthvm-anchor-cookie-gc.service templates/systemd/stealthvm-anchor-cookie-gc.timer \
    templates/systemd/tmpfiles.d/stealthvm-anchor.conf templates/libvirt-hooks/qemu.d/85-stealthvm-anchor.sh \
    templates/stealthvm-anchor-helper.c templates/systemd/stealthvm-hv-salt.service templates/hv-salt/stealthvm-hv-salt-apply \
    templates/libvirt-hooks/qemu.d/80-stealthvm-vm-uuid.sh
echo 'int main(void) { return 0; }' >"$R/templates/stealthvm-set-vm-uuid.c"

PREFIX="$H/opt/stealthvm" TREE="$H/usr/src/linux" KVM="$H/usr/src/linux/arch/x86/kvm" RUNDIR="$H/var/lib/stealthvm/run"
UPDATES="$H/lib/modules/test/updates"
printf 'HOST_TSC_HZ=2500000000\n' >"$PREFIX/tsc-env"
printf 'STEALTHVM_PROFILE_NAME=spr-sp\nSTEALTHVM_PROFILE_INT=4\nSTEALTHVM_PROFILE_ARCH_CAP=0x1\nSTEALTHVM_PROFILE_TSX_CTRL=0x3\n' >"$PREFIX/profile-env"
mkdir -p "$H/sys/module/kvm/parameters" "$H/sys/module/kvm_intel/parameters"; echo N >"$H/sys/module/kvm/parameters/ignore_msrs"
BASE=(STEALTHVM_SEED=unit-test KVM_PATCH=true KVM_SRC_DIR="$TREE" STEALTHVM_NESTED_VMX_MASK_PROFILE=spr STEALTHVM_PREEMPT_TIMER_ENABLE=1 STEALTHVM_PREEMPT_TIMER_REQUIRE=warn)
stub uname 'echo test'
stub gcc 'while (($#)); do [[ "$1" != -o ]] || printf helper >"$2"; shift; done'
stub stat 'case "$2" in %u) echo 0;; %U:%G) echo root:root;; *) exec "$(type -P -a stat | tail -n 1)" "$@";; esac'
REAL_PATCH="$(type -P patch)"
GOOD_MAKE='for m in kvm kvm-intel; do cat "$2"/arch/x86/kvm/*.c >"$2/arch/x86/kvm/$m.ko"; done'

# 패치마다 기존 파일의 한 줄을 바꾸고 새 파일을 하나 만든다. 이름은 모듈이 찾는 것을 쓴다.
mkdir -p "$R/patches/kvm"
make_patch() {   # 파일 이름, 바꿀 줄 번호, 새 파일
    printf '%s\n' "--- a/arch/x86/kvm/x86.c" "+++ b/arch/x86/kvm/x86.c" "@@ -$2,3 +$2,3 @@" " line $2" "-line $(($2 + 1))" "+changed by $1" " line $(($2 + 2))" \
        "--- /dev/null" "+++ b/arch/x86/kvm/$3" "@@ -0,0 +1 @@" "+$1" >"$R/patches/kvm/$1.patch"
}
for name in hv-msr-shape rdtsc-flatten preempt-timer-latency stealthvm-uuid-ioctl fastpath-preempt-timer anchor-migration sidechan-msrs; do make_patch "$name" 2 one.c; done
for name in tsc-deadline-latency nested-vmx-msr-mask; do make_patch "$name" 9 two.c; done

fresh() {   # 처음 상태로 되돌리고 모든 대역을 정상 동작으로 만든다
    rm -rf -- "${TREE:?}" "${H:?}/lib/modules" "${RUNDIR:?}"
    mkdir -p "$KVM" "$UPDATES"; seq -f 'line %g' 1 14 >"$KVM/x86.c"; touch -d 2020-01-01 "$KVM/x86.c"
    mkdir -p "$TREE/include/config"; echo test >"$TREE/include/config/kernel.release"
    echo old-kvm >"$UPDATES/kvm.ko"; echo old-intel >"$UPDATES/kvm-intel.ko"
    files >"$S/before"
    stub make "$GOOD_MAKE"; stub depmod; stub install "$INSTALL_STUB"; rm -f -- "$S/bin/patch"
    RUN_ENV=("${BASE[@]}")
}
files() { snap "$TREE" "$H/lib/modules" | grep -v '/arch/x86/kvm/.*\.ko$'; }   # 빌드 산출물은 되돌리는 대상이 아니다
restored() { diff "$S/before" <(files) >>"$S/out"; }
no_backup() { ! compgen -G "$RUNDIR/*.txn.*" >/dev/null; }
patched() { grep -q '^changed by' "$KVM/x86.c" && [[ -s "$KVM/one.c" ]] && ! grep -q old "$UPDATES/kvm.ko" "$UPDATES/kvm-intel.ko"; }

# ── 모든 모듈: 빌드 실패는 소스를 되돌리므로, 다음 실행이 "이미 적용됨"으로 건너뛰지 않는다 ──
for m in 17-hv-msr-hardening 19-rdtsc-shaping 21-preempt-timer-latency 23-vm-uuid-plumbing 24-fastpath-nested 27-anchor-migration 28-sidechan-msrs; do
    fresh; stub make 'exit 2'; run "modules/$m.sh"
    is "${m%%-*}: 빌드가 실패하면 소스를 되돌리고 실패한다" '(( rc != 0 )) && logged "^make" && restored && no_backup'
    stub make "$GOOD_MAKE"; run "modules/$m.sh"
    is "${m%%-*}: 다시 실행하면 적용하고 빌드해 설치한다" '(( rc == 0 )) && patched && no_backup && logged "^depmod -a test"'
done

# ── 패치가 둘인 모듈 24 로 나머지 경우를 본다 ──
m=modules/24-fastpath-nested.sh
fresh; run $m; run $m
is "모두 적용된 트리는 다시 빌드하지 않는다" '(( rc == 0 )) && said "이미 적용됨" && ! logged "^make"'
fresh; cp "$KVM/x86.c" "$S/x86.c"; stub make 'exit 2'; run $m
is "되돌린 소스는 수정 시각이 새것이라 다시 컴파일된다" 'restored && [[ "$KVM/x86.c" -nt "$S/x86.c" ]]'
fresh; sed -i 's/^line 10$/other/' "$KVM/x86.c"; files >"$S/before"; run $m
is "두 번째 패치가 맞지 않으면 첫 번째도 되돌린다" '(( rc != 0 )) && said "맞지 않는 패치: nested-vmx-msr-mask" && restored && no_backup && ! logged "^make"'
# 시험 적용은 통과하지만 실제 적용이 파일 하나를 바꾼 다음 멈춘다.
stub_patch() { stub patch 'cat >"$S/p"; if [[ " $* " == *" --dry-run "* ]] || ! grep -q two.c "$S/p"; then exec "'"$REAL_PATCH"'" "$@" <"$S/p"; fi
echo half >>arch/x86/kvm/x86.c; '"$1"'; exit 1'; }
fresh; stub_patch :; run $m
is "패치가 중간까지만 적용되어도 모두 되돌린다" '(( rc != 0 )) && restored && no_backup && said "이전 파일로 복원했습니다"'
fresh; stub_patch 'mkdir -p "$S/keep"; mv arch/x86/kvm "$S/keep/"; echo "not a folder" >arch/x86/kvm'; run $m
is "되돌리지 못하면 원본이 보존되었다고 하지 않고 백업을 남긴다" \
    '(( rc != 0 )) && said "복원을 확인하지 못해 백업을 보존합니다" && ! said "복원했습니다|original tree preserved" && [[ "$(head -n 1 "$RUNDIR"/24-fastpath-nested-kvm.txn.*/0)" == "line 1" ]]'
rm -rf -- "${S:?}/keep"

# ── 설치 단계 ──
fresh; stub install '[[ "${!#}" != */kvm-intel.ko ]] || { echo half >"${!#}"; exit 1; }; '"$INSTALL_STUB"; run $m
is "두 번째 모듈을 설치하지 못하면 첫 번째도 되돌리고 목록을 다시 만든다" '(( rc != 0 )) && restored && no_backup && [[ "$(grep -c "^depmod" "$S/log")" == 1 ]]'
fresh; stub depmod '[[ -e "$S/second" ]] || { : >"$S/second"; exit 1; }'; rm -f "$S/second"; run $m
is "목록 갱신이 실패해도 되돌린 다음 다시 갱신한다" '(( rc != 0 )) && restored && [[ "$(grep -c "^depmod" "$S/log")" == 2 ]]'

# ── 17: 설정 파일 묶음 ──
CONF="$H/etc/modprobe.d/kvm-stealthvm.conf" SECRETS="$H/etc/stealthvm"
old_files() { fresh; rm -rf -- "${SECRETS:?}"; mkdir -p "$SECRETS"; echo old-salt >"$SECRETS/hv-salt"; echo old-seed >"$SECRETS/hv-seed"; printf 'options kvm other=1\n' >"$CONF"; snap "$SECRETS" "$H/etc" "$H/usr/local" >"$S/files"; }
same_files() { diff "$S/files" <(snap "$SECRETS" "$H/etc" "$H/usr/local") >>"$S/out"; }
rm -f -- "$H/usr/local/sbin/stealthvm-hv-salt-apply" "$H/etc/systemd/system/stealthvm-hv-salt.service"
m=modules/17-hv-msr-hardening.sh
old_files; stub systemctl '[[ "$1" != daemon-reload ]]'; run $m
is "17: 서비스 등록이 실패하면 비밀 값과 설정을 모두 되돌린다" '(( rc != 0 )) && same_files && no_backup && ! logged "^make"'
old_files; stub systemctl '[[ "$1" != daemon-reload ]] || { rm -rf -- "$H/etc/modprobe.d"; : >"$H/etc/modprobe.d"; exit 1; }'; run $m
is "17: 되돌리지 못한 파일이 있으면 백업을 남기고 위치를 알린다" \
    '(( rc != 0 )) && said "백업을 보존합니다" && ! said "복원했습니다" && [[ "$(cat "$RUNDIR"/17-hv-msr-hardening.txn.*/2)" == "options kvm other=1" && "$(cat "$SECRETS/hv-salt")" == old-salt ]]'
rm -f -- "$H/etc/modprobe.d"; mkdir -p "$H/etc/modprobe.d"; stub systemctl
finish
