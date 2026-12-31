#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════
#  모듈 03: 커스텀 OVMF 빌드 (ACPI OEM ID 패치)
#  BOCHS/BXPC 시그니처를 실제 OEM 값으로 교체
#
#  OVMF_BUILD_CUSTOM=true   고정 리비전의 edk2 를 매번 깨끗한 상태에서 패치·빌드
#  OVMF_BUILD_CUSTOM=false  배포판 OVMF 의 CODE/VARS 쌍을 확인만 함
#
#  $BUILD_DIR/edk2-source.manifest 에 리비전, 사용한 값, 바뀐 파일 수, 산출물 해시를
#  남긴다. build=complete 가 아니면 그 실행은 끝나지 않은 것이다.
#  $OUTPUT_DIR 의 OVMF_CODE.fd, OVMF_VARS.fd, OVMF.sha256 은 함께 바뀌거나 그대로 남는다.
#  Secure Boot 키 등록은 하지 않는다 (VM 의 펌웨어 설정이나 virt-fw-vars 로 별도 수행).
# ═══════════════════════════════════════════════════════════════
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$SCRIPT_DIR/lib/common.sh"
load_config "$SCRIPT_DIR/stealthvm.conf"

BUILD_DIR="/opt/stealthvm/build"
EDK2_DIR="$BUILD_DIR/edk2"
OUTPUT_DIR="/opt/stealthvm/ovmf"
MANIFEST="$BUILD_DIR/edk2-source.manifest"

# L-09: 값을 쓰기 전에 기본값을 정하고 검사한다.
# ACPI 규격상 OEM ID 는 6바이트, OEM Table ID 는 8바이트, Creator ID 는 4바이트다.
# 소스의 문자열 리터럴에 들어가므로 따옴표와 역슬래시는 허용하지 않는다.
oem_value() {   # 인자: 설정 이름, 바이트 수, 기본값
    local LC_ALL=C value="${!1:-$3}"
    [[ "$value" =~ ^[\ -~]+$ && "$value" != *[\"\\]* && ${#value} -le $2 ]] \
        || die "$1='$value' — 따옴표와 역슬래시를 뺀 ASCII 1~$2자여야 합니다"
    printf "%-${2}s" "$value"
}

resolve_oem_values() {
    OEM_ID="$(oem_value ACPI_OEM_ID 6 ALASKA)" || exit 1
    OEM_TABLE="$(oem_value ACPI_OEM_TABLE_ID 8 'A M I ')" || exit 1
    OEM_CREATOR="$(oem_value ACPI_CREATOR_ID 4 'AMI ')" || exit 1
}

install_build_deps() {
    detect_distro
    log_step "OVMF 빌드 의존성 설치"

    case "$DISTRO" in
        arch)
            # iasl 은 extra/acpica 에 있다 (Arch 에는 iasl 이라는 패키지·provides 가 없다).
            stealthvm_pkg_install "OVMF 빌드 의존성" nasm acpica python git base-devel
            ;;
        debian)
            # python3-distutils 는 최근 배포판에서 없어졌고 이 빌드도 쓰지 않는다.
            stealthvm_pkg_install "OVMF 빌드 의존성" nasm iasl python3 \
                         git build-essential uuid-dev
            ;;
        fedora)
            stealthvm_pkg_install "OVMF 빌드 의존성" nasm iasl python3 git gcc gcc-c++ make \
                         libuuid-devel
            ;;
        *) die "OVMF 빌드 의존성을 모르는 배포판: $DISTRO" ;;
    esac
}

# 관리 파일은 임시 파일을 거쳐 한 번에 바꾼다.
write_manifest() {
    local tmp
    tmp="$(mktemp "$MANIFEST.XXXXXX")" && cat >"$tmp" && chmod 0644 "$tmp" && mv -f -- "$tmp" "$MANIFEST" \
        || die "매니페스트 기록 실패: $MANIFEST"
}

clone_edk2() {
    log_step "edk2 소스 준비 (고정 리비전)"
    sudo mkdir -p "$BUILD_DIR"
    sudo chown "$(id -u):$(id -g)" "$BUILD_DIR"
    # M9: 두 빌드가 한 작업트리를 쓰면 서로의 소스와 산출물이 섞인다. 끝날 때까지 잡고 있는다.
    exec 8<"$BUILD_DIR" || die "빌드 디렉터리 열기 실패: $BUILD_DIR"
    flock -n 8 || die "다른 OVMF 빌드가 진행 중입니다: $BUILD_DIR"

    # AR-26: build only from a PINNED, immutable revision in a clean workspace.
    # We pin to EDK2_REV (a tag/branch) and optionally EDK2_COMMIT (an exact
    # SHA), discard any cache whose checkout does not match the pin, and never
    # pull a moving branch. The resolved commit is recorded for reproducibility.
    local want_rev="${EDK2_REV:-edk2-stable202405}"
    local want_commit="${EDK2_COMMIT:-}"
    local have_rev="" staging head_sha head_desc

    if [[ -e "$EDK2_DIR" ]]; then
        have_rev="$(git -C "$EDK2_DIR" describe --tags --exact-match 2>/dev/null \
                    || git -C "$EDK2_DIR" rev-parse HEAD 2>/dev/null || true)"
        if [[ "$have_rev" != "$want_rev" && ( -z "$want_commit" || "$have_rev" != "$want_commit" ) ]]; then
            log_warn "기존 edk2 작업트리('${have_rev:-확인 불가}')가 고정값('$want_rev')과 불일치 — 폐기 후 재클론"
            sudo rm -rf -- "$EDK2_DIR" || die "이전 edk2 작업트리 삭제 실패: $EDK2_DIR"
        fi
    fi

    if [[ ! -e "$EDK2_DIR" ]]; then
        # 받는 도중 끊긴 클론이 다음 실행에 쓰이지 않도록 다 받은 뒤 이름을 바꾼다.
        rm -rf -- "$BUILD_DIR"/edk2.clone.*
        staging="$(mktemp -d "$BUILD_DIR/edk2.clone.XXXXXX")" || die "클론 디렉터리 생성 실패"
        git -c advice.detachedHead=false clone --branch "$want_rev" --depth 1 \
            https://github.com/tianocore/edk2.git "$staging/edk2" \
            || die "edk2 고정 리비전 '$want_rev' 클론 실패 (stealthvm.conf 의 EDK2_REV 확인)"
        mv -T -- "$staging/edk2" "$EDK2_DIR" || die "edk2 작업트리 설치 실패"
        rmdir -- "$staging"
    fi
    cd "$EDK2_DIR"

    # H-12: 이전 실행이 바꾼 소스와 빌드 결과를 모두 되돌린다. 남겨 두면 찾을 원본
    # 문자열이 없어 새 ACPI_OEM_* 값이 적용되지 않는다.
    git reset -q --hard HEAD && git clean -ffdxq || die "edk2 작업트리 초기화 실패"
    # edk2-stable202405 의 .gitmodules 는 삭제된 https://github.com/Zeex/subhook.git 를
    # 가리킨다. GitHub 은 그 주소에 404 를 돌려주므로 git 이 자격 증명을 묻는 것처럼 보이고,
    # 실패한다. upstream 은 같은 gitlink 커밋을 보존한 tianocore/edk2-subhook 로 옮겼다.
    # 추적 파일(.gitmodules)은 건드리지 않고 저장소 로컬 설정으로 주소만 바꾼다.
    local subhook_path="UnitTestFrameworkPkg/Library/SubhookLib/subhook"
    local subhook_mirror="https://github.com/tianocore/edk2-subhook.git"
    if [[ "$(git config -f .gitmodules --get "submodule.$subhook_path.url" 2>/dev/null || true)" \
          == "https://github.com/Zeex/subhook.git" ]]; then
        git config "submodule.$subhook_path.url" "$subhook_mirror" \
            || die "subhook submodule 주소 설정 실패"
        # 이미 초기화된 작업트리가 있으면 그 저장소의 origin 도 함께 바꾼다.
        if [[ -f "$EDK2_DIR/.git/modules/$subhook_path/config" ]]; then
            git config -f "$EDK2_DIR/.git/modules/$subhook_path/config" remote.origin.url "$subhook_mirror" \
                || die "subhook submodule origin 설정 실패"
        fi
    fi
    git submodule update --init --recursive --force || die "edk2 submodule 초기화 실패"
    git submodule foreach -q --recursive 'git reset -q --hard && git clean -ffdxq' \
        || die "edk2 submodule 정리 실패"
    [[ -z "$(git status --porcelain)" ]] || die "edk2 작업트리가 깨끗하지 않음: $EDK2_DIR"

    # Verify immutability of the checkout; NEVER `git pull`.
    head_sha="$(git rev-parse HEAD)" || die "edk2 HEAD 조회 실패"
    head_desc="$(git describe --tags --always 2>/dev/null || echo "$head_sha")"
    if [[ -n "$want_commit" && "$head_sha" != "$want_commit" ]]; then
        die "edk2 HEAD $head_sha 가 고정 커밋 EDK2_COMMIT=$want_commit 와 불일치 — 빌드 중단"
    fi
    printf 'edk2_rev=%s\nedk2_commit=%s\nedk2_describe=%s\nrecorded=%s\nbuild=incomplete\n' \
        "$want_rev" "$head_sha" "$head_desc" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" | write_manifest
    log_ok "edk2 소스 준비 완료 (rev=$want_rev commit=$head_sha)"
}

# patch_sources PATTERN DIRS EXTENSIONS SED_ARG...
# PATTERN 이 있는 파일에 sed 를 적용하고, 실제로 달라진 파일 수를 PATCHED 에 둔다.
# 검색이나 sed 가 실패하면 중단한다. 예전에는 실패해도 "패치 완료"로 보고했다.
patch_sources() {
    local pattern="$1" ext file rc=0 work
    local -a dirs=() include=()
    read -ra dirs <<<"$2"
    for ext in $3; do include+=("--include=*.$ext"); done
    shift 3
    PATCHED=0
    work="$(mktemp -d "$BUILD_DIR/patch.XXXXXX")" || die "패치 임시 디렉터리 생성 실패"
    grep -rlZE "${include[@]}" -- "$pattern" "${dirs[@]}" >"$work/list" || rc=$?
    (( rc <= 1 )) || die "소스 검색 실패: ${dirs[*]}"
    while IFS= read -r -d '' file <&7; do
        sed "$@" -- "$file" >"$work/new" || die "sed 실패: $file"
        if ! cmp -s -- "$file" "$work/new"; then
            cat -- "$work/new" >"$file" || die "패치 기록 실패: $file"
            log_info "  패치됨: $file"
            PATCHED=$((PATCHED + 1))
        fi
    done 7<"$work/list"
    rm -rf -- "$work"
}

sed_escape() { printf '%s' "$1" | sed 's/[&/\\]/\\&/g'; }

# edk2 의 PCD 는 OEM Table ID(8바이트)와 Creator ID(4바이트)를 little-endian
# 정수로 저장한다. 문자열을 뒤에서부터 16진수로 이어 붙여 그 값을 만든다.
pcd_hex_le() {
    local value="$1" out="" i code ch
    for (( i = ${#value} - 1; i >= 0; i-- )); do
        ch="${value:i:1}"
        if [[ "$ch" == "'" ]]; then
            code=39
        else
            printf -v code '%d' "'$ch"
        fi
        printf -v out '%s%02X' "$out" "$code"
    done
    printf '0x%s' "$out"
}

patch_acpi_oem() {
    log_step "ACPI OEM ID 패치 — BOCHS/BXPC → '${OEM_ID}'/'${OEM_TABLE}'"
    cd "$EDK2_DIR"
    local id table creator table_hex creator_hex pcd_patched
    id="$(sed_escape "$OEM_ID")" table="$(sed_escape "$OEM_TABLE")" creator="$(sed_escape "$OEM_CREATOR")"

    # ── OvmfPkg 내 ACPI 테이블 소스 패치 ───────────────────
    # ASL 파일에서 OEM ID 교체 (BOCHS → 타겟)
    patch_sources '(BOCHS|BXPC|BXDSDT|BXSSDTSU|BXSSDT|BXFADT)' OvmfPkg 'asl aslc c h' \
        -e "s/\"BOCHS \"/\"${id}\"/g" \
        -e "s/\"BOCHS\"/\"${id}\"/g" \
        -e "s/\"BXPC    \"/\"${table}\"/g" \
        -e "s/\"BXPC\"/\"${creator}\"/g" \
        -e "s/\"BXDSDT  \"/\"${table}\"/g" \
        -e "s/\"BXSSDTSU\"/\"${table}\"/g" \
        -e "s/\"BXSSDT  \"/\"${table}\"/g" \
        -e "s/\"BXFADT  \"/\"${table}\"/g"
    ACPI_PATCHED=$PATCHED

    # QEMU 하드웨어 모델 문자열 교체
    patch_sources '(QEMU|Standard PC|BOCHS)' 'OvmfPkg MdePkg' 'c h' \
        -e 's/QEMU Standard PC/ASUS System Product/g' \
        -e 's/QEMU/ASUS/g'
    MODEL_PATCHED=$PATCHED

    # edk2-stable202405 의 OvmfPkg ACPI 테이블은 OEM 문자열을 직접 들고 있지 않고
    # MdeModulePkg 의 AcpiTableDxe 가 아래 PCD 로 RSDT/XSDT/BGRT 등의 OEM ID 를
    # 채운다. 이 PCD 를 바꾸지 않으면 위 파일 패치가 성공해도 펌웨어에는 기본값이
    # 남으므로, 이 리비전에서는 PCD 까지 함께 바꾼다.
    table_hex="$(pcd_hex_le "$OEM_TABLE")"
    creator_hex="$(pcd_hex_le "$OEM_CREATOR")"
    pcd_patched=0
    if [[ -d MdeModulePkg ]]; then
        patch_sources 'PcdAcpiDefault(OemId|OemTableId)|PcdAcpiDefaultCreatorId' MdeModulePkg 'dec' \
            -e "s/\(PcdAcpiDefaultOemId|\)\"[^\"]*\"/\1\"${id}\"/" \
            -e "s/\(PcdAcpiDefaultOemTableId|\)0x[0-9A-Fa-f]*/\1${table_hex}/" \
            -e "s/\(PcdAcpiDefaultCreatorId|\)0x[0-9A-Fa-f]*/\1${creator_hex}/"
        pcd_patched=$PATCHED
    fi
    ACPI_PATCHED=$((ACPI_PATCHED + pcd_patched))

    if (( ACPI_PATCHED > 0 )); then
        log_ok "ACPI OEM ID 패치: ${ACPI_PATCHED}개 파일, 모델 문자열: ${MODEL_PATCHED}개 파일"
    else
        log_warn "이 edk2 리비전에는 바꿀 ACPI OEM 문자열이 없음 — ACPI_OEM_ID/ACPI_OEM_TABLE_ID/ACPI_CREATOR_ID 는 이 펌웨어에 반영되지 않습니다 (모델 문자열: ${MODEL_PATCHED}개 파일)"
    fi
}

patch_smbios_defaults() {
    log_step "OVMF 기본 SMBIOS 문자열 패치"
    cd "$EDK2_DIR"

    # OVMF 가 EFI 에 노출하는 기본 SMBIOS 값 교체
    # (QEMU -smbios 옵션이 우선하지만 fallback 값도 클린하게)
    patch_sources '"(EFI Development Kit II / OVMF|EDK II|OVMF)"' OvmfPkg 'c h' \
        -e 's/"EFI Development Kit II \/ OVMF"/"American Megatrends Inc."/g' \
        -e 's/"EDK II"/"AMI"/g' \
        -e 's/"OVMF"/"UEFI"/g'
    SMBIOS_PATCHED=$PATCHED
    log_info "SMBIOS 기본값 패치: ${SMBIOS_PATCHED}개 파일"
}

# H-13: edksetup.sh 는 WORKSPACE 등을 기본값 없이 참조하므로 set -u 에서 끝나고,
# 내부 실패를 종료 코드로 알리지 않는다. 이 구간만 풀고 결과를 직접 확인한다.
load_edk2_environment() {
    local rc=0
    # 다른 edk2 트리의 값이 환경에 남아 있으면 그쪽을 빌드하게 된다.
    unset EDK_TOOLS_PATH CONF_PATH PACKAGES_PATH
    export WORKSPACE="$EDK2_DIR"
    set +euo pipefail
    # shellcheck source=/dev/null
    source ./edksetup.sh
    rc=$?
    set -euo pipefail
    (( rc == 0 )) && [[ "${WORKSPACE:-}" == "$EDK2_DIR" && -n "${EDK_TOOLS_PATH:-}" && -f "$EDK2_DIR/Conf/target.txt" ]] \
        && command -v build >/dev/null 2>&1 \
        || die "edk2 빌드 환경 초기화 실패 (edksetup.sh rc=$rc)"
}

build_ovmf() {
    log_step "OVMF 빌드 시작"
    cd "$EDK2_DIR"
    load_edk2_environment

    # BaseTools 빌드
    # GCC 16 은 기본 C 표준을 C23 으로 바꿨다. edk2-stable202405 의 Pccts 는 C23 에서
    # `()` 를 "인자 없음"으로 해석해 컴파일되지 않고, StringFuncs.c 의 새
    # unused-but-set-variable 경고는 -Werror 로 승격되어 빌드를 멈춘다. Pccts 하위
    # makefile 은 BaseTools 의 CFLAGS/EXTRA_OPTFLAGS 를 물려받지 않으므로 CC 에도
    # 표준을 붙인다. 이 경고는 BaseTools 의 -Werror 보다 뒤에 EXTRA_OPTFLAGS 로 끈다.
    local base_cc="${CC:-gcc}"
    make -C BaseTools -j"$(nproc)" \
        CC="$base_cc -std=gnu11" \
        EXTRA_OPTFLAGS="-Wno-unused-but-set-variable" \
        || die "edk2 BaseTools 빌드 실패"

    # OVMF 빌드 — Secure Boot + TPM + SMM
    build \
        -a X64 \
        -t GCC5 \
        -p OvmfPkg/OvmfPkgX64.dsc \
        -b RELEASE \
        -D TPM2_ENABLE \
        -D SECURE_BOOT_ENABLE \
        -D SMM_REQUIRE \
        -D NETWORK_IP6_ENABLE \
        -D FD_SIZE_4MB \
        -j "$BUILD_DIR/build.log" \
        -n "$(nproc)" || die "OVMF 빌드 실패 — 로그: $BUILD_DIR/build.log"
}

# M9: CODE, VARS, 해시 기록을 같은 디렉터리의 임시 위치에 완성한 뒤 한 root 셸에서 차례로 교체하고,
# 도중에 실패하면 이전 파일을 모두 되돌린다. 전원이 끊겨 되돌리지 못해도 06 이 CODE 를 OVMF.sha256
# 과 대조해 섞인 쌍을 거부한다. 그래서 CODE 를 맨 먼저, 기록을 맨 나중에 바꾼다.
publish_ovmf() {   # 인자: 빌드 산출물 디렉터리
    sudo bash -s -- "$1" "$OUTPUT_DIR" <<'SH'
set -euo pipefail
from="$1" out="$2" names=(OVMF_CODE.fd OVMF_VARS.fd) replaced=()
mkdir -p -- "$out"
stage="$(mktemp -d "$out/.publish.XXXXXX")"
finish() {
    local rc=$? name
    trap - EXIT
    if (( rc != 0 )); then
        for name in ${replaced[@]+"${replaced[@]}"}; do
            if [[ -e "$stage/old/$name" ]]; then
                mv -fT -- "$stage/old/$name" "$out/$name"
            else
                rm -f -- "$out/$name"
            fi || { echo "cannot restore $out/$name; the previous files are in $stage/old" >&2; exit "$rc"; }
        done
    fi
    rm -rf -- "$stage"
    exit "$rc"
}
trap finish EXIT
mkdir -- "$stage/old"
for name in "${names[@]}"; do
    install -m 0644 -- "$from/$name" "$stage/$name"
    cmp -s -- "$from/$name" "$stage/$name"
done
(cd -- "$stage" && sha256sum -- "${names[@]}") >"$stage/OVMF.sha256"
chmod 0644 -- "$stage/OVMF.sha256"
names+=(OVMF.sha256)
for name in "${names[@]}"; do
    if [[ -e "$out/$name" ]]; then cp -p -- "$out/$name" "$stage/old/$name"; fi
done
for name in "${names[@]}"; do
    replaced+=("$name")
    mv -fT -- "$stage/$name" "$out/$name"
done
SH
}

install_ovmf() {
    local fw_dir="$EDK2_DIR/Build/OvmfX64/RELEASE_GCC5/FV" name head
    for name in OVMF_CODE.fd OVMF_VARS.fd; do
        [[ -s "$fw_dir/$name" ]] || die "빌드 산출물 없음: $fw_dir/$name"
    done
    publish_ovmf "$fw_dir" || die "OVMF 산출물 교체 실패 — 이전 CODE/VARS 쌍을 유지합니다: $OUTPUT_DIR"

    head="$(grep -v '^build=' "$MANIFEST")" || die "매니페스트 읽기 실패: $MANIFEST"
    {
        printf '%s\n' "$head"
        printf "acpi_oem_id='%s'\nacpi_oem_table_id='%s'\nacpi_creator_id='%s'\n" "$OEM_ID" "$OEM_TABLE" "$OEM_CREATOR"
        printf 'patched_acpi_files=%d\npatched_model_files=%d\npatched_smbios_files=%d\n' \
            "$ACPI_PATCHED" "$MODEL_PATCHED" "$SMBIOS_PATCHED"
        printf 'source_diff_sha256=%s\n' "$(git -C "$EDK2_DIR" diff --binary | sha256sum | cut -d' ' -f1)"
        for name in OVMF_CODE.fd OVMF_VARS.fd; do
            printf '%s_sha256=%s\n' "$name" "$(sha256sum <"$OUTPUT_DIR/$name" | cut -d' ' -f1)"
        done
        echo 'build=complete'
    } | write_manifest

    log_ok "OVMF 빌드 완료 (기록: $MANIFEST):"
    log_ok "  CODE: $OUTPUT_DIR/OVMF_CODE.fd"
    log_ok "  VARS: $OUTPUT_DIR/OVMF_VARS.fd"
    log_warn "Secure Boot 키는 등록되지 않음 — VM 의 펌웨어 설정이나 virt-fw-vars 로 등록한 뒤 부팅으로 확인하세요"
}

main() {
    if [[ "${OVMF_BUILD_CUSTOM:-false}" != "true" ]]; then
        # M-06: load_config 가 고른 쌍을 확인한다. 06 도 같은 값을 쓴다.
        log_info "OVMF 커스텀 빌드 비활성 (stealthvm.conf: OVMF_BUILD_CUSTOM=true 로 변경)"
        stealthvm_select_ovmf \
            || die "배포판의 Secure Boot OVMF 를 찾지 못함 — ovmf(Debian)/edk2-ovmf 패키지를 설치하거나 OVMF_CODE 와 OVMF_VARS_TEMPLATE 을 함께 지정하거나 OVMF_BUILD_CUSTOM=true 로 빌드하세요"
        [[ -f "$OVMF_CODE" && -f "$OVMF_VARS_TEMPLATE" ]] \
            || die "지정한 OVMF 파일 없음: OVMF_CODE=$OVMF_CODE OVMF_VARS_TEMPLATE=$OVMF_VARS_TEMPLATE"
        log_ok "배포판 OVMF 사용: CODE=$OVMF_CODE, VARS 템플릿=$OVMF_VARS_TEMPLATE"
        return 0
    fi

    resolve_oem_values
    install_build_deps
    clone_edk2
    patch_acpi_oem
    patch_smbios_defaults
    build_ovmf
    install_ovmf

    log_step "완료"
    log_info "다음 단계: 04-tpm-setup.sh"
}

main "$@"
