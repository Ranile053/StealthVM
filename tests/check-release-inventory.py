"""정적 목록과 운영 문서의 개수를 대조한다. 빌드나 적용을 수행하지 않는다."""
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[1]


def read(name):
    return (ROOT / name).read_text(encoding="utf-8")


def require(ok, message):
    if not ok:
        raise SystemExit(message)


installer = read("install.sh")
full = installer.split("full_install() {", 1)[1].split("\n}", 1)[0]
steps = re.findall(r'^\s*run_module "(\d+)-', full, re.M)
require(steps == ["01", "02", "03", "05", "06", "07"], "update the documented base install scope")
gates = installer.split("SELF_CHECK_GATES=(", 1)[1].split("\n)", 1)[0]
entries = re.findall(r"^\s*tests/(check-\S+\.sh)", gates, re.M)
require(len(entries) == len(set(entries)) == 21 and entries[-1] == "check-qemu-acpi-chain.sh",
        "update the self-check tally")
require(all((ROOT / "tests" / name).is_file() for name in entries), "missing gate")
priority = read("modules/08-kvm-patch.sh").split("local -a priority=(", 1)[1].split("\n    )", 1)[0].split()
require(sorted(priority) == sorted(p.relative_to(ROOT).as_posix() for p in ROOT.glob("patches/kvm/*.patch")),
        "KVM priority list differs from inventory")
order = read("patches/kvm/README.md").split("## Apply order\n", 1)[1].split("\n## ", 1)[0]
require(re.findall(r"^(\d+)\.\s+(\S+)", order, re.M) ==
        [(str(i), Path(p).stem) for i, p in enumerate(priority, 1)],
        "documented KVM order differs from module 08")
require(priority[-1] == "patches/kvm/host-mmio-read-emulation.patch" and
        not any(ROOT.glob("patches/host-mmio/*.patch")), "host-MMIO must ship once at the end of the KVM series")
qemu = list(ROOT.glob("patches/qemu-*/*.patch"))
hunks = sum(len(re.findall("^@@ ", read(p), re.M)) for p in qemu)
require((len(priority), len(qemu), hunks) == (44, 29, 127), "update the patch inventory")
for token in ("검사 20개", "44개", "QEMU 패치 29개", "01, 02, 03, 05, 06, 07"):
    require(token in read("README.md"), f"README missing {token}")
for token in ("20 gates", "44 KVM patches", "29 QEMU patches", "127 QEMU hunks"):
    require(token in read("docs/kvm-build-validation.md"), f"validation guide missing {token}")
print("ok: base 01-03/05-07, 20+1 checks, 44 KVM, 29 QEMU / 127 hunks")
