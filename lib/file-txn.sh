# shellcheck shell=bash
# 여러 host 파일을 한 묶음으로 바꾼다. 확정하기 전에 실패하면 모두 원래대로 되돌린다.
#
#   . "$STEALTHVM_ROOT/lib/file-txn.sh"    lib/common.sh 다음에 읽는다
#   txn_begin NAME                        백업 폴더를 만들고 EXIT 트랩을 건다
#   txn_track FILE...                     바꾸기 전에 부른다. 원본을 백업하고 대조한다
#   ...                                   파일을 쓰고 결과를 검증한다
#   txn_commit                            확정하고 백업을 지운다
#
# txn_commit 전에 스크립트가 끝나면 (die, set -e, 신호) 자동으로 복원하고 실패로 끝난다.
# 복원을 확인하지 못하면 백업을 지우지 않고 위치를 알린다. 백업은 재부팅 뒤에도 남도록
# STEALTHVM_RUN_DIR 에 두며, 그 안의 paths 파일에 원래 경로가 적혀 있다. 복원한 파일의 수정
# 시각은 새것이 된다. 그래야 그 파일을 시각으로 비교하는 make 나 캐시가 다시 읽는다.

TXN_DIR="" TXN_PATHS=() TXN_KINDS=()

txn_begin() {
    local base="${STEALTHVM_RUN_DIR:-/var/lib/stealthvm/run}" left
    [[ -z "$TXN_DIR" ]] || die "앞선 파일 교체가 끝나지 않음: $TXN_DIR"
    mkdir -p -- "$base" || die "백업 위치 생성 실패: $base"
    for left in "$base/$1".txn.*; do
        [[ ! -d "$left" ]] || log_warn "이전 실행이 남긴 백업입니다. 확인한 뒤 지우세요: $left"
    done
    TXN_DIR="$(mktemp -d "$base/$1.txn.XXXXXX")" || die "백업 폴더 생성 실패: $base"
    TXN_PATHS=() TXN_KINDS=()
    trap _txn_on_exit EXIT
}

txn_track() {
    local path n kind
    for path in "$@"; do
        n="${#TXN_PATHS[@]}" kind=absent
        if [[ -L "$path" || ( -e "$path" && ! -f "$path" ) ]]; then
            die "일반 파일이 아니어서 바꾸지 않음: $path"
        fi
        if [[ -e "$path" ]]; then
            kind=file
            { cp -a -- "$path" "$TXN_DIR/$n" && _txn_same "$path" "$TXN_DIR/$n"; } \
                || die "백업을 만들지 못해 바꾸지 않음: $path"
        fi
        printf '%s\t%s\t%s\n' "$n" "$kind" "$path" >>"$TXN_DIR/paths" || die "백업 목록 기록 실패: $path"
        TXN_PATHS+=("$path") TXN_KINDS+=("$kind")
    done
}

txn_commit() {
    rm -rf -- "$TXN_DIR" || log_warn "백업 폴더를 지우지 못함: $TXN_DIR"
    TXN_DIR=""
}

# 원본을 복원하고 대조한다. 하나라도 확인하지 못하면 백업을 남기고 1 을 반환한다.
txn_rollback() {
    local i path saved tmp failed=0
    for (( i = ${#TXN_PATHS[@]} - 1; i >= 0; i-- )); do
        path="${TXN_PATHS[i]}" saved="$TXN_DIR/$i"
        if [[ "${TXN_KINDS[i]}" == absent ]]; then
            if rm -f -- "$path" && [[ ! -e "$path" && ! -L "$path" ]]; then continue; fi
            log_err "새로 만든 파일을 지우지 못함: $path"
        else
            # 디스크가 가득 찬 경우에도 바뀌지 않은 파일은 건드리지 않는다.
            if [[ ! -L "$path" ]] && _txn_same "$saved" "$path"; then continue; fi
            if tmp="$(mktemp "$(dirname -- "$path")/.restore.XXXXXX")"; then
                if cp -a -- "$saved" "$tmp" && touch -- "$tmp" && mv -fT -- "$tmp" "$path" && _txn_same "$saved" "$path"; then continue; fi
                rm -f -- "$tmp"
            fi
            log_err "복원 실패: $path (원본: $saved)"
        fi
        failed=1
    done
    if (( failed )); then
        log_err "복원을 확인하지 못해 백업을 보존합니다: $TXN_DIR"
        TXN_DIR=""
        return 1
    fi
    txn_commit
}

_txn_same() {
    cmp -s -- "$1" "$2" && [[ "$(stat -c '%a %u %g' -- "$1")" == "$(stat -c '%a %u %g' -- "$2")" ]]
}

_txn_on_exit() {
    local rc=$?
    if [[ -n "$TXN_DIR" ]]; then
        (( rc != 0 )) || rc=1   # 확정하지 않고 끝난 것은 성공이 아니다
        log_err "완료 전에 중단되어 이전 파일로 되돌립니다"
        if txn_rollback; then log_warn "이전 파일로 복원했습니다"; fi
    fi
    exit "$rc"
}
