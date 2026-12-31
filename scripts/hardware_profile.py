#!/usr/bin/env python3
"""Linux hardware inventory: collect a JSON manifest, validate it, export it to a shell.

Collection only reads files. It runs no other program and never guesses: whatever
cannot be read becomes null plus an entry in meta.warnings. The schema, the sysfs
files behind each field and the exit codes are in docs/hardware-profile.md.
"""

import argparse
import base64
import datetime
import errno
import functools
import hashlib
import json
import os
import re
import shlex
import struct
import sys
import tempfile
from collections import Counter

SCHEMA_VERSION = 1
TOOL_VERSION = "1.0.0"

EXIT_OK, EXIT_INVALID, EXIT_USAGE = 0, 1, 2

# File names looked up in --tools-dir.
LSPCI = "lspci.txt"
LSBLK = "lsblk.json"
TPM_GETCAP = "tpm2_getcap.txt"
TPM_NVREADPUBLIC = "tpm2_nvreadpublic.txt"
EK_CERT = "ek_cert.der"

MAX_READ = 16 * 1024 * 1024
KHZ_RANGE = 100000, 10000000  # 100 MHz to 10 GHz

# Control characters, line separators, lone surrogates and the mark that a failed
# decode leaves behind never belong in a value.
UNSAFE_TEXT = re.compile("[\x00-\x1f\x7f-\x9f\u2028\u2029\ud800-\udfff\ufffd]")

PCI_ADDRESS = re.compile(r"[0-9a-f]{4,8}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]")
PCI_CLASS = re.compile(r"0x[0-9a-f]{4}([0-9a-f]{2})?")
HEX16 = re.compile(r"0x[0-9a-f]{4}")
HEX32 = re.compile(r"0x[0-9a-f]{8}")
SHA256 = re.compile(r"[0-9a-f]{64}")
MAC = re.compile(r"([0-9a-f]{2}:){5}[0-9a-f]{2}")
MAC_NAME = re.compile(r"(en|ib|sl|wl|ww)x[0-9a-f]{12}")  # systemd interface name made from the MAC
UUID = re.compile(r"[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}")

DMI_FILES = {
    "bios_vendor": "bios_vendor",
    "bios_version": "bios_version",
    "bios_date": "bios_date",
    "system_manufacturer": "sys_vendor",
    "system_product": "product_name",
    "system_version": "product_version",
    "system_serial": "product_serial",
    "system_uuid": "product_uuid",
    "board_manufacturer": "board_vendor",
    "board_product": "board_name",
    "board_version": "board_version",
    "board_serial": "board_serial",
    "board_asset_tag": "board_asset_tag",
    "chassis_manufacturer": "chassis_vendor",
    "chassis_type": "chassis_type",
    "chassis_version": "chassis_version",
    "chassis_serial": "chassis_serial",
    "chassis_asset_tag": "chassis_asset_tag",
}

# signature, length, revision, checksum, OEM ID, OEM table ID, OEM revision,
# creator ID, creator revision
ACPI_HEADER = struct.Struct("<4sIBB6s8sI4sI")
ACPI_OEM_FIELDS = ("oem_id", "oem_table_id", "oem_revision", "creator_id", "creator_revision")
ACPI_TABLE_FIELDS = ("name", "signature", "length", "revision") + ACPI_OEM_FIELDS
# Tables that get a yes/no flag. FACP is the FADT and APIC is the MADT.
ACPI_FLAGS = ("FACP", "APIC", "MCFG", "HPET", "WAET", "DMAR", "IVRS", "PPTT", "SRAT", "SLIT", "TPM2")

# NV indices that hold EK certificates, as listed in tpm2_getekcertificate.
EK_NV_INDICES = {
    0x01C00002, 0x01C0000A, 0x01C00012, 0x01C00014, 0x01C00016,
    0x01C00018, 0x01C0001A, 0x01C0001C, 0x01C0001E,
}
OID_TPM_MANUFACTURER = bytes([0x67, 0x81, 0x05, 0x02, 0x01])  # 2.23.133.2.1

NOT_A_DISK = re.compile(
    r"(loop|ram|zram|dm-|md|sr|fd|nbd|mtdblock)\d.*|nvme\d+c\d+n\d+|mmcblk\d+(boot|gp)\d+|mmcblk\d+rpmb"
)
DISK_BUSES = ("nvme", "ata", "sas", "scsi", "usb", "virtio", "mmc", "xen", "fc", "iscsi")
BUS_BY_NAME = (("nvme", "nvme"), ("vd", "virtio"), ("xvd", "xen"), ("mmcblk", "mmc"))

CONTROLLER_CLASSES = {
    "gpu": re.compile(r"0x03"),
    "audio": re.compile(r"0x040[13]"),
    "usb": re.compile(r"0x0c03"),
}


class Unavailable(Exception):
    """A source cannot supply a value. The message never quotes file content."""


class UsageError(Exception):
    """Bad arguments, unreadable input or unwritable output: exit status 2."""


# Reading


def os_reason(error):
    """Describe an OSError without its path."""
    if error.errno in (errno.ENOENT, errno.ENOTDIR):
        return "not found"
    if error.errno in (errno.EACCES, errno.EPERM):
        return "permission denied"
    return "read failed (%s)" % errno.errorcode.get(error.errno, "unknown error")


class Source:
    """A directory tree to read from. Links that lead outside it are refused."""

    def __init__(self, root):
        self.root = os.path.realpath(root)

    def path(self, rel):
        path = os.path.realpath(os.path.join(self.root, *rel.split("/")))
        try:
            inside = os.path.commonpath([self.root, path]) == self.root
        except ValueError:  # different drives on Windows
            inside = False
        if not inside:
            raise Unavailable("link leads outside the source tree")
        return path

    def read(self, rel, size=None):
        """Return the file content, or only its first size bytes."""
        try:
            with open(self.path(rel), "rb") as handle:
                data = handle.read(MAX_READ + 1 if size is None else size)
        except OSError as error:
            raise Unavailable(os_reason(error)) from None
        if len(data) > MAX_READ:
            raise Unavailable("larger than %d bytes" % MAX_READ)
        return data

    def text(self, rel):
        return as_text(self.read(rel))

    def list(self, rel):
        try:
            return sorted(os.listdir(self.path(rel)))
        except OSError as error:
            raise Unavailable(os_reason(error)) from None

    def has(self, rel):
        try:
            return os.path.exists(self.path(rel))
        except Unavailable:
            return False

    def is_dir(self, rel):
        return self.has(rel) and os.path.isdir(self.path(rel))


def plain(value):
    """Strip surrounding whitespace; refuse empty or unprintable text."""
    value = value.strip()
    if not value:
        raise Unavailable("empty")
    if UNSAFE_TEXT.search(value):
        raise Unavailable("contains unprintable characters")
    return value


def as_text(raw):
    try:
        return plain(raw.decode("utf-8"))
    except UnicodeDecodeError:
        raise Unavailable("not UTF-8 text") from None


def as_int(raw):
    return int(as_text(raw), 10)


def as_khz(raw, unit=1):
    """Frequency in kHz. Some firmware reports 0 when it does not know."""
    value = as_int(raw) * unit
    if not KHZ_RANGE[0] <= value <= KHZ_RANGE[1]:
        raise Unavailable("implausible frequency")
    return value


def as_uuid(raw):
    value = as_text(raw).lower()
    if not UUID.fullmatch(value):
        raise ValueError("not a UUID")
    return value


def parse_json(raw):
    """Strict JSON: UTF-8, no duplicate keys, no NaN or Infinity. Raises ValueError."""

    def unique(pairs):
        result = {}
        for key, value in pairs:
            if key in result:
                raise ValueError("duplicate key %s" % json.dumps(key))
            result[key] = value
        return result

    def constant(name):
        raise ValueError("%s is not valid JSON" % name)

    try:
        return json.loads(raw.decode("utf-8"), object_pairs_hook=unique, parse_constant=constant)
    except RecursionError:
        raise ValueError("nested too deeply") from None


# Parsers for individual files and tool outputs


def cpulist_size(text):
    """Number of CPUs in a kernel cpulist such as "0-3,8"."""
    total = 0
    for part in text.split(","):
        first, _, last = part.partition("-")
        total += int(last or first) - int(first) + 1
    return total


def cpuinfo_cores(blocks):
    """Return (threads per core, socket count) from /proc/cpuinfo blocks."""
    try:
        cores = Counter((block["physical id"], block["core id"]) for block in blocks)
    except KeyError:
        cores = None
    if not cores:
        raise Unavailable("no core identifiers")
    return list(cores.values()), len({package for package, _ in cores})


def acpi_header(raw, name):
    """Decode the common 36-byte table header; unprintable IDs become None."""
    if name[:4] == "FACS":
        raise Unavailable("no standard header")
    if len(raw) < ACPI_HEADER.size:
        raise Unavailable("shorter than an ACPI header")
    values = ACPI_HEADER.unpack_from(raw)

    def label(padded):
        try:
            return as_text(padded.rstrip(b"\0 "))
        except Unavailable:
            return None

    if label(values[0]) != name[:4]:
        raise Unavailable("signature differs from the file name")
    return {
        "length": values[1],
        "revision": values[2],
        "oem_id": label(values[4]),
        "oem_table_id": label(values[5]),
        "oem_revision": values[6],
        "creator_id": label(values[7]),
        "creator_revision": values[8],
    }


@functools.lru_cache(maxsize=1)
def parse_lspci(raw):
    """Map PCI address to IDs and description from `lspci -nn` output."""
    line_format = re.compile(
        r"(?:([0-9a-f]{4,8}):)?([0-9a-f]{2}:[0-9a-f]{2}\.[0-7]) .*?\[([0-9a-f]{4})\]: "
        r"(.*?) ?\[([0-9a-f]{4}):([0-9a-f]{4})\](?: \(.*\))?"
    )
    functions = {}
    for line in raw.decode("utf-8").splitlines():
        match = line_format.fullmatch(line.rstrip())
        if match:
            domain, slot, pci_class, name, vendor, device = match.groups()
            functions["%s:%s" % (domain or "0000", slot)] = {
                "class": "0x" + pci_class,
                "vendor": "0x" + vendor,
                "device": "0x" + device,
                "description": plain(name) if name.strip() else None,
            }
    if not functions:
        raise ValueError("no PCI functions")
    return functions


@functools.lru_cache(maxsize=1)
def parse_lsblk(raw):
    """Map disk name to its `lsblk -J` entry plus the mount points found below it."""
    document = parse_json(raw)
    devices = document.get("blockdevices") if isinstance(document, dict) else None
    if not isinstance(devices, list):
        raise ValueError("no blockdevices list")
    disks = {}
    for device in devices:
        if not isinstance(device, dict) or device.get("type", "disk") != "disk":
            continue
        mounts, pending = set(), [device]
        while pending:
            node = pending.pop()
            if isinstance(node, dict):
                points = node.get("mountpoints")
                points = points if isinstance(points, list) else [node.get("mountpoint")]
                mounts.update(point for point in points if isinstance(point, str))
                children = node.get("children")
                pending.extend(children if isinstance(children, list) else [])
        if isinstance(device.get("name"), str):
            disks[device["name"]] = dict(device, mounts=mounts)
    return disks


def lsblk_wwid(wwn):
    """lsblk prints NAA names as 0x...; sysfs prints the same name as naa...."""
    return "naa." + wwn[2:].lower() if re.fullmatch(r"0x[0-9a-fA-F]+", wwn) else plain(wwn)


def scsi_layer(name):
    """sd* disks belong to the SCSI layer even when their transport is not visible."""
    if not name.startswith("sd"):
        raise Unavailable("unknown bus")
    return "scsi"


def lsblk_bus(transport):
    bus = {"sata": "ata"}.get(transport, transport)
    if bus not in DISK_BUSES:
        raise Unavailable("transport not in the schema")
    return bus


def vpd_serial(raw):
    """Serial number from SCSI VPD page 0x80: a 4-byte header, then ASCII."""
    if len(raw) < 4 or raw[1] != 0x80:
        raise ValueError("not VPD page 0x80")
    return as_text(raw[4 : 4 + int.from_bytes(raw[2:4], "big")])


def tpm2_property(raw, name):
    """Integer after `raw:` for one entry of `tpm2_getcap properties-fixed`."""
    text = raw.decode("utf-8").replace("\r\n", "\n")
    match = re.search(r"^TPM2_PT_%s:\n\s+raw: (0x[0-9A-Fa-f]{1,8})$" % name, text, re.M)
    if not match:
        raise Unavailable("TPM2_PT_%s not listed" % name)
    return int(match.group(1), 16)


def tpm2_vendor_string(raw):
    words = [tpm2_property(raw, "VENDOR_STRING_%d" % n) for n in (1, 2, 3, 4)]
    return as_text(b"".join(word.to_bytes(4, "big") for word in words).rstrip(b"\0 "))


def tpm2_firmware(raw):
    """The two halves form one vendor-specific 64-bit number, so it stays in hex."""
    high, low = (tpm2_property(raw, "FIRMWARE_VERSION_%d" % n) for n in (1, 2))
    return "0x%08x%08x" % (high, low)


def tpm2_ek_indices(raw):
    listed = {int(index, 16) for index in re.findall(r"^(0x[0-9A-Fa-f]{1,8}):", raw.decode("utf-8"), re.M)}
    return ["0x%08x" % index for index in sorted(listed & EK_NV_INDICES)]


def tpm_major_version(raw):
    versions = {"1": "1.2", "2": "2.0"}
    major = as_text(raw)
    if major not in versions:
        raise ValueError("unknown TPM version")
    return versions[major]


def tpm12_caps(raw, name):
    """One value from the TPM 1.2 `caps` attribute."""
    match = re.search(r"^%s:(.*)$" % name, raw.decode("utf-8"), re.M)
    if not match:
        raise Unavailable("%s not listed" % name)
    return plain(match.group(1))


def tpm_manufacturer_name(manufacturer_id):
    """The ID is four ASCII bytes, e.g. 0x494e5443 is INTC."""
    return as_text(bytes.fromhex(manufacturer_id[2:]).rstrip(b"\0 "))


def der_children(data):
    """Split DER content into (tag, content) elements."""
    elements, position = [], 0
    while position < len(data):
        if position + 2 > len(data) or data[position] & 0x1F == 0x1F:
            raise ValueError("bad DER element")
        tag, length = data[position], data[position + 1]
        position += 2
        if length & 0x80:
            count = length & 0x7F
            if not 1 <= count <= 4:
                raise ValueError("bad DER length")
            length = int.from_bytes(data[position : position + count], "big")
            position += count
        if position + length > len(data):
            raise ValueError("truncated DER element")
        elements.append((tag, data[position : position + length]))
        position += length
    return elements


def der_find(data, oid):
    """Depth-first search for the element that follows object identifier oid."""
    elements = der_children(data)
    for index, (tag, content) in enumerate(elements):
        if tag == 0x06 and content == oid and index + 1 < len(elements):
            return elements[index + 1][1]
        if tag & 0x20 or tag == 0x04:  # constructed, or the OCTET STRING of an extension
            try:
                found = der_find(content, oid)
            except ValueError:  # an OCTET STRING need not contain DER
                continue
            if found is not None:
                return found
    return None


def parse_ek_certificate(raw):
    """Fingerprint a DER or PEM certificate and read the TPM maker from its subjectAltName."""
    pem = re.search(rb"-----BEGIN CERTIFICATE-----(.+?)-----END CERTIFICATE-----", raw, re.S)
    if pem:
        raw = base64.b64decode(b"".join(pem.group(1).split()), validate=True)
    # An NV index can be larger than the certificate, so drop whatever follows it.
    if len(raw) < 4 or raw[0] != 0x30 or raw[1] != 0x82:
        raise ValueError("not a certificate")
    raw = raw[: 4 + int.from_bytes(raw[2:4], "big")]
    maker = der_find(raw, OID_TPM_MANUFACTURER)
    match = re.fullmatch(rb"id:([0-9A-Fa-f]{8})", maker or b"")
    return {
        "path": EK_CERT,
        "sha256": hashlib.sha256(raw).hexdigest(),
        "manufacturer_id": "0x" + match.group(1).decode("ascii").lower() if match else None,
    }


# Collection


class Collector:
    """Builds the manifest sections and the warnings that explain every null."""

    def __init__(self, sysroot, tools_dir=None):
        self.host = Source(sysroot)
        self.tools = Source(tools_dir) if tools_dir else None
        self.warnings = []

    def warn(self, field, source, reason):
        source = MAC_NAME.sub("<interface>", source)
        self.warnings.append({"field": field, "source": source, "reason": reason})

    def take(self, field, *attempts):
        """Return the value of the first (source, read) attempt that works, else warn."""
        sources, reasons = [], []
        for source, read in attempts:
            try:
                return read()
            except Unavailable as error:
                reason = str(error)
            except ValueError:  # its text may quote the value, so do not repeat it
                reason = "unexpected format"
            sources.append(source)
            if reason not in reasons:
                reasons.append(reason)
        self.warn(field, " or ".join(sources), "; ".join(reasons))
        return None

    def file(self, rel, parse=as_text):
        return rel, lambda: parse(self.host.read(rel))

    def tool(self, name, parse):
        """Parse one saved output file from --tools-dir."""
        if self.tools is None:
            raise Unavailable("--tools-dir not given")
        try:
            return parse(self.tools.read(name))
        except (ValueError, RecursionError):
            raise Unavailable("unexpected format") from None

    def from_tool(self, name, parse):
        return "tools:" + name, lambda: self.tool(name, parse)

    # CPU

    def cpuinfo(self):
        """/proc/cpuinfo as one dict per processor."""
        blocks = []
        for chunk in re.split(r"\n\s*\n", self.host.read("proc/cpuinfo").decode("utf-8", "replace")):
            pairs = (line.split(":", 1) for line in chunk.splitlines() if ":" in line)
            block = {key.strip(): value.strip() for key, value in pairs}
            if "processor" in block:
                blocks.append(block)
        return blocks

    def sysfs_cores(self):
        """Return (threads per core, socket count). Each distinct sibling list is one core."""
        base = "sys/devices/system/cpu"
        cores, packages = Counter(), set()
        for name in self.host.list(base):
            if not re.fullmatch(r"cpu\d+", name):
                continue
            topology = "%s/%s/topology" % (base, name)
            for leaf in ("core_cpus_list", "thread_siblings_list"):  # new and old name
                if self.host.has("%s/%s" % (topology, leaf)):
                    cores[self.host.text("%s/%s" % (topology, leaf))] += 1
                    packages.add(self.host.text(topology + "/physical_package_id"))
                    break
        if not cores:
            raise Unavailable("no CPU topology")
        return list(cores.values()), len(packages)

    def cpu(self):
        try:
            blocks, missing = self.cpuinfo(), "not reported"
        except Unavailable as error:
            blocks, missing = [], str(error)

        def reported(field, key, convert):
            def read():
                text = blocks[0].get(key, "") if blocks else ""
                if text in ("", "unknown"):  # the kernel prints "unknown" for a missing string
                    raise Unavailable(missing)
                return convert(text)

            return self.take("cpu." + field, ("proc/cpuinfo", read))

        cpu = {
            "vendor": reported("vendor", "vendor_id", plain),
            "brand": reported("brand", "model name", plain),
            "family": reported("family", "cpu family", int),
            "model": reported("model", "model", int),
            "stepping": reported("stepping", "stepping", int),
        }
        if len({(block.get("model"), block.get("model name")) for block in blocks}) > 1:
            self.warn("cpu", "proc/cpuinfo", "processors differ in model; recorded the first one")

        topology = self.take(
            "cpu.logical_cpus",
            ("sys/devices/system/cpu", self.sysfs_cores),
            ("proc/cpuinfo", lambda: cpuinfo_cores(blocks)),
        )
        fields = ("sockets", "physical_cores", "threads_per_core", "threads_per_core_uniform")
        cpu.update(dict.fromkeys(fields + ("logical_cpus",)))
        if topology:
            threads, cpu["sockets"] = topology
            cpu["physical_cores"] = len(threads)
            cpu["threads_per_core"] = max(threads)
            cpu["threads_per_core_uniform"] = min(threads) == max(threads)
            cpu["logical_cpus"] = sum(threads)
            self.compare_cpu_counts(cpu["logical_cpus"], len(blocks))
        else:
            for field in fields:
                self.warn("cpu." + field, "sys/devices/system/cpu", "CPU topology is unknown")

        base = "sys/devices/system/cpu/cpu0"
        cpu["tsc_frequency_khz"] = self.take(
            "cpu.tsc_frequency_khz", self.file(base + "/tsc_freq_khz", as_khz)
        )
        cpu["nominal_frequency_khz"] = self.take(
            "cpu.nominal_frequency_khz",
            self.file(base + "/cpufreq/base_frequency", as_khz),
            self.file(base + "/acpi_cppc/nominal_freq", lambda raw: as_khz(raw, 1000)),  # MHz
        )
        return cpu

    def compare_cpu_counts(self, logical, in_cpuinfo):
        source = "sys/devices/system/cpu/present"
        try:
            present = cpulist_size(self.host.text(source))
        except (Unavailable, ValueError):
            present = logical
        if present > logical:
            self.warn("cpu.logical_cpus", source,
                      "%d CPUs present, %d online; counts cover online CPUs" % (present, logical))
        if in_cpuinfo and in_cpuinfo != logical:
            self.warn("cpu.logical_cpus", "proc/cpuinfo",
                      "lists %d processors; kept %d from the topology" % (in_cpuinfo, logical))

    # SMBIOS and ACPI

    def smbios(self):
        parsers = {"chassis_type": as_int, "system_uuid": as_uuid}
        return {
            field: self.take(
                "smbios." + field, self.file("sys/class/dmi/id/" + name, parsers.get(field, as_text))
            )
            for field, name in DMI_FILES.items()
        }

    def acpi(self):
        base = "sys/firmware/acpi/tables"
        acpi = dict.fromkeys(ACPI_OEM_FIELDS + ("tables", "present", "iommu_table_present"))
        acpi["iommu_units"] = self.take(
            "acpi.iommu_units", ("sys/class/iommu", lambda: self.host.list("sys/class/iommu"))
        )
        try:
            # The "data" and "dynamic" subdirectories do not hold firmware tables.
            names = [n for n in self.host.list(base) if not self.host.is_dir("%s/%s" % (base, n))]
        except Unavailable as error:
            for field in acpi:
                if field != "iommu_units":
                    self.warn("acpi." + field, base, str(error))
            return acpi

        tables, problems = [], Counter()
        for name in names:
            table = dict.fromkeys(ACPI_TABLE_FIELDS)
            table.update(name=name, signature=name[:4])
            try:
                table.update(acpi_header(self.host.read("%s/%s" % (base, name), ACPI_HEADER.size), name))
                if None in table.values():
                    problems["blank or unprintable OEM or creator ID"] += 1
            except Unavailable as error:
                problems[str(error)] += 1
            tables.append(table)
        for reason, count in sorted(problems.items()):
            self.warn("acpi.tables", base, "%s (%d of %d tables)" % (reason, count, len(names)))

        signatures = {table["signature"] for table in tables}
        acpi["tables"] = tables
        acpi["present"] = {name: name in signatures for name in ACPI_FLAGS}
        acpi["iommu_table_present"] = bool(signatures & {"DMAR", "IVRS"})
        fadt = next((table for table in tables if table["signature"] == "FACP"), {})
        for field in ACPI_OEM_FIELDS:
            acpi[field] = fadt.get(field)
            if acpi[field] is None:
                self.warn("acpi." + field, base + "/FACP", "FADT header not available")
        return acpi

    # PCI

    def pci_function(self, rel, field, wanted_class=""):
        """Describe the PCI function at sysfs directory rel, or None if it is not one."""
        try:
            function = {name: self.host.text("%s/%s" % (rel, name)).lower()
                        for name in ("class", "vendor", "device")}
        except Unavailable:
            return None
        if not PCI_CLASS.fullmatch(function["class"]):
            return None
        if not function["class"].startswith(wanted_class):
            raise Unavailable("attached through a PCI device of another class")

        def address():
            name = os.path.basename(self.host.path(rel))
            if not PCI_ADDRESS.fullmatch(name):
                match = re.search(r"^PCI_SLOT_NAME=(.*)$", self.host.read(rel + "/uevent").decode("utf-8"), re.M)
                name = match.group(1).strip() if match else ""
            if not PCI_ADDRESS.fullmatch(name):
                raise Unavailable("no PCI address")
            return name

        function["address"] = self.take(field + ".address", (rel + "/uevent", address))
        for name in ("subsystem_vendor", "subsystem_device"):
            function[name] = self.take("%s.%s" % (field, name), self.file("%s/%s" % (rel, name)))
        function["description"] = self.pci_description(function, field)
        return function

    def pci_description(self, function, field):
        try:
            listed = self.tool(LSPCI, parse_lspci).get(function["address"])
        except Unavailable:
            return None  # reported once, by controllers()
        if listed is None:
            self.warn(field + ".description", "tools:" + LSPCI, "address not listed")
        elif (listed["vendor"], listed["device"]) != (function["vendor"], function["device"]):
            self.warn(field + ".description", "tools:" + LSPCI, "lists other IDs at this address; ignored")
        else:
            if listed["description"] is None:
                self.warn(field + ".description", "tools:" + LSPCI, "no name given")
            return listed["description"]
        return None

    def pci_parent(self, rel, wanted_class, field):
        """The PCI function that device rel sits on, if it has the wanted class."""
        path = self.host.path(rel)
        while path != self.host.root:
            parent = os.path.relpath(path, self.host.root).replace(os.sep, "/")
            function = self.pci_function(parent, field, wanted_class)
            if function:
                return function
            path = os.path.dirname(path)
        raise Unavailable("no PCI parent device")

    def controllers(self):
        base = "sys/bus/pci/devices"
        groups = {kind: [] for kind in CONTROLLER_CLASSES}

        def kind_of(pci_class):
            return next((k for k, pattern in CONTROLLER_CLASSES.items() if pattern.match(pci_class)), None)

        try:
            listed, problem = self.tool(LSPCI, parse_lspci), None
        except Unavailable as error:
            listed, problem = {}, str(error)
            self.warn("controllers", "tools:" + LSPCI, problem + "; every PCI description is null")
        try:
            names = self.host.list(base)
        except Unavailable as error:
            if problem:
                for kind in groups:
                    self.warn("controllers." + kind, base, str(error))
                return dict.fromkeys(groups)
            self.warn("controllers", base, "%s; taken from tools:%s without subsystem IDs" % (error, LSPCI))
            for address, function in sorted(listed.items()):
                kind = kind_of(function["class"])
                if kind:
                    groups[kind].append(dict(function, address=address, subsystem_vendor=None, subsystem_device=None))
            return groups
        for name in names:
            rel = "%s/%s" % (base, name)
            try:
                kind = kind_of(self.host.text(rel + "/class").lower())
            except Unavailable as error:
                self.warn("controllers", base + "/*/class", str(error))
                continue
            if kind:
                function = self.pci_function(rel, "controllers.%s.%d" % (kind, len(groups[kind])))
                if function:
                    groups[kind].append(function)
        return groups

    # Network

    def default_route_interfaces(self):
        """Interfaces of the IPv4 default routes, lowest metric first."""
        try:
            lines = self.host.read("proc/net/route").decode("utf-8", "replace").splitlines()[1:]
        except Unavailable:
            return []
        routes = []
        for line in lines:
            # Iface Destination Gateway Flags RefCnt Use Metric Mask ...
            column = line.split()
            if len(column) >= 8 and column[1] == column[7] == "00000000" and re.fullmatch(r"[0-9]+", column[6]):
                routes.append((int(column[6]), column[0]))
        return [name for _, name in sorted(routes, key=lambda route: route[0])]

    def physical_ports(self, name):
        """Hardware interfaces below name, which may be a bridge, bond or VLAN."""
        pending, seen, ports = [name], set(), set()
        while pending:
            name = pending.pop()
            if name in seen:
                continue
            seen.add(name)
            base = "sys/class/net/" + name
            if self.host.has(base + "/device"):
                ports.add(name)
                continue
            try:
                pending += [entry[6:] for entry in self.host.list(base) if entry.startswith("lower_")]
            except Unavailable:
                pass
        return ports

    def primary_interface(self):
        """Return (name, how it was selected). Never picks one of several candidates."""
        for name in self.default_route_interfaces():
            ports = self.physical_ports(name)
            if len(ports) == 1:
                return ports.pop(), "default_route"
        names = self.host.list("sys/class/net")
        physical = [name for name in names if self.host.has("sys/class/net/%s/device" % name)]
        if len(physical) == 1:
            return physical[0], "only_physical_interface"
        raise Unavailable("no default route over a single hardware interface, and %d to choose from" % len(physical))

    def nic(self):
        nic = dict.fromkeys(("interface", "selected_by", "permanent_mac", "oui", "pci"))
        selected = self.take("nic", ("proc/net/route or sys/class/net", self.primary_interface))
        if not selected:
            return nic
        name, nic["selected_by"] = selected
        nic["interface"] = name
        base = "sys/class/net/" + name

        def permanent_mac():
            if self.host.text(base + "/addr_assign_type") != "0":
                raise Unavailable("the current address is not the permanent one (addr_assign_type)")
            mac = self.host.text(base + "/address").lower()
            if not MAC.fullmatch(mac):
                raise ValueError("not a 48-bit MAC address")
            return mac

        def oui():
            if not nic["permanent_mac"]:
                raise Unavailable("permanent MAC is unknown")
            if int(nic["permanent_mac"][:2], 16) & 2:
                raise Unavailable("locally administered address has no OUI")
            return nic["permanent_mac"][:8]

        nic["permanent_mac"] = self.take("nic.permanent_mac", (base + "/address", permanent_mac))
        nic["oui"] = self.take("nic.oui", (base + "/address", oui))
        nic["pci"] = self.take(
            "nic.pci", (base + "/device", lambda: self.pci_parent(base + "/device", "0x02", "nic.pci"))
        )
        return nic

    # TPM

    def tpm(self):
        tpm = dict.fromkeys(("present", "version", "manufacturer", "manufacturer_id", "model",
                             "firmware", "ek_nv_indices", "ek_certificate"))
        try:
            devices = [n for n in self.host.list("sys/class/tpm") if re.fullmatch(r"tpm\d+", n)]
            tpm["present"] = bool(devices)
        except Unavailable as error:
            devices = []
            self.warn("tpm.present", "sys/class/tpm", str(error))
        if not devices and self.tools is None:
            self.warn("tpm", "sys/class/tpm", "no TPM device to describe")
            return tpm
        base = "sys/class/tpm/" + (devices[0] if devices else "tpm0")
        caps = base + "/device/caps"

        def getcap(name, convert):
            return self.from_tool(TPM_GETCAP, lambda raw: convert(tpm2_property(raw, name)))

        def hex32(text):
            return "0x%08x" % int(text, 16)

        tpm["version"] = self.take(
            "tpm.version",
            self.file(base + "/tpm_version_major", tpm_major_version),
            self.file(caps, lambda raw: tpm12_caps(raw, "TCG version")),
            getcap("FAMILY_INDICATOR", lambda value: as_text(value.to_bytes(4, "big").rstrip(b"\0"))),
        )
        tpm["manufacturer_id"] = self.take(
            "tpm.manufacturer_id",
            self.file(caps, lambda raw: hex32(tpm12_caps(raw, "Manufacturer"))),
            getcap("MANUFACTURER", lambda value: "0x%08x" % value),
        )

        def manufacturer():
            if tpm["manufacturer_id"] is None:
                raise Unavailable("manufacturer ID is unknown")
            return tpm_manufacturer_name(tpm["manufacturer_id"])

        tpm["manufacturer"] = self.take("tpm.manufacturer", ("tpm.manufacturer_id", manufacturer))
        tpm["model"] = self.take("tpm.model", self.from_tool(TPM_GETCAP, tpm2_vendor_string))
        tpm["firmware"] = self.take(
            "tpm.firmware",
            self.file(caps, lambda raw: tpm12_caps(raw, "Firmware version")),
            self.from_tool(TPM_GETCAP, tpm2_firmware),
        )
        tpm["ek_nv_indices"] = self.take("tpm.ek_nv_indices", self.from_tool(TPM_NVREADPUBLIC, tpm2_ek_indices))
        tpm["ek_certificate"] = self.take("tpm.ek_certificate", self.from_tool(EK_CERT, parse_ek_certificate))
        if tpm["ek_certificate"] and tpm["ek_certificate"]["manufacturer_id"] is None:
            self.warn("tpm.ek_certificate.manufacturer_id", "tools:" + EK_CERT, "names no TPM manufacturer")
        return tpm

    # Disks

    def root_mount(self):
        """Return (major:minor, source) of the filesystem mounted at /."""
        found = None
        for line in self.host.read("proc/self/mountinfo").decode("utf-8", "replace").splitlines():
            column = line.split(" ")
            if len(column) > 6 and column[4] == "/" and "-" in column[6:-2]:
                found = column[2], column[column.index("-", 6) + 2]  # the last mount is on top
        if not found:
            raise Unavailable("no mount at /")
        return found

    def root_disk(self):
        """The one physical disk below the root filesystem, through LVM, LUKS or RAID."""
        number, source = self.root_mount()
        disk_of, by_number, mapper = {}, {}, {}
        for disk in self.host.list("sys/block"):
            base = "sys/block/" + disk
            for node in [disk] + [n for n in self.host.list(base) if n.startswith(disk)]:
                try:
                    by_number[self.host.text((base if node == disk else base + "/" + node) + "/dev")] = node
                    disk_of[node] = disk
                except Unavailable:
                    continue
            if self.host.has(base + "/dm/name"):
                mapper["/dev/mapper/" + self.host.text(base + "/dm/name")] = disk
        node = by_number.get(number) or mapper.get(source)
        if node is None and source.startswith("/dev/"):  # btrfs reports an anonymous device number
            node = source[len("/dev/"):]
        if node not in disk_of:
            raise Unavailable("the filesystem at / is not on a listed block device")
        pending, seen, disks = [node], set(), set()
        while pending:
            disk = disk_of.get(pending.pop())
            if disk is None or disk in seen:
                continue
            seen.add(disk)
            slaves = "sys/block/%s/slaves" % disk
            below = self.host.list(slaves) if self.host.has(slaves) else []
            pending += below
            if not below:
                disks.add(disk)
        if len(disks) != 1:
            raise Unavailable("the filesystem at / spans %d disks" % len(disks))
        return disks.pop()

    def lsblk_root_disk(self):
        disks = [name for name, entry in self.tool(LSBLK, parse_lsblk).items() if "/" in entry["mounts"]]
        if len(disks) != 1:
            raise Unavailable("%d disks hold /" % len(disks))
        return disks[0]

    def disks(self):
        try:
            names = [name for name in self.host.list("sys/block")
                     if not NOT_A_DISK.fullmatch(name) and self.host.has("sys/block/%s/device" % name)]
        except Unavailable as error:
            try:
                names = sorted(self.tool(LSBLK, parse_lsblk))
            except Unavailable:
                self.warn("disks", "sys/block", str(error))
                return None
            self.warn("disks", "sys/block", "%s; listed from tools:%s" % (error, LSBLK))
        if not names:
            return []
        primary = self.take(
            "disks", ("proc/self/mountinfo", self.root_disk), ("tools:" + LSBLK, self.lsblk_root_disk)
        )
        if primary is not None and primary not in names:
            self.warn("disks", "proc/self/mountinfo", "the disk that holds / is not in this list")
            primary = None
        names.sort(key=lambda name: (name != primary, name))
        return [
            self.disk("disks.%d" % index, name, None if primary is None else name == primary)
            for index, name in enumerate(names)
        ]

    def disk(self, field, name, primary):
        base = "sys/block/" + name

        def lsblk(key, convert=plain):
            def read():
                value = self.tool(LSBLK, parse_lsblk).get(name, {}).get(key)
                if not isinstance(value, str):
                    raise Unavailable("no %s for this disk" % key)
                return convert(value)

            return "tools:" + LSBLK, read

        model = self.take(field + ".model", self.file(base + "/device/model"),
                          self.file(base + "/device/name"), lsblk("model"))
        try:
            full = lsblk("model")[1]()
        except Unavailable:
            full = ""
        if model and full.startswith(model):  # SCSI INQUIRY cuts the model to 16 characters
            model = full
        return {
            "name": name,
            "primary": primary,
            "model": model,
            "serial": self.take(field + ".serial", self.file(base + "/device/serial"), self.file(base + "/serial"),
                                self.file(base + "/device/vpd_pg80", vpd_serial), lsblk("serial")),
            "wwid": self.take(field + ".wwid", self.file(base + "/wwid"), self.file(base + "/device/wwid"),
                              lsblk("wwn", lsblk_wwid)),
            "bus": self.take(field + ".bus", (base + "/device", lambda: self.disk_bus(name)),
                             lsblk("tran", lsblk_bus), (base, lambda: scsi_layer(name))),
            "size_bytes": self.take(field + ".size_bytes", self.file(base + "/size", lambda raw: as_int(raw) * 512)),
            "pci": self.take(field + ".pci", (base + "/device", lambda: self.disk_pci(name, field + ".pci"))),
        }

    def disk_bus(self, name):
        for prefix, bus in BUS_BY_NAME:
            if name.startswith(prefix):
                return bus
        path = self.host.path("sys/block/%s/device" % name).replace(os.sep, "/")
        for pattern, bus in ((r"/usb\d+/", "usb"), (r"/ata\d+/", "ata"), (r"/end_device-", "sas")):
            if re.search(pattern, path):
                return bus
        raise Unavailable("no transport in the device path")

    def disk_pci(self, name, field):
        """The storage controller. With NVMe multipath, device is a subsystem that links to controllers."""
        base = "sys/block/%s/device" % name
        starts, found, problem = [base], {}, None
        if self.host.is_dir(base):
            starts += ["%s/%s" % (base, n) for n in self.host.list(base) if re.fullmatch(r"nvme\d+", n)]
        for start in starts:
            try:
                function = self.pci_parent(start, "0x01", field)
                found[function["address"]] = function
            except Unavailable as error:
                problem = problem or error
        if len(found) > 1:
            raise Unavailable("reachable through %d PCI functions" % len(found))
        if not found:
            raise problem
        return found.popitem()[1]


def identifiers_in(manifest):
    """Yield (path, container, key) for each field that singles out one machine."""
    for key in ("system_serial", "system_uuid", "board_serial", "board_asset_tag",
                "chassis_serial", "chassis_asset_tag"):
        yield "smbios." + key, manifest["smbios"], key
    nic = manifest["nic"]
    yield "nic.permanent_mac", nic, "permanent_mac"
    if isinstance(nic["interface"], dict) or MAC_NAME.fullmatch(nic["interface"] or ""):
        yield "nic.interface", nic, "interface"
    for index, disk in enumerate(manifest["disks"] or []):
        yield "disks.%d.serial" % index, disk, "serial"
        yield "disks.%d.wwid" % index, disk, "wwid"
    if manifest["tpm"]["ek_certificate"]:
        yield "tpm.ek_certificate.sha256", manifest["tpm"]["ek_certificate"], "sha256"


def protect_identifiers(manifest, mode):
    """Replace identifiers by {"sha256": ...} or {"redacted": true}."""
    if mode == "raw":
        return
    for path, container, key in list(identifiers_in(manifest)):
        if container[key] is None:
            continue
        if mode == "redact":
            container[key] = {"redacted": True}
        else:
            # The label is the path without the list index, so disk order does not matter.
            label = re.sub(r"\.\d+", "", path)
            digest = hashlib.sha256(("%s=%s" % (label, container[key])).encode("utf-8"))
            container[key] = {"sha256": digest.hexdigest()}


def content_digest(manifest):
    """SHA-256 over canonical JSON of everything except the digest itself."""
    meta = {key: value for key, value in manifest["meta"].items() if key != "content_digest"}
    canonical = json.dumps(dict(manifest, meta=meta), sort_keys=True, separators=(",", ":"))
    return "sha256:" + hashlib.sha256(canonical.encode("ascii")).hexdigest()


def collect(sysroot, tools_dir=None, identifiers="raw"):
    collector = Collector(sysroot, tools_dir)
    manifest = {
        "schema_version": SCHEMA_VERSION,
        "meta": {
            "tool_version": TOOL_VERSION,
            "source": "live" if collector.host.root == os.path.realpath("/") else "sysroot",
            "identifiers": identifiers,
            "warnings": collector.warnings,
        },
        "cpu": collector.cpu(),
        "smbios": collector.smbios(),
        "acpi": collector.acpi(),
        "nic": collector.nic(),
        "tpm": collector.tpm(),
        "disks": collector.disks(),
        "controllers": collector.controllers(),
    }
    protect_identifiers(manifest, identifiers)
    manifest["meta"]["content_digest"] = content_digest(manifest)
    return manifest


# Validation: field types and ranges


class Report:
    def __init__(self):
        self.findings = []

    def add(self, severity, path, code, message):
        self.findings.append({"severity": severity, "path": path, "code": code, "message": message})

    def error(self, path, code, message):
        self.add("error", path, code, message)

    def warning(self, path, code, message):
        self.add("warning", path, code, message)

    def count(self, severity):
        return sum(finding["severity"] == severity for finding in self.findings)

    @property
    def valid(self):
        return not self.count("error")


class Required:
    """Marks a schema entry that must not be null."""

    def __init__(self, spec):
        self.spec = spec


# A check returns None or a message. Messages describe the rule, not the value.


def text(value):
    if not isinstance(value, str):
        return "must be a string"
    if not value.strip():
        return "must not be empty"
    if UNSAFE_TEXT.search(value):
        return "contains unprintable characters"
    return None if value == value.strip() else "has surrounding whitespace"


def boolean(value):
    return None if isinstance(value, bool) else "must be true or false"


def integer(low, high):
    def check(value):
        if isinstance(value, bool) or not isinstance(value, int):
            return "must be an integer"
        return None if low <= value <= high else "must be between %d and %d" % (low, high)

    return check


def pattern(regex, example):
    def check(value):
        return None if isinstance(value, str) and regex.fullmatch(value) else "must look like " + example

    return check


def one_of(*choices):
    def check(value):
        return None if isinstance(value, str) and value in choices else "must be one of: " + ", ".join(choices)

    return check


def identifier(check):
    """A value that dump --identifiers may have replaced by a marker object."""

    def check_marker(value):
        if not isinstance(value, dict):
            return check(value)
        if value == {"redacted": True} or (set(value) == {"sha256"} and not DIGEST(value["sha256"])):
            return None
        return 'must be a value, {"sha256": ...} or {"redacted": true}'

    return check_marker


def system_uuid(value):
    if not isinstance(value, str) or not UUID.fullmatch(value):
        return "must be a lowercase UUID"
    if set(value) in ({"0", "-"}, {"f", "-"}):
        return "is the SMBIOS code for 'not set'; use null"
    return None


DIGEST = pattern(SHA256, "64 lowercase hex digits")
UINT32 = integer(0, 0xFFFFFFFF)
KHZ = integer(*KHZ_RANGE)
MANUFACTURER_ID = pattern(HEX32, "0x494e5443")

PCI_SCHEMA = {
    "address": pattern(PCI_ADDRESS, "0000:00:1f.6"),
    "class": Required(pattern(PCI_CLASS, "0x020000")),
    "vendor": Required(pattern(HEX16, "0x8086")),
    "device": Required(pattern(HEX16, "0x15bc")),
    "subsystem_vendor": pattern(HEX16, "0x8086"),
    "subsystem_device": pattern(HEX16, "0x0000"),
    "description": text,
}

# A list holds the schema of its items. Plain entries may be null; the key must exist.
SCHEMA = {
    "schema_version": Required(integer(SCHEMA_VERSION, SCHEMA_VERSION)),
    "meta": Required({
        "tool_version": Required(text),
        "source": Required(one_of("live", "sysroot")),
        "identifiers": Required(one_of("raw", "hash", "redact")),
        "warnings": Required([Required({
            "field": Required(text), "source": Required(text), "reason": Required(text),
        })]),
        "content_digest": Required(pattern(re.compile("sha256:" + SHA256.pattern), "sha256:<64 hex digits>")),
    }),
    "cpu": Required({
        "vendor": Required(text),
        "brand": Required(text),
        "family": Required(integer(0, 270)),  # 4-bit base + 8-bit extended family
        "model": Required(integer(0, 255)),
        "stepping": Required(integer(0, 15)),
        "sockets": Required(integer(1, 1024)),
        "physical_cores": Required(integer(1, 65536)),
        "threads_per_core": Required(integer(1, 8)),
        "threads_per_core_uniform": Required(boolean),
        "logical_cpus": Required(integer(1, 65536)),
        "tsc_frequency_khz": KHZ,
        "nominal_frequency_khz": KHZ,
    }),
    "smbios": Required({
        "bios_vendor": text,
        "bios_version": text,
        "bios_date": text,
        "system_manufacturer": Required(text),
        "system_product": Required(text),
        "system_version": text,
        "system_serial": identifier(text),
        "system_uuid": identifier(system_uuid),
        "board_manufacturer": text,
        "board_product": text,
        "board_version": text,
        "board_serial": identifier(text),
        "board_asset_tag": identifier(text),
        "chassis_manufacturer": text,
        "chassis_type": integer(0, 127),
        "chassis_version": text,
        "chassis_serial": identifier(text),
        "chassis_asset_tag": identifier(text),
    }),
    "acpi": Required({
        "oem_id": text,
        "oem_table_id": text,
        "oem_revision": UINT32,
        "creator_id": text,
        "creator_revision": UINT32,
        "tables": [Required({
            "name": Required(text),
            "signature": Required(pattern(re.compile(r"[!-~]{4}"), "FACP")),
            "length": integer(8, 0xFFFFFFFF),
            "revision": integer(0, 255),
            "oem_id": text,
            "oem_table_id": text,
            "oem_revision": UINT32,
            "creator_id": text,
            "creator_revision": UINT32,
        })],
        "present": {name: Required(boolean) for name in ACPI_FLAGS},
        "iommu_table_present": boolean,
        "iommu_units": [Required(text)],
    }),
    "nic": Required({
        "interface": identifier(text),
        "selected_by": one_of("default_route", "only_physical_interface"),
        "permanent_mac": identifier(pattern(MAC, "00:00:5e:00:53:01")),
        "oui": pattern(re.compile(r"([0-9a-f]{2}:){2}[0-9a-f]{2}"), "00:00:5e"),
        "pci": PCI_SCHEMA,
    }),
    "tpm": Required({
        "present": boolean,
        "version": one_of("1.1", "1.2", "2.0"),
        "manufacturer": text,
        "manufacturer_id": MANUFACTURER_ID,
        "model": text,
        "firmware": text,
        "ek_nv_indices": [Required(pattern(HEX32, "0x01c00002"))],
        "ek_certificate": {
            "path": Required(text),
            "sha256": Required(identifier(DIGEST)),
            "manufacturer_id": MANUFACTURER_ID,
        },
    }),
    "disks": [Required({
        "name": Required(text),
        "primary": boolean,
        "model": text,
        "serial": identifier(text),
        "wwid": identifier(text),
        "bus": one_of(*DISK_BUSES),
        "size_bytes": integer(0, 2 ** 63),
        "pci": PCI_SCHEMA,
    })],
    "controllers": Required({kind: [Required(PCI_SCHEMA)] for kind in CONTROLLER_CLASSES}),
}


def check_shape(spec, value, path, report):
    """Compare value with its schema entry: keys, types and ranges."""
    if isinstance(spec, Required):
        if value is None:
            report.error(path, "required", "must not be null")
            return
        spec = spec.spec
    if value is None:
        return
    if isinstance(spec, dict):
        if not isinstance(value, dict):
            report.error(path, "type", "must be an object")
            return
        prefix = path + "." if path else ""
        for key in spec:
            if key in value:
                check_shape(spec[key], value[key], prefix + key, report)
            else:
                report.error(prefix + key, "missing", "field is missing")
        for key in value:
            if key not in spec:
                report.error(prefix + key, "unknown", "field is not in the schema")
    elif isinstance(spec, list):
        if not isinstance(value, list):
            report.error(path, "type", "must be a list")
            return
        for index, item in enumerate(value):
            check_shape(spec[0], item, "%s.%d" % (path, index), report)
    else:
        message = spec(value)
        if message:
            report.error(path, "value", message)


# Validation: fields that have to agree with each other

INTEL, AMD, HYGON = "GenuineIntel", "AuthenticAMD", "HygonGenuine"

# Makers whose own machines only ever carry one CPU vendor.
SINGLE_CPU_VENDOR_MAKERS = (
    (re.compile(r"intel\b", re.I), INTEL),
    (re.compile(r"apple\b", re.I), INTEL),
    (re.compile(r"(amd|advanced micro devices)\b", re.I), AMD),
)

# OUIs that the IEEE registry assigns to network chip makers, and their PCI vendor ID.
# Board makers program their own OUI into onboard NICs, so an OUI that is not listed
# here proves nothing and is not checked.
CHIP_MAKERS = {
    "Intel": ("0x8086", "00:02:b3 00:15:17 00:1b:21 00:1c:c0 00:1e:67 3c:fd:fe 40:a6:b7 "
                        "68:05:ca 90:e2:ba a0:36:9f a4:bf:01 b4:96:91 f8:f2:1e"),
    "Realtek": ("0x10ec", "00:e0:4c"),
    "Broadcom": ("0x14e4", "00:0a:f7 00:10:18"),
    "Mellanox": ("0x15b3", "00:02:c9 0c:42:a1 24:8a:07 50:6b:4b 7c:fe:90 98:03:9b b8:59:9f ec:0d:9a"),
}

# Firmware TPMs exist only on their maker's own platform.
FIRMWARE_TPM_CPU = {"INTC": INTEL, "AMD": AMD}

PLACEHOLDER = re.compile(
    r"to be filled by o\.?e\.?m\.?|o\.?e\.?m\.?|default string|not (specified|applicable|available)|"
    r"none|n/a|unknown|invalid|system (manufacturer|product name|version|serial number)|"
    r"(base ?board|chassis) serial number|0+|x+|0?123456789", re.I
)


def check_cpu(manifest, report):
    cpu = manifest["cpu"]
    logical, cores, threads = cpu["logical_cpus"], cpu["physical_cores"], cpu["threads_per_core"]
    if cpu["threads_per_core_uniform"]:
        if logical != cores * threads:
            report.error("cpu.logical_cpus", "cpu_topology",
                         "%d logical CPUs, but %d cores x %d threads" % (logical, cores, threads))
    elif not cores < logical < cores * threads:
        report.error("cpu.logical_cpus", "cpu_topology",
                     "%d logical CPUs do not fit %d cores of mixed 1 to %d threads" % (logical, cores, threads))
    if cpu["sockets"] > cores:
        report.error("cpu.sockets", "cpu_topology", "more sockets than cores")
    for vendor, other in ((INTEL, "amd"), (AMD, "intel")):
        if cpu["vendor"] == vendor and re.search(r"\b%s\b" % other, cpu["brand"], re.I):
            report.error("cpu.brand", "cpu_vendor_conflict", "names a different maker than cpu.vendor")
    for field in ("system_manufacturer", "board_manufacturer"):
        for maker, vendor in SINGLE_CPU_VENDOR_MAKERS:
            if maker.match(manifest["smbios"][field] or "") and cpu["vendor"] != vendor:
                report.error("smbios." + field, "cpu_smbios_conflict",
                             "this maker's machines have %s CPUs, unlike cpu.vendor" % vendor)


def check_smbios(manifest, report):
    smbios = manifest["smbios"]
    for field, value in smbios.items():
        if isinstance(value, str) and PLACEHOLDER.fullmatch(value):
            report.warning("smbios." + field, "placeholder", "is a firmware placeholder, not an identity")
    if smbios["bios_date"]:
        try:
            datetime.datetime.strptime(smbios["bios_date"], "%m/%d/%Y")
        except ValueError:
            report.warning("smbios.bios_date", "bios_date", "is not an MM/DD/YYYY date")


def check_acpi(manifest, report):
    acpi, vendor = manifest["acpi"], manifest["cpu"]["vendor"]
    known = [acpi[field] is not None for field in ("tables", "present", "iommu_table_present")]
    if not all(known):
        if any(known):
            report.error("acpi", "acpi_table_conflict",
                         "tables, present and iommu_table_present must be all known or all null")
        return
    signatures = {table["signature"] for table in acpi["tables"]}
    for name, flag in acpi["present"].items():
        if flag != (name in signatures):
            report.error("acpi.present." + name, "acpi_table_conflict", "disagrees with acpi.tables")
    if acpi["iommu_table_present"] != bool(signatures & {"DMAR", "IVRS"}):
        report.error("acpi.iommu_table_present", "acpi_iommu_conflict",
                     "disagrees with the DMAR/IVRS entries in acpi.tables")
    if {"DMAR", "IVRS"} <= signatures:
        report.error("acpi.tables", "acpi_iommu_conflict", "lists both the Intel and the AMD IOMMU table")
    elif ("DMAR" in signatures and vendor in (AMD, HYGON)) or ("IVRS" in signatures and vendor == INTEL):
        report.error("acpi.tables", "acpi_iommu_conflict", "IOMMU table belongs to another CPU vendor")
    for prefix, name in (("dmar", "DMAR"), ("ivhd", "IVRS")):
        if name not in signatures and any(u.startswith(prefix) for u in acpi["iommu_units"] or []):
            report.error("acpi.iommu_units", "acpi_iommu_conflict",
                         "the kernel runs %s units, but there is no %s table" % (prefix, name))
    for table in acpi["tables"]:
        if table["signature"] == "FACP" and any(table[f] != acpi[f] for f in ACPI_OEM_FIELDS):
            report.error("acpi.oem_id", "acpi_table_conflict", "OEM fields differ from the FACP header")


def check_nic(manifest, report):
    nic, smbios = manifest["nic"], manifest["smbios"]
    mac, oui, pci = nic["permanent_mac"], nic["oui"], nic["pci"]
    if isinstance(mac, str):
        first = int(mac[:2], 16)
        if first & 1 or mac == "00:00:00:00:00:00":
            report.error("nic.permanent_mac", "nic_mac", "is not a unicast address")
        elif first & 2:
            report.warning("nic.permanent_mac", "nic_mac", "is locally administered, so it names no maker")
        if oui != (None if first & 2 else mac[:8]):
            report.error("nic.oui", "nic_oui_conflict", "does not match permanent_mac")
    elif mac is None and oui:
        report.error("nic.oui", "nic_oui_conflict", "is set although permanent_mac is null")
    if not pci:
        return
    if not pci["class"].startswith("0x02"):
        report.error("nic.pci.class", "nic_pci_conflict", "is not a network controller class")
    machine = "%s %s" % (smbios["system_manufacturer"], smbios["board_manufacturer"])
    for maker, (vendor, ouis) in CHIP_MAKERS.items():
        # A maker's own boards may carry its OUI on another vendor's chip.
        if oui and oui in ouis.split() and pci["vendor"] != vendor and not re.search(r"\b%s\b" % maker, machine, re.I):
            report.error("nic.oui", "nic_oui_conflict",
                         "belongs to %s, but the adapter has PCI vendor %s" % (maker, pci["vendor"]))


def check_tpm(manifest, report):
    tpm, vendor = manifest["tpm"], manifest["cpu"]["vendor"]
    if tpm["present"] is False and any(v is not None for k, v in tpm.items() if k != "present"):
        report.error("tpm.present", "tpm_conflict", "is false, but other TPM fields are set")
    if tpm["manufacturer_id"]:
        try:
            name = tpm_manufacturer_name(tpm["manufacturer_id"])
        except Unavailable:
            name = None
        if tpm["manufacturer"] != name:
            report.error("tpm.manufacturer", "tpm_conflict", "does not spell manufacturer_id")
    if tpm["manufacturer"] in FIRMWARE_TPM_CPU and vendor != FIRMWARE_TPM_CPU[tpm["manufacturer"]]:
        report.error("tpm.manufacturer", "tpm_cpu_conflict", "is another CPU vendor's firmware TPM")
    certificate = tpm["ek_certificate"]
    if certificate and certificate["manufacturer_id"] and tpm["manufacturer_id"]:
        if certificate["manufacturer_id"] != tpm["manufacturer_id"]:
            report.error("tpm.ek_certificate.manufacturer_id", "tpm_ek_conflict",
                         "the EK certificate was issued for another maker's TPM")


def wwid_matches_serial(wwid, serial):
    """False only when a WWID that embeds the serial number embeds a different one."""
    nvme = re.fullmatch(r"nvme\.[0-9a-f]{4}-((?:[0-9a-f]{2})+)-[0-9a-f]*-[0-9a-f]{8}", wwid)
    if nvme:
        return bytes.fromhex(nvme.group(1)).strip() == serial.encode("utf-8")
    return not wwid.startswith("t10.ATA") or serial in wwid


def check_disks(manifest, report):
    disks = manifest["disks"] or []
    if sum(disk["primary"] is True for disk in disks) > 1:
        report.error("disks", "disk_conflict", "more than one disk is marked primary")
    for name, count in Counter(disk["name"] for disk in disks).items():
        if count > 1:
            report.error("disks", "disk_conflict", "%d entries share one device name" % count)
    by_wwid = {}
    for index, disk in enumerate(disks):
        path = "disks.%d" % index
        serial, wwid, pci = disk["serial"], disk["wwid"], disk["pci"]
        named = next((bus for prefix, bus in BUS_BY_NAME if disk["name"].startswith(prefix)), None)
        if disk["bus"] and disk["bus"] != named and (named or disk["bus"] in dict(BUS_BY_NAME).values()):
            report.error(path + ".bus", "disk_conflict", "does not fit the device name")
        if pci and not pci["class"].startswith("0x01"):
            report.error(path + ".pci.class", "disk_conflict", "is not a storage controller class")
        if serial is None and wwid is None:
            report.warning(path, "disk_identity", "has neither a serial number nor a WWID")
        if isinstance(serial, str) and isinstance(wwid, str) and not wwid_matches_serial(wwid, serial):
            report.error(path + ".wwid", "disk_conflict", "embeds a different serial number")
        if wwid and wwid != {"redacted": True}:
            by_wwid.setdefault(json.dumps(wwid), []).append(disk)
    for twins in by_wwid.values():
        if len({json.dumps([disk["model"], disk["serial"]]) for disk in twins}) > 1:
            report.error("disks", "disk_conflict", "disks with one WWID differ in model or serial")
        elif len(twins) > 1:
            report.warning("disks", "disk_identity", "%d entries are the same disk (multipath?)" % len(twins))


def check_identifiers(manifest, report):
    mode = manifest["meta"]["identifiers"]
    for path, container, key in identifiers_in(manifest):
        value = container[key]
        found = ("raw" if not isinstance(value, dict) else "hash" if "sha256" in value else "redact")
        if value is not None and found != mode:
            report.error(path, "identifier_mode", "is stored as %s, but meta.identifiers says %s" % (found, mode))


def validate_manifest(manifest):
    report = Report()
    check_shape(Required(SCHEMA), manifest, "", report)
    if report.valid:  # the remaining checks rely on every field having its type
        if manifest["meta"]["content_digest"] != content_digest(manifest):
            report.error("meta.content_digest", "digest_mismatch", "content changed after the dump")
        for check in (check_identifiers, check_cpu, check_smbios, check_acpi, check_nic, check_tpm, check_disks):
            check(manifest, report)
    return report


# Export

VARIABLE_NAME = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")
# Assigning these would break or redirect the shell that loads the output.
RESERVED_NAME = re.compile(
    r"(?i:_?hwprofile_\w*)|BASH\w*|LD_\w+|PATH|CDPATH|IFS|ENV|SHELLOPTS|PROMPT_COMMAND|PS[0-4]|E?UID|PPID|_"
)


class ExportError(Exception):
    """The manifest cannot supply a mapped value: exit status 1."""


def transform_hex(value):
    if isinstance(value, bool) or not isinstance(value, int):
        raise ExportError("hex needs an integer")
    return hex(value)


def transform_case(method):
    def apply(value):
        if not isinstance(value, str):
            raise ExportError("%s needs a string" % method)
        return getattr(value, method)()

    return apply


TRANSFORMS = {"upper": transform_case("upper"), "lower": transform_case("lower"), "hex": transform_hex}


def parse_mapping(raw):
    """Return [(path, variable, transform or None)]; raise UsageError if the file is wrong."""
    try:
        mapping = parse_json(raw)
    except ValueError as error:
        raise UsageError("mapping is not valid JSON: %s" % error) from None
    if not isinstance(mapping, dict) or not mapping:
        raise UsageError("mapping must be a non-empty JSON object")
    entries, used = [], set()
    for path, target in mapping.items():
        where = "mapping entry %s" % json.dumps(path)
        if isinstance(target, str):
            target = {"name": target}
        if not isinstance(target, dict) or "name" not in target or set(target) - {"name", "transform"}:
            raise UsageError('%s: use "NAME" or {"name": "NAME", "transform": "..."}' % where)
        name, transform = target["name"], target.get("transform")
        if not isinstance(name, str) or not VARIABLE_NAME.fullmatch(name):
            raise UsageError("%s: invalid variable name" % where)
        if RESERVED_NAME.fullmatch(name):
            raise UsageError("%s: variable name %s is reserved" % (where, name))
        if name in used:
            raise UsageError("%s: variable %s is already mapped" % (where, name))
        if transform is not None and (not isinstance(transform, str) or transform not in TRANSFORMS):
            raise UsageError("%s: transform must be one of %s" % (where, ", ".join(sorted(TRANSFORMS))))
        used.add(name)
        entries.append((path, name, transform))
    return entries


def lookup(manifest, path):
    node = manifest
    for part in path.split("."):
        if isinstance(node, dict) and part in node:
            node = node[part]
        elif isinstance(node, list) and re.fullmatch(r"[0-9]{1,9}", part) and int(part) < len(node):
            node = node[int(part)]
        else:
            raise ExportError("no such field")
    if node is None:
        raise ExportError("is null in this manifest")
    if isinstance(node, dict) and set(node) in ({"sha256"}, {"redacted"}):
        raise ExportError("is hashed or redacted in this manifest")
    if isinstance(node, (dict, list)):
        raise ExportError("is not a single value")
    return node


def shell_assignment(name, value):
    if isinstance(value, bool):
        value = "true" if value else "false"
    value = str(value)
    if UNSAFE_TEXT.search(value):  # includes newline and NUL
        raise ExportError("contains unprintable characters")
    return "%s=%s" % (name, shlex.quote(value))


def export_assignments(manifest, entries):
    lines = []
    for path, name, transform in entries:
        try:
            value = lookup(manifest, path)
            lines.append(shell_assignment(name, TRANSFORMS[transform](value) if transform else value))
        except ExportError as error:
            raise ExportError("%s: %s" % (json.dumps(path), error)) from None
    return lines


# Command line


def say(message):
    print("hardware_profile: " + message, file=sys.stderr)


def emit(output):
    """Write UTF-8 with LF endings on every platform; a CR would corrupt shell values."""
    sys.stdout.flush()
    sys.stdout.buffer.write(output.encode("utf-8"))
    sys.stdout.buffer.flush()


def read_input(path):
    try:
        with open(path, "rb") as handle:
            return handle.read()
    except OSError as error:
        raise UsageError("cannot read %s: %s" % (path, os_reason(error))) from None


def write_private(path, data):
    """Atomically replace path with a file that only its owner can access."""
    temporary = None
    try:
        # mkstemp creates the file with mode 0600, so the data is never exposed.
        handle, temporary = tempfile.mkstemp(prefix=".hwprofile-", dir=os.path.dirname(os.path.abspath(path)))
        with os.fdopen(handle, "wb") as output:
            output.write(data)
            output.flush()
            os.fsync(output.fileno())
        os.chmod(temporary, 0o600)  # exact mode whatever the umask
        os.replace(temporary, path)
        temporary = None
    except OSError as error:
        raise UsageError("cannot write %s: %s" % (path, os_reason(error))) from None
    finally:
        if temporary:
            os.unlink(temporary)


def check_file(path):
    """Read and validate a manifest file; return (manifest, report)."""
    raw = read_input(path)
    try:
        manifest = parse_json(raw)
    except ValueError as error:
        report = Report()
        report.error("", "malformed_json", str(error))
        return None, report
    return manifest, validate_manifest(manifest)


def finding_line(finding):
    path = json.dumps(finding["path"])[1:-1]  # an unknown key could hold line breaks
    return "%s: %s: %s [%s]" % (finding["severity"], path or "(manifest)", finding["message"], finding["code"])


def run_dump(args):
    for option, directory in (("--sysroot", args.sysroot), ("--tools-dir", args.tools_dir)):
        if directory is not None and not os.path.isdir(directory):
            raise UsageError("%s %s is not a directory" % (option, directory))
    manifest = collect(args.sysroot, args.tools_dir, args.identifiers)
    write_private(args.output, (json.dumps(manifest, indent=2) + "\n").encode("ascii"))
    for warning in manifest["meta"]["warnings"]:
        say("warning: %(field)s: %(reason)s (%(source)s)" % warning)
    say("wrote %s with %d warnings" % (args.output, len(manifest["meta"]["warnings"])))
    return EXIT_OK


def run_validate(args):
    _, report = check_file(args.file)
    errors, warnings = report.count("error"), report.count("warning")
    if args.json:
        summary = {"valid": report.valid, "errors": errors, "warnings": warnings, "findings": report.findings}
        emit(json.dumps(summary, indent=2) + "\n")
    else:
        lines = [finding_line(finding) for finding in report.findings]
        verdict = "valid" if report.valid else "invalid"
        emit("\n".join(lines + ["%s: %d errors, %d warnings" % (verdict, errors, warnings)]) + "\n")
    return EXIT_OK if report.valid else EXIT_INVALID


def run_env(args):
    entries = parse_mapping(read_input(args.map))
    manifest, report = check_file(args.file)
    if not report.valid:
        for finding in report.findings:
            if finding["severity"] == "error":
                say(finding_line(finding))
        say("manifest is invalid; nothing exported")
        return EXIT_INVALID
    try:
        lines = export_assignments(manifest, entries)
    except ExportError as error:
        say("%s; nothing exported" % error)
        return EXIT_INVALID
    emit("\n".join(lines) + "\n")
    return EXIT_OK


def main(argv=None):
    parser = argparse.ArgumentParser(
        prog="hardware_profile.py", description="Linux hardware inventory manifests.",
        epilog="Exit status: 0 success, 1 invalid manifest or unavailable value, 2 usage or I/O error.")
    commands = parser.add_subparsers(dest="command", required=True)

    dump = commands.add_parser("dump", help="collect a manifest from a Linux tree")
    dump.add_argument("--output", required=True, metavar="FILE", help="manifest to write (mode 0600)")
    dump.add_argument("--sysroot", default="/", metavar="DIR", help="root of the tree to read (default: /)")
    dump.add_argument("--tools-dir", metavar="DIR", help="saved lspci/lsblk/tpm2 output")
    dump.add_argument("--identifiers", choices=("raw", "hash", "redact"), default="raw",
                      help="how to store serial numbers, UUID, MAC, WWID and EK fingerprint (default: raw)")
    dump.set_defaults(run=run_dump)

    validate = commands.add_parser("validate", help="check a manifest")
    validate.add_argument("file", metavar="FILE")
    validate.add_argument("--json", action="store_true", help="print findings as JSON")
    validate.set_defaults(run=run_validate)

    env = commands.add_parser("env", help="print shell assignments for mapped fields")
    env.add_argument("file", metavar="FILE")
    env.add_argument("--map", required=True, metavar="MAPPING.json", help="field to variable mapping")
    env.set_defaults(run=run_env)

    args = parser.parse_args(argv)
    try:
        return args.run(args)
    except UsageError as error:
        say(str(error))
        return EXIT_USAGE


if __name__ == "__main__":
    sys.exit(main())
