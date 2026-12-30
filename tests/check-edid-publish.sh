#!/usr/bin/env bash
# M11: 모듈 40 과 scripts/edid/vm_edid_profile.py 는 EDID 와 매니페스트를 한 쌍으로 게시한다.
# 하나라도 쓰지 못하면 둘 다 이전 내용으로 남고, 다른 VM 의 결과를 덮어쓰지 않으며,
# 시드와 시리얼을 담은 임시 파일은 어떻게 끝나든 지운다.
# 종료 코드: 0 통과, 1 실패, 2 준비 오류, 77 Python 이 없어 시험하지 못함
for py in python python3 ""; do [[ -z "$py" ]] || ! "$py" -I -c 'import sys' >/dev/null 2>&1 || break; done
[[ -n "$py" ]] || { echo "SKIP: Python 이 없어 시험하지 못함. 통과가 아닙니다" >&2; exit 77; }
. "$(dirname -- "${BASH_SOURCE[0]}")/module-sandbox.sh"

install_module lib/common.sh modules/40-edid-profile.sh
mkdir -p "$R/scripts/edid"; source_of scripts/edid/vm_edid_profile.py >"$R/scripts/edid/vm_edid_profile.py"
TOOL="$R/scripts/edid/vm_edid_profile.py" OUT="$H/opt/stealthvm/edid" REAL_PY="$(type -P "$py")" REAL_MKTEMP="$(type -P mktemp)"
native() { cygpath -m "$1" 2>/dev/null || printf '%s\n' "$1"; }
"$REAL_PY" -I "$TOOL" make-fixture --out "$S/base.edid" --with-cta >/dev/null 2>&1 || setup_error "기저 EDID 를 만들 수 없음"

# FAULT: replace:확장자 는 그 파일의 교체를, restore 는 원본을 되돌리는 교체를 실패하게 한다.
# kill:확장자 는 그 자리에서 강제 종료, term 은 모듈의 서브셸에 SIGTERM 을 보낸다.
cat >"$S/fault.py" <<'PY'
import os, runpy, sys
faults = os.environ.get("FAULT", "").split()
real = os.replace
def replace(src, dst, **kw):
    kind = os.path.splitext(dst)[1].lstrip(".")
    if str(src).endswith(".old"):
        if "restore" in faults: raise OSError(5, "input/output error", dst)
    elif "replace:" + kind in faults: raise OSError(28, "no space left", dst)
    elif "kill:" + kind in faults: os._exit(9)
    return real(src, dst, **kw)
os.replace = replace
sys.argv = sys.argv[1:]
runpy.run_path(sys.argv[0], run_name="__main__")
PY
for name in python python3; do
    stub $name '[[ "$2" == */vm_edid_profile.py ]] || exec "'"$REAL_PY"'" "$@"
cp -r "$S/tmp" "$S/secrets"
[[ "${FAULT:-}" != term ]] || { kill -TERM "$PPID"; sleep 0.2; exit 0; }
exec "'"$REAL_PY"'" -I "$S/fault.py" "${@:2}"'
done

SEED=lab-secret-seed SERIAL=GPU-SN-1322621099887
UUID_A=abcdef01-2345-6789-abcd-ef0123456789 UUID_B=11111111-2345-6789-abcd-ef0123456789
derive() {   # VM_NAME UUID [CONF...]; 고장은 FAULT 로 준다
    rm -rf -- "${S:?}/tmp" "${S:?}/secrets"; mkdir "$S/tmp"
    { printf '%s=%q\n' VM_NAME "$1" SMBIOS_SYS_UUID "$2" STEALTHVM_SEED "$SEED" EDID_PROFILE_ENABLE true EDID_BASE_FILE "$(native "$S/base.edid")" \
          GPU_SERIAL_SOURCE override GPU_SERIAL_OVERRIDE "$SERIAL" EDID_OUTPUT_DIR "$(native "$OUT")"
      (( $# < 3 )) || printf '%s\n' "${@:3}"; } >"$R/stealthvm.conf"
    RUN_ENV=(FAULT="${FAULT:-}"); run modules/40-edid-profile.sh
}
state() { snap "$OUT"; }
unchanged() { [[ "$(state)" == "$before" ]]; }
no_temp() { [[ -z "$(find "$OUT" -name '.vmedid*')" ]]; }
no_secret() { [[ -z "$(ls -A "$S/tmp")" ]] && ! grep -rqe "$SEED" -e "$SERIAL" "$S/out" "$OUT"; }
pair() {   # NAME: 매니페스트가 옆에 있는 EDID 를 설명하는가
    "$REAL_PY" -I -c 'import hashlib,json,sys; m=json.load(open(sys.argv[1]+".manifest.json",encoding="utf-8")); sys.exit(m["output"]["edid_sha256"]!=hashlib.sha256(open(sys.argv[1]+".edid","rb").read()).hexdigest())' "$(native "$OUT/$1")" 2>>"$S/out"
}
fresh() { rm -rf -- "${OUT:?}"; FAULT=""; derive VM-A "$UUID_A"; before="$(state)"; }

# ── 정상 게시 ──
fresh
is "EDID 와 매니페스트를 한 쌍으로 게시한다" '(( rc == 0 )) && pair VM-A && no_temp'
is "시드와 시리얼을 파일로 넘기고, 끝나면 지운다" 'grep -rq "$SEED" "$S/secrets" && grep -rq "$SERIAL" "$S/secrets" && no_secret && ! grep -qe "$SEED" -e "$SERIAL" "$S/log"'
derive VM-A "$UUID_A" EDID_OUTPUT_DIR="$(native "$OUT")"
is "같은 입력으로 다시 실행하면 같은 EDID 를 게시한다" '(( rc == 0 )) && pair VM-A && [[ "$(state | grep "\.edid$")" == "$(grep "\.edid$" <<<"$before")" ]]'

# ── 쓰기 실패 ── 시드를 바꾸면 두 파일의 내용이 모두 달라진다.
for kind in json edid; do
    fresh; FAULT=replace:$kind; derive VM-A "$UUID_A" STEALTHVM_SEED=other; FAULT=""
    is "$kind 를 쓰지 못하면 둘 다 이전 파일로 남는다" '(( rc != 0 )) && said "no space left" && unchanged && pair VM-A && no_temp && no_secret'
done
fresh; derive VM-A "$UUID_A" STEALTHVM_SEED=other EDID_MANIFEST_MODE=rw
is "잘못된 매니페스트 권한은 EDID 를 바꾸기 전에 거부한다" '(( rc != 0 )) && said "bad file mode" && unchanged'
rm -rf -- "${OUT:?}"; FAULT="replace:edid replace:json"; derive VM-A "$UUID_A"; FAULT=""
is "처음 게시하다가 실패하면 아무 파일도 남지 않는다" '(( rc != 0 )) && [[ -z "$(find "$OUT" -type f)" ]]'
fresh; FAULT="replace:edid restore"; derive VM-A "$UUID_A" STEALTHVM_SEED=other; FAULT=""
is "되돌리지 못하면 원본의 위치를 알리고 지우지 않는다" '(( rc != 0 )) && said "could not put back .*old file: .*\.vmedid-.*\.old" && ! said "previous files were kept" && [[ "$(sha256sum <"$(find "$OUT" -name "*.old")")" == "$(grep "manifest.json$" <<<"$before" | cut -d" " -f2)"* ]]'
fresh; FAULT=kill:edid; derive VM-A "$UUID_A" STEALTHVM_SEED=other; FAULT=""
is "강제로 종료되면 실패로 끝난다" '(( rc != 0 )) && ! said "완료:" && no_secret'
derive VM-A "$UUID_A" STEALTHVM_SEED=other
is "... 다음 실행이 한 쌍으로 바로잡는다" '(( rc == 0 )) && pair VM-A'
fresh; "$REAL_PY" -I "$TOOL" make-fixture --out "$S/bad.edid" --corrupt checksum >/dev/null 2>&1; derive VM-A "$UUID_A" EDID_BASE_FILE="$(native "$S/bad.edid")"
is "입력이 잘못되면 이전 결과가 있어도 실패로 끝난다" '(( rc != 0 )) && ! said "완료:" && unchanged && no_secret'

# ── 같은 파일 이름이 되는 다른 VM ──
fresh; derive "VM:A" "$UUID_B"; is "이름이 다르면 다른 파일에 쓴다" '(( rc == 0 )) && [[ "$(state | grep "VM-A\.")" == "$before" ]] && pair VM_A'
before="$(state)"; derive "VM A" "$UUID_A" STEALTHVM_SEED=other
is "정규화한 이름만 같은 다른 VM 의 파일은 덮어쓰지 않는다" '(( rc != 0 )) && said "belongs to another VM, .VM:A. .$UUID_B." && unchanged && no_secret'
derive "VM A" "$UUID_B"; is "UUID 가 같으면 이름을 바꾼 같은 VM 이다" '(( rc == 0 )) && pair VM_A'
derive "VM A" "$UUID_A"; is "이름이 같으면 UUID 를 바꾼 같은 VM 이고, 바꿨다고 알린다" '(( rc == 0 )) && said "whose UUID was $UUID_B" && pair VM_A'
fresh; rm -- "$OUT/VM-A.manifest.json"; before="$(state)"; derive VM-A "$UUID_A" STEALTHVM_SEED=other
is "매니페스트가 없어 누구 것인지 모르는 EDID 는 덮어쓰지 않는다" '(( rc != 0 )) && said "its VM is unknown" && unchanged'
fresh; echo '{"vm": 1}' >"$OUT/VM-A.manifest.json"; before="$(state)"; derive VM-A "$UUID_A" STEALTHVM_SEED=other
is "읽을 수 없는 매니페스트도 덮어쓰지 않는다" '(( rc != 0 )) && said "cannot tell which VM" && unchanged'

# ── 시드와 시리얼 ──
stub mktemp 'case "$*" in *edid-serial.*) exec "'"$REAL_MKTEMP"'" -d "$@" ;; esac
path="$("'"$REAL_MKTEMP"'" "$@")" || exit; [[ ! -d "$path" ]] || mkdir "$path/serial"; echo "$path"'
fresh; is "임시 파일에 쓰다가 실패해도 시드가 남지 않는다" '(( rc != 0 )) && no_secret'
rm -- "$S/bin/mktemp"; rm -rf -- "${OUT:?}"
FAULT=term; derive VM-A "$UUID_A"; FAULT=""
for _ in 1 2 3 4 5 6 7 8 9 10; do [[ -n "$(ls -A "$S/tmp")" ]] || break; sleep 0.1; done
is "신호를 받아도 시드가 남지 않고 실패로 끝난다" '(( rc != 0 )) && grep -rq "$SEED" "$S/secrets" && no_secret && [[ -z "$(find "$OUT" -type f)" ]]'
finish
