#!/usr/bin/env bash
# tests/check-kvm-struct-anchor-apply.sh -- StealthVM R23 (SV-048)
#
# git-apply (zero-fuzz) regression gate for the struct kvm_hv additions in
# patches/kvm/hv-persona-full.patch and patches/kvm/hv-reference-tsc.patch.
#
# Rationale
# ---------
# Both patches add fields to `struct kvm_hv` in
# arch/x86/include/asm/kvm_host.h.  Pre-SV-048 they BOTH anchored on the
# same context:
#
#       struct hv_partition_assist_pg *hv_pa_pg;
#       struct kvm_hv_syndbg hv_syndbg;
#   +   <new fields>
#       };
#
# so whichever applied first consumed that context; the second no longer
# matched at zero fuzz and only landed via `patch --fuzz`.  The chain uses
# `patch -F3`, which papered over the collision, so nothing flagged the
# undocumented, order-sensitive coupling.
#
# SV-048 gives each patch a DISTINCT anchor:
#   * hv-persona-full  -> inserts after hv_pa_pg / hv_syndbg  (pristine)
#   * hv-reference-tsc -> inserts after the persona-full tail
#                         (stealthvm_hv_crash_ctl / stealthvm_hv_in_reset)
# so, applied IN ORDER (persona-full first), both land at zero fuzz under
# the strict `git apply`.  This gate is the regression guard: if a future
# edit re-collides the two anchors, `git apply --check` of the second hunk
# fails and this gate trips -- long before `patch -F3` would silently
# misplace the fields.
#
# Scope: only the kvm_host.h hunks are exercised (`git apply
# --include=*kvm_host.h`), because that is where the struct-anchor
# collision lives; the hyperv.c hunks carry their own build-order
# dependencies (hv-msr-shape et al.) covered by the apply chain and the
# static symbol-collision gate.
#
# Exit codes
#   0  -- both struct hunks apply, in order, at zero fuzz; both field
#         sets present.
#   1  -- a struct hunk failed to apply at zero fuzz, or a field set is
#         missing (the SV-048 regression).
#   2  -- setup error (git/patch dir/patches missing).
#   77 -- prerequisite unavailable: no pristine Linux 7.3.11 tree reachable.
#         Matches check-qemu-apply-order.sh -- an un-run gate is NOT a pass.
#
# Overrides (first match wins; SV-042: no developer-specific paths baked in)
#   $1                            positional: pristine Linux tree root
#   $STEALTHVM_PRISTINE_LINUX     pristine tree root
#   $KVM_TREE                     alt env name
#   ${REPO_ROOT}/.cache/linux-7.3.11 repo-relative snapshot

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
PATCH_DIR="${KVM_PATCH_DIR:-${REPO_ROOT}/patches/kvm}"

REL="arch/x86/include/asm/kvm_host.h"
PERSONA="hv-persona-full.patch"
REFTSC="hv-reference-tsc.patch"

info() { printf 'info: %s\n' "$*"; }
err()  { printf 'FAIL: %s\n' "$*" >&2; }

command -v git   >/dev/null 2>&1 || { err "git not found in PATH";   exit 2; }

if [[ ! -d "$PATCH_DIR" ]]; then err "patches dir missing: $PATCH_DIR"; exit 2; fi
for p in "$PERSONA" "$REFTSC"; do
    [[ -r "$PATCH_DIR/$p" ]] || { err "patch missing: $PATCH_DIR/$p"; exit 2; }
done

# ---------------------------------------------------------------------
# Resolve a pristine Linux 7.3.11 tree (needs only $REL to exist under it).
# ---------------------------------------------------------------------
TREE="${1:-${STEALTHVM_PRISTINE_LINUX:-${KVM_TREE:-}}}"
if [[ -z "$TREE" ]]; then
    for cand in "${REPO_ROOT}/.cache/linux-7.3.11"; do
        [[ -d "$cand" ]] && { TREE="$cand"; break; }
    done
fi
if [[ -z "$TREE" || ! -r "${TREE}/${REL}" ]]; then
    cat >&2 <<EOF
SKIP: SV-048 struct-anchor git-apply gate could NOT verify -- no pristine
      Linux 7.3.11 tree with ${REL}.
      Provide one via: \$1, STEALTHVM_PRISTINE_LINUX=/path, KVM_TREE=/path,
      or drop a tree under .cache/linux-7.3.11.
      (exit 77 = prerequisite unavailable, this is NOT a pass.)
EOF
    exit 77
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/kvm-struct-anchor.XXXXXX")"
trap 'rm -rf -- "$WORK"' EXIT
mkdir -p "$WORK/$(dirname "$REL")"
cp -- "${TREE}/${REL}" "$WORK/$REL"

echo ""
echo "SV-048 struct-anchor git-apply gate -- struct kvm_hv (kvm_host.h)"
printf '  tree    : %s\n' "$TREE"
printf '  order   : %s -> %s\n' "$PERSONA" "$REFTSC"
echo ""

# apply_struct_hunk <patchfile> -- git apply (zero fuzz) the kvm_host.h
# hunk(s) of <patchfile>, into $WORK. Returns non-zero on any failure.
apply_struct_hunk() {
    local pf="$1"
    git -C "$WORK" apply -p1 --include="*kvm_host.h" --check "$pf" 2>/dev/null \
        && git -C "$WORK" apply -p1 --include="*kvm_host.h" "$pf" 2>/dev/null
}

rc=0

if apply_struct_hunk "$PATCH_DIR/$PERSONA"; then
    info "ok  : $PERSONA struct hunk applied at zero fuzz"
else
    err "$PERSONA struct hunk did NOT apply at zero fuzz against pristine"
    rc=1
fi

if (( rc == 0 )); then
    if apply_struct_hunk "$PATCH_DIR/$REFTSC"; then
        info "ok  : $REFTSC struct hunk applied at zero fuzz AFTER $PERSONA"
    else
        err "$REFTSC struct hunk did NOT apply at zero fuzz after $PERSONA"
        err "  -> SV-048 regression: the two struct kvm_hv anchors collide."
        err "     Re-anchor $REFTSC onto the persona-full tail (crash_ctl/in_reset)."
        rc=1
    fi
fi

# Both field sets must be present and distinct.
if (( rc == 0 )); then
    miss=""
    grep -q 'stealthvm_hv_in_reset'   "$WORK/$REL" || miss="$miss persona(in_reset)"
    grep -q 'stealthvm_hv_ref_tsc_live' "$WORK/$REL" || miss="$miss reftsc(ref_tsc_live)"
    if [[ -n "$miss" ]]; then
        err "missing field set(s) after apply:$miss"
        rc=1
    else
        info "ok  : both field sets present (persona + reference-tsc)"
    fi
fi

echo ""
if (( rc == 0 )); then
    info "PASS: struct kvm_hv additions apply in order at zero fuzz (git apply)"
else
    err "struct-anchor git-apply gate FAILED"
fi
exit "$rc"
