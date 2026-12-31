#!/usr/bin/env bash
# tests/check-amd-persona-coverage.sh -- StealthVM R23 SV-009 / SV-059 / SV-073.
#
# For every AMD persona the profile corpus can resolve:
#   * templates/profile-corpus.d/amd-msr/<persona>.env exists, parses, and
#     its topology/microcode fields agree with templates/profile-corpus.sh;
#   * templates/amd-pci-topology.sh has a row and a working
#     amd_<family>_emit_libvirt_fragment function whose output is a
#     table-driven <qemu:commandline> fragment for that persona;
#   * modules/33 maps amd-<family> and installs that emitter;
#   * modules/36 derives topology + microcode from the resolved persona.
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
CORPUS="${REPO_ROOT}/templates/profile-corpus.sh"
TOPO="${REPO_ROOT}/templates/amd-pci-topology.sh"
AMD_MSR_DIR="${REPO_ROOT}/templates/profile-corpus.d/amd-msr"
M33="${REPO_ROOT}/modules/33-amd-smbios.sh"
M36="${REPO_ROOT}/modules/36-amd-platform.sh"

fail=0
err() { printf 'FAIL: %s\n' "$*" >&2; fail=$(( fail + 1 )); }
ok()  { printf 'ok  : %s\n' "$*"; }

for f in "${CORPUS}" "${TOPO}" "${M33}" "${M36}"; do
    [[ -r "${f}" ]] || { echo "FAIL: missing ${f}" >&2; exit 2; }
done

# Derive the canonical AMD persona list from the corpus resolver itself
# (profile_lookup_amd's case arms) so a future persona cannot skip the gate.
mapfile -t personas < <(
    awk '
        /^profile_lookup_amd\(\)/ { in_fn = 1; next }
        in_fn && /^}/ { exit }
        in_fn && match($0, /^[ \t]*[a-z0-9-]+\)[ \t]*profile_amd_/) {
            s = $0; sub(/^[ \t]*/, "", s); sub(/\).*$/, "", s); print s
        }
    ' "${CORPUS}"
)
(( ${#personas[@]} > 0 )) || { echo "FAIL: no AMD personas parsed from ${CORPUS}" >&2; exit 2; }

# Every .env in amd-msr must correspond to a resolvable persona (no orphans).
while IFS= read -r envf; do
    [[ -n "${envf}" ]] || continue
    p="$(basename "${envf}" .env)"
    found=0
    for q in "${personas[@]}"; do [[ "${q}" == "${p}" ]] && found=1; done
    (( found == 1 )) || err "orphan AMD MSR corpus ${envf} (persona not resolvable)"
done < <(find "${AMD_MSR_DIR}" -maxdepth 1 -type f -name '*.env' | sort)

for p in "${personas[@]}"; do
    # --- corpus helper -> expected values -------------------------------
    meta="$(bash --noprofile --norc -c '
        set -u
        . "$1"
        profile_lookup_amd "$2" || exit 1
        printf "%s|%s|%s|%s|%s|%s|%s\n" \
            "${STEALTHVM_PROFILE_UCODE_REV}" "${STEALTHVM_PROFILE_CCDS}" \
            "${STEALTHVM_PROFILE_CORES_PER_CCD}" "${STEALTHVM_PROFILE_MODEL}" \
            "${STEALTHVM_PROFILE_STEPPING}" \
            "$(profile_amd_base "$2")" "$(profile_amd_int "$2")"
    ' _ "${CORPUS}" "${p}")" || { err "${p}: profile_lookup_amd failed"; continue; }
    IFS='|' read -r c_ucode c_ccds c_cpc c_model c_step base int <<<"${meta}"

    # --- SV-059: .env exists and matches the profile corpus ---------------
    envf="${AMD_MSR_DIR}/${p}.env"
    if [[ ! -r "${envf}" ]]; then
        err "${p}: missing ${envf} (module 34 would exit 66)"
        continue
    fi
    vals="$(bash --noprofile --norc -c '
        set -eu
        . "$1"
        printf "%s|%s|%s|%s|%s|%s\n" \
            "${STEALTHVM_PROFILE_PATCH_LEVEL:-}" "${STEALTHVM_PROFILE_CCDS:-}" \
            "${STEALTHVM_PROFILE_CORES_PER_CCD:-}" "${STEALTHVM_PROFILE_MODEL:-}" \
            "${STEALTHVM_PROFILE_RAPL_TDP:-}" "${STEALTHVM_PROFILE_STEPPING:-}"
    ' _ "${envf}")" || { err "${p}: ${envf} does not source"; continue; }
    IFS='|' read -r e_ucode e_ccds e_cpc e_model e_tdp e_step <<<"${vals}"
    [[ -n "${e_ucode}" ]] || { err "${p}: .env missing STEALTHVM_PROFILE_PATCH_LEVEL"; continue; }
    (( e_ucode == c_ucode )) || err "${p}: .env PATCH_LEVEL=${e_ucode} != corpus UCODE_REV=${c_ucode}"
    (( e_ccds == c_ccds )) || err "${p}: .env CCDS=${e_ccds} != corpus ${c_ccds}"
    (( e_cpc == c_cpc )) || err "${p}: .env CORES_PER_CCD=${e_cpc} != corpus ${c_cpc}"
    (( e_model == c_model )) || err "${p}: .env MODEL=${e_model} != corpus ${c_model}"
    (( e_step == c_step )) || err "${p}: .env STEPPING=${e_step} != corpus ${c_step}"
    [[ "${e_tdp}" =~ ^[0-9]+$ ]] && (( e_tdp > 0 )) || err "${p}: .env RAPL_TDP invalid ('${e_tdp}')"

    # --- SV-009 / SV-073: topology row + emitter --------------------------
    row="$(bash "${TOPO}" resolve "${p}" 2>/dev/null)" || { err "${p}: no amd-pci-topology row"; continue; }
    [[ "${row}" == *"SOCKET="* ]] || err "${p}: unexpected topology resolve output: ${row}"
    nports="$(bash --noprofile --norc -c '
        set -u
        . "$1"
        amd_topology_resolve "$2" >/dev/null || exit 1
        case "${STEALTHVM_AMD_TOPOLOGY_ROOT_PORTS}" in
            "") echo 0 ;; *) awk -F, "{print NF}" <<<"${STEALTHVM_AMD_TOPOLOGY_ROOT_PORTS}" ;;
        esac
    ' _ "${TOPO}" "${p}")" || { err "${p}: amd_topology_resolve failed"; continue; }

    emit="amd_${base}_emit_libvirt_fragment"
    out="$(bash --noprofile --norc -c '
        set -u
        . "$1"
        export STEALTHVM_PROFILE_NAME="$2"
        command -v "$3" >/dev/null 2>&1 || { echo "NOFUNC:$3" >&2; exit 1; }
        "$3"
    ' _ "${TOPO}" "${p}" "${emit}" 2>&1)" || { err "${p}: ${emit} not defined/failed"; continue; }
    [[ "${out}" == *"<qemu:commandline"* && "${out}" == *"</qemu:commandline>"* ]] \
        || err "${p}: ${emit} did not emit a qemu:commandline fragment"
    [[ "${out}" == *"profile=${p} "* || "${out}" == *"profile=${p} "* ]] \
        || err "${p}: ${emit} output does not carry profile=${p}"
    got_ports="$(grep -o 'pcie-root-port' <<<"${out}" | wc -l | tr -d ' ')"
    (( got_ports == nports && nports > 0 )) \
        || err "${p}: emitter has ${got_ports} root ports, topology row has ${nports}"
    [[ "${out}" == *"amd-psp,bus=pcie.0,addr=0x0c.0x5"* ]] \
        || err "${p}: emitter missing ECAM-legal PSP device"
    [[ "${out}" == *"virtio-net-pci,netdev=svnet0,bus=amd_gpp_bridge_"* && "${out}" == *"id=amd_virtio_net0"* ]] \
        || err "${p}: emitter missing virtio-net downstream of a GPP bridge"

    # --- module 33 persona wiring -----------------------------------------
    grep -q "amd-${base})" "${M33}" || err "${p}: modules/33 has no amd-${base} persona branch"
    grep -q "emit_fn=\"${emit}\"" "${M33}" || err "${p}: modules/33 does not select ${emit}"

    # --- module 36 persona derivation -------------------------------------
    grep -q 'STEALTHVM_AMD_TOPOLOGY_PROFILE="${STEALTHVM_AMD_PROFILE:-${STEALTHVM_PROFILE_NAME:-}}"' "${M36}" \
        || err "modules/36 no longer derives topology profile from the resolved persona"
    grep -q 'STEALTHVM_PROFILE_UCODE_REV' "${M36}" \
        || err "modules/36 no longer derives microcode from STEALTHVM_PROFILE_UCODE_REV"
done

# The old hardcoded Genoa-only values must not come back.
if grep -q 'STEALTHVM_AMD_TOPOLOGY_PROFILE:=genoa-9654' "${M36}"; then
    err "modules/36 hardcodes STEALTHVM_AMD_TOPOLOGY_PROFILE=genoa-9654 again"
fi
if grep -q '0x0A605112F' "${M36}" "${AMD_MSR_DIR}/genoa-9654.env" 2>/dev/null; then
    err "implausible 0x0A605112F microcode revision leaked back into module 36 or corpus"
fi

if (( fail == 0 )); then
    ok "AMD persona coverage: ${#personas[@]} personas (corpus .env + topology row + emitter + m33/m36 wiring)"
    exit 0
fi
printf 'FAIL: amd-persona-coverage gate: %d issue(s)\n' "${fail}" >&2
exit 1
