"""Tests for scripts/hardware_profile.py and lib/hardware-profile.sh.

Every test reads a synthetic host tree built in a temporary directory. Nothing here
collects from the machine that runs the tests.
"""

import base64
import contextlib
import copy
import errno
import io
import json
import os
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts" / "hardware_profile.py"
EXAMPLE = ROOT / "examples" / "hardware-profile.example.json"
EXAMPLE_MAP = ROOT / "examples" / "hardware-profile.map.json"
sys.path.insert(0, str(SCRIPT.parent))
import hardware_profile as hp  # noqa: E402

BRAND = "Intel(R) Core(TM) i7-8700K CPU @ 3.70GHz"
UUID = "00112233-4455-6677-8899-aabbccddeeff"
MAC = "00:00:5e:00:53:01"  # RFC 7042 documentation range
SERIALS = ("EXAMPLE-SYS-0001", "EXAMPLE-BOARD-0001", "EXAMPLE-CHASSIS-0001",
           "EXAMPLE-NVME-0001", "EXAMPLE-SATA-0001")

# Self-signed certificate made with openssl; the key was discarded. Its subjectAltName
# has tcg-at-tpmManufacturer id:494E5443. OpenSSL printed the fingerprint.
EK_CERT = base64.b64decode("""
MIIB6zCCAZGgAwIBAgIUM00qJBC5rsu3UG7odoPmduHaePcwCgYIKoZIzj0EAwIwJjEkMCIGA1UEAwwbU3ludGhldGljIEVLIGZv
ciB1bml0IHRlc3RzMCAXDTI2MTIyOTA3MDA1OVoYDzIxMjYxMjA1MDcwMDU5WjAmMSQwIgYDVQQDDBtTeW50aGV0aWMgRUsgZm9y
IHVuaXQgdGVzdHMwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAAQHN1wpHGyi6SR0SsEdewpo5SWhM3qXl94eQ18lrwdhoVQI8+mB
CrLDXpF8lR6mQkojdznxmaZgY8yB1S3VNG6wo4GaMIGXMAwGA1UdEwEB/wQCMAAwVgYDVR0RAQH/BEwwSqRIMEYxFjAUBgVngQUC
AQwLaWQ6NDk0RTU0NDMxFDASBgVngQUCAgwJU1lOVEhFVElDMRYwFAYFZ4EFAgMMC2lkOjAwMDAwMDAxMBAGA1UdJQQJMAcGBWeB
BQgBMB0GA1UdDgQWBBR5B4QEeTN4mwqrRr2+X4zb263yEzAKBggqhkjOPQQDAgNIADBFAiAYgkrWo1luznQo2DcT/KaC00Xhz2Cl
WH4ZQfxCw7PazwIhAIcGJ79upHK8wtgKBOwI1H8WRlfvUnBEWZ3bWRnkwhPB""")
EK_FINGERPRINT = "643b87b6a9df87a09b9f787582bf95aef7d038d636db20e0cfa07d8b9f75424b"

LSPCI = """\
00:00.0 Host bridge [0600]: Intel Corporation 8th Gen Core Processor Host Bridge/DRAM Registers [8086:3ec2] (rev 07)
00:02.0 VGA compatible controller [0300]: Intel Corporation CoffeeLake-S GT2 [UHD Graphics 630] [8086:3e92]
00:14.0 USB controller [0c03]: Intel Corporation Cannon Lake PCH USB 3.1 xHCI Host Controller [8086:a36d] (rev 10)
00:17.0 SATA controller [0106]: Intel Corporation Cannon Lake PCH SATA AHCI Controller [8086:a352] (rev 10)
00:1f.3 Audio device [0403]: Intel Corporation Cannon Lake PCH cAVS [8086:a348] (rev 10)
00:1f.6 Ethernet controller [0200]: Intel Corporation Ethernet Connection (7) I219-V [8086:15bc] (rev 10)
03:00.0 Non-Volatile memory controller [0108]: Samsung Electronics Co Ltd NVMe SSD Controller SM981/PM981/PM983 [144d:a808]
"""
LSBLK = {"blockdevices": [
    {"name": "sda", "maj:min": "8:0", "type": "disk", "model": "Example SATA SSD 870", "serial": SERIALS[4],
     "wwn": "0x5000000000000001", "tran": "sata", "mountpoints": [None]},
    {"name": "nvme0n1", "maj:min": "259:0", "type": "disk", "model": "Example NVMe SSD", "serial": SERIALS[3],
     "wwn": "eui.0000000000000001", "tran": "nvme", "mountpoints": [None], "children": [
         {"name": "nvme0n1p1", "type": "part", "mountpoints": ["/boot/efi"]},
         {"name": "nvme0n1p2", "type": "part", "mountpoints": ["/"]}]},
]}
GETCAP = """\
TPM2_PT_FAMILY_INDICATOR:
  raw: 0x322E3000
  value: "2.0"
TPM2_PT_MANUFACTURER:
  raw: 0x494E5443
  value: "INTC"
TPM2_PT_VENDOR_STRING_1:
  raw: 0x496E7465
  value: "Inte"
TPM2_PT_VENDOR_STRING_2:
  raw: 0x6C000000
  value: "l"
TPM2_PT_VENDOR_STRING_3:
  raw: 0x0
  value: ""
TPM2_PT_VENDOR_STRING_4:
  raw: 0x0
  value: ""
TPM2_PT_FIRMWARE_VERSION_1:
  raw: 0x1F40002
TPM2_PT_FIRMWARE_VERSION_2:
  raw: 0x3E80000
"""
NVREADPUBLIC = """\
0x1c00002:
  size: 495
0x1c0000a:
  size: 495
0x1500015:
  size: 32
"""
DMI = {
    "bios_vendor": "Example BIOS Co.", "bios_version": "1.20", "bios_date": "03/15/2024",
    "sys_vendor": "Example Computer Co.", "product_name": "Example Desktop 1", "product_version": "1.0",
    "product_serial": SERIALS[0], "product_uuid": UUID, "board_vendor": "Example Boards",
    "board_name": "EX-Z390", "board_version": "Rev 1.xx", "board_serial": SERIALS[1],
    "board_asset_tag": "EXAMPLE-TAG-0001", "chassis_vendor": "Example Computer Co.", "chassis_type": "3",
    "chassis_version": "1.0", "chassis_serial": SERIALS[2], "chassis_asset_tag": "EXAMPLE-TAG-0002",
}


class HostTree:
    """A directory with the layout and directory links of procfs and sysfs."""

    def __init__(self, root):
        self.root = Path(root)

    def path(self, rel):
        # NTFS forbids ":" in names. The tool then reads PCI addresses from uevent.
        return self.root / (rel.replace(":", "_") if os.name == "nt" else rel)

    def write(self, rel, content):
        path = self.path(rel)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(content if isinstance(content, bytes) else (content + "\n").encode("utf-8"))

    def mkdir(self, rel):
        self.path(rel).mkdir(parents=True, exist_ok=True)

    def link(self, rel, target):
        link, target = self.path(rel), self.path(target)
        link.parent.mkdir(parents=True, exist_ok=True)
        if os.name == "nt":  # junctions need no privilege, unlike symbolic links
            import _winapi
            _winapi.CreateJunction(str(target), str(link))
        else:
            link.symlink_to(os.path.relpath(target, link.parent))

    def remove(self, rel):
        path = self.path(rel)
        if path.is_dir():
            shutil.rmtree(path)
        else:
            path.unlink()

    def pci(self, path, pci_class, ids):
        rel, address = "sys/devices/" + path, path.rsplit("/", 1)[-1]
        vendor, device = ids.split(":")
        for name, value in (("class", pci_class), ("vendor", vendor), ("device", device),
                            ("subsystem_vendor", "1234"), ("subsystem_device", "0001")):
            self.write("%s/%s" % (rel, name), "0x" + value)
        self.write(rel + "/uevent", "PCI_CLASS=%s\nPCI_ID=%s\nPCI_SLOT_NAME=%s" % (pci_class, ids.upper(), address))
        self.link("sys/bus/pci/devices/" + address, rel)
        return rel

    def cpus(self, siblings, brand=BRAND):
        """siblings: one string per logical CPU, as in core_cpus_list."""
        blocks = []
        for number, shared in enumerate(siblings):
            blocks.append("processor\t: %d\nvendor_id\t: GenuineIntel\ncpu family\t: 6\nmodel\t\t: 158\n"
                          "model name\t: %s\nstepping\t: 10\nphysical id\t: 0\ncore id\t\t: %s\n"
                          % (number, brand, shared.split(",")[0]))
            topology = "sys/devices/system/cpu/cpu%d/topology" % number
            self.write(topology + "/core_cpus_list", shared)
            self.write(topology + "/physical_package_id", "0")
        self.write("proc/cpuinfo", "\n".join(blocks))
        self.write("sys/devices/system/cpu/present", "0-%d" % (len(siblings) - 1))

    def route(self, *interfaces):
        lines = ["Iface\tDestination\tGateway\tFlags\tRefCnt\tUse\tMetric\tMask\tMTU\tWindow\tIRTT"]
        for metric, name in enumerate(interfaces, 100):
            lines.append("%s\t00000000\t0101A8C0\t0003\t0\t0\t%d\t00000000\t0\t0\t0" % (name, metric))
            lines.append("%s\t0001A8C0\t00000000\t0001\t0\t0\t%d\t00FFFFFF\t0\t0\t0" % (name, metric))
        self.write("proc/net/route", "\n".join(lines))

    def root_filesystem(self, number, source, kind="ext4"):
        self.write("proc/self/mountinfo", "22 1 %s / / rw,relatime shared:1 - %s %s rw\n"
                                          "23 22 0:21 / /proc rw shared:2 - proc proc rw" % (number, kind, source))


def acpi_table(signature, oem_table_id=b"EXDESK01"):
    return struct.pack("<4sIBB6s8sI4sI", signature.encode(), 40, 6, 0, b"EXMPLE", oem_table_id,
                       0x01072009, b"EXMC", 0x00010013) + bytes(4)


def build_host(root):
    tree = HostTree(root)
    tree.cpus(["%d,%d" % (n % 6, n % 6 + 6) for n in range(12)])
    tree.write("sys/devices/system/cpu/cpu0/tsc_freq_khz", "3696000")
    tree.write("sys/devices/system/cpu/cpu0/cpufreq/base_frequency", "3700000")
    for name, value in DMI.items():
        tree.write("sys/devices/virtual/dmi/id/" + name, value)
    tree.link("sys/class/dmi/id", "sys/devices/virtual/dmi/id")

    tables = "sys/firmware/acpi/tables/"
    for name in ("FACP", "APIC", "MCFG", "HPET", "DMAR", "TPM2", "DSDT", "SSDT1", "SSDT2"):
        tree.write(tables + name, acpi_table(name[:4]))
    tree.write(tables + "FACS", b"FACS" + struct.pack("<I", 64) + bytes(56))
    tree.write(tables + "dynamic/SSDT3", acpi_table("SSDT"))
    tree.mkdir(tables + "data")
    for unit in ("dmar0", "dmar1"):
        tree.mkdir("sys/class/iommu/" + unit)

    tree.pci("pci0000:00/0000:00:00.0", "060000", "8086:3ec2")
    tree.pci("pci0000:00/0000:00:02.0", "030000", "8086:3e92")
    tree.pci("pci0000:00/0000:00:14.0", "0c0330", "8086:a36d")
    tree.pci("pci0000:00/0000:00:1f.3", "040300", "8086:a348")

    nic = tree.pci("pci0000:00/0000:00:1f.6", "020000", "8086:15bc")
    tree.write(nic + "/net/enp0s31f6/address", MAC)
    tree.write(nic + "/net/enp0s31f6/addr_assign_type", "0")
    tree.link(nic + "/net/enp0s31f6/device", nic)
    tree.link("sys/class/net/enp0s31f6", nic + "/net/enp0s31f6")
    tree.write("sys/class/net/lo/address", "00:00:00:00:00:00")
    tree.route("enp0s31f6")

    tree.write("sys/class/tpm/tpm0/tpm_version_major", "2")

    tree.pci("pci0000:00/0000:00:1d.0", "060400", "8086:a330")
    nvme = tree.pci("pci0000:00/0000:00:1d.0/0000:03:00.0", "010802", "144d:a808") + "/nvme/nvme0"
    tree.write(nvme + "/model", "Example NVMe SSD                        ")
    tree.write(nvme + "/serial", SERIALS[3])
    tree.write(nvme + "/nvme0n1/wwid", "eui.0000000000000001")
    tree.write(nvme + "/nvme0n1/size", "1953525168")
    tree.write(nvme + "/nvme0n1/dev", "259:0")
    tree.write(nvme + "/nvme0n1/nvme0n1p1/dev", "259:1")
    tree.write(nvme + "/nvme0n1/nvme0n1p2/dev", "259:2")
    tree.link(nvme + "/nvme0n1/device", nvme)
    tree.link("sys/block/nvme0n1", nvme + "/nvme0n1")

    ahci = tree.pci("pci0000:00/0000:00:17.0", "010601", "8086:a352")
    scsi = ahci + "/ata1/host0/target0:0:0/0:0:0:0"
    tree.write(scsi + "/model", "Example SATA SSD")  # INQUIRY has room for 16 characters
    tree.write(scsi + "/wwid", "naa.5000000000000001")
    tree.write(scsi + "/vpd_pg80", b"\0\x80\0\x14" + SERIALS[4].rjust(20).encode())
    tree.write(scsi + "/block/sda/size", "976773168")
    tree.write(scsi + "/block/sda/dev", "8:0")
    tree.link(scsi + "/block/sda/device", scsi)
    tree.link("sys/block/sda", scsi + "/block/sda")
    tree.write("sys/devices/virtual/block/loop0/dev", "7:0")
    tree.link("sys/block/loop0", "sys/devices/virtual/block/loop0")
    tree.root_filesystem("259:2", "/dev/nvme0n1p2")
    return tree


def build_tools(root):
    tree = HostTree(root)
    tree.write(hp.LSPCI, LSPCI)
    tree.write(hp.LSBLK, json.dumps(LSBLK))
    tree.write(hp.TPM_GETCAP, GETCAP)
    tree.write(hp.TPM_NVREADPUBLIC, NVREADPUBLIC)
    tree.write(hp.EK_CERT, EK_CERT + b"\xff" * 16)  # an NV index is often longer than its certificate
    return tree


def call(*args):
    """Run the command line in this process; return (exit status, stdout, stderr)."""
    out, err = io.TextIOWrapper(io.BytesIO(), encoding="utf-8"), io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        try:
            code = hp.main([str(arg) for arg in args])
        except SystemExit as stop:
            code = stop.code
    out.flush()
    return code, out.buffer.getvalue().decode("utf-8"), err.getvalue()


def get(manifest, path):
    for part in path.split("."):
        manifest = manifest[int(part) if part.isdigit() else part]
    return manifest


def put(manifest, path, value):
    parent, _, key = path.rpartition(".")
    container = get(manifest, parent) if parent else manifest
    container[int(key) if key.isdigit() else key] = value


def nulls(node, path=""):
    if node is None:
        yield path
    elif isinstance(node, (dict, list)):
        for key, value in node.items() if isinstance(node, dict) else enumerate(node):
            yield from nulls(value, "%s.%s" % (path, key) if path else str(key))


class HostCase(unittest.TestCase):
    """Gives each test its own copy of the synthetic host."""

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.work = Path(directory.name)
        self.host = build_host(self.work / "host")
        self.tools = build_tools(self.work / "tools")
        self.manifest_file = self.work / "manifest.json"

    def dump(self, *options, tools=True):
        extra = ["--tools-dir", self.tools.root] if tools else []
        code, out, self.stderr = call("dump", "--output", self.manifest_file, "--sysroot", self.host.root,
                                      *extra, *options)
        self.assertEqual((code, out), (0, ""), self.stderr)
        return json.loads(self.manifest_file.read_text("utf-8"))

    def reasons(self, manifest, field):
        return [w["reason"] for w in manifest["meta"]["warnings"] if w["field"] == field]

    def assertValid(self, manifest):
        report = hp.validate_manifest(manifest)
        self.assertEqual([f for f in report.findings if f["severity"] == "error"], [])


class DumpTests(HostCase):
    def test_round_trip_through_the_real_command_line(self):
        def run(*args):
            return subprocess.run([sys.executable, "-I", str(SCRIPT)] + [str(a) for a in args], capture_output=True)

        dump = run("dump", "--output", self.manifest_file, "--sysroot", self.host.root, "--tools-dir", self.tools.root)
        self.assertEqual((dump.returncode, dump.stdout), (0, b""), dump.stderr)
        validate = run("validate", self.manifest_file)
        self.assertEqual((validate.returncode, validate.stdout), (0, b"valid: 0 errors, 0 warnings\n"))
        env = run("env", self.manifest_file, "--map", EXAMPLE_MAP)
        self.assertEqual((env.returncode, env.stderr), (0, b""))
        self.assertIn(b"CPUID_BRAND='%s'\n" % BRAND.encode(), env.stdout)
        self.assertIn(b"CPUID_MODEL=0x9e\n", env.stdout)
        self.assertNotIn(b"\r", env.stdout)

    def test_values_come_from_the_documented_sources(self):
        manifest = self.dump()
        expected = {
            "schema_version": 1, "meta.source": "sysroot", "meta.identifiers": "raw",
            "cpu.vendor": "GenuineIntel", "cpu.brand": BRAND, "cpu.family": 6, "cpu.model": 158, "cpu.stepping": 10,
            "cpu.sockets": 1, "cpu.physical_cores": 6, "cpu.threads_per_core": 2,
            "cpu.threads_per_core_uniform": True, "cpu.logical_cpus": 12,
            "cpu.tsc_frequency_khz": 3696000, "cpu.nominal_frequency_khz": 3700000,
            "smbios.bios_vendor": "Example BIOS Co.", "smbios.system_manufacturer": "Example Computer Co.",
            "smbios.system_product": "Example Desktop 1", "smbios.system_serial": SERIALS[0],
            "smbios.system_uuid": UUID, "smbios.board_product": "EX-Z390", "smbios.chassis_type": 3,
            "acpi.oem_id": "EXMPLE", "acpi.oem_table_id": "EXDESK01", "acpi.oem_revision": 0x01072009,
            "acpi.creator_id": "EXMC", "acpi.creator_revision": 0x00010013,
            "acpi.present.DMAR": True, "acpi.present.IVRS": False, "acpi.present.WAET": False,
            "acpi.iommu_table_present": True, "acpi.iommu_units": ["dmar0", "dmar1"],
            "nic.interface": "enp0s31f6", "nic.selected_by": "default_route", "nic.permanent_mac": MAC,
            "nic.oui": "00:00:5e", "nic.pci.address": "0000:00:1f.6", "nic.pci.vendor": "0x8086",
            "nic.pci.device": "0x15bc", "nic.pci.description": "Intel Corporation Ethernet Connection (7) I219-V",
            "tpm.present": True, "tpm.version": "2.0", "tpm.manufacturer": "INTC",
            "tpm.manufacturer_id": "0x494e5443", "tpm.model": "Intel", "tpm.firmware": "0x01f4000203e80000",
            "tpm.ek_nv_indices": ["0x01c00002", "0x01c0000a"], "tpm.ek_certificate.sha256": EK_FINGERPRINT,
            "tpm.ek_certificate.manufacturer_id": "0x494e5443",
            "disks.0.name": "nvme0n1", "disks.0.primary": True, "disks.0.model": "Example NVMe SSD",
            "disks.0.serial": SERIALS[3], "disks.0.wwid": "eui.0000000000000001", "disks.0.bus": "nvme",
            "disks.0.size_bytes": 1953525168 * 512, "disks.0.pci.address": "0000:03:00.0",
            "disks.0.pci.vendor": "0x144d", "disks.1.name": "sda", "disks.1.primary": False,
            "disks.1.model": "Example SATA SSD 870", "disks.1.serial": SERIALS[4], "disks.1.bus": "ata",
            "disks.1.pci.address": "0000:00:17.0",
            "controllers.gpu.0.address": "0000:00:02.0",
            "controllers.gpu.0.description": "Intel Corporation CoffeeLake-S GT2 [UHD Graphics 630]",
            "controllers.audio.0.device": "0xa348", "controllers.usb.0.class": "0x0c0330",
        }
        for path, value in expected.items():
            with self.subTest(path):
                self.assertEqual(get(manifest, path), value)
        self.assertEqual(len(manifest["disks"]), 2)
        names = [table["name"] for table in manifest["acpi"]["tables"]]
        self.assertEqual(names, ["APIC", "DMAR", "DSDT", "FACP", "FACS", "HPET", "MCFG", "SSDT1", "SSDT2", "TPM2"])
        self.assertValid(manifest)

    def test_dump_is_deterministic(self):
        first = self.dump()
        content = self.manifest_file.read_bytes()
        self.assertEqual(first, self.dump())
        self.assertEqual(content, self.manifest_file.read_bytes())

    def test_missing_optional_sources_become_null_with_a_warning(self):
        for rel in ("sys/devices/system/cpu/cpu0/tsc_freq_khz", "sys/devices/system/cpu/cpu0/cpufreq",
                    "sys/devices/virtual/dmi/id/product_serial", "sys/devices/virtual/dmi/id/board_version",
                    "sys/class/iommu", "sys/class/tpm", "sys/firmware/acpi/tables/FACP"):
            self.host.remove(rel)
        self.host.write("sys/devices/virtual/dmi/id/chassis_serial", "   ")
        self.host.write("sys/devices/virtual/dmi/id/board_name", b"\xff\xfe bad")
        manifest = self.dump(tools=False)
        self.assertValid(manifest)
        for path in ("cpu.tsc_frequency_khz", "cpu.nominal_frequency_khz", "smbios.system_serial",
                     "smbios.board_version", "smbios.chassis_serial", "smbios.board_product", "acpi.oem_id",
                     "acpi.iommu_units", "tpm.present", "tpm.manufacturer", "nic.pci.description"):
            with self.subTest(path):
                self.assertIsNone(get(manifest, path))
        self.assertEqual(self.reasons(manifest, "smbios.system_serial"), ["not found"])
        self.assertEqual(self.reasons(manifest, "smbios.chassis_serial"), ["empty"])
        self.assertEqual(self.reasons(manifest, "smbios.board_product"), ["not UTF-8 text"])
        self.assertUnexplainedNulls(manifest, [])

    def assertUnexplainedNulls(self, manifest, expected):
        """Every null needs a warning for the field itself or for something that contains it."""
        fields = {warning["field"] for warning in manifest["meta"]["warnings"]}

        def explained(path):
            parts = path.split(".")
            return any(".".join(parts[:n]) in fields for n in range(1, len(parts) + 1)) or (
                path.endswith(".description") and "controllers" in fields)

        self.assertEqual([path for path in nulls(manifest) if not explained(path)], expected)

    def test_empty_tree_yields_only_nulls_and_an_invalid_manifest(self):
        empty = self.work / "empty"
        empty.mkdir()
        self.assertEqual(call("dump", "--output", self.manifest_file, "--sysroot", empty)[0], 0)
        manifest = json.loads(self.manifest_file.read_text("utf-8"))
        self.assertUnexplainedNulls(manifest, [])
        self.assertIsNone(manifest["disks"])
        self.assertIsNone(manifest["acpi"]["iommu_table_present"])
        code, out, _ = call("validate", self.manifest_file)
        self.assertEqual(code, 1)
        self.assertIn("cpu.vendor: must not be null", out)

    def test_unreadable_file_is_reported_as_permission_denied(self):
        real_open = open

        def guarded(path, *args, **kwargs):
            if str(path).endswith("product_uuid"):
                raise PermissionError(errno.EACCES, "Permission denied", path)
            return real_open(path, *args, **kwargs)

        with mock.patch("builtins.open", guarded):
            manifest = hp.collect(str(self.host.root))
        self.assertIsNone(manifest["smbios"]["system_uuid"])
        self.assertEqual(self.reasons(manifest, "smbios.system_uuid"), ["permission denied"])

    def test_link_out_of_the_sysroot_is_refused(self):
        outside = HostTree(self.work / "outside")
        outside.write("sys_vendor", "Another Machine")
        self.host.remove("sys/devices/virtual/dmi/id")
        self.host.link("sys/devices/virtual/dmi/id", "../outside")
        manifest = self.dump()
        self.assertIsNone(manifest["smbios"]["system_manufacturer"])
        self.assertEqual(self.reasons(manifest, "smbios.system_manufacturer"), ["link leads outside the source tree"])

    @unittest.skipUnless(os.name == "posix", "Windows has no POSIX file modes")
    def test_output_mode_is_0600_even_when_replacing_a_public_file(self):
        self.manifest_file.write_text("old")
        self.manifest_file.chmod(0o644)
        self.dump()
        self.assertEqual(stat.S_IMODE(self.manifest_file.stat().st_mode), 0o600)

    def test_output_is_private_before_any_data_is_written(self):
        created = []
        real = tempfile.mkstemp

        def record(*args, **kwargs):
            handle, path = real(*args, **kwargs)
            created.append((os.fstat(handle).st_size, Path(path).parent))
            return handle, path

        with mock.patch("tempfile.mkstemp", record), mock.patch("os.chmod") as chmod:
            self.dump()
        self.assertEqual(created, [(0, self.work)])
        self.assertEqual(chmod.call_args[0][1], 0o600)
        self.assertEqual(sorted(p.name for p in self.work.iterdir()), ["host", "manifest.json", "tools"])

    def test_bad_arguments_and_unwritable_output_exit_2(self):
        for args in ([], ["dump"], ["dump", "--output", self.manifest_file, "--sysroot", self.work / "none"],
                     ["dump", "--output", self.manifest_file, "--sysroot", self.host.root, "--tools-dir", "none"],
                     ["dump", "--output", self.work / "none" / "x", "--sysroot", self.host.root],
                     ["dump", "--output", self.work, "--sysroot", self.host.root],
                     ["validate", self.work / "none"], ["validate", self.work], ["env", self.manifest_file]):
            with self.subTest(args):
                self.assertEqual(call(*args)[:2], (2, ""))
        self.assertEqual(sorted(p.name for p in self.work.iterdir()), ["host", "tools"])


class TopologyTests(HostCase):
    def test_hybrid_cpu_has_mixed_thread_counts(self):
        self.host.remove("sys/devices/system/cpu")
        self.host.cpus(["0-1", "0-1", "2-3", "2-3", "4", "5"])
        cpu = self.dump()["cpu"]
        self.assertEqual((cpu["physical_cores"], cpu["logical_cpus"], cpu["threads_per_core"]), (4, 6, 2))
        self.assertFalse(cpu["threads_per_core_uniform"])
        self.assertValid(self.dump())

    def test_offline_cpus_are_reported(self):
        self.host.remove("sys/devices/system/cpu/cpu11")
        manifest = self.dump()
        self.assertEqual(manifest["cpu"]["logical_cpus"], 11)
        self.assertEqual(self.reasons(manifest, "cpu.logical_cpus"), [
            "12 CPUs present, 11 online; counts cover online CPUs", "lists 12 processors; kept 11 from the topology"])

    def test_cpuinfo_supplies_the_topology_when_sysfs_does_not(self):
        self.host.remove("sys/devices/system/cpu")
        cpu = self.dump()["cpu"]
        self.assertEqual((cpu["physical_cores"], cpu["threads_per_core"], cpu["logical_cpus"]), (6, 2, 12))

    def test_kernel_placeholder_and_zero_frequency_become_null(self):
        self.host.cpus(["0"], brand="unknown")
        self.host.remove("sys/devices/system/cpu/cpu0/cpufreq")
        self.host.write("sys/devices/system/cpu/cpu0/acpi_cppc/nominal_freq", "0")
        manifest = self.dump()
        self.assertIsNone(manifest["cpu"]["brand"])
        self.assertIsNone(manifest["cpu"]["nominal_frequency_khz"])
        self.assertEqual(self.reasons(manifest, "cpu.nominal_frequency_khz"), ["not found; implausible frequency"])
        self.host.write("sys/devices/system/cpu/cpu0/acpi_cppc/nominal_freq", "3700")
        self.assertEqual(self.dump()["cpu"]["nominal_frequency_khz"], 3700000)


class NicTests(HostCase):
    NET = "sys/devices/pci0000:00/0000:00:1f.6/net/enp0s31f6"

    def test_bridge_resolves_to_its_only_hardware_port(self):
        self.host.mkdir("sys/class/net/br0/lower_enp0s31f6")
        self.host.mkdir("sys/class/net/br0/lower_vnet0")
        self.host.mkdir("sys/class/net/vnet0")
        self.host.route("br0")
        nic = self.dump()["nic"]
        self.assertEqual((nic["interface"], nic["selected_by"]), ("enp0s31f6", "default_route"))

    def test_no_default_route(self):
        self.host.remove("proc/net/route")
        self.assertEqual(self.dump()["nic"]["selected_by"], "only_physical_interface")
        self.host.mkdir("sys/class/net/eth1/device")  # now there are two candidates
        manifest = self.dump()
        self.assertEqual(set(manifest["nic"].values()), {None})
        self.assertEqual(self.reasons(manifest, "nic"),
                         ["no default route over a single hardware interface, and 2 to choose from"])

    def test_changed_mac_is_not_reported_as_permanent(self):
        self.host.write(self.NET + "/addr_assign_type", "3")
        nic = self.dump()["nic"]
        self.assertEqual((nic["permanent_mac"], nic["oui"]), (None, None))
        self.assertNotIn(MAC, self.manifest_file.read_text("utf-8"))

    def test_locally_administered_mac_has_no_oui(self):
        self.host.write(self.NET + "/address", "52:54:00:00:00:01")
        manifest = self.dump()
        self.assertIsNone(manifest["nic"]["oui"])
        self.assertValid(manifest)

    def test_nic_behind_a_usb_controller_has_no_pci_identity(self):
        self.host.pci("pci0000:00/0000:00:15.0", "0c0330", "8086:a36d")
        self.host.mkdir("sys/devices/pci0000:00/0000:00:15.0/usb1/1-1")
        self.host.link("sys/class/net/usb0/device", "sys/devices/pci0000:00/0000:00:15.0/usb1/1-1")
        self.host.route("usb0")
        manifest = self.dump()
        self.assertIsNone(manifest["nic"]["pci"])
        self.assertEqual(self.reasons(manifest, "nic.pci"), ["attached through a PCI device of another class"])


class DiskTests(HostCase):
    def test_root_on_lvm_and_on_anonymous_btrfs_device(self):
        self.host.write("sys/block/dm-0/dev", "253:0")
        self.host.write("sys/block/dm-0/dm/name", "vg-root")
        self.host.mkdir("sys/block/dm-0/slaves/sda")
        for number, kind in (("253:0", "ext4"), ("0:25", "btrfs")):
            with self.subTest(kind):
                self.host.root_filesystem(number, "/dev/mapper/vg-root", kind)
                disks = self.dump()["disks"]
                self.assertEqual([(d["name"], d["primary"]) for d in disks], [("sda", True), ("nvme0n1", False)])

    def test_nfs_or_zfs_root_is_not_mistaken_for_a_local_disk(self):
        for source, kind in (("server:/export/sda", "nfs4"), ("tank/sda", "zfs")):
            with self.subTest(kind):
                self.host.root_filesystem("0:50", source, kind)
                manifest = self.dump(tools=False)
                self.assertEqual([disk["primary"] for disk in manifest["disks"]], [None, None])

    def test_bus_falls_back_to_lsblk_and_then_to_the_scsi_layer(self):
        self.host.write("sys/block/sdb/device/model", "Example SAN LUN")
        self.host.write("sys/block/sdc/device/model", "Example SAN LUN")
        self.tools.write(hp.LSBLK, json.dumps({"blockdevices": [
            {"name": "sdb", "tran": "fc"}, {"name": "sdc", "tran": "carrier pigeon"}]}))
        manifest = self.dump()
        self.assertEqual({d["name"]: d["bus"] for d in manifest["disks"]},
                         {"nvme0n1": "nvme", "sda": "ata", "sdb": "fc", "sdc": "scsi"})
        self.assertValid(manifest)

    def test_root_on_raid_has_no_single_primary_disk(self):
        self.host.write("sys/block/md0/dev", "9:0")
        self.host.mkdir("sys/block/md0/slaves/sda")
        self.host.mkdir("sys/block/md0/slaves/nvme0n1p2")
        self.host.root_filesystem("9:0", "/dev/md0")
        manifest = self.dump(tools=False)
        self.assertEqual([disk["primary"] for disk in manifest["disks"]], [None, None])
        self.assertEqual(self.reasons(manifest, "disks"), ["the filesystem at / spans 2 disks; --tools-dir not given"])

    def test_nvme_multipath_finds_the_controller_through_the_subsystem(self):
        subsystem = "sys/devices/virtual/nvme-subsystem/nvme-subsys0"
        self.host.write(subsystem + "/model", "Example NVMe SSD")
        self.host.write(subsystem + "/serial", SERIALS[3])
        self.host.link(subsystem + "/nvme0", "sys/devices/pci0000:00/0000:00:1d.0/0000:03:00.0/nvme/nvme0")
        self.host.write(subsystem + "/nvme1n1/size", "1000")
        self.host.link(subsystem + "/nvme1n1/device", subsystem)
        self.host.link("sys/block/nvme1n1", subsystem + "/nvme1n1")
        disk = next(d for d in self.dump()["disks"] if d["name"] == "nvme1n1")
        self.assertEqual(disk["pci"]["address"], "0000:03:00.0")

    def test_saved_tool_output_fills_what_sysfs_lacks(self):
        for rel in ("sys/block", "sys/bus", "proc/self/mountinfo"):
            self.host.remove(rel)
        manifest = self.dump()
        self.assertEqual([(d["name"], d["primary"], d["serial"], d["wwid"], d["bus"]) for d in manifest["disks"]], [
            ("nvme0n1", True, SERIALS[3], "eui.0000000000000001", "nvme"),
            ("sda", False, SERIALS[4], "naa.5000000000000001", "ata")])
        self.assertEqual(manifest["controllers"]["gpu"][0]["device"], "0x3e92")
        self.assertIsNone(manifest["controllers"]["gpu"][0]["subsystem_vendor"])
        self.assertValid(manifest)

    def test_damaged_tool_output_is_ignored_with_a_warning(self):
        self.tools.write(hp.LSPCI, LSPCI.replace("8086:3e92", "10de:2204"))
        self.tools.write(hp.LSBLK, "[" * 100000)
        self.tools.write(hp.TPM_GETCAP, "ERROR: could not open TCTI")
        self.tools.write(hp.EK_CERT, EK_CERT[:200])
        manifest = self.dump()
        self.assertValid(manifest)
        self.assertEqual(manifest["controllers"]["gpu"][0]["device"], "0x3e92")
        self.assertEqual(self.reasons(manifest, "controllers.gpu.0.description"),
                         ["lists other IDs at this address; ignored"])
        self.assertEqual(self.reasons(manifest, "tpm.model"), ["TPM2_PT_VENDOR_STRING_1 not listed"])
        self.assertEqual(self.reasons(manifest, "tpm.ek_certificate"), ["unexpected format"])


class TpmTests(HostCase):
    def test_tpm_1_2_caps(self):
        self.host.remove("sys/class/tpm/tpm0/tpm_version_major")
        self.host.write("sys/class/tpm/tpm0/device/caps",
                        "Manufacturer: 0x53544d20\nTCG version: 1.2\nFirmware version: 8.16")
        tpm = self.dump(tools=False)["tpm"]
        self.assertEqual((tpm["version"], tpm["manufacturer"], tpm["firmware"]), ("1.2", "STM", "8.16"))

    def test_no_tpm(self):
        self.host.remove("sys/class/tpm/tpm0")
        manifest = self.dump(tools=False)
        self.assertIs(manifest["tpm"]["present"], False)
        self.assertValid(manifest)

    def test_pem_certificate_has_the_same_fingerprint(self):
        pem = b"-----BEGIN CERTIFICATE-----\n%s-----END CERTIFICATE-----\n" % base64.encodebytes(EK_CERT)
        self.tools.write(hp.EK_CERT, pem)
        self.assertEqual(self.dump()["tpm"]["ek_certificate"]["sha256"], EK_FINGERPRINT)


class PrivacyTests(HostCase):
    SECRETS = SERIALS + (UUID, MAC, "EXAMPLE-TAG-0001", "eui.0000000000000001", "naa.5000000000000001")

    def test_no_identifier_reaches_stderr_or_the_report(self):
        self.dump()
        manifest = json.loads(self.manifest_file.read_text("utf-8"))
        manifest["smbios"]["system_serial"] += "\n"
        self.manifest_file.write_text(json.dumps(manifest))
        outputs = [self.stderr]
        outputs += call("validate", self.manifest_file)[1:] + call("validate", "--json", self.manifest_file)[1:]
        outputs += call("env", self.manifest_file, "--map", EXAMPLE_MAP)[1:]
        for secret in self.SECRETS:
            self.assertNotIn(secret, "".join(outputs))

    def test_hash_and_redact_leave_no_raw_identifier(self):
        for mode in ("hash", "redact"):
            with self.subTest(mode):
                manifest = self.dump("--identifiers", mode)
                self.assertValid(manifest)
                content = self.manifest_file.read_text("utf-8") + self.stderr
                for secret in self.SECRETS + (EK_FINGERPRINT,):
                    self.assertNotIn(secret, content)
                self.assertEqual(manifest["nic"]["oui"], "00:00:5e")
        self.assertEqual(manifest["smbios"]["system_uuid"], {"redacted": True})

    def test_hash_can_be_reproduced(self):
        import hashlib
        manifest = self.dump("--identifiers", "hash")
        expected = hashlib.sha256(b"disks.serial=" + SERIALS[3].encode()).hexdigest()
        self.assertEqual(manifest["disks"][0]["serial"], {"sha256": expected})

    def test_interface_named_after_its_mac_is_an_identifier(self):
        self.host.write(NicTests.NET + "/addr_assign_type", "3")  # forces a warning about this path
        for prefix in ("enx", "wlx"):
            with self.subTest(prefix):
                name = prefix + MAC.replace(":", "")
                self.host.link("sys/class/net/" + name, NicTests.NET)
                self.host.route(name)
                manifest = self.dump("--identifiers", "hash")
                self.assertEqual(list(manifest["nic"]["interface"]), ["sha256"])
                self.assertValid(manifest)
                self.assertNotIn(name, self.manifest_file.read_text("utf-8") + self.stderr)
                manifest["nic"]["interface"] = name
                self.assertIn("identifier_mode", [f["code"] for f in hp.validate_manifest(manifest).findings])


class ManifestCase(unittest.TestCase):
    """Starts from one valid manifest that is collected once."""

    @classmethod
    def setUpClass(cls):
        directory = tempfile.TemporaryDirectory()
        cls.addClassCleanup(directory.cleanup)
        cls.work = Path(directory.name)
        cls.base = hp.collect(str(build_host(cls.work / "host").root), str(build_tools(cls.work / "tools").root))

    def edited(self, changes):
        """Apply {path: value} and recompute the digest, so only the content is wrong."""
        manifest = copy.deepcopy(self.base)
        for path, value in changes.items():
            put(manifest, path, value)
        manifest["meta"]["content_digest"] = hp.content_digest(manifest)
        return manifest

    def save(self, manifest, name="manifest.json"):
        path = self.work / name
        path.write_bytes(manifest if isinstance(manifest, bytes) else json.dumps(manifest).encode())
        return path

    def errors(self, manifest):
        return {(f["path"], f["code"]) for f in hp.validate_manifest(manifest).findings if f["severity"] == "error"}

    def without_table(self, signature):
        return [table for table in self.base["acpi"]["tables"] if table["signature"] != signature]


AMD_HOST = {
    "cpu.vendor": "AuthenticAMD", "cpu.brand": "AMD Ryzen 7 5800X 8-Core Processor",
    "tpm.manufacturer": "AMD", "tpm.manufacturer_id": "0x414d4400",
    "tpm.ek_certificate.manufacturer_id": "0x414d4400",
}


class ValidateTests(ManifestCase):
    def test_conflicting_values_are_rejected(self):
        other_serial = "nvme.144d-%s-%s-00000001" % (b"OTHER".hex(), b"Example".hex())
        cases = [
            ({"cpu.logical_cpus": 10}, "cpu.logical_cpus", "cpu_topology"),
            ({"cpu.threads_per_core_uniform": False}, "cpu.logical_cpus", "cpu_topology"),
            ({"cpu.sockets": 7}, "cpu.sockets", "cpu_topology"),
            ({"cpu.brand": "AMD Ryzen 7 5800X"}, "cpu.brand", "cpu_vendor_conflict"),
            (dict(AMD_HOST, **{"smbios.system_manufacturer": "Intel Corporation"}),
             "smbios.system_manufacturer", "cpu_smbios_conflict"),
            (dict(AMD_HOST, **{"smbios.board_manufacturer": "Apple Inc."}),
             "smbios.board_manufacturer", "cpu_smbios_conflict"),
            ({"smbios.system_manufacturer": "Advanced Micro Devices, Inc."},
             "smbios.system_manufacturer", "cpu_smbios_conflict"),
            ({"acpi.iommu_table_present": False}, "acpi.iommu_table_present", "acpi_iommu_conflict"),
            ({"acpi.tables": self.without_table("DMAR"), "acpi.present.DMAR": False,
              "acpi.iommu_table_present": False}, "acpi.iommu_units", "acpi_iommu_conflict"),
            (AMD_HOST, "acpi.tables", "acpi_iommu_conflict"),  # still has the Intel DMAR table
            ({"acpi.present.WAET": True}, "acpi.present.WAET", "acpi_table_conflict"),
            ({"acpi.present.DMAR": False}, "acpi.present.DMAR", "acpi_table_conflict"),
            ({"acpi.tables": None}, "acpi", "acpi_table_conflict"),
            ({"acpi.oem_id": "OTHER"}, "acpi.oem_id", "acpi_table_conflict"),
            ({"nic.oui": "00:00:5f"}, "nic.oui", "nic_oui_conflict"),
            ({"nic.permanent_mac": None}, "nic.oui", "nic_oui_conflict"),
            ({"nic.permanent_mac": "01:00:5e:00:53:01", "nic.oui": "01:00:5e"}, "nic.permanent_mac", "nic_mac"),
            ({"nic.permanent_mac": "00:1b:21:00:00:01", "nic.oui": "00:1b:21", "nic.pci.vendor": "0x10ec"},
             "nic.oui", "nic_oui_conflict"),
            ({"nic.pci.class": "0x010802"}, "nic.pci.class", "nic_pci_conflict"),
            ({"tpm.manufacturer": "IFX"}, "tpm.manufacturer", "tpm_conflict"),
            ({"tpm.present": False}, "tpm.present", "tpm_conflict"),
            ({"tpm.ek_certificate.manufacturer_id": "0x49465800"},
             "tpm.ek_certificate.manufacturer_id", "tpm_ek_conflict"),
            (dict(AMD_HOST, **{"tpm.manufacturer": "INTC", "tpm.manufacturer_id": "0x494e5443"}),
             "tpm.manufacturer", "tpm_cpu_conflict"),
            ({"disks.1.primary": True}, "disks", "disk_conflict"),
            ({"disks.0.bus": "ata"}, "disks.0.bus", "disk_conflict"),
            ({"disks.1.bus": "nvme"}, "disks.1.bus", "disk_conflict"),
            ({"disks.0.wwid": other_serial}, "disks.0.wwid", "disk_conflict"),
            ({"disks.1.wwid": "t10.ATA Example OTHER"}, "disks.1.wwid", "disk_conflict"),
            ({"disks.1.wwid": "eui.0000000000000001"}, "disks", "disk_conflict"),
            ({"disks.1.name": "nvme0n1", "disks.1.bus": "nvme"}, "disks", "disk_conflict"),
            ({"disks.0.pci.class": "0x020000"}, "disks.0.pci.class", "disk_conflict"),
            ({"meta.identifiers": "hash"}, "smbios.system_serial", "identifier_mode"),
        ]
        for changes, path, code in cases:
            with self.subTest(code=code, changes=sorted(changes)):
                self.assertIn((path, code), self.errors(self.edited(changes)))

    def test_unusual_but_real_hosts_are_accepted(self):
        amd_tables = self.without_table("DMAR") + [
            dict(self.base["acpi"]["tables"][0], name="IVRS", signature="IVRS")]
        matching = "nvme.144d-%s-%s-00000001" % (SERIALS[3].encode().hex(), b"Example NVMe SSD".hex())
        cases = {
            "hybrid CPU": {"cpu.physical_cores": 12, "cpu.logical_cpus": 20, "cpu.threads_per_core_uniform": False},
            "AMD host": dict(AMD_HOST, **{
                "acpi.tables": amd_tables, "acpi.present.DMAR": False, "acpi.present.IVRS": True,
                "acpi.iommu_units": ["ivhd0"]}),
            "Intel board with a Realtek chip": {
                "nic.permanent_mac": "00:1c:c0:00:00:01", "nic.oui": "00:1c:c0", "nic.pci.vendor": "0x10ec",
                "smbios.board_manufacturer": "Intel Corporation"},
            "board maker's OUI": {"nic.permanent_mac": "d8:cb:8a:00:00:01", "nic.oui": "d8:cb:8a"},
            "WWID built from the serial": {"disks.0.wwid": matching},
            "same disk on two paths": {
                "disks.0": dict(self.base["disks"][1], name="sdb"), "disks.1.primary": None},
            "unknown disks": {"disks": None},
        }
        for name, changes in cases.items():
            with self.subTest(name):
                self.assertEqual(self.errors(self.edited(changes)), set())

    def test_firmware_placeholders_only_warn(self):
        report = hp.validate_manifest(self.edited({
            "smbios.system_manufacturer": "To Be Filled By O.E.M.", "smbios.system_serial": "Default string",
            "smbios.bios_date": "2024-03-15"}))
        self.assertTrue(report.valid)
        self.assertEqual([(f["path"], f["code"]) for f in report.findings], [
            ("smbios.system_manufacturer", "placeholder"), ("smbios.system_serial", "placeholder"),
            ("smbios.bios_date", "bios_date")])

    def test_shape_errors(self):
        for path, value, code in (
                ("cpu.brand", None, "required"), ("cpu.brand", "", "value"), ("cpu.brand", "  ", "value"),
                ("cpu.brand", 7, "value"), ("cpu.brand", "a\nb", "value"), ("cpu.brand", "a\u0000b", "value"),
                ("smbios.system_product", "", "value"), ("cpu.logical_cpus", True, "value"),
                ("cpu.logical_cpus", 12.0, "value"), ("cpu.model", 256, "value"), ("cpu.stepping", -1, "value"),
                ("cpu.nominal_frequency_khz", 3700, "value"), ("cpu", None, "required"), ("cpu", [], "type"),
                ("disks", {}, "type"), ("disks.0", None, "required"), ("disks.0.bus", "floppy", "value"),
                ("cpu.colour", "red", "unknown"), ("schema_version", 2, "value"),
                ("smbios.system_uuid", "ffffffff-ffff-ffff-ffff-ffffffffffff", "value"),
                ("smbios.system_uuid", UUID.upper(), "value"), ("smbios.system_serial", {"sha256": "x"}, "value"),
                ("nic.permanent_mac", "00-00-5E-00-53-01", "value"), ("nic.pci.vendor", "8086", "value"),
                ("tpm.ek_certificate.sha256", "abc", "value"), ("meta.content_digest", "md5:0", "value")):
            with self.subTest(path=path, value=value):
                manifest = copy.deepcopy(self.base)
                put(manifest, path, value)
                self.assertIn((path, code), self.errors(manifest))
        manifest = copy.deepcopy(self.base)
        del manifest["cpu"]["family"]
        self.assertEqual(self.errors(manifest), {("cpu.family", "missing")})
        manifest = dict(self.base, **{"x\nvalid: 0 errors": 1, "\ud800": 1})
        code, out, _ = call("validate", self.save(manifest))
        self.assertEqual((code, len(out.splitlines())), (1, 3), out)
        for document in ([], "text", 1, None, {}):
            with self.subTest(document):
                self.assertTrue(self.errors(document))

    def test_tampering_breaks_the_digest(self):
        for path, value in (("smbios.system_product", "Example Desktop 2"), ("meta.warnings", []),
                            ("disks.1.size_bytes", 1)):
            with self.subTest(path):
                manifest = copy.deepcopy(self.base)
                put(manifest, path, value)
                self.assertEqual(self.errors(manifest), {("meta.content_digest", "digest_mismatch")})
                self.assertEqual(call("validate", self.save(manifest))[0], 1)

    def test_malformed_json_is_an_invalid_manifest(self):
        good = json.dumps(self.base).encode()
        for name, content in (("empty", b""), ("truncated", good[:-5]), ("trailing", good + b"x"),
                              ("not UTF-8", b'{"a": "\xff"}'), ("NaN", b'{"a": NaN}'),
                              ("duplicate key", b'{"cpu": 1, ' + good[1:]), ("deep", b"[" * 200000)):
            with self.subTest(name):
                code, out, _ = call("validate", "--json", self.save(content))
                self.assertEqual(code, 1)
                self.assertEqual(json.loads(out)["findings"][0]["code"], "malformed_json")

    def test_json_report(self):
        code, out, _ = call("validate", self.save(self.edited({"cpu.logical_cpus": 10})), "--json")
        self.assertEqual(code, 1)
        self.assertEqual(json.loads(out), {"valid": False, "errors": 1, "warnings": 0, "findings": [{
            "severity": "error", "path": "cpu.logical_cpus", "code": "cpu_topology",
            "message": "10 logical CPUs, but 6 cores x 2 threads"}]})
        code, out, _ = call("validate", self.save(self.base), "--json")
        self.assertEqual((code, json.loads(out)["valid"]), (0, True))


class EnvTests(ManifestCase):
    def env(self, mapping, manifest=None):
        content = mapping if isinstance(mapping, bytes) else json.dumps(mapping).encode()
        return call("env", self.save(manifest or self.base), "--map", self.save(content, "map.json"))

    def test_values_and_transforms(self):
        code, out, err = self.env({
            "cpu.brand": "BRAND", "cpu.model": {"name": "MODEL", "transform": "hex"}, "cpu.stepping": "STEPPING",
            "cpu.vendor": {"name": "UP", "transform": "upper"}, "nic.pci.address": {"name": "LOW", "transform": "lower"},
            "acpi.present.DMAR": "HAS_DMAR", "disks.0.model": "DISK", "smbios.board_version": {"name": "REV"}})
        self.assertEqual((code, err), (0, ""))
        self.assertEqual(out.splitlines(), [
            "BRAND='%s'" % BRAND, "MODEL=0x9e", "STEPPING=10", "UP=GENUINEINTEL", "LOW=0000:00:1f.6",
            "HAS_DMAR=true", "DISK='Example NVMe SSD'", "REV='Rev 1.xx'"])

    def test_bad_mappings_exit_2_without_output(self):
        for mapping in (b"", b"[]", b"{}", b"{", b'{"cpu.brand": "A", "cpu.brand": "B"}', {"cpu.brand": None},
                        {"cpu.brand": 5}, {"cpu.brand": {}}, {"cpu.brand": {"name": "A", "extra": 1}},
                        {"cpu.brand": {"name": "A", "transform": "rot13"}},
                        {"cpu.brand": {"name": "A", "transform": ["upper"]}},
                        {"cpu.brand": ""}, {"cpu.brand": "1A"}, {"cpu.brand": "A-B"}, {"cpu.brand": "A B"},
                        {"cpu.brand": "A\n"}, {"cpu.brand": "A;id"}, {"cpu.brand": "A=1"}, {"cpu.brand": "\u00c9"},
                        {"cpu.brand": "PATH"}, {"cpu.brand": "LD_PRELOAD"}, {"cpu.brand": "BASH_ENV"},
                        {"cpu.brand": "IFS"}, {"cpu.brand": "_hwprofile_map"}, {"cpu.brand": "HWPROFILE_PYTHON"},
                        {"cpu.brand": "A", "cpu.vendor": "A"}):
            with self.subTest(mapping):
                self.assertEqual(self.env(mapping)[:2], (2, ""))
        self.assertEqual(call("env", self.save(self.base), "--map", self.work / "none.json")[:2], (2, ""))

    def test_unavailable_values_exit_1_without_output(self):
        base = self.edited({"smbios.system_serial": None, "smbios.board_serial": None})
        for path, transform in (("cpu.nope", None), ("nope", None), ("", None), ("cpu", None), ("disks", None),
                                ("disks.9.model", None), ("disks.-1.model", None), ("disks.\u00b2.model", None),
                                ("cpu.brand.x", None), ("smbios.system_serial", None), ("cpu.brand", "hex"),
                                ("cpu.model", "upper"), ("acpi.present.DMAR", "hex")):
            with self.subTest(path):
                target = {"name": "B", "transform": transform} if transform else "B"
                code, out, err = self.env({"cpu.vendor": "A", path: target}, base)
                self.assertEqual((code, out), (1, ""))
                self.assertIn("nothing exported", err)

    def test_invalid_manifest_exports_nothing(self):
        tampered = copy.deepcopy(self.base)
        tampered["smbios"]["system_product"] = "Other"
        self.assertEqual(self.env({"cpu.vendor": "A"}, tampered)[:2], (1, ""))
        self.assertEqual(self.env({"cpu.vendor": "A"}, self.edited({"cpu.brand": "a\nB=1"}))[:2], (1, ""))

    def test_line_breaks_and_nul_are_refused_even_without_validation(self):
        for value in ("a\nb", "a\rb", "a\0b", "a\u2028b", "\ud800"):
            with self.subTest(repr(value)), self.assertRaises(hp.ExportError):
                hp.shell_assignment("A", value)


def find_bash():
    """Bash that can run the helper. System32\\bash.exe is the WSL launcher, not a shell for this tree."""
    candidates = [os.environ.get("HWPROFILE_TEST_BASH"), shutil.which("bash"), r"C:\Program Files\Git\bin\bash.exe"]
    for bash in candidates:
        if bash and "system32" not in bash.lower() and os.path.exists(bash):
            probe = subprocess.run([bash, "-c", "[[ ${BASH_VERSINFO[0]}${BASH_VERSINFO[1]} -ge 44 ]]"])
            if probe.returncode == 0:
                return bash
    return None


BASH = find_bash()


@unittest.skipUnless(BASH, "needs Bash 4.4+")
class ShellCase(ManifestCase):
    """Runs Bash scripts next to good.json, bad.json (wrong digest) and map.json."""

    HOSTILE = "It's $(touch pwned) `touch pwned`; touch pwned & \"x\" \\ * ~ ${HOME} !! \u00e9"

    @classmethod
    def setUpClass(cls):
        super().setUpClass()
        cls.manifest = cls.work / "good.json"
        cls.manifest.write_text(json.dumps(cls.base))
        tampered = dict(cls.base, schema_version=1, smbios=dict(cls.base["smbios"], system_product="Other"))
        (cls.work / "bad.json").write_text(json.dumps(tampered))
        (cls.work / "map.json").write_text(json.dumps({"cpu.brand": "MY_BRAND", "smbios.system_serial": "MY_SERIAL"}))

    def bash(self, script, *args, **variables):
        environment = dict(os.environ, HWPROFILE_PYTHON=sys.executable.replace("\\", "/"),
                           LIB=(ROOT / "lib" / "hardware-profile.sh").as_posix(), **variables)
        environment.pop("HWPROFILE_MAP", None)
        result = subprocess.run([BASH, "--noprofile", "--norc", "-c", script, "test"] + list(args),
                                cwd=self.work, env=environment, capture_output=True)
        return result.returncode, result.stdout.decode("utf-8"), result.stderr.decode("utf-8", "replace")


class ShellTests(ShellCase):
    def test_hostile_values_survive_eval_unchanged(self):
        self.save(self.edited({"smbios.system_product": self.HOSTILE}), "hostile.json")
        self.save(json.dumps({"smbios.system_product": "PRODUCT"}).encode(), "product.json")
        code, out, err = self.bash('. "$LIB"; hwprofile_export env.sh hostile.json product.json || exit\n'
                                   'printf "%s\\n" "$PRODUCT"; unset PRODUCT; . ./env.sh; printf "%s" "$PRODUCT"')
        self.assertEqual((code, out, err), (0, self.HOSTILE + "\n" + self.HOSTILE, ""))
        self.assertFalse((self.work / "pwned").exists())

    def test_export_in_a_strict_script(self):
        code, out, err = self.bash("""
            set -euo pipefail
            before=$(set +o; shopt)
            . "$LIB"; . "$LIB"
            [[ $before == "$(set +o; shopt)" ]] || echo 'options changed by sourcing'
            hwprofile_export strict.env good.json
            [[ $before == "$(set +o; shopt)" ]] || echo 'options changed by export'
            "$HWPROFILE_PYTHON" -c 'import os; print(os.environ["CPUID_BRAND"])' | tr -d '\\r'
            hwprofile_validate_env good.json --expect CPUID_MODEL=0x9e --expect "CPUID_BRAND=$CPUID_BRAND"
            HWPROFILE_MAP=map.json hwprofile_export - good.json
            hwprofile_validate_env good.json --expect "MY_BRAND=$CPUID_BRAND"
            echo done""")
        self.assertEqual((code, out, err), (0, BRAND + "\ndone\n", ""))
        self.assertIn("SMBIOS_SYS_MANUFACTURER='Example Computer Co.'\n", (self.work / "strict.env").read_text())
        self.assertEqual([p.name for p in self.work.glob("strict.env*")], ["strict.env"])
        if os.name == "posix":
            self.assertEqual(stat.S_IMODE((self.work / "strict.env").stat().st_mode), 0o600)

    def test_failed_export_changes_nothing(self):
        script = """
            . "$LIB"
            CPUID_BRAND=old
            try() { hwprofile_export "$@"; echo "$? $CPUID_BRAND ${CPUID_VENDOR-unset}"; }
            try failed.env bad.json
            try failed.env missing.json
            try failed.env good.json missing.json
            try no/such/dir/failed.env good.json
            try . good.json
            try failed.env
            readonly CPUID_VENDOR
            try failed.env good.json
            HWPROFILE_PYTHON=/no/such/python try failed.env good.json"""
        code, out, err = self.bash(script)
        self.assertEqual(out.splitlines(), ["%d old unset" % n for n in (1, 2, 2, 2, 2, 2, 2, 2)], err)
        self.assertEqual(list(self.work.glob("failed.env*")), [])

    def test_validate_env_reports_every_mismatch(self):
        script = """
            . "$LIB"
            hwprofile_export - good.json map.json || exit
            check() { hwprofile_validate_env good.json "$@"; echo $?; }
            check --expect "MY_BRAND=$MY_BRAND" --expect "MY_SERIAL=$MY_SERIAL"
            check --expect MY_BRAND=WRONG-1 --expect MY_SERIAL=WRONG-1
            MY_BRAND=WRONG-2
            check --expect "MY_BRAND=$1"
            check --expect "MY_BRAND=$MY_BRAND"
            unset MY_BRAND
            check --expect "MY_BRAND=$1"
            check --expect OTHER=1
            check --map "$2" --expect "CPUID_BRAND=$1"
            check; check --expect; check --expect NOVALUE; check --expect 1X=1; check --other x
            hwprofile_validate_env; echo $?
            hwprofile_validate_env bad.json --expect "MY_BRAND=$1"; echo $?"""
        code, out, err = self.bash(script, BRAND, EXAMPLE_MAP.as_posix())
        self.assertEqual(out.split(), "0 1 1 1 0 2 0 2 2 2 2 2 2 1".split(), err)
        self.assertIn("expected value of MY_BRAND", err)
        self.assertIn("expected value of MY_SERIAL", err)
        self.assertIn("current value of MY_BRAND", err)
        for value in (BRAND, SERIALS[0], "WRONG-1", "WRONG-2"):
            self.assertNotIn(value, err)

    def test_reject_override(self):
        code, out, err = self.bash("""
            . "$LIB"
            check() { hwprofile_reject_override "$@"; echo $?; }
            check X a a; check X a ''; check X a b; check X 'a*' abc; check X a""")
        self.assertEqual(out.split(), "0 0 1 1 2".split())
        self.assertIn("refusing to override X", err)

    def test_tracing_does_not_print_values(self):
        code, out, err = self.bash("""
            . "$LIB"
            set -x
            hwprofile_export - good.json map.json
            [[ $- == *x* ]] && : still tracing""")
        self.assertEqual(code, 0)
        self.assertIn("still tracing", err)
        self.assertNotIn(SERIALS[0], err)


class LoaderTests(ShellCase):
    """hwprofile_apply_env, hwprofile_resolve_from_env, hwprofile_strict_check."""

    MAPPED = "MY_BRAND='%s'\nMY_SERIAL=%s\n" % (BRAND, SERIALS[0])
    OLD = "MY_BRAND='old file'\nMY_SERIAL='old file'\n"
    # shim NAME BODY replaces the program NAME, which BODY can run as "$REAL".
    # shimmed COMMAND... runs COMMAND with these replacements.
    SHIMS = """
        shim() {
            mkdir -p shims
            printf '#!%s\\nREAL=%q\\n%s\\n' "$BASH" "$(type -P "$1")" "$2" >"shims/$1"
            chmod +x "shims/$1"
        }
        shimmed() {
            local path=$PATH status
            PATH=$PWD/shims:$PATH; "$@"; status=$?; PATH=$path
            return "$status"
        }
    """

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        shared, self.work = self.work, Path(directory.name)
        for name in ("good.json", "bad.json", "map.json"):
            shutil.copy(shared / name, self.work)

    def files(self):
        """Every file that a script left behind, apart from the inputs."""
        found = {p.relative_to(self.work).as_posix() for p in self.work.rglob("*") if not p.is_dir()}
        return sorted(f for f in found - {"good.json", "bad.json", "map.json"} if not f.startswith("shims/"))

    def assertNoValue(self, text):
        for value in (BRAND, SERIALS[0]):
            self.assertNotIn(value, text)

    def test_apply_env_in_a_strict_script(self):
        code, out, err = self.bash("""
            set -euo pipefail
            . "$LIB"
            state() { set +o; shopt; trap -p; umask; }
            trap 'echo exit trap' EXIT; trap 'echo return trap' RETURN; trap : INT
            before=$(state)
            names=$(compgen -v)
            hwprofile_apply_env good.json map.json new/dir/out.env
            compgen -v | grep -vxF -e names -e BASH_REMATCH -e "$names"
            [[ $before == "$(state)" ]] || echo 'options, traps or umask changed'
            printenv MY_BRAND MY_SERIAL
            printenv _HWPROFILE_LAST_MAP && echo 'internal variable exported'
            printf '{"cpu.stepping": "STEPPING"}' >other.json
            hwprofile_apply_env good.json other.json new/dir/out.env
            printenv STEPPING
            trap - RETURN""")
        self.assertEqual((code, out, err), (
            0, "MY_BRAND\nMY_SERIAL\n%s\n%s\n10\nexit trap\n" % (BRAND, SERIALS[0]), ""))
        self.assertEqual(self.files(), ["new/dir/out.env", "other.json"])
        self.assertEqual((self.work / "new/dir/out.env").read_text(), "STEPPING=10\n")

    def test_apply_env_restricts_the_file_before_writing_and_then_renames_it(self):
        code, out, err = self.bash(self.SHIMS + """
            . "$LIB"
            shim chmod 'echo "chmod $2 size $(stat -c %s -- "$3")"; "$REAL" "$@"'
            shim mv 'cat -- "$3"; echo "mv to $4"; "$REAL" "$@"'
            printf old >out.env
            shimmed hwprofile_apply_env good.json map.json out.env""")
        self.assertEqual((code, out, err), (0, "chmod 600 size 0\n" + self.MAPPED + "mv to out.env\n", ""))
        self.assertEqual((self.work / "out.env").read_text(), self.MAPPED)

    def test_apply_env_file_and_new_directories_are_private(self):
        code, out, err = self.bash("""
            : >probe; chmod 640 probe; [[ $(stat -c %a probe) == 640 ]] || exit 99
            . "$LIB"
            printf old >public.env; chmod 666 public.env
            umask 0
            hwprofile_apply_env good.json map.json public.env || exit
            hwprofile_apply_env good.json map.json new/dir/out.env || exit
            stat -c %a public.env new/dir/out.env new/dir new""")
        if code == 99:
            self.skipTest("Bash sees no POSIX file modes here")
        self.assertEqual((code, out.split()), (0, ["600", "600", "755", "755"]), err)

    def test_failed_apply_env_changes_nothing(self):
        for name, content in (("broken.json", b"{"), ("list.json", b"[]"), ("reserved.json", b'{"cpu.brand": "PATH"}'),
                              ("absent.json", b'{"cpu.vendor": "MY_SERIAL", "cpu.nope": "MY_BRAND"}'),
                              ("old.env", self.OLD.encode())):
            self.save(content, name)
        before = self.files()
        code, out, err = self.bash(self.SHIMS + """
            . "$LIB"
            export MY_BRAND=old
            try() { hwprofile_apply_env "$@"; echo "$? $MY_BRAND ${MY_SERIAL-unset}"; }
            for out in old.env new/out.env -; do try bad.json map.json $out; done
            try broken.json map.json old.env
            try good.json absent.json old.env
            try missing.json map.json old.env
            for mapping in missing.json broken.json list.json reserved.json; do try good.json $mapping old.env; done
            HWPROFILE_PYTHON=/no/such/python try good.json map.json old.env
            try; try good.json map.json; try good.json map.json ''; try good.json map.json old.env more
            try good.json map.json old.env/below/a/file
            TMPDIR=$PWD/missing try good.json map.json -
            for program in mktemp chmod mv; do
                shim $program 'exit 1'; shimmed try good.json map.json old.env; rm shims/$program
            done
            mkdir spool; TMPDIR=$PWD/spool
            for program in mktemp rm cat; do
                shim $program 'exit 1'; shimmed try good.json map.json -; rm -f shims/$program spool/*
            done""")
        statuses = [1] * 5 + [2] * 18
        self.assertEqual(out.splitlines(), ["%d old unset" % n for n in statuses], err)
        self.assertEqual((self.files(), (self.work / "new").exists()), (before, False))
        self.assertEqual((self.work / "old.env").read_text(), self.OLD)
        self.assertNoValue(err)

    def test_apply_env_refuses_variables_that_would_alter_the_value(self):
        self.save(self.edited({"smbios.system_product": "x[$(touch pwned)]"}), "code.json")
        self.save(b'{"cpu.stepping": "FIRST", "smbios.system_product": "LAST"}', "code.map")
        code, out, err = self.bash("""
            . "$LIB"
            try() ( declare $1 LAST; hwprofile_apply_env code.json code.map $2; echo "$1 $? ${FIRST-unset}" )
            for flag in -r -i -l -u -n -a -A; do try $flag -; done
            try -i out.env
            declare -x LAST=exported; hwprofile_apply_env code.json code.map -; echo "-x $? $LAST" """)
        refused = ["%s 2 unset" % flag for flag in "-r -i -l -u -n -a -A -i".split()]
        self.assertEqual(out.splitlines(), refused + ["-x 0 x[$(touch pwned)]"], err)
        self.assertEqual(self.files(), ["code.json", "code.map"])

    def test_apply_env_replaces_only_regular_files(self):
        self.save(self.OLD.encode(), "target")
        code, out, err = self.bash("""
            . "$LIB"
            export MSYS=winsymlinks:sys # Git Bash copies the file otherwise
            ln -s target link; ln -s nowhere dangling; mkfifo fifo; mkdir directory; ln -s directory dirlink
            [[ -L link && -L dangling && -L dirlink && -p fifo ]] || exit 99
            for out in link dangling fifo directory dirlink new/; do
                hwprofile_apply_env good.json map.json $out; echo "$? ${MY_BRAND-unset}"
            done
            [[ -L link && -L dangling && -L dirlink && -p fifo && ! -e nowhere && ! -e new ]] && echo kept
            hwprofile_apply_env good.json map.json dirlink/out.env; echo "$? $MY_BRAND"
            cat directory/out.env; ls -A directory
            rm -rf link dangling fifo directory dirlink""")
        self.assertEqual((code, out), (0, "2 unset\n" * 6 + "kept\n0 %s\n%sout.env\n" % (BRAND, self.MAPPED)), err)
        self.assertEqual(err.count("refusing to replace"), 6, err)
        self.assertEqual((self.files(), (self.work / "target").read_text()), (["target"], self.OLD))

    def test_apply_env_dash_leaves_no_file(self):
        code, out, err = self.bash(self.SHIMS + """
            . "$LIB"
            mkdir spool; TMPDIR=$PWD/spool
            trap 'echo exit trap' EXIT; trap 'echo return trap' RETURN; trap 'echo int trap' INT
            before=$(trap -p)
            shim rm 'echo "unlink at size $(stat -c %s -- "$3")"; "$REAL" "$@"; ls -A spool'
            shimmed hwprofile_apply_env good.json map.json -; echo $?
            [[ $before == "$(trap -p)" ]] || echo traps changed
            printenv MY_BRAND MY_SERIAL
            ls -A spool
            trap - RETURN""")
        self.assertEqual((code, out, err), (
            0, "unlink at size 0\n0\n%s\n%s\nexit trap\n" % (BRAND, SERIALS[0]), ""))
        self.assertEqual(self.files(), [])

    def test_interrupted_apply_env_dash_leaves_no_file(self):
        for command in ("rm", "cat"):  # before and after the values are written
            with self.subTest(command):
                code, out, _ = self.bash(self.SHIMS + """
                    . "$LIB"
                    rm -rf shims; mkdir -p spool; TMPDIR=$PWD/spool
                    shim "$1" "\\"\\$REAL\\" \\"\\$@\\"; kill -TERM $$"
                    shimmed hwprofile_apply_env good.json map.json -
                    echo survived""", command)
                self.assertNotEqual(code, 0)
                self.assertEqual((out, self.files()), ("", []))

    def test_aliases_and_functions_of_the_caller_are_not_used(self):
        code, out, err = self.bash("""
            mkdir spool; TMPDIR=$PWD/spool
            programs=(mktemp chmod mv rm mkdir cat)
            shopt -s expand_aliases # as in an interactive shell, where sourcing expands aliases in functions
            for program in "${programs[@]}"; do alias "$program=echo alias"; done
            . "$LIB"
            unalias -a
            for program in "${programs[@]}"; do eval "$program() { echo function; }"; done
            hwprofile_apply_env good.json map.json new/out.env && printenv MY_BRAND && unset MY_BRAND
            hwprofile_apply_env good.json map.json - && printenv MY_BRAND""")
        self.assertEqual((code, out, err), (0, BRAND + "\n" + BRAND + "\n", ""))
        self.assertEqual(self.files(), ["new/out.env"])

    def test_hostile_values_are_only_data(self):
        values = [self.HOSTILE, "$(touch pwned)", "'; touch pwned; '", "\\'; touch pwned #", "x[$(touch pwned)]",
                  "-n a  b=c; touch pwned"]
        paths = ["smbios." + field for field in ("system_product", "system_version", "board_product",
                                                "board_version", "chassis_version", "bios_version")]
        names = ["V%d" % number for number in range(len(values))]
        self.save(self.edited(dict(zip(paths, values))), "hostile.json")
        self.save(json.dumps(dict(zip(paths, names))).encode(), "hostile.map")
        for out in ("out.env", "-"):
            with self.subTest(out):
                code, stdout, err = self.bash("""
                    . "$LIB"
                    hwprofile_apply_env hostile.json hostile.map "$1" || exit
                    hwprofile_strict_check hostile.json hostile.map "${@:2}" || exit
                    printenv "${@:2}" """, out, *names)
                self.assertEqual((code, stdout.splitlines(), err), (0, values, ""))
        code, stdout, err = self.bash('. ./out.env; for name; do printf "%s\\n" "${!name}"; done', *names)
        self.assertEqual((code, stdout.splitlines(), err), (0, values, ""))
        self.assertEqual(self.files(), ["hostile.json", "hostile.map", "out.env"])

    def test_resolve_from_env_does_nothing_without_a_manifest(self):
        code, out, err = self.bash("""
            set -eu
            . "$LIB"
            unset "${!STEALTHVM_@}"
            HWPROFILE_PYTHON=/no/such/python STEALTHVM_PREFIX=$PWD/prefix STEALTHVM_HW_PROFILE_MAP=/no/such/map
            names=$(compgen -v)
            hwprofile_resolve_from_env
            STEALTHVM_HW_PROFILE_JSON=
            hwprofile_resolve_from_env
            compgen -v | grep -vxF -e names -e "$names" """)
        self.assertEqual((code, out, err, self.files()), (0, "STEALTHVM_HW_PROFILE_JSON\n", "", []))

    def test_resolve_from_env_applies_the_manifest(self):
        (self.work / "root/templates").mkdir(parents=True)
        shutil.copy(self.work / "map.json", self.work / "root/templates/hardware-profile.map.json")
        self.save(b'{"cpu.stepping": "MY_BRAND"}', "other.map")
        code, out, err = self.bash("""
            set -euo pipefail
            . "$LIB"
            unset "${!STEALTHVM_@}"
            show() { printenv MY_BRAND; unset MY_BRAND; }
            STEALTHVM_HW_PROFILE_JSON=$PWD/good.json STEALTHVM_PREFIX=$PWD/prefix
            STEALTHVM_ROOT=$PWD/root;                                   hwprofile_resolve_from_env; show
            STEALTHVM_HW_PROFILE_MAP=other.map;                         hwprofile_resolve_from_env; show
            STEALTHVM_HW_PROFILE_MAP='' STEALTHVM_HW_PROFILE_ENV=my.env; hwprofile_resolve_from_env; show
            STEALTHVM_HW_PROFILE_ENV=-; cd root;                        hwprofile_resolve_from_env; show
            unset STEALTHVM_PREFIX STEALTHVM_HW_PROFILE_ENV
            hwprofile_apply_env() { echo "$3"; }
            hwprofile_resolve_from_env""")
        self.assertEqual((code, out.splitlines(), err), (
            0, [BRAND, "10", BRAND, BRAND, "/opt/stealthvm/hardware-profile.env"], ""))
        self.assertEqual(self.files(), [
            "my.env", "other.map", "prefix/hardware-profile.env", "root/templates/hardware-profile.map.json"])
        self.assertEqual((self.work / "prefix/hardware-profile.env").read_text(), "MY_BRAND=10\n")
        self.assertEqual((self.work / "my.env").read_text(), self.MAPPED)

    def test_resolve_from_env_finds_the_project_mapping_from_any_directory(self):
        code, out, err = self.bash("""
            . "$LIB"
            unset "${!STEALTHVM_@}"
            STEALTHVM_HW_PROFILE_JSON=$PWD/good.json STEALTHVM_HW_PROFILE_ENV=-
            mkdir elsewhere; cd elsewhere
            hwprofile_resolve_from_env && printenv CPUID_BRAND""")
        self.assertEqual((code, out), (0, BRAND + "\n"), err)

    def test_resolve_from_env_fails_closed(self):
        (self.work / "root/templates").mkdir(parents=True)
        shutil.copy(self.work / "map.json", self.work / "root/templates/hardware-profile.map.json")
        self.save(b"{", "broken.json")
        before = self.files()
        code, out, err = self.bash("""
            . "$LIB"
            unset "${!STEALTHVM_@}"
            STEALTHVM_ROOT=$PWD/root STEALTHVM_PREFIX=$PWD/prefix
            try() {
                STEALTHVM_HW_PROFILE_JSON=$1 STEALTHVM_HW_PROFILE_MAP=$2
                hwprofile_resolve_from_env 2>message; echo "$? ${MY_BRAND-unset} $(grep -c "hwprofile: .*$3" message)"
                cat message >&2; rm message
            }
            try missing.json '' 'STEALTHVM_HW_PROFILE_JSON is not a readable file: missing.json'
            try root '' 'STEALTHVM_HW_PROFILE_JSON is not a readable file: root'
            try ' ' '' 'STEALTHVM_HW_PROFILE_JSON is not a readable file'
            try bad.json '' 'STEALTHVM_HW_PROFILE_JSON was not applied: bad.json'
            try broken.json '' 'STEALTHVM_HW_PROFILE_JSON was not applied: broken.json'
            try good.json missing.map 'no readable mapping: missing.map'
            try good.json root 'no readable mapping: root'
            try good.json broken.json 'STEALTHVM_HW_PROFILE_JSON was not applied: good.json'
            STEALTHVM_ROOT=$PWD/elsewhere
            try good.json '' 'no readable mapping: .*/elsewhere/templates/hardware-profile.map.json'""")
        self.assertEqual(out.splitlines(), ["%d unset 1" % n for n in (2, 2, 2, 1, 1, 2, 2, 2, 2)], err)
        self.assertEqual((self.files(), (self.work / "prefix").exists()), (before, False))

    def guest(self, changes, *names):
        """Apply a changed manifest through the project mapping, over configured values."""
        self.save(self.edited(changes), "host.json")
        return self.bash("""
            . "$LIB"
            export SMBIOS_SYS_SERIAL=kept STEALTHVM_HW_DISK_MODEL=kept VM_VCPUS=3
            hwprofile_apply_env host.json "$1" - || exit
            printenv "${@:2}"
            hwprofile_strict_check host.json "$@" """,
                         (ROOT / "templates" / "hardware-profile.map.json").as_posix(), *names)

    def test_fields_without_a_value_keep_the_configured_one(self):
        code, out, err = self.guest({"smbios.system_serial": None, "disks": None},
                                    "SMBIOS_SYS_SERIAL", "STEALTHVM_HW_DISK_MODEL", "CPUID_BRAND")
        self.assertEqual((code, out.splitlines()), (0, ["kept", "kept", BRAND]), err)
        self.assertRegex(err, "no value for these, .* SMBIOS_SYS_SERIAL")
        self.assertNoValue(err)

    def test_topology_is_the_one_of_the_guest(self):
        for changes, expected in (
                ({}, "1 6 2 12"),
                ({"cpu.sockets": 2, "cpu.physical_cores": 12, "cpu.logical_cpus": 24}, "2 6 2 24"),
                ({"cpu.threads_per_core": 1, "cpu.logical_cpus": 6}, "1 6 1 6")):
            with self.subTest(expected):
                code, out, err = self.guest(changes, "VM_SOCKETS", "VM_CORES", "VM_THREADS", "VM_VCPUS")
                self.assertEqual((code, out.split()), (0, expected.split()), err)

    def test_topology_that_no_guest_can_have_is_refused(self):
        code, out, err = self.guest({"cpu.physical_cores": 12, "cpu.logical_cpus": 20,
                                     "cpu.threads_per_core_uniform": False}, "VM_VCPUS")
        self.assertEqual((code, out), (1, ""), err)
        self.assertIn("mixed core types", err)

    def test_strict_check(self):
        code, out, err = self.bash("""
            . "$LIB"
            hwprofile_apply_env good.json map.json - || exit
            check() { hwprofile_strict_check good.json map.json "$@"; echo $?; }
            check MY_BRAND MY_SERIAL
            MY_SERIAL+=X
            check MY_BRAND
            check MY_BRAND MY_SERIAL
            MY_BRAND=${MY_BRAND/Core/Cure}
            check MY_BRAND MY_SERIAL
            MY_BRAND=
            check MY_BRAND
            unset MY_BRAND
            check MY_BRAND
            OTHER=1
            check OTHER
            check MY_SERIAL OTHER MY_BRAND
            check "MY_SERIAL=$MY_SERIAL"
            check 'x[$(touch pwned)]'
            check ''
            check
            hwprofile_strict_check good.json; echo $?
            hwprofile_strict_check bad.json map.json MY_BRAND; echo $?
            hwprofile_strict_check good.json missing.map MY_BRAND; echo $?
            hwprofile_strict_check good.json '' MY_BRAND; echo $?""")
        self.assertEqual(out.split(), "0 0 1 1 1 1 2 2 2 2 2 2 2 1 2 2".split(), err)
        serial = "hwprofile: mismatch: MY_SERIAL differs from the manifest at character 17 (length 17, manifest 16)"
        self.assertEqual([line for line in err.splitlines() if "mismatch: " in line or "not in the" in line], [
            serial,
            "hwprofile: mismatch: MY_BRAND differs from the manifest at character 11 (length 40, manifest 40)", serial,
            "hwprofile: mismatch: MY_BRAND differs from the manifest at character 1 (length 0, manifest 40)",
            "hwprofile: mismatch: MY_BRAND is not set in this shell",
            "hwprofile: OTHER is not in the mapping",
            serial, "hwprofile: OTHER is not in the mapping", "hwprofile: mismatch: MY_BRAND is not set in this shell"])
        self.assertNoValue(err)
        self.assertEqual(self.files(), [])

    def test_no_function_prints_values_while_the_caller_traces(self):
        code, out, err = self.bash("""
            . "$LIB"
            STEALTHVM_HW_PROFILE_JSON=good.json STEALTHVM_HW_PROFILE_MAP=map.json STEALTHVM_HW_PROFILE_ENV=-
            set -xv
            hwprofile_export - good.json map.json
            hwprofile_apply_env good.json map.json -
            hwprofile_apply_env good.json map.json out.env
            hwprofile_resolve_from_env
            hwprofile_strict_check good.json map.json MY_BRAND MY_SERIAL
            hwprofile_validate_env good.json --expect MY_SERIAL=guess
            hwprofile_reject_override MY_SERIAL guess other
            [[ $- == *v*x* ]] && : still tracing""")
        self.assertEqual((code, out), (0, ""))
        self.assertIn("+ : still tracing", err)
        self.assertNoValue(err)

    def test_comparisons_ignore_the_callers_nocasematch(self):
        code, out, err = self.bash("""
            . "$LIB"
            shopt -s nocasematch
            hwprofile_validate_env good.json --map map.json --expect "MY_BRAND=${1^^}"; echo $?
            hwprofile_validate_env good.json --map map.json --expect "MY_BRAND=$1"; echo $?
            MY_BRAND=${1^^}
            hwprofile_validate_env good.json --map map.json --expect "MY_BRAND=$1"; echo $?
            hwprofile_strict_check good.json map.json MY_BRAND; echo $?
            hwprofile_reject_override X value VALUE; echo $?""", BRAND)
        self.assertEqual(out.split(), "1 0 1 1 1".split(), err)

    def test_validate_env_remembers_the_mapping_across_cd(self):
        code, out, err = self.bash("""
            . "$LIB"
            mkdir below
            brand=$1
            check() (cd below; hwprofile_validate_env ../good.json --expect "MY_BRAND=$brand"; echo $?)
            hwprofile_apply_env good.json map.json -; check
            hwprofile_export - good.json # another mapping, so that the next line has to replace it
            hwprofile_export - good.json map.json; check
            hwprofile_export - good.json
            hwprofile_apply_env good.json "$2" -; check""", BRAND, (self.work / "map.json").as_posix())
        self.assertEqual((out.split(), err), (["0", "0", "0"], ""))


class ExampleTests(unittest.TestCase):
    def test_example_is_valid_and_exports_with_the_default_mapping(self):
        code, out, _ = call("validate", EXAMPLE)
        self.assertEqual((code, out), (0, "valid: 0 errors, 0 warnings\n"))
        code, out, _ = call("env", EXAMPLE, "--map", EXAMPLE_MAP)
        self.assertEqual((code, len(out.splitlines())), (0, 10))


if __name__ == "__main__":
    unittest.main()
