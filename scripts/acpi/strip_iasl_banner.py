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
import sys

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
            print(f"strip_iasl_banner: {aml_path} WARN banner {pat!r} "
                  f"at 0x{off:X} in-table (NOT zeroed -- could be a "
                  f"legitimate string literal)", file=sys.stderr)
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

    # Atomic write: tmp + fsync + replace.
    tmp = aml_path + ".iaslstrip.tmp"
    try:
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
        with os.fdopen(fd, "wb", closefd=True) as f:
            f.write(bytes(buf))
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, aml_path)
    except OSError as e:
        print(f"strip_iasl_banner: cannot write {aml_path!r}: {e}",
              file=sys.stderr)
        try:
            os.unlink(tmp)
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
