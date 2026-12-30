#!/usr/bin/env bash
# H-09/M-12/M-16/M-20/M-21/D-15/L-15: install.sh 가 모듈을 부르는 순서와 멈추는 지점.
# 00 은 실제 모듈이고 나머지는 자기 번호와 인자를 $S/order 에 적는 대역이다.
source "$(dirname "$0")/sandbox.sh"
install_copy install.sh lib/common.sh lib/identity.sh lib/profile-env.sh lib/resource-checks.sh \
    templates/profile-corpus.sh $(git -C "$ROOT" ls-files templates/profile-corpus.d)
mkdir -p "$R/modules" "$R/conf/stealthvm.conf.d" "$R/tests" "$R/real"
# 정적 게이트는 아래에서 따로 본다. 여기서는 설치 순서만 본다.
sed 's/^self_check() {$/self_check() { return 0; }\nreal_self_check() {/' "$R/install.sh" >"$S/install" && cp "$S/install" "$R/install.sh"
for name in 01-base-setup 02-iommu-vfio 03-ovmf-build 05-performance 06-xml-generate 07-deploy 11-cpuid-hardening \
    16-timing-hardening 17-hv-msr-hardening 18-iommu-acpi 24-fastpath-nested 25-perf-msrs-gp 26-apparmor \
    27-anchor-migration 28-sidechan-msrs 29-profile-coherence 30-hv-v9-persona 31-acpi-deep-tables 32-hv-nested \
    33-amd-smbios 34-amd-msr-shaping 35-amd-acpi-deep 36-amd-platform 37-amd-ibs-shaping 38-amd-rapl; do
    cat >"$R/modules/$name.sh" <<SH
call="${name%%-*}\${*:+-\$*}"
echo "\$call" >>"$S/order"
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
ready; echo 5 >"$S/exit-02-check"; config GPU_PCI=01:00.0
install --full --yes
is "a device that became busy stops before 07" '[[ $rc != 0 && "$order" == *"06 02-check " ]]'

# ── 표준 입력 (L-15) ─────────────────────────────────────────
ready; config
install --full
is "a closed stdin is explained" '[[ $rc != 0 && -z "$order" ]] && said "\-\-full --yes"'
install
is "... in the menu too" '[[ $rc != 0 ]] && said "표준 입력"'
install --full --force
is "an unknown option is refused" '[[ $rc != 0 && -z "$order" ]]'
rm "$R/stealthvm.conf"; echo 'VM_NAME=example' >"$R/stealthvm.conf.example"
install --full --yes
is "--yes does not install from the example configuration" '[[ $rc != 0 && -z "$order" && ! -e "$R/stealthvm.conf" ]]'

# ── 메뉴와 번들 (H-09) ───────────────────────────────────────
stale() { rm -f "$env_file"; bash "$R/templates/profile-corpus.sh" env "$1" >"$env_file"; }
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

# ── self-check 집계 (D-15) ───────────────────────────────────
sed 's/^self_check() { return 0; }$//; s/^real_self_check() {$/self_check() {/' "$R/install.sh" >"$S/install" && cp "$S/install" "$R/install.sh"
for gate in $(grep -oE 'tests/check-[a-z0-9-]+\.sh' "$R/install.sh" | sort -u); do echo 'exit 0' >"$R/$gate"; done
run install.sh --self-check
is "all gates passing is a pass" '[[ $rc == 0 ]] && said "self-check PASS"'
sed -i '/^ *check-shell-safety\.sh) *r23_shell_safety_rc=\$grc/d' "$R/install.sh"
run install.sh --self-check
is "a gate whose result is not recorded is not counted as a pass" '[[ $rc == 1 ]] && said "NOT_RUN: check-shell-safety.sh"'
finish
