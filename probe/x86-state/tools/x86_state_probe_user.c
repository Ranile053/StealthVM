// SPDX-License-Identifier: GPL-2.0
/*
 * x86_state_probe_user - record how selected x86 instructions behave at CPL3.
 *
 * Prints one JSON object per line. Reads that need CPL0 (control registers) are
 * reported as "unavailable" and never executed here; MSRs are read through
 * /dev/cpu/N/msr when the operator has made that available.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <getopt.h>
#include <linux/perf_event.h>
#include <sched.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <sys/utsname.h>
#include <ucontext.h>
#include <unistd.h>

/*
 * The userspace counterpart of the kernel's exception table: pairs of
 * self-relative offsets. on_fault() looks the faulting address up here.
 */
#define PROBE_EXTABLE(from, to)				\
	".pushsection probe_extable, \"a\"\n"		\
	".balign 4\n"					\
	".long (" #from ") - .\n"			\
	".long (" #to ") - .\n"				\
	".popsection\n"
#define probe_out_t			FILE
#define probe_printf(o, ...)		fprintf(o, __VA_ARGS__)

#include "x86_state_probe.h"

struct ex_entry {
	int32_t insn, fixup;
};

/* Provided by the linker for a section whose name is a C identifier. */
extern const struct ex_entry __start_probe_extable[], __stop_probe_extable[];

static void on_fault(int sig, siginfo_t *info, void *ctx)
{
	greg_t *regs = ((ucontext_t *)ctx)->uc_mcontext.gregs;
	const struct ex_entry *e;

	(void)info;
	for (e = __start_probe_extable; e < __stop_probe_extable; e++) {
		if ((uintptr_t)&e->insn + e->insn == (uintptr_t)regs[REG_RIP]) {
			regs[REG_RAX] = (regs[REG_TRAPNO] & 0xff) | sig << 8;
			regs[REG_RIP] = (uintptr_t)&e->fixup + e->fixup;
			return;
		}
	}
	/* Not one of the probes: re-run the instruction and die normally. */
	signal(sig, SIG_DFL);
}

static void install_handlers(void)
{
	static const int sigs[] = { SIGILL, SIGSEGV, SIGBUS };
	struct sigaction sa = { .sa_sigaction = on_fault, .sa_flags = SA_SIGINFO };
	size_t i;

	for (i = 0; i < sizeof(sigs) / sizeof(sigs[0]); i++) {
		if (sigaction(sigs[i], &sa, NULL)) {
			perror("sigaction");
			exit(1);
		}
	}
}

/* Pin to @cpu, or to the current CPU if @cpu is negative. Returns the CPU. */
static int pin_cpu(int cpu)
{
	cpu_set_t set;

	if (cpu < 0)
		cpu = sched_getcpu();
	CPU_ZERO(&set);
	if (cpu >= 0 && cpu < CPU_SETSIZE)
		CPU_SET(cpu, &set);
	if (sched_setaffinity(0, sizeof(set), &set)) {
		fprintf(stderr, "cannot run on CPU %d: %s\n", cpu, strerror(errno));
		exit(1);
	}
	return cpu;
}

static int read_int_file(const char *path)
{
	FILE *f = fopen(path, "re");
	int v = -1;

	if (f) {
		if (fscanf(f, "%d", &v) != 1)
			v = -1;
		fclose(f);
	}
	return v;
}

/* Let perf program a counter for this process, then read it with RDPMC. */
static void measure_perf_event(struct probe_event *ev)
{
	struct perf_event_attr attr = {
		.type = PERF_TYPE_HARDWARE,
		.size = sizeof(attr),
		.config = PERF_COUNT_HW_INSTRUCTIONS,
		.exclude_kernel = 1,
		.exclude_hv = 1,
	};
	long page = sysconf(_SC_PAGESIZE);
	struct perf_event_mmap_page *pc;
	int fd, tries;

	ev->fault = PROBE_NO_FAULT;
	fd = syscall(SYS_perf_event_open, &attr, 0, -1, -1, PERF_FLAG_FD_CLOEXEC);
	if (fd < 0) {
		ev->reason = "perf_event_open_failed";
		ev->err = errno;
		return;
	}
	pc = mmap(NULL, page, PROT_READ, MAP_SHARED, fd, 0);
	if (pc == MAP_FAILED) {
		ev->reason = "perf_mmap_failed";
		ev->err = errno;
		close(fd);
		return;
	}

	ev->reason = "event_not_on_counter";
	for (tries = 0; tries < 100; tries++) {
		uint32_t seq = __atomic_load_n(&pc->lock, __ATOMIC_ACQUIRE);
		uint32_t index = __atomic_load_n(&pc->index, __ATOMIC_ACQUIRE);

		if (!pc->cap_user_rdpmc) {
			ev->reason = "user_rdpmc_not_allowed";
			break;
		}
		if (index) {
			ev->ecx = index - 1;
			probe_measure_event(ev);
			/* Valid only if perf did not touch the event meanwhile. */
			if (__atomic_load_n(&pc->lock, __ATOMIC_ACQUIRE) == seq) {
				ev->reason = NULL;
				break;
			}
		}
		usleep(1000);
	}
	munmap(pc, page);
	close(fd);
}

static void read_msrs(struct probe_state *s)
{
	char path[64];
	int fd;
	size_t i;

	snprintf(path, sizeof(path), "/dev/cpu/%u/msr", s->cpu);
	fd = open(path, O_RDONLY | O_CLOEXEC);
	for (i = 0; i < PROBE_NR_MSRS; i++) {
		struct probe_priv *m = &s->msr[i];

		m->fault = PROBE_NO_FAULT;
		m->outcome = PROBE_UNAVAILABLE;
		if (fd < 0) {
			m->reason = "no_msr_device_access";
		} else if (pread(fd, &m->value, 8, probe_msrs[i].index) == 8) {
			m->outcome = PROBE_OK;
		} else if (errno == EIO) {
			/* The driver's RDMSR faulted; it does not say with which vector. */
			m->outcome = PROBE_FAULT;
			m->reason = "msr_device_eio";
		} else {
			m->reason = "msr_device_read_failed";
		}
	}
	if (fd >= 0)
		close(fd);
}

static int copy_file(const char *path)
{
	char buf[4096];
	ssize_t n;
	int fd = open(path, O_RDONLY | O_CLOEXEC);

	if (fd < 0) {
		fprintf(stderr, "%s: %s\n", path, strerror(errno));
		return 1;
	}
	while ((n = read(fd, buf, sizeof(buf))) > 0)
		fwrite(buf, 1, n, stdout);
	if (n < 0)
		fprintf(stderr, "%s: %s\n", path, strerror(errno));
	close(fd);
	return n < 0 || fflush(stdout) || ferror(stdout);
}

static void usage(FILE *f, const char *argv0)
{
	fprintf(f, "Usage: %s [--cpu N] [--read FILE]\n"
		"  --cpu N      run on CPU N (default: the current CPU)\n"
		"  --read FILE  only copy FILE to stdout from that CPU; use with\n"
		"               /proc/x86_state_probe to collect the CPL0 records\n", argv0);
}

int main(int argc, char **argv)
{
	static const struct option opts[] = {
		{ "cpu", required_argument, NULL, 'c' },
		{ "read", required_argument, NULL, 'r' },
		{ "help", no_argument, NULL, 'h' },
		{ 0 }
	};
	static struct probe_state s;
	const char *read_path = NULL;
	struct utsname uts;
	char *end;
	long cpu = -1;
	size_t i;
	int c;

	while ((c = getopt_long(argc, argv, "", opts, NULL)) != -1) {
		switch (c) {
		case 'c':
			errno = 0;
			cpu = strtol(optarg, &end, 10);
			if (errno || end == optarg || *end || cpu < 0 || cpu >= CPU_SETSIZE) {
				fprintf(stderr, "invalid CPU: %s\n", optarg);
				return 2;
			}
			break;
		case 'r':
			read_path = optarg;
			break;
		case 'h':
			usage(stdout, argv[0]);
			return 0;
		default:
			usage(stderr, argv[0]);
			return 2;
		}
	}
	if (optind != argc) {
		usage(stderr, argv[0]);
		return 2;
	}

	cpu = pin_cpu(cpu);
	if (read_path)
		return copy_file(read_path);

	install_handlers();
	s.cpu = cpu;
	if (!uname(&uts))
		snprintf(s.kernel_release, sizeof(s.kernel_release), "%.64s", uts.release);
	for (i = 0; i < PROBE_NR_CRS; i++) {
		s.cr[i].outcome = PROBE_UNAVAILABLE;
		s.cr[i].reason = "requires_cpl0";
		s.cr[i].fault = PROBE_NO_FAULT;
	}
	probe_collect(&s);
	s.rdpmc_policy = read_int_file("/sys/bus/event_source/devices/cpu/rdpmc");
	measure_perf_event(&s.event);
	read_msrs(&s);

	probe_emit(stdout, &s);
	if (fflush(stdout) || ferror(stdout)) {
		perror("stdout");
		return 1;
	}
	return 0;
}
