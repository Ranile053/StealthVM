#!/usr/bin/env python3
# tests/mmio_applier_test.py -- StealthVM R23 ws2b
#
# Offline tests of scripts/host/mmio_emulation_applier.py. No KVM, libvirt or root:
#   Staged     rules staged by the real mmio_emulation_ctl.py, then damaged
#   Discovery  PID, name and fd lookup in a made-up /proc
#   Ioctls     the structure and the error handling, against FakeKernel
#   Commands   apply/remove/status with state, rollback and restart, against FakeKernel
#   Injection  the ptrace part, on ordinary child processes (x86_64 Linux only)
# FakeKernel answers the ioctls with tests/mmio_emulation_model.py. That is a model: only
# tests/live-host-mmio-applier.py on a patched kernel shows that the real one agrees.
#
# Run with `python3 -I`. Exit 0 pass, 1 failure; skipped tests are listed.
import contextlib
import errno
import fcntl
import importlib.util
import io
import json
import os
import platform
import random
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
CTL = os.path.join(ROOT, "scripts/host/mmio_emulation_ctl.py")


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


sys.dont_write_bytecode = True
ap = load("applier", os.path.join(ROOT, "scripts/host/mmio_emulation_applier.py"))
model = load("model", os.path.join(HERE, "mmio_emulation_model.py"))

A, B = bytes(range(16)), bytes(range(0x80, 0x88))
START = 4242                    # start time of the made-up QEMU


class Case(unittest.TestCase):
    def setUp(self):
        self.tmp = os.path.realpath(tempfile.mkdtemp(prefix="mmio-applier."))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        # The host above TMPDIR is outside the fixture. Still validate self.tmp
        # and every descendant, including the untrusted parent in Staged.
        self.patch(ap, "PATH_ROOT", os.path.dirname(self.tmp))
        self.iface = os.path.join(self.tmp, "iface")
        self.state = os.path.join(self.tmp, "state")
        self.a = self.rule(0x1000, 0x100, A)
        self.b = self.rule(0x2000, 0x40, B, "flags=repeat vfio_fd=9 bar=2 bar_offset=0x80")

    def rule(self, gpa, size, blob, more=""):
        path = os.path.join(self.tmp, "blob-%s" % blob.hex()[:16])
        with open(path, "wb") as f:
            f.write(blob)
        return "gpa=%d size=%d blob=%s %s" % (gpa, size, path, more)

    def stage(self, *rules, append=False):
        subprocess.run([sys.executable, "-I", CTL, "--interface-dir", self.iface, "apply"]
                       + ["--append"] * append + ["--rule=" + r for r in rules],
                       check=True, stdout=subprocess.DEVNULL)

    def stage_anew(self, *rules):
        """The control tool does not touch a damaged manifest, so start without one."""
        shutil.rmtree(self.iface, True)
        self.stage(*rules)

    def path(self, name):
        return os.path.join(self.iface, name)

    def edit(self, change, *names):
        """Change the parsed content of files and write them back."""
        for name in names:
            with open(self.path(name)) as f:
                value = json.load(f)
            change(value)
            with open(self.path(name), "w") as f:
                json.dump(value, f)

    def refused(self, code, text, call, *args):
        with self.assertRaises(ap.Fail) as caught:
            call(*args)
        self.assertEqual(caught.exception.code, code, caught.exception)
        self.assertIn(text, str(caught.exception))
        self.assertNotIn(A.hex(), str(caught.exception))

    def patch(self, target, name, value):
        self.addCleanup(setattr, target, name, getattr(target, name))
        setattr(target, name, value)


class Staged(Case):
    def setUp(self):
        super().setUp()
        self.stage(self.a, self.b)

    def bad(self, text):
        self.refused(ap.EX_INVALID, text, ap.load_staged, self.iface, 0)

    def test_good(self):
        rules, notes = ap.load_staged(self.iface, 0)
        for name in ("manifest.json", "rule-1.json", "rule-2.json"):
            self.assertEqual(os.stat(self.path(name)).st_mode & 0o777, 0o600)
        self.assertEqual([(r.gpa, r.size, r.blob, r.flags_mask, r.bar_index, r.bar_offset) for r in rules],
                         [(0x1000, 0x100, A, 0, 0xFFFFFFFF, 0), (0x2000, 0x40, B, 1, 2, 0x80)])
        self.assertEqual(len(notes), 1)
        self.assertIn("vfio_fd 9", notes[0])

    def test_empty_set_is_valid(self):
        self.stage()
        self.assertEqual(ap.load_staged(self.iface, 0), ([], []))

    def test_appended_rules_of_others_count(self):
        subprocess.run([sys.executable, "-I", CTL, "--interface-dir", self.iface, "register", "--gpa", "0x9000",
                        "--size", "8", "--blob", os.path.join(self.tmp, "blob-" + B.hex())],
                       check=True, stdout=subprocess.DEVNULL)
        self.assertEqual(len(ap.load_staged(self.iface, 0)[0]), 2)      # not in the manifest: not applied
        self.stage(self.rule(0x5000, 8, B), append=True)
        self.assertEqual(len(ap.load_staged(self.iface, 0)[0]), 4)

    def test_nothing_staged(self):
        os.unlink(self.path("manifest.json"))
        self.bad("nothing is staged")
        shutil.rmtree(self.iface)
        self.bad("nothing is staged")

    def test_bad_fields(self):
        def put(**fields):
            return lambda rule: rule.update(fields)
        for change, text in (
                (put(gpa=0x1004), "multiples of 8"), (put(size=20), "multiples of 8"),
                (put(size=0), "size"), (put(size=(16 << 20) + 8), "size"), (put(gpa=-8), "gpa"),
                (put(gpa=(1 << 64) - 8, size=16), "wraps"), (put(gpa="4096"), "gpa"), (put(gpa=True), "gpa"),
                (put(gpa=4096.0), "gpa"), (put(blob_len=15), "blob_hex"), (put(blob_len=0), "blob_len"),
                (put(blob_len=0x108), "blob_len"), (put(blob_sha256="0" * 64), "does not match"),
                (put(blob_sha256=None), "blob_sha256"), (put(blob_hex="ff" * 16), "does not match"),
                (put(blob_hex=A.hex(" ")), "blob_hex"), (put(blob_hex=A.hex().upper()), "blob_hex"),
                (put(blob_hex=B.hex() * 2), "does not match"),
                (put(flags_mask=1), "different things"), (put(flags_mask=4), "flags_mask"),
                (put(flags=["bogus"]), "unknown name"), (put(flags="repeat"), "unknown name"),
                (put(vfio_fd=-2), "vfio_fd"), (put(bar_index=1 << 32), "bar_index"),
                (put(bar_offset=-1), "bar_offset"), (lambda rule: rule.pop("size"), "size")):
            with self.subTest(text=text):
                self.stage_anew(self.a)
                self.edit(change, "rule-1.json")
                with open(self.path("rule-1.json")) as f:
                    rule = json.load(f)
                self.edit(lambda m: m.update(rules=[rule]), "manifest.json")    # both files agree
                self.bad(text)

    def test_bad_manifest(self):
        for change, text in (
                (lambda m: m.update(version="stealthvm-mmio-emu-2"), "version"),
                (lambda m: m.update(interface_dir="/elsewhere"), "another directory"),
                (lambda m: m.update(rule_count=3), "rule_count"), (lambda m: m.pop("rule_count"), "rule_count"),
                (lambda m: m.pop("managed"), "must be lists"), (lambda m: m.update(managed=[1, 2, 3]), "not listed"),
                (lambda m: m.update(managed=[1, 1]), "twice"),
                (lambda m: m.update(managed=[True]), "not listed"), (lambda m: m.update(rules={}), "must be lists"),
                (lambda m: m["rules"].__setitem__(0, 7), "not an object"),
                (lambda m: m["rules"][1].update(handle=1), "listed twice"),
                (lambda m: m["rules"][1].update(handle="../x"), "handle"),
                (lambda m: m["rules"][1].update(bdf="x"), "differs from")):
            with self.subTest(text=text):
                self.stage_anew(self.a, self.b)
                self.edit(change, "manifest.json")
                self.bad(text)

    def test_overlap(self):
        for name in ("rule-2.json", "manifest.json"):
            self.edit(lambda v: v.get("rules", [0, v])[1].update(gpa=0x10F8), name)
        self.bad("overlap at gpa 0x10f8")

    def test_rule_file_missing_or_changed(self):
        self.edit(lambda r: r.update(handle=True), "rule-1.json")
        self.bad("rule-1.json is missing or differs")
        self.stage_anew(self.a, self.b)
        os.unlink(self.path("rule-2.json"))
        self.bad("rule-2.json is missing or differs")
        self.stage_anew(self.a, self.b)
        self.edit(lambda r: r.update(created=1), "rule-1.json")
        self.bad("rule-1.json is missing or differs")

    def test_bad_json(self):
        for text in ("", "{", "[]", '{"a":1,"a":2}', "[" * 100000, "\xff"):
            with open(self.path("manifest.json"), "w", encoding="latin-1") as f:
                f.write(text)
            self.bad("manifest.json")

    def test_untrusted_files(self):
        os.chmod(self.path("rule-1.json"), 0o620)
        self.bad("can be written by group or others")
        os.chmod(self.path("rule-1.json"), 0o600)
        os.chmod(self.iface, 0o777)
        self.bad("can be written by group or others")
        os.chmod(self.iface, 0o1777)        # sticky helps the directory above, not this one
        self.bad("can be written by group or others")
        os.chmod(self.iface, 0o755)
        os.chmod(self.tmp, 0o777)
        self.bad("can be written by group or others")
        os.chmod(self.tmp, 0o700)
        self.patch(ap.os, "geteuid", lambda: os.getuid() + 1)
        if os.getuid() != 0:
            self.bad("not to root")

    def test_links_and_odd_files(self):
        os.rename(self.path("manifest.json"), self.path("real.json"))
        os.symlink("real.json", self.path("manifest.json"))
        self.bad("symlink")
        os.unlink(self.path("manifest.json"))
        os.mkfifo(self.path("manifest.json"))
        self.bad("not a regular file")
        os.symlink(self.iface, os.path.join(self.tmp, "link"))
        self.refused(ap.EX_INVALID, "symlink", ap.load_staged, os.path.join(self.tmp, "link"), 0)
        for path in ("iface", self.iface + "/", self.tmp + "/../x", "/" + self.iface):
            self.refused(ap.EX_INVALID, "not an absolute path", ap.load_staged, path, 0)

    def test_control_tool_is_working(self):
        with open(self.path(".lock"), "a+b") as f:
            fcntl.flock(f, fcntl.LOCK_EX)
            self.refused(ap.EX_BUSY, "locked", ap.load_staged, self.iface, 0.05)
        ap.load_staged(self.iface, 0)
        os.mkdir(self.path(".backup-test"))
        self.bad("unfinished staging")

    def test_unsafe_locks_and_hardlinks(self):
        os.unlink(self.path(".lock"))
        os.mkfifo(self.path(".lock"))
        self.bad(".lock is not a regular file")
        os.unlink(self.path(".lock"))
        os.link(self.path("rule-1.json"), self.path("also-1"))
        self.bad("single link")

    def test_same_limits_as_the_kernel_model(self):
        rnd = random.Random(1)
        pick = [0, 1, 7, 8, 16, 4096, 65536, 65544, 16 << 20, (16 << 20) + 8, (1 << 64) - 8, (1 << 64) - 16]
        accepted = 0
        for _ in range(4000):
            gpa, size, blob_len, flags = rnd.choice(pick), rnd.choice(pick), rnd.choice(pick), rnd.randrange(5)
            entry = dict(gpa=gpa, size=size, blob_len=blob_len, blob_sha256="0" * 64, flags_mask=flags,
                         bar_index=0, bar_offset=0)
            try:
                model.validate(gpa, size, blob_len, flags)
                want = True
            except ValueError:
                want = False
            try:
                ap.rule_numbers(entry, "x")
                got = True
            except ap.Fail:
                got = False
            self.assertEqual(got, want, entry)
            accepted += got
        self.assertGreater(accepted, 100)


class Proc(Case):
    """A made-up /proc and pidfile directory."""

    def setUp(self):
        super().setUp()
        self.proc, self.run = os.path.join(self.tmp, "proc"), os.path.join(self.tmp, "run")
        os.makedirs("%s/%d/ns" % (self.proc, os.getpid()))
        os.symlink(str(os.getpid()), self.proc + "/self")
        os.symlink("pid:[1]", self.proc + "/self/ns/pid")
        os.mkdir(self.run)
        with open(self.proc + "/boot_id", "w") as f:
            f.write("boot-1\n")
        self.patch(ap, "PROC", self.proc)
        self.patch(ap, "BOOT_ID", self.proc + "/boot_id")
        self.patch(ap, "PIDFILE_DIR", self.run)

    def process(self, pid, argv, fds=("socket:[1]", "/dev/kvm", "anon_inode:kvm-vcpu:0", "anon_inode:kvm-vm"),
                start=START, state="S", ns="pid:[1]", tgid=None, cgroup="0::/machine.slice/machine-qemu.scope"):
        d = "%s/%d" % (self.proc, pid)
        shutil.rmtree(d, True)
        os.makedirs(d + "/ns")
        os.mkdir(d + "/fd")
        if argv:
            exe = os.path.join(self.tmp, os.path.basename(argv[0]))
            with open(exe, "wb"):
                pass
            os.chmod(exe, 0o755)
            os.symlink(exe, d + "/exe")
        os.symlink(ns, d + "/ns/pid")
        for n, target in enumerate(fds):
            os.symlink(target, "%s/fd/%d" % (d, n + 9))         # so the sorting is by number
        for name, text in (("stat", "%d (q) S (x) %s 1 %s %d 0" % (pid, state, "0 " * 17, start)),
                           ("status", "Name:\tq\nTgid:\t%d\nPid:\t%d\n" % (tgid or pid, pid)),
                           ("cmdline", "".join(a + "\0" for a in argv)), ("cgroup", cgroup + "\n")):
            with open("%s/%s" % (d, name), "w") as f:
                f.write(text)

    def qemu(self, pid=77, name="guest=vm1,debug-threads=on", more=(), **kwargs):
        self.process(pid, ["/usr/bin/qemu-system-x86_64", "-name", name] + list(more), **kwargs)

    def pidfile(self, text, name="vm1"):
        with open("%s/%s.pid" % (self.run, name), "w") as f:
            f.write(text)


class Discovery(Proc):
    def no(self, text, name="vm1"):
        self.refused(ap.EX_TARGET, text, ap.resolve_domain, name)

    def test_pidfile(self):
        self.qemu()
        self.pidfile("77\n")
        self.assertEqual(ap.resolve_domain("vm1"), (77, START, "vm1"))

    def test_bad_pidfile(self):
        self.qemu()
        for text in ("", "0", "-1", "77 88", "7" * 40, "0x4d", "2147483648", "77" + " " * 32 + "1"):
            self.pidfile(text)
            self.no("does not hold a PID")
        self.pidfile("99")
        self.no("no process 99")
        self.qemu(78, "guest=vm10")
        self.pidfile("78")                  # reused PID; the real guest is not guessed at
        self.no("is stale")
        os.unlink(self.run + "/vm1.pid")
        os.symlink("elsewhere", self.run + "/vm1.pid")
        self.no("cannot read")

    def test_domain_requires_a_trusted_pidfile_and_real_executable(self):
        self.process(77, ["other", "-name", "guest=vm1"])
        self.no("is not running")
        self.pidfile("77")
        self.no("not a recognized QEMU")
        self.qemu()
        os.chmod(self.tmp + "/qemu-system-x86_64", 0o777)
        self.no("cannot verify")
        os.chmod(self.run + "/vm1.pid", 0o666)
        self.no("cannot trust")
        os.chmod(self.run + "/vm1.pid", 0o600)
        os.chmod(self.run, 0o777)
        self.no("cannot trust")

    def test_without_pidfile(self):
        self.no("is not running")
        self.qemu(78, "guest=vm10")
        self.qemu(79, "guest=xvm1")
        self.process(80, ["grep", "guest=vm1"])
        self.process(81, [])                # a kernel thread
        self.no("is not running")
        self.qemu()
        self.assertEqual(ap.resolve_domain("vm1").pid, 77)
        self.qemu(82, cgroup="0::/user.slice/user-1000.slice/session-1.scope")
        self.assertEqual(ap.resolve_domain("vm1").pid, 77)
        self.qemu(83)
        self.no("more than one process claims to be guest 'vm1': 77, 83")

    def test_names(self):
        for value, name in (("vm1", "vm1"), ("vm1,process=q", "vm1"), ("guest=vm1", "vm1"), ("debug-threads=on", None),
                            ("debug-threads=on,guest=a b", "a b"), ("guest=a,,b,x=y", "a,b"), ("guest=a=b", "a=b")):
            self.assertEqual(ap.qemu_name(["q", "-name", value]), name, value)
        self.assertIsNone(ap.qemu_name(["q", "-name"]))
        self.assertIsNone(ap.qemu_name([]))
        for name in ("", ".", "..", "a/b", "../x", "a\nb", "x" * 201):
            self.refused(ap.EX_USAGE, "domain name", ap.check_domain_name, name)

    def test_unsuitable_process(self):
        for kwargs, text in ((dict(state="Z"), "has exited"), (dict(ns="pid:[2]"), "PID namespace"),
                             (dict(tgid=70), "is a thread"),
                             (dict(more=["-object", '{"qom-type":"tdx-guest","id":"lsec0"}']), "TDX")):
            self.qemu(**kwargs)
            self.refused(ap.EX_TARGET, text, ap.check_process, 77)
        self.qemu(name="guest=tdx-guest")       # only a name
        self.assertEqual(ap.check_process(77).name, "tdx-guest")
        os.unlink(self.proc + "/self")
        os.symlink(str(os.getpid() + 1), self.proc + "/self")
        self.refused(ap.EX_TARGET, "procfs belongs to another PID namespace", ap.check_process, 77)

    def test_vm_fd(self):
        self.qemu()
        self.assertEqual(ap.find_vm_fd(77), 12)
        self.qemu(fds=("anon_inode:kvm-vcpu:0", "anon_inode:kvm-vm-stats", "/tmp/anon_inode:kvm-vm", "/dev/kvm"))
        self.refused(ap.EX_TARGET, "has no KVM VM fd", ap.find_vm_fd, 77)
        self.qemu(fds=("anon_inode:kvm-vm",) * 2)
        self.refused(ap.EX_TARGET, "more than one KVM VM fd", ap.find_vm_fd, 77)


class FakeKernel:
    """Stands in for Tracee: memory, and system calls answered by the model."""

    BASE, VM_FD, pid = 0x7F0000000000, 12, 77

    def __init__(self):
        self.registry, self.memory, self.calls, self.fds = model.Registry(), None, [], set()
        self.break_at = {}          # {"register": {call number: errno or exception}}

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        assert self.memory is None, "the mapping was left in QEMU"

    def read(self, address, length):
        return bytes(self.memory[address - self.BASE:][:length])

    def write(self, address, data):
        self.memory[address - self.BASE:address - self.BASE + len(data)] = data

    def syscall(self, nr, *args):
        if nr == 9:
            self.memory = bytearray(args[1])
            return self.BASE
        if nr == 11:
            self.memory = None
            return 0
        fd, request, arg = args
        if fd != self.VM_FD:
            return -errno.EINVAL
        if request == 0xAE03:
            return 1
        name = {0xC048AEF0: "register", 0x4048AEF1: "unregister", 0xC048AEF2: "get"}[request]
        self.calls.append(name)
        broken = self.break_at.get(name, {}).get(self.calls.count(name))
        if isinstance(broken, BaseException):
            self.break_at = {}
            raise broken
        if broken:
            return -broken
        gpa, size, addr, blob_len, bar_offset, vfio_fd, bar_index, flags, handle, r0, r1 = \
            model_struct.unpack(self.read(arg, 72))
        assert (r0, r1) == (0, 0)
        self.fds.add(vfio_fd)
        if name == "register":
            try:
                handle = self.registry.register(gpa, size, self.read(addr, blob_len), flags,
                                                vfio_fd=vfio_fd, bar_index=bar_index, bar_offset=bar_offset)
            except ValueError as e:
                return -errno.EEXIST if "overlaps" in str(e) else -errno.EINVAL
        elif handle == 0:
            return -errno.EINVAL
        elif name == "unregister":
            return 0 if self.registry.unregister(handle) else -errno.ENOENT
        else:
            rule = self.registry.get(handle)
            if rule is None:
                return -errno.ENOENT
            if addr and blob_len >= rule.blob_len:
                self.write(addr, rule.blob)
            gpa, size, blob_len, flags = rule.gpa, rule.size, rule.blob_len, rule.flags
            vfio_fd, bar_index, bar_offset = rule.vfio_fd, rule.bar_index, rule.bar_offset
        self.write(arg, model_struct.pack(gpa, size, addr, blob_len, bar_offset, vfio_fd, bar_index, flags, handle, 0, 0))
        return 0

    def served(self):
        return sorted((r.gpa, r.size, r.blob, r.flags) for r in self.registry.rules)


# Written out here too, so that a slip in the applier's own definition shows.
model_struct = __import__("struct").Struct("=QQQQQiIIIQQ")


class Ioctls(Case):
    def test_flag_combinations(self):
        for flags, mask in (("", 0), ("repeat", 1), ("write-passthrough", 2),
                            ("repeat,write-passthrough", 3)):
            with self.subTest(flags=flags):
                self.stage(self.rule(0x1000, 32, A, "flags=" + flags))
                rule = ap.load_staged(self.iface, 0)[0][0]
                with ap.KvmVm(FakeKernel(), 12) as vm:
                    stored = vm.get(vm.register(rule))
                self.assertEqual((stored.flags_mask, stored.blob, stored.vfio_fd), (mask, A, -1))

    def test_vfio_fd_is_never_passed_on(self):
        self.stage(self.a, self.b)
        kernel = FakeKernel()
        with ap.KvmVm(kernel, 12) as vm:
            for rule in ap.load_staged(self.iface, 0)[0]:
                vm.register(rule)
        self.assertEqual(kernel.fds, {-1})
        self.assertEqual([(r.vfio_fd, r.bar_index, r.bar_offset) for r in kernel.registry.rules],
                         [(-1, 0xFFFFFFFF, 0), (-1, 2, 0x80)])

    def test_wrong_fd_and_old_kernel(self):
        def enter(kernel, fd):
            with ap.KvmVm(kernel, fd):
                self.fail("entered")
        kernel = FakeKernel()
        self.refused(ap.EX_TARGET, "not a working KVM VM fd", enter, kernel, 11)        # a vCPU
        self.assertIsNone(kernel.memory)
        kernel.break_at = {"get": {1: errno.ENOTTY}}
        self.refused(ap.EX_UNSUPPORTED, "no KVM_*_MMIO_READ_EMU ioctls", enter, kernel, 12)
        self.assertIsNone(kernel.memory)
        kernel.syscall = lambda nr, *args: -errno.ENOMEM
        self.refused(ap.EX_REFUSED, "mmap in the QEMU process", enter, kernel, 12)

    def test_largest_blob(self):
        blob = random.Random(2).getrandbits(65536 * 8).to_bytes(65536, "little")
        self.stage(self.rule(0, 16 << 20, blob))
        rule = ap.load_staged(self.iface, 0)[0][0]
        with ap.KvmVm(FakeKernel(), 12) as vm:
            stored = vm.get(vm.register(rule))
        self.assertEqual((stored.blob, ap.identity(stored)), (blob, ap.identity(rule)))


class Commands(Proc):
    def setUp(self):
        super().setUp()
        self.kernel, self.attached = FakeKernel(), 0
        self.qemu()
        self.pidfile("77")

        def tracee(target, timeout):
            self.attached += 1
            return self.kernel
        self.patch(ap, "Tracee", tracee)
        self.real_require_root = ap.require_root
        self.patch(ap, "require_root", lambda: None)  # only FakeKernel is reachable
        self.stage(self.a, self.b)

    def go(self, command, *options, code=0, who=("--domain=vm1",)):
        """Run a command; return its output. No output may contain a blob."""
        self.kernel.calls.clear()
        out = io.StringIO()
        out.reconfigure = lambda **kwargs: None
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
            rc = ap.main(["--interface-dir", self.iface, "--state-dir", self.state, "--timeout", "0.05",
                          command, *who, *options])
        self.kernel.break_at = {}
        text = out.getvalue()
        self.assertEqual(rc, code, text)
        for blob in (A, B):
            self.assertNotIn(blob.hex(), text)
            for name in os.listdir(self.state) if os.path.isdir(self.state) else ():
                with open(os.path.join(self.state, name)) as f:
                    self.assertNotIn(blob.hex(), f.read())
        return text

    def note(self):
        with open(self.state + "/vm-77.json") as f:
            return json.load(f)

    BOTH = [(0x1000, 0x100, A, 0), (0x2000, 0x40, B, 1)]

    def test_root_required_before_guest_or_state_changes(self):
        self.patch(ap, "require_root", self.real_require_root)
        self.patch(ap.os, "geteuid", lambda: 12345)
        for command in ("apply", "remove", "cleanup"):
            self.assertIn("run as root", self.go(command, code=4, who=() if command == "cleanup" else ("--pid=77",)))
        self.assertIn("run as root", self.go("status", "--verify", code=4))
        self.assertEqual((self.attached, os.path.exists(self.state)), (0, False))

    def test_apply_is_idempotent(self):
        self.assertIn("0 kept, 2 registered, 0 unregistered", self.go("apply"))
        self.assertEqual(self.kernel.served(), self.BOTH)
        self.assertEqual((os.stat(self.state).st_mode & 0o777, os.stat(self.state + "/vm-77.json").st_mode & 0o777),
                         (0o700, 0o600))
        self.assertEqual((self.note()["interrupted"], self.note()["domain"]), (False, "vm1"))
        for who in (("--domain=vm1",), ("--pid=77",)):          # both ways reach the same state
            self.assertIn("2 kept, 0 registered, 0 unregistered", self.go("apply", who=who))
            self.assertNotIn("register", self.kernel.calls)
        self.go("status")
        self.go("status", "--verify")

    def test_changed_rules(self):
        self.go("apply")
        self.stage(self.rule(0x1080, 0x100, B), self.b)         # overlaps the old rule
        self.assertIn("NOT in sync", self.go("status", code=8))
        self.assertIn("1 kept, 1 registered, 1 unregistered", self.go("apply"))
        self.assertEqual(self.kernel.served(), [(0x1080, 0x100, B, 0), (0x2000, 0x40, B, 1)])
        self.stage()
        self.assertIn("0 kept, 0 registered, 2 unregistered", self.go("apply"))
        self.assertEqual(self.kernel.served(), [])

    def test_lost_or_damaged_state(self):
        self.go("apply")
        for damage in ("", "{}", '{"version": 1}', None):
            if damage is None:
                shutil.rmtree(self.state)
            else:
                with open(self.state + "/vm-77.json", "w") as f:
                    f.write(damage)
            self.assertIn("2 kept, 0 registered", self.go("apply"))
        self.assertEqual(len(self.kernel.registry.rules), 2)

    def test_killed_half_way(self):
        self.kernel.break_at = {"register": {2: KeyboardInterrupt()}}
        with self.assertRaises(KeyboardInterrupt):
            self.go("apply")
        self.assertEqual((len(self.kernel.registry.rules), self.note()["interrupted"]), (1, True))
        self.assertIn("interrupted", self.go("status", code=8))
        self.assertIn("1 kept, 1 registered", self.go("apply"))
        self.assertEqual((self.kernel.served(), self.note()["interrupted"]), (self.BOTH, False))

    def test_uncertain_register_does_not_claim_rollback(self):
        # A registration can succeed and still lose the output handle.
        register = self.kernel.registry.register
        def lost_handle(*args, **kwargs):
            register(*args, **kwargs)
            return 0
        self.kernel.registry.register = lost_handle
        self.assertIn("usable handle", self.go("apply", code=7))
        self.assertTrue(self.note()["interrupted"])
        self.assertEqual(len(self.kernel.registry.rules), 1)
        self.kernel.registry.register = register
        self.assertIn("1 kept, 1 registered", self.go("apply"))
        self.assertEqual(self.kernel.served(), self.BOTH)
        self.go("remove")
        self.kernel.break_at = {"register": {1: errno.EFAULT}}
        self.assertIn("may have succeeded", self.go("apply", code=7))
        self.assertTrue(self.note()["interrupted"])

    def test_bounded_recovery(self):
        self.go("apply")
        state = self.note()
        state["interrupted"] = True
        state["rules"][1]["handle"] = ap.U32_MAX
        with open(self.state + "/vm-77.json", "w") as f:
            json.dump(state, f)
        self.assertIn("2 kept, 0 registered", self.go("apply"))
        self.assertLessEqual(self.kernel.calls.count("get"), ap.SCAN_HANDLES + 2)
        self.assertEqual([r["handle"] for r in self.note()["rules"]], [1, 2])

    def test_interrupted_removal_of_old_rules(self):
        self.go("apply")
        self.stage(self.rule(0x7000, 8, B))
        self.kernel.break_at = {"register": {1: KeyboardInterrupt()}}
        with self.assertRaises(KeyboardInterrupt):
            self.go("apply")
        self.go("remove")
        self.assertEqual(self.kernel.served(), [])

    def test_vm_restart(self):
        self.go("apply")
        self.kernel = FakeKernel()
        self.kernel.registry.register(0x1000, 8, b"foreign!")       # handle 1 is somebody else's now
        self.qemu(start=START + 1)                                  # the same PID, another process
        self.assertIn("missing", self.go("status", code=8))
        self.assertIn("the guest has the rules it had before", self.go("apply", code=4))
        self.kernel.registry.unregister(1)
        self.assertIn("2 registered", self.go("apply"))
        self.assertEqual(self.note()["start_time"], START + 1)

    def test_new_vm_in_the_same_process(self):
        self.go("apply")
        self.kernel = FakeKernel()
        self.assertIn("0 kept, 2 registered", self.go("apply"))
        self.assertEqual(self.kernel.served(), self.BOTH)

    def test_host_reboot(self):
        self.go("apply")
        self.kernel = FakeKernel()
        with open(self.proc + "/boot_id", "w") as f:
            f.write("boot-2\n")
        self.assertIn("2 registered", self.go("apply"))

    def test_failure_is_rolled_back(self):
        self.go("apply")
        self.stage(self.rule(0x1000, 8, B), self.rule(0x3000, 8, B), self.b)
        for number in (1, 2):
            for problem in (errno.ENOMEM, errno.ENOSPC, errno.EINVAL):
                self.kernel.break_at = {"register": {number: problem}}
                self.assertIn("the guest has the rules it had before", self.go("apply", code=4))
                self.assertEqual(self.kernel.served(), self.BOTH)
                self.assertFalse(self.note()["interrupted"])
        self.kernel.break_at = {"unregister": {1: errno.EIO}}
        self.go("apply", code=4)
        self.assertEqual(self.kernel.served(), self.BOTH)
        self.assertIn("1 kept, 2 registered, 1 unregistered", self.go("apply"))

    def test_failed_rollback_is_not_hidden(self):
        self.go("apply")
        self.stage(self.rule(0x1000, 8, B), self.b)
        self.kernel.break_at = {"register": {1: errno.ENOMEM, 2: errno.ENOMEM}}
        self.assertIn("only some of its rules", self.go("apply", code=7))
        self.assertTrue(self.note()["interrupted"])
        self.assertIn("1 kept, 1 registered", self.go("apply"))

    def test_kernel_stores_something_else(self):
        real = self.kernel.registry.register
        self.kernel.registry.register = lambda gpa, size, blob, flags, **more: real(gpa, size, bytes(len(blob)), flags, **more)
        self.assertIn("does not hold the rule", self.go("apply", code=4))
        self.assertEqual(self.kernel.served(), [])

    def test_foreign_rules(self):
        foreign = self.kernel.registry.register(0x1080, 8, b"\x07" * 8)
        self.assertIn("did not register", self.go("apply", code=4))
        self.assertEqual(len(self.kernel.registry.rules), 1)
        self.stage(self.b)
        shutil.rmtree(self.state)                           # so that the handles are scanned
        self.assertIn("handle %d is not ours" % foreign, self.go("apply"))
        self.assertIn("0 kept, 0 registered, 1 unregistered", self.go("remove"))
        self.assertEqual(len(self.kernel.registry.rules), 1)
        self.go("remove", "--all")
        self.assertEqual(self.kernel.registry.rules, [])

    def test_identical_rule_with_a_real_device_fd_is_foreign(self):
        self.stage(self.a)
        self.kernel.registry.register(0x1000, 0x100, A, vfio_fd=9, bar_index=ap.U32_MAX)
        self.go("apply", code=4)
        self.go("remove")
        self.assertEqual([(r.vfio_fd, r.blob) for r in self.kernel.registry.rules], [(9, A)])

    def test_identity_change_before_ioctl(self):
        def replaced(target, timeout):
            self.qemu(start=START + 1)
            return self.kernel
        self.patch(ap, "Tracee", replaced)
        self.assertIn("identity or fd changed", self.go("apply", code=3))
        self.assertFalse(self.kernel.calls)

    def test_state_cannot_be_written(self):
        real, count = ap.StateDir.save, []

        def save(*args):
            count.append(1)
            if len(count) in fail:
                raise OSError(errno.ENOSPC, "No space left on device")
            return real(*args)
        self.patch(ap.StateDir, "save", save)
        fail = {1}
        self.go("apply", code=1)
        self.assertEqual(self.kernel.served(), [])          # nothing was changed yet
        count.clear()
        fail = {2}
        self.assertIn("the state could not be written", self.go("apply", code=7))
        self.assertEqual(self.kernel.served(), self.BOTH)
        fail = set()
        self.assertIn("2 kept, 0 registered", self.go("apply"))

    def test_qemu_exits_meanwhile(self):
        self.kernel.break_at = {"register": {1: ap.TargetGone()}}
        self.assertIn("QEMU exited", self.go("apply", code=3))
        shutil.rmtree(self.proc + "/77")
        self.assertIn("no process 77", self.go("apply", code=3))
        self.assertIn("deleted the state of 1", self.go("cleanup", who=()))
        self.assertEqual(os.listdir(self.state), [".lock"])

    def test_cleanup_keeps_live_state(self):
        self.go("apply")
        self.assertIn("deleted the state of 0", self.go("cleanup", who=()))
        self.qemu(start=START + 1)
        self.assertIn("deleted the state of 1", self.go("cleanup", who=()))
        shutil.rmtree(self.state)
        self.go("cleanup", who=())
        self.assertFalse(os.path.exists(self.state))

    def test_dry_run_and_status_change_nothing(self):
        self.assertIn("would register gpa=0x1000", self.go("apply", "--dry-run"))
        self.go("status", code=8)
        self.assertEqual((self.attached, os.path.exists(self.state)), (0, False))
        self.go("apply")
        self.stage(self.b)
        self.assertIn("would unregister gpa=0x1000", self.go("apply", "--dry-run"))
        self.assertIn("would unregister gpa=0x1000", self.go("remove", "--dry-run"))
        self.assertEqual((self.attached, self.kernel.served()), (1, self.BOTH))

    def test_invalid_rules_never_reach_qemu(self):
        self.edit(lambda r: r.update(created=1), "rule-1.json")
        self.go("apply", code=1)
        self.assertEqual(self.attached, 0)
        self.assertIn("staged rules cannot be used", self.go("status", code=8))
        self.go("check", who=(), code=1)

    def test_nothing_to_do_does_not_attach(self):
        self.stage()
        self.assertIn("nothing to do", self.go("apply"))
        self.assertIn("nothing to do", self.go("remove"))
        self.assertEqual(self.attached, 0)

    def test_busy_state(self):
        self.go("apply")
        with open(self.state + "/.lock") as f:
            fcntl.flock(f, fcntl.LOCK_EX)
            self.go("apply", code=6)

    def test_untrusted_state_directory(self):
        os.mkdir(self.tmp + "/real")
        os.symlink("real", self.state)
        self.go("apply", code=1)
        self.assertEqual(self.attached, 0)

    def test_state_parent_symlink_and_existing_modes(self):
        real = self.tmp + "/real"
        os.mkdir(real, 0o755)
        os.chmod(real, 0o755)
        os.symlink(real, self.tmp + "/link")
        self.state = self.tmp + "/link/nested/state"
        self.assertIn("symlink", self.go("apply", code=1))
        self.assertEqual(os.listdir(real), [])
        self.state = real
        self.assertIn("0700", self.go("apply", code=1))
        self.assertEqual(os.stat(real).st_mode & 0o777, 0o755)
        self.assertEqual(self.attached, 0)
        os.chmod(real, 0o700)
        self.go("apply")
        os.chmod(real + "/vm-77.json", 0o644)
        self.assertIn("0600", self.go("apply", code=1))
        self.assertEqual(self.attached, 1)

    def test_cleanup_keeps_unrelated_files_and_inaccessible_live_state(self):
        self.go("apply")
        with open(self.state + "/.tmp-unrelated", "w") as f:
            f.write("owned by somebody else")
        with open(self.proc + "/77/stat", "w") as f:
            f.write("truncated")
        self.assertIn("deleted the state of 0", self.go("cleanup", who=()))
        self.assertTrue(os.path.isfile(self.state + "/.tmp-unrelated"))
        self.assertEqual(self.note()["start_time"], START)

    def test_status_json(self):
        self.go("apply")
        value = json.loads(self.go("status", "--json"))
        self.assertEqual((value["in_sync"], value["pid"], len(value["applied"])), (True, 77, 2))

    def test_usage(self):
        for argv in ([], ["apply"], ["apply", "--domain", "x", "--pid", "1"], ["bogus"]):
            with self.assertRaises(SystemExit) as caught, contextlib.redirect_stderr(io.StringIO()):
                ap.build_parser().parse_args(argv)
            self.assertEqual(caught.exception.code, 2)
        self.go("apply", code=2, who=("--domain=../vm1",))
        self.go("apply", code=2, who=("--pid=-5",))


def ptrace_problem():
    if platform.machine() != "x86_64" or not sys.platform.startswith("linux"):
        return "not x86_64 Linux"
    child = subprocess.Popen([sys.executable, "-c", "input()"], stdin=subprocess.PIPE)
    try:
        time.sleep(0.2)
        with ap.Tracee(ap.Target(child.pid, ap.process_start_time(child.pid), None), 5):
            return None
    except ap.Fail as e:
        return str(e)
    finally:
        child.communicate(b"\n")


@unittest.skipIf(PROBLEM := ptrace_problem(), "ptrace of a child is not possible here: %s" % PROBLEM)
class Injection(unittest.TestCase):
    def child(self, code):
        c = subprocess.Popen([sys.executable, "-c", "print('up', flush=True)\n" + code], stdin=subprocess.PIPE,
                             stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        self.addCleanup(lambda: (c.poll() is None and c.kill(), c.communicate()))
        self.assertEqual(c.stdout.readline(), "up\n")
        time.sleep(0.1)
        return c

    def tracee(self, c, timeout=5):
        return ap.Tracee(ap.Target(c.pid, ap.process_start_time(c.pid), None), timeout)

    def use(self, c, rounds=20, timeout=5):
        """Run harmless system calls in the child, as KvmVm would."""
        for _ in range(rounds):
            with self.tracee(c, timeout) as t:
                self.assertEqual(t.syscall(39), c.pid)                          # getpid
                area = t.syscall(ap.SYS_MMAP, 0, 8192, 3, 0x22, -1, 0)
                self.assertGreater(area, 0)
                t.write(area, b"x" * 8192)
                self.assertEqual(t.read(area, 8192), b"x" * 8192)
                self.assertEqual(t.syscall(ap.SYS_IOCTL, 9999, 0, 0), -errno.EBADF)
                self.assertEqual(t.syscall(ap.SYS_MUNMAP, area, 8192), 0)

    def finish(self, c, want, text=""):
        out = c.communicate(text, timeout=20)[0]
        self.assertEqual((out.strip(), c.returncode), (want, 0))

    def test_interrupted_calls_go_on(self):
        timed = "import select,time,sys\nt=time.monotonic()\n%s\nprint(0.95 < time.monotonic()-t < 3)"
        children = [self.child(timed % call) for call in (
            "time.sleep(1)",                                                    # restarted by restart_syscall
            "p=select.poll(); p.register(0); p.unregister(0); p.poll(1000)")]
        reader = self.child("print(repr(input()))")                             # read: ERESTARTSYS
        for c in children + [reader]:
            self.use(c)
        for c in children:
            self.finish(c, "True")
        self.finish(reader, "'hello'", "hello\n")

    def test_masked_poll_and_signals(self):
        """ppoll() with a mask, like QEMU's main loop, and a signal that arrives while we work."""
        c = self.child("import signal\nseen=[]\n"
                       "signal.signal(signal.SIGUSR1, lambda *a: seen.append(1))\n"
                       "signal.pthread_sigmask(signal.SIG_BLOCK, [signal.SIGUSR2])\n"
                       "print('ready', flush=True)\ninput()\n"
                       "print(len(seen), signal.pthread_sigmask(signal.SIG_BLOCK, []) == {signal.SIGUSR2})")
        self.assertEqual(c.stdout.readline(), "ready\n")
        time.sleep(0.1)
        with self.tracee(c) as t:
            os.kill(c.pid, signal.SIGUSR1)
            self.assertEqual(t.syscall(39), c.pid)
        time.sleep(0.1)
        self.finish(c, "1 True", "\n")

    def test_signal_storm(self):
        # The timer measures signal delivery, not how quickly the parent can do
        # 100 rounds. Keep the child alive until all of them have finished.
        c = self.child("import signal,time\nn=[0]\ndef f(*a): n[0]+=1\nsignal.signal(signal.SIGALRM, f)\n"
                       "before=signal.pthread_sigmask(signal.SIG_BLOCK, [])\n"
                       "signal.setitimer(signal.ITIMER_REAL, .001, .001)\nt=time.monotonic()\n"
                       "while time.monotonic()-t < 1.5: time.sleep(.01)\n"
                       "signal.setitimer(signal.ITIMER_REAL, 0)\nprint('settled',flush=True)\ninput()\n"
                       "print(n[0] > 100, signal.pthread_sigmask(signal.SIG_BLOCK, []) == before)")
        # A stream of signals can prevent a safe stop. EX_BUSY is valid only
        # during the storm, with no leftover tracer. All 100 rounds still have
        # to succeed and the child must both deliver signals and exit normally.
        try:
            self.use(c, 100, timeout=0.3)
        except ap.Fail as e:
            self.assertEqual(e.code, ap.EX_BUSY, e)
            self.assertRegex(ap.proc_read(c.pid, "status"), rb"(?m)^TracerPid:\s+0$")
            self.assertFalse(select.select([c.stdout], [], [], 0)[0], "busy after timer stopped")
            self.assertTrue(select.select([c.stdout], [], [], 5)[0], "child did not resume")
            self.use(c, 100)
        self.assertEqual(c.stdout.readline(), "settled\n")
        self.finish(c, "True True", "\n")

    def test_registers_come_back(self):
        c = self.child("input()")
        with self.tracee(c) as t:
            before = bytes(t.saved)
            t.syscall(39)
        with self.tracee(c) as t:
            self.assertEqual(bytes(t.saved), before)
        self.finish(c, "", "\n")

    def test_no_system_call_in_sight(self):
        c = self.child("import time\nt=time.monotonic()\nwhile time.monotonic()-t < 1.5: pass\nprint('done')")
        started = time.monotonic()
        with self.assertRaises(ap.Fail) as caught:
            self.tracee(c, 0.3).__enter__()
        self.assertEqual(caught.exception.code, ap.EX_BUSY)
        self.assertLess(time.monotonic() - started, 1.2)
        self.finish(c, "done")

    def test_suspended_process(self):
        c = self.child("input()\nprint('on')")
        os.kill(c.pid, signal.SIGSTOP)
        pid, status = os.waitpid(c.pid, os.WUNTRACED)
        self.assertEqual(pid, c.pid)
        self.assertTrue(os.WIFSTOPPED(status))
        self.assertEqual(os.WSTOPSIG(status), signal.SIGSTOP)
        tracee = self.tracee(c)
        tracee._attach = lambda: self.fail("tried to attach to an already stopped child")
        with self.assertRaises(ap.Fail) as caught:
            tracee.__enter__()
        self.assertEqual(caught.exception.code, ap.EX_BUSY)
        with open("/proc/%d/stat" % c.pid) as f:
            self.assertEqual(f.read().rpartition(")")[2].split()[0], "T")       # still suspended
        os.kill(c.pid, signal.SIGCONT)
        self.finish(c, "on", "\n")

    def test_killed_while_attached(self):
        c = self.child("input()")
        with self.assertRaises(ap.TargetGone):
            with self.tracee(c) as t:
                os.kill(c.pid, signal.SIGKILL)
                time.sleep(0.1)
                t.syscall(39)

    def test_other_process_under_the_pid(self):
        c = self.child("input()\nprint('on')")
        with self.assertRaises(ap.TargetGone):
            ap.Tracee(ap.Target(c.pid, 1, None), 5).__enter__()
        self.finish(c, "on", "\n")

    def test_refused_attach(self):
        # A process cannot trace itself; a debugger that is already there gives the same EPERM.
        with self.assertRaises(ap.Fail) as caught:
            ap.Tracee(ap.Target(os.getpid(), ap.process_start_time(os.getpid()), None), 1).__enter__()
        self.assertEqual(caught.exception.code, ap.EX_REFUSED)
        self.assertEqual(signal.pthread_sigmask(signal.SIG_BLOCK, []), set())


if __name__ == "__main__":
    unittest.main()
