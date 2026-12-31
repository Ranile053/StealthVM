#!/usr/bin/env python3
# tests/live-host-mmio-applier.py -- StealthVM R23 ws2b
#
# Live test of scripts/host/mmio_emulation_applier.py: needs /dev/kvm on a kernel with
# patches/kvm/host-mmio-read-emulation.patch and CONFIG_KVM_VFIO_MMIO_EMU=y,
# x86_64, and root with permission to trace the fixture VMM. Run this separately
# from the offline gates.
#
#   sudo python3 -I tests/live-host-mmio-applier.py [--part guest|qemu] [--qemu PATH]
#
# It starts a tiny KVM VMM of its own (this file with "-name guest=..."), whose guest
# keeps reading 256 bytes of MMIO, and lets the applier work on that process. What the
# guest reads, and how many reads still reach the VMM, shows whether the rules are
# there. With --qemu, or if qemu-system-x86_64 is on PATH, the applier also works on a
# real QEMU process without a guest. No other VM or VFIO device is touched.
#
# Exit codes: 0 pass, 1 failure, 77 skipped (no patched kernel here: NOT a pass).
import argparse
import ctypes
import fcntl
import json
import mmap
import os
import select
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CTL = os.path.join(ROOT, "scripts/host/mmio_emulation_ctl.py")
APPLIER = os.path.join(ROOT, "scripts/host/mmio_emulation_applier.py")

KVM_CREATE_VM, KVM_GET_VCPU_MMAP_SIZE, KVM_CREATE_VCPU, KVM_RUN = 0xAE01, 0xAE04, 0xAE41, 0xAE80
KVM_SET_USER_MEMORY_REGION = 0x4020AE46
KVM_GET_REGS, KVM_SET_REGS = 0x8090AE81, 0x4090AE82
KVM_GET_SREGS, KVM_SET_SREGS = 0x8138AE83, 0x4138AE84
EXIT_IO, EXIT_HLT, EXIT_MMIO = 2, 5, 6
REGISTER, GET = 0xC048AEF0, 0xC048AEF2
EMU = struct.Struct("<5Qi3I2Q")

BASE, WINDOW = 0xD0000, 256         # no memory there, so every access is MMIO
STOCK = 0xEE                        # what the VMM answers when a read reaches it


# ── the VMM ─────────────────────────────────────────────────────────────────

class Vmm:
    # 16-bit code: read WINDOW bytes at BASE as dwords, send each to port 0x10, write
    # one dword to BASE, halt.
    CODE = bytes.fromhex("b800d0 8ed8 31f6 668b04 66e710 83c604 81fe0001 72f1 66a30000 f4")

    def __init__(self):
        self.kvm = os.open("/dev/kvm", os.O_RDWR | os.O_CLOEXEC)
        self.vm = fcntl.ioctl(self.kvm, KVM_CREATE_VM, 0)
        self.ram = mmap.mmap(-1, 0x10000)
        self.ram[0x1000:0x1000 + len(self.CODE)] = self.CODE
        address = ctypes.addressof(ctypes.c_char.from_buffer(self.ram))
        fcntl.ioctl(self.vm, KVM_SET_USER_MEMORY_REGION, struct.pack("<IIQQQ", 0, 0, 0, 0x10000, address))
        self.vcpu = fcntl.ioctl(self.vm, KVM_CREATE_VCPU, 0)
        self.run = mmap.mmap(self.vcpu, fcntl.ioctl(self.kvm, KVM_GET_VCPU_MMAP_SIZE, 0))
        sregs = bytearray(312)
        fcntl.ioctl(self.vcpu, KVM_GET_SREGS, sregs)
        struct.pack_into("<QIH", sregs, 0, 0, 0xFFFF, 0)       # CS: base, limit, selector
        fcntl.ioctl(self.vcpu, KVM_SET_SREGS, sregs)
        self.passes, self.last, self.error = 0, None, None
        self.condition = threading.Condition()

    def one_pass(self):
        """Let the guest read the window once."""
        regs = bytearray(144)
        struct.pack_into("<Q", regs, 16 * 8, 0x1000)            # rip
        struct.pack_into("<Q", regs, 17 * 8, 2)                 # rflags
        fcntl.ioctl(self.vcpu, KVM_SET_REGS, regs)
        data, reads, writes = b"", 0, 0
        while True:
            try:
                fcntl.ioctl(self.vcpu, KVM_RUN, 0)
            except InterruptedError:
                continue
            reason = struct.unpack_from("<I", self.run, 8)[0]
            if reason == EXIT_IO:
                offset = struct.unpack_from("<Q", self.run, 40)[0]
                data += self.run[offset:offset + 4]
            elif reason == EXIT_MMIO:
                length, is_write = struct.unpack_from("<IB", self.run, 48)
                if is_write:
                    writes += 1
                else:
                    reads += 1
                    self.run[40:40 + length] = bytes([STOCK]) * length
            elif reason == EXIT_HLT:
                return {"data": data.hex(), "reads": reads, "writes": writes}
            else:
                raise RuntimeError("KVM exit reason %d" % reason)

    def vcpu_loop(self):
        try:
            while True:
                result = self.one_pass()
                with self.condition:
                    self.passes, self.last = self.passes + 1, result
                    self.condition.notify_all()
        except Exception as e:
            with self.condition:
                self.error = repr(e)
                self.condition.notify_all()

    def sample(self):
        """Return a pass that began after this call."""
        with self.condition:
            want = self.passes + 2
            self.condition.wait_for(lambda: self.error or self.passes >= want, 60)
            return self.last if not self.error else {"error": self.error}

    def foreign(self, gpa):
        """Register a rule that the applier knows nothing about."""
        blob = ctypes.create_string_buffer(b"\x77" * 8, 8)
        arg = bytearray(EMU.pack(gpa, 8, ctypes.addressof(blob), 8, 0, -1, 0, 0, 0, 0, 0))
        fcntl.ioctl(self.vm, REGISTER, arg)
        return {"handle": EMU.unpack(arg)[8]}

    def serve(self):
        threading.Thread(target=self.vcpu_loop, daemon=True).start()
        poll = select.poll()
        poll.register(0, select.POLLIN)
        print(json.dumps({"ready": True}), flush=True)
        while True:
            poll.poll()                                        # like QEMU's main loop
            line = os.read(0, 4096).decode().split()
            if not line:
                return
            answer = self.sample() if line[0] == "sample" else self.foreign(int(line[1], 0))
            print(json.dumps(answer), flush=True)


# ── the test ────────────────────────────────────────────────────────────────

passed = failed = 0


def check(label, good, detail=""):
    global passed, failed
    passed, failed = passed + bool(good), failed + (not good)
    print("%s - %s%s" % ("ok  " if good else "FAIL", label, "" if good else "  (%s)" % (detail,)), flush=True)


def skip(why):
    print("SKIP: %s. Nothing was verified; this is not a pass." % why, file=sys.stderr)
    sys.exit(77)


class Bench:
    def __init__(self, tmp):
        os.mkdir(tmp)
        self.iface, self.state = os.path.join(tmp, "iface"), os.path.join(tmp, "state")
        self.tmp, self.out = tmp, ""

    def blob(self, name, data):
        path = os.path.join(self.tmp, name)
        with open(path, "wb") as f:
            f.write(data)
        return path

    def stage(self, *rules):
        subprocess.run([sys.executable, "-I", CTL, "--interface-dir", self.iface, "apply"]
                       + ["--rule=" + r for r in rules], check=True, stdout=subprocess.DEVNULL)

    def applier(self, command, pid=None, *options):
        who = [] if pid is None else ["--pid", str(pid)]
        r = subprocess.run([sys.executable, "-I", APPLIER, "--interface-dir", self.iface,
                            "--state-dir", self.state, command] + who + list(options),
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=120)
        self.out = r.stdout
        return r.returncode


def expected(*pieces):
    data = bytearray([STOCK] * WINDOW)
    for offset, piece in pieces:
        data[offset:offset + len(piece)] = piece
    return bytes(data)


def errno_in_this_process(pid):
    """Duplicate the VM fd of another process and use it here; return the errno."""
    libc = ctypes.CDLL(None, use_errno=True)
    pidfd = os.pidfd_open(pid)
    for name in os.listdir("/proc/%d/fd" % pid):
        if os.readlink("/proc/%d/fd/%s" % (pid, name)) == "anon_inode:kvm-vm":
            fd = libc.syscall(438, pidfd, int(name), 0)         # pidfd_getfd
            if fd < 0:
                return "pidfd_getfd: errno %d" % ctypes.get_errno()
            try:
                fcntl.ioctl(fd, 0xAE03, 3)                      # KVM_CHECK_EXTENSION
                return 0
            except OSError as e:
                return e.errno
            finally:
                os.close(fd)
    return "no VM fd"


def test_guest(bench):
    vmm = subprocess.Popen([sys.executable, "-I", os.path.abspath(__file__), "-name", "guest=mmio-live,debug-threads=on"],
                           stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)

    def ask(line):
        vmm.stdin.write(line + "\n")
        vmm.stdin.flush()
        return json.loads(vmm.stdout.readline())

    def guest(label, want, reads, writes=1):
        got = ask("sample")
        check(label, got == {"data": want.hex(), "reads": reads, "writes": writes}, got)

    json.loads(vmm.stdout.readline())
    pid = vmm.pid
    a, b = bytes(range(64)), bytes(range(0x80, 0x88))
    rule_a = "gpa=0x%x size=64 blob=%s vfio_fd=9 bar=2" % (BASE, bench.blob("a", a))
    rule_b = "gpa=0x%x size=32 blob=%s flags=repeat" % (BASE + 128, bench.blob("b", b))
    rule_c = "gpa=0x%x size=16 blob=%s flags=write-passthrough" % (BASE, bench.blob("c", b))

    guest("without rules every read reaches the VMM", expected(), 64)
    result = errno_in_this_process(pid)
    check("a duplicate of the VM fd is useless in another process (EIO)", result == 5, result)
    bench.stage(rule_a, rule_b)
    check("status before apply says NOT in sync", bench.applier("status", pid) == 8, bench.out)
    check("a dry run succeeds", bench.applier("apply", pid, "--dry-run") == 0, bench.out)
    guest("... and changes nothing", expected(), 64)

    check("apply registers both rules", bench.applier("apply", pid) == 0 and "2 registered" in bench.out, bench.out)
    both = expected((0, a), (128, b * 4))
    guest("the guest reads the blobs, the rest stays stock, writes are dropped", both, 40, 0)
    check("the output has no blob bytes", a.hex()[:32] not in bench.out, bench.out)
    check("apply again changes nothing", bench.applier("apply", pid) == 0
          and "2 kept, 0 registered, 0 unregistered" in bench.out, bench.out)
    check("status --verify agrees", bench.applier("status", pid, "--verify") == 0, bench.out)

    shutil.rmtree(bench.state)
    check("apply without the state finds the rules in the kernel", bench.applier("apply", pid) == 0
          and "2 kept, 0 registered" in bench.out, bench.out)

    bench.stage(rule_c, rule_b)
    check("changed rules replace the old ones", bench.applier("apply", pid) == 0
          and "1 kept, 1 registered, 1 unregistered" in bench.out, bench.out)
    replaced = expected((0, b + bytes(8)), (128, b * 4))
    guest("... and the guest sees the new set, with writes passed through", replaced, 52, 1)

    foreign = ask("foreign 0x%x" % (BASE + 64))
    bench.stage(rule_a.replace("size=64", "size=128"), rule_b)
    check("a rule that overlaps a foreign one is refused", bench.applier("apply", pid) == 4
          and "the guest has the rules it had before" in bench.out, bench.out)
    seen = bytearray(replaced)
    seen[64:72] = b"\x77" * 8
    guest("... and the previous rules are back", bytes(seen), 50, 1)
    check("remove takes our rules only", bench.applier("remove", pid) == 0 and "2 unregistered" in bench.out, bench.out)
    guest("... and leaves the foreign one", expected((64, b"\x77" * 8)), 62)
    check("remove --all takes that one too", bench.applier("remove", pid, "--all") == 0
          and "1 unregistered" in bench.out, (foreign, bench.out))
    guest("... and the guest is back to stock", expected(), 64)

    bench.stage(rule_a, rule_b)
    good = all(bench.applier("apply", pid) == 0 and bench.applier("remove", pid) == 0 for _ in range(25))
    check("25 rounds of apply and remove while the guest reads", good, bench.out)
    guest("... and the guest still runs", expected(), 64)
    check("apply for the end of the VM", bench.applier("apply", pid) == 0, bench.out)

    vmm.stdin.close()
    check("the VMM ends normally", vmm.wait(60) == 0, vmm.returncode)
    check("apply to an ended VM fails with 3", bench.applier("apply", pid) == 3, bench.out)
    check("cleanup deletes its state", bench.applier("cleanup") == 0
          and not [n for n in os.listdir(bench.state) if n.startswith("vm-")], bench.out)


def test_qemu(bench, qemu):
    path = os.path.join(bench.tmp, "qmp")
    process = subprocess.Popen([qemu, "-name", "guest=mmio-live-qemu", "-machine", "none", "-accel", "kvm", "-nodefaults",
                                "-display", "none", "-sandbox",
                                "on,obsolete=deny,elevateprivileges=deny,spawn=deny,resourcecontrol=deny",
                                "-qmp", "unix:%s,server=on,wait=off" % path])
    try:
        for _ in range(600):
            if os.path.exists(path) or process.poll() is not None:
                break
            time.sleep(0.1)
        s = socket.socket(socket.AF_UNIX)
        s.settimeout(60)
        s.connect(path)
        qmp = s.makefile("rw")

        def ask(command):
            qmp.write(json.dumps({"execute": command}) + "\n")
            qmp.flush()
            return json.loads(qmp.readline())

        qmp.readline()
        ask("qmp_capabilities")
        bench.stage("gpa=0xfe000000 size=64 blob=" + bench.blob("q", bytes(range(64))))
        check("QEMU: apply registers the rule", bench.applier("apply", process.pid) == 0 and "1 registered" in bench.out, bench.out)
        check("QEMU: status --verify agrees", bench.applier("status", process.pid, "--verify") == 0, bench.out)
        good = all(bench.applier("apply", process.pid) == 0 and "return" in ask("query-status") for _ in range(25))
        check("QEMU: its main loop answers QMP after each of 25 more runs", good, bench.out)
        check("QEMU: remove", bench.applier("remove", process.pid) == 0 and "1 unregistered" in bench.out, bench.out)
        ask("quit")
        check("QEMU ends normally", process.wait(60) == 0, process.returncode)
    finally:
        if process.poll() is None:
            process.kill()
            process.wait()


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--qemu", default=shutil.which("qemu-system-x86_64"), metavar="PATH")
    p.add_argument("--part", choices=("guest", "qemu"), help="run only this part")
    args = p.parse_args()
    try:
        kvm = os.open("/dev/kvm", os.O_RDWR | os.O_CLOEXEC)
        vm = fcntl.ioctl(kvm, KVM_CREATE_VM, 0)
    except OSError as e:
        skip("no usable /dev/kvm (%s)" % e.strerror)
    try:
        fcntl.ioctl(vm, GET, bytearray(EMU.size))
    except OSError as e:
        if e.errno != 22:           # EINVAL: handle 0 is refused, so the ioctl exists
            skip("this kernel does not have the KVM_*_MMIO_READ_EMU ioctls (%s)" % e.strerror)
    os.close(vm)
    os.close(kvm)
    with tempfile.TemporaryDirectory(prefix="mmio-live.") as tmp:
        if args.part != "qemu":
            test_guest(Bench(os.path.join(tmp, "guest")))
        if args.part != "guest" and args.qemu:
            test_qemu(Bench(os.path.join(tmp, "qemu")), args.qemu)
        elif args.part == "qemu":
            skip("no qemu-system-x86_64 (see --qemu)")
        elif args.part is None:
            print("note: no qemu-system-x86_64; the part with a real QEMU was not run")
    print("live-host-mmio-applier: %d passed, %d failed" % (passed, failed))
    return 1 if failed else 0


if __name__ == "__main__":
    if sys.argv[1:2] == ["-name"]:
        Vmm().serve()
    else:
        sys.exit(main())
