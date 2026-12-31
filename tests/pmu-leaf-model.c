/*
 * Executable model of KVM's vPMU, built by test-pmu-fixed-counters.sh.
 *
 * kernel_types.h and kernel_code.h hold kernel code copied verbatim: all of
 * pmu.h, pmu.c, vmx/pmu_intel.c and svm/pmu.c, the PMU structures and constants,
 * and those functions of cpuid.c and x86.c that handle leaf 0xA and PMU MSRs.
 * Only their environment is stubbed below, so the model cannot drift from the
 * code it checks.  The test builds it from the stock and from the patched tree.
 *
 *   host PMU -> kvm_init_pmu_capability() -> supported leaf 0xA (QEMU pmu=on
 *   forwards it unchanged) -> kvm_set_cpuid() -> kvm_pmu_refresh() -> guest
 *   RDPMC / RDMSR / WRMSR -> perf events -> overflow -> PMI
 *
 * usage: model [key=value ...]; prints one line of key=value results.
 *
 * What the model does not show: how real perf schedules the event, VM entry and
 * exit, and anything else that needs the hardware.
 */
#include <errno.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* ---- kernel basics ---- */
typedef uint8_t u8, __u8;
typedef uint32_t u32, __u32;
typedef unsigned long long u64, __u64;
typedef int32_t s32;
typedef long long s64;
typedef unsigned long ulong;
typedef struct { s64 counter; } atomic64_t;

#define __user
#define __initdata
#define __read_mostly
#define __always_inline		inline
#define EXPORT_SYMBOL_GPL(sym)
#define unlikely(c)		(c)
#define fallthrough		__attribute__((__fallthrough__))
#define BIT(n)			(1ul << (n))
#define BIT_ULL(n)		(1ull << (n))
#define GENMASK_ULL(h, l)	((~0ull >> (63 - (h))) & (~0ull << (l)))
#define ARRAY_SIZE(a)		(sizeof(a) / sizeof((a)[0]))
#define BUILD_BUG_ON(c)		((void)sizeof(char[1 - 2 * !!(c)]))
#define BUILD_BUG_ON_MSG(c, m)	BUILD_BUG_ON(c)
#define WARN_ON_ONCE(c)		(c)
#define KVM_BUG_ON(c, kvm)	(c)
#define container_of(p, type, member) \
	((type *)((char *)(p) - offsetof(type, member)))
/* Like the kernel's, min() refuses operands of different types. */
#define min(a, b) ({ typeof(a) a_ = (a); typeof(b) b_ = (b); \
		     (void)(&a_ == &b_); a_ < b_ ? a_ : b_; })
#define min_t(t, a, b)		((t)(a) < (t)(b) ? (t)(a) : (t)(b))
#define array_index_nospec(i, n) ((i) < (n) ? (i) : 0)
#define sort(base, n, size, cmp, swap) qsort(base, n, size, cmp)
#define atomic64_set(v, i)	((v)->counter = (i))

/* Byte-wise, so that nothing depends on sizeof(long), which is 4 on MinGW. */
#define DECLARE_BITMAP(name, bits) u64 name[((bits) + 63) / 64]
static inline bool test_bit(int n, const void *map)
{
	return ((const u8 *)map)[n / 8] >> (n % 8) & 1;
}
static inline void set_bit(int n, void *map)   { ((u8 *)map)[n / 8] |= 1u << (n % 8); }
static inline void clear_bit(int n, void *map) { ((u8 *)map)[n / 8] &= ~(1u << (n % 8)); }
static inline bool test_and_set_bit(int n, void *map)
{
	bool old = test_bit(n, map);

	set_bit(n, map);
	return old;
}
#define __set_bit		set_bit
#define __clear_bit		clear_bit
#define __test_and_set_bit	test_and_set_bit
#define for_each_set_bit(bit, map, n) \
	for ((bit) = 0; (bit) < (n); (bit)++) if (test_bit(bit, map))
#define bitmap_zero(map, n)	memset(map, 0, (n) / 8)
static inline void bitmap_set(void *map, int start, int n)
{
	while (n-- > 0)
		set_bit(start + n, map);
}
static inline void bitmap_andnot(u64 *dst, const u64 *a, const u64 *b, int n)
{
	for (n = (n + 63) / 64; n--; )
		dst[n] = a[n] & ~b[n];
}

#define ERR_PTR(err)		((void *)(intptr_t)(err))
#define PTR_ERR(p)		((long)(intptr_t)(p))
#define IS_ERR(p)		((uintptr_t)(p) >= (uintptr_t)-4095)

/* asm/perf_event.h needs these to compile. */
#define CONFIG_PERF_EVENTS	1
#define CONFIG_CPU_SUP_INTEL	1
struct pt_regs { int unused; };
struct perf_event;
struct perf_sample_data;

/* struct kvm_pmc and struct kvm_pmu, msr-index.h and asm/perf_event.h */
#include "kernel_types.h"

#ifdef LAYOUT	/* where code that was built with other headers looks for things */
int main(void)
{
#define P(member) printf(#member "=%zu ", offsetof(struct kvm_pmu, member))
	P(fixed_ctr_ctrl); P(global_ctrl); P(gp_counters); P(reprogram_pmi);
	P(all_valid_pmc_idx); P(pmc_in_use); P(ds_area); P(pebs_enable);
	P(pebs_data_cfg); P(host_cross_mapped_mask); P(need_cleanup); P(event_count);
	printf("sizeof=%zu\n", sizeof(struct kvm_pmu));
	return 0;
}
#else

static int warned;
#define pr_warn_once(...) do { if (!warned) fprintf(stderr, __VA_ARGS__); warned = 1; } while (0)
#define printk_once(...)		do { } while (0)
#define pr_debug_ratelimited(...)	do { } while (0)
#define pr_warn_ratelimited(...)	do { } while (0)
#define lockdep_assert_irqs_enabled()	do { } while (0)

/* ---- host, from the command line ---- */
static struct {
	int version, fixed;	/* CPUID.0xA EAX[7:0], EDX[4:0] */
	u32 ecx;		/* CPUID.0xA:ECX, the counter bitmap of PMU v5+ */
	bool hybrid, amd, zhaoxin;	/* Zhaoxin CPUs have VMX and leaf 0xA as well */
	bool slots_busy;	/* a host event of higher priority has fixed counter 3 */
} host = { .version = 5, .fixed = 4 };

static struct { int x86_vendor; } boot_cpu_data;
#define X86_VENDOR_INTEL	0
#define X86_VENDOR_AMD		2
#define X86_VENDOR_ZHAOXIN	10
enum {
	X86_FEATURE_HYBRID_CPU, X86_FEATURE_ARCH_PERFMON, X86_FEATURE_PDCM, X86_FEATURE_DS,
	X86_FEATURE_PERFCTR_CORE, X86_FEATURE_PERFMON_V2, X86_FEATURE_HLE, X86_FEATURE_RTM,
	X86_FEATURE_RDTSCP, X86_FEATURE_RDPID, X86_FEATURE_WAITPKG, X86_FEATURE_INTEL_PT,
	X86_FEATURE_XFD,
};
#define cpu_feature_enabled(f)	((f) == X86_FEATURE_HYBRID_CPU && host.hybrid)
#define static_cpu_has(f)	((f) == X86_FEATURE_ARCH_PERFMON && !host.amd)
#define boot_cpu_has(f)		false
static inline unsigned int cpuid_ecx(unsigned int leaf) { return leaf == 0xa ? host.ecx : 0; }

/* x86_pmu.num_counters_fixed as v6.6 intel_pmu_init() sets it on bare metal. */
static int perf_num_counters_fixed(void)
{
	int n = 0;

	if (host.amd || host.version < 2)
		return 0;
	if (host.version < 5)
		return host.fixed > 3 ? host.fixed : 3;
	while (n < 32 && host.ecx >> n)
		n++;
	return n;
}

void perf_get_x86_pmu_capability(struct x86_pmu_capability *cap)
{
	if (host.hybrid) {
		memset(cap, 0, sizeof(*cap));
		return;
	}
	*cap = (struct x86_pmu_capability) {
		.version = host.version, .num_counters_gp = host.amd ? 6 : 8,
		.num_counters_fixed = perf_num_counters_fixed(),
		.bit_width_gp = 48, .bit_width_fixed = 48,
		.events_mask_len = host.amd ? 0 : 7, .pebs_ept = !host.amd,
	};
}

/* ---- perf events: enough to count, overflow and run out of counters ---- */
enum { PERF_TYPE_RAW = 4, PERF_EVENT_STATE_ACTIVE = 1 };
enum { PERF_COUNT_HW_CPU_CYCLES, PERF_COUNT_HW_INSTRUCTIONS };
#define PERF_SAMPLE_BRANCH_STACK	0
#define PERF_SAMPLE_BRANCH_CALL_STACK	0
#define PERF_SAMPLE_BRANCH_USER		0
#define current				NULL
struct perf_event_attr {
	u32 type, size;
	u64 config, sample_period, sample_type, branch_sample_type;
	u32 precise_ip;
	bool pinned, exclude_idle, exclude_host, exclude_user, exclude_kernel;
};
typedef void (*perf_overflow_t)(struct perf_event *, struct perf_sample_data *, struct pt_regs *);
struct perf_event {
	struct perf_event_attr attr;
	struct { int idx; } hw;
	int state;
	perf_overflow_t handler;
	void *overflow_handler_context;
	bool enabled;
	u64 count;
	s64 left;		/* until the next overflow */
	struct perf_event *next;
};
static struct perf_event *events;

#define is_sampling_event(event)	((event)->attr.sample_period != 0)

/* The architectural and fixed-counter events a guest can count, per time slice. */
#define SLICE_INSTRUCTIONS	1000
#define SLICE_CYCLES		2000
#define SLICE_REF_CYCLES	3000
#define SLICE_SLOTS		4000

static struct perf_event *
perf_event_create_kernel_counter(struct perf_event_attr *attr, int cpu, void *task,
				 perf_overflow_t handler, void *context)
{
	struct perf_event *event;
	int idx = 0;

	if (attr->type != PERF_TYPE_RAW || !attr->exclude_host || !attr->pinned)
		abort();
	switch (attr->config & INTEL_ARCH_EVENT_MASK) {
	case 0x00c0: idx = INTEL_PMC_IDX_FIXED_INSTRUCTIONS; break;
	case 0x003c: idx = INTEL_PMC_IDX_FIXED_CPU_CYCLES; break;
	case 0x0300: idx = INTEL_PMC_IDX_FIXED_REF_CYCLES; break;
	case INTEL_TD_SLOTS:
		/* FIXED_EVENT_CONSTRAINT(0x0400, 3): no other counter will do. */
		if (!(host.ecx & BIT(3)))
			return ERR_PTR(-EINVAL);
		idx = host.slots_busy ? -1 : INTEL_PMC_IDX_FIXED_SLOTS;
		break;
	}
	event = calloc(1, sizeof(*event));
	if (!event)
		exit(2);
	event->attr = *attr;
	event->hw.idx = idx;
	event->handler = handler;
	event->overflow_handler_context = context;
	event->enabled = true;
	event->left = attr->sample_period;
	event->next = events;
	events = event;
	return event;
}

static void perf_event_release_kernel(struct perf_event *event)
{
	struct perf_event **p = &events;

	while (*p != event)
		p = &(*p)->next;
	*p = event->next;
	free(event);
}

static u64 perf_event_read_value(struct perf_event *event, u64 *enabled, u64 *running)
{
	return event->count;
}

static u64 perf_event_pause(struct perf_event *event, bool reset)
{
	u64 count = event->count;

	event->enabled = false;
	if (reset)
		event->count = 0;
	return count;
}

static void perf_event_enable(struct perf_event *event) { event->enabled = true; }

static int perf_event_period(struct perf_event *event, u64 period)
{
	event->attr.sample_period = event->left = period;
	return 0;
}

u64 perf_get_hw_event_config(int hw_event)
{
	return hw_event == PERF_COUNT_HW_INSTRUCTIONS ? 0xc0 : 0x3c;
}

/* The guest runs for a time slice at @cpl. */
static void perf_run(int cpl)
{
	struct perf_event *event;

	for (event = events; event; event = event->next) {
		u64 n = 0;

		if (!event->enabled || event->hw.idx < 0 ||
		    (cpl ? event->attr.exclude_user : event->attr.exclude_kernel))
			continue;
		switch (event->attr.config & INTEL_ARCH_EVENT_MASK) {
		case 0x00c0: n = SLICE_INSTRUCTIONS; break;
		case 0x003c: n = SLICE_CYCLES; break;
		case 0x0300: n = SLICE_REF_CYCLES; break;
		case INTEL_TD_SLOTS: n = SLICE_SLOTS; break;
		}
		event->count += n;
		event->left -= n;
		if (is_sampling_event(event) && event->left <= 0) {
			event->left += event->attr.sample_period;
			event->handler(event, NULL, NULL);
		}
	}
}

/* ---- KVM ---- */
struct kvm_vcpu;
struct mutex { int unused; };
struct srcu_struct { int unused; };
struct kvm_lapic { int pmis; };
struct kvm {
	struct mutex lock;
	struct srcu_struct srcu;
	struct kvm_vcpu *vcpu;
	struct {
		bool enable_pmu;
		s64 kvmclock_offset;
		struct kvm_x86_pmu_event_filter *pmu_event_filter;
	} arch;
};
struct kvm_vcpu {
	struct kvm *kvm;
	u32 requests;
	bool has_run;
	int cpl;
	struct {
		struct kvm_cpuid_entry2 *cpuid_entries;
		int cpuid_nent, kvm_cpuid;
		struct { int cpuid; } xen;
		u64 cr0, cr4, xcr0, apic_base, ia32_misc_enable_msr, perf_capabilities;
		struct kvm_lapic *apic;
		struct kvm_pmu pmu;
	} arch;
};
struct lbr_desc {
	struct x86_pmu_lbr records;
	struct perf_event *event;
	bool msr_passthrough;
};
struct vcpu_vmx {
	struct kvm_vcpu vcpu;
	struct lbr_desc lbr_desc;
#include "vmx_fields.h"		/* what the patch adds to struct vcpu_vmx */
};
#define to_vmx(v)			container_of(v, struct vcpu_vmx, vcpu)
#define vcpu_to_lbr_desc(vcpu)		(&to_vmx(vcpu)->lbr_desc)
#define vcpu_to_lbr_records(vcpu)	(&vcpu_to_lbr_desc(vcpu)->records)
#define intel_pmu_lbr_is_enabled(vcpu)	(vcpu_to_lbr_records(vcpu)->nr != 0)
void x86_perf_get_lbr(struct x86_pmu_lbr *lbr) { memset(lbr, 0, sizeof(*lbr)); }

enum { KVM_REQ_PMU, KVM_REQ_PMI };
#define kvm_make_request(req, vcpu)		((vcpu)->requests |= BIT(req))
#define kvm_make_all_cpus_request(kvm, req)	kvm_make_request(req, (kvm)->vcpu)
#define kvm_for_each_vcpu(i, v, kvm)	for ((i) = 0, (v) = (kvm)->vcpu; (i) < 1; (i)++)
#define mutex_lock(m)			((void)(m))
#define mutex_unlock(m)			((void)(m))
#define mutex_is_locked(m)		true
#define synchronize_srcu_expedited(s)	((void)(s))
#define srcu_dereference(p, s)		(p)
#define rcu_replace_pointer(p, new, c)	({ typeof(p) old_ = (p); (p) = (new); old_; })
#define GFP_KERNEL_ACCOUNT		0
#define kzalloc(size, gfp)		calloc(1, size)
#define kfree(p)			free(p)
#define kvfree(p)			free(p)
#define struct_size(p, member, n)	(sizeof(*(p)) + (n) * sizeof((p)->member[0]))
#define copy_from_user(to, from, n)	(memcpy(to, from, n), 0)

/* CPUID.  Unrelated leaves are not modelled. */
struct kvm_cpuid_entry2 { u32 function, index, flags, eax, ebx, ecx, edx, padding[3]; };
#define KVM_CPUID_INDEX_NOT_SIGNIFICANT	-1ull
#define KVM_CPUID_FLAG_SIGNIFCANT_INDEX	1
#define KVM_FEATURE_PV_UNHALT		7
#define cpuid_function_is_indexed(f)	false
#define cpuid_entry_has(e, f)		false
#define cpuid_entry_change(e, f, v)	((void)(e))
#define xstate_required_size(bv, c)	0
#define kvm_hlt_in_guest(kvm)		false
#define kvm_check_has_quirk(kvm, q)	true
#define kvm_cpuid_has_hyperv(e, n)	false
#define kvm_hv_vcpu_init(vcpu)		0
#define kvm_check_cpuid(vcpu, e, n)	0
#define kvm_get_hypervisor_cpuid(vcpu, sig) 0
#define kvm_vcpu_has_run(vcpu)		((vcpu)->has_run)
#define __kvm_find_kvm_cpuid_features(vcpu, e, n) ((struct kvm_cpuid_entry2 *)NULL)
#define cpuid_model_is_consistent(vcpu)	true
struct cpuid_reg { u32 function, index; };
#define x86_feature_cpuid(f)		((struct cpuid_reg) { .function = 0x80000022 })
struct kvm_cpuid_entry2 *kvm_find_cpuid_entry(struct kvm_vcpu *vcpu, u32 function);
static bool is_guest_vendor_intel(u32 ebx, u32 ecx, u32 edx)
{
	return ebx == 0x756e6547 && ecx == 0x6c65746e && edx == 0x49656e69;
}
static bool guest_cpuid_is_intel(struct kvm_vcpu *vcpu)
{
	struct kvm_cpuid_entry2 *best = kvm_find_cpuid_entry(vcpu, 0);

	return best && is_guest_vendor_intel(best->ebx, best->ecx, best->edx);
}
static bool guest_pebs;
static bool guest_cpuid_has(struct kvm_vcpu *vcpu, int feature)
{
	switch (feature) {
	case X86_FEATURE_PDCM:
	case X86_FEATURE_DS:		return guest_pebs;
	case X86_FEATURE_PERFCTR_CORE:	return !guest_cpuid_is_intel(vcpu);
	default:			return false;
	}
}

/* Registers, LAPIC, VMCS and the event filter ABI (uapi/asm/kvm.h). */
#define X86_CR4_PCE			BIT(8)
#define X86_CR0_PE			BIT(0)
#define kvm_is_cr4_bit_set(vcpu, bit)	(((vcpu)->arch.cr4 & (bit)) != 0)
#define kvm_is_cr0_bit_set(vcpu, bit)	(((vcpu)->arch.cr0 & (bit)) != 0)
#define is_noncanonical_address(la, v)	false
#define APIC_LVTPC			0x340
#define lapic_in_kernel(vcpu)		((vcpu)->arch.apic != NULL)
#define kvm_apic_local_deliver(apic, lvt) ((apic)->pmis++)
#define GUEST_IA32_DEBUGCTL		0
#define MSR_TYPE_RW			3
#define vmcs_read64(field)		0ull
#define vmcs_write64(field, value)	((void)(value))
#define vmx_set_intercept_for_msr(v, msr, type, set) ((void)(set))
#define vmx_pt_mode_is_host_guest()	false
#define local_irq_disable()		do { } while (0)
#define local_irq_enable()		do { } while (0)
#define rdmsrl(msr, val)		((val) = 0)
#define wrmsrl(msr, val)		((void)(val))
#define rdtsc()				0ull
#define ktime_get_boottime_ns()		0ull
#define PMU_CAP_FW_WRITES		(1ULL << 13)
#define PMU_CAP_LBR_FMT			0x3f
struct x86_cpu_id { int unused; };
#define X86_MATCH_INTEL_FAM6_MODEL(model, data) { 0 }
#define x86_match_cpu(table)		((void)(table), false)

struct kvm_pmu_event_filter {
	__u32 action, nevents, fixed_counter_bitmap, flags, pad[4];
	__u64 events[];
};
#define KVM_PMU_EVENT_ALLOW		0
#define KVM_PMU_EVENT_DENY		1
#define KVM_PMU_EVENT_FLAG_MASKED_EVENTS BIT(0)
#define KVM_PMU_EVENT_FLAGS_VALID_MASK	(KVM_PMU_EVENT_FLAG_MASKED_EVENTS)
#define KVM_PMU_ENCODE_MASKED_ENTRY(event_select, mask, match, exclude) \
	(((event_select) & 0xFFULL) | (((event_select) & 0XF00ULL) << 24) | \
	(((mask) & 0xFFULL) << 56) | (((match) & 0xFFULL) << 8) | \
	((__u64)(!!(exclude)) << 55))
#define KVM_PMU_MASKED_ENTRY_EVENT_SELECT (GENMASK_ULL(7, 0) | GENMASK_ULL(35, 32))
#define KVM_PMU_MASKED_ENTRY_UMASK_MASK	(GENMASK_ULL(63, 56))
#define KVM_PMU_MASKED_ENTRY_UMASK_MATCH (GENMASK_ULL(15, 8))
#define KVM_PMU_MASKED_ENTRY_EXCLUDE	(BIT_ULL(55))
#define KVM_PMU_MASKED_ENTRY_UMASK_MASK_SHIFT (56)

/* The vendor callbacks pmu.c reaches through static_call(). */
static int kvm_x86_get_cpl(struct kvm_vcpu *vcpu) { return vcpu->cpl; }
static bool kvm_x86_has_emulated_msr(struct kvm *kvm, u32 msr) { return false; }
#define static_call(name)		CALL_##name
#define static_call_cond(name)		if (CALL_##name) CALL_##name
#define CALL_kvm_x86_get_cpl		kvm_x86_get_cpl
#define CALL_kvm_x86_has_emulated_msr	kvm_x86_has_emulated_msr
#define CALL_kvm_x86_pmu_hw_event_available kvm_pmu_ops.hw_event_available
#define CALL_kvm_x86_pmu_pmc_idx_to_pmc	kvm_pmu_ops.pmc_idx_to_pmc
#define CALL_kvm_x86_pmu_rdpmc_ecx_to_pmc kvm_pmu_ops.rdpmc_ecx_to_pmc
#define CALL_kvm_x86_pmu_msr_idx_to_pmc	kvm_pmu_ops.msr_idx_to_pmc
#define CALL_kvm_x86_pmu_is_valid_rdpmc_ecx kvm_pmu_ops.is_valid_rdpmc_ecx
#define CALL_kvm_x86_pmu_is_valid_msr	kvm_pmu_ops.is_valid_msr
#define CALL_kvm_x86_pmu_get_msr	kvm_pmu_ops.get_msr
#define CALL_kvm_x86_pmu_set_msr	kvm_pmu_ops.set_msr
#define CALL_kvm_x86_pmu_refresh	kvm_pmu_ops.refresh
#define CALL_kvm_x86_pmu_init		kvm_pmu_ops.init
#define CALL_kvm_x86_pmu_reset		kvm_pmu_ops.reset
#define CALL_kvm_x86_pmu_deliver_pmi	kvm_pmu_ops.deliver_pmi
#define CALL_kvm_x86_pmu_cleanup	kvm_pmu_ops.cleanup

/* The MSR save list, x86.c.  Only its PMU part is modelled. */
#define KVM_MSR_RET_INVALID		2
#define KVM_FIRST_EMULATED_VMX_MSR	1
#define KVM_LAST_EMULATED_VMX_MSR	0
static const u32 msrs_to_save_base[] = { MSR_IA32_TSC };
static const u32 emulated_msrs_all[] = { 0 };
static const u32 msr_based_features_all_except_vmx[] = { 0 };
static u32 emulated_msrs[1];
static unsigned int num_emulated_msrs, num_msr_based_features;
#define kvm_probe_feature_msr(msr)	((void)(msr))
#define kvm_mpx_supported()		false
#define kvm_cpu_cap_has(f)		false
#define kvm_get_arch_capabilities()	0ull
#define intel_pt_validate_hw_cap(cap)	0
static int rdmsr_safe(u32 msr, u32 *lo, u32 *hi)
{
	*lo = *hi = 0;
	if (msr >= 0xc0000000)
		return host.amd ? 0 : -EIO;
	if (msr >= MSR_CORE_PERF_FIXED_CTR0 && msr < MSR_CORE_PERF_FIXED_CTR0 + 16)
		return msr - MSR_CORE_PERF_FIXED_CTR0 < perf_num_counters_fixed() ? 0 : -EIO;
	return host.amd ? -EIO : 0;
}

static bool enable_pmu = true;
struct msr_data { bool host_initiated; u32 index; u64 data; };
struct kernel_param { void *arg; };

/* kernel/params.c semantics: kstrtouint(val, 0, ...) plus the range check. */
static inline int param_set_uint_minmax(const char *val, const struct kernel_param *kp,
					unsigned int lo, unsigned int hi)
{
	const char *digits = *val == '+' ? val + 1 : val;
	unsigned long long n;
	char *end;

	if (*digits < '0' || *digits > '9')
		return -EINVAL;
	errno = 0;
	n = strtoull(digits, &end, 0);
	if (errno || (*end && strcmp(end, "\n")) || n < lo || n > hi)
		return -EINVAL;
	*(unsigned int *)kp->arg = n;
	return 0;
}

/* Module parameters, owned by x86.c in the patch. */
unsigned int stealthvm_pmu_version;
unsigned int stealthvm_pmu_fixed_counters;
bool stealthvm_hide_ds_without_lbr;

/* Stock kvm_vcpu_after_set_cpuid() reduced to the call that matters here. */
void kvm_pmu_refresh(struct kvm_vcpu *vcpu);
static void kvm_vcpu_after_set_cpuid(struct kvm_vcpu *vcpu) { kvm_pmu_refresh(vcpu); }

#include "kernel_code.h"

/* ---- the guest ---- */
static struct kvm vm = { .arch.enable_pmu = true };
static struct kvm_cpuid_entry2 leaves[] = {
	{ .function = 0, .eax = 0x1f, .ebx = 0x756e6547, .ecx = 0x6c65746e, .edx = 0x49656e69 },
	{ .function = 1 },
	{ .function = 7, .flags = KVM_CPUID_FLAG_SIGNIFCANT_INDEX },
	{ .function = 0xa },
};
static int guest_cpl;
static u64 guest_cr4;

static int set_cpuid(struct kvm_vcpu *vcpu)	/* KVM_SET_CPUID2 */
{
	struct kvm_cpuid_entry2 *e = malloc(sizeof(leaves));

	if (!e)
		exit(2);
	return kvm_set_cpuid(vcpu, memcpy(e, leaves, sizeof(leaves)), ARRAY_SIZE(leaves));
}

static struct kvm_vcpu *create_vcpu(void)
{
	struct vcpu_vmx *vmx = calloc(1, sizeof(*vmx));	/* kvm_vcpu_cache is zeroed too */
	struct kvm_vcpu *vcpu = &vmx->vcpu;

	if (!vmx || !(vcpu->arch.apic = calloc(1, sizeof(*vcpu->arch.apic))))
		exit(2);
	vm.vcpu = vcpu;
	vcpu->kvm = &vm;
	vcpu->cpl = guest_cpl;
	vcpu->arch.cr0 = X86_CR0_PE;
	vcpu->arch.cr4 = guest_cr4;
	if (guest_pebs)
		vcpu->arch.perf_capabilities = PERF_CAP_PEBS_BASELINE | 0x400;
	kvm_pmu_init(vcpu);
	if (set_cpuid(vcpu))
		exit(2);
	return vcpu;
}

static void destroy_vcpu(struct kvm_vcpu *vcpu)
{
	kvm_pmu_destroy(vcpu);
	if (events || vcpu->arch.pmu.event_count) {
		fprintf(stderr, "leaked a perf event\n");
		exit(2);
	}
	free(vcpu->arch.cpuid_entries);
	free(vcpu->arch.apic);
	free(to_vmx(vcpu));
}

/* The PMU part of vcpu_enter_guest(), then a time slice of guest code. */
static void enter(struct kvm_vcpu *vcpu)
{
	if (vcpu->requests & BIT(KVM_REQ_PMU)) {
		vcpu->requests &= ~BIT(KVM_REQ_PMU);
		kvm_pmu_handle_event(vcpu);
	}
	if (vcpu->requests & BIT(KVM_REQ_PMI)) {
		vcpu->requests &= ~BIT(KVM_REQ_PMI);
		kvm_pmu_deliver_pmi(vcpu);
	}
}

static void run(struct kvm_vcpu *vcpu)
{
	enter(vcpu);
	perf_run(vcpu->cpl);
	enter(vcpu);
}

static bool wrmsr(struct kvm_vcpu *vcpu, u32 msr, u64 data, bool from_host)
{
	struct msr_data m = { .host_initiated = from_host, .index = msr, .data = data };

	return !kvm_set_msr_common_default(vcpu, &m);
}

static bool rdmsr(struct kvm_vcpu *vcpu, u32 msr, u64 *data, bool from_host)
{
	struct msr_data m = { .host_initiated = from_host, .index = msr };

	if (kvm_get_msr_common_default(vcpu, &m))
		return false;
	*data = m.data;
	return true;
}

/* ---- probes: what works for the fixed counter with index @i ---- */
#define FIXED_CTR(i)	(MSR_CORE_PERF_FIXED_CTR0 + (i))
#define RDPMC_FIXED(i)	(1u << 30 | (i))
#define CTRL(i, bits)	((u64)(bits) << (4 * ((i) & 15)))
#define EN(i)		CTRL(i, 3)	/* OS + USR */
#define EN_PMI(i)	CTRL(i, 0xb)
#define GLOBAL(i)	(1ull << (32 + (i)))
#define COUNTER_MASK	((1ull << 48) - 1)

static u64 slice(int i)
{
	static const int n[] = { SLICE_INSTRUCTIONS, SLICE_CYCLES, SLICE_REF_CYCLES, SLICE_SLOTS };

	return i < 4 ? n[i] : 0;
}

static bool start(struct kvm_vcpu *vcpu, int i, u64 ctrl)
{
	return i < 16 && wrmsr(vcpu, MSR_CORE_PERF_FIXED_CTR_CTRL, ctrl, false) &&
	       wrmsr(vcpu, MSR_CORE_PERF_GLOBAL_CTRL, GLOBAL(i), false);
}

static bool rdpmc_is(struct kvm_vcpu *vcpu, int i, u64 want)
{
	u64 val, fast, msr;

	/* ECX[31] asks for the low half only. */
	return !kvm_pmu_rdpmc(vcpu, RDPMC_FIXED(i), &val) && val == want &&
	       !kvm_pmu_rdpmc(vcpu, 1u << 31 | RDPMC_FIXED(i), &fast) && fast == (u32)want &&
	       rdmsr(vcpu, FIXED_CTR(i), &msr, false) && msr == want;
}

static bool can_rdpmc(struct kvm_vcpu *vcpu, int i)
{
	u64 val;

	return !kvm_pmu_rdpmc(vcpu, RDPMC_FIXED(i), &val);
}

static bool has_msr(struct kvm_vcpu *vcpu, int i)	/* the counter is 48 bits wide */
{
	u64 val;

	return wrmsr(vcpu, FIXED_CTR(i), ~0ull << 12 | i, false) &&
	       rdmsr(vcpu, FIXED_CTR(i), &val, false) &&
	       val == ((~0ull << 12 | i) & COUNTER_MASK);
}

static bool is_saved(struct kvm_vcpu *vcpu, int i) { return kvm_is_msr_to_save(FIXED_CTR(i)); }

static bool counts(struct kvm_vcpu *vcpu, int i)
{
	if (!start(vcpu, i, EN(i)))
		return false;
	run(vcpu);
	return slice(i) && rdpmc_is(vcpu, i, slice(i));
}

static bool user_only(struct kvm_vcpu *vcpu, int i)	/* EN = 2 counts CPL3 only */
{
	if (!start(vcpu, i, CTRL(i, 2)))
		return false;
	vcpu->arch.cr4 |= X86_CR4_PCE;
	vcpu->cpl = 0;
	run(vcpu);
	if (!rdpmc_is(vcpu, i, 0))
		return false;
	vcpu->cpl = 3;
	run(vcpu);
	return rdpmc_is(vcpu, i, slice(i));
}

static bool stops(struct kvm_vcpu *vcpu, int i)		/* GLOBAL_CTRL stays as it is */
{
	if (!counts(vcpu, i) || !wrmsr(vcpu, MSR_CORE_PERF_FIXED_CTR_CTRL, 0, false))
		return false;
	run(vcpu);
	return rdpmc_is(vcpu, i, slice(i));
}

static bool raises_pmi(struct kvm_vcpu *vcpu, int i)
{
	u64 status;

	if (i >= 16 || !wrmsr(vcpu, FIXED_CTR(i), -10ull & COUNTER_MASK, false) ||
	    !start(vcpu, i, EN_PMI(i)))
		return false;
	run(vcpu);
	return vcpu->arch.apic->pmis == 1 && rdpmc_is(vcpu, i, slice(i) - 10) &&
	       rdmsr(vcpu, MSR_CORE_PERF_GLOBAL_STATUS, &status, false) && status == GLOBAL(i) &&
	       wrmsr(vcpu, MSR_CORE_PERF_GLOBAL_OVF_CTRL, GLOBAL(i), false) &&
	       rdmsr(vcpu, MSR_CORE_PERF_GLOBAL_STATUS, &status, false) && status == 0;
}

static bool resets(struct kvm_vcpu *vcpu, int i)
{
	u64 ctrl, global;

	if (!counts(vcpu, i) || !events)
		return false;
	kvm_pmu_reset(vcpu);
	return !events && rdpmc_is(vcpu, i, 0) &&
	       rdmsr(vcpu, MSR_CORE_PERF_FIXED_CTR_CTRL, &ctrl, false) && !ctrl &&
	       rdmsr(vcpu, MSR_CORE_PERF_GLOBAL_CTRL, &global, false) && !global;
}

/* An event nobody uses for a time slice is released, but the count stays. */
static bool is_cleaned_up(struct kvm_vcpu *vcpu, int i)
{
	if (!counts(vcpu, i) || !wrmsr(vcpu, MSR_CORE_PERF_FIXED_CTR_CTRL, 0, false))
		return false;
	enter(vcpu);
	kvm_pmu_cleanup(vcpu);	/* clears pmc_in_use */
	kvm_pmu_cleanup(vcpu);
	return !events && rdpmc_is(vcpu, i, slice(i));
}

/* Copy the MSRs KVM_GET_MSR_INDEX_LIST names to a vCPU that then runs on. */
static unsigned int dst_param = -1u;
static const struct kvm_pmu_ops *vendor_ops;
static void load_kvm(unsigned int fixed_counters)
{
	stealthvm_pmu_fixed_counters = fixed_counters;
	kvm_init_pmu_capability(vendor_ops);
	kvm_init_msr_lists();
}

static bool migrates(struct kvm_vcpu *src, int i)
{
	unsigned int src_param = stealthvm_pmu_fixed_counters, n, count = num_msrs_to_save;
	struct { u32 msr; u64 data; } saved[ARRAY_SIZE(msrs_to_save)];
	struct kvm_vcpu *dst;
	bool ok = counts(src, i);

	for (n = 0; n < count; n++) {
		saved[n].msr = msrs_to_save[n];
		if (saved[n].msr != MSR_IA32_TSC)
			ok &= rdmsr(src, saved[n].msr, &saved[n].data, true);
	}
	destroy_vcpu(src);
	if (dst_param != -1u)
		load_kvm(dst_param);
	dst = create_vcpu();
	for (n = 0; n < count; n++)
		if (saved[n].msr != MSR_IA32_TSC)
			ok &= wrmsr(dst, saved[n].msr, saved[n].data, true);
	run(dst);
	ok &= rdpmc_is(dst, i, 2 * slice(i));
	destroy_vcpu(dst);
	load_kvm(src_param);
	return ok;
}

/* An instruction that KVM emulates counts as retired, not as slots. */
static bool counts_emulated(struct kvm_vcpu *vcpu, int i)
{
	if (!start(vcpu, i, EN(i)))
		return false;
	enter(vcpu);
	kvm_pmu_trigger_event(vcpu, PERF_COUNT_HW_INSTRUCTIONS);
	enter(vcpu);
	return rdpmc_is(vcpu, i, 1);
}

static u32 probe(bool (*works)(struct kvm_vcpu *, int))
{
	u32 mask = 0;
	int i;

	for (i = 0; i < 32; i++) {
		struct kvm_vcpu *vcpu = create_vcpu();

		if (works(vcpu, i))
			mask |= 1u << i;
		if (works != migrates)
			destroy_vcpu(vcpu);
	}
	return mask;
}

static u64 writable(u32 msr)	/* the bits the guest can set, tried one at a time */
{
	u64 mask = 0;
	int bit;

	for (bit = 0; bit < 64; bit++) {
		struct kvm_vcpu *vcpu = create_vcpu();

		if (wrmsr(vcpu, msr, 1ull << bit, false))
			mask |= 1ull << bit;
		destroy_vcpu(vcpu);
	}
	return mask;
}

/* PERF_METRICS shares fixed counter 3 but is not emulated: none of this may work. */
static int perf_metrics(void)
{
	struct kvm_vcpu *vcpu = create_vcpu();
	u64 val;
	int n = !kvm_pmu_rdpmc(vcpu, 1u << 29, &val) + rdmsr(vcpu, MSR_PERF_METRICS, &val, false) +
		wrmsr(vcpu, MSR_CORE_PERF_GLOBAL_CTRL, 1ull << GLOBAL_CTRL_EN_PERF_METRICS, false);

	destroy_vcpu(vcpu);
	return n;
}

/* What a Linux guest derives: perf intel_pmu_init(), v6.6 core.c:5976-5984. */
static int linux_guest_count(const struct kvm_cpuid_entry2 *e)
{
	int n = 0;

	if ((e->eax & 0xff) < 5)
		return (e->eax & 0xff) > 1 ? e->edx & 0x1f : 0;
	while (n < 32 && e->ecx >> n)
		n++;
	return n;
}

int main(int argc, char **argv)
{
	int i, sup, set, param = 0, user = -1, user_version = -1, again;
	struct kernel_param kp = { .arg = &stealthvm_pmu_fixed_counters };
	struct kvm_pmu_event_filter filter = { .action = KVM_PMU_EVENT_DENY };
	struct kvm_cpuid_entry2 *leaf;
	struct kvm_vcpu *vcpu;

	for (i = 1; i < argc; i++) {
		char *v = strchr(argv[i], '=');

		if (!v)
			return 2;
		*v++ = '\0';
#define ARG(name) (!strcmp(argv[i], name))
		/* the host */
		if (ARG("hwver"))		host.version = atoi(v);
		else if (ARG("hwfix"))		host.fixed = atoi(v);
		else if (ARG("hwecx"))		host.ecx = strtoul(v, NULL, 0);
		else if (ARG("hybrid"))		host.hybrid = atoi(v);
		else if (ARG("amdhost"))	host.amd = atoi(v);
		else if (ARG("zhaoxin"))	host.zhaoxin = atoi(v);
		else if (ARG("busy"))		host.slots_busy = atoi(v);
		/* module parameters */
		else if (ARG("enable_pmu"))	enable_pmu = atoi(v);
#ifdef PATCHED
		else if (ARG("pin"))		stealthvm_pmu_version = atoi(v);
		else if (ARG("fixed"))		param = stealthvm_set_pmu_fixed_counters(v, &kp);
		else if (ARG("dst"))		dst_param = atoi(v);
#endif
		/* the VM: KVM_CAP_PMU_CAPABILITY, KVM_SET_PMU_EVENT_FILTER, KVM_SET_CPUID2 */
		else if (ARG("vmpmu"))		vm.arch.enable_pmu = atoi(v);
		else if (ARG("deny"))		filter.fixed_counter_bitmap = strtoul(v, NULL, 0);
		else if (ARG("user"))		user = atoi(v);
		else if (ARG("userver"))	user_version = atoi(v);
		else if (ARG("pebs"))		guest_pebs = atoi(v);
		else if (ARG("amd")) {		/* "AuthenticAMD" */
			leaves[0].ebx = 0x68747541;
			leaves[0].ecx = 0x444d4163;
			leaves[0].edx = 0x69746e65;
		}
		/* the vCPU */
		else if (ARG("cpl"))		guest_cpl = atoi(v);
		else if (ARG("pce"))		guest_cr4 = atoi(v) ? X86_CR4_PCE : 0;
		else
			return 2;
	}
	if (param) {	/* modprobe fails: kvm.ko does not load */
		printf("param=%d\n", param);
		return 0;
	}
	(void)kp;
	if (!host.ecx)
		host.ecx = (1u << host.fixed) - 1;
	boot_cpu_data.x86_vendor = host.amd ? X86_VENDOR_AMD :
				   host.zhaoxin ? X86_VENDOR_ZHAOXIN : X86_VENDOR_INTEL;

	vendor_ops = host.amd ? &amd_pmu_ops : &intel_pmu_ops;
	load_kvm(stealthvm_pmu_fixed_counters);
	kvm_pmu_ops_update(vendor_ops);
	vm.arch.enable_pmu &= enable_pmu;

	kvm_supported_leaf_0xa(&leaves[3]);
	sup = leaves[3].edx & 0x1f;
	if (user >= 0)
		leaves[3].edx = (leaves[3].edx & ~0x1fu) | user;
	if (user_version >= 0)
		leaves[3].eax = (leaves[3].eax & ~0xffu) | user_version;

	vcpu = create_vcpu();
	if (filter.fixed_counter_bitmap && kvm_vm_ioctl_set_pmu_event_filter(&vm, &filter))
		return 2;
	leaf = kvm_find_cpuid_entry(vcpu, 0xa);
	set = leaf->edx & 0x1f;
	kvm_update_cpuid_runtime(vcpu);
	/* QEMU repeats KVM_SET_CPUID2 when it reuses a vCPU fd after KVM_RUN. */
	vcpu->has_run = true;
	again = set_cpuid(vcpu);

	printf("param=0 ver=%u sup=%d set=%d run=%u linux=%d nr=%u again=%d same=%d warn=%d ",
	       leaf->eax & 0xff, sup, set, leaf->edx & 0x1f, linux_guest_count(leaf),
	       vcpu->arch.pmu.nr_arch_fixed_counters, again,
	       !memcmp(leaf, &leaves[3], sizeof(*leaf)), warned);
	destroy_vcpu(vcpu);

	printf("rdpmc=%x msr=%x save=%x count=%x user=%x stop=%x pmi=%x reset=%x clean=%x "
	       "migrate=%x emul=%x ",
	       probe(can_rdpmc), probe(has_msr), probe(is_saved), probe(counts), probe(user_only),
	       probe(stops), probe(raises_pmi), probe(resets), probe(is_cleaned_up),
	       probe(migrates), probe(counts_emulated));
	printf("ctrl=%llx global=%llx ovf=%llx metrics=%d saved=%u\n",
	       writable(MSR_CORE_PERF_FIXED_CTR_CTRL), writable(MSR_CORE_PERF_GLOBAL_CTRL),
	       writable(MSR_CORE_PERF_GLOBAL_OVF_CTRL), perf_metrics(), num_msrs_to_save);
	kfree(vm.arch.pmu_event_filter);
	return 0;
}
#endif /* LAYOUT */
