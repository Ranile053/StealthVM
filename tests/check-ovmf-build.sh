#!/usr/bin/env bash
# H-12/H-13/M-06/M-23/L-09: 모듈 03 을 작은 가짜 edk2 저장소로 끝까지 실행한다.
# 네트워크는 쓰지 않는다. git 의 url.insteadOf 로 GitHub 주소를 로컬 저장소로 돌린다.
source "$(dirname "$0")/sandbox.sh"
install_copy lib/common.sh lib/identity.sh modules/03-ovmf-build.sh

# ── 가짜 edk2 ───────────────────────────────────────────────
# edksetup.sh 는 실제 것처럼 WORKSPACE 와 PACKAGES_PATH 를 기본값 없이 참조하고, build 는
# 패치된 소스를 그대로 산출물에 담아 어떤 값으로 빌드했는지 볼 수 있게 한다.
edk2="$S/edk2"
fake_remote https://github.com/tianocore/edk2.git "$edk2"
mkdir -p "$edk2/OvmfPkg" "$edk2/MdePkg" "$edk2/BaseTools"
printf 'OEM "BOCHS " TABLE "BXPC    "\n' >"$edk2/OvmfPkg/Dsdt.asl"
printf 'char *model = "QEMU Standard PC";\n' >"$edk2/OvmfPkg/Model.c"
printf 'char *vendor = "EDK II";\n' >"$edk2/OvmfPkg/Smbios.c"
printf 'int unrelated;\n' >"$edk2/MdePkg/Lib.c"
cat >"$edk2/edksetup.sh" <<'SH'
if [ -n "$WORKSPACE" ] && [ -z "$PACKAGES_PATH" ]; then
    export EDK_TOOLS_PATH="$WORKSPACE/BaseTools"
fi
mkdir -p "$WORKSPACE/Conf" && : >"$WORKSPACE/Conf/target.txt"
SH
printf 'Build/\nConf/\n' >"$edk2/.gitignore"
fake_commit "$edk2" v1
printf 'OEM "INTEL " TABLE "OVMF    "\n' >"$edk2/OvmfPkg/Dsdt.asl"
fake_commit "$edk2" v2-no-oem-strings
stub build 'if [[ -e "$S/build-fails" ]]; then echo "error: broken toolchain"; exit 1; fi
fv="$WORKSPACE/Build/OvmfX64/RELEASE_GCC5/FV"; mkdir -p "$fv"
cat "$WORKSPACE"/OvmfPkg/*.asl "$WORKSPACE"/OvmfPkg/*.c >"$fv/OVMF_CODE.fd"
{ echo vars; cat "$fv/OVMF_CODE.fd"; } >"$fv/OVMF_VARS.fd"'
stub make
stub apt-get
for tool in wget curl; do stub "$tool" 'echo "no network" >&2; exit 4'; done

out="$H/opt/stealthvm/ovmf" manifest="$H/opt/stealthvm/build/edk2-source.manifest"
config() { printf 'OVMF_BUILD_CUSTOM=true\nEDK2_REV=v1\n%s\n' "$1" >"$R/stealthvm.conf"; }
recorded() { grep -qxF -- "$1" "$manifest"; }

config $'ACPI_OEM_ID="AAAAAA"\nACPI_OEM_TABLE_ID="TABLE1"\nACPI_CREATOR_ID="CRE1"'
run modules/03-ovmf-build.sh
is "a first build works although edksetup.sh reads unset variables" '[[ $rc == 0 && -s "$out/OVMF_CODE.fd" && -s "$out/OVMF_VARS.fd" ]]'
is "the firmware has the configured OEM values" 'grep -q "\"AAAAAA\" TABLE \"TABLE1  \"" "$out/OVMF_CODE.fd"'
is "the manifest records the values and the result" \
    'recorded "acpi_oem_id='"'AAAAAA'"'" && recorded "patched_acpi_files=1" && recorded build=complete'
is "no certificate download can fail the build" '! logged "^(wget|curl)"'
is "Secure Boot keys are not claimed to be enrolled" 'said "Secure Boot"'

# H-12: 같은 작업트리에서 값을 바꿔 다시 빌드한다.
config $'ACPI_OEM_ID="BBBBBB"\nACPI_OEM_TABLE_ID="TABLE2"'
run modules/03-ovmf-build.sh
is "a rebuild starts from clean sources and applies new values" \
    '[[ $rc == 0 ]] && grep -q "\"BBBBBB\" TABLE \"TABLE2  \"" "$out/OVMF_CODE.fd" && ! grep -q AAAAAA "$out/OVMF_CODE.fd"'
is "the manifest follows" 'recorded "acpi_oem_id='"'BBBBBB'"'" && ! grep -q AAAAAA "$manifest"'

# 실패한 빌드는 기존 펌웨어 쌍을 바꾸지 않고, 완료로 기록되지도 않는다.
cp "$out/OVMF_CODE.fd" "$S/code"; cp "$out/OVMF_VARS.fd" "$S/vars"
: >"$S/build-fails"
config 'ACPI_OEM_ID="CCCCCC"'
run modules/03-ovmf-build.sh
is "a failed build keeps the installed pair" \
    '[[ $rc != 0 ]] && cmp -s "$out/OVMF_CODE.fd" "$S/code" && cmp -s "$out/OVMF_VARS.fd" "$S/vars"'
is "a failed build is not recorded as complete" 'recorded build=incomplete && ! recorded build=complete'
rm "$S/build-fails"

config $'EDK2_REV=v2-no-oem-strings\nACPI_OEM_ID="DDDDDD"'
run modules/03-ovmf-build.sh
is "a revision without OEM strings is reported, not called patched" \
    '[[ $rc == 0 ]] && said "WARN.*ACPI_OEM_ID" && recorded patched_acpi_files=0'
is "another revision replaces the old work tree" 'recorded edk2_rev=v2-no-oem-strings'

# L-09: 값을 지워도 기본값으로 진행하고, 쓸 수 없는 값은 클론하기 전에 거부한다.
config ''
run modules/03-ovmf-build.sh
is "missing OEM settings fall back to defaults" '[[ $rc == 0 ]] && grep -q "\"ALASKA\"" "$out/OVMF_CODE.fd"'
for bad in 'ACPI_OEM_ID="TOOLONG"' "ACPI_OEM_TABLE_ID='a\"b'" 'ACPI_CREATOR_ID="한"'; do
    config "$bad"
    run modules/03-ovmf-build.sh
    is "$bad is refused before the build" '[[ $rc != 0 ]] && said "${bad%%=*}" && ! logged "^(build|make|apt-get)"'
done
config 'EDK2_COMMIT=0000000000000000000000000000000000000000'
run modules/03-ovmf-build.sh
is "a commit other than EDK2_COMMIT is refused" '[[ $rc != 0 ]] && ! logged "^build"'

# ── M-06: 배포판 OVMF 쌍 ────────────────────────────────────
printf 'OVMF_BUILD_CUSTOM=false\nOVMF_CODE=%s\n' "$out/OVMF_CODE.fd" >"$R/stealthvm.conf"
run modules/03-ovmf-build.sh
is "without a system pair the module fails instead of pointing at the build output" '[[ $rc != 0 ]]'
mkdir -p "$H/usr/share/OVMF"
: >"$H/usr/share/OVMF/OVMF_CODE_4M.secboot.fd"
run modules/03-ovmf-build.sh
is "a CODE file without its VARS is not used" '[[ $rc != 0 ]]'
: >"$H/usr/share/OVMF/OVMF_VARS_4M.ms.fd"
run modules/03-ovmf-build.sh
is "CODE and VARS are chosen as a pair" \
    '[[ $rc == 0 ]] && said "CODE=$H/usr/share/OVMF/OVMF_CODE_4M.secboot.fd, .*=$H/usr/share/OVMF/OVMF_VARS_4M.ms.fd"'
is "the system pair is not built" '! logged "^(build|make|git)"'
: >"$S/my-code"; : >"$S/my-vars"
printf 'OVMF_BUILD_CUSTOM=false\nOVMF_CODE=%s\nOVMF_VARS_TEMPLATE=%s\n' "$S/my-code" "$S/my-vars" >"$R/stealthvm.conf"
run modules/03-ovmf-build.sh
is "an explicit pair is kept" '[[ $rc == 0 ]] && said "CODE=$S/my-code, .*=$S/my-vars"'
finish
