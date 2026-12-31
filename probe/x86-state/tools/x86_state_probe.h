/* SPDX-License-Identifier: GPL-2.0 */
/*
 * Shared by the kernel module (CPL0) and the userspace tool (CPL3), so that
 * both run the same instructions and print the same fields.
 *
 * The including file must first define:
 *   PROBE_EXTABLE(from, to)     asm text: if the instruction at label @from
 *                               faults, continue at label @to with a fault code
 *                               in EAX (bits 7:0 vector, bits 15:8 signal or 0)
 *   probe_out_t                 output stream type
 *   probe_printf(o, fmt, ...)   printf to that stream
 *
 * Every probe only reads state. Nothing is skipped because CPUID says it is
 * absent: the point is to compare what CPUID says with what execution does.
 */
#ifndef X86_STATE_PROBE_H
#define X86_STATE_PROBE_H

#define PROBE_SCHEMA		"stealthvm.x86-state-probe/1"
#define PROBE_NO_FAULT		(-1)

#define PROBE_RTM_ATTEMPTS	256
#define PROBE_LOOP_COUNT	1000
#define PROBE_LOOP_INSNS	(1 + 2 * PROBE_LOOP_COUNT)	/* mov, then dec+jnz each pass */

#define PROBE_MAX_FIXED		8
#define PROBE_MAX_PMCS		(PROBE_MAX_FIXED + 2)		/* plus gp0 and invalid */
#define PROBE_PMC_FIXED		0x40000000u	/* RDPMC ECX[30] selects fixed counters */
#define PROBE_PMC_INVALID	0x000000ffu	/* index above any implemented counter */

#define PROBE_VMCS_FIELD	0x4400u		/* VM-instruction error: read has no side effect */

/* What Linux returns for SGDT/SIDT at CPL3 when UMIP is on (arch/x86/kernel/umip.c). */
#define PROBE_UMIP_GDT_BASE	0xfffffffffffe0000ull
#define PROBE_UMIP_IDT_BASE	0xffffffffffff0000ull

/* ---- instructions ------------------------------------------------------- */

/*
 * Run @insn, then set [fault] to PROBE_NO_FAULT, or to the fault code if @insn
 * raised an exception. EAX must be an output or a clobber of the asm statement.
 * The mov/jmp after @insn leave the arithmetic flags alone, so flag outputs work.
 */
#define PROBE_INSN(insn)				\
	"1:	" insn "\n"				\
	"	movl	$-1, %[fault]\n"		\
	"	jmp	3f\n"				\
	"2:	movl	%%eax, %[fault]\n"		\
	"3:\n"						\
	PROBE_EXTABLE(1b, 2b)

struct probe_dtr {
	unsigned short limit;
	unsigned long long base;
} __attribute__((packed));

#define PROBE_DEFINE_STORE(name, type)					\
static inline int probe_##name(type *dst)				\
{									\
	int fault;							\
									\
	asm volatile(PROBE_INSN(#name " %[dst]")			\
		     : [fault] "=&r" (fault), [dst] "+m" (*dst)		\
		     : : "rax");					\
	return fault;							\
}

PROBE_DEFINE_STORE(sidt, struct probe_dtr)
PROBE_DEFINE_STORE(sgdt, struct probe_dtr)
/* The m16 forms: the upper bits of the register forms are not architectural. */
PROBE_DEFINE_STORE(sldt, unsigned short)
PROBE_DEFINE_STORE(str, unsigned short)
PROBE_DEFINE_STORE(smsw, unsigned short)

/* Instructions that take an index in ECX and return EDX:EAX. */
#define PROBE_DEFINE_INDEXED(name)					\
static inline int probe_##name(unsigned int index, unsigned long long *val) \
{									\
	unsigned int lo = 0, hi = 0;					\
	int fault;							\
									\
	asm volatile(PROBE_INSN(#name)					\
		     : [fault] "=&r" (fault), "+a" (lo), "+d" (hi)	\
		     : "c" (index));					\
	*val = fault == PROBE_NO_FAULT ? (unsigned long long)hi << 32 | lo : 0; \
	return fault;							\
}

PROBE_DEFINE_INDEXED(xgetbv)
PROBE_DEFINE_INDEXED(rdpmc)

struct probe_vmread {
	int fault;
	bool cf, zf;
	unsigned long long value;
};

static inline void probe_vmread(struct probe_vmread *r)
{
	unsigned long long value = 0;
	bool cf, zf;

	asm volatile(PROBE_INSN("vmread %[field], %[value]")
		     : [fault] "=&r" (r->fault), [value] "+r" (value),
		       "=@ccc" (cf), "=@ccz" (zf)
		     : [field] "r" ((unsigned long long)PROBE_VMCS_FIELD)
		     : "rax");
	r->value = value;
	r->cf = cf;
	r->zf = zf;
}

enum probe_tx { PROBE_TX_COMMIT, PROBE_TX_ABORT, PROBE_TX_XBEGIN_FAULT, PROBE_TX_XEND_FAULT };

/*
 * One empty transaction. *eax is the abort status or the fault code.
 *
 * This is a single asm statement so that nothing the compiler or a tracer
 * inserts can run inside the transaction. An abort restores the registers saved
 * at XBEGIN and continues at 2: with the status in EAX, which is never ~0.
 * XEND has its own entry in case XBEGIN "succeeds" without starting anything.
 */
static inline enum probe_tx probe_transaction(unsigned int *eax)
{
	int tx = PROBE_TX_XBEGIN_FAULT;

	*eax = ~0u;
	asm volatile("1:	xbegin	2f\n"
		     "2:	cmpl	$-1, %%eax\n"
		     "	jne	4f\n"
		     "	movl	%[xend_fault], %[tx]\n"
		     "3:	xend\n"
		     "	movl	%[commit], %[tx]\n"
		     "	jmp	5f\n"
		     "4:	movl	%[abort], %[tx]\n"
		     "5:\n"
		     PROBE_EXTABLE(1b, 5b)
		     PROBE_EXTABLE(3b, 5b)
		     : "+a" (*eax), [tx] "+r" (tx)
		     : [xend_fault] "i" (PROBE_TX_XEND_FAULT),
		       [commit] "i" (PROBE_TX_COMMIT),
		       [abort] "i" (PROBE_TX_ABORT)
		     : "cc", "memory");
	return (enum probe_tx)tx;
}

/* XEND with no transaction open: always a fault, the vector says which. */
static inline int probe_xend_outside(void)
{
	int fault;

	asm volatile(PROBE_INSN("xend") : [fault] "=&r" (fault) : : "rax", "memory");
	return fault;
}

/* Exactly PROBE_LOOP_INSNS instructions. */
static inline void probe_loop(void)
{
	unsigned int n;

	asm volatile("	movl	%[count], %[n]\n"
		     "1:	decl	%[n]\n"
		     "	jnz	1b\n"
		     : [n] "=r" (n) : [count] "i" (PROBE_LOOP_COUNT) : "cc");
}

static inline unsigned int probe_cpl(void)
{
	unsigned int cs;

	asm volatile("movl %%cs, %0" : "=r" (cs));
	return cs & 3;
}

/* ---- results ------------------------------------------------------------ */

enum { PROBE_EAX, PROBE_EBX, PROBE_ECX, PROBE_EDX };

struct probe_cpuid {
	unsigned int max_leaf;
	char vendor[13];
	bool has_7, has_a;
	unsigned int l1[4], l7[4], la[4];
};

struct probe_pmu {
	unsigned int version, gp_count, gp_width;
	unsigned int fixed_count, fixed_width, fixed_mask;
};

struct probe_pmc {
	unsigned int ecx;
	int fault;
	unsigned long long value;
};

/* A counter programmed by perf to count retired instructions. */
struct probe_event {
	const char *reason;	/* why RDPMC was not run, or NULL if it was */
	int err;		/* errno behind @reason, or 0 */
	unsigned int ecx;
	int fault;
	unsigned long long first, second;
};

struct probe_rtm {
	unsigned int commits, aborts, first_abort, last_abort;
	int xbegin_fault, xend_fault, xend_outside_fault;
};

enum probe_msr_id {
	PROBE_MSR_ARCH_CAP, PROBE_MSR_TSX_CTRL, PROBE_MSR_TSX_FORCE_ABORT,
	PROBE_MSR_FIXED_CTR_CTRL, PROBE_MSR_GLOBAL_CTRL, PROBE_NR_MSRS
};

static const struct {
	unsigned int index;
	const char *name;
} probe_msrs[PROBE_NR_MSRS] = {
	[PROBE_MSR_ARCH_CAP]		= { 0x10a, "ia32_arch_capabilities" },
	[PROBE_MSR_TSX_CTRL]		= { 0x122, "ia32_tsx_ctrl" },
	[PROBE_MSR_TSX_FORCE_ABORT]	= { 0x10f, "tsx_force_abort" },
	[PROBE_MSR_FIXED_CTR_CTRL]	= { 0x38d, "ia32_fixed_ctr_ctrl" },
	[PROBE_MSR_GLOBAL_CTRL]		= { 0x38f, "ia32_perf_global_ctrl" },
};

enum probe_outcome { PROBE_UNAVAILABLE, PROBE_OK, PROBE_FAULT };

/* A read that needs CPL0. */
struct probe_priv {
	enum probe_outcome outcome;
	const char *reason;	/* set if unavailable, or if a fault has no vector */
	int fault;
	unsigned long long value;
};

enum { PROBE_CR0, PROBE_CR3, PROBE_CR4, PROBE_NR_CRS };

struct probe_state {
	unsigned int cpl, cpu;
	char kernel_release[65];
	int rdpmc_policy;	/* /sys/.../cpu/rdpmc, or -1 if not read */
	struct probe_cpuid id;
	struct probe_pmu pmu;
	struct probe_priv cr[PROBE_NR_CRS];
	struct probe_priv msr[PROBE_NR_MSRS];
	struct probe_dtr idt, gdt;
	unsigned short ldt, tr, msw;
	int sidt_fault, sgdt_fault, sldt_fault, str_fault, smsw_fault;
	int xgetbv_fault;
	unsigned long long xcr0;
	unsigned int nr_pmcs;
	struct probe_pmc pmc[PROBE_MAX_PMCS];
	struct probe_event event;
	struct probe_vmread vmread;
	struct probe_rtm rtm;
};

/* ---- collection --------------------------------------------------------- */

static inline void probe_cpuid_leaf(unsigned int leaf, unsigned int r[4])
{
	asm volatile("cpuid"
		     : "=a" (r[PROBE_EAX]), "=b" (r[PROBE_EBX]),
		       "=c" (r[PROBE_ECX]), "=d" (r[PROBE_EDX])
		     : "a" (leaf), "c" (0));
}

static inline void probe_collect_cpuid(struct probe_cpuid *id)
{
	unsigned int r[4];

	probe_cpuid_leaf(0, r);
	id->max_leaf = r[PROBE_EAX];
	__builtin_memcpy(id->vendor, &r[PROBE_EBX], 4);
	__builtin_memcpy(id->vendor + 4, &r[PROBE_EDX], 4);
	__builtin_memcpy(id->vendor + 8, &r[PROBE_ECX], 4);
	id->vendor[12] = '\0';

	probe_cpuid_leaf(1, id->l1);
	/* Out-of-range leaves return another leaf's data on Intel, so check first. */
	id->has_7 = id->max_leaf >= 7;
	if (id->has_7)
		probe_cpuid_leaf(7, id->l7);
	id->has_a = id->max_leaf >= 0xa;
	if (id->has_a)
		probe_cpuid_leaf(0xa, id->la);
}

/* CPUID.0AH as defined in the SDM; leaves zeroes where a version lacks a field. */
static inline void probe_decode_pmu(const struct probe_cpuid *id, struct probe_pmu *pmu)
{
	__builtin_memset(pmu, 0, sizeof(*pmu));
	pmu->version = id->la[PROBE_EAX] & 0xff;
	if (!id->has_a || !pmu->version)
		return;
	pmu->gp_count = id->la[PROBE_EAX] >> 8 & 0xff;
	pmu->gp_width = id->la[PROBE_EAX] >> 16 & 0xff;
	if (pmu->version < 2)
		return;
	pmu->fixed_count = id->la[PROBE_EDX] & 0x1f;
	pmu->fixed_width = id->la[PROBE_EDX] >> 5 & 0xff;
	pmu->fixed_mask = (1u << pmu->fixed_count) - 1;
	if (pmu->version >= 5)
		pmu->fixed_mask |= id->la[PROBE_ECX];
}

static inline void probe_add_pmc(struct probe_state *s, unsigned int ecx)
{
	struct probe_pmc *pmc = &s->pmc[s->nr_pmcs++];

	pmc->ecx = ecx;
	pmc->fault = probe_rdpmc(ecx, &pmc->value);
}

/* Read the counter around a known number of instructions. */
static inline void probe_measure_event(struct probe_event *ev)
{
	ev->fault = probe_rdpmc(ev->ecx, &ev->first);
	if (ev->fault != PROBE_NO_FAULT)
		return;
	probe_loop();
	ev->fault = probe_rdpmc(ev->ecx, &ev->second);
}

static inline void probe_collect_rtm(struct probe_rtm *r)
{
	unsigned int i, eax;

	r->commits = 0;
	r->aborts = 0;
	r->xbegin_fault = PROBE_NO_FAULT;
	r->xend_fault = PROBE_NO_FAULT;
	for (i = 0; i < PROBE_RTM_ATTEMPTS; i++) {
		switch (probe_transaction(&eax)) {
		case PROBE_TX_COMMIT:
			r->commits++;
			break;
		case PROBE_TX_ABORT:
			if (!r->aborts++)
				r->first_abort = eax;
			r->last_abort = eax;
			break;
		case PROBE_TX_XBEGIN_FAULT:
			r->xbegin_fault = eax;
			goto done;
		case PROBE_TX_XEND_FAULT:
			r->xend_fault = eax;
			goto done;
		}
	}
done:
	r->xend_outside_fault = probe_xend_outside();
}

/* Everything that may be executed at any privilege level. */
static inline void probe_collect(struct probe_state *s)
{
	unsigned int i;

	s->cpl = probe_cpl();
	s->rdpmc_policy = -1;
	probe_collect_cpuid(&s->id);
	probe_decode_pmu(&s->id, &s->pmu);

	s->sidt_fault = probe_sidt(&s->idt);
	s->sgdt_fault = probe_sgdt(&s->gdt);
	s->sldt_fault = probe_sldt(&s->ldt);
	s->str_fault = probe_str(&s->tr);
	s->smsw_fault = probe_smsw(&s->msw);
	s->xgetbv_fault = probe_xgetbv(0, &s->xcr0);

	s->nr_pmcs = 0;
	probe_add_pmc(s, 0);
	for (i = 0; i < PROBE_MAX_FIXED; i++)
		if (i == 0 || (s->pmu.fixed_mask >> i & 1))
			probe_add_pmc(s, PROBE_PMC_FIXED | i);
	probe_add_pmc(s, PROBE_PMC_INVALID);

	probe_vmread(&s->vmread);
	probe_collect_rtm(&s->rtm);
}

/* ---- output ------------------------------------------------------------- */

static inline const char *probe_vector_name(int vector)
{
	switch (vector) {
	case 6:  return "#UD";
	case 7:  return "#NM";
	case 11: return "#NP";
	case 12: return "#SS";
	case 13: return "#GP";
	case 14: return "#PF";
	case 17: return "#AC";
	default: return "other";
	}
}

/* Linux x86 signal numbers; 0 when the fault was fixed up in the kernel. */
static inline const char *probe_signal_name(int sig)
{
	switch (sig) {
	case 4:  return "SIGILL";
	case 7:  return "SIGBUS";
	case 11: return "SIGSEGV";
	default: return "other";
	}
}

static inline void probe_begin(probe_out_t *o, const struct probe_state *s, const char *probe)
{
	probe_printf(o, "{\"schema\":\"%s\",\"source\":\"%s\"", PROBE_SCHEMA,
		     s->cpl ? "user" : "kernel");
	probe_printf(o, ",\"cpl\":%u,\"cpu\":%u,\"probe\":\"%s\"", s->cpl, s->cpu, probe);
}

static inline void probe_end(probe_out_t *o)
{
	probe_printf(o, "}\n");
}

static inline void probe_hex(probe_out_t *o, const char *key, int digits, bool valid,
			     unsigned long long v)
{
	if (valid)
		probe_printf(o, ",\"%s\":\"0x%0*llx\"", key, digits, v);
	else
		probe_printf(o, ",\"%s\":null", key);
}

static inline void probe_uint(probe_out_t *o, const char *key, bool valid, unsigned long long v)
{
	if (valid)
		probe_printf(o, ",\"%s\":%llu", key, v);
	else
		probe_printf(o, ",\"%s\":null", key);
}

static inline void probe_bool(probe_out_t *o, const char *key, bool valid, bool v)
{
	probe_printf(o, ",\"%s\":%s", key, !valid ? "null" : v ? "true" : "false");
}

/* @s may come from CPUID or uname, so keep only characters that are safe in JSON. */
static inline void probe_str_field(probe_out_t *o, const char *key, const char *s)
{
	if (!s) {
		probe_printf(o, ",\"%s\":null", key);
		return;
	}
	probe_printf(o, ",\"%s\":\"", key);
	for (; *s; s++)
		probe_printf(o, "%c", *s >= ' ' && *s <= '~' && *s != '"' && *s != '\\' ? *s : '?');
	probe_printf(o, "\"");
}

/* The five fields every probe has: <p>.status, .fault, .vector, .signal, .reason */
static inline void probe_status(probe_out_t *o, const char *p, const char *status, int fault,
				const char *reason)
{
	probe_printf(o, ",\"%s.status\":\"%s\"", p, status);
	if (fault == PROBE_NO_FAULT) {
		probe_printf(o, ",\"%s.fault\":null,\"%s.vector\":null", p, p);
		probe_printf(o, ",\"%s.signal\":null", p);
	} else {
		int vector = fault & 0xff, sig = fault >> 8;

		probe_printf(o, ",\"%s.fault\":\"%s\",\"%s.vector\":%d", p,
			     probe_vector_name(vector), p, vector);
		if (sig)
			probe_printf(o, ",\"%s.signal\":\"%s\"", p, probe_signal_name(sig));
		else
			probe_printf(o, ",\"%s.signal\":null", p);
	}
	if (reason)
		probe_printf(o, ",\"%s.reason\":\"%s\"", p, reason);
	else
		probe_printf(o, ",\"%s.reason\":null", p);
}

static inline void probe_result(probe_out_t *o, const char *p, int fault)
{
	probe_status(o, p, fault == PROBE_NO_FAULT ? "ok" : "fault", fault, NULL);
}

static inline void probe_priv_status(probe_out_t *o, const char *p, const struct probe_priv *r)
{
	probe_status(o, p, r->outcome == PROBE_OK ? "ok" :
		     r->outcome == PROBE_FAULT ? "fault" : "unavailable", r->fault, r->reason);
}

static inline bool probe_priv_ok(const struct probe_priv *r)
{
	return r->outcome == PROBE_OK;
}

static inline bool probe_cr4_bit(const struct probe_state *s, unsigned int bit)
{
	return s->cr[PROBE_CR4].value >> bit & 1;
}

static inline void probe_emit_cpuid(probe_out_t *o, const struct probe_state *s)
{
	const struct probe_cpuid *id = &s->id;

	probe_begin(o, s, "cpuid");
	probe_uint(o, "cpuid.max_basic_leaf", true, id->max_leaf);
	probe_str_field(o, "cpuid.vendor", id->vendor);
	/* CPUID.1:EBX is left out on purpose: it carries the initial APIC ID. */
	probe_hex(o, "cpuid.1.eax", 8, true, id->l1[PROBE_EAX]);
	probe_hex(o, "cpuid.1.ecx", 8, true, id->l1[PROBE_ECX]);
	probe_hex(o, "cpuid.1.edx", 8, true, id->l1[PROBE_EDX]);
	probe_bool(o, "cpuid.1.ecx.vmx", true, id->l1[PROBE_ECX] >> 5 & 1);
	probe_bool(o, "cpuid.1.ecx.xsave", true, id->l1[PROBE_ECX] >> 26 & 1);
	probe_bool(o, "cpuid.1.ecx.osxsave", true, id->l1[PROBE_ECX] >> 27 & 1);
	probe_bool(o, "cpuid.1.ecx.hypervisor", true, id->l1[PROBE_ECX] >> 31 & 1);
	probe_hex(o, "cpuid.7_0.ebx", 8, id->has_7, id->l7[PROBE_EBX]);
	probe_hex(o, "cpuid.7_0.ecx", 8, id->has_7, id->l7[PROBE_ECX]);
	probe_hex(o, "cpuid.7_0.edx", 8, id->has_7, id->l7[PROBE_EDX]);
	probe_bool(o, "cpuid.7_0.ebx.hle", id->has_7, id->l7[PROBE_EBX] >> 4 & 1);
	probe_bool(o, "cpuid.7_0.ebx.rtm", id->has_7, id->l7[PROBE_EBX] >> 11 & 1);
	probe_bool(o, "cpuid.7_0.ecx.umip", id->has_7, id->l7[PROBE_ECX] >> 2 & 1);
	probe_bool(o, "cpuid.7_0.edx.rtm_always_abort", id->has_7, id->l7[PROBE_EDX] >> 11 & 1);
	probe_bool(o, "cpuid.7_0.edx.tsx_force_abort", id->has_7, id->l7[PROBE_EDX] >> 13 & 1);
	probe_bool(o, "cpuid.7_0.edx.arch_capabilities", id->has_7, id->l7[PROBE_EDX] >> 29 & 1);
	probe_hex(o, "cpuid.0xa.eax", 8, id->has_a, id->la[PROBE_EAX]);
	probe_hex(o, "cpuid.0xa.ebx", 8, id->has_a, id->la[PROBE_EBX]);
	probe_hex(o, "cpuid.0xa.ecx", 8, id->has_a, id->la[PROBE_ECX]);
	probe_hex(o, "cpuid.0xa.edx", 8, id->has_a, id->la[PROBE_EDX]);
	probe_end(o);
}

static inline unsigned long long probe_width_mask(unsigned int width)
{
	return width >= 64 ? ~0ull : (1ull << width) - 1;
}

static inline void probe_emit_pmu(probe_out_t *o, const struct probe_state *s)
{
	const struct probe_pmu *p = &s->pmu;
	bool gp = p->version >= 1, fixed = p->version >= 2;

	probe_begin(o, s, "pmu");
	probe_uint(o, "pmu.version", true, p->version);
	probe_uint(o, "pmu.gp_count", gp, p->gp_count);
	probe_uint(o, "pmu.gp_width", gp, p->gp_width);
	probe_hex(o, "pmu.gp_value_mask", 16, gp, probe_width_mask(p->gp_width));
	probe_uint(o, "pmu.fixed_count", fixed, p->fixed_count);
	probe_uint(o, "pmu.fixed_width", fixed, p->fixed_width);
	probe_hex(o, "pmu.fixed_value_mask", 16, fixed, probe_width_mask(p->fixed_width));
	probe_hex(o, "pmu.fixed_counter_mask", 8, fixed, p->fixed_mask);
	probe_uint(o, "pmu.sysfs_rdpmc_policy", s->rdpmc_policy >= 0, s->rdpmc_policy);
	probe_end(o);
}

static inline void probe_emit_crs(probe_out_t *o, const struct probe_state *s)
{
	static const char * const name[PROBE_NR_CRS] = { "mov_cr0", "mov_cr3", "mov_cr4" };
	unsigned int i;
	bool ok;

	for (i = 0; i < PROBE_NR_CRS; i++) {
		ok = probe_priv_ok(&s->cr[i]);
		probe_begin(o, s, name[i]);
		probe_hex(o, name[i], 16, ok, s->cr[i].value);
		probe_priv_status(o, name[i], &s->cr[i]);
		if (i == PROBE_CR4) {
			probe_bool(o, "mov_cr4.pce", ok, probe_cr4_bit(s, 8));
			probe_bool(o, "mov_cr4.umip", ok, probe_cr4_bit(s, 11));
			probe_bool(o, "mov_cr4.vmxe", ok, probe_cr4_bit(s, 13));
			probe_bool(o, "mov_cr4.osxsave", ok, probe_cr4_bit(s, 18));
		}
		probe_end(o);
	}
}

static inline void probe_emit_dtr(probe_out_t *o, const struct probe_state *s, bool idt)
{
	const struct probe_dtr *d = idt ? &s->idt : &s->gdt;
	const char *name = idt ? "sidt" : "sgdt";
	int fault = idt ? s->sidt_fault : s->sgdt_fault;
	bool ok = fault == PROBE_NO_FAULT;

	probe_begin(o, s, name);
	probe_result(o, name, fault);
	probe_hex(o, idt ? "sidt.base" : "sgdt.base", 16, ok, d->base);
	probe_hex(o, idt ? "sidt.limit" : "sgdt.limit", 4, ok, d->limit);
	/* Only CPL3 can see the kernel's UMIP stand-in values. */
	probe_bool(o, idt ? "sidt.umip_dummy" : "sgdt.umip_dummy", ok && s->cpl == 3,
		   d->limit == 0 &&
		   d->base == (idt ? PROBE_UMIP_IDT_BASE : PROBE_UMIP_GDT_BASE));
	probe_end(o);
}

static inline void probe_emit_words(probe_out_t *o, const struct probe_state *s)
{
	bool cr0 = probe_priv_ok(&s->cr[PROBE_CR0]) && s->smsw_fault == PROBE_NO_FAULT;

	probe_begin(o, s, "sldt");
	probe_result(o, "sldt", s->sldt_fault);
	probe_hex(o, "sldt.selector", 4, s->sldt_fault == PROBE_NO_FAULT, s->ldt);
	probe_end(o);

	probe_begin(o, s, "str");
	probe_result(o, "str", s->str_fault);
	probe_hex(o, "str.selector", 4, s->str_fault == PROBE_NO_FAULT, s->tr);
	probe_end(o);

	probe_begin(o, s, "smsw");
	probe_result(o, "smsw", s->smsw_fault);
	probe_hex(o, "smsw.value", 4, s->smsw_fault == PROBE_NO_FAULT, s->msw);
	probe_bool(o, "smsw.matches_cr0", cr0,
		   s->msw == (unsigned short)s->cr[PROBE_CR0].value);
	probe_end(o);
}

static inline void probe_emit_xgetbv(probe_out_t *o, const struct probe_state *s)
{
	bool ok = s->xgetbv_fault == PROBE_NO_FAULT;

	probe_begin(o, s, "xgetbv");
	probe_bool(o, "cpuid.1.ecx.xsave", true, s->id.l1[PROBE_ECX] >> 26 & 1);
	probe_bool(o, "cpuid.1.ecx.osxsave", true, s->id.l1[PROBE_ECX] >> 27 & 1);
	probe_result(o, "xgetbv", s->xgetbv_fault);
	probe_hex(o, "xgetbv.ecx", 8, true, 0);
	probe_hex(o, "xgetbv.eax", 8, ok, s->xcr0 & 0xffffffff);
	probe_hex(o, "xgetbv.edx", 8, ok, s->xcr0 >> 32);
	probe_end(o);
}

static inline void probe_emit_rdpmc(probe_out_t *o, const struct probe_state *s)
{
	bool pce = probe_priv_ok(&s->cr[PROBE_CR4]);
	const struct probe_event *ev = &s->event;
	bool ran = !ev->reason, ok = ran && ev->fault == PROBE_NO_FAULT;
	unsigned int i;

	for (i = 0; i < s->nr_pmcs; i++) {
		const struct probe_pmc *c = &s->pmc[i];
		unsigned int n = c->ecx & ~PROBE_PMC_FIXED;
		bool enumerated;

		probe_begin(o, s, "rdpmc");
		if (c->ecx == PROBE_PMC_INVALID) {
			probe_str_field(o, "rdpmc.target", "invalid");
			enumerated = false;
		} else if (c->ecx & PROBE_PMC_FIXED) {
			probe_printf(o, ",\"rdpmc.target\":\"fixed%u\"", n);
			enumerated = s->pmu.fixed_mask >> n & 1;
		} else {
			probe_printf(o, ",\"rdpmc.target\":\"gp%u\"", n);
			enumerated = n < s->pmu.gp_count;
		}
		probe_hex(o, "rdpmc.ecx", 8, true, c->ecx);
		probe_bool(o, "rdpmc.enumerated", s->pmu.version, enumerated);
		probe_bool(o, "mov_cr4.pce", pce, probe_cr4_bit(s, 8));
		probe_result(o, "rdpmc", c->fault);
		probe_hex(o, "rdpmc.value", 16, c->fault == PROBE_NO_FAULT, c->value);
		probe_end(o);
	}

	probe_begin(o, s, "rdpmc");
	probe_str_field(o, "rdpmc.target", "event");
	probe_str_field(o, "rdpmc.event", "instructions");
	probe_hex(o, "rdpmc.ecx", 8, ran, ev->ecx);
	probe_bool(o, "mov_cr4.pce", pce, probe_cr4_bit(s, 8));
	probe_status(o, "rdpmc", !ran ? "unavailable" : ok ? "ok" : "fault",
		     ran ? ev->fault : PROBE_NO_FAULT, ev->reason);
	probe_uint(o, "rdpmc.errno", ev->err, ev->err);
	probe_hex(o, "rdpmc.first", 16, ok, ev->first);
	probe_hex(o, "rdpmc.second", 16, ok, ev->second);
	probe_uint(o, "rdpmc.delta", ok, ev->second - ev->first);
	probe_uint(o, "rdpmc.loop_instructions", true, PROBE_LOOP_INSNS);
	probe_end(o);
}

static inline void probe_emit_vmread(probe_out_t *o, const struct probe_state *s)
{
	const struct probe_vmread *v = &s->vmread;
	bool ran = v->fault == PROBE_NO_FAULT;

	probe_begin(o, s, "vmread");
	probe_bool(o, "cpuid.1.ecx.vmx", true, s->id.l1[PROBE_ECX] >> 5 & 1);
	probe_bool(o, "mov_cr4.vmxe", probe_priv_ok(&s->cr[PROBE_CR4]), probe_cr4_bit(s, 13));
	probe_status(o, "vmread", !ran ? "fault" : v->cf ? "vmfail_invalid" :
		     v->zf ? "vmfail_valid" : "ok", v->fault, NULL);
	probe_hex(o, "vmread.field", 4, true, PROBE_VMCS_FIELD);
	probe_bool(o, "vmread.cf", ran, v->cf);
	probe_bool(o, "vmread.zf", ran, v->zf);
	probe_hex(o, "vmread.value", 16, ran && !v->cf && !v->zf, v->value);
	probe_end(o);
}

/* Is this MSR enumerated? Returns 1, 0, or -1 if that could not be determined. */
static inline int probe_msr_enumerated(const struct probe_state *s, unsigned int i)
{
	const struct probe_priv *caps = &s->msr[PROBE_MSR_ARCH_CAP];
	unsigned int edx = s->id.has_7 ? s->id.l7[PROBE_EDX] : 0;

	switch (i) {
	case PROBE_MSR_ARCH_CAP:
		return edx >> 29 & 1;
	case PROBE_MSR_TSX_CTRL:
		if (!(edx >> 29 & 1))
			return 0;
		return probe_priv_ok(caps) ? (int)(caps->value >> 7 & 1) : -1;
	case PROBE_MSR_TSX_FORCE_ABORT:
		return edx >> 13 & 1;
	default:
		return s->pmu.version >= 2;
	}
}

static inline void probe_emit_msrs(probe_out_t *o, const struct probe_state *s)
{
	unsigned int i;

	for (i = 0; i < PROBE_NR_MSRS; i++) {
		const struct probe_priv *m = &s->msr[i];
		int enumerated = probe_msr_enumerated(s, i);
		const char *name = probe_msrs[i].name;
		bool ok = probe_priv_ok(m);

		probe_begin(o, s, name);
		probe_priv_status(o, name, m);
		probe_printf(o, ",\"%s.index\":\"0x%08x\"", name, probe_msrs[i].index);
		probe_printf(o, ",\"%s.enumerated\":%s", name,
			     enumerated < 0 ? "null" : enumerated ? "true" : "false");
		if (ok)
			probe_printf(o, ",\"%s.value\":\"0x%016llx\"", name, m->value);
		else
			probe_printf(o, ",\"%s.value\":null", name);
		if (i == PROBE_MSR_TSX_CTRL) {
			probe_bool(o, "ia32_tsx_ctrl.rtm_disable", ok, m->value & 1);
			probe_bool(o, "ia32_tsx_ctrl.tsx_cpuid_clear", ok, m->value >> 1 & 1);
		}
		probe_end(o);
	}
}

static inline const char *probe_rtm_assessment(bool enumerated, const struct probe_rtm *r)
{
	bool faults = r->xbegin_fault != PROBE_NO_FAULT || r->xend_fault != PROBE_NO_FAULT;

	if (enumerated)
		return r->commits ? "enumerated_and_commits" :
		       faults ? "enumerated_but_faults" : "enumerated_but_always_aborts";
	return r->commits ? "not_enumerated_but_commits" :
	       faults ? "not_enumerated_and_faults" : "not_enumerated_and_always_aborts";
}

static inline void probe_emit_rtm(probe_out_t *o, const struct probe_state *s)
{
	const struct probe_priv *ctrl = &s->msr[PROBE_MSR_TSX_CTRL];
	const struct probe_cpuid *id = &s->id;
	const struct probe_rtm *r = &s->rtm;
	bool enumerated = id->has_7 && (id->l7[PROBE_EBX] >> 11 & 1);
	bool xbegin_ran = r->xbegin_fault == PROBE_NO_FAULT;
	int ctrl_enumerated = probe_msr_enumerated(s, PROBE_MSR_TSX_CTRL);

	probe_begin(o, s, "xbegin");
	probe_bool(o, "cpuid.7_0.ebx.rtm", id->has_7, enumerated);
	probe_bool(o, "cpuid.7_0.ebx.hle", id->has_7, id->l7[PROBE_EBX] >> 4 & 1);
	probe_bool(o, "cpuid.7_0.edx.rtm_always_abort", id->has_7, id->l7[PROBE_EDX] >> 11 & 1);
	/* The readback means something only if the MSR is enumerated. */
	probe_bool(o, "ia32_tsx_ctrl.enumerated", ctrl_enumerated >= 0, ctrl_enumerated);
	probe_bool(o, "ia32_tsx_ctrl.rtm_disable", probe_priv_ok(ctrl), ctrl->value & 1);

	probe_status(o, "xbegin", !xbegin_ran ? "fault" : r->commits ? "ok" :
		     r->aborts ? "aborted" : "no_transaction", r->xbegin_fault, NULL);
	probe_uint(o, "xbegin.attempts", true, r->commits + r->aborts +
		   (r->xbegin_fault != PROBE_NO_FAULT) + (r->xend_fault != PROBE_NO_FAULT));
	probe_uint(o, "xbegin.commits", true, r->commits);
	probe_uint(o, "xbegin.aborts", true, r->aborts);
	probe_hex(o, "xbegin.first_abort_eax", 8, r->aborts, r->first_abort);
	probe_hex(o, "xbegin.last_abort_eax", 8, r->aborts, r->last_abort);

	probe_status(o, "xend", r->xend_fault != PROBE_NO_FAULT ? "fault" :
		     r->commits ? "ok" : "not_reached", r->xend_fault, NULL);
	probe_result(o, "xend_outside", r->xend_outside_fault);

	probe_str_field(o, "rtm.assessment", probe_rtm_assessment(enumerated, r));
	/* RTM is usable only if a transaction can commit. */
	probe_bool(o, "rtm.cpuid_matches_execution", true, enumerated == (r->commits > 0));
	probe_end(o);
}

static inline void probe_emit(probe_out_t *o, const struct probe_state *s)
{
	probe_begin(o, s, "meta");
	probe_str_field(o, "meta.kernel_release", s->kernel_release);
	probe_end(o);
	probe_emit_cpuid(o, s);
	probe_emit_pmu(o, s);
	probe_emit_crs(o, s);
	probe_emit_dtr(o, s, true);
	probe_emit_dtr(o, s, false);
	probe_emit_words(o, s);
	probe_emit_xgetbv(o, s);
	probe_emit_rdpmc(o, s);
	probe_emit_vmread(o, s);
	probe_emit_msrs(o, s);
	probe_emit_rtm(o, s);
}

#endif /* X86_STATE_PROBE_H */
