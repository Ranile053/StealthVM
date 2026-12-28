#!/usr/bin/env python3
# tests/vmcall-fallback-ud-model.py -- algorithmic spec for the R23 VMCALL-UD
# fallback (#UD) behaviour in kvm_emulate_hypercall().
#
# This is a behavioural MODEL, not the kernel.  It encodes the decision table
# the patch implements and asserts the two contracts that matter:
#
#   (1) DISABLED NO-OP: with the knob off, the patched handler is byte-for-byte
#       the upstream handler for every input combination.
#   (2) SCOPED #UD: with the knob on, the ONLY input cell whose outcome changes
#       from upstream is  { not Xen, not Hyper-V, CPL==0, ret==-ENOSYS fallback,
#       kvm_cpuid.base == 0 }.  Everywhere else (Xen, Hyper-V, CPL!=0 -> -EPERM,
#       a serviced hypercall, or a PV-advertised guest with base!=0) the outcome
#       is identical to upstream.
#
# Run: python -I tests/vmcall-fallback-ud-model.py   (exit 0 pass, 1 mismatch)
#
# NOT modelled (needs a real kvm.ko + VM): that the compiled module injects an
# architectural #UD the guest IDT actually takes.  The gate records that bound.

import itertools
import sys

ENOSYS = "-ENOSYS"   # upstream fallback for an unrecognized/unsupported hcall
EPERM = "-EPERM"     # CPL!=0 path (ret = -KVM_EPERM; goto out)

# Outcome tokens the handler can produce.
XEN = "XEN_EARLY_RETURN"
HV = "HV_EARLY_RETURN"
UD = "UD_FAULT_NO_SKIP"           # kvm_queue_exception(UD_VECTOR)+return 1
WRITE_SKIP = "WRITE_RAX_THEN_SKIP"  # write RAX=ret, ++hypercalls, skip insn


def switch_ret(nr_serviced):
    """Model of the switch(nr): a serviced+enabled hcall yields ret (e.g. 0);
    anything else leaves the -ENOSYS fallback (default: / feature-not-enabled)."""
    return 0 if nr_serviced else ENOSYS


def handler(knob, xen, hv, cpl0, nr_serviced, base, patched):
    """Return (outcome, rax_or_None). `patched` toggles the R23 behaviour;
    patched=False reproduces upstream exactly."""
    # Early returns -- identical in upstream and patched (NOT touched).
    if xen:
        return (XEN, None)
    if hv:
        return (HV, None)

    # CPL!=0 -> ret=-KVM_EPERM, goto out (skips the switch).
    if not cpl0:
        ret = EPERM
    else:
        ret = switch_ret(nr_serviced)

    # out: label.
    if patched and ret == ENOSYS and knob and base == 0:
        # R23: deliver #UD on the -ENOSYS fallback for a backend-less guest.
        return (UD, None)

    # Upstream tail: write RAX, count the hypercall, skip the instruction.
    return (WRITE_SKIP, ret)


def upstream(knob, xen, hv, cpl0, nr_serviced, base):
    return handler(knob, xen, hv, cpl0, nr_serviced, base, patched=False)


def patched(knob, xen, hv, cpl0, nr_serviced, base):
    return handler(knob, xen, hv, cpl0, nr_serviced, base, patched=True)


fails = 0


def check(desc, cond):
    global fails
    if cond:
        print("ok  : %s" % desc)
    else:
        print("FAIL: %s" % desc)
        fails += 1


# Enumerate the full input space.
BOOLS = (False, True)
BASES = (0, 0x40000000)  # 0 = no KVM PV signature; nonzero = advertised
space = list(itertools.product(
    BOOLS,   # knob
    BOOLS,   # xen
    BOOLS,   # hv
    BOOLS,   # cpl0 (True = CPL==0)
    BOOLS,   # nr_serviced
    BASES,   # base
))

# (1) DISABLED NO-OP: knob off == upstream, for every combination.
noop_ok = True
for xen, hv, cpl0, nr_serviced, base in itertools.product(
        BOOLS, BOOLS, BOOLS, BOOLS, BASES):
    if patched(False, xen, hv, cpl0, nr_serviced, base) != \
       upstream(False, xen, hv, cpl0, nr_serviced, base):
        noop_ok = False
check("disabled knob (stealthvm_vmcall_fallback_ud=0) is byte-for-byte upstream",
      noop_ok)

# (2) SCOPED #UD: find exactly which cells differ from upstream when knob on.
diff_cells = []
for xen, hv, cpl0, nr_serviced, base in itertools.product(
        BOOLS, BOOLS, BOOLS, BOOLS, BASES):
    up = upstream(True, xen, hv, cpl0, nr_serviced, base)
    pa = patched(True, xen, hv, cpl0, nr_serviced, base)
    if up != pa:
        diff_cells.append((xen, hv, cpl0, nr_serviced, base, up, pa))

# Every differing cell must be a UD, and must satisfy the exact predicate.
all_ud = all(pa[0] == UD for *_, up, pa in diff_cells)
check("every knob-on change is a #UD fault (no other outcome changes)", all_ud)

predicate_ok = all(
    (not xen) and (not hv) and cpl0 and (not nr_serviced) and (base == 0)
    for xen, hv, cpl0, nr_serviced, base, up, pa in diff_cells)
check("#UD cells satisfy exactly {not Xen, not HV, CPL==0, -ENOSYS, base==0}",
      predicate_ok)

# And upstream for those cells was the -ENOSYS write+skip tell we replace.
replaced_enosys = all(up == (WRITE_SKIP, ENOSYS)
                      for *_, up, pa in diff_cells)
check("#UD replaces exactly the upstream -ENOSYS write-RAX+skip tell",
      replaced_enosys)

# Spot-check representative scenarios explicitly (readable intent).
check("hidden-PV guest, knob on, unknown VMCALL -> #UD",
      patched(True, False, False, True, False, 0)[0] == UD)
check("PV-advertised guest (base!=0), knob on, unknown VMCALL -> upstream -ENOSYS",
      patched(True, False, False, True, False, 0x40000000) == (WRITE_SKIP, ENOSYS))
check("Xen hypercall-enabled guest, knob on -> Xen early return (no #UD)",
      patched(True, True, False, True, False, 0)[0] == XEN)
check("Hyper-V hypercall-enabled guest, knob on -> HV early return (no #UD)",
      patched(True, False, True, True, False, 0)[0] == HV)
check("CPL!=0 VMCALL, knob on, hidden PV -> -EPERM write+skip (not #UD)",
      patched(True, False, False, False, False, 0) == (WRITE_SKIP, EPERM))
check("serviced hypercall, knob on, hidden PV -> serviced write+skip (not #UD)",
      patched(True, False, False, True, True, 0) == (WRITE_SKIP, 0))
check("there exists at least one #UD cell (fix is not dead)", len(diff_cells) > 0)

print("")
if fails == 0:
    print("MODEL PASS: VMCALL-UD fallback behaviours hold (%d input combos)"
          % len(space))
    sys.exit(0)
print("MODEL FAIL: %d mismatch(es)" % fails)
sys.exit(1)
