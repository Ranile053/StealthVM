#!/usr/bin/env bash
# H-09/M-12/M-16/M-20/M-21/D-15/L-15, H4/M1/M2/M3/M5/M16, Platform M8: install.sh 가 모듈을 부르는
# 순서와 멈추는 지점. 00 은 실제 모듈이고 나머지는 자기 번호와 인자를 $S/order 에 적는 대역이다.
# 재초기화 승인(STEALTHVM_TPM_REINIT)을 받은 모듈은 그 값도 적는다.
source "$(dirname "$0")/sandbox.sh"
sections full deploy config bundles coherence profile selfcheck
install_copy install.sh lib/common.sh lib/identity.sh lib/profile-env.sh lib/resource-checks.sh \
    templates/profile-corpus.sh $(git -C "$ROOT" ls-files templates/profile-corpus.d)
mkdir -p "$R/modules" "$R/conf/stealthvm.conf.d" "$R/tests" "$R/real"
# 정적 게이트는 아래에서 따로 본다. 여기서는 설치 순서만 본다.
sed 's/^self_check() {$/self_check() { return 0; }\nreal_self_check() {/' "$R/install.sh" >"$S/install" && cp "$S/install" "$R/install.sh"
for name in 01-base-setup 02-iommu-vfio 03-ovmf-build 04-tpm-setup 05-performance 06-xml-generate 07-deploy 11-cpuid-hardening \
    16-timing-hardening 17-hv-msr-hardening 18-iommu-acpi 24-fastpath-nested 25-perf-msrs-gp 26-apparmor \
    27-anchor-migration 28-sidechan-msrs 29-profile-coherence 30-hv-v9-persona 31-acpi-deep-tables 32-hv-nested \
    33-amd-smbios 34-amd-msr-shaping 35-amd-acpi-deep 36-amd-platform 37-amd-ibs-shaping 38-amd-rapl; do
    cat >"$R/modules/$name.sh" <<SH
call="${name%%-*}\${*:+-\$*}"
echo "\$call\${STEALTHVM_TPM_REINIT+(reinit=\$STEALTHVM_TPM_REINIT)}" >>"$S/order"
if [[ $name == 29-* && -e "$S/verdict" ]]; then cp "$S/verdict" "$H/opt/stealthvm/coherence-env"; fi
if [[ -s "$S/exit-\$call" ]]; then exit "\$(<"$S/exit-\$call")"; fi
SH
done
source_of modules/00-profile-env.sh | sed 's/\${EUID:-\$(id -u)}/${TEST_EUID:-0}/' >"$R/real/00-profile-env.sh"
printf 'echo 00 >>"%s/order"\nexec bash "%s/real/00-profile-env.sh"\n' "$S" "$R" >"$R/modules/00-profile-env.sh"
stub install 'args=(); while (( $# )); do case "$1" in -o|-g) shift ;; *) args+=("$1") ;; esac; shift; done
exec '"$(type -P install)"' "${args[@]}"'
stub chown

env_file="$H/opt/stealthvm/profile-env" pages="$H/sys/kernel/mm/hugepages/hugepages-1048576kB"
mkdir -p "$pages"; echo 0 >"$pages/resv_hugepages"
config() { printf '%s\n' VM_NAME=vm VM_RAM=16 HUGEPAGE_SIZE=1G STEALTHVM_RUN_DIR="$S/run" STEALTHVM_PREFIX="$H/opt/stealthvm" "$@" >"$R/stealthvm.conf"; }
ready() {   # IOMMU, hugepage, 커널 매개변수가 모두 준비된 host
    rm -f "$S"/exit-* "$env_file"
    echo 16 >"$pages/free_hugepages"
    printf '%s\n' '# stealthvm-managed iommu GRUB_CMDLINE_LINUX: intel_iommu=on iommu=pt' 'GRUB_CMDLINE_LINUX="intel_iommu=on iommu=pt"' >"$H/etc/default/grub"
    echo 'quiet intel_iommu=on iommu=pt' >"$H/proc/cmdline"
}
install() { : >"$S/order"; run install.sh "$@"; order="$(tr '\n' ' ' <"$S/order")"; }
menu() { printf '%s\n' "$1" '' q >"$S/answers"; RUN_STDIN="$S/answers"; install; RUN_STDIN=/dev/null; }
profile() { sed -n 's/^STEALTHVM_PROFILE_NAME=//p' "$env_file" 2>/dev/null; }
# stale PROFILE: 다른 설정으로 만든 profile-env
stale() { rm -f "$env_file"; in_sandbox bash "$R/templates/profile-corpus.sh" env "$1" >"$env_file"; }

if in_section full; then
# ── 전체 설치 (H-09, M-12, M-16, M-20) ───────────────────────
ready; config STEALTHVM_PROFILE=skx-sp NVME_PCI=02:00.0 STEALTHVM_QA_FINALIZE_GATE=0
install --full --yes
is "a ready host runs every step unattended, profile first and the device check before 07" \
    '[[ $rc == 0 && "$order" == "00 01 02 05-boot 03 05 06 02-check 07 " ]]'
is "profile-env has the configured profile" '[[ "$(profile)" == skx-sp ]]'
config STEALTHVM_PROFILE=icx STEALTHVM_QA_FINALIZE_GATE=0
install --full --yes
is "a changed profile is applied on the next run" '[[ $rc == 0 && "$(profile)" == icx-sp && "$order" != *02-check* ]]'

ready; echo 3 >"$S/exit-02"
install --full --yes
is "IOMMU off: the boot parameters are completed, then exit code 3 asks for a reboot" \
    '[[ $rc == 3 && "$order" == "00 01 02 05-boot " ]]'
echo 1 >"$S/exit-02"
install --full --yes
is "any other failure of 02 stops the installation" '[[ $rc != 0 && $rc != 3 && "$order" == "00 01 02 " ]]'
ready; echo 0 >"$pages/free_hugepages"
install --full --yes
is "missing 1G pages stop before the OVMF build" '[[ $rc == 3 && "$order" == "00 01 02 05-boot " ]] && said "free=0"'
config HUGEPAGE_SIZE=2M; mkdir -p "$H/sys/kernel/mm/hugepages/hugepages-2048kB"
echo 0 | tee "$H/sys/kernel/mm/hugepages/hugepages-2048kB/"{free,resv}_hugepages >/dev/null
install --full --yes
is "missing 2M pages that a reboot cannot create are not called a reboot problem" \
    '[[ $rc == 1 && "$order" != *03* ]] && said "KERNEL_CMDLINE_PATCH"'
ready; config STEALTHVM_QA_FINALIZE_GATE=0; echo quiet >"$H/proc/cmdline"
install --full --yes
is "parameters that are not active yet ask for a reboot" '[[ $rc == 3 && "$order" != *03* ]] && said "intel_iommu=on iommu=pt"'
printf 'y\ny\ny\n' >"$S/answers"; RUN_STDIN="$S/answers"
install --full
is "... which an attending operator can overrule" '[[ $rc == 0 && "$order" == *"03 05 06 07 " ]]'
RUN_STDIN=/dev/null
# M5: 지운 매개변수는 다시 부팅할 때까지 실행 중인 커널에 남는다.
ready; config STEALTHVM_QA_FINALIZE_GATE=0
sed -i "1i # stealthvm-removed $(<"$H/proc/sys/kernel/random/boot_id"): isolcpus=4-19 nohz_full=4-19" "$H/etc/default/grub"
echo 'quiet intel_iommu=on iommu=pt isolcpus=4-19' >"$H/proc/cmdline"
install --full --yes
is "a removed parameter that is still running asks for a reboot" \
    '[[ $rc == 3 && "$order" != *03* ]] && said "남아 있는 매개변수: isolcpus=4-19$"'
echo 22222222-2222-4222-8222-222222222222 >"$H/proc/sys/kernel/random/boot_id"
install --full --yes
is "... but not one that is running after the reboot, which someone else set" '[[ $rc == 0 && "$order" == *"06 07 " ]]'
ready; echo 5 >"$S/exit-02-check"; config GPU_PCI=01:00.0
install --full --yes
is "a device that became busy stops before 07" '[[ $rc != 0 && "$order" == *"06 02-check " ]]'

finish
fi

if in_section deploy; then
# ── 최초 설치와 일반 배포의 선택 (M16) ───────────────────────
report="$H/opt/stealthvm/qa-reports/vm.json" iso="$S/w.iso"
mkdir -p "${report%/*}"; : >"$iso"
ready; config STEALTHVM_QA_FINALIZE_REPORT="$report" WINDOWS_ISO="$iso"
install --full --yes
is "ISO and no report: the first installation" '[[ $rc == 0 && "$order" == *"06 07-install $iso " ]]'
: >"$report"
install --full --yes
is "ISO and report: the normal deployment, so a rerun does not install again" \
    '[[ $rc == 0 && "$order" == *"06 07 " ]] && said "WINDOWS_ISO 를 쓰지 않고"'
install --full --reinstall --yes
is "--reinstall asks for the installation in spite of the report" '[[ $rc == 0 && "$order" == *"06 07-install $iso " ]]'
config STEALTHVM_QA_FINALIZE_REPORT="$report"
install --full --yes
is "report and no ISO: the normal deployment" '[[ $rc == 0 && "$order" == *"06 07 " ]]'
install --full --yes --reinstall
is "--reinstall without an ISO is refused before the first module" '[[ $rc == 1 && -z "$order" ]] && said "WINDOWS_ISO"'
config STEALTHVM_QA_FINALIZE_REPORT="$report" WINDOWS_ISO="$S/none.iso"
install --full --yes --reinstall
is "... and so is an ISO that is not there" '[[ $rc == 1 && -z "$order" ]] && said "none.iso"'
rm "$report"
config STEALTHVM_QA_FINALIZE_REPORT="$report"
install --full --yes
is "neither: nothing is deployed, and the message names the next step" '[[ $rc == 1 && "$order" != *07* ]] && said "WINDOWS_ISO="'
config STEALTHVM_QA_FINALIZE_GATE=0 WINDOWS_ISO="$iso"
install --full --yes
is "with the gate off an ISO still means the installation, and says how to end it" \
    '[[ $rc == 0 && "$order" == *"06 07-install $iso " ]] && said "WINDOWS_ISO 를 비우고"'

# ── vTPM 재초기화 승인 (H4) ──────────────────────────────────
config STEALTHVM_TPM_REINIT=1
install --module 04-tpm-setup.sh
is "STEALTHVM_TPM_REINIT=1 in the configuration does not reach 04" '[[ $rc == 0 && "$order" == "04 " ]] && said "WARN.*STEALTHVM_TPM_REINIT"'
printf '%s\n' 5 '' 5 '' q >"$S/answers"
RUN_STDIN="$S/answers"; install
is "... from the menu either" '[[ $rc == 0 && "$order" == "04 04 " ]]'
RUN_ENV=(STEALTHVM_TPM_REINIT=1); install
is "the request of this run counts for the first 04 only" '[[ $rc == 0 && "$order" == "04(reinit=1) 04 " ]]'
RUN_STDIN=/dev/null
install --module 04-tpm-setup.sh
is "... with --module too" '[[ $rc == 0 && "$order" == "04(reinit=1) " ]]'
config STEALTHVM_QA_FINALIZE_GATE=0; ready; install --full --yes
is "no other module sees it" '[[ $rc == 0 && "$order" == "00 01 02 05-boot 03 05 06 07 " ]]'
RUN_ENV=()
finish
fi

if in_section config; then
# ── 설정 파일 (M1, M2) ───────────────────────────────────────
ready; config STEALTHVM_QA_FINALIZE_GATE=0
echo 'STEALTHVM_PROFILE=genoa' >"$R/conf/stealthvm.conf.d/90-lab.conf"
echo 'GPU_PCI=(' >"$R/conf/stealthvm.conf.d/10-broken.conf"
install --full --yes
is "a broken conf.d fragment stops the installation before the first module" \
    '[[ $rc != 0 && -z "$order" ]] && said "10-broken.conf"'
rm "$R/conf/stealthvm.conf.d/10-broken.conf"
install --full --yes
is "conf.d values reach the modules" '[[ $rc == 0 && "$(profile)" == genoa-9654 ]]'
rm "$R/conf/stealthvm.conf.d/90-lab.conf"
echo 'VM_NAME=other' >"$S/other.conf"
RUN_ENV=(STEALTHVM_CONF="$S/other.conf")
install --full --yes
is "STEALTHVM_CONF with another file is refused, because 06 and 07 would not follow it" \
    '[[ $rc != 0 && -z "$order" ]] && said "other.conf"'
rm -f "$env_file"; run real/00-profile-env.sh
is "... by 00 too" '[[ $rc != 0 && ! -e "$env_file" ]] && said "other.conf"'
RUN_ENV=(STEALTHVM_CONF="$R/stealthvm.conf")
install --full --yes
is "... but the same file is accepted" '[[ $rc == 0 && -e "$env_file" ]]'
RUN_ENV=()
config STEALTHVM_PROFILE_ENV_FILE="$S/a.env" PROFILE_ENV_FILE="$S/b.env"
install --full --yes
is "two different profile-env paths are refused" '[[ $rc != 0 && -z "$order" ]] && said "a.env" && said "b.env"'
run real/00-profile-env.sh
is "... by 00 too, before it writes one of them" '[[ $rc != 0 && ! -e "$S/a.env" && ! -e "$S/b.env" ]]'
for name in STEALTHVM_PROFILE_ENV_FILE PROFILE_ENV_FILE; do
    rm -f "$S/a.env"; config "$name=$S/a.env" STEALTHVM_PROFILE=icx STEALTHVM_QA_FINALIZE_GATE=0
    install --full --yes
    is "$name alone sets the path for writing and for checking" '[[ $rc == 0 ]] && grep -q "NAME=icx-sp" "$S/a.env"'
done

# ── 표준 입력 (L-15) ─────────────────────────────────────────
ready; config
install --full
is "a closed stdin is explained" '[[ $rc != 0 && -z "$order" ]] && said "\-\-full --yes"'
install
is "... in the menu too" '[[ $rc != 0 ]] && said "표준 입력"'
for option in --force --yes=1 reinstall; do
    install --full "$option"
    is "an unknown option ($option) is refused" '[[ $rc != 0 && -z "$order" ]]'
done
rm "$R/stealthvm.conf"; echo 'VM_NAME=example' >"$R/stealthvm.conf.example"
install --full --yes
is "--yes does not install from the example configuration" '[[ $rc != 0 && -z "$order" && ! -e "$R/stealthvm.conf" ]]'
finish
fi

if in_section bundles; then
# ── 메뉴와 번들 (H-09) ───────────────────────────────────────
config STEALTHVM_PROFILE=genoa; stale adl-p
menu l
is "bundle l replaces a stale profile-env" '[[ $rc == 0 && "$order" == "00 33 "*"06 " && "$(profile)" == genoa-9654 ]]'
config STEALTHVM_PROFILE=adl-p; stale genoa-9654
menu l
is "bundle l refuses an Intel profile before its first module" '[[ $rc != 0 && "$order" == "00 " ]]'
stale genoa-9654; menu m
is "bundle m replaces a stale profile-env" '[[ $rc == 0 && "$order" == "00 32 " && "$(profile)" == adl-p ]]'
for item in g j k 7; do
    stale spr-sp; menu "$item"
    is "menu $item runs 00 first" '[[ $rc == 0 && "$order" == "00 "*"06 " && "$(profile)" == adl-p ]]'
done
config STEALTHVM_PROFILE=adl-p STEALTHVM_PROFILE_ENV_ENABLE=0; stale spr-sp
for item in l m 7; do
    menu "$item"
    is "menu $item stops if 00 is disabled and the file has another profile" '[[ $rc != 0 && "$order" == "00 " ]] && said "spr-sp"'
done
stale adl-p; menu 7
is "a matching file is accepted with 00 disabled" '[[ $rc == 0 && "$order" == "00 06 " ]]'
mkdir -p "$H/sys/module/kvm_intel/parameters"; echo N >"$H/sys/module/kvm_intel/parameters/nested"
config; menu j
is "bundle j says that nested virtualisation is off" '[[ $rc == 0 ]] && said "WARN.*STEALTHVM_KVM_NESTED"'
ready; config NVME_PCI=02:00.0; menu 8
is "menu 8 checks the devices first" '[[ $rc == 0 && "$order" == "02-check 07 " ]]'
finish
fi

if in_section coherence; then
# ── 번들의 정합성 판정 (Platform M8) ─────────────────────────
# 29 는 확인하지 못한 항목이 있어도 0 으로 끝난다. 설치기는 이번에 남긴 판정을 읽어야 한다.
config STEALTHVM_PROFILE=adl-p
passed='OK.*정합성: 모듈 29 통과' open='WARN.*정합성은 확인되지 않았습니다'
printf 'STEALTHVM_COHERENCE_OK="1"\nSTEALTHVM_COHERENCE_INCOMPLETE=""\n' >"$S/verdict"
menu k
is "a complete verdict is reported as verified" '[[ $rc == 0 && "$order" == *29* ]] && said "$passed" && ! said "$open"'
printf 'export STEALTHVM_COHERENCE_OK=0\nexport STEALTHVM_COHERENCE_INCOMPLETE="pv_enforce sgx"\n' >"$S/verdict"
menu k
is "OK=0 is not reported as verified, although 29 returned 0" \
    '[[ $rc == 0 ]] && said "$open" && said "pv_enforce sgx" && ! said "$passed"'
printf 'STEALTHVM_COHERENCE_OK=1\n' >"$H/opt/stealthvm/coherence-env"; touch -d '1 hour ago' "$H/opt/stealthvm/coherence-env"
rm "$S/verdict"
menu k
is "a verdict of an earlier run does not count" '[[ $rc == 0 ]] && said "$open" && ! said "$passed"'
rm "$H/opt/stealthvm/coherence-env"
menu k
is "neither does a missing one" '[[ $rc == 0 ]] && said "$open" && ! said "$passed"'
for item in g j m; do
    menu "$item"
    is "bundle $item, which does not run 29, says that coherence was not checked" \
        '[[ $rc == 0 && "$order" != *29* ]] && said "정합성은 검사하지 않았습니다" && ! said "$passed|일관성 달성"'
done
echo 1 >"$S/exit-29"
menu k
is "a failing 29 stops the bundle" '[[ $rc != 0 ]] && ! said "$passed|$open"'
finish
fi

if in_section profile; then
# ── 모듈 00 의 순서 (M-21) ───────────────────────────────────
config STEALTHVM_PROFILE=adl-p; stale spr-sp; cp "$env_file" "$S/before"
cp "$R/templates/profile-corpus.sh" "$S/corpus"
{ echo 'if [[ "${1:-}" == validate ]]; then echo drift >&2; exit 1; fi'; cat "$S/corpus"; } >"$R/templates/profile-corpus.sh"
run real/00-profile-env.sh
is "a failed module validation leaves the previous profile-env" '[[ $rc != 0 ]] && said drift && cmp -s "$env_file" "$S/before"'
cp "$S/corpus" "$R/templates/profile-corpus.sh"
rm -rf "${S:?}/run"
RUN_ENV=(TEST_EUID=1000)
run real/00-profile-env.sh
is "without root 00 says so before it touches anything" \
    '[[ $rc != 0 && ! -e "$S/run" ]] && said "must run as root" && cmp -s "$env_file" "$S/before"'
RUN_ENV=()

# ── 오버레이 경로 ────────────────────────────────────────────
mkdir "$S/overlays"; printf 'STEALTHVM_PROFILE_BASE=icx-sp\nSTEALTHVM_PROFILE_SKU="Lab CPU"\n' >"$S/overlays/lab-1.env"
config STEALTHVM_PROFILE=lab-1 STEALTHVM_PROFILE_CORPUS_INTEL="$S/overlays"
install --module 00-profile-env.sh
is "an overlay directory of the operator is used" '[[ $rc == 0 && "$(profile)" == icx-sp ]]'
config STEALTHVM_PROFILE=genoa STEALTHVM_PROFILE_CORPUS_INTEL="$S/overlays" STEALTHVM_PROFILE_CORPUS_AMD="$S/overlays"
install --module 00-profile-env.sh
is "... but its path and other settings are not frozen into profile-env" \
    '[[ $rc == 0 && "$(profile)" == genoa-9654 ]] && ! grep -qE "CORPUS|RUN_DIR|PREFIX" "$env_file"'
config STEALTHVM_PROFILE=adl-p; rm -rf "${S:?}/run"

# ── 필수 출력과 요약 (M3) ────────────────────────────────────
no_temp() { ! compgen -G "$H/opt/stealthvm/*.??????" >/dev/null; }
: >"$S/run"   # 요약을 둘 디렉터리의 자리에 파일이 있다
run real/00-profile-env.sh
is "a summary that cannot be written is a visible warning, not a failure" \
    '[[ $rc == 0 && "$(profile)" == adl-p ]] && said "WARN.*cannot write .*00-profile-env.summary" && no_temp'
rm "$S/run"; run real/00-profile-env.sh
is "the summary names the profile" '[[ $rc == 0 ]] && grep -q "profile_canonical: adl-p" "$S/run/00-profile-env.summary"'

# 매니페스트를 풀어 쓰는 함수의 대역. 실제 도구는 lib/hardware-profile.sh 가 부른다.
hw="$H/opt/stealthvm/hardware-profile.env"
cat >>"$R/lib/common.sh" <<SH
stealthvm_apply_hw_profile() {
    [[ -n "\${STEALTHVM_HW_PROFILE_JSON:-}" && "\$1" != - ]] || return 0
    if [[ -e "$S/hw-fails" ]]; then die "manifest rejected"; fi
    echo "VM_CORES=8" >"\$1"
}
SH
config STEALTHVM_PROFILE=adl-p STEALTHVM_HW_PROFILE_JSON="$S/dump.json"
stale spr-sp; cp "$env_file" "$S/before"; echo old >"$hw"
unpublished() { cmp -s "$env_file" "$S/before" && [[ "$(<"$hw")" == old ]] && no_temp; }
: >"$S/hw-fails"; run real/00-profile-env.sh
is "a manifest that cannot be converted leaves both files as they were" '[[ $rc != 0 ]] && unpublished && said "manifest rejected"'
rm "$S/hw-fails"
stub mv 'if [[ "${!#}" == */hardware-profile.env ]]; then echo "mv: I/O error" >&2; exit 1; fi
exec '"$(type -P mv)"' "$@"'
run real/00-profile-env.sh
is "a failure of the second replacement undoes the first" '[[ $rc != 0 ]] && unpublished && said "I/O error" && said "previous profile-env is back"'
rm "$env_file"; run real/00-profile-env.sh
is "... also if there was no previous profile-env" '[[ $rc != 0 && ! -e "$env_file" && "$(<"$hw")" == old ]] && no_temp'
unstub mv
run real/00-profile-env.sh
is "both files are published together" \
    '[[ $rc == 0 && "$(profile)" == adl-p && "$(<"$hw")" == VM_CORES=8 ]] && no_temp'
finish
fi

if in_section selfcheck; then
# ── self-check 집계 (D-15) ───────────────────────────────────
sed 's/^self_check() { return 0; }$//; s/^real_self_check() {$/self_check() {/' "$R/install.sh" >"$S/install" && cp "$S/install" "$R/install.sh"
for gate in $(grep -oE 'tests/check-[a-z0-9-]+\.sh' "$R/install.sh" | sort -u); do echo 'exit 0' >"$R/$gate"; done
run install.sh --self-check
is "all gates passing is a pass" '[[ $rc == 0 ]] && said "self-check PASS"'
echo 'exit 77' >"$R/tests/check-guest-finalize-pipeline.sh"   # L5
run install.sh --self-check
is "a gate that could not verify everything makes the result incomplete, not a pass" \
    '[[ $rc == 2 ]] && said "NOT verified.: check-guest-finalize-pipeline.sh" && said INCOMPLETE && ! said "self-check PASS"'
echo 'exit 0' >"$R/tests/check-guest-finalize-pipeline.sh"
rm -f "$R/tests/check-shell-safety.sh"
run install.sh --self-check
is "a missing gate is not counted as a pass" '[[ $rc == 1 ]] && said "NOT_RUN: check-shell-safety.sh" && said "19/20 gate"'
code=1; gates=()
while IFS= read -r gate; do   # every gate ends with a code of its own
    gates+=("$gate=$((++code))"); echo "echo \"args=\$*\"; exit $code" >"$R/$gate"
done < <(grep -oE 'tests/check-[a-z0-9-]+\.sh' "$R/install.sh" | sort -u)
RUN_ENV=(QEMU_ACPI_VERIFY_TREE=/qemu); run install.sh --self-check; RUN_ENV=()
each_counts() {
    local gate name
    for gate in "${gates[@]}"; do name="${gate%=*}"; said "FAIL: ${name##*/} exited ${gate##*=}\$" || return 1; done
}
is "each of the 21 gates runs and its own exit code is counted" \
    '[[ $rc == 1 && ${#gates[@]} == 21 ]] && each_counts && said "21 gate.s. failed"'
is "... and only the requested chain check gets the tree" \
    '[[ "$(grep -c "^args=/qemu\$" "$S/out"):$(grep -c "^args=\$" "$S/out")" == 1:20 ]]'
finish
fi
