#!/usr/bin/env bash
# 모듈 08 이 패치한 커널 트리를 모듈 17, 23, 24, 27, 28 이 이어서 쓰는지 본다.
#   * 08 의 트리를 스스로 찾고, 이미 적용된 패치를 다시 적용하거나 빌드하지 않는다.
#   * 08 의 결과를 하나라도 확인하지 못하거나 KVM_SRC_DIR 이 잘못되었으면 아무것도 쓰기 전에 멈춘다.
# 트리는 진짜 모듈 08 이 만든다. 커널 소스와 패치 시리즈만 작은 것이고, make 와 modinfo 는 대역이다.
# 종료 코드: 0 통과, 1 실패, 2 준비 오류
umask 022   # 28 은 그룹이 쓸 수 있는 폴더의 profile-env 를 거부한다
. "$(dirname -- "${BASH_SOURCE[0]}")/module-sandbox.sh"
for tool in tar gzip; do allow_tool "$tool" || setup_error "$tool 이 필요합니다"; done
[[ "$H" =~ ^/[A-Za-z0-9._/+@:-]+$ ]] || setup_error "24, 27, 28 이 거부하는 글자가 임시 폴더 경로에 있습니다. TMPDIR 을 바꾸세요: $S"

install_module lib/common.sh lib/file-txn.sh lib/kvm-patch.sh modules/08-kvm-patch.sh modules/17-hv-msr-hardening.sh \
    templates/systemd/stealthvm-hv-salt.service templates/hv-salt/stealthvm-hv-salt-apply \
    lib/profile-env.sh lib/tsx-policy.sh modules/{23-vm-uuid-plumbing,24-fastpath-nested,27-anchor-migration,28-sidechan-msrs}.sh \
    templates/libvirt-hooks/qemu.d/{80-stealthvm-vm-uuid,85-stealthvm-anchor}.sh templates/stealthvm-anchor-helper.c \
    templates/systemd/stealthvm-anchor-cookie-gc.{service,timer} templates/systemd/tmpfiles.d/stealthvm-anchor.conf
echo 'int main(void) { return 0; }' >"$R/templates/stealthvm-set-vm-uuid.c"
M08=modules/08-kvm-patch.sh M17=modules/17-hv-msr-hardening.sh
KV=6.6.0-test KVM=arch/x86/kvm MODS="$H/lib/modules/$KV"
TREE="$H/opt/stealthvm/build/kvm-patched/linux-6.6.0" MANIFEST="$H/opt/stealthvm/build/kvm-patch-manifest.txt"

# ── 커널 소스와, 서로 겹치는 패치: hv-persona-full 이 hv-msr-shape 가 바꾼 줄을 다시 바꾼다 ──
SRC="$S/linux"
mkdir -p "$SRC/$KVM" "$SRC/virt/kvm" "$SRC/scripts" "$R/patches/kvm" "$R/include/linux"
seq -f 'hyperv line %g' 20 >"$SRC/$KVM/hyperv.c"
seq -f 'vmx line %g' 100 >"$SRC/$KVM/vmx.c"
printf '%s\n' 'bool kvm_pv_enforce_cpuid = false;' 'vcpu->arch.st.steal.steal = now;' >"$SRC/$KVM/x86.c"
echo 'entry->eax = HYPERV_CPUID_MAX;' >"$SRC/$KVM/cpuid.c"
printf 'config KVM\n\ttristate "KVM"\n' >"$SRC/$KVM/Kconfig"
printf '#!/bin/sh\nwhile [ $# -gt 0 ]; do [ "$1" != --enable ] || echo "CONFIG_$2=y" >>.config; shift; done\n' >"$SRC/scripts/config"
chmod +x "$SRC/scripts/config"
tar cf "$S/src.tar" -C "$S" linux
echo '/* shared header */' >"$R/include/linux/stealthvm-params.h"
add_patch() {   # 이름, 파일, sed 식: 지금까지의 시리즈 위에 패치를 하나 더 쌓는다
    cp "$SRC/$KVM/$2" "$S/old"; sed -i "$3" "$SRC/$KVM/$2"
    diff -u --label "a/$KVM/$2" --label "b/$KVM/$2" "$S/old" "$SRC/$KVM/$2" >"$R/patches/kvm/$1.patch"
}
add_patch kconfig-hv-stealth Kconfig '$a config KVM_HYPERV_STEALTH'
# 23, 24, 27, 28 의 패치는 두 줄씩 바꾸고, tsx-ctrl-write-shadow 가 그 가운데 한 줄을 모두 다시 바꾼다.
SERIES="patches/kvm/kconfig-hv-stealth.patch" n=3 again=""
for name in stealthvm-uuid-ioctl anchor-migration fastpath-preempt-timer nested-vmx-msr-mask sidechan-msrs; do
    add_patch "$name" vmx.c "${n}s/\$/ $name/; $((n + 10))s/\$/ $name/"
    SERIES+=" patches/kvm/$name.patch" again+="${n}s/\$/ again/; " n=$((n + 20))
done
add_patch tsx-ctrl-write-shadow vmx.c "$again"
SERIES+=" patches/kvm/tsx-ctrl-write-shadow.patch patches/kvm/hv-msr-shape.patch patches/kvm/hv-persona-full.patch"
add_patch hv-msr-shape hyperv.c 's/line 3$/& shaped/; s/line 15$/& shaped/'
add_patch hv-persona-full hyperv.c 's/line 3 shaped/& again/; /line 10$/a inserted'
awk -v series="$SERIES" '/^    local -a priority=\(/ { print; print series; cut = 1; next }
     cut && /^    \)/ { cut = 0 } !cut' "$R/$M08" >"$S/08" && cp "$S/08" "$R/$M08"
grep -q '^patches/kvm/kconfig-hv-stealth.patch ' "$R/$M08" || setup_error "모듈 08 에서 priority 배열을 찾지 못함"

# ── 설정, host 상태, 대역 ──
printf '%s\n' ': "${KVM_PATCH=true}" "${STEALTHVM_KVM_BUILD=1}"' 'detect_distro() { DISTRO=test; }' >"$R/stealthvm.conf"
mkdir -p "$MODS/build" "$H/boot" "$H/usr/src" "$H/sys/module/kvm/parameters"
echo symbols >"$MODS/build/Module.symvers"; echo N >"$H/sys/module/kvm/parameters/ignore_msrs"
printf '# Linux/x86 6.6.0 Kernel Configuration\nCONFIG_MODULES=y\nCONFIG_KVM=m\n' >"$H/boot/config-$KV"
printf 'HOST_TSC_HZ=2500000000\n' >"$H/opt/stealthvm/tsc-env"
printf 'STEALTHVM_PROFILE_%s\n' NAME=spr-sp INT=4 ARCH_CAP=0x1 TSX_CTRL=0x3 >"$H/opt/stealthvm/profile-env"
chmod 600 "$H/opt/stealthvm/profile-env"
stub uname "echo $KV"
stub gcc 'while (($#)); do [[ "$1" != -o ]] || echo helper >"$2"; shift; done'
stub stat 'case "$2" in %u) echo 0;; *) exec "$(type -P -a stat | tail -n 1)" "$@";; esac'
stub wget 'while (($#)); do [[ "$1" != -O ]] || cp "$S/src.tar" "$2"; shift; done'
stub make '[[ "$1" != -C ]] || cd "$2" || exit
case " $* " in
    *" kernelrelease "*) echo 6.6.0;;
    *" modules_prepare "*) mkdir -p include/config; uname -r >include/config/kernel.release;;
    *" modules "*) for m in kvm kvm-intel kvm-amd; do cat arch/x86/kvm/*.c >"arch/x86/kvm/$m.ko"; done;;
esac'
# extra/ 에 같은 이름의 모듈이 있으면 그것이 이긴다.
stub modinfo 'case " $* " in
    *" vermagic "*) echo "$(uname -r) SMP";;
    *" filename "*) for f in "$H/lib/modules/$(uname -r)"/{extra,updates}/"${!#}.ko"; do [[ ! -e "$f" ]] || { echo "$f"; exit 0; }; done; exit 1;;
esac'

BASE=(STEALTHVM_SEED=unit-test KVM_PATCH=true STEALTHVM_NESTED_VMX_MASK_PROFILE=spr STEALTHVM_KERNEL_SHA256="$(sha256sum <"$S/src.tar" | cut -d' ' -f1)")
restore() {   # 저장해 둔 host 상태와 원래 번들로 되돌린다
    rm -rf -- "${H:?}" "${R:?}/patches" "${R:?}/include"
    cp -a -- "$S/$1" "$H"; cp -a -- "$S/bundle/." "$R/"
    RUN_ENV=("${BASE[@]}")
}
state() { snap "$@"; find "$@" \( -type f -printf '%p %T@\n' \) -o \( -type l -printf '%p %l\n' \) | LC_ALL=C sort; }
kvm_state() { state "$H/opt" "$H/lib" "$H/usr/src" | grep -vE "$H/${wrote:-/}( |\$)"; }   # $wrote: 모듈이 쓰기로 되어 있는 파일
go() { state "$H" >"$S/before"; kvm_state >"$S/kvm"; run "$1"; }
m17() { go "$M17"; }
no_temp() { [[ -z "$(ls -A "$S/tmp")" ]] && ! compgen -G "$H/var/lib/stealthvm/run/*.txn.*" >/dev/null; }
unchanged() { diff "$S/before" <(state "$H") >>"$S/out" && no_temp; }
kept() {   # 패치 이름: 08 의 트리를 그대로 쓰고, 다시 패치하거나 빌드하지 않았다
    (( rc == 0 )) && said "모듈 08 이 이미 적용해 빌드·설치함: $1 " && ! logged '^(make|depmod)' && no_temp &&
        diff "$S/kvm" <(kvm_state) >>"$S/out"
}
reused() {
    kept hv-msr-shape.patch &&
        grep -q 'stealthvm_hv_vp_index_crc=1' "$H/etc/modprobe.d/kvm-stealthvm.conf" && [[ -s "$H/etc/stealthvm/hv-salt" ]]
}
refuses() {   # 설명, 이유로 나와야 하는 말, 모듈 (기본: 17)
    WANT="$2"; go "${3:-$M17}"
    is "$1" '(( rc != 0 )) && said "$WANT" && unchanged && ! logged "^(make|depmod|install|systemctl|gcc)"'
}
edit() { local t; t="$(stat -c %y "$2")"; sed -i "$1" "$2"; touch -d "$t" "$2"; }   # 수정 시각은 그대로 둔다
unpack() { mkdir -p "$1"; tar xf "$S/src.tar" -C "$1" --strip-components=1; }   # 패치하지 않은 소스를 푼다
prepared() { unpack "$1"; mkdir -p "$1/include/config"; echo "$KV" >"$1/include/config/kernel.release"; }   # 바로 패치하고 빌드할 수 있는 트리
fits_alone() { patch -d "$TREE" -p1 --force --dry-run "${@:2}" <"$R/patches/kvm/$1.patch" >/dev/null 2>&1; }

mkdir "$S/bundle"; cp -a "$R/patches" "$R/include" "$S/bundle/"; cp -a "$H" "$S/start"
restore start; run "$M08"
(( rc == 0 )) && [[ -s "$MODS/updates/kvm-intel.ko" && -s "$MANIFEST" ]] || { cat "$S/out"; setup_error "모듈 08 이 끝나지 않음"; }
for name in hv-msr-shape stealthvm-uuid-ioctl anchor-migration fastpath-preempt-timer nested-vmx-msr-mask sidechan-msrs; do
    ! fits_alone "$name" -R && ! fits_alone "$name" || setup_error "겹친 패치를 하나만 맞춰 볼 수 없는 트리가 아님: $name"
done
cp -a "$H" "$S/good"
is "준비: 08 은 판정에 쓴 임시 사본을 트리 옆에 남기지 않는다" '[[ -d "${TREE%/*}/kvm-src-backup" ]] && ! compgen -G "${TREE%/*}/kvm-src-backup/.probe-*" >/dev/null'

# ── 08 이 끝낸 트리는 그대로 쓴다 ──
restore good; m17
is "KVM_SRC_DIR 없이도 08 의 트리를 찾고, 다시 패치하거나 빌드하지 않는다" 'reused'
restore good; RUN_ENV+=(KVM_SRC_DIR="$TREE"); m17
is "KVM_SRC_DIR 이 그 트리여도 같다" 'reused'
restore good; link "$TREE" "$H/usr/src/linux"; RUN_ENV+=(KVM_SRC_DIR="$H/usr/src/linux"); m17
is "그 트리를 가리키는 링크여도 같다" 'reused'
restore start; unpack "$H/usr/src/mine"; sed -i 's/line 17$/& newer/' "$H/usr/src/mine/$KVM/hyperv.c"
RUN_ENV+=(STEALTHVM_KERNEL_SRC="$H/usr/src/mine"); run "$M08"; m17
is "패치 주변의 줄이 조금 다른 소스를 08 이 패치했어도 같다" 'reused'
restore good; state "$H" >"$S/before"; : >"$S/log"
path="$(in_sandbox "$REAL_BASH" "$R/$M08" check 2>"$S/out")"
is "08 check 는 트리 경로만 출력하고 아무것도 바꾸지 않는다" '[[ "$path" == "$TREE" ]] && unchanged && ! logged "^(make|depmod|install|sudo)"'

# ── 잘못 지정한 트리 ──
restore good; cp -a "$TREE" "$H/usr/src/other"; RUN_ENV+=(KVM_SRC_DIR="$H/usr/src/other")
refuses "08 의 트리와 내용이 같아도 다른 트리이면 거부한다" '모듈 08 이 패치한 트리가 아님: .*/usr/src/other '
restore good; echo "KVM_SRC_DIR='$TREE'" >"$S/fragment"; mkdir -p "$R/conf/stealthvm.conf.d"; cp "$S/fragment" "$R/conf/stealthvm.conf.d/t.conf"
RUN_ENV+=(KVM_SRC_DIR="$H/usr/src/none")
refuses "17 이 받은 KVM_SRC_DIR 은 설정 파일의 값에 가려지지 않는다" '모듈 08 이 패치한 트리가 아님: .*/usr/src/none '
rm -rf -- "${R:?}/conf"
restore good; RUN_ENV+=(STEALTHVM_KERNEL_SRC="$H/usr/src/none")
refuses "STEALTHVM_KERNEL_SRC 가 다른 트리이면 거부한다" '모듈 08 이 패치한 트리가 아님: .*/usr/src/none '

# ── 패치가 빠졌거나 번들과 다르다 ──
restore good; edit 's/line 15 shaped/line 15/' "$TREE/$KVM/hyperv.c"
refuses "겹친 패치 가운데 하나의 한 줄만 달라도 그 패치를 가려낸다" '확인되지 않은 항목 1개: hv-msr-shape\.patch\)'
restore good; edit 's/ again//' "$TREE/$KVM/hyperv.c"
refuses "다른 패치가 빠져도 거부한다" '확인되지 않은 항목 1개: hv-persona-full\.patch\)'
restore good; sed 's/line 3 shaped/& again/; /line 12$/a inserted' "$S/old" >"$S/new"   # $S/old: 이 패치 직전의 소스
diff -u --label "a/$KVM/hyperv.c" --label "b/$KVM/hyperv.c" "$S/old" "$S/new" >"$R/patches/kvm/hv-persona-full.patch"
refuses "번들의 패치가 같은 줄을 다른 자리에 넣으면 거부한다" '이 번들의 패치를 적용한 결과와 다른 트리임'
restore good; edit '$a stealthvm_old_code();' "$TREE/$KVM/hyperv.c"
refuses "이 번들에 없는 패치의 코드가 트리에 남아 있으면 거부한다" '이 번들에 없는 StealthVM 코드가 남아 있는 트리임'
restore good; echo '/* old */' >"$TREE/include/linux/stealthvm-params.h"
refuses "공유 헤더가 번들과 다르면 거부한다" '확인되지 않은 항목 1개: stealthvm-params\.h\)'
restore good; sed 's/line 3/line 8/g' "$R/patches/kvm/hv-msr-shape.patch" >"$R/patches/kvm/zz-new.patch"
refuses "트리를 패치한 뒤 번들에 패치가 늘었으면 거부한다" '확인되지 않은 항목 1개: zz-new\.patch\)'
restore good; rm "$R/patches/kvm/hv-persona-full.patch"
refuses "번들에 필수 패치가 없으면 거부한다" '확인되지 않은 항목 2개: hv-persona-full\.patch\(번들에 없음\) '
restore start; RUN_ENV+=(STEALTHVM_KVM_LEGACY_SED=1); run "$M08"; RUN_ENV=("${BASE[@]}")
is "준비: sed 방식으로 빌드해도 매니페스트에는 모든 패치가 적힌다" '(( rc == 0 )) && grep -q hv-msr-shape.patch "$MANIFEST" && [[ -s "$MODS/updates/kvm.ko" ]]'
refuses "매니페스트의 목록만 믿지 않는다" '확인되지 않은 항목 10개: .*hv-msr-shape\.patch'

# ── 빌드하거나 설치하지 않았다 ──
restore start; RUN_ENV+=(STEALTHVM_KVM_BUILD=0); run "$M08"; RUN_ENV=("${BASE[@]}")
refuses "패치만 하고 빌드하지 않은 트리는 거부한다" '빌드 기록 없음'
run "$M08"; m17
is "그 뒤 08 을 빌드까지 실행하면 그대로 쓴다" 'reused'
restore good; touch "$TREE/$KVM/hyperv.c"
refuses "빌드한 뒤 소스가 바뀌었으면 거부한다" '빌드한 뒤에 바뀐 소스가 있음: .*/linux-6\.6\.0/arch/x86/kvm/hyperv\.c$'
restore good; echo other >>"$TREE/$KVM/kvm.ko"
refuses "트리의 모듈이 빌드 기록과 다르면 거부한다" '모듈이 빌드 기록과 다르거나 없음'
restore good; echo other >"$MODS/updates/kvm.ko"
refuses "설치된 모듈이 그 빌드의 것이 아니면 거부한다" '설치된 모듈이 이 트리에서 빌드한 것과 다르거나 없음'
restore good; mkdir "$MODS/extra"; echo other >"$MODS/extra/kvm-intel.ko"
refuses "modprobe 가 다른 모듈을 고르면 거부한다" '대신 다른 파일을 고름: .*/extra/kvm-intel\.ko '

# ── 매니페스트와 트리가 없거나 맞지 않는다 ──
restore good; sed -i 's/^# KERNEL_VERSION=.*/# KERNEL_VERSION=6.5.0-test/' "$MANIFEST"
refuses "다른 커널용으로 패치한 것이면 거부한다" '커널 6\.5\.0-test 용이고 실행 커널은 6\.6\.0-test'
restore good; cp -a "$TREE" "$H/usr/src/linux-stealthvm"; rm -rf -- "${TREE:?}"; rm "$H/usr/src/linux-stealthvm/$KVM/stealthvm-kvm.sha256"
refuses "08 의 트리가 없어졌으면 기본 경로의 트리로 대신하지 않는다" '패치한 커널 트리가 없음: .*/linux-6\.6\.0 '
restore good; rm "$MANIFEST"; RUN_ENV+=(KVM_SRC_DIR="$TREE")
refuses "매니페스트가 없어도 08 이 빌드한 트리는 08 의 검사를 거친다" '패치 매니페스트 없음'
restore start; unpack "$H/usr/src/linux-stealthvm"; RUN_ENV+=(STEALTHVM_KERNEL_SRC="$H/usr/src/linux-stealthvm"); run "$M08"; RUN_ENV=("${BASE[@]}"); rm "$MANIFEST"
refuses "그 트리가 기본 경로에 있으면 KVM_SRC_DIR 없이도 같다" '패치 매니페스트 없음'

# ── 08 을 실행한 적이 없다: 17 이 직접 패치할 트리를 먼저 확인한다 ──
restore start
refuses "트리가 없으면 모듈 08 을 먼저 실행하라고 한다" '모듈 08 을 먼저 실행하세요'
restore start; mkdir -p "$H/usr/src/linux/$KVM"; : >"$H/usr/src/linux/$KVM/Kconfig"; RUN_ENV+=(KVM_SRC_DIR="$H/usr/src/linux")
refuses "헤더 패키지의 트리는 KVM 소스로 보지 않는다" 'KVM 소스가 있는 커널 트리가 아님: .*/usr/src/linux\.'
restore start; unpack "$H/usr/src/linux"; RUN_ENV+=(KVM_SRC_DIR="$H/usr/src/linux")
refuses "준비되지 않은 트리는 거부한다" '용으로 준비된 트리가 아님: .*준비되지 않음'
mkdir -p "$H/usr/src/linux/include/config"; echo 6.5.0-test >"$H/usr/src/linux/include/config/kernel.release"
refuses "다른 커널용으로 준비된 트리는 거부한다" '용으로 준비된 트리가 아님: .*6\.5\.0-test'
restore start; prepared "$H/usr/src/linux-stealthvm"; m17
is "기본 경로에 준비된 트리가 있으면 KVM_SRC_DIR 없이도 그것을 패치하고 빌드해 설치한다" \
    '(( rc == 0 )) && said "패치 적용: hv-msr-shape.patch" && logged "^depmod -a $KV" && grep -q "line 3 shaped" "$MODS/updates/kvm.ko"'

restore good; rm "$MODS/updates/kvm.ko"; RUN_ENV+=(KVM_PATCH=false); m17
is "KVM_PATCH=false 이면 트리를 보지 않는다" '(( rc == 0 )) && ! said "모듈 08" && [[ -s "$H/etc/stealthvm/hv-salt" ]]'

# ── 23, 24, 27, 28 도 17 과 같이 트리를 정한다 ──
SHIPPED="$(source_of "$M08" | awk '/^    local -a priority=\(/ { list = 1; next } /^    \)/ { list = 0 } list { print $1 }')"
in_bundle() {   # 모듈이 방금 넘긴 패치: 저장소의 08 도 모두 적용하는 것이어야 재사용할 때 빠지지 않는다
    local patches p
    patches="$(sed -n 's/.*이미 적용해 빌드·설치함: \(.*\) (.*/\1/p' "$S/out")"
    [[ -n "$patches" ]] || return 1
    for p in $patches; do grep -qx "patches/kvm/$p" <<<"$SHIPPED" && source_of "patches/kvm/$p" >/dev/null || return 1; done
}
built() { local p; for p in "$@"; do grep -q " ${p%.patch}\$" "$MODS/updates/kvm.ko" || return 1; done; }   # 설치된 모듈에 그 패치들이 들어 있다
while read -r m wrote patches; do
    M="modules/$m.sh" m="${m%%-*}"
    restore good; go "$M"
    is "$m: 08 의 트리를 그대로 쓰고 나머지 설치를 끝낸다" 'kept "$patches" && [[ -s "$H/$wrote" ]]'
    is "$m: 넘기는 패치가 모두 저장소의 08 시리즈에 있다" in_bundle
    restore good; prepared "$H/usr/src/linux-stealthvm"; RUN_ENV+=(KVM_SRC_DIR="$H/usr/src/linux-stealthvm")
    refuses "$m: 다른 트리를 지정하면, 패치할 수 있는 트리여도 거부한다" '모듈 08 이 패치한 트리가 아님: .*/usr/src/linux-stealthvm ' "$M"
    for p in $patches; do
        restore good; edit "s/ ${p%.patch}\$//" "$TREE/$KVM/vmx.c"
        refuses "$m: 트리에 $p 가 빠졌으면 거부한다" "확인되지 않은 항목 1개: ${p%.patch}\\.patch\\)" "$M"
    done
    restore start
    refuses "$m: 트리가 없으면 모듈 08 을 먼저 실행하라고 한다" '모듈 08 을 먼저 실행하세요' "$M"
    RUN_ENV+=(KVM_PATCH=false); go "$M"
    is "$m: KVM_PATCH=false 이면 트리를 보지 않는다" '(( rc == 0 )) && ! said "모듈 08" && [[ -s "$H/$wrote" ]]'
    restore start; prepared "$H/usr/src/linux-stealthvm"; go "$M"
    is "$m: 08 을 실행한 적이 없으면 기본 경로에 준비된 트리를 패치하고 빌드해 설치한다" '(( rc == 0 )) && logged "^depmod -a $KV" && built $patches'
done <<'MODULES'
23-vm-uuid-plumbing etc/libvirt/hooks/qemu.d/80-stealthvm-vm-uuid.sh stealthvm-uuid-ioctl.patch
24-fastpath-nested opt/stealthvm/fastpath-env fastpath-preempt-timer.patch nested-vmx-msr-mask.patch
27-anchor-migration opt/stealthvm/anchor-migration-env anchor-migration.patch
28-sidechan-msrs opt/stealthvm/sidechan-env sidechan-msrs.patch
MODULES

# ── 할 일이 없으면 KVM_PATCH=true 여도 트리를 보지 않는다 ──
printf 'STEALTHVM_PROFILE_%s\n' NAME=off INT=0 ARCH_CAP=0x0 TSX_CTRL=0x0 >"$S/profile-off"; chmod 600 "$S/profile-off"
stub systemctl '[[ "$*" != *ActiveState* ]] || echo inactive'
while read -r m setting; do
    restore start; RUN_ENV+=("${setting/@S@/$S}"); go "modules/$m.sh"
    is "${m%%-*}: ${setting/@S@\//} 이면 트리가 없어도 멈추지 않는다" '(( rc == 0 )) && unchanged && ! said "모듈 08"'
done <<'MODULES'
23-vm-uuid-plumbing STEALTHVM_VM_UUID_ENABLE=0
23-vm-uuid-plumbing STEALTHVM_VM_UUID_UNINSTALL=1
24-fastpath-nested STEALTHVM_FASTPATH_ENABLE=0
27-anchor-migration STEALTHVM_ANCHOR_MIGRATION_ENABLE=0
27-anchor-migration STEALTHVM_ANCHOR_MIGRATION_UNINSTALL=1
28-sidechan-msrs STEALTHVM_SIDECHAN_ENABLE=0
28-sidechan-msrs STEALTHVM_PROFILE_ENV_FILE=@S@/profile-off
MODULES
finish
