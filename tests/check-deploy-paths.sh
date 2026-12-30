#!/usr/bin/env bash
# tests/check-deploy-paths.sh -- deployment paths of modules/07 that
# check-deploy-resources.sh does not cover: first installation, redefining a
# domain that was never started, disk owner and size, and exit codes; settings
# that changed after module 06 or define (H1), passthrough devices that the host
# is using (H2), the definition that a start really uses (M13), lookups that fail
# (M14), the UUID that module 06 stored (M11) and incomplete reports (M15).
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
mkdir -p "$T/opt/qa-reports"
"$PY" -B -I "$ROOT/tests/make-finalize-report.py" "$T/opt/qa-reports/qa-xml-finalize.json" \
    'image_identity.vm_name="qa-xml"' "image_identity.vm_uuid=\"$UUID\"" || setup_error "no finalize report"

# A host whose passthrough devices are free: 01:00 GPU, 02:00 and 05:00 NVMe,
# 03:00 NIC. The host itself uses eth0. fake_pci_names in sandbox-tools.sh lets
# the module find directories without a colon in the name.
H="$T/host"
PCI=sys/bus/pci/devices
device() {   # device BDF CLASS DRIVER [GROUP]
    local dir="$H/$PCI/${1//:/_}" member
    mkdir -p "$dir"
    echo "$2" > "$dir/class"
    printf 'DRIVER=%s\n' "$3" > "$dir/uevent"
    for member in ${4:-$1}; do mkdir -p "$dir/iommu_group/devices/${member//:/_}"; done
}
group="0000:00:01.0 0000:01:00.0 0000:01:00.1"
device 0000:00:01.0 0x060400 pcieport "$group"
device 0000:01:00.0 0x030000 vfio-pci "$group"
device 0000:01:00.1 0x040300 vfio-pci "$group"
device 0000:02:00.0 0x010802 nvme
device 0000:05:00.0 0x010802 nvme
device 0000:03:00.0 0x020000 igb
for entry in 0000_01_00.0:2684 0000_01_00.1:22ba; do
    echo 0x10de > "$H/$PCI/${entry%:*}/vendor"
    echo "0x${entry#*:}" > "$H/$PCI/${entry%:*}/device"
done
echo 0 > "$H/$PCI/0000_01_00.0/boot_vga"
mkdir -p "$H/$PCI/0000_02_00.0/nvme/nvme0/nvme0n1/queue" "$H/$PCI/0000_03_00.0/net/eth1" \
    "$H"/sys/class/net/{eth0,eth1} "$H/proc/net" "$H/dev"
echo 259:0 > "$H/$PCI/0000_02_00.0/nvme/nvme0/nvme0n1/dev"
echo free > "$H/dev/nvme0n1"
printf 'Iface Destination Gateway Flags RefCnt Use Metric Mask MTU Window IRTT\neth0 00000000 0100A8C0 0003 0 0 100 00000000 0 0 0\neth1 0000A8C0 00000000 0001 0 0 100 00FFFFFF 0 0 0\n' \
    > "$H/proc/net/route"
printf '%032d 00 %032d 00 %032d 0400 1 0 00000003 eth0\n%032d 00 %032d 00 %032d ffff 1 0 00200200 lo\n' 0 0 0 0 0 0 \
    > "$H/proc/net/ipv6_route"
default_route() { sed -i "s/^eth0/$1/" "$R/host/proc/net/route"; }   # default_route INTERFACE
above() { mkdir -p "$R/host/sys/class/net/$1/upper_$2" "$R/host/sys/class/net/$2"; }   # above LOWER UPPER
busy_disk() { echo busy > "$R/host/dev/nvme0n1"; }

# deployed [CONTENT]: the domain of $R is defined with the XML of module 06 and has a disk
deployed() { cp "$R/opt/qa-xml.xml" "$R/domain/defined.xml"; echo "${1:-disk}" > "$R/$DISK"; }
# take RUN FILE: put the XML that module 06 made in another run into $R as FILE
take() { sed "s#$SB/run/$1/#$R/#g" "$SB/run/$1/opt/qa-xml.xml" > "$R/$2"; }
# deploy NAME ACTION [ARGUMENT...]: module 07 in the root of NAME
deploy() {
    [[ ! -e "$SB/run/$1/$DISK" ]] || cp "$SB/run/$1/$DISK" "$SB/run/$1/disk-before"
    start_module "$1" 07-deploy.sh "${@:2}"
}

GPU=(GPU_PCI=01:00.0 GPU_VENDOR_ID=10de GPU_DEVICE_ID=2684)
AUDIO=(GPU_AUDIO_PCI=01:00.1 GPU_AUDIO_DEVICE_ID=22ba)
sources=(base passed-through gpu nvme nic)
for name in "${sources[@]}"; do
    fixture "$name"
    case "$name" in
        passed-through) conf "${GPU[@]}" "${AUDIO[@]}" NVME_PCI=02:00.0 NIC_PCI=03:00.0 ;;
        gpu) conf "${GPU[@]}" ;;
        nvme) conf NVME_PCI=02:00.0 ;;
        nic) conf NIC_PCI=03:00.0 ;;
    esac
    start_module "$name" 06-xml-generate.sh
done
wait
for name in "${sources[@]}"; do
    [[ "$(rc_of "$name")" == 0 ]] || { log_tail "$name"; setup_error "module 06 failed for $name"; }
done

# ── runs ───────────────────────────────────────────────────────────────────
ISO="AT&T 'x64' \"24H2\".iso"
fixture no-report base; rm -r "$R/opt/qa-reports"; deploy no-report all
fixture install base; rm -r "$R/opt/qa-reports"; : > "$R/$ISO"; deploy install install "$R/$ISO"
fixture install-gpu passed-through; : > "$R/w.iso"; deploy install-gpu install "$R/w.iso"
fixture install-nvme nvme; : > "$R/w.iso"; deploy install-nvme install "$R/w.iso"
fixture install-deployed base; deployed; : > "$R/w.iso"; deploy install-deployed install "$R/w.iso"
fixture install-disk base; echo keep > "$R/$DISK"; : > "$R/w.iso"; deploy install-disk install "$R/w.iso"
fixture install-missing base; deploy install-missing install "$R/none.iso"
fixture install-noiso base; deploy install-noiso install

fixture never-started base; deployed; deploy never-started define
fixture has-nvram base; deployed; echo vars > "$R/$NVRAM"; deploy has-nvram define
fixture nvram-unknown base; deployed; echo "$R/$NVRAM" > "$R/blind"; deploy nvram-unknown define
fixture disk-unknown base; echo "$R/$DISK" > "$R/blind"; deploy disk-unknown all
fixture disk-unknown-install base; echo "$R/$DISK" > "$R/blind"; : > "$R/w.iso"
deploy disk-unknown-install install "$R/w.iso"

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

# Settings that changed after module 06, with a disk file of the previous setup. A
# start gets the definition of FROM although module 06 has made the one of NEW since.
changed() {   # changed NAME FROM NEW SETTING...
    local action
    for action in all define disk start install; do
        fixture "$1-$action" "$2"
        deployed old
        conf "${@:4}"
        case "$action" in
            start) take "$3" opt/qa-xml.xml; deploy "$1-$action" start ;;
            install) rm "$R/domain/defined.xml"; : > "$R/w.iso"; deploy "$1-$action" install "$R/w.iso" ;;
            *) deploy "$1-$action" "$action" ;;
        esac
    done
}
changed file-to-nvme base nvme NVME_PCI=02:00.0
changed nvme-to-file nvme base
changed other-nvme nvme nvme NVME_PCI=05:00.0
fixture nic-added base; conf NIC_PCI=03:00.0; deploy nic-added all
fixture nic-removed nic; conf; deploy nic-removed all

fixture dev-free passed-through; deploy dev-free all
fixture dev-start passed-through; deployed; busy_disk; deploy dev-start start
fixture dev-busy passed-through; busy_disk; deploy dev-busy all
fixture dev-multipath passed-through; busy_disk
mkdir -p "$R"/host/sys/class/nvme-subsystem/nvme-subsys0/{nvme0,nvme0n1}
rm -r "${R:?}/host/$PCI/0000_02_00.0/nvme/nvme0/nvme0n1"; deploy dev-multipath all
fixture dev-nonode passed-through; rm "$R/host/dev/nvme0n1"; deploy dev-nonode all
fixture dev-ahci passed-through; echo 0x010601 > "$R/host/$PCI/0000_02_00.0/class"; deploy dev-ahci all
fixture dev-route passed-through; default_route eth1; deploy dev-route all
fixture dev-disk passed-through; default_route eth1; deploy dev-disk disk
fixture dev-route6 passed-through; sed -i 's/eth0/eth1/' "$R/host/proc/net/ipv6_route"; deploy dev-route6 all
fixture dev-bridge passed-through; above eth1 bond0; above bond0 br0; default_route br0; deploy dev-bridge all
fixture dev-bridge-start passed-through; deployed; above eth1 bond0; above bond0 br0; default_route br0
deploy dev-bridge-start start
fixture dev-vlan passed-through; above eth1 eth1.10; default_route eth1.10; deploy dev-vlan define
fixture dev-other passed-through; above eth1 br1; deploy dev-other all
fixture dev-late passed-through; echo 'sed -i "s/^eth0/eth1/" "$T_ROOT/host/proc/net/route"' > "$R/after-define"
deploy dev-late all
fixture dev-unreadable passed-through; : > "$R/host/sys/class/net/eth1/unreadable"; deploy dev-unreadable all
fixture dev-group gpu; echo DRIVER=snd_hda_intel > "$R/host/$PCI/0000_01_00.1/uevent"; deploy dev-group all
fixture dev-absent passed-through; rm -r "${R:?}/host/$PCI/0000_03_00.0"; deploy dev-absent all
fixture dev-noiommu passed-through; rm -r "${R:?}/host/$PCI"/*/iommu_group; deploy dev-noiommu all
fixture dev-extra base; deployed; take nic domain/defined.xml; default_route eth1; deploy dev-extra start

# The managed save image and the stored definition differ.
fixture saved base; deployed; take base domain/saved.xml; rm "$R/opt/qa-xml.xml"; deploy saved start
fixture saved-nic base; deployed; take nic domain/saved.xml; default_route eth1; deploy saved-nic start
fixture saved-free base; take nic domain/defined.xml; echo disk > "$R/$DISK"; take base domain/saved.xml
default_route eth1; deploy saved-free start
fixture saved-install base; deployed; take base domain/saved.xml
sed -i "s#^    </stealthvm:config>#      $MARK\n&#" "$R/domain/saved.xml"; deploy saved-install start
fixture saved-sgx base; deployed; take base domain/saved.xml
sed -i "s#^  </devices>#    <memory model='sgx-epc'></memory>\n&#" "$R/domain/saved.xml"; deploy saved-sgx start
fixture saved-pv base; deployed; take base domain/saved.xml
sed -i 's/kvm-pv-enforce-cpuid=on/kvm-pv-enforce-cpuid=off/' "$R/domain/saved.xml"; deploy saved-pv start
fixture saved-other-disk base; deployed; take base domain/saved.xml
sed -i 's#qa-xml\.qcow2#other.qcow2#' "$R/domain/saved.xml"; deploy saved-other-disk start
fixture saved-unreadable base; deployed; take base domain/saved.xml; echo managedsave-dumpxml > "$R/virsh-fails"
deploy saved-unreadable start
fixture saved-unknown base; deployed; echo list > "$R/virsh-fails"; deploy saved-unknown start

# An empty SMBIOS_SYS_UUID is the one that module 06 stored.
fixture uuid-stored base; conf SMBIOS_SYS_UUID=; deploy uuid-stored all
fixture uuid-missing base; conf SMBIOS_SYS_UUID= 'sed -i "/^SMBIOS_SYS_UUID=/d" "$STEALTHVM_IDENTITY_FILE"'
deploy uuid-missing all

fixture short-report base
printf '{"schema":"stealthvm.qa-finalize","overall_pass":true,"generated_utc":"%s","image_identity":{"vm_name":"qa-xml","vm_uuid":"%s"}}\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$UUID" > "$R/opt/qa-reports/qa-xml-finalize.json"
deploy short-report all
wait

# ── results ────────────────────────────────────────────────────────────────
domain_file() { printf '%s' "$SB/run/$1/domain/$2"; }
called() { grep -q -- "^$2" "$(domain_file "$1" calls)" 2>/dev/null; }
# same_disk NAME: the run left the disk file as it found it, or created none
same_disk() {
    local dir="$SB/run/$1"
    if [[ -e "$dir/disk-before" ]]; then cmp -s "$dir/disk-before" "$dir/$DISK"
    else [[ ! -e "$dir/$DISK" && ! -e "$dir/domain/disk-size" ]]; fi
}
# succeeds NAME LABEL
succeeds() {
    if [[ "$(rc_of "$1")" == 0 ]]; then pass "$2"; return 0; fi
    fail "$2: rc=$(rc_of "$1")"
    log_tail "$1"
    return 1
}
# refused NAME TEXT LABEL [RC]: failed, said TEXT, created, defined and started nothing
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
    elif ! same_disk "$1"; then
        fail "$3: refused only after the disk file was created or changed"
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
if succeeds install-nvme "install: on an NVMe SSD"; then
    if same_disk install-nvme; then pass "install: ... without a disk file"; else fail "install: a disk file next to the NVMe"; fi
fi
refused install-deployed "이미 배포한" "install: over a deployed domain"
refused install-disk "디스크가 이미 있습니다" "install: over an existing disk"
refused install-missing "ISO 파일 없음" "install: missing ISO"
refused install-noiso "사용법" "install: no ISO given" 2

# The same VM after the installation: resume, then a report arrives.
if [[ "$(rc_of install)" == 0 && "$(rc_of install-nvme)" == 0 ]]; then
    again() { rm -f "$R/domain/"{running,calls,disk-size} "$R/disk-before"; }
    reported() { cp -r "$T/opt/qa-reports" "$R/opt/"; }
    fixture install-again install; again; deploy install-again install "$R/$ISO"
    fixture install-start install; again; reported; deploy install-start start
    fixture install-done install; again; reported; echo vars > "$R/$NVRAM"; deploy install-done all
    # The installation was on the NVMe. The disk file belongs to something else.
    fixture install-foreign install-nvme; again; conf; take base opt/qa-xml.xml; echo foreign > "$R/$DISK"
    deploy install-foreign install "$R/w.iso"
    wait
    succeeds install-again "install: can be continued after a shutdown"
    refused install-start "최초 설치용" "start: with the definition for the installation"
    refused install-foreign "디스크가 이미 있습니다" "install: continued on a disk file that this installation did not use"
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
refused disk-unknown "확인할 수 없습니다" "all: it cannot be determined whether there is a disk"
refused disk-unknown-install "확인할 수 없습니다" "install: it cannot be determined whether there is a disk"

echo "── disk owner and size ────────────────────────────────────────"
owner() { cat "$(domain_file "$1" owner)" 2>/dev/null; }
is "owner: account that libvirt reports" "$(owner owner-label)" 64055:108
is "owner: qemu.conf" "$(owner owner-conf)" svc:svcgroup
is "owner: Fedora account" "$(owner owner-fedora)" qemu:qemu
is "owner: Debian account" "$(owner owner-debian)" libvirt-qemu:kvm
refused owner-unknown "QEMU 실행 계정" "owner: unknown account"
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

echo "── settings changed after module 06 or define (H1) ────────────"
for action in all define disk start install; do
    refused "file-to-nvme-$action" "NVME_PCI=0000:02:00.0" "$action: NVME_PCI set, definition with the old disk file"
    refused "nvme-to-file-$action" "현재 설정" "$action: NVME_PCI removed, definition with the SSD"
    refused "other-nvme-$action" "NVME_PCI=0000:05:00.0" "$action: another NVME_PCI than in the definition"
done
refused nic-added "NIC_PCI=0000:03:00.0" "all: a NIC that is not in the definition"
refused nic-removed "0000:03:00.0" "all: a NIC in the definition that is no longer configured"

echo "── passthrough devices (H2) ───────────────────────────────────"
succeeds dev-free "devices that the host does not use"
refused dev-start "/dev/nvme0n1 is mounted or held by the host" "start: an SSD that was mounted after define"
refused dev-busy "/dev/nvme0n1 is mounted or held by the host" "NVMe that the host uses"
refused dev-multipath "/dev/nvme0n1 is mounted or held by the host" "NVMe behind native multipath"
refused dev-nonode "/dev/nvme0n1 could not be checked" "NVMe without a device node"
refused dev-ahci "not an NVMe controller" "SATA controller as NVME_PCI"
refused dev-route "the default route uses eth1" "NIC with the default route"
succeeds dev-disk "disk: does not touch the devices, so it does not check them"
refused dev-route6 "the default route uses eth1" "NIC with the IPv6 default route"
refused dev-bridge "the default route uses eth1 through br0" "NIC in a bond in a bridge with the default route"
refused dev-bridge-start "the default route uses eth1 through br0" "start: ... after define"
refused dev-vlan "the default route uses eth1 through eth1.10" "define: NIC with the default route on a VLAN"
succeeds dev-other "NIC in a bridge without the default route"
if [[ "$(rc_of dev-late)" != 0 ]] && called dev-late "define " && ! called dev-late "start " &&
    grep -qF "the default route uses eth1" "$SB/run/dev-late/log"; then
    pass "all: a route that moved to the NIC after define: not started"
else
    fail "all: a route that moved to the NIC after define: rc=$(rc_of dev-late)"
    log_tail dev-late
fi
refused dev-unreadable "cannot check the PCI devices" "interfaces above the NIC cannot be listed"
refused dev-group "0000:01:00.1 (snd_hda_intel)" "another device of the IOMMU group is in use"
refused dev-absent "no such PCI device: NIC_PCI=0000:03:00.0" "device that is not there"
refused dev-noiommu "IOMMU 그룹이 없습니다" "IOMMU is off"
refused dev-extra "hostdev=0000:03:00.0 is in use" "start: a device that was added to the stored definition"

echo "── the definition that a start uses (M13) ─────────────────────"
succeeds saved "start: a managed save image, without the file of module 06"
refused saved-nic "the default route uses eth1" "start: a NIC in use that only the image has"
succeeds saved-free "start: a NIC in use that only the stored definition has"
refused saved-install "최초 설치용" "start: an image from the installation"
refused saved-sgx "SGX" "start: an image with another SGX setting"
refused saved-pv "PV enforcement" "start: an image without PV enforcement"
refused saved-other-disk "other.qcow2" "start: an image with another disk"
refused saved-unreadable "검증 불가" "start: the image cannot be read"
refused saved-unknown "검증 불가" "start: it cannot be determined whether there is an image"

echo "── identity and report (M11, M15) ─────────────────────────────"
succeeds uuid-stored "all: an empty SMBIOS_SYS_UUID is the UUID that module 06 stored"
refused uuid-missing "06-xml-generate.sh" "all: no UUID in the settings or the identity store"
refused short-report "인정할 수 없음(schema_version missing" "all: a report without the required fields"

finish "deploy paths gate"
