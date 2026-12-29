#!/usr/bin/env bash
# StealthVM — 공통 유틸리티
#
# ── 경로 규약 (R16 F7 E) ────────────────────────────────────
# 모듈/스크립트는 다음 두 변수를 혼용합니다. 혼동하지 않도록 구분:
#
#   STEALTHVM_ROOT
#     리포지토리 루트 (환경 변수로 전달될 수도 있음, 미설정 시
#     `BASH_SOURCE[0]/..` 등으로 유도). 공용 템플릿·코퍼스 접근에
#     사용. 대표 패턴:
#         STEALTHVM_ROOT="${STEALTHVM_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
#         . "${STEALTHVM_ROOT}/lib/common.sh"
#
#   SCRIPT_DIR
#     **지금 실행 중인 스크립트**의 디렉터리. 각 모듈이 자신의
#     헤더에서 지역적으로 계산. 상대 리소스(같은 모듈과 동일 디렉터리
#     내 파일) 접근용. 대표 패턴:
#         SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
#
# 두 값은 **다를 수 있습니다**: modules/*.sh 가 lib/common.sh 를
# source 하면, 그 모듈의 SCRIPT_DIR = <repo>/modules 이지만
# STEALTHVM_ROOT = <repo> 입니다. 모듈이 다른 모듈·템플릿·patches
# 를 참조할 때는 반드시 STEALTHVM_ROOT 를 사용하세요.
# ────────────────────────────────────────────────────────────
set -euo pipefail

# ── 색상 / 로깅 ────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

# AR-18: all human-readable diagnostics go to STDERR, never stdout. The pre-R23
# log_* wrote to stdout, so any `val="$(some_fn)"` whose body logged a warning
# (e.g. derive_host_tsc_hz, NIC detection) captured the colored "[WARN] ..."
# text INTO the value and fed it to XML / arithmetic. Keeping logs on stderr
# means command substitution captures only the intended data value.
log_info()  { echo -e "${BLUE}[INFO]${NC}  $*" >&2; }
log_ok()    { echo -e "${GREEN}[OK]${NC}    $*" >&2; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC}  $*" >&2; }
log_err()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }
log_step()  { echo -e "\n${BOLD}${CYAN}▶ $*${NC}" >&2; }

die() { log_err "$@"; exit 1; }

# Hardware identity manifest helper (optional). It only defines functions and is
# a no-op unless the caller sets STEALTHVM_HW_PROFILE_JSON.
_STEALTHVM_COMMON_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -r "${_STEALTHVM_COMMON_DIR}/hardware-profile.sh" ]]; then
    # shellcheck source=hardware-profile.sh
    . "${_STEALTHVM_COMMON_DIR}/hardware-profile.sh"
fi

# ── 권한 확인 ───────────────────────────────────────────────
require_root() {
    [[ $EUID -eq 0 ]] || die "root 권한 필요: sudo $0"
}

require_not_root() {
    [[ $EUID -ne 0 ]] || die "일반 사용자로 실행하세요 (sudo 사용 금지)"
}

# ── 배포판 감지 ─────────────────────────────────────────────
detect_distro() {
    if [[ -f /etc/os-release ]]; then
        . /etc/os-release
        case "${ID:-}" in
            arch|manjaro|endeavouros|garuda|artix)
                DISTRO="arch"
                PKG_INSTALL="sudo pacman -S --noconfirm --needed"
                PKG_QUERY="pacman -Q"
                ;;
            debian|ubuntu|linuxmint|pop|kali)
                DISTRO="debian"
                PKG_INSTALL="sudo apt-get install -y"
                PKG_QUERY="dpkg -l"
                ;;
            fedora|rhel|centos|rocky|alma)
                DISTRO="fedora"
                PKG_INSTALL="sudo dnf install -y"
                PKG_QUERY="rpm -q"
                ;;
            opensuse*|sles)
                DISTRO="suse"
                PKG_INSTALL="sudo zypper install -y"
                PKG_QUERY="rpm -q"
                ;;
            *)
                die "지원하지 않는 배포판: ${ID:-unknown}"
                ;;
        esac
        log_ok "배포판 감지: ${PRETTY_NAME:-$ID}"
    else
        die "/etc/os-release 없음 — 배포판 감지 실패"
    fi
}

# ── CPU 벤더 감지 ───────────────────────────────────────────
detect_cpu() {
    CPU_VENDOR=$(grep -m1 'vendor_id' /proc/cpuinfo | awk '{print $3}')
    case "$CPU_VENDOR" in
        GenuineIntel) CPU_TYPE="intel"; IOMMU_TYPE="intel_iommu" ;;
        AuthenticAMD) CPU_TYPE="amd";   IOMMU_TYPE="amd_iommu"  ;;
        *) die "지원하지 않는 CPU: $CPU_VENDOR" ;;
    esac
    CPU_MODEL=$(grep -m1 'model name' /proc/cpuinfo | sed 's/.*: //')
    log_ok "CPU: $CPU_MODEL ($CPU_TYPE)"
}

# ── IOMMU 그룹 열거 ────────────────────────────────────────
list_iommu_groups() {
    local group_dir="/sys/kernel/iommu_groups"
    [[ -d "$group_dir" ]] || die "IOMMU 비활성 — BIOS 에서 VT-d/AMD-Vi 활성화 필요"

    local count=0
    for g in "$group_dir"/*/; do
        local gnum=$(basename "$g")
        for d in "$g"devices/*/; do
            [[ -e "$d" ]] || continue
            local pci_addr=$(basename "$d")
            local desc=$(lspci -nns "$pci_addr" 2>/dev/null || echo "unknown")
            echo "IOMMU Group $gnum: $pci_addr — $desc"
            # SV-027: '((count++))' evaluates to the pre-increment value, so
            # when count==0 the arithmetic command returns exit status 1 and
            # `set -e` aborts enumeration after the first device. Use an
            # assignment form that always returns success.
            count=$((count + 1))
        done
    done
    log_ok "IOMMU 그룹 총 디바이스: $count"
}

# ── PCI 디바이스 BDF → vfio-pci 바인딩 ─────────────────────
bind_vfio() {
    local pci_addr="$1"
    local vendor_device

    vendor_device=$(cat "/sys/bus/pci/devices/$pci_addr/vendor" 2>/dev/null | sed 's/0x//')
    vendor_device+=" $(cat "/sys/bus/pci/devices/$pci_addr/device" 2>/dev/null | sed 's/0x//')"

    if [[ -e "/sys/bus/pci/devices/$pci_addr/driver" ]]; then
        echo "$pci_addr" | sudo tee "/sys/bus/pci/devices/$pci_addr/driver/unbind" >/dev/null 2>&1 || true
    fi
    echo "$vendor_device" | sudo tee /sys/bus/pci/drivers/vfio-pci/new_id >/dev/null 2>&1 || true
    log_ok "vfio-pci 바인딩: $pci_addr ($vendor_device)"
}

# ── 설정 파일 로드 ──────────────────────────────────────────
load_config() {
    local conf="${1:-stealthvm.conf}"
    [[ -f "$conf" ]] || die "설정 파일 없음: $conf — stealthvm.conf.example 참조"
    # shellcheck source=/dev/null
    source "$conf"
    # When a host-dump-derived hardware manifest is configured, it is the
    # authoritative identity source. The manifest values are applied AFTER the
    # config is sourced so later config defaults cannot silently undo them.
    if declare -F hwprofile_resolve_from_env >/dev/null 2>&1 && [[ -n "${STEALTHVM_HW_PROFILE_JSON:-}" ]]; then
        if [[ -z "${STEALTHVM_HW_PROFILE_MAP:-}" ]]; then
            STEALTHVM_HW_PROFILE_MAP="${STEALTHVM_ROOT:-$(pwd)}/templates/hardware-profile.map.json"
        fi
        hwprofile_resolve_from_env || die "하드웨어 프로필 매니페스트 적용 실패 — STEALTHVM_HW_PROFILE_JSON/MAP과 파일 권한 확인"
    fi
    log_ok "설정 로드: $conf"
}

# ── 다운로드 소스 무결성 검증 (SV-031 / SV-062) ─────────────
# wget 로 받은 커널/QEMU 소스 tarball 을 **압축 해제/사용 전에** pinned
# SHA-256 으로 검증한다. 공급망(MITM/미러 변조) 대비 fail-closed.
#
# Pin 해석 우선순위:
#   1) 호출자가 넘긴 env 오버라이드 (예: STEALTHVM_KERNEL_SHA256,
#      STEALTHVM_QEMU_SHA256) — resolve_pinned_sha256 가 먼저 확인.
#   2) 리포지토리 매니페스트 patches/pinned-sources.sha256
#      (표준 `sha256sum` 포맷: "<64-hex>  <basename>", '#' 주석 허용).
#
# 동작:
#   * pin 있음 + 일치      → log_ok, return 0
#   * pin 있음 + 불일치    → die (하드 실패; **오버라이드로 우회 불가** —
#                            불일치는 진짜 무결성/변조 실패이므로 항상 중단)
#   * pin 없음             → die, 단 STEALTHVM_ALLOW_UNVERIFIED_SRC=1
#                            (프로젝트의 기존 STEALTHVM_ALLOW_* 규약) 이면
#                            log_warn 후 진행
#   * sha256sum 미설치     → die, 단 STEALTHVM_ALLOW_UNVERIFIED_SRC=1 이면 skip
#
# 인자: <file> <expected-hex-or-empty> [label]
verify_source_sha256() {
    local file="$1" expected="${2:-}" label="${3:-$(basename -- "$file")}"
    [[ -f "$file" ]] || die "무결성: 파일 없음: $file"
    if ! command -v sha256sum >/dev/null 2>&1; then
        if [[ "${STEALTHVM_ALLOW_UNVERIFIED_SRC:-0}" == "1" ]]; then
            log_warn "무결성: sha256sum 미설치 — STEALTHVM_ALLOW_UNVERIFIED_SRC=1 로 ${label} 검증 생략"
            return 0
        fi
        die "무결성: sha256sum 미설치 — ${label} 검증 불가 (우회: STEALTHVM_ALLOW_UNVERIFIED_SRC=1)"
    fi
    local actual
    actual=$(sha256sum -- "$file" | awk '{print $1}')
    if [[ -z "$expected" ]]; then
        if [[ "${STEALTHVM_ALLOW_UNVERIFIED_SRC:-0}" == "1" ]]; then
            log_warn "무결성: ${label} 에 pinned SHA-256 없음 (actual=${actual}); STEALTHVM_ALLOW_UNVERIFIED_SRC=1 — 검증 없이 진행"
            return 0
        fi
        die "무결성: ${label} 에 pinned SHA-256 없음. patches/pinned-sources.sha256 에 '${actual}  ${label}' 를 추가하거나 env(예: STEALTHVM_*_SHA256) 로 지정, 또는 STEALTHVM_ALLOW_UNVERIFIED_SRC=1 로 우회"
    fi
    # 대소문자 무시 비교.
    if [[ "${actual,,}" != "${expected,,}" ]]; then
        die "무결성: ${label} SHA-256 불일치 — expected ${expected}, got ${actual} (사용 거부; MITM/미러 변조 의심)"
    fi
    log_ok "무결성: ${label} SHA-256 검증 통과 (${actual})"
}

# basename 에 대한 pinned SHA-256 을 env 오버라이드 또는 리포 매니페스트에서
# 해석한다. hex 를 stdout 으로 출력 (없으면 빈 문자열).
# 인자: <basename> [env-var-name]
resolve_pinned_sha256() {
    local base="$1" envvar="${2:-}" manifest val
    if [[ -n "$envvar" ]]; then
        val="${!envvar:-}"
        [[ -n "$val" ]] && { printf '%s' "$val"; return 0; }
    fi
    # 매니페스트 경로: env 오버라이드 > STEALTHVM_ROOT > common.sh 기준 리포 루트.
    local repo_root
    repo_root="${STEALTHVM_ROOT:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)}"
    manifest="${STEALTHVM_PINNED_SHA256_FILE:-${repo_root}/patches/pinned-sources.sha256}"
    [[ -r "$manifest" ]] || return 0
    # 표준 "sha256  name" 라인; 주석/빈 줄 무시. '*' prefix(바이너리 모드) 제거.
    val=$(awk -v b="$base" '
        /^[[:space:]]*#/ { next }
        NF >= 2 { f=$2; sub(/^\*/,"",f); if (f==b) { print $1; exit } }
    ' "$manifest")
    printf '%s' "$val"
}

# ── 의존성 확인 ─────────────────────────────────────────────
check_command() {
    command -v "$1" &>/dev/null || die "'$1' 미설치 — 먼저 base-setup 모듈 실행"
}

# ── GRUB cmdline 에 파라미터 추가 ───────────────────────────
add_grub_param() {
    # AR-22: the pre-R23 version (a) `grep`'d the WHOLE file so a param merely
    # mentioned in a COMMENT counted as "already present" and was never added to
    # the active line, and (b) its sed only matched the double-quoted
    # GRUB_CMDLINE_LINUX form — single-quoted values or a different key silently
    # produced NO substitution yet still logged success and set GRUB_UPDATED=1.
    # We now target the ACTIVE (non-comment) assignment, support both quote
    # styles, detect duplicates on the active value only, back up first, VERIFY
    # the change landed, and ABORT (die) on a no-change / unrecognized line
    # rather than reporting a false success.
    local param="$1"
    local grub_file="/etc/default/grub"
    local key="${STEALTHVM_GRUB_KEY:-GRUB_CMDLINE_LINUX}"
    [[ -f "$grub_file" ]] || die "GRUB 설정 없음: $grub_file"

    local lineno
    lineno="$(grep -nE "^[[:space:]]*${key}=" "$grub_file" | grep -vE '^[0-9]+:[[:space:]]*#' | tail -1 | cut -d: -f1)"
    [[ -n "$lineno" ]] || die "GRUB: 활성 ${key}= 할당 없음 ($grub_file) — 무변경 중단, 수동 설정 필요 (키 변경: STEALTHVM_GRUB_KEY)"

    local line q val
    line="$(sed -n "${lineno}p" "$grub_file")"
    if   [[ "$line" =~ ^[[:space:]]*${key}=\"(.*)\"[[:space:]]*$ ]]; then q='"'; val="${BASH_REMATCH[1]}"
    elif [[ "$line" =~ ^[[:space:]]*${key}=\'(.*)\'[[:space:]]*$ ]]; then q="'"; val="${BASH_REMATCH[1]}"
    else die "GRUB: ${key} 라인 인용 형식 미인식 (라인 ${lineno}) — 무변경 중단: $line"; fi

    local t
    for t in $val; do
        [[ "$t" == "$param" ]] && { log_info "GRUB: '$param' 이미 존재 (${key})"; return 0; }
    done

    local newval newline
    if [[ -z "$val" ]]; then newval="$param"; else newval="$val $param"; fi
    newline="${key}=${q}${newval}${q}"

    sudo cp -p "$grub_file" "${grub_file}.stealthvm.bak" 2>/dev/null || true
    local tmp; tmp="$(mktemp)"
    awk -v ln="$lineno" -v repl="$newline" 'NR==ln{print repl; next} {print}' "$grub_file" > "$tmp"
    if ! sed -n "${lineno}p" "$tmp" | grep -qF -- "$param"; then
        rm -f "$tmp"
        die "GRUB: '$param' 적용 실패 (라인 ${lineno}) — 무변경 중단"
    fi
    sudo cp "$tmp" "$grub_file"; rm -f "$tmp"
    log_ok "GRUB 파라미터 추가: $param (${key}, 라인 ${lineno})"
    GRUB_UPDATED=1
}

update_grub() {
    if [[ "${GRUB_UPDATED:-0}" -eq 1 ]]; then
        case "$DISTRO" in
            arch)   sudo grub-mkconfig -o /boot/grub/grub.cfg ;;
            debian) sudo update-grub ;;
            fedora) sudo grub2-mkconfig -o /boot/grub2/grub.cfg ;;
            suse)   sudo grub2-mkconfig -o /boot/grub2/grub.cfg ;;
        esac
        log_ok "GRUB 설정 갱신 완료"
    fi
}

# ── UUID 생성 ───────────────────────────────────────────────
gen_uuid() { cat /proc/sys/kernel/random/uuid; }

gen_serial() {
    head -c 8 /dev/urandom | xxd -p | tr '[:lower:]' '[:upper:]'
}

gen_mac() {
    # 실제 하드웨어 OUI 사용 (Intel: 00:1B:21, Realtek: 00:E0:4C 등)
    local oui="${1:-00:1B:21}"
    printf '%s:%02X:%02X:%02X\n' "$oui" $((RANDOM%256)) $((RANDOM%256)) $((RANDOM%256))
}

# =============================================================================
# R13 C1 — missing helpers (log_module_start / log_module_end / require_cmd)
# =============================================================================
#
# These three helpers are called by modules/16-timing-hardening.sh and
# modules/18-iommu-acpi.sh (both source lib/common.sh) but were never
# defined here, so those modules would die with "command not found" the
# moment they were run. R13 C1 restores the helpers without touching any
# pre-existing function above. Semantics:
#
#   log_module_start NAME [DESCRIPTION...]
#       Emit a colored "▶ START: NAME [— DESCRIPTION]" banner and record a
#       per-module start timestamp (from $SECONDS) into a shell variable
#       named _STEALTHVM_MODULE_START_<SAFE_NAME>, so log_module_end can
#       report elapsed seconds. NAME is sanitized to [A-Za-z0-9_] for the
#       variable name (module names like "16-timing-hardening" are fine).
#       Calling start twice for the same NAME resets the clock.
#
#   log_module_end NAME
#       Emit a colored "✔ END: NAME (Ns)" banner. If log_module_start was
#       not called for this NAME, N is reported as 0 rather than failing —
#       modules may legitimately call end from a trap even when start did
#       not run (e.g. early-exit path).
#
#   require_cmd CMD [CMD...]
#       Variadic. Verifies every argument is on PATH. On failure, logs the
#       full list of missing commands via log_err and exits 127 (POSIX
#       "command not found"). This matches the actual call sites:
#           require_cmd cpuid awk sed install mktemp sha256sum   (m16)
#       The task brief suggested a `CMD [PKG]` signature, but every real
#       caller passes a list of commands, so variadic is the correct shape.

log_module_start() {
    local name="${1:-unknown}"
    shift || true
    local desc="${*:-}"
    local safe
    safe=$(printf '%s' "${name}" | tr -c 'A-Za-z0-9_' '_')
    # Record start time in a NAME-scoped variable so nested modules don't
    # clobber each other.
    printf -v "_STEALTHVM_MODULE_START_${safe}" '%s' "${SECONDS}"
    if [[ -n "${desc}" ]]; then
        echo -e "\n${BOLD}${CYAN}▶ START: ${name}${NC} — ${desc}"
    else
        echo -e "\n${BOLD}${CYAN}▶ START: ${name}${NC}"
    fi
}

log_module_end() {
    local name="${1:-unknown}"
    local safe
    safe=$(printf '%s' "${name}" | tr -c 'A-Za-z0-9_' '_')
    local var="_STEALTHVM_MODULE_START_${safe}"
    local start="${!var:-}"
    local elapsed=0
    if [[ "${start}" =~ ^[0-9]+$ ]]; then
        elapsed=$(( SECONDS - start ))
    fi
    echo -e "${GREEN}✔ END: ${name} (${elapsed}s)${NC}"
}

require_cmd() {
    local cmd
    local -a miss=()
    for cmd in "$@"; do
        command -v "${cmd}" >/dev/null 2>&1 || miss+=("${cmd}")
    done
    if (( ${#miss[@]} > 0 )); then
        log_err "missing required command(s): ${miss[*]}"
        exit 127
    fi
}

# =============================================================================
# R14 M24 — profile-env schema (optional source)
# =============================================================================
#
# lib/profile-env.sh holds the canonical (STEALTHVM_PROFILE_NAME <->
# STEALTHVM_PROFILE_INT) encoding (R10 schema) and declares — in its header
# — that it is sourced by lib/common.sh. That claim was false until R14;
# this block makes it true so any module that already pulls in lib/common.sh
# automatically gets the stealthvm_profile_* helpers.
#
# The sourcing is guarded by a file-exists test so builds that strip
# profile-env.sh (older bundles, minimal installs) still work, and
# profile-env.sh itself is idempotent (guarded by _STEALTHVM_PROFILE_ENV_LOADED)
# so a module that also sources it directly (00-profile-env, 32-hv-nested,
# 33-amd-smbios) incurs no re-load cost. Placed at the end of this file so
# every helper above is defined before profile-env.sh gets a chance to call
# anything.
_stealthvm_common_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# AR-03: identity persistence helpers (sv_persist_id / sv_gen_*). Sourced here
# so every installer entry point and module has them available BEFORE it sources
# stealthvm.conf, which uses them to pin VM_NAME / SMBIOS UUID / serials once.
if [[ -r "${_stealthvm_common_dir}/identity.sh" ]]; then
    # shellcheck source=identity.sh
    . "${_stealthvm_common_dir}/identity.sh"
fi
if [[ -r "${_stealthvm_common_dir}/profile-env.sh" ]]; then
    # shellcheck source=profile-env.sh
    . "${_stealthvm_common_dir}/profile-env.sh"
fi
# TSX_CTRL <-> guest CPUID (RTM/HLE) policy resolver. Same exists-guard +
# idempotent-source contract as profile-env.sh, so modules 06/28/29 (and any
# future consumer) get the stealthvm_tsx_* helpers for free.
if [[ -r "${_stealthvm_common_dir}/tsx-policy.sh" ]]; then
    # shellcheck source=tsx-policy.sh
    . "${_stealthvm_common_dir}/tsx-policy.sh"
fi
unset _stealthvm_common_dir
