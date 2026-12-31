#!/usr/bin/env bash
# tests/check-host-mmio-emulation.sh -- StealthVM R23 ws2b
#
# Regression gate for the opt-in in-kernel MMIO read-emulation facility
# (module 08's patches/kvm/host-mmio-read-emulation.patch, the control tool
# and module 39). These checks need no kernel build or /dev/kvm.
#
#   A) the behavioural model self-test (tests/mmio_emulation_model.py):
#      1/2/4/8-byte reads, boundary-crossing fall-through, zero-fill/REPEAT
#      overflow policy, write drop/passthrough, multi non-overlap, and the
#      overlap / zero-length / over-cap / misalignment / post-unregister /
#      passthrough rejection rules.
#   B) the control tool round-trip (register/list/get/unregister) and its
#      fail-closed rejection of bad input (overlap, misalignment, over-cap,
#      unknown flag, sha256 mismatch, blob-len mismatch, unknown handle).
#   C) blob-transform fidelity: the bytes the tool records match the fixture
#      file and the model's fill() for assorted offsets.
#   D) the code that the shipped patch adds (comments do not count) names the
#      real symbols it adds/anchors on.
#   E) (if a pristine Linux 7.3.11 tree + git are reachable) the anchor symbols
#      the patch relies on exist in pristine AND the patch applies cleanly
#      with `git apply --check -p1`. Point at a tree with STEALTHVM_PRISTINE_LINUX
#      (or drop one at reference/linux); otherwise this portion self-skips. A tree
#      whose Makefile is not 7.3.11 (including -arch1), or that is patched or
#      modified in the relevant paths, does not count.
#
# Exit codes:  0 all verifiable checks passed
#              1 a hard failure
#              2 setup error (no python, tool/model/patch missing)
#             77 passed what it could, but the pristine-tree anchor/apply
#                portion could NOT be verified (prerequisite unavailable) --
#                NOT a full pass (house convention, mirrors the KVM gates).
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"

MODEL="${REPO_ROOT}/tests/mmio_emulation_model.py"
TOOL="${REPO_ROOT}/scripts/host/mmio_emulation_ctl.py"
PATCH="${REPO_ROOT}/patches/kvm/host-mmio-read-emulation.patch"

info() { printf 'info: %s\n' "$*"; }
ok()   { printf 'ok  : %s\n' "$*"; }
err()  { printf 'FAIL: %s\n' "$*" >&2; fail=$(( fail + 1 )); }
setup_err() { printf 'FAIL: setup: %s\n' "$*" >&2; exit 2; }

fail=0
anchor_skipped=0

# ── interpreter + inputs ─────────────────────────────────────────────────────
PY=""
for cand in python python3; do
    if command -v "$cand" >/dev/null 2>&1 && "$cand" -I -c 'import sys' >/dev/null 2>&1; then
        PY="$cand"; break
    fi
done
[[ -n "$PY" ]]      || setup_err "no working python interpreter on PATH"
[[ -r "$MODEL" ]]   || setup_err "missing model: $MODEL"
[[ -r "$TOOL" ]]    || setup_err "missing control tool: $TOOL"
[[ -r "$PATCH" ]]   || setup_err "missing patch: $PATCH"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/host-mmio-emu.XXXXXX")" || setup_err "mktemp failed"
trap 'rm -rf -- "$WORK"' EXIT

# A positive run must succeed. A negative run must exit 1 with the given message:
# a usage error (2) or an exception is a broken test or tool, not a rejection. It
# must also leave the recorded rules alone.
run_pos() { local d="$1"; shift; if "$PY" -I "$TOOL" "$@" >"$WORK/out" 2>"$WORK/eout"; then ok "$d"; else err "$d (unexpected failure: $(cat "$WORK/eout"))"; fi; }
recorded() { find "$ID" -name 'rule-*.json' -exec sha256sum {} + 2>/dev/null | sort; }
run_neg() {   # DESCRIPTION MESSAGE ARG...
    local d="$1" want="$2" rc=0 before; shift 2
    before="$(recorded)"
    "$PY" -I "$TOOL" "$@" >"$WORK/out" 2>"$WORK/eout" || rc=$?
    if (( rc == 1 )) && grep -qF -- "error: " "$WORK/eout" && grep -qF -- "$want" "$WORK/eout" && [[ "$(recorded)" == "$before" ]]; then
        ok "$d rejected"
    else
        err "$d: want exit 1 and '$want', got exit $rc: $(tail -n 1 "$WORK/eout")"
    fi
}

echo "== A. behavioural model =="
if "$PY" -I "$MODEL" >"$WORK/model.out" 2>&1; then
    ok "mmio_emulation_model self-test ($(tail -n1 "$WORK/model.out"))"
else
    sed 's/^/    /' "$WORK/model.out" >&2
    err "mmio_emulation_model self-test reported a mismatch"
fi

echo ""
echo "== B. control tool round-trip + fail-closed =="
ID="$WORK/iface"
# Deterministic fixtures: 128 bytes of byte==index, and an 8-byte blob.
"$PY" -I -c "import sys;open(sys.argv[1],'wb').write(bytes(range(128)))" "$WORK/b128.bin"
"$PY" -I -c "import sys;open(sys.argv[1],'wb').write(bytes([0xDE,0xAD,0xBE,0xEF,0x01,0x02,0x03,0x04]))" "$WORK/b8.bin"
B128_SHA="$("$PY" -I -c "import hashlib,sys;print(hashlib.sha256(open(sys.argv[1],'rb').read()).hexdigest())" "$WORK/b128.bin")"

run_pos "register rule 1 (128B, repeat, vfio-fd/bdf/bar metadata)" \
    --interface-dir "$ID" register --gpa 0x10000000 --size 128 --blob "$WORK/b128.bin" \
    --sha256 "$B128_SHA" --blob-len 128 --vfio-fd 7 --bdf 0000:01:00.0 --bar 2 --flags repeat
run_pos "register rule 2 (adjacent, no overlap)" \
    --interface-dir "$ID" register --gpa 0x10000080 --size 8 --blob "$WORK/b8.bin"
run_pos "list" --interface-dir "$ID" list
run_pos "get handle 1" --interface-dir "$ID" get --handle 1
run_pos "manifest" --interface-dir "$ID" manifest --out "$WORK/manifest.json"

# manifest sanity
mcount="$("$PY" -I -c "import json,sys;print(json.load(open(sys.argv[1]))['rule_count'])" "$WORK/manifest.json" 2>/dev/null || true)"
mcount="${mcount//[^0-9]/}"
if [[ "${mcount:-0}" == "2" ]]; then ok "manifest records 2 rules"; else err "manifest rule_count != 2 (got '${mcount:-}')"; fi

# fail-closed rejections
NEW=(--interface-dir "$ID" register --gpa 0x20000000)
run_neg "overlap"             "overlaps handle 1"         --interface-dir "$ID" register --gpa 0x10000040 --size 128 --blob "$WORK/b128.bin"
run_neg "misaligned gpa"      "gpa 0x20000004 not 8-byte" --interface-dir "$ID" register --gpa 0x20000004 --size 8 --blob "$WORK/b8.bin"
run_neg "misaligned size"     "size 12 not a multiple"    "${NEW[@]}" --size 12 --blob "$WORK/b8.bin"
run_neg "blob>size"           "exceeds range size 8"      "${NEW[@]}" --size 8 --blob "$WORK/b128.bin"
run_neg "size over 16MiB cap" "exceeds cap"               "${NEW[@]}" --size 0x1000008 --blob "$WORK/b8.bin"
run_neg "end at 2^64"         "wraps u64"                 --interface-dir "$ID" register --gpa 0xfffffffffffffff8 --size 8 --blob "$WORK/b8.bin"
run_neg "unknown flag"        "unknown flag 'bogus'"      "${NEW[@]}" --size 8 --blob "$WORK/b8.bin" --flags bogus
run_neg "sha256 mismatch"     "blob sha256 mismatch"      "${NEW[@]}" --size 8 --blob "$WORK/b8.bin" --sha256 deadbeef
run_neg "blob-len mismatch"   "blob length mismatch"      "${NEW[@]}" --size 8 --blob "$WORK/b8.bin" --blob-len 999
run_neg "missing blob file"   "cannot read blob file"     "${NEW[@]}" --size 8 --blob "$WORK/none.bin"
run_neg "get missing handle"  "no rule with handle 4242"  --interface-dir "$ID" get --handle 4242
run_neg "unregister missing"  "no rule with handle 4242"  --interface-dir "$ID" unregister --handle 4242

# unregister round-trip: rule 1 gone, rule 2 remains
run_pos "unregister handle 1" --interface-dir "$ID" unregister --handle 1
if "$PY" -I "$TOOL" --interface-dir "$ID" get --handle 1 >/dev/null 2>&1; then
    err "handle 1 still present after unregister"
else
    ok "handle 1 no longer matched after unregister"
fi
run_pos "handle 2 still present" --interface-dir "$ID" get --handle 2

echo ""
echo "== C. blob-transform fidelity (tool bytes == fixture == model) =="
"$PY" -I "$TOOL" --interface-dir "$ID" get --handle 2 --show-blob >"$WORK/r2.json"
if "$PY" -I -B - "$WORK/r2.json" "$WORK/b8.bin" "$MODEL" <<'PYEOF'
import json, sys
sys.path.insert(0, __import__("os").path.dirname(sys.argv[3]))
import mmio_emulation_model as m
rule = json.load(open(sys.argv[1]))
blob = open(sys.argv[2], "rb").read()
assert bytes.fromhex(rule["blob_hex"]) == blob, "recorded blob_hex != fixture file"
assert rule["blob_sha256"] == __import__("hashlib").sha256(blob).hexdigest()
# Model read of the recorded rule must reproduce the fixture bytes exactly.
mr = m.Rule(rule["gpa"], rule["size"], blob, flags=rule["flags_mask"])
for off, n in [(0, 1), (0, 4), (4, 4), (0, 8)]:
    served, val = m.read(mr, rule["gpa"] + off, n)
    assert served and val == blob[off:off + n], (off, n, val)
print("blob-transform fidelity OK")
PYEOF
then ok "recorded blob matches fixture and model fill()"; else err "blob-transform fidelity mismatch"; fi

echo ""
echo "== D. the code the patch adds names the real symbols =="
# Added lines only, without C comments and without Kconfig/Makefile comment lines.
"$PY" -I - "$PATCH" >"$WORK/added.txt" <<'PYEOF' || setup_err "cannot read $PATCH"
import re, sys
added, is_c = {True: [], False: []}, False
for line in open(sys.argv[1], encoding="utf-8"):
    if line.startswith("+++ "):
        is_c = line.rstrip().endswith((".c", ".h"))
    elif line.startswith("+"):
        added[is_c].append(line[1:])
print(re.sub(r"/\*.*?\*/|//[^\n]*", " ", "".join(added[True]), flags=re.S))
print("".join(line for line in added[False] if not line.lstrip().startswith("#")))
PYEOF
if awk '
    /^config KVM_VFIO_MMIO_EMU$/ { option=1; next }
    option && /^[^[:space:]]/ { option=0 }
    option && $1 == "bool" { boolean=1 }
    option && $1 == "depends" && $2 == "on" && $3 == "KVM_MMIO" { dep=1 }
    option && $1 == "default" && $2 != "n" { enabled=1 }
    END { exit !(boolean && dep && !enabled) }
' "$WORK/added.txt" && grep -Fxq 'HOST_MMIO_EMULATION="false"' "$REPO_ROOT/stealthvm.conf.example"; then
    ok "Kconfig and the example host config default to MMIO off"
else
    err "MMIO must be an opt-in bool depending on KVM_MMIO, off in the example"
fi
for sym in \
    'CONFIG_KVM_VFIO_MMIO_EMU' \
    'struct kvm_mmio_read_emu' \
    'KVM_REGISTER_MMIO_READ_EMU' \
    'KVM_UNREGISTER_MMIO_READ_EMU' \
    'KVM_GET_MMIO_READ_EMU' \
    'kvm_io_bus_register_dev' \
    'kvm_io_bus_unregister_dev' \
    'KVM_MMIO_BUS' \
    'kvm_vm_ioctl_register_mmio_read_emu' \
    'kvm_vm_ioctl_unregister_mmio_read_emu' \
    'kvm_vm_ioctl_get_mmio_read_emu' \
    'kvm_mmio_emu_init(kvm)' \
    'CLASS(fd, f)(e->vfio_fd)' \
    'fd_empty(f)' \
    'KVM_MMIO_READ_EMU_REPEAT' \
    'KVM_MMIO_READ_EMU_WRITE_PASSTHROUGH' \
    'config KVM_VFIO_MMIO_EMU' \
    '$(KVM)/mmio_emu.o' \
    'mmio_emu_read' ; do
    if grep -qF -- "$sym" "$WORK/added.txt"; then ok "patch code uses: $sym"; else err "patch code does not use: $sym"; fi
done
for spec in 'REGISTER _IOWR 0xf0' 'UNREGISTER _IOW 0xf1' 'GET _IOWR 0xf2'; do
    read -r op direction nr <<<"$spec"
    name="KVM_${op}_MMIO_READ_EMU"
    if grep -Eq "^#define[[:space:]]+$name[[:space:]]+$direction\\(KVMIO,[[:space:]]*$nr,[[:space:]]*struct kvm_mmio_read_emu\\)$" "$WORK/added.txt" &&
       grep -Eq "^[[:space:]]*case $name:" "$WORK/added.txt"; then
        ok "$name uses $direction $nr and has a VM ioctl case"
    else
        err "missing or incorrect 7.3.11 ioctl: $name ($direction $nr)"
    fi
done

echo ""
echo "== E. pristine Linux 7.3.11 anchor + git-apply =="
# Only read the reference. In particular, never refresh its git index.
not_pristine() {
    local tree="$1" version changes
    version="$(awk -F= '/^(VERSION|PATCHLEVEL|SUBLEVEL|EXTRAVERSION)[ \t]*=/ {
        gsub(/[[:space:]]/, ""); v[$1]=$2
    } END {print v["VERSION"] "." v["PATCHLEVEL"] "." v["SUBLEVEL"] v["EXTRAVERSION"]}' "$tree/Makefile")" \
        || { echo "cannot read its Makefile"; return; }
    case "$version" in
        7.3.11|7.3.11-arch1) ;;
        *) echo "its Makefile says '$version', expected 7.3.11 or 7.3.11-arch1"; return ;;
    esac
    if grep -qs KVM_VFIO_MMIO_EMU "$tree/virt/kvm/Kconfig"; then echo "the patch is already applied"; return; fi
    if [[ -e "$tree/virt/kvm/mmio_emu.c" || -e "$tree/virt/kvm/mmio_emu.h" ]]; then echo "MMIO emulation files already exist"; return; fi
    if [[ -e "$tree/.git" ]]; then
        changes="$(git --no-optional-locks -C "$tree" status --porcelain --untracked-files=no -- \
            virt/kvm include/linux/kvm_host.h include/uapi/linux/kvm.h include/linux/file.h \
            include/kvm/iodev.h arch/x86/kvm/x86.c Makefile 2>&1)" \
            || { echo "git status failed"; return; }
        [[ -z "$changes" ]] || echo "it has local changes: $(head -n 1 <<<"$changes")"
    fi
}
LINUX=""
for cand in "${STEALTHVM_PRISTINE_LINUX:-}" "${REPO_ROOT}/reference/linux"; do
    [[ -n "$cand" && -f "$cand/virt/kvm/kvm_main.c" && -f "$cand/include/linux/kvm_host.h" ]] || continue
    why="$(not_pristine "$cand")"
    if [[ -z "$why" ]]; then LINUX="$cand"; break; fi
    info "skipping $cand as a pristine 7.3.11 tree: $why"
done
if [[ -z "$LINUX" ]]; then
    info "no pristine Linux 7.3.11 tree (set STEALTHVM_PRISTINE_LINUX=<path> or drop one at reference/linux)"
    anchor_skipped=1
elif ! command -v git >/dev/null 2>&1; then
    info "git not found -- cannot verify patch apply against pristine"
    anchor_skipped=1
else
    info "pristine tree: $LINUX"
    # Anchor symbols the patch RELIES ON must exist in pristine.
    declare -a anchors=(
        "include/kvm/iodev.h=struct kvm_io_device"
        "include/kvm/iodev.h=kvm_iodevice_init"
        "include/linux/kvm_host.h=KVM_MMIO_BUS"
        "include/linux/kvm_host.h=kvm_io_bus_register_dev"
        "include/linux/kvm_host.h=kvm_io_bus_unregister_dev"
        "include/linux/file.h=DEFINE_CLASS(fd,"
        "include/linux/file.h=fd_empty(struct fd"
        "include/uapi/linux/kvm.h=struct kvm_pre_fault_memory"
        "virt/kvm/kvm_main.c=kvm_coalesced_mmio_init"
        "virt/kvm/kvm_main.c=KVM_UNREGISTER_COALESCED_MMIO"
        "virt/kvm/kvm_main.c=kvm_vm_ioctl(struct file"
        "virt/kvm/kvm_main.c=kvm->mm != current->mm || kvm->vm_dead"
        'virt/kvm/kvm_main.c=anon_inode_getfile("kvm-vm"'
        "virt/kvm/coalesced_mmio.c=coalesced_mmio_destructor"
        "arch/x86/kvm/x86.c=vcpu_mmio_read("
        "arch/x86/kvm/x86.c=kvm_io_bus_read(vcpu, KVM_MMIO_BUS"
    )
    for a in "${anchors[@]}"; do
        f="${a%%=*}"; s="${a#*=}"
        if [[ -f "$LINUX/$f" ]] && grep -qF -- "$s" "$LINUX/$f"; then
            ok "anchor present: $s ($f)"
        else
            err "anchor MISSING in pristine: $s ($f)"
        fi
    done
    if grep -Ei '[_]IO(WR|R|W)?\(KVMIO,[[:space:]]*0xf[012]\b' "$LINUX/include/uapi/linux/kvm.h"; then
        err "0xf0/0xf1/0xf2 already in use in the pristine KVM header"
    else
        ok "0xf0/0xf1/0xf2 free in the pristine KVM header"
    fi
    # git apply --check against a fresh copy of just the modified files.
    AT="$WORK/applytree"
    mkdir -p "$AT/virt/kvm" "$AT/include/linux" "$AT/include/uapi/linux"
    copied=1
    for f in virt/kvm/kvm_main.c virt/kvm/Kconfig virt/kvm/Makefile.kvm \
             include/linux/kvm_host.h include/uapi/linux/kvm.h; do
        if [[ -f "$LINUX/$f" ]]; then cp "$LINUX/$f" "$AT/$f"; else copied=0; err "cannot copy $f from pristine"; fi
    done
    if (( copied == 1 )); then
        ( cd "$AT" && git init -q . && git config core.autocrlf false && git add -A ) >/dev/null 2>&1
        if ( cd "$AT" && git apply -p1 --check "$PATCH" ) 2>"$WORK/ga.err"; then
            ok "git apply --check -p1 applies against pristine 7.3.11"
        else
            sed 's/^/    /' "$WORK/ga.err" >&2
            err "git apply --check failed against pristine"
        fi
    fi
fi

echo ""
if (( fail > 0 )); then
    printf 'FAIL: host-mmio-emulation gate: %d issue(s)\n' "$fail" >&2
    exit 1
fi
if (( anchor_skipped == 1 )); then
    printf 'SKIP: model+tool+patch-symbol checks PASSED, but the pristine 7.3.11 anchor/apply portion could NOT be verified (no tree/git). exit 77 = prerequisite unavailable, NOT a full pass.\n' >&2
    exit 77
fi
ok "host-mmio-emulation gate PASS (model + tool + patch anchors + git-apply; kernel build/boot NOT exercised)"
exit 0

