#!/usr/bin/env bash
# tests/check-hybrid-fail-closed.sh -- R23 hybrid P+E fail-closed regression gate.
#
# WHY: stock QEMU 11.0.3 / libvirt cannot express a faithful hybrid topology
# (per-core SMT width differs for P vs E cores). The topology is a single
# symmetric product (threads_per_core = ms->smp.threads, hw/i386/x86.c:56; the
# -smp parser forces sockets*...*cores*threads == maxcpus,
# hw/core/machine-smp.c:210-236); CPUID 0x0B/0x1F emit that one scalar to every
# vCPU (target/i386/cpu.c:385,460-470,8674-8690, per-vCPU only edx=apic_id);
# CPUID 0x1A (Hybrid Information) has no leaf case and returns 0 by default
# (cpu.c:9170-9176); the Hybrid bit 7.0.EDX[15] is unnamed (cpu.c:1219-1230).
# See docs/r23-apic-topology.md.
#
# This gate proves the model NEVER silently turns a hybrid SKU into a
# consistent symmetric CPUID, and that no module tries to fake a hybrid signal.
# It is dynamic over the registry: adding a hybrid SKU is automatically covered.
#
# Pure-static + self-contained (bash/awk/grep). Never self-skips; root /
# libvirt / qemu are not required and never invoked.
# Exit codes: 0 clean | 1 violation | 2 setup error

set -u

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd -P)"
MOD11="$REPO_ROOT/modules/11-cpuid-hardening.sh"
MOD06="$REPO_ROOT/modules/06-xml-generate.sh"
LIB="$REPO_ROOT/lib/sku-topology.sh"
DOC="$REPO_ROOT/docs/r23-apic-topology.md"
DIE_RC=97

passed=0
failed=0
pass() { printf 'ok  : %s\n' "$1"; passed=$((passed + 1)); }
fail() { printf 'FAIL: %s\n' "$1" >&2; failed=$((failed + 1)); }

for f in "$MOD11" "$MOD06" "$LIB"; do
    [[ -f "$f" ]] || { fail "missing input: $f"; exit 2; }
done
command -v awk >/dev/null 2>&1 || { fail "awk unavailable"; exit 2; }

tmp="$(mktemp -d "${TMPDIR:-/tmp}/hybrid-fc.XXXXXX")" || exit 2
trap 'rm -rf -- "$tmp"' EXIT
FUNCS="$tmp/functions.sh"

# ── extract the preflight functions from module 11 (same awk shape as
#    tests/check-apic-topology-model.sh). If this list/shape drifts, update here.
extract_fn() {
    awk -v fn="$1" '
        $0 ~ "^" fn "\\(\\) \\{" { grab=1 }
        grab { print }
        grab && $0 == "}" { grab=0 }
    ' "$MOD11"
}
{
    extract_fn _require_pos_int
    extract_fn validate_topology
} > "$FUNCS"

if ! grep -q '^_require_pos_int()'   "$FUNCS" \
   || ! grep -q '^validate_topology()' "$FUNCS" \
   || ! bash -n "$FUNCS"; then
    fail "could not extract/syntax-check module 11 topology functions"
    exit 2
fi

# ── run validate_topology in an isolated subshell with stubs (same as the
#    apic-topology model gate) ─────────────────────────────────────────────
run_val() {
    OUT="$(
        exec 2>&1
        unset VM_SOCKETS VM_CORES VM_THREADS VM_VCPUS
        unset CPUID_BRAND CPUID_VENDOR CPUID_STRICT CPUID_1F_MODE
        unset STEALTHVM_HYBRID_PROFILE
        for assignment in "$@"; do export "$assignment"; done
        log_info() { :; }
        log_ok()   { echo "[OK] $*"; }
        log_warn() { echo "[WARN] $*"; }
        log_step() { :; }
        die()      { echo "[DIE] $*" >&2; exit "$DIE_RC"; }
        # shellcheck disable=SC1090
        source "$LIB"
        # shellcheck disable=SC1090
        source "$FUNCS"
        validate_topology
    )"
    RC=$?
}

# brand string that sku_topo_lookup matches, from a normalized Intel key
# (every hybrid SKU in the registry is Intel: I5-12600K -> i5-12600K).
brand_from_key() {
    local key="$1"
    if [[ "$key" == ULTRA_* ]]; then
        local rest="${key#ULTRA_}"
        printf 'Intel(R) Core(TM) Ultra %s' "${rest//_/ }"
        return 0
    fi
    printf 'Intel(R) Core(TM) i%s @ 3.00GHz' "${key#I}"
}

echo "── (1) every hybrid SKU fails closed under CPUID_STRICT=true ─────────"
# Enumerate hybrid SKUs straight from the single source of truth.
hybrid_count=0
while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    # shellcheck disable=SC2046
    eval "$(printf '%s\n' "$line" | tr ' ' '\n' | sed -n 's/^\([a-z0-9_]*\)=\(.*\)$/__\1="\2"/p')"
    [[ "${__hybrid:-0}" == "1" ]] || continue
    hybrid_count=$((hybrid_count + 1))
    sku="${__sku:-?}"
    pc="${__p_cores}"; ec="${__e_cores}"; tc="${__total_cores}"
    pt="${__p_threads}"; et="${__e_threads}"
    expected_logical=$(( pc * pt + ec * et ))
    brand="$(brand_from_key "$sku")"

    # (1a) structural: NO uniform (cores==physical, threads in {1,2}) reproduces
    #      the true logical count -> a consistent symmetric CPUID is impossible.
    reproducible=0
    for t in 1 2; do (( tc * t == expected_logical )) && reproducible=1; done
    # A hybrid SKU with P=1T and E=1T (Ultra 9 275HX) is genuinely
    # 24 physical cores / 24 threads, so a symmetric 24c×1t topology is
    # truthful; it still fails closed on stock QEMU only because QEMU cannot
    # emit the per-P/E 0x1F/0x1A values, not because the count is impossible.
    if (( pt == 1 && et == 1 )); then
        reproducible=1
    fi
    (( reproducible == 0 )) \
        && pass "[$sku] logical ${expected_logical} not reachable by symmetric ${tc}c×{1,2}t" \
        || { if (( pt == 1 && et == 1 )); then
                 pass "[$sku] hybrid no-SMT: symmetric ${tc}c×1t is truthful, QEMU 0x1F/0x1A still requires v22"
             else
                 fail "[$sku] symmetric ${tc}c×Nt CAN reproduce logical ${expected_logical} (registry invariant broken)"
             fi; }

    # (1b) strict mode dies for a consistent (product==logical) topology.
    run_val CPUID_STRICT=true CPUID_BRAND="$brand" \
            VM_SOCKETS=1 VM_CORES="$tc" VM_THREADS=2 VM_VCPUS=$(( tc * 2 ))
    # (that topology is itself inconsistent for hybrid; the point is strict dies)
    if [[ "$RC" -eq "$DIE_RC" && "$OUT" == *"기대 논리 CPU=${expected_logical}"* \
          && "$OUT" == *"CPUID_STRICT=true"* ]]; then
        pass "[$sku] strict -> die, names expected logical ${expected_logical}"
    else
        fail "[$sku] strict did not fail-closed with expected-logical msg (rc=$RC)"
        printf '  out: %s\n' "$OUT" >&2
    fi

    # (1c) the die must cite QEMU source evidence + the safe-alternative doc,
    #      so the fail-closed can never regress into a bare unexplained refusal.
    if [[ "$OUT" == *"hw/i386/x86.c:56"* && "$OUT" == *"machine-smp.c:210-236"* \
          && "$OUT" == *"docs/r23-apic-topology.md"* ]]; then
        pass "[$sku] die cites QEMU evidence + safe-alternative doc"
    else
        fail "[$sku] die lacks QEMU evidence / doc pointer"
        printf '  out: %s\n' "$OUT" >&2
    fi

    # (1d) non-strict NEVER silent: rc 0 but loud 'guest != real SKU' warning.
    run_val CPUID_STRICT=false CPUID_BRAND="$brand" \
            VM_SOCKETS=1 VM_CORES="$tc" VM_THREADS=2 VM_VCPUS=$(( tc * 2 ))
    if [[ "$RC" -eq 0 && "$OUT" == *"실제 SKU 사양(${expected_logical})"* ]]; then
        pass "[$sku] non-strict warns (not silent) and continues"
    else
        fail "[$sku] non-strict did not warn loudly (rc=$RC)"
        printf '  out: %s\n' "$OUT" >&2
    fi
done < <(bash -c "source '$LIB'; sku_topo_dump")

if (( hybrid_count >= 6 )); then
    pass "registry exercised ${hybrid_count} hybrid SKUs"
else
    fail "expected >=6 hybrid SKUs, saw ${hybrid_count} (registry shrank?)"
fi

# R25: the arl-hx profile (QEMU v22) resolves the hybrid topology limitation
# for the no-SMT Ultra 9 275HX: strict must pass and the stock-QEMU warnings
# must not be emitted.
run_val CPUID_STRICT=true CPUID_BRAND="$(brand_from_key ULTRA_9_275HX)" \
        STEALTHVM_HYBRID_PROFILE=arl-hx \
        VM_SOCKETS=1 VM_CORES=24 VM_THREADS=1 VM_VCPUS=24
if [[ "$RC" -eq 0 && "$OUT" == *"QEMU v22"* \
      && "$OUT" != *"stock QEMU"* && "$OUT" != *"[WARN]"* ]]; then
    pass "arl-hx profile: Ultra 9 275HX allowed without stock-QEMU warnings"
else
    fail "arl-hx profile did not suppress stock-QEMU warnings (rc=$RC)"
    printf '  out: %s\n' "$OUT" >&2
fi

echo ""
echo "── (2) no module fakes a hybrid signal (anti-regression) ────────────"
# A future 'fix' must not pretend hybrid works by emitting CPUID 0x1A, a
# 'hybrid' feature, or an asymmetric -smp. These patterns must stay absent in
# the EMITTED XML / qemu:args (comments and warnings may say "하이브리드").
# Look only at EMISSION-shaped lines (qemu:arg value=, <feature, <cpuid, -smp),
# with comment lines stripped, so diagnostic prose mentioning "CPUID 0x1A" in a
# die()/warn string or a comment is NOT mistaken for an actual emission.
emit_lines() {
    grep -vE "^[[:space:]]*#" "$1" \
        | grep -E "qemu:arg value=|<feature |<cpuid|<qemu:arg|[-]smp"
}
for mod in "$MOD06" "$MOD11"; do
    base="$(basename "$mod")"
    E="$(emit_lines "$mod")"
    # CPUID 0x1A emitted as a qemu:arg value / cpuid directive
    if printf '%s\n' "$E" | grep -Eiq "value='[^']*0x1a|cpuid[^']*0x1a"; then
        fail "[$base] emits a CPUID 0x1A hybrid directive"
    else
        pass "[$base] no CPUID 0x1A emission"
    fi
    # <feature ... name='hybrid'> / +hybrid (the bit QEMU 11.0.3 cannot name)
    if printf '%s\n' "$E" | grep -Eiq "name='hybrid'|[+]hybrid"; then
        fail "[$base] emits a 'hybrid' CPU feature"
    else
        pass "[$base] no 'hybrid' feature emission"
    fi
    # asymmetric / per-core-type SMT attempt
    if printf '%s\n' "$E" | grep -Eiq "threads-per-(p|e)-core|per-core-smt|hybrid-smp"; then
        fail "[$base] attempts per-core-type SMT"
    else
        pass "[$base] no per-core-type SMT attempt"
    fi
done

# module 06 keeps dies/clusters at 1 (no fake die/cluster hierarchy) — the
# topology line must not raise dies>1 or introduce clusters to mimic P/E.
if grep -Eq "dies='[2-9]|clusters=" "$MOD06"; then
    fail "[06] topology introduces dies>1 / clusters (APIC-ID layout distortion)"
else
    pass "[06] topology keeps dies='1', no clusters"
fi

echo ""
echo "── (3) evidence + doc are present and grounded ──────────────────────"
[[ -f "$DOC" ]] && pass "docs/r23-apic-topology.md exists (lib reference resolved)" \
                || fail "docs/r23-apic-topology.md missing (lib/sku-topology.sh:21 dangling)"
if [[ -f "$DOC" ]]; then
    for needle in "hw/i386/x86.c" "machine-smp.c:210-236" "cpu.c:9170-9176" \
                  "feat_names[15]" "NOT SOLVABLE" "측정 한계"; do
        grep -Fq "$needle" "$DOC" && pass "doc contains: $needle" \
                                  || fail "doc missing: $needle"
    done
fi
# module 11 comment block must carry the same evidence (keeps diagnostic honest)
for needle in "hw/i386/x86.c:56" "hw/core/machine-smp.c:210-236" \
              "target/i386/cpu.c:1219-1230" "docs/r23-apic-topology.md"; do
    grep -Fq "$needle" "$MOD11" && pass "module 11 cites: $needle" \
                                || fail "module 11 missing evidence: $needle"
done

echo ""
if (( failed == 0 )); then
    echo "ok  : hybrid fail-closed gate passed ($passed checks)"
    exit 0
fi
echo "FAIL: hybrid fail-closed gate: $failed failure(s), $passed passed" >&2
exit 1
