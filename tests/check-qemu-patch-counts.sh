#!/usr/bin/env bash
# tests/check-qemu-patch-counts.sh -- StealthVM R20 F6
#
# Static (pre-apply) checker over patches/qemu-*/*.patch that validates
# every unified-diff hunk header's declared pre/post-image counts match
# the actual body of the hunk.
#
# For a hunk header
#     @@ -A,B +C,D @@ [optional function hint]
# the body MUST contain exactly:
#     B pre-image lines  = (context lines) + (delete lines)
#     D post-image lines = (context lines) + (add lines)
# Missing B (bare "@@ -A +C,D @@") means B = 1; missing D likewise.
#
# Rationale: R18 V3 shipped qemu-acpi patches with malformed hunk
# counts (declared B/D did not match the body), and R19 F1 only fixed
# some of them. `patch -F0 --dry-run` applies such hunks with "hunk
# succeeded at offset N" when the context still matches by luck,
# masking the drift until a downstream reviewer notices the counts are
# off or until a later hunk in the same file lands at the wrong line
# because the first hunk's size estimate was wrong. This checker is
# the static gate that catches it before `patch` is ever invoked.
#
# Scope: every *.patch under
#     patches/qemu-acpi/
#     patches/qemu-memory/
#     patches/qemu-smbios/
#     patches/qemu-amd-pci/
# (patches/kvm/ is deliberately excluded; its hunks are machine-
# generated from a `git format-patch` style path and already pass
# the R15/R16 textual-arithmetic suites.)
#
# Exit:
#   0 - every inspected hunk's declared counts match the body AND every patch
#       cleared a minimum parse scope (parser reached END and found >=1 hunk)
#   1 - at least one count mismatch / malformed @@ header (diagnostics on stderr)
#   2 - could-not-verify, no mismatch found: a listed patches dir is missing, no
#       *.patch files, OR AR-55 parse failure -- a tool/parser error, or an
#       empty/unparseable patch that produced zero hunks, so its counts were
#       never validated.
#       A patch we could not parse is NEVER reported as a 0-violation pass.
#
# The last line counts mismatches, missing dirs and unparsed patches separately:
# a missing dir says nothing about how many patches are damaged.
#
# Intended wiring: CI pre-build gate, same tier as
# tests/check-kvm-symbol-collisions.sh and tests/conf-example-lint.sh.
# install.sh --self-check runs both.
#
# Overrides:
#   PATCH_ROOT_OVERRIDE=/path   use /path/{qemu-acpi,...} instead of
#                               ${REPO_ROOT}/patches
#   QEMU_SUBDIRS="a b c"        restrict/extend the subdir list (space-
#                               separated, relative to the patch root).
#                               Default: "qemu-acpi qemu-memory
#                               qemu-smbios qemu-amd-pci".

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
PATCH_ROOT="${PATCH_ROOT_OVERRIDE:-${REPO_ROOT}/patches}"
SUBDIRS="${QEMU_SUBDIRS:-qemu-acpi qemu-memory qemu-smbios qemu-amd-pci}"

fail_count=0
missing_dir_count=0
total_patches=0
total_hunks=0
# AR-55: track parser/tool failures and empty-or-unparseable patches as their
# OWN category, separate from count MISMATCHes, so "did the parser succeed" is
# never conflated with "how many violations were found". A patch we could not
# actually parse must not read as "0 violations = pass".
parser_err_count=0        # AR-55: tool/parser errors (awk crash, no summary, junk output)
parse_scope_fail_count=0  # AR-55: patch produced no hunks (empty/unparseable)

info()  { printf 'ok  : %s\n' "$*"; }
err()   { printf 'FAIL: %s\n' "$*" >&2; fail_count=$((fail_count+1)); }
pfail() { printf 'PARSEFAIL: %s\n' "$*" >&2; }   # AR-55: parse/tool failure; does NOT bump fail_count

# ---------------------------------------------------------------------
# Parse a single patch, emit "MISMATCH\t<reason>" lines on stderr
# through awk and a per-hunk "HUNKCOUNT\t<n>" summary on stdout so the
# outer loop can tally total_hunks.
#
# awk state machine:
#   - OUTSIDE   : waiting for the next "@@ -A,B +C,D @@" header
#   - IN_HUNK   : accumulating context/add/delete counts for the body
#
# Body line classification (strict):
#   first char " "   -> context
#   first char "+"   -> add
#   first char "-"   -> delete
#   first char "\\"  -> no-newline marker (ignored, does not count)
#   empty line       -> context (GNU diff emits truly-empty context
#                       lines when a context line itself is empty; we
#                       accept this rather than flag it as malformed,
#                       to stay compatible with git format-patch output)
#   anything else    -> end-of-hunk (check and reset to OUTSIDE)
# A new "@@" or "diff --git" line always ends the current hunk first.
# ---------------------------------------------------------------------
parse_patch_counts() {
    # $1 = label for diagnostics (e.g. relative path)
    # $2 = actual file path to read
    local label="$1"
    local file="$2"
    awk -v patch="$label" '
    function check_hunk(    actual_pre, actual_post) {
        actual_pre  = ctx + del
        actual_post = ctx + add
        if (actual_pre != exp_B || actual_post != exp_D) {
            printf "MISMATCH\t%s:L%d\t@@ -%d,%d +%d,%d @@\tpre=%d(ctx=%d+del=%d) expected %d\tpost=%d(ctx=%d+add=%d) expected %d\n", \
                patch, hunk_line, exp_A, exp_B, exp_C, exp_D, \
                actual_pre, ctx, del, exp_B, \
                actual_post, ctx, add, exp_D
        }
        total_hunks++
    }

    function start_hunk(line,    body, parts, ab, cd) {
        # Match "@@ -A[,B] +C[,D] @@" and capture via a second match.
        if (!match(line, /^@@ -[0-9]+(,[0-9]+)? \+[0-9]+(,[0-9]+)? @@/)) {
            # Malformed header - report and stay OUTSIDE.
            printf "MISMATCH\t%s:L%d\t%s\tmalformed @@ header (missing -A[,B] +C[,D] shape)\n", \
                patch, NR, line
            in_hunk = 0
            return
        }
        # Match covers "@@ -A[,B] +C[,D] @@" exactly. Chars 1-4 are
        # "@@ -", the last 3 chars (" @@") are the trailing delimiter,
        # so the inner "A[,B] +C[,D]" lives at chars 5..RLENGTH-3.
        body = substr(line, 5, RLENGTH - 7)
        # body is now "A[,B] +C[,D]"
        if (split(body, parts, " +") != 2) {
            printf "MISMATCH\t%s:L%d\t%s\tmalformed @@ header (split failed)\n", \
                patch, NR, line
            in_hunk = 0
            return
        }
        if (index(parts[1], ",")) {
            split(parts[1], ab, ",")
            exp_A = ab[1] + 0
            exp_B = ab[2] + 0
        } else {
            exp_A = parts[1] + 0
            exp_B = 1
        }
        if (index(parts[2], ",")) {
            split(parts[2], cd, ",")
            exp_C = cd[1] + 0
            exp_D = cd[2] + 0
        } else {
            exp_C = parts[2] + 0
            exp_D = 1
        }
        hunk_line = NR
        ctx = 0; add = 0; del = 0
        in_hunk = 1
    }

    BEGIN { in_hunk = 0; pending_empty = 0; total_hunks = 0 }

    # "diff --git" separates files; any pending hunk ends here. Blank
    # lines held in pending_empty were just the separator before this
    # header, not blank context lines inside the hunk; discard them.
    /^diff --git / {
        if (in_hunk) { pending_empty = 0; check_hunk(); in_hunk = 0 }
        next
    }

    # Hunk header: finalize the previous hunk (if any), discarding any
    # buffered empty lines that preceded this new header.
    /^@@ / {
        if (in_hunk) { pending_empty = 0; check_hunk() }
        start_hunk($0)
        next
    }

    # Mbox signature line. git format-patch emits "-- \n<version>\n"
    # at the very end. "-- " (dash dash space) OR "--" at column 0 is
    # not a legitimate diff-body delete line in the targeted C /
    # Kconfig / Meson TUs, so recognise it as end-of-patch when in a
    # hunk. Pending empties that preceded it were the separator.
    in_hunk && ($0 == "-- " || $0 == "--") {
        pending_empty = 0
        check_hunk(); in_hunk = 0; next
    }

    # Empty line inside a hunk: buffer until we know whether the next
    # line is more body (then this empty is a blank context line) or
    # a header / signature / EOF (then this empty is a separator and
    # should NOT be counted as context).
    in_hunk && $0 == "" {
        pending_empty++
        next
    }

    # Body of a hunk. We read every classifiable body line greedily
    # and defer the count check to the next "@@" / "diff --git" / mbox
    # signature / EOF / non-body-prefix line. This lets us catch BOTH
    # under-sized bodies (declared B/D larger than actual) and over-
    # sized bodies (actual body extends past declared count) by always
    # comparing the sum of body counts against the header counts at
    # hunk-close time.
    #
    # Line classification: " " -> context, "+" -> add, "-" -> delete,
    # "\\" -> no-newline marker (ignored and does not flush pending).
    in_hunk {
        first = substr($0, 1, 1)
        if (first == "\\") { next }
        if (first != " " && first != "+" && first != "-") {
            # Non-body prefix encountered mid-hunk. Flush buffered
            # empties as context (they were inside the hunk body) and
            # close the hunk.
            ctx += pending_empty; pending_empty = 0
            check_hunk(); in_hunk = 0; next
        }
        # Commit buffered empty lines as blank context.
        ctx += pending_empty; pending_empty = 0
        if (first == " ")      ctx++
        else if (first == "+") add++
        else if (first == "-") del++
        next
    }

    END {
        if (in_hunk) { pending_empty = 0; check_hunk() }
        printf "HUNKCOUNT\t%d\n", total_hunks
    }
    ' "$file"
}

# ---------------------------------------------------------------------
# Main loop.
# ---------------------------------------------------------------------
any_dir=0
for subdir in $SUBDIRS; do
    dir="${PATCH_ROOT}/${subdir}"
    if [[ ! -d "$dir" ]]; then
        printf 'MISSING: patches dir: %s\n' "$dir" >&2
        missing_dir_count=$((missing_dir_count + 1))
        continue
    fi
    any_dir=1
    for patch in "$dir"/*.patch; do
        [[ -f "$patch" ]] || continue
        total_patches=$((total_patches + 1))
        rel="${patch#${REPO_ROOT}/}"

        # AR-55: capture the parser's output AND its exit status. Previously the
        # parser was consumed through a process substitution whose exit status
        # nothing checked, so a tool error (awk crash, unreadable file) produced
        # no MISMATCH lines and the patch read as "0 violations = pass". Now a
        # non-zero parser status is its own failure category.
        parser_out=""; parser_rc=0
        parser_out="$(parse_patch_counts "$rel" "$patch")" || parser_rc=$?
        if (( parser_rc != 0 )); then
            pfail "$rel: parser error (awk exited $parser_rc) -- patch NOT validated"
            parser_err_count=$((parser_err_count + 1))
            continue
        fi

        # Tally THIS patch on its own so a minimum parse scope can be validated.
        # patch_hunks stays -1 if the parser never emitted a HUNKCOUNT summary.
        patch_hunks=-1
        while IFS=$'\t' read -r kind field2 field3 rest; do
            case "$kind" in
                MISMATCH)
                    # field2 = "<label>:L<line>"
                    # field3 = @@ header (or "malformed...")
                    # rest   = details
                    err "$field2: ${field3} ${rest}"
                    ;;
                HUNKCOUNT)
                    patch_hunks="$field2"
                    total_hunks=$((total_hunks + field2))
                    ;;
                *)
                    [[ -z "$kind" ]] && continue
                    # AR-55: junk on the parser channel is a tool error, not a
                    # "no violations" result.
                    pfail "$rel: unexpected parser output: $kind $field2 $field3 $rest"
                    parser_err_count=$((parser_err_count + 1))
                    ;;
            esac
        done <<< "$parser_out"

        # AR-55: validate a minimum parse scope for this patch. The awk END block
        # always prints a HUNKCOUNT, so a missing summary means the parser never
        # reached END (truncated / tool error); a zero count means the file held
        # no recognizable diff hunk (empty or unparseable). In either case the
        # patch's counts were never actually checked -- flag it instead of
        # letting "0 mismatches" masquerade as a pass.
        if (( patch_hunks < 0 )); then
            pfail "$rel: parser produced no HUNKCOUNT summary -- patch NOT validated"
            parser_err_count=$((parser_err_count + 1))
        elif (( patch_hunks == 0 )); then
            pfail "$rel: no diff hunks found (empty or unparseable patch) -- nothing validated"
            parse_scope_fail_count=$((parse_scope_fail_count + 1))
        fi
    done
done

if [[ $any_dir -eq 0 ]]; then
    printf 'INCOMPLETE: no patches/qemu-*/ dirs found under %s\n' "$PATCH_ROOT" >&2
    exit 2
fi
if [[ $total_patches -eq 0 ]]; then
    printf 'INCOMPLETE: %s\n' "no *.patch files found under $PATCH_ROOT/{$(echo "$SUBDIRS" | tr ' ' ',')}" >&2
    exit 2
fi

printf '\ninfo: scanned %d patch(es), %d hunk(s) under %s/{%s}\n' \
    "$total_patches" "$total_hunks" "$PATCH_ROOT" "$(echo "$SUBDIRS" | tr ' ' ',')"

# AR-55: report the outcomes separately so "did the parser succeed" and "was
# everything there" are never collapsed into "how many violations were found". A
# count MISMATCH is a hard fail (exit 1). A missing dir or a parser/parse-scope
# problem with no mismatch is could-not-verify (exit 2) -- never a silent pass.
# Only a clean, complete, fully-parsed run exits 0.
parse_problems=$(( parser_err_count + parse_scope_fail_count ))
printf 'info: %d hunk count mismatch(es), %d missing dir(s), %d patch(es) not parsed\n' \
    "$fail_count" "$missing_dir_count" "$parse_problems"
if (( fail_count > 0 )); then
    printf 'FAIL: %d hunk count mismatch(es) across %d patch(es)' \
        "$fail_count" "$total_patches" >&2
    (( parse_problems > 0 )) && \
        printf ' (+%d patch(es) could not be parsed/validated -- see PARSEFAIL above)' "$parse_problems" >&2
    (( missing_dir_count > 0 )) && \
        printf ' (+%d dir(s) missing, not scanned -- see MISSING above)' "$missing_dir_count" >&2
    printf '\n' >&2
    exit 1
elif (( missing_dir_count > 0 || parse_problems > 0 )); then
    printf 'INCOMPLETE: no mismatch found, but %d listed dir(s) are missing and %d of %d patch(es) could not be parsed/validated ' \
        "$missing_dir_count" "$parse_problems" "$total_patches" >&2
    printf '(%d tool/parser error(s), %d empty/unparseable) -- those counts were NOT verified; not a pass\n' \
        "$parser_err_count" "$parse_scope_fail_count" >&2
    exit 2
else
    info "every hunk's declared @@ -A,B +C,D @@ counts match its body"
    exit 0
fi
