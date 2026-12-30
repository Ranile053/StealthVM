#!/usr/bin/env bash
# M12: 모듈 15, 20, 22 는 결과 파일을 모두 바꾸거나 하나도 바꾸지 않는다. 필요한 입력이 없으면
# 쓰기 전에 멈추고, 파일을 쓴 것과 그 뒤의 검사 결과를 따로 기록한다.
# 종료 코드: 0 통과, 1 실패, 2 준비 오류
. "$(dirname -- "${BASH_SOURCE[0]}")/module-sandbox.sh"

install_module lib/common.sh lib/file-txn.sh templates/profile-corpus.sh \
    modules/15-pmu-lbr-hardening.sh modules/20-pci-topology-hardening.sh modules/22-pcihp-hardening.sh
stub sudo 'exec "$@"'
REAL_TEE="$(type -P tee)" REAL_CHMOD="$(type -P chmod)"
PREFIX="$H/opt/stealthvm" RUNDIR="$H/var/lib/stealthvm/run"
printf 'vendor_id\t: GenuineIntel\n' >"$H/proc/cpuinfo"

# 파일 이름이 $1 로 끝나는 쓰기만 실패한다. 고치기 전 모듈 15 는 tee 로 썼다. 인수가 없으면 정상 동작이다.
break_write() {
    local guard=""
    [[ -z "${1:-}" ]] || guard='[[ "${!#}" != *'"$1"' ]] || exit 1; '
    stub install "$guard$INSTALL_STUB"
    stub tee "${guard}exec '$REAL_TEE' \"\$@\""
    stub chmod "${guard}exec '$REAL_CHMOD' \"\$@\""
}
state() { snap "$@"; }
no_temp() { [[ -z "$(ls -A "$S/tmp")" ]] && ! compgen -G "$RUNDIR/*.txn.*" >/dev/null && [[ -z "$(find "$PREFIX" "$H/etc" -name '*.??????' ! -name '*.*.*' 2>/dev/null)" ]]; }

# ── 15 ──
MODPROBE="$H/etc/modprobe.d/kvm-stealthvm-r5.conf"
pmu() { printf '%s\n' 'PMU_LBR_HARDENING=true' 'KVM_PATCH=true' 'STEALTHVM_SEED=unit-test' 'STEALTHVM_PMU_FIXED_COUNTERS=3' "CPUID_BRAND='Intel(R) Core(TM) $1'" >"$R/stealthvm.conf"; run modules/15-pmu-lbr-hardening.sh; }
break_write; pmu i7-11800H
is "15: 세 파일을 모두 게시한다" '(( rc == 0 )) && grep -q "^options kvm ignore_msrs=0" "$MODPROBE" && grep -q "pmu-version=3" "$PREFIX/r5/qemu-cpu-props.xml" && grep -q "i7-11800H" "$PREFIX/r5/env" && no_temp'
before="$(state "$PREFIX/r5" "$H/etc")"
for name in kvm-stealthvm-r5.conf qemu-cpu-props.xml r5/env; do
    break_write "$name"; pmu i9-14900K
    is "15: ${name##*/} 를 쓰지 못하면 세 파일이 모두 이전 내용이다" '(( rc != 0 )) && ! said "완료$" && [[ "$(state "$PREFIX/r5" "$H/etc")" == "$before" ]] && no_temp'
done
break_write; pmu i9-14900K
is "15: 원인이 사라지면 세 파일을 모두 바꾼다" '(( rc == 0 )) && grep -q "i9-14900K" "$PREFIX/r5/env" && (( $(diff <(echo "$before") <(state "$PREFIX/r5" "$H/etc") | grep -c "^>") >= 2 ))'

# ── 20 ──
topo() { printf 'STEALTHVM_RMRR_RANGES="%s"\nSTEALTHVM_DSDT_IOMMU_HID=PNP0C02\n' "$1" >"$PREFIX/iommu-env"; run modules/20-pci-topology-hardening.sh; }
topo_files() { state "$PREFIX/xml-snippets/20-pci-topology.xml" "$PREFIX/pci-topology-env"; }
RUN_ENV=(STEALTHVM_SEED=unit-test); break_write; topo "0x1000-0x2000:00:14.0"
is "20: XML 조각과 환경 파일을 게시한다" '(( rc == 0 )) && [[ "$(topo_files | wc -l)" == 2 ]] && no_temp'
before="$(topo_files)"
for name in 20-pci-topology.xml pci-topology-env; do
    break_write "$name"; topo "0x1000-0x2000:00:08.1"
    is "20: $name 을 쓰지 못하면 둘 다 이전 내용이다" '(( rc != 0 )) && [[ "$(topo_files)" == "$before" ]] && no_temp'
done

# ── 22 ──
PATCH="$R/patches/qemu-acpi/v6-pcihp-cleanup.patch" MARKER="$PREFIX/.pcihp-cleanup-apply" SUMMARY="$RUNDIR/22-pcihp-hardening.summary"
pcihp() { RUN_ENV=(QEMU_PATCH="$1" STEALTHVM_PCIHP_MODE="$2"); run modules/22-pcihp-hardening.sh; }
pcihp_files() { state "$PREFIX/xml-snippets/22-pcihp-cleanup.xml" "$PREFIX/pcihp-env" "$MARKER"; }
break_write; stub iasl 'exit 1'; pcihp true off
is "22: 필요한 패치 파일이 없으면 아무 파일도 쓰지 않는다" '(( rc != 0 )) && said "v6-pcihp-cleanup.patch" && [[ -z "$(pcihp_files)" ]] && no_temp'
mkdir -p "${PATCH%/*}"; echo patch >"$PATCH"; pcihp true off
is "22: 세 파일을 게시하고, 검사할 DSDT 가 없으면 건너뛰었다고 적는다" '(( rc == 0 )) && [[ "$(pcihp_files | wc -l)" == 3 ]] && grep -q "^verify=skipped: no DSDT" "$SUMMARY" && said "DSDT check skipped" && no_temp'
before="$(pcihp_files)" summary="$(cat "$SUMMARY")"
for name in pcihp-env 22-pcihp-cleanup.xml .pcihp-cleanup-apply; do
    break_write "$name"; pcihp true static
    is "22: $name 을 쓰지 못하면 모두 이전 내용이고 요약도 그대로다" '(( rc != 0 )) && [[ "$(pcihp_files)" == "$before" && "$(cat "$SUMMARY")" == "$summary" ]] && no_temp'
done
break_write; echo aml >"$PREFIX/dsdt-dump.aml"
stub iasl 'echo "Name (PCNT, Zero)" >dsdt.dsl'; pcihp true static
is "22: DSDT 검사가 실패하면 실패로 끝나고 요약에 따로 적는다" '(( rc != 0 )) && ! said " done" && grep -q "^files=written" "$SUMMARY" && grep -q "^verify=failed: 1 " "$SUMMARY"'
is "... 다음 모듈 09 빌드에 필요한 새 파일은 한 묶음으로 남는다" '[[ "$(pcihp_files | wc -l)" == 3 ]] && grep -q "MODE=static" "$PREFIX/pcihp-env" && grep -q "value=\"static\"" "$PREFIX/xml-snippets/22-pcihp-cleanup.xml"'
stub iasl 'exit 1'; pcihp true static
is "22: 디컴파일하지 못한 것을 건너뛴 것으로 적지 않는다" '(( rc != 0 )) && grep -q "^verify=failed: cannot decompile" "$SUMMARY"'
stub iasl 'echo "Device (RP01)" >dsdt.dsl'; pcihp false off
is "22: DSDT 가 깨끗하면 성공한다" '(( rc == 0 )) && grep -q "^verify=ok" "$SUMMARY" && said "done .DSDT check: ok"'
finish
