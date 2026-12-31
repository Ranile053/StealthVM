#!/usr/bin/env bash
# templates/sidechan/procbased-ctls2-corpus.sh -- StealthVM R9.1 D1
#
# Operator-only companion to patches/kvm/nested-vmx-msr-mask.patch.
# Documents per-profile IA32_VMX_PROCBASED_CTLS2 (MSR 0x48B)
# secondary_ctls_high disposition. The kernel-side resolver
# stealthvm_nested_procbased_ctls2_clear_mask() is authoritative.
#
# Clear = bit force-off on guest RDMSR.
# Preserve = bit passes through from host-derived caps.

set -euo pipefail

# Bit map (Intel SDM Vol 3C Appendix A.3.3):
#   bit 11  RDRAND_EXITING         Ivy Bridge+        PRESERVED (all)
#   bit 16  RDSEED_EXITING         Broadwell+         PRESERVED (all)
#   bit 25  USE_TSC_SCALING        Broadwell+         PRESERVED (all)
#   bit 30  BUS_LOCK_DETECTION     SPR-srv / ADL-cli  variable
#   bit 31  NOTIFY_VM_EXITING      GNR-srv / MTL-cli  variable

declare -A CLEAR_MASK=(
    # ADL: post-SPR client, pre-MTR. Preserve bit 30; clear bit 31.
    [adl]='0x80000000'
    # SKX/CLX: pre-SPR server. Clear both bit 30 and bit 31.
    [skx]='0xC0000000'
    # ICX: pre-SPR server. Clear both bit 30 and bit 31.
    [icx]='0xC0000000'
)

print_profile() {
    local name="$1" raw="${CLEAR_MASK[$1]:-}"
    [[ -n "${raw}" ]] || { printf 'unknown profile: %s\n' "${name}" >&2; return 1; }
    printf '%s: procbased_ctls2 clear_mask=%s\n' "${name}" "${raw}"
    printf '    preserved bits: 11 RDRAND_EXITING, 16 RDSEED_EXITING, 25 USE_TSC_SCALING\n'
    case "${name}" in
        adl) printf '    preserved extra: 30 BUS_LOCK_DETECTION\n'
             printf '    cleared: 31 NOTIFY_VM_EXITING\n' ;;
        skx|icx) printf '    cleared: 30 BUS_LOCK_DETECTION, 31 NOTIFY_VM_EXITING\n' ;;
    esac
}

main() {
    local arg="${1:-list}" k
    case "${arg}" in
        list|--list) for k in adl skx icx; do print_profile "${k}"; done ;;
        show) [[ $# -ge 2 ]] || { echo "usage: $0 show <profile>" >&2; exit 1; }
              print_profile "$2" ;;
        *) print_profile "${arg}" ;;
    esac
}

main "$@"
