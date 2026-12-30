#!/usr/bin/env bash
# M1, M3, M8: 모듈 29 는 다른 모듈과 같은 설정과 profile-env 를 보고, 확인하지 못한 것이
# 있으면 마지막 줄과 coherence-env 에 INCOMPLETE 라고 남겨야 한다.
# 종료 코드: 0 통과, 1 실패, 2 준비 오류
. "$(dirname -- "${BASH_SOURCE[0]}")/module-sandbox.sh"

install_module lib/common.sh lib/profile-env.sh modules/29-profile-coherence.sh \
    templates/sidechan/sidechan-model-corpus.sh templates/sidechan/procbased-ctls2-corpus.sh
# 모듈이 패치에서 찾는 이름만 둔다.
mkdir -p "$R/patches/kvm" "$R/conf/stealthvm.conf.d"
echo '+#define STEALTHVM_ARCH_CAP_ADL 0' >"$R/patches/kvm/sidechan-msrs.patch"
echo '+#define STEALTHVM_NESTED_PROFILE_ADL 1' >"$R/patches/kvm/nested-vmx-msr-mask.patch"
FRAGMENT="$R/conf/stealthvm.conf.d/90-test.conf" SUMMARY="$H/var/lib/stealthvm/run/29-profile-coherence.summary"

# 모든 확인이 통과하는 상태를 DIR 에 만든다.
complete() {
    rm -rf -- "${1:?}"; mkdir -p "$1"; rm -f -- "$FRAGMENT"
    printf '%s\n' STEALTHVM_PROFILE_NAME=adl STEALTHVM_PROFILE_INT=1 STEALTHVM_PROFILE_BASE=adl STEALTHVM_PROFILE_TSX_CTRL=0x0 >"$1/profile-env"
    echo STEALTHVM_NESTED_VMX_MASK_PROFILE_INT=1 >"$1/fastpath-env"
    printf '%s\n' STEALTHVM_SIDECHAN_PROFILE_INT=1 STEALTHVM_SIDECHAN_TSX_CTRL=0x0 >"$1/sidechan-env"
    echo STEALTHVM_SMBIOS_CHIPSET=z690 >"$1/smbios-env"
    cat >"$1/vm1.xml" <<'XML'
<domain type='kvm' xmlns:qemu='http://libvirt.org/schemas/domain/qemu/1.0'><name>vm1</name>
<features><kvm><hidden state='on'/></kvm></features><cpu mode='host-passthrough'/>
<qemu:commandline><qemu:arg value='-global'/><qemu:arg value='host-x86_64-cpu.kvm-pv-enforce-cpuid=on'/></qemu:commandline></domain>
XML
    echo 'VM_NAME=vm1' >"$R/stealthvm.conf"
}
gate() { RUN_ENV=("$@"); run modules/29-profile-coherence.sh; }
verdict() { grep -qx "STEALTHVM_COHERENCE_OK=$2" "$1/coherence-env" 2>/dev/null; }
pending() { verdict "$1" 0 && grep -q PENDING "$1/coherence-env" && ! said 'result: '; }
P="$H/opt/stealthvm"

complete "$P"; gate
is "모두 확인하면 OK" '(( rc == 0 )) && tail -n 1 "$S/out" | grep -q "result: OK" && verdict "$P" 1 && grep -qx "result: ok" "$SUMMARY"'
rm "$P/smbios-env"; gate
is "확인하지 못한 것이 있으면 마지막 줄이 INCOMPLETE 이고 OK 라고 하지 않는다" \
    '(( rc == 0 )) && tail -n 1 "$S/out" | grep -q "result: INCOMPLETE" && ! said "result: OK" && ! said "\] done"'
is "... coherence-env 와 요약에도 남는다" \
    'verdict "$P" 0 && grep -qx "STEALTHVM_COHERENCE_INCOMPLETE_COUNT=1" "$P/coherence-env" && grep -q "^result: incomplete" "$SUMMARY"'
gate STEALTHVM_COHERENCE_STRICT=1
is "STRICT 에서는 실패하고 결과를 PENDING 으로 둔다" '(( rc != 0 )) && pending "$P"'
complete "$P"; gate; echo STEALTHVM_SIDECHAN_PROFILE_INT=2 >"$P/sidechan-env"; gate
is "값이 다르면 실패하고 이전 OK 를 남기지 않는다" '(( rc != 0 )) && said "m28 int=2 != profile-env int=1" && pending "$P"'

# ── conf.d (M1) ──
complete "$P"; rm "$P/smbios-env"; echo STEALTHVM_COHERENCE_STRICT=1 >"$FRAGMENT"; gate
is "conf.d 조각의 값도 적용한다" '(( rc != 0 )) && said "INCOMPLETE \(strict\)"'

# ── 경로 (M3) ──
complete "$P"; cp "$P/profile-env" "$H/other-env"; gate STEALTHVM_PROFILE_ENV_FILE="$H/other-env" PROFILE_ENV_FILE="$P/profile-env"
is "profile-env 의 두 이름이 다르면 판정하지 않는다" '(( rc != 0 )) && said "differ; set only one of them" && pending "$P"'
sed 's/=adl$/=skx/; s/INT=1/INT=2/' "$P/profile-env" >"$H/other-env"; gate PROFILE_ENV_FILE="$H/other-env"
is "지정한 profile-env 를 본다" '(( rc != 0 )) && said "m24 int=1 != profile-env int=2"'
mv "$P/fastpath-env" "$H/fast-env"; gate FASTPATH_ENV_FILE="$H/fast-env"
is "모듈 24 처럼 FASTPATH_ENV_FILE 을 따른다" '(( rc == 0 )) && said "result: OK"'
complete "$P"; complete "$H/custom"; echo "STEALTHVM_PREFIX=$H/custom" >>"$R/stealthvm.conf"
echo STEALTHVM_COHERENCE_OK=1 >"$H/custom/coherence-env"; gate
is "stealthvm.conf 가 옮긴 위치에서 읽고 쓴다" '(( rc == 0 )) && verdict "$H/custom" 1 && said "wrote $H/custom/coherence-env" && ! verdict "$P" 1'
rm "$H/custom/sidechan-env"; gate
is "... 실패하면 그 위치의 이전 OK 를 남기지 않는다" '(( rc != 0 )) && pending "$H/custom"'
finish
