#!/usr/bin/env bash
# templates/profile-corpus.sh -- StealthVM R9 D5 (+ R11 AMD + R14 CLI-reachable)
#
# AUTHORITATIVE per-profile corpus. Every downstream module that needs
# a persona-stable integer, mask, or MSR value MUST derive it from this
# file (directly via `source`, or indirectly via /opt/stealthvm/profile-env
# which modules/00-profile-env.sh emits from this corpus). A misconfigured
# operator-set profile -- e.g. module 11 advertising an ADL CPUID while
# module 24 ships SKX nested-VMX caps -- is itself a fingerprint under
# any modern antivm/antiAC cross-check. The corpus closes that gap by
# forcing every row to agree, and the validator at the bottom will
# refuse an install when a module hardcodes a value that belongs to a
# different row.
#
# Profile integers (stable, match the integer the kvm.ko module params
# already accept in patches/kvm/nested-vmx-msr-mask.patch and
# patches/kvm/sidechan-msrs.patch):
#
#   0 = off      (strict upstream, NO-OP)
#   1 = adl      (Alder Lake / Raptor Lake client; default template persona)
#   2 = skx      (Skylake-SP / Cascade Lake-SP)
#   3 = icx      (Ice Lake-SP)
#   4 = spr      (Sapphire Rapids-SP)
#   5 = genoa    (AMD Zen4 EPYC 9004, Dell R7625 / HPE DL385 Gen11)   -- R11/R14
#   6 = bergamo  (AMD Zen4c EPYC 9754 cloud-density, Supermicro H13)   -- R11/R14
#   7 = siena    (AMD Zen4c EPYC 8004 network-edge, Dell R6615)        -- R11/R14
#   8 = turin    (AMD Zen5 EPYC 9005, Dell R7725)                      -- R11/R14
#
# Fields exported per Intel row (all required so no downstream has to
# invent a fallback that would itself fingerprint):
#
#   STEALTHVM_PROFILE_NAME
#       Short human-readable tag. Used in log lines and the profile-env
#       file's self-identifying comment. Also recognised on the input
#       side by profile_resolve so operators can type "rpl-s" or "spr-sp".
#
#   STEALTHVM_PROFILE_INT
#       The canonical integer that flows into kvm.ko module params.
#
#   STEALTHVM_PROFILE_CPUID_SIGNATURE
#       CPUID.1.EAX for that model (family/model/stepping composed into
#       one u32). Module 11 cross-checks this against CPUID_BRAND and
#       SMBIOS_CPU_VERSION; a brand that says "i7-13700K" paired with a
#       SKX signature is a one-shot kill.
#
#   STEALTHVM_PROFILE_ARCH_CAP
#       IA32_ARCH_CAPABILITIES (MSR 0x10A) value that module 28 /
#       patches/kvm/sidechan-msrs.patch advertises to the guest. Bit
#       layout is documented in that patch; values here MUST match
#       stealthvm_sidechan_arch_caps() in the patch.
#
#   STEALTHVM_PROFILE_TSX_CTRL
#       IA32_TSX_CTRL (MSR 0x122) default for the same profile.  Not an
#       independent corpus literal: profile_tsx_ctrl() derives it from
#       the row's STEALTHVM_PROFILE_INT so it cannot drift from
#       stealthvm_sidechan_tsx_ctrl() in sidechan-msrs.patch.  Rows whose
#       generation still has TSX silicon (int 2 = SKX/CLX, int 3 = ICX;
#       post-code TSX runtime-disabled) read 0x3; fuse-removed rows
#       (int 1 = ADL/RPL, int 4 = SPR, off) read 0x0.
#
#   STEALTHVM_PROFILE_SGX
#       1 = the generation has Intel SGX, 0 = it does not, host = no persona
#       (off row), so follow the host. Derived from STEALTHVM_PROFILE_INT by
#       profile_sgx(), like TSX_CTRL. lib/sgx-policy.sh rejects
#       SGX_MODE=passthrough for a row that reads 0.
#
#   STEALTHVM_PROFILE_VMX_MISC_RATE
#       Preempt-timer TSC-rate bits [4:0] of IA32_VMX_MISC (MSR 0x485).
#       Module 24 / patches/kvm/nested-vmx-msr-mask.patch programs
#       STEALTHVM_NESTED_MISC_RATE from this.
#
#   STEALTHVM_PROFILE_SECONDARY_CTLS2_MASK
#       Bits to force-OFF in IA32_VMX_PROCBASED_CTLS2 secondary_ctls_high.
#       Matches STEALTHVM_NESTED_PROCBASED_CTLS2_CLEAR in patch 24. Kept
#       per-row (not a single constant) so pre-SPR profiles can hide the
#       SPR-only BUS_LOCK_DETECTION / NOTIFY_VM_EXITING bits without
#       also clearing them on an SPR persona where their *presence* is
#       what matches the silicon.
#
#   STEALTHVM_PROFILE_SIDECHAN
#       0/1: whether module 28 should enable side-channel MSR shaping
#       for this row. Off=0 rows disable the shim entirely.
#
#   STEALTHVM_PROFILE_PMU_FIXED_COUNTERS
#       Architectural fixed-counter count, CPUID.0xA:EDX[4:0]. Module 15
#       hands it to kvm.ko as stealthvm_pmu_fixed_counters. 0 = the model
#       does not determine the count: keep what KVM/QEMU report. 4 also
#       makes the patched KVM back fixed counter 3 if the host has it.
#       Checked against Linux v6.6 arch/x86/events/intel/core.c (QEMU's
#       CPU models carry no leaf 0xA data):
#         SKX/CLX 3  intel_skl_event_constraints: counters 0..2
#         ICX     4  intel_icl_event_constraints: adds 3 (TOPDOWN.SLOTS)
#         SPR     4  intel_spr_event_constraints: adds 3 (TOPDOWN.SLOTS)
#         ADL/RPL 0  hybrid: the leaf reads 3 with E-cores enabled but can
#                    read 4 with all of them disabled (intel_pmu_init()),
#                    and KVM turns the vPMU off on hybrid hosts.
#
# AMD rows (ints 5..8) use a DIFFERENT field set, published by the
# profile_amd_<sku>() helpers below (STEALTHVM_PROFILE_{VENDOR,SOCKET,
# FAMILY,MODEL,STEPPING,CORES,THREADS,CCDS,...} plus the SMBIOS envelope
# that modules 33..36 consume). AMD rows DO NOT use the Intel VMX / MSR
# fields (they are x86-vendor-specific) -- the AMD vendor_rewrite gate
# in lib/profile-env.sh refuses to apply an AMD stack while SMBIOS/CPUID
# still advertise an Intel persona, so there is no mixed state to
# represent.
#
# Values come from real-HW dumps cross-validated against Intel SDM Vol 4
# tables (IA32_ARCH_CAPABILITIES bit layout) and Vol 3C Appendix A
# (IA32_VMX_MISC / IA32_VMX_PROCBASED_CTLS2 encoding) for Intel; AMD
# values from AMD PPR (Family 19h / Family 1Ah) and the respective
# Dell/HPE/Supermicro OEM SMBIOS dumps. None of this is seed-derived --
# persona identity is stable across boots / migrations.

set -u

# -------------------------------------------------------------------
# Intel corpus. Each row is a |-separated record:
#   NAME|INT|CPUID_SIG|ARCH_CAP|MISC_RATE|CTLS2_CLEAR|SIDECHAN|FIXED_CTRS
# Associative arrays keep lookup O(1) and let the writer grep for
# "which profile owns value X" when running the validator.
# -------------------------------------------------------------------

declare -gA STEALTHVM_PROFILE_ROWS=(
    # NAME       INT CPUID.1.EAX ARCH_CAP           MISC CTLS2_CLEAR         SC FIXED
    [off]='off|0|0x00000000|0x0000000000000000|0|0x00000000|0|0'
    [adl-p]='adl-p|1|0x000906A3|0x00000000100027EB|5|0x80018800|1|0'
    [rpl-s]='rpl-s|1|0x000B06F2|0x00000000100027EB|5|0x80018800|1|0'
    [skx-sp]='skx-sp|2|0x00050654|0x00000000000000EA|5|0xC0018800|1|3'
    [clx-sp]='clx-sp|2|0x00050657|0x00000000000000EA|5|0xC0018800|1|3'
    [icx-sp]='icx-sp|3|0x000606A6|0x00000000000001EB|5|0x80018800|1|4'
    [spr-sp]='spr-sp|4|0x000806F8|0x00000000010827EB|5|0x00018800|1|4'
)

# -------------------------------------------------------------------
# AMD EPYC personas -- R11 / D2-amd-persona-smbios-cpuid, hoisted here
# in R14 so that the CLI dispatcher below can reach them. Each helper
# sets STEALTHVM_PROFILE_* (vendor/socket/family/model/...) and the
# full STEALTHVM_SMBIOS_* envelope that modules 33..36 consume.
# Zen4 (Genoa/Bergamo/Siena) + Zen5 (Turin).
# -------------------------------------------------------------------

profile_amd_genoa_9654() {
    STEALTHVM_PROFILE_VENDOR="AuthenticAMD"
    STEALTHVM_PROFILE_SOCKET="SP5"
    STEALTHVM_PROFILE_FAMILY=0x19
    STEALTHVM_PROFILE_MODEL=0x11
    STEALTHVM_PROFILE_STEPPING=0x01
    STEALTHVM_PROFILE_CORES=96
    STEALTHVM_PROFILE_THREADS=192
    STEALTHVM_PROFILE_CCDS=12
    STEALTHVM_PROFILE_CORES_PER_CCD=8
    STEALTHVM_PROFILE_CCX_PER_CCD=1
    STEALTHVM_PROFILE_L3_PER_CCD_MB=32
    STEALTHVM_PROFILE_L3_TOTAL_MB=384
    STEALTHVM_PROFILE_UCODE_REV=0x0A10115E
    STEALTHVM_PROFILE_CBIT_POS=51
    STEALTHVM_PROFILE_PA_REDUCTION=5
    # R19 F6: TDP in microwatts, feeds kvm.ko param stealthvm_amd_rapl_tdp_uw
    # declared by patches/kvm/amd-rapl.patch. 360 W matches the patch's
    # STEALTHVM_PROFILE_TDP_UW_DEFAULT (Genoa 9654 reference silicon).
    STEALTHVM_PROFILE_TDP_UW=360000000
    STEALTHVM_SMBIOS_BIOS_VENDOR="Dell Inc."
    STEALTHVM_SMBIOS_BIOS_VERSION="1.8.2"
    STEALTHVM_SMBIOS_BIOS_DATE="09/15/2024"
    STEALTHVM_SMBIOS_SYS_MANUFACTURER="Dell Inc."
    STEALTHVM_SMBIOS_SYS_PRODUCT="PowerEdge R7625"
    STEALTHVM_SMBIOS_SYS_VERSION="Not Specified"
    STEALTHVM_SMBIOS_SYS_SKU="SKU=0B1C;ModelName=PowerEdge R7625"
    STEALTHVM_SMBIOS_BOARD_MANUFACTURER="Dell Inc."
    STEALTHVM_SMBIOS_BOARD_PRODUCT="0WCJNT"
    STEALTHVM_SMBIOS_BOARD_VERSION="A00"
    STEALTHVM_SMBIOS_CPU_MANUFACTURER="Advanced Micro Devices, Inc."
    STEALTHVM_SMBIOS_CPU_VERSION="AMD EPYC 9654 96-Core Processor"
    STEALTHVM_SMBIOS_CPU_FAMILY=0xB3
    STEALTHVM_SMBIOS_CPU_SOCKET="CPU1"
    STEALTHVM_SMBIOS_CPU_MAX_SPEED=3700
    STEALTHVM_SMBIOS_CPU_CUR_SPEED=2400
    STEALTHVM_SMBIOS_MEM_MANUFACTURER="Micron Technology"
    STEALTHVM_SMBIOS_MEM_TYPE=0x22
    STEALTHVM_SMBIOS_MEM_SPEED=4800
    STEALTHVM_SMBIOS_MEM_ECC=1
    STEALTHVM_SMBIOS_OEM_STRINGS="Dell System;5TKK3B3;OEM-Dell"
}

profile_amd_genoa_9354() {
    profile_amd_genoa_9654
    STEALTHVM_PROFILE_CORES=32
    STEALTHVM_PROFILE_THREADS=64
    STEALTHVM_PROFILE_CCDS=8
    STEALTHVM_PROFILE_CORES_PER_CCD=4
    STEALTHVM_PROFILE_L3_TOTAL_MB=256
    STEALTHVM_SMBIOS_CPU_VERSION="AMD EPYC 9354 32-Core Processor"
    STEALTHVM_SMBIOS_CPU_MAX_SPEED=3800
    STEALTHVM_SMBIOS_CPU_CUR_SPEED=3250
    STEALTHVM_SMBIOS_SYS_MANUFACTURER="HPE"
    STEALTHVM_SMBIOS_SYS_PRODUCT="ProLiant DL385 Gen11"
    STEALTHVM_SMBIOS_BIOS_VENDOR="HPE"
    STEALTHVM_SMBIOS_BIOS_VERSION="A50 v2.00 (09/10/2024)"
    STEALTHVM_SMBIOS_BOARD_MANUFACTURER="HPE"
    STEALTHVM_SMBIOS_BOARD_PRODUCT="ProLiant DL385 Gen11"
    STEALTHVM_SMBIOS_OEM_STRINGS="HPE ProLiant;P58438-B21;Gen11-DL385"
}

profile_amd_bergamo_9754() {
    STEALTHVM_PROFILE_VENDOR="AuthenticAMD"
    STEALTHVM_PROFILE_SOCKET="SP5"
    STEALTHVM_PROFILE_FAMILY=0x19
    STEALTHVM_PROFILE_MODEL=0xA0
    STEALTHVM_PROFILE_STEPPING=0x01
    STEALTHVM_PROFILE_CORES=128
    STEALTHVM_PROFILE_THREADS=256
    STEALTHVM_PROFILE_CCDS=8
    STEALTHVM_PROFILE_CORES_PER_CCD=16
    STEALTHVM_PROFILE_CCX_PER_CCD=2
    STEALTHVM_PROFILE_CORES_PER_CCX=8
    STEALTHVM_PROFILE_L3_PER_CCX_MB=16
    STEALTHVM_PROFILE_L3_TOTAL_MB=256
    STEALTHVM_PROFILE_UCODE_REV=0x0AA00215
    STEALTHVM_PROFILE_CBIT_POS=51
    STEALTHVM_PROFILE_PA_REDUCTION=5
    # R19 F6: 360 W Bergamo 9754 (Zen4c cloud-density flagship).
    STEALTHVM_PROFILE_TDP_UW=360000000
    STEALTHVM_SMBIOS_BIOS_VENDOR="American Megatrends International, LLC."
    STEALTHVM_SMBIOS_BIOS_VERSION="2.1"
    STEALTHVM_SMBIOS_BIOS_DATE="11/20/2024"
    STEALTHVM_SMBIOS_SYS_MANUFACTURER="Supermicro"
    STEALTHVM_SMBIOS_SYS_PRODUCT="Super Server"
    STEALTHVM_SMBIOS_SYS_SKU="ToBeFilledBySMBIOS"
    STEALTHVM_SMBIOS_BOARD_MANUFACTURER="Supermicro"
    STEALTHVM_SMBIOS_BOARD_PRODUCT="H13SSH-NT"
    STEALTHVM_SMBIOS_BOARD_VERSION="1.01"
    STEALTHVM_SMBIOS_CPU_MANUFACTURER="Advanced Micro Devices, Inc."
    STEALTHVM_SMBIOS_CPU_VERSION="AMD EPYC 9754 128-Core Processor"
    STEALTHVM_SMBIOS_CPU_FAMILY=0xB3
    STEALTHVM_SMBIOS_CPU_SOCKET="P0"
    STEALTHVM_SMBIOS_CPU_MAX_SPEED=3100
    STEALTHVM_SMBIOS_CPU_CUR_SPEED=2250
    STEALTHVM_SMBIOS_MEM_MANUFACTURER="Samsung"
    STEALTHVM_SMBIOS_MEM_TYPE=0x22
    STEALTHVM_SMBIOS_MEM_SPEED=4800
    STEALTHVM_SMBIOS_MEM_ECC=1
    STEALTHVM_SMBIOS_OEM_STRINGS="Supermicro;SMBIOS-OEM-H13"
}

profile_amd_siena_8534pn() {
    profile_amd_bergamo_9754
    STEALTHVM_PROFILE_SOCKET="SP6"
    STEALTHVM_PROFILE_MODEL=0xA1
    STEALTHVM_PROFILE_CORES=64
    STEALTHVM_PROFILE_THREADS=128
    STEALTHVM_PROFILE_CCDS=4
    STEALTHVM_PROFILE_CORES_PER_CCD=16
    STEALTHVM_PROFILE_L3_TOTAL_MB=128
    STEALTHVM_PROFILE_UCODE_REV=0x0AA00218
    # R19 F6: 200 W Siena 8534PN (SP6 network-edge SKU, overrides the
    # 360 W Bergamo base this helper inherits from).
    STEALTHVM_PROFILE_TDP_UW=200000000
    STEALTHVM_SMBIOS_CPU_VERSION="AMD EPYC 8534PN 64-Core Processor"
    STEALTHVM_SMBIOS_CPU_MAX_SPEED=2000
    STEALTHVM_SMBIOS_CPU_CUR_SPEED=2000
}

profile_amd_turin_9755() {
    STEALTHVM_PROFILE_VENDOR="AuthenticAMD"
    STEALTHVM_PROFILE_SOCKET="SP5"
    STEALTHVM_PROFILE_FAMILY=0x1A
    STEALTHVM_PROFILE_MODEL=0x02
    STEALTHVM_PROFILE_STEPPING=0x00
    STEALTHVM_PROFILE_CORES=128
    STEALTHVM_PROFILE_THREADS=256
    STEALTHVM_PROFILE_CCDS=16
    STEALTHVM_PROFILE_CORES_PER_CCD=8
    STEALTHVM_PROFILE_CCX_PER_CCD=1
    STEALTHVM_PROFILE_L3_PER_CCD_MB=32
    STEALTHVM_PROFILE_L3_TOTAL_MB=512
    STEALTHVM_PROFILE_UCODE_REV=0x0B002016
    STEALTHVM_PROFILE_CBIT_POS=51
    STEALTHVM_PROFILE_PA_REDUCTION=5
    # R19 F6: 500 W Turin 9755 (Zen5 flagship, highest TDP of the corpus).
    STEALTHVM_PROFILE_TDP_UW=500000000
    STEALTHVM_SMBIOS_BIOS_VENDOR="Dell Inc."
    STEALTHVM_SMBIOS_BIOS_VERSION="2.0.3"
    STEALTHVM_SMBIOS_BIOS_DATE="10/01/2025"
    STEALTHVM_SMBIOS_SYS_MANUFACTURER="Dell Inc."
    STEALTHVM_SMBIOS_SYS_PRODUCT="PowerEdge R7725"
    STEALTHVM_SMBIOS_BOARD_MANUFACTURER="Dell Inc."
    STEALTHVM_SMBIOS_BOARD_PRODUCT="08KMZV"
    STEALTHVM_SMBIOS_CPU_MANUFACTURER="Advanced Micro Devices, Inc."
    STEALTHVM_SMBIOS_CPU_VERSION="AMD EPYC 9755 128-Core Processor"
    STEALTHVM_SMBIOS_CPU_FAMILY="${STEALTHVM_SMBIOS_FAMILY_ZEN5:-0xC0}"
    STEALTHVM_SMBIOS_CPU_SOCKET="CPU1"
    STEALTHVM_SMBIOS_CPU_MAX_SPEED=4100
    STEALTHVM_SMBIOS_CPU_CUR_SPEED=2700
    STEALTHVM_SMBIOS_MEM_TYPE=0x22
    STEALTHVM_SMBIOS_MEM_SPEED=6400
    STEALTHVM_SMBIOS_OEM_STRINGS="Dell System;9X5L4M3;ModelName=PowerEdge R7725"
}

# profile_lookup_amd <name>
#   Route an AMD canonical submodel name to the correct profile_amd_*()
#   helper. Returns 0 on hit, 1 on miss (so callers can fall through to
#   the Intel resolver). The ints below the case match the AMD row table
#   in lib/profile-env.sh (genoa=5, bergamo=6, siena=7, turin=8).
#
#   R16 F7 F: after a successful AMD row lookup, export
#   STEALTHVM_VENDOR_REWRITE=1 into the current shell so
#   profile_export_env_amd() emits it into /opt/stealthvm/profile-env.
#   lib/profile-env.sh::stealthvm_require_vendor_rewrite_active() reads
#   that scalar to gate modules 33/34/35/36 -- without a writer the gate
#   was always refusing AMD even on valid AMD profiles. Intel rows leave
#   the scalar unset so the gate still refuses them.
profile_lookup_amd() {
    case "$1" in
        genoa-9654)    profile_amd_genoa_9654 ;;
        genoa-9354)    profile_amd_genoa_9354 ;;
        bergamo-9754)  profile_amd_bergamo_9754 ;;
        siena-8534pn)  profile_amd_siena_8534pn ;;
        turin-9755)    profile_amd_turin_9755 ;;
        *) return 1 ;;
    esac
    # AMD persona is active -> vendor_rewrite is required / meaningful.
    STEALTHVM_VENDOR_REWRITE=1
}

# profile_amd_int <amd-canonical-name>
#   Print the canonical AMD INT (5..8) for the given SKU name. Mirrors
#   lib/profile-env.sh's stealthvm_profile_encode_int so this script can
#   publish a stable NAME/INT/BASE triplet without having to source the
#   lib (it is a leaf corpus used by install.sh's very first module
#   before common.sh wiring is guaranteed).
profile_amd_int() {
    case "$1" in
        genoa|genoa-9654|genoa-9354) echo 5 ;;
        bergamo|bergamo-9754)        echo 6 ;;
        siena|siena-8534pn)          echo 7 ;;
        turin|turin-9755)            echo 8 ;;
        *) return 1 ;;
    esac
}

# profile_amd_base <amd-canonical-name>
#   Print the AMD base family (genoa/bergamo/siena/turin) for a submodel.
profile_amd_base() {
    case "$1" in
        genoa|genoa-9654|genoa-9354) echo genoa ;;
        bergamo|bergamo-9754)        echo bergamo ;;
        siena|siena-8534pn)          echo siena ;;
        turin|turin-9755)            echo turin ;;
        *) return 1 ;;
    esac
}

# -------------------------------------------------------------------
# Resolver: accept name, alias, or integer and return the canonical
# row key (one of the keys of STEALTHVM_PROFILE_ROWS, or a canonical
# AMD submodel name). Stable so every consumer canonicalises the same
# way. R14: AMD submodel names flow through verbatim; the AMD base
# families (genoa/bergamo/siena/turin) and the ints 5..8 resolve to
# the family's flagship SKU so downstream shaping has a concrete row.
#
# R18 V3-01 (F4-intel-submodel-sku): before the base-family case the
# resolver checks templates/profile-corpus.d/intel/<name>.env; if the
# overlay file exists it is sourced (so modules can later consume
# STEALTHVM_PROFILE_SKU / STEALTHVM_PROFILE_TDP_UW from the shell
# environment) and resolution continues against STEALTHVM_PROFILE_BASE.
# A final adl-p-*|rpl-*|skx-*|clx-*|icx-*|spr-* case strips the SKU
# suffix for inputs that have no overlay on disk, so an operator who
# types a yet-uncataloged submodel still lands on a valid base row.
# -------------------------------------------------------------------
profile_resolve() {
    local in="${1:-}"
    in="${in,,}"

    # R18 V3-01: per-SKU overlay. STEALTHVM_PROFILE_CORPUS_INTEL lets a
    # test or an out-of-tree harness point at a different overlay dir;
    # production installs leave it unset and we use the directory next
    # to this script (templates/profile-corpus.d/intel). The sourced
    # file is expected to export STEALTHVM_PROFILE_BASE (one of the
    # canonical base-family names below) and may export any other
    # STEALTHVM_PROFILE_* metadata (SKU, TDP_UW, ...) that downstream
    # modules consume; we drive only the resolution step here.
    local __corpus_intel \
          __base_before="${STEALTHVM_PROFILE_BASE:-}" \
          __base_after=""
    __corpus_intel="${STEALTHVM_PROFILE_CORPUS_INTEL:-$(dirname "${BASH_SOURCE[0]}")/profile-corpus.d/intel}"
    if [[ -f "${__corpus_intel}/${in}.env" ]]; then
        # Clear the sentinel so we can tell whether the overlay set it,
        # vs it just happening to be set in the caller's environment
        # from some unrelated earlier operation.
        STEALTHVM_PROFILE_BASE=""
        # shellcheck disable=SC1090
        source "${__corpus_intel}/${in}.env"
        __base_after="${STEALTHVM_PROFILE_BASE:-}"
        if [[ -n "${__base_after}" ]]; then
            in="${__base_after,,}"
        elif [[ -n "${__base_before}" ]]; then
            # Overlay did not set BASE; restore the caller's prior value
            # so we do not silently clobber it.
            STEALTHVM_PROFILE_BASE="${__base_before}"
        fi
    fi

    case "${in}" in
        ''|off|none|disable|disabled|0)      printf 'off\n'    ; return 0 ;;
        1|adl|alderlake|adl-s|adl-p)         printf 'adl-p\n'  ; return 0 ;;
        rpl|rpl-s|raptorlake)                printf 'rpl-s\n'  ; return 0 ;;
        2|skx|skylake-sp|skx-sp)             printf 'skx-sp\n' ; return 0 ;;
        clx|clx-sp|cascadelake)              printf 'clx-sp\n' ; return 0 ;;
        3|icx|icelake-sp|icx-sp)             printf 'icx-sp\n' ; return 0 ;;
        4|spr|sapphirerapids|spr-sp|spr-hbm) printf 'spr-sp\n' ; return 0 ;;
        # R14: AMD rows. Family name / int resolves to the flagship SKU
        # so the CLI's `env` subcommand always has a concrete submodel
        # to dispatch to profile_amd_*().
        5|genoa|genoa-9654)                  printf 'genoa-9654\n'   ; return 0 ;;
        genoa-9354)                          printf 'genoa-9354\n'   ; return 0 ;;
        6|bergamo|bergamo-9754)              printf 'bergamo-9754\n' ; return 0 ;;
        7|siena|siena-8534pn)                printf 'siena-8534pn\n' ; return 0 ;;
        8|turin|turin-9755)                  printf 'turin-9755\n'   ; return 0 ;;
        # R18 V3-01: last-resort fallback for Intel submodel SKUs that
        # don't have (yet) a per-SKU overlay in profile-corpus.d/intel.
        # Strip the submodel suffix and route to the base-family row
        # whose VMX/ARCH_CAP/CTLS2 shape the submodel inherits. Kept
        # AFTER the base-family patterns above so an exact match on
        # adl-p / rpl-s / skx-sp / clx-sp / icx-sp / spr-sp still wins
        # (bash case picks the first matching pattern).
        adl-p-*)                             printf 'adl-p\n'  ; return 0 ;;
        rpl-*)                               printf 'rpl-s\n'  ; return 0 ;;
        skx-*)                               printf 'skx-sp\n' ; return 0 ;;
        clx-*)                               printf 'clx-sp\n' ; return 0 ;;
        icx-*)                               printf 'icx-sp\n' ; return 0 ;;
        spr-*)                               printf 'spr-sp\n' ; return 0 ;;
    esac
    # Allow raw canonical Intel names too.
    if [[ -n "${STEALTHVM_PROFILE_ROWS[${in}]:-}" ]]; then
        printf '%s\n' "${in}"
        return 0
    fi
    printf 'unknown profile: %s\n' "${1:-<empty>}" >&2
    return 1
}

# profile_field <canonical-name> <field-index 1..8>
# Returns one field from the row; field names are documented at the top.
profile_field() {
    local name="${1:?profile name}" idx="${2:?field index}"
    local row="${STEALTHVM_PROFILE_ROWS[${name}]:-}"
    [[ -n "${row}" ]] || { printf 'unknown row: %s\n' "${name}" >&2; return 1; }
    IFS='|' read -r -a parts <<<"${row}"
    (( idx >= 1 && idx <= ${#parts[@]} )) || { printf 'bad idx\n' >&2; return 1; }
    printf '%s\n' "${parts[$((idx - 1))]}"
}

profile_name()      { profile_field "$1" 1; }
profile_int()       { profile_field "$1" 2; }
profile_cpuid()     { profile_field "$1" 3; }
profile_arch_cap()  { profile_field "$1" 4; }
profile_misc_rate() { profile_field "$1" 5; }
profile_ctls2()     { profile_field "$1" 6; }
profile_sidechan()  { profile_field "$1" 7; }

# profile_pmu_fixed <canonical-name>
#   Fixed-counter count for the row, 0 = keep the reported count. AMD
#   profiles answer 0: leaf 0xA is Intel-only.
profile_pmu_fixed() {
    if profile_amd_int "$1" >/dev/null; then
        printf '0\n'
    else
        profile_field "$1" 8
    fi
}

# profile_tsx_ctrl <canonical-name>
#   Derive IA32_TSX_CTRL (MSR 0x122) from existing corpus data: the
#   canonical profile integer is exactly the selector used by
#   stealthvm_sidechan_tsx_ctrl() in patches/kvm/sidechan-msrs.patch.
#     1 ADL/RPL, 4 SPR : TSX fuse-removed -> 0x0
#     2 SKX/CLX, 3 ICX : TSX present, mitigated -> 0x3
#     0 off / others   : 0x0 (shaping is a NO-OP for off)
#   Emitting a value from the same selector (rather than a second table)
#   keeps profile-env and the kernel-side shaper in lockstep.
#
#   This is the SINGLE effective IA32_TSX_CTRL value. Besides the KVM shaper
#   it also drives the guest-visible CPUID RTM/HLE policy: lib/tsx-policy.sh
#   maps bit0(RTM_DISABLE)/bit1(TSX_CPUID_CLEAR) here to <feature disable
#   name='rtm'|'hle'/> in modules/06, so a guest can never see RTM/HLE=1 while
#   RDMSR(0x122) reports them disabled. 0x3 rows (int 2/3) clear RTM/HLE; 0x0
#   rows (off/int 1/4) leave them to host-passthrough.
profile_tsx_ctrl() {
    local name="${1:?profile name}"
    local int
    int=$(profile_int "${name}") || return 1
    case "${int}" in
        2|3) printf '0x3\n' ;;
        *)   printf '0x0\n' ;;
    esac
}

# profile_sgx <canonical-name>
#   Whether the generation has Intel SGX (1|0|host):
#     1 ADL/RPL        : removed from client Core starting with 11th gen -> 0
#     2 SKX/CLX        : not on 1st/2nd gen Xeon Scalable                -> 0
#     3 ICX, 4 SPR     : 3rd/4th gen Xeon Scalable (varies by SKU)       -> 1
#     0 off            : no persona to contradict                       -> host
#   1 only means SGX does not contradict the persona; whether this host can
#   provide it is decided by stealthvm_sgx_host_preflight().
profile_sgx() {
    local name="${1:?profile name}"
    local int
    int=$(profile_int "${name}") || return 1
    case "${int}" in
        0)   printf 'host\n' ;;
        3|4) printf '1\n' ;;
        *)   printf '0\n' ;;
    esac
}

# -------------------------------------------------------------------
# profile_export_env <canonical-name>
# Emits the exact body that modules/00-profile-env.sh will install at
# /opt/stealthvm/profile-env for an Intel row. Keeping the formatter
# here (rather than in the writer module) means the writer is a
# single-purpose script and this file stays the single source of truth
# for the variable names.
# -------------------------------------------------------------------
profile_export_env() {
    local name="${1:?profile name}"
    local row="${STEALTHVM_PROFILE_ROWS[${name}]:-}"
    local tsx_ctrl sgx
    [[ -n "${row}" ]] || { printf 'unknown row: %s\n' "${name}" >&2; return 1; }
    tsx_ctrl=$(profile_tsx_ctrl "${name}") || return 1
    sgx=$(profile_sgx "${name}") || return 1
    IFS='|' read -r -a p <<<"${row}"
    cat <<EOF
# /opt/stealthvm/profile-env  --  StealthVM R9 D5 corpus-derived
# AUTOGENERATED by modules/00-profile-env.sh from templates/profile-corpus.sh.
# DO NOT EDIT. Mode must stay 0600 root:root (file is sourced by modules
# running as root; a writable world-readable copy would itself be a tell).
#
# Downstream modules (11, 24, 25, 28, ...) MUST source this file first
# and use these values as the authoritative persona. A value hardcoded
# in a module that drifts from this corpus is caught by
# \`templates/profile-corpus.sh validate\` at install time.
STEALTHVM_PROFILE_NAME=${p[0]}
STEALTHVM_PROFILE_INT=${p[1]}
STEALTHVM_PROFILE_CPUID_SIGNATURE=${p[2]}
STEALTHVM_PROFILE_ARCH_CAP=${p[3]}
STEALTHVM_PROFILE_TSX_CTRL=${tsx_ctrl}
STEALTHVM_PROFILE_SGX=${sgx}
STEALTHVM_PROFILE_VMX_MISC_RATE=${p[4]}
STEALTHVM_PROFILE_SECONDARY_CTLS2_MASK=${p[5]}
STEALTHVM_PROFILE_SIDECHAN=${p[6]}
STEALTHVM_PROFILE_PMU_FIXED_COUNTERS=${p[7]}
EOF
}

# -------------------------------------------------------------------
# profile_export_env_amd <amd-canonical-name>
# AMD counterpart of profile_export_env. Runs the matching profile_amd_*()
# helper to seed STEALTHVM_PROFILE_* + STEALTHVM_SMBIOS_* in this shell,
# then emits a /opt/stealthvm/profile-env fragment with NAME/INT/BASE
# (so it round-trips through modules/29-profile-coherence's name:int
# whitelist) followed by every STEALTHVM_* variable the AMD helper
# published. The emitted order is: NAME/INT/BASE first (load-bearing
# for the coherence gate), then every other STEALTHVM_* var sorted so
# tests can diff against a golden fixture.
# -------------------------------------------------------------------
profile_export_env_amd() {
    local name="${1:?profile name}"
    local base int
    base=$(profile_amd_base "${name}") \
        || { printf 'unknown AMD profile: %s\n' "${name}" >&2; return 1; }
    int=$(profile_amd_int "${name}") \
        || { printf 'unknown AMD profile: %s\n' "${name}" >&2; return 1; }
    # Seed the full persona envelope into this shell's environment.
    profile_lookup_amd "${name}" \
        || { printf 'profile_lookup_amd failed for %s\n' "${name}" >&2; return 1; }
    cat <<EOF
# /opt/stealthvm/profile-env  --  StealthVM R11/R14 AMD corpus-derived
# AUTOGENERATED by modules/00-profile-env.sh from templates/profile-corpus.sh.
# DO NOT EDIT. Mode must stay 0600 root:root (file is sourced by modules
# running as root; a writable world-readable copy would itself be a tell).
#
# AMD row: NAME/INT/BASE match lib/profile-env.sh's encoder
# (genoa=5, bergamo=6, siena=7, turin=8); the remaining STEALTHVM_*
# variables are the full SMBIOS + topology envelope that modules
# 33..36 consume. AMD rows do NOT emit the Intel-only VMX/ARCH_CAP
# fields -- the AMD stack is gated by stealthvm_require_vendor_rewrite_
# active() in lib/profile-env.sh, not by VMX MSR shaping.
STEALTHVM_PROFILE_NAME=${name}
STEALTHVM_PROFILE_INT=${int}
STEALTHVM_PROFILE_BASE=${base}
EOF
    # Dump every STEALTHVM_* SCALAR variable set by the amd helper, in
    # stable alphabetical order, skipping the three we already emitted
    # above and the STEALTHVM_PROFILE_ROWS associative array (whose
    # value is a map, not a scalar, and which belongs to the Intel path
    # in this script, not to the emitted profile-env fragment -- bash
    # `${!var}` indirect expansion on an array variable is undefined
    # and fires `unbound variable` under `set -u`).
    local var
    while IFS= read -r var; do
        case "${var}" in
            STEALTHVM_PROFILE_NAME|STEALTHVM_PROFILE_INT|STEALTHVM_PROFILE_BASE)
                continue ;;
            STEALTHVM_PROFILE_ROWS)
                continue ;;
        esac
        # Use ${!var@Q} to quote the value so one with spaces or
        # special characters round-trips through `source`.
        printf '%s=%s\n' "${var}" "${!var@Q}"
    done < <(compgen -v | grep '^STEALTHVM_' | LC_ALL=C sort)
}

# -------------------------------------------------------------------
# Validator. Given a repo root, grep every modules/*.sh for the values
# that identify *another* profile row. If any such foreign value shows
# up outside a comment, the module is drifting from the active corpus
# row and the install is refused.
#
# The validator is deliberately conservative: it only flags values that
# are themselves profile-stable constants (ARCH_CAP full u64 constants,
# CPUID signatures, SECONDARY_CTLS2 masks). The bare integer "5" used
# as the MISC rate is *not* flagged, because that integer legitimately
# appears all over the codebase (loop counts, etc.) and flagging it
# would be pure noise.
#
# Returns 0 if clean, 1 if drift found. Prints one line per offender.
# -------------------------------------------------------------------
profile_validate_modules() {
    local repo="${1:-${STEALTHVM_ROOT:-.}}"
    local active="${2:-${STEALTHVM_PROFILE_NAME:-}}"
    local active_canon
    active_canon=$(profile_resolve "${active}") || return 1

    local mod_dir="${repo%/}/modules"
    [[ -d "${mod_dir}" ]] || {
        printf 'profile-corpus: modules dir not found at %s\n' "${mod_dir}" >&2
        return 1
    }

    local -A OWNERS=()
    local key row field val
    for key in "${!STEALTHVM_PROFILE_ROWS[@]}"; do
        row="${STEALTHVM_PROFILE_ROWS[${key}]}"
        IFS='|' read -r -a field <<<"${row}"
        # Only index the fields whose literal would be unambiguous
        # evidence of a cross-row drift: CPUID sig (3), ARCH_CAP (4),
        # CTLS2 mask (6). Skip MISC rate (5) and SIDECHAN flag (7).
        for val in "${field[2]}" "${field[3]}" "${field[5]}"; do
            # SV-060: the old `== 0x00000000*` prefix test skipped EVERY
            # ARCH_CAP value (they all have a zero high dword, e.g.
            # 0x00000000000020EB), so ARCH_CAP cross-row drift was never
            # checked. Match only genuinely all-zero values (the 'off' row's
            # 0x00000000 / 0x0000000000000000) so real values stay indexed.
            [[ "${val}" =~ ^0x0+$ ]] && continue   # off-row zeroes only
            OWNERS["${val}"]+="${key} "
        done
    done

    # SV-043: line_no must be initialized before the arithmetic below; under
    # `set -u` the first `line_no=$(( line_no + 1 ))` referenced an unset
    # variable and crashed validate on its very first row (which, once module
    # 00 is wired, aborts install with a bogus 'cross-row drift' fatal).
    local status=0 f line_no=0 line hit owner
    while IFS= read -r -d '' f; do
        while IFS= read -r line; do
            line_no=$(( line_no + 1 ))
            # skip pure-comment lines
            [[ "${line}" =~ ^[[:space:]]*# ]] && continue
            for hit in "${!OWNERS[@]}"; do
                [[ "${line}" == *"${hit}"* ]] || continue
                owner="${OWNERS[${hit}]}"
                # If the value is owned ONLY by the active row, no drift.
                if [[ " ${owner} " != *" ${active_canon} "* ]] \
                   || [[ $(printf '%s\n' ${owner} | wc -l) -gt 1 \
                        && " ${owner} " == *" ${active_canon} "* \
                        && "$(printf '%s\n' ${owner})" != "${active_canon}" ]]; then
                    # Flag: either value belongs to a different row, or
                    # it belongs to the active row + at least one other.
                    printf '%s:%d: value %s owned by rows {%s}, active=%s\n' \
                        "${f}" "${line_no}" "${hit}" "${owner% }" "${active_canon}"
                    status=1
                fi
            done
        done < "${f}"
        line_no=0
    done < <(find "${mod_dir}" -maxdepth 1 -type f -name '*.sh' -print0 | sort -z)

    return "${status}"
}

# -------------------------------------------------------------------
# CLI wrapper. Used both by operators for inspection and by
# modules/00-profile-env.sh (which invokes the `env` subcommand).
# R14: the `env` and `show` subcommands route AMD submodel names
# (genoa-9654, genoa-9354, bergamo-9754, siena-8534pn, turin-9755)
# to profile_lookup_amd and profile_export_env_amd. profile_resolve
# accepts their ints (5..8) and family aliases (genoa/bergamo/siena/
# turin) so operators can set STEALTHVM_PROFILE=5 or =genoa too.
# -------------------------------------------------------------------
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    cmd="${1:-list}"; shift || true
    case "${cmd}" in
        list|--list)
            printf '%-14s %-3s %-12s %-20s %-4s %-12s %-2s %s\n' \
                NAME INT CPUID ARCH_CAP RATE CTLS2 SC FIXED
            for k in off adl-p rpl-s skx-sp clx-sp icx-sp spr-sp; do
                IFS='|' read -r -a r <<<"${STEALTHVM_PROFILE_ROWS[${k}]}"
                printf '%-14s %-3s %-12s %-20s %-4s %-12s %-2s %s\n' \
                    "${r[0]}" "${r[1]}" "${r[2]}" "${r[3]}" \
                    "${r[4]}" "${r[5]}" "${r[6]}" "${r[7]}"
            done
            printf '%-14s %-3s %-12s %-20s %-4s %-12s %-2s %s\n' \
                genoa-9654   5 '-' '-' '-' '-' '-' '-'
            printf '%-14s %-3s %-12s %-20s %-4s %-12s %-2s %s\n' \
                genoa-9354   5 '-' '-' '-' '-' '-' '-'
            printf '%-14s %-3s %-12s %-20s %-4s %-12s %-2s %s\n' \
                bergamo-9754 6 '-' '-' '-' '-' '-' '-'
            printf '%-14s %-3s %-12s %-20s %-4s %-12s %-2s %s\n' \
                siena-8534pn 7 '-' '-' '-' '-' '-' '-'
            printf '%-14s %-3s %-12s %-20s %-4s %-12s %-2s %s\n' \
                turin-9755   8 '-' '-' '-' '-' '-' '-'
            ;;
        show)
            name=$(profile_resolve "${1:-}") || exit 1
            case "${name}" in
                genoa-9654|genoa-9354|bergamo-9754|siena-8534pn|turin-9755)
                    profile_export_env_amd "${name}"
                    ;;
                *)
                    printf '%s\n' "${STEALTHVM_PROFILE_ROWS[${name}]}" | tr '|' '\n'
                    ;;
            esac
            ;;
        env)
            name=$(profile_resolve "${1:-}") || exit 1
            case "${name}" in
                genoa-9654|genoa-9354|bergamo-9754|siena-8534pn|turin-9755)
                    profile_export_env_amd "${name}"
                    ;;
                *)
                    profile_export_env "${name}"
                    ;;
            esac
            ;;
        int-to-name)
            # Given a profile INT, return the FIRST canonical name whose
            # int field matches. Useful when kvm.ko module params carry
            # the integer and operator wants the human form. R14: also
            # handles AMD ints 5..8 via the family flagship.
            want="${1:?int}"
            case "${want}" in
                5) printf 'genoa-9654\n'   ; exit 0 ;;
                6) printf 'bergamo-9754\n' ; exit 0 ;;
                7) printf 'siena-8534pn\n' ; exit 0 ;;
                8) printf 'turin-9755\n'   ; exit 0 ;;
            esac
            for k in "${!STEALTHVM_PROFILE_ROWS[@]}"; do
                IFS='|' read -r -a r <<<"${STEALTHVM_PROFILE_ROWS[${k}]}"
                if [[ "${r[1]}" == "${want}" ]]; then
                    printf '%s\n' "${r[0]}"; exit 0
                fi
            done
            printf 'no row with int=%s\n' "${want}" >&2; exit 1
            ;;
        name-to-int)
            name=$(profile_resolve "${1:-}") || exit 1
            case "${name}" in
                genoa-9654|genoa-9354|bergamo-9754|siena-8534pn|turin-9755)
                    profile_amd_int "${name}"
                    ;;
                *)
                    profile_int "${name}"
                    ;;
            esac
            ;;
        validate)
            # Usage: profile-corpus.sh validate [REPO_ROOT] [ACTIVE_PROFILE]
            profile_validate_modules "${1:-}" "${2:-}"
            ;;
        resolve)
            profile_resolve "${1:-}"
            ;;
        help|--help|-h)
            cat <<EOF
usage: $0 <subcommand> [args]

subcommands:
  list                     Print the full corpus as a table.
  show <profile>           Print one row's fields, one per line.
  env  <profile>           Print the /opt/stealthvm/profile-env body.
  resolve <in>             Canonicalise a user-supplied name/int/alias.
  int-to-name <int>        First canonical name matching an int.
  name-to-int <name>       Canonical int for a name.
  validate [repo] [active] Grep modules/*.sh for cross-row drift.

Known profiles (Intel): off adl-p rpl-s skx-sp clx-sp icx-sp spr-sp
Known profiles (AMD):   genoa-9654 genoa-9354 bergamo-9754 siena-8534pn turin-9755
EOF
            ;;
        *)
            # Treat as a profile name, same as `show`.
            name=$(profile_resolve "${cmd}") || exit 1
            case "${name}" in
                genoa-9654|genoa-9354|bergamo-9754|siena-8534pn|turin-9755)
                    profile_export_env_amd "${name}"
                    ;;
                *)
                    printf '%s\n' "${STEALTHVM_PROFILE_ROWS[${name}]}" | tr '|' '\n'
                    ;;
            esac
            ;;
    esac
fi

# R13: profile-env writer body moved to modules/00-profile-env.sh
