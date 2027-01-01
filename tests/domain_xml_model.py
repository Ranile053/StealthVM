#!/usr/bin/env python3
"""Domain XML checker used by tests/check-domain-xml-schema.sh.

Two layers, both written from the upstream libvirt sources. libvirt is not run.

  schema  The part of domain.rng that modules/06 and modules/07 emit. It is
          closed: anything not listed is an error. When a module starts to emit
          something new, look it up in domain.rng and add it to GRAMMAR.
  rules   Combinations domain.rng accepts but libvirt refuses when the domain is
          defined or first started. Each rule names the libvirt function.

Sources: libvirt 8.0.0, 9.0.0, 10.0.0 and 12.10.0.

usage:
  domain_xml_model.py selftest [DIR]    check the checker itself; with DIR also
                                        write the samples there, so that a real
                                        validator can be compared with the model
  domain_xml_model.py schema XML...     schema layer only (like virt-xml-validate)
  domain_xml_model.py check XML...      both layers
  domain_xml_model.py get XML PATH[@ATTRIBUTE]
                                        print matching text or attribute values
Exit status: 0 no problem, 1 problem found, 2 wrong usage.
"""
import os
import re
import sys
import xml.etree.ElementTree as ET

QEMU = "{http://libvirt.org/schemas/domain/qemu/1.0}"

INT = r"[0-9]+"
POS = r"[1-9][0-9]*"
UNIT = r"([bB]([yY][tT][eE][sS]?)?)?|[kKmMgGtTpPeE]([iI]?[bB])?"
ONOFF = "on|off"
YESNO = "yes|no"
PATH = "/.+"
UUID = r"[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}"
CPUSET = r"[0-9]+(-[0-9]+)?(,[0-9]+(-[0-9]+)?)*"
ANY = r"(?s).*"
STATE = {"state": ONOFF}
SCALED = ({"unit?": UNIT}, "", INT)
PCI = ({"type?": "pci", "domain?": r"0x[0-9a-fA-F]{1,4}", "bus": r"0x[0-9a-fA-F]{1,2}",
        "slot": r"0x[01][0-9a-fA-F]", "function": r"0x[0-7]", "multifunction?": ONOFF}, "", None)
DISK = ({"type": "file", "device": "disk|cdrom"},
        "driver? source? target readonly? boot? address?", None)


def entries(names):
    """A sysinfo block and its <entry name=...> elements."""
    return {"": ({}, "entry*", None), "/entry": ({"name": names}, "", ANY)}


# path: (attributes, children, text pattern or None for no text)
#   attributes  name -> pattern; a name ending in ? is optional
#   children    exactly one, or with a suffix: ? at most one, * any number
# An element whose KEY attribute selects its form is listed as name@value.
KEY = {"timer": "name", "controller": "type", "hostdev": "type", "interface": "type",
       "backend": "type", "graphics": "type"}
GRAMMAR = {
    "domain": ({"type": "kvm"},
               "name uuid metadata? memory maxMemory? currentMemory? memoryBacking? vcpu"
               " iothreads? cputune? os sysinfo? cpu? features? clock? on_poweroff? on_reboot?"
               " on_crash? pm? devices qemu:commandline?", None),
    "domain/name": ({}, "", r"[^\n]+"),
    "domain/uuid": ({}, "", UUID),
    "domain/memory": SCALED,
    "domain/currentMemory": SCALED,
    "domain/maxMemory": ({"unit?": UNIT, "slots?": INT}, "", INT),
    "domain/memoryBacking": ({}, "hugepages? nosharepages? locked?", None),
    "domain/memoryBacking/hugepages": ({}, "page*", None),
    "domain/memoryBacking/hugepages/page": ({"size": POS, "unit?": UNIT, "nodeset?": CPUSET}, "", None),
    "domain/memoryBacking/nosharepages": ({}, "", None),
    "domain/memoryBacking/locked": ({}, "", None),
    "domain/vcpu": ({"placement?": "static|auto"}, "", POS),
    "domain/iothreads": ({}, "", INT),
    "domain/cputune": ({}, "vcpupin* emulatorpin? iothreadpin*", None),
    "domain/cputune/vcpupin": ({"vcpu": INT, "cpuset": CPUSET}, "", None),
    "domain/cputune/emulatorpin": ({"cpuset": CPUSET}, "", None),
    "domain/cputune/iothreadpin": ({"iothread": INT, "cpuset": CPUSET}, "", None),
    "domain/os": ({"firmware?": "bios|efi"}, "type firmware? loader? nvram? boot* smbios?", None),
    "domain/os/type": ({"arch?": "x86_64", "machine?": r"[a-zA-Z0-9_.-]+"}, "", "hvm"),
    "domain/os/firmware": ({"type?": "bios|efi"}, "feature*", None),
    "domain/os/firmware/feature": ({"enabled": YESNO, "name": "enrolled-keys|secure-boot"}, "", None),
    "domain/os/loader": ({"readonly?": YESNO, "secure?": YESNO, "type?": "rom|pflash"}, "", "(/.+)?"),
    "domain/os/nvram": ({"template?": PATH}, "", "(/.+)?"),
    "domain/os/boot": ({"dev": "hd|fd|cdrom|network"}, "", None),
    "domain/os/smbios": ({"mode": "emulate|host|sysinfo"}, "", None),
    "domain/sysinfo": ({"type": "smbios"}, "bios? system? baseBoard* chassis?", None),
    **{"domain/sysinfo/" + block + path: spec for block, names in (
        ("bios", "vendor|version|date|release"),
        ("system", "manufacturer|product|version|serial|uuid|sku|family"),
        ("baseBoard", "manufacturer|product|version|serial|asset|location"),
        ("chassis", "manufacturer|version|serial|asset|sku"),
    ) for path, spec in entries(names).items()},
    "domain/cpu": ({"mode?": "custom|host-model|host-passthrough|maximum", "check?": "none|partial|full",
                    "match?": "minimum|exact|strict", "migratable?": ONOFF},
                   "model? vendor? topology? cache? maxphysaddr? feature* numa?", None),
    "domain/cpu/model": ({"fallback?": "allow|forbid"}, "", ".+"),
    "domain/cpu/vendor": ({}, "", ".+"),
    "domain/cpu/topology": ({"sockets": POS, "dies?": POS, "cores": POS, "threads": POS}, "", None),
    "domain/cpu/cache": ({"level?": "[123]", "mode": "emulate|passthrough|disable"}, "", None),
    "domain/cpu/maxphysaddr": ({"mode": "emulate|passthrough", "bits?": INT, "limit?": INT}, "", None),
    "domain/cpu/feature": ({"policy": "force|require|optional|disable|forbid",
                            "name": r"[a-zA-Z0-9_.-]+"}, "", None),
    "domain/cpu/numa": ({}, "cell*", None),
    "domain/cpu/numa/cell": ({"id?": INT, "cpus?": CPUSET, "memory": INT, "unit?": UNIT}, "", None),
    "domain/features": ({}, "acpi? apic? hyperv? kvm? vmport? smm? ioapic? pmu?", None),
    "domain/features/acpi": ({}, "", None),
    "domain/features/apic": ({}, "", None),
    "domain/features/hyperv": ({"mode?": "custom|passthrough"},
                               "relaxed? vapic? spinlocks? vpindex? runtime? synic? stimer? reset? vendor_id?"
                               " frequencies? reenlightenment? tlbflush? ipi? evmcs?", None),
    **{"domain/features/hyperv/" + name: (STATE, "", None) for name in (
        "relaxed", "vapic", "vpindex", "runtime", "synic", "reset", "frequencies",
        "reenlightenment", "tlbflush", "ipi", "evmcs")},
    "domain/features/hyperv/spinlocks": ({"state": ONOFF, "retries?": INT}, "", None),
    "domain/features/hyperv/stimer": (STATE, "direct?", None),
    "domain/features/hyperv/stimer/direct": (STATE, "", None),
    "domain/features/hyperv/vendor_id": ({"state": ONOFF, "value?": "[^,]{0,12}"}, "", None),
    "domain/features/kvm": ({}, "hidden? hint-dedicated? poll-control?", None),
    "domain/features/kvm/hidden": (STATE, "", None),
    "domain/features/kvm/hint-dedicated": (STATE, "", None),
    "domain/features/kvm/poll-control": (STATE, "", None),
    "domain/features/vmport": (STATE, "", None),
    "domain/features/smm": (STATE, "", None),
    "domain/features/ioapic": ({"driver": "kvm|qemu"}, "", None),
    "domain/features/pmu": (STATE, "", None),
    "domain/clock": ({"offset": "utc|localtime"}, "timer*", None),
    **{"domain/clock/timer@" + name: ({"name": name, "present?": YESNO, **extra}, "", None)
       for name, extra in (
           ("rtc", {"tickpolicy?": "delay|catchup|merge|discard", "track?": "guest|wall|realtime"}),
           ("pit", {"tickpolicy?": "delay|catchup|merge|discard"}),
           ("hpet", {"tickpolicy?": "delay|catchup|merge|discard"}),
           ("tsc", {"frequency?": INT, "mode?": "auto|native|emulate|paravirt|smpsafe"}),
           ("kvmclock", {}), ("hypervclock", {}))},
    **{"domain/" + name: ({}, "", "destroy|restart|preserve|rename-restart")
       for name in ("on_poweroff", "on_reboot", "on_crash")},
    "domain/pm": ({}, "suspend-to-mem? suspend-to-disk?", None),
    "domain/pm/suspend-to-mem": ({"enabled": YESNO}, "", None),
    "domain/pm/suspend-to-disk": ({"enabled": YESNO}, "", None),
    "domain/devices": ({}, "emulator? disk* controller* hostdev* interface* shmem* tpm? input* graphics*"
                           " video* memballoon? memory* iommu?", None),
    "domain/devices/emulator": ({}, "", PATH),
    "domain/devices/disk": DISK,
    "domain/devices/disk/driver": ({"name?": "qemu", "type?": "raw|qcow2",
                                    "cache?": "default|none|writeback|writethrough|directsync|unsafe",
                                    "io?": "threads|native|io_uring", "discard?": "unmap|ignore",
                                    "iothread?": POS}, "", None),
    "domain/devices/disk/source": ({"file": PATH}, "", None),
    "domain/devices/disk/target": ({"dev": r"[a-z]+[0-9]*", "bus?": "ide|fdc|scsi|virtio|usb|sata"}, "", None),
    "domain/devices/disk/readonly": ({}, "", None),
    "domain/devices/disk/boot": ({"order": POS}, "", None),
    "domain/devices/disk/address": PCI,
    "domain/devices/controller@usb": ({"type": "usb", "index": INT, "model?": "qemu-xhci|ich9-ehci1"},
                                      "address?", None),
    "domain/devices/controller@usb/address": PCI,
    "domain/devices/controller@sata": ({"type": "sata", "index": INT}, "address?", None),
    "domain/devices/controller@sata/address": PCI,
    "domain/devices/controller@pci": ({"type": "pci", "index": INT,
                                       "model": "pcie-root|pcie-root-port|dmi-to-pci-bridge"},
                                      "model? target? address?", None),
    "domain/devices/controller@pci/model": ({"name": "pcie-root-port|ioh3420"}, "", None),
    "domain/devices/controller@pci/target": ({"chassis?": INT, "port?": r"0x[0-9a-fA-F]{1,2}"}, "", None),
    "domain/devices/controller@pci/address": PCI,
    "domain/devices/hostdev@pci": ({"type": "pci", "mode": "subsystem", "managed?": YESNO},
                                   "source rom? address?", None),
    "domain/devices/hostdev@pci/source": ({}, "address", None),
    "domain/devices/hostdev@pci/source/address": PCI,
    "domain/devices/hostdev@pci/rom": ({"bar?": ONOFF, "file?": PATH, "enabled?": YESNO}, "", None),
    "domain/devices/hostdev@pci/address": PCI,
    "domain/devices/hostdev@usb": ({"type": "usb", "mode": "subsystem", "managed?": YESNO}, "source", None),
    "domain/devices/hostdev@usb/source": ({}, "vendor product", None),
    "domain/devices/hostdev@usb/source/vendor": ({"id": r"(0x)?[0-9a-fA-F]{1,4}"}, "", None),
    "domain/devices/hostdev@usb/source/product": ({"id": r"(0x)?[0-9a-fA-F]{1,4}"}, "", None),
    **{"domain/devices/interface@" + kind + path: spec
       for kind, source in (("network", {"network": ".+"}),
                            ("direct", {"dev": "[^ \t\n/]+", "mode?": "vepa|bridge|private|passthrough"}))
       for path, spec in {
           "": ({"type": kind}, "mac? source model?", None),
           # domain.rng (uniMacAddr) takes unicast addresses only.
           "/mac": ({"address": r"[0-9a-fA-F][02468aAcCeE](:[0-9a-fA-F]{2}){5}"}, "", None),
           "/source": (source, "", None),
           "/model": ({"type": r"[a-zA-Z0-9_-]+"}, "", None)}.items()},
    "domain/devices/shmem": ({"name": "[^/]*"}, "model? size?", None),
    "domain/devices/shmem/model": ({"type": "ivshmem|ivshmem-plain|ivshmem-doorbell"}, "", None),
    "domain/devices/shmem/size": SCALED,
    "domain/devices/tpm": ({"model?": "tpm-tis|tpm-crb"}, "backend", None),
    "domain/devices/tpm/backend@emulator": ({"type": "emulator", "version?": "1.2|2.0"}, "active_pcr_banks?", None),
    "domain/devices/tpm/backend@emulator/active_pcr_banks": ({}, "sha1? sha256? sha384? sha512?", None),
    **{"domain/devices/tpm/backend@emulator/active_pcr_banks/" + bank: ({}, "", None)
       for bank in ("sha1", "sha256", "sha384", "sha512")},
    "domain/devices/tpm/backend@passthrough": ({"type": "passthrough", "version?": "1.2|2.0"}, "device", None),
    "domain/devices/tpm/backend@passthrough/device": ({"path": PATH}, "", None),
    "domain/devices/tpm/backend@external": ({"type": "external", "version?": "1.2|2.0"}, "source", None),
    "domain/devices/tpm/backend@external/source": ({"type": "unix", "mode": "connect", "path": PATH}, "", None),
    "domain/devices/input": ({"type": "mouse|keyboard|tablet", "bus?": "ps2|usb"}, "", None),
    "domain/devices/graphics@vnc": ({"type": "vnc", "port?": "-1|[0-9]+", "autoport?": YESNO,
                                     "listen?": ".+"}, "listen*", None),
    "domain/devices/graphics@vnc/listen": ({"type": "address", "address?": ".+"}, "", None),
    "domain/devices/video": ({}, "model address?", None),
    "domain/devices/video/model": ({"type": "vga|bochs", "vram?": INT, "heads?": INT, "primary?": YESNO},
                                   "", None),
    "domain/devices/video/address": PCI,
    "domain/devices/memballoon": ({"model": "none|virtio"}, "", None),
    "domain/devices/memory": ({"model": "sgx-epc"}, "target", None),
    "domain/devices/memory/target": ({}, "size node?", None),
    "domain/devices/memory/target/size": SCALED,
    "domain/devices/memory/target/node": ({}, "", INT),
    # The schema of 12.10.0 has <iommu model='amd'>, the one of 10.0.0 does not.
    "domain/devices/iommu": ({"model": "intel|virtio|amd"}, "driver?", None),
    "domain/devices/iommu/driver": ({"intremap?": ONOFF, "caching_mode?": ONOFF, "eim?": ONOFF,
                                     "iotlb?": ONOFF}, "", None),
    "domain/qemu:commandline": ({}, "qemu:arg* qemu:env*", None),
    "domain/qemu:commandline/qemu:arg": ({"value": ANY}, "", None),
    "domain/qemu:commandline/qemu:env": ({"name": "[a-zA-Z_][a-zA-Z0-9_]*", "value?": ANY}, "", None),
}


def name_of(node):
    return node.tag.replace(QEMU, "qemu:")


def schema_errors(root):
    """Differences from GRAMMAR."""
    errors = []

    def walk(node, parent):
        name = name_of(node)
        path = f"{parent}/{name}" if parent else name
        if name in KEY:
            path += f"@{node.get(KEY[name])}"
        if path == "domain/metadata":
            return
        if path not in GRAMMAR:
            errors.append(f"{path}: not in the schema")
            return
        attributes, children, text = GRAMMAR[path]
        patterns = {key.rstrip("?"): value for key, value in attributes.items()}
        for key in attributes:
            if not key.endswith("?") and key not in node.attrib:
                errors.append(f"{path}: attribute {key} is missing")
        for key, value in node.attrib.items():
            if key not in patterns:
                errors.append(f"{path}: attribute {key} is not in the schema")
            elif not re.fullmatch(patterns[key], value):
                errors.append(f"{path}: {key}={value!r} is not valid")
        content = (node.text or "").strip() if len(node) or text is None else (node.text or "")
        if not re.fullmatch(text or "", content.strip() if text == INT else content):
            errors.append(f"{path}: text {content!r} is not valid")
        if any((child.tail or "").strip() for child in node):
            errors.append(f"{path}: text between child elements")
        allowed = {token.rstrip("?*"): token[-1] for token in children.split()}
        count = {}
        for child in node:
            count[name_of(child)] = count.get(name_of(child), 0) + 1
        for child, seen in count.items():
            if child in allowed and allowed[child] != "*" and seen > 1:
                errors.append(f"{path}: {child} appears {seen} times")
            elif child not in allowed:
                errors.append(f"{path}/{child}: not allowed here")
        for child, how in allowed.items():
            if how not in "?*" and child not in count:
                errors.append(f"{path}: {child} is missing")
        for child in node:
            if name_of(child) in allowed:
                walk(child, path)

    walk(root, "")
    return errors


def scaled(node, default):
    """Size in bytes of a libvirt scaled integer."""
    unit = (node.get("unit") or default).upper()
    base = 1000 if len(unit) == 2 and unit.endswith("B") else 1024
    return int(node.text) * base ** "BKMGTPE".index(unit[0])


def cpus(spec):
    out = set()
    for part in spec.split(","):
        first, _, last = part.partition("-")
        out.update(range(int(first), int(last or first) + 1))
    return out


def pci(address):
    return tuple(int(address.get(key, "0"), 16) for key in ("domain", "bus", "slot", "function"))


def rule_errors(root):
    """What libvirt refuses although domain.rng accepts it."""
    errors = []

    def refuse(where, message):
        errors.append(f"{message} [{where}]")

    os_ = root.find("os")
    loader, nvram = os_.find("loader"), os_.find("nvram")
    devices = root.find("devices")
    state = {node.tag: node.get("state") for node in root.findall("features/*")}
    ioapic = root.find("features/ioapic")

    # ── disks and IOThreads ──
    threads = int(root.findtext("iothreads", "0"))
    used = set()
    for disk in devices.findall("disk"):
        target, thread = disk.find("target"), None
        if disk.find("driver") is not None:
            thread = disk.find("driver").get("iothread")
        if thread is None:
            continue
        used.add(int(thread))
        if target.get("bus") != "virtio":
            refuse("qemuValidateDomainDeviceDefDiskIOThreads",
                   f"IOThreads not available for bus {target.get('bus')} target {target.get('dev')}")
        if int(thread) > threads:
            refuse("qemuValidateDomainDeviceDefDiskIOThreads", f"IOThread {thread} is not defined")
    for pin in root.findall("cputune/iothreadpin"):
        if int(pin.get("iothread")) > threads:
            refuse("virDomainIOThreadPinDefParseXML", f"IOThread {pin.get('iothread')} is pinned but not defined")
    if threads and not used:
        refuse("project rule", f"{threads} IOThreads are defined but no device uses them")
    targets = [target.get("dev") for target in devices.findall("disk/target")]
    if len(targets) != len(set(targets)):
        refuse("virDomainDiskDefDstDuplicates", "duplicate disk target")

    # ── firmware: libvirt chooses it, or the paths are given; not both ──
    # 8.0.0 and 10.0.0 do not refuse the mixture here, 9.0.0 does.
    if os_.get("firmware"):
        given = [key for key in ("readonly", "type") if loader is not None and loader.get(key)]
        if loader is not None and loader.text:
            given.append("path")
        if nvram is not None and nvram.get("template"):
            given.append("nvram template")
        if given:
            refuse("virDomainDefOSValidate, 9.0.0",
                   "firmware auto selection is mixed with an explicit loader (" + ", ".join(given) + ")")
    else:
        if os_.find("firmware") is not None:
            refuse("virDomainDefOSValidate", "firmware features without firmware auto selection")
        if loader is not None and not loader.text:
            refuse("virDomainDefOSValidate", "no loader path and no firmware auto selection")
        if nvram is not None and not nvram.get("template"):
            refuse("qemuPrepareNVRAM", "no template: the first start cannot create the variable store")
    if loader is not None and loader.get("secure") == "yes":
        if "q35" not in os_.find("type").get("machine", ""):
            refuse("qemuValidateDomainDefBoot", "secure loader needs a q35 machine type")
        if not os_.get("firmware") and state.get("smm") != "on":
            refuse("qemuValidateDomainDefBoot", "secure loader needs SMM")
    if os_.find("boot") is not None and devices.find("*/boot") is not None:
        refuse("virDomainDefBootOrderPostParse", "per-device boot order together with os/boot")

    # ── CPU, topology and memory ──
    cpu = root.find("cpu")
    vcpus = int(root.findtext("vcpu"))
    if cpu is not None:
        if cpu.find("vendor") is not None and cpu.find("model") is None:
            refuse("virCPUDefParseXML", "CPU vendor specified without CPU model")
        topology = cpu.find("topology")
        if topology is not None:
            total = 1
            for value in topology.attrib.values():
                total *= int(value)
            if total != vcpus:
                refuse("qemuValidateDomainVCpuTopology", f"topology has {total} CPUs, <vcpu> has {vcpus}")
        names = [feature.get("name") for feature in cpu.findall("feature")]
        if len(names) != len(set(names)):
            refuse("virCPUDefParseXML", "CPU feature specified more than once")
        cells = cpu.findall("numa/cell")
        if root.find("maxMemory") is not None and not cells:
            refuse("qemuDomainDefValidateMemoryHotplug", "maxMemory without a NUMA cell")
        if cells and set().union(*(cpus(cell.get("cpus")) for cell in cells)) != set(range(vcpus)):
            refuse("virDomainNumaDefValidate", "NUMA cells do not cover every vCPU")
    pinned = [int(pin.get("vcpu")) for pin in root.findall("cputune/vcpupin")]
    if len(pinned) != len(set(pinned)) or any(index >= vcpus for index in pinned):
        refuse("virDomainVcpuPinDefParseXML", "vcpupin for a duplicate or missing vCPU")
    if devices.find("memory") is not None and root.find("maxMemory") is None:
        refuse("qemuDomainDefValidateMemoryHotplug", "memory device without maxMemory")

    # ── identity ──
    entry = root.find("sysinfo/system/entry[@name='uuid']")
    if entry is not None and entry.text.lower() != root.findtext("uuid").lower():
        refuse("virDomainDefParseIDs", "UUID mismatch between <uuid> and <sysinfo>")

    # ── virtual IOMMU ──
    iommu = devices.find("iommu")
    if iommu is not None:
        driver = iommu.find("driver")
        options = dict(driver.attrib) if driver is not None else {}
        supported = {"intel": {"intremap", "caching_mode", "eim", "iotlb"},
                     "amd": {"intremap", "iotlb"}, "virtio": set()}[iommu.get("model")]
        if set(options) - supported:
            refuse("virDomainIOMMUDefValidate",
                   f"iommu model {iommu.get('model')} does not support {', '.join(sorted(set(options) - supported))}")
        if options.get("intremap") == "on" and (ioapic is None or ioapic.get("driver") != "qemu"):
            refuse("virDomainDefIOMMUValidate", "interrupt remapping needs <ioapic driver='qemu'/>")
        if options.get("eim") == "on" and options.get("intremap") != "on":
            refuse("virDomainDefIOMMUValidate", "eim needs interrupt remapping")

    # ── shared memory ──
    for size in devices.findall("shmem/size"):
        value = scaled(size, "M")
        if value < 1 << 20 or value & (value - 1):
            refuse("qemuBuildShmemCommandLine", "shmem size must be a power of two of at least 1 MiB")

    # ── PCI addresses (a device without one gets it from libvirt) ──
    taken = {(0, 0, 0, 0): "host bridge", (0, 0, 0x1f, 0): "ISA bridge", (0, 0, 0x1f, 3): "SMBus"}
    # A bus that no controller provides becomes a root port for a PCIe device.
    buses = {0: "pcie-root"}
    buses.update((int(c.get("index")), c.get("model")) for c in devices.findall("controller[@type='pci']"))
    bus_slots = {"pcie-root": range(1, 32), "pcie-root-port": range(1), "dmi-to-pci-bridge": range(32)}
    for device in devices:
        address = device.find("address")
        if address is None:
            continue
        place, label = pci(address), f"{device.tag} {device.get('type', '')}".strip()
        if place in taken:
            refuse("virDomainPCIAddressReserveAddrInternal", f"{label} and {taken[place]} share a PCI address")
        taken[place] = label
        if place[0]:
            refuse("virDomainPCIAddressValidate", f"{label} is in PCI domain {place[0]}, only 0 exists")
        slots = bus_slots[buses.get(place[1], "pcie-root-port")]
        if place[2] not in slots:
            refuse("virDomainPCIAddressValidate",
                   f"{label} is in slot {place[2]}, bus {place[1]} has slots {slots[0]} to {slots[-1]}")
        if device.get("type") == "sata" and device.get("index") == "0" and place != (0, 0, 0x1f, 2):
            refuse("qemuDomainValidateDevicePCISlotsQ35", "the first SATA controller must be at 00:1f.2")
    for place, label in taken.items():
        if place[3] and place[:3] + (0,) not in taken:
            refuse("PCI", f"{label} is at function {place[3]} of a slot without function 0")
    return errors


SAMPLE = """<domain type='kvm' xmlns:qemu='http://libvirt.org/schemas/domain/qemu/1.0'>
  <name>sample</name>
  <uuid>11111111-2222-4333-8444-555555555555</uuid>
  <memory unit='GiB'>16</memory>
  <currentMemory unit='GiB'>16</currentMemory>
  <memoryBacking><hugepages><page size='1' unit='GiB'/></hugepages><locked/></memoryBacking>
  <vcpu placement='static'>4</vcpu>
  <cputune><vcpupin vcpu='0' cpuset='4'/><emulatorpin cpuset='0-3'/></cputune>
  <os>
    <type arch='x86_64' machine='pc-q35-8.2'>hvm</type>
    <loader readonly='yes' secure='yes' type='pflash'>/fw/CODE.fd</loader>
    <nvram template='/fw/VARS.fd'>/nvram/sample.fd</nvram>
    <boot dev='hd'/>
    <smbios mode='sysinfo'/>
  </os>
  <sysinfo type='smbios'><system><entry name='uuid'>11111111-2222-4333-8444-555555555555</entry></system></sysinfo>
  <cpu mode='host-passthrough' check='partial' migratable='off'>
    <topology sockets='1' dies='1' cores='2' threads='2'/>
    <feature policy='require' name='invtsc'/>
  </cpu>
  <features>
    <acpi/><apic/>
    <hyperv mode='custom'><relaxed state='on'/><vendor_id state='on' value='sample'/></hyperv>
    <smm state='on'/>
    <ioapic driver='qemu'/>
  </features>
  <clock offset='localtime'><timer name='tsc' present='yes' mode='native'/></clock>
  <devices>
    <emulator>/usr/bin/qemu-system-x86_64</emulator>
    <disk type='file' device='disk'>
      <driver name='qemu' type='qcow2' cache='writeback' io='threads' discard='unmap'/>
      <source file='/images/sample.qcow2'/>
      <target dev='sda' bus='sata'/>
    </disk>
    <controller type='usb' index='0' model='qemu-xhci'>
      <address type='pci' domain='0x0000' bus='0x00' slot='0x14' function='0x0'/>
    </controller>
    <controller type='pci' index='0' model='pcie-root'/>
    <hostdev mode='subsystem' type='pci' managed='yes'>
      <source><address domain='0x0000' bus='0x01' slot='0x00' function='0x0'/></source>
      <rom file='/vbios/card.rom' bar='on'/>
      <address type='pci' domain='0x0000' bus='0x00' slot='0x05' function='0x0'/>
    </hostdev>
    <interface type='network'>
      <mac address='e8:9a:8f:00:00:01'/><source network='default'/><model type='e1000e'/>
    </interface>
    <shmem name='looking-glass'><model type='ivshmem-plain'/><size unit='M'>128</size></shmem>
    <iommu model='intel'><driver intremap='on' caching_mode='on' eim='on' iotlb='on'/></iommu>
    <memballoon model='none'/>
  </devices>
  <qemu:commandline><qemu:arg value='-nodefaults'/></qemu:commandline>
</domain>
"""
IOMMU = "<iommu model='intel'><driver intremap='on' caching_mode='on' eim='on' iotlb='on'/></iommu>"
MODEL_NONE = "<memballoon model='none'/>"
# name, layer that must report it, text of the report, edits to SAMPLE
DEFECTS = [
    ("serial-none", "schema", "devices/serial", [(MODEL_NONE, MODEL_NONE + "<serial type='none'/>")]),
    ("console-none", "schema", "devices/console", [(MODEL_NONE, MODEL_NONE + "<console type='none'/>")]),
    ("iommu-in-features", "schema", "features/iommu", [(IOMMU, ""), ("</features>", IOMMU + "</features>")]),
    ("hyperv-unknown", "schema", "no-nonarch-coresharing",
     [("</hyperv>", "<no-nonarch-coresharing state='on'/></hyperv>")]),
    ("shmem-128M", "schema", "'128M'", [(">128<", ">128M<")]),
    ("misspelled-element", "schema", "devices/disc", [("<disk ", "<disc "), ("</disk>", "</disc>")]),
    ("unknown-attribute", "schema", "attribute colour", [("<boot dev='hd'/>", "<boot dev='hd' colour='red'/>")]),
    ("two-cpus", "schema", "cpu appears 2 times", [("</cpu>", "</cpu><cpu mode='host-passthrough'/>")]),
    ("sata-iothread", "rule", "IOThreads not available for bus sata",
     [("discard='unmap'", "discard='unmap' iothread='1'"), ("  <cputune>", "  <iothreads>1</iothreads><cputune>")]),
    ("unused-iothreads", "rule", "no device uses them", [("  <cputune>", "  <iothreads>2</iothreads><cputune>")]),
    ("pin-without-iothread", "rule", "pinned but not defined",
     [("</cputune>", "<iothreadpin iothread='1' cpuset='0'/></cputune>")]),
    ("firmware-mixed", "rule", "mixed with an explicit loader", [("<os>", "<os firmware='efi'>")]),
    ("firmware-features", "rule", "firmware features without",
     [("<boot dev='hd'/>", "<firmware><feature enabled='yes' name='secure-boot'/></firmware><boot dev='hd'/>")]),
    ("nvram-without-template", "rule", "no template", [(" template='/fw/VARS.fd'", "")]),
    ("secure-without-smm", "rule", "needs SMM", [("<smm state='on'/>", "<smm state='off'/>")]),
    ("vendor-without-model", "rule", "vendor specified without",
     [("    <topology", "    <vendor>GenuineIntel</vendor><topology")]),
    ("topology", "rule", "topology has 8 CPUs", [("cores='2'", "cores='4'")]),
    ("uuid", "rule", "UUID mismatch", [("<uuid>1", "<uuid>2")]),
    ("multicast-mac", "schema", "e9:9a", [("e8:9a", "e9:9a")]),
    ("intremap-ioapic", "rule", "interrupt remapping needs", [("driver='qemu'", "driver='kvm'")]),
    ("eim-intremap", "rule", "eim needs", [("intremap='on'", "intremap='off'")]),
    ("iommu-model-options", "rule", "does not support caching_mode, eim", [("model='intel'", "model='virtio'")]),
    ("shmem-100M", "rule", "power of two", [(">128<", ">100<")]),
    ("pci-conflict", "rule", "share a PCI address", [("slot='0x14'", "slot='0x05'")]),
    ("pci-function", "rule", "without function 0", [("slot='0x14' function='0x0'", "slot='0x14' function='0x1'")]),
    ("pci-domain", "rule", "only 0 exists", [("domain='0x0000' bus='0x00' slot='0x14'", "domain='0x0001' bus='0x00' slot='0x14'")]),
    ("pci-bus-missing", "rule", "bus 4 has slots 0 to 0", [("bus='0x00' slot='0x05'", "bus='0x04' slot='0x05'")]),
]


def selftest(directory=None):
    """The sample passes, and every planted defect is reported by its layer."""
    documents = [("valid", "none", "", SAMPLE)]
    for name, layer, text, edits in DEFECTS:
        document = SAMPLE
        for old, new in edits:
            if document.count(old) != 1:
                sys.exit(f"selftest: {name}: {old!r} must occur exactly once in the sample")
            document = document.replace(old, new)
        documents.append((name, layer, text, document))
    bad = 0
    for name, layer, text, document in documents:
        root = ET.fromstring(document)
        schema = schema_errors(root)
        rules = [] if schema else rule_errors(root)
        found = {"none": [], "schema": schema, "rule": rules}[layer]
        passed = any(text in item for item in found) if text else not schema + rules
        if passed and layer == "rule" and schema:
            passed = False
        print(f"{'ok  ' if passed else 'FAIL'}: model {name} ({layer})")
        if not passed:
            bad += 1
            print("      reported: " + ("; ".join(schema + rules) or "nothing"))
        if directory:
            with open(os.path.join(directory, f"{layer}-{name}.xml"), "w", encoding="utf-8") as out:
                out.write(document)
    return 1 if bad else 0


def report(paths, with_rules):
    status = 0
    for path in paths:
        try:
            root = ET.parse(path).getroot()
            errors = schema_errors(root)
            if with_rules and not errors:
                errors = rule_errors(root)
        except (OSError, ET.ParseError) as error:
            errors = [f"cannot read: {error}"]
        for error in errors:
            print(f"{os.path.basename(path)}: {error}")
        status = 1 if errors else status
    return status


def get(path, query):
    query, attribute = re.fullmatch(r"(.*?)(?:@([\w-]+))?", query).groups()
    for node in ET.parse(path).getroot().findall(query.replace("qemu:", QEMU)):
        print(node.get(attribute, "") if attribute else (node.text or ""))
    return 0


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8", newline="\n")
    command, rest = sys.argv[1] if len(sys.argv) > 1 else "", sys.argv[2:]
    if command == "selftest" and len(rest) < 2:
        sys.exit(selftest(*rest))
    if command in ("schema", "check") and rest:
        sys.exit(report(rest, command == "check"))
    if command == "get" and len(rest) == 2:
        sys.exit(get(*rest))
    print(__doc__, file=sys.stderr)
    sys.exit(2)
