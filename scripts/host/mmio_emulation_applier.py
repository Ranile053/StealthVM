#!/usr/bin/python3 -I
# scripts/host/mmio_emulation_applier.py -- StealthVM R23 ws2b
#
# Privileged applier for the opt-in in-kernel MMIO read-emulation facility
# (patches/kvm/host-mmio-read-emulation.patch, CONFIG_KVM_VFIO_MMIO_EMU,
# Linux 7.3.11). It reads rules staged by scripts/host/mmio_emulation_ctl.py,
# checks them again, and registers
# them in one running QEMU/KVM guest. Module 39 installs it as
# /usr/local/sbin/stealthvm-mmio-applier; the libvirt hook 90-stealthvm-mmio.sh
# calls it.
#
# Why it does not simply duplicate QEMU's VM fd
# ---------------------------------------------
# kvm_vm_ioctl() (and kvm_vcpu_ioctl()) return -EIO unless the caller has the
# address space that created the VM: "if (kvm->mm != current->mm ...) return -EIO".
# A second process therefore cannot use the VM fd, however it got it. (Opening
# /proc/PID/fd/N does not even give an fd: an anon_inode answers -ENXIO.) So the
# ioctls have to be issued by a QEMU thread. This tool stops QEMU's main thread
# with ptrace, lets it run mmap, ioctl and munmap, and puts
# its registers and signal mask back. QEMU is not rebuilt or restarted, and the
# vCPU threads are not stopped.
#
# vfio_fd
# -------
# The staged vfio_fd is a number that somebody chose before QEMU existed; nothing
# says which file it names in the QEMU process. The kernel only checks that it is
# open and keeps no reference. The applier always passes -1 ("no fd"), so an
# unrelated fd is never presented as the device.
#
# Commands:
#   apply    make the guest hold exactly the staged rules (idempotent)
#   remove   unregister the rules that this tool registered
#   status   compare staged rules, recorded state and (--verify) the kernel
#   check    validate the staged rules only, without a guest
#   check-paths  validate existing installation directories before staging
#   cleanup  delete the state of QEMU processes that no longer exist
#   abi      print the ioctl numbers and the structure size
#
# State: STATE_DIR/vm-PID.json (0600, directory 0700) records boot id, PID, process
# start time and the kernel handles. It is a note, not the truth: every handle is
# read back from the kernel before it is used. Without a usable note, or after an
# interrupted run, the handles are scanned.
#
# Blob bytes are never printed or written to the state.
#
# Exit codes:
#   0  done, or nothing to do
#   1  staged rules, a path or the state is missing, invalid or not trusted
#   2  usage error
#   3  no such guest, more than one match, not a KVM guest, or QEMU exited
#   4  insufficient privileges, attach refused, or ioctl refused with no outstanding change
#   5  the running kernel does not have this facility
#   6  busy: a lock, or QEMU's main thread did not become ready; try again
#   7  the guest or the state may be incomplete; run apply again and read the message
#   8  status only: staged and recorded or verified rules differ, or staging failed
import argparse
import collections
import contextlib
import ctypes
import errno
import fcntl
import hashlib
import json
import math
import os
import platform
import re
import secrets
import signal
import stat
import struct
import sys
import time

EX_OK, EX_INVALID, EX_USAGE, EX_TARGET, EX_REFUSED = 0, 1, 2, 3, 4
EX_UNSUPPORTED, EX_BUSY, EX_INCOMPLETE, EX_DIFFERS = 5, 6, 7, 8

PROC = "/proc"
BOOT_ID = "/proc/sys/kernel/random/boot_id"
PIDFILE_DIR = "/run/libvirt/qemu"
INTERFACE_DIR = "/run/stealthvm/mmio-emu"
STATE_DIR = "/run/stealthvm/mmio-applier"
PATH_ROOT = "/"  # Fixed trust anchor. Only the sandbox copies use a different root.

# Mirrors virt/kvm/mmio_emu.c and scripts/host/mmio_emulation_ctl.py.
MAX_SIZE = 16 << 20
MAX_BLOB = 64 << 10
ALIGN = 8
INT_MAX = 0x7FFFFFFF
U32_MAX = 0xFFFFFFFF
U64_MAX = (1 << 64) - 1
FLAG_BITS = {"repeat": 1 << 0, "write-passthrough": 1 << 1}
MANIFEST_NAME = "manifest.json"
MANIFEST_VERSION = "stealthvm-mmio-emu-1"
STATE_VERSION = "stealthvm-mmio-applier-1"
MAX_MANIFEST = 64 << 20
MAX_RULE_FILE = 1 << 20
MAX_RULES = 1000  # NR_IOBUS_DEVS in Linux 7.3.11. Other bus devices also use slots.

# struct kvm_mmio_read_emu: gpa size blob_addr blob_len bar_offset vfio_fd
# bar_index flags handle reserved[2]
EMU = struct.Struct("<5Qi3I2Q")
KVMIO = 0xAE
KVM_CHECK_EXTENSION = KVMIO << 8 | 0x03
KVM_CAP_USER_MEMORY = 3
KVM_REGISTER_MMIO_READ_EMU = 3 << 30 | EMU.size << 16 | KVMIO << 8 | 0xF0
KVM_UNREGISTER_MMIO_READ_EMU = 1 << 30 | EMU.size << 16 | KVMIO << 8 | 0xF1
KVM_GET_MMIO_READ_EMU = 3 << 30 | EMU.size << 16 | KVMIO << 8 | 0xF2
SCAN_HANDLES = 256      # how far past the last known handle a scan looks

VM_LINK = "anon_inode:kvm-vm"       # a vCPU is "anon_inode:kvm-vcpu:N"


class Fail(Exception):
    """Ends the command with an exit code. Never put blob bytes in the message."""

    def __init__(self, code, message):
        super().__init__(message)
        self.code = code


class TargetGone(Fail):
    """QEMU exited, and its rules with it. There is nothing left to undo."""

    def __init__(self):
        super().__init__(EX_TARGET, "QEMU exited; its rules are gone with it")


class NoProcess(Fail):
    """A confirmed missing or exited process, distinct from a failed lookup."""

    def __init__(self, message):
        super().__init__(EX_TARGET, message)


def invalid(message, *args):
    return Fail(EX_INVALID, message % args)


# ── files ───────────────────────────────────────────────────────────────────

def check_trusted(st, what, sticky_ok=False):
    """Refuse something that anybody but root (or the caller) could have changed."""
    if st.st_uid not in (0, os.geteuid()):
        raise invalid("%s belongs to uid %d, not to root", what, st.st_uid)
    if st.st_mode & 0o022 and not (sticky_ok and st.st_mode & stat.S_ISVTX):
        raise invalid("%s can be written by group or others (mode %04o)",
                      what, stat.S_IMODE(st.st_mode))


def open_dir(path, create_mode=None):
    """Walk below the trusted root. Never create anything through an unchecked parent."""
    prefix = PATH_ROOT.rstrip("/") + "/"
    if (not path.startswith(prefix) or path.startswith("//") or path == prefix
            or os.path.normpath(path) != path):
        raise invalid("%s is not an absolute path without '.', '..' or '//'", path)
    parts = path[len(prefix):].split("/")
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC
    fd = os.open(PATH_ROOT, flags)
    try:
        for n, part in enumerate(parts, 1):
            shown = prefix + "/".join(parts[:n])
            try:
                child = os.open(part, flags, dir_fd=fd)
            except FileNotFoundError:
                if create_mode is None:
                    raise
                with contextlib.suppress(FileExistsError):
                    os.mkdir(part, create_mode if n == len(parts) else 0o755, dir_fd=fd)
                child = os.open(part, flags, dir_fd=fd)
            except OSError as e:
                if e.errno in (errno.ELOOP, errno.ENOTDIR):
                    raise invalid("%s is a symlink or not a directory", shown)
                raise invalid("cannot open %s: %s", shown, e.strerror)
            os.close(fd)
            fd = child
            check_trusted(os.fstat(fd), shown, sticky_ok=n < len(parts))
        return fd
    except BaseException:
        os.close(fd)
        raise


def read_trusted(dir_fd, name, limit):
    fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC, dir_fd=dir_fd)
    with os.fdopen(fd, "rb") as f:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_nlink != 1:
            raise invalid("%s is not a regular file with a single link", name)
        check_trusted(st, name)
        data = f.read(limit + 1)
    if len(data) > limit:
        raise invalid("%s is larger than %d bytes", name, limit)
    return data


def _no_duplicates(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError("a key is given twice")
    return result


def _invalid_constant(value):
    raise ValueError("non-finite JSON number")


def read_json(dir_fd, name, limit):
    try:
        value = json.loads(read_trusted(dir_fd, name, limit).decode("utf-8"),
                           object_pairs_hook=_no_duplicates, parse_constant=_invalid_constant)
    except FileNotFoundError:
        raise
    except OSError as e:
        raise invalid("cannot read %s: %s", name,
                      "it is a symlink" if e.errno == errno.ELOOP else e.strerror)
    except (ValueError, RecursionError):
        raise invalid("%s is not valid JSON", name)
    if type(value) is not dict:
        raise invalid("%s does not hold a JSON object", name)
    return value


@contextlib.contextmanager
def dir_lock(dir_fd, what, operation, timeout):
    """flock() DIR/.lock, the same file and method as mmio_emulation_ctl.py."""
    try:
        fd = os.open(".lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NONBLOCK, 0o600,
                     dir_fd=dir_fd)
    except OSError as e:
        raise invalid("cannot lock %s: %s", what, e.strerror)
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_nlink != 1:
            raise invalid("%s/.lock is not a regular file with a single link", what)
        check_trusted(st, what + "/.lock")
        deadline = time.monotonic() + timeout
        while True:
            try:
                fcntl.flock(fd, operation | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.monotonic() >= deadline:
                    raise Fail(EX_BUSY, "%s is locked by another process" % what)
                time.sleep(0.02)
        yield
    finally:
        os.close(fd)


# ── staged rules ────────────────────────────────────────────────────────────

# The first seven fields are persisted. A rule with a real VFIO fd could
# never have been registered by this applier, even if the bytes match.
Rule = collections.namedtuple("Rule", "gpa size blob_len blob_sha256 flags_mask bar_index "
                                      "bar_offset blob handle vfio_fd", defaults=(None, None, -1))
IDENTITY = Rule._fields[:7]


def identity(rule):
    return rule[:7] + (rule.vfio_fd,)


def same_rule(actual, expected):
    return (actual is not None and identity(actual) == identity(expected)
            and (expected.blob is None or actual.blob == expected.blob))


def describe(rule):
    names = [n for n, bit in FLAG_BITS.items() if rule.flags_mask & bit]
    return "gpa=0x%x size=0x%x blob_len=%d sha256=%s... flags=%s" % (
        rule.gpa, rule.size, rule.blob_len, rule.blob_sha256[:12], ",".join(names) or "-")


def number(entry, key, low, high, what):
    value = entry.get(key)
    if type(value) is not int or not low <= value <= high:      # bool is no number here
        raise invalid("%s: %s is missing or not a number in %d..%d", what, key, low, high)
    return value


def rule_numbers(entry, what):
    """Check the fields that a staged rule and a state record share."""
    gpa = number(entry, "gpa", 0, U64_MAX, what)
    size = number(entry, "size", 1, min(MAX_SIZE, INT_MAX), what)
    blob_len = number(entry, "blob_len", 1, min(MAX_BLOB, size), what)
    if gpa % ALIGN or size % ALIGN:
        raise invalid("%s: gpa and size must be multiples of %d", what, ALIGN)
    if gpa + size > U64_MAX:
        raise invalid("%s: gpa+size wraps u64", what)
    sha = entry.get("blob_sha256")
    if type(sha) is not str or not re.fullmatch("[0-9a-f]{64}", sha):
        raise invalid("%s: blob_sha256 is not a SHA-256 in lower-case hex", what)
    return Rule(gpa, size, blob_len, sha,
                number(entry, "flags_mask", 0, sum(FLAG_BITS.values()), what),
                number(entry, "bar_index", 0, U32_MAX, what),
                number(entry, "bar_offset", 0, U64_MAX, what))


def staged_rule(entry):
    if type(entry) is not dict:
        raise invalid("%s: an entry of rules is not an object", MANIFEST_NAME)
    what = "staged rule %d" % number(entry, "handle", 1, INT_MAX, "staged rule")
    rule = rule_numbers(entry, what)
    names = entry.get("flags")
    if type(names) is not list or not all(type(n) is str and n in FLAG_BITS for n in names):
        raise invalid("%s: flags has an unknown name", what)
    if rule.flags_mask != sum(FLAG_BITS[n] for n in set(names)):
        raise invalid("%s: flags and flags_mask say different things", what)
    number(entry, "vfio_fd", -1, INT_MAX, what)
    if type(entry.get("bdf")) is not str:
        raise invalid("%s: bdf must be a string", what)
    number(entry, "created", 0, U64_MAX, what)
    text = entry.get("blob_hex")
    # bytes.fromhex() alone would skip blanks
    if type(text) is not str or not re.fullmatch("[0-9a-f]*", text) or len(text) != 2 * rule.blob_len:
        raise invalid("%s: blob_hex is not blob_len bytes in lower-case hex", what)
    blob = bytes.fromhex(text)
    if hashlib.sha256(blob).hexdigest() != rule.blob_sha256:
        raise invalid("%s: the blob does not match blob_sha256", what)
    return rule._replace(blob=blob)


def load_staged(interface_dir, timeout):
    """Return ([Rule], [note]) for the manifest, or fail without a partial result.

    The manifest says which rules apply. Each one must also be in its own
    rule-N.json with the same content, and everything under "managed" must be
    listed. So a file that was edited, removed or half-published after the manifest
    was written stops the whole set.
    """
    hint = "run module 39 again (/run is emptied at reboot)"
    try:
        dir_fd = open_dir(interface_dir)
    except FileNotFoundError:
        raise invalid("nothing is staged: %s does not exist; %s", interface_dir, hint)
    try:
        with dir_lock(dir_fd, interface_dir, fcntl.LOCK_SH, timeout):
            # Until ctl drops its journal, even an apparently complete publish
            # can be rolled back by the next control command.
            if any(n.startswith(".backup-") for n in os.listdir(dir_fd)):
                raise invalid("unfinished staging transaction; %s", hint)
            try:
                manifest = read_json(dir_fd, MANIFEST_NAME, MAX_MANIFEST)
            except FileNotFoundError:
                raise invalid("nothing is staged: no %s in %s; %s",
                              MANIFEST_NAME, interface_dir, hint)
            if manifest.get("version") != MANIFEST_VERSION:
                raise invalid("%s: version is not %s", MANIFEST_NAME, MANIFEST_VERSION)
            if manifest.get("interface_dir") != interface_dir:
                raise invalid("%s was written for another directory", MANIFEST_NAME)
            entries, managed = manifest.get("rules"), manifest.get("managed")
            if type(entries) is not list or type(managed) is not list:
                raise invalid("%s: rules and managed must be lists", MANIFEST_NAME)
            if number(manifest, "rule_count", 0, MAX_RULES, MANIFEST_NAME) != len(entries):
                raise invalid("%s: rule_count does not match rules", MANIFEST_NAME)
            rules = [staged_rule(e) for e in entries]
            handles = {e["handle"] for e in entries}
            if len(handles) != len(entries):
                raise invalid("%s: a handle is listed twice", MANIFEST_NAME)
            if not all(type(h) is int and h in handles for h in managed):
                raise invalid("%s: managed names a rule that is not listed", MANIFEST_NAME)
            if len(set(managed)) != len(managed):
                raise invalid("%s: managed lists a handle twice", MANIFEST_NAME)
            for entry in entries:
                name = "rule-%d.json" % entry["handle"]
                try:
                    # Plain dict equality accepts True == 1 and 4096.0 == 4096.
                    other = read_json(dir_fd, name, MAX_RULE_FILE)
                    same = json.dumps(other, sort_keys=True) == json.dumps(entry, sort_keys=True)
                except FileNotFoundError:
                    same = False
                if not same:
                    raise invalid("%s is missing or differs from %s; stage the rules again",
                                  name, MANIFEST_NAME)
    finally:
        os.close(dir_fd)
    ordered = sorted(rules)
    for a, b in zip(ordered, ordered[1:]):
        if b.gpa < a.gpa + a.size:
            raise invalid("staged rules overlap at gpa 0x%x", b.gpa)
    notes = ["staged rule %d: vfio_fd %d is a number in another process; the kernel gets -1"
             % (e["handle"], e["vfio_fd"]) for e in entries if e["vfio_fd"] >= 0]
    return rules, notes


# ── the QEMU process ────────────────────────────────────────────────────────

Target = collections.namedtuple("Target", "pid start_time name")


def check_domain_name(name):
    if (not name or "/" in name or name in (".", "..") or len(os.fsencode(name)) > 200
            or not name.isprintable()):
        raise Fail(EX_USAGE, "not a usable domain name: %r" % name)
    return name


def proc_read(pid, name):
    try:
        with open("%s/%d/%s" % (PROC, pid, name), "rb") as f:
            return f.read()
    except (FileNotFoundError, ProcessLookupError):
        raise NoProcess("there is no process %d" % pid)
    except OSError as e:
        raise Fail(EX_TARGET, "cannot read %s of process %d: %s" % (name, pid, e.strerror))


def proc_link(path):
    try:
        return os.readlink("%s/%s" % (PROC, path))
    except (FileNotFoundError, ProcessLookupError):
        raise Fail(EX_TARGET, "there is no %s/%s" % (PROC, path))
    except OSError as e:
        raise Fail(EX_TARGET, "cannot read %s/%s: %s (run as root)" % (PROC, path, e.strerror))


def process_start_time(pid, *, reject_suspended=False):
    # comm, in parentheses, may itself contain blanks and parentheses
    fields = proc_read(pid, "stat").rpartition(b")")[2].split()
    if len(fields) <= 19 or not fields[19].isdigit():
        raise Fail(EX_TARGET, "cannot determine start time of process %d" % pid)
    if fields[0] in (b"Z", b"X"):
        raise NoProcess("process %d has exited" % pid)
    if reject_suspended and fields[0] == b"T":
        raise Fail(EX_BUSY, "process %d is suspended" % pid)
    return int(fields[19])      # field 22 of proc_pid_stat(5)


def process_argv(pid):
    return [os.fsdecode(a) for a in proc_read(pid, "cmdline").split(b"\0")[:-1]]


def option_values(argv, *names):
    return [value for option, value in zip(argv, argv[1:]) if option in names]


def qemu_name(argv):
    """The guest name in "-name guest=NAME,..." or "-name NAME,...", or None."""
    name = None
    for value in option_values(argv, "-name", "--name"):
        # a comma inside a value is written twice
        for n, item in enumerate(re.findall(r"(?:[^,]|,,)+", value)):
            key, sep, text = item.replace(",,", ",").partition("=")
            if sep and key == "guest":
                name = text
            elif not sep and n == 0:
                name = key
    return name


def check_process(pid):
    """Return the process as a Target if the rules may go into it."""
    # A procfs inherited from an outer PID namespace can number even a
    # same-namespace process differently from waitpid and ptrace.
    if proc_link("self") != str(os.getpid()):
        raise Fail(EX_TARGET, "procfs belongs to another PID namespace")
    start_time = process_start_time(pid)
    status = proc_read(pid, "status")
    if not re.search(rb"^Tgid:\s*%d$" % pid, status, re.M):
        raise Fail(EX_TARGET, "%d is a thread, not a process" % pid)
    if proc_link("%d/ns/pid" % pid) != proc_link("self/ns/pid"):
        raise Fail(EX_TARGET, "process %d is in another PID namespace" % pid)
    argv = process_argv(pid)
    # Stock tdx_mmio_read() leaks host stack bytes once a rule makes it reachable
    # (patches/host-mmio/README.md, "Known limitations").
    if any("tdx-guest" in value for value in option_values(argv, "-object", "--object")):
        raise Fail(EX_TARGET, "process %d runs a TDX guest; rules are not safe there" % pid)
    return Target(pid, start_time, qemu_name(argv))


def in_user_session(pid):
    return b"/user.slice/" in proc_read(pid, "cgroup")


def check_qemu_executable(pid):
    """Do not rely on a process's self-reported argv for a domain lookup."""
    link = "%d/exe" % pid
    exe = os.path.basename(proc_link(link))
    if exe not in ("qemu-system-x86_64", "qemu-kvm", "kvm"):
        raise Fail(EX_TARGET, "process %d is not a recognized QEMU executable" % pid)
    try:
        st = os.stat(os.path.join(PROC, link))
        check_trusted(st, "QEMU executable")
    except (OSError, Fail):
        raise Fail(EX_TARGET, "cannot verify the QEMU executable of process %d" % pid)
    if not stat.S_ISREG(st.st_mode) or not st.st_mode & 0o111:
        raise Fail(EX_TARGET, "invalid QEMU executable for process %d" % pid)


def resolve_domain(name):
    """Find the QEMU process of a libvirt domain.

    libvirt's pidfile decides if it exists. Otherwise there must be exactly one
    process that was started with this guest name. Any user can start one, so
    processes in a login session do not count (use --pid for a session guest).
    """
    name = check_domain_name(name)
    path = os.path.join(PIDFILE_DIR, name + ".pid")
    try:
        directory = open_dir(PIDFILE_DIR)
        try:
            text = read_trusted(directory, name + ".pid", 64).strip()
        finally:
            os.close(directory)
    except FileNotFoundError:
        text = None
    except Fail as e:
        raise Fail(EX_TARGET, "cannot trust %s: %s" % (path, e))
    except OSError as e:
        raise Fail(EX_TARGET, "cannot read %s: %s" % (path, e.strerror))
    if text is not None:
        if not re.fullmatch(rb"[1-9][0-9]{0,9}", text) or int(text) > INT_MAX:
            raise Fail(EX_TARGET, "%s does not hold a PID" % path)
        target = check_process(int(text))
        if target.name != name:
            raise Fail(EX_TARGET, "%s is stale: process %d is not the guest %r"
                       % (path, target.pid, name))
        check_qemu_executable(target.pid)
        return target
    found = []
    for entry in os.listdir(PROC):
        if entry.isdigit():
            try:
                if qemu_name(process_argv(int(entry))) == name and not in_user_session(int(entry)):
                    check_qemu_executable(int(entry))
                    found.append(int(entry))
            except Fail:        # it exited, or it is hidden from us
                continue
    if len(found) != 1:
        raise Fail(EX_TARGET, "guest %r is not running" % name if not found else
                   "more than one process claims to be guest %r: %s"
                   % (name, ", ".join(map(str, sorted(found)))))
    target = check_process(found[0])
    if target.name != name:
        raise Fail(EX_TARGET, "the guest changed during lookup")
    return target


def resolve_target(args):
    if args.pid is None:
        return resolve_domain(args.domain)
    if args.pid <= 0 or args.pid > INT_MAX:
        raise Fail(EX_USAGE, "not a PID: %d" % args.pid)
    return check_process(args.pid)


def find_vm_fd(pid):
    """Return the number of the VM fd in the process. KvmVm then checks it."""
    try:
        numbers = sorted(int(n) for n in os.listdir("%s/%d/fd" % (PROC, pid)))
    except (FileNotFoundError, ProcessLookupError):
        raise TargetGone()
    except OSError as e:
        raise Fail(EX_TARGET, "cannot list the fds of process %d: %s (run as root)"
                   % (pid, e.strerror))
    found = []
    for n in numbers:
        with contextlib.suppress(OSError):          # closed in the meantime
            if os.readlink("%s/%d/fd/%d" % (PROC, pid, n)) == VM_LINK:
                found.append(n)
    if len(found) != 1:
        raise Fail(EX_TARGET, "process %d has %s KVM VM fd" % (pid, "more than one" if found else "no"))
    return found[0]


# ── running a system call in the QEMU process ───────────────────────────────

PTRACE_CONT, PTRACE_GETREGS, PTRACE_SETREGS, PTRACE_DETACH, PTRACE_SYSCALL = 7, 12, 13, 17, 24
PTRACE_SEIZE, PTRACE_INTERRUPT, PTRACE_GETSIGMASK, PTRACE_SETSIGMASK = 0x4206, 0x4207, 0x420A, 0x420B
PTRACE_O_TRACESYSGOOD = 1
PTRACE_EVENT_STOP = 128
WALL = 0x40000000
SYSCALL_STOP = signal.SIGTRAP | 0x80
SYS_MMAP, SYS_MUNMAP, SYS_IOCTL = 9, 11, 16         # x86_64
USER_CS = 0x33                                      # 64-bit user code


class Regs(ctypes.Structure):
    """struct user_regs_struct, x86_64"""
    _fields_ = [(name, ctypes.c_uint64) for name in (
        "r15 r14 r13 r12 rbp rbx r11 r10 r9 r8 rax rcx rdx rsi rdi orig_rax rip cs eflags "
        "rsp ss fs_base gs_base ds es fs gs").split()]


_libc = ctypes.CDLL(None, use_errno=True)
_libc.ptrace.restype = ctypes.c_long
_libc.ptrace.argtypes = (ctypes.c_long, ctypes.c_long, ctypes.c_void_p, ctypes.c_void_p)


class Tracee:
    """The main thread of a process, stopped so that it can run system calls for us.

    The thread is taken only while it is inside a system call of its own (QEMU's main
    loop is in poll() nearly all the time). Then the instruction before RIP is
    "syscall", which is reused, so no code is written into the process. It also means
    that no restartable sequence (rseq) is cut in half.

    The registers go back during an interrupt stop, not during a system call stop:
    only there does the kernel look at them once more and restart the interrupted
    poll(). QEMU would otherwise see the internal error ERESTARTNOHAND.

    If this process is killed (SIGKILL) in between, the thread goes on with changed
    registers. Every other signal is held back until the thread has been released.
    """

    def __init__(self, target, timeout):
        self.pid, self.start_time, self.timeout = target.pid, target.start_time, timeout
        self.attached = self.stopped = self.borrowed = False
        self.stop_later = False
        self.mem = -1

    def __enter__(self):
        if platform.machine() != "x86_64" or ctypes.sizeof(ctypes.c_void_p) != 8:
            raise Fail(EX_UNSUPPORTED, "only x86_64 is supported")
        # Leave a job-control stop alone. Even an attach/detach pair can
        # briefly wake a suspended process. Recheck identity after attach too.
        if process_start_time(self.pid, reject_suspended=True) != self.start_time:
            raise TargetGone()
        self.own_mask = signal.pthread_sigmask(signal.SIG_BLOCK, signal.valid_signals())
        try:
            self._attach()
        except BaseException:
            self._release()
            raise
        return self

    def __exit__(self, *exc):
        self._release()

    def _ptrace(self, request, addr=0, data=0):
        if _libc.ptrace(request, self.pid, addr, data) == -1:
            e = ctypes.get_errno()
            if e == errno.ESRCH:
                self.attached = False
                raise TargetGone()
            raise Fail(EX_REFUSED, "ptrace request 0x%x on process %d: %s"
                       % (request, self.pid, os.strerror(e)))

    def _resume(self, request, sig=0):
        self._ptrace(request, 0, sig)
        self.stopped = False

    def _wait(self, deadline=None):
        """Wait for the next stop and return (signal, ptrace event)."""
        while True:
            try:
                pid, status = os.waitpid(self.pid, WALL if deadline is None else WALL | os.WNOHANG)
            except ChildProcessError:
                self.attached = False
                raise TargetGone()
            if pid:
                break
            if time.monotonic() >= deadline:
                raise Fail(EX_BUSY, "the main thread of process %d does not respond" % self.pid)
            time.sleep(0.0005)
        if not os.WIFSTOPPED(status):
            self.attached = False
            raise TargetGone()
        self.stopped = True
        return os.WSTOPSIG(status), status >> 16

    def _regs(self):
        regs = Regs()
        self._ptrace(PTRACE_GETREGS, 0, ctypes.addressof(regs))
        return regs

    def _attach(self):
        if _libc.ptrace(PTRACE_SEIZE, self.pid, 0, PTRACE_O_TRACESYSGOOD) == -1:
            e = ctypes.get_errno()
            if e == errno.ESRCH:
                raise TargetGone()
            raise Fail(EX_REFUSED, "cannot attach to process %d: %s (needs CAP_SYS_PTRACE; also "
                       "refused while a debugger is attached, with kernel.yama.ptrace_scope=3, or "
                       "by SELinux/AppArmor)" % (self.pid, os.strerror(e)))
        self.attached = True
        # From here on the PID cannot be reused. Make sure it was not reused before.
        if process_start_time(self.pid) != self.start_time:
            raise TargetGone()
        self.mem = os.open("%s/%d/mem" % (PROC, self.pid), os.O_RDWR | os.O_CLOEXEC)
        deadline = time.monotonic() + self.timeout
        while True:
            self._ptrace(PTRACE_INTERRUPT)
            sig, event = self._wait(deadline)
            if event == PTRACE_EVENT_STOP:
                if sig != signal.SIGTRAP:
                    raise Fail(EX_BUSY, "process %d is suspended (signal %d)" % (self.pid, sig))
                self.saved = self._regs()
                if self._in_syscall(self.saved):
                    break
                sig = 0
                if time.monotonic() >= deadline:
                    raise Fail(EX_BUSY, "the main thread of process %d is too busy" % self.pid)
            self._resume(PTRACE_CONT, sig)          # a real signal goes to its handler
            time.sleep(0.002)
        self.mask = ctypes.c_uint64()
        self._ptrace(PTRACE_GETSIGMASK, 8, ctypes.addressof(self.mask))
        everything = ctypes.c_uint64(U64_MAX)
        self.borrowed = True
        self._ptrace(PTRACE_SETSIGMASK, 8, ctypes.addressof(everything))

    def _in_syscall(self, regs):
        # orig_rax is -1 if the thread was not stopped on its way out of a system call
        return (regs.orig_rax < 1 << 63 and regs.cs == USER_CS
                and self.read(regs.rip - 2, 2) == b"\x0f\x05")

    def _release(self):
        try:
            if self.attached and self.stopped:
                if self.borrowed:
                    self._ptrace(PTRACE_INTERRUPT)
                    self._resume(PTRACE_CONT)
                    while self._wait()[1] != PTRACE_EVENT_STOP:
                        self.stop_later = True      # SIGSTOP is the only one left
                        self._ptrace(PTRACE_INTERRUPT)
                        self._resume(PTRACE_CONT)
                    self._ptrace(PTRACE_SETREGS, 0, ctypes.addressof(self.saved))
                    self._ptrace(PTRACE_SETSIGMASK, 8, ctypes.addressof(self.mask))
                self._ptrace(PTRACE_DETACH)
                self.attached = False
                if self.stop_later:
                    os.kill(self.pid, signal.SIGSTOP)
            # A thread that never stopped is let go by the kernel when we exit.
        except TargetGone:
            pass
        finally:
            if self.mem >= 0:
                os.close(self.mem)
                self.mem = -1
            signal.pthread_sigmask(signal.SIG_SETMASK, self.own_mask)

    def syscall(self, nr, *args):
        """Run one system call in the thread; return its result, or -errno."""
        regs = Regs.from_buffer_copy(self.saved)
        regs.rip -= 2
        regs.rax = nr
        regs.orig_rax = U64_MAX
        for name, value in zip(("rdi", "rsi", "rdx", "r10", "r8", "r9"), args):
            setattr(regs, name, value & U64_MAX)
        self._ptrace(PTRACE_SETREGS, 0, ctypes.addressof(regs))
        for _ in ("entry", "exit"):
            self._resume(PTRACE_SYSCALL)
            # No time limit: a call that has begun must end before the thread can go back.
            while True:
                sig, event = self._wait()
                if sig == SYSCALL_STOP:
                    break
                if event != PTRACE_EVENT_STOP:
                    self.stop_later = True          # SIGSTOP; sent again at the end
                self._resume(PTRACE_SYSCALL)
        regs = self._regs()
        return ctypes.c_int64(regs.rax).value

    def read(self, address, length):
        try:
            data = os.pread(self.mem, length, address)
        except OSError as e:
            raise Fail(EX_REFUSED, "cannot read the memory of process %d: %s"
                       % (self.pid, e.strerror))
        if len(data) != length:
            raise TargetGone() if not data else Fail(EX_REFUSED, "short read from process %d" % self.pid)
        return data

    def write(self, address, data):
        try:
            written = os.pwrite(self.mem, data, address)
        except OSError as e:
            raise Fail(EX_REFUSED, "cannot write the memory of process %d: %s"
                       % (self.pid, e.strerror))
        if written != len(data):
            raise TargetGone() if not written else Fail(EX_REFUSED, "short write to process %d" % self.pid)


# ── the VM ioctls ───────────────────────────────────────────────────────────

class KvmVm:
    """The rule ioctls of one VM, issued through a Tracee."""

    AREA = 4096 + MAX_BLOB      # the structure, then the blob

    def __init__(self, tracee, fd):
        self.tracee, self.fd = tracee, fd

    def __enter__(self):
        # PROT_READ|PROT_WRITE, MAP_PRIVATE|MAP_ANONYMOUS
        self.area = self.tracee.syscall(SYS_MMAP, 0, self.AREA, 3, 0x22, -1, 0)
        if self.area < 0:
            raise Fail(EX_REFUSED, "mmap in the QEMU process: %s" % os.strerror(-self.area))
        try:
            self._check()
        except BaseException:
            self.__exit__()
            raise
        return self

    def __exit__(self, *exc):
        with contextlib.suppress(TargetGone):
            result = self.tracee.syscall(SYS_MUNMAP, self.area, self.AREA)
            if result and not any(exc):
                raise Fail(EX_INCOMPLETE, "could not release the temporary VM buffer; verify guest state")

    def _check(self):
        # Only a VM fd (or /dev/kvm, which has another name) answers this one. A vCPU
        # fd says EINVAL.
        if self.tracee.syscall(SYS_IOCTL, self.fd, KVM_CHECK_EXTENSION, KVM_CAP_USER_MEMORY) < 1:
            raise Fail(EX_TARGET, "fd %d of process %d is not a working KVM VM fd"
                       % (self.fd, self.tracee.pid))
        # Handle 0 never exists: EINVAL shows that the ioctl does.
        result, _ = self._ioctl(KVM_GET_MMIO_READ_EMU)
        if result == -errno.ENOTTY:
            raise Fail(EX_UNSUPPORTED, "this kernel has no KVM_*_MMIO_READ_EMU ioctls "
                       "(needs patches/kvm/host-mmio-read-emulation.patch and CONFIG_KVM_VFIO_MMIO_EMU=y)")
        if result != -errno.EINVAL:
            raise Fail(EX_UNSUPPORTED, "KVM_GET_MMIO_READ_EMU gave an unexpected answer (%d)" % result)

    def _ioctl(self, request, gpa=0, size=0, blob_len=0, bar_offset=0, bar_index=0, flags=0, handle=0):
        self.tracee.write(self.area, EMU.pack(gpa, size, self.area + 4096, blob_len, bar_offset, -1,
                                              bar_index, flags, handle, 0, 0))
        try:
            result = self.tracee.syscall(SYS_IOCTL, self.fd, request, self.area)
            if result or request == KVM_UNREGISTER_MMIO_READ_EMU:
                return result, None
            return result, EMU.unpack(self.tracee.read(self.area, EMU.size))
        except TargetGone:
            raise
        except (Fail, OSError, struct.error) as e:
            if request == KVM_GET_MMIO_READ_EMU:
                raise Fail(EX_REFUSED, "could not read the VM rule") from e
            raise Fail(EX_INCOMPLETE, "lost the result of a VM change; verify guest state") from e

    def register(self, rule):
        """Register a rule and return the kernel's handle."""
        self.tracee.write(self.area + 4096, rule.blob)
        result, out = self._ioctl(KVM_REGISTER_MMIO_READ_EMU, rule.gpa, rule.size, rule.blob_len,
                                  rule.bar_offset, rule.bar_index, rule.flags_mask)
        # kvm_vm_ioctl can fail its final copy_to_user after installing the rule.
        if result == -errno.EFAULT or result > 0 or (not result and not out[8]):
            raise Fail(EX_INCOMPLETE, "registration may have succeeded without returning a usable handle")
        if result < 0:
            why = os.strerror(-result)
            if result == -errno.EEXIST:
                why = "it overlaps an untracked rule (possibly one this tool did not register)"
            raise Fail(EX_REFUSED, "the kernel refused gpa=0x%x size=0x%x: %s"
                       % (rule.gpa, rule.size, why))
        return out[8]

    def unregister(self, handle):
        result, _ = self._ioctl(KVM_UNREGISTER_MMIO_READ_EMU, handle=handle)
        if result > 0:
            raise Fail(EX_INCOMPLETE, "unexpected result removing handle %d" % handle)
        if result < 0 and result != -errno.ENOENT:
            raise Fail(EX_REFUSED, "the kernel did not remove handle %d: %s"
                       % (handle, os.strerror(-result)))

    def get(self, handle):
        """Read a rule back from the kernel, or return None if there is none."""
        result, out = self._ioctl(KVM_GET_MMIO_READ_EMU, blob_len=MAX_BLOB, handle=handle)
        if result == -errno.ENOENT:
            return None
        if result:
            raise Fail(EX_REFUSED, "the kernel did not return handle %d (result %d)" % (handle, result))
        gpa, size, _, blob_len, bar_offset, vfio_fd, bar_index, flags = out[:8]
        if out[8] != handle or not 0 < blob_len <= MAX_BLOB:
            raise Fail(EX_REFUSED, "invalid GET response for handle %d" % handle)
        blob = self.tracee.read(self.area + 4096, blob_len)
        return Rule(gpa, size, blob_len, hashlib.sha256(blob).hexdigest(), flags, bar_index,
                    bar_offset, blob, handle, vfio_fd)


# ── state ───────────────────────────────────────────────────────────────────

def boot_id():
    with open(BOOT_ID, encoding="ascii") as f:
        return f.read().strip()


def state_name(pid):
    return "vm-%d.json" % pid


class StateDir:
    """The state directory, locked for one command."""

    def __init__(self, path, timeout, create=True):
        self.path, self.timeout, self.create = path, timeout, create
        self.fd = None          # stays None if there is no directory and none is wanted

    def __enter__(self):
        try:
            self.fd = open_dir(self.path, 0o700 if self.create else None)
        except FileNotFoundError:
            if self.create:
                raise
            return self
        self.lock = dir_lock(self.fd, self.path, fcntl.LOCK_EX, self.timeout)
        try:
            if stat.S_IMODE(os.fstat(self.fd).st_mode) != 0o700:
                raise invalid("%s must be a private state directory (mode 0700)", self.path)
            self.lock.__enter__()
        except BaseException:
            os.close(self.fd)
            raise
        return self

    def __exit__(self, *exc):
        if self.fd is not None:
            self.lock.__exit__(None, None, None)
            os.close(self.fd)

    def load(self, target):
        """Return (rules, interrupted) as recorded for this very process, else None."""
        if self.fd is None:
            return None
        name = state_name(target.pid)
        try:
            st = os.stat(name, dir_fd=self.fd, follow_symlinks=False)
        except FileNotFoundError:
            return None
        check_trusted(st, name)
        if not stat.S_ISREG(st.st_mode) or st.st_nlink != 1 or stat.S_IMODE(st.st_mode) != 0o600:
            raise invalid("%s must be a private regular state file (mode 0600)", name)
        try:
            state = read_json(self.fd, name, MAX_RULE_FILE)
            if ((state.get("version"), state.get("boot_id"), state.get("pid"), state.get("start_time"))
                    != (STATE_VERSION, boot_id(), target.pid, target.start_time)
                    or state.get("domain") != target.name):
                return None
            if type(state["rules"]) is not list or type(state["interrupted"]) is not bool:
                raise invalid("invalid state fields")
            rules = []
            handles = set()
            for entry in state["rules"]:
                handle = entry["handle"]
                if handle is not None:
                    number(entry, "handle", 1, U32_MAX, "state")
                    if handle in handles:
                        raise invalid("duplicate state handle")
                    handles.add(handle)
                rules.append(rule_numbers(entry, "state")._replace(handle=handle))
            return rules, state["interrupted"] is not False or any(r.handle is None for r in rules)
        except FileNotFoundError:
            return None
        except (Fail, KeyError, TypeError) as e:
            # The kernel can still be asked, so a damaged note is no reason to give up.
            print("note: ignoring %s: %s" % (state_name(target.pid), e), file=sys.stderr)
            return None

    def save(self, target, rules, interrupted):
        state = {
            "version": STATE_VERSION, "boot_id": boot_id(), "pid": target.pid,
            "start_time": target.start_time, "domain": target.name, "interrupted": interrupted,
            "rules": [dict(zip(IDENTITY, r), handle=r.handle) for r in rules],
        }
        name, tmp = state_name(target.pid), ".tmp-mmio-" + secrets.token_hex(12)
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600,
                     dir_fd=self.fd)
        try:
            with os.fdopen(fd, "w", encoding="ascii") as f:
                json.dump(state, f, indent=2, sort_keys=True)
                f.write("\n")
                f.flush()
                os.fchmod(f.fileno(), 0o600)
                os.fsync(f.fileno())
            os.replace(tmp, name, src_dir_fd=self.fd, dst_dir_fd=self.fd)
            os.fsync(self.fd)
        except BaseException:
            with contextlib.suppress(OSError):
                os.unlink(tmp, dir_fd=self.fd)
            raise

    def forget_dead(self):
        """Delete the notes about processes that are gone. Returns how many."""
        count = 0
        for name in os.listdir(self.fd) if self.fd is not None else ():
            match = re.fullmatch(r"vm-([1-9][0-9]*)\.json", name)
            if match:
                try:
                    state = read_json(self.fd, name, MAX_RULE_FILE)
                    if state.get("version") != STATE_VERSION or state.get("pid") != int(match.group(1)):
                        continue
                    if (state.get("boot_id"), state.get("start_time")) == (
                            boot_id(), process_start_time(int(match.group(1)))):
                        continue
                except NoProcess:
                    pass
                except Fail:       # inaccessible process or malformed state is not proof of exit
                    continue
            elif not re.fullmatch(r"\.tmp-mmio-[0-9a-f]{24}", name):
                continue
            os.unlink(name, dir_fd=self.fd)
            count += bool(match)
        return count


# ── commands ────────────────────────────────────────────────────────────────

Change = collections.namedtuple("Change", "keep drop add")


def compare(have, want):
    wanted, present = set(map(identity, want)), set(map(identity, have))
    return Change([r for r in have if identity(r) in wanted],
                  [r for r in have if identity(r) not in wanted],
                  [r for r in want if identity(r) not in present])


def rules_in_kernel(vm, recorded, want, everything=False):
    """Return (ours, others) among the rules the VM really has.

    With a good note only its handles are read. Otherwise the handles from 1 up are
    scanned (the kernel counts up and cannot list them), and a rule is ours if it is
    in the note or identical to a staged one.
    """
    rules, interrupted = recorded or ([], True)
    handles = {r.handle for r in rules if r.handle is not None}
    if interrupted or everything:
        # There is no list ioctl. Bound recovery even if a recorded handle
        # is close to UINT_MAX. Probe the initial and last allocation windows.
        last = max(handles, default=0)
        window = max(SCAN_HANDLES, len(rules), len(want))
        handles.update(range(1, window + 1))
        handles.update(range(last + 1, min(last + window, U32_MAX) + 1))
    known = set(map(identity, rules)) | set(map(identity, want))
    ours, others = [], []
    for handle in sorted(handles):
        rule = vm.get(handle)
        if rule is not None:
            (ours if everything or identity(rule) in known else others).append(rule)
    return ours, others


def reconcile(vm, recorded, want, save, everything=False):
    """Apply the delta for the rules that are ours, with compensating rollback.

    save(rules, interrupted) records the plan before the first change, so a run that
    is killed half-way is noticed by the next one.
    """
    ours, others = rules_in_kernel(vm, recorded, want, everything)
    change = compare(ours, want)
    if not change.drop and not change.add:
        if (recorded is None or recorded[1]
                or {r.handle: identity(r) for r in recorded[0]} != {r.handle: identity(r) for r in ours}):
            save(ours, False)
        return change, ours, others
    save(ours + change.add, True)
    removed, added = [], []
    try:
        for rule in change.drop:            # first, a new range may overlap an old one
            vm.unregister(rule.handle)
            removed.append(rule)
        for rule in change.add:
            added.append(rule._replace(handle=vm.register(rule)))
        final = change.keep + added
        for rule in final:
            stored = vm.get(rule.handle)
            if not same_rule(stored, rule):
                raise Fail(EX_REFUSED, "handle %d does not hold the rule that was registered"
                           % rule.handle)
    except TargetGone:
        raise
    except Fail as e:
        if e.code == EX_INCOMPLETE:
            # Retain the interrupted plan. Guessing an unknown handle could
            # remove someone else's rule, or falsely report a full rollback.
            raise
        try:
            for rule in added:
                vm.unregister(rule.handle)
            back = [r._replace(handle=vm.register(r)) for r in removed]
            restored = [r for r in ours if r not in removed] + back
            if any(not same_rule(vm.get(r.handle), r) for r in restored):
                raise Fail(EX_INCOMPLETE, "the restored rules differ from their originals")
            save(restored, False)
        except TargetGone:
            raise
        except (Fail, OSError) as undo:
            raise Fail(EX_INCOMPLETE, "%s; restoring the previous rules failed too: %s. The guest may "
                       "have only some of its rules" % (e, undo))
        raise Fail(e.code, "%s; the guest has the rules it had before" % e)
    try:
        save(final, False)
    except OSError as e:
        raise Fail(EX_INCOMPLETE, "the VM was updated, but the state could not be written: %s. "
                   "The next run will attempt recovery" % e.strerror)
    return change, final, others


def with_vm(target, timeout, action):
    fd = find_vm_fd(target.pid)
    with Tracee(target, timeout) as tracee:
        if check_process(target.pid) != target or find_vm_fd(target.pid) != fd:
            raise Fail(EX_TARGET, "VM identity or fd changed during lookup")
        with KvmVm(tracee, fd) as vm:
            return action(vm)


def show(target):
    return "process %d (%s)" % (target.pid, target.name or "no name")


def print_notes(notes):
    for note in notes:
        print("note: " + note, file=sys.stderr)


def change_guest(args, want, notes, target, states):
    """apply and remove: want is what the guest should hold afterwards."""
    recorded = states.load(target)
    everything = getattr(args, "all", False)
    if args.dry_run:
        find_vm_fd(target.pid)
        change = compare(recorded[0] if recorded else [], want)
        print("dry run for %s, by the recorded state; the guest was not asked or changed" % show(target))
        for word, rules in (("keep", change.keep), ("unregister", change.drop), ("register", change.add)):
            for rule in rules:
                print("  would %s %s" % (word, describe(rule)))
        print_notes(notes)
        return EX_OK
    if not want and recorded is None and not everything:
        # Whatever the guest has, nothing says that it is ours. No reason to stop QEMU.
        print("%s: no rules are staged or recorded; nothing to do" % show(target))
        return EX_OK
    change, final, others = with_vm(target, args.timeout, lambda vm: reconcile(
        vm, recorded, want, lambda rules, interrupted: states.save(target, rules, interrupted),
        everything))
    print("%s: %d kept, %d registered, %d unregistered"
          % (show(target), len(change.keep), len(change.add), len(change.drop)))
    for rule in final:
        print("  handle=%d %s" % (rule.handle, describe(rule)))
    print_notes(notes + ["handle %d is not ours and was left alone: gpa=0x%x size=0x%x"
                         % (r.handle, r.gpa, r.size) for r in others])
    return EX_OK


def cmd_apply(args):
    # The state lock comes first, so two runs cannot apply their manifests in the wrong order.
    with StateDir(args.state_dir, args.timeout, create=not args.dry_run) as states:
        rules, notes = load_staged(args.interface_dir, args.timeout)
        target = resolve_target(args)
        if not args.dry_run:
            states.forget_dead()
        return change_guest(args, rules, notes, target, states)


def cmd_remove(args):
    with StateDir(args.state_dir, args.timeout, create=not args.dry_run) as states:
        return change_guest(args, [], [], resolve_target(args), states)


def cmd_status(args):
    with StateDir(args.state_dir, args.timeout, create=False) as states:
        target = resolve_target(args)
        try:
            want, problem = load_staged(args.interface_dir, args.timeout)[0], None
        except Fail as e:
            want, problem = [], str(e)
        recorded = states.load(target)
        have, others = recorded[0] if recorded else [], []
        if args.verify:
            have, others = with_vm(target, args.timeout,
                                   lambda vm: rules_in_kernel(vm, recorded, want))
        change = compare(have, want)
        in_sync = not (problem or change.drop or change.add or (recorded and recorded[1] and not args.verify))
    if args.json:
        def public(rules):
            return [dict(zip(IDENTITY, r), handle=r.handle) for r in rules]
        json.dump({"pid": target.pid, "domain": target.name, "verified": args.verify, "in_sync": in_sync,
                   "interrupted": bool(recorded and recorded[1]), "staging_error": problem,
                   "applied": public(change.keep), "stale": public(change.drop),
                   "missing": public(change.add), "not_ours": public(others)},
                  sys.stdout, indent=2, sort_keys=True)
        sys.stdout.write("\n")
        return EX_OK if in_sync else EX_DIFFERS
    print("%s: %s (%s)" % (show(target), "in sync" if in_sync else "NOT in sync",
                           "read from the kernel" if args.verify else "by the recorded state"))
    for word, rules in (("applied", change.keep), ("stale", change.drop), ("missing", change.add),
                        ("not ours", others)):
        for rule in rules:
            print("  %-8s handle=%s %s" % (word, rule.handle or "-", describe(rule)))
    if problem:
        print("  staged rules cannot be used: %s" % problem)
    if recorded and recorded[1]:
        print("  the last run was interrupted; run apply again")
    return EX_OK if in_sync else EX_DIFFERS


def cmd_check(args):
    rules, notes = load_staged(args.interface_dir, args.timeout)
    print("%d staged rule(s) are valid: %s" % (len(rules), args.interface_dir))
    for rule in rules:
        print("  " + describe(rule))
    print_notes(notes)
    return EX_OK


def cmd_check_paths(args):
    """Module preflight. Walk all existing components before staging or installing."""
    if args.domain is not None:
        check_domain_name(args.domain)
    for path in args.directories:
        with contextlib.suppress(FileNotFoundError):
            os.close(open_dir(path))
    return EX_OK


def cmd_cleanup(args):
    with StateDir(args.state_dir, args.timeout, create=False) as states:
        print("deleted the state of %d process(es) that no longer exist" % states.forget_dead())
    return EX_OK


def cmd_abi(args):
    print("ABI-TAG=kvm-mmio-read-emu size=%d register=0x%08x unregister=0x%08x get=0x%08x"
          % (EMU.size, KVM_REGISTER_MMIO_READ_EMU, KVM_UNREGISTER_MMIO_READ_EMU, KVM_GET_MMIO_READ_EMU))
    return EX_OK


def require_root():
    if os.geteuid() != 0:
        raise Fail(EX_REFUSED, "run as root for guest access or state cleanup")


def build_parser():
    p = argparse.ArgumentParser(
        prog="stealthvm-mmio-applier",
        description="Register the staged MMIO read-emulation rules in a running QEMU/KVM guest.")
    p.add_argument("--interface-dir", default=INTERFACE_DIR, help="staged rules (default: %(default)s)")
    p.add_argument("--state-dir", default=STATE_DIR, help="applied state (default: %(default)s)")
    p.add_argument("--timeout", type=float, default=10.0, metavar="SECONDS",
                   help="how long to wait for a lock or for QEMU's main thread (default: %(default)s)")
    sub = p.add_subparsers(dest="command", required=True)

    def command(name, func, text, guest=False, dry_run=False):
        c = sub.add_parser(name, help=text, description=text)
        c.set_defaults(func=func)
        if guest:
            who = c.add_mutually_exclusive_group(required=True)
            who.add_argument("--domain", metavar="NAME", help="libvirt domain name")
            who.add_argument("--pid", type=int, help="PID of the QEMU process")
        if dry_run:
            c.add_argument("--dry-run", action="store_true",
                           help="show what would change; do not attach to QEMU")
        return c

    command("apply", cmd_apply, "make the guest hold exactly the staged rules", True, True)
    remove = command("remove", cmd_remove, "unregister the rules that this tool registered", True, True)
    remove.add_argument("--all", action="store_true",
                        help="also unregister rules that this tool does not know")
    status = command("status", cmd_status, "compare the staged rules with the guest", True)
    status.add_argument("--verify", action="store_true", help="ask the kernel (attaches to QEMU)")
    status.add_argument("--json", action="store_true")
    command("check", cmd_check, "validate the staged rules only")
    paths = command("check-paths", cmd_check_paths, "check installation directories without creating them")
    paths.add_argument("--domain")
    paths.add_argument("directories", nargs="+", metavar="DIR")
    command("cleanup", cmd_cleanup, "delete the state of QEMU processes that no longer exist")
    command("abi", cmd_abi, "print the ioctl numbers and the structure size")
    return p


def main(argv):
    for stream in (sys.stdout, sys.stderr):
        stream.reconfigure(errors="backslashreplace")
    args = build_parser().parse_args(argv)
    try:
        if not math.isfinite(args.timeout) or args.timeout < 0:
            raise Fail(EX_USAGE, "--timeout must be finite and nonnegative")
        if ((args.command in ("apply", "remove") and not args.dry_run)
                or args.command == "cleanup" or (args.command == "status" and args.verify)):
            require_root()
        return args.func(args)
    except Fail as e:
        print("error: %s" % e, file=sys.stderr)
        return e.code
    except OSError as e:
        print("error: %s" % e, file=sys.stderr)
        return EX_INVALID


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
