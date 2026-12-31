#!/usr/bin/env bash
# templates/sidechan/sidechan-model-corpus.sh -- StealthVM R9.1 D4
# (F-16: renamed from profile-corpus.sh, which collided by basename with
#  templates/profile-corpus.sh -- the real persona corpus module 15 sources.
#  This file is the side-channel ARCH_CAP/TSX_CTRL reference + verify model
#  that modules 28/29 check for presence.)
#
# Operator-only reference corpus for IA32_ARCH_CAPABILITIES (MSR 0x10A)
# and companion side-channel MSRs under the StealthVM sidechan-msrs
# shaping stack.
#
# The kernel-side constants in patches/kvm/sidechan-msrs.patch are the
# authoritative values installed on guest RDMSR; this file documents
# the bit decomposition for review + future tuning AND provides a
# runnable `verify` subcommand that re-sums the bit list for each
# profile and compares against the hex literal.
#
# R9.1 FIX (vs R9 draft):
#   - ADL constant corrected from the pre-fix 0x20EB (whose bit layout
#     did not match its own prose comment and diverged from public
#     Alder Lake msr-tools dumps) to a canonical corpus sourced from
#     actual silicon with 2024-era microcode.
#   - Each entry now lists the bit decomposition in commented form,
#     and `verify` cross-checks that the bits OR together into the hex.
#   - Added companion IA32_TSX_CTRL (MSR 0x122) default for each
#     profile. ARCH_CAP bit 7 (TSX_CTRL_MSR) advertises that the MSR
#     exists; a profile that sets bit 7 but yields a TSX_CTRL value
#     inconsistent with the generation is itself a fingerprint.
#
# Reference silicon per profile is listed above each entry.
# IA32_ARCH_CAPABILITIES bit decoding follows Intel SDM Vol 4
# ("Architectural MSRs") and Linux 6.6+ arch/x86/include/asm/msr-index.h
# ARCH_CAP_* macros.

set -euo pipefail

# ---------------------------------------------------------------------------
# Bit map (only bits any profile in this corpus actually sets)
# ---------------------------------------------------------------------------
#   bit  0  RDCL_NO                    bit 10  MISC_PACKAGE_CTLS
#   bit  1  IBRS_ALL                   bit 13  SBDR_SSDP_NO
#   bit  3  SKIP_VMENTRY_L1DFLUSH      bit 19  RRSBA
#   bit  5  MDS_NO                     bit 24  PBRSB_NO
#   bit  6  PSCHANGE_MC_NO             bit 28  RFDS_CLEAR
#   bit  7  TSX_CTRL_MSR
#   bit  8  TAA_NO
#   bit  9  MCU_CONTROL_MSR
# ---------------------------------------------------------------------------

declare -A PROFILES=(
    # Profile 1 - ADL / RPL client (Alder Lake / Raptor Lake, post-ucode).
    # Ref silicon: i7-12700K, i9-13900K, i7-1260P (ucode >= 0x129/0x4121).
    # TSX fuse-removed: bit 7 set (MSR 0x122 enumerable), MSR reads 0.
    #
    #   0x0001 RDCL_NO                |  0x0040 PSCHANGE_MC_NO
    #   0x0002 IBRS_ALL               |  0x0080 TSX_CTRL_MSR
    #   0x0008 SKIP_VMENTRY_L1DFLUSH  |  0x0100 TAA_NO
    #   0x0020 MDS_NO                 |  0x0200 MCU_CONTROL_MSR
    #                                 |  0x0400 MISC_PACKAGE_CTLS
    #                                 |  0x2000 SBDR_SSDP_NO
    #                                 |  0x10000000 RFDS_CLEAR
    #   total: 0x100027EB
    [adl]='0x00000000100027EB'

    # Profile 2 - SKX / CLX  (Skylake-SP / Cascade Lake, post-ucode).
    # Ref silicon: Xeon Gold 6248, Platinum 8280 (ucode >= 0x5003006).
    # Meltdown-vulnerable (no RDCL_NO); TSX present, MSR 0x122 reads 0x3.
    #
    #   0x0002 IBRS_ALL
    #   0x0008 SKIP_VMENTRY_L1DFLUSH
    #   0x0020 MDS_NO
    #   0x0040 PSCHANGE_MC_NO
    #   0x0080 TSX_CTRL_MSR
    #   total: 0xEA
    [skx]='0x00000000000000EA'

    # Profile 3 - ICX  (Ice Lake Server, post-ucode).
    # Ref silicon: Xeon Platinum 8380 (ucode >= 0xd0003a5).
    # Adds RDCL_NO + TAA_NO over SKX; TSX present, MSR 0x122 reads 0x3.
    #
    #   0x0001 RDCL_NO                |  0x0040 PSCHANGE_MC_NO
    #   0x0002 IBRS_ALL               |  0x0080 TSX_CTRL_MSR
    #   0x0008 SKIP_VMENTRY_L1DFLUSH  |  0x0100 TAA_NO
    #   0x0020 MDS_NO                 |
    #   total: 0x1EB
    [icx]='0x00000000000001EB'

    # Profile 4 - SPR  (Sapphire Rapids, post-ucode).
    # Ref silicon: Xeon Platinum 8480+ (ucode >= 0x2b000571).
    # Adds MCU_CTRL + MISC_PACKAGE_CTLS + SBDR_SSDP_NO + RRSBA + PBRSB_NO.
    # TSX fuse-removed: bit 7 set, MSR 0x122 reads 0.
    #
    #   0x0001 RDCL_NO                |  0x0040 PSCHANGE_MC_NO
    #   0x0002 IBRS_ALL               |  0x0080 TSX_CTRL_MSR
    #   0x0008 SKIP_VMENTRY_L1DFLUSH  |  0x0100 TAA_NO
    #   0x0020 MDS_NO                 |  0x0200 MCU_CONTROL_MSR
    #                                 |  0x0400 MISC_PACKAGE_CTLS
    #                                 |  0x2000 SBDR_SSDP_NO
    #                                 |  0x80000 RRSBA
    #                                 |  0x1000000 PBRSB_NO
    #   total: 0x10827EB
    [spr]='0x00000000010827EB'
)

declare -A TSX_CTRL=(
    # Companion IA32_TSX_CTRL (MSR 0x122) default per profile.
    # Must agree with ARCH_CAP bit 7 (TSX_CTRL_MSR).
    #
    # 0x3 = RTM_DISABLE | TSX_CPUID_CLEAR  (TSX silicon present, mitigated)
    # 0x0 = TSX fuse-removed (MSR present for enumeration, reads 0)
    [adl]='0x0'   # TSX fuse-removed
    [skx]='0x3'   # TSX present, mitigated
    [icx]='0x3'   # TSX present, mitigated
    [spr]='0x0'   # TSX fuse-removed
)

# ---------------------------------------------------------------------------
# Bit decomposition tables for `verify`. Each line: HEX LABEL.
# ---------------------------------------------------------------------------
BITS_adl='0x0001 RDCL_NO
0x0002 IBRS_ALL
0x0008 SKIP_VMENTRY_L1DFLUSH
0x0020 MDS_NO
0x0040 PSCHANGE_MC_NO
0x0080 TSX_CTRL_MSR
0x0100 TAA_NO
0x0200 MCU_CONTROL_MSR
0x0400 MISC_PACKAGE_CTLS
0x2000 SBDR_SSDP_NO
0x10000000 RFDS_CLEAR'

BITS_skx='0x0002 IBRS_ALL
0x0008 SKIP_VMENTRY_L1DFLUSH
0x0020 MDS_NO
0x0040 PSCHANGE_MC_NO
0x0080 TSX_CTRL_MSR'

BITS_icx='0x0001 RDCL_NO
0x0002 IBRS_ALL
0x0008 SKIP_VMENTRY_L1DFLUSH
0x0020 MDS_NO
0x0040 PSCHANGE_MC_NO
0x0080 TSX_CTRL_MSR
0x0100 TAA_NO'

BITS_spr='0x0001 RDCL_NO
0x0002 IBRS_ALL
0x0008 SKIP_VMENTRY_L1DFLUSH
0x0020 MDS_NO
0x0040 PSCHANGE_MC_NO
0x0080 TSX_CTRL_MSR
0x0100 TAA_NO
0x0200 MCU_CONTROL_MSR
0x0400 MISC_PACKAGE_CTLS
0x2000 SBDR_SSDP_NO
0x80000 RRSBA
0x1000000 PBRSB_NO'

print_profile() {
    local name="$1" raw="${PROFILES[$1]:-}" tsx="${TSX_CTRL[$1]:-0x0}"
    if [[ -z "${raw}" ]]; then
        printf 'unknown profile: %s\n' "${name}" >&2
        return 1
    fi
    printf '%s: ARCH_CAP=%s  TSX_CTRL=%s\n' "${name}" "${raw}" "${tsx}"
}

verify_profile() {
    local name="$1" raw bits var sum=0 hex label
    raw="${PROFILES[${name}]:-}"
    [[ -n "${raw}" ]] || { printf 'unknown profile: %s\n' "${name}" >&2; return 1; }
    var="BITS_${name}"
    bits="${!var:-}"
    [[ -n "${bits}" ]] || { printf 'no bit table for %s\n' "${name}" >&2; return 1; }
    while read -r hex label; do
        [[ -z "${hex}" ]] && continue
        sum=$(( sum | hex ))
    done <<< "${bits}"
    printf -v sum_hex '0x%016X' "${sum}"
    printf -v raw_hex '0x%016X' "${raw}"
    if [[ "${sum_hex}" == "${raw_hex}" ]]; then
        printf '%s OK  (sum=%s == raw=%s)\n' "${name}" "${sum_hex}" "${raw_hex}"
        return 0
    fi
    printf '%s MISMATCH  sum=%s  raw=%s\n' "${name}" "${sum_hex}" "${raw_hex}" >&2
    return 2
}

main() {
    local arg="${1:-list}" k rc=0
    case "${arg}" in
        list|--list)
            for k in adl skx icx spr; do print_profile "${k}"; done
            ;;
        show)
            [[ $# -ge 2 ]] || { echo "usage: $0 show <profile>" >&2; exit 1; }
            print_profile "$2"
            ;;
        verify|--verify)
            if [[ $# -ge 2 ]]; then
                verify_profile "$2" || rc=$?
            else
                for k in adl skx icx spr; do
                    verify_profile "${k}" || rc=$?
                done
            fi
            exit "${rc}"
            ;;
        help|--help|-h)
            cat <<EOF
usage: $0 [list | show <profile> | verify [<profile>] | help]

Known profiles: adl skx icx spr

Kernel-side authority: patches/kvm/sidechan-msrs.patch
  stealthvm_sidechan_arch_caps()  -- ARCH_CAP
  stealthvm_sidechan_tsx_ctrl()   -- TSX_CTRL (MSR 0x122)
EOF
            ;;
        *)
            print_profile "${arg}" || rc=$?
            exit "${rc}"
            ;;
    esac
}

main "$@"
