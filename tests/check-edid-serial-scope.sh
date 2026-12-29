#!/usr/bin/env bash
# tests/check-edid-serial-scope.sh -- R24 M3 regression for module 40.
#
# M3: edid_gpu_serial_from_nvidia_smi used to take GPU #0's serial and ignore
# GPU_PCI (so a multi-GPU host could seed the EDID from the HOST GPU), and the
# provenance label reported auto:nvidia-smi merely because nvidia-smi was
# installed, even when the serial actually came from sysfs. This gate drives the
# module's LIB-exported helpers against a stubbed nvidia-smi.
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
M40="${REPO_ROOT}/modules/40-edid-profile.sh"

fail=0
err() { printf 'FAIL: %s\n' "$*" >&2; fail=$(( fail + 1 )); }
ok()  { printf 'ok  : %s\n' "$*"; }

[[ -r "${M40}" ]] || { echo "FAIL: missing ${M40}" >&2; exit 2; }

tmp="$(mktemp -d)"
trap 'rm -rf -- "${tmp}"' EXIT
mkdir -p "${tmp}/bin"
# Stub nvidia-smi: prints VMGPUSERIAL only for a GPU_PCI-scoped (--id=) query,
# HOSTGPUSERIAL otherwise; emits nothing scoped when NVSMI_SCOPED_EMPTY=1
# (models a vfio-bound passthrough GPU that nvidia-smi cannot see).
cat > "${tmp}/bin/nvidia-smi" <<'STUB'
#!/usr/bin/env bash
scoped=0
for a in "$@"; do case "$a" in --id=*) scoped=1 ;; esac; done
if [[ "$scoped" == 1 ]]; then
    [[ "${NVSMI_SCOPED_EMPTY:-0}" == "1" ]] && exit 0
    printf 'VMGPUSERIAL\n'
else
    printf 'HOSTGPUSERIAL\n'
fi
STUB
chmod +x "${tmp}/bin/nvidia-smi"
printf 'SYSFSSERIAL\n' > "${tmp}/sysfs_serial"

drive() { # run a snippet with module 40 helpers loaded (LIB mode)
    PATH="${tmp}/bin:${PATH}" STEALTHVM_LIB=1 STEALTHVM_ROOT="${REPO_ROOT}" \
        bash --noprofile --norc -c '
            set -u
            # shellcheck disable=SC1090
            source "$1" >/dev/null 2>&1
            shift
            eval "$*"
        ' _ "${M40}" "$@"
}

# ── 1. nvidia-smi query is scoped to GPU_PCI (not GPU #0) ────────────────────
s="$(drive 'GPU_PCI=0000:01:00.0 edid_gpu_serial_from_nvidia_smi')" || true
[[ "${s}" == "VMGPUSERIAL" ]] \
    || err "M3: scoped query returned '${s}' (want VMGPUSERIAL; HOSTGPUSERIAL would mean GPU_PCI ignored)"
ok "M3: nvidia-smi serial query is scoped to GPU_PCI"

# ── 2. a vfio-bound (scoped-empty) GPU makes the function fail, not fall back
#      to the host GPU serial ────────────────────────────────────────────────
rc=0
s2="$(drive 'GPU_PCI=0000:01:00.0 NVSMI_SCOPED_EMPTY=1 edid_gpu_serial_from_nvidia_smi')" || rc=$?
[[ -z "${s2}" && "${rc}" -ne 0 ]] \
    || err "M3: scoped-empty nvidia-smi should fail (rc!=0, no serial); got rc=${rc} serial='${s2}'"
ok "M3: vfio-bound GPU (scoped-empty) fails closed instead of using the host serial"

# ── 3. source label reflects the ACTUAL source, not merely 'installed' ───────
# auto + nvidia-smi present but scoped-empty + a sysfs serial => auto:sysfs.
lbl="$(drive 'GPU_SERIAL_SOURCE=auto GPU_PCI=0000:01:00.0 NVSMI_SCOPED_EMPTY=1 GPU_SERIAL_SYSFS_PATH='"${tmp}"'/sysfs_serial edid_gpu_serial_source_label')" || true
[[ "${lbl}" == "auto:sysfs" ]] \
    || err "M3: label '${lbl}' wrong (want auto:sysfs; auto:nvidia-smi = pre-fix 'installed' bug)"
val="$(drive 'GPU_SERIAL_SOURCE=auto GPU_PCI=0000:01:00.0 NVSMI_SCOPED_EMPTY=1 GPU_SERIAL_SYSFS_PATH='"${tmp}"'/sysfs_serial edid_resolve_gpu_serial')" || true
[[ "${val}" == "SYSFSSERIAL" ]] \
    || err "M3: auto resolve returned '${val}' (want SYSFSSERIAL from the sysfs fallback)"
ok "M3: provenance label matches the source that actually produced the serial"

# ── 4. when nvidia-smi DOES serve the GPU, label is auto:nvidia-smi ──────────
lbl2="$(drive 'GPU_SERIAL_SOURCE=auto GPU_PCI=0000:01:00.0 edid_gpu_serial_source_label')" || true
[[ "${lbl2}" == "auto:nvidia-smi" ]] \
    || err "M3: label '${lbl2}' wrong when nvidia-smi serves the GPU (want auto:nvidia-smi)"
ok "M3: label is auto:nvidia-smi when the scoped query yields a serial"

if (( fail == 0 )); then
    ok "EDID serial scope/provenance (M3): all checks clean"
    exit 0
fi
printf 'FAIL: check-edid-serial-scope: %d issue(s)\n' "${fail}" >&2
exit 1
