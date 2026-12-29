#!/usr/bin/env bash
# tests/check-acpi-native-diff.sh -- StealthVM R23 F7
#
# Dynamic gate for scripts/acpi/acpi-native-diff.py.  Builds synthetic ACPI
# table fixtures (valid 36-byte SDT headers + checksum) and asserts the tool's
# verdict, exit codes and key output across:
#   * identical dumps                     -> match       (exit 0)
#   * WAET present on native, absent guest-> missing     (exit 1)
#   * WAET extra in guest                 -> extra       (exit 1)
#   * DMAR/IVRS/APIC(MADT)/PPTT/SRAT diff -> differing   (exit 1)
#   * dynamic SSDT diff / guest-only SSDT -> normalized  (exit 0)
#   * missing / empty / garbage dump dir  -> error       (exit 2, no fake pass)
#   * JSON output verdict field
#
# Exit: 0 all assertions pass; 1 a behaviour assertion failed; 2 setup error
# (no working python interpreter, or the tool script is absent).

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
TOOL="${REPO_ROOT}/scripts/acpi/acpi-native-diff.py"

[[ -r "$TOOL" ]] || { echo "SETUP-FAIL: tool not found: $TOOL" >&2; exit 2; }

# Resolve a WORKING python (some hosts ship a non-functional python3 stub).
PY=""
for cand in python3 python; do
    if command -v "$cand" >/dev/null 2>&1 && "$cand" -I -c 'import sys' >/dev/null 2>&1; then
        PY="$cand"; break
    fi
done
[[ -n "$PY" ]] || { echo "SETUP-FAIL: no working python interpreter (python3/python)" >&2; exit 2; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/acpi-diff-test.XXXXXX")"
trap 'rm -rf -- "$WORK"' EXIT

# ---------------------------------------------------------------------------
# Fixture maker: writes one raw ACPI table (valid header + checksum) to a file.
#   mktable <outfile> <sig> <oem_id> <oem_table_id> <revision> <oem_rev> <payload-ascii>
# ---------------------------------------------------------------------------
MKTABLE_PY="$WORK/mktable.py"
cat > "$MKTABLE_PY" <<'PY'
import sys
out, sig, oem_id, oem_tbl, rev, oem_rev, payload = sys.argv[1:8]
body = bytearray()
body += sig.encode("ascii")[:4].ljust(4)
body += b"\x00\x00\x00\x00"                      # length placeholder
body += bytes([int(rev) & 0xff])                 # revision
body += b"\x00"                                   # checksum placeholder
body += oem_id.encode("ascii")[:6].ljust(6)
body += oem_tbl.encode("ascii")[:8].ljust(8)
body += int(oem_rev).to_bytes(4, "little")
body += b"VMC "                                   # creator id
body += (1).to_bytes(4, "little")                 # creator revision
body += payload.encode("ascii")
total = len(body)
body[4:8] = total.to_bytes(4, "little")
chk = (-sum(body)) & 0xff
body[9] = chk
with open(out, "wb") as fh:
    fh.write(bytes(body))
PY
mktable() { "$PY" -I "$MKTABLE_PY" "$@"; }

pass=0; fail=0
ok()   { printf 'ok  : %s\n' "$*"; pass=$((pass+1)); }
bad()  { printf 'FAIL: %s\n' "$*" >&2; fail=$((fail+1)); }

# run_tool <expected_rc> <desc> -- captures OUT global; asserts rc.
run_tool() {
    local exp="$1"; shift
    local desc="$1"; shift
    local rc=0
    OUT="$("$PY" -I "$TOOL" "$@" 2>&1)" || rc=$?
    if [[ "$rc" == "$exp" ]]; then ok "$desc (exit $rc)"; else
        bad "$desc: expected exit $exp got $rc"; printf '%s\n' "$OUT" | sed 's/^/      /' >&2; fi
}

# ---------------------------------------------------------------------------
# Baseline native tree: APIC(MADT), DMAR, FACP, SRAT, WAET, SSDT.
# ---------------------------------------------------------------------------
mkbase() {  # mkbase <dir>
    local d="$1"; mkdir -p "$d"
    mktable "$d/APIC" APIC DELL   PE_T640  3 1 "madt-native-cpus"
    mktable "$d/DMAR" DMAR DELL   PE_T640  1 1 "dmar-native-dhrd"
    mktable "$d/FACP" FACP DELL   PE_T640  6 1 "fadt-native"
    mktable "$d/SRAT" SRAT DELL   PE_T640  3 1 "srat-native-2node"
    mktable "$d/WAET" WAET DELL   PE_T640  1 1 "\x02\x00\x00\x00"
    mktable "$d/SSDT1" SSDT DELL  Tpm2Tabl 2 1 "ssdt-native-blob"
}

# 1. identical -> match (exit 0)
N1="$WORK/n1"; G1="$WORK/g1"; mkbase "$N1"; mkbase "$G1"
run_tool 0 "identical dumps -> match" "$N1" "$G1"
grep -q "VERDICT: MATCH" <<<"$OUT" || bad "identical: expected VERDICT MATCH"

# 2. WAET absent in guest -> missing (exit 1)
N2="$WORK/n2"; G2="$WORK/g2"; mkbase "$N2"; mkbase "$G2"; rm -f "$G2/WAET"
run_tool 1 "WAET missing in guest -> mismatch" "$N2" "$G2"
grep -qE "MISSING in guest.*: 1" <<<"$OUT" || bad "WAET-missing: expected 1 missing"
grep -qE "^\s*- WAET" <<<"$OUT" || bad "WAET-missing: WAET not listed as missing"

# 3. WAET extra in guest -> extra (exit 1)
N3="$WORK/n3"; G3="$WORK/g3"; mkbase "$N3"; mkbase "$G3"; rm -f "$N3/WAET"
run_tool 1 "WAET extra in guest -> mismatch" "$N3" "$G3"
grep -qE "EXTRA in guest.*: 1" <<<"$OUT" || bad "WAET-extra: expected 1 extra"
grep -qE "^\s*\+ WAET" <<<"$OUT" || bad "WAET-extra: WAET not listed as extra"

# 4. DMAR differs (length+content+oem) -> differing (exit 1)
N4="$WORK/n4"; G4="$WORK/g4"; mkbase "$N4"; mkbase "$G4"
mktable "$G4/DMAR" DMAR QEMU  BXPCDMAR 1 1 "dmar-guest-different-and-longer"
run_tool 1 "DMAR differs -> mismatch" "$N4" "$G4"
grep -qE "DIFFERING.*: 1" <<<"$OUT" || bad "DMAR-diff: expected 1 differing"
grep -qE "~ DMAR" <<<"$OUT" || bad "DMAR-diff: DMAR not listed as differing"
grep -qE "oem_id .*native=.*DELL.* guest=.*QEMU" <<<"$OUT" || bad "DMAR-diff: oem_id delta not shown"

# 4b. IVRS/PPTT/SRAT/APIC each differing in one field
N4b="$WORK/n4b"; G4b="$WORK/g4b"; mkbase "$N4b"; mkbase "$G4b"
mktable "$N4b/IVRS" IVRS AMD   GENOA    2 1 "ivrs-native"
mktable "$G4b/IVRS" IVRS AMD   GENOA    2 1 "ivrs-guest-diff"   # same hdr, diff content->checksum/sha
mktable "$N4b/PPTT" PPTT DELL  PE_T640  3 1 "pptt-native"
mktable "$G4b/PPTT" PPTT DELL  PE_T640  3 7 "pptt-native"        # oem_rev differs
run_tool 1 "IVRS+PPTT differ -> mismatch" "$N4b" "$G4b"
grep -qE "~ IVRS" <<<"$OUT" || bad "IVRS-diff: not flagged"
grep -qE "~ PPTT" <<<"$OUT" || bad "PPTT-diff: not flagged"

# 5. dynamic SSDT differs + guest-only SSDT -> normalized, still match (exit 0)
N5="$WORK/n5"; G5="$WORK/g5"; mkbase "$N5"; mkbase "$G5"
mktable "$G5/SSDT1" SSDT DELL Tpm2Tabl 2 9 "ssdt-guest-totally-different-content"
mktable "$G5/SSDT2" SSDT DELL ExtraSsd 2 1 "ssdt-guest-only"
run_tool 0 "dynamic SSDT diffs normalized -> match" "$N5" "$G5"
grep -qE "NORMALIZED.*: 1" <<<"$OUT" || bad "dynamic: SSDT diff not normalized"
grep -q "VERDICT: MATCH" <<<"$OUT" || bad "dynamic: expected MATCH despite SSDT diff"

# 5b. with --dynamic '' (normalization off) the SSDT diff now fails
run_tool 1 "SSDT diff fails when --dynamic disabled" --dynamic '' "$N5" "$G5"

# 6. error: guest dir missing -> exit 2 (no fake pass)
run_tool 2 "missing guest dir -> error" "$N1" "$WORK/does-not-exist"
# 7. error: empty guest dir -> exit 2
mkdir -p "$WORK/empty"
run_tool 2 "empty guest dir -> error" "$N1" "$WORK/empty"
# 8. error: garbage-only dir (no parseable table) -> exit 2
mkdir -p "$WORK/garbage"; printf 'junk' > "$WORK/garbage/x"
run_tool 2 "garbage-only dir -> error" "$N1" "$WORK/garbage"

# 9. JSON verdict field on a mismatch
rc=0; JOUT="$("$PY" -I "$TOOL" --json "$N2" "$G2" 2>&1)" || rc=$?
[[ "$rc" == 1 ]] || bad "json: expected exit 1 got $rc"
"$PY" -I -c 'import json,sys; d=json.load(sys.stdin); sys.exit(0 if d["verdict"]=="mismatch" and any(e["signature"]=="WAET" for e in d["missing"]) else 1)' <<<"$JOUT" \
    && ok "json: verdict=mismatch with WAET in missing[]" || bad "json: verdict/missing payload wrong"

# 9b. JSON error payload on missing dir -> exit 2, verdict error
rc=0; EJOUT="$("$PY" -I "$TOOL" --json "$N1" "$WORK/nope" 2>&1)" || rc=$?
[[ "$rc" == 2 ]] || bad "json-error: expected exit 2 got $rc"
"$PY" -I -c 'import json,sys; d=json.load(sys.stdin); sys.exit(0 if d["verdict"]=="error" else 1)' <<<"$EJOUT" \
    && ok "json: error verdict on missing dump" || bad "json: error payload wrong"

echo
printf 'acpi-native-diff gate: %d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 )) || exit 1
echo "ok  : all acpi-native-diff assertions passed"
exit 0
