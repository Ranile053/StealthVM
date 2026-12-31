#!/usr/bin/env bash
# modules/16-timing-hardening.sh
# R6.1 D1 - TSC / LAPIC / HPET coherence hardening.
#
# Unchanged from R6 except the R23 tsc-adjust.env removal and the TSC gate below.
# Produces /opt/stealthvm/tsc-env, which modules 06 and 17 consume as the single
# authority for host TSC rate.
#
# TSC gate: abort when CPUID_TSC_FREQ (the TSC rate configured for the guest) is
# more than TSC_TOLERANCE_PPM away from the host TSC. CPUID_BRAND is no substitute
# for it: an i7-11800H says "@ 2.30GHz" but its TSC runs at 2304000000 Hz.
# HOST_TSC_HZ is always derived from the host, never copied from the config.
#
# R23: the former /opt/stealthvm/tsc-adjust.env per-socket IA32_TSC_ADJUST seed
# output was removed. Its only intended consumer, patches/kvm/
# tsc-adjust-multisocket.patch, was dead: no install path ever fed the seeds to
# the kvm.ko module param stealthvm_tsc_adjust_socket, and the patch itself has
# been dropped. Upstream TSC_ADJUST is already architecturally faithful -- a
# guest WRMSR adjusts the TSC offset and RDMSR returns the written value; a
# single-socket KVM guest reads 0. See patches/kvm/README.md.
#
# Depends on: lib/common.sh, STEALTHVM_SEED (R5 module 14), CPUID_TSC_FREQ
# (stealthvm.conf, optional).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
source "${SCRIPT_DIR}/../lib/common.sh"

# SV-007: lib/common.sh exposes log_info/log_warn (not bare log/warn), but
# this module calls log()/warn() in its always-executed main path (e.g. the
# host_tsc banner at the top of main()). Without these aliases the module
# aborts on EVERY run with "log: command not found" before /opt/stealthvm/
# tsc-env is written, which then cascades into module 17 and the option-g/l
# stacks. Define the same local aliases that modules/00-profile-env.sh and
# modules/18-iommu-acpi.sh already use.
log()  { log_info "$*"; }
warn() { log_warn "$*"; }
# F-07: honor an optional exit-code argument, matching modules 17/19/21.
# common.sh's die() does `log_err "$@"; exit 1`, so `die "msg" 3` logged the
# bare "3" as part of the message AND always exited 1 -- the intended exit
# codes 3 (CPUID 0x15 incomplete) and 5 (refusing to publish) were lost. Log
# only the message ($1); use $2 (default 1) as the exit status.
die() { log_err "$1"; exit "${2:-1}"; }

# SV-007: honor operator CPUID_TSC_FREQ / STEALTHVM_SEED / timing knobs from
# stealthvm.conf when run standalone (install.sh exports the conf for the
# menu path; a direct `bash modules/16-*.sh` must load it itself). Absence
# is tolerated so a fresh checkout still parses/dry-runs.
STEALTHVM_ROOT="${STEALTHVM_ROOT:-$(cd "${SCRIPT_DIR}/.." && pwd)}"
STEALTHVM_CONF="${STEALTHVM_CONF:-${STEALTHVM_ROOT}/stealthvm.conf}"
if [[ -r "${STEALTHVM_CONF}" ]]; then
    # shellcheck disable=SC1090
    . "${STEALTHVM_CONF}"
    # Same order as load_config: the conf.d fragments come after stealthvm.conf.
    stealthvm_load_conf_d
fi

: "${STEALTHVM_PREFIX:=/opt/stealthvm}"
: "${TSC_ENV_FILE:=${STEALTHVM_PREFIX}/tsc-env}"
: "${TSC_TOLERANCE_PPM:=10}"
: "${TIMING_FORCE_HPET:=auto}"
: "${VM_SOCKETS:=1}"
: "${STEALTHVM_SEED:?STEALTHVM_SEED must be set in stealthvm.conf (operator-provided; no module auto-generates it) -- AR-15}"

log_module_start "16-timing-hardening" "TSC / LAPIC / HPET coherence"

if ! command -v cpuid >/dev/null 2>&1; then
    log_err "cpuid 명령이 없습니다 — Arch AUR의 cpuid 패키지를 설치하세요 (yay -S cpuid)."
    log_err "공식 msr-tools의 cpuid는 CPUID 0x15를 읽지 못하며 AUR cpuid와 함께 설치할 수도 없습니다. docs/host-timing-prerequisites.md 참고."
    exit 127
fi
require_cmd cpuid awk sed install mktemp sha256sum

cpuid_reg() {
    local leaf="$1" reg="$2"
    cpuid -1 -l "${leaf}" -r 2>/dev/null \
      | awk -v want="${reg}" '
            /^[[:space:]]*0x[0-9a-fA-F]+[[:space:]]+0x/ {
                for (i = 1; i <= NF; i++) {
                    n = split($i, kv, "=")
                    if (n == 2 && kv[1] == want) {
                        printf("%d\n", strtonum(kv[2]))
                        exit 0
                    }
                }
            }
            END { exit 0 }
        '
}

derive_host_tsc_hz() {
    local eax ebx ecx
    eax=$(cpuid_reg 0x15 eax || true); eax="${eax:-0}"
    ebx=$(cpuid_reg 0x15 ebx || true); ebx="${ebx:-0}"
    ecx=$(cpuid_reg 0x15 ecx || true); ecx="${ecx:-0}"
    if (( eax > 0 && ebx > 0 && ecx > 0 )); then
        echo $(( ecx * ebx / eax ))
        return 0
    fi
    die "16-timing: CPUID 0x15 incomplete — base clock and cpu MHz are not TSC evidence" 3
}

# Absolute difference in ppm of the host rate, rounded up so that a fraction past
# the tolerance (10.4 ppm against a limit of 10) is not truncated into it.
ppm_abs_delta() {
    local host="$1" cfg="$2" d
    d=$(( cfg - host ))
    d="${d#-}"
    echo $(( (d * 1000000 + host - 1) / host ))
}

# Compare CPUID_TSC_FREQ with the host TSC. Unset or empty means there is no
# configured rate to compare, so warn and skip instead of assuming one.
check_configured_tsc() {
    local host="$1" cfg="${CPUID_TSC_FREQ:-}" delta
    if [[ -z "${cfg}" ]]; then
        warn "16-timing: CPUID_TSC_FREQ is not set; skipping the configured-vs-host TSC check (host_tsc=${host} Hz)"
        return 0
    fi
    # At most 12 digits, which keeps ppm_abs_delta inside 64-bit arithmetic.
    [[ "${cfg}" =~ ^[1-9][0-9]{0,11}$ ]] \
        || die "16-timing: CPUID_TSC_FREQ='${cfg}' must be a positive integer in Hz, e.g. 2304000000"
    # (( )) evaluates a malformed tolerance as false, which would pass any mismatch.
    [[ "${TSC_TOLERANCE_PPM}" =~ ^(0|[1-9][0-9]*)$ ]] \
        || die "16-timing: TSC_TOLERANCE_PPM='${TSC_TOLERANCE_PPM}' must be a whole number of ppm"

    delta=$(ppm_abs_delta "${host}" "${cfg}")
    log "16-timing: host_tsc=${host} Hz configured_tsc=${cfg} Hz delta=${delta} ppm (tol=${TSC_TOLERANCE_PPM})"
    if (( delta > TSC_TOLERANCE_PPM )); then
        die "16-timing: CPUID_TSC_FREQ=${cfg} Hz does not match the host TSC of ${host} Hz (${delta} ppm > ${TSC_TOLERANCE_PPM} ppm); check CPUID_TSC_FREQ in stealthvm.conf"
    fi
}

host_arat_bit() {
    local eax
    eax=$(cpuid_reg 0x6 eax || true); eax="${eax:-0}"
    echo $(( (eax >> 2) & 1 ))
}

write_env_atomic() {
    # AR-19: before publishing, round-trip the file we just wrote and count the
    # real KEY=VALUE assignments in it. The previous version logged success even
    # when the generated body contained zero readable assignments (see main()),
    # so callers pass the number of assignments they expect and an empty or
    # comment-only file is rejected instead of silently installed.
    local dst="$1" body="$2" min_keys="${3:-1}" tmp got
    (( min_keys < 1 )) && min_keys=1
    install -d -m 0755 "$(dirname "${dst}")"
    tmp=$(mktemp "${dst}.XXXXXX")
    printf '%s' "${body}" >"${tmp}"
    chmod 0644 "${tmp}"
    got=$(grep -cE '^[A-Za-z_][A-Za-z0-9_]*=' "${tmp}" || true)
    if (( got < min_keys )); then
        rm -f "${tmp}"
        die "16-timing: refusing to publish ${dst}: expected >=${min_keys} assignment(s) but the generated body has ${got} (empty/comment-only)." 5
    fi
    mv "${tmp}" "${dst}"
}

main() {
    local host_hz arat_bit hpet_present

    host_hz=$(derive_host_tsc_hz)
    check_configured_tsc "${host_hz}"

    arat_bit=$(host_arat_bit)
    case "${TIMING_FORCE_HPET}" in
        yes) hpet_present="yes" ;;
        no)  hpet_present="no"  ;;
        auto|*)
            if (( arat_bit == 1 )); then hpet_present="no"
            else hpet_present="yes"
                warn "16-timing: host ARAT=0; keeping HPET present (ARAT=0+HPET-absent is bare-metal-impossible)"
            fi ;;
    esac

    local boot_id
    boot_id="$(cat /proc/sys/kernel/random/boot_id)" || die "TSC boot ID unavailable"
    [[ -n "$boot_id" ]] || die "TSC boot ID empty"
    write_env_atomic "${TSC_ENV_FILE}" "$(cat <<EOF
# Generated by modules/16-timing-hardening.sh @ $(date -u +%Y-%m-%dT%H:%M:%SZ)
TSC_BOOT_ID=${boot_id}
TSC_RECORDED_AT=$(date +%s)
TSC_SOURCE=cpuid15
TSC_CONFIG_HZ=${CPUID_TSC_FREQ:-}
TSC_LIMIT_PPM=${TSC_TOLERANCE_PPM}
HOST_TSC_HZ=${host_hz}
HOST_TSC_KHZ=$(( host_hz / 1000 ))
HPET_PRESENT=${hpet_present}
ARAT_PRESENT=${arat_bit}
EOF
)" 9
    log "16-timing: wrote ${TSC_ENV_FILE}"
}

main "$@"

log_module_end "16-timing-hardening"
