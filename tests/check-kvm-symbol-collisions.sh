#!/usr/bin/env bash
# tests/check-kvm-symbol-collisions.sh -- StealthVM R19 F7
#
# Static (pre-build) grep/awk-based checker over patches/kvm/*.patch that
# catches the "dry-run apply succeeds, make fails" class of regressions
# R18 F6 fixed. Runs without `make` (which is impossible on Windows CI),
# by parsing the patches themselves and inspecting their `+` additions.
#
# Invariants enforced (one per class of GCC/ld break observed historically):
#
#   S1. Duplicate variable definition of the same C symbol in the same
#       translation unit (= same +target file under arch/x86/kvm/).
#       Example (pre-R18 F6): pmu-lbr.patch + perf-msrs-gp-shaping.patch
#       both defined stealthvm_lock_perf_msrs in x86.c.
#
#   S2. Storage-class conflict: the same C symbol declared or defined
#       with incompatible storage classes in two patches touching the
#       same TU. Covers:
#         (a) static definition vs non-static (file-scope) definition
#             [pre-R18 F6: stealthvm_lock_perf_msrs]
#         (b) static definition vs extern declaration in the same TU
#             [pre-R18 F6: stealthvm_hv_seed; `static char X[128]` vs
#             `extern u8 X[]` in the same hyperv.c TU]
#       Produces GCC
#         "static declaration of 'X' follows non-static declaration".
#
#   S3. Duplicate module_param*() registration of the same sysfs name
#       within the same TU. Produces duplicate __param_<name> under
#       /sys/module/kvm/parameters/ -- modpost warn + runtime ambiguity.
#
#   S4. Duplicate EXPORT_SYMBOL[_GPL]() of the same C symbol anywhere in
#       the patch set. Produces duplicate __ksymtab_<name> ELF sections
#       -> modpost error.
#
#   S5. Extern function declaration ("extern RET NAME(args);") with no
#       function definition anywhere in the patch set. This is the
#       class R18 F6 fixed for stealthvm_hv_shape_vp_index (declared +
#       called in hv-persona-full.patch but defined by no patch; the
#       actual helper was stealthvm_hv_vpindex in hv-msr-shape.patch).
#       Produces link-time
#         "undefined reference to 'NAME'".
#
#   S6. MODULE_PARM_DESC(name, ...) added by a patch without a matching
#       module_param*(name, ...) in the SAME patch. The description
#       expands to a __MODULE_INFO(parm, ...) entry; when no patch in
#       the same translation unit also registers the parameter with
#       the same sysfs name, modinfo prints a phantom description and
#       modprobe silently ignores the write-time plumbing. R20 F6
#       scope: the task uses this invariant to catch cross-patch DESC-
#       without-param drift (hv-persona-full moved its params into
#       00-stealthvm-params-def.patch but a DESC stub left behind
#       would otherwise go unnoticed).
#
#   S7. (R-F1) A storage symbol that is BOTH declared `extern` in
#       include/linux/stealthvm-params.h (the single source of truth) AND
#       registered as a module_param*() in some patch, yet READ by no patch,
#       is a silent no-op knob: sysfs exposes it but setting it does nothing.
#       This is the F1 drift class (amd_rapl_tdp_w / amd_microcode /
#       amd_rapl_taskspec / amd_rapl_canonical / intel_msr_ignore /
#       persona_ccds). Non-module_param exported symbols (phantom externs,
#       helper functions) are out of scope; a deliberately-unconsumed knob
#       must be listed with a reason in kvm-unconsumed-param-allowlist.txt.
#
# Scope: +target files matching arch/x86/kvm/*.c (including the vmx/
# and svm/ subdirs). Headers (.h) and files outside arch/x86/kvm/ are
# intentionally out of scope -- their collision class is different
# (multi-TU extern redeclarations that modpost catches independently).
#
# Exit:
#   0 - clean: every patch parsed and no collision / undefined-extern / orphan
#   1 - at least one issue detected
#   2 - could-not-verify: setup error (missing dirs, etc.) OR AR-54 INCOMPLETE --
#       a patch declared an in-scope arch/x86/kvm/*.c +target in its headers but
#       the parser tracked ZERO occurrences of it (unrecognised patch-header
#       format), so that translation unit was never actually checked. "Parsed
#       zero of something we required" is reported as incomplete, never a pass.
#
# Intended wiring: CI pre-build gate, same tier as
# tests/conf-example-lint.sh.
#
# R19 F7: initial drop.
# R20 F6: added S6 (orphan MODULE_PARM_DESC).
# R-F1:   added S7 (header-exported module_param with zero consumers).
# AR-54: accept BOTH unified-diff header formats (git "diff --git" AND plain
#        "--- / +++"); if an expected in-scope C file is parsed as 0 occurrences
#        the gate reports INCOMPLETE (exit 2) instead of silently passing a
#        patch whose translation unit was never tracked.

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
PATCH_DIR="${PATCH_DIR_OVERRIDE:-${REPO_ROOT}/patches/kvm}"

fail_count=0
pass_count=0
# AR-54: in-scope target files a patch declared in its headers but the parser
# tracked as 0 occurrences. Counted separately from fail_count so "we could not
# parse what we were required to" reports INCOMPLETE (exit 2), not a pass.
coverage_incomplete=0

info() { printf 'ok  : %s\n' "$*"; pass_count=$((pass_count+1)); }
err()  { printf 'FAIL: %s\n' "$*" >&2; fail_count=$((fail_count+1)); }
# AR-54: parse-coverage gap reporter -- own category, does NOT bump fail_count.
err_incomplete() { printf 'INCOMPLETE: %s\n' "$*" >&2; coverage_incomplete=$((coverage_incomplete+1)); }

if [[ ! -d "$PATCH_DIR" ]]; then
    err "missing patches dir: $PATCH_DIR"
    exit 2
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/check-kvm-symcol.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

RECORDS="$WORK/records.tsv"
: >"$RECORDS"

# ---------------------------------------------------------------------
# Parse a single patch and emit records to $RECORDS.
#
# Record columns (TAB-separated):
#   kind   file   name   patch   lineno
#
# kinds:
#   STATIC_DEF      static file-scope variable definition
#   NONSTATIC_DEF   non-static file-scope variable definition
#   EXTERN_VAR      "extern TYPE NAME;" variable declaration (participates
#                   in S2 when the same TU also contains a STATIC_DEF).
#   FUNC_DEF        function definition (has body)
#   EXTERN_FUNC     "extern TYPE NAME(args);" declaration
#   MODULE_PARAM    module_param*( first-arg )
#   MODULE_PARM_DESC MODULE_PARM_DESC( first-arg, ... )
#   EXPORT_SYMBOL   EXPORT_SYMBOL[_GPL]( name )
#
# File scope is identified heuristically: a declaration starts at
# column 0 immediately after the `+` prefix. Continuation lines of
# multi-line signatures are allowed to be indented.
# ---------------------------------------------------------------------
parse_patch() {
    local patch="$1"
    local patch_base
    patch_base="$(basename "$patch")"

    awk -v patch="$patch_base" -v out="$RECORDS" '
    function emit(kind, file, name, lineno) {
        if (file == "" || name == "") return
        printf "%s\t%s\t%s\t%s\t%d\n", kind, file, name, patch, lineno >> out
    }

    # Count "(" and ")" in a string.
    function count_char(s, ch,    i, c, n) {
        n = 0
        for (i = 1; i <= length(s); i++) if (substr(s, i, 1) == ch) n++
        return n
    }

    # Return text after the LAST ")" in s, or "" if none.
    function sig_tail(s,    i) {
        for (i = length(s); i >= 1; i--) if (substr(s, i, 1) == ")") return substr(s, i + 1)
        return ""
    }

    function parens_balanced(s) {
        return (count_char(s, "(") > 0 && count_char(s, "(") == count_char(s, ")"))
    }

    # Extract the identifier immediately before the first "(" in s.
    function name_before_paren(s,    nm) {
        if (match(s, /[A-Za-z_][A-Za-z_0-9]*[ \t]*\(/)) {
            nm = substr(s, RSTART, RLENGTH)
            sub(/[ \t]*\(.*$/, "", nm)
            return nm
        }
        return ""
    }

    # Process buffered "+" lines of the current file block.
    function process_buffer(    i, j, text, nm, tail, sig_buf, sig_start_i, sig_name, sig_is_extern, in_sig) {
        if (n == 0 || cur_file == "") return

        # ---- Pass A: function definitions and extern/forward decls ----
        in_sig = 0
        sig_buf = ""; sig_start_i = 0; sig_name = ""; sig_is_extern = 0

        for (i = 1; i <= n; i++) {
            text = plines[i]

            # Skip comment lines (full-line only)
            if (text ~ /^[ \t]*(\/\*|\*|\/\/)/) continue

            if (in_sig) {
                sig_buf = sig_buf " " text
                if (parens_balanced(sig_buf)) {
                    tail = sig_tail(sig_buf)
                    if (sig_is_extern) {
                        emit("EXTERN_FUNC", cur_file, sig_name, plinenos[sig_start_i])
                    } else if (tail ~ /^[ \t]*;/) {
                        # forward decl - do not emit FUNC_DEF; forward
                        # decls do not define the symbol, and emitting
                        # one would mask S5 bugs.
                    } else if (tail ~ /^[ \t]*\{/ ||
                               (i + 1 <= n && plines[i + 1] ~ /^[ \t]*\{/)) {
                        emit("FUNC_DEF", cur_file, sig_name, plinenos[sig_start_i])
                    }
                    in_sig = 0; sig_buf = ""; sig_name = ""; sig_is_extern = 0; sig_start_i = 0
                }
                continue
            }

            # Only start a sig at column 0 (file scope).
            if (text ~ /^[ \t]/) continue
            if (text ~ /^static_assert/) continue

            # extern function decl (may span multiple lines)
            if (match(text, /^extern[ \t]+/)) {
                rest = substr(text, RLENGTH + 1)
                nm = name_before_paren(rest)
                if (nm != "") {
                    sig_buf = text; sig_name = nm; sig_is_extern = 1; sig_start_i = i
                    if (parens_balanced(sig_buf) && sig_tail(sig_buf) ~ /^[ \t]*;/) {
                        emit("EXTERN_FUNC", cur_file, sig_name, plinenos[sig_start_i])
                        sig_buf = ""; sig_name = ""; sig_is_extern = 0; sig_start_i = 0
                    } else {
                        in_sig = 1
                    }
                }
                continue
            }

            # Function sig candidate at file scope. Must START with a
            # recognized type-ish token to avoid picking up random text.
            # Infix modifiers like __init / __ro_after_init may appear
            # between the base type and the function name.
            if (match(text,
                /^((static|const|inline|__always_inline|__maybe_unused|noinline|notrace|__init|__exit|extern)[ \t]+)*(unsigned[ \t]+|signed[ \t]+)?(long[ \t]+long[ \t]+|long[ \t]+|short[ \t]+)?(char|short|int|long|bool|u8|u16|u32|u64|uint|ulong|ullong|uchar|ushort|void|size_t|ssize_t|fastpath_t|atomic_t|atomic64_t)[ \t]+(\*+[ \t]*)?(__[a-zA-Z_0-9]+[ \t]+)*[A-Za-z_][A-Za-z_0-9]*[ \t]*\(/) ||
                match(text,
                /^((static|const|inline|__always_inline|__maybe_unused|noinline|notrace|__init|__exit|extern)[ \t]+)*(struct|enum|union)[ \t]+[A-Za-z_][A-Za-z_0-9]*[ \t]+(\*+[ \t]*)?(__[a-zA-Z_0-9]+[ \t]+)*[A-Za-z_][A-Za-z_0-9]*[ \t]*\(/)) {

                nm = name_before_paren(text)
                if (nm == "" || nm == "if" || nm == "for" || nm == "while" || nm == "switch" || nm == "return") continue

                sig_buf = text; sig_name = nm; sig_is_extern = 0; sig_start_i = i
                if (parens_balanced(sig_buf)) {
                    tail = sig_tail(sig_buf)
                    if (tail ~ /^[ \t]*;/) {
                        # forward decl - do not emit
                    } else if (tail ~ /^[ \t]*\{/ ||
                               (i + 1 <= n && plines[i + 1] ~ /^[ \t]*\{/)) {
                        emit("FUNC_DEF", cur_file, sig_name, plinenos[sig_start_i])
                    }
                    sig_buf = ""; sig_name = ""; sig_is_extern = 0; sig_start_i = 0
                } else {
                    in_sig = 1
                }
            }
        }

        # ---- Pass B: variables, module_param, EXPORT_SYMBOL ----
        for (i = 1; i <= n; i++) {
            text = plines[i]
            if (text ~ /^[ \t]*(\/\*|\*|\/\/)/) continue
            # Require column 0 (file-scope).
            if (text ~ /^[ \t]/) continue
            parse_single_line(text, i)
        }
    }

    function parse_single_line(text, i,    nm, p, idx, type_match, rest, storage, pidx, sidx) {
        if (text ~ /^static_assert/) return

        # EXPORT_SYMBOL[_GPL](name);
        if (match(text, /^EXPORT_SYMBOL(_GPL)?[ \t]*\([ \t]*[A-Za-z_][A-Za-z_0-9]*[ \t]*\)/)) {
            nm = text
            sub(/^EXPORT_SYMBOL(_GPL)?[ \t]*\([ \t]*/, "", nm)
            sub(/[ \t]*\).*$/, "", nm)
            emit("EXPORT_SYMBOL", cur_file, nm, plinenos[i])
            return
        }

        # module_param[_named|_cb|_string|_array|_ops|_hw|_unsafe_bool|_arr]*
        if (match(text, /^module_param[A-Za-z_]*[ \t]*\(/)) {
            # Content after the "("
            p = substr(text, RLENGTH + 1)
            sub(/^[ \t]+/, "", p)
            idx = index(p, ",")
            if (idx == 0) return
            nm = substr(p, 1, idx - 1)
            sub(/[ \t]+$/, "", nm)
            if (nm == "") return
            emit("MODULE_PARAM", cur_file, nm, plinenos[i])
            return
        }

        # MODULE_PARM_DESC(name, "description" ...); R20 F6 S6 input.
        # First argument is the SYSFS NAME (same as module_param_named
        # first argument), not a C storage symbol.
        if (match(text, /^MODULE_PARM_DESC[ \t]*\(/)) {
            p = substr(text, RLENGTH + 1)
            sub(/^[ \t]+/, "", p)
            idx = index(p, ",")
            if (idx == 0) return
            nm = substr(p, 1, idx - 1)
            sub(/[ \t]+$/, "", nm)
            if (nm == "") return
            emit("MODULE_PARM_DESC", cur_file, nm, plinenos[i])
            return
        }

        # Variable definitions (and extern variable decls).
        storage = ""
        if (match(text, /^static[ \t]+/)) {
            storage = "static"
            text = substr(text, RLENGTH + 1)
        } else if (match(text, /^extern[ \t]+/)) {
            storage = "extern"
            text = substr(text, RLENGTH + 1)
        }

        # A function line has "(" before ";" -- that is handled in Pass A.
        pidx = index(text, "(")
        sidx = index(text, ";")
        if (pidx > 0 && (sidx == 0 || pidx < sidx)) return

        # Skip leading type-qualifiers.
        while (match(text, /^(const|volatile|register)[ \t]+/)) text = substr(text, RLENGTH + 1)

        # Must start with a primitive type or struct/enum/union.
        if (!match(text, /^(unsigned[ \t]+|signed[ \t]+)?(long[ \t]+long[ \t]+|long[ \t]+|short[ \t]+)?(char|short|int|long|bool|u8|u16|u32|u64|uint|ulong|ullong|uchar|ushort|void|size_t|ssize_t|fastpath_t|atomic_t|atomic64_t)([ \t]+\*+[ \t]*|[ \t]+)/) &&
            !match(text, /^(struct|enum|union)[ \t]+[A-Za-z_][A-Za-z_0-9]*([ \t]+\*+[ \t]*|[ \t]+)/)) {
            return
        }
        type_match = substr(text, RSTART, RLENGTH)
        rest = substr(text, RSTART + RLENGTH)

        # Skip __attr-before-name tokens.
        while (match(rest, /^__[a-z_]+[ \t]+/)) rest = substr(rest, RLENGTH + 1)
        # Skip pointer stars.
        while (match(rest, /^\*[ \t]*/)) rest = substr(rest, RLENGTH + 1)

        if (!match(rest, /^[A-Za-z_][A-Za-z_0-9]*/)) return
        nm = substr(rest, RSTART, RLENGTH)

        # Skip function pointers like "static int (*foo)(...)" - starts with "(" after type.
        # Already excluded by the "(" before ";" check above.

        if (storage == "static") {
            emit("STATIC_DEF", cur_file, nm, plinenos[i])
        } else if (storage == "extern") {
            emit("EXTERN_VAR", cur_file, nm, plinenos[i])
        } else {
            emit("NONSTATIC_DEF", cur_file, nm, plinenos[i])
        }
    }

    BEGIN { cur_file = ""; tracking = 0; n = 0 }

    # Start of a new file block: process previous and reset.
    /^diff --git / {
        process_buffer()
        n = 0
        cur_file = ""
        tracking = 0
        for (i = 1; i <= NF; i++) if ($i ~ /^b\//) { cur_file = substr($i, 3); break }
        # AR-54: emit a FILE marker for every in-scope +target the parser
        # actually recognises, so the caller can prove each required
        # translation unit was tracked (not silently skipped).
        if (cur_file ~ /^arch\/x86\/kvm\/.*\.c$/) { tracking = 1; print "FILE\t" cur_file }
        next
    }

    # Skip diff hunk headers.
    /^@@/        { next }

    # AR-54: accept BOTH unified-diff header formats. A "git format-patch" patch
    # carries a "diff --git a/... b/..." line (handled above); a plain "diff -u"
    # / quilt-style patch carries ONLY "--- a/..." / "+++ b/...". The pre-AR-54
    # parser derived the +target file from "diff --git" alone, so a patch using
    # just --- / +++ set no cur_file, tracked nothing, yet still counted as a
    # parsed patch -- a whole translation unit silently skipped. Derive the
    # +target from "+++" as well (git patches re-confirm the same path here,
    # which is harmless). This rule MUST stay above the /^\+/ body rule so a
    # "+++" header is never mistaken for an added line.
    /^\+\+\+ / {
        process_buffer()
        n = 0
        cur_file = ""
        tracking = 0
        f = $2
        sub(/^b\//, "", f)           # strip git b/ prefix if present
        if (f ~ /^arch\/x86\/kvm\/.*\.c$/) { cur_file = f; tracking = 1; print "FILE\t" cur_file }
        next
    }
    /^--- /      { next }

    /^\+/ {
        if (!tracking) next
        n++
        plines[n] = substr($0, 2)
        plinenos[n] = NR
    }

    END { process_buffer() }
    ' "$patch"
}

# ---------------------------------------------------------------------
# Step 1: Parse every patch.
# ---------------------------------------------------------------------
patch_count=0
for patch in "$PATCH_DIR"/*.patch; do
    [[ -f "$patch" ]] || continue
    patch_count=$((patch_count + 1))
    patch_base="$(basename "$patch")"

    # AR-54: parse_patch appends symbol records to $RECORDS AND prints a
    # "FILE\t<path>" marker on stdout for every in-scope (arch/x86/kvm/*.c)
    # +target file it actually recognised and tracked. Capture those markers so
    # we can prove the parser tracked the translation units the patch targets.
    tracked_files="$(parse_patch "$patch" | awk -F'\t' '$1=="FILE"{print $2}' | sort -u)"

    # Independently of the parser -- and deliberately WITHOUT re-using the
    # parser's prefix-stripping logic -- extract the in-scope +target files the
    # patch DECLARES in its headers, across BOTH formats:
    #   "diff --git a/... b/arch/x86/kvm/*.c"   and   "+++ <prefix>arch/x86/kvm/*.c"
    # The path is matched prefix-agnostically (b/, a/, or a git mnemonic prefix
    # such as w/ i/ c/), so if a patch uses a header prefix the PARSER cannot
    # bind (and therefore tracks 0 symbols for), that gap surfaces as INCOMPLETE
    # rather than a silent pass. Keyed on header lines only so prose/body cannot
    # false-match; a single awk pass that always exits 0 (a grep chain would
    # trip `set -o pipefail` on a legitimately-no-match patch).
    expected_files="$(awk '
        /^diff --git / {
            # Take the LAST in-scope path on the line (the b/ target), so a
            # rename "a/...old.c b/...new.c" keys on new.c like the parser does.
            s = $0; last = ""
            while (match(s, /arch\/x86\/kvm\/[A-Za-z0-9_.\/-]+\.c/)) {
                last = substr(s, RSTART, RLENGTH)
                s = substr(s, RSTART + RLENGTH)
            }
            if (last != "") print last
            next
        }
        /^\+\+\+ / {
            if (match($0, /arch\/x86\/kvm\/[A-Za-z0-9_.\/-]+\.c/))
                print substr($0, RSTART, RLENGTH)
            next
        }
    ' "$patch" | sort -u)"

    # AR-54: "parsed zero of something we required" => INCOMPLETE, never a silent
    # pass. If the patch's headers name an in-scope .c file but the parser
    # tracked zero occurrences of it, the input contract was not met (the header
    # format was not recognised) and this TU's symbols were never checked.
    if [[ -n "$expected_files" ]]; then
        while IFS= read -r ef; do
            [[ -z "$ef" ]] && continue
            if ! printf '%s\n' "$tracked_files" | grep -qxF "$ef"; then
                err_incomplete "$patch_base: required in-scope target '$ef' parsed as 0 occurrences (unrecognised patch-header format?) -- NOT verified"
            fi
        done <<< "$expected_files"
    fi
done

if [[ $patch_count -eq 0 ]]; then
    err "no *.patch files found in $PATCH_DIR"
    exit 2
fi
printf 'info: parsed %d patch(es) under %s\n' "$patch_count" "$PATCH_DIR"

# ---------------------------------------------------------------------
# Step 2: Deduplicate records (one patch may legitimately re-declare
# in multiple hunks at the same line; collapse exact duplicates).
# ---------------------------------------------------------------------
sort -u -o "$WORK/records_sorted.tsv" "$RECORDS"

# ---------------------------------------------------------------------
# Step 3: S1 + S2 - duplicate / storage-class-conflicting defs in same TU.
#
# S2 also covers the "extern decl in TU A + static def in TU A" case,
# which raises the same GCC diagnostic as a static/non-static split
# (see R18 F6 stealthvm_hv_seed).
# ---------------------------------------------------------------------
dup_report="$WORK/dupdefs.tsv"
: >"$dup_report"

awk -F'\t' '
$1 == "STATIC_DEF" || $1 == "NONSTATIC_DEF" || $1 == "EXTERN_VAR" {
    key = $2 SUBSEP $3
    patches[key]  = (key in patches) ? patches[key] " " $4  : $4
    kinds[key]    = (key in kinds)   ? kinds[key]   " " $1  : $1
    count[key]++
}
END {
    for (k in count) {
        if (count[k] > 1) {
            split(k, parts, SUBSEP)
            printf "%s\t%s\t%d\t%s\t%s\n", parts[1], parts[2], count[k], kinds[k], patches[k]
        }
    }
}
' "$WORK/records_sorted.tsv" > "$dup_report"

while IFS=$'\t' read -r file name count kinds patches; do
    [[ -z "$file" ]] && continue
    # Collapse duplicate patch names (same patch, same symbol twice).
    uniq_patches=$(printf '%s\n' $patches | sort -u | paste -sd' ' -)
    uniq_patch_count=$(printf '%s\n' $patches | sort -u | wc -l | tr -d ' ')
    has_static=0;    [[ "$kinds" == *"STATIC_DEF"*    ]] && has_static=1
    has_nonstatic=0; [[ "$kinds" == *"NONSTATIC_DEF"* ]] && has_nonstatic=1
    has_extern=0;    [[ "$kinds" == *"EXTERN_VAR"*    ]] && has_extern=1

    # Pure extern-only duplicates (same name declared extern in two patches
    # with no definition anywhere in the same TU) are not a build break
    # by themselves -- they are legitimate when the definition lives in
    # a different TU (e.g. 00-stealthvm-params-def.patch). Skip them.
    if [[ $has_static -eq 0 && $has_nonstatic -eq 0 ]]; then
        continue
    fi

    if [[ "$uniq_patch_count" -le 1 ]]; then
        # Same patch declares the same name twice: still a problem but
        # distinct from cross-patch collisions. Report as "intra-patch".
        err "S1 intra-patch duplicate: $file: '$name' declared $count times in $uniq_patches ($kinds)"
        continue
    fi
    if [[ $has_static -eq 1 && ($has_nonstatic -eq 1 || $has_extern -eq 1) ]]; then
        err "S2 storage-class conflict: $file: '$name' has incompatible storage classes across: $uniq_patches ($kinds)"
    elif [[ $has_nonstatic -eq 1 && $has_extern -eq 1 && $has_static -eq 0 ]]; then
        # extern decl and non-static def in same TU: redundant but
        # not strictly a compile error. Report as S1 duplicate.
        err "S1 duplicate declaration: $file: '$name' declared $count times across: $uniq_patches ($kinds)"
    else
        err "S1 duplicate definition: $file: '$name' defined $count times across: $uniq_patches"
    fi
done < "$dup_report"

# ---------------------------------------------------------------------
# Step 4: S3 - duplicate module_param registration in the same TU.
# ---------------------------------------------------------------------
mp_report="$WORK/dup_mparam.tsv"
: >"$mp_report"

awk -F'\t' '
$1 == "MODULE_PARAM" {
    key = $2 SUBSEP $3
    patches[key] = (key in patches) ? patches[key] " " $4 : $4
    count[key]++
}
END {
    for (k in count) {
        if (count[k] > 1) {
            split(k, parts, SUBSEP)
            printf "%s\t%s\t%d\t%s\n", parts[1], parts[2], count[k], patches[k]
        }
    }
}
' "$WORK/records_sorted.tsv" > "$mp_report"

while IFS=$'\t' read -r file name count patches; do
    [[ -z "$file" ]] && continue
    uniq_patches=$(printf '%s\n' $patches | sort -u | paste -sd' ' -)
    uniq_patch_count=$(printf '%s\n' $patches | sort -u | wc -l | tr -d ' ')
    if [[ "$uniq_patch_count" -le 1 ]]; then
        err "S3 intra-patch duplicate module_param: $file: '$name' registered $count times in $uniq_patches"
    else
        err "S3 duplicate module_param: $file: '$name' registered $count times across: $uniq_patches"
    fi
done < "$mp_report"

# ---------------------------------------------------------------------
# Step 5: S4 - duplicate EXPORT_SYMBOL[_GPL] anywhere.
# ---------------------------------------------------------------------
ex_report="$WORK/dup_export.tsv"
: >"$ex_report"

awk -F'\t' '
$1 == "EXPORT_SYMBOL" {
    key = $3
    files[key]   = (key in files)   ? files[key]   " " $2 : $2
    patches[key] = (key in patches) ? patches[key] " " $4 : $4
    count[key]++
}
END {
    for (k in count) {
        if (count[k] > 1) {
            printf "%s\t%d\t%s\t%s\n", k, count[k], files[k], patches[k]
        }
    }
}
' "$WORK/records_sorted.tsv" > "$ex_report"

while IFS=$'\t' read -r name count files patches; do
    [[ -z "$name" ]] && continue
    uniq_files=$(printf '%s\n' $files | sort -u | paste -sd' ' -)
    uniq_patches=$(printf '%s\n' $patches | sort -u | paste -sd' ' -)
    uniq_patch_count=$(printf '%s\n' $patches | sort -u | wc -l | tr -d ' ')
    if [[ "$uniq_patch_count" -le 1 ]]; then
        err "S4 intra-patch duplicate EXPORT_SYMBOL: '$name' exported $count times in $uniq_patches (files: $uniq_files)"
    else
        err "S4 duplicate EXPORT_SYMBOL: '$name' exported $count times across patches: $uniq_patches (files: $uniq_files)"
    fi
done < "$ex_report"

# ---------------------------------------------------------------------
# Step 6: S5 - extern function with no matching definition.
#
# Cross-file / cross-patch: extern decl in one TU may be defined in
# another TU via a different patch, so we check FUNC_DEF globally.
# ---------------------------------------------------------------------
undef_report="$WORK/undef_externs.tsv"
: >"$undef_report"

awk -F'\t' '
$1 == "FUNC_DEF" { defs[$3] = 1 }
$1 == "EXTERN_FUNC" {
    key = $3
    occ[key] = (key in occ) ? occ[key] " " $4 "(" $2 ":L" $5 ")" : $4 "(" $2 ":L" $5 ")"
}
END {
    for (name in occ) {
        if (!(name in defs)) printf "%s\t%s\n", name, occ[name]
    }
}
' "$WORK/records_sorted.tsv" > "$undef_report"

while IFS=$'\t' read -r name occurrences; do
    [[ -z "$name" ]] && continue
    err "S5 undefined extern func: '$name' declared but no patch defines it (at: $occurrences)"
done < "$undef_report"

# ---------------------------------------------------------------------
# Step 7: S6 - MODULE_PARM_DESC without matching module_param in same patch.
#
# For every patch that adds a `+MODULE_PARM_DESC(name, "...")` line,
# the same patch MUST also add at least one `+module_param*(name, ...)`
# (same sysfs name). A DESC entry without a sibling module_param in the
# same patch typically means a refactor moved the param registration
# into a different patch (commonly 00-stealthvm-params-def.patch) but
# left the stale DESC behind: modinfo then prints a phantom parm entry
# that modprobe silently ignores. The modpost build is not broken but
# `modinfo -p kvm` grows an orphan line that sticks out in diffs.
#
# Key is (patch SUBSEP sysfs_name) -- we deliberately do NOT widen the
# key to the TU (cur_file), because the regression this guards is
# "the matching module_param is in a different patch", and that's
# patch-level, not file-level. Two patches can both DESC the same
# sysfs name only if their respective module_param registrations
# co-exist (which S3 already catches as duplicate).
# ---------------------------------------------------------------------
orphan_desc_report="$WORK/orphan_desc.tsv"
: >"$orphan_desc_report"

awk -F'\t' '
$1 == "MODULE_PARAM" {
    key = $4 SUBSEP $3
    param_in_patch[key] = 1
}
$1 == "MODULE_PARM_DESC" {
    # Keep every DESC record (same patch + name may appear once;
    # dedup via sort -u already ran on input).
    n_desc++
    desc_file[n_desc]  = $2
    desc_name[n_desc]  = $3
    desc_patch[n_desc] = $4
    desc_line[n_desc]  = $5
}
END {
    for (r = 1; r <= n_desc; r++) {
        k = desc_patch[r] SUBSEP desc_name[r]
        if (!(k in param_in_patch)) {
            printf "%s\t%s\t%s\t%s\n", desc_file[r], desc_name[r], desc_patch[r], desc_line[r]
        }
    }
}
' "$WORK/records_sorted.tsv" > "$orphan_desc_report"

while IFS=$'\t' read -r file name patch lineno; do
    [[ -z "$name" ]] && continue
    err "S6 orphan MODULE_PARM_DESC: '$name' DESC'd in $patch ($file:L$lineno) with no module_param* in the same patch"
done < "$orphan_desc_report"

# ---------------------------------------------------------------------
# Step 8: S7 - header-exported module_param with ZERO consumers (R-F1).
#
# A knob whose storage symbol is declared `extern` in
# include/linux/stealthvm-params.h (the single source of truth) AND registered
# as a module_param*() in some patch MUST be READ by at least one patch. If no
# patch consumes it the knob is a SILENT NO-OP: an operator sets
# /sys/module/kvm/parameters/<name> (or kvm.<name>=...) and nothing happens.
# This is exactly the F1 drift class -- amd_rapl_tdp_w (dead; real knob was the
# uW-unit file-static), amd_microcode (dead; real gate was a prefixed
# file-static), amd_rapl_taskspec / amd_rapl_canonical / intel_msr_ignore
# (declared + exported + module_param'd but implemented nowhere) and
# persona_ccds (never read by the cpuid.c synthesis). S1..S6 caught duplicates
# but not these orphans, so CI passed them.
#
# Scope: ONLY symbols that are BOTH header externs AND module_param storage.
# Non-param exported symbols (phantom externs, EXPORTed helper functions) are
# intentionally out of scope -- "excluding documented non-param symbols".
# A knob that is deliberately retained unconsumed must be listed, with a
# reason, in tests/kvm-unconsumed-param-allowlist.txt (normally empty).
#
# Consumer = a `+` code line referencing the symbol that is NOT its
# module_param/MODULE_PARM_DESC/EXPORT_SYMBOL registration, NOT its storage
# definition, NOT an `extern` re-declaration, and NOT a comment.
# ---------------------------------------------------------------------
S7_HEADER="${STEALTHVM_PARAMS_HEADER:-${REPO_ROOT}/include/linux/stealthvm-params.h}"
S7_ALLOW="${SCRIPT_DIR}/kvm-unconsumed-param-allowlist.txt"
if [[ ! -r "$S7_HEADER" ]]; then
    err_incomplete "S7: header not readable ($S7_HEADER) -- header-param consumer invariant NOT verified"
else
    # header extern VARIABLE symbols (drop function decls, which contain '(')
    mapfile -t s7_header_syms < <(grep -E '^[[:space:]]*extern[[:space:]]' "$S7_HEADER" \
        | grep -v '(' | grep -oE 'stealthvm_[A-Za-z0-9_]+' | sort -u)
    # storage symbols registered as module_param*() anywhere in the patch set:
    #   module_param_named(<sysfs>, <storage>, ...)  -> 2nd arg
    #   module_param[_unsafe](<storage>, ...)        -> 1st arg
    s7_params="$WORK/s7_param_storage.txt"; : >"$s7_params"
    for patch in "$PATCH_DIR"/*.patch; do
        [[ -f "$patch" ]] || continue
        grep -oE '^\+[[:space:]]*module_param_named\([[:space:]]*[A-Za-z0-9_]+[[:space:]]*,[[:space:]]*[A-Za-z0-9_]+' "$patch" \
            | sed -E 's/.*,[[:space:]]*//' >>"$s7_params" || true
        grep -oE '^\+[[:space:]]*module_param(_unsafe)?\([[:space:]]*[A-Za-z0-9_]+' "$patch" \
            | sed -E 's/.*\([[:space:]]*//' >>"$s7_params" || true
    done
    sort -u -o "$s7_params" "$s7_params"
    for s7sym in "${s7_header_syms[@]:-}"; do
        [[ -z "$s7sym" ]] && continue
        grep -qxF "$s7sym" "$s7_params" || continue   # only header symbols that ARE module_params
        if [[ -r "$S7_ALLOW" ]] && grep -vE '^[[:space:]]*(#|$)' "$S7_ALLOW" | grep -qxF "$s7sym"; then
            info "S7 allow: header module_param '$s7sym' documented as intentionally unconsumed"
            continue
        fi
        s7_consumers=$(grep -rhE "^\+.*\b${s7sym}\b" "$PATCH_DIR"/*.patch 2>/dev/null \
            | grep -vE 'module_param|MODULE_PARM_DESC|EXPORT_SYMBOL' \
            | grep -vE "^\+[[:space:]]*(/\*|\*|//)" \
            | grep -vE "^\+[[:space:]]*extern[[:space:]]" \
            | grep -vE "^\+[[:space:]]*(static[[:space:]]+)?(const[[:space:]]+)?(unsigned[[:space:]]+|signed[[:space:]]+)?(long[[:space:]]+long[[:space:]]+|long[[:space:]]+|short[[:space:]]+)?(bool|char|short|int|long|u8|u16|u32|u64|uint|ulong|ullong)[[:space:]]+\*?${s7sym}\b[^(]*;" \
            | wc -l | tr -d ' ') || true
        s7_consumers=${s7_consumers:-0}
        if [[ "$s7_consumers" -eq 0 ]]; then
            err "S7 unconsumed header module_param: '$s7sym' is declared extern in $(basename "$S7_HEADER") and registered as a module_param, but NO patch reads it (silent no-op knob). Implement a consumer, remove the knob, or list it with a reason in $(basename "$S7_ALLOW")."
        else
            info "S7 ok: header module_param '$s7sym' has $s7_consumers consumer line(s)"
        fi
    done
fi

# ---------------------------------------------------------------------
# Summary.
# ---------------------------------------------------------------------
printf '\n'
# AR-54: three-way verdict. A detected collision is a hard fail (exit 1). A
# clean run in which the parser could not even track an in-scope file the patch
# required is could-not-verify (exit 2) -- never a silent pass. Only a fully
# parsed, collision-free run exits 0.
if [[ $fail_count -gt 0 ]]; then
    printf 'FAIL: %d issue(s) detected (%d patches, %d invariants checked)' \
        "$fail_count" "$patch_count" 7 >&2
    (( coverage_incomplete > 0 )) && \
        printf ' (+%d in-scope target(s) parsed as 0 occurrences -- see INCOMPLETE above)' "$coverage_incomplete" >&2
    printf '\n' >&2
    exit 1
elif [[ $coverage_incomplete -gt 0 ]]; then
    printf 'INCOMPLETE: %d required in-scope target file(s) parsed as 0 occurrences across %d patch(es) -- input contract not met; NOT a pass\n' \
        "$coverage_incomplete" "$patch_count" >&2
    exit 2
else
    info "no symbol collisions, undefined externs, orphan MODULE_PARM_DESCs, or unconsumed header module_params found in $PATCH_DIR"
    exit 0
fi
