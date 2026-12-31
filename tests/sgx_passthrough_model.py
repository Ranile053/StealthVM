#!/usr/bin/env python3
"""SGX domain XML checker used by tests/check-sgx-passthrough.sh.

Models, from the upstream sources, what libvirt and QEMU do with the XML that
modules/06 generates. Neither program is run.

  libvirt 9.5.0-12.10.0
    qemu_domain.c   qemuDomainDefValidateMemoryHotplug: a memory device needs
                    <maxMemory>, a NUMA cell and enough room under <maxMemory>
    qemu_domain.c   qemuDomainAlignMemorySizes: device size rounded up to 2 MiB
    qemu_command.c  qemuAppendDomainMemoryMachineParams and
                    qemuBuildMemoryBackendProps: the QEMU arguments
  QEMU 11.0.3
    target/i386/cpu.c  x86_cpu_expand_features and CPUID leaves 7 and 0x12

usage:
  sgx_passthrough_model.py selftest
  sgx_passthrough_model.py check <directory> < cases
      one case per line: label|state|xml|baseline xml|key=value,...
      XML paths are relative to <directory>
      state: none, hidden, hidden-global or passthrough
      keys (passthrough): ram (GiB), vcpus, epc (KiB), lc (0|1), provision (on|off)
Exit status: 0 all passed, 1 a check failed.
"""
import copy
import json
import os
import re
import sys
import xml.etree.ElementTree as ET

QEMU_NS = "{http://libvirt.org/schemas/domain/qemu/1.0}"
KIB = {"KiB": 1, "MiB": 1024, "GiB": 1024 * 1024}
MODULE_ALIGN_KIB = 2048
GLOBAL_OFF = ["-global", "host-x86_64-cpu.sgx=off", "-global", "host-x86_64-cpu.sgxlc=off"]


def kib(element):
    return int(element.text) * KIB[element.get("unit", "KiB")]


def round_up(value, step):
    return -(-value // step) * step


def sgx_features(root):
    return {f.get("name"): f.get("policy") for f in root.findall("cpu/feature")
            if f.get("name").startswith("sgx")}


def qemu_args(root):
    return [a.get("value") for a in root.iter(QEMU_NS + "arg")]


def epc_devices(root):
    """[(size in KiB as libvirt uses it, guest NUMA node)]"""
    out = []
    for dev in root.findall("devices/memory[@model='sgx-epc']"):
        node = dev.find("target/node")
        size = round_up(kib(dev.find("target/size")), MODULE_ALIGN_KIB)
        out.append((size, int(node.text) if node is not None else 0))
    return out


def cpu_list(spec):
    out = set()
    for part in spec.split(","):
        lo, _, hi = part.partition("-")
        out.update(range(int(lo), int(hi or lo) + 1))
    return out


def libvirt_errors(root):
    """Errors libvirt reports at define time for the memory devices."""
    devices = epc_devices(root)
    maxmem = root.find("maxMemory")
    cells = root.findall("cpu/numa/cell")
    if maxmem is None:
        return ["memory device without maxMemory"] if devices else []
    if not cells:
        return ["maxMemory without a NUMA cell"]
    errors = []
    initial = sum(int(c.get("memory")) * KIB[c.get("unit", "KiB")] for c in cells)
    if sum(size for size, _ in devices) > kib(maxmem) - initial:
        errors.append("memory devices exceed maxMemory headroom")
    if any(node >= len(cells) for _, node in devices):
        errors.append("EPC target node does not exist")
    return errors


def libvirt_epc_args(root):
    """The QEMU arguments libvirt derives from the sgx-epc devices."""
    machine, objects = [], []
    for i, (size, node) in enumerate(epc_devices(root)):
        machine.append(f"sgx-epc.{i}.memdev=memepc{i},sgx-epc.{i}.node={node}")
        objects.append(json.dumps({"qom-type": "memory-backend-epc", "id": f"memepc{i}",
                                   "prealloc": True, "size": size * 1024},
                                  separators=(",", ":")))
    return ",".join(machine), objects


def guest_sgx(root, kvm_has_sgx=True):
    """What the guest sees: absent, half (SGX without EPC), full or refused.

    host-passthrough turns on every feature KVM supports unless it was set
    explicitly. Leaf 0x12.2 describes EPC only for sgx-epc devices.
    """
    policy = sgx_features(root).get("sgx")
    if not kvm_has_sgx:
        return "refused" if policy == "require" else "absent"
    if policy == "disable" or GLOBAL_OFF[1] in qemu_args(root):
        return "absent"
    return "full" if epc_devices(root) else "half"


def canonical(root):
    return ET.canonicalize(ET.tostring(root, encoding="unicode"), strip_text=True)


def drop(root, parent, match):
    node = root if parent == "." else root.find(parent)
    for child in list(node):
        if match(child):
            node.remove(child)


def without_sgx(root):
    """Copy of the document with everything SGX_MODE may add removed."""
    root = copy.deepcopy(root)
    drop(root, ".", lambda e: e.tag == "maxMemory")
    drop(root, "cpu", lambda e: e.tag == "numa" or
         (e.tag == "feature" and e.get("name").startswith("sgx")))
    drop(root, "devices", lambda e: e.tag == "memory" and e.get("model") == "sgx-epc")
    commandline = root.find(QEMU_NS + "commandline")
    args = [a for a in commandline if a.tag == QEMU_NS + "arg"]
    values = [a.get("value") for a in args]
    for i in range(len(values) - len(GLOBAL_OFF) + 1):
        if values[i:i + len(GLOBAL_OFF)] == GLOBAL_OFF:
            for arg in args[i:i + len(GLOBAL_OFF)]:
                commandline.remove(arg)
            break
    return root


def check(state, root, baseline, want):
    """Return a list of problems (empty when the XML is as expected)."""
    bad = []

    def expect(name, got, wanted):
        if got != wanted:
            bad.append(f"{name}: got {got!r}, want {wanted!r}")

    expect("<cpu> count", len(root.findall("cpu")), 1)
    expect("cpu mode", root.find("cpu").get("mode"), "host-passthrough")
    expect("raw -cpu argument", "-cpu" in qemu_args(root), False)
    expect("libvirt define errors", libvirt_errors(root), [])
    # libvirt has no character device type "none".
    expect("devices of type none", [e.tag for e in root.findall("devices/*[@type='none']")], [])
    expect("QEMU SGX arguments outside libvirt",
           [a for a in qemu_args(root) if re.search("epc", a)], [])

    if state == "passthrough":
        ram = int(want["ram"]) * KIB["GiB"]
        epc = int(want["epc"])
        features = {"sgx": "require",
                    "sgx-provisionkey": "require" if want["provision"] == "on" else "disable"}
        if want["lc"] == "1":
            features["sgxlc"] = "require"
        cells = root.findall("cpu/numa/cell")
        expect("features", sgx_features(root), features)
        expect("EPC devices", epc_devices(root), [(epc, 0)])
        expect("maxMemory", kib(root.find("maxMemory")), ram + epc)
        expect("NUMA cells", len(cells), 1)
        expect("cell memory", int(cells[0].get("memory")), kib(root.find("memory")))
        expect("cell cpus", cpu_list(cells[0].get("cpus")), set(range(int(want["vcpus"]))))
        expect("vcpu", root.findtext("vcpu"), want["vcpus"])
        machine, objects = libvirt_epc_args(root)
        expect("-machine", machine, "sgx-epc.0.memdev=memepc0,sgx-epc.0.node=0")
        expect("-object", objects, ['{"qom-type":"memory-backend-epc","id":"memepc0",'
                                    f'"prealloc":true,"size":{epc * 1024}}}'])
        expect("guest SGX", guest_sgx(root), "full")
        expect("guest SGX without KVM support", guest_sgx(root, kvm_has_sgx=False), "refused")
    else:
        expect("EPC devices", epc_devices(root), [])
        expect("maxMemory", root.find("maxMemory"), None)
        expect("NUMA", root.find("cpu/numa"), None)
        hidden = {"sgx": "disable", "sgxlc": "disable"}
        expect("features", sgx_features(root), hidden if state == "hidden" else {})
        expect("-global sgx=off", GLOBAL_OFF[1] in qemu_args(root), state == "hidden-global")
        if state == "none":
            # Only generated when the host CPU has no SGX, so KVM offers none.
            expect("guest SGX", guest_sgx(root, kvm_has_sgx=False), "absent")
        else:
            expect("guest SGX", guest_sgx(root), "absent")

    if canonical(without_sgx(root)) != canonical(baseline):
        bad.append("XML differs from the baseline outside the SGX elements")
    return bad


SAMPLE = """<domain xmlns:qemu="http://libvirt.org/schemas/domain/qemu/1.0">
  <maxMemory unit="KiB">1130496</maxMemory><memory unit="KiB">1048576</memory>
  <vcpu>2</vcpu>
  <cpu mode="host-passthrough"><feature policy="require" name="sgx"/><numa>
    <cell id="0" cpus="0" memory="524288" unit="KiB"/>
    <cell id="1" cpus="1" memory="524288" unit="KiB"/></numa></cpu>
  <devices>
    <memory model="sgx-epc"><target><size unit="KiB">65536</size><node>0</node></target></memory>
    <memory model="sgx-epc"><target><size unit="KiB">16384</size><node>1</node></target></memory>
  </devices>
  <qemu:commandline><qemu:arg value="-nodefaults"/></qemu:commandline>
</domain>"""


def selftest():
    """Check the model itself, including that it can fail."""
    bad = []

    def expect(name, got, wanted):
        print(f"{'ok  ' if got == wanted else 'FAIL'}: model {name}")
        if got != wanted:
            bad.append(name)
            print(f"      got {got!r}, want {wanted!r}")

    def edited(*edits):
        text = SAMPLE
        for old, new in edits:
            assert old in text, old
            text = text.replace(old, new)
        return ET.fromstring(text)

    sample = edited()
    # Same devices as libvirt 10.0.0 tests/qemuxml2argvdata/sgx-epc.xml; the
    # expected strings are from its sgx-epc.x86_64-7.0.0.args (without
    # host-nodes/policy, which come from a <nodemask> this project never emits).
    machine, objects = libvirt_epc_args(sample)
    expect("matches libvirt's own -machine fixture", machine,
           "sgx-epc.0.memdev=memepc0,sgx-epc.0.node=0,sgx-epc.1.memdev=memepc1,sgx-epc.1.node=1")
    expect("matches libvirt's own -object fixture", objects,
           ['{"qom-type":"memory-backend-epc","id":"memepc0","prealloc":true,"size":67108864}',
            '{"qom-type":"memory-backend-epc","id":"memepc1","prealloc":true,"size":16777216}'])
    expect("accepts the libvirt fixture layout", libvirt_errors(sample), [])

    no_max = edited(('<maxMemory unit="KiB">1130496</maxMemory>', ""))
    expect("rejects EPC without maxMemory", libvirt_errors(no_max),
           ["memory device without maxMemory"])
    no_numa = edited()
    drop(no_numa, "cpu", lambda e: e.tag == "numa")
    expect("rejects maxMemory without NUMA", libvirt_errors(no_numa),
           ["maxMemory without a NUMA cell"])
    expect("rejects EPC above the headroom",
           libvirt_errors(edited(("1130496", "1064960"))),
           ["memory devices exceed maxMemory headroom"])
    expect("rounds EPC up to 2 MiB",
           epc_devices(edited((">16384<", ">3072<")))[1], (4096, 1))

    plain = without_sgx(sample)
    expect("host-passthrough without EPC is half-exposed", guest_sgx(plain), "half")
    expect("host without KVM SGX exposes nothing", guest_sgx(plain, kvm_has_sgx=False), "absent")
    expect("EPC with SGX is fully exposed", guest_sgx(sample), "full")
    hidden = copy.deepcopy(plain)
    for name in ("sgx", "sgxlc"):
        ET.SubElement(hidden.find("cpu"), "feature", policy="disable", name=name)
    expect("feature disable hides SGX", guest_sgx(hidden), "absent")
    by_global = copy.deepcopy(plain)
    for value in GLOBAL_OFF:
        ET.SubElement(by_global.find(QEMU_NS + "commandline"), QEMU_NS + "arg", value=value)
    expect("-global sgx=off hides SGX", guest_sgx(by_global), "absent")

    expect("checker accepts a hidden XML", check("hidden", hidden, plain, {}), [])
    expect("checker accepts a -global XML", check("hidden-global", by_global, plain, {}), [])
    expect("checker rejects a half-exposed XML", bool(check("hidden", plain, plain, {})), True)
    changed = copy.deepcopy(hidden)
    ET.SubElement(changed.find("cpu"), "feature", policy="disable", name="aes")
    expect("checker rejects an unrelated CPU change", check("hidden", changed, plain, {}),
           ["XML differs from the baseline outside the SGX elements"])
    changed = copy.deepcopy(hidden)
    ET.SubElement(changed.find("devices"), "serial", type="none")
    expect("checker rejects <serial type='none'> even if the baseline has it",
           check("hidden", changed, without_sgx(changed), {}),
           ["devices of type none: got ['serial'], want []"])
    return not bad


def run_cases(directory, lines):
    passed = True
    for line in lines:
        line = line.strip()
        if not line:
            continue
        label, state, path, base, options = line.split("|")
        want = dict(item.split("=") for item in options.split(",") if item)
        try:
            root, baseline = (ET.parse(os.path.join(directory, p)).getroot() for p in (path, base))
            bad = check(state, root, baseline, want)
        except (OSError, ET.ParseError) as exc:
            bad = [f"cannot read XML: {exc}"]
        print(f"{'FAIL' if bad else 'ok  '}: {label}")
        for problem in bad:
            print(f"      {problem}")
        passed = passed and not bad
    return passed


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8", newline="\n")
    sys.stdin.reconfigure(encoding="utf-8")
    if sys.argv[1:] == ["selftest"]:
        sys.exit(0 if selftest() else 1)
    if len(sys.argv) == 3 and sys.argv[1] == "check":
        sys.exit(0 if run_cases(sys.argv[2], sys.stdin) else 1)
    sys.exit(__doc__)
