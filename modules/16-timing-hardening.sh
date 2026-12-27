#!/usr/bin/env bash
# modules/16-timing-hardening.sh
# R6.1 D1 - TSC / LAPIC / HPET coherence hardening.
#
# Unchanged from R6: no blockers were filed against this module.
# Produces /opt/stealthvm/tsc-env and /opt/stealthvm/tsc-adjust.env which
# modules 06 and 17 both consume as the single authority for host TSC rate.
#
# Depends on: lib/common.sh, STEALTHVM_SEED (R5 module 14), CPUID_BRAND
# (module 11).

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

# SV-007: honor operator CPUID_BRAND / STEALTHVM_SEED / timing knobs from
# stealthvm.conf when run standalone (install.sh exports the conf for the
# menu path; a direct `bash modules/16-*.sh` must load it itself). Absence
# is tolerated so a fresh checkout still parses/dry-runs.
STEALTHVM_ROOT="${STEALTHVM_ROOT:-$(cd "${SCRIPT_DIR}/.." && pwd)}"
STEALTHVM_CONF="${STEALTHVM_CONF:-${STEALTHVM_ROOT}/stealthvm.conf}"
if [[ -r "${STEALTHVM_CONF}" ]]; then
    # shellcheck disable=SC1090
    . "${STEALTHVM_CONF}"
fi

: "${STEALTHVM_PREFIX:=/opt/stealthvm}"
: "${TSC_ENV_FILE:=${STEALTHVM_PREFIX}/tsc-env}"
: "${TSC_ADJUST_ENV_FILE:=${STEALTHVM_PREFIX}/tsc-adjust.env}"
: "${TSC_TOLERANCE_PPM:=10}"
: "${TIMING_FORCE_HPET:=auto}"
: "${VM_SOCKETS:=1}"
: "${CPUID_BRAND:?CPUID_BRAND must be set by module 11 or stealthvm.conf}"
: "${STEALTHVM_SEED:?STEALTHVM_SEED must be set in stealthvm.conf (operator-provided; no module auto-generates it) -- AR-15}"

log_module_start "16-timing-hardening" "TSC / LAPIC / HPET coherence"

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
    local eax ebx ecx mhz
    eax=$(cpuid_reg 0x15 eax || true); eax="${eax:-0}"
    ebx=$(cpuid_reg 0x15 ebx || true); ebx="${ebx:-0}"
    ecx=$(cpuid_reg 0x15 ecx || true); ecx="${ecx:-0}"
    if (( eax > 0 && ebx > 0 && ecx > 0 )); then
        echo $(( ecx * ebx / eax ))
        return 0
    fi
    mhz=$(cpuid_reg 0x16 eax || true); mhz="${mhz:-0}"
    mhz=$(( mhz & 0xFFFF ))
    if (( mhz > 0 )); then
        warn "16-timing: CPUID 0x15 incomplete; using 0x16.EAX=${mhz} MHz"
        echo $(( mhz * 1000000 ))
        return 0
    fi
    local proc_mhz
    proc_mhz=$(awk -F: '/^cpu MHz/ {gsub(/[[:space:]]/,"",$2); print $2; exit}' /proc/cpuinfo)
    if [[ -n "${proc_mhz}" ]]; then
        warn "16-timing: CPUID 0x15/0x16 unreadable; falling back to /proc/cpuinfo=${proc_mhz} MHz (UNSTABLE)"
        awk -v m="${proc_mhz}" 'BEGIN { printf "%d\n", m * 1e6 }'
        return 0
    fi
    die "16-timing: cannot derive host TSC frequency" 3
}

brand_advertised_hz() {
    local brand="$1" ghz
    ghz=$(printf '%s' "${brand}" \
          | sed -n 's/.*@[[:space:]]*\([0-9]\+\(\.[0-9]\+\)\?\)[[:space:]]*GHz.*/\1/p')
    [[ -z "${ghz}" ]] && die "16-timing: cannot parse frequency from CPUID_BRAND='${brand}'" 4
    awk -v g="${ghz}" 'BEGIN { printf "%d\n", g * 1e9 }'
}

ppm_abs_delta() {
    local host="$1" brand="$2" d
    d=$(( (brand - host) * 1000000 / host ))
    echo "${d#-}"
}

host_arat_bit() {
    local eax
    eax=$(cpuid_reg 0x6 eax || true); eax="${eax:-0}"
    echo $(( (eax >> 2) & 1 ))
}

tsc_adjust_seed() {
    local socket_idx="$1" hex v
    hex=$(printf '%s|tsc_adjust|%d' "${STEALTHVM_SEED}" "${socket_idx}" \
          | sha256sum | awk '{print $1}')
    v=$(( 16#${hex:0:8} ))
    echo $(( 1024 + v % (16384 - 1024) ))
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
    local host_hz brand_hz delta arat_bit hpet_present

    host_hz=$(derive_host_tsc_hz)
    brand_hz=$(brand_advertised_hz "${CPUID_BRAND}")
    delta=$(ppm_abs_delta "${host_hz}" "${brand_hz}")

    log "16-timing: host_tsc=${host_hz} Hz brand_tsc=${brand_hz} Hz delta=${delta} ppm (tol=${TSC_TOLERANCE_PPM})"
    (( delta > TSC_TOLERANCE_PPM )) && \
        die "16-timing: CPUID_BRAND advertises ${brand_hz} Hz but host TSC is ${host_hz} Hz (${delta} ppm > ${TSC_TOLERANCE_PPM})." 2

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

    # AR-19: this file is built with a real heredoc (genuine newlines); it has
    # exactly four assignments, so require them on read-back.
    write_env_atomic "${TSC_ENV_FILE}" "$(cat <<EOF
# Generated by modules/16-timing-hardening.sh @ $(date -u +%Y-%m-%dT%H:%M:%SZ)
HOST_TSC_HZ=${host_hz}
HOST_TSC_KHZ=$(( host_hz / 1000 ))
HPET_PRESENT=${hpet_present}
ARAT_PRESENT=${arat_bit}
EOF
)" 4
    log "16-timing: wrote ${TSC_ENV_FILE}"

    # AR-19: serialize per-socket offsets with REAL newlines. $(printf '...\n')
    # strips the trailing newline in command substitution, so the newline is
    # appended OUTSIDE the substitution via $'\n'; the header likewise uses a
    # real newline, not a literal backslash-n. One assignment per socket is
    # then verified on read-back by write_env_atomic.
    local body i v
    body="# per-socket TSC_ADJUST offsets, sha256(STEALTHVM_SEED|tsc_adjust|idx)"$'\n'
    for (( i = 0; i < VM_SOCKETS; i++ )); do
        if (( i == 0 )); then v=0; else v=$(tsc_adjust_seed "${i}"); fi
        body+="$(printf 'TSC_ADJUST_SOCKET_%d=%d' "${i}" "${v}")"$'\n'
    done
    write_env_atomic "${TSC_ADJUST_ENV_FILE}" "${body}" "${VM_SOCKETS}"
    log "16-timing: wrote ${TSC_ADJUST_ENV_FILE} for ${VM_SOCKETS} socket(s)"
}

main "$@"

log_module_end "16-timing-hardening"
