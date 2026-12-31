#!/usr/bin/env bash
# tests/check-edid-serial-scope.sh -- R24 M3 regression for module 40.
#
# M3: edid_gpu_serial_from_nvidia_smi used to take GPU #0's serial and ignore
# GPU_PCI (so a multi-GPU host could seed the EDID from the HOST GPU), and the
# provenance label reported auto:nvidia-smi merely because nvidia-smi was
# installed, even when the serial actually came from sysfs. This gate drives the
# module's LIB-exported helpers against a stubbed nvidia-smi that knows two GPUs and
# answers each query with the serial of the GPU that was really asked for.
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
M40="${REPO_ROOT}/modules/40-edid-profile.sh"

fail=0
err() { printf 'FAIL: %s\n' "$*" >&2; fail=$(( fail + 1 )); }
ok()  { printf 'ok  : %s\n' "$*"; }
eq()  { if [[ "$2" == "$3" ]]; then ok "$1"; else err "$1: got '$2', want '$3'"; fi; }

[[ -r "${M40}" ]] || { echo "FAIL: missing ${M40}" >&2; exit 2; }

tmp="$(mktemp -d)"
trap 'rm -rf -- "${tmp}"' EXIT
source "${REPO_ROOT}/tests/sandbox-tools.sh"; deny_host_tools "${tmp}/denied"   # H3
mkdir -p "${tmp}/bin"
# Stub nvidia-smi. GPU 0000:02:00.0 belongs to the host, 0000:01:00.0 to the VM. With
# NVSMI_SCOPED_EMPTY=1 the VM's GPU is bound to vfio and has no serial here. A query
# without --id= lists every GPU, the host's first; an unknown id is an error, as in the
# real tool. Every call is recorded.
cat > "${tmp}/bin/nvidia-smi" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${0%/*}/calls"
id=all query=""
for a in "$@"; do
    case "$a" in
        --id=*) id="${a#--id=}" ;;
        --query-gpu=*) query="${a#--query-gpu=}" ;;
        --format=csv,noheader) ;;
        *) echo "Invalid combination of input arguments: $a" >&2; exit 2 ;;
    esac
done
[[ "$query" == serial ]] || { echo "unexpected query '$query'" >&2; exit 2; }
vm=VMGPUSERIAL; [[ "${NVSMI_SCOPED_EMPTY:-0}" != 1 ]] || vm=""
case "$id" in
    all)          printf '%s\n' HOSTGPUSERIAL "$vm" ;;
    0000:01:00.0) [[ -z "$vm" ]] || printf '%s\n' "$vm" ;;
    0000:02:00.0) echo HOSTGPUSERIAL ;;
    *)            echo "No devices were found"; exit 6 ;;
esac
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
eq "M3: the query for GPU_PCI returns that GPU's serial" "${s}" VMGPUSERIAL
eq "M3: it asked for exactly that GPU" "$(cat "${tmp}/bin/calls")" "--id=0000:01:00.0 --query-gpu=serial --format=csv,noheader"
s="$(drive 'GPU_PCI=0000:02:00.0 edid_gpu_serial_from_nvidia_smi')" || true
eq "M3: another GPU_PCI returns the other serial" "${s}" HOSTGPUSERIAL
rc=0
s="$(drive 'GPU_PCI=0000:09:00.0 edid_gpu_serial_from_nvidia_smi')" || rc=$?
if (( rc != 0 )) && [[ "${s}" != *GPUSERIAL* ]]; then ok "M3: an unknown GPU has no serial"
else err "M3: an unknown GPU gave rc=${rc} serial='${s}'"; fi

# ── 2. a vfio-bound (scoped-empty) GPU makes the function fail, not fall back
#      to the host GPU serial ────────────────────────────────────────────────
rc=0
s2="$(drive 'GPU_PCI=0000:01:00.0 NVSMI_SCOPED_EMPTY=1 edid_gpu_serial_from_nvidia_smi')" || rc=$?
if [[ -z "${s2}" && "${rc}" -ne 0 ]]; then ok "M3: vfio-bound GPU (scoped-empty) fails closed instead of using the host serial"
else err "M3: scoped-empty nvidia-smi should fail (rc!=0, no serial); got rc=${rc} serial='${s2}'"; fi

# ── 3. source label reflects the ACTUAL source, not merely 'installed' ───────
# auto + nvidia-smi present but scoped-empty + a sysfs serial => auto:sysfs.
vfio='GPU_SERIAL_SOURCE=auto GPU_PCI=0000:01:00.0 NVSMI_SCOPED_EMPTY=1 GPU_SERIAL_SYSFS_PATH='"${tmp}"'/sysfs_serial'
eq "M3: the label names sysfs when nvidia-smi has no serial" "$(drive "${vfio} edid_gpu_serial_source_label" || true)" auto:sysfs
eq "M3: and the serial does come from sysfs" "$(drive "${vfio} edid_resolve_gpu_serial" || true)" SYSFSSERIAL

# ── 4. when nvidia-smi DOES serve the GPU, label is auto:nvidia-smi ──────────
eq "M3: the label names nvidia-smi when it serves the GPU" \
    "$(drive 'GPU_SERIAL_SOURCE=auto GPU_PCI=0000:01:00.0 edid_gpu_serial_source_label' || true)" auto:nvidia-smi

if (( fail == 0 )); then
    ok "EDID serial scope/provenance (M3): all checks clean"
    exit 0
fi
printf 'FAIL: check-edid-serial-scope: %d issue(s)\n' "${fail}" >&2
exit 1
