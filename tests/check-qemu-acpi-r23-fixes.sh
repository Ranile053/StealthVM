#!/usr/bin/env bash
# tests/check-qemu-acpi-r23-fixes.sh -- StealthVM R23 SV-052/053/054/069/070.
# Pure-static pins over patches/qemu-acpi/*.patch (no compiler/QEMU needed).
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
PD="${REPO_ROOT}/patches/qemu-acpi"
V11="${PD}/v11-dmar-cap-mask.patch"
V12="${PD}/v12-bert-pptt.patch"
V15="${PD}/v15-amd-pptt.patch"
AVB="${PD}/autovirt-base.patch"

fail=0
err() { printf 'FAIL: %s\n' "$*" >&2; fail=$(( fail + 1 )); }
ok()  { printf 'ok  : %s\n' "$*"; }

for f in "${V11}" "${V12}" "${V15}" "${AVB}"; do
    [[ -r "${f}" ]] || { echo "FAIL: missing ${f}" >&2; exit 2; }
done

# ---------------------------------------------------------------------------
# SV-052: Cache Type Structure is 28 bytes with the ACPI 6.4 Cache ID.
# ---------------------------------------------------------------------------
grep -q '^+#define STEALTHVM_PPTT_CACHE_LEN    28' "${V12}" \
    || err "v12: PPTT cache length constant changed from 28"
grep -q '^+    build_append_int_noprefix(tbl, off, 4);' "${V12}" \
    || err "v12: PPTT cache emitter no longer appends the 4-byte Cache ID"
grep -q 'stealthvm_pptt_emit_cache(table_data, 0xFF,' "${V12}" \
    || err "v12: PPTT cache flags do not set Cache ID valid (bit 7)"
grep -q 'AcpiTable table = { .sig = "PPTT", .rev = 3,' "${V12}" \
    || err "v12: PPTT revision is not 3 (needed for Cache ID)"
grep -q '^+    build_append_int_noprefix(table_data, off, 4);' "${V15}" \
    || err "v15: PPTT cache emitter no longer appends the 4-byte Cache ID"
grep -q 'build_append_int_noprefix(table_data, 0xFF, 4);' "${V15}" \
    || err "v15: PPTT cache flags do not set Cache ID valid (bit 7)"
grep -q 'build_append_int_noprefix(table_data, 28, 1);' "${V15}" \
    || err "v15: PPTT cache length is not 28"

# ---------------------------------------------------------------------------
# SV-053: Processor node Length = 20 + 4*num_private in v12.
# ---------------------------------------------------------------------------
grep -q '^+    uint32_t len = STEALTHVM_PPTT_PROC_LEN + 4 \* num_private;' "${V12}" \
    || err "v12: processor node length does not include private-resource refs"
grep -q '^+    build_append_int_noprefix(tbl, len, 1);' "${V12}" \
    || err "v12: processor node does not emit the computed length"
if grep -q '^+    build_append_int_noprefix(tbl, STEALTHVM_PPTT_PROC_LEN, 1);' "${V12}"; then
    err "v12: static PROCESSOR_LEN emission came back"
fi

# ---------------------------------------------------------------------------
# SV-054: BERT buffer from tables->hardware_errors + linker relocation.
# ---------------------------------------------------------------------------
grep -q '^+    region_off = tables->hardware_errors->len;' "${V12}" \
    || err "v12: BERT region is not carved from tables->hardware_errors"
grep -q '^+    bios_linker_loader_alloc(linker, STEALTHVM_BERT_FW_CFG_FILE,' "${V12}" \
    || err "v12: BERT hardware_errors blob has no linker alloc command"
grep -q '^+    bios_linker_loader_add_pointer(linker, ACPI_BUILD_TABLE_FILE,' "${V12}" \
    || err "v12: BERT region address has no linker pointer relocation"
grep -q 'fw_cfg_add_file(x86ms->fw_cfg, STEALTHVM_BERT_FW_CFG_FILE,' "${V12}" \
    || err "v12: etc/hardware_errors fw_cfg blob is not exposed to firmware"
if grep -q '^+.*tables->linker->cmd_blob' "${V12}"; then
    err "v12: BERT still carves bytes from the linker command blob"
fi
if grep -q '^+    build_append_int_noprefix(table_data, region_off, 8);' "${V12}"; then
    err "v12: BERT still writes a raw region offset as the guest address"
fi
grep -q '^+#define STEALTHVM_BERT_FW_CFG_FILE  "etc/hardware_errors"' "${V12}" \
    || err "v12: BERT fw_cfg file name is not etc/hardware_errors"

# ---------------------------------------------------------------------------
# SV-069: get_mimic_pci_name() is actually called by the PCI bus walk and by
# every name producer/reference that must agree with it.
# ---------------------------------------------------------------------------
calls="$(grep -c '^+.*[^a-zA-Z_]get_mimic_pci_name(name, ' "${AVB}" || true)"
calls="${calls//[^0-9]/}"
(( calls >= 5 )) || err "autovirt-base: get_mimic_pci_name() has only ${calls} call site(s)"
grep -q '^+        /\* start to compose PCI device descriptor (R23 SV-069: MCHC etc.) \*/' "${AVB}" \
    || err "autovirt-base: build_append_pci_bus_devices() was not wired"
grep -q '^+        dev = aml_device("%s", name);' "${AVB}" \
    || err "autovirt-base: build_append_pci_bus_devices() still emits Sxx names"
grep -q '^+        build_append_pcihp_notify_entry(notify_method, bus, slot);' "${AVB}" \
    || err "autovirt-base: hotplug notify entry does not receive bus/mimic names"
grep -q '^+        aml_append(method, aml_name("\^%s.PCNT", name));' "${AVB}" \
    || err "autovirt-base: PCNT reference does not use the mimic name"
grep -q 'g_snprintf(name, 8, "MCHC")' "${AVB}" \
    || err "autovirt-base: MCHC naming helper lost"

# ---------------------------------------------------------------------------
# SV-070: DMAR CAP uses AND+OR transform, not a pure AND mask.
# ---------------------------------------------------------------------------
grep -q '^+    s->cap  = stealthvm_vtd_cap_shape(s);' "${V11}" \
    || err "v11: CAP is not shaped by stealthvm_vtd_cap_shape()"
if grep -q '^+    s->cap  &= stealthvm_vtd_cap_mask();' "${V11}"; then
    err "v11: old AND-only CAP mask is still applied"
fi
grep -q '^+    other = target & ~(STEALTHVM_VTD_CAP_FRO_MASK |' "${V11}" \
    || err "v11: CAP transform has no OR-side target bits"
grep -q '^+    return keep | sagaw | other;' "${V11}" \
    || err "v11: CAP transform does not combine native keep with target bits"
grep -q '0x00000000C0000810ULL' "${V11}" \
    || err "v11: consumer target silhouette missing"
grep -q 'STEALTHVM_VTD_CAP_FRO_MASK' "${V11}" \
    || err "v11: fixed FRO geometry mask missing"
grep -q 'sagaw = target & native & VTD_CAP_SAGAW_MASK;' "${V11}" \
    || err "v11: SAGAW is not intersected with widths QEMU actually supports"

if (( fail == 0 )); then
    ok "QEMU ACPI R23 fixes: PPTT lengths/cache-id, BERT linker region, mimic names, DMAR AND+OR"
    exit 0
fi
printf 'FAIL: qemu-acpi-r23-fixes gate: %d issue(s)\n' "${fail}" >&2
exit 1
