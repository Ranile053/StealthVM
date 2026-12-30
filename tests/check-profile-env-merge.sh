#!/usr/bin/env bash
# M3: 모듈 33 은 profile-env 에 자기 키만 더하고 나머지 키는 값까지 그대로 두어야 한다.
# 읽거나 확인하지 못하면 profile-env 와 override XML 을 모두 이전 상태로 두고 실패해야 한다.
# 종료 코드: 0 통과, 1 실패, 2 준비 오류
. "$(dirname -- "${BASH_SOURCE[0]}")/module-sandbox.sh"

install_module lib/common.sh lib/profile-env.sh lib/file-txn.sh modules/33-amd-smbios.sh templates/amd-pci-topology.sh
DEFAULT="$H/opt/stealthvm/profile-env" XML="$H/etc/libvirt/qemu/stealthvm/vm1.xml"
VM=(VM_NAME=vm1 STEALTHVM_VENDOR_REWRITE=1)
mkdir -p "$H/custom"

# 새 profile-env 를 만든다. 인자: 파일 [더할 줄 ...]
profile_env() {
    printf '%s\n' '# written by module 00' STEALTHVM_PROFILE_NAME=genoa-9354 STEALTHVM_PROFILE_INT=5 STEALTHVM_PROFILE_BASE=genoa "${@:2}" >"$1"
}
# 빈 환경에서 읽은 값. 없으면 <unset>
value() { env -i "$BASH" --noprofile --norc -c '. "$1"; printf %s "${!2-<unset>}"' _ "$1" "$2"; }
merge() { RUN_ENV=("${VM[@]}" "$@"); run modules/33-amd-smbios.sh; }
fresh() { rm -rf -- "${H:?}/etc/libvirt"; profile_env "$DEFAULT" "$@"; before="$(snap "$DEFAULT")"; }
unchanged() { [[ "$(snap "$DEFAULT")" == "$before" && ! -e "$XML" ]] && ! ls "$DEFAULT".* "$XML".* >/dev/null 2>&1; }

# ── 정상 병합 ──
fresh 'export STEALTHVM_PROFILE_UCODE_REV=0x0A10115E' "STEALTHVM_NOTE='a b \"c\" \$d'" '  STEALTHVM_INDENTED=1' 'export STEALTHVM_PROFILE_SMBIOS_SKU=old'
merge
is "병합이 성공하고 override XML 도 만든다" '(( rc == 0 )) && [[ -s "$XML" ]]'
is "export 로 적힌 키를 잃지 않는다" '[[ "$(value "$DEFAULT" STEALTHVM_PROFILE_UCODE_REV)" == 0x0A10115E ]] && grep -qx "export STEALTHVM_PROFILE_UCODE_REV=0x0A10115E" "$DEFAULT"'
is "따옴표, 공백, 들여쓰기가 있는 값도 그대로다" '[[ "$(value "$DEFAULT" STEALTHVM_NOTE)" == "a b \"c\" \$d" && "$(value "$DEFAULT" STEALTHVM_INDENTED)" == 1 ]]'
is "모듈 00 의 키와 자기 키가 모두 있다" '[[ "$(value "$DEFAULT" STEALTHVM_PROFILE_NAME)" == genoa-9354 && "$(value "$DEFAULT" STEALTHVM_PROFILE_LIBVIRT_OVERRIDE_PATH)" == "$XML" ]]'
is "export 로 적힌 자기 키도 새 값으로 바꾸고 두 번 적지 않는다" '[[ "$(value "$DEFAULT" STEALTHVM_PROFILE_SMBIOS_SKU)" != old && "$(grep -c "STEALTHVM_PROFILE_SMBIOS_SKU=" "$DEFAULT")" == 1 ]]'
first="$(grep -v '^#' "$DEFAULT")"; merge
is "다시 실행해도 같은 내용이다" '(( rc == 0 )) && [[ "$(grep -v "^#" "$DEFAULT")" == "$first" ]]'

# ── 실패하면 아무것도 바꾸지 않는다 ──
fresh; stub grep '[[ "${!#}" != */profile-env ]] || exit 2; exec "$(type -P -a grep | tail -n 1)" "$@"'; merge
is "기존 키를 읽지 못하면 원본을 두고 실패한다" '(( rc != 0 )) && said "cannot read the existing keys" && unchanged'
rm -f -- "$S/bin/grep"
fresh STEALTHVM_PROFILE_SMBIOS_SKU=old 'STEALTHVM_LABEL="sku:${STEALTHVM_PROFILE_SMBIOS_SKU:-none}"'; merge
is "남겨 둘 키의 값이 달라지면 원본을 두고 실패한다" '(( rc != 0 )) && said "would have changed" && unchanged'
fresh; stub mv '[[ "${!#}" != */profile-env ]] || exit 1; exec "$(type -P -a mv | tail -n 1)" "$@"'; merge
is "교체하지 못하면 먼저 쓴 override XML 도 되돌린다" '(( rc != 0 )) && unchanged'
rm -f -- "$S/bin/mv"
fresh; mkdir -p "${XML%/*}"; echo old >"$XML"; stub chown '[[ "${!#}" != */profile-env.* ]]'; merge
is "이전 override XML 이 있으면 그 내용으로 되돌린다" '(( rc != 0 )) && [[ "$(cat "$XML")" == old && "$(snap "$DEFAULT")" == "$before" ]]'
stub chown
fresh; grep -v '^STEALTHVM_PROFILE_NAME=' "$DEFAULT" >"$S/partial"; cp "$S/partial" "$DEFAULT"; before="$(snap "$DEFAULT")"
merge STEALTHVM_PROFILE_NAME=genoa-9354
is "이름이 환경에만 있고 파일에 없으면 실패한다" '(( rc != 0 )) && said "does not set STEALTHVM_PROFILE_NAME" && unchanged'

# ── 경로 ──
fresh; profile_env "$H/custom/env" 'export KEEP=1'
merge STEALTHVM_PROFILE_ENV_FILE="$H/custom/env"
is "지정한 경로만 고치고 기본 위치의 옛 파일은 건드리지 않는다" \
    '(( rc == 0 )) && [[ "$(value "$H/custom/env" KEEP)" == 1 && "$(value "$H/custom/env" STEALTHVM_PROFILE_LIBVIRT_OVERRIDE_PATH)" == "$XML" && "$(snap "$DEFAULT")" == "$before" ]]'
fresh; merge STEALTHVM_PROFILE_ENV_FILE="$H/custom/env" PROFILE_ENV_FILE="$DEFAULT"
is "두 이름이 서로 다른 파일을 가리키면 고치지 않는다" '(( rc != 0 )) && said "differ; set only one of them" && unchanged'
finish
