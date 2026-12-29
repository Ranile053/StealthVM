#!/usr/bin/env python3
# scripts/host/mmio_emulation_ctl.py -- StealthVM R23 ws2b
#
# Userspace control + validation front-end for the opt-in in-kernel MMIO
# read-emulation facility (patches/host-mmio/, CONFIG_KVM_VFIO_MMIO_EMU).
#
# The kernel registration itself is a VM ioctl (KVM_REGISTER_MMIO_READ_EMU on
# the KVM VM fd), which only a privileged applier holding that fd can issue.
# This tool is the control plane one layer above it: it reads a blob fixture
# file, validates every rule EXACTLY as the kernel does (fail-closed, so bad
# input never reaches an ioctl), assigns a handle, and records the rule in an
# "interface directory" as JSON -- a manifest store a privileged applier (or
# the VMM hook) consumes to issue the real ioctls. Because the directory is
# injectable with --interface-dir, the whole control plane is unit-testable on
# any host (Windows Git Bash included) with no kernel and no /dev/kvm.
#
# Subcommands:
#   register    validate a blob + range and record a rule (prints the handle)
#   get         print one recorded rule by --handle
#   list        list recorded rules
#   unregister  remove a recorded rule by --handle
#   manifest    emit one aggregate JSON manifest of all recorded rules
#
# Stdlib only; run untrusted-input-safe with `python3 -I`.
#
# Exit codes: 0 ok | 1 validation/runtime error (fail-closed) | 2 usage error.
import argparse
import hashlib
import json
import os
import sys
import tempfile
import time

# Kernel constants mirrored from virt/kvm/mmio_emu.c (keep in sync).
MAX_SIZE = 16 << 20      # KVM_MMIO_EMU_MAX_SIZE  (16 MiB range window)
MAX_BLOB = 64 << 10      # KVM_MMIO_EMU_MAX_BLOB  (64 KiB response blob)
ALIGN = 8                # KVM_MMIO_EMU_ALIGN
INT_MAX = 0x7FFFFFFF
U64_MAX = (1 << 64) - 1

FLAG_BITS = {
    "repeat": 1 << 0,              # KVM_MMIO_READ_EMU_REPEAT
    "write-passthrough": 1 << 1,   # KVM_MMIO_READ_EMU_WRITE_PASSTHROUGH
}
VALID_FLAGS = 0
for _b in FLAG_BITS.values():
    VALID_FLAGS |= _b

RULE_PREFIX = "rule-"
RULE_SUFFIX = ".json"
MANIFEST_VERSION = "stealthvm-mmio-emu-1"


class CtlError(Exception):
    """A fail-closed validation or runtime error (maps to exit 1)."""


def parse_int(text, what):
    try:
        return int(str(text), 0)
    except (TypeError, ValueError):
        raise CtlError("%s: not an integer: %r" % (what, text))


def parse_flags(text):
    """'repeat,write-passthrough' -> (mask, [names]); '' -> (0, [])."""
    names = []
    mask = 0
    for tok in (text or "").split(","):
        tok = tok.strip()
        if not tok:
            continue
        if tok not in FLAG_BITS:
            raise CtlError("unknown flag %r (known: %s)"
                           % (tok, ", ".join(sorted(FLAG_BITS))))
        mask |= FLAG_BITS[tok]
        names.append(tok)
    return mask, names


def validate_rule(gpa, size, blob_len, flags_mask):
    """Raise CtlError if the kernel's mmio_emu_validate() would reject it."""
    if flags_mask & ~VALID_FLAGS:
        raise CtlError("unknown flag bits: 0x%x" % (flags_mask & ~VALID_FLAGS))
    if size == 0:
        raise CtlError("size must be > 0")
    if blob_len == 0:
        raise CtlError("blob is empty")
    if size > MAX_SIZE or size > INT_MAX:
        raise CtlError("size %d exceeds cap %d (16 MiB)" % (size, MAX_SIZE))
    if blob_len > MAX_BLOB:
        raise CtlError("blob length %d exceeds cap %d (64 KiB)"
                       % (blob_len, MAX_BLOB))
    if blob_len > size:
        raise CtlError("blob length %d exceeds range size %d" % (blob_len, size))
    if gpa % ALIGN:
        raise CtlError("gpa 0x%x not %d-byte aligned" % (gpa, ALIGN))
    if size % ALIGN:
        raise CtlError("size %d not a multiple of %d" % (size, ALIGN))
    if gpa < 0 or gpa > U64_MAX:
        raise CtlError("gpa out of u64 range")
    if gpa + size > U64_MAX + 1:
        raise CtlError("gpa+size wraps u64")


def overlaps(a_gpa, a_size, b_gpa, b_size):
    return a_gpa < b_gpa + b_size and b_gpa < a_gpa + a_size


def rule_path(interface_dir, handle):
    return os.path.join(interface_dir, "%s%d%s" % (RULE_PREFIX, handle, RULE_SUFFIX))


def load_rules(interface_dir):
    """Return a list of rule dicts sorted by handle. Missing dir -> error."""
    if not os.path.isdir(interface_dir):
        raise CtlError("interface dir not found: %s" % interface_dir)
    rules = []
    for name in sorted(os.listdir(interface_dir)):
        if not (name.startswith(RULE_PREFIX) and name.endswith(RULE_SUFFIX)):
            continue
        path = os.path.join(interface_dir, name)
        try:
            with open(path, "r", encoding="utf-8") as f:
                rules.append(json.load(f))
        except (OSError, ValueError) as e:
            raise CtlError("corrupt rule file %s: %s" % (name, e))
    rules.sort(key=lambda r: r.get("handle", 0))
    return rules


def next_handle(rules):
    return (max((r.get("handle", 0) for r in rules), default=0)) + 1


def read_blob(path):
    """Read a fixture blob; refuse anything larger than the cap (fail-closed)."""
    try:
        with open(path, "rb") as f:
            data = f.read(MAX_BLOB + 1)
    except OSError as e:
        raise CtlError("cannot read blob file %s: %s" % (path, e))
    if len(data) > MAX_BLOB:
        raise CtlError("blob file %s larger than cap %d (64 KiB)"
                       % (path, MAX_BLOB))
    return data


def atomic_write_json(path, obj):
    d = os.path.dirname(path) or "."
    fd, tmp = tempfile.mkstemp(dir=d, prefix=".tmp-rule-", suffix=".json")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(obj, f, indent=2, sort_keys=True)
            f.write("\n")
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def cmd_register(args):
    gpa = parse_int(args.gpa, "--gpa")
    size = parse_int(args.size, "--size")
    flags_mask, flag_names = parse_flags(args.flags)

    blob = read_blob(args.blob)
    sha = hashlib.sha256(blob).hexdigest()
    if args.sha256 and args.sha256.lower() != sha:
        raise CtlError("blob sha256 mismatch: expected %s, got %s"
                       % (args.sha256.lower(), sha))
    if args.blob_len is not None:
        want = parse_int(args.blob_len, "--blob-len")
        if want != len(blob):
            raise CtlError("blob length mismatch: --blob-len=%d, file has %d"
                           % (want, len(blob)))

    validate_rule(gpa, size, len(blob), flags_mask)

    vfio_fd = parse_int(args.vfio_fd, "--vfio-fd") if args.vfio_fd is not None else -1
    bar_index = parse_int(args.bar, "--bar") if args.bar is not None else 0xFFFFFFFF
    bar_offset = parse_int(args.bar_offset, "--bar-offset") if args.bar_offset is not None else 0

    os.makedirs(args.interface_dir, exist_ok=True)
    rules = load_rules(args.interface_dir)
    for r in rules:
        if overlaps(gpa, size, r["gpa"], r["size"]):
            raise CtlError("range [0x%x+0x%x) overlaps handle %d [0x%x+0x%x)"
                           % (gpa, size, r["handle"], r["gpa"], r["size"]))

    handle = next_handle(rules)
    rule = {
        "handle": handle,
        "gpa": gpa,
        "size": size,
        "blob_len": len(blob),
        "blob_sha256": sha,
        "blob_hex": blob.hex(),
        "flags": flag_names,
        "flags_mask": flags_mask,
        "vfio_fd": vfio_fd,
        "bdf": args.bdf or "",
        "bar_index": bar_index,
        "bar_offset": bar_offset,
        "created": int(time.time()),
    }
    atomic_write_json(rule_path(args.interface_dir, handle), rule)

    if args.json:
        json.dump(rule, sys.stdout, indent=2, sort_keys=True)
        sys.stdout.write("\n")
    else:
        print("registered handle=%d gpa=0x%x size=0x%x blob_len=%d flags=%s"
              % (handle, gpa, size, len(blob), ",".join(flag_names) or "-"))
    return 0


def _public(rule):
    """Rule view without the (potentially sensitive) blob bytes."""
    r = dict(rule)
    r.pop("blob_hex", None)
    return r


def cmd_get(args):
    handle = parse_int(args.handle, "--handle")
    for r in load_rules(args.interface_dir):
        if r.get("handle") == handle:
            out = r if args.show_blob else _public(r)
            json.dump(out, sys.stdout, indent=2, sort_keys=True)
            sys.stdout.write("\n")
            return 0
    raise CtlError("no rule with handle %d" % handle)


def cmd_list(args):
    rules = load_rules(args.interface_dir)
    if args.json:
        json.dump([_public(r) for r in rules], sys.stdout, indent=2, sort_keys=True)
        sys.stdout.write("\n")
        return 0
    if not rules:
        print("(no rules registered in %s)" % args.interface_dir)
        return 0
    print("%-6s %-18s %-10s %-8s %-8s %s"
          % ("handle", "gpa", "size", "blob_len", "vfio_fd", "flags"))
    for r in rules:
        print("%-6d 0x%-16x 0x%-8x %-8d %-8d %s"
              % (r["handle"], r["gpa"], r["size"], r["blob_len"],
                 r.get("vfio_fd", -1), ",".join(r.get("flags", [])) or "-"))
    return 0


def cmd_unregister(args):
    handle = parse_int(args.handle, "--handle")
    path = rule_path(args.interface_dir, handle)
    if not os.path.isfile(path):
        raise CtlError("no rule with handle %d" % handle)
    try:
        os.unlink(path)
    except OSError as e:
        raise CtlError("cannot remove rule %d: %s" % (handle, e))
    print("unregistered handle=%d" % handle)
    return 0


def cmd_manifest(args):
    rules = load_rules(args.interface_dir)
    manifest = {
        "version": MANIFEST_VERSION,
        "interface_dir": os.path.abspath(args.interface_dir),
        "generated": int(time.time()),
        "rule_count": len(rules),
        "rules": rules,
    }
    text = json.dumps(manifest, indent=2, sort_keys=True) + "\n"
    if args.out:
        try:
            with open(args.out, "w", encoding="utf-8") as f:
                f.write(text)
        except OSError as e:
            raise CtlError("cannot write manifest %s: %s" % (args.out, e))
        print("wrote manifest: %s (%d rule(s))" % (args.out, len(rules)))
    else:
        sys.stdout.write(text)
    return 0


def build_parser():
    p = argparse.ArgumentParser(
        prog="mmio_emulation_ctl.py",
        description="Control/validation front-end for in-kernel MMIO "
                    "read-emulation of VFIO QA test devices (StealthVM R23 ws2b).")
    p.add_argument("--interface-dir", required=True,
                   help="manifest/interface directory for recorded rules")
    sub = p.add_subparsers(dest="cmd", required=True)

    r = sub.add_parser("register", help="validate + record a rule")
    r.add_argument("--gpa", required=True, help="guest-physical base (dec or 0x..)")
    r.add_argument("--size", required=True, help="range size in bytes (mult. of 8)")
    r.add_argument("--blob", required=True, help="path to the response blob file")
    r.add_argument("--blob-len", help="assert the blob file is exactly this many bytes")
    r.add_argument("--sha256", help="assert the blob's SHA-256 (hex)")
    r.add_argument("--flags", default="",
                   help="comma list: %s" % ",".join(sorted(FLAG_BITS)))
    r.add_argument("--vfio-fd", help="VFIO device fd (informational)")
    r.add_argument("--bdf", help="PCI BDF of the device (informational)")
    r.add_argument("--bar", help="VFIO BAR index (informational)")
    r.add_argument("--bar-offset", help="offset within the BAR (informational)")
    r.add_argument("--json", action="store_true", help="print the rule as JSON")
    r.set_defaults(func=cmd_register)

    g = sub.add_parser("get", help="print one rule by handle")
    g.add_argument("--handle", required=True)
    g.add_argument("--show-blob", action="store_true",
                   help="include blob_hex in the output")
    g.set_defaults(func=cmd_get)

    ls = sub.add_parser("list", help="list recorded rules")
    ls.add_argument("--json", action="store_true")
    ls.set_defaults(func=cmd_list)

    u = sub.add_parser("unregister", help="remove one rule by handle")
    u.add_argument("--handle", required=True)
    u.set_defaults(func=cmd_unregister)

    m = sub.add_parser("manifest", help="emit an aggregate JSON manifest")
    m.add_argument("--out", help="write to this file instead of stdout")
    m.set_defaults(func=cmd_manifest)
    return p


def main(argv):
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        return args.func(args)
    except CtlError as e:
        print("error: %s" % e, file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

