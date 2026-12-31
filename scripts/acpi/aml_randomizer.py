#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
#
# AutoVirt R3 ACPI: aml_randomizer.py
#
# Deterministic ASL (.dsl) mutator.  Input is a .dsl.tmpl-after-sentinel-
# substitution; output is a semantically-equivalent .dsl whose iasl-
# compiled AML bytes differ from any other seed's output.
#
# Transformations (each per-method, seeded from HMAC(seed, method_fullname)
# or HMAC(seed, identifier)):
#
#   1) Local[N] permutation on Local0..Local6 inside every Method() body.
#      Local7 is never permuted (scratch for the dead-store pool).
#   2) Dead-store injection: 1..3 no-op statements at the top of each
#      method body, drawn from a Local7-scratch pool so they cannot
#      collide with the permuted Local0..6.
#   3) Internal helper name randomization: identifiers NOT on the
#      standard/allowlist are renamed to a 4-char HMAC-derived name.
#      Underscore-prefixed names (_HID, _STA, ...) are preserved.
#   4) Package reordering: NOT performed in R3 (task says skip).
#   5) Comment stripping: optional (--strip-comments) so template-
#      author hints never leak into the pre-iasl .dsl.
#
# Idempotency: same (seed, input) -> byte-identical output.  Seed-
# sensitivity: different seeds yield different AML bytecode (verified
# by compiling with iasl and comparing .aml bytes).
#
# Pure Python 3, stdlib only (hashlib, hmac, re, sys, argparse, os,
# pathlib).

from __future__ import annotations

import argparse
import hashlib
import hmac
import os
import re
import stat        # AR-58: re-apply a replaced target's permission bits
import sys
import tempfile    # AR-58: unique, exclusively-created temp file
from pathlib import Path
from typing import Dict, List, Tuple

# --------------------------------------------------------------------------
# Reserved names that MUST NOT be renamed.
#
# Rule 1: any identifier starting with '_' is an ACPI standard name.
# Rule 2: the explicit set below covers non-underscore names that are
#         load-bearing (scope paths acpi-build.c emits, cross-SSDT
#         External() targets, and OperationRegion/Field names whose
#         references use the ^ScopeOp prefix which the tokenizer would
#         otherwise split).
# --------------------------------------------------------------------------
_RESERVED_EXPLICIT = frozenset({
    # Root scopes
    "OSYS",
    # Bus/device scope names emitted by acpi-build.c
    "PCI0", "LPCB", "MCHC", "PCIE", "PDRC", "PEGP", "PEG1",
    "GFX0", "HDAU", "GLAN", "HDEF", "XHC1", "SAT0", "SAT1", "SAT2",
    "EHC1", "SMB1", "SBUS", "SPIC", "THRM", "IDE1", "PCIB",
    "OHC1", "AZAL",
    # Device names used in shipped SSDTs
    "EC0", "BAT0", "AC0", "FAN0", "TZ0", "LID0", "PWRB", "SLPB",
    # OperationRegion / Field names referenced via ^ScopeOp (keep
    # as-is in R3 to avoid chasing cross-method ^ references)
    "ECDR", "ECDB", "ECSR", "ECSB",
    # Cross-SSDT shared names (External()-bound between fake_battery
    # and spoofed_devices). Must stay IDENTICAL across both files or
    # the External() link dangles at OSPM load. Running the randomizer
    # independently on each .dsl would otherwise map these to two
    # DIFFERENT 4-char hashes. R3-fix per validator: reserve verbatim.
    "ACS", "BRMC", "BLFC", "BCNT", "FSPD",
    # ACPI operator names that look like identifiers to a lexical
    # tokenizer -- never rename these.
    "Store", "Add", "Subtract", "Multiply", "Divide", "And", "Or",
    "Xor", "Not", "Increment", "Decrement", "Return", "If", "Else",
    "ElseIf", "While", "Break", "Continue", "Switch", "Case",
    "Default", "Method", "Name", "Scope", "Device", "ThermalZone",
    "Processor", "PowerResource", "OperationRegion", "Field",
    "IndexField", "BankField", "External", "Mutex", "Event",
    "Package", "VarPackage", "Buffer", "ResourceTemplate",
    "DefinitionBlock", "Include", "DataTableRegion",
    "EisaId", "ToUUID", "Unicode", "ToString", "ToHexString",
    "ToDecimalString", "ToInteger", "ToBuffer", "SizeOf",
    "DerefOf", "RefOf", "CondRefOf", "ObjectType", "Index",
    "IO", "Memory32Fixed", "Memory32", "IRQ", "IRQNoFlags", "DMA",
    "Register", "QWordMemory", "DWordMemory", "QWordIO", "DWordIO",
    "Interrupt", "GpioInt", "GpioIo", "I2cSerialBus", "SPI",
    "UART", "FixedIO", "StartDependentFn", "EndDependentFn",
    "VendorShort", "VendorLong",
    "Decode16", "Decode10", "ReadOnly", "ReadWrite",
    "Serialized", "NotSerialized", "Acquire", "Release",
    "Signal", "Wait", "Reset", "Stall", "Sleep",
    "Notify", "Fatal", "BreakPoint", "Debug", "NoOp",
    "LEqual", "LGreater", "LGreaterEqual", "LLess", "LLessEqual",
    "LNot", "LNotEqual", "LAnd", "LOr",
    "Zero", "One", "Ones", "Revision",
    # Field unit access keywords
    "AnyAcc", "ByteAcc", "WordAcc", "DWordAcc", "QWordAcc",
    "BufferAcc",
    "Lock", "NoLock",
    "Preserve", "WriteAsOnes", "WriteAsZeros",
    # OperationRegion space keywords
    "SystemIO", "SystemMemory", "PCI_Config", "EmbeddedControl",
    "SMBus", "SystemCMOS", "PciBarTarget", "IPMI", "GeneralPurposeIo",
    "GenericSerialBus", "PCC",
    # Register address-space for Register()
    "AML_AS_SYSTEM_IO", "AML_AS_SYSTEM_MEMORY", "AML_AS_PCI_CONFIG",
    # Boolean/type literals that appear bare
    "TRUE", "FALSE",
    # Common Arg<N> references
    "Arg0", "Arg1", "Arg2", "Arg3", "Arg4", "Arg5", "Arg6",
    # Local<N> handled separately -- do NOT include here or the Local
    # permutation rewriter would miss them.
})

# Identifier regex: ASL identifiers are 1..4 chars, ASCII upper/digit/underscore,
# but the lexer-level token can appear as any [A-Za-z_][A-Za-z0-9_]* within the
# source file (iasl itself is lenient).  We match that broader shape so a
# token like "Local3" is seen as one unit.
_IDENT_RE = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")

# Tokenization pattern: strings, comments, numbers, identifiers, everything
# else one char at a time.  ORDER MATTERS -- longest/most-specific first.
_TOKEN_RE = re.compile(
    r"""
    (?P<str>  \"(?:\\.|[^\"\\])*\" )          |   # double-quoted string
    (?P<lc>   //[^\n]*               )          |   # // line comment
    (?P<bc>   /\*(?:[^*]|\*(?!/))*\*/)          |   # /* block comment */
    (?P<hex>  0[xX][0-9A-Fa-f]+      )          |   # hex literal
    (?P<num>  [0-9]+                 )          |   # decimal literal
    (?P<id>   [A-Za-z_][A-Za-z0-9_]* )          |   # identifier
    (?P<ws>   \s+                    )          |   # whitespace
    (?P<any>  .                      )              # anything else
    """,
    re.VERBOSE | re.DOTALL,
)


class RandomizerError(RuntimeError):
    pass


# --------------------------------------------------------------------------
# Seeded deterministic streams.  Each uses HMAC-SHA256 keyed by the
# build seed (bytes) with distinct domain-separation labels.
# --------------------------------------------------------------------------
def _hmac_bytes(seed: bytes, label: str, salt: str = "") -> bytes:
    msg = (label + "\x00" + salt).encode("utf-8")
    return hmac.new(seed, msg, hashlib.sha256).digest()


def _stream_u32(seed: bytes, label: str) -> List[int]:
    """Deterministic stream of 32-bit unsigned ints."""
    out: List[int] = []
    for ctr in range(8):
        h = _hmac_bytes(seed, label, str(ctr))
        for i in range(0, 32, 4):
            out.append(int.from_bytes(h[i : i + 4], "big"))
    return out


def _perm_0_to_6(seed: bytes, method_fullname: str) -> List[int]:
    """Fisher-Yates over [0..6] seeded from HMAC(seed, 'LOCAL:' + method)."""
    stream = _stream_u32(seed, "LOCAL:" + method_fullname)
    perm = list(range(7))
    si = 0
    for i in range(6, 0, -1):
        j = stream[si] % (i + 1)
        si += 1
        perm[i], perm[j] = perm[j], perm[i]
    return perm


def _rename_ident(seed: bytes, oldname: str, taken: Dict[str, str]) -> str:
    """4-char uppercase name derived from HMAC(seed, 'NAME:' + oldname).
    Collisions (same 4 chars from different oldnames) resolved by a
    counter suffix fed back into HMAC until unique."""
    alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZ"
    alnum = alphabet + "0123456789"
    for counter in range(0, 1 << 16):
        label = f"NAME:{oldname}:{counter}"
        h = _hmac_bytes(seed, label)
        # First char must be a letter (ACPI NameString rule).
        c0 = alphabet[h[0] % len(alphabet)]
        c1 = alnum[h[1] % len(alnum)]
        c2 = alnum[h[2] % len(alnum)]
        c3 = alnum[h[3] % len(alnum)]
        candidate = c0 + c1 + c2 + c3
        if candidate in _RESERVED_EXPLICIT:
            continue
        if candidate.startswith("_"):
            continue
        if candidate in taken.values():
            continue
        return candidate
    raise RandomizerError(f"could not generate unique rename for {oldname!r}")


# --------------------------------------------------------------------------
# Method-body extraction and Local<N> rewrite.
# --------------------------------------------------------------------------
_METHOD_HDR_RE = re.compile(
    r"\bMethod\s*\(\s*(?P<name>[A-Za-z_][A-Za-z0-9_]*|\\?[A-Za-z_\\\.][\w\\\.]*)",
)


def _find_method_bodies(src: str) -> List[Tuple[int, int, str]]:
    """Return a list of (body_open_brace_idx, body_close_brace_idx, method_name).
    body_open_brace_idx points AT the '{', body_close_brace_idx points AT the '}'."""
    results: List[Tuple[int, int, str]] = []
    for m in _METHOD_HDR_RE.finditer(src):
        name = m.group("name")
        # Walk past the signature parens.
        i = m.end()
        depth = 1
        while i < len(src) and depth > 0:
            ch = src[i]
            if ch == "(":
                depth += 1
            elif ch == ")":
                depth -= 1
                if depth == 0:
                    i += 1
                    break
            elif ch == '"':
                i += 1
                while i < len(src) and src[i] != '"':
                    if src[i] == "\\" and i + 1 < len(src):
                        i += 2
                        continue
                    i += 1
            i += 1
        # Skip whitespace/comments to '{'.
        while i < len(src):
            if src[i].isspace():
                i += 1
                continue
            if src.startswith("//", i):
                nl = src.find("\n", i)
                i = len(src) if nl == -1 else nl + 1
                continue
            if src.startswith("/*", i):
                end = src.find("*/", i + 2)
                if end == -1:
                    raise RandomizerError("unterminated /* comment")
                i = end + 2
                continue
            break
        if i >= len(src) or src[i] != "{":
            continue
        body_open = i
        depth = 1
        i += 1
        while i < len(src) and depth > 0:
            ch = src[i]
            if ch == '"':
                i += 1
                while i < len(src) and src[i] != '"':
                    if src[i] == "\\" and i + 1 < len(src):
                        i += 2
                        continue
                    i += 1
                i += 1
                continue
            if src.startswith("//", i):
                nl = src.find("\n", i)
                i = len(src) if nl == -1 else nl + 1
                continue
            if src.startswith("/*", i):
                end = src.find("*/", i + 2)
                if end == -1:
                    raise RandomizerError("unterminated /* comment")
                i = end + 2
                continue
            if ch == "{":
                depth += 1
            elif ch == "}":
                depth -= 1
                if depth == 0:
                    results.append((body_open, i, name))
                    break
            i += 1
        if depth != 0:
            raise RandomizerError(f"unterminated method body for {name!r}")
    return results


_LOCAL_RE = re.compile(r"\bLocal([0-7])\b")


def _rewrite_locals(body: str, perm: List[int]) -> str:
    """Apply the per-method Local0..6 permutation.  Local7 untouched."""
    def sub(m: re.Match) -> str:
        n = int(m.group(1))
        if n == 7:
            return m.group(0)
        return f"Local{perm[n]}"

    out: List[str] = []
    for tok in _TOKEN_RE.finditer(body):
        kind = tok.lastgroup
        txt = tok.group(0)
        if kind in ("str", "lc", "bc"):
            out.append(txt)
        else:
            out.append(_LOCAL_RE.sub(sub, txt))
    return "".join(out)


def _check_no_live_local7(body: str, method_name: str) -> None:
    """Fail if the template uses Local7 at all -- we reserve it for scratch."""
    for tok in _TOKEN_RE.finditer(body):
        if tok.lastgroup != "id":
            continue
        if tok.group(0) == "Local7":
            raise RandomizerError(
                f"method {method_name!r} uses Local7, which is reserved as "
                f"scratch for the aml_randomizer dead-store pool"
            )


_DEAD_POOL = (
    "Store (Zero, Local7)",
    "Add (Zero, Zero, Local7)",
    # Never put a Return here: every method gets these, and iasl rejects an
    # Integer return (Error 6105) where the name must return something else.
    "If (Zero) { Store (Zero, Local7) }",
    # SV-066: a method may begin with any pool entry (sampling is with
    # replacement), so every entry's FIRST Local7 op must be a write. The old
    # "Increment (Local7)" read Local7 before any store -> if picked first the
    # generated method triggers AE_AML_UNINITIALIZED_LOCAL at execution (a
    # guest ACPI error in dmesg -- itself a detection signal). Initialize
    # Local7 with Store before incrementing.
    "Store (Zero, Local7)\n            Increment (Local7)\n            Decrement (Local7)",
    "Store (One, Local7)\n            Store (Zero, Local7)",
    "And (Ones, Zero, Local7)",
)


def _dead_stores(seed: bytes, method_fullname: str) -> str:
    stream = _stream_u32(seed, "DEAD:" + method_fullname)
    n = 1 + (stream[0] % 3)  # 1..3
    picks = []
    for i in range(n):
        picks.append(_DEAD_POOL[stream[1 + i] % len(_DEAD_POOL)])
    return "\n".join("            " + p for p in picks) + "\n"


_LOCAL_OR_ARG_RE = re.compile(r"^(?:Local|Arg)[0-7]$")


def _collect_candidates(src: str) -> List[str]:
    seen: Dict[str, None] = {}
    for tok in _TOKEN_RE.finditer(src):
        if tok.lastgroup != "id":
            continue
        name = tok.group(0)
        if name.startswith("_"):
            continue
        if name in _RESERVED_EXPLICIT:
            continue
        if _LOCAL_OR_ARG_RE.match(name):
            continue
        # ACPI NameSeg is 4 chars max.  Longer identifiers are keywords
        # or dotted paths; skip conservatively.
        if len(name) > 4:
            continue
        if name not in seen:
            seen[name] = None
    return list(seen.keys())


def _build_rename_map(seed: bytes, candidates: List[str]) -> Dict[str, str]:
    taken: Dict[str, str] = {}
    mapping: Dict[str, str] = {}
    for old in sorted(candidates):
        new = _rename_ident(seed, old, taken)
        mapping[old] = new
        taken[old] = new
    return mapping


def _apply_renames(src: str, mapping: Dict[str, str]) -> str:
    if not mapping:
        return src
    out: List[str] = []
    for tok in _TOKEN_RE.finditer(src):
        kind = tok.lastgroup
        txt = tok.group(0)
        if kind == "id" and txt in mapping:
            out.append(mapping[txt])
        else:
            out.append(txt)
    return "".join(out)


def _strip_comments(src: str) -> str:
    out: List[str] = []
    for tok in _TOKEN_RE.finditer(src):
        if tok.lastgroup in ("lc", "bc"):
            if tok.lastgroup == "lc":
                out.append("\n" if tok.group(0).endswith("\n") else "")
            continue
        out.append(tok.group(0))
    return "".join(out)


def randomize(src: str, seed: bytes, strip_comments: bool = False) -> str:
    if strip_comments:
        src = _strip_comments(src)

    methods = _find_method_bodies(src)
    # Work from END of the file backward so earlier indices remain valid
    # as we rewrite later ones.
    for body_open, body_close, name in reversed(methods):
        body = src[body_open + 1 : body_close]
        _check_no_live_local7(body, name)
        perm = _perm_0_to_6(seed, name)
        body = _rewrite_locals(body, perm)
        deads = _dead_stores(seed, name)
        new_body = "\n" + deads + body
        src = src[: body_open + 1] + new_body + src[body_close:]

    candidates = _collect_candidates(src)
    mapping = _build_rename_map(seed, candidates)
    src = _apply_renames(src, mapping)

    return src


def _parse_seed(s: str) -> bytes:
    # SV-066: str.removeprefix() is Python 3.9+, but this tool targets 3.6+;
    # use a slice so a 3.6/3.7/3.8 interpreter does not AttributeError.
    s = s.strip().lower()
    if s.startswith("0x"):
        s = s[2:]
    if len(s) != 8 or not all(c in "0123456789abcdef" for c in s):
        raise argparse.ArgumentTypeError(
            f"seed must be exactly 8 hex chars (got {s!r})"
        )
    # Pad to 32 bytes so HMAC-SHA256 has a full key; fixed pad label
    # keeps the 8-hex input the only entropy source.
    return bytes.fromhex(s) + b"AVRAND\x00\x00" * 3 + b"AV\x00\x00"


def main(argv: List[str] | None = None) -> int:
    ap = argparse.ArgumentParser(
        description="AutoVirt R3 ASL preprocessor (Local permute, dead-store, rename).",
    )
    ap.add_argument("--in", dest="inp", required=True,
                    help="input .dsl.tmpl (post-sentinel)")
    ap.add_argument("--out", dest="out", required=True, help="output .dsl")
    ap.add_argument("--seed", required=True,
                    help="8 hex chars; persist in .spoof_acpi.state/aml_seed for reproducibility")
    ap.add_argument("--strip-comments", action="store_true",
                    help="strip // and /* */ comments")
    args = ap.parse_args(argv)

    seed = _parse_seed(args.seed)
    try:
        src = Path(args.inp).read_text(encoding="utf-8")
    except OSError as e:
        print(f"aml_randomizer: cannot read {args.inp}: {e}", file=sys.stderr)
        return 1

    try:
        out = randomize(src, seed, strip_comments=args.strip_comments)
    except RandomizerError as e:
        print(f"aml_randomizer: {e}", file=sys.stderr)
        return 2

    # AR-58: write to a UNIQUE temp file created EXCLUSIVELY (tempfile.mkstemp
    # opens O_CREAT|O_EXCL at mode 0o600) in the SAME directory as the final
    # target, so os.replace() is an atomic same-filesystem rename and no
    # predictable or world-readable temp artifact is ever exposed (the old
    # fixed "<out>.tmp" path truncate-opened an attacker-guessable name).
    # Preserve the permissions/ownership of an existing target across the
    # replace, and on ANY error remove ONLY the temp file this process made.
    out_dir = os.path.dirname(args.out) or os.curdir
    try:
        prev_stat = os.stat(args.out)   # None if there is no target to replace
    except OSError:
        prev_stat = None
    fd, tmp = tempfile.mkstemp(prefix=".aml_randomizer.", suffix=".tmp",
                               dir=out_dir)
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as f:
            f.write(out)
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
            # New target: match the umask-respecting mode the previous
            # open(..., "w") produced instead of leaving mkstemp's 0o600.
            cur_umask = os.umask(0)
            os.umask(cur_umask)
            os.chmod(tmp, 0o666 & ~cur_umask)
        os.replace(tmp, args.out)
    except BaseException:
        try:
            os.unlink(tmp)   # remove ONLY the file we created, then re-raise
        except OSError:
            pass
        raise
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
