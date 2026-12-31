#!/usr/bin/env bash
# 모듈 39 와 scripts/host/mmio_emulation_ctl.py 가 규칙과 매니페스트를 한 묶음으로 게시하는지 확인한다.
#   M2, M9  잘못된 규칙, 게시 실패, 강제 종료 뒤에도 이전 파일 집합이 남고, 제거 실패는 실패로 끝난다.
#           다른 곳에서 등록한 rule-*.json 은 지우거나 바꾸지 않는다.
#   M10     매니페스트에 적힌 위치가 실제 위치이고, 동시에 등록해도 규칙을 잃지 않는다.
#   L4      읽을 수 없는 규칙 표현은 파일을 바꾸기 전에 거부한다.
# applier 와 libvirt 훅의 설치, 제거와 동작은 check-host-mmio-applier.sh 가 확인한다.
# 종료 코드: 0 통과, 1 실패, 2 준비 오류, 77 Python 이 없어 시험하지 못함
for py in python python3 ""; do [[ -z "$py" ]] || ! "$py" -I -c 'import sys' >/dev/null 2>&1 || break; done
[[ -n "$py" ]] || { echo "SKIP: Python 이 없어 시험하지 못함. 통과가 아닙니다" >&2; exit 77; }
. "$(dirname -- "${BASH_SOURCE[0]}")/module-sandbox.sh"
deny_host_tools "$S/denied"

install_module lib/common.sh lib/file-txn.sh modules/39-host-mmio-emulation.sh templates/libvirt-hooks/qemu.d/90-stealthvm-mmio.sh
install_mmio_tools
CTL="$R/scripts/host/mmio_emulation_ctl.py" IFACE="$H/run/stealthvm/mmio-emu"
native() { cygpath -m "$1" 2>/dev/null || printf '%s\n' "$1"; }

# FAULT 로 고른 파일에서만 실패한다. replace:이름, unlink:이름 은 오류, kill:이름 은 그 자리에서 강제 종료,
# slow:이름 은 0.3초 뒤 진행이다. restore 는 원본을 되돌리는 교체를 실패하게 한다.
cat >"$S/fault.py" <<'PY'
import os, runpy, sys, time
faults = os.environ.get("FAULT", "").split()
real_replace, real_unlink = os.replace, os.unlink
def replace(src, dst, **kw):
    name = os.path.basename(dst)
    if str(src).endswith(".restore"):
        if "restore" in faults: raise OSError(28, "no space left", dst)
    elif "replace:" + name in faults: raise OSError(28, "no space left", dst)
    elif "kill:" + name in faults: os._exit(9)
    elif "slow" in faults: time.sleep(0.3)
    return real_replace(src, dst, **kw)
def unlink(path, **kw):
    in_backup = "dir_fd" in kw or ".backup-" in str(path)
    if not in_backup and "unlink:" + os.path.basename(path) in faults: raise OSError(1, "not permitted", path)
    return real_unlink(path, **kw)
os.replace, os.unlink = replace, unlink
sys.argv = sys.argv[1:]
runpy.run_path(sys.argv[0], run_name="__main__")
PY
REAL_PY="$(type -P "$py")"
for name in python python3; do
    stub $name '[[ "$2" == */mmio_emulation_ctl.py ]] || exec "'"$REAL_PY"'" "$@"
exec "'"$REAL_PY"'" -I "$S/fault.py" "${@:2}"'
done
ctl() { rc=0; FAULT="${FAULT:-}" "$S/bin/python" -I "$CTL" --interface-dir "$IFACE" "$@" >"$S/out" 2>&1 || rc=$?; }

mkdir -p "$S/blobs"; printf '\xde\xad\xbe\xef\x01\x02\x03\x04' >"$S/blobs/a.bin"
BLOB="$(native "$S/blobs/a.bin")"
A="gpa=0xf0000000 size=0x1000 blob=$BLOB" B="gpa=0xf0001000 size=0x1000 blob=$BLOB flags=repeat" C="gpa=0xf0002000 size=8 blob=$BLOB"
RESET=true
publish() {   # 규칙... 실행할 때의 고장은 FAULT 로 준다
    { printf 'VM_NAME=testvm\nHOST_MMIO_EMULATION=true\nHOST_MMIO_EMULATION_INTERFACE_DIR=%q\nHOST_MMIO_EMULATION_RESET=%s\nHOST_MMIO_EMULATION_RULES=(' "$IFACE" "$RESET"
      printf ' %q' "$@"; echo ' )'; } >"$R/stealthvm.conf"
    RUN_ENV=(FAULT="${FAULT:-}"); run modules/39-host-mmio-emulation.sh
}
disable() { printf 'HOST_MMIO_EMULATION=false\nHOST_MMIO_EMULATION_INTERFACE_DIR=%q\n' "$IFACE" >"$R/stealthvm.conf"; RUN_ENV=(FAULT="${FAULT:-}"); run modules/39-host-mmio-emulation.sh; }
state() { find "$IFACE" -mindepth 1 -not -name .lock 2>/dev/null | LC_ALL=C sort; snap "$IFACE" | grep -v '/\.lock$'; }
rules() { (cd "$IFACE" 2>/dev/null && ls rule-*.json 2>/dev/null) | tr '\n' ' '; }
manifest() { "$REAL_PY" -I -c 'import json,sys; m=json.load(open(sys.argv[1],encoding="utf-8")); print(eval(sys.argv[2]))' "$IFACE/manifest.json" "$1" 2>&1 | tr -d '\r'; }
fresh() { rm -rf -- "${IFACE:?}"; RESET=true FAULT=""; publish "$A" "$B"; before="$(state)"; }
unchanged() { [[ "$(state)" == "$before" ]]; }

# ── 게시 ──
fresh
is "규칙 두 개와 매니페스트를 게시한다" '(( rc == 0 )) && [[ "$(rules)" == "rule-1.json rule-2.json " && "$(manifest "m[\"rule_count\"], len(m[\"rules\"])")" == "(2, 2)" ]]'
is "M10: 매니페스트에 적힌 위치가 게시된 위치다" '[[ "$(native "$(manifest "m[\"interface_dir\"]")")" == "$(native "$IFACE")" ]]'
is "임시 파일을 남기지 않는다" '[[ "$(find "$IFACE" -mindepth 1 | wc -l)" -le 4 && -z "$(find "$IFACE" -name ".stage*" -o -name ".backup*" -o -name ".tmp*")" ]]'
publish "$A"
is "규칙이 줄면 남는 파일을 치운다" '(( rc == 0 )) && [[ "$(rules)" == "rule-1.json " && "$(manifest "m[\"rule_count\"]")" == 1 ]]'

# ── 거부 (M2, L4): 파일은 그대로다 ──
fresh
publish "$C" "gpa=0xf0000001 size=0x1000 blob=$BLOB"
is "뒤에 있는 규칙이 잘못되어도 아무것도 바꾸지 않는다" '(( rc != 0 )) && said "not 8-byte aligned" && unchanged'
mkdir -p "$S/blobs/with space"; cp "$S/blobs/a.bin" "$S/blobs/with space/"
publish "gpa=0xf0000000 size=8 blob=$(native "$S/blobs")/with space/a.bin"
is "L4: 공백이 있는 경로는 잘라 읽지 않고 거부한다" '(( rc != 0 )) && said "no value may contain a blank" && unchanged'
publish "gpa=0xf0000000 size=8 blob=$(native "$S/blobs")/*.bin"
is "L4: 와일드카드를 파일 이름으로 확장하지 않는다" '(( rc != 0 )) && said "cannot read blob file" && unchanged'
publish "$C colour=red"; is "모르는 항목을 거부한다" '(( rc != 0 )) && said "cannot read .colour=red" && unchanged'
publish "$C gpa=0x10"; is "두 번 적은 항목을 거부한다" '(( rc != 0 )) && said "gpa is given twice" && unchanged'
publish "$C bar=-1"; is "구조체에 들어가지 않는 값을 거부한다" '(( rc != 0 )) && said "bar: -1 is not in" && unchanged'
publish "gpa=0xfffffffffffffff8 size=8 blob=$BLOB"; is "주소 공간의 끝에 닿는 구간은 커널처럼 거부한다" '(( rc != 0 )) && said "wraps u64" && unchanged'

# ── 게시 실패 (M9) ──
stub mv '[[ "${!#}" != */manifest.json && "${!#}" != */mmio-emu/ ]] || exit 1; exec "$(type -P -a mv | tail -n 1)" "$@"'   # 고치기 전 코드는 mv 로 게시했다
for where in replace:rule-1.json replace:rule-2.json replace:manifest.json; do
    fresh; FAULT=$where; publish "$C" "$A"; FAULT=""
    is "M9: ${where#*:} 을 쓰지 못하면 이전 집합이 모두 남는다" '(( rc != 0 )) && said "previous files were kept" && unchanged'
done
fresh; FAULT=unlink:rule-2.json; publish "$C"; FAULT=""
is "M9: 옛 규칙을 지우지 못해도 이전 집합이 모두 남는다" '(( rc != 0 )) && unchanged'
rm -f -- "$S/bin/mv"
fresh; FAULT=kill:manifest.json; publish "$C" "$A"; FAULT=""
is "M9: 게시 도중 강제로 종료되면 실패로 보고한다" '(( rc != 0 )) && ! said "스테이징 완료"'
ctl list
is "... 다음 명령이 이전 집합을 되돌린다" '(( rc == 0 )) && said "undid an interrupted publish" && unchanged'
fresh; FAULT="replace:manifest.json restore"; publish "$C" "$A"; FAULT=""
is "되돌리지 못하면 그렇다고 알리고 원본의 위치를 알린다" '(( rc != 0 )) && said "could not restore .*original files are in" && ! said "previous files were kept" && [[ -n "$(find "$IFACE" -path "*/.backup-*/rule-1.json")" ]]'
ctl list
is "... 원인이 사라지면 다음 명령이 되돌린다" '(( rc == 0 )) && unchanged'

# ── 다른 곳에서 등록한 파일 (M9) ──
fresh; ctl register --gpa 0xe0000000 --size 8 --blob "$BLOB" --bdf operator; cp "$IFACE/rule-3.json" "$S/operator"
kept() { cmp -s "$S/operator" "$IFACE/rule-3.json"; }
publish "$A" "$B" "$C"
is "M9: 다른 규칙 파일을 지우거나 덮어쓰지 않고, 번호를 건너뛴다" '(( rc == 0 )) && kept && [[ "$(rules)" == "rule-1.json rule-2.json rule-3.json rule-4.json " && "$(manifest "[r[\"handle\"] for r in m[\"rules\"]]")" == "[1, 2, 4]" ]] && said "rule-3.json not in the manifest"'
before="$(state)"; publish "gpa=0xe0000000 size=8 blob=$BLOB"
is "다른 규칙 파일과 겹치면 거부한다" '(( rc != 0 )) && said "overlaps handle 3" && unchanged'
RESET=false; publish "gpa=0xd0000000 size=8 blob=$BLOB"; RESET=true
is "추가 방식은 모든 규칙을 매니페스트에 넣는다" '(( rc == 0 )) && kept && [[ "$(manifest "m[\"rule_count\"], m[\"managed\"]")" == "(5, [1, 2, 4, 5])" ]]'
disable
is "비활성화하면 이 모듈이 게시한 것만 치운다" '(( rc == 0 )) && kept && [[ "$(rules)" == "rule-3.json " && ! -e "$IFACE/manifest.json" ]]'
fresh; sed -i 's/"bdf": ""/"bdf": "edited"/' "$IFACE/rule-1.json"; before="$(state)"; publish "$C"
is "운영자가 고친 규칙 파일을 지우지 않는다" '(( rc == 0 )) && grep -q edited "$IFACE/rule-1.json" && said "rule-1.json not in the manifest"'

# ── 비활성화 ──
fresh; disable
is "비활성화하면 규칙과 매니페스트가 없다" '(( rc == 0 )) && [[ -z "$(rules)" && ! -e "$IFACE/manifest.json" ]]'
disable; is "남은 것이 없어도 성공한다" '(( rc == 0 ))'
fresh; FAULT=unlink:rule-2.json; stub rm '[[ " $* " != *"/rule-2.json "* ]] || exit 1; exec "$(type -P -a rm | tail -n 1)" "$@"'; disable; FAULT=""; command rm -f -- "$S/bin/rm"
is "M9: 치우지 못하면 실패로 끝나고 전부 남는다" '(( rc != 0 )) && said "applier 가 아직 적용할 수 있음" && unchanged'
fresh; sed -i '/"managed"/,/\]/d' "$IFACE/manifest.json"; sed -i -z 's/,\([[:space:]]*"rule_count"\)/,\1/' "$IFACE/manifest.json"; before="$(state)"; disable
is "누가 게시했는지 알 수 없는 매니페스트는 지우지 않고 실패한다" '(( rc != 0 )) && said "does not say which rules module 39 manages" && unchanged'

# ── 동시 등록 (M10) ──
rm -rf -- "${IFACE:?}"
for i in 1 2 3 4; do (FAULT=slow "$S/bin/python" -I "$CTL" --interface-dir "$IFACE" register --gpa "0x${i}000" --size 8 --blob "$BLOB" >"$S/reg$i" 2>&1) & done; wait
is "M10: 동시에 등록한 규칙이 모두 남고 번호가 다르다" '[[ "$(rules)" == "rule-1.json rule-2.json rule-3.json rule-4.json " && "$(cat "$S"/reg[1-4] | grep -o "handle=[0-9]*" | sort -u | wc -l)" == 4 ]]'
for i in 1 2 3; do (FAULT=slow "$S/bin/python" -I "$CTL" --interface-dir "$IFACE" register --gpa 0x9000 --size 8 --blob "$BLOB" >/dev/null 2>&1 && echo "won" >"$S/won$i") & done; wait
is "M10: 같은 구간을 동시에 등록하면 하나만 성공한다" '[[ "$(cat "$S"/won? | grep -c won)" == 1 ]]'
finish
