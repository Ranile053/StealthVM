#!/usr/bin/env python3
# ===============================================================
#  StealthVM gate: finalize report schema + no-secret + sha recompute
#
#  Validates a guest finalize report (default: the committed fixture)
#  against the fixed schema, asserts no secret-bearing fields are
#  present, and INDEPENDENTLY recomputes evidence_sha256 from the
#  documented canonicalization to cross-check the PowerShell builder.
#  The deploy gate of modules/07-deploy.sh applies the same rules to
#  structure, types, evidence and verdict; check-finalize-gate.sh gives
#  both the same reports. Neither can tell who wrote a report.
#
#  Run isolated (untrusted-input hygiene): python -I check-...py [report.json]
#  Exit 0 = all checks pass; non-zero = at least one failure.
# ===============================================================
import sys, os, json, re, hashlib, datetime

HERE = os.path.dirname(os.path.abspath(__file__))
DEFAULT = os.path.join(HERE, "fixtures", "sample-finalize-report.json")

REQUIRED_TOP = {
    "schema": str, "schema_version": str, "generated_utc": str,
    "tool": str, "tool_version": str,
    "host": dict, "image_identity": dict, "mode": dict,
    "checks": list, "residue_items": list, "protected_items": list,
    "cleanup_actions": list, "protected_devices": dict,
    "host_controlled_devices": list, "host_controlled_notes": list,
    "summary": dict, "overall_pass": bool,
    "canonicalization": str, "evidence_sha256": str,
}
REQUIRED_HOST = ["hostname", "os_caption", "os_version", "os_build", "os_arch", "ps_version"]
REQUIRED_IDENTITY = ["vm_name", "vm_uuid", "image_id", "identity_source"]
REQUIRED_MODE = ["cleanup_applied", "strict_verify", "allowlist_used", "allowlist_entries", "detection_uncertain"]
REQUIRED_SUMMARY = ["categories_total", "categories_clean", "categories_residue",
                    "residue_items", "protected_items", "unknown"]
REQUIRED_CHECK = ["id", "category", "result", "present_count", "residue_count", "protected_count"]
REQUIRED_PROTDEV = ["boot_storage_services", "active_nic_services", "detection_uncertain"]
SCHEMA_VERSION = "1.0"
CHECK_COUNTS = ["present_count", "residue_count", "protected_count"]

# Secret-bearing KEY names must never appear anywhere in the report.
FORBIDDEN_KEY_SUBSTR = [
    "productkey", "product_key", "machineguid", "machine_guid",
    "digitalproductid", "password", "passwd", "secret", "privatekey",
    "private_key", "licensekey", "license_key",
]
# A Windows product key literal must never appear as a VALUE.
PRODUCT_KEY_RE = re.compile(r"^[A-Z0-9]{5}(-[A-Z0-9]{5}){4}$")

US = "\x1f"
errors = []
def check(cond, msg):
    if not cond:
        errors.append(msg)

def walk_keys(obj, path=""):
    if isinstance(obj, dict):
        for k, v in obj.items():
            kn = str(k).lower().replace(" ", "")
            for bad in FORBIDDEN_KEY_SUBSTR:
                if bad in kn:
                    errors.append("forbidden secret key '%s' at %s" % (k, path))
            walk_keys(v, path + "/" + str(k))
    elif isinstance(obj, list):
        for i, v in enumerate(obj):
            walk_keys(v, "%s[%d]" % (path, i))
    elif isinstance(obj, str):
        if PRODUCT_KEY_RE.match(obj.strip()):
            errors.append("value looks like a product key at %s" % path)

def is_count(value):
    return type(value) is int and value >= 0   # a JSON true is an int in Python

def finish(path):
    print("FAIL: %d problem(s) in %s" % (len(errors), path))
    for e in errors:
        print("  - " + e)
    return 1

def canonical_sha(d):
    ii = {k: "" if v is None else v for k, v in d["image_identity"].items()}   # PowerShell prints null as ""
    parts = ["identity" + US + str(ii["vm_name"]) + US + str(ii["vm_uuid"]) + US + str(ii["image_id"])]
    for c in d["checks"]:
        parts.append("check" + US + str(c["id"]) + US + str(c["category"]) + US +
                     str(c["result"]) + US + str(c["residue_count"]) + US + str(c["protected_count"]))
    s = d["summary"]
    parts.append("summary" + US + str(s["categories_total"]) + US + str(s["categories_clean"]) + US +
                 str(s["categories_residue"]) + US + str(s["residue_items"]) + US +
                 str(s["protected_items"]) + US + str(s["unknown"]))
    text = "\n".join(parts)
    return hashlib.sha256(text.encode("utf-8")).hexdigest()

def main():
    path = sys.argv[1] if len(sys.argv) > 1 else DEFAULT
    if not os.path.exists(path):
        print("FAIL: report not found: %s" % path); return 2
    # utf-8-sig tolerates an accidental BOM; strict JSON otherwise.
    with open(path, encoding="utf-8-sig") as fh:
        try:
            d = json.load(fh)
        except Exception as e:
            print("FAIL: not valid JSON: %s" % e); return 2
    if not isinstance(d, dict):
        print("FAIL: not a JSON object"); return 1

    # no secrets anywhere
    walk_keys(d)

    # top-level keys + types
    for k, t in REQUIRED_TOP.items():
        if k not in d:
            errors.append("missing top-level field: %s" % k)
        elif not isinstance(d[k], t):
            errors.append("field %s has wrong type (%s, want %s)" % (k, type(d[k]).__name__, t.__name__))

    check(d.get("schema") == "stealthvm.qa-finalize", "schema must be 'stealthvm.qa-finalize'")
    check(d.get("schema_version") == SCHEMA_VERSION, "schema_version must be '%s'" % SCHEMA_VERSION)
    if errors:
        return finish(path)   # everything below relies on these types

    for k in REQUIRED_HOST:
        check(k in d["host"], "host.%s missing" % k)
    for k in REQUIRED_IDENTITY:
        check(k in d["image_identity"], "image_identity.%s missing" % k)
    for k in REQUIRED_MODE:
        check(k in d["mode"], "mode.%s missing" % k)
    for k in REQUIRED_SUMMARY:
        check(is_count(d["summary"].get(k)), "summary.%s missing or not a count" % k)
    for k in REQUIRED_PROTDEV:
        check(k in d["protected_devices"], "protected_devices.%s missing" % k)
    for k in ("vm_name", "vm_uuid", "image_id"):
        v = d["image_identity"].get(k)
        check(v is None or (isinstance(v, str) and not any(ord(c) < 32 for c in v)),
              "image_identity.%s is not plain text" % k)

    # checks array shape
    for i, c in enumerate(d["checks"]):
        if not isinstance(c, dict):
            errors.append("checks[%d] is not an object" % i)
            continue
        for k in REQUIRED_CHECK:
            check(k in c, "checks[%d].%s missing" % (i, k))
        for k in CHECK_COUNTS:
            check(k not in c or is_count(c[k]), "checks[%d].%s is not a count" % (i, k))

    # generated_utc format
    try:
        datetime.datetime.strptime(d["generated_utc"], "%Y-%m-%dT%H:%M:%SZ")
    except ValueError:
        errors.append("generated_utc not ISO-8601 Z: %r" % d["generated_utc"])
    if errors:
        return finish(path)

    # sha256 shape + independent recompute
    sha = d["evidence_sha256"]
    check(re.match(r"^[0-9a-f]{64}$", sha) is not None, "evidence_sha256 not 64-hex")
    rec = canonical_sha(d)
    check(rec == sha, "evidence_sha256 mismatch: stored=%s recomputed=%s" % (sha, rec))

    # overall_pass must agree with residue count (fail-closed invariant), and a
    # pass with every other place that lists residue
    ri = d["summary"]["residue_items"]
    check(d["overall_pass"] == (ri == 0),
          "overall_pass (%s) inconsistent with summary.residue_items (%s)" % (d["overall_pass"], ri))
    if d["overall_pass"]:
        check(d["checks"], "overall_pass without any check")
        check(not d["residue_items"], "overall_pass with entries in residue_items")
        check(d["summary"]["categories_residue"] == 0, "overall_pass with summary.categories_residue")
        for i, c in enumerate(d["checks"]):
            check(c["residue_count"] == 0, "overall_pass with checks[%d].residue_count" % i)

    # positive: report documents what is intentionally excluded
    notes = " ".join(d.get("host_controlled_notes", []))
    check("Excluded" in notes and "MachineGuid" in notes and "product key" in notes,
          "host_controlled_notes must document excluded secrets (product key / MachineGuid / passwords)")

    if errors:
        return finish(path)
    print("PASS: schema + no-secret + sha recompute OK (%s)" % os.path.basename(path))
    print("  overall_pass=%s residue_items=%s protected_items=%s sha=%s" %
          (d["overall_pass"], d["summary"]["residue_items"], d["summary"]["protected_items"], sha[:12]))
    return 0

if __name__ == "__main__":
    sys.exit(main())
