# shellcheck shell=bash
# 모듈 00-05, install.sh, lib/ 회귀 테스트의 공용 도우미. source 해서 쓴다.
#
# 저장소 사본을 임시 디렉터리에서 실행한다. 사본에 적힌 host 경로는 모두 $H 아래로
# 바뀌고 sudo, systemctl 같은 명령은 대역이므로 host 의 파일이나 서비스는 바뀌지 않는다.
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
mkdir -p "$S/bin" "$S/tmp" "$S/cwd" "$R" "$H/etc/default" "$H/proc" "$H/sys" "$H/opt/stealthvm"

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
    printf '%s: %d passed, %d failed\n' "$(basename "$0")" "$PASSED" "$FAILED"
    (( FAILED == 0 )) || exit 1
    exit 0
}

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
    done
    if [[ -f "$R/lib/common.sh" ]] && ! grep -q '^require_root() { :; }$' "$R/lib/common.sh"; then
        echo 'require_root() { :; }' >>"$R/lib/common.sh"
    fi
}

# stub NAME [BODY]: 호출을 $S/log 에 적은 뒤 BODY 를 실행하는 대역 명령을 만든다.
stub() {
    printf '#!/usr/bin/env bash\nS=%q H=%q\nprintf "%%s\\n" "%s${*:+ $*}" >>"$S/log"\n%s\n' "$S" "$H" "$1" "${2:-}" \
        >"$S/bin/$1"
    chmod +x "$S/bin/$1"
}

# run FILE [ARG...]: 사본의 스크립트를 깨끗한 환경에서 실행한다. 종료 코드는 $rc 에 남는다.
# 추가 환경 변수는 배열 RUN_ENV 로, 표준 입력은 RUN_STDIN 으로 준다 (기본: 닫힘).
RUN_ENV=() RUN_STDIN=/dev/null rc=0
run() {
    rc=0
    : >"$S/log"
    (cd "$S/cwd" && exec env -i HOME="$S" USER=tester PATH="$S/bin:$PATH" TMPDIR="$S/tmp" LC_ALL=C.UTF-8 \
        SYSTEMROOT="${SYSTEMROOT:-}" ${GIT_ENV[@]+"${GIT_ENV[@]}"} ${RUN_ENV[@]+"${RUN_ENV[@]}"} \
        bash "$R/$1" "${@:2}") >"$S/out" 2>&1 <"$RUN_STDIN" || rc=$?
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
stub sudo 'exec "$@"'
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
[[ -n "$PYTHON" ]] || setup_error "python 3.8+ is required"
cat >"$S/bin/python3" <<STUB
#!/usr/bin/env bash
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
