#!/usr/bin/env python3
"""Model test for scripts/edid/vm_edid_profile.py (WP3).

Hermetic: imports the engine from the path given as argv[1] (so it is robust
under `python -I`, which does not add the engine's directory to sys.path), then
exercises the parser, the deterministic derivation, the rewrite/preservation
rules and the privacy guard. No hardware, no network.

Exit 0 = all checks pass; 1 = at least one failed; 2 = setup error.
"""

import importlib.util
import json
import os
import sys
import tempfile


def load_engine(path):
    spec = importlib.util.spec_from_file_location("vm_edid_profile", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class Checker:
    def __init__(self):
        self.passed = 0
        self.failed = 0

    def ok(self, name, cond, detail=""):
        if cond:
            self.passed += 1
            print("  PASS %s" % name)
        else:
            self.failed += 1
            print("  FAIL %s %s" % (name, ("-- " + detail) if detail else ""))

    def raises(self, name, fn, exc):
        try:
            fn()
        except exc:
            self.passed += 1
            print("  PASS %s (raised %s)" % (name, exc.__name__))
        except Exception as other:  # noqa: BLE001
            self.failed += 1
            print("  FAIL %s (raised %r, wanted %s)" % (name, other, exc.__name__))
        else:
            self.failed += 1
            print("  FAIL %s (no exception, wanted %s)" % (name, exc.__name__))


def main(argv):
    if len(argv) < 2:
        sys.stderr.write("usage: edid-profile-model.py <path-to-vm_edid_profile.py>\n")
        return 2
    eng = load_engine(argv[1])
    c = Checker()

    # -----------------------------------------------------------------
    # 1. PARSER — valid base + CTA extension
    # -----------------------------------------------------------------
    print("[1] parser: valid base + CTA-861 extension")
    base = eng.build_fixture(vendor="DEL", product_code=0x4321, serial32=0x01020304,
                             name="StealthVM Lab", serial_str="ORIG-DUMMY-X",
                             week=10, year=2023, with_cta=True)
    p = eng.parse_edid(base)
    c.ok("header_valid", p["header_valid"])
    c.ok("blocks==2", p["blocks"] == 2, str(p["blocks"]))
    c.ok("pnp==DEL", p["manufacturer_pnp"] == "DEL", p["manufacturer_pnp"])
    c.ok("product_code==0x4321", p["product_code"] == 0x4321, hex(p["product_code"]))
    c.ok("serial==0x01020304", p["serial_number"] == 0x01020304, hex(p["serial_number"]))
    c.ok("week==10", p["week"] == 10)
    c.ok("year==2023", p["year"] == 2023)
    c.ok("base_checksum_valid", p["base_checksum_valid"])
    names = [d.get("text") for d in p["descriptors"] if d.get("tag") == eng.TAG_NAME]
    c.ok("name preserved", names == ["StealthVM Lab"], str(names))
    serials = [d.get("text") for d in p["descriptors"] if d.get("tag") == eng.TAG_SERIAL]
    c.ok("0xFF serial text", serials == ["ORIG-DUMMY-X"], str(serials))
    cta = next((e for e in p["extensions"] if e["tag"] == eng.EXT_TAG_CTA), None)
    c.ok("CTA present", cta is not None)
    c.ok("CTA audio block", bool(cta and cta["has_audio_block"]))
    c.ok("CTA HDMI VSDB", bool(cta and cta["has_hdmi_vsdb"]))
    c.ok("CTA basic audio flag", bool(cta and cta["cta_basic_audio"]))

    # -----------------------------------------------------------------
    # 2. PARSER — corrupt inputs fail closed
    # -----------------------------------------------------------------
    print("[2] parser: corrupt inputs fail-closed")
    for how in ("header", "checksum", "length", "blocks", "ext-checksum"):
        bad = eng.corrupt(base, how)
        c.raises("corrupt:%s" % how, lambda b=bad: eng.parse_edid(b), eng.EdidError)
    c.raises("too-short", lambda: eng.parse_edid(b"\x00" * 10), eng.EdidError)

    # -----------------------------------------------------------------
    # 3. GENERATOR — determinism + divergence
    # -----------------------------------------------------------------
    print("[3] generator: determinism + divergence")
    seed = "lab-secret-seed"
    gpu = "GPU-SN-1322621099887"
    idA1 = eng.derive_identity(seed, gpu, "DESKTOP-A", "uuid-A")
    idA2 = eng.derive_identity(seed, gpu, "DESKTOP-A", "uuid-A")
    idB = eng.derive_identity(seed, gpu, "DESKTOP-B", "uuid-B")
    idS = eng.derive_identity("other-seed", gpu, "DESKTOP-A", "uuid-A")
    idG = eng.derive_identity(seed, "GPU-SN-OTHER-0001", "DESKTOP-A", "uuid-A")
    c.ok("same inputs -> same serial str", idA1["serial_string"] == idA2["serial_string"])
    c.ok("same inputs -> same serial32", idA1["serial_number_le32"] == idA2["serial_number_le32"])
    c.ok("diff VM -> diff serial str", idA1["serial_string"] != idB["serial_string"])
    c.ok("diff seed -> diff serial str", idA1["serial_string"] != idS["serial_string"])
    c.ok("diff GPU serial -> diff serial str", idA1["serial_string"] != idG["serial_string"])
    c.ok("serial32 nonzero", idA1["serial_number_le32"] != 0)
    c.ok("serial str within 13 bytes", len(idA1["serial_string"].encode("ascii")) <= 13)

    blobA1, repA1 = eng.rewrite_edid(base, idA1)
    blobA2, _ = eng.rewrite_edid(base, idA2)
    blobB, _ = eng.rewrite_edid(base, idB)
    c.ok("same inputs -> identical EDID bytes", blobA1 == blobA2)
    c.ok("diff VM -> different EDID bytes", blobA1 != blobB)

    # -----------------------------------------------------------------
    # 4. GENERATOR — checksums valid after rewrite
    # -----------------------------------------------------------------
    print("[4] generator: checksums == 0 mod 256 after rewrite")
    c.ok("base sum mod256 == 0", (sum(blobA1[0:128]) & 0xFF) == 0)
    c.ok("ext  sum mod256 == 0", (sum(blobA1[128:256]) & 0xFF) == 0)
    rp = eng.parse_edid(blobA1)  # full reparse must not raise
    c.ok("reparse base checksum valid", rp["base_checksum_valid"])
    c.ok("reparse ext checksum valid", all(e["checksum_valid"] for e in rp["extensions"]))

    # -----------------------------------------------------------------
    # 5. GENERATOR — preservation: only serial fields change; CTA verbatim
    # -----------------------------------------------------------------
    print("[5] generator: base+CTA preserved, only serial fields change")
    diff = [i for i in range(len(base)) if base[i] != blobA1[i]]
    allowed = all((12 <= i <= 15) or (90 <= i <= 107) or i == 127 for i in diff)
    c.ok("changes only in serial32/0xFF-slot/base-checksum", allowed, str(diff))
    c.ok("CTA extension byte-identical", base[128:] == blobA1[128:])
    rpcta = next((e for e in rp["extensions"] if e["tag"] == eng.EXT_TAG_CTA), None)
    c.ok("CTA audio survives", bool(rpcta and rpcta["has_audio_block"]))
    c.ok("CTA HDMI VSDB survives", bool(rpcta and rpcta["has_hdmi_vsdb"]))
    c.ok("mfg preserved", rp["manufacturer_pnp"] == "DEL")
    c.ok("product code preserved", rp["product_code"] == 0x4321)
    c.ok("name preserved", [d.get("text") for d in rp["descriptors"]
                            if d.get("tag") == eng.TAG_NAME] == ["StealthVM Lab"])
    c.ok("week/year preserved", rp["week"] == 10 and rp["year"] == 2023)
    c.ok("derived serial32 written", rp["serial_number"] == idA1["serial_number_le32"])
    derived_serials = [d.get("text") for d in rp["descriptors"] if d.get("tag") == eng.TAG_SERIAL]
    c.ok("derived 0xFF serial written", derived_serials == [idA1["serial_string"]], str(derived_serials))

    # -----------------------------------------------------------------
    # 6. PRIVACY — original serial never in output EDID
    # -----------------------------------------------------------------
    print("[6] privacy: original GPU serial absent from output EDID")
    c.ok("original serial not in EDID bytes", gpu.encode("ascii") not in blobA1)
    c.ok("serial_leaks_into true-positive", eng.serial_leaks_into("ABCDEFGH", b"xx ABCDEFGH yy"))
    c.ok("serial_leaks_into realistic absent", not eng.serial_leaks_into(gpu, blobA1))

    # -----------------------------------------------------------------
    # 7. DESCRIPTOR SLOT handling
    # -----------------------------------------------------------------
    print("[7] descriptor slot: present/dummy/none")
    present = eng.build_fixture(serial_descriptor="present")
    _, rep_p = eng.rewrite_edid(present, idA1)
    c.ok("present -> rewritten", rep_p["slot_action"] == "rewritten", rep_p["slot_action"])
    dummy = eng.build_fixture(serial_descriptor="dummy")
    _, rep_d = eng.rewrite_edid(dummy, idA1)
    c.ok("dummy -> replaced-dummy", rep_d["slot_action"] == "replaced-dummy", rep_d["slot_action"])
    none = eng.build_fixture(serial_descriptor="none")
    c.raises("none -> fail-closed", lambda: eng.rewrite_edid(none, idA1), eng.EdidError)

    # -----------------------------------------------------------------
    # 8. END-TO-END cmd_derive: manifest content + privacy on manifest
    # -----------------------------------------------------------------
    print("[8] end-to-end derive: manifest + masking")
    work = tempfile.mkdtemp(prefix="edid-model-")
    base_path = os.path.join(work, "base.edid")
    out_edid = os.path.join(work, "vm.edid")
    out_manifest = os.path.join(work, "vm.manifest.json")
    with open(base_path, "wb") as fh:
        fh.write(base)

    class Args:
        pass
    args = Args()
    args.base_edid = base_path
    args.gpu_serial = gpu
    args.gpu_serial_file = None
    args.gpu_serial_source = "override"
    args.vm_name = "DESKTOP-A"
    args.vm_uuid = "uuid-A"
    args.seed = seed
    args.seed_file = None
    args.out_edid = out_edid
    args.out_manifest = out_manifest
    args.edid_mode = "0644"
    args.manifest_mode = "0640"
    args.print_manifest = False
    rc = eng.cmd_derive(args)
    c.ok("cmd_derive rc==0", rc == 0)
    with open(out_manifest, "rb") as fh:
        manifest_bytes = fh.read()
    c.ok("original serial not in manifest", gpu.encode("ascii") not in manifest_bytes)
    man = json.loads(manifest_bytes.decode("utf-8"))
    c.ok("manifest gpu_serial_masked present",
         len(man["inputs"]["gpu_serial_masked"]) == 12)
    c.ok("manifest has no plaintext 'gpu_serial' key equal to raw",
         man["inputs"].get("gpu_serial_masked") != gpu)
    c.ok("manifest records HMAC method", man["derivation"]["method"] == "HMAC-SHA-256")
    c.ok("manifest checksums_valid", man["output"]["checksums_valid"] is True)
    c.ok("manifest reparse_ok", man["output"]["reparse_ok"] is True)
    c.ok("manifest preserves hdmi_vsdb", man["derivation"]["preserved"]["hdmi_vsdb"] is True)
    c.ok("manifest derived serial matches", man["derivation"]["derived_serial_string"] == idA1["serial_string"])
    # output EDID on disk equals in-memory rewrite
    with open(out_edid, "rb") as fh:
        c.ok("on-disk EDID == in-memory rewrite", fh.read() == blobA1)

    for name in os.listdir(work):
        os.unlink(os.path.join(work, name))
    os.rmdir(work)

    print("")
    print("edid-profile-model: %d passed, %d failed" % (c.passed, c.failed))
    return 0 if c.failed == 0 else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))

