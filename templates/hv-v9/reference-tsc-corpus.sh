#!/usr/bin/env bash
# templates/hv-v9/reference-tsc-corpus.sh -- StealthVM R10 D3 (corrected)
#
# ----------------------------------------------------------------------
# WHY NO HARDCODED GPAs
# ----------------------------------------------------------------------
# The initial R10 draft of this corpus pinned SIMP/SIEFP/REFERENCE_TSC
# at profile-stable GPAs in the 0xFEC50000..0xFED72000 band. Those GPAs
# collide with the x86 platform MMIO hole:
#
#   0xFEC00000 .. 0xFECFFFFF  IOAPIC               (conflicts: all SIMP*)
#   0xFED00000 .. 0xFED003FF  HPET                 (conflicts: SIMP/SIEFP/
#                                                   REF_TSC @ 0xFED5x/6x/7x)
#   0xFED40000 .. 0xFED44FFF  TPM (fTPM/dTPM)      (conflicts: SIEFP/REF_TSC
#                                                   on some hosts)
#   0xFEE00000 .. 0xFEE00FFF  LAPIC (xAPIC MMIO)
#   0xFEF00000 .. 0xFEFFFFFF  reserved platform MMIO
#
# More importantly, pinning these GPAs is NOT how Hyper-V works. Per
# the TLFS (ch. 11 SynIC, ch. 12 SynTimers, 7.8.4 Reference TSC) the
# SIMP / SIEFP / REFERENCE_TSC pages are 4KiB GUEST-RAM pages that the
# guest OS kernel allocates for itself (via kmalloc, __get_free_page,
# HvAllocatePages, ExAllocatePoolWithTag, etc.) and whose GPA it then
# writes into the corresponding Hyper-V MSR:
#
#   HV_X64_MSR_SIMP          (0x40000081)  bits [63:12] = SIMP GPFN
#   HV_X64_MSR_SIEFP         (0x40000082)  bits [63:12] = SIEFP GPFN
#   HV_X64_MSR_REFERENCE_TSC (0x40000021)  bits [63:12] = REF_TSC GPFN
#
# The low bit of each MSR is the enable bit. On the 0 -> 1 enable-bit
# transition the hypervisor is required to zero-initialise the page at
# the GPA the guest just handed it (for REFERENCE_TSC, additionally
# populate the sequence/scale/offset layout). On the 1 -> 0 transition
# it must stop writing the page but MUST NOT touch the memory - the
# page is guest RAM and the guest kernel owns it.
#
# Hardcoding GPAs here would either (a) write into real MMIO and brick
# the guest, or (b) fight the guest allocator and produce a fingerprint
# no real Windows host emits. Both are worse than the R9 baseline.
#
# ----------------------------------------------------------------------
# WHAT THIS CORPUS DOES INSTEAD
# ----------------------------------------------------------------------
# It publishes the EXPECTED PAGE STRUCTURE that the kernel patches
# MUST honour when the guest hands them a RAM GPA. No GPA constants.
#
#   SIMP page   - 16 message slots x 256 bytes (one slot per SINTx)
#                 slot layout: 16B HV_MESSAGE_HEADER + 240B payload
#   SIEFP page  - 16 event-flag slots x 256 bytes (one per SINTx)
#   REF_TSC page- TLFS 7.8.4:
#                   u32 tsc_sequence  @ off 0   (0 = "invalid, fall
#                                               back to HV_X64_MSR_
#                                               TIME_REF_COUNT")
#                   u32 reserved      @ off 4
#                   u64 tsc_scale     @ off 8
#                   s64 tsc_offset    @ off 16
#                   u8  pad[4072]     @ off 24
#
# These are HARDWARE / TLFS-DEFINED layouts - they do not vary by
# profile and do not depend on the host.
#
# ----------------------------------------------------------------------
# USAGE
# ----------------------------------------------------------------------
#   reference-tsc-corpus.sh {simp|siefp|ref_tsc} <profile>
#       Legacy GPA entry points. ALWAYS return "0x0" - the sentinel
#       value that modules/30-hv-v9-persona.sh and the kernel patches
#       interpret as "accept any guest-allocated RAM GPA; do not pin."
#       Kept so modules/30-hv-v9-persona.sh and stealthvm.conf.example
#       (STEALTHVM_HV_V9_SIMP_GPA / _SIEFP_GPA defaults of 0x0) work
#       unchanged.
#
#   reference-tsc-corpus.sh layout {simp|siefp|ref_tsc}
#       Emit newline-delimited KEY=VALUE pairs describing the page's
#       structural layout. These are the invariants the kernel patches
#       enforce when zeroing / populating the page.
#
#   reference-tsc-corpus.sh list | --list
#       Human-readable summary of every table.
# ----------------------------------------------------------------------
set -u

simp_gpa()    { printf '0x0\n'; }   # dynamic: guest-kernel-allocated RAM
siefp_gpa()   { printf '0x0\n'; }   # dynamic: guest-kernel-allocated RAM
ref_tsc_gpa() { printf '0x0\n'; }   # dynamic: guest-kernel-allocated RAM

simp_layout() {
    cat <<'EOF'
# SIMP page layout (Hyper-V TLFS ch. 11, SynIC message page)
PAGE_SIZE=4096
SLOT_COUNT=16
SLOT_SIZE=256
MSG_HEADER_SIZE=16
MSG_PAYLOAD_SIZE=240
# Kernel-patch invariant: on HV_X64_MSR_SIMP enable (0 -> 1), zero all
# 4096 bytes at the guest-provided GPA. Do NOT allocate; do NOT pin;
# do NOT validate that the GPA is "stable" across migration.
EOF
}

siefp_layout() {
    cat <<'EOF'
# SIEFP page layout (Hyper-V TLFS ch. 11, SynIC event-flags page)
PAGE_SIZE=4096
SLOT_COUNT=16
SLOT_SIZE=256
# Kernel-patch invariant: on HV_X64_MSR_SIEFP enable (0 -> 1), zero all
# 4096 bytes at the guest-provided GPA. Flags are cleared on enable;
# they are set only by HvSignalEvent / HvPostMessage code paths.
EOF
}

ref_tsc_layout() {
    cat <<'EOF'
# REFERENCE_TSC page layout (Hyper-V TLFS 7.8.4)
PAGE_SIZE=4096
TSC_SEQUENCE_OFF=0
TSC_SEQUENCE_SIZE=4
TSC_RESERVED_OFF=4
TSC_RESERVED_SIZE=4
TSC_SCALE_OFF=8
TSC_SCALE_SIZE=8
TSC_OFFSET_OFF=16
TSC_OFFSET_SIZE=8
PAD_OFF=24
PAD_SIZE=4072
INVALID_SEQUENCE=0x00000000
# Kernel-patch invariant: on HV_X64_MSR_REFERENCE_TSC enable (0 -> 1),
# write to the guest-provided GPA:
#   tsc_sequence = 1 (any non-zero value; increment on every scale/offset
#                     update - sequence 0 means "invalid, fall back to
#                     HV_X64_MSR_TIME_REF_COUNT")
#   reserved     = 0
#   tsc_scale    = (10^9 << 64) / tsc_frequency_hz
#   tsc_offset   = 0 (or current migration delta on live-migrate)
#   pad[4072]    = 0
# Seqlock discipline (TLFS 7.8.4):
#   1. sequence = 0           (writer begins)
#   2. write scale, offset
#   3. sequence = N (N != 0)  (writer ends)
EOF
}

field="${1:-list}"
profile="${2:-off}"

case "${field}" in
    simp)    simp_gpa ;;
    siefp)   siefp_gpa ;;
    ref_tsc) ref_tsc_gpa ;;
    layout)
        case "${profile}" in
            simp)    simp_layout ;;
            siefp)   siefp_layout ;;
            ref_tsc) ref_tsc_layout ;;
            *) echo "usage: $0 layout {simp|siefp|ref_tsc}" >&2; exit 2 ;;
        esac
        ;;
    list|--list)
        printf '# SIMP / SIEFP / REFERENCE_TSC are guest-RAM pages the\n'
        printf '# guest kernel allocates. GPAs are NOT pinned by profile.\n'
        printf '# This corpus only publishes the per-table page layouts.\n\n'
        printf '=== SIMP ===\n';    simp_layout;    printf '\n'
        printf '=== SIEFP ===\n';   siefp_layout;   printf '\n'
        printf '=== REF_TSC ===\n'; ref_tsc_layout; printf '\n'
        printf '# Legacy GPA entry points (always 0x0 = "dynamic"):\n'
        printf 'SIMP_GPA=%s\n'    "$(simp_gpa)"
        printf 'SIEFP_GPA=%s\n'   "$(siefp_gpa)"
        printf 'REF_TSC_GPA=%s\n' "$(ref_tsc_gpa)"
        ;;
    *)
        echo "usage: $0 {simp|siefp|ref_tsc} <profile>" >&2
        echo "       $0 layout {simp|siefp|ref_tsc}" >&2
        echo "       $0 list" >&2
        exit 2
        ;;
esac
