#!/usr/bin/env bash
# tests/check-deploy-paths.sh -- deployment paths of modules/07 that
# check-deploy-resources.sh does not cover: first installation, redefining a
# domain that was never started, disk owner and size, passthrough devices the
# host is using, and exit codes.
#
# Modules 06 and 07 run in the sandbox of tests/domain-sandbox.sh, with the QA
# finalize gate on as shipped. The stub for "virsh define" refuses what
# tests/domain_xml_model.py refuses. No libvirt, QEMU or real device is used.
#
# Usage: tests/check-deploy-paths.sh [module 07 to test]
# Exit codes:  0 clean | 1 violation | 2 setup error | 77 no usable python (skip)

# shellcheck source=domain-sandbox.sh
. "$(dirname -- "${BASH_SOURCE[0]}")/domain-sandbox.sh"
load_module "$ROOT/modules/06-xml-generate.sh" 06-xml-generate.sh
load_module "${1:-$ROOT/modules/07-deploy.sh}" 07-deploy.sh

# ── fixtures ───────────────────────────────────────────────────────────────
MARK="<stealthvm:phase>install</stealthvm:phase>"
DISK=libvirt/images/qa-xml.qcow2
NVRAM=libvirt/qemu/nvram/qa-xml_VARS.fd
cat > "$T/domain/capabilities" <<'EOF'
<capabilities>
  <host>
    <secmodel>
      <model>apparmor</model>
      <doi>0</doi>
    </secmodel>
    <secmodel>
      <model>dac</model>
      <doi>0</doi>
      <baselabel type='kvm'>+64055:+108</baselabel>
      <baselabel type='qemu'>+64055:+108</baselabel>
    </secmodel>
  </host>
</capabilities>
EOF

# A host whose passthrough devices are free: 01:00 GPU, 02:00 NVMe, 03:00 NIC.
# The host itself runs from sda and eth0.
H="$T/host"
PCI=sys/bus/pci/devices
device() {   # device BDF GROUP DRIVER
    mkdir -p "$H/$PCI/$1"
    printf 'DRIVER=%s\n' "$3" > "$H/$PCI/$1/uevent"
    for f in $2; do mkdir -p "$H/$PCI/$1/iommu_group/devices/$f"; done
}
device 0000:00:01.0 "0000:00:01.0 0000:01:00.0 0000:01:00.1" pcieport
device 0000:01:00.0 "0000:00:01.0 0000:01:00.0 0000:01:00.1" vfio-pci
device 0000:01:00.1 "0000:00:01.0 0000:01:00.0 0000:01:00.1" vfio-pci
device 0000:02:00.0 0000:02:00.0 nvme
device 0000:03:00.0 0000:03:00.0 igb
mkdir -p "$H/$PCI/0000:02:00.0/nvme/nvme0/nvme0n1" "$H/$PCI/0000:03:00.0/net/eth1" \
    "$H/sys/class/block/nvme0n1/nvme0n1p1/holders" "$H/sys/class/block/nvme0n1/holders" "$H"/proc/{self,net}
echo 259:0 > "$H/sys/class/block/nvme0n1/dev"
echo 259:1 > "$H/sys/class/block/nvme0n1/nvme0n1p1/dev"
printf '22 1 8:2 / / rw,relatime shared:1 - ext4 /dev/sda2 rw\n' > "$H/proc/self/mountinfo"
printf 'Filename Type Size Used Priority\n/dev/sda3 partition 1 0 -2\n' > "$H/proc/swaps"
printf 'Iface Destination Gateway Flags RefCnt Use Metric Mask MTU Window IRTT\neth0 00000000 0100A8C0 0003 0 0 100 00000000 0 0 0\neth1 0000A8C0 00000000 0001 0 0 100 00FFFFFF 0 0 0\n' \
    > "$H/proc/net/route"
printf '%032d 00 %032d 00 %032d 0400 1 0 00000003 eth0\n%032d 00 %032d 00 %032d ffff 1 0 00200200 lo\n' 0 0 0 0 0 0 \
    > "$H/proc/net/ipv6_route"

# report: a finalize report for the VM in $R
report() {
    mkdir -p "$R/opt/qa-reports"
    printf '{"schema":"stealthvm.qa-finalize","overall_pass":true,"generated_utc":"%s","image_identity":{"vm_name":"qa-xml","vm_uuid":"%s"}}\n' \
        "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$UUID" > "$R/opt/qa-reports/qa-xml-finalize.json"
}
# deployed: the domain of $R is defined with the XML of module 06 and has a disk
deployed() { cp "$R/opt/qa-xml.xml" "$R/domain/defined.xml"; echo disk > "$R/$DISK"; }
# deploy NAME ACTION [ARGUMENT...]: module 07 in the root of NAME
deploy() { start_module "$1" 07-deploy.sh "${@:2}"; }

for name in base passed-through; do fixture "$name"; report; done
start_module base 06-xml-generate.sh
conf GPU_PCI=01:00.0 GPU_AUDIO_PCI=01:00.1 NVME_PCI=02:00.0 NIC_PCI=03:00.0
start_module passed-through 06-xml-generate.sh
wait
for name in base passed-through; do
    [[ "$(rc_of "$name")" == 0 ]] || { log_tail "$name"; setup_error "module 06 failed for $name"; }
done

# ── runs ───────────────────────────────────────────────────────────────────
ISO="AT&T 'x64' \"24H2\".iso"
fixture no-report base; rm -r "$R/opt/qa-reports"; deploy no-report all
fixture install base; rm -r "$R/opt/qa-reports"; : > "$R/$ISO"; deploy install install "$R/$ISO"
fixture install-gpu passed-through; : > "$R/w.iso"; deploy install-gpu install "$R/w.iso"
fixture install-deployed base; deployed; : > "$R/w.iso"; deploy install-deployed install "$R/w.iso"
fixture install-disk base; echo keep > "$R/$DISK"; : > "$R/w.iso"; deploy install-disk install "$R/w.iso"
fixture install-missing base; deploy install-missing install "$R/none.iso"
fixture install-noiso base; deploy install-noiso install

fixture never-started base; deployed; deploy never-started define
fixture has-nvram base; deployed; echo vars > "$R/$NVRAM"; deploy has-nvram define
fixture nvram-unknown base; deployed; echo "$R/$NVRAM" > "$R/blind"; deploy nvram-unknown define

fixture owner-label base; deploy owner-label all
fixture owner-conf base; echo '<capabilities/>' > "$R/domain/capabilities"
printf '#user = "root"\nuser = "svc"\ngroup = "svcgroup"\n' > "$R/etc/libvirt/qemu.conf"
echo "svc users" > "$R/users"; deploy owner-conf all
fixture owner-fedora base; rm "$R/domain/capabilities"; echo "qemu qemu" > "$R/users"; deploy owner-fedora all
fixture owner-debian base; rm "$R/domain/capabilities"; echo "libvirt-qemu kvm" > "$R/users"; deploy owner-debian all
fixture owner-unknown base; rm "$R/domain/capabilities"; deploy owner-unknown all
fixture disk-size base; echo STEALTHVM_DISK_SIZE=256G >> "$R/case.conf"; deploy disk-size disk
fixture bad-disk-size base; echo STEALTHVM_DISK_SIZE=256 >> "$R/case.conf"; deploy bad-disk-size disk

fixture bad-action base; deploy bad-action strat
fixture iso base; deployed; : > "$R/w.iso"; deploy iso iso "$R/w.iso"
fixture iso-missing base; deployed; deploy iso-missing iso "$R/none.iso"
fixture iso-none base; deployed; deploy iso-none iso

fixture dev-free passed-through; deploy dev-free all
fixture dev-start passed-through; deployed; echo 'x x 259:1 / /data rw - ext4 /dev/nvme0n1p1 rw' >> "$R/host/proc/self/mountinfo"
deploy dev-start start
fixture dev-mounted passed-through; echo 'x x 259:1 / /data rw - ext4 /dev/nvme0n1p1 rw' >> "$R/host/proc/self/mountinfo"
deploy dev-mounted all
fixture dev-btrfs passed-through; echo 'x x 0:45 / /data rw - btrfs /dev/nvme0n1p1 rw' >> "$R/host/proc/self/mountinfo"
deploy dev-btrfs all
fixture dev-btrfs2 passed-through; mkdir -p "$R/host/sys/fs/btrfs/1111-2222/devices/nvme0n1p1"
deploy dev-btrfs2 all
fixture dev-swap passed-through; echo '/dev/nvme0n1p1 partition 1 0 -3' >> "$R/host/proc/swaps"; deploy dev-swap all
fixture dev-lvm passed-through; mkdir "$R/host/sys/class/block/nvme0n1/nvme0n1p1/holders/dm-0"; deploy dev-lvm all
fixture dev-multipath passed-through; mv "$R/host/$PCI/0000:02:00.0/nvme/nvme0/"nvme0{n1,c0n1}
echo '/dev/nvme0n1p1 partition 1 0 -3' >> "$R/host/proc/swaps"; deploy dev-multipath all
fixture dev-route passed-through; sed -i 's/^eth0/eth1/' "$R/host/proc/net/route"; deploy dev-route all
fixture dev-disk passed-through; sed -i 's/^eth0/eth1/' "$R/host/proc/net/route"; deploy dev-disk disk
fixture dev-route6 passed-through; sed -i 's/eth0/eth1/' "$R/host/proc/net/ipv6_route"; deploy dev-route6 all
fixture dev-bridge passed-through; sed -i 's/^eth0/br0/' "$R/host/proc/net/route"
mkdir "$R/host/$PCI/0000:03:00.0/net/eth1/master"
echo INTERFACE=br0 > "$R/host/$PCI/0000:03:00.0/net/eth1/master/uevent"; deploy dev-bridge all
fixture dev-group passed-through; sed -i 's/vfio-pci/snd_hda_intel/' "$R/host/$PCI/0000:01:00.1/uevent"
sed -i '/GPU_AUDIO_PCI/d' "$R/case.conf"
"$PY" -I - "$R/opt/qa-xml.xml" <<'EOF'
import re, sys   # leave the audio function out of the XML
text = open(sys.argv[1], encoding="utf-8").read()
text, n = re.subn(r"    <hostdev(?:(?!</hostdev>).)*?function='0x1'/>\n      </source>.*?</hostdev>", "", text, flags=re.S)
assert n == 1
open(sys.argv[1], "w", encoding="utf-8", newline="\n").write(text)
EOF
deploy dev-group all
fixture dev-absent passed-through; rm -r "$R/host/$PCI/0000:03:00.0"; deploy dev-absent all
fixture dev-noiommu passed-through; rm -r "$R/host/$PCI/0000:02:00.0/iommu_group"; deploy dev-noiommu all
wait

# ── results ────────────────────────────────────────────────────────────────
domain_file() { printf '%s' "$SB/run/$1/domain/$2"; }
called() { grep -q -- "^$2" "$(domain_file "$1" calls)" 2>/dev/null; }
# succeeds NAME LABEL
succeeds() {
    if [[ "$(rc_of "$1")" == 0 ]]; then pass "$2"; return 0; fi
    fail "$2: rc=$(rc_of "$1")"
    log_tail "$1"
    return 1
}
# refused NAME TEXT LABEL [RC]: failed, said TEXT, defined and started nothing
refused() {
    local rc
    rc="$(rc_of "$1")"
    if [[ "$rc" == 0 || ( -n "${4:-}" && "$rc" != "$4" ) ]]; then
        fail "$3: rc=$rc, want ${4:-a failure}"
    elif ! grep -qF -- "$2" "$SB/run/$1/log"; then
        fail "$3: the message does not contain: $2"
        log_tail "$1"
    elif called "$1" "define " || called "$1" "start "; then
        fail "$3: refused only after define or start"
    else
        pass "$3: refused"
    fi
}
# is LABEL GOT WANT
is() { if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1: got '$2', want '$3'"; fi; }
stored() { get "$(domain_file "$1" defined.xml)" "$2" | tr '\n' ' ' | sed 's/ $//'; }

echo "── first installation ─────────────────────────────────────────"
refused no-report "install <iso>" "'all' without a finalize report, pointing to 'install'"
if succeeds install "install: a new VM needs no finalize report"; then
    is "install: boots from the CD first" "$(stored install os/boot@dev)" "cdrom hd"
    is "install: ISO path with & and quotes" \
        "$(stored install "devices/disk[@device='cdrom']/source@file")" "$SB/run/install/$ISO"
    is "install: CD on the SATA bus" "$(stored install "devices/disk[@device='cdrom']/target@bus")" sata
    is "install: display on localhost only" "$(stored install devices/graphics@listen)" 127.0.0.1
    if called install "start "; then pass "install: the VM is started"; else fail "install: the VM is not started"; fi
fi
if succeeds install-gpu "install: with GPU passthrough"; then
    is "install: no emulated display next to a passed-through GPU" "$(stored install-gpu devices/graphics@type)" ""
fi
refused install-deployed "이미 배포한" "install: over a deployed domain"
refused install-disk "디스크가 이미 있습니다" "install: over an existing disk"
is "install: ... which is not touched" "$(<"$SB/run/install-disk/$DISK")" keep
refused install-missing "ISO 파일 없음" "install: missing ISO"
refused install-noiso "사용법" "install: no ISO given" 2

# The same VM after the installation: resume, then a report arrives.
if [[ "$(rc_of install)" == 0 ]]; then
    fixture install-again install; rm "$R/domain/running"; deploy install-again install "$R/$ISO"
    fixture install-start install; rm "$R/domain/"{running,calls}; report; deploy install-start start
    fixture install-done install; rm "$R/domain/running"; report; echo vars > "$R/$NVRAM"
    deploy install-done all
    wait
    succeeds install-again "install: can be continued after a shutdown"
    refused install-start "최초 설치용" "start: with the definition for the installation"
    if succeeds install-done "all: after the installation, with a report"; then
        if cmp -s "$(domain_file install-done defined.xml)" "$SB/run/install-done/opt/qa-xml.xml"; then
            pass "all: replaces the installation definition with the XML of module 06"
        else
            fail "all: the stored definition is not the XML of module 06"
        fi
        if grep -qF "$MARK" "$SB"/run/install-done/opt/backups/*/domain.xml; then
            pass "all: the replaced definition is backed up"
        else
            fail "all: no backup of the replaced definition"
        fi
    fi
fi
if compgen -G "$SB/run/*/tmp/*" >/dev/null; then fail "temporary files left: $(ls "$SB"/run/*/tmp/* | head -3)"
else pass "no temporary file is left"; fi

echo "── redefinition and NVRAM ─────────────────────────────────────"
if succeeds never-started "define: a domain that was never started has no NVRAM file yet"; then
    if grep -qF "NVRAM 파일이 없습니다" "$SB/run/never-started/log"; then pass "define: ... and that is reported"
    else fail "define: the missing NVRAM file is not reported"; fi
fi
succeeds has-nvram "define: a domain with an NVRAM file"
if cmp -s "$SB/run/has-nvram/$NVRAM" "$SB"/run/has-nvram/opt/backups/*/nvram.fd; then pass "define: ... which is backed up"
else fail "define: the NVRAM file is not backed up"; fi
refused nvram-unknown "확인할 수 없습니다" "define: NVRAM state cannot be determined"

echo "── disk owner and size ────────────────────────────────────────"
owner() { cat "$(domain_file "$1" owner)" 2>/dev/null; }
is "owner: account that libvirt reports" "$(owner owner-label)" 64055:108
is "owner: qemu.conf" "$(owner owner-conf)" svc:svcgroup
is "owner: Fedora account" "$(owner owner-fedora)" qemu:qemu
is "owner: Debian account" "$(owner owner-debian)" libvirt-qemu:kvm
refused owner-unknown "QEMU 실행 계정" "owner: unknown account"
if [[ -e "$SB/run/owner-unknown/$DISK" ]]; then fail "owner: a disk was created anyway"
else pass "owner: ... and no disk is created"; fi
is "size: default" "$(cat "$(domain_file owner-label disk-size)" 2>/dev/null)" 128G
is "size: STEALTHVM_DISK_SIZE" "$(cat "$(domain_file disk-size disk-size)" 2>/dev/null)" 256G
refused bad-disk-size "STEALTHVM_DISK_SIZE='256'" "size: without a unit"

echo "── exit codes ─────────────────────────────────────────────────"
refused bad-action "사용법" "unknown action" 2
refused iso-missing "ISO 파일 없음" "iso: missing file"
refused iso-none "사용법" "iso: no file given" 2
succeeds iso "iso: existing file"
if called iso "attach-disk .* sdb --targetbus sata "; then pass "iso: attached to the SATA bus"
else fail "iso: not attached to the SATA bus"; fi

echo "── passthrough devices ────────────────────────────────────────"
succeeds dev-free "devices that the host does not use"
refused dev-start "nvme0n1p1" "start: a device that was mounted after define"
refused dev-mounted "nvme0n1p1" "NVMe with a mounted partition"
refused dev-btrfs "nvme0n1p1" "NVMe with a mounted btrfs"
refused dev-btrfs2 "nvme0n1p1" "NVMe that is the second disk of a btrfs"
refused dev-swap "nvme0n1p1" "NVMe with active swap"
refused dev-lvm "nvme0n1p1" "NVMe used by LVM or dm-crypt"
refused dev-multipath "nvme0n1p1" "NVMe behind native multipath"
refused dev-route "기본 경로" "NIC with the default route"
succeeds dev-disk "disk: does not touch the devices, so it does not check them"
refused dev-route6 "기본 경로" "NIC with the IPv6 default route"
refused dev-bridge "기본 경로" "NIC in a bridge with the default route"
refused dev-group "snd_hda_intel" "another device of the IOMMU group is in use"
refused dev-absent "없는 PCI 장치" "device that is not there"
refused dev-noiommu "IOMMU 그룹이 없습니다" "IOMMU is off"

finish "deploy paths gate"
