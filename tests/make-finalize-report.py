#!/usr/bin/env python3
"""Write a complete finalize report for the tests, based on fixtures/sample-finalize-report.json.

Usage: make-finalize-report.py OUT [--age HOURS] [--bom] [--keep-evidence] [PATH=JSON | PATH-]...

generated_utc becomes the current time minus HOURS (default 0). PATH=JSON then sets a field, for
example checks.0.residue_count=1, and PATH- removes one. evidence_sha256 is computed again as the
canonicalization field of the report describes, unless a change sets it or --keep-evidence leaves
the value that belongs to the report before the changes. --bom starts the file with a byte order
mark, as Windows PowerShell does.
"""
import argparse
import datetime
import hashlib
import json
from pathlib import Path

FIXTURE = Path(__file__).resolve().parent / "fixtures" / "sample-finalize-report.json"


def evidence(report):
    identity, summary = report["image_identity"], report["summary"]
    records = [["identity", identity["vm_name"], identity["vm_uuid"], identity["image_id"]]]
    for check in report["checks"]:
        records.append(["check"] + [check[key] for key in ("id", "category", "result", "residue_count", "protected_count")])
    records.append(["summary"] + [summary[key] for key in (
        "categories_total", "categories_clean", "categories_residue", "residue_items", "protected_items", "unknown")])
    lines = ["\x1f".join("" if value is None else str(value) for value in record) for record in records]
    return hashlib.sha256("\n".join(lines).encode("utf-8")).hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--age", type=float, default=0, metavar="HOURS")
    parser.add_argument("--bom", action="store_true")
    parser.add_argument("--keep-evidence", action="store_true")
    parser.add_argument("out")
    parser.add_argument("changes", nargs="*", metavar="PATH=JSON | PATH-")
    args = parser.parse_intermixed_args()

    report = json.loads(FIXTURE.read_text(encoding="utf-8"))
    made = datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(hours=args.age)
    report["generated_utc"] = made.strftime("%Y-%m-%dT%H:%M:%SZ")
    fixed = args.keep_evidence
    for change in args.changes:
        path, equals, value = change.partition("=")
        if not equals and not path.endswith("-"):
            parser.error(f"neither PATH=JSON nor PATH-: {change}")
        *parents, last = (path if equals else path[:-1]).split(".")
        node = report
        for part in parents:
            node = node[int(part) if isinstance(node, list) else part]
        if isinstance(node, list):
            last = int(last)
        if equals:
            node[last] = json.loads(value)
        else:
            del node[last]
        fixed = fixed or last == "evidence_sha256"
    if not fixed:
        try:
            report["evidence_sha256"] = evidence(report)
        except (KeyError, TypeError):
            pass  # a change has removed what the value is made of
    Path(args.out).write_text(json.dumps(report, indent=2), encoding="utf-8-sig" if args.bom else "utf-8")


if __name__ == "__main__":
    main()
