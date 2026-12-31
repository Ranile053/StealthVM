#!/usr/bin/env python3
"""Checks that need neither Linux nor special hardware.

Needs Python 3.8+; the runner tests also need bash, and the shared-logic tests a
GCC-compatible x86-64 C compiler. A test whose tool is missing is reported as
skipped.
"""
import json
import os
import re
import shutil
import subprocess
import tempfile
import unittest

import validate_output as vo

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
RUNNER = os.path.join(ROOT, "tools", "run-x86-state-probe.sh")
BASH = shutil.which("bash")
CC = shutil.which("cc") or shutil.which("gcc") or shutil.which("clang")

RUNNER_OK = {"schema": vo.SCHEMA, "source": "runner", "cpl": None, "cpu": 0,
             "probe": "kernel_module", "kernel_module.status": "ok", "kernel_module.reason": None}


def read(*parts):
    with open(os.path.join(ROOT, *parts), encoding="utf-8", newline="") as f:
        return f.read()


def code(*parts):
    """Source text without comments."""
    return re.sub(r"/\*.*?\*/|//[^\n]*", "", read(*parts), flags=re.S)


class Sources(unittest.TestCase):
    def test_text_files_work_on_linux(self):
        for d in ("", "tools", "tests"):
            for n in os.listdir(os.path.join(ROOT, d)):
                if n.endswith((".c", ".h", ".sh", ".py", ".md")) or n == "Makefile":
                    text = read(d, n)
                    self.assertNotIn("\r", text, n)
                    self.assertFalse(text.startswith("\ufeff"), n)

    def test_probes_never_change_cpu_state(self):
        writes = (r"\b(wrmsr\w*|xsetbv|vmwrite|vmxon|vmxoff|vmclear|vmptrld|lidt|lgdt|lldt|ltr|"
                  r"lmsw|clts|invlpg|cli|sti|hlt|native_write_\w+|write_cr\d|cr4_set_bits\w*)\b"
                  r"|,\s*%%cr\d")
        for f in ("x86_state_probe.h", "x86_state_probe.c", "x86_state_probe_user.c"):
            self.assertIsNone(re.search(writes, code("tools", f)), f)

    def test_cpl0_reads_exist_only_in_the_module(self):
        for f in ("x86_state_probe.h", "x86_state_probe_user.c"):
            self.assertIsNone(re.search(r"%%cr|\brdmsr\b", code("tools", f)), f)
        self.assertIn("%%cr", code("tools", "x86_state_probe.c"))

    def test_readme_documents_every_field_and_reason(self):
        readme = read("README.md")
        names = {f for fields in vo.FIELDS.values() for f in fields}
        names |= set(vo.RDPMC_RAW) | set(vo.RDPMC_EVENT)
        # These are described once, for all MSRs.
        names = {re.sub(r"^(%s)\.(index|enumerated|value)$" % "|".join(vo.MSRS), r"<msr>.\2", n)
                 for n in names}
        names |= set(re.findall(r'reason = "(\w+)"', code("tools", "x86_state_probe.c") +
                                code("tools", "x86_state_probe_user.c")))
        names |= set(re.findall(r"missing=(\w+)", read("tools", "run-x86-state-probe.sh")))
        names |= set(re.findall(r'"((?:not_)?enumerated_\w+)"', code("tools", "x86_state_probe.h")))
        self.assertEqual([n for n in sorted(names) if f"`{n}`" not in readme], [])


@unittest.skipUnless(BASH, "bash not found")
class Runner(unittest.TestCase):
    def run_script(self, *args):
        return subprocess.run([BASH, RUNNER, *args], capture_output=True, text=True)

    def test_syntax(self):
        r = subprocess.run([BASH, "-n", RUNNER], capture_output=True, text=True)
        self.assertEqual((r.returncode, r.stderr), (0, ""))

    def test_help(self):
        r = self.run_script("--help")
        self.assertEqual(r.returncode, 0)
        self.assertIn("--user-only", r.stdout)

    def test_bad_arguments(self):
        for args in (["--cpu"], ["--cpu", "x"], ["--cpu", "-1"], ["--cpu", "08"], ["--nope"]):
            r = self.run_script(*args)
            self.assertEqual((r.returncode, r.stdout), (2, ""), args)

    def test_module_ownership_and_cleanup(self):
        # A private script copy uses local files and shell functions exclusively.
        runner = read("tools", "run-x86-state-probe.sh").replace(
            "proc_file=/proc/$module", "proc_file=$PWD/proc").replace(
            "EUID != 0", "0").replace('"$user_bin" --cpu', 'fake_collect --cpu')
        mocks = """
uname() { case $1 in -s) echo Linux;; -m) echo x86_64;; -r) echo test;; esac; }
insmod() { echo load >> calls; }
rmmod() { echo unload >> calls; return "$UNLOAD_RC"; }
fake_collect() { if (( $# > 2 )); then return "$READ_RC"; fi; }
"""
        for preloaded, read_rc, unload_rc, expected, cleanup in (
                (True, 0, 0, 0, "preexisting"), (False, 0, 0, 0, "unloaded"),
                (False, 0, 1, 4, "failed"), (False, 1, 0, 1, None),
                (False, 1, 1, 4, None), (True, 1, 0, 1, None)):
            with self.subTest(preloaded=preloaded, read=read_rc, unload=unload_rc), \
                    tempfile.TemporaryDirectory() as d:
                for name in ["x86_state_probe.ko"] + (["proc"] if preloaded else []):
                    open(os.path.join(d, name), "w").close()
                with open(os.path.join(d, "run.sh"), "w", newline="\n", encoding="utf-8") as f:
                    f.write(mocks + runner.replace("user_bin=$here/x86_state_probe_user", "user_bin=$BASH"))
                env = dict(os.environ, READ_RC=str(read_rc), UNLOAD_RC=str(unload_rc))
                r = subprocess.run([BASH, "run.sh", "--no-build"], cwd=d, env=env,
                                   capture_output=True, text=True)
                self.assertEqual(r.returncode, expected, r.stderr)
                if cleanup:
                    rec = json.loads(r.stdout)
                    self.assertEqual(rec["kernel_module.status"], "ok")
                    self.assertEqual(rec["kernel_module.cleanup"], cleanup)
                else:
                    self.assertEqual(r.stdout, "")
                calls = os.path.join(d, "calls")
                if preloaded:
                    self.assertFalse(os.path.exists(calls))
                else:
                    with open(calls, encoding="utf-8") as f:
                        self.assertEqual(f.read().splitlines(), ["load", "unload"])


@unittest.skipUnless(CC, "C compiler not found")
class SharedLogic(unittest.TestCase):
    """The shipped header, fed with outcomes this machine may not be able to produce."""

    @classmethod
    def setUpClass(cls):
        cls.dir = tempfile.TemporaryDirectory()
        cls.exe = os.path.join(cls.dir.name, "test_shared.exe")
        subprocess.run([CC, "-std=gnu11", "-Wall", "-Wextra", "-Werror", "-O2", "-o", cls.exe,
                        os.path.join(ROOT, "tests", "test_shared.c")], check=True)

    @classmethod
    def tearDownClass(cls):
        cls.dir.cleanup()

    def probe(self, rtm=0, arch_cap=0, tsx_ctrl=0, aborts=0, abort_eax=0, vmx=0,
              pmu=(0, 0, 0), fault=0):
        args = [rtm, arch_cap, tsx_ctrl, aborts, abort_eax, vmx, *pmu, fault]
        out = subprocess.run([self.exe, *map(str, args)], check=True, capture_output=True,
                             text=True).stdout
        problems, records = vo.validate_records(out.splitlines())
        self.assertEqual(problems, [])
        merged = {}
        for r in records:
            if r.get("rdpmc.target") != "gp0":
                merged.update(r)
        return merged

    def check(self, rec, **want):
        got = {k: rec[k.replace("__", ".")] for k in want}
        self.assertEqual(got, want)

    def test_rtm_assessment(self):
        for kw, status, commits, assessment, match in (
                (dict(rtm=1), "ok", 256, "enumerated_and_commits", True),
                (dict(rtm=1, aborts=999), "aborted", 0, "enumerated_but_always_aborts", False),
                (dict(rtm=1, fault=6), "fault", 0, "enumerated_but_faults", False),
                (dict(rtm=0), "ok", 256, "not_enumerated_but_commits", False),
                (dict(rtm=0, aborts=999), "aborted", 0, "not_enumerated_and_always_aborts", True),
                (dict(rtm=0, fault=6), "fault", 0, "not_enumerated_and_faults", True)):
            with self.subTest(assessment):
                self.check(self.probe(**kw), xbegin__status=status, xbegin__commits=commits,
                           rtm__assessment=assessment, rtm__cpuid_matches_execution=match)

    def test_occasional_aborts_are_counted_but_do_not_hide_commits(self):
        self.check(self.probe(rtm=1, aborts=3, abort_eax=8), xbegin__status="ok",
                   xbegin__attempts=256, xbegin__commits=253, xbegin__aborts=3,
                   xbegin__first_abort_eax="0x00000008", xend__status="ok")

    def test_tsx_ctrl_readback(self):
        self.check(self.probe(arch_cap=0x80, tsx_ctrl=3), ia32_tsx_ctrl__enumerated=True,
                   ia32_tsx_ctrl__rtm_disable=True, ia32_tsx_ctrl__tsx_cpuid_clear=True)
        self.check(self.probe(arch_cap=0, tsx_ctrl=0), ia32_tsx_ctrl__enumerated=False,
                   ia32_tsx_ctrl__rtm_disable=False)

    def test_vmread_flags(self):
        self.check(self.probe(vmx=0), vmread__status="ok", vmread__value="0x000000000000005a")
        self.check(self.probe(vmx=0x01), vmread__status="vmfail_invalid", vmread__value=None)
        self.check(self.probe(vmx=0x40), vmread__status="vmfail_valid", vmread__value=None)

    def test_pmu_decode(self):
        # Version 5: the ECX bitmap adds counter 3 to the two counted in EDX.
        self.check(self.probe(pmu=(0x07300805, 0x8, 0x0602)), pmu__version=5, pmu__gp_count=8,
                   pmu__gp_width=48, pmu__gp_value_mask="0x0000ffffffffffff", pmu__fixed_count=2,
                   pmu__fixed_width=48, pmu__fixed_counter_mask="0x0000000b")
        # Before version 5 ECX is reserved; before version 2 there are no fixed counters.
        self.check(self.probe(pmu=(0x07300402, 0x8, 0x0603)), pmu__fixed_counter_mask="0x00000007")
        self.check(self.probe(pmu=(0x07280201, 0x8, 0x0603)), pmu__gp_count=2,
                   pmu__fixed_count=None, pmu__fixed_counter_mask=None)
        self.check(self.probe(), pmu__version=0, pmu__gp_count=None)

    def test_counter_delta(self):
        self.check(self.probe(), rdpmc__first="0x0000007fffffffff",
                   rdpmc__second="0x00000080000007d9", rdpmc__delta=2010,
                   rdpmc__loop_instructions=2001)


class Validator(unittest.TestCase):
    """The validator has to notice damage, or a clean result means nothing."""

    RECORD = {"schema": vo.SCHEMA, "source": "user", "cpl": 3, "cpu": 0, "probe": "xgetbv",
              "cpuid.1.ecx.xsave": True, "cpuid.1.ecx.osxsave": True, "xgetbv.status": "ok",
              "xgetbv.fault": None, "xgetbv.vector": None, "xgetbv.signal": None,
              "xgetbv.reason": None, "xgetbv.ecx": "0x00000000", "xgetbv.eax": "0x00000007",
              "xgetbv.edx": "0x00000000"}

    def problems(self, **changes):
        rec = {**self.RECORD, **{k.replace("__", "."): v for k, v in changes.items()}}
        found, _ = vo.validate_records([json.dumps({k: v for k, v in rec.items() if v != "DROP"})])
        return found

    def test_accepts_good_record(self):
        self.assertEqual(self.problems(), [])
        self.assertEqual(self.problems(
            xgetbv__status="fault", xgetbv__fault="#UD", xgetbv__vector=6,
            xgetbv__signal="SIGILL", xgetbv__eax=None, xgetbv__edx=None), [])

    def test_rejects_damage(self):
        for changes in (dict(xgetbv__eax="DROP"), dict(xgetbv__eax="7"), dict(xgetbv__eax=None),
                        dict(xgetbv__status="fine"), dict(xgetbv__status="fault"),
                        dict(xgetbv__fault="#UD"), dict(extra=1), dict(cpl=0), dict(cpu=True),
                        dict(schema="other"), dict(probe="nope")):
            with self.subTest(changes):
                self.assertTrue(self.problems(**changes))

    def test_rejects_incomplete_runs(self):
        found, _ = vo.validate([json.dumps(self.RECORD), "{"])
        self.assertTrue(any("not a probe record" in p for p in found))
        self.assertTrue(any("incomplete run" in p for p in found))
        self.assertTrue(any("user records lack" in p for p in found))

    def test_complete_files(self):
        # Construct schema-valid synthetic measurements without executing a probe.
        def placeholder(kind):
            if kind.endswith("?"):
                return None
            if kind.startswith("h"):
                return "0x" + "0" * int(kind[1:])
            return {"s": "fixture", "u": 0, "b": False}[kind]

        user = []
        for name, fields in vo.FIELDS.items():
            if name == "kernel_module":
                continue
            user.append(dict(probe=name, **{k: placeholder(t) for k, t in fields.items()}))
        for target in ("gp0", "invalid", "fixed0", "fixed3", "event"):
            fields = vo.RDPMC_EVENT if target == "event" else vo.RDPMC_RAW
            rec = {k: placeholder(t) for k, t in fields.items()}
            rec.update({"probe": "rdpmc", "rdpmc.target": target})
            user.append(rec)
        for rec in user:
            rec.update(schema=vo.SCHEMA, source="user", cpl=3, cpu=0)
            if rec["probe"] == "pmu":
                rec["pmu.fixed_counter_mask"] = "0x00000009"
            if rec["probe"] == "xbegin":
                rec["rtm.cpuid_matches_execution"] = True
            for name in ([rec["probe"], "xend", "xend_outside"]
                         if rec["probe"] == "xbegin" else [rec["probe"]]):
                if name in vo.STATUSES:
                    rec.update({f"{name}.status": "fault", f"{name}.fault": "#UD",
                                f"{name}.vector": 6, f"{name}.signal": "SIGILL", f"{name}.reason": None})
        kernel = [dict({k: None if k.endswith(".signal") else v for k, v in rec.items()},
                       source="kernel", cpl=0) for rec in user]
        unavailable = {**RUNNER_OK, "kernel_module.status": "unavailable",
                       "kernel_module.reason": "not_root", "kernel_module.cleanup": "not_loaded"}

        def check(rows):
            return vo.validate(map(json.dumps, rows))[0]

        self.assertEqual(check(user + [unavailable]), [])
        self.assertEqual(check(user + kernel + [RUNNER_OK]), [])
        for records, message in (
                ([unavailable], "user records lack"),
                (kernel + [RUNNER_OK], "user records lack"),
                (user + [RUNNER_OK], "kernel records lack"),
                (user + kernel + [unavailable], "does not match"),
                (user + [unavailable, unavailable], "exactly one"),
                (user + [dict(unavailable, cpu=1)], "mixed CPU"),
                (user[:-2] + [user[-1], unavailable], "lack: rdpmc.fixed3"),
                (user + [user[-1], unavailable], "duplicate: rdpmc.event"),
                (user + [user[0], unavailable], "duplicate: meta"),
                (user + [{**unavailable, "kernel_module.status": "other"}], "invalid kernel_module.status"),
                (user + [{**unavailable, "kernel_module.cleanup": "unloaded"}], "invalid kernel_module.cleanup")):
            with self.subTest(message):
                self.assertIn(message, "\n".join(check(records)))


if __name__ == "__main__":
    unittest.main()
