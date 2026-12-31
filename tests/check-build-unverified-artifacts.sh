#!/usr/bin/env bash
# tests/check-build-unverified-artifacts.sh -- StealthVM R23 Astra2 (AR-34/35/37)
#
# FAIL-CLOSED deploy gate for the build-dependent kernel/QEMU artifacts the
# Astra2 audit flagged. Compile, ASL and boot results cannot be observed in
# this toolkit environment, so this gate reasons about what IS statically
# decidable (structural C defects, unreadable inputs) and defers the rest to
# an explicit build or a matching operator record.
#
#   AR-34  patches/kvm/stealthvm-uuid-ioctl.patch
#          Look for the original nested-definition pattern in an ioctl
#          switch hunk. A negative match cannot certify C scope or linkage,
#          but a positive match is a hard, statically-decidable defect.
#          (PR #30 moved the function/file-scope constructs out of
#          kvm_vm_ioctl(); detect_ar34 no longer fires on the shipped patch.)
#
#   AR-35  templates/stealthvm-anchor-helper.c, templates/stealthvm-set-vm-uuid.c
#          A separate-process helper that issues VM-level KVM ioctls. The kernel
#          saves the creating mm at VM creation and returns -EIO to any caller
#          whose mm differs, BEFORE the command switch (virt/kvm/kvm_main.c), so
#          a cross-process --get/--set cannot succeed. This is an UNRESOLVED,
#          separate design issue -- NOT a static C defect and NOT a build
#          failure (the helper compiles; it fails gracefully at runtime: exit 4
#          on ioctl failure, errno reported, cookie unlinked only on success,
#          and the 85 hook preserves the cookie on any helper non-zero, AR-44).
#          It is therefore DECOUPLED from the KVM kernel-build lane: the default
#          kernel build is never blocked by AR-35 alone. It is surfaced as an
#          unresolved informational note, and is only hard-gated (evidence
#          record required) when the operator explicitly opts the helper deploy
#          in via STEALTHVM_UUID_HELPER_DEPLOY=true.
#
#   AR-37  Scan added includes in all shipped QEMU patch directories for
#          the four QEMU 11.0.3-relocated paths (hw/boards.h,
#          sysemu/numa.h, hw/qdev-properties.h, exec/memory.h). The shipped
#          patches now use hw/core/boards.h, system/numa.h,
#          hw/core/qdev-properties.h and system/memory.h respectively; this
#          remains a regression check for the obsolete spellings, not a
#          general header resolver.
#
# Policy (R23 default-kernel-on)
#   Deployment lanes, each selected independently:
#       KVM_PATCH=true                   -> AR-34 kernel patch (part of kvm.ko)
#       QEMU_ACPI_BUILD=true             -> AR-37 QEMU bundle
#       STEALTHVM_UUID_HELPER_DEPLOY=true -> AR-35 cross-mm helper (opt-in)
#   With ALL false, findings are informational and the gate never blocks.
#
#   * A static finding (AR-34 / AR-37) for a SELECTED lane ALWAYS blocks
#     deployment and can NEVER be bypassed by an evidence record.
#   * KVM lane, no static defect:
#       - STEALTHVM_KVM_BUILD=1 (the shipped default): preflight needs no
#         evidence. This says nothing about whether module 08 ran or succeeded.
#       - STEALTHVM_KVM_BUILD=0 (review-only, patch-apply but no build): a
#         matching STEALTHVM_BUILD_VERIFIED_RECORD is required, else refused.
#   * QEMU lane (QEMU_ACPI_BUILD=true), no static defect: a matching evidence
#     record is required, else refused (no in-install QEMU build path here).
#   * Helper lane (AR-35, opt-in), unreadable helper source -> error (2); else
#     a matching evidence record is required, else refused (unresolved design).
#   * An input or detector error always returns 2.
#
# Exit
#   0 - no selected lane is refused (not opted in; or opted in with no static
#       defect AND [build requested for KVM] OR [matching operator record]).
#   1 - a selected lane is refused: a static defect was detected, OR a lane
#       that needs build-evidence has none -> deployment refused (fail-closed).
#   2 - a present patch/helper could not be read or a detector failed. An
#       absent artifact is not shipped and has nothing to scan.

set -uo pipefail

gate_dir="$(dirname -- "${BASH_SOURCE[0]}")" || exit 2
CDPATH='' cd -- "$gate_dir/.." || exit 2

GATE="check-build-unverified-artifacts"
log()  { printf '%s: %s\n' "$GATE" "$*" >&2; }
okln() { printf 'ok  : %s\n' "$*" >&2; }
errln(){ printf 'FAIL: %s\n' "$*" >&2; }

CONF="stealthvm.conf"
[[ -r "$CONF" ]] || CONF="stealthvm.conf.example"

# --- config read (env wins; else the conf; else the given default) ----------
read_val() {
    local name="$1" def="$2" v=""
    v="${!name:-}"
    if [[ -z "$v" && -r "$CONF" ]]; then
        v=$(sed -n "s/^[[:space:]]*${name}=[\"']\{0,1\}\([A-Za-z0-9_]*\).*/\1/p" "$CONF" \
            | tail -n1)
    fi
    [[ -n "$v" ]] || v="$def"
    printf '%s' "$v"
}
is_true() { [[ "$1" == "true" ]]; }   # match the modules' `== "true"` convention

KVM_PATCH_V="$(read_val KVM_PATCH false)"
QEMU_ACPI_BUILD_V="$(read_val QEMU_ACPI_BUILD false)"
# STEALTHVM_KVM_BUILD mirrors module 08's ${STEALTHVM_KVM_BUILD:-0}: 1 = build
# during install, 0 = apply-only review. Default 0 when unset anywhere.
STEALTHVM_KVM_BUILD_V="$(read_val STEALTHVM_KVM_BUILD 0)"
# AR-35 helper deploy opt-in (decoupled from KVM_PATCH). Default false.
UUID_HELPER_DEPLOY_V="$(read_val STEALTHVM_UUID_HELPER_DEPLOY false)"

# --- flagged artifacts ------------------------------------------------------
KVM_PATCH_FILE="patches/kvm/stealthvm-uuid-ioctl.patch"
HELPER_FILES=(templates/stealthvm-anchor-helper.c templates/stealthvm-set-vm-uuid.c)
shopt -s nullglob
QEMU_AR37_FILES=(patches/qemu-*/*.patch)
shopt -u nullglob

# Inspect inputs in the parent shell. A status assigned inside $(...) is
# lost on return and must never turn a failed scan into a clean result.
for f in "$KVM_PATCH_FILE" "${QEMU_AR37_FILES[@]}"; do
    if [[ -e "$f" && ( ! -f "$f" || ! -r "$f" ) ]]; then
        errln "cannot read patch: $f"
        exit 2
    fi
done

# --- AR-34: nested function definition inside kvm_vm_ioctl() ----------------
detect_ar34() {
    local f="$KVM_PATCH_FILE"
    [[ -e "$f" ]] || return 0
    awk '
      # Reset per hunk.
      /^@@/        { inh=1; sw=0; defn=0; fscope=0; sig=0; next }
      !inh         { next }
      # Match an ioctl switch in context or added lines.
      /^[ +].*switch[[:space:]]*\([[:space:]]*ioctl[[:space:]]*\)/ { sw=1 }
      # File-scope-only constructs added inside the body are a direct tell.
      /^\+[[:space:]]*DEFINE_SPINLOCK[[:space:]]*\(/ { fscope=1 }
      # Added function SIGNATURE line: "+[static] <type...> name(args)" with no
      # trailing ";" and not a control statement -- followed by "+{".
      {
        if ($0 ~ /^\+[[:space:]]*(static[[:space:]]+)?[A-Za-z_][A-Za-z0-9_ \t]*[ \t\*]+[A-Za-z_][A-Za-z0-9_]*[[:space:]]*\(.*\)[[:space:]]*$/ \
            && $0 !~ /;[[:space:]]*$/ \
            && $0 !~ /(^|[^A-Za-z_])(if|for|while|switch|return|sizeof|case)([^A-Za-z0-9_]|$)/) {
          sig=1; next
        }
        if (sig && $0 ~ /^\+[[:space:]]*\{[[:space:]]*$/) { defn=1 }
        sig=0
      }
      # Co-occurrence is a warning, not a C scope analysis.
      (sw && (defn || fscope)) { found=1 }
      END { if (found) print "hit" }
    ' "$f"
}

# --- AR-37: added #include of a path QEMU 11.0.3 relocated ------------------
detect_ar37() {
    (( ${#QEMU_AR37_FILES[@]} )) || return 0
    awk '
      BEGIN {
        stale["hw/boards.h"] = stale["sysemu/numa.h"] = 1
        stale["hw/qdev-properties.h"] = stale["exec/memory.h"] = 1
      }
      /^\+[[:space:]]*#[[:space:]]*include[[:space:]]*["<]/ {
        sub(/^\+[[:space:]]*#[[:space:]]*include[[:space:]]*["<]/, "")
        sub(/[">].*$/, "")
        if ($0 in stale) print FILENAME ":" FNR " " $0
      }
    ' "${QEMU_AR37_FILES[@]}"
}

AR34_HIT="$(detect_ar34)" || { errln "AR-34 scan failed"; exit 2; }
AR37_HIT="$(detect_ar37)" || { errln "AR-37 scan failed"; exit 2; }
if [[ -n "$AR37_HIT" ]]; then
    while IFS= read -r finding; do
        log "AR-37: $finding (relocated in QEMU 11.0.3)"
    done <<< "$AR37_HIT"
fi

defects=()
[[ -n "$AR34_HIT" ]] && defects+=("AR-34 ${KVM_PATCH_FILE}: possible nested definition in ioctl switch hunk")
[[ -n "$AR37_HIT" ]] && defects+=("AR-37 qemu bundle: #include uses a path QEMU 11.0.3 relocated")

log "KVM_PATCH=${KVM_PATCH_V}  STEALTHVM_KVM_BUILD=${STEALTHVM_KVM_BUILD_V}  QEMU_ACPI_BUILD=${QEMU_ACPI_BUILD_V}  STEALTHVM_UUID_HELPER_DEPLOY=${UUID_HELPER_DEPLOY_V}  (conf: ${CONF})"
if ((${#defects[@]})); then
    for d in "${defects[@]}"; do log "detected: $d"; done
else
    log "no static defect detected in the flagged artifacts"
fi

# --- intents ----------------------------------------------------------------
kvm_intent=0;    is_true "$KVM_PATCH_V"          && kvm_intent=1
qemu_intent=0;   is_true "$QEMU_ACPI_BUILD_V"    && qemu_intent=1
helper_intent=0; is_true "$UUID_HELPER_DEPLOY_V" && helper_intent=1
build_now=0;     [[ "$STEALTHVM_KVM_BUILD_V" == "1" ]] && build_now=1

if (( ! kvm_intent && ! qemu_intent && ! helper_intent )); then
    okln "build-dependent artifacts present but NOT selected for deploy" \
         "(KVM_PATCH=${KVM_PATCH_V}, QEMU_ACPI_BUILD=${QEMU_ACPI_BUILD_V}, STEALTHVM_UUID_HELPER_DEPLOY=${UUID_HELPER_DEPLOY_V}); gate does not block a default install"
    ((${#defects[@]})) && log "NOTE: findings block deployment of the affected artifacts when selected"
    exit 0
fi

RECORD="${STEALTHVM_BUILD_VERIFIED_RECORD:-}"

# Name the first failed prerequisite without publishing operator paths in CI.
check_evidence_input() {
    local lane="$1" key="$2" path="$3" reason
    if [[ -z "$path" ]]; then
        reason="is unset or empty"
    elif [[ ! -f "$path" ]]; then
        reason="does not resolve to a regular file"
    elif [[ ! -r "$path" ]]; then
        reason="is not readable"
    elif [[ ! -s "$path" ]]; then
        reason="points to an empty file"
    else
        return 0
    fi
    log "$lane: $key $reason"
    return 1
}

# Bind an operator statement to this revision and the explicitly supplied
# artifact. Never take a file path from the statement itself. Only record-
# gated lanes need Python, Git metadata and a clean tracked checkout.
record_matches() {
    local lane="$1" key="STEALTHVM_${1^^}_ARTIFACT" artifact head timestamp prefix py
    artifact="${!key:-}"
    check_evidence_input "$lane" STEALTHVM_BUILD_VERIFIED_RECORD "$RECORD" || return 1
    check_evidence_input "$lane" "$key" "$artifact" || return 1
    if ! prefix=$(git rev-parse --show-prefix) || [[ -n "$prefix" ]] ||
       ! head=$(git rev-parse --verify HEAD) ||
       ! timestamp=$(git show -s --format=%ct "$head") ||
       ! git diff --no-ext-diff --quiet "$head" --; then
        log "$lane: cannot attribute evidence to a clean tracked revision"
        return 1
    fi
    for py in python python3; do
        command -v "$py" >/dev/null 2>&1 || continue
        "$py" -I - "$RECORD" "$head" "$timestamp" "$lane" "$artifact" <<'PY'
import datetime, hashlib, json, sys, time

def unique(pairs):
    obj = dict(pairs)
    if len(obj) != len(pairs):
        raise ValueError("duplicate field")
    return obj

record, head, timestamp, lane, artifact = sys.argv[1:]
try:
    with open(record, encoding="utf-8") as f:
        doc = json.load(f, object_pairs_hook=unique)
    row = doc["targets"][lane]
    if doc["commit"] != head or row["result"] != "pass" or (lane == "helper" and row["boot"] != "pass"):
        raise ValueError("commit or result mismatch")
    when = datetime.datetime.fromisoformat(row["completed_at"].replace("Z", "+00:00"))
    if when.tzinfo is None or not int(timestamp) <= when.timestamp() <= time.time():
        raise ValueError("time outside revision interval")
    digest = hashlib.sha256()
    with open(artifact, "rb") as f:
        for block in iter(lambda: f.read(1024 * 1024), b""):
            digest.update(block)
    if digest.hexdigest() != row["artifact_sha256"]:
        raise ValueError("artifact mismatch")
except (KeyError, ValueError, TypeError, AttributeError, OSError, OverflowError) as exc:
    sys.exit(f"{lane}: unmatched operator evidence ({exc})")
PY
        return $?
    done
    log "$lane: Python unavailable for evidence validation"
    return 1
}

# AR-35 is always surfaced for visibility whenever the helper sources ship but
# the operator did NOT opt into deploying them -- it stays an unresolved,
# non-blocking note so the default kernel build is never refused on its account.
if (( ! helper_intent )); then
    helper_present=0
    for h in "${HELPER_FILES[@]}"; do [[ -e "$h" ]] && helper_present=1; done
    (( helper_present )) && log "NOTE: AR-35 unresolved (cross-mm separate-process helper -EIO) -- ${HELPER_FILES[*]} install best-effort via STEALTHVM_VM_UUID_ENABLE / STEALTHVM_ANCHOR_MIGRATION_ENABLE; NOT gated here. Set STEALTHVM_UUID_HELPER_DEPLOY=true to require an isolated build+boot attestation for the helper."
fi

# --- per-lane decision ------------------------------------------------------
refused=0

# KVM lane --------------------------------------------------------------------
if (( kvm_intent )); then
    if [[ -n "$AR34_HIT" ]]; then
        log "selected: KVM_PATCH=true selects ${KVM_PATCH_FILE} (AR-34, part of the patched kvm.ko)"
        errln "KVM lane: a static defect was detected in ${KVM_PATCH_FILE} (AR-34) -- deployment refused (fail-closed). A static structural defect can NEVER be bypassed by a build-evidence record; fix it and re-verify in an approved isolated build."
        refused=1
    elif (( build_now )); then
        log "selected: KVM_PATCH=true selects ${KVM_PATCH_FILE} (AR-34, no static defect)"
        okln "KVM preflight allowed: no static defect AND STEALTHVM_KVM_BUILD=1. Module 08 execution and build/link success are unverified."
    elif record_matches kvm; then
        okln "KVM lane allowed (review-only, STEALTHVM_KVM_BUILD=0): no static defect; deploy allowed on operator isolated-build attestation (STEALTHVM_BUILD_VERIFIED_RECORD)."
    else
        errln "KVM lane: review-only (STEALTHVM_KVM_BUILD=0) but no approved isolated-build evidence matching HEAD and STEALTHVM_KVM_ARTIFACT."
        refused=1
    fi
fi

# QEMU lane (out of scope here; default false; record-gated when selected) -----
if (( qemu_intent )); then
    log "selected: QEMU_ACPI_BUILD=true selects the AR-37 QEMU bundle (scanned ${#QEMU_AR37_FILES[@]} patches)"
    if [[ -n "$AR37_HIT" ]]; then
        errln "QEMU lane: a static defect was detected in the AR-37 bundle -- deployment refused (fail-closed). A static structural defect can NEVER be bypassed by a build-evidence record."
        refused=1
    elif record_matches qemu; then
        okln "QEMU lane allowed: no static defect; deploy allowed on operator isolated-build attestation (STEALTHVM_BUILD_VERIFIED_RECORD)."
    else
        errln "QEMU lane: no approved isolated-build evidence matching HEAD and STEALTHVM_QEMU_ARTIFACT."
        refused=1
    fi
fi

# Helper lane (AR-35 opt-in; unresolved cross-mm design) -----------------------
if (( helper_intent )); then
    for h in "${HELPER_FILES[@]}"; do
        if [[ -e "$h" && ( ! -f "$h" || ! -r "$h" ) ]]; then
            errln "cannot read helper source: $h"
            exit 2
        fi
    done
    log "selected: STEALTHVM_UUID_HELPER_DEPLOY=true selects ${HELPER_FILES[*]} (AR-35, cross-mm -EIO, unresolved design issue)"
    if record_matches helper; then
        okln "Helper lane allowed on operator isolated build+boot attestation (STEALTHVM_BUILD_VERIFIED_RECORD). AR-35 remains an UNRESOLVED design limitation -- the cross-mm ioctl path cannot be certified here."
    else
        errln "Helper lane: AR-35 is unresolved and no build+boot attestation matches HEAD and STEALTHVM_HELPER_ARTIFACT. Deployment refused."
        refused=1
    fi
fi

if (( refused )); then
    errln "one or more selected lanes were refused (fail-closed). Review the findings above."
    exit 1
fi
okln "selected lanes passed preflight only. Operator statements are unauthenticated. This check did not build or boot anything."
exit 0
