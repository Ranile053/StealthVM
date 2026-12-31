#!/usr/bin/env bash
# tests/check-runtime-remediation.sh -- StealthVM runtime/coherence remediation
# regression gate (modules 15-29 + shared profile/TSX libs).
#
# Static (pre-apply) assertions that lock in the runtime-report fixes
# F-01,F-04..F-10,F-13..F-16 and platform M8. Pure bash + grep + file tests;
# no root/KVM/network, so it NEVER self-skips -- it verifies the tree or fails.
#
# Exit: 0 all invariants hold / 1 at least one regression / 2 setup error.
set -Eeuo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
fail=0
ok()  { printf '  ok   %s\n' "$1"; }
no()  { printf '  FAIL %s\n' "$1" >&2; fail=$(( fail + 1 )); }
sec() { printf '\n== %s ==\n' "$1"; }

M15="${ROOT}/modules/15-pmu-lbr-hardening.sh"
M16="${ROOT}/modules/16-timing-hardening.sh"
M17="${ROOT}/modules/17-hv-msr-hardening.sh"
M19="${ROOT}/modules/19-rdtsc-shaping.sh"
M21="${ROOT}/modules/21-preempt-timer-latency.sh"
M24="${ROOT}/modules/24-fastpath-nested.sh"
M25="${ROOT}/modules/25-perf-msrs-gp.sh"
M28="${ROOT}/modules/28-sidechan-msrs.sh"
M29="${ROOT}/modules/29-profile-coherence.sh"
LIBPE="${ROOT}/lib/profile-env.sh"
CONF="${ROOT}/stealthvm.conf.example"
S_TSC="${ROOT}/scripts/refresh-tsc-and-generate-xml.sh"
S_MSR="${ROOT}/scripts/install-msr-tools-rdmsr.sh"
DOC_HOST="${ROOT}/docs/host-timing-prerequisites.md"
for f in "$M15" "$M16" "$M17" "$M19" "$M21" "$M24" "$M25" "$M28" "$M29" "$LIBPE" "$CONF" "$S_TSC" "$S_MSR" "$DOC_HOST"; do
    [[ -r "$f" ]] || { echo "FAIL: missing input $f" >&2; exit 2; }
done

# helpers: fixed-string present/absent in a file
presentF() { if grep -Fq -- "$2" "$1"; then ok "$3"; else no "$3 (missing: $2)"; fi; }
absentF()  { if grep -Fq -- "$2" "$1"; then no "$3 (should be absent: $2)"; else ok "$3"; fi; }
presentE() { if grep -Eq -- "$2" "$1"; then ok "$3"; else no "$3 (missing /$2/)"; fi; }

# ---------------------------------------------------------------------------
sec "F-01 module 17 resolves the bundle from templates/ (preflight passes)"
presentF "$M17" 'SYSTEMD_UNIT_SRC="${STEALTHVM_ROOT}/templates/systemd/stealthvm-hv-salt.service"' "mod17 SYSTEMD_UNIT_SRC -> templates/systemd/"
presentF "$M17" 'APPLY_SCRIPT_SRC="${STEALTHVM_ROOT}/templates/hv-salt/stealthvm-hv-salt-apply"'   "mod17 APPLY_SCRIPT_SRC -> templates/hv-salt/"
absentF  "$M17" '${STEALTHVM_ROOT}/etc/systemd/system/stealthvm-hv-salt.service' "mod17 no stale etc/systemd SRC"
absentF  "$M17" '${STEALTHVM_ROOT}/usr/local/sbin/stealthvm-hv-salt-apply'       "mod17 no stale usr/local/sbin SRC"
[[ -r "${ROOT}/templates/systemd/stealthvm-hv-salt.service" ]] && ok "bundle unit file exists+readable"  || no "templates/systemd/stealthvm-hv-salt.service missing"
[[ -r "${ROOT}/templates/hv-salt/stealthvm-hv-salt-apply"   ]] && ok "bundle apply file exists+readable" || no "templates/hv-salt/stealthvm-hv-salt-apply missing"

# ---------------------------------------------------------------------------
sec "F-04 modules 24/28/29 use the canonical lib (no hardcoded Intel case)"
presentF "$M24" 'stealthvm_profile_encode_int' "mod24 fp_profile_to_int uses canonical encoder"
presentF "$M28" 'stealthvm_profile_validate'   "mod28 validates via canonical table"
presentF "$M29" 'stealthvm_profile_validate'   "mod29 validates via canonical table"
presentF "$M29" 'stealthvm_profile_base'       "mod29 collapses to base family via lib"
absentF  "$M28" 'adl:1|adl-p:1|rpl:1|rpl-s:1|skx:2' "mod28 drifted Intel-only pair-case removed"
absentF  "$M29" 'adl:1|adl-p:1|rpl:1|rpl-s:1'       "mod29 drifted Intel-only pair-case removed"
absentF  "$M24" 'off|OFF|0)'                        "mod24 hardcoded case removed"
# AMD personas (int 5..8) are an explicit no-op, not a die.
presentE "$M28" 'STEALTHVM_PROFILE_INT >= 5'   "mod28 has AMD(>=5) no-op branch"
presentE "$M29" 'STEALTHVM_PROFILE_INT >= 5'   "mod29 has AMD(>=5) no-op branch"
presentE "$M24" 'pe_int >= 5'                 "mod24 treats AMD active persona as no-op"

# ---------------------------------------------------------------------------
sec "F-06 conf.example PERF_CAPS: no PERF_METRICS bit15 in the active default"
pc="$(grep -E '^STEALTHVM_PERF_CAPS=' "$CONF" | tail -1 | sed 's/^STEALTHVM_PERF_CAPS=//; s/^"//; s/"$//')"
if [[ "$pc" == "0x6C7FA83" ]]; then no "active PERF_CAPS is still the buggy 0x6C7FA83"; else ok "active PERF_CAPS is not 0x6C7FA83 (='$pc')"; fi
if [[ -z "$pc" ]]; then
    ok "active PERF_CAPS empty -> module 15 per-brand auto-selection"
else
    n=$(( pc ))
    if (( (n >> 15) & 1 )); then no "active PERF_CAPS=$pc sets PERF_METRICS bit15"; else ok "active PERF_CAPS=$pc has bit15 clear"; fi
fi
# None of module 15's per-brand values set bit15. They are read from its function, as bash parsed it.
values="$(R5_LIB_ONLY=1 STEALTHVM_ROOT="$ROOT" bash -c '. "$1" && declare -f r5_perf_caps_for_brand' _ "$M15" 2>/dev/null | grep -oE '0x[0-9A-Fa-f]+' | sort -u)"
if (( $(wc -w <<<"$values") < 2 )); then no "cannot read the per-brand values of r5_perf_caps_for_brand"; fi
for v in $values; do
    if (( (v >> 15) & 1 )); then no "per-brand $v sets bit15"; else ok "per-brand $v bit15 clear"; fi
done

# ---------------------------------------------------------------------------
sec "F-07 module 16 die honours the exit-code argument"
presentE "$M16" '^die\(\) \{ log_err "\$1"; exit "\$\{2:-1\}"; \}' "mod16 defines exit-code-aware die"
presentF "$M16" 'not TSC evidence" 3' "mod16 die ... 3 (CPUID 0x15 incomplete) retained"
presentF "$M16" 'comment-only)." 5'   "mod16 die ... 5 (refuse to publish) retained"

# ---------------------------------------------------------------------------
sec "F-08 module 28 wires the write-shadow reset seed (SHAPE=1) / fails closed"
presentF "$M28" 'SHADOW_MODPROBE_CONF=' "mod28 defines a dedicated shadow drop-in path"
presentF "$M28" 'stealthvm_profile_tsx_ctrl=' "mod28 binds stealthvm_profile_tsx_ctrl at modprobe time"
presentF "$M28" 'sc_handle_shadow_shape_modprobe' "mod28 has the shadow-wiring function"
presentE "$M28" '^sc_handle_shadow_shape_modprobe\(\)' "mod28 defines it (a mention is not enough)"
# SHAPE=1 requires KVM_PATCH=true (fail closed), else scrub.
presentE "$M28" 'STEALTHVM_SIDECHAN_TSX_CTRL_SHAPE.*!=.*1' "mod28 gates/scrubs on SHAPE!=1"
presentE "$M28" 'KVM_PATCH.*!=.*true' "mod28 fail-closed when SHAPE=1 without KVM_PATCH"
# wired into main() after env write.
if awk '/^main\(\)/{m=1} m&&/sc_write_env/{w=NR} m&&/sc_handle_shadow_shape_modprobe/{h=NR} END{exit !(w&&h&&h>w)}' "$M28"; then
    ok "mod28 main() calls sc_handle_shadow_shape_modprobe after sc_write_env"
else
    no "mod28 main() does not call shadow wiring after sc_write_env"
fi

# ---------------------------------------------------------------------------
sec "F-09 module15/module25 perf-MSR ownership split is explicit"
presentF "$M25" 'STEALTHVM_PERF_MSR_GP_MSRS_M15_LOCKED=0x345,0xCE,0x1AD' "mod25 annotates module-15-locked MSRs"
presentF "$M25" 'STEALTHVM_PERF_MSR_GP_MSRS_EXCLUSIVE=0x38D,0x38E,0x38F,0x1A0,0x3A,0x8B,0x199' "mod25 annotates its exclusive #GP set"
presentE "$M25" 'F-09' "mod25 documents the ownership split"
presentE "$M15" 'F-09' "mod15 documents the ownership split at stealthvm_lock_perf_msrs"
presentF "$M15" 'stealthvm_lock_perf_msrs=' "mod15 still owns the write-lock param"
# the module-15-locked set must be a subset the gate lists (0x345/0xCE/0x1AD).
presentF "$M25" '0x345,0xCE,0x1AD,0x38D' "mod25 gate set still covers the shared three"

# ---------------------------------------------------------------------------
sec "F-10 stealthvm_tsc_deadline_fire_ns has a single owner (module 19)"
presentF "$M19" '> "/sys/module/kvm/parameters/${p}"' "mod19 owns the sysfs push (array writer)"
presentF "$M19" 'stealthvm_tsc_deadline_fire_ns' "mod19 references the knob"
absentF  "$M21" '> /sys/module/kvm/parameters/stealthvm_tsc_deadline_fire_ns' "mod21 no longer WRITES the shared knob"
presentF "$M21" 'Requires=stealthvm-rdtsc-shape.service' "mod21 still depends on (orders after) module 19's service"
presentE "$M21" 'cat "\$\{PARAM\}"' "mod21 only reads/verifies the knob"

# ---------------------------------------------------------------------------
sec "F-13 fastpath-env integer field disambiguated"
presentF "$M24" 'STEALTHVM_NESTED_VMX_MASK_PROFILE_INT=${PROFILE_INT}' "mod24 writes _INT (resolved integer)"
absentF  "$M24" 'STEALTHVM_NESTED_VMX_MASK_PROFILE=${PROFILE_INT}'     "mod24 no longer reuses the conf var name for the int"
presentF "$M24" ': "${STEALTHVM_NESTED_VMX_MASK_PROFILE_INT:?}"'       "mod24 apply script reads _INT"
presentF "$M29" 'STEALTHVM_NESTED_VMX_MASK_PROFILE_INT'                "mod29 reads the renamed _INT field"

# ---------------------------------------------------------------------------
sec "F-14 module 17 folds tlfs_v8 into the single options line"
presentE "$M17" 'options kvm stealthvm_hv_enable=1 .*stealthvm_hv_tlfs_v8=' "mod17 tlfs_v8 on the main options line"
if grep -Eq 'tee -a[^\n]*stealthvm-hv\.conf' "$M17"; then no "mod17 still appends to a second stealthvm-hv.conf drop-in"; else ok "mod17 no tee -a to stealthvm-hv.conf"; fi

# ---------------------------------------------------------------------------
sec "F-15 module 15 uses the STEALTHVM_ROOT convention"
presentE "$M15" '^STEALTHVM_ROOT="\$\{STEALTHVM_ROOT:-' "mod15 defines STEALTHVM_ROOT (shared idiom)"
if grep -Eq '\$SCRIPT_DIR/(lib|patches|templates|stealthvm\.conf)' "$M15"; then
    no "mod15 still uses \$SCRIPT_DIR for repo-root paths"
else
    ok "mod15 no \$SCRIPT_DIR/ repo-root path uses remain"
fi

# ---------------------------------------------------------------------------
sec "F-16 sidechan corpus renamed (no basename collision)"
[[ -e "${ROOT}/templates/sidechan/sidechan-model-corpus.sh" ]] && ok "renamed corpus exists" || no "sidechan-model-corpus.sh missing"
[[ -e "${ROOT}/templates/sidechan/profile-corpus.sh" ]] && no "old sidechan/profile-corpus.sh still present" || ok "old sidechan/profile-corpus.sh gone"
presentF "$M28" 'templates/sidechan/sidechan-model-corpus.sh' "mod28 references renamed corpus"
presentF "$M29" 'templates/sidechan/sidechan-model-corpus.sh' "mod29 references renamed corpus"
if grep -rEl 'sidechan/profile-corpus\.sh' "${ROOT}/modules" "${ROOT}/lib" >/dev/null 2>&1; then
    no "a module/lib still references sidechan/profile-corpus.sh"
else
    ok "no module/lib references the old sidechan/profile-corpus.sh path"
fi

# ---------------------------------------------------------------------------
sec "Host timing prerequisites (cpuid/msr-tools, TSC freshness)"
presentF "$M16" 'AUR cpuid' "mod16 missing-cpuid hint names the AUR package"
[[ -x "$S_TSC" ]] && ok "TSC refresh helper is executable" || no "TSC refresh helper is not executable"
[[ -x "$S_MSR" ]] && ok "msr-tools helper is executable" || no "msr-tools helper is not executable"
presentF "$S_TSC" 'modules/16-timing-hardening.sh' "TSC helper refreshes module 16 first"
presentF "$S_TSC" 'modules/06-xml-generate.sh' "TSC helper runs module 06 after 16"
presentF "$S_MSR" 'pacman -Sw' "msr helper downloads msr-tools without installing it"
absentF  "$S_MSR" 'pacman -S msr-tools' "msr helper does not install the conflicting msr-tools package"
presentF "$S_MSR" '/usr/local/bin' "msr helper installs rdmsr/wrmsr under /usr/local/bin"
presentF "$S_MSR" 'stealthvm-msr.conf' "msr helper loads the msr module on boot"
presentF "$DOC_HOST" '86400' "host timing doc covers the 24-hour TSC freshness limit"
presentF "$DOC_HOST" 'msr-tools' "host timing doc covers msr-tools coexistence"
presentF "${ROOT}/README.md" 'host-timing-prerequisites.md' "README links the host timing prerequisite doc"

# ---------------------------------------------------------------------------
sec "KVM tree reuse (modules 17/19 via module 08 check)"
presentF "${ROOT}/lib/kvm-patch.sh" 'stealthvm_kvm_select_tree()' "lib/kvm-patch.sh defines the shared KVM tree selector"
presentF "${ROOT}/modules/08-kvm-patch.sh" 'check_patched_kvm()' "module 08 has a read-only tree check"
presentF "${ROOT}/modules/08-kvm-patch.sh" 'if [[ "${1:-}" == check ]]; then' "module 08 dispatches check mode"
presentF "$M17" 'stealthvm_kvm_select_tree' "mod17 selects the module 08 KVM tree"
presentF "$M19" 'stealthvm_kvm_select_tree' "mod19 selects the module 08 KVM tree"
absentF  "$M17" ': "${KVM_SRC_DIR:=/usr/src/linux-stealthvm}"' "mod17 no longer defaults to the nonexistent /usr/src/linux-stealthvm"
absentF  "$M19" ': "${KVM_SRC_DIR:=/usr/src/linux-stealthvm}"' "mod19 no longer defaults to the nonexistent /usr/src/linux-stealthvm"

# ---------------------------------------------------------------------------
echo ""
if (( fail == 0 )); then
    echo "ok  : runtime-remediation gate -- all invariants hold"
    exit 0
fi
printf 'FAIL: runtime-remediation gate -- %d regression(s)\n' "$fail" >&2
exit 1
