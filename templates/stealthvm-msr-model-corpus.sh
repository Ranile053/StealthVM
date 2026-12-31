#!/usr/bin/env bash
# templates/stealthvm-msr-model-corpus.sh
# StealthVM R8.1 D4 -- model-conditional MSR allowlist lookup.
#
# Sourced by modules/24-msr-model-select.sh to resolve
# STEALTHVM_MSR_MODEL -> {model_id, platform_id_msr, ucode_rev, power_unit,
# temperature_target, turbo_ratio_limit, perf_capabilities, rapl_pl}.
#
# Model IDs match kvm.ko's stealthvm_msr_model module param:
#   0 = auto (resolved at module init via native_cpuid)
#   1 = SKX / CLX  (Skylake-SP / Cascade Lake-SP)
#   2 = ICX        (Ice Lake-SP)
#   3 = ADL / RPL  (Alder Lake-S / Raptor Lake-S)
#   4 = SPR        (Sapphire Rapids-SP)
#   5 = generic-CFL (Coffee Lake-R fallback)

set -u

stealthvm_msr_model_resolve() {
    local brand="${1:-}"
    brand="${brand^^}"
    case "${brand}" in
        # SV-065: the ICX glob *XEON*PLATINUM*83*8* is MORE specific than the
        # SKX glob *XEON*PLATINUM*83*; in a case the first match wins, so ICX
        # Platinum 83x8 parts must be tested before SKX or they resolve to SKX.
        *XEON*PLATINUM*83*8*|*XEON*GOLD*63*3*|*XEON*SILVER*43*)    printf '2\n' ;;  # ICX (most-specific first)
        *XEON*PLATINUM*83*|*XEON*GOLD*62*|*XEON*SILVER*42*)       printf '1\n' ;;  # SKX
        *XEON*PLATINUM*82*|*XEON*GOLD*52*|*XEON*SILVER*52*)       printf '1\n' ;;  # CLX
        *12900*|*13900*|*12700*|*13700*|*12600*|*13600*)           printf '3\n' ;;  # ADL/RPL
        *XEON*PLATINUM*84*|*XEON*GOLD*64*|*XEON*SILVER*44*)       printf '4\n' ;;  # SPR
        *9900*|*9700*|*9600*|*8700*|*8600*|*10900*|*10700*|*11900*) printf '5\n' ;; # CFL-R + CML/RKL
        *)                                                        printf '5\n' ;;
    esac
}

stealthvm_msr_model_name() {
    case "${1:-0}" in
        1) printf 'SKX/CLX\n' ;;
        2) printf 'ICX\n' ;;
        3) printf 'ADL/RPL\n' ;;
        4) printf 'SPR\n' ;;
        5) printf 'generic-CFL\n' ;;
        *) printf 'auto\n' ;;
    esac
}

# Return space-separated hex MSR numbers (0x...) that the shaping should
# ADD to the base 12-MSR floor for a given model.
stealthvm_msr_model_allowlist_extra() {
    case "${1:-5}" in
        1) printf '0x606 0x610 0x611 0x619 0x614\n' ;;                                    # SKX/CLX
        2) printf '0x606 0x610 0x611 0x619 0x658 0x659 0x65A 0x65B\n' ;;                   # ICX
        3) printf '0x606 0x610 0x619 0x64D 0x640 0x641 0x642 0x645 0x64E 0x6B0 0x6B1\n' ;; # ADL/RPL
        4) printf '0x606 0x610 0x611 0x619 0x658 0x659 0x65A 0x65B 0x1AE 0x1AD\n' ;;       # SPR
        5|*) printf '0x606 0x610 0x611 0x619 0x614 0x64D\n' ;;                             # generic-CFL
    esac
}

stealthvm_msr_model_ucode_rev() {
    case "${1:-5}" in
        1) printf '0x02006F05\n' ;;
        2) printf '0x0D0003E7\n' ;;
        3) printf '0x0000012C\n' ;;
        4) printf '0x2B0005C0\n' ;;
        5|*) printf '0x000000F0\n' ;;
    esac
}

stealthvm_msr_model_power_unit() {
    # MSR_RAPL_POWER_UNIT (0x606).
    case "${1:-5}" in
        1|2|4) printf '0x000A1003\n' ;;  # Xeon-SP: energy 15.3 uJ
        3|5|*) printf '0x000A0E03\n' ;;  # client: energy 61 uJ
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    cmd="${1:-}"; shift || true
    case "${cmd}" in
        resolve)      stealthvm_msr_model_resolve     "$@" ;;
        name)         stealthvm_msr_model_name        "$@" ;;
        allowlist)    stealthvm_msr_model_allowlist_extra "$@" ;;
        ucode-rev)    stealthvm_msr_model_ucode_rev   "$@" ;;
        power-unit)   stealthvm_msr_model_power_unit  "$@" ;;
        *) printf 'usage: %s {resolve|name|allowlist|ucode-rev|power-unit} ARG\n' "$0" >&2; exit 2 ;;
    esac
fi
