#!/usr/bin/env bash
# tests/check-build-unverified-artifacts.sh -- StealthVM R23 Astra2 (AR-34/35/37)
#
# FAIL-CLOSED deploy gate for the build-dependent kernel/QEMU artifacts the
# Astra2 audit flagged as unverifiable in this toolkit's build environment
# (no WSL / compiler / iasl -- compile, ASL and boot results cannot be
# observed here, so NONE of the artifacts below can be verified).
#
#   AR-34  patches/kvm/stealthvm-uuid-ioctl.patch
#          Adds file-scope constructs -- a DEFINE_SPINLOCK, static storage and
#          `static` function DEFINITIONS -- *inside* kvm_vm_ioctl(), between the
#          `kvm->mm != current->mm` guard and `switch (ioctl)`. Defining a
#          function inside another function body is not valid C; the hunk cannot
#          build as written.
#
#   AR-35  templates/stealthvm-anchor-helper.c, templates/stealthvm-set-vm-uuid.c
#          A separate-process helper that issues VM-level KVM ioctls. The kernel
#          saves the creating mm at VM creation and returns -EIO to any caller
#          whose mm differs, BEFORE the command switch (virt/kvm/kvm_main.c), so
#          a cross-process --get/--set cannot succeed. The helper already fails
#          explicitly (exit 4 on ioctl failure, errno reported) and unlinks the
#          cookie only on success, and the 85 hook preserves the cookie on any
#          helper non-zero (AR-44) -- i.e. state is preserved and failure is
#          explicit -- but the direct-call design itself needs kernel support
#          plus build+boot evidence that cannot be produced here.
#
#   AR-37  patches/qemu-acpi/v12a-env-helpers.patch,
#          patches/qemu-amd-pci/v1-amd-root-complex.patch,
#          patches/qemu-amd-pci/v2-amd-psp.patch
#          Add #include directives using PRE-reorg paths that QEMU 11.0.3
#          relocated (verified against the pinned upstream tree):
#              "hw/boards.h"          -> hw/core/boards.h
#              "sysemu/numa.h"        -> system/numa.h
#              "hw/qdev-properties.h" -> hw/core/qdev-properties.h
#              "exec/memory.h"        -> system/memory.h
#          so these translation units do not preprocess against 11.0.3 as-is.
#
# Per the audit, the remediation is to BLOCK deployment of these artifacts (keep
# the approved originals) rather than ship unverified / structurally-invalid
# changes. This gate does NOT rewrite them: they are the guest-identity feature
# surface that the maintenance scope must not complete or enable -- "fixing"
# them into building is explicitly out of scope. The honest, in-scope action is
# to refuse to deploy them without approved isolated-build evidence.
#
# Policy
#   * The artifacts deploy ONLY when the operator opts in:
#       KVM_PATCH=true        -> AR-34 patch + AR-35 helper
#       QEMU_ACPI_BUILD=true  -> AR-37 QEMU bundle
#     With BOTH false (the shipped defaults) nothing here is deployed, so this
#     gate does NOT block a default install -- it prints the known defects for
#     visibility and PASSES.
#   * With deploy opted in, the gate FAILS CLOSED: the selected artifacts carry
#     detected structural defects and/or are build/boot-unverifiable here, so
#     deployment is refused. An operator who has independently verified a FIXED
#     artifact set in an approved isolated build may point
#     STEALTHVM_BUILD_VERIFIED_RECORD at a readable evidence file; the gate then
#     downgrades the "unverified" refusal to a warning -- but ONLY when no static
#     defect was detected for the selected artifacts. A detected defect is never
#     overridable (a provably invalid artifact cannot be deployed).
#
# Exit
#   0 - deploy not opted in (defects printed for visibility), OR opted in with
#       no detected static defect AND an operator build-evidence record present.
#   1 - deploy opted in AND (a static defect was detected OR no build-evidence
#       record) -> deployment refused (fail-closed).
#   2 - could-not-verify: a flagged input exists but could not be read (a tool
#       error). An ABSENT artifact is not an error -- it simply is not shipped,
#       so there is nothing to gate for it.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

GATE="check-build-unverified-artifacts"
log()  { printf '%s: %s\n' "$GATE" "$*" >&2; }
okln() { printf 'ok  : %s\n' "$*" >&2; }
errln(){ printf 'FAIL: %s\n' "$*" >&2; }

CONF="stealthvm.conf"
[[ -r "$CONF" ]] || CONF="stealthvm.conf.example"

# --- config read (env wins; else the conf; else documented default "false") --
read_flag() {
    local name="$1" v=""
    v="${!name:-}"
    if [[ -z "$v" && -r "$CONF" ]]; then
        v=$(sed -n "s/^[[:space:]]*${name}=[\"']\{0,1\}\([A-Za-z0-9_]*\).*/\1/p" "$CONF" \
            | tail -n1)
    fi
    [[ -n "$v" ]] || v="false"
    printf '%s' "$v"
}
is_true() { [[ "$1" == "true" ]]; }   # match the modules' `== "true"` convention

KVM_PATCH_V="$(read_flag KVM_PATCH)"
QEMU_ACPI_BUILD_V="$(read_flag QEMU_ACPI_BUILD)"

# --- flagged artifacts ------------------------------------------------------
KVM_PATCH_FILE="patches/kvm/stealthvm-uuid-ioctl.patch"
HELPER_FILES=(templates/stealthvm-anchor-helper.c templates/stealthvm-set-vm-uuid.c)
QEMU_AR37_FILES=(patches/qemu-acpi/v12a-env-helpers.patch
                 patches/qemu-amd-pci/v1-amd-root-complex.patch
                 patches/qemu-amd-pci/v2-amd-psp.patch)

RC_INCOMPLETE=0   # set if a present file could not be read

readable_or_note() {
    # 0 = present+readable, 1 = absent (not shipped), 2 = present-but-unreadable
    local f="$1"
    if [[ -r "$f" ]]; then return 0; fi
    if [[ -e "$f" ]]; then RC_INCOMPLETE=1; log "cannot read present file: $f"; return 2; fi
    return 1
}

# --- AR-34: nested function definition inside kvm_vm_ioctl() ----------------
detect_ar34() {
    local f="$KVM_PATCH_FILE"
    readable_or_note "$f" || return 0
    awk '
      # Reset per hunk.
      /^@@/        { inh=1; sw=0; defn=0; sig=0; next }
      !inh         { next }
      # kvm_vm_ioctl dispatcher body present in this hunk (context or added)?
      /^[ +].*switch[[:space:]]*\(ioctl\)/ { sw=1 }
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
      # A function definition OR a file-scope static construct, inside the
      # ioctl dispatcher body, is the AR-34 defect.
      (sw && (defn || fscope)) { found=1 }
      END { if (found) print "hit" }
    ' "$f"
}

# --- AR-37: added #include of a path QEMU 11.0.3 relocated ------------------
# These four suffixes are the ones the audit flagged; verified against the
# pinned upstream tree (the real locations are hw/core/boards.h, system/numa.h,
# hw/core/qdev-properties.h, system/memory.h).
AR37_STALE=('hw/boards.h' 'sysemu/numa.h' 'hw/qdev-properties.h' 'exec/memory.h')
detect_ar37() {
    local f s esc hit=0
    for f in "${QEMU_AR37_FILES[@]}"; do
        readable_or_note "$f" || continue
        for s in "${AR37_STALE[@]}"; do
            esc="${s//./\\.}"
            if grep -qE "^\+#include[[:space:]]+\"${esc}\"" "$f"; then
                log "AR-37: $f adds #include \"$s\" (relocated in QEMU 11.0.3)"
                hit=1
            fi
        done
    done
    [[ "$hit" -eq 1 ]] && printf 'hit'
}

# ---------------------------------------------------------------------------
AR34_HIT="$(detect_ar34 || true)"
AR37_HIT="$(detect_ar37 || true)"

defects=()
[[ -n "$AR34_HIT" ]] && defects+=("AR-34 ${KVM_PATCH_FILE}: function definition / file-scope construct inside kvm_vm_ioctl()")
[[ -n "$AR37_HIT" ]] && defects+=("AR-37 qemu bundle: #include uses a path QEMU 11.0.3 relocated")

log "KVM_PATCH=${KVM_PATCH_V}  QEMU_ACPI_BUILD=${QEMU_ACPI_BUILD_V}  (conf: ${CONF})"
if ((${#defects[@]})); then
    for d in "${defects[@]}"; do log "detected: $d"; done
else
    log "no static defect detected in the flagged artifacts"
fi

# --- decision ---------------------------------------------------------------
kvm_intent=0;  is_true "$KVM_PATCH_V"       && kvm_intent=1
qemu_intent=0; is_true "$QEMU_ACPI_BUILD_V" && qemu_intent=1

if (( ! kvm_intent && ! qemu_intent )); then
    okln "build-dependent artifacts present but NOT selected for deploy" \
         "(KVM_PATCH=${KVM_PATCH_V}, QEMU_ACPI_BUILD=${QEMU_ACPI_BUILD_V}); gate does not block a default install"
    ((${#defects[@]})) && log "NOTE: the above defects still apply once either flag is set to true"
    exit 0
fi

# Deploy opted in -- decide block vs allow, scoped to the selected artifacts.
selected_defect=0
selected_desc=()
if (( kvm_intent )); then
    selected_desc+=("KVM_PATCH=true selects ${KVM_PATCH_FILE} (AR-34) + ${HELPER_FILES[*]} (AR-35, cross-mm -EIO, build/boot unverifiable here)")
    [[ -n "$AR34_HIT" ]] && selected_defect=1
fi
if (( qemu_intent )); then
    selected_desc+=("QEMU_ACPI_BUILD=true selects the AR-37 QEMU bundle (${QEMU_AR37_FILES[*]})")
    [[ -n "$AR37_HIT" ]] && selected_defect=1
fi
for d in "${selected_desc[@]}"; do log "selected: $d"; done

if (( selected_defect )); then
    errln "deploy opted in AND a static defect was detected in the selected artifacts -- deployment refused (fail-closed). These are structurally invalid as written; they must be corrected AND verified in an approved isolated build before deploy. This environment cannot produce that evidence."
    exit 1
fi

RECORD="${STEALTHVM_BUILD_VERIFIED_RECORD:-}"
if [[ -n "$RECORD" && -r "$RECORD" ]]; then
    log "operator build-evidence record present: $RECORD"
    okln "no static defect detected in the selected artifacts; deploy allowed on operator isolated-build attestation (STEALTHVM_BUILD_VERIFIED_RECORD)"
    (( RC_INCOMPLETE )) && exit 2
    exit 0
fi

errln "deploy opted in but no approved isolated-build evidence. compile/ASL/boot cannot be observed in this environment, so the selected build-dependent artifacts are refused. Once verified in an approved isolated build, point STEALTHVM_BUILD_VERIFIED_RECORD at the evidence file."
exit 1
