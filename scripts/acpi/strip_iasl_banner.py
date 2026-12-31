#!/usr/bin/env python3
# AutoVirt R3 D4 -- strip iasl compiler fingerprints from a compiled .aml.
#
# iasl's aslcodegen.c (CgWriteTableHeader()) hardcodes two fields of
# every compiled ACPI table header:
#   bytes 28..31 (CreatorID)       = ASL_CREATOR_ID_ASCII = "INTL"
#   bytes 32..35 (CreatorRevision) = ASL_REVISION (iASL build date BCD,
#                                                  e.g. 0x20231128)
# No DefinitionBlock() argument or iasl flag (including -vs, -vr) can
# override these in the .aml output.  This helper post-processes the
# .aml to replace them with caller-supplied values and recompute the
# checksum, so AutoVirt-built SSDTs present the same (CreatorID,
# CreatorRevision) as QEMU's own in-tree ACPI tables.
#
# The signon banner strings ("iASL Compiler/Disassembler version ...",
# "ACPI Component Architecture - AML Compiler") go to stdout/stderr
# and the .lst listing file in modern ACPICA -- they are NOT embedded
# in the .aml byte stream.  We still scan for them defensively; in-
# table hits are WARNED but never zeroed (could be a legitimate
# StringOp payload from a _BIF/_BIX nameplate); trailing-region hits
# (past the header Length field) are zeroed and the file truncated.
#
# Idempotent: second run with the same args yields byte-identical output.
#
# Run under:  python3 -I strip_iasl_banner.py \
#                 FILE --creator-id CID --creator-rev 0xHEX [--verbose]
#
# Exit codes:
#   0   OK (file may or may not have been modified)
#   1   I/O error, bad AML header, or checksum fix failed
#   2   argv parse error (via argparse default)

import argparse
import os
import re
import stat        # AR-58: re-apply a replaced target's permission bits
import sys
import tempfile    # AR-58: unique, exclusively-created temp file

ACPI_HEADER_LEN     = 36
SIG_OFFSET          = 0
LENGTH_OFFSET       = 4
REVISION_OFFSET     = 8
CHECKSUM_OFFSET     = 9
OEMID_OFFSET        = 10
OEMTABLEID_OFFSET   = 16
OEMREV_OFFSET       = 24
CREATORID_OFFSET    = 28
CREATORREV_OFFSET   = 32

BANNER_PATTERNS = [
    b"iASL Compiler",
    b"iASL+ Optimizing Compiler",
    b"ASL Optimizing Compiler",
    b"ASL+ Optimizing Compiler",
    b"ACPI Component Architecture",
    b"Compiler/Disassembler",
    b"Compiler ID",
    b"OS Compile",
    b"AML Compiler",
    b"Intel ACPI Component",
]


def _parse_creator_id(s):
    """Encode a 1..4-char creator id string as exactly 4 bytes,
    space-padded on the right, truncated on overflow."""
    b = s.encode("latin-1", errors="replace")
    if len(b) > 4:
        b = b[:4]
    elif len(b) < 4:
        b = b.ljust(4, b" ")
    return bytes(b)


def _parse_u32(s):
    s = s.strip()
    base = 16 if s.lower().startswith("0x") else 10
    v = int(s, base)
    return v & 0xFFFFFFFF


def _fix_checksum(buf, length):
    """Write the ACPI checksum byte so sum(buf[:length]) mod 256 == 0."""
    buf[CHECKSUM_OFFSET] = 0
    s = sum(buf[:length]) & 0xFF
    cs = (0x100 - s) & 0xFF
    buf[CHECKSUM_OFFSET] = cs
    return cs


def _scan_banners(buf, length):
    """Return a list of (offset, length, pattern, in_table) tuples for
    every case-insensitive banner match.  in_table is True when the
    match falls inside the Length-bounded ACPI table bytes."""
    hits = []
    data = bytes(buf)
    for pat in BANNER_PATTERNS:
        rx = re.compile(re.escape(pat), re.IGNORECASE)
        for m in rx.finditer(data):
            hits.append((m.start(), m.end() - m.start(), pat, m.start() < length))
    return hits


def strip_banner(aml_path, creator_id, creator_rev, verbose=False):
    try:
        with open(aml_path, "rb") as f:
            buf = bytearray(f.read())
    except OSError as e:
        print(f"strip_iasl_banner: cannot read {aml_path!r}: {e}", file=sys.stderr)
        return 1

    if len(buf) < ACPI_HEADER_LEN:
        print(f"strip_iasl_banner: {aml_path!r} truncated "
              f"({len(buf)} < {ACPI_HEADER_LEN})", file=sys.stderr)
        return 1

    length = int.from_bytes(buf[LENGTH_OFFSET:LENGTH_OFFSET + 4], "little")
    if length < ACPI_HEADER_LEN:
        print(f"strip_iasl_banner: {aml_path!r} Length field {length} "
              f"< {ACPI_HEADER_LEN}", file=sys.stderr)
        return 1
    if len(buf) < length:
        print(f"strip_iasl_banner: {aml_path!r} shorter than Length "
              f"({len(buf)} < {length})", file=sys.stderr)
        return 1

    sig = bytes(buf[SIG_OFFSET:SIG_OFFSET + 4])
    rev = buf[REVISION_OFFSET]
    if verbose:
        print(f"strip_iasl_banner: {aml_path}")
        print(f"  sig       : {sig!r}")
        print(f"  revision  : {rev}")
        print(f"  length    : {length}")

    changed = False

    # Trailing bytes past Length -- iasl shouldn't emit any, but be
    # safe: zero + truncate.
    if len(buf) > length:
        extra = len(buf) - length
        if verbose:
            print(f"  trailing  : {extra} byte(s) past Length -- zeroing and truncating")
        for i in range(length, len(buf)):
            buf[i] = 0
        buf = buf[:length]
        changed = True

    pre_sum = sum(buf[:length]) & 0xFF
    if pre_sum != 0:
        print(f"strip_iasl_banner: {aml_path} WARN pre-strip checksum "
              f"invalid (sum mod 256 = {pre_sum})", file=sys.stderr)

    # Overwrite CreatorID at offset 28-31.
    old_cid = bytes(buf[CREATORID_OFFSET:CREATORID_OFFSET + 4])
    new_cid = _parse_creator_id(creator_id)
    if old_cid != new_cid:
        buf[CREATORID_OFFSET:CREATORID_OFFSET + 4] = new_cid
        changed = True
        if verbose:
            print(f"  CreatorID : {old_cid!r} -> {new_cid!r}")
    elif verbose:
        print(f"  CreatorID : {old_cid!r} (unchanged)")

    # Overwrite CreatorRevision at offset 32-35 (little-endian u32).
    old_crev = int.from_bytes(buf[CREATORREV_OFFSET:CREATORREV_OFFSET + 4],
                              "little")
    new_crev = _parse_u32(creator_rev)
    if old_crev != new_crev:
        buf[CREATORREV_OFFSET:CREATORREV_OFFSET + 4] = new_crev.to_bytes(4, "little")
        changed = True
        if verbose:
            print(f"  CreatorRev: 0x{old_crev:08X} -> 0x{new_crev:08X}")
    elif verbose:
        print(f"  CreatorRev: 0x{old_crev:08X} (unchanged)")

    # Defensive banner scan.  Zero out-of-table matches; warn on in-
    # table matches but never zero them.
    hits = _scan_banners(buf, length)
    for off, nbytes, pat, in_table in hits:
        if in_table:
            # L6 (documented limitation): a banner match INSIDE the table body
            # is left in place on purpose -- it may be a legitimate AML StringOp
            # (zeroing it would corrupt a real string). The trade-off is that a
            # genuine iasl fingerprint that landed in-table is NOT scrubbed, so
            # the .aml may still carry it. This is a deliberate fail-safe
            # (preserve valid AML over aggressive scrubbing); decompile the table
            # (iasl -d) to confirm whether the hit is a real string before ship.
            print(f"strip_iasl_banner: {aml_path} WARN banner {pat!r} "
                  f"at 0x{off:X} in-table (NOT zeroed -- could be a legitimate "
                  f"string literal; fingerprint may persist, verify with iasl -d)",
                  file=sys.stderr)
        else:
            for i in range(off, off + nbytes):
                buf[i] = 0
            changed = True
            if verbose:
                print(f"  banner    : zeroed {pat!r} at 0x{off:X} (trailing)")

    # Recompute checksum unconditionally -- cheap, and ensures a stale
    # checksum from iasl never reaches the installed .aml.
    new_cs = _fix_checksum(buf, length)
    if verbose:
        print(f"  checksum  : 0x{new_cs:02X}")

    post_sum = sum(buf[:length]) & 0xFF
    if post_sum != 0:
        print(f"strip_iasl_banner: {aml_path} FATAL checksum fix failed "
              f"(sum mod 256 = {post_sum})", file=sys.stderr)
        return 1

    # Post-write sanity: verify the fields we wrote actually stuck.
    final_cid  = bytes(buf[CREATORID_OFFSET:CREATORID_OFFSET + 4])
    final_crev = int.from_bytes(buf[CREATORREV_OFFSET:CREATORREV_OFFSET + 4],
                                "little")
    if final_cid != new_cid:
        print(f"strip_iasl_banner: {aml_path} FATAL CreatorID write didn't "
              f"stick ({final_cid!r} != {new_cid!r})", file=sys.stderr)
        return 1
    if final_crev != new_crev:
        print(f"strip_iasl_banner: {aml_path} FATAL CreatorRev write "
              f"didn't stick (0x{final_crev:08X} != 0x{new_crev:08X})",
              file=sys.stderr)
        return 1

    # Atomic write: unique exclusive temp in the target's dir + fsync + replace.
    # AR-58: create the temp via tempfile.mkstemp (O_CREAT|O_EXCL, mode 0o600)
    # in the SAME directory as the target so os.replace() is an atomic same-
    # filesystem rename and no predictable/world-readable temp artifact is
    # exposed (the old fixed "<path>.iaslstrip.tmp" used O_TRUNC WITHOUT
    # O_EXCL at mode 0o644 -- it would follow/clobber a planted symlink and
    # leave a world-readable temp).  Preserve the target's existing
    # permissions/ownership across the replace, and remove ONLY the temp file
    # this process created.
    out_dir = os.path.dirname(aml_path) or os.curdir
    try:
        prev_stat = os.stat(aml_path)   # file was read above, so normally set
    except OSError:
        prev_stat = None
    try:
        fd, tmp = tempfile.mkstemp(prefix=".strip_iasl_banner.",
                                   suffix=".tmp", dir=out_dir)
    except OSError as e:
        print(f"strip_iasl_banner: cannot create temp near {aml_path!r}: {e}",
              file=sys.stderr)
        return 1
    try:
        with os.fdopen(fd, "wb", closefd=True) as f:
            f.write(bytes(buf))
            f.flush()
            os.fsync(f.fileno())
        if prev_stat is not None:
            # Re-apply the replaced file's mode (and best-effort its owner)
            # so the rename does not strip them down to mkstemp's 0o600.
            os.chmod(tmp, stat.S_IMODE(prev_stat.st_mode))
            if hasattr(os, "chown"):
                try:
                    os.chown(tmp, prev_stat.st_uid, prev_stat.st_gid)
                except OSError:
                    pass  # not privileged to restore owner; keep our perms
        else:
            # Target vanished between read and write: fall back to the legacy
            # 0o644 default rather than leaving mkstemp's 0o600.
            os.chmod(tmp, 0o644)
        os.replace(tmp, aml_path)
    except OSError as e:
        print(f"strip_iasl_banner: cannot write {aml_path!r}: {e}",
              file=sys.stderr)
        try:
            os.unlink(tmp)   # remove ONLY the file we created
        except OSError:
            pass
        return 1

    if verbose:
        print(f"strip_iasl_banner: {aml_path} "
              f"{'MODIFIED' if changed else 'unchanged (checksum rewritten)'}")
    return 0


def main(argv):
    p = argparse.ArgumentParser(
        prog="strip_iasl_banner",
        description="Strip iasl compiler fingerprints from a compiled "
                    ".aml file (CreatorID @ 28-31, CreatorRevision @ "
                    "32-35) and recompute the ACPI checksum.")
    p.add_argument("aml", help="Path to the compiled .aml file (edited in place)")
    p.add_argument("--creator-id", default="INTL",
                   help='CreatorID to write (1..4 ASCII chars, space-padded; default "INTL")')
    p.add_argument("--creator-rev", required=True,
                   help="CreatorRevision as 0x... hex or decimal uint32")
    p.add_argument("--verbose", action="store_true",
                   help="Print per-field change log to stdout")
    args = p.parse_args(argv)
    return strip_banner(args.aml, args.creator_id, args.creator_rev, args.verbose)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
