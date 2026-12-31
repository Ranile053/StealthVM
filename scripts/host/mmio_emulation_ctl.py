#!/usr/bin/env python3
# scripts/host/mmio_emulation_ctl.py -- StealthVM R23 ws2b
#
# Userspace control + validation front-end for the opt-in in-kernel MMIO
# read-emulation facility in patches/kvm/host-mmio-read-emulation.patch
# (CONFIG_KVM_VFIO_MMIO_EMU).
#
# The kernel registration itself is a VM ioctl (KVM_REGISTER_MMIO_READ_EMU on
# the KVM VM fd), issued in the VM creator's address space by the applier.
# This tool is the control plane one layer above it: it reads a blob fixture
# file, makes the kernel's own range and size checks (fail-closed, so bad input
# never reaches an ioctl), assigns a handle, and records the rule in an
# "interface directory" as JSON -- a manifest store a privileged applier (or
# the VMM hook) consumes to issue the real ioctls. A rule that passes here can
# still be refused by the kernel, e.g. because of an existing range. Because the
# directory is injectable with --interface-dir, the whole control plane is
# unit-testable on any host (Windows Git Bash included) with no kernel and no
# /dev/kvm.
#
# Subcommands:
#   register    validate a blob + range and record a rule (prints the handle)
#   get         print one recorded rule by --handle
#   list        list recorded rules
#   unregister  remove a recorded rule by --handle
#   manifest    emit one aggregate JSON manifest of all recorded rules
#   apply       replace the managed rules and manifest.json (module 39)
#   clean       remove the managed rules and manifest.json (module 39)
#
# Every subcommand holds a lock on the interface directory, so two of them never
# pick the same handle or overlapping ranges. apply and clean change everything
# or nothing: the old files are backed up inside the directory first, and put
# back after an error. If the process is killed halfway, the next command that
# takes the lock puts them back.
#
# "Managed" are the rule files that apply wrote itself: manifest.json lists their
# handles, and the file still has the content recorded there. Any other
# rule-*.json belongs to somebody else and is never changed or removed.
#
# Stdlib only; run untrusted-input-safe with `python3 -I`.
#
# Exit codes: 0 ok | 1 validation/runtime error (fail-closed) | 2 usage error.
import argparse
import contextlib
import filecmp
import hashlib
import json
import os
import shutil
import sys
import tempfile
import time

try:
    import fcntl
except ImportError:         # Windows, where only the tests run
    fcntl = None
    import msvcrt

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
MANIFEST_NAME = "manifest.json"
MANIFEST_VERSION = "stealthvm-mmio-emu-1"
TMP_PREFIX = ".tmp-rule-"
BACKUP_PREFIX = ".backup-"
JOURNAL_NAME = "journal"
LOCK_TIMEOUT = 30           # seconds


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
    if gpa + size > U64_MAX:    # check_add_overflow() also refuses an end of 2^64
        raise CtlError("gpa+size wraps u64")


def overlaps(a_gpa, a_size, b_gpa, b_size):
    return a_gpa < b_gpa + b_size and b_gpa < a_gpa + a_size


def rule_name(handle):
    return "%s%d%s" % (RULE_PREFIX, handle, RULE_SUFFIX)


def _try_lock(f):
    try:
        if fcntl:
            fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
        else:
            msvcrt.locking(f.fileno(), msvcrt.LK_NBLCK, 1)
        return True
    except OSError:
        return False


@contextlib.contextmanager
def interface_lock(interface_dir):
    """Hold the directory for one command, and undo a publish that was killed."""
    if not os.path.isdir(interface_dir):
        raise CtlError("interface dir not found: %s" % interface_dir)
    try:
        f = open(os.path.join(interface_dir, ".lock"), "a+b")
    except OSError as e:
        raise CtlError("cannot lock %s: %s" % (interface_dir, e))
    with f:                 # closing the file releases the lock
        deadline = time.monotonic() + LOCK_TIMEOUT
        while not _try_lock(f):
            if time.monotonic() > deadline:
                raise CtlError("%s is still locked by another process after %d s"
                               % (interface_dir, LOCK_TIMEOUT))
            time.sleep(0.02)
        # With the lock held, whatever is still here was left by a killed command.
        for name in sorted(os.listdir(interface_dir)):
            path = os.path.join(interface_dir, name)
            if name.startswith(BACKUP_PREFIX):
                if restore(interface_dir, path):
                    print("note: undid an interrupted publish in %s" % interface_dir,
                          file=sys.stderr)
            elif name.startswith(TMP_PREFIX):
                os.unlink(path)
        yield


def load_rule_files(interface_dir):
    """Return {file name: rule dict} for every rule-*.json in the directory."""
    rules = {}
    for name in sorted(os.listdir(interface_dir)):
        if not (name.startswith(RULE_PREFIX) and name.endswith(RULE_SUFFIX)):
            continue
        try:
            with open(os.path.join(interface_dir, name), "r", encoding="utf-8") as f:
                rule = json.load(f)
            # the overlap check and the numbering depend on these
            if not all(isinstance(rule[key], int) for key in ("handle", "gpa", "size")):
                raise ValueError("handle, gpa and size must be integers")
        except (OSError, ValueError, KeyError, TypeError) as e:
            raise CtlError("corrupt rule file %s: %r" % (name, e))
        rules[name] = rule
    return rules


def load_rules(interface_dir):
    """Return a list of rule dicts sorted by handle."""
    return sorted(load_rule_files(interface_dir).values(), key=lambda r: r["handle"])


def next_handle(rules):
    return max((r["handle"] for r in rules), default=0) + 1


def check_overlap(rule, others):
    for r in others:
        if overlaps(rule["gpa"], rule["size"], r["gpa"], r["size"]):
            raise CtlError("range [0x%x+0x%x) overlaps handle %d [0x%x+0x%x)"
                           % (rule["gpa"], rule["size"], r["handle"], r["gpa"], r["size"]))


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


def atomic_write_json(path, obj, mode=0o600):
    d = os.path.dirname(path) or "."
    fd, tmp = tempfile.mkstemp(dir=d, prefix=TMP_PREFIX, suffix=".json")
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as f:
            json.dump(obj, f, indent=2, sort_keys=True)
            f.write("\n")
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def drop_backup(backup):
    """Once the journal is gone, the backup will not be put back any more."""
    with contextlib.suppress(FileNotFoundError):
        os.unlink(os.path.join(backup, JOURNAL_NAME))
    shutil.rmtree(backup, ignore_errors=True)


def restore(interface_dir, backup):
    """Put back the files that publish() saved in backup, then drop the backup.

    Without a journal the publish stopped before it changed anything, or it was
    complete; then only the backup goes. Returns whether there was a journal. If a
    file cannot be put back, the backup stays and the error names it.
    """
    journal = {}
    failed = []
    if os.path.exists(os.path.join(backup, JOURNAL_NAME)):
        with open(os.path.join(backup, JOURNAL_NAME), encoding="utf-8") as f:
            journal = json.load(f)
    for name, existed in sorted(journal.items()):
        path = os.path.join(interface_dir, name)
        saved = os.path.join(backup, name)
        try:
            if existed:
                shutil.copy2(saved, path + ".restore")
                os.replace(path + ".restore", path)
                if not filecmp.cmp(saved, path, shallow=False):
                    raise OSError("content differs")
            elif os.path.lexists(path):
                os.unlink(path)
        except OSError as e:
            failed.append("%s (%s)" % (name, e))
    if failed:
        raise CtlError("could not restore %s; the original files are in %s"
                       % (", ".join(failed), backup))
    drop_backup(backup)
    return bool(journal)


def publish(interface_dir, changes):
    """Write or remove several files, all or none. Call with the lock held.

    changes maps a file name to its new JSON value, or to None to remove it.
    manifest.json comes last: it holds the rules too, so whoever reads it sees
    the complete old set until the complete new set is there.
    """
    names = sorted(changes, key=lambda n: (n == MANIFEST_NAME, n))
    backup = tempfile.mkdtemp(prefix=BACKUP_PREFIX, dir=interface_dir)
    try:
        journal = {}
        for name in names:
            path = os.path.join(interface_dir, name)
            journal[name] = os.path.lexists(path)
            if journal[name]:
                shutil.copy2(path, os.path.join(backup, name))
        atomic_write_json(os.path.join(backup, JOURNAL_NAME), journal)
        for name in names:
            path = os.path.join(interface_dir, name)
            if changes[name] is not None:
                # The manifest contains the same blob bytes as the rule files.
                atomic_write_json(path, changes[name])
            elif journal[name]:
                os.unlink(path)
        drop_backup(backup)
    except BaseException as e:
        restore(interface_dir, backup)
        if isinstance(e, OSError):
            raise CtlError("cannot update %s: %s; the previous files were kept"
                           % (interface_dir, e))
        raise


def build_rule(fields):
    """Validate one rule given as text fields. The handle is assigned later."""
    gpa = parse_int(fields["gpa"], "gpa")
    size = parse_int(fields["size"], "size")
    flags_mask, flag_names = parse_flags(fields.get("flags"))

    blob = read_blob(fields["blob"])
    sha = hashlib.sha256(blob).hexdigest()
    want_sha = fields.get("sha256")
    if want_sha and want_sha.lower() != sha:
        raise CtlError("blob sha256 mismatch: expected %s, got %s"
                       % (want_sha.lower(), sha))
    if fields.get("blob_len") is not None:
        want = parse_int(fields["blob_len"], "blob_len")
        if want != len(blob):
            raise CtlError("blob length mismatch: blob_len=%d, file has %d"
                           % (want, len(blob)))
    validate_rule(gpa, size, len(blob), flags_mask)

    def number(key, default, low, high):
        value = default if fields.get(key) is None else parse_int(fields[key], key)
        if not low <= value <= high:    # the ioctl structure would cut it off
            raise CtlError("%s: %d is not in %d..%d" % (key, value, low, high))
        return value

    return {
        "gpa": gpa,
        "size": size,
        "blob_len": len(blob),
        "blob_sha256": sha,
        "blob_hex": blob.hex(),
        "flags": flag_names,
        "flags_mask": flags_mask,
        "vfio_fd": number("vfio_fd", -1, -1, INT_MAX),
        "bdf": fields.get("bdf") or "",
        "bar_index": number("bar", 0xFFFFFFFF, 0, 0xFFFFFFFF),
        "bar_offset": number("bar_offset", 0, 0, U64_MAX),
        "created": int(time.time()),
    }


SPEC_KEYS = ("gpa", "size", "blob", "flags", "vfio_fd", "bdf", "bar",
             "bar_offset", "sha256", "blob_len")


def parse_spec(spec, base):
    """Read one HOST_MMIO_EMULATION_RULES entry: key=value tokens and blanks.

    There is no quoting, so a value with a blank in it cannot be written. What is
    left of such a value has no known key and is refused, never guessed at.
    """
    fields = {}
    for token in spec.split():
        key, sep, value = token.partition("=")
        if not sep or key not in SPEC_KEYS:
            raise CtlError("cannot read %r in rule %r: expected key=value with one of %s, "
                           "and no value may contain a blank" % (token, spec, ", ".join(SPEC_KEYS)))
        if key in fields:
            raise CtlError("%s is given twice in rule %r" % (key, spec))
        fields[key] = value
    fields = {key: value for key, value in fields.items() if value}
    missing = [key for key in ("gpa", "size", "blob") if key not in fields]
    if missing:
        raise CtlError("rule %r has no %s" % (spec, ", ".join(missing)))
    fields["blob"] = os.path.join(base, fields["blob"])
    return fields


def cmd_register(args):
    rule = build_rule(vars(args))
    os.makedirs(args.interface_dir, exist_ok=True)
    with interface_lock(args.interface_dir):
        rules = load_rules(args.interface_dir)
        check_overlap(rule, rules)
        rule["handle"] = next_handle(rules)
        path = os.path.join(args.interface_dir, rule_name(rule["handle"]))
        if os.path.lexists(path):
            raise CtlError("%s exists but holds another handle" % path)
        atomic_write_json(path, rule)

    if args.json:
        json.dump(rule, sys.stdout, indent=2, sort_keys=True)
        sys.stdout.write("\n")
    else:
        print("registered handle=%d gpa=0x%x size=0x%x blob_len=%d flags=%s"
              % (rule["handle"], rule["gpa"], rule["size"], rule["blob_len"],
                 ",".join(rule["flags"]) or "-"))
    return 0


def _public(rule):
    """Rule view without the (potentially sensitive) blob bytes."""
    r = dict(rule)
    r.pop("blob_hex", None)
    return r


def cmd_get(args):
    handle = parse_int(args.handle, "--handle")
    with interface_lock(args.interface_dir):
        rules = load_rules(args.interface_dir)
    for r in rules:
        if r["handle"] == handle:
            out = r if args.show_blob else _public(r)
            json.dump(out, sys.stdout, indent=2, sort_keys=True)
            sys.stdout.write("\n")
            return 0
    raise CtlError("no rule with handle %d" % handle)


def cmd_list(args):
    with interface_lock(args.interface_dir):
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
    path = os.path.join(args.interface_dir, rule_name(handle))
    with interface_lock(args.interface_dir):
        if not os.path.isfile(path):
            raise CtlError("no rule with handle %d" % handle)
        try:
            os.unlink(path)
        except OSError as e:
            raise CtlError("cannot remove rule %d: %s" % (handle, e))
    print("unregistered handle=%d" % handle)
    return 0


def make_manifest(interface_dir, rules, managed):
    return {
        "version": MANIFEST_VERSION,
        "interface_dir": os.path.abspath(interface_dir),
        "generated": int(time.time()),
        "rule_count": len(rules),
        "rules": sorted(rules, key=lambda r: r["handle"]),
        "managed": sorted(managed),
    }


def managed_rules(interface_dir, files):
    """Return the names in files that an earlier apply wrote and nobody changed.

    A manifest without a "managed" list comes from an older version, which also
    listed the rules of other people. Nothing is guessed in that case.
    """
    path = os.path.join(interface_dir, MANIFEST_NAME)
    try:
        with open(path, encoding="utf-8") as f:
            manifest = json.load(f)
        recorded = {r["handle"]: r for r in manifest["rules"]}
        managed = manifest["managed"]
    except FileNotFoundError:
        return set()
    except (OSError, ValueError, KeyError, TypeError) as e:
        raise CtlError("%s does not say which rules module 39 manages (%r). Nothing was changed; "
                       "remove that file and the stale rule-*.json yourself, then rerun" % (path, e))
    return {rule_name(h) for h in managed
            if h in recorded and files.get(rule_name(h)) == recorded[h]}


def cmd_manifest(args):
    with interface_lock(args.interface_dir):
        files = load_rule_files(args.interface_dir)
        managed = [files[n]["handle"] for n in managed_rules(args.interface_dir, files)]
        manifest = make_manifest(args.interface_dir, list(files.values()), managed)
        if args.out:
            try:
                atomic_write_json(args.out, manifest)
            except OSError as e:
                raise CtlError("cannot write manifest %s: %s" % (args.out, e))
    if args.out:
        print("wrote manifest: %s (%d rule(s))" % (args.out, len(files)))
    else:
        json.dump(manifest, sys.stdout, indent=2, sort_keys=True)
        sys.stdout.write("\n")
    return 0


def note_others(names, what):
    if names:
        print("note: %s %s: not written by module 39, left as it is"
              % (", ".join(sorted(names)), what), file=sys.stderr)


def cmd_apply(args):
    new = [build_rule(parse_spec(spec, args.base)) for spec in args.rule]
    os.makedirs(args.interface_dir, exist_ok=True)
    with interface_lock(args.interface_dir):
        files = load_rule_files(args.interface_dir)
        ours = managed_rules(args.interface_dir, files)
        # Rules that stay in the directory. Appending keeps all of them.
        stay = dict(files) if args.append else {n: r for n, r in files.items() if n not in ours}
        note_others(set(files) - ours, "in the manifest" if args.append else "not in the manifest")
        changes = {n: None for n in files if n not in stay}
        used = {r["handle"] for r in stay.values()}
        placed = list(stay.values())
        handle = max(used, default=0) if args.append else 0
        for rule in new:
            check_overlap(rule, placed)
            handle += 1
            while handle in used or rule_name(handle) in stay:
                handle += 1
            rule["handle"] = handle
            placed.append(rule)
            changes[rule_name(handle)] = rule
        managed = [r["handle"] for r in new]
        if args.append:
            managed += [files[n]["handle"] for n in ours]
        listed = placed if args.append else new
        changes[MANIFEST_NAME] = make_manifest(args.interface_dir, listed, managed)
        publish(args.interface_dir, changes)
    print("published %d rule(s), %d in the manifest: %s"
          % (len(new), len(listed), os.path.join(args.interface_dir, MANIFEST_NAME)))
    return 0


def cmd_clean(args):
    if not os.path.isdir(args.interface_dir):
        print("nothing to remove: no %s" % args.interface_dir)
        return 0
    with interface_lock(args.interface_dir):
        files = load_rule_files(args.interface_dir)
        ours = managed_rules(args.interface_dir, files)
        gone = set(ours)
        if os.path.lexists(os.path.join(args.interface_dir, MANIFEST_NAME)):
            gone.add(MANIFEST_NAME)
        if gone:
            publish(args.interface_dir, dict.fromkeys(gone))
    note_others(set(files) - ours, "in %s" % args.interface_dir)
    print("removed %d file(s) from %s" % (len(gone), args.interface_dir))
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

    a = sub.add_parser("apply", help="replace the managed rules and manifest.json, all or nothing")
    a.add_argument("--rule", action="append", default=[], metavar="SPEC",
                   help="key=value tokens separated by blanks: %s" % " ".join(SPEC_KEYS))
    a.add_argument("--append", action="store_true",
                   help="keep every rule in the directory and add these")
    a.add_argument("--base", default=".", help="directory for relative blob paths")
    a.set_defaults(func=cmd_apply)

    c = sub.add_parser("clean", help="remove the managed rules and manifest.json, all or nothing")
    c.set_defaults(func=cmd_clean)
    return p


def main(argv):
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        return args.func(args)
    except (CtlError, OSError) as e:
        print("error: %s" % e, file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

