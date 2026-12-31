# shellcheck shell=bash
# KVM 패치를 커널 소스에 적용하고, 빌드한 모듈을 설치한다. lib/file-txn.sh 다음에 읽는다.
#
#   stealthvm_kvm_select_tree
#   stealthvm_kvm_patch_install NAME TREE PATCH...
#
# stealthvm_kvm_select_tree 는 쓸 트리를 KVM_SRC_DIR 에 정한다. host 를 바꾸기 전에 부른다.
# 모듈 08 이 패치한 트리가 있으면 그것만 쓰고, 08 의 check 가 확인하지 못하면 중단한다. 08 의
# 패치는 서로 겹쳐 있어 하나만 따로 맞춰 볼 수 없고, 다른 트리에서 빌드하면 08 이 설치한 모듈을
# 패치가 빠진 것으로 덮어쓴다.
#
# stealthvm_kvm_patch_install 은 끝까지 성공하거나 이전 상태로 되돌린다. 패치가 바꿀 소스와 이미
# 설치된 모듈을 먼저 백업하므로, 패치가 중간까지만 적용되었거나 빌드가 실패해도 원본으로 돌아간다.
# 복원을 확인하지 못하면 백업을 남기고 위치를 알린다. 빌드가 만든 중간 파일은 지우지 않는다. 모두
# 이미 적용된 트리는 건너뛴다.

# patches/kvm 전체가 적용·빌드·설치된 것을 모듈 08 이 확인한 트리
KVM_READY_TREE=""

stealthvm_kvm_select_tree() {
    local tree="${KVM_SRC_DIR:-}" release
    : "${tree:=/usr/src/linux-stealthvm}"
    if [[ -e /opt/stealthvm/build/kvm-patch-manifest.txt || -e "$tree/arch/x86/kvm/stealthvm-kvm.sha256" ]]; then
        KVM_READY_TREE="$(bash "$STEALTHVM_ROOT/modules/08-kvm-patch.sh" check "${KVM_SRC_DIR:-}")" \
            || die "모듈 08 이 패치한 KVM 을 확인하지 못함. 위 오류에 방법이 없으면 STEALTHVM_KVM_BUILD=1 로 모듈 08 을 다시 실행한 뒤 재시도하세요"
        KVM_SRC_DIR="$KVM_READY_TREE"
        return 0
    fi

    # 배포판의 헤더 패키지에도 arch/x86/kvm 폴더는 있다.
    [[ -f "$tree/arch/x86/kvm/x86.c" ]] \
        || die "KVM 소스가 있는 커널 트리가 아님: $tree. STEALTHVM_KVM_BUILD=1 로 모듈 08 을 먼저 실행하세요"
    release="$(cat "$tree/include/config/kernel.release" 2>/dev/null)" || release=""
    [[ "$release" == "$(uname -r)" ]] \
        || die "실행 커널 $(uname -r) 용으로 준비된 트리가 아님: $tree (${release:-준비되지 않음})"
    KVM_SRC_DIR="$tree"
}

stealthvm_kvm_patch_install() {
    local name="$1" tree="$2" release patch out line ko applied=0 files=() kos=()
    shift 2
    if [[ -n "$KVM_READY_TREE" && "$tree" == "$KVM_READY_TREE" ]]; then
        log_info "모듈 08 이 이미 적용해 빌드·설치함: ${*##*/} ($tree)"
        return 0
    fi
    release="$(uname -r)" || die "커널 버전을 확인하지 못함"
    txn_begin "$name-kvm"

    for patch in "$@"; do
        # 역적용이 되면 이미 적용된 것이다. 앞뒤 문맥이 짧은 패치는 두 번 적용될 수 있어 먼저 확인한다.
        if _stealthvm_kvm_patch "$tree" "$patch" -R --dry-run >/dev/null; then
            log_info "이미 적용됨: ${patch##*/}"
            continue
        fi
        out="$(_stealthvm_kvm_patch "$tree" "$patch" --dry-run)" \
            || die "이 커널 소스에 맞지 않는 패치: ${patch##*/}"
        files=()
        while IFS= read -r line; do
            [[ "$line" =~ ^(checking|patching)\ file\  ]] || continue
            [[ "$line" =~ ^[a-z]+\ file\ ([^\ \']+)(\ \(renamed\ from\ ([^\ \']+)\))?$ ]] \
                || die "패치가 바꿀 파일을 알 수 없음: ${patch##*/}: $line"
            files+=("$tree/${BASH_REMATCH[1]}")
            [[ -z "${BASH_REMATCH[3]:-}" ]] || files+=("$tree/${BASH_REMATCH[3]}")
        done <<<"$out"
        (( ${#files[@]} > 0 )) || die "패치가 바꿀 파일을 알 수 없음: ${patch##*/}"
        txn_track "${files[@]}"
        _stealthvm_kvm_patch "$tree" "$patch" || die "패치 적용 실패: ${patch##*/}"
        applied=$((applied + 1))
        log_info "패치 적용: ${patch##*/}"
    done
    if (( applied == 0 )); then
        txn_commit
        return 0
    fi

    make -C "$tree" M=arch/x86/kvm modules -j"$(nproc)" || die "KVM 모듈 빌드 실패"
    for ko in kvm.ko kvm-intel.ko kvm-amd.ko; do
        [[ ! -r "$tree/arch/x86/kvm/$ko" ]] || kos+=("$ko")
    done
    [[ "${kos[0]:-}" == kvm.ko ]] || die "빌드 결과에 kvm.ko 가 없음"
    txn_track "${kos[@]/#//lib/modules/$release/updates/}"
    if ! _stealthvm_kvm_publish "$tree/arch/x86/kvm" "$release" "${kos[@]}"; then
        # 모듈 목록은 되돌린 파일로 다시 만들어야 한다.
        if txn_rollback; then
            log_warn "커널 소스와 설치된 모듈을 이전 상태로 복원했습니다"
            depmod -a "$release" || log_err "모듈 목록 갱신 실패. 직접 실행하세요: depmod -a $release"
        fi
        die "KVM 모듈 설치 실패"
    fi
    txn_commit
    log_warn "패치한 KVM 모듈은 재부팅한 뒤에 적재됩니다"
}

_stealthvm_kvm_patch() {   # TREE PATCH [OPTION...]
    (cd "$1" && LC_ALL=C patch -p1 --force --no-backup-if-mismatch -r - "${@:3}") <"$2" 2>&1
}

_stealthvm_kvm_publish() {   # 빌드 폴더, 커널 버전, 파일...
    local ko
    for ko in "${@:3}"; do install -D -m 0644 "$1/$ko" "/lib/modules/$2/updates/$ko" || return 1; done
    depmod -a "$2"
}
