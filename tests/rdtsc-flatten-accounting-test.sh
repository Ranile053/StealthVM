#!/usr/bin/env bash
# tests/rdtsc-flatten-accounting-test.sh -- StealthVM rdtsc-flatten gate.
#
# Regression gate for the rdtsc-flatten TSC-accounting fix. Two tiers:
#
#   STATIC (always runs; grep/awk only, never self-skips)
#     * the compensated interval is the host-side VMEXIT->VMENTRY gap: the
#       exit TSC is captured in post_exit and consumed in pre_enter;
#     * the old workload-timing design is gone (no stealthvm_rdtsc_entry_tsc,
#       no "delta = exit_tsc - ...entry_tsc");
#     * the v6.6 one-argument vendor callback is used via the canonical
#       kvm_vcpu_write_tsc_offset() path, and the broken two-argument
#       static_call(kvm_x86_write_tsc_offset)(vcpu, offset) form is absent;
#     * the documented safety gates (nested, TSC scaling, HV ref-TSC page)
#       are present;
#     * TSC-MSR pending is consumed in pre_enter (not one hook too late in
#       post_exit), and KVM_RUN/vcpu_block boundaries drop stale snapshots;
#     * enablement wiring: the patch registers all four module params, and
#       modules/19-rdtsc-shaping.sh plumbs them + the master gate, gated on
#       KVM_PATCH for the kernel-module write paths.
#
#   DYNAMIC (needs a C compiler; without one the script ends with 77)
#     * extracts the inserted C block verbatim from the patch and compiles +
#       runs tests/rdtsc-flatten-accounting.c, which asserts workload exclusion,
#       monotonicity, nonnegative serializing deltas, the WRMSR/RDMSR shadow
#       window, and the safety-gate no-ops.
#
# Exit: 0 clean, 1 failure, 2 setup/could-not-verify, 77 dynamic tier not run.
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
PATCH="${REPO_ROOT}/patches/kvm/rdtsc-flatten.patch"
MODULE="${REPO_ROOT}/modules/19-rdtsc-shaping.sh"
HARNESS="${SCRIPT_DIR}/rdtsc-flatten-accounting.c"

fail=0
err() { printf 'FAIL: %s\n' "$*" >&2; fail=$(( fail + 1 )); }
ok()  { printf 'ok  : %s\n' "$*"; }

for f in "${PATCH}" "${MODULE}" "${HARNESS}"; do
	[[ -r "${f}" ]] || { printf 'FAIL: missing %s\n' "${f}" >&2; exit 2; }
done

# CR-insensitive view of the patch (checked-out copies may carry CRLF).
PATCH_LF="$(tr -d '\r' < "${PATCH}")"
has() { printf '%s\n' "${PATCH_LF}" | grep -Fq -- "$1"; }
hasre() { printf '%s\n' "${PATCH_LF}" | grep -Eq -- "$1"; }

# ---- STATIC: measurement direction (host-side exit->entry only) ----
has '+	vcpu->arch.stealthvm_rdtsc_last_exit_tsc = rdtsc_ordered();' \
	|| err "post_exit no longer snapshots the host TSC at VMEXIT"
has '+	last_exit = vcpu->arch.stealthvm_rdtsc_last_exit_tsc;' \
	|| err "pre_enter no longer consumes the VMEXIT snapshot"
has '+	host_gap = now - last_exit;' \
	|| err "pre_enter no longer measures the host VMEXIT->VMENTRY gap"

# BLOCKER-1 ordering: the slow MSR handler marks pending AFTER post_exit, so
# the next pre_enter must consume it before computing host_gap. A pending
# check remaining in post_exit is the old, one-exit-too-late bug.
pending_checks=$(printf '%s\n' "${PATCH_LF}" | grep -Fc 'if (unlikely(vcpu->arch.stealthvm_rdtsc_tsc_msr_pending)) {' || true)
[[ "${pending_checks}" -eq 1 ]] \
	|| err "pending MSR gate must be consumed exactly once (in pre_enter), found ${pending_checks}"
has '+		vcpu->arch.stealthvm_rdtsc_last_tsc_msr_exit =' \
	|| err "pre_enter no longer arms the MSR shadow window when consuming pending"
has '+	 * Always consume the previous-exit snapshot.' \
	|| err "pre_enter no longer consumes snapshots while disabled"

# Run boundaries: userspace/idle time must not be charged as exit-handling cost.
has '+	 * A halted/idle interval is not VMEXIT-to-VMENTRY handling cost.' \
	|| err "vcpu_block no longer drops the pending exit snapshot"
has '+	 * Start each userspace-visible run with no pending exit snapshot.' \
	|| err "KVM_RUN entry no longer drops a stale exit snapshot"

# The broken workload-timing design must be gone.
if printf '%s\n' "${PATCH_LF}" | grep -Fq 'stealthvm_rdtsc_entry_tsc'; then
	err "stale entry-TSC field remains (old workload-timing design)"
fi
if printf '%s\n' "${PATCH_LF}" | grep -Eq 'delta[[:space:]]*=[[:space:]]*exit_tsc'; then
	err "stale 'delta = exit_tsc - entry_tsc' workload timing remains"
fi

# ---- STATIC: v6.6 vendor-callback compatibility ----
has '+	kvm_vcpu_write_tsc_offset(vcpu, vcpu->arch.l1_tsc_offset - sub);' \
	|| err "offset change does not go through the canonical kvm_vcpu_write_tsc_offset() path"
# The v6.6 callback takes only vcpu; a two-argument direct call is the bug.
if hasre '\+.*static_call\(kvm_x86_write_tsc_offset\)\(vcpu,'; then
	err "broken two-argument static_call(kvm_x86_write_tsc_offset)(vcpu, offset) still present"
fi

# ---- STATIC: documented safety gates ----
has '+	if (is_guest_mode(vcpu))' \
	|| err "nested-guest safety gate missing"
has '+	if (vcpu->arch.l1_tsc_scaling_ratio != kvm_caps.default_tsc_scaling_ratio)' \
	|| err "TSC-scaling safety gate missing"
has '+	switch (to_kvm_hv(vcpu->kvm)->hv_tsc_page_status) {' \
	|| err "Hyper-V reference-TSC-page safety gate missing"

# ---- STATIC: R23 exit-class (INVD/WBINVD special exit) ----
# A cache-flush exit is NOT folded to the vmexit budget: the field exists, is
# consumed (cleared + skip) in pre_enter, and is also cleared while disabled so
# a stale flag cannot suppress a later ordinary exit.
has '+	bool stealthvm_rdtsc_special_exit;' \
	|| err "patch does not add the stealthvm_rdtsc_special_exit exit-class field"
has '+	if (unlikely(vcpu->arch.stealthvm_rdtsc_special_exit)) {' \
	|| err "pre_enter does not skip compensation for a special (cache-flush) exit"
# The flag is cleared in BOTH the disabled branch and the consume path: expect
# at least two assignments to false.
sx_clears=$(printf '%s\n' "${PATCH_LF}" | grep -Fc 'vcpu->arch.stealthvm_rdtsc_special_exit = false;' || true)
[[ "${sx_clears}" -ge 2 ]] \
	|| err "special-exit flag must be cleared on consume AND while disabled (found ${sx_clears})"

# ---- STATIC: module-param registration (enablement wiring) ----
for p in stealthvm_rdtsc_hide_vmexit stealthvm_rdtsc_vmexit_budget_cycles \
	 stealthvm_rdtsc_sigma stealthvm_rdtsc_max_subtract_cycles; do
	hasre "\\+module_param_named\\(${p}," \
		|| err "patch does not register module param ${p}"
done

# ---- STATIC: module 19 plumbing + KVM_PATCH gating ----
grep -Fq 'stealthvm_rdtsc_hide_vmexit=1' "${MODULE}" \
	|| err "module 19 no longer plumbs the master gate stealthvm_rdtsc_hide_vmexit=1"
for p in stealthvm_rdtsc_vmexit_budget_cycles stealthvm_rdtsc_sigma \
	 stealthvm_rdtsc_max_subtract_cycles; do
	grep -Fq "${p}" "${MODULE}" || err "module 19 no longer plumbs ${p}"
done
grep -Eq 'rdtsc_write_modprobe_conf|rdtsc_push_sysfs_live' "${MODULE}" \
	|| err "module 19 lost its param-apply functions"
# The modprobe master gate must be gated on KVM_PATCH (an unknown param would
# otherwise make modprobe reject a stock kvm.ko at load time).
grep -Fq '"${KVM_PATCH}" != "true"' "${MODULE}" \
	|| err "module 19 does not gate the modprobe.d kernel-param write on KVM_PATCH"

(( fail == 0 )) && ok "static: measurement, v6.6 callback, safety gates, enablement wiring"

# ---- DYNAMIC: compile + run the extracted code ----
CC=""
for c in "${CC_OVERRIDE:-}" cc gcc clang; do
	[[ -n "${c}" ]] && command -v "${c}" >/dev/null 2>&1 && { CC="${c}"; break; }
done

if [[ -z "${CC}" ]]; then
	printf 'skip: no C compiler (cc/gcc/clang) -- dynamic checks not run\n'
	(( fail == 0 )) || exit 1
	printf 'SKIP: only the static checks ran (exit 77 = not verified, NOT a pass)\n' >&2
	exit 77
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/rdtsc-flatten-test.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT

# Extract the inserted compensation block verbatim (strip the leading '+').
tr -d '\r' < "${PATCH}" | awk '
	/^\+\/\* ───── StealthVM R7 D1: hide host VMEXIT/ { grab = 1 }
	grab { if ($0 ~ /^\+/) { print substr($0, 2) } else { grab = 0 } }
' > "${WORK}/rdtsc_flatten_block.inc"

blk_lines=$(grep -c '' "${WORK}/rdtsc_flatten_block.inc" || true)
if [[ "${blk_lines}" -lt 50 ]]; then
	err "extracted compensation block too small (${blk_lines} lines) -- patch format drift"
	exit 1
fi
grep -q 'stealthvm_rdtsc_pre_enter' "${WORK}/rdtsc_flatten_block.inc" \
	|| { err "extracted block missing stealthvm_rdtsc_pre_enter"; exit 1; }

if ! "${CC}" -std=gnu11 -O2 -Wall -Wextra -iquote "${WORK}" \
	-o "${WORK}/t" "${HARNESS}" 2> "${WORK}/cc.log"; then
	err "harness failed to compile (C syntax / v6.6 ABI drift)"
	sed 's/^/    /' "${WORK}/cc.log" >&2
	exit 1
fi
[[ -s "${WORK}/cc.log" ]] && { printf 'compiler diagnostics:\n'; sed 's/^/    /' "${WORK}/cc.log"; }

if "${WORK}/t"; then
	ok "dynamic: extracted compensation code passed all behavioural checks"
else
	err "dynamic behavioural checks failed"
fi

if (( fail == 0 )); then
	ok "rdtsc-flatten-accounting: all checks passed"
	exit 0
fi
printf 'FAIL: rdtsc-flatten-accounting gate: %d issue(s)\n' "${fail}" >&2
exit 1
