#!/usr/bin/env python3
"""Check a run-x86-state-probe.sh record file against the documented schema.

Usage: validate_output.py FILE [FILE...]

Checks record structure and completeness of a single run. It does not judge whether the
observed behaviour is what a given CPU or hypervisor should do.
"""
import json
import re
import sys
from collections import Counter

SCHEMA = "stealthvm.x86-state-probe/1"
CRS = ("mov_cr0", "mov_cr3", "mov_cr4")
MSRS = ("ia32_arch_capabilities", "ia32_tsx_ctrl", "tsx_force_abort",
        "ia32_fixed_ctr_ctrl", "ia32_perf_global_ctrl")

# Value types: hN = hex string with N digits, u = unsigned integer, b = boolean,
# s = string. A trailing "?" allows null.
CPUID = {
    "cpuid.max_basic_leaf": "u", "cpuid.vendor": "s",
    "cpuid.1.eax": "h8", "cpuid.1.ecx": "h8", "cpuid.1.edx": "h8",
    "cpuid.1.ecx.vmx": "b", "cpuid.1.ecx.xsave": "b", "cpuid.1.ecx.osxsave": "b",
    "cpuid.1.ecx.hypervisor": "b",
    "cpuid.7_0.ebx": "h8?", "cpuid.7_0.ecx": "h8?", "cpuid.7_0.edx": "h8?",
    "cpuid.7_0.ebx.hle": "b?", "cpuid.7_0.ebx.rtm": "b?", "cpuid.7_0.ecx.umip": "b?",
    "cpuid.7_0.edx.rtm_always_abort": "b?", "cpuid.7_0.edx.tsx_force_abort": "b?",
    "cpuid.7_0.edx.arch_capabilities": "b?",
    "cpuid.0xa.eax": "h8?", "cpuid.0xa.ebx": "h8?", "cpuid.0xa.ecx": "h8?",
    "cpuid.0xa.edx": "h8?",
}
FIELDS = {
    "meta": {"meta.kernel_release": "s"},
    "cpuid": CPUID,
    "pmu": {
        "pmu.version": "u", "pmu.gp_count": "u?", "pmu.gp_width": "u?",
        "pmu.gp_value_mask": "h16?", "pmu.fixed_count": "u?", "pmu.fixed_width": "u?",
        "pmu.fixed_value_mask": "h16?", "pmu.fixed_counter_mask": "h8?",
        "pmu.sysfs_rdpmc_policy": "u?",
    },
    "mov_cr0": {"mov_cr0": "h16?"},
    "mov_cr3": {"mov_cr3": "h16?"},
    "mov_cr4": {"mov_cr4": "h16?", "mov_cr4.pce": "b?", "mov_cr4.umip": "b?",
                "mov_cr4.vmxe": "b?", "mov_cr4.osxsave": "b?"},
    "sidt": {"sidt.base": "h16?", "sidt.limit": "h4?", "sidt.umip_dummy": "b?"},
    "sgdt": {"sgdt.base": "h16?", "sgdt.limit": "h4?", "sgdt.umip_dummy": "b?"},
    "sldt": {"sldt.selector": "h4?"},
    "str": {"str.selector": "h4?"},
    "smsw": {"smsw.value": "h4?", "smsw.matches_cr0": "b?"},
    "xgetbv": {"cpuid.1.ecx.xsave": "b", "cpuid.1.ecx.osxsave": "b",
               "xgetbv.ecx": "h8", "xgetbv.eax": "h8?", "xgetbv.edx": "h8?"},
    "vmread": {"cpuid.1.ecx.vmx": "b", "mov_cr4.vmxe": "b?", "vmread.field": "h4",
               "vmread.cf": "b?", "vmread.zf": "b?", "vmread.value": "h16?"},
    "xbegin": {
        "cpuid.7_0.ebx.rtm": "b?", "cpuid.7_0.ebx.hle": "b?",
        "cpuid.7_0.edx.rtm_always_abort": "b?", "ia32_tsx_ctrl.enumerated": "b?",
        "ia32_tsx_ctrl.rtm_disable": "b?",
        "xbegin.attempts": "u", "xbegin.commits": "u", "xbegin.aborts": "u",
        "xbegin.first_abort_eax": "h8?", "xbegin.last_abort_eax": "h8?",
        "rtm.assessment": "s", "rtm.cpuid_matches_execution": "b",
    },
    "kernel_module": {"kernel_module.status": "s", "kernel_module.reason": "s?"},
}
for name in MSRS:
    FIELDS[name] = {f"{name}.index": "h8", f"{name}.enumerated": "b?", f"{name}.value": "h16?"}
FIELDS["ia32_tsx_ctrl"].update({"ia32_tsx_ctrl.rtm_disable": "b?",
                                "ia32_tsx_ctrl.tsx_cpuid_clear": "b?"})
RDPMC_RAW = {"rdpmc.target": "s", "rdpmc.ecx": "h8", "rdpmc.enumerated": "b?",
             "mov_cr4.pce": "b?", "rdpmc.value": "h16?"}
RDPMC_EVENT = {"rdpmc.target": "s", "rdpmc.event": "s", "rdpmc.ecx": "h8?",
               "mov_cr4.pce": "b?", "rdpmc.errno": "u?", "rdpmc.first": "h16?",
               "rdpmc.second": "h16?", "rdpmc.delta": "u?", "rdpmc.loop_instructions": "u"}

# Instructions in each record that carry the common status fields, with the
# statuses other than "ok" and "fault" that they can have.
STATUSES = {"sidt": (), "sgdt": (), "sldt": (), "str": (), "smsw": (), "xgetbv": (),
            "rdpmc": ("unavailable",), "vmread": ("vmfail_invalid", "vmfail_valid"),
            "xbegin": ("aborted", "no_transaction"), "xend": ("not_reached",),
            "xend_outside": ()}
STATUSES.update({name: ("unavailable",) for name in CRS + MSRS})
VECTORS = {"#UD": 6, "#NM": 7, "#NP": 11, "#SS": 12, "#GP": 13, "#PF": 14, "#AC": 17}
SIGNALS = {"#UD": "SIGILL", "#GP": "SIGSEGV", "#PF": "SIGSEGV", "#SS": "SIGBUS", "#AC": "SIGBUS"}


def type_ok(kind, value):
    if kind.endswith("?"):
        if value is None:
            return True
        kind = kind[:-1]
    if kind == "b":
        return isinstance(value, bool)
    if kind == "u":
        return isinstance(value, int) and not isinstance(value, bool) and value >= 0
    if kind == "s":
        return isinstance(value, str) and value != ""
    return isinstance(value, str) and re.fullmatch(r"0x[0-9a-f]{%s}" % kind[1:], value) is not None


def check_status(rec, name):
    """Yield problems with the common fields of one instruction."""
    status, fault, vector, signal, reason = (
        rec[f"{name}.{f}"] for f in ("status", "fault", "vector", "signal", "reason"))
    if status not in ("ok", "fault") + STATUSES[name]:
        yield f"{name}.status is {status!r}"
    if (status == "unavailable") and not reason:
        yield f"{name} is unavailable without a reason"
    if status != "fault":
        if (fault, vector, signal) != (None, None, None):
            yield f"{name} has fault details but status {status!r}"
        return
    if fault is None:
        # Only the MSR device reports a fault without telling which.
        if name not in MSRS or not reason:
            yield f"{name} faulted without a vector"
        return
    if VECTORS.get(fault, vector) != vector:
        yield f"{name}: {fault} is not vector {vector}"
    expected = SIGNALS.get(fault, signal) if rec["cpl"] == 3 else None
    if signal != expected:
        yield f"{name}: signal {signal} for {fault} at CPL{rec['cpl']}"


def check_values(rec, probe):
    """Yield problems with result fields that must follow from the status."""
    def needs_ok(name, fields):
        for f in fields:
            if (rec[f] is not None) != (rec[f"{name}.status"] == "ok"):
                yield f"{f} is {rec[f]!r} but {name}.status is {rec[name + '.status']!r}"

    if probe in CRS:
        yield from needs_ok(probe, [k for k in rec if k == probe])
    elif probe in ("sidt", "sgdt"):
        yield from needs_ok(probe, [f"{probe}.base", f"{probe}.limit"])
    elif probe in ("sldt", "str"):
        yield from needs_ok(probe, [f"{probe}.selector"])
    elif probe in ("smsw", "vmread") + MSRS:
        yield from needs_ok(probe, [f"{probe}.value"])
    elif probe == "xgetbv":
        yield from needs_ok(probe, ["xgetbv.eax", "xgetbv.edx"])
    elif probe == "rdpmc" and rec["rdpmc.target"] == "event":
        yield from needs_ok(probe, ["rdpmc.first", "rdpmc.second", "rdpmc.delta"])
    elif probe == "rdpmc":
        yield from needs_ok(probe, ["rdpmc.value"])
    elif probe == "xbegin":
        commits, aborts = rec["xbegin.commits"], rec["xbegin.aborts"]
        if (rec["xend.status"] == "ok") != (commits > 0):
            yield f"xend.status is {rec['xend.status']!r} with {commits} commits"
        if rec["rtm.cpuid_matches_execution"] != (bool(rec["cpuid.7_0.ebx.rtm"]) == (commits > 0)):
            yield "rtm.cpuid_matches_execution contradicts the counts"
        if (rec["xbegin.first_abort_eax"] is not None) != (aborts > 0):
            yield f"xbegin.first_abort_eax does not match {aborts} aborts"


def validate_records(lines):
    """Check individual records, including partial streams from test fixtures."""
    problems, records = [], []
    for num, line in enumerate(lines, 1):
        try:
            rec = json.loads(line)
            probe = rec["probe"]
        except (ValueError, TypeError, KeyError) as e:
            problems.append(f"line {num}: not a probe record ({e!r})")
            continue
        records.append(rec)
        if probe == "rdpmc":
            fields = dict(RDPMC_EVENT if rec.get("rdpmc.target") == "event" else RDPMC_RAW)
        elif isinstance(probe, str) and probe in FIELDS:
            fields = dict(FIELDS[probe])
        else:
            problems.append(f"line {num}: unknown probe {probe!r}")
            continue
        runner = probe == "kernel_module"
        if runner and "kernel_module.cleanup" in rec:  # Absent from older v1 files.
            fields["kernel_module.cleanup"] = "s"
        fields.update(schema="s", source="s", cpl="u?" if runner else "u", cpu="u", probe="s")
        names = [n for n in ([probe] + (["xend", "xend_outside"] if probe == "xbegin" else []))
                 if n in STATUSES]
        for n in names:
            fields.update({f"{n}.status": "s", f"{n}.fault": "s?", f"{n}.vector": "u?",
                           f"{n}.signal": "s?", f"{n}.reason": "s?"})
        bad = [f"missing {k}" for k in fields.keys() - rec.keys()]
        bad += [f"undocumented {k}" for k in rec.keys() - fields.keys()]
        bad += [f"{k} is {rec[k]!r}, expected {t}" for k, t in fields.items()
                if k in rec and not type_ok(t, rec[k])]
        if not bad:
            if rec["schema"] != SCHEMA:
                bad.append(f"schema {rec['schema']!r}")
            allowed = (("runner", None),) if runner else (("kernel", 0), ("user", 3))
            if (rec["source"], rec["cpl"]) not in allowed:
                bad.append(f"source {rec['source']!r} at CPL {rec['cpl']}")
            for n in names:
                bad += check_status(rec, n)
            if runner:
                status = rec["kernel_module.status"]
                if status not in ("ok", "unavailable") or (
                        (status == "ok") != (rec["kernel_module.reason"] is None)):
                    bad.append("invalid kernel_module.status or reason")
                states = ("unloaded", "preexisting", "failed") if status == "ok" else ("not_loaded",)
                if "kernel_module.cleanup" in rec and rec["kernel_module.cleanup"] not in states:
                    bad.append("invalid kernel_module.cleanup for collection status")
            else:
                bad += check_values(rec, probe)
        problems += [f"line {num} ({probe}): {b}" for b in sorted(bad)]
    return problems, records


def validate(lines):
    """Require one complete user set and a kernel set iff collection succeeded."""
    problems, records = validate_records(lines)
    last = records[-1] if records else {}
    if last.get("probe") != "kernel_module":
        problems.append("the last record is not kernel_module: incomplete run")
    if sum(r["probe"] == "kernel_module" for r in records) != 1:
        problems.append("expected exactly one kernel_module record")
    if any(r.get("cpu") != last.get("cpu") for r in records):
        problems.append("mixed CPU numbers")
    for source in ("user", "kernel"):
        rows = [r for r in records if r.get("source") == source]
        if source == "kernel" and last.get("kernel_module.status") != "ok":
            if rows:
                problems.append("kernel_module.status does not match the records present")
            continue
        # Mirror probe_collect()'s fixed0 plus enumerated targets up to PROBE_MAX_FIXED.
        mask = next((r.get("pmu.fixed_counter_mask") for r in rows if r["probe"] == "pmu"), None)
        bits = int(mask, 16) if type_ok("h8", mask) else 0
        want = set(FIELDS) - {"kernel_module"} | {"rdpmc.gp0", "rdpmc.invalid", "rdpmc.event"}
        want.update(f"rdpmc.fixed{i}" for i in range(8) if i == 0 or bits & (1 << i))
        counts = Counter(f"rdpmc.{r.get('rdpmc.target')}" if r["probe"] == "rdpmc"
                         else str(r["probe"]) for r in rows)
        if want - counts.keys():
            problems.append(f"{source} records lack: {', '.join(sorted(want - counts.keys()))}")
        for key, count in counts.items():
            if key not in want:
                problems.append(f"{source} unexpected target: {key}")
            if count > 1:
                problems.append(f"{source} duplicate: {key}")
    return problems, records


def main(paths):
    if not paths:
        sys.exit(__doc__.strip())
    failed = False
    for path in paths:
        with open(path, encoding="utf-8") as f:
            problems, records = validate(f)
        for p in problems:
            print(f"{path}: {p}")
        failed |= bool(problems)
        print(f"{path}: {len(records)} records, {len(problems)} problems")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
