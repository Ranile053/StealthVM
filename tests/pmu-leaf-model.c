/*
 * Executable model of KVM's CPUID 0xA path, built by test-pmu-fixed-counters.sh.
 *
 * kernel_extract.h holds functions copied verbatim from the patched cpuid.c and
 * from the stock pmu.h, pmu.c and pmu_intel.c.  Only their environment is
 * stubbed below, so the model cannot drift from the code it checks.
 *
 *   host PMU -> kvm_init_pmu_capability() -> supported leaf 0xA (QEMU pmu=on
 *   forwards it unchanged) -> kvm_set_cpuid() -> kvm_update_cpuid_runtime()
 *   -> kvm_pmu_rdpmc()
 *
 * usage: model [key=value ...]; prints one line of key=value results.
 */
#include <errno.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef uint8_t u8;
typedef uint32_t u32;
typedef uint64_t u64;

#define min(a, b)	((a) < (b) ? (a) : (b))
#define min_t(t, a, b)	((t)(a) < (t)(b) ? (t)(a) : (t)(b))
#define WARN_ON_ONCE(c)			(c)
#define KVM_BUG_ON(c, kvm)		(c)
#define array_index_nospec(i, n)	(i)
#define lockdep_assert_irqs_enabled()	do { } while (0)
#define kvfree(p)			free(p)
#define bitmap_zero(map, n)		do { } while (0)
#define bitmap_set(map, start, n)	do { } while (0)

static int warned;
#define pr_warn_once(...) do { if (!warned) fprintf(stderr, __VA_ARGS__); warned = 1; } while (0)

/* Layouts from arch/x86/include/asm/perf_event.h and uapi/asm/kvm.h. */
union cpuid10_eax {
	struct { u32 version_id:8, num_counters:8, bit_width:8, mask_length:8; } split;
	u32 full;
};
union cpuid10_edx {
	struct { u32 num_counters_fixed:5, bit_width_fixed:8, reserved1:2,
		     anythread_deprecated:1, reserved2:16; } split;
	u32 full;
};
struct x86_pmu_capability {
	int version, num_counters_gp, num_counters_fixed;
	int bit_width_gp, bit_width_fixed;
	unsigned int events_mask;
	int events_mask_len;
};
struct kvm_cpuid_entry2 { u32 function, index, flags, eax, ebx, ecx, edx, padding[3]; };

/* The subset of the KVM structures the extracted functions touch. */
enum pmc_type { KVM_PMC_GP, KVM_PMC_FIXED };
struct kvm_pmc { u64 counter; };
struct kvm_pmu {
	u8 version;
	unsigned int nr_arch_gp_counters, nr_arch_fixed_counters, available_event_types;
	u64 fixed_ctr_ctrl_mask, counter_bitmask[2], global_ctrl_mask, global_status_mask;
	u64 reserved_bits, raw_event_mask, pebs_enable_mask, pebs_data_cfg_mask;
	struct kvm_pmc gp_counters[32], fixed_counters[32];
};
struct lbr_desc { struct { int nr; } records; bool msr_passthrough; };
struct kvm { struct { bool enable_pmu; } arch; };
struct kvm_vcpu {
	struct kvm *kvm;
	bool has_run;
	int cpl;
	struct {
		struct kvm_cpuid_entry2 *cpuid_entries;
		int cpuid_nent, kvm_cpuid;
		struct { int cpuid; } xen;
		u64 cr0, cr4, xcr0, apic_base, ia32_misc_enable_msr;
		struct kvm_pmu pmu;
		struct lbr_desc lbr;
	} arch;
};
struct kvm_pmu_ops { int MAX_NR_GP_COUNTERS, MIN_NR_GP_COUNTERS; };
struct kernel_param { void *arg; };

/* Host description, set from the command line. */
static struct x86_pmu_capability host = {
	.version = 5, .num_counters_gp = 8, .num_counters_fixed = 4,
	.bit_width_gp = 48, .bit_width_fixed = 48, .events_mask_len = 7,
};
static bool host_hybrid;
static bool enable_pmu = true;
static struct x86_pmu_capability kvm_pmu_cap;
static struct { int x86_vendor; } boot_cpu_data;
#define X86_VENDOR_INTEL 0
#define cpu_feature_enabled(f)	host_hybrid	/* only X86_FEATURE_HYBRID_CPU is asked */
#define static_cpu_has(f)	true		/* only X86_FEATURE_ARCH_PERFMON is asked */
static void perf_get_x86_pmu_capability(struct x86_pmu_capability *cap) { *cap = host; }

/* CPUID environment.  Unrelated leaves are not modelled. */
#define KVM_CPUID_INDEX_NOT_SIGNIFICANT	-1ull
#define KVM_CPUID_FLAG_SIGNIFCANT_INDEX	1
#define KVM_FEATURE_PV_UNHALT		7
#define cpuid_function_is_indexed(f)	false
#define boot_cpu_has(f)			false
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
static bool is_guest_vendor_intel(u32 ebx, u32 ecx, u32 edx)
{
	return ebx == 0x756e6547 && ecx == 0x6c65746e && edx == 0x49656e69;
}

/* vPMU environment.  PEBS, LBR, PT and TSX do not affect the counter count. */
#define X86_CR4_PCE			(1u << 8)
#define X86_CR0_PE			1u
#define kvm_is_cr4_bit_set(vcpu, bit)	(!!((vcpu)->arch.cr4 & (bit)))
#define kvm_is_cr0_bit_set(vcpu, bit)	(!!((vcpu)->arch.cr0 & (bit)))
#define X86_RAW_EVENT_MASK		0
#define X86_FEATURE_HLE			0
#define X86_FEATURE_RTM			0
#define HSW_IN_TX			0
#define HSW_IN_TX_CHECKPOINTED		0
#define ICL_EVENTSEL_ADAPTIVE		0
#define PMU_CAP_LBR_FMT			0
#define PERF_CAP_PEBS_FORMAT		0
#define PERF_CAP_PEBS_BASELINE		0
#define INTEL_PMC_IDX_FIXED		32
#define INTEL_PMC_MAX_GENERIC		32
#define INTEL_PMC_IDX_FIXED_VLBR	58
#define MSR_CORE_PERF_GLOBAL_OVF_CTRL_OVF_BUF		0
#define MSR_CORE_PERF_GLOBAL_OVF_CTRL_COND_CHGD		0
#define MSR_CORE_PERF_GLOBAL_OVF_CTRL_TRACE_TOPA_PMI	0
#define vmx_pt_mode_is_host_guest()	false
#define cpuid_model_is_consistent(vcpu)	false
#define vcpu_get_perf_capabilities(vcpu) 0
#define x86_perf_get_lbr(records)	do { } while (0)
#define setup_fixed_pmc_eventsel(pmu)	do { } while (0)
#define vcpu_to_pmu(vcpu)		(&(vcpu)->arch.pmu)
#define vcpu_to_lbr_desc(vcpu)		(&(vcpu)->arch.lbr)
#define is_vmware_backdoor_pmc(idx)	false
#define kvm_pmu_rdpmc_vmware(vcpu, idx, data) 1
#define pmc_read_counter(pmc)		((pmc)->counter)

static void intel_pmu_refresh(struct kvm_vcpu *vcpu);
static struct kvm_pmc *intel_rdpmc_ecx_to_pmc(struct kvm_vcpu *vcpu, unsigned int idx, u64 *mask);
void kvm_pmu_refresh(struct kvm_vcpu *vcpu);
#define static_call(fn)			fn##_model
#define kvm_x86_pmu_refresh_model	intel_pmu_refresh
#define kvm_x86_pmu_rdpmc_ecx_to_pmc_model intel_rdpmc_ecx_to_pmc
#define kvm_x86_get_cpl_model(vcpu)	((vcpu)->cpl)

/* Stock kvm_vcpu_after_set_cpuid() reduced to the call that matters here. */
static void kvm_vcpu_after_set_cpuid(struct kvm_vcpu *vcpu) { kvm_pmu_refresh(vcpu); }

/* kernel/params.c semantics: kstrtouint(val, 0, ...) plus the range check. */
static int param_set_uint_minmax(const char *val, const struct kernel_param *kp,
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

#include "kernel_extract.h"

static struct kvm_cpuid_entry2 *new_cpuid(const struct kvm_cpuid_entry2 *leaves, int n)
{
	struct kvm_cpuid_entry2 *e = malloc(n * sizeof(*e));

	if (!e)
		exit(2);
	return memcpy(e, leaves, n * sizeof(*e));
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
	static const struct kvm_pmu_ops ops = {
		.MAX_NR_GP_COUNTERS = KVM_INTEL_PMC_MAX_GENERIC, .MIN_NR_GP_COUNTERS = 1,
	};
	struct kernel_param kp = { .arg = &stealthvm_pmu_fixed_counters };
	struct kvm kvm = { .arch.enable_pmu = true };
	struct kvm_vcpu vcpu = { .kvm = &kvm, .arch.cr0 = X86_CR0_PE };
	struct kvm_cpuid_entry2 leaves[] = {
		{ .function = 0, .eax = 0x1f, .ebx = 0x756e6547, .ecx = 0x6c65746e, .edx = 0x49656e69 },
		{ .function = 1 },
		{ .function = 7, .flags = KVM_CPUID_FLAG_SIGNIFCANT_INDEX },
		{ .function = 0xa },
	};
	const int n = sizeof(leaves) / sizeof(leaves[0]);
	struct kvm_cpuid_entry2 *leaf;
	int i, set, rdpmc = 0, param = 0, user = -1, reset;
	u64 data;

	for (i = 1; i < argc; i++) {
		char *v = strchr(argv[i], '=');

		if (!v)
			return 2;
		*v++ = '\0';
		if (!strcmp(argv[i], "hwver"))		host.version = atoi(v);
		else if (!strcmp(argv[i], "hwfix"))	host.num_counters_fixed = atoi(v);
		else if (!strcmp(argv[i], "hybrid"))	host_hybrid = atoi(v);
		else if (!strcmp(argv[i], "user"))	user = atoi(v);
		else if (!strcmp(argv[i], "pin"))	stealthvm_pmu_version = atoi(v);
		else if (!strcmp(argv[i], "fixed"))	param = stealthvm_set_pmu_fixed_counters(v, &kp);
		else if (!strcmp(argv[i], "cpl"))	vcpu.cpl = atoi(v);
		else if (!strcmp(argv[i], "pce"))	vcpu.arch.cr4 = atoi(v) ? X86_CR4_PCE : 0;
		else if (!strcmp(argv[i], "amd")) {	/* "AuthenticAMD" */
			leaves[0].ebx = 0x68747541;
			leaves[0].ecx = 0x444d4163;
			leaves[0].edx = 0x69746e65;
		} else
			return 2;
	}
	if (param) {	/* modprobe fails: kvm.ko does not load */
		printf("param=%d\n", param);
		return 0;
	}

	kvm_init_pmu_capability(&ops);
	kvm_supported_leaf_0xa(&leaves[3]);
	if (user >= 0)
		leaves[3].edx = (leaves[3].edx & ~0x1fu) | user;

	if (kvm_set_cpuid(&vcpu, new_cpuid(leaves, n), n))
		return 2;
	leaf = kvm_find_cpuid_entry(&vcpu, 0xa);
	set = leaf->edx & 0x1f;
	kvm_update_cpuid_runtime(&vcpu);

	for (i = 0; i < 32; i++)
		rdpmc += !kvm_pmu_rdpmc(&vcpu, 1u << 30 | i, &data);

	/* QEMU repeats KVM_SET_CPUID2 when it reuses a vCPU fd after KVM_RUN. */
	vcpu.has_run = true;
	reset = kvm_set_cpuid(&vcpu, new_cpuid(leaves, n), n);

	printf("param=0 ver=%u set=%d run=%u linux=%d nr=%u rdpmc=%d warn=%d reset=%d same=%d\n",
	       leaf->eax & 0xff, set, leaf->edx & 0x1f, linux_guest_count(leaf),
	       vcpu.arch.pmu.nr_arch_fixed_counters, rdpmc, warned, reset,
	       !memcmp(leaf, &leaves[3], sizeof(*leaf)));
	return 0;
}
