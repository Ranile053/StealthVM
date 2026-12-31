#!/usr/bin/env python3
"""Extract selected SMBIOS structures from a raw DMI table.

Usage: extract_smbios_tables.py DMI_FILE OUTPUT_DIR [TYPE ...]

Each selected structure is written as a standalone QEMU -smbios file=
blob, including its string area and double-NUL terminator.  Types
default to the tables that modules/10 replaces with host originals.
"""

import sys
from pathlib import Path


def structures(data):
    off = 0
    while off + 4 <= len(data):
        typ = data[off]
        length = data[off + 1]
        if length < 4 or off + length > len(data):
            return
        start = off + length
        end = None
        while start + 1 < len(data):
            if data[start] == 0 and data[start + 1] == 0:
                end = start + 2
                break
            start += 1
        if end is None:
            return
        handle = int.from_bytes(data[off + 2:off + 4], "little")
        yield typ, handle, data[off:end]
        off = end


def main(argv):
    if len(argv) < 3:
        print("usage: extract_smbios_tables.py DMI_FILE OUTPUT_DIR [TYPE ...]",
              file=sys.stderr)
        return 2
    source = Path(argv[1])
    out = Path(argv[2])
    types = ({int(value, 0) for value in argv[3:]} if len(argv) > 3
             else {4, 7, 16, 17, 19, 20})
    data = source.read_bytes()
    out.mkdir(parents=True, exist_ok=True)
    count = 0
    for typ, handle, raw in structures(data):
        if typ in types:
            (out / f"type{typ}-{handle:04x}.bin").write_bytes(raw)
            count += 1
    return 0 if count else 1


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
