#!/usr/bin/env bash
# H-08/M-24: 모듈 04 는 명시적인 STEALTHVM_TPM_REINIT=1 없이는 vTPM 상태를 지우거나 덮어쓰지
# 않는다. 상태가 있는지는 sudo 로 확인하고, 확인할 수 없으면 아무것도 바꾸지 않는다.
#
# 권한 차이는 경로로 흉내 낸다. 모듈에는 $S/view 를 알려 주는데 그 경로는 존재하지 않고,
# sudo 대역만 $S/real 로 바꿔 실행한다. 일반 권한으로 확인하면 항상 "없음"으로 보인다.
source "$(dirname "$0")/sandbox.sh"
install_copy lib/common.sh lib/identity.sh modules/04-tpm-setup.sh
stub sudo 'args=()
for arg in "$@"; do args+=("${arg//$S\/view/$S/real}"); done
if [[ -e "$S/deny" && "${args[*]}" == *tpm2-00.permall* ]]; then echo "sudo: permission denied" >&2; exit 1; fi
exec "${args[@]}"'
stub chown
# 실제 swtpm_setup 처럼 --overwrite 없이는 기존 상태를 거부하고, 모르는 옵션에는 실패한다.
stub swtpm_setup 'dir="" overwrite=0
options="$(cat "$S/setup-options" 2>/dev/null)"
if [[ "$1" == --help ]]; then echo "--tpmstate --overwrite $options"; exit 0; fi
while (( $# )); do
    case "$1" in
        --tpmstate) dir="$2"; shift ;;
        --overwrite) overwrite=1 ;;
        --tpm2|--create-ek-cert|--create-platform-cert) ;;
        *) [[ " $options " == *" $1 "* ]] || { echo "unrecognized option $1"; exit 1; }; shift ;;
    esac
    shift
done
if [[ -e "$S/setup-fails" ]]; then echo "cannot start the TPM"; exit 1; fi
if [[ -e "$dir/tpm2-00.permall" && $overwrite == 0 ]]; then echo "state exists"; exit 1; fi
echo fresh >"$dir/tpm2-00.permall"'

real="$S/real/vm" state="$S/real/vm/tpm2-00.permall" marker="$S/real/vm/.stealthvm-tpm-complete"
config() { printf 'VM_NAME=vm\nTPM_DIR=%s/view/vm\n%s\n' "$S" "${1:-}" >"$R/stealthvm.conf"; }
# existing [marker]: 이미 쓰고 있는 vTPM 을 만든다.
existing() {
    rm -rf -- "${S:?}/real" "${S:?}/deny" "${S:?}/setup-fails"; mkdir -p "$real"
    echo secrets >"$state"; echo lock >"$real/.lock"
    if [[ "${1:-}" == marker ]]; then : >"$marker"; fi
}
kept() { [[ "$(<"$state")" == secrets && "$(<"$real/.lock")" == lock ]]; }
untouched() { kept && ! logged '^(swtpm_setup --tpm2|chown|sudo (rm|mkdir|chown|touch))'; }

# ── 상태 보존 (H-08) ─────────────────────────────────────────
config
existing
run modules/04-tpm-setup.sh
is "state that only root can see is preserved" '[[ $rc == 0 ]] && untouched'
is "the preserved state is reported" 'said "STEALTHVM_TPM_REINIT=1"'
existing marker
run modules/04-tpm-setup.sh
is "completed state is preserved on a rerun" '[[ $rc == 0 ]] && untouched && [[ -e "$marker" ]]'

existing; : >"$S/deny"
run modules/04-tpm-setup.sh
is "an undeterminable state stops the module before any change" '[[ $rc != 0 ]] && untouched'
RUN_ENV=(STEALTHVM_TPM_REINIT=1)
run modules/04-tpm-setup.sh
is "... even when reinitialisation was requested" '[[ $rc != 0 ]] && untouched'

for value in 2 yes true ''; do
    existing
    RUN_ENV=(STEALTHVM_TPM_REINIT="$value")
    run modules/04-tpm-setup.sh
    is "STEALTHVM_TPM_REINIT='$value' does not reinitialise" 'untouched && [[ $rc != 0 || -z "$value" ]]'
done
existing marker
RUN_ENV=(STEALTHVM_TPM_REINIT=1)
run modules/04-tpm-setup.sh
is "STEALTHVM_TPM_REINIT=1 reinitialises through swtpm_setup --overwrite" \
    '[[ $rc == 0 && "$(<"$state")" == fresh ]] && logged "^swtpm_setup .*--overwrite" && ! logged "sudo rm .*(permall|lock)"'
is "the old completion marker is gone" '[[ ! -e "$marker" ]]'
RUN_ENV=()

# ── 새 상태 만들기 (M-24) ────────────────────────────────────
rm -rf -- "${S:?}/real"
run modules/04-tpm-setup.sh
is "new state is created without --overwrite" \
    '[[ $rc == 0 && "$(<"$state")" == fresh ]] && ! logged "^swtpm_setup .*--overwrite"'
is "options that swtpm_setup does not have are not passed" '! logged "^swtpm_setup .*--tpm-(model|manufacturer)"'
rm -rf -- "${S:?}/real"
echo --tpm-manufacturer --tpm-model >"$S/setup-options"
run modules/04-tpm-setup.sh
is "options that it has are passed" '[[ $rc == 0 ]] && logged "--tpm-manufacturer IFX --tpm-model SLB9670"'
rm -rf -- "${S:?}/real" "${S:?}/setup-options"; : >"$S/setup-fails"
run modules/04-tpm-setup.sh
is "a swtpm_setup failure is explained, not just returned" '[[ $rc != 0 ]] && said "swtpm_setup .*rc=1" && said "cannot start the TPM"'

for bad in 'VM_NAME=' 'VM_NAME=../other' 'TPM_DIR=relative' 'TPM_DIR=/' 'TPM_DIR=/a/../b' 'TPM_MANUFACTURER=ACME'; do
    existing; config "$bad"
    run modules/04-tpm-setup.sh
    is "$bad is refused before any change" '[[ $rc != 0 && -z "$(ls -A "$S/cwd")" ]] && untouched'
done
config

# ── 제조사 검증 (M-24) ───────────────────────────────────────
# swtpm 대역은 데이터와 제어 소켓을 따로 연다. tpm2_getcap 은 데이터 소켓으로만 응답한다.
make_socket='use Socket; for (@ARGV) { socket(my $s, AF_UNIX, SOCK_STREAM, 0); bind($s, sockaddr_un($_)) or exit 1; push @s, $s } sleep 20'
if perl -e "${make_socket/sleep 20/exit 0}" "$S/tmp/probe" 2>/dev/null && [[ -S "$S/tmp/probe" ]]; then
    stub swtpm 'data="" ctrl="" state=""
while (( $# )); do
    case "$1" in
        --server) data="${2##*path=}" ;; --ctrl) ctrl="${2##*path=}" ;; --tpmstate) state="${2#dir=}" ;;
    esac
    shift
done
echo "verify-state $state" >>"$S/log"
exec perl -e '"'$make_socket'"' $data $ctrl'
    stub tpm2_getcap '[[ "$TPM2TOOLS_TCTI" == swtpm:path=* && -S "${TPM2TOOLS_TCTI#swtpm:path=}" ]] || exit 1
printf "TPM2_PT_MANUFACTURER:\n  raw: 0x%s\n" "$(<"$S/vendor")"'
    echo 49465800 >"$S/vendor"
    existing
    run modules/04-tpm-setup.sh
    is "a matching manufacturer completes the setup" '[[ $rc == 0 && -e "$marker" ]] && kept'
    is "the check uses its own state, not the VM's" 'logged "^verify-state /" && ! logged "^verify-state .*/(view|real)/"'
    echo 58595a00 >"$S/vendor"
    existing
    run modules/04-tpm-setup.sh
    is "a different manufacturer fails and keeps the state" '[[ $rc != 0 && ! -e "$marker" ]] && kept'
    is "no temporary TPM is left behind" '! compgen -G "$S/tmp/vmtpm.*" >/dev/null'
    rm -f "$S/bin/swtpm" "$S/bin/tpm2_getcap"
else
    echo "skip - manufacturer check: this host cannot create Unix sockets with perl"
fi

# ── libtpms 소스 패치 (M-24) ─────────────────────────────────
fixture="$S/libtpms"
fake_remote https://github.com/stefanberger/libtpms.git "$fixture"
mkdir -p "$fixture/src/tpm2"
printf '#define MANUFACTURER "IBM"\n#define VENDOR_STRING_1 "SW"\n' >"$fixture/src/tpm2/TpmProfile.h"
printf '#!/bin/sh\necho "autogen $*" >>"%s/log"\ncp src/tpm2/TpmProfile.h "%s/built.h"\n' "$S" "$S" >"$fixture/autogen.sh"
chmod +x "$fixture/autogen.sh"
git -C "$fixture" add -A && git -C "$fixture" update-index --chmod=+x autogen.sh
fake_commit "$fixture" incomplete
for name in PLATFORM_MANUFACTURER VENDOR_STRING_2 FIRMWARE_V1 FIRMWARE_V2; do
    echo "#define $name 0" >>"$fixture/src/tpm2/TpmProfile.h"
done
fake_commit "$fixture" complete
stub make; stub ldconfig
existing
config LIBTPMS_REV=incomplete
run modules/04-tpm-setup.sh --patch-source
is "a libtpms without the expected definitions is refused before building" \
    '[[ $rc != 0 ]] && said "PLATFORM_MANUFACTURER" && ! logged "^(autogen|make)" && kept'
config $'LIBTPMS_REV=complete\nLIBTPMS_COMMIT=0000000000000000000000000000000000000000'
run modules/04-tpm-setup.sh --patch-source
is "a commit other than the pinned one is refused" '[[ $rc != 0 ]] && said "0000000" && ! logged "^(autogen|make)"'
config LIBTPMS_REV=complete
run modules/04-tpm-setup.sh --patch-source
is "the patched library goes to a private prefix" \
    '[[ $rc == 0 ]] && logged "^autogen .*--prefix=$H/opt/stealthvm/libtpms" && ! logged "^(sudo )?ldconfig" && ! logged "prefix=/usr"'
is "the definitions are patched" 'grep -q "PLATFORM_MANUFACTURER (0x49465800)" "$S/built.h"'
is "patching keeps the existing state" 'kept'
finish
