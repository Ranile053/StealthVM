#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# modules/37-amd-ibs-shaping.sh -- StealthVM R17 dedicated AMD IBS shaping.
#
# PURPOSE
#   AMD Instruction-Based Sampling (IBS) is a hardware performance-monitor
#   feature of every Zen core. It exposes a 10-MSR window
#   (0xC0011030..0xC0011039) that holds the fetch-side and op-side state
#   from the last sample pass. Those MSRs are architecturally RW from
#   ring 0; the perf_events subsystem programs them on sample-start and
#   leaves them armed if it is torn down mid-sample. On a cold physical
#   host the enable bits (IBS_FETCH_CTL[48] and IBS_OP_CTL[17]) are clear
#   and the data words are zero, but on a KVM host where oprofile /
#   perf-top / amduprof last touched IBS the residual state leaks straight
#   into any guest that reads the MSRs via the MSR-passthrough fallback
#   path (i.e. when the persona-intercept layer is disabled).
#
#   R16 F7 C landed the operator-visible knob STEALTHVM_AMD_IBS_SHADOW_RESET
#   and a reader shim at modules/34-amd-msr-shaping.sh:61 that only logged
#   the request -- the shaping proper was deferred. R17 ships the dedicated
#   shaping module. When the knob is 1 and the active profile is AMD
#   base-family, module 37 writes zero to every IBS MSR on every host CPU
#   so the guest starts from a "quiescent IBS window" regardless of what
#   perf state the host was in before the VM was booted.
#
#   The actual persona layer that intercepts guest reads of these MSRs
#   remains a kvm.ko concern and ships separately (patches/kvm/amd-ibs-
#   corpus.patch, not R17). Module 37 is the host-side quiesce pass that
#   keeps the MSR-passthrough fallback coherent with a fresh boot.
#
# IBS MSRS SHAPED  (AMD PPR for Family 19h, Zen4; identical on Zen5 Family 1Ah)
#   0xC0011030  IBS_FETCH_CTL        -- fetch-side enable + max count
#   0xC0011031  IBS_FETCH_LINADDR    -- fetch linear address (RIP of sample)
#   0xC0011032  IBS_FETCH_PHYSADDR   -- fetch physical address
#   0xC0011033  IBS_OP_CTL           -- op-side enable + max count
#   0xC0011034  IBS_OP_RIP           -- op RIP (retired instruction pointer)
#   0xC0011035  IBS_OP_DATA          -- op branch/completion status
#   0xC0011036  IBS_OP_DATA2         -- op NB flags / remote-CCX hit flags
#   0xC0011037  IBS_OP_DATA3         -- op DC load/store status + latency
#   0xC0011038  IBS_DC_LINADDR       -- DC linear address
#   0xC0011039  IBS_DC_PHYSADDR      -- DC physical address
#
# OPERATOR CONTRACT
#   Gated by STEALTHVM_AMD_IBS_SHADOW_RESET (see stealthvm.conf.example and
#   conf/stealthvm.conf.d/30-r11-amd.conf). Default 0 (no-op). 1 performs
#   the zero-write pass. There is no uninstall path -- zero is strictly
#   weaker than any live IBS state the host could have left in those MSRs,
#   so nothing is "undone" by a subsequent cold boot (the BIOS leaves IBS
#   disabled anyway).
#
# PROFILE GATE
#   Short-circuits with exit 0 when STEALTHVM_PROFILE_NAME is not an AMD
#   base-family profile (genoa / bergamo / siena / turin, incl. SKU
#   suffixes). Also uses the shared vendor_rewrite gate
#   stealthvm_require_vendor_rewrite_active -- the same helper that
#   modules 32 / 33 / 35 / 36 adopted in R16 F8 -- so m37 can never run on
#   a profile where R3 vendor rewrite has not been opted in.
#
# PREREQUISITES
#   * root (MSR nodes under /dev/cpu/*/msr are 0600 root:root).
#   * msr-tools' wrmsr(1) and the msr kernel module. The module
#     auto-modprobes msr so the first write does not die with ENODEV on
#     /dev/cpu/0/msr; if wrmsr is missing module 37 dies with an
#     actionable error (exit 65 = missing tooling).
#
# IDEMPOTENCY
#   wrmsr -a on a zero value is idempotent: a second run touches the same
#   MSRs but leaves them at the same zero value. No sentinel is needed and
#   no other module reads a sentinel from module 37.
#
# NON-GOALS
#   * Reading back the MSRs for verification (rdmsr would re-enable the
#     race against the kernel's own perf state). The intent is a single
#     synchronous zero-write pass; any racing writer (perf_events) will
#     re-arm IBS on its next sample, which is the correct behavior for a
#     host still doing perf work.
#   * CPU-family detection. The vendor_rewrite gate already filters to
#     AMD base families, and all four base families ship IBS; a non-Zen
#     AMD CPU would already have failed the module 00 profile lookup.

set -Eeuo pipefail

if [[ -z "${STEALTHVM_ROOT:-}" ]]; then
    _self="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
    if [[ -r "${_self}/lib/common.sh" ]]; then
        STEALTHVM_ROOT="${_self}"
    else
        STEALTHVM_ROOT="/opt/stealthvm"
    fi
    unset _self
fi
# shellcheck source=../lib/common.sh
source "${STEALTHVM_ROOT}/lib/common.sh"
# lib/common.sh sources lib/profile-env.sh (R14 M24) so
# stealthvm_require_vendor_rewrite_active is already in scope; source it
# again defensively for minimal bundles that strip the profile-env hook
# out of common.sh.
# shellcheck source=../lib/profile-env.sh
source "${STEALTHVM_ROOT}/lib/profile-env.sh"

MODULE_NAME="37-amd-ibs-shaping"
log_info "${MODULE_NAME}: starting"

# ── Profile gate ───────────────────────────────────────────────
: "${STEALTHVM_PROFILE_NAME:?${MODULE_NAME}: STEALTHVM_PROFILE_NAME unset (run modules/00-profile-env.sh first)}"

case "${STEALTHVM_PROFILE_NAME}" in
    genoa*|bergamo*|siena*|turin*)
        ;;
    *)
        log_info "${MODULE_NAME}: profile '${STEALTHVM_PROFILE_NAME}' is not AMD; nothing to do"
        exit 0
        ;;
esac

# ── Shared vendor_rewrite gate (modules 32/33/35/36 use the same helper) ──
if ! stealthvm_require_vendor_rewrite_active "${MODULE_NAME}"; then
    log_info "${MODULE_NAME}: vendor_rewrite gate closed; skipping AMD IBS shaping"
    exit 0
fi

# ── Operator switch ────────────────────────────────────────────
# Default 0 keeps module 37 strictly no-op, matching the R16 F7 C
# reader-shim contract: set this to 1 explicitly (in stealthvm.conf or
# conf/stealthvm.conf.d/30-r11-amd.conf) to opt into the zero-write pass.
: "${STEALTHVM_AMD_IBS_SHADOW_RESET:=0}"

if [[ "${STEALTHVM_AMD_IBS_SHADOW_RESET}" != "1" ]]; then
    log_info "${MODULE_NAME}: STEALTHVM_AMD_IBS_SHADOW_RESET=${STEALTHVM_AMD_IBS_SHADOW_RESET}; IBS shadow-reset disabled, nothing to do"
    exit 0
fi

# ── Preflight: root + wrmsr(1) ─────────────────────────────────
if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
    log_err "${MODULE_NAME}: must run as root to write MSR 0xC00110xx range (try: sudo ./install.sh --module 37-amd-ibs-shaping.sh)"
    exit 65
fi

if ! command -v wrmsr >/dev/null 2>&1; then
    log_err "${MODULE_NAME}: wrmsr(1) missing; install msr-tools (apt/dnf/pacman: msr-tools) then retry"
    exit 65
fi

# ── AR-40: host-suitability gate (0 writes when unverified) ────
# This module is already a strict no-op by default (AMD-profile + vendor_rewrite
# + STEALTHVM_AMD_IBS_SHADOW_RESET=1 triple opt-in). Before issuing ANY
# host-wide MSR write, additionally VERIFY the host is actually an AuthenticAMD
# part that advertises IBS. On a non-AMD host, or one without the IBS CPUID
# feature, make ZERO writes (fail closed) rather than sweeping wrmsr -a across
# every CPU and disturbing unrelated host state. Behaviour on a verified AMD+IBS
# host is unchanged (the intentional all-CPU symmetry is preserved).
_host_vendor="$(grep -m1 '^vendor_id' /proc/cpuinfo 2>/dev/null | awk '{print $3}')"
if [[ "${_host_vendor}" != "AuthenticAMD" ]]; then
    log_err "${MODULE_NAME}: host CPU vendor='${_host_vendor:-unknown}' != AuthenticAMD — refusing host-wide IBS writes (0 writes)"
    exit 66
fi
if ! grep -m1 '^flags' /proc/cpuinfo 2>/dev/null | grep -qw ibs; then
    log_err "${MODULE_NAME}: host CPU does not advertise the IBS feature (no 'ibs' flag) — refusing MSR writes (0 writes)"
    exit 66
fi

# ── Shape the MSRs ─────────────────────────────────────────────
# IBS MSR set per AMD PPR for Family 19h; same layout on Zen5 Family 1Ah.
# Order of writes is irrelevant (each MSR is independent), but the fetch-
# side is listed first for readability so the log mirrors the PPR table.
AMD_IBS_MSRS=(
    0xC0011030  # IBS_FETCH_CTL
    0xC0011031  # IBS_FETCH_LINADDR
    0xC0011032  # IBS_FETCH_PHYSADDR
    0xC0011033  # IBS_OP_CTL
    0xC0011034  # IBS_OP_RIP
    0xC0011035  # IBS_OP_DATA
    0xC0011036  # IBS_OP_DATA2
    0xC0011037  # IBS_OP_DATA3
    0xC0011038  # IBS_DC_LINADDR
    0xC0011039  # IBS_DC_PHYSADDR
)

# Zero-write every IBS MSR on every CPU. `wrmsr -a` dispatches to each
# CPU's /dev/cpu/N/msr node. Any failure is fatal: a partial write would
# leave an asymmetric IBS state across CPUs, so the error says how far it got.
# AR-40: honor STEALTHVM_DRY_RUN=1 to enumerate the intended writes and make
# ZERO host changes (lets an operator / CI verify the write count without
# touching MSRs).
if [[ "${STEALTHVM_DRY_RUN:-0}" == "1" ]]; then
    for msr in "${AMD_IBS_MSRS[@]}"; do
        log_info "${MODULE_NAME}: [dry-run] would wrmsr -a ${msr} 0x0 (no write performed)"
    done
    log_info "${MODULE_NAME}: [dry-run] 0 writes performed (would target ${#AMD_IBS_MSRS[@]} IBS MSRs on all host CPUs)"
    exit 0
fi

# Loading a kernel module changes the host too, so it comes after the dry-run exit.
# wrmsr auto-loads msr on most distros, but not in stripped bundles or
# when /dev/cpu/*/msr nodes are absent. Force-load so the first write does
# not race with modprobe-on-demand.
if ! modprobe msr 2>/dev/null; then
    log_warn "${MODULE_NAME}: modprobe msr returned non-zero; proceeding on the assumption msr is already present or built-in"
fi

msr_written=0
for msr in "${AMD_IBS_MSRS[@]}"; do
    if wrmsr -a "${msr}" 0x0 2>/dev/null; then
        msr_written=$((msr_written + 1))
    else
        log_err "${MODULE_NAME}: wrmsr -a ${msr} 0x0 failed (CPU may lack IBS; is this a Zen core?). INCOMPLETE: ${msr_written}/${#AMD_IBS_MSRS[@]} IBS MSRs were zeroed before it, and ${msr} may be zeroed on some CPUs only"
        exit 66
    fi
done

log_info "${MODULE_NAME}: zeroed ${msr_written}/${#AMD_IBS_MSRS[@]} IBS MSRs on all host CPUs (profile=${STEALTHVM_PROFILE_NAME})"
exit 0
