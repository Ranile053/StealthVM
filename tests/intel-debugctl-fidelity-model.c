// tests/intel-debugctl-fidelity-model.c -- compilable C model of the Intel VMX
// IA32_DEBUGCTL (0x1D9) read-back fidelity decision logic added by
// patches/kvm/intel-debugctl-fidelity.patch. This is NOT the kernel: it is a
// standalone transcription of the exact bit arithmetic in
//   vmx_get_supported_debugctl() / vmx_debugctl_shadow_only_bits() /
//   vmx_guest_debugctl_write()/_read() / the vmx_set_msr() 0x1D9 case
// so the algorithm compiles with a normal C compiler and its truth table can be
// asserted here (the real kvm-intel.ko build + VM boot is unavailable in this
// environment; that boundary is stated in the report).
//
// Build/run:  cc -I -std=c11 -Wall -Wextra -o m intel-debugctl-fidelity-model.c && ./m
// Exit 0 = all contracts hold, 1 = mismatch.

#include <stdio.h>
#include <stdint.h>
#include <stdbool.h>

typedef uint64_t u64;

/* --- arch bit definitions (asm/msr-index.h) --- */
#define DEBUGCTLMSR_LBR                 (1ull << 0)
#define DEBUGCTLMSR_BTF                 (1ull << 1)
#define DEBUGCTLMSR_BUS_LOCK_DETECT     (1ull << 2)
#define DEBUGCTLMSR_BTS                 (1ull << 7)   /* an unsupported bit */
#define DEBUGCTLMSR_FREEZE_LBRS_ON_PMI  (1ull << 11)
#define DEBUGCTLMSR_FREEZE_PERFMON_ON_PMI (1ull << 12)

/* host/guest capability snapshot driving the decision */
struct caps {
    bool host_bus_lock;   /* boot_cpu_has(X86_FEATURE_BUS_LOCK_DETECT) */
    bool guest_bus_lock;  /* guest_cpuid_has(..., BUS_LOCK_DETECT) */
    bool lbr_fmt;         /* kvm_caps.supported_perf_cap & PMU_CAP_LBR_FMT */
    bool lbr_enabled;     /* intel_pmu_lbr_is_enabled() == records.nr != 0 */
};

/* mirror of vmx_get_supported_debugctl() (unchanged upstream helper) */
static u64 supported_debugctl(const struct caps *c, bool host_initiated)
{
    u64 d = 0;
    if (c->host_bus_lock && (host_initiated || c->guest_bus_lock))
        d |= DEBUGCTLMSR_BUS_LOCK_DETECT;
    if (c->lbr_fmt && (host_initiated || c->lbr_enabled))
        d |= DEBUGCTLMSR_LBR | DEBUGCTLMSR_FREEZE_LBRS_ON_PMI;
    return d;
}

/* mirror of vmx_debugctl_shadow_only_bits(): bits that must never hit hw */
static u64 shadow_only_bits(const struct caps *c)
{
    u64 bits = DEBUGCTLMSR_BTF;
    if (!(c->lbr_fmt && c->lbr_enabled))
        bits |= DEBUGCTLMSR_LBR | DEBUGCTLMSR_FREEZE_LBRS_ON_PMI;
    return bits;
}

/* per-vCPU model: the VMCS GUEST_IA32_DEBUGCTL and the fidelity shadow */
struct vcpu {
    u64 vmcs;      /* GUEST_IA32_DEBUGCTL (real/hardware-visible) */
    u64 shadow;    /* stealthvm_debugctl_shadow (guest-visible) */
    bool lbr_event;
};

/* mirror of vmx_guest_debugctl_write() */
static void guest_debugctl_write(struct vcpu *v, const struct caps *c,
                                 bool gate, u64 val)
{
    if (!gate) { v->vmcs = val; return; }        /* byte-for-byte upstream */
    v->shadow = val;
    v->vmcs = val & ~shadow_only_bits(c);
}

/* mirror of vmx_guest_debugctl_read() */
static u64 guest_debugctl_read(const struct vcpu *v, bool gate)
{
    return gate ? v->shadow : v->vmcs;
}

/* result of a WRMSR(0x1D9) */
struct wr { bool gp; };

/* mirror of the vmx_set_msr() MSR_IA32_DEBUGCTLMSR case (both branches) */
static struct wr set_debugctl(struct vcpu *v, const struct caps *c, bool gate,
                              u64 data, bool host_initiated)
{
    u64 invalid = data & ~supported_debugctl(c, host_initiated);
    struct wr r = { .gp = false };

    if (gate) {
        if (invalid & ~(DEBUGCTLMSR_BTF | DEBUGCTLMSR_LBR)) { r.gp = true; return r; }
        guest_debugctl_write(v, c, true, data);
        if (c->lbr_enabled && !v->lbr_event && (data & DEBUGCTLMSR_LBR))
            v->lbr_event = true;
        return r;
    }

    /* upstream path */
    if (invalid & (DEBUGCTLMSR_BTF | DEBUGCTLMSR_LBR)) {
        data &= ~(DEBUGCTLMSR_BTF | DEBUGCTLMSR_LBR);
        invalid &= ~(DEBUGCTLMSR_BTF | DEBUGCTLMSR_LBR);
    }
    if (invalid) { r.gp = true; return r; }
    guest_debugctl_write(v, c, false, data);
    if (c->lbr_enabled && !v->lbr_event && (data & DEBUGCTLMSR_LBR))
        v->lbr_event = true;
    return r;
}

static int fails = 0;
static void check(const char *desc, bool cond)
{
    printf("%s: %s\n", cond ? "ok  " : "FAIL", desc);
    if (!cond) fails++;
}

int main(void)
{
    /* LBR genuinely UNSUPPORTED (the common guest): no PMU LBR format */
    struct caps nolbr = { .host_bus_lock=false, .guest_bus_lock=false,
                          .lbr_fmt=false, .lbr_enabled=false };
    /* LBR genuinely SUPPORTED + enabled for the guest */
    struct caps lbr   = { .host_bus_lock=false, .guest_bus_lock=false,
                          .lbr_fmt=true,  .lbr_enabled=true };

    struct vcpu v;

    /* reset: init_vmcs seeds shadow 0 through the write helper */
    v = (struct vcpu){0};
    guest_debugctl_write(&v, &nolbr, true, 0);
    check("reset: shadow initialised to 0", v.shadow == 0 && v.vmcs == 0);

    /* ---- the task's probe: old=0; WRMSR(3); new=RDMSR ---- */
    /* upstream (gate off): write 3 silently dropped, read back 0 */
    v = (struct vcpu){0};
    struct wr r = set_debugctl(&v, &nolbr, false, 3, false);
    check("disabled==upstream: WRMSR(3) no #GP", !r.gp);
    check("disabled==upstream: RDMSR reads back 0 (BTF|LBR dropped)",
          guest_debugctl_read(&v, false) == 0);

    /* fidelity (gate on): write 3, read 3; vmcs clears BTF and LBR */
    v = (struct vcpu){0};
    r = set_debugctl(&v, &nolbr, true, 3, false);
    check("fidelity: WRMSR(3) no #GP", !r.gp);
    check("fidelity: RDMSR reads back 3 (shadow)", guest_debugctl_read(&v, true) == 3);
    check("fidelity: VMCS/hardware has BTF cleared", !(v.vmcs & DEBUGCTLMSR_BTF));
    check("fidelity: VMCS/hardware has LBR cleared (unsupported)", !(v.vmcs & DEBUGCTLMSR_LBR));
    check("fidelity: VMCS is 0 (no supported bits in 3 here)", v.vmcs == 0);
    check("fidelity: no LBR perf event armed for unsupported-LBR write", !v.lbr_event);

    /* BTF-only (bit1): accepted, read back, no hw, no LBR event */
    v = (struct vcpu){0};
    r = set_debugctl(&v, &nolbr, true, DEBUGCTLMSR_BTF, false);
    check("fidelity: BTF-only no #GP", !r.gp);
    check("fidelity: BTF-only reads back via shadow", guest_debugctl_read(&v, true) == DEBUGCTLMSR_BTF);
    check("fidelity: BTF-only never programs BTF into hw", !(v.vmcs & DEBUGCTLMSR_BTF) && v.vmcs == 0);
    check("fidelity: BTF-only arms NO LBR event", !v.lbr_event);

    /* reserved/unsupported bit OTHER than BTF|LBR -> #GP (upstream semantics) */
    v = (struct vcpu){0};
    r = set_debugctl(&v, &nolbr, true, DEBUGCTLMSR_BTS, false);
    check("fidelity: reserved bit (BTS) -> #GP", r.gp);
    v = (struct vcpu){0};
    r = set_debugctl(&v, &nolbr, true, DEBUGCTLMSR_FREEZE_PERFMON_ON_PMI, false);
    check("fidelity: unsupported FREEZE_PERFMON_ON_PMI -> #GP", r.gp);
    v = (struct vcpu){0};
    r = set_debugctl(&v, &nolbr, true, (1ull<<34), false);
    check("fidelity: high reserved bit -> #GP", r.gp);
    /* mixed: reserved + BTF still #GPs on the reserved bit */
    v = (struct vcpu){0};
    r = set_debugctl(&v, &nolbr, true, DEBUGCTLMSR_BTF | DEBUGCTLMSR_BTS, false);
    check("fidelity: BTF + reserved still #GP (reserved bit decides)", r.gp);

    /* ---- real LBR support: keep LBR hardware, never BTF ---- */
    v = (struct vcpu){0};
    r = set_debugctl(&v, &lbr, true, DEBUGCTLMSR_LBR, false);
    check("fidelity+LBR: WRMSR(LBR) no #GP", !r.gp);
    check("fidelity+LBR: LBR reaches real VMCS/hardware", (v.vmcs & DEBUGCTLMSR_LBR) != 0);
    check("fidelity+LBR: LBR perf event armed (no regression)", v.lbr_event);
    check("fidelity+LBR: RDMSR reads back LBR", guest_debugctl_read(&v, true) == DEBUGCTLMSR_LBR);

    /* real LBR + BTF together: LBR to hw, BTF only in shadow, event armed */
    v = (struct vcpu){0};
    r = set_debugctl(&v, &lbr, true, DEBUGCTLMSR_LBR | DEBUGCTLMSR_BTF, false);
    check("fidelity+LBR: BTF|LBR no #GP", !r.gp);
    check("fidelity+LBR: LBR in hw, BTF NOT in hw",
          (v.vmcs & DEBUGCTLMSR_LBR) && !(v.vmcs & DEBUGCTLMSR_BTF));
    check("fidelity+LBR: shadow keeps BTF|LBR (read-back)",
          guest_debugctl_read(&v, true) == (DEBUGCTLMSR_LBR | DEBUGCTLMSR_BTF));
    check("fidelity+LBR: LBR event armed", v.lbr_event);

    /* gate OFF with real LBR must stay exactly upstream (LBR alone round-trips) */
    v = (struct vcpu){0};
    r = set_debugctl(&v, &lbr, false, DEBUGCTLMSR_LBR, false);
    check("disabled+LBR==upstream: LBR round-trips via VMCS", !r.gp &&
          guest_debugctl_read(&v, false) == DEBUGCTLMSR_LBR && v.lbr_event);

    /* ---- host-initiated (migration) get/set round-trip ---- */
    v = (struct vcpu){0};
    r = set_debugctl(&v, &nolbr, true, 3, /*host_initiated=*/true);
    check("fidelity: host-initiated WRMSR(3) no #GP", !r.gp);
    check("fidelity: host-initiated read returns guest-visible shadow (3)",
          guest_debugctl_read(&v, true) == 3);
    check("fidelity: host-initiated write keeps hw safe (no BTF/LBR)", v.vmcs == 0);

    /* ---- nested coherence: single shadow swapped by entry/exit helpers ---- */
    /* L1 sets DEBUGCTL=BTF|? , enters L2 (save pre_vmenter via READ helper),
       L2 overwrites shadow, L2->L1 exit writes 0 -> L1 sees 0 (VM-exit clears),
       and a non-load re-entry restores L1's saved value. */
    v = (struct vcpu){0};
    set_debugctl(&v, &nolbr, true, DEBUGCTLMSR_BTF, false);     /* L1 WRMSR */
    u64 pre_vmenter = guest_debugctl_read(&v, true);            /* nested save (full) */
    check("nested: pre_vmenter save captures L1 guest-visible value", pre_vmenter == DEBUGCTLMSR_BTF);
    guest_debugctl_write(&v, &nolbr, true, DEBUGCTLMSR_LBR|DEBUGCTLMSR_BTF); /* enter L2 w/ vmcs12 val */
    /* L2 runs, reads back its own debugctl */
    check("nested: L2 reads its own guest-visible debugctl",
          guest_debugctl_read(&v, true) == (DEBUGCTLMSR_LBR|DEBUGCTLMSR_BTF));
    check("nested: L2 hw has no BTF (and no unsupported LBR)", v.vmcs == 0);
    guest_debugctl_write(&v, &nolbr, true, 0);                  /* L2->L1 exit clears */
    check("nested: after L2->L1 exit guest-visible DEBUGCTL is 0 (VM-exit clears)",
          guest_debugctl_read(&v, true) == 0);
    guest_debugctl_write(&v, &nolbr, true, pre_vmenter);        /* non-load re-entry restores L1 */
    check("nested: non-load re-entry restores L1 saved value via write helper",
          guest_debugctl_read(&v, true) == DEBUGCTLMSR_BTF);

    printf("\n");
    if (fails == 0) { printf("C MODEL PASS: Intel DEBUGCTL fidelity contracts hold\n"); return 0; }
    printf("C MODEL FAIL: %d mismatch(es)\n", fails);
    return 1;
}
