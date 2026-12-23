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
 * R12.1 rename rule (B9-N1..N5 adversarial validation fix):
 *   - Kernel symbol names stay stealthvm_hv_* / stealthvm_amd_* /
 *     stealthvm_persona_* (internal only, never escape as
 *     userspace-visible identifiers).
 *   - module_param_named() renames each to drop the stealthvm_ prefix:
 *       stealthvm_hv_fastpath_xmm   -> /sys/module/kvm/parameters/hv_fastpath_xmm
 *       stealthvm_amd_persona       -> /sys/module/kvm/parameters/amd_persona
 *       stealthvm_persona_family    -> /sys/module/kvm/parameters/persona_family
 *     so a userspace probe cannot fingerprint the project by listing
 *     /sys/module/kvm/parameters/stealthvm_*.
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

/*
 * ---- R11 D1: Hyper-V nested enlightenments (kvm.ko) ----
 */
extern bool stealthvm_hv_nested_hypercalls;
extern bool stealthvm_hv_nested_debug;
extern bool stealthvm_hv_direct_synic;
extern bool stealthvm_hv_vp_assist_nested_ctrl;

/* Isolated so a later TLFS re-read can re-point from 19 without rebuilds. */
#ifndef STEALTHVM_HV_DIRECT_SYNIC_BIT
#define STEALTHVM_HV_DIRECT_SYNIC_BIT 19
#endif
#ifndef HV_VP_ASSIST_NESTED_CTRL_OFFSET
#define HV_VP_ASSIST_NESTED_CTRL_OFFSET 0x20
#endif

/*
 * ---- R11 D1: Enlightened VMCS v2 (kvm_intel.ko) ----
 */
extern bool stealthvm_hv_evmcs_v2;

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
extern unsigned int stealthvm_persona_ccds;
extern unsigned int stealthvm_persona_cores_per_ccd;
extern unsigned int stealthvm_persona_l3_per_ccd_mb;
extern unsigned int stealthvm_persona_cbit;
extern unsigned int stealthvm_persona_pa_reduction;

/*
 * ---- R11 D3: AMD MSR shaping (kvm.ko + kvm_amd.ko) ----
 */
extern u64          stealthvm_amd_patch_level;
extern unsigned int stealthvm_amd_rapl_tdp_w;
extern bool         stealthvm_intel_msr_ignore;

/*
 * ---- R11 D5: AMD microcode / RAPL / CPPC (kvm.ko) ----
 */
extern bool         stealthvm_amd_microcode;
extern unsigned int stealthvm_amd_microcode_revision;

extern bool         stealthvm_amd_rapl;
extern bool         stealthvm_amd_rapl_taskspec;
extern bool         stealthvm_amd_rapl_canonical;

extern bool         stealthvm_amd_cppc;
extern unsigned int stealthvm_amd_cppc_lowest;
extern unsigned int stealthvm_amd_cppc_nominal;
extern unsigned int stealthvm_amd_cppc_highest;

/*
 * ---- Accessor helpers ----
 *
 * svm.c carries vcpu-local shadows and the EXPORT_SYMBOL_GPL that
 * x86.c calls into. Declaring the hook here keeps the extern-in-.c
 * forward decl out of amd-msr-corpus.patch.
 *
 * stealthvm_amd_persona_enabled() is defined by R11 D2 in
 * arch/x86/kvm/stealthvm_params.c; D1e's R12 patch consumes it for
 * the kernel-side cross-check.
 */
struct kvm_vcpu;
int  stealthvm_svm_shape_msr(struct kvm_vcpu *vcpu, bool write,
                             u32 index, u64 *data);
bool stealthvm_amd_persona_enabled(void);

#endif /* _LINUX_STEALTHVM_PARAMS_H */
