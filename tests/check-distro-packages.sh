#!/usr/bin/env bash
# Arch 계열의 패키지 이름 (모듈 01, 03, 08, 09). /etc/os-release 의 ID 가 Arch 계열(EndeavourOS 등)이면
#   - pacman -S --noconfirm --needed 한 번으로 설치하고, 부분 업그레이드(-Sy)는 하지 않는다
#   - 공식 저장소의 실제 패키지 이름만 넘긴다. 없는 이름(bridge-utils, iasl)도 가상 이름(iptables-nft, xxd)도 안 된다
#   - 대체 패키지 acpica(iasl), iproute2(ip, bridge), iptables 가 들어간다
#   - 설치가 실패하면 실행한 명령, 종료 코드, 해석되지 않은 대상을 알리고 다음 단계로 가지 않는다
# pacman 대역은 tests/fixtures/arch-packages.txt (공식 저장소 스냅샷) 로 `pacman -S` 의 대상 해석을 흉내 낸다.
# 실제 pacman 은 부르지 않는다. 동기화 DB 가 있으면 (Arch host 의 /var/lib/pacman/sync, 또는
# STEALTHVM_PACMAN_SYNC_DIR=<core.db, extra.db 가 든 디렉터리>) 스냅샷도 그 DB 와 대조한다. 없으면 그 묶음은 skip.
source "$(dirname "$0")/sandbox.sh"
sections base builds syncdb
install_copy lib/common.sh lib/identity.sh modules/01-base-setup.sh modules/03-ovmf-build.sh \
    modules/08-kvm-patch.sh modules/09-qemu-acpi-hardening.sh

FIXTURE="$ROOT/tests/fixtures/arch-packages.txt"
[[ -r "$FIXTURE" ]] || setup_error "missing $FIXTURE"
tr -d '\r' <"$FIXTURE" >"$S/arch-packages.txt"
declare -A STATE=()
while read -r name state _; do
    if [[ -n "$name" && "$name" != \#* ]]; then STATE[$name]="$state"; fi
done <"$S/arch-packages.txt"
(( ${#STATE[@]} > 0 )) || setup_error "no names in $FIXTURE"

# pacman 대역: 대상 해석만 흉내 낸다. 스냅샷의 package 와 virtual 은 해석되고, missing, 스냅샷에 없는 이름,
# $S/pacman-drop 에 적은 이름(* 은 전부)은 pacman 처럼 "error: target not found" 로 끝난다. 대상이 하나라도
# 없으면 아무것도 설치하지 않는다. $S/pacman-fail 이 있으면 해석은 되지만 설치 단계에서 실패한다.
{ printf '#!%s\nS=%q\n' "$REAL_BASH" "$S"; cat <<'SH'; } >"$S/bin/pacman"
printf '%s\n' "pacman${*:+ $*}" >>"$S/log"
args=("$@") targets=() bad=() sync=0 print=0 i=0
while (( i < ${#args[@]} )); do
    arg="${args[i]}" i=$((i + 1))
    case "$arg" in
        --print-format) i=$((i + 1)) ;;
        --) targets+=("${args[@]:i}"); break ;;
        --*) ;;
        -*) if [[ "$arg" == *S* ]]; then sync=1; fi
            if [[ "$arg" == *p* ]]; then print=1; fi ;;
        *) targets+=("$arg") ;;
    esac
done
if (( ! sync || ${#targets[@]} == 0 )); then echo "pacman stub: only -S with targets is modelled: $*" >&2; exit 2; fi
for t in "${targets[@]}"; do
    state="$(awk -v n="$t" '$1 == n { print $2; exit }' "$S/arch-packages.txt")"
    if grep -qxF -e "$t" -e '*' "$S/pacman-drop" 2>/dev/null; then state=missing; fi
    case "$state" in
        package|virtual) if (( print )); then printf '%s\n' "$t"; fi ;;
        "") printf '%s\n' "$t" >>"$S/pacman-unknown"; bad+=("$t") ;;
        *) bad+=("$t") ;;
    esac
done
for t in ${bad[@]+"${bad[@]}"}; do echo "error: target not found: $t" >&2; done
if (( ${#bad[@]} > 0 )); then exit 1; fi
if (( ! print )) && [[ -e "$S/pacman-fail" ]]; then
    echo "error: failed to commit transaction (conflicting files)" >&2
    exit 1
fi
exit 0
SH
chmod +x "$S/bin/pacman"

# 마지막 run 에서 pacman -S (설치. -Sp 는 빼고)에 넘긴 대상, 한 줄에 하나
targets() { awk '$1 == "pacman" && $2 == "-S" { for (i = 3; i <= NF; i++) if ($i !~ /^-/) print $i }' "$S/log"; }
has() { targets | grep -qxF -- "$1"; }
# 대상이 모두 스냅샷의 package 인가. 아니면 그 대상을 "이름=상태" 로 알리고 1.
only_real() {
    local name list=""
    for name in $(targets); do
        [[ "${STATE[$name]:-}" == package ]] || list+=" $name=${STATE[$name]:-unknown}"
    done
    [[ -z "$list" ]] || { printf '       | not a package in the snapshot:%s\n' "$list"; return 1; }
}
os_release() { printf '%s\n' "$@" >"$H/etc/os-release"; }
endeavouros=('NAME="EndeavourOS"' 'PRETTY_NAME="EndeavourOS"' 'ID="endeavouros"' 'ID_LIKE="arch"' 'BUILD_ID=rolling')

if in_section base; then
# ── 모듈 01 ──────────────────────────────────────────────────
for tool in apt-get dnf usermod lsmod modprobe; do stub "$tool"; done
stub id 'case "$*" in "-nG "*) echo "tester libvirt kvm" ;; *) exec '"$(type -P id)"' "$@" ;; esac'
mkdir -p "$H/etc/modprobe.d"
base() { run modules/01-base-setup.sh; }

os_release "${endeavouros[@]}"
base
is "EndeavourOS (ID=endeavouros) takes the Arch path: pacman -S --noconfirm --needed, not apt-get or dnf" \
    '[[ $rc == 0 ]] && said "배포판 감지: EndeavourOS" && logged "^sudo pacman -S --noconfirm --needed " && ! logged "^(apt-get|dnf) "'
is "... without bridge-utils and iasl, which no Arch repository has" '! has bridge-utils && ! has iasl'
is "... with the replacements acpica (iasl) and iproute2 (ip, bridge), and iptables instead of iptables-nft" \
    'has acpica && has iproute2 && has iptables && ! has iptables-nft'
is "... and only names that are packages in the snapshot (no missing, virtual or unknown name)" only_real
is "... in one transaction, without a partial upgrade (-Sy)" \
    '[[ "$(grep -c "^pacman -S " "$S/log")" == 1 ]] && ! logged "^pacman -S[a-z]*y"'
is "the services come after the packages" 'said "패키지 설치 완료" && logged "^systemctl enable --now libvirtd"'
first="$(targets)"

os_release 'ID=arch' 'PRETTY_NAME="Arch Linux"'
base
is "ID=arch installs the same list" '[[ $rc == 0 && -n "$first" && "$(targets)" == "$first" ]]'

# ── 실패하면 무엇이 실패했는지 알린다 ─────────────────────────
os_release "${endeavouros[@]}"
echo acpica >"$S/pacman-drop"
base
is "a name the repositories do not have stops module 01 before the services, with the command and its exit code" \
    '[[ $rc != 0 ]] && said "error: target not found: acpica" && ! said "패키지 설치 완료" && ! logged "systemctl enable" &&
     said "패키지 설치 실패 \(기본 가상화 패키지\) — 종료 코드 1: sudo pacman -S --noconfirm --needed .*acpica"'
is "... and that name alone is reported as missing" 'said "pacman 저장소에 없는 대상: acpica —"'
echo '*' >"$S/pacman-drop"
base
is "if no name resolves, the message points at the sync databases" \
    '[[ $rc != 0 ]] && said "어느 대상도 pacman 동기화 DB 에서 해석되지 않음"'
rm -f "$S/pacman-drop"; : >"$S/pacman-fail"
base
is "a failure with names that resolve points at the pacman output instead" \
    '[[ $rc != 0 ]] && said "모든 대상은 동기화 DB 에서 해석됨" && ! said "저장소에 없는 대상" && ! logged "systemctl enable"'
rm -f "$S/pacman-fail"

# ── 다른 배포판은 그대로 ─────────────────────────────────────
os_release 'ID=debian' 'PRETTY_NAME="Debian"'
base
is "Debian keeps its names (bridge-utils, iasl) and does not call pacman" \
    '[[ $rc == 0 ]] && logged "^apt-get install -y .*bridge-utils.* iasl " && ! logged "^pacman"'
os_release 'ID=fedora' 'PRETTY_NAME="Fedora Linux"'
base
is "... so does Fedora" '[[ $rc == 0 ]] && logged "^dnf install -y .*bridge-utils.* iasl " && ! logged "^pacman"'
is "pacman was never asked for a name outside the snapshot" '[[ ! -s "$S/pacman-unknown" ]]'
finish
fi

if in_section builds; then
# ── 모듈 03, 08, 09 의 빌드 의존성 ───────────────────────────
fn() { awk -v start="$2() {" '$0 == start { p = 1 } p; p && /^}/ { exit }' "$R/$1"; }
# 모듈의 함수 하나를 lib/common.sh 와 함께 실행한다. 인자: 모듈 함수 [먼저 실행할 코드]
call() {
    { printf 'source %q\n' "$R/lib/common.sh"; printf '%s\n' "${3:-}"; fn "$1" "$2"; printf '%s\n' "$2"; } >"$R/call.sh"
    run call.sh
}
os_release "${endeavouros[@]}"
call modules/03-ovmf-build.sh install_build_deps
is "module 03 (OVMF build): acpica instead of iasl, only package names, pacman -S --noconfirm --needed" \
    '[[ $rc == 0 ]] && has acpica && ! has iasl && only_real && logged "^sudo pacman -S --noconfirm --needed "'
mkdir -p "$H/lib/modules/6.6.0-test/build"; stub patch
call modules/08-kvm-patch.sh check_prerequisites 'KERNEL_VERSION=6.6.0-test'
is "module 08 (kernel build): only package names" '[[ $rc == 0 ]] && has linux-headers && only_real'
call modules/09-qemu-acpi-hardening.sh install_build_deps
is "module 09 (QEMU build): acpica, no vim-common, and tinyxxd because xxd is missing" \
    '[[ $rc == 0 ]] && has acpica && ! has iasl && ! has vim-common && ! has xxd && has tinyxxd && only_real'
stub xxd
call modules/09-qemu-acpi-hardening.sh install_build_deps
is "... an xxd that is already there (vim, gvim or tinyxxd) is kept, so no provider is forced on it" \
    '[[ $rc == 0 ]] && has acpica && ! has tinyxxd && ! has xxd && only_real'
unstub xxd
echo acpica >"$S/pacman-drop"
call modules/03-ovmf-build.sh install_build_deps
is "a failed install in module 03 is reported the same way" \
    '[[ $rc != 0 ]] && said "패키지 설치 실패 \(OVMF 빌드 의존성\) — 종료 코드 1: sudo pacman -S" && said "pacman 저장소에 없는 대상: acpica —"'
rm -f "$S/pacman-drop"
is "pacman was never asked for a name outside the snapshot" '[[ ! -s "$S/pacman-unknown" ]]'
finish
fi

if in_section syncdb; then
# ── 스냅샷 대 실제 동기화 DB ─────────────────────────────────
# 공식 저장소만 본다. 다른 저장소(사용자가 더한 저장소)에 같은 이름이 있어도 공식 저장소의 판단은 같다.
db="${STEALTHVM_PACMAN_SYNC_DIR:-/var/lib/pacman/sync}"
if [[ -r "$db/core.db" && -r "$db/extra.db" ]]; then
    rc=0
    "$S/bin/python3" -I - "$db" "$S/arch-packages.txt" >"$S/out" 2>&1 <<'PY' || rc=$?
import re
import sys
import tarfile
from pathlib import Path

db, fixture = Path(sys.argv[1]), Path(sys.argv[2])
repos = [r for r in ("endeavouros", "core", "extra", "multilib") if (db / f"{r}.db").is_file()]
names, provided, groups = {}, {}, set()
try:
    for repo in repos:
        with tarfile.open(db / f"{repo}.db") as tar:
            for member in tar:
                if not (member.isfile() and member.name.endswith("/desc")):
                    continue
                fields, key = {}, None
                for line in tar.extractfile(member).read().decode("utf-8", "replace").splitlines():
                    if line.startswith("%") and line.endswith("%"):
                        key = line.strip("%")
                        fields[key] = []
                    elif line and key:
                        fields[key].append(line)
                name = fields["NAME"][0]
                names.setdefault(name, repo)
                for item in fields.get("PROVIDES", []):
                    provided.setdefault(re.split(r"[<>=]", item, maxsplit=1)[0], []).append(f"{repo}/{name}")
                groups.update(fields.get("GROUPS", []))
except (OSError, tarfile.TarError, KeyError, IndexError) as error:
    print(f"{type(error).__name__}: {error}")
    sys.exit(2)
print(", ".join(f"{r}.db" for r in repos) + f": {len(names)} packages")
bad = 0
for line in fixture.read_text(encoding="utf-8").splitlines():
    words = line.split()
    if not words or words[0].startswith("#"):
        continue
    name, want = words[0], words[1]
    if name in names:
        have = f"package ({names[name]})"
    elif name in provided:
        have = "virtual (" + ", ".join(provided[name]) + ")"
    elif name in groups:
        have = "group"
    else:
        have = "missing"
    if have.split()[0] != want:
        print(f"{name}: the snapshot says {want}, the sync databases say {have}")
        bad += 1
if bad:
    print(f"{bad} name(s) differ: update tests/fixtures/arch-packages.txt and the Arch lists of the modules,"
          " or refresh stale databases with sudo pacman -Syu")
sys.exit(1 if bad else 0)
PY
    if (( rc == 2 )); then
        printf 'skip: cannot read the sync databases in %s: %s\n' "$db" "$(tail -n 1 "$S/out")"
    else
        is "the snapshot agrees with the sync databases ($(head -n 1 "$S/out"))" '[[ $rc == 0 ]]'
    fi
else
    printf 'skip: no pacman sync databases in %s (STEALTHVM_PACMAN_SYNC_DIR=<dir with core.db, extra.db>) -- the snapshot was not compared\n' "$db"
fi
finish
fi
