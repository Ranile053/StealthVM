#!/usr/bin/env bash
# lib/file-txn.sh: 여러 파일 교체의 확정, 복원, 복원 실패를 임시 폴더에서 시험한다.
# 종료 코드: 0 통과, 1 실패, 2 준비 오류
. "$(dirname -- "${BASH_SOURCE[0]}")/sandbox.sh"

install_copy lib/common.sh lib/file-txn.sh
W="$S/work" RUNDIR="$S/run"
cat >"$R/case.sh" <<EOT
set -Eeuo pipefail
. "$R/lib/common.sh"
. "$R/lib/file-txn.sh"
STEALTHVM_RUN_DIR="$RUNDIR"
cd "$W"
txn_begin test
EOT

# try BODY: 파일 a (내용 old-a, 모드 640), b (old-b) 가 있고 c 는 없는 상태에서 BODY 를 실행한다.
try() {
    rm -rf -- "${W:?}" "${RUNDIR:?}"; mkdir -p "$W"
    printf 'old-a\n' >"$W/a"; chmod 640 "$W/a"
    printf 'old-b\n' >"$W/b"
    { cat "$R/case.sh"; printf '%s\n' "$1"; } >"$R/run.sh"
    run run.sh
}
original() { [[ "$(cat "$W/a")" == old-a && "$(cat "$W/b")" == old-b && ! -e "$W/c" && "$(stat -c %a "$W/a")" == "$MODE_A" ]]; }
no_backup() { [[ -z "$(ls -A "$RUNDIR")" ]]; }
no_temp() { [[ -z "$(find "$W" -name '.restore.*')" ]]; }
WRITE='txn_track a b c; echo new-a >a; chmod 600 a; echo new-b >b; echo new-c >c;'
try 'txn_commit'; MODE_A="$(stat -c %a "$W/a")"   # Git Bash 는 모드 일부만 저장한다

try "$WRITE txn_commit"
is "확정하면 새 파일이 남고 백업은 지워진다" '(( rc == 0 )) && [[ "$(cat "$W/a" "$W/b" "$W/c" | tr "\n" " ")" == "new-a new-b new-c " ]] && no_backup'
for how in 'die stop' 'false' 'exit 7' 'kill -TERM $$; sleep 5' 'txn_rollback && exit 1'; do
    try "$WRITE $how"
    is "복원: $how" '(( rc != 0 )) && original && no_backup && no_temp'
done
try "$WRITE exit 7"; is "원래 종료 코드를 유지한다" '(( rc == 7 ))'
try "$WRITE exit 0"; is "확정하지 않고 끝나면 0 으로 끝나지 않는다" '(( rc == 1 )) && original'
try 'txn_track a; echo new-a >a; txn_track b; echo new-b >b; rm a; false'
is "지운 파일도 복원한다" '(( rc != 0 )) && [[ "$(cat "$W/a")" == old-a && "$(cat "$W/b")" == old-b ]]'

for odd in 'mkdir d' 'MSYS=winsymlinks:sys ln -s b d; [[ -L d ]] || exit 9'; do   # Git Bash 의 ln -s 는 기본 설정에서 사본을 만든다
    try "$odd; txn_track a d; echo changed >a"
    is "일반 파일이 아니면 바꾸기 전에 거부한다 (${odd%% d*})" '(( rc == 1 )) && original && said "일반 파일이 아니어서"'
done
try 'cp() { return 1; }; txn_track a; echo changed >a'
is "백업하지 못하면 바꾸기 전에 거부한다" '(( rc == 1 )) && original && said "백업을 만들지 못해"'
try 'cp() { command cp "$@"; echo damaged >>"${@: -1}"; }; txn_track a; echo changed >a'
is "백업이 원본과 다르면 거부한다" '(( rc == 1 )) && original && said "백업을 만들지 못해"'

# 복원 실패: 백업이 남아야 하고 그 위치를 알려야 한다.
kept() { local d; d="$(find "$RUNDIR" -mindepth 1 -maxdepth 1 -type d)"; [[ -n "$d" && "$(cat "$d/0")" == old-a ]] && grep -qF "$d" "$S/out" && grep -q "$(printf '^0\tfile\ta$')" "$d/paths"; }
try "$WRITE mv() { return 1; }; false"
is "복원에 실패하면 백업과 위치를 남긴다" '(( rc != 0 )) && kept && said "복원 실패: a" && [[ ! -e "$W/c" ]]'
try "$WRITE mv() { command mv \"\$@\"; echo damaged >>\"\${@: -1}\"; }; false"
is "복원 결과가 원본과 다르면 실패로 본다" '(( rc != 0 )) && kept'
try "$WRITE rm -f \"\$TXN_DIR/0\"; false"
is "백업이 사라졌으면 파일을 지우지 않는다" '(( rc != 0 )) && [[ "$(cat "$W/a")" == new-a ]] && said "복원 실패: a"'
try "$WRITE mktemp() { return 1; }; echo old-b >b; false"
is "바뀌지 않은 파일은 다시 쓰지 않는다" '(( rc != 0 )) && ! said "복원 실패: b" && said "복원 실패: a"'
try 'mkdir -p "$STEALTHVM_RUN_DIR/test.txn.old"; txn_commit; txn_begin test; txn_commit'
is "이전 실행이 남긴 백업을 알린다" '(( rc == 0 )) && said "이전 실행이 남긴 백업.*test.txn.old"'
finish
