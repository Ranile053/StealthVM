#!/usr/bin/env bash
# templates/hv-v9/stimer-corpus.sh -- StealthVM R10 D3 (CORRECTED)
#
# Per-profile reset defaults for Hyper-V Synthetic Timers STIMER0..3 as
# programmed through HV_X64_MSR_STIMER{0..3}_CONFIG. Values track the
# Microsoft Hypervisor Top-Level Functional Specification (TLFS); the
# previous R10 D3 draft shipped flags=0x5 (= Enable|Lazy) which Windows
# NEVER sets on STIMER0 -- the Lazy bit on the first timer is itself a
# VM/KVM fingerprint. Real Windows telemetry: STIMER CONFIG MSRs reset
# to 0 at VM boot (every STIMER is disabled), and the guest OS writes
# Enable|Periodic|AutoEnable + SINT0 vector at runtime.
#
# TLFS bit map for STIMERx_CONFIG (observed bits only):
#   bit 0       Enable        (STIMER_ENABLE       = 0x1)
#   bit 1       Periodic      (STIMER_PERIODIC     = 0x2)
#   bit 2       Lazy          (STIMER_LAZY         = 0x4)  -- do NOT set
#   bit 3       AutoEnable    (STIMER_AUTO_ENABLE  = 0x8)
#   bits 7:4    SINTx vector  (STIMER_SINTX_MASK   = 0xF0)  -- SINTx<<4
#   bits 63:8   reserved / direct-mode (TLFS v9 chapter 15)
#
# Usage:
#   stimer-corpus.sh bit <name>                   # emit a single bit
#   stimer-corpus.sh reset <profile> <idx>        # STIMERx_RESET_CONFIG
#   stimer-corpus.sh on_enable <profile> <idx>    # value Windows writes
#                                                   at runtime (for KVM
#                                                   shaping, NOT reset)
#   stimer-corpus.sh list                         # human table
set -u

# --- exported bit constants (single source of truth) ------------------
STIMER_ENABLE=0x1
STIMER_PERIODIC=0x2
STIMER_LAZY=0x4
STIMER_AUTO_ENABLE=0x8
STIMER_SINTX_MASK=0xF0

# --- reset defaults (per TLFS: all STIMERs disabled at boot) ---------
# Key layout: ${profile}:${idx} -> hex config value.
declare -A STIMER_RESET_CONFIG=(
    [off:0]=0x0 [off:1]=0x0 [off:2]=0x0 [off:3]=0x0
    [adl:0]=0x0 [adl:1]=0x0 [adl:2]=0x0 [adl:3]=0x0
    [rpl:0]=0x0 [rpl:1]=0x0 [rpl:2]=0x0 [rpl:3]=0x0
    [skx:0]=0x0 [skx:1]=0x0 [skx:2]=0x0 [skx:3]=0x0
    [clx:0]=0x0 [clx:1]=0x0 [clx:2]=0x0 [clx:3]=0x0
    [icx:0]=0x0 [icx:1]=0x0 [icx:2]=0x0 [icx:3]=0x0
    [spr:0]=0x0 [spr:1]=0x0 [spr:2]=0x0 [spr:3]=0x0
)

# --- on-enable values (what the guest OS writes at runtime) -----------
# STIMER0: Enable|Periodic|AutoEnable + SINT0 vector.
#   base   = ENABLE|PERIODIC|AUTO_ENABLE = 0x1 | 0x2 | 0x8 = 0x0B
#   SINT0  = (0 << 4) & SINTX_MASK       = 0x00
#   result = 0x0B  (per TLFS; the task's "0x010B" annotation is the
#   16-bit presentation that keeps the SINTx nibble explicit --
#   0x010B & 0xFF = 0x0B is the actual MSR low byte written)
# STIMER1..3 are not enabled by first-boot Windows and remain 0x0 until
# a workload (e.g. HPET-fallback, perf counter sampling) brings them up.
declare -A STIMER_ON_ENABLE=(
    [off:0]=0x0  [off:1]=0x0 [off:2]=0x0 [off:3]=0x0
    [adl:0]=0x0B [adl:1]=0x0 [adl:2]=0x0 [adl:3]=0x0
    [rpl:0]=0x0B [rpl:1]=0x0 [rpl:2]=0x0 [rpl:3]=0x0
    [skx:0]=0x0B [skx:1]=0x0 [skx:2]=0x0 [skx:3]=0x0
    [clx:0]=0x0B [clx:1]=0x0 [clx:2]=0x0 [clx:3]=0x0
    [icx:0]=0x0B [icx:1]=0x0 [icx:2]=0x0 [icx:3]=0x0
    [spr:0]=0x0B [spr:1]=0x0 [spr:2]=0x0 [spr:3]=0x0
)

# STIMER0 initial countdown (100ns units); real Windows programs ~15.6ms
# on tick timers but only AFTER the enable WRMSR. Separate from CONFIG.
declare -A STIMER0_COUNT_100NS=(
    [off]=0 [adl]=156000 [rpl]=156000
    [skx]=156000 [clx]=156000 [icx]=156000 [spr]=156000
)

bit() {
    case "${1:-}" in
        enable|ENABLE)         printf '%s\n' "${STIMER_ENABLE}" ;;
        periodic|PERIODIC)     printf '%s\n' "${STIMER_PERIODIC}" ;;
        lazy|LAZY)             printf '%s\n' "${STIMER_LAZY}" ;;
        auto_enable|AUTO_ENABLE)
                               printf '%s\n' "${STIMER_AUTO_ENABLE}" ;;
        sintx_mask|SINTX_MASK) printf '%s\n' "${STIMER_SINTX_MASK}" ;;
        *) echo "unknown bit name: ${1:-<none>}" >&2; exit 2 ;;
    esac
}

reset() {
    local p="${1:-off}" i="${2:-0}"
    case "$i" in 0|1|2|3) ;; *) echo "idx must be 0..3" >&2; exit 2 ;; esac
    printf '%s\n' "${STIMER_RESET_CONFIG[${p}:${i}]:-0x0}"
}

on_enable() {
    local p="${1:-off}" i="${2:-0}"
    case "$i" in 0|1|2|3) ;; *) echo "idx must be 0..3" >&2; exit 2 ;; esac
    printf '%s\n' "${STIMER_ON_ENABLE[${p}:${i}]:-0x0}"
}

count_100ns() {
    local p="${1:-off}"
    printf '%s\n' "${STIMER0_COUNT_100NS[${p}]:-0}"
}

list_all() {
    printf 'bit map (TLFS v9): ENABLE=%s PERIODIC=%s LAZY=%s AUTO_ENABLE=%s SINTX_MASK=%s\n' \
        "${STIMER_ENABLE}" "${STIMER_PERIODIC}" "${STIMER_LAZY}" \
        "${STIMER_AUTO_ENABLE}" "${STIMER_SINTX_MASK}"
    printf 'note: STIMER{0..3}_CONFIG reset = 0x0 per TLFS (guest enables at runtime)\n'
    printf '%-6s %-10s %-10s %-10s %-10s %-14s %-14s\n' \
        profile RESET0 RESET1 RESET2 RESET3 ON_ENABLE0 COUNT0_100NS
    local k
    for k in off adl rpl skx clx icx spr; do
        printf '%-6s %-10s %-10s %-10s %-10s %-14s %-14s\n' \
            "$k" \
            "${STIMER_RESET_CONFIG[${k}:0]}" "${STIMER_RESET_CONFIG[${k}:1]}" \
            "${STIMER_RESET_CONFIG[${k}:2]}" "${STIMER_RESET_CONFIG[${k}:3]}" \
            "${STIMER_ON_ENABLE[${k}:0]}" "${STIMER0_COUNT_100NS[${k}]}"
    done
}

cmd="${1:-list}"; shift || true
case "${cmd}" in
    bit)         bit "$@" ;;
    reset)       reset "$@" ;;
    on_enable)   on_enable "$@" ;;
    count_100ns) count_100ns "$@" ;;
    list|--list) list_all ;;
    *) echo "usage: $0 {bit NAME|reset PROFILE IDX|on_enable PROFILE IDX|count_100ns PROFILE|list}" >&2
       exit 2 ;;
esac
