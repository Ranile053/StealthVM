#!/usr/bin/env bash
# tests/check-invd-wbinvd-fidelity.sh -- StealthVM R23 INVD/WBINVD gate.
#
# Verifies patches/kvm/invd-wbinvd-fidelity.patch end to end at the static +
# source level (no kernel build / VM boot needed):
#
#   W. WIRING  -- the patch is listed in the module 08 priority array AND the
#                 patches/kvm/README.md apply order (after rdtsc-flatten);
#                 module 19 plumbs stealthvm_cache_fidelity; stealthvm.conf.example
#                 carries STEALTHVM_CACHE_FIDELITY; the patch registers the
#                 module param.
#   L. LOGIC   -- the patch: calls the real host-safe flush wbinvd_on_all_cpus();
#                 NEVER calls raw invd(); distinguishes INVD (writeback=false)
#                 from WBINVD (writeback=true); runs the flush BEFORE upstream's
#                 need_emulate_wbinvd() early-return (so an ordinary VM flushes);
#                 is gated on READ_ONCE(stealthvm_cache_fidelity); and sets the
#                 RDTSC exit-class flag stealthvm_rdtsc_special_exit.
#   S. SYMBOLS -- against a PRISTINE Linux tree, the upstream functions the patch
#                 edits exist with the v6.6 shape (kvm_emulate_invd,
#                 kvm_emulate_wbinvd_noskip, need_emulate_wbinvd), INVD is
#                 upstream-NOP (kvm_emulate_as_nop) and WBINVD upstream
#                 early-returns on !need_emulate_wbinvd, and wbinvd_on_all_cpus()
#                 is a declared, exported helper. The RDTSC field this patch sets
#                 is provided by rdtsc-flatten.patch.
#   A. APPLY   -- rdtsc-flatten.patch then invd-wbinvd-fidelity.patch apply with
#                 the module 08 method (patch -p1 -F3 -N); the applied x86.c
#                 encodes the fidelity path in both handlers.
#
# NOT verified here (needs real kernel build + VM boot): that the compiled
# kvm.ko actually flushes the cache and that the WBINVD RDTSC delta is realistic
# on hardware. The report records that boundary honestly.
#
# Exit: 0 pass | 1 fail | 2 setup error | 77 prerequisite (no pristine tree, or one
#       without asm/smp.h, so the flush helper was not checked).
# Tree resolution mirrors check-kvm-cpuid16-forward.sh.
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
KDIR="${REPO_ROOT}/patches/kvm"
PATCH="${KDIR}/invd-wbinvd-fidelity.patch"
RDTSC="${KDIR}/rdtsc-flatten.patch"
MOD08="${REPO_ROOT}/modules/08-kvm-patch.sh"
MOD19="${REPO_ROOT}/modules/19-rdtsc-shaping.sh"
README="${KDIR}/README.md"
CONF="${REPO_ROOT}/stealthvm.conf.example"
REL="arch/x86/kvm/x86.c"
HREL="arch/x86/include/asm/kvm_host.h"

fail=0
err() { printf 'FAIL: %s\n' "$*" >&2; fail=$(( fail + 1 )); }
ok()  { printf 'ok  : %s\n' "$*"; }

command -v patch >/dev/null 2>&1 || { printf 'FAIL: patch(1) not found\n' >&2; exit 2; }
for f in "$PATCH" "$RDTSC" "$MOD08" "$MOD19" "$README" "$CONF"; do
    [[ -r "$f" ]] || { printf 'FAIL: missing %s\n' "$f" >&2; exit 2; }
done

PATCH_LF="$(tr -d '\r' < "$PATCH")"
has()   { printf '%s\n' "$PATCH_LF" | grep -Fq -- "$1"; }
hasre() { printf '%s\n' "$PATCH_LF" | grep -Eq -- "$1"; }

echo ""
echo "R23 INVD/WBINVD fidelity gate"
echo ""

# ------------------------------------------------------------------ W. WIRING
grep -q 'patches/kvm/invd-wbinvd-fidelity.patch' "$MOD08" \
    || err "modules/08 priority array does not list invd-wbinvd-fidelity.patch"
grep -q 'invd-wbinvd-fidelity' "$README" \
    || err "patches/kvm/README.md does not mention invd-wbinvd-fidelity"
grep -q 'stealthvm_cache_fidelity' "$MOD19" \
    || err "modules/19 does not plumb stealthvm_cache_fidelity"
grep -q 'STEALTHVM_CACHE_FIDELITY' "$MOD19" \
    || err "modules/19 does not read STEALTHVM_CACHE_FIDELITY"
grep -q 'STEALTHVM_CACHE_FIDELITY' "$CONF" \
    || err "stealthvm.conf.example lacks STEALTHVM_CACHE_FIDELITY"
hasre '\+module_param_named\(stealthvm_cache_fidelity,' \
    || err "patch does not register module_param_named(stealthvm_cache_fidelity, ...)"
(( fail == 0 )) && ok "wiring: priority array, README, module 19 plumbing, conf knob, module param"

# ------------------------------------------------------------------- L. LOGIC
fl=$fail
has 'wbinvd_on_all_cpus();' \
    || err "patch does not call the host-safe wbinvd_on_all_cpus() flush"
# Host safety: the patch must never emit a raw INVD -- neither a bare `invd();`
# C call nor the inline-asm mnemonic `asm volatile("invd")` -- which would discard
# the host's dirty cache lines instead of writing them back.  Scan only ADDED
# lines, drop the diff '+' and any doc-comment lines (so prose that merely NAMES
# invd() -- e.g. the "NEVER issues raw invd()" rationale in the helper's comment --
# is not taken for a call), then match `invd` as a WHOLE token: not preceded by a
# word char (excludes `wbinvd`, `kvm_emulate_invd`, `need_emulate_wbinvd`) and not
# followed by one (so `invd(`, `invd"`, bare `invd` all fire).  The log strings
# "INVD"/"WBINVD" are upper-case and never match this lower-case token.
if printf '%s\n' "$PATCH_LF" | grep -E '^\+' \
     | sed -E 's/^\+//' \
     | grep -Ev '^[[:space:]]*(\*|//|/\*)' \
     | grep -Eq '(^|[^A-Za-z0-9_])invd([^A-Za-z0-9_]|$)'; then
    err "patch contains a raw invd() call (would discard host dirty cache)"
fi
has 'stealthvm_cache_flush(vcpu, false)' \
    || err "INVD path does not call stealthvm_cache_flush(..., false) (INVD/WBINVD distinction)"
has 'stealthvm_cache_flush(vcpu, true)' \
    || err "WBINVD path does not call stealthvm_cache_flush(..., true) (INVD/WBINVD distinction)"
has 'READ_ONCE(stealthvm_cache_fidelity)' \
    || err "flush is not gated on READ_ONCE(stealthvm_cache_fidelity)"
has 'vcpu->arch.stealthvm_rdtsc_special_exit = true;' \
    || err "flush does not set the RDTSC exit-class flag stealthvm_rdtsc_special_exit"
# the fidelity path must run BEFORE the upstream need_emulate_wbinvd early-return
# so an ordinary (non-noncoherent-DMA) VM still flushes.
gate_ln="$(printf '%s\n' "$PATCH_LF" | grep -n 'if (READ_ONCE(stealthvm_cache_fidelity)) {' | head -1 | cut -d: -f1 || true)"
need_ln="$(printf '%s\n' "$PATCH_LF" | grep -n 'if (!need_emulate_wbinvd(vcpu))' | head -1 | cut -d: -f1 || true)"
if [[ -z "$gate_ln" || -z "$need_ln" ]] || (( gate_ln >= need_ln )); then
    err "WBINVD fidelity path must precede the upstream need_emulate_wbinvd() early-return (gate=$gate_ln need=$need_ln)"
fi
# rdtsc-flatten must provide the field this patch sets.
grep -q 'stealthvm_rdtsc_special_exit' "$RDTSC" \
    || err "rdtsc-flatten.patch does not provide stealthvm_rdtsc_special_exit (field this patch sets)"
(( fail == fl )) && ok "logic: real flush, no raw invd(), INVD/WBINVD distinct, pre-early-return, gated, exit-class"

# --------------------------------------------------- resolve a pristine tree
TREE="${1:-${STEALTHVM_PRISTINE_LINUX:-${KVM_TREE:-}}}"
if [[ -z "$TREE" ]]; then
    for cand in "${REPO_ROOT}/.cache/linux-7.3.11" "${REPO_ROOT}/reference/linux"; do
        [[ -r "${cand}/${REL}" ]] && { TREE="$cand"; break; }
    done
fi
if [[ -z "$TREE" || ! -r "${TREE}/${REL}" ]]; then
    cat >&2 <<EOF
SKIP: INVD/WBINVD apply/symbol gate could NOT verify -- no pristine Linux tree
      with ${REL}. Provide: \$1, STEALTHVM_PRISTINE_LINUX=/path, KVM_TREE=/path,
      .cache/linux-7.3.11, or reference/linux. (exit 77 = prerequisite, NOT a pass.)
EOF
    (( fail > 0 )) && exit 1
    exit 77
fi

# ----------------------------------------------------------------- S. SYMBOLS
PRIS="${TREE}/${REL}"
grep -q 'int kvm_emulate_invd(struct kvm_vcpu \*vcpu)' "$PRIS" \
    || err "pristine x86.c lacks kvm_emulate_invd() (v6.6 shape changed)"
grep -q 'static int kvm_emulate_wbinvd_noskip(struct kvm_vcpu \*vcpu)' "$PRIS" \
    || err "pristine x86.c lacks kvm_emulate_wbinvd_noskip() (v6.6 shape changed)"
grep -q 'static bool need_emulate_wbinvd(struct kvm_vcpu \*vcpu)' "$PRIS" \
    || err "pristine x86.c lacks need_emulate_wbinvd() (v6.6 shape changed)"
# INVD is upstream NOP; WBINVD upstream early-returns when !need_emulate_wbinvd.
awk '/int kvm_emulate_invd\(/{g=1} g&&/kvm_emulate_as_nop\(vcpu\)/{print "nop";exit} /^}/{if(g)g=0}' "$PRIS" | grep -q nop \
    || err "pristine kvm_emulate_invd() is not the upstream kvm_emulate_as_nop() NOP"
grep -q 'return kvm_arch_has_noncoherent_dma(vcpu->kvm);' "$PRIS" \
    || err "pristine need_emulate_wbinvd() is not kvm_arch_has_noncoherent_dma()"
SMP="${TREE}/arch/x86/include/asm/smp.h"
skipped=0
if [[ -r "$SMP" ]]; then
    grep -q 'wbinvd_on_all_cpus(void)' "$SMP" \
        || err "wbinvd_on_all_cpus() not declared in asm/smp.h (helper unavailable)"
else
    skipped=1
    printf 'note: %s not readable -- wbinvd_on_all_cpus() declaration not re-checked\n' "$SMP"
fi

# ------------------------------------------------------------------- A. APPLY
WORK="$(mktemp -d "${TMPDIR:-/tmp}/invd-fidelity.XXXXXX")"
trap 'rm -rf -- "$WORK"' EXIT
mkdir -p "$WORK/arch/x86/kvm" "$WORK/arch/x86/include/asm"
cp -- "$PRIS" "$WORK/$REL"
cp -- "${TREE}/${HREL}" "$WORK/$HREL"

printf '  tree : %s\n' "$TREE"
printf '  order: rdtsc-flatten.patch -> invd-wbinvd-fidelity.patch\n'

if patch -p1 -F3 -N -d "$WORK" --silent < "$RDTSC" >/dev/null 2>&1; then
    ok "rdtsc-flatten.patch applies (prereq for the exit-class field)"
else
    err "rdtsc-flatten.patch failed to apply to pristine tree"
fi
if patch -p1 -F3 -N -d "$WORK" --dry-run < "$PATCH" >/dev/null 2>&1; then
    patch -p1 -F3 -N -d "$WORK" --silent < "$PATCH" >/dev/null 2>&1 \
        || err "invd-wbinvd-fidelity.patch failed to apply (real)"
    ok "invd-wbinvd-fidelity.patch applies (patch -F3 -N)"
else
    err "invd-wbinvd-fidelity.patch dry-run FAILED against pristine+rdtsc tree"
fi

APPLIED="$WORK/$REL"
if [[ -r "$APPLIED" ]]; then
    grep -q 'static void stealthvm_cache_flush(struct kvm_vcpu \*vcpu, bool writeback)' "$APPLIED" \
        || err "applied x86.c lacks stealthvm_cache_flush() definition"
    # both handlers now gate on the knob before doing the upstream thing.
    awk '/int kvm_emulate_invd\(/{g=1} g&&/READ_ONCE\(stealthvm_cache_fidelity\)/{print "hit";exit} /^}/{if(g)g=0}' "$APPLIED" | grep -q hit \
        || err "applied kvm_emulate_invd() does not gate on stealthvm_cache_fidelity"
    awk '/kvm_emulate_wbinvd_noskip\(struct/{g=1} g&&/stealthvm_cache_flush\(vcpu, true\)/{print "hit";exit} /^}/{if(g)g=0}' "$APPLIED" | grep -q hit \
        || err "applied kvm_emulate_wbinvd_noskip() does not call the fidelity flush"
    (( fail == 0 )) && ok "applied x86.c encodes the fidelity path in both INVD and WBINVD handlers"
else
    err "applied x86.c not found at $APPLIED"
fi

echo ""
if (( fail == 0 && skipped )); then
    printf 'SKIP: helper declaration not checked (exit 77 = not verified, NOT a pass)\n' >&2
    exit 77
fi
if (( fail == 0 )); then
    ok "R23 INVD/WBINVD gate PASS (static + source + apply; kvm.ko build/boot NOT exercised)"
    exit 0
fi
printf 'FAIL: R23 INVD/WBINVD gate: %d issue(s)\n' "$fail" >&2
exit 1
