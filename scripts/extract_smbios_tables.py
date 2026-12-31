#!/usr/bin/env python3
"""Extract selected SMBIOS structures from a raw DMI table.

Usage: extract_smbios_tables.py DMI_FILE OUTPUT_DIR [--ram-gib N] [TYPE ...]

Each selected structure is written as a standalone QEMU -smbios file=
blob, including its string area and double-NUL terminator.  Types
default to the tables that modules/10 replaces with host originals.

--ram-gib fits the Type 16/17/19/20 memory inventory to the VM's RAM.
The host's populated DIMMs are kept in table order and the last kept
device is trimmed to the remaining budget; further devices are marked
as unpopulated.  Type 19's mapped range and Type 20's device ranges
follow the new total.  Type 16 is not changed because its capacity and
slot count describe the host array, not the installed total.  If the
memory layout is not the simple single-array/single-range layout used
here, the memory tables are left exactly as the host reported them.
"""

import argparse
import struct
import sys
from pathlib import Path

DEFAULT_TYPES = (4, 7, 16, 17, 19, 20, 22)
MIB = 1024 * 1024
GIB = 1024 * MIB

# Type 17 (Memory Device) field offsets.
T17_SIZE = 0x0C
T17_EXTENDED_SIZE = 0x1C
T17_NON_VOLATILE_SIZE = 0x34
T17_VOLATILE_SIZE = 0x3C
T17_CACHE_SIZE = 0x44
T17_LOGICAL_SIZE = 0x4C

# Type 19 (Memory Array Mapped Address) field offsets.
T19_START = 0x04
T19_END = 0x08
T19_ARRAY_HANDLE = 0x0C
T19_PARTITION_WIDTH = 0x0E
T19_EXT_START = 0x0F
T19_EXT_END = 0x17

# Type 20 (Memory Device Mapped Address) field offsets.
T20_START = 0x04
T20_END = 0x08
T20_DEVICE_HANDLE = 0x0C
T20_ARRAY_ADDRESS_HANDLE = 0x0E
T20_INTERLEAVE_POSITION = 0x11
T20_INTERLEAVE_DEPTH = 0x12
T20_EXT_START = 0x13
T20_EXT_END = 0x1B


def _u16(raw, off):
    return struct.unpack_from("<H", raw, off)[0]


def _u32(raw, off):
    return struct.unpack_from("<I", raw, off)[0]


def _u64(raw, off):
    return struct.unpack_from("<Q", raw, off)[0]


def _p16(raw, off, value):
    struct.pack_into("<H", raw, off, value)


def _p32(raw, off, value):
    struct.pack_into("<I", raw, off, value)


def _p64(raw, off, value):
    struct.pack_into("<Q", raw, off, value)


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


def _strings(raw):
    """Return the string set of a structure, without the trailing NULs."""
    length = raw[1]
    body = raw[length:]
    if not body:
        return []
    parts = body.split(b"\0")
    while parts and parts[-1] == b"":
        parts.pop()
    return parts


def _string_at(strings, index):
    if 1 <= index <= len(strings):
        return strings[index - 1]
    return b""


def _with_strings(formatted, strings):
    return bytes(formatted) + b"\0".join(strings) + b"\0\0"


def _type17_size(raw):
    """Return the installed size in bytes, or None when it is unknown."""
    size = _u16(raw, T17_SIZE)
    if size == 0:
        return 0
    if size == 0xFFFF:
        return None
    if size == 0x7FFF:
        if raw[1] < T17_EXTENDED_SIZE + 4:
            return None
        return (_u32(raw, T17_EXTENDED_SIZE) & 0x7FFFFFFF) * MIB
    if size & 0x8000:
        return (size & 0x7FFF) * 1024
    return size * MIB


def _empty_type17(raw):
    """Turn a populated Type 17 into an empty slot of the same handle."""
    formatted = bytearray(raw[:raw[1]])
    if len(formatted) < 0x15:
        return None
    strings = _strings(raw)
    locator = _string_at(strings, formatted[0x10])
    bank = _string_at(strings, formatted[0x11])

    _p16(formatted, 0x08, 0)      # Total Width
    _p16(formatted, 0x0A, 0)      # Data Width
    _p16(formatted, T17_SIZE, 0)  # Size: No Module Installed
    formatted[0x0E] = 2           # Form Factor: Unknown
    formatted[0x0F] = 0           # Device Set
    formatted[0x12] = 2           # Memory Type: Unknown
    _p16(formatted, 0x13, 0)      # Type Detail
    if len(formatted) > 0x15:
        # Speed, strings, attributes, sizes, IDs and the rest are
        # irrelevant for an unpopulated socket.  Clear all of them so
        # raw parsers agree with dmidecode's "No Module Installed".
        formatted[0x15:] = b"\0" * (len(formatted) - 0x15)

    kept_strings = []

    def add_string(value):
        if not value:
            return 0
        kept_strings.append(value)
        return len(kept_strings)

    formatted[0x10] = add_string(locator)
    formatted[0x11] = add_string(bank)
    return _with_strings(formatted, kept_strings)


def _resize_type17(raw, size_bytes):
    formatted = bytearray(raw[:raw[1]])
    if len(formatted) < T17_VOLATILE_SIZE + 8:
        return None
    if size_bytes % MIB:
        return None
    mebibytes = size_bytes // MIB
    if size_bytes >= 32 * GIB - MIB:
        if len(formatted) < T17_EXTENDED_SIZE + 4:
            return None
        _p16(formatted, T17_SIZE, 0x7FFF)
        _p32(formatted, T17_EXTENDED_SIZE, mebibytes)
    else:
        if mebibytes > 0x7FFE:
            return None
        _p16(formatted, T17_SIZE, mebibytes)
        if len(formatted) >= T17_EXTENDED_SIZE + 4:
            _p32(formatted, T17_EXTENDED_SIZE, 0)
    _p64(formatted, T17_VOLATILE_SIZE, size_bytes)
    return bytes(formatted) + raw[raw[1]:]


def _fit_type19(raw, size_bytes, populated):
    formatted = bytearray(raw[:raw[1]])
    if len(formatted) < T19_EXT_END + 8:
        return None
    end_kb = size_bytes // 1024 - 1
    if end_kb < 0:
        return None
    if end_kb <= 0xFFFFFFFE:
        _p32(formatted, T19_START, 0)
        _p32(formatted, T19_END, end_kb)
        _p64(formatted, T19_EXT_START, 0)
        _p64(formatted, T19_EXT_END, 0)
    else:
        _p32(formatted, T19_START, 0xFFFFFFFF)
        _p32(formatted, T19_END, 0xFFFFFFFF)
        _p64(formatted, T19_EXT_START, 0)
        _p64(formatted, T19_EXT_END, size_bytes - 1)
    formatted[T19_PARTITION_WIDTH] = populated
    return bytes(formatted) + raw[raw[1]:]


def _fit_type20(raw, size_bytes, position, depth):
    formatted = bytearray(raw[:raw[1]])
    if len(formatted) < T20_EXT_END + 8:
        return None
    end_kb = size_bytes // 1024 - 1
    if end_kb < 0:
        return None
    if end_kb <= 0xFFFFFFFE:
        _p32(formatted, T20_START, 0)
        _p32(formatted, T20_END, end_kb)
        _p64(formatted, T20_EXT_START, 0)
        _p64(formatted, T20_EXT_END, 0)
    else:
        _p32(formatted, T20_START, 0xFFFFFFFF)
        _p32(formatted, T20_END, 0xFFFFFFFF)
        _p64(formatted, T20_EXT_START, 0)
        _p64(formatted, T20_EXT_END, size_bytes - 1)
    formatted[T20_INTERLEAVE_POSITION] = position
    formatted[T20_INTERLEAVE_DEPTH] = depth
    return bytes(formatted) + raw[raw[1]:]


def _warn(message):
    print(f"extract_smbios_tables.py: {message}", file=sys.stderr)


def fit_memory_tables(records, target_bytes):
    """Fit Type 17/19/20 to the VM RAM, keeping Type 16 unchanged."""
    devices = [record for record in records if record[0] == 17]
    if not devices:
        return records

    info = {}
    populated = []
    for _typ, handle, raw in devices:
        size = _type17_size(raw)
        if size is None:
            _warn(f"memory device 0x{handle:04x} has an unknown size; "
                  "leaving the memory tables unchanged")
            return records
        info[handle] = (raw, size)
        if size:
            populated.append(handle)
    if not populated:
        return records

    total = sum(info[handle][1] for handle in populated)
    if target_bytes > total:
        _warn(f"requested {target_bytes // GIB} GiB is larger than the "
              f"host's {total // GIB} GiB; leaving the memory tables unchanged")
        return records
    if target_bytes == total:
        return records
    if total % 1024:
        _warn("host memory total is not 1 KiB aligned; "
              "leaving the memory tables unchanged")
        return records

    arrays = {_u16(info[handle][0], 0x04) for handle in populated}
    if len(arrays) != 1:
        _warn("populated devices span multiple memory arrays; "
              "leaving the memory tables unchanged")
        return records
    array_handle = arrays.pop()
    if not any(record[0] == 16 and record[1] == array_handle
               for record in records):
        _warn("the populated memory array has no Type 16 structure; "
              "leaving the memory tables unchanged")
        return records

    # The fit only rewrites fields whose values are understood here.
    # Hybrid or logical devices need a different mapping and are left alone.
    for handle in populated:
        raw, _size = info[handle]
        if raw[1] < T17_LOGICAL_SIZE + 8:
            _warn("memory device has no volatile/logical size fields; "
                  "leaving the memory tables unchanged")
            return records
        if _u64(raw, T17_NON_VOLATILE_SIZE) or _u64(raw, T17_CACHE_SIZE) or \
                _u64(raw, T17_LOGICAL_SIZE):
            _warn("memory device uses non-volatile, cache or logical sizing; "
                  "leaving the memory tables unchanged")
            return records

    mapped = [record for record in records
              if record[0] == 19 and _u16(record[2], T19_ARRAY_HANDLE) == array_handle]
    if len(mapped) != 1:
        _warn("the memory array is not described by exactly one Type 19 range; "
              "leaving the memory tables unchanged")
        return records
    mapped_handle = mapped[0][1]
    mapped_raw = mapped[0][2]
    if mapped_raw[1] < T19_EXT_END + 8:
        _warn("Type 19 has no extended address fields; "
              "leaving the memory tables unchanged")
        return records
    if _u32(mapped_raw, T19_START) != 0 or \
            _u64(mapped_raw, T19_EXT_START) or _u64(mapped_raw, T19_EXT_END) or \
            _u32(mapped_raw, T19_END) != total // 1024 - 1:
        _warn("Type 19 does not map exactly the host's populated memory; "
              "leaving the memory tables unchanged")
        return records

    device_mappings = {}
    for record in records:
        if record[0] != 20 or \
                _u16(record[2], T20_ARRAY_ADDRESS_HANDLE) != mapped_handle:
            continue
        device = _u16(record[2], T20_DEVICE_HANDLE)
        if device not in info or device in device_mappings:
            _warn("Type 20 does not map one range to each memory device; "
                  "leaving the memory tables unchanged")
            return records
        raw = record[2]
        if info[device][1] and (
                raw[1] < T20_EXT_END + 8 or _u32(raw, T20_START) != 0 or
                _u64(raw, T20_EXT_START) or _u64(raw, T20_EXT_END)):
            _warn("Type 20 for a populated device is not a simple range; "
                  "leaving the memory tables unchanged")
            return records
        device_mappings[device] = record

    # Keep populated devices in table order until the target is reached.
    # The last kept device may be smaller than the host's module.
    remaining = target_bytes
    new_sizes = {}
    for handle in populated:
        size = info[handle][1]
        if remaining <= 0:
            new_sizes[handle] = 0
        else:
            keep = min(size, remaining)
            new_sizes[handle] = keep
            remaining -= keep
    if remaining:
        _warn("could not distribute the requested RAM across memory devices; "
              "leaving the memory tables unchanged")
        return records

    kept_devices = [handle for handle in populated if new_sizes[handle]]
    type20_by_handle = {
        record[1]: record for record in device_mappings.values()
    }
    kept_mappings = [
        record[1] for device, record in device_mappings.items()
        if new_sizes.get(device, info[device][1])
    ]

    result = []
    for typ, handle, raw in records:
        if typ == 17 and handle in new_sizes:
            size = new_sizes[handle]
            if size == info[handle][1]:
                result.append((typ, handle, raw))
            elif size == 0:
                emptied = _empty_type17(raw)
                if emptied is None:
                    _warn("cannot mark a memory device as unpopulated; "
                          "leaving the memory tables unchanged")
                    return records
                result.append((typ, handle, emptied))
            else:
                resized = _resize_type17(raw, size)
                if resized is None:
                    _warn("cannot resize a memory device; "
                          "leaving the memory tables unchanged")
                    return records
                result.append((typ, handle, resized))
        elif typ == 19 and handle == mapped_handle:
            fitted = _fit_type19(raw, target_bytes, len(kept_devices))
            if fitted is None:
                _warn("cannot rewrite the Type 19 address range; "
                      "leaving the memory tables unchanged")
                return records
            result.append((typ, handle, fitted))
        elif typ == 20 and handle in type20_by_handle:
            device = _u16(raw, T20_DEVICE_HANDLE)
            new_size = new_sizes.get(device, info[device][1])
            if not new_size or handle not in kept_mappings:
                continue
            if len(kept_mappings) == 1:
                position = 0
                depth = 0
            else:
                position = kept_mappings.index(handle) + 1
                original_depth = raw[T20_INTERLEAVE_DEPTH]
                depth = original_depth if original_depth else 1
            fitted = _fit_type20(raw, new_size, position, depth)
            if fitted is None:
                _warn("cannot rewrite a Type 20 address range; "
                      "leaving the memory tables unchanged")
                return records
            result.append((typ, handle, fitted))
        else:
            result.append((typ, handle, raw))
    return result


def _parse_type(value):
    try:
        return int(value, 0)
    except ValueError as exc:
        raise argparse.ArgumentTypeError(f"invalid SMBIOS type: {value}") from exc


def main(argv=None):
    parser = argparse.ArgumentParser(
        description="Extract SMBIOS structures from a raw DMI table.")
    parser.add_argument("dmi", help="raw /sys/firmware/dmi/tables/DMI file")
    parser.add_argument("output", help="directory for the extracted blobs")
    parser.add_argument("types", nargs="*", type=_parse_type,
                        help="SMBIOS types to extract "
                             "(default: 4 7 16 17 19 20 22)")
    parser.add_argument("--ram-gib", type=int, metavar="N",
                        help="fit the memory tables to an N GiB VM")
    args = parser.parse_args(argv)
    if args.ram_gib is not None and args.ram_gib <= 0:
        parser.error("--ram-gib must be positive")

    source = Path(args.dmi)
    out = Path(args.output)
    types = set(args.types) if args.types else set(DEFAULT_TYPES)
    records = [record for record in structures(source.read_bytes())
               if record[0] in types]
    if args.ram_gib is not None:
        records = fit_memory_tables(records, args.ram_gib * GIB)

    out.mkdir(parents=True, exist_ok=True)
    for typ, handle, raw in records:
        (out / f"type{typ}-{handle:04x}.bin").write_bytes(raw)
    return 0 if records else 1


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
