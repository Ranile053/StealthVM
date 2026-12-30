# shellcheck shell=bash
# 모듈 00-05, install.sh, lib/ 회귀 테스트의 공용 도우미. source 해서 쓴다.
#
# 저장소 사본을 임시 디렉터리에서 실행한다. 사본에 적힌 host 경로는 모두 $H 아래로 바뀐다.
# 모듈이 쓸 수 있는 명령은 $S/bin 의 대역과 $S/tools 의 허용 목록(sandbox-tools.sh)뿐이고
# 원래 PATH 는 보이지 않는다. 등록하지 않은 명령을 부르면 finish 가 실패로 끝낸다. 모듈이
# host 를 바꾸는 명령을 새로 쓰면 그 테스트에 stub 을 추가한다.
#
#   S  임시 디렉터리 (끝나면 삭제)     $S/log  대역이 남긴 호출 기록
#   R  저장소 사본                     $S/out  마지막 run 의 출력
#   H  host 루트 대역                  $S/bin  대역 명령
#                                      $S/cwd  run 이 스크립트를 실행하는 빈 디렉터리
#
# VMTEST_REV=<커밋> 을 주면 그 커밋의 파일로 실행한다. 고치기 전 코드에서 테스트가 정말
# 실패하는지 볼 때 쓴다:  VMTEST_REV=HEAD~1 bash tests/check-identity-store.sh
set -uo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
PASSED=0 FAILED=0
S="$(mktemp -d "${TMPDIR:-/tmp}/vmtest.XXXXXX")" || exit 2
trap 'rm -rf -- "$S"' EXIT
H="$S/host" R="$S/repo"
mkdir -p "$S/bin" "$S/tmp" "$S/cwd" "$R" "$H/etc/default" "$H/proc/sys/kernel/random" "$H/sys" "$H/opt/stealthvm"

setup_error() { printf 'setup error: %s\n' "$*" >&2; exit 2; }
ok() { printf 'ok   - %s\n' "$1"; PASSED=$((PASSED + 1)); }
bad() {
    printf 'FAIL - %s\n' "$1"
    if [[ -s "$S/out" ]]; then tail -n 12 "$S/out" | sed 's/^/       | /'; fi
    FAILED=$((FAILED + 1))
}
# is LABEL CONDITION: CONDITION 은 작은따옴표로 감싼 셸 조건식이다.
is() { if eval "$2"; then ok "$1"; else bad "$1  ($2)"; fi; }
finish() {
    local calls
    if calls="$(strict_violations)"; then bad "the module called something outside the sandbox: $calls"; fi
    printf '%s: %d passed, %d failed\n' "$(basename "$0")" "$PASSED" "$FAILED"
    (( FAILED == 0 )) || exit 1
    exit 0
}

# sections NAME...: 서로 독립인 묶음을 동시에 실행한다. 부모는 묶음마다 이 스크립트를 다시
# 실행해 결과를 모은 뒤 끝나고, 자식은 돌아와 in_section 이 고른 부분만 실행한다. 묶음마다
# 샌드박스가 따로 있다. 하나만 보려면:  VMTEST_SECTION=<이름> bash tests/check-x.sh
sections() {
    local name n total=0 failures=0 incomplete=""
    local -a pids=()
    if [[ -n "${VMTEST_SECTION:-}" ]]; then
        [[ " $* " == *" $VMTEST_SECTION "* ]] || setup_error "no section $VMTEST_SECTION (choose from: $*)"
        return 0
    fi
    for name; do
        VMTEST_SECTION="$name" bash "$0" >"$S/section.$name" 2>&1 </dev/null &
        pids+=("$!")
    done
    n=0
    for name; do
        printf -- '-- %s\n' "$name"
        wait "${pids[n]}"; rc=$?; n=$((n + 1))
        # 마지막 줄의 집계가 없으면 묶음이 도중에 끝난 것이다.
        if [[ "$(tail -n 1 "$S/section.$name")" =~ ^[^\ ]+:\ ([0-9]+)\ passed,\ ([0-9]+)\ failed$ ]] &&
            (( (rc == 0) == (BASH_REMATCH[2] == 0) )); then
            total=$((total + BASH_REMATCH[1])) failures=$((failures + BASH_REMATCH[2]))
            sed '$d' "$S/section.$name"
        else
            cat "$S/section.$name"
            incomplete+=" $name(rc=$rc)"
        fi
    done
    [[ -z "$incomplete" ]] || printf 'FAIL - sections that did not finish:%s\n' "$incomplete"
    printf '%s: %d passed, %d failed\n' "$(basename "$0")" "$total" "$failures"
    [[ -z "$incomplete" ]] || exit 2
    (( failures == 0 )) || exit 1
    exit 0
}
in_section() { [[ "${VMTEST_SECTION:-}" == "$1" ]]; }

# source_of FILE: 시험할 파일의 내용을 CR 없이 출력한다.
source_of() {
    if [[ -n "${VMTEST_REV:-}" ]]; then git -C "$ROOT" show "$VMTEST_REV:$1"; else cat -- "$ROOT/$1"; fi | tr -d '\r'
}

# install_copy FILE...: 파일을 사본에 넣고 host 경로를 $H 아래로 바꾼다.
install_copy() {
    local file
    for file in "$@"; do
        mkdir -p "$(dirname "$R/$file")"
        source_of "$file" | sed -E \
            "s#/(etc|sys|proc|boot|var/lib|lib/modules|opt/stealthvm|usr/share|dev/hugepages)(/|\\b)#$H/\\1\\2#g" \
            >"$R/$file" || setup_error "cannot copy $file"
        [[ -s "$R/$file" ]] || setup_error "missing $file"
        # VMTEST_REV 로 고른 예전 커밋에는 이 검사가 모듈 02 에 있다.
        if grep -q '^check_vfio_devices()' "$R/$file"; then
            fake_pci_names "$R/$file" || setup_error "$file: the PCI lookup has changed, update fake_pci_names"
        fi
    done
    if [[ -f "$R/lib/common.sh" ]] && ! grep -q '^require_root() { :; }$' "$R/lib/common.sh"; then
        echo 'require_root() { :; }' >>"$R/lib/common.sh"
    fi
}

# stub NAME [BODY]: 호출을 $S/log 에 적은 뒤 BODY 를 실행하는 대역 명령을 만든다.
stub() {
    printf '#!%s\nS=%q H=%q\nprintf "%%s\\n" "%s${*:+ $*}" >>"$S/log"\n%s\n' "$REAL_BASH" "$S" "$H" "$1" "${2:-}" \
        >"$S/bin/$1"
    chmod +x "$S/bin/$1"
}
unstub() { local name; for name; do rm -f -- "$S/bin/$name"; done; }

# in_sandbox COMMAND [ARG...]: 대역과 허용 목록만 있는 깨끗한 환경에서 명령을 실행한다.
# run FILE [ARG...]: 사본의 스크립트를 그 환경에서 실행한다. 종료 코드는 $rc 에 남는다.
# 추가 환경 변수는 배열 RUN_ENV 로, 표준 입력은 RUN_STDIN 으로 준다 (기본: 닫힘).
RUN_ENV=() RUN_STDIN=/dev/null rc=0
in_sandbox() (
    cd "$S/cwd" && exec env -i HOME="$S" USER=tester PATH="$S/bin:$S/tools" BASH_ENV="$S/bash_env" \
        TMPDIR="$S/tmp" LC_ALL=C.UTF-8 SYSTEMROOT="${SYSTEMROOT:-}" STEALTHVM_HOST_ROOT="$H" \
        ${GIT_ENV[@]+"${GIT_ENV[@]}"} ${RUN_ENV[@]+"${RUN_ENV[@]}"} "$@"
)
run() {
    rc=0
    : >"$S/log"
    in_sandbox "$REAL_BASH" "$R/$1" "${@:2}" >"$S/out" 2>&1 <"$RUN_STDIN" || rc=$?
}

# fake_remote URL DIR: DIR 을 git 저장소로 만들고, 앞으로 URL 을 클론하면 그 저장소를 받게 한다.
fake_remote() {
    local pair n=0
    for pair in core.autocrlf=false protocol.file.allow=always \
        "url.file://$(cygpath -m "$2" 2>/dev/null || echo "$2").insteadOf=$1"; do
        GIT_ENV+=("GIT_CONFIG_KEY_$n=${pair%=*}" "GIT_CONFIG_VALUE_$n=${pair##*=}")
        n=$((n + 1))
    done
    GIT_ENV+=("GIT_CONFIG_COUNT=$n")
    export "${GIT_ENV[@]}"
    git init -q "$2"
}
GIT_ENV=()
fake_commit() {   # 인자: DIR TAG
    git -C "$1" add -A && git -C "$1" -c user.name=t -c user.email=t@example.invalid commit -qm "$2" &&
        git -C "$1" tag "$2" || setup_error "cannot prepare $1"
}

logged() { grep -qE -- "$1" "$S/log"; }
said() { grep -qE -- "$1" "$S/out"; }

# ── 공통 대역 ───────────────────────────────────────────────
# shellcheck source=sandbox-tools.sh
source "$ROOT/tests/sandbox-tools.sh"
strict_tools "$S" || setup_error "cannot build the command allowlist"
REAL_BASH="$(type -P bash)"
stub sudo 'strict_exec "$@"'
stub flock
stub systemctl
# Windows 의 python3 은 스토어 안내용 대역일 수 있고 줄 끝에 CR 을 붙인다. $S/prelude.py 가
# 있으면 표준 입력으로 받은 프로그램 앞에 붙여 오류를 주입한다.
PYTHON=""
for candidate in python3 python; do
    if "$candidate" -I -c 'import sys; sys.exit(sys.version_info < (3, 8))' >/dev/null 2>&1; then
        PYTHON="$(type -P "$candidate")"
        break
    fi
done
[[ -n "$PYTHON" ]] || { echo "SKIP: python 3.8 or later is required" >&2; exit 77; }
cat >"$S/bin/python3" <<STUB
#!$REAL_BASH
set -o pipefail
if [[ -s "$S/prelude.py" && " \$1 \$2 " == *" - "* ]]; then
    cat "$S/prelude.py" - | "$PYTHON" "\$@"
else
    "$PYTHON" "\$@"
fi | tr -d '\r'
STUB
chmod +x "$S/bin/python3"
printf 'ID=debian\nPRETTY_NAME="Test Linux"\n' >"$H/etc/os-release"
printf 'vendor_id\t: GenuineIntel\nmodel name\t: Test CPU\nflags\t\t: pdpe1gb\n' >"$H/proc/cpuinfo"
echo 'BOOT_IMAGE=/vmlinuz quiet' >"$H/proc/cmdline"
echo 11111111-1111-4111-8111-111111111111 >"$H/proc/sys/kernel/random/boot_id"
