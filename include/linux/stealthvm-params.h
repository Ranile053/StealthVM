/* SPDX-License-Identifier: GPL-2.0-only */
/*
 * include/linux/stealthvm-params.h -- R11.1 C1 + R12.1 D1 single source of truth
 *
 * All stealthvm_hv_* and stealthvm_amd_* KVM/KVM-Intel/KVM-AMD module
 * parameters declared here as extern. Sole defining translation unit is
 * arch/x86/kvm/stealthvm_params.c (added by patches/kvm/00-stealthvm-params-def.patch;
 * wired into kvm.ko via arch/x86/kvm/Makefile in kconfig-hv-stealth.patch) --
 * every other file reads these via this header and NEVER re-declares them
 * 'static' or in a sibling definition. Every symbol is EXPORT_SYMBOL_GPL
 * so kvm-intel.ko and kvm-amd.ko can READ_ONCE() the knobs cleanly.
 *
 * R12.1 sysfs naming policy (B9-N1..N5 adversarial validation fix), stated
 * as it ACTUALLY stands after the F2 remediation -- enforced by
 * tests/check-kvm-param-naming-policy.sh:
 *   - Kernel symbol names always stay stealthvm_hv_* / stealthvm_amd_* /
 *     stealthvm_persona_* (internal C identifiers, never userspace-visible).
 *   - Knobs OWNED BY THIS SSOT TU (arch/x86/kvm/stealthvm_params.c) plus the
 *     R23-era standalone knobs (cpuid_timing_passthrough, feature_control_init,
 *     vm_cr_fidelity, debugctl_fidelity) rename via module_param_named() to
 *     DROP the stealthvm_ prefix, e.g.
 *       stealthvm_hv_fastpath_xmm   -> /sys/module/kvm/parameters/hv_fastpath_xmm
 *       stealthvm_amd_persona       -> /sys/module/kvm/parameters/amd_persona
 *       stealthvm_amd_rapl_tdp_uw   -> /sys/module/kvm/parameters/amd_rapl_tdp_uw
 *   - HONEST LIMITATION (do not over-claim the anti-fingerprint property):
 *     the legacy per-feature knobs that predate R12.1 (hv-msr-shape,
 *     hv-persona-full, rdtsc-flatten, mtrr-shaping, pmu-lbr, sidechan-msrs,
 *     tsx-ctrl-write-shadow, smm-latency, nested-vmx-*, tsc-deadline-latency,
 *     fastpath-preempt-timer, invd-wbinvd-fidelity, mcu-opt-ctrl-shadow,
 *     vmcall-fallback-ud, and the amd-rapl/amd-cppc file-static knobs) STILL
 *     expose the stealthvm_ prefix. They are consumed BY NAME by module
 *     08/17/19 lookups, modprobe.d fragments, tests and stealthvm.conf.example,
 *     so a blanket rename is a separate tracked workstream and is NOT done
 *     here. Consequently `ls /sys/module/kvm/parameters/stealthvm_*` still
 *     reveals the legacy set: the fingerprint carve-out is PARTIAL, not total.
 *     The frozen legacy inventory lives in
 *     tests/kvm-legacy-prefixed-params.txt; the gate fails any NEW prefixed
 *     knob and the inventory may only shrink, never grow.
 *   - UAPI ioctls and struct names drop the 'stealthvm' token entirely
 *     (see include/uapi/linux/kvm.h for KVM_GET_HV_EVMCS_STATS and
 *     KVM_GET_HV_ENLIGHTEN_VMENTRY_STATE).
 *
 * R13 G4 (B3/B4 fix): the storage for every extern below lives in
 * stealthvm_params.c as `int` (for the five R12.1 D1 Hyper-V diagnostic
 * knobs), `bool`, `unsigned int` or `u64` matching the declarations.
 * sibling patches that previously carried their own
 * `static unsigned int` definitions in hyperv.c or x86.c for these
 * knobs are being removed in R13 G5; this header is the sole public
 * declaration.
 */
#ifndef _LINUX_STEALTHVM_PARAMS_H
#define _LINUX_STEALTHVM_PARAMS_H

#define STEALTHVM_PARAMS_DEFINED      1
#define STEALTHVM_AMD_PARAMS_DEFINED  1
#define STEALTHVM_HV_PARAMS_DEFINED   1

/*
 * R12 C1: vendor-ID constants shared by the user-space corpus
 * (modules/32-hv-nested.sh via lib/profile-env.sh) and the kernel-side
 * dispatch (stealthvm_amd_persona_enabled() in
 * arch/x86/kvm/stealthvm_params.c). Keep in sync with
 * STEALTHVM_PROFILE_VENDOR in templates/profile-corpus.sh.
 */
#define STEALTHVM_VENDOR_UNKNOWN 0
#define STEALTHVM_VENDOR_INTEL   1
#define STEALTHVM_VENDOR_AMD     2

#include <linux/types.h>
#include <linux/uuid.h>

/*
 * ---- R23 (SV-014 / SV-015): KVM-owned boot entropy (kvm.ko) ----
 *
 * stealthvm_derive_salt() (arch/x86/kvm/x86.c) and
 * stealthvm_hv_init_partition_anchor() (arch/x86/kvm/hyperv.c) both need a
 * per-boot secret seed and a boot id.  Pre-R23 they referenced
 * stealthvm_kvm_seed / STEALTHVM_SEED_LEN (declared nowhere -> link error)
 * and drivers/char/random.c's static sysctl_bootid (not exported, and used
 * inconsistently as a uuid_t in hyperv.c vs a raw buffer in x86.c).  Both
 * now live here, owned by kvm.ko, with ONE type for every consumer:
 *   - stealthvm_kvm_seed[STEALTHVM_SEED_LEN]  random per-boot seed
 *   - stealthvm_boot_id (uuid_t)              KVM-owned boot id
 * stealthvm_boot_entropy_ensure() populates both exactly once (first
 * caller), so every consumer observes identical per-boot values.  Defined
 * in arch/x86/kvm/stealthvm_params.c; exported for kvm-intel/kvm-amd.
 */
#define STEALTHVM_SEED_LEN 32
struct kvm;
extern u8     stealthvm_kvm_seed[STEALTHVM_SEED_LEN];
extern uuid_t stealthvm_boot_id;
void stealthvm_boot_entropy_ensure(void);

/*
 * R23 SV-044: per-VM salt derivation (arch/x86/kvm/x86.c,
 * stealthvm-uuid-ioctl.patch).  Both consumers use a domain-separated
 * info tag over seed|tag|boot-id|vm-uuid:
 *   "partition-anchor-v1" -> stealthvm_hv_init_partition_anchor()
 *   "vp-index-v1"         -> stealthvm_get_vp_index_salt()
 */
u64 stealthvm_derive_salt(const struct kvm *kvm, const char *info_tag);
u64 stealthvm_get_vp_index_salt(struct kvm *kvm);

/*
 * ---- R11 D1: Hyper-V nested enlightenments / Enlightened VMCS v2 ----
 *
 * F5 cleanup: the five phantom externs stealthvm_hv_nested_hypercalls,
 * stealthvm_hv_nested_debug, stealthvm_hv_direct_synic,
 * stealthvm_hv_vp_assist_nested_ctrl and stealthvm_hv_evmcs_v2 -- together with
 * their now-orphan STEALTHVM_HV_DIRECT_SYNIC_BIT / HV_VP_ASSIST_NESTED_CTRL_OFFSET
 * defines -- were EXPORT-only zero-initialised storage with no consumer in any
 * patch (verified: zero references outside this header and
 * 00-stealthvm-params-def.patch). The long-promised "R12 cleanup sweep" never
 * ran, so they were removed here and from stealthvm_params.c. If a future TLFS
 * re-read needs nested-enlightenment knobs they must land as real, consumed
 * parameters (and pass tests/check-kvm-symbol-collisions.sh S7).
 */

/*
 * ---- R12.1 D1 externs (five knobs) ----
 *
 * Kernel symbol names deliberately retain the stealthvm_hv_ prefix: these
 * are *internal* C identifiers only. The userspace-visible sysfs names
 * are generated via module_param_named() in stealthvm_params.c and drop
 * the stealthvm_ token (see hv_X at /sys/module/kvm/parameters/).
 */

/* R12 D1a -- unified fast-path classifier gate.
 *   0 = off (strict v6.6 upstream path)
 *   1 = on  (hv_fastpath_classify + trace_kvm_hv_hypercall_fast_decision)
 * sysfs: /sys/module/kvm/parameters/hv_fastpath_xmm */
extern int stealthvm_hv_fastpath_xmm;

/* R12 D1b -- evmcs ENLIGHTENMENTSCONTROL (bit 15) trace counter.
 *   0 = off, 1 = count + trace, 2 = + pr_debug_ratelimited
 * sysfs: /sys/module/kvm/parameters/hv_evmcs_trace */
extern int stealthvm_hv_evmcs_trace;

/* R12 D1c -- DirectHypercall opt-in policy.
 *   0 = off (hide HV_X64_NESTED_DIRECT_FLUSH from CPUID 0x4000000A)
 *   1 = advertise + honor cached VP_ASSIST_PAGE bit (fast path)
 *   2 = advertise + trap (force VP_ASSIST_PAGE re-read; fingerprint test)
 * sysfs: /sys/module/kvm/parameters/hv_directhypercall */
extern int stealthvm_hv_directhypercall;

/* R12.1 D1d -- enlighten_vmentry mode trace (observation-only).
 *   0 = off (strict v6.6 upstream behavior)
 *   1 = count transitions + fire tracepoint on every observed read
 * Mode 2 (force-slow) was DROPPED in R12.1: it changed observable
 * guest-side VMENTER cost and the ex-ante risk gate judged it too
 * aggressive for a diagnostic knob. If force-slow behavior is ever
 * needed, it will land as a separate dedicated knob in a future rev.
 * sysfs: /sys/module/kvm/parameters/hv_enlighten_vmentry_mode */
extern int stealthvm_hv_enlighten_vmentry_mode;

/* R12 D1e -- AMD nested enlightened TLB (CPUID 0x4000000A EAX bit 22).
 * sysfs: /sys/module/kvm/parameters/hv_amd_nested_tlb */
extern int stealthvm_hv_amd_nested_tlb;

/*
 * ---- R11 D2: AMD persona CPUID synthesis (kvm.ko, declared in cpuid.c) ----
 */
extern bool         stealthvm_amd_persona;
extern unsigned int stealthvm_persona_family;
extern unsigned int stealthvm_persona_model;
extern unsigned int stealthvm_persona_stepping;
extern unsigned int stealthvm_persona_cores;
extern unsigned int stealthvm_persona_threads;
/* F1: stealthvm_persona_ccds removed -- it was a module_param with zero
 * consumers (the cpuid.c persona synthesis reads cores_per_ccd/cores/threads,
 * never a CCD count). The QEMU-ACPI side has its own STEALTHVM_AMD_CCD_COUNT. */
extern unsigned int stealthvm_persona_cores_per_ccd;
extern unsigned int stealthvm_persona_l3_per_ccd_mb;
extern unsigned int stealthvm_persona_cbit;
extern unsigned int stealthvm_persona_pa_reduction;

/*
 * ---- R11 D3: AMD MSR shaping (kvm.ko + kvm_amd.ko) ----
 *
 * F1: the dead watt-unit knob stealthvm_amd_rapl_tdp_w (declared + module_param'd
 * + EXPORTed with ZERO consumers) was removed from this header and the SSOT TU.
 *
 * AMD RAPL package TDP is the single knob stealthvm_amd_rapl_tdp_uw, in
 * MICROWATTS (uW) -- one name, one unit, no W-vs-uW 10^6 drift. It stays a
 * file-static knob defined and consumed inside amd-rapl.patch (arch/x86/kvm/
 * x86.c); it is deliberately NOT re-homed to this SSOT TU and NOT declared
 * extern here, because its existing prefixed sysfs node
 *   /sys/module/kvm/parameters/stealthvm_amd_rapl_tdp_uw
 * is written BY NAME by the operator path (stealthvm.conf.example
 * STEALTHVM_AMD_RAPL_TDP_UW -> module 38). Re-homing would drop the prefix and
 * break that contract. It is therefore a legacy prefixed knob tracked in
 * tests/kvm-legacy-prefixed-params.txt (F2), not a header extern.
 */
extern u64          stealthvm_amd_patch_level;

/*
 * ---- R11 D5: AMD microcode / RAPL / CPPC (kvm.ko) ----
 *
 * stealthvm_amd_microcode is the live enable gate for MSR_AMD64_PATCH_LEVEL
 * (0x8B) revision shaping; F1 rewired amd-microcode-version.patch (x86.c) to
 * consume THIS header knob instead of its former file-static
 * stealthvm_amd_microcode_enable, so the header symbol is no longer a dead
 * no-op. The three unimplemented knobs stealthvm_intel_msr_ignore,
 * stealthvm_amd_rapl_taskspec and stealthvm_amd_rapl_canonical were removed:
 * they were declared + module_param'd + EXPORTed but implemented nowhere.
 */
extern bool         stealthvm_amd_microcode;
extern unsigned int stealthvm_amd_microcode_revision;

extern bool         stealthvm_amd_rapl;

extern bool         stealthvm_amd_cppc;
extern unsigned int stealthvm_amd_cppc_lowest;
extern unsigned int stealthvm_amd_cppc_nominal;
extern unsigned int stealthvm_amd_cppc_highest;

/*
 * ---- R23 CPUID16: host CPUID timing-info leaf passthrough (kvm.ko) ----
 *
 * Gate for stealthvm_cpuid_forward_timing_leaf() (arch/x86/kvm/cpuid.c,
 * patches/kvm/cpuid-timing-passthrough.patch).  When set, a KVM
 * host-passthrough guest that executes CPUID basic leaf 0x15 (TSC /
 * core-crystal clock) or 0x16 (processor base/max/bus frequency MHz)
 * with NO explicit guest CPUID entry observes the host's real register
 * values instead of all-zero -- bounded by the guest max basic leaf
 * (CPUID.0:EAX) and by actual host support (nothing is fabricated).
 *
 * Storage/EXPORT/module_param live in arch/x86/kvm/stealthvm_params.c;
 * cpuid.c is the sole in-tree consumer and declares the extern inline
 * (R11 D2 persona pattern).  Default 0 == strict upstream behaviour.
 * sysfs: /sys/module/kvm/parameters/cpuid_timing_passthrough
 */
extern bool         stealthvm_cpuid_timing_passthrough;

/*
 * ---- R23 feature-control-init: firmware-like Intel IA32_FEATURE_CONTROL ----
 *
 * Gate for the firmware-like 0x3A (MSR_IA32_FEAT_CTL) power-on seeding in
 * arch/x86/kvm/vmx/vmx.c (patches/kvm/feature-control-init.patch).  When set, a
 * guest's initial RDMSR(0x3A) reads a locked value (FEAT_CTL_LOCKED, plus
 * FEAT_CTL_VMX_ENABLED_OUTSIDE_SMX when nested VMX is exposed) instead of the
 * raw VMX reset value 0, as real platform firmware would leave it.  Idempotent,
 * fail-closed (stays at upstream 0 if SGX/SGX-LC/LMCE are exposed); guest
 * post-lock WRMSR keeps upstream #GP and host-initiated migration writes are
 * preserved.  AMD has no 0x3A and never reads this knob.
 *
 * Storage/EXPORT/module_param live in arch/x86/kvm/stealthvm_params.c (R13 G4
 * single source of truth); vmx.c is the sole in-tree consumer and declares the
 * extern inline (R11 D2 persona pattern).  Default 0 == strict upstream.
 * sysfs: /sys/module/kvm/parameters/feature_control_init
 */
extern bool         stealthvm_feature_control_init;

/*
 * ---- Accessor helpers ----
 *
 * stealthvm_amd_persona_enabled() is defined by R11 D2 in
 * arch/x86/kvm/stealthvm_params.c; D1e's R12 patch consumes it for
 * the kernel-side cross-check.
 *
 * SV-012: stealthvm_svm_shape_msr() is NO LONGER declared here. It is a
 * private (static) helper in svm.c, invoked by core through the
 * kvm_x86_ops.stealthvm_shape_msr static-call op
 * (KVM_X86_OP_OPTIONAL_RET0), so core never imports a kvm-amd.ko symbol.
 */
bool stealthvm_amd_persona_enabled(void);

#endif /* _LINUX_STEALTHVM_PARAMS_H */
