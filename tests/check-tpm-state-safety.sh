#!/usr/bin/env bash
# H-08/M-24/H4/M10: 모듈 04 는 그 실행에 준 STEALTHVM_TPM_REINIT=1 없이는 vTPM 상태를 지우거나 덮어쓰지
# 않는다. 상태가 있는지는 sudo 로 확인하고, 확인할 수 없으면 아무것도 바꾸지 않는다. 새 상태는 옆에서
# 완성한 뒤 옮기고, 완료 표시는 그 상태의 사본을 검사해 통과했을 때만 남긴다.
#
# 권한 차이는 경로로 흉내 낸다. 모듈에는 $S/view 를 알려 주는데 그 경로는 존재하지 않고,
# sudo 대역만 $S/real 로 바꿔 실행한다. 일반 권한으로 확인하면 항상 "없음"으로 보인다.
#
# swtpm 과 tpm2_getcap 은 묶음 tools 에만 대역이 있다. host 에 설치돼 있어도 쓰지 않는다 (L7).
source "$(dirname "$0")/sandbox.sh"
sections state create tools libtpms
install_copy lib/common.sh lib/identity.sh modules/04-tpm-setup.sh
stub sudo 'args=()
for arg in "$@"; do args+=("${arg//$S\/view/$S/real}"); done
if [[ -e "$S/deny" && "${args[*]}" == *tpm2-00.permall* ]]; then echo "sudo: permission denied" >&2; exit 1; fi
exec "${args[@]}"'
stub chown
# 실제 swtpm_setup 처럼 --overwrite 없이는 기존 상태를 거부하고, 모르는 옵션에는 실패한다. 상태 파일을
# 먼저 만들고 인증서를 나중에 넣으므로 setup-fails 는 만들다 만 파일을 남긴다.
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
if [[ -e "$dir/tpm2-00.permall" && $overwrite == 0 ]]; then echo "state exists"; exit 1; fi
if [[ -e "$S/setup-fails" ]]; then echo partial >"$dir/tpm2-00.permall"; echo "cannot start the TPM"; exit 1; fi
if [[ -e "$S/setup-races" ]]; then echo other >"$S/real/vm/tpm2-00.permall"; fi
echo fresh >"$dir/tpm2-00.permall"'
# 잠긴 .lock 은 내용이 held 인 파일로 흉내 낸다. Windows 의 Python 에는 fcntl 이 없다.
cat >"$S/prelude.py" <<'PY'
import errno, os, sys, types
def _lockf(fd, *_):
    if os.read(fd, 4) == b"held":
        raise OSError(errno.EAGAIN, "Resource temporarily unavailable")
sys.modules["fcntl"] = types.SimpleNamespace(LOCK_EX=2, LOCK_NB=4, lockf=_lockf)
PY

real="$S/real/vm" state="$S/real/vm/tpm2-00.permall" marker="$S/real/vm/.stealthvm-tpm-complete"
config() { printf 'VM_NAME=vm\nTPM_DIR=%s/view/vm\n%s\n' "$S" "${1:-}" >"$R/stealthvm.conf"; }
# existing [marker] [CONTENT]: 이미 쓰고 있는 vTPM 을 만든다.
existing() {
    rm -rf -- "${S:?}/real" "${S:?}/deny" "${S:?}/setup-fails"; mkdir -p "$real"
    content=secrets
    if [[ "${1:-}" == marker ]]; then : >"$marker"; shift; fi
    if (( $# )); then content="$1"; fi
    printf '%s' "$content" >"$state"; echo lock >"$real/.lock"
}
kept() { [[ "$(<"$state")" == "$content" && "$(<"$real/.lock")" == lock ]]; }
no_stage() { ! compgen -G "$real/.stealthvm-init.*" >/dev/null; }
tpm() { run modules/04-tpm-setup.sh "$@"; }
untouched() { kept && ! logged '^(swtpm_setup --tpm2|chown|sudo (rm|mkdir|chown|touch))'; }
config

if in_section state; then
# ── 상태 보존 (H-08) ─────────────────────────────────────────
existing
tpm
is "state that only root can see is preserved" '[[ $rc == 0 ]] && untouched'
is "the preserved state is reported" 'said "STEALTHVM_TPM_REINIT=1"'
existing marker
tpm
is "completed state is preserved on a rerun" '[[ $rc == 0 ]] && untouched && [[ -e "$marker" ]]'
existing marker; mv "$state" "$S/real/elsewhere"; MSYS=winsymlinks:sys ln -s "$S/real/elsewhere" "$state"
tpm
is "state that is kept elsewhere through a symbolic link is preserved too" '[[ $rc == 0 && -L "$state" ]] && untouched'

existing; : >"$S/deny"
tpm
is "an undeterminable state stops the module before any change" '[[ $rc != 0 ]] && untouched'
RUN_ENV=(STEALTHVM_TPM_REINIT=1)
tpm
is "... even when reinitialisation was requested" '[[ $rc != 0 ]] && untouched'

for value in 2 yes true ''; do
    existing
    RUN_ENV=(STEALTHVM_TPM_REINIT="$value")
    tpm
    is "STEALTHVM_TPM_REINIT='$value' does not reinitialise" 'untouched && [[ $rc != 0 || -z "$value" ]]'
done
RUN_ENV=()

# ── 다시 초기화는 그 실행에만 (H4) ───────────────────────────
mkdir -p "$R/conf/stealthvm.conf.d"
again="다시 초기화하려면"
existing marker; config STEALTHVM_TPM_REINIT=1
tpm; first=$rc; tpm
is "STEALTHVM_TPM_REINIT=1 left in stealthvm.conf reinitialises nothing, however often 04 runs" \
    '[[ $first == 0 && $rc == 0 && -e "$marker" ]] && untouched && said "WARN.*STEALTHVM_TPM_REINIT" && said "$again"'
config; echo 'STEALTHVM_TPM_REINIT=1' >"$R/conf/stealthvm.conf.d/50-tpm.conf"
tpm
is "... nor from conf.d" '[[ $rc == 0 && -e "$marker" ]] && untouched && said "WARN.*STEALTHVM_TPM_REINIT"'
printf 'export STEALTHVM_TPM_REINIT=1\n' >"$R/conf/stealthvm.conf.d/50-tpm.conf"
tpm
is "... nor when the file exports it" '[[ $rc == 0 ]] && untouched'
rm "$R/conf/stealthvm.conf.d/50-tpm.conf"
config STEALTHVM_TPM_REINIT=0; RUN_ENV=(STEALTHVM_TPM_REINIT=1)
tpm
is "the request of this run counts even if the configuration says 0" '[[ $rc == 0 && "$(<"$state")" == fresh ]]'
RUN_ENV=(); existing; tpm
is "... and does not carry over to the next run" '[[ $rc == 0 ]] && untouched'
config

existing marker; echo admin >"$real/notes"
RUN_ENV=(STEALTHVM_TPM_REINIT=1)
tpm
is "STEALTHVM_TPM_REINIT=1 replaces the state with a finished one" \
    '[[ $rc == 0 && "$(<"$state")" == fresh && "$(<"$real/notes")" == admin ]] && no_stage && ! logged "^swtpm_setup .*view/vm( |$)"'
is "the old completion marker is gone" '[[ ! -e "$marker" ]]'
existing marker; : >"$S/setup-fails"
tpm
is "a failed reinitialisation keeps the old state and its marker" '[[ $rc != 0 && -e "$marker" ]] && kept && no_stage'
rm "$S/setup-fails"; existing marker; printf held >"$real/.lock"
tpm
is "a state that a running swtpm holds is not replaced" \
    '[[ $rc != 0 && "$(<"$state")" == secrets && -e "$marker" ]] && no_stage && said "another swtpm"'
RUN_ENV=()

for bad in 'VM_NAME=' 'VM_NAME=../other' 'TPM_DIR=relative' 'TPM_DIR=/' 'TPM_DIR=/a/../b' 'TPM_MANUFACTURER=ACME'; do
    existing; config "$bad"
    tpm
    is "$bad is refused before any change" '[[ $rc != 0 && -z "$(ls -A "$S/cwd")" ]] && untouched'
done
finish
fi

if in_section create; then
# ── 새 상태 만들기 (M-24, M10) ───────────────────────────────
tpm
is "a new state is created" '[[ $rc == 0 && "$(<"$state")" == fresh ]] && no_stage && ! logged "^swtpm_setup .*--overwrite"'
is "without the tools to verify it, it is not marked as complete" '[[ ! -e "$marker" ]] && said "WARN.*검증 불가"'
is "options that swtpm_setup does not have are not passed" '! logged "^swtpm_setup .*--tpm-(model|manufacturer)"'
rm -rf -- "${S:?}/real"
echo --tpm-manufacturer --tpm-model >"$S/setup-options"
tpm
is "options that it has are passed" '[[ $rc == 0 ]] && logged "--tpm-manufacturer IFX --tpm-model SLB9670"'
rm -rf -- "${S:?}/real" "${S:?}/setup-options"; : >"$S/setup-fails"
tpm
is "a swtpm_setup failure is explained, not just returned" '[[ $rc != 0 ]] && said "swtpm_setup .*rc=1" && said "cannot start the TPM"'
is "... and leaves no half-made state behind" '[[ ! -e "$state" && ! -e "$marker" ]] && no_stage'
rm "$S/setup-fails"; tpm
is "... so the next run creates it" '[[ $rc == 0 && "$(<"$state")" == fresh ]]'
rm -rf -- "${S:?}/real"; : >"$S/setup-races"
tpm
is "a state that another process created meanwhile is not overwritten" '[[ $rc != 0 && "$(<"$state")" == other ]] && no_stage'
rm "$S/setup-races"

# 예전 버전이 만들다 만 상태
existing marker ""
tpm
is "an empty state file is not complete, and its marker is withdrawn" \
    '[[ $rc != 0 && ! -e "$marker" && ! -s "$state" ]] && said "초기화가 끝나지 않았습니다" && said "STEALTHVM_TPM_REINIT=1"'
finish
fi

if in_section tools; then
# ── 상태와 제조사 검증 (M-24, M10) ───────────────────────────
# swtpm 대역은 데이터와 제어 소켓을 따로 열고, 내용이 partial 인 상태에서는 실패한다. tpm2_getcap 은
# 데이터 소켓으로만 응답하고, 내용이 no-ek 인 상태에는 EK 인증서가 없다.
make_socket='use Socket; for (@ARGV) { socket(my $s, AF_UNIX, SOCK_STREAM, 0); bind($s, sockaddr_un($_)) or exit 1; push @s, $s } sleep 20'
if perl -e "${make_socket/sleep 20/exit 0}" "$S/tmp/probe" 2>/dev/null && [[ -S "$S/tmp/probe" ]]; then
    allow_tool perl
    stub swtpm 'data="" ctrl="" state=""
while (( $# )); do
    case "$1" in
        --server) data="${2##*path=}" ;; --ctrl) ctrl="${2##*path=}" ;; --tpmstate) state="${2#dir=}" ;;
    esac
    shift
done
content="$(cat "$state/tpm2-00.permall" 2>/dev/null)"
echo "verify-state $state ($content)" >>"$S/log"
if [[ -e "$S/swtpm-fails" || "$content" == partial ]]; then echo "swtpm: cannot load the state"; exit 1; fi
exec perl -e '"'$make_socket'"' $data $ctrl'
    stub tpm2_getcap 'socket="${TPM2TOOLS_TCTI#swtpm:path=}"
[[ "$TPM2TOOLS_TCTI" == swtpm:path=* && -S "$socket" ]] || exit 1
case "$1" in
    properties-fixed) printf "TPM2_PT_MANUFACTURER:\n  raw: 0x%s\n" "$(<"$S/vendor")" ;;
    handles-nv-index) if [[ "$(cat "${socket%/*}/state/tpm2-00.permall")" != no-ek ]]; then echo "- 0x1C00002"; fi
                      echo "- 0x1C08000" ;;
esac'
    echo 49465800 >"$S/vendor"
    existing
    tpm
    is "a sound state with the right manufacturer completes the setup" '[[ $rc == 0 && -e "$marker" ]] && kept'
    is "the check reads a copy of this state, not an empty TPM and not the file itself" \
        'logged "^verify-state /.*\(secrets\)" && ! logged "^verify-state .*/(view|real)/"'
    rm -rf -- "${S:?}/real"; tpm
    is "a new state is verified and marked in the same run" '[[ $rc == 0 && -e "$marker" ]] && logged "^verify-state .*\(fresh\)"'
    for content in partial no-ek; do
        existing marker "$content"
        tpm
        is "a state left by an interrupted setup ($content) fails, is kept, and loses its marker" \
            '[[ $rc != 0 && ! -e "$marker" ]] && kept && said "STEALTHVM_TPM_REINIT=1"'
    done
    existing partial; : >"$S/cert.der"; config "TPM_EK_CERT_PATH=$S/cert.der"
    tpm
    is "no certificate is injected into a state that is not sound" '[[ $rc != 0 ]] && kept && said "넣지 않습니다"'
    config
    existing marker; : >"$S/swtpm-fails"
    tpm
    is "a host where not even an empty TPM runs proves nothing about the state" \
        '[[ $rc != 0 && -e "$marker" ]] && kept && said "임시 TPM 을 실행하지 못함"'
    rm "$S/swtpm-fails"
    echo 58595a00 >"$S/vendor"
    existing marker
    tpm
    is "a different manufacturer fails and keeps the state" '[[ $rc != 0 && ! -e "$marker" ]] && kept'
    is "no temporary TPM is left behind" '! compgen -G "$S/tmp/vmtpm.*" >/dev/null'
else
    echo "skip - checks with swtpm: this host cannot create Unix sockets with perl"
fi
finish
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
tpm --patch-source
is "a libtpms without the expected definitions is refused before building" \
    '[[ $rc != 0 ]] && said "PLATFORM_MANUFACTURER" && ! logged "^(autogen|make)" && kept'
config $'LIBTPMS_REV=complete\nLIBTPMS_COMMIT=0000000000000000000000000000000000000000'
tpm --patch-source
is "a commit other than the pinned one is refused" '[[ $rc != 0 ]] && said "0000000" && ! logged "^(autogen|make)"'
config LIBTPMS_REV=complete
tpm --patch-source
is "the patched library goes to a private prefix" \
    '[[ $rc == 0 ]] && logged "^autogen .*--prefix=$H/opt/stealthvm/libtpms" && ! logged "^(sudo )?ldconfig" && ! logged "prefix=/usr"'
is "the definitions are patched" 'grep -q "PLATFORM_MANUFACTURER (0x49465800)" "$S/built.h"'
is "patching keeps the existing state" 'kept'
finish
