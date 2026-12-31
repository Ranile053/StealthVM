#!/usr/bin/env bash
# H-12/H-13/M-06/M-23/L-09, M8/M9: 모듈 03 을 작은 가짜 edk2 저장소로 끝까지 실행한다.
# 네트워크는 쓰지 않는다. git 의 url.insteadOf 로 GitHub 주소를 로컬 저장소로 돌린다.
source "$(dirname "$0")/sandbox.sh"
install_copy lib/common.sh lib/identity.sh modules/03-ovmf-build.sh

# ── 가짜 edk2 ───────────────────────────────────────────────
# edksetup.sh 는 실제 것처럼 WORKSPACE 와 PACKAGES_PATH 를 기본값 없이 참조하고, build 는
# 패치된 소스를 그대로 산출물에 담아 어떤 값으로 빌드했는지 볼 수 있게 한다.
edk2="$S/edk2"
fake_remote https://github.com/tianocore/edk2.git "$edk2"
# edk2-stable202405 는 삭제된 Zeex/subhook 를 가리킨다. 그 주소는 네트워크로 나가지
# 못하게 막고, upstream 이 쓰는 tianocore/edk2-subhook 만 로컬 저장소로 연결한다.
subhook_src="$S/subhook-src"
git init -q "$subhook_src"
mkdir -p "$subhook_src/include"
echo '/* fake subhook */' >"$subhook_src/include/subhook.h"
fake_commit "$subhook_src" v1
cat >"$S/.gitconfig" <<EOF
[url "file://$subhook_src"]
    insteadOf = https://github.com/tianocore/edk2-subhook.git
[url "file://$S/no-such-subhook"]
    insteadOf = https://github.com/Zeex/subhook.git
[protocol]
    file = always
EOF
mkdir -p "$edk2/OvmfPkg" "$edk2/MdePkg" "$edk2/BaseTools" \
    "$edk2/UnitTestFrameworkPkg/Library/SubhookLib"
cat >"$edk2/.gitmodules" <<'EOF'
[submodule "UnitTestFrameworkPkg/Library/SubhookLib/subhook"]
	path = UnitTestFrameworkPkg/Library/SubhookLib/subhook
	url = https://github.com/Zeex/subhook.git
EOF
# 작업트리에 중첩 저장소를 두어 fake_commit 이 gitlink 를 그대로 커밋하게 한다.
git clone -q "$subhook_src" "$edk2/UnitTestFrameworkPkg/Library/SubhookLib/subhook"
printf 'OEM "BOCHS " TABLE "BXPC    "\n' >"$edk2/OvmfPkg/Dsdt.asl"
printf 'char *model = "QEMU Standard PC";\n' >"$edk2/OvmfPkg/Model.c"
printf 'char *vendor = "EDK II";\n' >"$edk2/OvmfPkg/Smbios.c"
printf 'int unrelated;\n' >"$edk2/MdePkg/Lib.c"
mkdir -p "$edk2/MdeModulePkg"
cat >"$edk2/MdeModulePkg/MdeModulePkg.dec" <<'DEC'
  gEfiMdeModulePkgTokenSpaceGuid.PcdAcpiDefaultOemId|"INTEL "|VOID*|0x30001034
  gEfiMdeModulePkgTokenSpaceGuid.PcdAcpiDefaultOemTableId|0x20202020324B4445|UINT64|0x30001035
  gEfiMdeModulePkgTokenSpaceGuid.PcdAcpiDefaultCreatorId|0x20202020|UINT32|0x30001037
DEC
cat >"$edk2/edksetup.sh" <<'SH'
if [ -n "$WORKSPACE" ] && [ -z "$PACKAGES_PATH" ]; then
    export EDK_TOOLS_PATH="$WORKSPACE/BaseTools"
fi
mkdir -p "$WORKSPACE/Conf" && : >"$WORKSPACE/Conf/target.txt"
SH
printf 'Build/\nConf/\n' >"$edk2/.gitignore"
fake_commit "$edk2" v1
printf 'OEM "INTEL " TABLE "OVMF    "\n' >"$edk2/OvmfPkg/Dsdt.asl"
# v2 는 OvmfPkg 뿐 아니라 MdeModulePkg 의 ACPI 기본 PCD 도 없는 리비전이다.
# 아래 경고 테스트가 실제로 "바꿀 OEM 문자열이 없는" 경우를 보게 한다.
rm -f -- "$edk2/MdeModulePkg/MdeModulePkg.dec"
fake_commit "$edk2" v2-no-oem-strings
stub build 'if [[ -e "$S/build-fails" ]]; then echo "error: broken toolchain"; exit 1; fi
fv="$WORKSPACE/Build/OvmfX64/RELEASE_GCC5/FV"; mkdir -p "$fv"
cat "$WORKSPACE"/OvmfPkg/*.asl "$WORKSPACE"/OvmfPkg/*.c >"$fv/OVMF_CODE.fd"
{ echo vars; cat "$fv/OVMF_CODE.fd"; } >"$fv/OVMF_VARS.fd"'
stub make
stub apt-get
stub chown
for tool in wget curl; do stub "$tool" 'echo "no network" >&2; exit 4'; done

out="$H/opt/stealthvm/ovmf" manifest="$H/opt/stealthvm/build/edk2-source.manifest"
config() { printf 'OVMF_BUILD_CUSTOM=true\nEDK2_REV=v1\n%s\n' "$1" >"$R/stealthvm.conf"; }
recorded() { grep -qxF -- "$1" "$manifest"; }

config $'ACPI_OEM_ID="AAAAAA"\nACPI_OEM_TABLE_ID="TABLE1"\nACPI_CREATOR_ID="CRE1"'
run modules/03-ovmf-build.sh
is "a first build works although edksetup.sh reads unset variables" '[[ $rc == 0 && -s "$out/OVMF_CODE.fd" && -s "$out/OVMF_VARS.fd" ]]'
is "the deleted subhook URL is replaced by the upstream mirror" \
    '[[ $rc == 0 && -s "$H/opt/stealthvm/build/edk2/UnitTestFrameworkPkg/Library/SubhookLib/subhook/include/subhook.h" ]]'
is "BaseTools is built with the GCC 16 C23 compatibility fallback" \
    'logged "^make -C BaseTools .*CC=gcc -std=gnu11 .*EXTRA_OPTFLAGS=-Wno-unused-but-set-variable"'
is "the firmware has the configured OEM values" 'grep -q "\"AAAAAA\" TABLE \"TABLE1  \"" "$out/OVMF_CODE.fd"'
is "the ACPI OEM PCDs carry the configured identity" \
    'grep -qF "PcdAcpiDefaultOemId|\"AAAAAA\"" "$H/opt/stealthvm/build/edk2/MdeModulePkg/MdeModulePkg.dec" &&
     grep -qF "PcdAcpiDefaultOemTableId|0x202031454C424154" "$H/opt/stealthvm/build/edk2/MdeModulePkg/MdeModulePkg.dec" &&
     grep -qF "PcdAcpiDefaultCreatorId|0x31455243" "$H/opt/stealthvm/build/edk2/MdeModulePkg/MdeModulePkg.dec"'
is "the manifest records the values and the result" \
    'recorded "acpi_oem_id='"'AAAAAA'"'" && recorded "patched_acpi_files=2" && recorded build=complete'
is "the pair is published with the hashes that module 06 compares" \
    '[[ "$(sed "s/.*[ *]//" "$out/OVMF.sha256" | tr "\n" " ")" == "OVMF_CODE.fd OVMF_VARS.fd " ]] && (cd "$out" && sha256sum --quiet -c OVMF.sha256)'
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

# ── M9: 두 파일의 교체가 도중에 실패한다 ─────────────────────
# mv 대역은 fail-publish 에 적힌 대상으로 옮기지 못한다. restore 로 시작하는 줄은 되돌리는 이동이다.
cp "$out/OVMF.sha256" "$S/hashes"
stub mv 'case "$*" in *"/old/"*) step=restore ;; *) step=replace ;; esac
if grep -qx "$step ${*: -1:1}" "$S/fail-publish" 2>/dev/null; then echo "mv: I/O error" >&2; exit 1; fi
exec "$S/tools/mv" "$@"'
same_as_before() { cmp -s "$out/OVMF_CODE.fd" "$S/code" && cmp -s "$out/OVMF_VARS.fd" "$S/vars" && cmp -s "$out/OVMF.sha256" "$S/hashes"; }
no_stage() { ! compgen -G "$out/.publish.*" >/dev/null; }
config 'ACPI_OEM_ID="CCCCCC"'
for name in OVMF_CODE.fd OVMF_VARS.fd OVMF.sha256; do
    echo "replace $out/$name" >"$S/fail-publish"
    run modules/03-ovmf-build.sh
    is "if $name cannot be replaced, the previous pair and its hashes are back" \
        '[[ $rc != 0 ]] && said "I/O error" && same_as_before && no_stage && recorded build=incomplete'
done
printf '%s\n' "replace $out/OVMF_VARS.fd" "restore $out/OVMF_CODE.fd" >"$S/fail-publish"
run modules/03-ovmf-build.sh
is "if that fails too, the message names the place of the previous files" \
    '[[ $rc != 0 ]] && said "cannot restore $out/OVMF_CODE.fd; the previous files are in $out/.publish" && cmp -s "$out"/.publish.*/old/OVMF_CODE.fd "$S/code"'
is "... and the hashes no longer match the CODE file, so module 06 refuses the pair" \
    '! (cd "$out" && sha256sum --status -c OVMF.sha256)'
rm -rf -- "${out:?}"; echo "replace $out/OVMF_VARS.fd" >"$S/fail-publish"
run modules/03-ovmf-build.sh
is "a first build that cannot be published leaves no half pair" '[[ $rc != 0 && -z "$(ls -A "$out")" ]]'
unstub mv; rm "$S/fail-publish"
stub flock 'exit 1'
run modules/03-ovmf-build.sh
is "a second build at the same time is refused" '[[ $rc != 0 ]] && said "진행 중" && ! logged "^build"'
stub flock
run modules/03-ovmf-build.sh
is "the next build publishes the new pair" '[[ $rc == 0 ]] && grep -q CCCCCC "$out/OVMF_CODE.fd" && recorded build=complete && no_stage'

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
# M8: 산출물 디렉터리에 있어도 직접 지정한 쌍은 그대로 쓴다. 06 의 테스트가 같은 경우를 본다.
mkdir -p "$out/lab"; : >"$out/lab/CODE.fd"; : >"$out/lab/VARS.fd"
for pair in "$out/OVMF_CODE.fd $out/OVMF_VARS.fd" "$out/lab/CODE.fd $out/lab/VARS.fd"; do
    printf 'OVMF_BUILD_CUSTOM=false\nOVMF_CODE=%s\nOVMF_VARS_TEMPLATE=%s\n' ${pair} >"$R/stealthvm.conf"
    run modules/03-ovmf-build.sh
    is "... also below the output directory (${pair%% *})" '[[ $rc == 0 ]] && said "CODE=${pair% *}, .*=${pair#* }\$"'
done
printf 'OVMF_BUILD_CUSTOM=false\nOVMF_CODE=%s\n' "$out/lab/CODE.fd" >"$R/stealthvm.conf"
run modules/03-ovmf-build.sh
is "a CODE file alone gets the VARS file next to it" '[[ $rc == 0 ]] && said "CODE=$out/lab/CODE.fd, .*=$out/lab/VARS.fd\$"'
finish
