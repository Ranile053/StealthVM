#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
acpi-native-diff.py -- StealthVM R23 F7

Compare two ACPI table dumps -- a native/host reference and a guest/VM --
and report tables that are missing, extra, or differing, so a QA guest can
be validated against a real-machine ACPI profile instead of silently
carrying QEMU's generic table set (WAET included).

INPUTS
    Two directory trees, each a dump of ACPI tables, e.g.:
      * sysfs:    /sys/firmware/acpi/tables/   (raw binary, one file per
                  table; plus a dynamic/ subdir for runtime-loaded SSDTs)
      * acpidump: a directory of raw binaries produced by
                  `acpidump -b` (one *.dat per table)
    Each regular file under the tree is parsed as one ACPI table using its
    standard 36-byte System Description Table header; the signature is read
    from the table bytes (offset 0), NOT from the filename, so numbered
    SSDT files, .dat suffixes, etc. do not confuse the keying.

WHAT IS COMPARED  (per ACPI System Description Table header)
    signature (key), length, checksum, revision, OEM ID, OEM Table ID,
    OEM revision, and a sha256 of the whole table.  WAET is treated like
    any other signature, so its presence/absence surfaces directly.

DYNAMIC-TABLE NORMALIZATION
    Some signatures legitimately differ between any two machines or boots
    (dynamically-loaded SSDTs, the FACS hardware signature / waking vector,
    etc.).  For signatures in the --dynamic allowlist, presence, count and
    field differences are REPORTED but do NOT count toward the mismatch
    verdict.  Default allowlist: SSDT, OEMx, FACS.

EXIT CODES
    0  clean match      (every non-dynamic table matches; dumps both valid)
    1  mismatch         (>=1 missing / extra / differing non-dynamic table)
    2  usage / data error (bad args, or a dump dir missing / empty / with no
                           parseable ACPI table) -- never reported as a pass

OUTPUT
    Human-readable text (default) or --json.

The tool reads untrusted dump bytes but imports only the standard library;
run it isolated:  python3 -I scripts/acpi/acpi-native-diff.py NATIVE GUEST
"""

import argparse
import hashlib
import json
import os
import sys

HEADER_LEN = 36
DEFAULT_DYNAMIC = ("SSDT", "OEM", "FACS")

# Fields whose difference (for a non-dynamic signature) makes a table
# "differing".  signature is the key, not a diff field.
PARITY_FIELDS = (
    "length",
    "checksum",
    "revision",
    "oem_id",
    "oem_table_id",
    "oem_revision",
    "sha256",
)


class DumpError(Exception):
    """A dump tree is missing / empty / unreadable (-> exit 2, never a pass)."""


def _printable(raw):
    """Decode header ASCII fields, keeping only printable chars, stripped."""
    return "".join(chr(b) if 32 <= b < 127 else "." for b in raw).strip()


def parse_table(data, path):
    """Parse one table blob into a dict of header fields + content hash.

    Returns (table_dict, warning_or_None).  Raises nothing: an unparseable
    blob is reported via the warning and still represented (signature '????')
    so the caller can surface truncation rather than silently dropping it.
    """
    sha = hashlib.sha256(data).hexdigest()
    size = len(data)

    # RSDP has a non-standard layout ("RSD PTR " signature, 8 bytes).
    if data[:8] == b"RSD PTR ":
        return (
            {
                "signature": "RSDP",
                "length": size,
                "checksum": data[8] if size > 8 else None,
                "revision": data[15] if size > 15 else None,
                "oem_id": _printable(data[9:15]) if size >= 15 else "",
                "oem_table_id": "",
                "oem_revision": None,
                "creator_id": "",
                "sha256": sha,
                "file_size": size,
                "source": path,
                "kind": "rsdp",
            },
            None,
        )

    if size < HEADER_LEN:
        return (
            {
                "signature": "????",
                "length": None,
                "checksum": None,
                "revision": None,
                "oem_id": "",
                "oem_table_id": "",
                "oem_revision": None,
                "creator_id": "",
                "sha256": sha,
                "file_size": size,
                "source": path,
                "kind": "unparseable",
            },
            "file %s is %d bytes (< %d-byte ACPI header): unparseable"
            % (path, size, HEADER_LEN),
        )

    sig = _printable(data[0:4])
    declared_len = int.from_bytes(data[4:8], "little")
    warning = None
    if declared_len != size:
        warning = (
            "table %s (%s): header length %d != file size %d (truncated or padded)"
            % (sig, path, declared_len, size)
        )
    return (
        {
            "signature": sig,
            "length": declared_len,
            "checksum": data[9],
            "revision": data[8],
            "oem_id": _printable(data[10:16]),
            "oem_table_id": _printable(data[16:24]),
            "oem_revision": int.from_bytes(data[24:28], "little"),
            "creator_id": _printable(data[28:32]),
            "sha256": sha,
            "file_size": size,
            "source": path,
            "kind": "table",
        },
        warning,
    )


def load_dump(root):
    """Walk a dump tree and parse every regular file into a table.

    Raises DumpError when the tree is missing, not a directory, empty, or
    contains no parseable ACPI table (so a missing/garbage dump can never
    masquerade as a clean match).
    """
    if not os.path.exists(root):
        raise DumpError("dump path does not exist: %s" % root)
    if not os.path.isdir(root):
        raise DumpError("dump path is not a directory: %s" % root)

    tables = []
    warnings = []
    n_files = 0
    for dirpath, _dirs, files in os.walk(root):
        for name in sorted(files):
            fpath = os.path.join(dirpath, name)
            if not os.path.isfile(fpath):
                continue
            n_files += 1
            try:
                with open(fpath, "rb") as fh:
                    data = fh.read()
            except OSError as exc:
                warnings.append("cannot read %s: %s" % (fpath, exc))
                continue
            if not data:
                warnings.append("empty file (0 bytes), skipped: %s" % fpath)
                continue
            tbl, warn = parse_table(data, os.path.relpath(fpath, root))
            if warn:
                warnings.append(warn)
            tables.append(tbl)

    if n_files == 0:
        raise DumpError("dump directory is empty: %s" % root)
    parseable = [t for t in tables if t["kind"] in ("table", "rsdp")]
    if not parseable:
        raise DumpError(
            "dump directory %s contains %d file(s) but no parseable ACPI table"
            % (root, n_files)
        )
    return tables, warnings


def group_by_sig(tables):
    groups = {}
    for t in tables:
        groups.setdefault(t["signature"], []).append(t)
    return groups


def field_diffs(a, b):
    """Return the list of PARITY_FIELDS that differ between two tables."""
    diffs = []
    for f in PARITY_FIELDS:
        if a.get(f) != b.get(f):
            diffs.append(
                {"field": f, "native": a.get(f), "guest": b.get(f)}
            )
    return diffs


def is_dynamic(sig, dynamic_set):
    # Prefix match so "OEM" covers OEM0..OEMZ, "SSDT" covers SSDT etc.
    return any(sig.startswith(d) for d in dynamic_set)


def compare(native, guest, dynamic_set):
    """Produce the structured comparison result."""
    n_groups = group_by_sig(native)
    g_groups = group_by_sig(guest)
    all_sigs = sorted(set(n_groups) | set(g_groups))

    result = {
        "missing": [],      # in native, absent from guest
        "extra": [],        # in guest, absent from native
        "differing": [],    # present in both, field/count diffs
        "normalized": [],   # dynamic-allowlisted diffs (reported, not failing)
        "matching": [],     # identical
    }

    for sig in all_sigs:
        n = n_groups.get(sig, [])
        g = g_groups.get(sig, [])
        dyn = is_dynamic(sig, dynamic_set)

        if n and not g:
            entry = {"signature": sig, "count_native": len(n),
                     "oem_table_id": n[0].get("oem_table_id", ""),
                     "dynamic": dyn}
            (result["normalized"] if dyn else result["missing"]).append(entry)
            continue
        if g and not n:
            entry = {"signature": sig, "count_guest": len(g),
                     "oem_table_id": g[0].get("oem_table_id", ""),
                     "dynamic": dyn}
            (result["normalized"] if dyn else result["extra"]).append(entry)
            continue

        # Present in both. Pair instances deterministically.
        n_sorted = sorted(n, key=lambda t: (t["oem_table_id"], t["sha256"]))
        g_sorted = sorted(g, key=lambda t: (t["oem_table_id"], t["sha256"]))
        count_mismatch = len(n) != len(g)
        pair_diffs = []
        for a, b in zip(n_sorted, g_sorted):
            d = field_diffs(a, b)
            if d:
                pair_diffs.append({"oem_table_id": a.get("oem_table_id", ""),
                                   "diffs": d})
        if not count_mismatch and not pair_diffs:
            result["matching"].append({"signature": sig, "count": len(n),
                                        "dynamic": dyn})
        else:
            entry = {
                "signature": sig,
                "count_native": len(n),
                "count_guest": len(g),
                "count_mismatch": count_mismatch,
                "field_diffs": pair_diffs,
                "dynamic": dyn,
            }
            (result["normalized"] if dyn else result["differing"]).append(entry)

    result["mismatch"] = bool(
        result["missing"] or result["extra"] or result["differing"]
    )
    result["verdict"] = "mismatch" if result["mismatch"] else "match"
    return result


def render_text(res, native_dir, guest_dir, nwarn, gwarn):
    out = []
    out.append("ACPI native-vs-guest diff")
    out.append("  native (reference): %s" % native_dir)
    out.append("  guest  (VM)       : %s" % guest_dir)
    out.append("")

    def fmt_missing(e):
        return "  - %-4s  (native x%d, oem_table_id=%s)%s" % (
            e["signature"], e.get("count_native", 0),
            e.get("oem_table_id", ""), "  [dynamic]" if e.get("dynamic") else "")

    def fmt_extra(e):
        return "  + %-4s  (guest x%d, oem_table_id=%s)%s" % (
            e["signature"], e.get("count_guest", 0),
            e.get("oem_table_id", ""), "  [dynamic]" if e.get("dynamic") else "")

    out.append("MISSING in guest (present on native) : %d" % len(res["missing"]))
    for e in res["missing"]:
        out.append(fmt_missing(e))
    out.append("EXTRA in guest (absent on native)    : %d" % len(res["extra"]))
    for e in res["extra"]:
        out.append(fmt_extra(e))
    out.append("DIFFERING (present both, not equal)  : %d" % len(res["differing"]))
    for e in res["differing"]:
        hdr = "  ~ %-4s  native x%d / guest x%d%s" % (
            e["signature"], e["count_native"], e["count_guest"],
            "  COUNT-MISMATCH" if e["count_mismatch"] else "")
        out.append(hdr)
        for pd in e["field_diffs"]:
            for d in pd["diffs"]:
                out.append("        %-12s native=%r  guest=%r"
                           % (d["field"], d["native"], d["guest"]))
    out.append("NORMALIZED (dynamic allowlist)       : %d" % len(res["normalized"]))
    for e in res["normalized"]:
        out.append("  = %-4s  (dynamic; diffs ignored for verdict)"
                   % e["signature"])
    out.append("MATCHING                             : %d" % len(res["matching"]))
    for e in res["matching"]:
        out.append("  = %-4s  x%d" % (e["signature"], e["count"]))

    if nwarn or gwarn:
        out.append("")
        out.append("WARNINGS:")
        for w in nwarn:
            out.append("  native: %s" % w)
        for w in gwarn:
            out.append("  guest : %s" % w)

    out.append("")
    out.append("VERDICT: %s" % res["verdict"].upper())
    return "\n".join(out)


def main(argv=None):
    ap = argparse.ArgumentParser(
        prog="acpi-native-diff.py",
        description="Diff a native ACPI dump against a guest ACPI dump.",
    )
    ap.add_argument("native", help="native/host reference dump directory")
    ap.add_argument("guest", help="guest/VM dump directory")
    ap.add_argument("--json", action="store_true", help="emit JSON not text")
    ap.add_argument(
        "--dynamic",
        default=",".join(DEFAULT_DYNAMIC),
        help="comma-separated signature prefixes treated as dynamic "
        "(diffs reported but not failing). Default: %(default)s. "
        "Pass '' to disable normalization.",
    )
    args = ap.parse_args(argv)

    dynamic_set = tuple(s for s in (p.strip() for p in args.dynamic.split(","))
                        if s)

    try:
        native, nwarn = load_dump(args.native)
        guest, gwarn = load_dump(args.guest)
    except DumpError as exc:
        # Data/usage error: NEVER a clean-match exit.
        msg = "error: %s" % exc
        if args.json:
            print(json.dumps({"verdict": "error", "error": str(exc)}, indent=2))
        else:
            print(msg, file=sys.stderr)
        return 2

    res = compare(native, guest, dynamic_set)

    if args.json:
        payload = dict(res)
        payload["native_dir"] = args.native
        payload["guest_dir"] = args.guest
        payload["dynamic_allowlist"] = list(dynamic_set)
        payload["native_warnings"] = nwarn
        payload["guest_warnings"] = gwarn
        payload["native_table_count"] = len(native)
        payload["guest_table_count"] = len(guest)
        print(json.dumps(payload, indent=2, sort_keys=True))
    else:
        print(render_text(res, args.native, args.guest, nwarn, gwarn))

    return 1 if res["mismatch"] else 0


if __name__ == "__main__":
    sys.exit(main())
