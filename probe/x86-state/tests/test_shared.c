// SPDX-License-Identifier: GPL-2.0
/*
 * Runs the shared header's own code for outcomes the build machine cannot
 * produce: committing transactions, a running counter, VMREAD in VMX operation.
 *
 * Assembler macros replace the four hardware-dependent mnemonics below, so all
 * surrounding code is the code that ships. The values printed are made up and
 * are not measurements; run_tests.py checks them and discards them.
 */
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define PROBE_EXTABLE(from, to)		""	/* the replacements never fault */
#define probe_out_t			FILE
#define probe_printf(o, ...)		fprintf(o, __VA_ARGS__)

#include "../tools/x86_state_probe.h"

unsigned int fake_aborts;		/* abort this many transactions first */
unsigned int fake_abort_eax;
unsigned long long fake_counter;
unsigned char fake_vmx_flags;		/* bit 0 = CF, bit 6 = ZF */

asm(".macro xbegin target\n"
    "	cmpl	$0, fake_aborts(%rip)\n"
    "	je	.Lstarted\\@\n"
    "	decl	fake_aborts(%rip)\n"
    "	movl	fake_abort_eax(%rip), %eax\n"
    "	jmp	\\target\n"
    ".Lstarted\\@:\n"
    ".endm\n"
    ".macro xend\n"
    ".endm\n"
    ".macro rdpmc\n"
    "	movl	fake_counter(%rip), %eax\n"
    "	movl	fake_counter+4(%rip), %edx\n"
    "	addq	$2010, fake_counter(%rip)\n"
    ".endm\n"
    ".macro vmread field, value\n"
    "	movq	$0x5a, \\value\n"
    "	movb	fake_vmx_flags(%rip), %ah\n"
    "	sahf\n"
    ".endm\n");

/* argv: rtm arch_cap tsx_ctrl aborts abort_eax vmx_flags pmu_eax pmu_ecx pmu_edx xbegin_fault */
int main(int argc, char **argv)
{
	static struct probe_state s;
	unsigned int a[10], i;

	if (argc != 11)
		return 2;
	for (i = 0; i < 10; i++)
		a[i] = strtoul(argv[i + 1], NULL, 0);

	strcpy(s.kernel_release, "test\"\\\n");
	s.rdpmc_policy = -1;
	s.id.max_leaf = 0xa;
	strcpy(s.id.vendor, "GenuineIntel");
	s.id.has_7 = true;
	s.id.l7[PROBE_EBX] = a[0] << 11;
	s.id.l7[PROBE_EDX] = 1u << 29;
	s.id.has_a = true;
	s.id.la[PROBE_EAX] = a[6];
	s.id.la[PROBE_ECX] = a[7];
	s.id.la[PROBE_EDX] = a[8];
	probe_decode_pmu(&s.id, &s.pmu);

	for (i = 0; i < PROBE_NR_CRS; i++)
		s.cr[i] = (struct probe_priv){ PROBE_OK, NULL, PROBE_NO_FAULT, 0x80050033 };
	for (i = 0; i < PROBE_NR_MSRS; i++)
		s.msr[i] = (struct probe_priv){ PROBE_OK, NULL, PROBE_NO_FAULT, 0 };
	s.msr[PROBE_MSR_ARCH_CAP].value = a[1];
	s.msr[PROBE_MSR_TSX_CTRL].value = a[2];
	s.msw = 0x0033;
	s.sidt_fault = s.sgdt_fault = s.sldt_fault = PROBE_NO_FAULT;
	s.str_fault = s.smsw_fault = s.xgetbv_fault = PROBE_NO_FAULT;

	/* The first read straddles 32 bits, to check how EDX:EAX is combined. */
	fake_counter = 0x7fffffffffull;
	s.event.ecx = PROBE_PMC_FIXED;
	probe_measure_event(&s.event);
	probe_add_pmc(&s, 0);

	fake_vmx_flags = a[5];
	probe_vmread(&s.vmread);

	fake_aborts = a[3];
	fake_abort_eax = a[4];
	probe_collect_rtm(&s.rtm);
	s.rtm.xend_outside_fault = 13;
	if (a[9]) {
		s.rtm.commits = 0;
		s.rtm.aborts = 0;
		s.rtm.xbegin_fault = a[9];
	}

	probe_emit(stdout, &s);
	return 0;
}
