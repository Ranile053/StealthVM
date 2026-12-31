#!/usr/bin/env python3
"""StealthVM per-VM display-profile (EDID) generator.

Rewrites a base EDID — captured from a physical HDMI dummy plug on a lab GPU —
into a per-VM EDID whose monitor serial identity is DETERMINISTICALLY derived
from the GPU serial assigned to the VM, the VM identity (name + UUID) and an
operator secret seed. Same (seed, GPU serial, VM) always yields the same bytes;
any change yields a different, still-valid EDID.

Only two fields are rewritten: the 0xFF serial-string descriptor and the 32-bit
serial number (base block bytes 12..15). Manufacturer / product code / product
name / timings / feature flags / chromaticity and every CTA-861 extension block
(audio data block, HDMI VSDB, ...) are preserved byte-for-byte.

Standard library only (hashlib, hmac, struct, json, ...). No external packages,
no subprocess, no network — GPU-serial procurement and sysfs discovery belong to
the operational shell module (modules/40-edid-profile.sh); this engine is pure
and hermetic so it can be unit-tested without hardware.

EDID 1.4 base block + CTA-861 extension layout: see docs/r23-edid-profile-generator.md.
Cross-checked against upstream qemu-11.0.3 hw/display/edid-generate.c.

`derive` publishes the EDID and its manifest as a pair: either both are new or both
stay as they were. It refuses to replace files that belong to another VM.

Exit codes:
  0  success
  1  fail-closed: corrupt/invalid EDID, missing serial slot, bad input, output
     files of another VM, output not written
  2  usage error (bad arguments)
"""

import argparse
import base64
import binascii
import datetime
import hashlib
import hmac
import json
import os
import stat
import struct
import sys
import tempfile

TOOL_VERSION = "1.0.0"
MANIFEST_SCHEMA = "stealthvm-edid-profile/1"

# Domain-separation tag for the HMAC message. Versioned so a future derivation
# change does not silently collide with v1 outputs.
DERIVE_TAG = b"stealthvm-edid-v1"

# Derived serial-string prefix. 'VMQA' = VM QA lab fixture. Kept short so the
# Crockford-free base32 body still fits the 13-byte EDID text descriptor with a
# newline terminator (prefix 5 + body 7 = 12 <= 12, matching QEMU's len cap).
SERIAL_STR_PREFIX = "VMQA-"
SERIAL_STR_BODY_LEN = 7
SERIAL_STR_MAX = 12  # content bytes, leaving >=1 byte for the 0x0A terminator

EDID_HEADER = bytes((0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00))
BLOCK_LEN = 128

# base-block descriptor table: four 18-byte slots.
DESC_OFFSETS = (54, 72, 90, 108)
DESC_LEN = 18

# display-descriptor tag byte (edid[o+3]) when edid[o:o+2] == 00 00.
TAG_SERIAL = 0xFF       # display product serial number (ASCII)
TAG_NAME = 0xFC         # display product name (ASCII)
TAG_ASCII = 0xFE        # alphanumeric data string (ASCII)
TAG_RANGE = 0xFD        # display range limits
TAG_STD_TIMINGS = 0xF7  # additional standard timing identifiers
TAG_DUMMY = 0x10        # dummy descriptor (unused slot)

# CTA-861 extension tag (edid[128*k] for extension k) and revision byte.
EXT_TAG_CTA = 0x02

# CTA-861 data-block collection tag codes (top 3 bits of the first byte).
CTA_DB_AUDIO = 1
CTA_DB_VIDEO = 2
CTA_DB_VENDOR = 3  # vendor-specific; HDMI VSDB has IEEE OUI 00-0C-03
CTA_DB_SPEAKER = 4
HDMI_IEEE_OUI = bytes((0x03, 0x0C, 0x00))  # little-endian 24-bit in the VSDB


class EdidError(Exception):
    """Fail-closed parse/rewrite error."""


# ---------------------------------------------------------------------------
# low-level helpers
# ---------------------------------------------------------------------------
def block_sum(block):
    """Return sum(block) & 0xFF. A valid 128-byte EDID block sums to 0 mod 256."""
    return sum(block) & 0xFF


def fix_block_checksum(block):
    """Set the last byte so the 128-byte block sums to 0 mod 256 (in place)."""
    partial = sum(block[0:BLOCK_LEN - 1]) & 0xFF
    block[BLOCK_LEN - 1] = (0x100 - partial) & 0xFF


def decode_pnp(hi, lo):
    """Decode the 5-bit-compressed, big-endian PNP manufacturer id (bytes 8..9)."""
    code = (hi << 8) | lo
    letters = [
        ((code >> 10) & 0x1F),
        ((code >> 5) & 0x1F),
        (code & 0x1F),
    ]
    out = []
    for value in letters:
        # 1..26 -> 'A'..'Z'; 0 or >26 is reserved/non-standard.
        if 1 <= value <= 26:
            out.append(chr(ord("@") + value))
        else:
            out.append("?")
    return "".join(out)


def ascii_text_from_descriptor(desc):
    """Extract the ASCII text of a 0xFC/0xFE/0xFF display descriptor.

    Text lives in bytes 5..17 (13 bytes), terminated by 0x0A if shorter, then
    space-padded. Returns the decoded string with the terminator and trailing
    spaces removed.
    """
    raw = bytes(desc[5:DESC_LEN])
    nl = raw.find(0x0A)
    if nl >= 0:
        raw = raw[:nl]
    return raw.decode("ascii", "replace").rstrip(" ")


def classify_descriptor(desc):
    """Return (kind, tag) for an 18-byte descriptor.

    kind is 'timing' for a detailed timing descriptor (pixel clock != 0) or
    'display' for a display descriptor; tag is the display-descriptor type byte
    (edid[o+3]) or None for a timing descriptor.
    """
    if desc[0] == 0 and desc[1] == 0:
        return "display", desc[3]
    return "timing", None


# ---------------------------------------------------------------------------
# parser
# ---------------------------------------------------------------------------
def parse_edid(blob):
    """Parse + validate an EDID blob. Raise EdidError on any corruption.

    Returns a dict describing the base block and every extension block. Validated:
    8-byte header, EDID version, per-block checksum (sum mod 256 == 0), the base
    block's declared extension count, and the total length (128 * (1 + N)).
    """
    if not isinstance(blob, (bytes, bytearray)):
        raise EdidError("internal: blob must be bytes")
    if len(blob) < BLOCK_LEN:
        raise EdidError("EDID too short: %d bytes (< %d)" % (len(blob), BLOCK_LEN))
    base = bytes(blob[0:BLOCK_LEN])

    if base[0:8] != EDID_HEADER:
        raise EdidError("bad EDID header: %s (expected 00 FF FF FF FF FF FF 00)"
                        % binascii.hexlify(base[0:8], " ").decode())

    version = base[18]
    revision = base[19]
    if version != 1:
        raise EdidError("unsupported EDID version %d.%d (only 1.x handled)"
                        % (version, revision))

    ext_count = base[126]
    expected_len = BLOCK_LEN * (1 + ext_count)
    if len(blob) != expected_len:
        raise EdidError("length mismatch: base declares %d extension block(s) "
                        "-> expected %d bytes, got %d"
                        % (ext_count, expected_len, len(blob)))

    base_ck = block_sum(base)
    if base_ck != 0:
        raise EdidError("base block checksum invalid: sum mod 256 = %d (want 0)" % base_ck)

    week = base[16]
    year_byte = base[17]
    # EDID 1.4: week 0 => year is a model year; week 0xFF => year is the
    # manufacture year. 1..54 are real weeks; 55..254 are reserved.
    if not (week <= 54 or week == 0xFF):
        raise EdidError("manufacture week byte out of range: %d (want 0..54 or 255)" % week)
    year = 1990 + year_byte

    descriptors = []
    for idx, off in enumerate(DESC_OFFSETS):
        desc = base[off:off + DESC_LEN]
        kind, tag = classify_descriptor(desc)
        entry = {"index": idx, "offset": off, "kind": kind}
        if kind == "display":
            entry["tag"] = tag
            entry["tag_hex"] = "0x%02x" % tag
            if tag in (TAG_SERIAL, TAG_NAME, TAG_ASCII):
                entry["text"] = ascii_text_from_descriptor(desc)
        else:
            entry["pixel_clock_khz"] = (desc[0] | (desc[1] << 8)) * 10
        descriptors.append(entry)

    extensions = []
    for k in range(ext_count):
        start = BLOCK_LEN * (1 + k)
        block = bytes(blob[start:start + BLOCK_LEN])
        ck = block_sum(block)
        if ck != 0:
            raise EdidError("extension block %d checksum invalid: sum mod 256 = %d (want 0)"
                            % (k, ck))
        tag = block[0]
        info = {"index": k, "tag": tag, "tag_hex": "0x%02x" % tag,
                "checksum_valid": True}
        if tag == EXT_TAG_CTA:
            info.update(parse_cta861(block))
        extensions.append(info)

    return {
        "bytes": len(blob),
        "blocks": 1 + ext_count,
        "header_valid": True,
        "version": version,
        "revision": revision,
        "manufacturer_pnp": decode_pnp(base[8], base[9]),
        "product_code": base[10] | (base[11] << 8),
        "serial_number": struct.unpack_from("<I", base, 12)[0],
        "week": week,
        "year": year,
        "descriptors": descriptors,
        "extension_count": ext_count,
        "extensions": extensions,
        "base_checksum_valid": True,
    }


def parse_cta861(block):
    """Parse a CTA-861 (tag 0x02) extension block's data-block collection.

    Returns a summary dict: revision, dtd offset, flag bits, and which data
    blocks are present (audio / video / HDMI VSDB). Enough to assert that audio
    and HDMI VSDB content survives a rewrite; the bytes themselves are preserved
    verbatim, so this is informational only.
    """
    revision = block[1]
    dtd_offset = block[2]
    flags = block[3]
    out = {
        "cta_revision": revision,
        "cta_dtd_offset": dtd_offset,
        "cta_underscan": bool(flags & 0x80),
        "cta_basic_audio": bool(flags & 0x40),
        "cta_ycbcr444": bool(flags & 0x20),
        "cta_ycbcr422": bool(flags & 0x10),
        "cta_native_dtd_count": flags & 0x0F,
        "has_audio_block": False,
        "has_video_block": False,
        "has_hdmi_vsdb": False,
        "vendor_blocks": [],
    }
    # data-block collection: bytes 4 .. dtd_offset-1 (dtd_offset==4 means none,
    # dtd_offset==0 means no DTDs and the collection runs to byte 127).
    if dtd_offset == 0:
        end = BLOCK_LEN - 1
    elif dtd_offset < 4:
        return out  # malformed offset; bytes are still preserved verbatim
    else:
        end = dtd_offset
    i = 4
    while i < end:
        header = block[i]
        db_tag = (header >> 5) & 0x07
        length = header & 0x1F
        payload = block[i + 1:i + 1 + length]
        if db_tag == CTA_DB_AUDIO:
            out["has_audio_block"] = True
        elif db_tag == CTA_DB_VIDEO:
            out["has_video_block"] = True
        elif db_tag == CTA_DB_VENDOR:
            oui = bytes(payload[0:3])
            out["vendor_blocks"].append(binascii.hexlify(oui).decode())
            if oui == HDMI_IEEE_OUI:
                out["has_hdmi_vsdb"] = True
        i += 1 + length
    return out


# ---------------------------------------------------------------------------
# derivation
# ---------------------------------------------------------------------------
def _as_bytes(value):
    if isinstance(value, (bytes, bytearray)):
        return bytes(value)
    return str(value).encode("utf-8")


def derive_identity(seed, gpu_serial, vm_name, vm_uuid):
    """Derive the per-VM monitor serial identity.

    HMAC-SHA-256 keyed by the operator secret seed over a domain-separated,
    NUL-delimited message of (GPU serial, VM name, VM UUID). Returns a dict with
    the 32-bit serial number and the serial string. Deterministic in its inputs.
    """
    if not seed:
        raise EdidError("empty secret seed (refusing to derive a guessable identity)")
    if not gpu_serial:
        raise EdidError("empty GPU serial")
    if not vm_name:
        raise EdidError("empty VM name")
    if not vm_uuid:
        raise EdidError("empty VM UUID")

    msg = b"\x00".join((
        DERIVE_TAG,
        _as_bytes(gpu_serial),
        _as_bytes(vm_name),
        _as_bytes(vm_uuid),
    ))
    digest = hmac.new(_as_bytes(seed), msg, hashlib.sha256).digest()

    # 32-bit serial, forced non-zero (0 means "unused" in EDID).
    serial32 = struct.unpack_from("<I", digest, 0)[0] or 1

    body = base64.b32encode(digest[4:12]).decode("ascii").rstrip("=")[:SERIAL_STR_BODY_LEN]
    serial_str = (SERIAL_STR_PREFIX + body)[:SERIAL_STR_MAX]

    return {
        "serial_number_le32": serial32,
        "serial_string": serial_str,
        "message_template": r"stealthvm-edid-v1\0<gpu_serial>\0<vm_name>\0<vm_uuid>",
        "method": "HMAC-SHA-256",
    }


def write_serial_descriptor(base, off, serial_str):
    """Write a 0xFF display product serial descriptor into slot at `off`."""
    base[off + 0] = 0x00
    base[off + 1] = 0x00
    base[off + 2] = 0x00
    base[off + 3] = TAG_SERIAL
    base[off + 4] = 0x00
    text = serial_str.encode("ascii")
    if len(text) > 13:
        raise EdidError("derived serial string too long for descriptor: %r" % serial_str)
    for j in range(13):
        base[off + 5 + j] = 0x20  # space pad
    base[off + 5:off + 5 + len(text)] = text
    if len(text) < 13:
        base[off + 5 + len(text)] = 0x0A  # newline terminator


def choose_serial_slot(parsed):
    """Pick the descriptor slot to carry the 0xFF serial.

    Preference: (1) an existing 0xFF serial descriptor -> rewrite it.
    Otherwise (2) a reusable slot: a dummy (0x10) descriptor, or a fully-zero
    slot (common 'unused' encoding). Never overwrite a timing, name (0xFC),
    range (0xFD), ASCII (0xFE) or std-timings (0xF7) descriptor. Returns
    (index, offset, action) or raises EdidError when no slot is free.
    """
    for d in parsed["descriptors"]:
        if d["kind"] == "display" and d.get("tag") == TAG_SERIAL:
            return d["index"], d["offset"], "rewritten"
    for d in parsed["descriptors"]:
        if d["kind"] == "display" and d.get("tag") == TAG_DUMMY:
            return d["index"], d["offset"], "replaced-dummy"
    return None


def is_zero_slot(base, off):
    return all(b == 0 for b in base[off:off + DESC_LEN])


def rewrite_edid(blob, identity):
    """Return (new_blob, report). Rewrite only the 0xFF serial + LE32 serial.

    Extension blocks are copied verbatim. The base block checksum is recomputed.
    The result is re-parsed to self-verify before return (fail-closed).
    """
    parsed = parse_edid(blob)
    out = bytearray(blob)
    base = out  # base block is out[0:128]; slice assignment below stays in range

    # (a) 32-bit serial number, base bytes 12..15, little-endian.
    struct.pack_into("<I", base, 12, identity["serial_number_le32"])

    # (b) 0xFF serial-string descriptor.
    slot = choose_serial_slot(parsed)
    if slot is None:
        # last resort: a genuinely empty (all-zero) slot.
        for d in parsed["descriptors"]:
            off = d["offset"]
            if is_zero_slot(base, off):
                slot = (d["index"], off, "added-empty-slot")
                break
    if slot is None:
        raise EdidError("no free descriptor slot for the 0xFF serial: all four "
                        "slots carry timing/name/range/ascii content "
                        "(refusing to overwrite valid data)")
    slot_index, slot_off, slot_action = slot
    write_serial_descriptor(base, slot_off, identity["serial_string"])

    # (c) recompute the base block checksum; extensions are untouched/valid.
    fix_block_checksum(base)

    new_blob = bytes(out)

    # (d) self-verify: full re-parse of the rewritten EDID.
    reparsed = parse_edid(new_blob)
    if reparsed["serial_number"] != identity["serial_number_le32"]:
        raise EdidError("self-check: serial number did not round-trip")
    got = None
    for d in reparsed["descriptors"]:
        if d.get("tag") == TAG_SERIAL:
            got = d.get("text")
            break
    if got != identity["serial_string"]:
        raise EdidError("self-check: serial string did not round-trip (%r != %r)"
                        % (got, identity["serial_string"]))

    report = {
        "slot_index": slot_index,
        "slot_offset": slot_off,
        "slot_action": slot_action,
        "reparsed": reparsed,
    }
    return new_blob, report


# ---------------------------------------------------------------------------
# I/O helpers
# ---------------------------------------------------------------------------
def read_bytes(path, limit=1 << 20):
    try:
        with open(path, "rb") as handle:
            data = handle.read(limit + 1)
    except OSError as error:
        raise EdidError("cannot read %s: %s" % (path, error.strerror or error)) from None
    if len(data) > limit:
        raise EdidError("input %s too large (> %d bytes)" % (path, limit))
    return data


def read_secret_text(path):
    """Read a secret/identifier from a file, dropping a single trailing newline."""
    data = read_bytes(path, limit=1 << 16)
    text = data.decode("utf-8", "strict")
    if text.endswith("\r\n"):
        text = text[:-2]
    elif text.endswith("\n") or text.endswith("\r"):
        text = text[:-1]
    return text


def _discard(paths):
    for path in paths:
        try:
            os.unlink(path)
        except OSError:
            pass


def write_files(files):
    """Replace every `(path, data, mode)` in `files`, or leave all of them as they were.

    Before the first path changes, all new content is on disk and every old file has a
    second link. If an old file cannot be put back, the error says where it is.
    """
    new, old, changed = [], {}, []
    path = None
    try:
        for path, data, mode in files:
            parent = os.path.dirname(os.path.abspath(path))
            os.makedirs(parent, exist_ok=True)
            if os.path.lexists(path) and not stat.S_ISREG(os.lstat(path).st_mode):
                raise OSError(0, "not a regular file")
            handle, tmp = tempfile.mkstemp(prefix=".vmedid-", dir=parent)
            new.append(tmp)
            with os.fdopen(handle, "wb") as output:
                output.write(data)
                output.flush()
                os.fsync(output.fileno())
            os.chmod(tmp, mode)
            if os.path.lexists(path):
                os.link(path, tmp + ".old")
                old[path] = tmp + ".old"
        for (path, _, _), tmp in zip(files, new):
            os.replace(tmp, path)
            changed.append(path)
    except OSError as error:
        reason, lost = "cannot write %s: %s" % (path, error.strerror or error), []
        for path in changed:
            try:
                if path in old:
                    os.replace(old[path], path)
                else:
                    os.unlink(path)
            except OSError:
                lost.append("%s (old file: %s)" % (path, old.pop(path, "none")))
        _discard(new)
        _discard(old.values())
        if lost:
            raise EdidError("%s; could not put back %s" % (reason, ", ".join(lost))) from None
        raise EdidError(reason + "; the previous files were kept") from None
    _discard(old.values())


def sha256_hex(data):
    return hashlib.sha256(data).hexdigest()


# Minimum serial length for the substring privacy net. A 1-3 character token
# appears in almost any 128-256 byte blob by chance, so substring-matching it
# yields false positives and it is not a realistic hardware serial anyway. The
# PRIMARY guarantee is structural: rewrite_edid() only ever writes the DERIVED
# serial, never the original. This net is defense-in-depth for the realistic case.
SERIAL_LEAK_MIN_LEN = 4


def serial_leaks_into(gpu_serial, haystack):
    """True if a realistic-length original GPU serial appears verbatim in bytes."""
    needle = gpu_serial.encode("ascii", "ignore")
    if len(needle) < SERIAL_LEAK_MIN_LEN:
        return False
    return needle in haystack


# ---------------------------------------------------------------------------
# subcommands
# ---------------------------------------------------------------------------
def resolve_seed(args):
    if args.seed_file:
        return read_secret_text(args.seed_file)
    if args.seed is not None:
        return args.seed
    env = os.environ.get("STEALTHVM_EDID_SEED")
    if env:
        return env
    raise EdidError("no secret seed: pass --seed-file / --seed or set STEALTHVM_EDID_SEED")


def resolve_gpu_serial(args):
    if args.gpu_serial_file:
        return read_secret_text(args.gpu_serial_file)
    if args.gpu_serial is not None:
        return args.gpu_serial
    raise EdidError("no GPU serial: pass --gpu-serial-file or --gpu-serial")


def refuse_foreign_output(edid_path, manifest_path, vm_name, vm_uuid):
    """Never replace another VM's files: different VM names can map to one file name.

    The manifest says whose files they are. The same name or the same UUID means the
    same VM, possibly renamed or with a new identity.
    """
    if not os.path.lexists(manifest_path):
        if os.path.lexists(edid_path):
            raise EdidError("%s has no manifest, so its VM is unknown; move it away first" % edid_path)
        return
    try:
        vm = json.loads(read_bytes(manifest_path).decode("utf-8"))["vm"]
        name, uuid = str(vm["name"]), str(vm["uuid"])
    except (ValueError, KeyError, TypeError):
        raise EdidError("cannot tell which VM %s belongs to; move it and its EDID away first"
                        % manifest_path) from None
    if uuid.lower() != vm_uuid.lower():
        if name != vm_name:
            raise EdidError("%s belongs to another VM, %r (%s); rename this VM or choose another "
                            "output directory" % (manifest_path, name, uuid))
        sys.stderr.write("note: replacing the files of %r, whose UUID was %s\n" % (name, uuid))


def cmd_derive(args):
    edid_mode, manifest_mode = _parse_mode(args.edid_mode), _parse_mode(args.manifest_mode)
    refuse_foreign_output(args.out_edid, args.out_manifest, args.vm_name, args.vm_uuid)
    seed = resolve_seed(args)
    gpu_serial = resolve_gpu_serial(args)
    if not gpu_serial:
        raise EdidError("resolved GPU serial is empty")

    base_blob = read_bytes(args.base_edid)
    base_parsed = parse_edid(base_blob)

    identity = derive_identity(seed, gpu_serial, args.vm_name, args.vm_uuid)
    new_blob, report = rewrite_edid(base_blob, identity)
    reparsed = report["reparsed"]

    # fail-closed privacy guard: the ORIGINAL GPU serial must never appear
    # (as ASCII) in the emitted EDID.
    substring_checked = len(gpu_serial.encode("ascii", "ignore")) >= SERIAL_LEAK_MIN_LEN
    if serial_leaks_into(gpu_serial, new_blob):
        raise EdidError("privacy: original GPU serial leaked into output EDID")

    cta = next((e for e in reparsed["extensions"] if e["tag"] == EXT_TAG_CTA), None)
    per_block = [{"block": 0, "tag": "base", "sum_mod256": 0, "valid": True}]
    for ext in reparsed["extensions"]:
        per_block.append({"block": ext["index"] + 1, "tag": ext["tag_hex"],
                          "sum_mod256": 0, "valid": ext["checksum_valid"]})

    manifest = {
        "schema": MANIFEST_SCHEMA,
        "tool_version": TOOL_VERSION,
        "generated_utc": datetime.datetime.now(datetime.timezone.utc)
                                  .strftime("%Y-%m-%dT%H:%M:%SZ"),
        "vm": {"name": args.vm_name, "uuid": args.vm_uuid},
        "inputs": {
            "base_edid_path": args.base_edid,
            "base_edid_sha256": sha256_hex(base_blob),
            "base_edid_blocks": base_parsed["blocks"],
            "base_edid_bytes": base_parsed["bytes"],
            "gpu_serial_source": args.gpu_serial_source,
            # SECRET: never the plaintext serial. Hash + short mask only.
            "gpu_serial_sha256": sha256_hex(_as_bytes(gpu_serial)),
            "gpu_serial_masked": sha256_hex(_as_bytes(gpu_serial))[:12],
            "seed_fingerprint": sha256_hex(_as_bytes(seed))[:16],
            "privacy_substring_checked": substring_checked,
        },
        "derivation": {
            "method": identity["method"],
            "message_template": identity["message_template"],
            "derived_serial_string": identity["serial_string"],
            "derived_serial_number_le32": identity["serial_number_le32"],
            "serial_descriptor_slot": {
                "index": report["slot_index"],
                "offset": report["slot_offset"],
                "action": report["slot_action"],
            },
            "preserved": {
                "manufacturer_pnp": base_parsed["manufacturer_pnp"],
                "product_code": base_parsed["product_code"],
                "product_name": next((d.get("text") for d in base_parsed["descriptors"]
                                      if d.get("tag") == TAG_NAME), None),
                "week": base_parsed["week"],
                "year": base_parsed["year"],
                "week_year_policy": "preserved-from-base",
                "cta861_extensions": sum(1 for e in base_parsed["extensions"]
                                         if e["tag"] == EXT_TAG_CTA),
                "cta861_basic_audio": bool(cta and cta.get("cta_basic_audio")),
                "cta861_audio_block": bool(cta and cta.get("has_audio_block")),
                "hdmi_vsdb": bool(cta and cta.get("has_hdmi_vsdb")),
            },
        },
        "output": {
            "edid_path": args.out_edid,
            "edid_sha256": sha256_hex(new_blob),
            "blocks": reparsed["blocks"],
            "bytes": reparsed["bytes"],
            "checksums_valid": all(b["valid"] for b in per_block),
            "per_block_checksum": per_block,
            "reparse_ok": True,
        },
    }

    manifest_bytes = (json.dumps(manifest, indent=2, sort_keys=False) + "\n").encode("utf-8")

    # privacy guard on the manifest too.
    if serial_leaks_into(gpu_serial, manifest_bytes):
        raise EdidError("privacy: original GPU serial leaked into manifest")

    # The manifest goes first. If the process is killed in between, its edid_sha256 does not
    # match the old EDID, and the next run still knows whose files these are and repairs them.
    write_files([(args.out_manifest, manifest_bytes, manifest_mode),
                 (args.out_edid, new_blob, edid_mode)])

    sys.stderr.write("ok: wrote %s (%d bytes, %d block(s)) + %s\n"
                     % (args.out_edid, len(new_blob), reparsed["blocks"], args.out_manifest))
    if args.print_manifest:
        sys.stdout.write(manifest_bytes.decode("utf-8"))
    return 0


def cmd_parse(args):
    blob = read_bytes(args.base_edid)
    parsed = parse_edid(blob)
    parsed["sha256"] = sha256_hex(blob)
    if args.json:
        sys.stdout.write(json.dumps(parsed, indent=2) + "\n")
    else:
        sys.stdout.write(
            "EDID %d block(s), %d bytes, v%d.%d, mfg=%s product=0x%04x serial=%d week=%d year=%d\n"
            % (parsed["blocks"], parsed["bytes"], parsed["version"], parsed["revision"],
               parsed["manufacturer_pnp"], parsed["product_code"], parsed["serial_number"],
               parsed["week"], parsed["year"]))
        for d in parsed["descriptors"]:
            label = d.get("tag_hex", "timing")
            extra = d.get("text", "") if "text" in d else ""
            sys.stdout.write("  desc[%d]@%d %-6s %s %s\n"
                             % (d["index"], d["offset"], d["kind"], label, extra))
    return 0


def _parse_mode(text):
    try:
        return int(text, 8)
    except (TypeError, ValueError):
        raise EdidError("bad file mode %r (expected octal, e.g. 0644)" % text) from None


# ---------------------------------------------------------------------------
# test fixture maker (valid base EDID, optional CTA-861 audio + HDMI VSDB)
# ---------------------------------------------------------------------------
def build_fixture(vendor="DEL", product_code=0x4321, serial32=0x01020304,
                  name="StealthVM Lab", serial_str="DUMMYSER0", week=10, year=2023,
                  serial_descriptor="present", with_cta=False):
    """Build a syntactically valid EDID for tests. `serial_descriptor` is one of
    'present' (a 0xFF slot), 'dummy' (a 0x10 slot, no 0xFF), or 'none' (name +
    range fill all slots so no reusable slot exists)."""
    base = bytearray(BLOCK_LEN)
    base[0:8] = EDID_HEADER
    v = ((ord(vendor[0]) - ord("@")) & 0x1F) << 10
    v |= ((ord(vendor[1]) - ord("@")) & 0x1F) << 5
    v |= ((ord(vendor[2]) - ord("@")) & 0x1F)
    struct.pack_into(">H", base, 8, v)
    struct.pack_into("<H", base, 10, product_code)
    struct.pack_into("<I", base, 12, serial32)
    base[16] = week
    base[17] = (year - 1990) & 0xFF
    base[18] = 1
    base[19] = 4
    base[20] = 0xA5  # digital input
    base[21] = 52
    base[22] = 32
    base[23] = 120
    base[24] = 0x06

    def desc_text(off, tag, text):
        base[off + 0] = 0
        base[off + 1] = 0
        base[off + 2] = 0
        base[off + 3] = tag
        base[off + 4] = 0
        raw = text.encode("ascii")[:13]
        for j in range(13):
            base[off + 5 + j] = 0x20
        base[off + 5:off + 5 + len(raw)] = raw
        if len(raw) < 13:
            base[off + 5 + len(raw)] = 0x0A

    def desc_range(off):
        base[off + 0] = 0
        base[off + 3] = TAG_RANGE
        base[off + 5] = 50
        base[off + 6] = 125
        base[off + 7] = 30
        base[off + 8] = 160
        base[off + 9] = 255
        base[off + 10] = 0x01
        base[off + 11] = 0x0A
        for j in range(12, 18):
            base[off + j] = 0x20

    def desc_dummy(off):
        base[off + 0] = 0
        base[off + 3] = TAG_DUMMY

    # slot 0: a detailed timing descriptor (non-zero pixel clock) so a timing
    # block is always present and preserved.
    struct.pack_into("<H", base, DESC_OFFSETS[0], 9600)  # pixel clock placeholder
    base[DESC_OFFSETS[0] + 2] = 0x80

    desc_text(DESC_OFFSETS[1], TAG_NAME, name)

    if serial_descriptor == "present":
        desc_text(DESC_OFFSETS[2], TAG_SERIAL, serial_str)
        desc_range(DESC_OFFSETS[3])
    elif serial_descriptor == "dummy":
        desc_range(DESC_OFFSETS[2])
        desc_dummy(DESC_OFFSETS[3])
    elif serial_descriptor == "none":
        desc_range(DESC_OFFSETS[2])
        desc_text(DESC_OFFSETS[3], TAG_ASCII, "no-free-slot")
    else:
        raise EdidError("bad serial_descriptor mode %r" % serial_descriptor)

    base[126] = 1 if with_cta else 0
    fix_block_checksum(base)

    blob = bytearray(base)
    if with_cta:
        blob += bytearray(build_cta861())
    return bytes(blob)


def build_cta861():
    """Build a valid CTA-861 rev 3 extension block with a basic-audio flag, an
    audio data block, a video data block and an HDMI VSDB (IEEE OUI 00-0C-03)."""
    block = bytearray(BLOCK_LEN)
    block[0] = EXT_TAG_CTA
    block[1] = 0x03  # revision 3
    block[3] = 0x40  # basic audio supported

    body = bytearray()
    # video data block: tag 2, one SVD (VIC 16 = 1080p60).
    body += bytes(((CTA_DB_VIDEO << 5) | 1, 16))
    # audio data block: tag 1, one SAD (3 bytes: LPCM, 2ch, 48kHz, 16-bit).
    body += bytes(((CTA_DB_AUDIO << 5) | 3, 0x09, 0x07, 0x07))
    # vendor-specific (HDMI VSDB): tag 3, OUI 00-0C-03 + phys addr 1.0.0.0.
    body += bytes(((CTA_DB_VENDOR << 5) | 5,)) + HDMI_IEEE_OUI + bytes((0x10, 0x00))
    # speaker allocation data block: tag 4, 3 bytes.
    body += bytes(((CTA_DB_SPEAKER << 5) | 3, 0x01, 0x00, 0x00))

    block[4:4 + len(body)] = body
    dtd_offset = 4 + len(body)
    block[2] = dtd_offset  # no DTDs in this fixture; collection ends here
    fix_block_checksum(block)
    return bytes(block)


def corrupt(blob, how):
    out = bytearray(blob)
    if how == "header":
        out[0] ^= 0xFF
    elif how == "checksum":
        out[127] ^= 0xFF
    elif how == "length":
        out = out[:-1]  # truncate one byte
    elif how == "blocks":
        out[126] = 3  # claim 3 extensions, provide 0/1
    elif how == "ext-checksum":
        if len(out) >= 256:
            out[255] ^= 0xFF
    else:
        raise EdidError("unknown corruption %r" % how)
    return bytes(out)


def cmd_make_fixture(args):
    blob = build_fixture(
        vendor=args.vendor, product_code=int(args.product_code, 0),
        serial32=int(args.serial32, 0), name=args.name, serial_str=args.serial_str,
        week=args.week, year=args.year, serial_descriptor=args.serial_descriptor,
        with_cta=args.with_cta)
    if args.corrupt:
        blob = corrupt(blob, args.corrupt)
    write_files([(args.out, blob, 0o644)])
    sys.stderr.write("ok: wrote fixture %s (%d bytes)\n" % (args.out, len(blob)))
    return 0


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------
def build_parser():
    parser = argparse.ArgumentParser(
        prog="vm_edid_profile.py",
        description="StealthVM per-VM EDID display-profile generator (stdlib only).")
    sub = parser.add_subparsers(dest="command")

    d = sub.add_parser("derive", help="derive a per-VM EDID + manifest from a base EDID")
    d.add_argument("--base-edid", required=True, metavar="FILE")
    d.add_argument("--gpu-serial", metavar="STR")
    d.add_argument("--gpu-serial-file", metavar="FILE")
    d.add_argument("--gpu-serial-source", default="unspecified", metavar="LABEL",
                   help="provenance label recorded in the manifest (e.g. override/nvidia-smi/sysfs)")
    d.add_argument("--vm-name", required=True, metavar="STR")
    d.add_argument("--vm-uuid", required=True, metavar="STR")
    d.add_argument("--seed", metavar="STR")
    d.add_argument("--seed-file", metavar="FILE")
    d.add_argument("--out-edid", required=True, metavar="FILE")
    d.add_argument("--out-manifest", required=True, metavar="FILE")
    d.add_argument("--edid-mode", default="0644", metavar="OCTAL")
    d.add_argument("--manifest-mode", default="0640", metavar="OCTAL")
    d.add_argument("--print-manifest", action="store_true")
    d.set_defaults(func=cmd_derive)

    p = sub.add_parser("parse", help="parse + validate an EDID")
    p.add_argument("--base-edid", required=True, metavar="FILE")
    p.add_argument("--json", action="store_true")
    p.set_defaults(func=cmd_parse)

    f = sub.add_parser("make-fixture", help="write a valid test EDID (optionally corrupt/CTA)")
    f.add_argument("--out", required=True, metavar="FILE")
    f.add_argument("--vendor", default="DEL")
    f.add_argument("--product-code", default="0x4321")
    f.add_argument("--serial32", default="0x01020304")
    f.add_argument("--name", default="StealthVM Lab")
    f.add_argument("--serial-str", default="DUMMYSER0")
    f.add_argument("--week", type=int, default=10)
    f.add_argument("--year", type=int, default=2023)
    f.add_argument("--serial-descriptor", choices=("present", "dummy", "none"),
                   default="present")
    f.add_argument("--with-cta", action="store_true")
    f.add_argument("--corrupt", choices=("header", "checksum", "length", "blocks",
                                         "ext-checksum"))
    f.set_defaults(func=cmd_make_fixture)
    return parser


def main(argv=None):
    parser = build_parser()
    args = parser.parse_args(argv)
    if not getattr(args, "func", None):
        parser.print_help(sys.stderr)
        return 2
    try:
        return args.func(args)
    except EdidError as error:
        sys.stderr.write("error: %s\n" % error)
        return 1


if __name__ == "__main__":
    sys.exit(main())

