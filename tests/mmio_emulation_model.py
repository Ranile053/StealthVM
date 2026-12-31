#!/usr/bin/env python3
# tests/mmio_emulation_model.py -- StealthVM R23 ws2b
#
# Pure-Python behavioural model of the in-kernel MMIO read-emulation served by
# patches/host-mmio/0001-kvm-vfio-mmio-read-emulation.patch (virt/kvm/mmio_emu.c).
# It mirrors the kernel semantics line-for-line so the policy can be exercised
# and regression-tested on any host (no kernel build, no /dev/kvm):
#
#   validate()  <- mmio_emu_validate() + the register-time overlap check
#   fill()      <- mmio_emu_fill()      (zero-fill / REPEAT)
#   read()      <- mmio_emu_read()      (full-containment, boundary-crossing)
#   write()     <- mmio_emu_write()     (accept+discard / WRITE_PASSTHROUGH)
#
# Run standalone for the self-test (exit 0 pass / 1 fail), or import the model
# from the shell gate. Stdlib only; run with `python3 -I`.
#
# Kernel constants mirrored here (keep in sync with virt/kvm/mmio_emu.c and
# scripts/host/mmio_emulation_ctl.py).
import sys

MAX_SIZE = 16 << 20   # KVM_MMIO_EMU_MAX_SIZE  (16 MiB range window cap)
MAX_BLOB = 64 << 10   # KVM_MMIO_EMU_MAX_BLOB  (64 KiB response blob cap)
ALIGN = 8             # KVM_MMIO_EMU_ALIGN     (base/size alignment, bytes)
INT_MAX = 0x7FFFFFFF
U64_MAX = (1 << 64) - 1

FLAG_REPEAT = 1 << 0            # KVM_MMIO_READ_EMU_REPEAT
FLAG_WRITE_PASSTHROUGH = 1 << 1  # KVM_MMIO_READ_EMU_WRITE_PASSTHROUGH
VALID_FLAGS = FLAG_REPEAT | FLAG_WRITE_PASSTHROUGH


class Rule:
    """One registered range -> blob mapping (a kvm_mmio_emu_rule)."""

    __slots__ = ("gpa", "size", "blob", "flags", "handle",
                 "vfio_fd", "bar_index", "bar_offset")

    def __init__(self, gpa, size, blob, flags=0, handle=0,
                 vfio_fd=-1, bar_index=0xFFFFFFFF, bar_offset=0):
        self.gpa = gpa
        self.size = size
        self.blob = bytes(blob)
        self.flags = flags
        self.handle = handle
        self.vfio_fd = vfio_fd
        self.bar_index = bar_index
        self.bar_offset = bar_offset

    @property
    def blob_len(self):
        return len(self.blob)


def validate(gpa, size, blob_len, flags):
    """Raise ValueError if the kernel would reject this registration.

    Mirrors mmio_emu_validate() (fail-closed)."""
    if flags & ~VALID_FLAGS:
        raise ValueError("unknown flag bits set: 0x%x" % (flags & ~VALID_FLAGS))
    if size == 0 or blob_len == 0:
        raise ValueError("zero-length range or blob")
    if size > MAX_SIZE or size > INT_MAX:
        raise ValueError("range size %d over cap %d" % (size, MAX_SIZE))
    if blob_len > MAX_BLOB or blob_len > size:
        raise ValueError("blob_len %d over cap/size" % blob_len)
    if gpa % ALIGN or size % ALIGN:
        raise ValueError("gpa/size not %d-byte aligned" % ALIGN)
    if gpa + size > U64_MAX:    # check_add_overflow() also refuses an end of 2^64
        raise ValueError("gpa+size wraps u64")


def overlaps(a, b):
    """True if two ranges intersect (register would return -EEXIST)."""
    return a.gpa < b.gpa + b.size and b.gpa < a.gpa + a.size


def fill(rule, off, length):
    """Return `length` response bytes starting at byte offset `off` in range.

    Mirrors mmio_emu_fill(): blob[off] in-blob; past blob_len either wrap
    (REPEAT) or zero-fill."""
    out = bytearray(length)
    blen = rule.blob_len
    for i in range(length):
        pos = off + i
        if pos < blen:
            out[i] = rule.blob[pos]
        elif rule.flags & FLAG_REPEAT:
            out[i] = rule.blob[pos % blen]
        else:
            out[i] = 0
    return bytes(out)


def contains(rule, addr, length):
    """Whole access [addr, addr+length) inside [gpa, gpa+size)?"""
    if length <= 0:
        return False
    end = addr + length
    if end < addr:            # overflow guard (mirrors check_add_overflow)
        return False
    return addr >= rule.gpa and end <= rule.gpa + rule.size


def read(rule, addr, length):
    """Model mmio_emu_read(). Return (served, value_bytes).

    served False => -EOPNOTSUPP in the kernel => falls through to the stock
    path (userspace/device passthrough)."""
    if not contains(rule, addr, length):
        return (False, None)
    return (True, fill(rule, addr - rule.gpa, length))


def write(rule, addr, length):
    """Model mmio_emu_write(). Return "drop" | "passthrough"."""
    if rule.flags & FLAG_WRITE_PASSTHROUGH:
        return "passthrough"
    if not contains(rule, addr, length):
        return "passthrough"   # boundary-crossing falls through like a read
    return "drop"              # default: accept + discard


class Registry:
    """A VM's rule table: register/get/unregister with overlap rejection and
    nonzero handle allocation (mirrors the slots_lock-guarded list)."""

    def __init__(self):
        self.rules = []
        self._next = 0

    def register(self, gpa, size, blob, flags=0, **meta):
        validate(gpa, size, len(blob), flags)
        cand = Rule(gpa, size, blob, flags=flags, **meta)
        for r in self.rules:
            if overlaps(r, cand):
                raise ValueError("overlaps existing handle %d" % r.handle)
        self._next += 1
        if self._next == 0:
            self._next = 1
        used = {r.handle for r in self.rules}
        while self._next in used or self._next == 0:
            self._next += 1
        cand.handle = self._next
        self.rules.append(cand)
        return cand.handle

    def get(self, handle):
        for r in self.rules:
            if r.handle == handle:
                return r
        return None

    def unregister(self, handle):
        for i, r in enumerate(self.rules):
            if r.handle == handle:
                del self.rules[i]
                return True
        return False

    def dispatch_read(self, addr, length):
        """How the KVM_MMIO_BUS would resolve a read: first containing rule
        serves it, else passthrough."""
        for r in self.rules:
            served, val = read(r, addr, length)
            if served:
                return (True, val)
        return (False, None)


# ---------------------------------------------------------------------------
# Self-test
# ---------------------------------------------------------------------------
def _le(val, n):
    return val.to_bytes(n, "little")


def self_test():
    checks = []

    def ok(name, cond):
        checks.append((name, bool(cond)))

    # A deterministic 128-byte fixture: byte i == i (so scalar reads are
    # trivially predictable) -- models a StealthVM binary blob fixture.
    blob = bytes(range(128))
    reg = Registry()
    h = reg.register(0x10000000, 128, blob, vfio_fd=-1, bar_index=2)
    r = reg.get(h)
    ok("register returns nonzero handle", h != 0)

    # 1/2/4/8-byte reads at assorted in-range offsets are byte-exact.
    for off, n in [(0, 1), (1, 1), (0, 2), (2, 2), (0, 4), (16, 4),
                   (0, 8), (8, 8), (120, 8), (127, 1)]:
        served, val = reg.dispatch_read(0x10000000 + off, n)
        want = _le(int.from_bytes(blob[off:off + n], "little"), n)
        ok("read off=%d len=%d -> blob bytes" % (off, n),
           served and val == blob[off:off + n] == want)

    # Boundary-crossing: starts in range, ends past it -> NOT served
    # (falls through to passthrough), never half-emulated.
    served, val = reg.dispatch_read(0x10000000 + 124, 8)
    ok("boundary-crossing read falls through", not served and val is None)

    # Fully-outside read -> passthrough.
    served, _ = reg.dispatch_read(0x10000000 + 128, 4)
    ok("read past range is passthrough", not served)
    served, _ = reg.dispatch_read(0x0FFFFFF0, 4)
    ok("read before range is passthrough", not served)

    # Write policy: default drop (in range), passthrough when crossing.
    ok("in-range write dropped by default", write(r, 0x10000000, 4) == "drop")
    ok("boundary-crossing write passes through",
       write(r, 0x10000000 + 126, 4) == "passthrough")

    # WRITE_PASSTHROUGH flag: in-range write passes through.
    hp = reg.register(0x20000000, 64, bytes(64),
                      flags=FLAG_WRITE_PASSTHROUGH)
    ok("WRITE_PASSTHROUGH write passes through",
       write(reg.get(hp), 0x20000000, 4) == "passthrough")

    # Length-overflow policy: a range larger than the blob.
    reg2 = Registry()
    hz = reg2.register(0x30000000, 64, bytes([0xAB, 0xCD]))  # zero-fill default
    served, val = read(reg2.get(hz), 0x30000000, 8)
    ok("zero-fill past blob", served and val == bytes([0xAB, 0xCD, 0, 0, 0, 0, 0, 0]))
    reg3 = Registry()
    hr = reg3.register(0x30000000, 64, bytes([0xAB, 0xCD]), flags=FLAG_REPEAT)
    served, val = read(reg3.get(hr), 0x30000000, 8)
    ok("REPEAT wraps blob", served and val == bytes([0xAB, 0xCD] * 4))

    # Multiple non-overlapping rules coexist and each serves its own range.
    regm = Registry()
    h1 = regm.register(0x40000000, 32, bytes([0x11] * 32))
    h2 = regm.register(0x40000020, 32, bytes([0x22] * 32))  # adjacent, no gap
    ok("adjacent non-overlapping rules both register", h1 and h2 and h1 != h2)
    ok("rule 1 serves its range", regm.dispatch_read(0x40000000, 1)[1] == b"\x11")
    ok("rule 2 serves its range", regm.dispatch_read(0x40000020, 1)[1] == b"\x22")

    # Overlap is rejected.
    try:
        regm.register(0x40000010, 32, bytes([0x33] * 32))
        ok("overlap rejected", False)
    except ValueError:
        ok("overlap rejected", True)

    # Zero-length and zero-blob rejected.
    for bad in [dict(gpa=0x50000000, size=0, blob=b"\x00"),
                dict(gpa=0x50000000, size=8, blob=b"")]:
        try:
            Registry().register(**bad)
            ok("zero len/blob rejected %r" % bad, False)
        except ValueError:
            ok("zero len/blob rejected", True)

    # Over-cap rejected.
    try:
        validate(0, (16 << 20) + 8, 8, 0)
        ok("over-size-cap rejected", False)
    except ValueError:
        ok("over-size-cap rejected", True)
    try:
        validate(0, 128 << 10, (64 << 10) + 8, 0)
        ok("over-blob-cap rejected", False)
    except ValueError:
        ok("over-blob-cap rejected", True)

    # Misalignment rejected.
    try:
        validate(0x1004, 8, 8, 0)
        ok("misaligned gpa rejected", False)
    except ValueError:
        ok("misaligned gpa rejected", True)
    try:
        validate(0x1000, 12, 8, 0)
        ok("misaligned size rejected", False)
    except ValueError:
        ok("misaligned size rejected", True)

    # blob_len > size rejected.
    try:
        validate(0x1000, 8, 16, 0)
        ok("blob_len>size rejected", False)
    except ValueError:
        ok("blob_len>size rejected", True)

    # Unknown flag bits rejected.
    try:
        validate(0x1000, 8, 8, 0x4)
        ok("unknown flag rejected", False)
    except ValueError:
        ok("unknown flag rejected", True)

    # Unregister: after removal the range is no longer matched (passthrough).
    regu = Registry()
    hu = regu.register(0x60000000, 16, bytes([0x5A] * 16))
    ok("registered range matched before unregister",
       regu.dispatch_read(0x60000000, 1)[0])
    ok("unregister returns True", regu.unregister(hu))
    ok("range no longer matched after unregister",
       not regu.dispatch_read(0x60000000, 1)[0])
    ok("unregister unknown handle returns False", not regu.unregister(999))

    return checks


def main(argv):
    checks = self_test()
    failed = [n for n, good in checks if not good]
    for name, good in checks:
        print("%s  %s" % ("ok  " if good else "FAIL", name))
    print("")
    print("mmio_emulation_model: %d/%d checks passed" %
          (len(checks) - len(failed), len(checks)))
    if failed:
        print("FAIL: %d model check(s) failed" % len(failed), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

