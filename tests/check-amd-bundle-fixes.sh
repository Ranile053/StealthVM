#!/usr/bin/env bash
# tests/check-amd-bundle-fixes.sh -- R24 C2/H1/H2/H3/H4/M1/L1 regression.
#
# Proves the AMD Zen4/Zen5 persona bundle (modules 33..36 + topology) no longer
# dies on deployed defaults. Where a fix lives behind a root/sysfs gate that
# cannot be exercised unprivileged, the functional heart (shared helper) is run
# and the module wiring is asserted statically.
#
# Module 34 writes to /sys/kernel/stealthvm, so it runs only as a sandbox copy
# whose host paths all point into a temporary directory (module-sandbox.sh
# refuses to start if one is left). Running this as root changes nothing.
#
# Exit: 0 all pass, 1 at least one failure, 2 setup error.
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
LIB="${REPO_ROOT}/lib/profile-env.sh"
TOPO="${REPO_ROOT}/templates/amd-pci-topology.sh"
M33="${REPO_ROOT}/modules/33-amd-smbios.sh"
M34="${REPO_ROOT}/modules/34-amd-msr-shaping.sh"
M35="${REPO_ROOT}/modules/35-amd-acpi-deep.sh"
M36="${REPO_ROOT}/modules/36-amd-platform.sh"

fail=0
err() { printf 'FAIL: %s\n' "$*" >&2; fail=$(( fail + 1 )); }
ok()  { printf 'ok  : %s\n' "$*"; }

M29="${REPO_ROOT}/modules/29-profile-coherence.sh"
M37="${REPO_ROOT}/modules/37-amd-ibs-shaping.sh"
M38="${REPO_ROOT}/modules/38-amd-rapl.sh"
SIDECHAN_ENV="${REPO_ROOT}/templates/sidechan/profile-env"

for f in "${LIB}" "${TOPO}" "${M29}" "${M33}" "${M34}" "${M35}" "${M36}" "${M37}" "${M38}" "${SIDECHAN_ENV}"; do
    [[ -r "${f}" ]] || { echo "FAIL: missing ${f}" >&2; exit 2; }
done

# ── C2: STEALTHVM_PERSONA derived from the single profile authority ───────────
persona_out="$(bash --noprofile --norc -c '
    set -u
    . "$1"
    for n in genoa-9654 genoa-9354 bergamo-9754 siena-8534pn turin-9755 adl-p off bogus; do
        if p="$(stealthvm_persona_from_profile "$n")"; then printf "%s=%s\n" "$n" "$p"
        else printf "%s=<none>\n" "$n"; fi
    done
' _ "${LIB}")" || err "stealthvm_persona_from_profile failed to load"
grep -q '^genoa-9654=amd-genoa$'    <<<"${persona_out}" || err "C2: genoa-9654 -> amd-genoa not derived"
grep -q '^bergamo-9754=amd-bergamo$'<<<"${persona_out}" || err "C2: bergamo-9754 -> amd-bergamo not derived"
grep -q '^siena-8534pn=amd-siena$'  <<<"${persona_out}" || err "C2: siena-8534pn -> amd-siena not derived"
grep -q '^turin-9755=amd-turin$'    <<<"${persona_out}" || err "C2: turin-9755 -> amd-turin not derived"
grep -q '^adl-p=intel-adl$'         <<<"${persona_out}" || err "C2: adl-p -> intel-adl not derived"
grep -q '^off=<none>$'              <<<"${persona_out}" || err "C2: off should derive no persona"
grep -q '^bogus=<none>$'            <<<"${persona_out}" || err "C2: bogus should derive no persona"
ok "C2: STEALTHVM_PERSONA derived from STEALTHVM_PROFILE_NAME (single authority)"

# module 33 must derive the persona (not die on an unset selector).
grep -q 'stealthvm_persona_from_profile' "${M33}" \
    || err "C2: module 33 does not derive STEALTHVM_PERSONA"
grep -q 'STEALTHVM_PERSONA unset; must be one of' "${M33}" \
    && err "C2: module 33 still hard-dies on unset STEALTHVM_PERSONA"
ok "C2: module 33 derives persona instead of dying"

# ── H4: single PSP normalization rule, gated + no double-emit ────────────────
n1="$(bash -c '. "$1"; amd_psp_bdf_normalize 00:60.5' _ "${TOPO}")"
[[ "${n1}" == "00:0c.5" ]] || err "H4: amd_psp_bdf_normalize 00:60.5 -> '${n1}' (want 00:0c.5)"
a1="$(bash -c '. "$1"; _amd_libvirt_psp_addr 00:60.5' _ "${TOPO}")"
[[ "${a1}" == "0x0c.0x5" ]] || err "H4: _amd_libvirt_psp_addr 00:60.5 -> '${a1}' (want 0x0c.0x5)"

psp_off="$(bash -c '. "$1"; amd_topology_qemu_args genoa-9654' _ "${TOPO}")"
[[ "${psp_off}" == *"amd-psp"* ]] && err "H4: amd_topology_qemu_args emits PSP when STEALTHVM_AMD_PSP is off"
psp_on="$(bash -c '. "$1"; STEALTHVM_AMD_PSP=1 amd_topology_qemu_args genoa-9654' _ "${TOPO}")"
[[ "${psp_on}" == *"amd-psp,"*"addr=0x0c.0x5"* ]] || err "H4: PSP-on args missing normalized addr=0x0c.0x5"
[[ "${psp_on}" == *"addr=60.5"* ]] && err "H4: PSP args still carry the raw out-of-range addr=60.5"
ok "H4: PSP gated + normalized through one shared rule (no raw 60.5)"

# No double-emit: module 36 must NOT write a separate STEALTHVM_AMD_PSP_ARGS line.
grep -q 'STEALTHVM_AMD_PSP_ARGS=' "${M36}" \
    && err "H4: module 36 still emits a separate STEALTHVM_AMD_PSP_ARGS (double-emit)"
ok "H4: module 36 no longer double-emits the PSP device"

# ── M1: amd-platform-env values are %q-quoted and round-trip through source ──
grep -q "printf 'STEALTHVM_AMD_PCI_ARGS=%q" "${M36}" \
    || err "M1: module 36 does not %q-quote STEALTHVM_AMD_PCI_ARGS"
rt="$(bash --noprofile --norc -c '
    set -u
    args="-global q35-pcihost.nb-devid=0x14B1 -device amd-psp,addr=0x0c.0x5"
    f="$(mktemp)"; printf "STEALTHVM_AMD_PCI_ARGS=%q\n" "$args" > "$f"
    unset STEALTHVM_AMD_PCI_ARGS
    # shellcheck disable=SC1090
    . "$f"; rm -f "$f"
    [[ "$STEALTHVM_AMD_PCI_ARGS" == "$args" ]] && echo RT_OK || echo RT_BAD
')" || err "M1: round-trip harness failed"
[[ "${rt}" == "RT_OK" ]] || err "M1: %q-quoted spaced value did not round-trip through source"
ok "M1: spaced env values round-trip through source (%q)"

# ── H1: SRAT x2APIC force is derived, not a die on an unproduced var ─────────
grep -q 'run modules/31 before modules/35' "${M35}" \
    && err "H1: module 35 still prints the impossible 'run modules/31 before modules/35'"
grep -Eq 'STEALTHVM_SRAT_X2APIC_FORCE:=1' "${M35}" \
    || err "H1: module 35 does not derive a default STEALTHVM_SRAT_X2APIC_FORCE=1"
ok "H1: module 35 derives SRAT x2APIC force (no impossible ordering)"

# ── H3: PSP default safe (0) + derive BDF from persona topology row ──────────
grep -Eq ': "\$\{STEALTHVM_AMD_PSP:=0\}"' "${M36}" \
    || err "H3: module 36 PSP default is not 0"
grep -q 'amd_psp_bdf_normalize "\${STEALTHVM_AMD_TOPOLOGY_PSP_BDF}"' "${M36}" \
    || err "H3: module 36 does not derive the PSP BDF from the persona topology row"
grep -q 'STEALTHVM_AMD_PSP=1 but STEALTHVM_AMD_PSP_BDF is unset' "${M36}" \
    && err "H3: module 36 still hard-dies on an unset PSP BDF"
# derived BDF is in range (slot <= 0x1f).
derived_slot="$(bash -c '. "$1"; b="$(amd_psp_bdf_normalize 00:60.5)"; s="${b#*:}"; printf "%d" "0x${s%%.*}"' _ "${TOPO}")"
(( derived_slot <= 0x1f )) || err "H3: derived PSP slot ${derived_slot} exceeds 0x1f"
ok "H3: module 36 PSP default 0 + derives in-range BDF from persona"

# ── H2/H3: module 34, in a sandbox copy ──────────────────────────────────────
# The first pass defers when the patched kvm.ko is not loaded; the second pass
# writes the knobs. Both must stay inside the sandbox.
set +e
m34_result="$(
. "${SCRIPT_DIR}/module-sandbox.sh"
deny_host_tools "$S/denied"
    install_module lib/common.sh lib/profile-env.sh modules/34-amd-msr-shaping.sh \
        templates/profile-corpus.d/amd-msr/genoa-9654.env
    KNOBS="$H/sys/kernel/stealthvm" REQUEST="$H/opt/stealthvm/.amd-msr-apply"
    RUN_ENV=(STEALTHVM_PROFILE_NAME=genoa-9654)

    is "the copy names the sandbox instead of /sys/kernel/stealthvm" \
        'grep -q "^SYSFS=$H/sys/kernel/stealthvm$" "$R/modules/34-amd-msr-shaping.sh"'
    run modules/34-amd-msr-shaping.sh
    is "first pass: defers with a request file and does not die" \
        '(( rc == 0 )) && said "pass-1" && [[ -e "$REQUEST" && ! -e "$KNOBS" ]]'

    mkdir -p "$KNOBS"; echo 1 >"$KNOBS/vendor_rewrite"
    run modules/34-amd-msr-shaping.sh
    is "a missing knob is refused before anything is written" '(( rc == 65 )) && [[ "$(ls "$KNOBS")" == vendor_rewrite ]]'
    for k in amd_persona amd_patch_level amd_rapl_tdp_w intel_msr_ignore; do echo 0 >"$KNOBS/$k"; done
    echo 0 >"$KNOBS/vendor_rewrite"; snap "$KNOBS" >"$S/before"
    run modules/34-amd-msr-shaping.sh
    is "a closed vendor gate is refused before anything is written" '(( rc == 65 )) && diff "$S/before" <(snap "$KNOBS")'
    echo 1 >"$KNOBS/vendor_rewrite"
    run modules/34-amd-msr-shaping.sh
    is "second pass: writes the sandbox knobs from the corpus" \
        '(( rc == 0 )) && [[ "$(cat "$KNOBS/amd_persona") $(cat "$KNOBS/amd_patch_level") $(cat "$KNOBS/amd_rapl_tdp_w")" == "1 0x0A10115E 360" ]]'
    finish
)"
m34_rc=$?
set -e
printf '%s\n' "${m34_result}"
(( m34_rc == 0 )) || err "H2/H3: module 34 sandbox run failed (rc=${m34_rc})"

# ── L1: profile-env producer messages name module 00, not module 11 ──────────
l1=0
# A line may still say what module 11 does not do, or name its CPU brand string.
for m in "${REPO_ROOT}/modules/28-sidechan-msrs.sh" "${M29}" "${REPO_ROOT}/modules/30-hv-v9-persona.sh" \
         "${M33}" "${M34}" "${M35}" "${M36}" "${M37}" "${M38}" "${SIDECHAN_ENV}"; do
    if grep -nE 'module[s/ -]*11|11-cpuid-hardening|\bm11\b' "${m}" | grep -vE 'not module 11|module 11 only|modules/11 brand string' >&2; then
        err "L1: $(basename "${m}") still names module 11 as the profile-env producer"
        l1=1
    fi
done
(( l1 == 1 )) || ok "L1: profile-env producer messages name modules/00-profile-env.sh"

if (( fail == 0 )); then
    ok "AMD bundle fixes (C2/H1/H2/H3/H4/M1/L1): all checks clean"
    exit 0
fi
printf 'FAIL: check-amd-bundle-fixes: %d issue(s)\n' "${fail}" >&2
exit 1
