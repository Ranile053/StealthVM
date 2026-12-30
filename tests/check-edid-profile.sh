#!/usr/bin/env bash
# tests/check-edid-profile.sh -- StealthVM R23 B-1 EDID display-profile gate.
#
# Covers (brief WP3):
#   1. Python model test (tests/edid-profile-model.py): parser extraction +
#      checksum + corrupt-input fail-closed; deterministic derivation; base+CTA
#      preservation; original-serial privacy; descriptor-slot handling.
#   2. Module static: bash -n modules/40-edid-profile.sh.
#   3. Module LIB-mode: config resolution, missing-input fail-closed, secret
#      masking (no plaintext in logs).
#   4. Module end-to-end in a temp dir: output EDID + manifest created with the
#      right permissions, no plaintext serial/seed leak, deterministic across
#      runs, and default-disabled => no-op (no artifacts). Every run must report its
#      own status, and files left by an earlier run never count as its result.
#   5. Wiring sanity: install.sh dispatches module 40; conf.example documents
#      the knobs; module 06 default-off metadata is byte-unchanged.
#
# Pure model/static -- NO hardware. python3/python difference handled; a
# non-functional python stub => SETUP-FAIL(2), never a false pass.
#
# Exit: 0 ok | 1 a check failed | 2 setup error, or an input of [5] is missing, so
# nothing failed but not everything was checked.

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
cd "$REPO_ROOT"

TOOL="${REPO_ROOT}/scripts/edid/vm_edid_profile.py"
MODEL="${REPO_ROOT}/tests/edid-profile-model.py"
MODULE="${REPO_ROOT}/modules/40-edid-profile.sh"

info() { printf 'info: %s\n' "$*"; }
err()  { printf 'FAIL: %s\n' "$*" >&2; }
pass() { printf 'ok  : %s\n' "$*"; }

fails=0
missing=()
note_fail() { err "$*"; fails=$(( fails + 1 )); }

for f in "$TOOL" "$MODEL" "$MODULE"; do
    [[ -r "$f" ]] || { err "missing: $f"; exit 2; }
done

# Resolve a WORKING python (some hosts ship a non-functional python3 stub).
PY=""
for cand in python3 python; do
    if command -v "$cand" >/dev/null 2>&1 && "$cand" -I -c 'import sys' >/dev/null 2>&1; then
        PY="$cand"; break
    fi
done
[[ -n "$PY" ]] || { err "no working python interpreter (python3/python)"; exit 2; }
info "python: $PY ($("$PY" -I -c 'import sys;print(".".join(map(str,sys.version_info[:3])))'))"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/edid-gate.XXXXXX")"
trap 'rm -rf -- "$WORK"' EXIT
source tests/sandbox-tools.sh; deny_host_tools "$WORK/denied"   # H3

# ---------------------------------------------------------------------------
# 1. Python model test
# ---------------------------------------------------------------------------
echo ""
info "[1] python model test (tests/edid-profile-model.py)"
if "$PY" -I "$MODEL" "$TOOL"; then
    pass "model test"
else
    note_fail "model test reported failures"
fi

# ---------------------------------------------------------------------------
# 2. Module static syntax
# ---------------------------------------------------------------------------
echo ""
info "[2] bash -n module"
if bash -n "$MODULE"; then pass "bash -n modules/40-edid-profile.sh"; else note_fail "bash -n failed"; fi

# ---------------------------------------------------------------------------
# 3. Module LIB-mode function tests
# ---------------------------------------------------------------------------
echo ""
info "[3] module LIB-mode (resolve/fail-closed/masking)"
# Build a base fixture for the lib + e2e checks.
BASE="$WORK/base.edid"
"$PY" -I "$TOOL" make-fixture --out "$BASE" --with-cta --serial-str "ORIG-DUMMY-X" >/dev/null 2>&1 \
    || { note_fail "could not build base fixture"; }

lib_out="$(STEALTHVM_LIB=1 STEALTHVM_ROOT="$REPO_ROOT" bash -c '
set -Eeuo pipefail
. modules/40-edid-profile.sh
rc=0
# masking never reveals plaintext
m="$(edid_mask "SUPERSECRET")"
[[ "$m" == sha256:* && "$m" != *SUPERSECRET* ]] || { echo "MASK-FAIL"; rc=1; }
# base resolution via explicit file
b="$(EDID_BASE_FILE="'"$BASE"'" edid_resolve_base)" || { echo "BASE-FAIL"; rc=1; }
[[ "$b" == "'"$BASE"'" ]] || { echo "BASE-PATH-FAIL $b"; rc=1; }
# base fail-closed: no file, no connector candidates (point auto at an empty glob base)
if ( EDID_BASE_FILE="" EDID_DUMMY_CONNECTOR="does-not-exist-xyz" edid_resolve_base ) >/dev/null 2>&1; then
    echo "BASE-NOTCLOSED"; rc=1; fi
# gpu serial override
s="$(GPU_SERIAL_SOURCE=override GPU_SERIAL_OVERRIDE="GPU-SN-42" edid_resolve_gpu_serial)" || { echo "GPU-FAIL"; rc=1; }
[[ "$s" == "GPU-SN-42" ]] || { echo "GPU-VAL-FAIL"; rc=1; }
# gpu serial fail-closed: override source but empty override
if ( GPU_SERIAL_SOURCE=override GPU_SERIAL_OVERRIDE="" edid_resolve_gpu_serial ) >/dev/null 2>&1; then
    echo "GPU-NOTCLOSED"; rc=1; fi
# seed precedence + fail-closed
[[ "$(STEALTHVM_SEED=zzz edid_resolve_seed)" == "zzz" ]] || { echo "SEED-FALLBACK-FAIL"; rc=1; }
[[ "$(STEALTHVM_EDID_SEED=aaa STEALTHVM_SEED=zzz edid_resolve_seed)" == "aaa" ]] || { echo "SEED-PREC-FAIL"; rc=1; }
if ( EDID_SEED_FILE="" STEALTHVM_EDID_SEED="" STEALTHVM_SEED="" edid_resolve_seed ) >/dev/null 2>&1; then
    echo "SEED-NOTCLOSED"; rc=1; fi
# vm uuid fail-closed when empty
if ( SMBIOS_SYS_UUID="" VM_UUID="" edid_resolve_vm_uuid ) >/dev/null 2>&1; then
    echo "UUID-NOTCLOSED"; rc=1; fi
[[ $rc -eq 0 ]] && echo "LIB-OK"
exit $rc
' 2>&1)" && lib_rc=0 || lib_rc=$?
printf '%s\n' "$lib_out" | sed 's/^/    /'
if [[ $lib_rc -eq 0 ]] && printf '%s' "$lib_out" | grep -q "LIB-OK"; then
    pass "LIB-mode resolve + fail-closed + masking"
else
    note_fail "LIB-mode checks failed"
fi

# ---------------------------------------------------------------------------
# 4. Module end-to-end (temp conf, temp output)
# ---------------------------------------------------------------------------
echo ""
info "[4] module end-to-end (enabled / disabled / perms / leak / determinism)"
OUT="$WORK/out"
RUN="$WORK/run"
SERIAL="GPU-SN-1322621099887"
SEED="lab-build-secret-xyz"
cat > "$WORK/on.conf" <<EOF
VM_NAME="DESKTOP-GATE01"
SMBIOS_SYS_UUID="abcdef01-2345-6789-abcd-ef0123456789"
STEALTHVM_SEED="$SEED"
EDID_PROFILE_ENABLE=true
EDID_BASE_FILE="$BASE"
GPU_SERIAL_SOURCE=override
GPU_SERIAL_OVERRIDE="$SERIAL"
EDID_OUTPUT_DIR="$OUT"
STEALTHVM_RUN_DIR="$RUN"
EOF

e2e_log="$(STEALTHVM_ROOT="$REPO_ROOT" STEALTHVM_CONF="$WORK/on.conf" bash "$MODULE" 2>&1)" && e2e_rc=0 || e2e_rc=$?
if [[ $e2e_rc -ne 0 ]]; then
    printf '%s\n' "$e2e_log" | sed 's/^/    /'
    note_fail "enabled run exited $e2e_rc"
fi
EDIDF="$OUT/DESKTOP-GATE01.edid"
MANF="$OUT/DESKTOP-GATE01.manifest.json"
[[ -s "$EDIDF" ]] && pass "output EDID created" || note_fail "output EDID missing"
[[ -s "$MANF" ]] && pass "output manifest created" || note_fail "output manifest missing"

# re-parse the produced EDID through the engine (independent validation).
if "$PY" -I "$TOOL" parse --base-edid "$EDIDF" >/dev/null 2>&1; then
    pass "produced EDID re-parses valid"
else
    note_fail "produced EDID failed re-parse"
fi

# masking: the run log must NOT contain the raw serial/seed.
if printf '%s' "$e2e_log" | grep -q -e "$SERIAL" -e "$SEED"; then
    note_fail "run log leaked plaintext serial/seed"
else
    pass "run log masks secrets (no plaintext)"
fi

# no plaintext in any produced artifact.
if grep -rq -e "$SERIAL" -e "$SEED" "$OUT" "$RUN" 2>/dev/null; then
    note_fail "artifact leaked plaintext serial/seed"
else
    pass "artifacts free of plaintext serial/seed"
fi

# permissions: assert exact modes only on a filesystem that honors POSIX bits.
probe="$WORK/probe.mode"; : > "$probe"; chmod 0600 "$probe"
probe_mode="$(stat -c '%a' "$probe" 2>/dev/null || echo '?')"
if [[ "$probe_mode" == "600" ]]; then
    em="$(stat -c '%a' "$EDIDF" 2>/dev/null || echo '?')"
    mm="$(stat -c '%a' "$MANF" 2>/dev/null || echo '?')"
    [[ "$em" == "644" ]] && pass "EDID mode 0644" || note_fail "EDID mode=$em (want 644)"
    [[ "$mm" == "640" ]] && pass "manifest mode 0640" || note_fail "manifest mode=$mm (want 640)"
else
    info "filesystem does not honor POSIX modes (probe=$probe_mode, Windows/NTFS) -- skipping exact-mode asserts; Linux target honors 0644/0640 via os.chmod"
fi

# determinism across runs.
# The first result is moved away, so what is compared can only come from the second run.
mkdir "$WORK/first"
mv "$EDIDF" "$MANF" "$WORK/first/" || note_fail "the first run left no pair to compare with"
rc=0
STEALTHVM_ROOT="$REPO_ROOT" STEALTHVM_CONF="$WORK/on.conf" bash "$MODULE" >"$WORK/second.log" 2>&1 || rc=$?
if (( rc == 0 )) && [[ -s "$MANF" ]] && cmp -s "$WORK/first/${EDIDF##*/}" "$EDIDF"; then
    pass "deterministic across runs"
else
    note_fail "second run: exit $rc, or its output is missing or different: $(tail -n 2 "$WORK/second.log")"
fi

# a run that fails must say so, even though the files of the last good run are there.
printf 'not an EDID' > "$WORK/broken.edid"
{ cat "$WORK/on.conf"; printf 'EDID_BASE_FILE="%s"\n' "$WORK/broken.edid"; } > "$WORK/broken.conf"
before="$(sha256sum "$EDIDF" "$MANF")"
rc=0
STEALTHVM_ROOT="$REPO_ROOT" STEALTHVM_CONF="$WORK/broken.conf" bash "$MODULE" >"$WORK/broken.log" 2>&1 || rc=$?
if (( rc != 0 )) && ! grep -q "완료:" "$WORK/broken.log" && [[ "$(sha256sum "$EDIDF" "$MANF")" == "$before" ]]; then
    pass "a failed run is reported and keeps the previous pair"
else
    note_fail "failed run: exit $rc, or it changed the previous pair: $(tail -n 2 "$WORK/broken.log")"
fi

# default-disabled => no-op.
cat > "$WORK/off.conf" <<EOF
VM_NAME="DESKTOP-OFF"
SMBIOS_SYS_UUID="abcdef01-2345-6789-abcd-ef0123456789"
STEALTHVM_SEED="x"
EDID_OUTPUT_DIR="$WORK/off-out"
STEALTHVM_RUN_DIR="$WORK/off-run"
EOF
rc=0
STEALTHVM_ROOT="$REPO_ROOT" STEALTHVM_CONF="$WORK/off.conf" bash "$MODULE" >"$WORK/off.log" 2>&1 || rc=$?
if (( rc == 0 )) && grep -q "no-op" "$WORK/off.log" && [[ ! -e "$WORK/off-out" && ! -e "$WORK/off-run" ]]; then
    pass "default-disabled no-op"
else
    note_fail "disabled run: exit $rc, or it wrote files, or it stopped before saying no-op: $(tail -n 2 "$WORK/off.log")"
fi

# ---------------------------------------------------------------------------
# 5. Wiring sanity
# ---------------------------------------------------------------------------
echo ""
info "[5] wiring sanity (install.sh / conf.example / module 06 default-off)"
grep -q '40-edid-profile.sh' "$REPO_ROOT/install.sh" && pass "install.sh dispatches module 40" \
    || note_fail "install.sh missing module 40 dispatch"
grep -q 'EDID_PROFILE_ENABLE' "$REPO_ROOT/stealthvm.conf.example" && pass "conf.example documents EDID_PROFILE_ENABLE" \
    || note_fail "conf.example missing EDID knobs"
# module 06: the metadata line must be byte-identical to its pre-feature form
# when the feature is off (edid_meta expands to empty).
if [[ ! -r "$REPO_ROOT/modules/06-xml-generate.sh" ]]; then
    missing+=("modules/06-xml-generate.sh")
elif grep -q '<stealthvm:r4>D1+D2+D3+D4</stealthvm:r4>${edid_meta}' "$REPO_ROOT/modules/06-xml-generate.sh"; then
    pass "module 06 EDID metadata is gated (edid_meta, empty when off)"
else
    note_fail "module 06 metadata wiring not found"
fi

echo ""
if (( fails == 0 && ${#missing[@]} )); then
    printf 'NOT COMPLETE: nothing failed, but these files are missing, so their checks did not run: %s\n' "${missing[*]}" >&2
    exit 2
fi
if (( fails == 0 )); then
    pass "check-edid-profile: all checks clean"
    exit 0
fi
err "check-edid-profile: $fails check group(s) failed"
exit 1

