// SPDX-License-Identifier: GPL-2.0
/*
 * x86_state_probe - record how selected x86 instructions behave at CPL0.
 *
 * Opening /proc/x86_state_probe runs every probe once on the current CPU;
 * reading it returns one JSON object per line. Loading the module only creates
 * the file. See README.md for the fields.
 *
 * The module writes no control register, MSR or VMCS field. The one counter it
 * needs for RDPMC is requested from perf, so it cannot collide with other users
 * of the PMU.
 */
#include <linux/err.h>
#include <linux/irqflags.h>
#include <linux/module.h>
#include <linux/perf_event.h>
#include <linux/preempt.h>
#include <linux/proc_fs.h>
#include <linux/seq_file.h>
#include <linux/sizes.h>
#include <linux/slab.h>
#include <linux/smp.h>
#include <linux/string.h>
#include <linux/utsname.h>
#include <asm/asm.h>

/* EX_TYPE_FAULT resumes at @to with the trap number in regs->ax. */
#define PROBE_EXTABLE(from, to)		_ASM_EXTABLE_FAULT(from, to)
#define probe_out_t			struct seq_file
#define probe_printf(o, ...)		seq_printf(o, __VA_ARGS__)

#include "x86_state_probe.h"

#define PROBE_PROC_NAME	"x86_state_probe"

PROBE_DEFINE_INDEXED(rdmsr)

#define PROBE_DEFINE_READ_CR(n)						\
static int probe_read_cr##n(unsigned long long *val)			\
{									\
	int fault;							\
									\
	*val = 0;							\
	asm volatile(PROBE_INSN("movq %%cr" #n ", %[val]")		\
		     : [fault] "=&r" (fault), [val] "+r" (*val)		\
		     : : "rax");					\
	return fault;							\
}

PROBE_DEFINE_READ_CR(0)
PROBE_DEFINE_READ_CR(3)
PROBE_DEFINE_READ_CR(4)

static void probe_set_priv(struct probe_priv *r, int fault)
{
	r->outcome = fault == PROBE_NO_FAULT ? PROBE_OK : PROBE_FAULT;
	r->fault = fault;
}

static struct perf_event *probe_create_event(int cpu)
{
	struct perf_event_attr attr = {
		.type	= PERF_TYPE_HARDWARE,
		.size	= sizeof(attr),
		.config	= PERF_COUNT_HW_INSTRUCTIONS,
		.pinned	= 1,
	};

	return perf_event_create_kernel_counter(&attr, cpu, NULL, NULL, NULL);
}

/* Interrupts are off, so perf cannot move or stop the event while we read it. */
static void probe_read_event(struct probe_event *ev, struct perf_event *event)
{
	ev->fault = PROBE_NO_FAULT;
	if (IS_ERR(event)) {
		ev->reason = "perf_event_create_failed";
		ev->err = -PTR_ERR(event);
	} else if (event->state != PERF_EVENT_STATE_ACTIVE || event->hw.idx < 0) {
		ev->reason = "event_not_on_counter";
	} else {
		ev->ecx = event->hw.event_base_rdpmc;
		probe_measure_event(ev);
	}
}

static void probe_run(struct probe_state *s)
{
	struct perf_event *event;
	unsigned long flags;
	unsigned int i;

	strscpy(s->kernel_release, init_utsname()->release, sizeof(s->kernel_release));

	/* Creating the event can sleep, so only pin the task until it exists. */
	migrate_disable();
	s->cpu = smp_processor_id();
	event = probe_create_event(s->cpu);

	local_irq_save(flags);
	probe_set_priv(&s->cr[PROBE_CR0], probe_read_cr0(&s->cr[PROBE_CR0].value));
	probe_set_priv(&s->cr[PROBE_CR3], probe_read_cr3(&s->cr[PROBE_CR3].value));
	probe_set_priv(&s->cr[PROBE_CR4], probe_read_cr4(&s->cr[PROBE_CR4].value));
	probe_collect(s);
	for (i = 0; i < PROBE_NR_MSRS; i++)
		probe_set_priv(&s->msr[i], probe_rdmsr(probe_msrs[i].index, &s->msr[i].value));
	probe_read_event(&s->event, event);
	local_irq_restore(flags);

	if (!IS_ERR(event))
		perf_event_release_kernel(event);
	migrate_enable();
}

static int probe_show(struct seq_file *m, void *v)
{
	probe_emit(m, m->private);
	return 0;
}

static int probe_open(struct inode *inode, struct file *file)
{
	struct probe_state *s;
	int ret;

	s = kzalloc(sizeof(*s), GFP_KERNEL);
	if (!s)
		return -ENOMEM;

	probe_run(s);
	ret = single_open_size(file, probe_show, s, SZ_32K);
	if (ret)
		kfree(s);
	return ret;
}

static int probe_release(struct inode *inode, struct file *file)
{
	struct seq_file *m = file->private_data;

	kfree(m->private);
	return single_release(inode, file);
}

static const struct proc_ops probe_proc_ops = {
	.proc_open	= probe_open,
	.proc_read	= seq_read,
	.proc_lseek	= seq_lseek,
	.proc_release	= probe_release,
};

static int __init x86_state_probe_init(void)
{
	/* Root only: the records contain kernel addresses. */
	if (!proc_create(PROBE_PROC_NAME, 0400, NULL, &probe_proc_ops))
		return -ENOMEM;
	return 0;
}

static void __exit x86_state_probe_exit(void)
{
	remove_proc_entry(PROBE_PROC_NAME, NULL);
}

module_init(x86_state_probe_init);
module_exit(x86_state_probe_exit);

MODULE_DESCRIPTION("Record x86 instruction and register behaviour at CPL0");
MODULE_LICENSE("GPL");
