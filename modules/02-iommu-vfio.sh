#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════
#  모듈 02: IOMMU + VFIO 설정
#
#    02-iommu-vfio.sh          GRUB·initramfs 설정 (재부팅 필요)
#    02-iommu-vfio.sh check    passthrough 장치만 확인한다. 아무것도 바꾸지 않는다.
#
#  종료 코드 3: IOMMU 가 아직 꺼져 있어 그룹을 확인하지 못했다 (M-16). 커널
#  매개변수만 넣었으므로 재부팅한 뒤 다시 실행해야 끝난다.
#
#  이 모듈은 부팅할 때 장치를 vfio-pci 에 묶지 않는다 (M-19). 지정한 장치는 libvirt 가
#  VM 을 시작할 때 host 드라이버에서 떼어 낸다 (도메인 XML 의 managed='yes'). 그래서
#  host 가 쓰는 장치인지 여기서 확인한다 (M-20).
# ═══════════════════════════════════════════════════════════════
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$SCRIPT_DIR/lib/common.sh"
load_config "$SCRIPT_DIR/stealthvm.conf"
source "$SCRIPT_DIR/lib/resource-checks.sh"
source "$SCRIPT_DIR/lib/file-txn.sh"

# ── initramfs 생성기 설정 ───────────────────────────────────
# /etc/modules-load.d 는 root 전환 이후에 읽히므로 initramfs 내용에는 영향이
# 없다. host 드라이버보다 vfio-pci 를 먼저 적재하려면 initramfs 생성기
# 자체의 설정에 모듈을 등록해야 한다.

# initramfs-tools: 목록의 모듈은 initramfs 에 포함되고 그 안에서 로드된다.
# 시스템 공용 파일이므로 빠진 항목만 덧붙인다.
register_vfio_initramfs_tools() {
    local file="/etc/initramfs-tools/modules" mod
    local -a missing=()
    for mod in vfio vfio_iommu_type1 vfio_pci; do
        # 주석 줄은 제외하고, '-' 표기(vfio-pci)나 옵션이 붙은 줄은 같은 모듈로 본다.
        grep -qsE "^[[:space:]]*${mod//_/[-_]}([[:space:]]|\$)" "$file" || missing+=("$mod")
    done
    (( ${#missing[@]} > 0 )) || return 0
    # 파일이 개행 없이 끝나면 마지막 항목에 이어 붙으므로 개행부터 넣는다.
    if [[ -s "$file" && -n "$(tail -c1 "$file")" ]]; then
        missing=("" "${missing[@]}")
    fi
    printf '%s\n' "${missing[@]}" | sudo tee -a "$file" >/dev/null
}

# ── 믿을 수 있는 경로 ───────────────────────────────────────
# initramfs 생성기는 설정 파일을 root 권한의 셸 스크립트로 읽어 실행한다. 그래서 이 모듈이 읽거나
# 쓰는 생성기 설정은 경로의 모든 단계가 root 소유이고 그룹·다른 사용자가 쓸 수 없어야 한다.
# 심볼릭 링크는 그런 디렉터리 안에 있으면 따라가되(8단계까지) host 루트 밖이나 위를 가리키면
# 거부한다. 패키지나 systemd-tmpfiles 가 /usr 아래의 파일로 이어 둔 링크는 이 조건을 만족한다.
# 소유자는 root 또는 이 스크립트를 실행한 사용자다. 모듈은 root 로만 실행되므로 실제 host 에서는
# root 뿐이다. STEALTHVM_HOST_ROOT 는 시험용이다 (lib/resource-checks.sh 와 같다).
#
#   initramfs_trusted file|dir PATH
#     0  믿을 수 있다. 링크를 따라간 실제 경로를 출력한다
#     1  믿을 수 없다. 이유를 출력한다
#     2  없다. 링크가 아닌 경로가 그 단계에서 끊긴다 (대상이 없는 링크는 1)
initramfs_trusted() {
    local want="$1" path="$2" root="${STEALTHVM_HOST_ROOT:-/}" cur next part info uid mode kind target hops=0
    local -a todo=() parts=() stops=()
    while [[ "$root" == */ ]]; do root="${root%/}"; done
    if [[ "$path" == *$'\n'* ]]; then echo "경로에 줄바꿈이 있음"; return 1; fi
    if [[ "$path" != "$root"/* ]]; then echo "host 루트(${root:-/}) 밖의 경로: $path"; return 1; fi
    _initramfs_parts todo "${path#"$root"}"
    cur="$root"
    while (( ${#todo[@]} )); do
        # stops 는 링크를 만났을 때 남아 있던 단계 수다. 거기까지 줄면 그 링크의 대상을 다 따라간 것이다.
        while (( ${#stops[@]} )) && (( ${#todo[@]} <= stops[-1] )); do unset 'stops[-1]'; done
        part="${todo[0]}"
        todo=("${todo[@]:1}")
        if [[ "$part" == .. ]]; then
            if [[ "$cur" == "$root" ]]; then echo "host 루트 위를 가리킴: $path"; return 1; fi
            cur="${cur%/*}"
            continue
        fi
        next="$cur/$part"
        # stat 은 링크를 따라가지 않는다. cur 에는 링크가 없으므로 next 의 상위도 이미 확인한 경로다.
        if ! info="$(LC_ALL=C stat -c '%u %a %F' -- "$next" 2>&1)"; then
            if [[ "$info" != *": No such file or directory" ]]; then echo "확인할 수 없음 (${info##*: }): $next"; return 1; fi
            if (( ${#stops[@]} )); then echo "깨진 링크 (대상 없음: $next)"; return 1; fi
            echo "없음: $next"
            return 2
        fi
        read -r uid mode kind <<<"$info"
        if [[ ! "$uid" =~ ^[0-9]+$ || ! "$mode" =~ ^[0-7]+$ ]]; then echo "stat 결과를 알 수 없음 ($info): $next"; return 1; fi
        if [[ "$kind" == "symbolic link" ]]; then
            hops=$((hops + 1))
            if (( hops > 8 )); then echo "심볼릭 링크가 8단계를 넘음: $path"; return 1; fi
            if ! target="$(readlink -- "$next")" || [[ -z "$target" || "$target" == *$'\n'* ]]; then
                echo "링크를 읽을 수 없음: $next"
                return 1
            fi
            if [[ "$target" == /* ]]; then
                if [[ "$target" != "$root"/* ]]; then echo "host 루트 밖을 가리키는 링크: $next -> $target"; return 1; fi
                cur="$root"
                target="${target#"$root"}"
            fi
            stops+=("${#todo[@]}")
            _initramfs_parts parts "$target"
            todo=(${parts[@]+"${parts[@]}"} ${todo[@]+"${todo[@]}"})
            continue
        fi
        if (( uid != 0 && uid != EUID )); then echo "root 가 아닌 사용자(uid $uid) 소유: $next"; return 1; fi
        if (( 8#$mode & 8#022 )); then echo "그룹이나 다른 사용자가 쓸 수 있음 (권한 $mode): $next"; return 1; fi
        if (( ${#todo[@]} )) || [[ "$want" == dir ]]; then
            if [[ "$kind" != directory ]]; then echo "디렉터리가 아님 ($kind): $next"; return 1; fi
        elif [[ "$kind" == directory ]]; then
            echo "디렉터리임: $next"
            return 1
        elif [[ "$kind" != "regular file" && "$kind" != "regular empty file" ]]; then
            echo "일반 파일이 아님 ($kind): $next"
            return 1
        fi
        cur="$next"
    done
    printf '%s\n' "${cur:-/}"
}

# _initramfs_parts NAME PATH: PATH 를 / 로 나눠 배열 NAME 에 넣는다. 빈 단계와 . 은 뺀다.
_initramfs_parts() {
    local -n _parts_out="$1"
    local _part
    local -a _raw=()
    IFS=/ read -r -a _raw <<<"$2"
    _parts_out=()
    for _part in ${_raw[@]+"${_raw[@]}"}; do
        if [[ -n "$_part" && "$_part" != . ]]; then _parts_out+=("$_part"); fi
    done
}

# ── 이 모듈 전용 설정 파일 ───────────────────────────────────
# owned_conf_check FILE: write_owned_conf 가 FILE 을 쓸 수 있는지 확인만 한다. 디렉터리는 링크가
# 아닌 믿을 수 있는 디렉터리여야 하고(없으면 그 상위가), FILE 은 없거나 링크가 아닌 일반 파일이어야 한다.
owned_conf_check() {
    local target="$1" dir="${1%/*}" why rc=0
    why="$(initramfs_trusted dir "$dir")" || rc=$?
    case "$rc" in
        0) [[ "$why" == "$dir" ]] || die "설정 디렉터리가 심볼릭 링크라 쓰지 않음: $dir -> $why" ;;
        2)
            rc=0
            why="$(initramfs_trusted dir "${dir%/*}")" || rc=$?
            if (( rc != 0 )) || [[ "$why" != "${dir%/*}" ]]; then
                die "설정 디렉터리를 만들 위치를 믿을 수 없음: ${dir%/*} — $why"
            fi
            return 0
            ;;
        *) die "설정 디렉터리를 믿을 수 없어 쓰지 않음: $dir — $why" ;;
    esac
    rc=0
    why="$(initramfs_trusted file "$target")" || rc=$?
    case "$rc" in
        0) [[ "$why" == "$target" ]] \
               || die "이 모듈의 설정 파일 자리에 심볼릭 링크가 있어 따라가지 않음: $target -> $why — 확인한 뒤 지우고 다시 실행하세요" ;;
        2) ;;
        *) die "이 모듈의 설정 파일을 바꿀 수 없음: $target — $why" ;;
    esac
}

# write_owned_conf FILE TEXT: 이 모듈만 쓰는 설정 파일을 TEXT 로 바꾼다. 같은 디렉터리의 임시 파일에
# 쓰고(이름이 .conf 로 끝나지 않아 생성기가 읽지 않는다) 권한과 문법을 확인한 뒤 rename 으로 한 번에
# 바꾼다. 링크는 따라가지 않는다. 디렉터리가 없으면 만든다. 내용이 같으면 쓰지 않는다.
write_owned_conf() {
    local target="$1" text="$2" dir="${1%/*}" tmp
    owned_conf_check "$target"
    if [[ ! -d "$dir" ]]; then
        mkdir -m 0755 -- "$dir" || die "설정 디렉터리 생성 실패: $dir"
        owned_conf_check "$target"
    fi
    if [[ -f "$target" ]] && printf '%s\n' "$text" | cmp -s -- - "$target"; then
        log_info "변경 없음: $target"
        return 0
    fi
    tmp="$(mktemp "$target.candidate.XXXXXX")" || die "임시 파일 생성 실패: $target"
    if ! printf '%s\n' "$text" >"$tmp" || ! chmod 0644 -- "$tmp" || ! bash -n -- "$tmp" ||
        ! mv -fT -- "$tmp" "$target"; then
        rm -f -- "$tmp"
        die "설정 파일을 쓰지 못함: $target"
    fi
    printf '%s\n' "$text" | cmp -s -- - "$target" || die "쓴 설정 파일의 내용이 다름: $target"
    log_ok "설정 파일 기록: $target"
}

# dracut: add_drivers 는 포함만 하지만 force_drivers 는 udev 시작 전에 로드까지
# 한다. 전용 파일을 통째로 다시 쓰므로 재실행해도 항목이 쌓이지 않는다.
VFIO_DRACUT_DROPIN=/etc/dracut.conf.d/vfio-stealthvm.conf
VFIO_DRACUT_TEXT='# StealthVM — VFIO 모듈을 initramfs 에 포함하고 udev 보다 먼저 로드
# (dracut 규칙상 값의 앞뒤 공백이 필요하다)
force_drivers+=" vfio vfio_iommu_type1 vfio_pci "'
# register_vfio_dracut [track]: track 이면 바꾸기 전에 lib/file-txn.sh 에 맡긴다 (Arch 계열).
register_vfio_dracut() {
    owned_conf_check "$VFIO_DRACUT_DROPIN"
    if [[ "${1:-}" == track ]]; then txn_track "$VFIO_DRACUT_DROPIN"; fi
    write_owned_conf "$VFIO_DRACUT_DROPIN" "$VFIO_DRACUT_TEXT"
}

# ── mkinitcpio ─────────────────────────────────────────────
# mkinitcpio 패키지는 /etc/mkinitcpio.conf 를 일반 파일(pacman 의 backup 파일)로 설치하고, 빌드할 때
# /etc/mkinitcpio.conf.d/*.conf 를 이름순(sort -V)으로 그 뒤에 이어 붙여 한 번에 읽는다. 그래서
# 배포판이 관리하는 기본 설정은 고치지 않고 이 모듈 전용 drop-in 을 쓴다. 다만 -c 로 설정 파일을
# 주면 drop-in 을 읽지 않는다. preset 의 ALL_config(또는 <이름>_config)가 그렇게 한다. 그 값이
# 기본 설정이면 예전처럼 기본 설정 끝에 줄을 덧붙이고 백업을 남긴다. 다른 파일이면 중단한다.
VFIO_MKINITCPIO_CONF=/etc/mkinitcpio.conf
VFIO_MKINITCPIO_DIR=/etc/mkinitcpio.conf.d
VFIO_MKINITCPIO_DROPIN=/etc/mkinitcpio.conf.d/vfio-stealthvm.conf
VFIO_MKINITCPIO_PRESETS=/etc/mkinitcpio.d
# 앞 파일이 문자열로 쓴 MODULES 도 mkinitcpio(arrayize_config)처럼 배열로 바꾼 뒤 맨 앞에 넣는다.
VFIO_MKINITCPIO_CODE='[[ ${MODULES@a} == *a* ]] || IFS=" " read -r -a MODULES <<<"${MODULES-}"
MODULES=(vfio_pci vfio vfio_iommu_type1 "${MODULES[@]}")'
# 빈 줄로 시작한다. 앞 파일이 개행 없이 끝나도 그 마지막 줄에 이어 붙지 않는다.
VFIO_MKINITCPIO_DROPIN_TEXT="
# StealthVM (modules/02-iommu-vfio.sh) — VFIO 모듈을 다른 드라이버보다 먼저 적재한다.
# 모듈 02 가 관리하는 파일이다. 지운 뒤 mkinitcpio -P 를 실행하면 등록이 풀린다.
$VFIO_MKINITCPIO_CODE"
VFIO_MKINITCPIO_MAIN_TEXT="
# StealthVM — VFIO 모듈을 다른 드라이버보다 먼저 적재
$VFIO_MKINITCPIO_CODE"
VFIO_MKINITCPIO_MODE="" VFIO_MKINITCPIO_EDIT=0 VFIO_MKINITCPIO_TEXT=""
VFIO_MKINITCPIO_READ=() VFIO_MKINITCPIO_MAIN_READ=() VFIO_MKINITCPIO_IMAGES=()

# mkinitcpio_modules FILE...: mkinitcpio 42 처럼 파일을 이어 붙여 한 번에 읽은 최종 MODULES 를 한 줄에
# 하나씩 출력한다 (M-18: 문자열을 찾지 않으므로 주석과 여러 줄 배열이 반영된다). '-' 는 아직 쓰지 않은
# VFIO_MKINITCPIO_TEXT 다. 읽지 못하거나 마지막 명령이 실패하면(mkinitcpio 도 멈춘다) 실패한다.
mkinitcpio_modules() {
    env -i PATH="$PATH" VFIO_TEXT="$VFIO_MKINITCPIO_TEXT" bash -c '
        config="$(cat -- "$@" <<<"$VFIO_TEXT" && printf x)" || exit 1
        unset VFIO_TEXT
        . <(printf "%s" "${config%x}") || exit 1
        [[ ${MODULES@a} == *a* ]] || IFS=" " read -r -a MODULES <<<"${MODULES-}"
        printf "%s\n" "${MODULES[@]}"' bash "$@"
}

# mkinitcpio_has_vfio FILE...: 0 모두 있음, 1 빠진 모듈이 있음, 2 설정을 읽지 못함
mkinitcpio_has_vfio() {
    local modules mod
    modules="$(mkinitcpio_modules "$@")" || return 2
    for mod in vfio_pci vfio vfio_iommu_type1; do
        grep -qxE "${mod//_/[-_]}[?]?" <<<"$modules" || return 1
    done
}

# mkinitcpio -P 가 만들 이미지마다 "preset<TAB>이름<TAB>-c 로 넘길 설정" 을 VFIO_MKINITCPIO_IMAGES 에
# 넣는다. 설정이 비어 있으면 기본 설정과 drop-in 을 읽는다. 커널 버전이나 이미지가 없는 항목은
# mkinitcpio 도 건너뛴다 (mkinitcpio 42 의 process_preset 과 같은 규칙).
mkinitcpio_preset_images() {
    local preset why rc out name config
    local -a presets=("$VFIO_MKINITCPIO_PRESETS"/*.preset)
    VFIO_MKINITCPIO_IMAGES=()
    [[ -e "${presets[0]}" || -L "${presets[0]}" ]] \
        || die "mkinitcpio preset 이 없음: $VFIO_MKINITCPIO_PRESETS/*.preset — mkinitcpio -P 가 만들 initramfs 가 없습니다. 호스트를 변경하지 않고 중단합니다."
    for preset in "${presets[@]}"; do
        rc=0
        why="$(initramfs_trusted file "$preset")" || rc=$?
        (( rc == 0 )) || die "mkinitcpio preset 을 믿을 수 없어 읽지 않음: $preset — $why"
        out="$(env -i PATH="$PATH" bash -c '
            . "$1" || exit 1
            for p in "${PRESETS[@]}"; do
                kver="${p}_kver" config="${p}_config" uki="${p}_uki" image="${p}_image"
                [[ -n "${!kver:-$ALL_kver}" ]] || continue
                if [[ ! -v "${p}_uki" && -v "${p}_efi_image" ]]; then uki="${p}_efi_image"; fi
                [[ -n "${!image}" || -n "${!uki}" ]] || continue
                printf "%s\t%s\n" "$p" "${!config:-$ALL_config}"
            done' bash "$preset")" || die "mkinitcpio preset 을 읽을 수 없음: $preset"
        while IFS=$'\t' read -r name config; do
            if [[ -n "$name" ]]; then VFIO_MKINITCPIO_IMAGES+=("$preset"$'\t'"$name"$'\t'"$config"); fi
        done <<<"$out"
    done
}

# mkinitcpio_read_list planned|actual: 기본 이미지를 만들 때 mkinitcpio 가 읽는 파일을 그 순서대로
# VFIO_MKINITCPIO_READ 에 넣는다. -c 로 기본 설정만 읽는 이미지의 목록은 VFIO_MKINITCPIO_MAIN_READ 다.
# planned 는 아직 쓰지 않은 이 모듈의 내용을 '-' 로 넣는다. 읽을 drop-in 은 모두 믿을 수 있어야 한다.
mkinitcpio_read_list() {
    local dir="$VFIO_MKINITCPIO_DIR" own="${VFIO_MKINITCPIO_DROPIN##*/}" name why rc ours=0
    local -a names=()
    VFIO_MKINITCPIO_READ=("$VFIO_MKINITCPIO_CONF")
    if [[ "$1" == planned && "$VFIO_MKINITCPIO_MODE" == main ]] && (( VFIO_MKINITCPIO_EDIT )); then
        VFIO_MKINITCPIO_READ+=(-)
    fi
    if [[ "$1" == planned && "$VFIO_MKINITCPIO_MODE" == dropin ]]; then ours=1; fi
    VFIO_MKINITCPIO_MAIN_READ=("${VFIO_MKINITCPIO_READ[@]}")
    if [[ -d "$dir" ]]; then
        # mkinitcpio 42 와 같은 명령이다. 대상이 일반 파일인 링크도 읽는다 (-xtype f).
        mapfile -d '' names < <(
            { LC_ALL=C.UTF-8 find "$dir" -maxdepth 1 -xtype f -name '*.conf' -print0 | sed -z 's/.*\///'
              if (( ours )); then printf '%s\0' "$own"; fi
            } | LC_ALL=C.UTF-8 sort -zVu)
        wait "$!" || die "mkinitcpio drop-in 목록을 읽을 수 없음: $dir"
    elif (( ours )); then
        names=("$own")
    fi
    for name in ${names[@]+"${names[@]}"}; do
        if (( ours )) && [[ "$name" == "$own" ]]; then
            VFIO_MKINITCPIO_READ+=(-)
            continue
        fi
        rc=0
        why="$(initramfs_trusted file "$dir/$name")" || rc=$?
        (( rc == 0 )) || die "mkinitcpio drop-in 을 믿을 수 없어 읽지 않음: $dir/$name — $why"
        VFIO_MKINITCPIO_READ+=("$dir/$name")
    done
}

# 위 목록으로 읽은 최종 MODULES 에 VFIO 모듈이 모두 있는지 본다. 없으면 그것을 지운 파일을 알린다.
# 이 모듈의 내용보다 뒤에 읽히는 drop-in 이 MODULES=(...) 로 새로 정한 경우다.
mkinitcpio_require_vfio() {
    local rc=0 i start=0
    if [[ "$VFIO_MKINITCPIO_MODE" == main ]]; then
        mkinitcpio_has_vfio "${VFIO_MKINITCPIO_MAIN_READ[@]}" || rc=$?
        (( rc != 2 )) || die "mkinitcpio 설정을 읽을 수 없음 (문법 오류이거나 마지막 명령이 실패함): $VFIO_MKINITCPIO_CONF"
        (( rc == 0 )) || die "mkinitcpio 설정에 VFIO 모듈을 넣지 못함: $VFIO_MKINITCPIO_CONF"
    fi
    rc=0
    mkinitcpio_has_vfio "${VFIO_MKINITCPIO_READ[@]}" || rc=$?
    (( rc != 2 )) || die "mkinitcpio 설정을 읽을 수 없음 (문법 오류이거나 마지막 명령이 실패함): ${VFIO_MKINITCPIO_READ[*]}"
    if (( rc == 0 )); then return 0; fi
    for i in "${!VFIO_MKINITCPIO_READ[@]}"; do
        case "${VFIO_MKINITCPIO_READ[i]}" in -|"$VFIO_MKINITCPIO_DROPIN") start=$i ;; esac
    done
    for (( i = start + 1; i < ${#VFIO_MKINITCPIO_READ[@]}; i++ )); do
        if ! mkinitcpio_has_vfio "${VFIO_MKINITCPIO_READ[@]:0:i+1}"; then
            die "${VFIO_MKINITCPIO_READ[i]} 이 MODULES 를 새로 정해 VFIO 모듈이 빠짐 — 그 파일의 MODULES=(...) 를 MODULES+=(...) 로 바꾸세요"
        fi
    done
    die "mkinitcpio 의 최종 MODULES 에 VFIO 모듈이 없음: ${VFIO_MKINITCPIO_READ[*]}"
}

# mkinitcpio_plan: 아무것도 바꾸지 않고 VFIO 모듈을 어디에 적을지 정한다. 문제가 있으면 중단한다.
#   VFIO_MKINITCPIO_MODE=dropin  /etc/mkinitcpio.conf.d/vfio-stealthvm.conf 를 쓴다 (기본)
#   VFIO_MKINITCPIO_MODE=main    preset 이 기본 설정을 -c 로 넘겨 drop-in 이 무시된다. 기본 설정을 고친다
mkinitcpio_plan() {
    local conf="$VFIO_MKINITCPIO_CONF" dir="$VFIO_MKINITCPIO_DIR" why real rc=0 entry preset name config main_path
    why="$(initramfs_trusted file "$conf")" || rc=$?
    case "$rc" in
        0) real="$why" ;;
        2) die "mkinitcpio 가 설치돼 있지만 기본 설정이 없음: $conf — mkinitcpio 는 이 파일 없이 initramfs 를 만들지 못합니다. 패키지 파일을 되살리세요 (sudo pacman -S mkinitcpio, 지운 뒤라면 $conf.pacsave 확인). 호스트를 변경하지 않고 중단합니다." ;;
        *) die "mkinitcpio 설정을 믿을 수 없어 읽지 않음: $conf — $why" ;;
    esac
    rc=0
    why="$(initramfs_trusted dir "$dir")" || rc=$?
    case "$rc" in
        0) [[ "$why" == "$dir" ]] \
               || die "mkinitcpio drop-in 디렉터리가 심볼릭 링크임: $dir -> $why — mkinitcpio 는 링크인 디렉터리 안을 찾지 않아(find) drop-in 이 무시됩니다. 실제 디렉터리로 바꾸세요" ;;
        2) ;;
        *) die "mkinitcpio drop-in 디렉터리를 믿을 수 없음: $dir — $why" ;;
    esac
    owned_conf_check "$VFIO_MKINITCPIO_DROPIN"
    mkinitcpio_preset_images
    (( ${#VFIO_MKINITCPIO_IMAGES[@]} )) \
        || die "mkinitcpio preset 에 만들 이미지가 없음: $VFIO_MKINITCPIO_PRESETS/*.preset — 호스트를 변경하지 않고 중단합니다."
    VFIO_MKINITCPIO_MODE=dropin
    main_path="$(realpath -qsm -- "$conf")"
    for entry in "${VFIO_MKINITCPIO_IMAGES[@]}"; do
        IFS=$'\t' read -r preset name config <<<"$entry"
        if [[ -z "$config" ]]; then continue; fi
        if [[ "$(realpath -qsm -- "$config")" != "$main_path" ]]; then
            die "mkinitcpio preset $preset 의 '$name' 이미지는 -c $config 로 다른 설정을 읽어 drop-in 을 쓰지 않음 — 그 파일에 vfio_pci vfio vfio_iommu_type1 을 넣거나 ${name}_config/ALL_config 줄을 주석 처리하세요. 호스트를 변경하지 않고 중단합니다."
        fi
        VFIO_MKINITCPIO_MODE=main
    done
    if [[ "$VFIO_MKINITCPIO_MODE" == main ]]; then
        [[ "$real" == "$conf" ]] \
            || die "mkinitcpio preset 이 ALL_config(또는 <이름>_config)로 $conf 를 직접 읽어 drop-in 이 무시되는데, 그 파일이 심볼릭 링크라(-> $real) 고치지 않음 — preset 의 그 줄을 주석 처리하면 drop-in 으로 등록합니다. 호스트를 변경하지 않고 중단합니다."
        VFIO_MKINITCPIO_TEXT="$VFIO_MKINITCPIO_MAIN_TEXT"
        rc=0
        mkinitcpio_has_vfio "$conf" || rc=$?
        case "$rc" in
            0) VFIO_MKINITCPIO_EDIT=0 ;;
            1) VFIO_MKINITCPIO_EDIT=1 ;;
            *) die "mkinitcpio 설정을 읽을 수 없음 (문법 오류이거나 마지막 명령이 실패함): $conf" ;;
        esac
    else
        VFIO_MKINITCPIO_TEXT="$VFIO_MKINITCPIO_DROPIN_TEXT" VFIO_MKINITCPIO_EDIT=1
    fi
    mkinitcpio_read_list planned
    mkinitcpio_require_vfio
}

# preset 이 drop-in 을 끈 경우에만 쓴다. 백업을 먼저 만들고 대조한 뒤, 그 백업에서 후보를 만들어
# 검증하고, 원본이 그동안 바뀌지 않았을 때만 rename 으로 바꾼다. 백업은 남겨 둔다.
mkinitcpio_edit_main() {
    local conf="$VFIO_MKINITCPIO_CONF" tmp backup
    backup="$(mktemp "$conf.stealthvm.bak.XXXXXX")" || die "mkinitcpio 설정 백업 파일 생성 실패 — $conf 는 바꾸지 않음"
    if ! cp -p -- "$conf" "$backup" || ! cmp -s -- "$conf" "$backup"; then
        rm -f -- "$backup"
        die "mkinitcpio 설정 백업 실패 — $conf 는 바꾸지 않음"
    fi
    if ! tmp="$(mktemp "$conf.candidate.XXXXXX")"; then
        rm -f -- "$backup"
        die "mkinitcpio 임시 파일 생성 실패 — $conf 는 바꾸지 않음"
    fi
    # 배열을 고치지 않고 파일 끝에서 앞쪽에 끼워 넣는다. 다른 GPU 드라이버가
    # MODULES 에 있으면 VFIO 모듈이 그보다 먼저 와야 한다.
    if ! cp -p -- "$backup" "$tmp" || ! printf '%s\n' "$VFIO_MKINITCPIO_TEXT" >>"$tmp" ||
        ! bash -n -- "$tmp" || ! mkinitcpio_has_vfio "$tmp"; then
        rm -f -- "$tmp" "$backup"
        die "mkinitcpio MODULES 후보 검증 실패 — $conf 는 바꾸지 않음"
    fi
    txn_track "$conf"
    if ! cmp -s -- "$conf" "$backup"; then
        rm -f -- "$tmp" "$backup"
        die "mkinitcpio 설정이 도중에 바뀜 — $conf 는 바꾸지 않음"
    fi
    if ! mv -fT -- "$tmp" "$conf"; then
        rm -f -- "$tmp"
        die "mkinitcpio 설정 교체 실패"
    fi
    log_ok "mkinitcpio MODULES 에 VFIO 모듈 추가 (백업: $backup)"
}

register_vfio_mkinitcpio() {
    # 사전 검사 뒤에 바뀌었을 수 있으므로 쓰기 직전에 다시 확인한다.
    mkinitcpio_plan
    if [[ "$VFIO_MKINITCPIO_MODE" == main ]]; then
        log_warn "mkinitcpio preset 의 ALL_config(또는 <이름>_config)가 drop-in 을 꺼서 $VFIO_MKINITCPIO_CONF 를 직접 고칩니다. 그 줄을 주석 처리하면(현재 mkinitcpio 의 preset 기본값) 다음부터는 drop-in 을 씁니다"
        if (( VFIO_MKINITCPIO_EDIT )); then mkinitcpio_edit_main; fi
    else
        txn_track "$VFIO_MKINITCPIO_DROPIN"
        write_owned_conf "$VFIO_MKINITCPIO_DROPIN" "$VFIO_MKINITCPIO_TEXT"
    fi
    # 실제로 쓴 파일로 다시 읽어 본다.
    mkinitcpio_read_list actual
    mkinitcpio_require_vfio
}

# ── Arch 계열 (EndeavourOS, Manjaro 등) ─────────────────────
# 생성기를 정하고 바꿀 설정을 GRUB 보다 먼저 확인한다. EndeavourOS 는 기본 생성기가 dracut 이고
# (eos-dracut 의 dracut-rebuild, pacman 훅 90-dracut-install) mkinitcpio 와 /etc/mkinitcpio.conf 가
# 아예 없을 수 있다. 둘 다 있으면 같은 이미지를 pacman 훅이 차례로 다시 만들므로 둘 다 등록한다.
#   VFIO_ARCH_DRACUT=1      dracut 과 dracut-rebuild
#   VFIO_ARCH_MKINITCPIO=1  mkinitcpio 와 그 기본 설정
VFIO_ARCH_DRACUT=0 VFIO_ARCH_MKINITCPIO=0
arch_initramfs_preflight() {
    local rc=0 have_dracut=0
    VFIO_ARCH_DRACUT=0 VFIO_ARCH_MKINITCPIO=0
    if command -v dracut >/dev/null 2>&1; then have_dracut=1; fi
    if (( have_dracut )) && command -v dracut-rebuild >/dev/null 2>&1; then VFIO_ARCH_DRACUT=1; fi
    if command -v mkinitcpio >/dev/null 2>&1; then VFIO_ARCH_MKINITCPIO=1; fi
    if (( have_dracut && ! VFIO_ARCH_DRACUT )); then
        (( VFIO_ARCH_MKINITCPIO )) \
            || die "dracut 은 있지만 dracut-rebuild 가 없어 이 host 의 initramfs 를 어떻게 다시 만들지 알 수 없음 — EndeavourOS 는 eos-dracut 패키지가 dracut-rebuild 를 제공합니다. 호스트를 변경하지 않고 중단합니다."
        log_warn "dracut 도 설치돼 있지만 dracut-rebuild 가 없어 mkinitcpio 만 설정합니다"
    fi
    (( VFIO_ARCH_DRACUT || VFIO_ARCH_MKINITCPIO )) \
        || die "initramfs 생성기를 찾지 못함 (mkinitcpio, 또는 dracut 과 dracut-rebuild) — 호스트를 변경하지 않고 중단합니다."
    if (( VFIO_ARCH_DRACUT )); then owned_conf_check "$VFIO_DRACUT_DROPIN"; fi
    if (( VFIO_ARCH_DRACUT && VFIO_ARCH_MKINITCPIO )); then
        initramfs_trusted file "$VFIO_MKINITCPIO_CONF" >/dev/null || rc=$?
        if (( rc == 2 )); then
            log_warn "mkinitcpio 가 설치돼 있지만 $VFIO_MKINITCPIO_CONF 가 없어 건너뜁니다 — initramfs 는 dracut-rebuild 로 만듭니다"
            VFIO_ARCH_MKINITCPIO=0
        fi
    fi
    if (( VFIO_ARCH_MKINITCPIO )); then mkinitcpio_plan; fi
    if (( VFIO_ARCH_DRACUT )); then log_info "initramfs 생성기: dracut ($VFIO_DRACUT_DROPIN, dracut-rebuild)"; fi
    if (( VFIO_ARCH_MKINITCPIO )); then
        if [[ "$VFIO_MKINITCPIO_MODE" == main ]]; then
            log_info "initramfs 생성기: mkinitcpio ($VFIO_MKINITCPIO_CONF, mkinitcpio -P)"
        else
            log_info "initramfs 생성기: mkinitcpio ($VFIO_MKINITCPIO_DROPIN, mkinitcpio -P)"
        fi
    fi
}

# 설정 파일은 lib/file-txn.sh 로 바꾼다. 확정(main 의 txn_commit)하기 전에 생성기나 initramfs 확인이
# 실패하면 이 모듈이 바꾼 설정 파일을 되돌린다. 이미 만들어진 initramfs 는 다시 만들지 않는다.
arch_initramfs_rebuild() {
    txn_begin 02-iommu-vfio
    if (( VFIO_ARCH_DRACUT )); then register_vfio_dracut track; fi
    if (( VFIO_ARCH_MKINITCPIO )); then register_vfio_mkinitcpio; fi
    # pacman 훅과 같은 순서다 (90-dracut-install, 90-mkinitcpio-install). 같은 이미지는 뒤의 것이 남는다.
    if (( VFIO_ARCH_DRACUT )); then
        sudo dracut-rebuild || die "initramfs 생성 실패 (dracut-rebuild) — 바꾼 설정 파일을 되돌립니다"
    fi
    if (( VFIO_ARCH_MKINITCPIO )); then
        sudo mkinitcpio -P || die "initramfs 생성 실패 (mkinitcpio) — 바꾼 설정 파일을 되돌립니다"
    fi
}

# M-18: 만들어진 initramfs 에 vfio-pci 가 실제로 들어 있는지 커널마다 확인한다.
verify_vfio_initramfs() {
    local dir kver image tool listing checked=0
    for dir in /lib/modules/*/; do
        kver="$(basename "$dir")"
        [[ -d "${dir}kernel" ]] || continue   # 제거된 커널이 남긴 디렉터리
        if grep -qsF '/vfio-pci.ko' "${dir}modules.builtin"; then
            checked=$((checked + 1))
            continue
        fi
        case "$DISTRO" in
            arch) image="/boot/initramfs-$(cat "${dir}pkgbase" 2>/dev/null || true).img" tool=lsinitcpio ;;
            debian) image="/boot/initrd.img-$kver" tool=lsinitramfs ;;
            *) image="/boot/initramfs-$kver.img" tool=lsinitrd ;;
        esac
        if ! command -v "$tool" >/dev/null 2>&1; then tool=lsinitrd; fi
        if [[ ! -f "$image" ]] || ! command -v "$tool" >/dev/null 2>&1; then
            log_warn "커널 $kver: initramfs 를 확인하지 못함 ($image)"
            continue
        fi
        listing="$("$tool" "$image" 2>/dev/null)" || die "initramfs 내용 조회 실패: $image"
        [[ "$listing" == */vfio-pci.ko* ]] || die "initramfs 에 vfio-pci 가 없음: $image — 생성기 설정을 확인하세요"
        checked=$((checked + 1))
    done
    if (( checked > 0 )); then
        log_ok "initramfs 확인: 커널 ${checked}개에 vfio-pci 포함"
    else
        log_warn "vfio-pci 포함 여부를 확인한 initramfs 가 없음 — 재부팅 후 'lsmod | grep vfio_pci' 로 확인하세요"
    fi
}

main() {
    local action="${1:-apply}" vfio_rc=0
    case "$action" in
        apply|check) ;;
        *) die "사용법: $0 [apply|check]" ;;
    esac
    require_root
    check_vfio_devices || vfio_rc=$?
    case "$vfio_rc" in
        0) ;;
        3) log_warn "IOMMU 가 꺼져 있어 장치의 그룹을 확인할 수 없음 (나머지 확인은 통과)" ;;
        *) die "VFIO 주소·ID·그룹 확인 실패 — host 변경 중단" ;;
    esac
    if [[ "$action" == check ]]; then
        if (( vfio_rc == 0 )); then log_ok "passthrough 장치 확인 통과"; fi
        return "$vfio_rc"
    fi
    detect_distro
    detect_cpu

    # initramfs 를 설정할 수 없는 배포판이면 GRUB/modprobe.d 를 바꾸기 전에 중단한다. 생성기 설정
    # 파일을 쓸 수 있는지도 여기서 본다. Arch 계열은 생성기(mkinitcpio·dracut)를 고르고 그 설정까지 확인한다.
    case "$DISTRO" in
        arch) arch_initramfs_preflight ;;
        debian|fedora)
            if [[ "$DISTRO" == fedora ]] || command -v dracut >/dev/null 2>&1; then owned_conf_check "$VFIO_DRACUT_DROPIN"; fi
            ;;
        *) die "initramfs VFIO 설정을 지원하지 않는 배포판: ${DISTRO} — 호스트를 변경하지 않고 중단합니다." ;;
    esac
    check_page_size

    log_step "IOMMU 커널 파라미터 설정"
    local -a params=("${CPU_TYPE}_iommu=on" "iommu=pt")
    add_isolation_params
    # 1G 페이지는 부팅할 때만 예약할 수 있다. 2M 은 05 가 요청하거나 관리자가 예약한다.
    if [[ "${HUGEPAGE_SIZE:-1G}" == "1G" ]]; then add_hugepage_params; fi
    # 이 목록이 02 가 원하는 전부다. 이전 실행이 넣었지만 여기 없는 값은 제거된다 (M-17).
    apply_grub_params "${params[@]}" || die "GRUB 설정 실패 — 후속 쓰기 중단"

    if (( vfio_rc == 3 )); then
        if grep -qw -- "${CPU_TYPE}_iommu=on" /proc/cmdline; then
            die "커널 매개변수는 이미 적용됐지만 IOMMU 가 꺼져 있음 — BIOS/UEFI 에서 VT-d(Intel) 또는 AMD-Vi/IOMMU(AMD)를 켜세요"
        fi
        log_warn "커널 매개변수만 추가했습니다. 재부팅한 뒤 이 모듈을 다시 실행하세요 — 그룹 확인과 initramfs 설정이 남아 있습니다"
        return 3
    fi

    # ── VFIO 모듈 설정 ──────────────────────────────────────
    log_step "VFIO 모듈 로드 설정"

    cat <<'VFIO_CONF' | sudo tee /etc/modprobe.d/vfio-stealthvm.conf >/dev/null
# StealthVM — vfio-pci 를 GPU 드라이버보다 먼저 적재한다. 순서만 정하며 장치를 잡지는
# 않는다. 지정한 장치는 libvirt 가 VM 을 시작할 때 host 드라이버에서 떼어 낸다.
softdep nouveau pre: vfio-pci
softdep nvidia pre: vfio-pci
softdep nvidia_drm pre: vfio-pci
softdep nvidia_modeset pre: vfio-pci
softdep amdgpu pre: vfio-pci
softdep radeon pre: vfio-pci
softdep i915 pre: vfio-pci
VFIO_CONF
    # 전용 파일 이름을 쓴다. 이전 버전이 덮어쓰던 vfio.conf 는 관리자 파일일 수 있어 그대로 둔다.
    if [[ "$DISTRO" != arch ]]; then
        printf '%s\n' vfio vfio_iommu_type1 vfio_pci | sudo tee /etc/modules-load.d/vfio-stealthvm.conf >/dev/null
    fi

    # 설정이 그대로여도 initramfs 는 매번 다시 만든다. 이전 실행이 빌드 중에 실패했을 수
    # 있다. 설치된 커널 전체를 갱신해야 다른 커널로 부팅해도 적용된다.
    case "$DISTRO" in
        arch)
            arch_initramfs_rebuild
            ;;
        debian)
            # dracut 으로 교체된 Debian 계열은 /etc/initramfs-tools 를 읽지 않으므로
            # 설치되어 있는 생성기 모두에 등록한다.
            if [[ -d /etc/initramfs-tools ]]; then register_vfio_initramfs_tools; fi
            if command -v dracut >/dev/null 2>&1; then register_vfio_dracut; fi
            if command -v update-initramfs >/dev/null 2>&1; then
                sudo update-initramfs -u -k all || die "initramfs 생성 실패 (update-initramfs)"
            else
                sudo dracut -f --regenerate-all || die "initramfs 생성 실패 (dracut)"
            fi
            ;;
        fedora)
            register_vfio_dracut
            sudo dracut -f --regenerate-all || die "initramfs 생성 실패 (dracut)"
            ;;
        *)
            # 위 사전 검사와 이 분기 목록이 어긋나도 성공으로 보고하지 않는다.
            die "initramfs VFIO 설정 분기가 없는 배포판: ${DISTRO}"
            ;;
    esac
    verify_vfio_initramfs
    # Arch 계열은 만든 initramfs 까지 확인한 뒤에 설정 변경을 확정한다. 그 전에 끝나면 되돌린다.
    if [[ "$DISTRO" == arch ]]; then txn_commit; fi

    # ── IOMMU 그룹 확인 ─────────────────────────────────────
    log_step "IOMMU 그룹 확인"
    if [[ -d /sys/kernel/iommu_groups/0 ]]; then
        list_iommu_groups
    else
        log_warn "IOMMU 그룹 미감지 — 재부팅 후 다시 확인 필요"
    fi

    log_step "완료"
    log_warn "⚠ 재부팅 필요 (GRUB + initramfs 변경됨)"
    log_info "재부팅 후 'dmesg | grep -i iommu' 로 IOMMU 활성 확인"
    log_info "다음 단계: 03-ovmf-build.sh"
}

main "$@"
