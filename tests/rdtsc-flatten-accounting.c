/*
 * tests/rdtsc-flatten-accounting.c -- StealthVM rdtsc-flatten accounting gate.
 *
 * User-space harness that COMPILES AND RUNS the actual compensation code
 * extracted verbatim from patches/kvm/rdtsc-flatten.patch (the runner strips
 * the leading '+' from the inserted block and drops it next to this file as
 * rdtsc_flatten_block.inc, which is #included below between the kernel-symbol
 * mocks and the test driver).
 *
 * It proves the behaviours the accounting fix must have:
 *   T1 workload execution time is NEVER part of the subtracted amount;
 *   T2 guest-visible TSC is monotonically nondecreasing across every exit,
 *      including repeated long-workload execution;
 *   T3 serializing RDTSC/RDTSCP deltas around CPUID stay >= 0 and are
 *      workload-independent (the exact class the old entry..exit timing broke);
 *   T4 WRMSR(IA32_TSC,X); RDMSR(IA32_TSC) reads back the written offset across
 *      the 0..2-exit shadow window (and compensation resumes just past it),
 *      using the real hook order: post_exit -> MSR handler marks pending ->
 *      next pre_enter consumes it;
 *   T5 unsupported combinations (nested L2, TSC scaling, live HV ref-TSC page,
 *      backward host TSC, first entry) are no-ops;
 *   T6 the pure arithmetic kernel never returns more than the host gap.
 *   T7 disabling clears carried state so re-enable cannot consume a stale
 *      timestamp, and dropping the snapshot models userspace/idle boundaries.
 *
 * Exit 0 = all checks pass, 1 = a behavioural check failed.
 */
#include <stdint.h>
#include <stdbool.h>
#include <stdio.h>

/* ---- minimal kernel-symbol mocks the extracted block compiles against ---- */
typedef uint64_t u64;
typedef unsigned int uint;

#define __read_mostly
#define likely(x)   (x)
#define unlikely(x) (x)
#define READ_ONCE(x) (x)
#define module_param_named(a, b, c, d)
#define MODULE_PARM_DESC(a, b)

/* Controllable host clock + RNG so each hook call is deterministic. */
static u64 g_host_tsc;      /* value rdtsc_ordered() returns on next call   */
static u64 g_rng;           /* value get_random_u32() returns on next call  */
static inline u64 rdtsc_ordered(void) { return g_host_tsc; }
static inline uint32_t get_random_u32(void) { return (uint32_t)g_rng; }

enum hv_tsc_page_status {
	HV_TSC_PAGE_UNSET = 0,
	HV_TSC_PAGE_GUEST_CHANGED,
	HV_TSC_PAGE_HOST_CHANGED,
	HV_TSC_PAGE_SET,
	HV_TSC_PAGE_BROKEN,
};
struct kvm_hv_mock { enum hv_tsc_page_status hv_tsc_page_status; };
struct kvm_mock { struct kvm_hv_mock hv; };

struct kvm_vcpu_arch_mock {
	u64  stealthvm_rdtsc_last_exit_tsc;
	u64  stealthvm_rdtsc_exit_counter;
	u64  stealthvm_rdtsc_last_tsc_msr_exit;
	bool stealthvm_rdtsc_tsc_msr_pending;
	bool stealthvm_rdtsc_special_exit;	/* R23 exit-class (INVD/WBINVD) */
	u64  l1_tsc_offset;
	u64  tsc_offset;
	u64  l1_tsc_scaling_ratio;
};
struct kvm_vcpu {
	struct kvm_vcpu_arch_mock arch;
	struct kvm_mock *kvm;
	int guest_mode;
};

static inline struct kvm_hv_mock *to_kvm_hv(struct kvm_mock *k) { return &k->hv; }
static inline bool is_guest_mode(struct kvm_vcpu *v) { return v->guest_mode != 0; }

struct kvm_caps_mock { u64 default_tsc_scaling_ratio; };
#define TSC_RATIO_DEFAULT (1ULL << 48)
static struct kvm_caps_mock kvm_caps = { .default_tsc_scaling_ratio = TSC_RATIO_DEFAULT };

/* Non-nested, no-scaling model of the canonical KVM path: guest_tsc stays
 * host_tsc + l1_tsc_offset, and tsc_offset tracks l1_tsc_offset. */
static inline void kvm_vcpu_write_tsc_offset(struct kvm_vcpu *v, u64 l1_offset)
{
	v->arch.l1_tsc_offset = l1_offset;
	v->arch.tsc_offset = l1_offset;
}

/* ===================== the code under test (verbatim) ===================== */
#include "rdtsc_flatten_block.inc"
/* ========================================================================= */

static int failures;
#define CHECK(cond, ...) do {                                               \
	if (!(cond)) { failures++; printf("FAIL: "); printf(__VA_ARGS__);   \
		       printf("  [%s:%d]\n", __func__, __LINE__); }        \
} while (0)

static struct kvm_mock g_kvm;

static void reset_vcpu(struct kvm_vcpu *v, u64 base_offset)
{
	v->arch.stealthvm_rdtsc_last_exit_tsc = 0;
	v->arch.stealthvm_rdtsc_exit_counter = 0;
	v->arch.stealthvm_rdtsc_last_tsc_msr_exit = 0;
	v->arch.stealthvm_rdtsc_tsc_msr_pending = false;
	v->arch.stealthvm_rdtsc_special_exit = false;
	v->arch.l1_tsc_offset = base_offset;
	v->arch.tsc_offset = base_offset;
	v->arch.l1_tsc_scaling_ratio = TSC_RATIO_DEFAULT;
	v->guest_mode = 0;
	g_kvm.hv.hv_tsc_page_status = HV_TSC_PAGE_UNSET;
	v->kvm = &g_kvm;
}

/* Model "VMEXIT at host time t_exit". */
static void do_exit(struct kvm_vcpu *v, u64 t_exit)
{
	g_host_tsc = t_exit;
	stealthvm_rdtsc_post_exit(v);
}
/* Model "re-enter the guest at host time t_enter"; returns resulting offset. */
static u64 do_enter(struct kvm_vcpu *v, u64 t_enter)
{
	g_host_tsc = t_enter;
	stealthvm_rdtsc_pre_enter(v);
	return v->arch.l1_tsc_offset;
}

/* Deterministic LCG for scenario generation (NOT the code under test). */
static u64 lcg_state = 0x123456789abcdefULL;
static u64 lcg(void) { lcg_state = lcg_state * 6364136223846793005ULL + 1442695040888963407ULL; return lcg_state; }

static void set_params(bool hide, uint budget, uint sigma, uint cap)
{
	stealthvm_rdtsc_hide_vmexit = hide;
	stealthvm_rdtsc_vmexit_budget_cycles = budget;
	stealthvm_rdtsc_sigma = sigma;
	stealthvm_rdtsc_max_subtract_cycles = cap;
	g_rng = 0;
}

/*
 * Drive K exits with the given per-exit host gaps and post-entry workloads and
 * verify the guest-visible TSC never goes backward. Returns the subtracted
 * amount observed at each entry via out_sub[] (host-side only, by construction).
 */
static void run_sequence(struct kvm_vcpu *v, int K, const u64 *gap,
			 const u64 *workload, u64 *out_sub, const char *tag)
{
	u64 t_enter = 100000;       /* arbitrary host start */
	u64 prev_guest;
	int k;

	/* First VMENTRY of the run: last_exit==0, nothing to hide. */
	do_enter(v, t_enter);
	prev_guest = t_enter + v->arch.l1_tsc_offset;   /* guest's first RDTSC */

	for (k = 0; k < K; k++) {
		u64 t_exit = t_enter + workload[k];
		u64 g_exit = t_exit + v->arch.l1_tsc_offset;  /* RDTSC before VMEXIT */
		u64 off_before, off_after, g_enter;

		CHECK(g_exit >= prev_guest,
		      "%s: guest TSC went backward during run %d", tag, k);
		prev_guest = g_exit;

		/* VMEXIT, then host handles it for gap[k] cycles, then re-enter.
		 * out_sub[k] is therefore the amount removed for host gap[k]. */
		do_exit(v, t_exit);
		t_enter = t_exit + gap[k];
		off_before = v->arch.l1_tsc_offset;
		off_after = do_enter(v, t_enter);
		if (out_sub)
			out_sub[k] = off_before - off_after;    /* cycles removed */

		g_enter = t_enter + off_after;                  /* RDTSC after re-entry */
		CHECK(g_enter >= prev_guest,
		      "%s: guest TSC went backward across exit %d: %llu < %llu",
		      tag, k, (unsigned long long)g_enter,
		      (unsigned long long)prev_guest);
		prev_guest = g_enter;
	}
}

/* T1 + T2 + T3: random long workloads, workload-independent subtraction. */
static void test_workload_excluded_and_monotonic(void)
{
	struct kvm_vcpu v;
	const int K = 400;
	u64 gap[400], wl_big[400], wl_small[400], sub_big[400], sub_small[400];
	int k;

	set_params(true, 32, 0 /*no jitter*/, 65536);

	for (k = 0; k < K; k++) {
		gap[k] = 1 + (lcg() % 50000);           /* host overhead 1..50000 */
		wl_big[k] = 1000000ULL + (lcg() % 4000000000ULL); /* huge workload */
		wl_small[k] = lcg() % 64;               /* tiny workload */
	}

	reset_vcpu(&v, 1ULL << 40);
	run_sequence(&v, K, gap, wl_big, sub_big, "bigwl");

	reset_vcpu(&v, 1ULL << 40);
	run_sequence(&v, K, gap, wl_small, sub_small, "smallwl");

	/* T1: identical gaps => identical subtractions regardless of workload. */
	for (k = 0; k < K; k++) {
		CHECK(sub_big[k] == sub_small[k],
		      "subtraction depended on workload at %d: big=%llu small=%llu",
		      k, (unsigned long long)sub_big[k],
		      (unsigned long long)sub_small[k]);
		/* And it equals the pure host-side formula (budget=32, cap=65536). */
		u64 expect = gap[k] <= 32 ? 0 :
			     (gap[k] - 32 > 65536 ? 65536 : gap[k] - 32);
		CHECK(sub_big[k] == expect,
		      "subtraction != host-gap formula at %d: got=%llu want=%llu",
		      k, (unsigned long long)sub_big[k],
		      (unsigned long long)expect);
		CHECK(sub_big[k] <= gap[k],
		      "subtracted more than host gap at %d", k);
	}
}

/* T3 explicit: RDTSC;CPUID;RDTSC delta across one exit, after a huge prior
 * workload, must be >= 0 and equal to (gap - sub), independent of workload. */
static void test_serializing_delta(void)
{
	struct kvm_vcpu v;
	u64 off_k, g_A, off_k1, g_B, delta_big, delta_small;
	const u64 GAP = 5000, BUDGET = 32;

	set_params(true, (uint)BUDGET, 0, 65536);

	/* huge workload before the CPUID exit */
	reset_vcpu(&v, 1ULL << 40);
	do_enter(&v, 100000);                       /* first entry (no-op) */
	off_k = v.arch.l1_tsc_offset;
	g_A = (100000 + 2000000000ULL) + off_k;     /* RDTSC right before CPUID */
	do_exit(&v, 100000 + 2000000000ULL);        /* CPUID VMEXIT */
	off_k1 = do_enter(&v, 100000 + 2000000000ULL + GAP);
	g_B = (100000 + 2000000000ULL + GAP) + off_k1; /* RDTSC right after re-entry */
	CHECK(g_B >= g_A, "serializing delta negative (big workload): B=%llu A=%llu",
	      (unsigned long long)g_B, (unsigned long long)g_A);
	delta_big = g_B - g_A;

	/* tiny workload before the CPUID exit, same gap */
	reset_vcpu(&v, 1ULL << 40);
	do_enter(&v, 100000);
	off_k = v.arch.l1_tsc_offset;
	g_A = (100000 + 10ULL) + off_k;
	do_exit(&v, 100000 + 10ULL);
	off_k1 = do_enter(&v, 100000 + 10ULL + GAP);
	g_B = (100000 + 10ULL + GAP) + off_k1;
	CHECK(g_B >= g_A, "serializing delta negative (tiny workload)");
	delta_small = g_B - g_A;

	CHECK(delta_big == delta_small,
	      "serializing delta workload-dependent: big=%llu small=%llu",
	      (unsigned long long)delta_big, (unsigned long long)delta_small);
	/* delta == gap - sub == budget (gap>budget, cap not hit, no jitter). */
	CHECK(delta_big == BUDGET,
	      "serializing delta != budget: got=%llu want=%llu",
	      (unsigned long long)delta_big, (unsigned long long)BUDGET);
}

/* T4: WRMSR(IA32_TSC,X); RDMSR(IA32_TSC)==X across the shadow window. */
static void test_tsc_msr_invariant(void)
{
	const u64 XOFF = 0xDEADBEEF00ULL;
	struct kvm_vcpu v;
	int intervening;

	set_params(true, 32, 0, 65536);

	/* 0, 1, 2 unrelated exits between the write and the read must preserve
	 * the offset; 3 unrelated exits must fall outside the window. */
	for (intervening = 0; intervening <= 3; intervening++) {
		u64 t = 100000;
		int i;

		reset_vcpu(&v, XOFF);        /* offset already set by "WRMSR(X)" */

		/*
		 * Real hook order for the WRMSR(IA32_TSC) exit:
		 * post_exit snapshots the VMEXIT, then the slow MSR handler runs
		 * and marks pending. The following pre_enter must consume that
		 * flag, skip this entry and arm the shadow window.
		 */
		do_exit(&v, t);
		stealthvm_rdtsc_mark_tsc_msr_exit(&v);
		t += 10000;
		do_enter(&v, t); t += 100;   /* re-enter: must NOT touch offset */
		CHECK(v.arch.l1_tsc_offset == XOFF,
		      "offset perturbed on WRMSR exit (intervening=%d)", intervening);
		CHECK(v.arch.stealthvm_rdtsc_tsc_msr_pending == false,
		      "pending MSR gate was not consumed by pre_enter (intervening=%d)",
		      intervening);

		for (i = 0; i < intervening; i++) {
			do_exit(&v, t); t += 10000;     /* unrelated natural exit */
			do_enter(&v, t); t += 100;
		}

		if (intervening <= 2) {
			CHECK(v.arch.l1_tsc_offset == XOFF,
			      "offset perturbed within shadow window (intervening=%d)",
			      intervening);
		} else {
			CHECK(v.arch.l1_tsc_offset != XOFF,
			      "compensation did not resume just past shadow window");
		}

		/* The RDMSR(IA32_TSC): within-window reads must still see XOFF. */
		if (intervening <= 2) {
			u64 rdmsr_off = v.arch.l1_tsc_offset;
			do_exit(&v, t);
			stealthvm_rdtsc_mark_tsc_msr_exit(&v);
			t += 10000;
			do_enter(&v, t);
			CHECK(rdmsr_off == XOFF,
			      "RDMSR(IA32_TSC) would not read back X (intervening=%d)",
			      intervening);
			CHECK(v.arch.l1_tsc_offset == XOFF,
			      "RDMSR exit was compensated before pending gate (intervening=%d)",
			      intervening);
		}
	}
}

/* T5: unsupported/edge combinations are no-ops. */
static void test_safety_gates(void)
{
	struct kvm_vcpu v;
	const u64 BASE = 1ULL << 40;

	set_params(true, 32, 0, 65536);

	/* nested L2 */
	reset_vcpu(&v, BASE); v.guest_mode = 1;
	do_exit(&v, 100000); do_enter(&v, 100000 + 50000);
	CHECK(v.arch.l1_tsc_offset == BASE, "nested L2 was compensated");

	/* active TSC scaling */
	reset_vcpu(&v, BASE); v.arch.l1_tsc_scaling_ratio = TSC_RATIO_DEFAULT + 1;
	do_exit(&v, 100000); do_enter(&v, 100000 + 50000);
	CHECK(v.arch.l1_tsc_offset == BASE, "TSC-scaling guest was compensated");

	/* live Hyper-V reference-TSC page */
	reset_vcpu(&v, BASE); g_kvm.hv.hv_tsc_page_status = HV_TSC_PAGE_SET;
	do_exit(&v, 100000); do_enter(&v, 100000 + 50000);
	CHECK(v.arch.l1_tsc_offset == BASE, "HV ref-TSC-page guest was compensated");

	/* backward host TSC (migration) */
	reset_vcpu(&v, BASE);
	do_exit(&v, 100000); do_enter(&v, 99999);
	CHECK(v.arch.l1_tsc_offset == BASE, "backward host TSC was compensated");

	/* first entry (no prior exit) */
	reset_vcpu(&v, BASE);
	do_enter(&v, 100000);
	CHECK(v.arch.l1_tsc_offset == BASE, "first entry was compensated");

	/* sanity: with all gates clear, compensation DOES apply */
	reset_vcpu(&v, BASE);
	do_exit(&v, 100000); do_enter(&v, 100000 + 50000);
	CHECK(v.arch.l1_tsc_offset == BASE - (50000 - 32),
	      "baseline compensation did not apply: off=%llu",
	      (unsigned long long)v.arch.l1_tsc_offset);
}

/* T6: pure arithmetic kernel properties over random inputs. */
static void test_calc_subtract(void)
{
	int i;
	CHECK(stealthvm_rdtsc_calc_subtract(10, 32, 65536, 0) == 0,
	      "gap<=budget must yield 0");
	CHECK(stealthvm_rdtsc_calc_subtract(100, 32, 65536, 0) == 68,
	      "gap-budget when under cap");
	CHECK(stealthvm_rdtsc_calc_subtract(1000000, 32, 65536, 0) == 65536,
	      "cap must clamp");
	CHECK(stealthvm_rdtsc_calc_subtract(100, 32, 65536, 1000) == 68,
	      "jitter>=surplus must drop to 0 jitter");

	for (i = 0; i < 200000; i++) {
		u64 gap = lcg() % 5000000ULL;
		u64 budget = lcg() % 2000ULL;
		u64 cap = lcg() % 100000ULL;
		u64 jit = lcg() % 16ULL;
		u64 r = stealthvm_rdtsc_calc_subtract(gap, budget, cap, jit);
		CHECK(r <= gap, "calc_subtract returned more than the host gap");
		if (gap <= budget)
			CHECK(r == 0, "calc_subtract nonzero for gap<=budget");
	}
}

/*
 * T7: dynamic disable/re-enable and boundary reset cannot resurrect old state.
 * The real vcpu_block()/KVM_RUN entry points clear last_exit_tsc at their
 * boundaries; clearing the same field below models those boundaries.
 */
static void test_toggle_and_boundaries(void)
{
	struct kvm_vcpu v;
	const u64 BASE = 1ULL << 40;

	set_params(true, 32, 0, 65536);

	/* Disabling clears any carried snapshot at post_exit. */
	reset_vcpu(&v, BASE);
	do_exit(&v, 100000);                  /* enabled: captures snapshot */
	set_params(false, 32, 0, 65536);
	do_exit(&v, 100100);                  /* disabled: must drop old state */
	set_params(true, 32, 0, 65536);
	do_enter(&v, 1000000000ULL);          /* huge gap must NOT be charged */
	CHECK(v.arch.l1_tsc_offset == BASE,
	      "disabled exit left a stale snapshot across re-enable");

	/* pre_enter while disabled also consumes the old snapshot/pending. */
	reset_vcpu(&v, BASE);
	do_exit(&v, 200000);
	stealthvm_rdtsc_mark_tsc_msr_exit(&v);
	set_params(false, 32, 0, 65536);
	CHECK(do_enter(&v, 200100) == BASE, "pre_enter while disabled changed offset");
	CHECK(v.arch.stealthvm_rdtsc_tsc_msr_pending == false,
	      "pre_enter while disabled left pending MSR flag armed");
	CHECK(v.arch.stealthvm_rdtsc_last_exit_tsc == 0,
	      "pre_enter while disabled did not clear snapshot");

	/* Clearing the snapshot models vcpu_block()/KVM_RUN boundary handling. */
	set_params(true, 32, 0, 65536);
	reset_vcpu(&v, BASE);
	do_exit(&v, 300000);
	v.arch.stealthvm_rdtsc_last_exit_tsc = 0;
	do_enter(&v, 1000000000ULL);
	CHECK(v.arch.l1_tsc_offset == BASE,
	      "boundary-cleared snapshot still charged userspace/idle time");
}

/*
 * T8: R23 exit-class. A cache-flushing exit (INVD/WBINVD) sets
 * stealthvm_rdtsc_special_exit; pre_enter must EXCLUDE that exit from
 * compensation (leave the real flush+exit cost in the guest TSC), consume the
 * flag, and resume ordinary compensation on the next exit. The flag must also
 * be cleared while the feature is disabled so it cannot leak into a later exit.
 */
static void test_special_exit_excluded(void)
{
	struct kvm_vcpu v;
	const u64 BASE = 1ULL << 40;

	set_params(true, 32, 0, 65536);

	/* A WBINVD-class exit (large real host gap) must NOT be compensated. */
	reset_vcpu(&v, BASE);
	do_exit(&v, 100000);
	v.arch.stealthvm_rdtsc_special_exit = true;     /* set by the flush handler */
	do_enter(&v, 100000 + 2000000);                 /* 2,000,000-cycle flush gap */
	CHECK(v.arch.l1_tsc_offset == BASE,
	      "special-exit (WBINVD) was compensated: off=%llu",
	      (unsigned long long)v.arch.l1_tsc_offset);
	CHECK(v.arch.stealthvm_rdtsc_special_exit == false,
	      "special-exit flag was not consumed by pre_enter");

	/* The very next ORDINARY exit must compensate as usual. */
	do_exit(&v, 100000 + 2000000 + 10);
	do_enter(&v, 100000 + 2000000 + 10 + 50000);
	CHECK(v.arch.l1_tsc_offset == BASE - (50000 - 32),
	      "ordinary exit after a special-exit was not compensated: off=%llu",
	      (unsigned long long)v.arch.l1_tsc_offset);

	/* Monotonicity: a non-compensated WBINVD must never push guest TSC back.
	 * off stays BASE across the special exit, so guest RDTSC only advances. */
	reset_vcpu(&v, BASE);
	do_enter(&v, 100000);                            /* first entry (no-op) */
	{
		u64 g_before = 100000 + v.arch.l1_tsc_offset;
		u64 g_after;
		do_exit(&v, 100000 + 100);
		v.arch.stealthvm_rdtsc_special_exit = true;
		do_enter(&v, 100000 + 100 + 900000);         /* long flush */
		g_after = (100000 + 100 + 900000) + v.arch.l1_tsc_offset;
		CHECK(g_after >= g_before,
		      "guest TSC went backward across an uncompensated WBINVD");
	}

	/* Disabled: the flag is cleared, never carried into a later enabled exit. */
	reset_vcpu(&v, BASE);
	do_exit(&v, 100000);
	v.arch.stealthvm_rdtsc_special_exit = true;
	set_params(false, 32, 0, 65536);
	do_enter(&v, 100000 + 50000);                    /* disabled: clears flag */
	CHECK(v.arch.stealthvm_rdtsc_special_exit == false,
	      "special-exit flag not cleared while disabled");
	set_params(true, 32, 0, 65536);
	reset_vcpu(&v, BASE);
	do_exit(&v, 200000);
	do_enter(&v, 200000 + 50000);                    /* no stale special flag */
	CHECK(v.arch.l1_tsc_offset == BASE - (50000 - 32),
	      "a stale special-exit flag suppressed a later ordinary exit");
}

int main(void)
{
	test_calc_subtract();
	test_workload_excluded_and_monotonic();
	test_serializing_delta();
	test_tsc_msr_invariant();
	test_safety_gates();
	test_toggle_and_boundaries();
	test_special_exit_excluded();

	if (failures) {
		printf("rdtsc-flatten-accounting: %d check(s) FAILED\n", failures);
		return 1;
	}
	printf("rdtsc-flatten-accounting: all checks passed\n");
	return 0;
}
