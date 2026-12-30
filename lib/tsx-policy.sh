#!/usr/bin/env bash
# lib/tsx-policy.sh -- StealthVM TSX_CTRL <-> guest CPUID (RTM/HLE) policy resolver
#
# PURPOSE
#   Single, reusable decision for keeping the guest-visible TSX feature
#   enumeration coherent with the effective IA32_TSX_CTRL (MSR 0x122) value.
#
#   The corpus (templates/profile-corpus.sh profile_tsx_ctrl) derives
#   STEALTHVM_PROFILE_TSX_CTRL from the profile integer; module 00 writes it
#   into /opt/stealthvm/profile-env; the KVM shaping patches
#   (patches/kvm/sidechan-msrs.patch, tsx-ctrl-write-shadow.patch) make
#   RDMSR(0x122) return that same value. But the generated libvirt <cpu>
#   (modules/06-xml-generate.sh) uses mode='host-passthrough', so unless we
#   say otherwise the guest advertises CPUID.7.0:EBX RTM(bit11)/HLE(bit4)
#   straight from the host. A guest that sees RTM=1/HLE=1 while
#   IA32_TSX_CTRL.RTM_DISABLE=1 is self-contradictory. This library is the
#   one place that maps an effective TSX_CTRL value to the RTM/HLE CPU
#   feature policy so every consumer agrees.
#
# IA32_TSX_CTRL (MSR 0x122) bit layout (Intel SDM Vol 4, Table 2-2):
#   bit 0  RTM_DISABLE      -> XBEGIN/XEND #UD on bare metal (whole core)
#   bit 1  TSX_CPUID_CLEAR  -> CPUID.(EAX=7,ECX=0):EBX RTM/HLE read as 0
#   bits [63:2] reserved (RAZ/WI on real silicon).
#
# DECISION (value-driven; see tests/tsx-policy-test.sh)
#   effective TSX_CTRL bit0 OR bit1 set  -> guest CPUID must NOT advertise
#                                           RTM or HLE   (policy "disable")
#   neither bit set                      -> leave RTM/HLE as host/model
#                                           advertises   (policy "host")
#   This mirrors the kernel's own guest-CPUID masking in
#   arch/x86/kvm/cpuid.c (TSX_CTRL_CPUID_CLEAR -> *ebx &= ~(RTM|HLE)) and
#   extends it to RTM_DISABLE so a profile that blocks XBEGIN never leaves a
#   dangling RTM CPUID bit (an explicit QA/persona-coherence choice).
#
# HOST XBEGIN/XEND LIMITATION (honest scope)
#   Clearing the CPUID bits does NOT stop a guest that executes XBEGIN from
#   succeeding: XBEGIN is not CPUID-gated, and KVM cannot make XBEGIN #UD per
#   guest (there is no per-VM VMCS control for TSX; the only lever is the
#   host's own IA32_TSX_CTRL.RTM_DISABLE, which affects the whole physical
#   core incl. the host). Full "CPUID says RTM=0 AND XBEGIN #UDs" parity
#   therefore requires the HOST to actually have TSX disabled (microcode
#   tsx=off / RTM fused off). stealthvm_tsx_host_state()/stealthvm_tsx_preflight()
#   detect and warn about this; they NEVER claim to guarantee XBEGIN #UD.
#
# USAGE
#   Sourced by lib/common.sh (so every module that sources common.sh has the
#   helpers). Pure functions, no global side effects, idempotent source.
#   Standalone:   . "${STEALTHVM_ROOT}/lib/tsx-policy.sh"

# Guard: source once. `return` works when sourced; the `|| exit 0` keeps a
# stray direct-exec from falling through.
if [[ -n "${_STEALTHVM_TSX_POLICY_LOADED:-}" ]]; then
    return 0 2>/dev/null || exit 0
fi
_STEALTHVM_TSX_POLICY_LOADED=1

# stealthvm_tsx_ctrl_to_int <value>
#   Normalize a TSX_CTRL value to a decimal integer on stdout. Accepts
#   0x-prefixed hex, plain decimal, and an optional C integer suffix
#   (U/L/UL/ULL, any case) as used by the kernel #defines. Surrounding
#   whitespace is tolerated. Prints nothing and returns 1 on an
#   unparseable value (so callers can treat garbage as "no request").
stealthvm_tsx_ctrl_to_int() {
    local v="${1-}"
    v="${v//[[:space:]]/}"
    [[ -n "$v" ]] || return 1
    # Drop up to three trailing C integer-suffix letters (ULL/UL/LL/...).
    v="${v%[uUlL]}"; v="${v%[uUlL]}"; v="${v%[uUlL]}"
    [[ -n "$v" ]] || return 1
    if [[ "$v" =~ ^0[xX][0-9a-fA-F]+$ ]]; then
        printf '%d\n' "$((16#${v#0[xX]}))"
    elif [[ "$v" =~ ^[0-9]+$ ]]; then
        printf '%d\n' "$((10#$v))"
    else
        return 1
    fi
}

# stealthvm_tsx_has_rtm_disable <value>   -> exit 0 if bit0 set, 1 if clear,
# stealthvm_tsx_has_cpuid_clear <value>      2 if the value is unparseable.
stealthvm_tsx_has_rtm_disable() {
    local n; n="$(stealthvm_tsx_ctrl_to_int "${1-}")" || return 2
    (( (n & 0x1) != 0 ))
}
stealthvm_tsx_has_cpuid_clear() {
    local n; n="$(stealthvm_tsx_ctrl_to_int "${1-}")" || return 2
    (( (n & 0x2) != 0 ))
}

# stealthvm_tsx_clears_guest_cpuid <value>
#   Exit 0 (true) when the effective TSX_CTRL requests RTM_DISABLE (bit0) OR
#   TSX_CPUID_CLEAR (bit1) -> the guest CPUID must not advertise RTM/HLE.
#   Exit 1 when neither bit is set. Exit 2 on an unparseable value.
stealthvm_tsx_clears_guest_cpuid() {
    local n; n="$(stealthvm_tsx_ctrl_to_int "${1-}")" || return 2
    (( (n & 0x3) != 0 ))
}

# stealthvm_tsx_rtm_hle_policy <value> [override]
#   Print the RTM/HLE CPU-feature policy for libvirt:
#     "disable" -> emit <feature policy='disable' name='rtm'|'hle'/>
#     "host"    -> emit nothing (host-passthrough/model advertises as-is)
#   override (optional): auto (default; value-driven) | disable | passthrough.
#
#   M8 (platform report): FAIL CLOSED. Two inputs used to silently fall through
#   to "host" (keep advertising RTM/HLE) -- the exact "never silently advertise"
#   violation this library warns against:
#     * an UNKNOWN override (e.g. a typo like "disabled"), and
#     * an UNPARSEABLE effective TSX_CTRL value.
#   Both now print the CONSERVATIVE policy "disable" (hide guest RTM/HLE), warn
#   on stderr, and return non-zero so a caller that checks the status still sees
#   the error. A KNOWN passthrough/host/keep override stays "host" (an explicit,
#   valid operator decision, not fail-open).
stealthvm_tsx_rtm_hle_policy() {
    local value="${1-}" override="${2:-auto}"
    case "${override,,}" in
        disable)                 printf 'disable\n'; return 0 ;;
        passthrough|host|keep)   printf 'host\n';    return 0 ;;
        auto|'')                 : ;;
        *)
            printf 'disable\n'
            echo "[tsx-policy] WARNING: unknown TSX RTM/HLE override='${override}'; failing closed to policy=disable (hiding guest RTM/HLE). Valid overrides: auto|disable|passthrough." >&2
            return 1 ;;
    esac
    local rc
    stealthvm_tsx_clears_guest_cpuid "$value"; rc=$?
    case "$rc" in
        0) printf 'disable\n'; return 0 ;;   # bit0/bit1 set -> hide RTM/HLE
        1) printf 'host\n';    return 0 ;;   # parseable, neither bit -> host
        *)
            # Unparseable effective value: do NOT fall through to 'host'. Hide
            # RTM/HLE conservatively + warn + return non-zero. (stealthvm_tsx_
            # preflight separately surfaces rc=3 for operator diagnostics.)
            printf 'disable\n'
            echo "[tsx-policy] WARNING: effective TSX_CTRL='${value:-<unset>}' is unparseable; failing closed to policy=disable (hiding guest RTM/HLE)." >&2
            return 1 ;;
    esac
}

# stealthvm_tsx_cpu_feature_xml <value> [indent] [override]
#   Print the libvirt <cpu> child <feature> lines that align guest CPUID
#   RTM/HLE with the effective TSX_CTRL. Emits exactly the rtm then hle
#   disable lines when the policy is "disable"; emits NOTHING otherwise.
#   Only ever touches rtm/hle -> all other CPU features are left untouched.
#   indent defaults to 4 spaces (the module-06 <cpu> child indent).
#   M8: an unknown override or unparseable value now resolves to policy=disable
#   (fail closed), so this helper EMITS the rtm/hle disable lines in that case
#   rather than silently emitting nothing (which would advertise RTM/HLE).
stealthvm_tsx_cpu_feature_xml() {
    local value="${1-}" indent="${2:-    }" override="${3:-auto}" pol
    pol="$(stealthvm_tsx_rtm_hle_policy "$value" "$override")" || true
    [[ "$pol" == "disable" ]] || return 0
    printf "%s<feature policy='disable' name='rtm'/>\n" "$indent"
    printf "%s<feature policy='disable' name='hle'/>\n" "$indent"
}

# ---------------------------------------------------------------------------
# Host TSX-disable detection (best-effort, never fails, no tool is required).
# Used to tell the operator whether XBEGIN #UD parity actually holds.
# ---------------------------------------------------------------------------

# _stealthvm_tsx_host_probe
#   Print "<state>\t<evidence>" where state is disabled|active|unknown.
#   Probes, most authoritative first, and stops at the first conclusive
#   signal. Every probe is guarded so a missing tool/file/sysfs (this static
#   Windows env, an unprivileged shell, a non-Linux host) degrades to
#   "unknown" rather than erroring.
#
#   Lookup locations are overridable (defaulting to the real kernel paths) so
#   the probe is unit-testable with synthetic fixtures:
#     _STEALTHVM_TSX_RDMSR_CMD    command printing MSR 0x122 as hex
#                                (default "rdmsr -p 0 0x122"; empty = skip)
#     _STEALTHVM_TSX_TAA_PATH     sysfs tsx_async_abort file
#     _STEALTHVM_TSX_DEBUGFS_PATH debugfs x86/tsx_ctrl file
#     _STEALTHVM_TSX_CPUINFO_PATH /proc/cpuinfo
_stealthvm_tsx_host_probe() {
    local ev="" raw c n
    local rdmsr_cmd="${_STEALTHVM_TSX_RDMSR_CMD-rdmsr -p 0 0x122}"
    local taa="${_STEALTHVM_TSX_TAA_PATH:-/sys/devices/system/cpu/vulnerabilities/tsx_async_abort}"
    local dbg="${_STEALTHVM_TSX_DEBUGFS_PATH:-/sys/kernel/debug/x86/tsx_ctrl}"
    local cpuinfo="${_STEALTHVM_TSX_CPUINFO_PATH:-/proc/cpuinfo}"

    # 1. rdmsr 0x122 (authoritative: bit0 RTM_DISABLE => XBEGIN #UDs).
    if [[ -n "$rdmsr_cmd" ]] && command -v "${rdmsr_cmd%% *}" >/dev/null 2>&1; then
        raw="$($rdmsr_cmd 2>/dev/null | tr -d '[:space:]')" || raw=""
        if [[ "$raw" =~ ^[0-9a-fA-F]+$ ]]; then
            n=$((16#$raw))
            if (( (n & 0x1) != 0 )); then
                printf 'disabled\trdmsr 0x122=0x%s (RTM_DISABLE set)\n' "$raw"; return 0
            fi
            printf 'active\trdmsr 0x122=0x%s (RTM_DISABLE clear)\n' "$raw"; return 0
        fi
    fi

    # 2. sysfs TAA mitigation status.
    if [[ -r "$taa" ]]; then
        c="$(cat "$taa" 2>/dev/null)" || c=""
        case "$c" in
            *"TSX disabled"*)
                printf 'disabled\ttsx_async_abort="%s"\n' "$c"; return 0 ;;
            *"Clear CPU buffers"*|*Vulnerable*)
                printf 'active\ttsx_async_abort="%s"\n' "$c"; return 0 ;;
        esac
        ev="tsx_async_abort=\"$c\""
    fi

    # 3. debugfs x86/tsx_ctrl (task-mentioned; format is lenient).
    if [[ -r "$dbg" ]]; then
        c="$(cat "$dbg" 2>/dev/null)" || c=""
        case "${c,,}" in
            *rtm_disable*|*disabled*|*"= 3"*|*":3"*)
                printf 'disabled\ttsx_ctrl="%s"\n' "$c"; return 0 ;;
        esac
        ev="${ev:+$ev; }tsx_ctrl=\"$c\""
    fi

    # 4. /proc/cpuinfo rtm flag (positive signal only: present => usable).
    if [[ -r "$cpuinfo" ]]; then
        if grep -qiw rtm "$cpuinfo" 2>/dev/null; then
            printf 'active\t/proc/cpuinfo advertises the rtm flag\n'; return 0
        fi
        ev="${ev:+$ev; }/proc/cpuinfo has no rtm flag (inconclusive)"
    fi

    printf 'unknown\t%s\n' "${ev:-no host TSX interface available (static / non-Linux / unprivileged env)}"
    return 0
}

# stealthvm_tsx_host_state         -> disabled | active | unknown
# stealthvm_tsx_host_state_detail  -> the evidence string
stealthvm_tsx_host_state()        { _stealthvm_tsx_host_probe | cut -f1; }
stealthvm_tsx_host_state_detail() { _stealthvm_tsx_host_probe | cut -f2-; }

# stealthvm_tsx_preflight <effective_value>
#   Diagnostic for the host XBEGIN/XEND limitation. Non-fatal by contract.
#   Prints a one-line verdict to stdout; detailed guidance to stderr.
#   Return codes:
#     0  -> no RTM/HLE request, or host TSX confirmed disabled (parity holds)
#     10 -> RTM/HLE cleared but host TSX ACTIVE   (XBEGIN still works -> tell)
#     11 -> RTM/HLE cleared but host TSX UNKNOWN   (cannot confirm parity)
#     3  -> effective value unparseable (treated as no request)
stealthvm_tsx_preflight() {
    local v="${1-}" state detail
    if ! stealthvm_tsx_ctrl_to_int "$v" >/dev/null 2>&1; then
        printf 'tsx-preflight: effective TSX_CTRL=%q is unparseable; treating as no RTM/HLE request\n' "${v:-<unset>}"
        echo "[tsx-preflight] WARNING: could not parse effective TSX_CTRL=${v:-<unset>}" >&2
        return 3
    fi
    if ! stealthvm_tsx_clears_guest_cpuid "$v"; then
        printf 'tsx-preflight: effective TSX_CTRL=%s requests neither RTM_DISABLE nor TSX_CPUID_CLEAR; no host-TSX dependency\n' "$v"
        return 0
    fi
    state="$(stealthvm_tsx_host_state)"
    detail="$(stealthvm_tsx_host_state_detail)"
    case "$state" in
        disabled)
            printf 'tsx-preflight: effective TSX_CTRL=%s; host TSX disabled (%s); CPUID RTM/HLE cleared AND XBEGIN #UD parity holds\n' "$v" "$detail"
            return 0 ;;
        active)
            printf 'tsx-preflight: WARN effective TSX_CTRL=%s but host TSX ACTIVE (%s)\n' "$v" "$detail"
            {
                echo "[tsx-preflight] WARNING: profile requests RTM_DISABLE/TSX_CPUID_CLEAR (TSX_CTRL=${v})."
                echo "[tsx-preflight]   Guest CPUID.7.0:EBX RTM/HLE are cleared in the CPU definition, but the HOST"
                echo "[tsx-preflight]   still has TSX silicon ACTIVE. KVM cannot make XBEGIN/XEND #UD per guest, so a"
                echo "[tsx-preflight]   guest that executes XBEGIN can still begin/abort a transaction -- CPUID(RTM=0)"
                echo "[tsx-preflight]   while XBEGIN works is a detectable inconsistency."
                echo "[tsx-preflight]   Full XBEGIN #UD parity REQUIRES host TSX disabled (microcode tsx=off, or RTM"
                echo "[tsx-preflight]   fused off). This tool does NOT and CANNOT guarantee XBEGIN #UD from the guest side."
            } >&2
            return 10 ;;
        *)
            printf 'tsx-preflight: WARN effective TSX_CTRL=%s but host TSX state UNKNOWN (%s)\n' "$v" "$detail"
            {
                echo "[tsx-preflight] WARNING: profile requests RTM_DISABLE/TSX_CPUID_CLEAR (TSX_CTRL=${v}) but the host"
                echo "[tsx-preflight]   TSX state could not be determined (${detail})."
                echo "[tsx-preflight]   Guest CPUID RTM/HLE are cleared, but XBEGIN #UD parity holds ONLY if the host"
                echo "[tsx-preflight]   actually has TSX disabled (tsx=off / RTM fused off). Verify on the host with"
                echo "[tsx-preflight]   'rdmsr 0x122' (bit0 = RTM_DISABLE) or"
                echo "[tsx-preflight]   /sys/devices/system/cpu/vulnerabilities/tsx_async_abort."
            } >&2
            return 11 ;;
    esac
}
