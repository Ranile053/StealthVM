#!/usr/bin/env bash
# tests/check-build-unverified-artifacts.sh -- StealthVM R23 Astra2 (AR-34/35/37)
#
# FAIL-CLOSED deploy gate for the build-dependent kernel/QEMU artifacts the
# Astra2 audit flagged as unverifiable in this toolkit's build environment
# (no WSL / compiler / iasl -- compile, ASL and boot results cannot be
# observed here, so NONE of the artifacts below can be verified).
#
#   AR-34  patches/kvm/stealthvm-uuid-ioctl.patch
#          Look for the original nested-definition pattern in an ioctl
#          switch hunk. A negative match cannot certify C scope or linkage.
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
#   AR-37  Scan added includes in all shipped QEMU patch directories for
#          the four QEMU 11.0.3-relocated paths (hw/boards.h,
#          sysemu/numa.h, hw/qdev-properties.h, exec/memory.h). The shipped
#          patches now use hw/core/boards.h, system/numa.h,
#          hw/core/qdev-properties.h and system/memory.h respectively; this
#          remains a regression check for the obsolete spellings, not a
#          general header resolver.
#
# Policy
#   * This check uses the following deployment flags:
#       KVM_PATCH=true        -> AR-34 patch + AR-35 helper
#       QEMU_ACPI_BUILD=true  -> AR-37 QEMU bundle
#     With BOTH false (the shipped defaults), findings are informational.
#     An input or detector error still returns 2.
#   * A static finding for a selected bundle always blocks deployment.
#     Even without a finding, the selected bundle requires a readable
#     evidence record. This gate cannot validate the record contents.
#
# Exit
#   0 - deploy not opted in (defects printed for visibility), OR opted in with
#       no detected static defect AND an operator build-evidence record present.
#   1 - deploy opted in AND (a static defect was detected OR no build-evidence
#       record) -> deployment refused (fail-closed).
#   2 - a present patch could not be read or a detector failed. An absent
#       artifact is not shipped and has nothing to scan.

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
    ((${#defects[@]})) && log "NOTE: findings block deployment of the affected artifacts when selected"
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
    selected_desc+=("QEMU_ACPI_BUILD=true selects the AR-37 QEMU bundle (scanned ${#QEMU_AR37_FILES[@]} patches)")
    [[ -n "$AR37_HIT" ]] && selected_defect=1
fi
for d in "${selected_desc[@]}"; do log "selected: $d"; done

if (( selected_defect )); then
    errln "deploy opted in AND a static defect was detected in the selected artifacts -- deployment refused (fail-closed). Review the findings and verify the artifacts in an approved isolated build."
    exit 1
fi

RECORD="${STEALTHVM_BUILD_VERIFIED_RECORD:-}"
if [[ -n "$RECORD" && -r "$RECORD" ]]; then
    log "operator build-evidence record present: $RECORD"
    okln "no static defect detected in the selected artifacts; deploy allowed on operator isolated-build attestation (STEALTHVM_BUILD_VERIFIED_RECORD)"
    exit 0
fi

errln "deploy opted in but no approved isolated-build evidence. compile/ASL/boot cannot be observed in this environment, so the selected build-dependent artifacts are refused. Once verified in an approved isolated build, point STEALTHVM_BUILD_VERIFIED_RECORD at the evidence file."
exit 1
