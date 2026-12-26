#!/usr/bin/env bash
# tests/check-qemu-patch-pristine-symbols.sh -- StealthVM R23 F6 / R25 F1
#
# Static (pre-apply, pre-compile) checker over patches/qemu-acpi/*.patch
# that flags identifiers added to +lines whose names do not exist
# anywhere in the pristine QEMU 11.0.3 snapshot used as the reference
# target.  This catches the "apply-clean / compile-broken" regression
# class R21 verification turned up: v12 claimed 13/16 but referenced
# `x86ms->numa_nodes` (field never defined on X86MachineState) and
# `acpi_has_iommu()` (helper that does not exist in pristine), so the
# tree applied fine with `patch -F3` but refused to build.
#
# Scope
# -----
#   patches/qemu-acpi/v*.patch
#   patches/qemu-acpi/autovirt-base.patch
#
# Approach (per patch)
# --------------------
# 1. Extract, from every hunk's +added lines (ignoring +++ headers and
#    block-comment continuations):
#       - arrow field accesses   x->Y   (captured identifier = Y)
#       - function calls          Y(     (captured identifier = Y)
#       - dot   field accesses   x.Y    (captured identifier = Y)
#         [R25 F1 extension: the char IMMEDIATELY before the dot must
#         be alnum / `)` / `]`, i.e. an RHS member access -- so
#         designated-initializer LHS (`+   .sig = "HMAT"`, prev=space)
#         and free-floating `.ident` (prev=`{` / `,` / SOL) are skipped
#         by construction.  Float literals (`0.5`) also skip because
#         the regex demands [A-Za-z_] immediately after the dot.]
# 1a.For dot-access RHS, a per-patch PATCH_FIELDS whitelist (PF) is
#    built from the SAME +lines of the current patch, so field names
#    legitimately INTRODUCED by this patch resolve without ad-hoc
#    special-casing.  The two known idioms we must preserve are
#    autovirt-base win_osi[].osi/.osys and v14 blocks[].data_type /
#    .local_v / .xccd_v / .xsock_v / .xboth_v.  PATCH_FIELDS harvests:
#       (a) designated-initializer LHS:  `+   .ident = ...`
#       (b) +typedef struct { ... TYPE ident; ... } NAME;   field decls
#       (c) +struct NAME { ... TYPE ident; ... };            field decls
#       (d) +static (const)? struct { ... TYPE ident; ... } ...[N]
#                 = ... ;    anonymous-struct field decls
#    PF is a LAST-RESORT allow: the pristine, autovirt-added, builtin
#    whitelist, and stealthvm_* namespace all get first bite, so PF
#    only resolves names that THIS patch itself introduces.  A stale
#    RHS access `foo->bar.baz` whose `baz` is neither in pristine nor
#    declared on any +line of this patch is still caught -- this is
#    the exact R21-class drift we extend to dot-level in R25 F1.
# 2. For each captured identifier IDENT, allow it if ANY of these hold:
#       - stealthvm_* / STEALTHVM_* prefix  (patch-added helper namespace)
#       - built-in whitelist              (C keywords/types, libc, glib,
#                                          compiler intrinsics, QEMU
#                                          cross-file macros)
#       - identifier appears whole-word anywhere under the pristine
#         snapshot (PRISTINE_IDS)
#       - identifier was added by autovirt-base.patch (when the current
#         patch is NOT autovirt-base itself); autovirt-base helpers are
#         "added, not required-to-exist" per R23 scope
#       - for CALL candidates only: identifier is DEFINED by the current
#         patch itself -- a function definition (`+static <type> <name>(`
#         or `+<type> <name>(`), a `+#define NAME`, a `+typedef ... NAME;`,
#         or a narrow file-scope var decl shape.  FIELD candidates NEVER
#         fall back to self-defined: a patch cannot invent a struct field,
#         so a field name that only lives on the patch side is the exact
#         R21 bug we catch (x86ms->numa_nodes would still fail even if
#         "numa_nodes" showed up as a local variable name in the patch).
# 3. Anything that survives every allow rule is reported as a
#    STALE_SYMBOL violation with the patch name, the line inside the
#    patch (NR), and the identifier.  Exit non-zero if any survive.
#
# Exit codes
#   0 -- every +line identifier resolves (or is skipped by the rules)
#   1 -- at least one STALE_SYMBOL violation
#   2 -- setup error (patch dir missing, no patches at all)
#
# Snapshot location
#   $1 (positional, highest precedence)
#   $STEALTHVM_PRISTINE_QEMU
#   default: the R19 tree-wide snapshot the R20/R21/R22/R23 rounds
#            verified against.
#   When the snapshot is not present on disk, the checker prints a
#   skip line and exits 0 so --self-check stays viable in environments
#   that do not carry the snapshot (e.g. a fresh CI runner).

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
PATCH_DIR="${PATCH_DIR_OVERRIDE:-${REPO_ROOT}/patches/qemu-acpi}"

# Snapshot path lookup.
SNAPSHOT="${1:-${STEALTHVM_PRISTINE_QEMU:-}}"
if [[ -z "$SNAPSHOT" ]]; then
    for cand in \
        "C:/Users/ER/AppData/Local/Temp/claude/s/015540522568/scratchpad/r19-qemu-11.0.3-tree-wide.snapshot" \
        "/tmp/claude/s/015540522568/scratchpad/r19-qemu-11.0.3-tree-wide.snapshot" \
        "${REPO_ROOT}/.cache/r19-qemu-11.0.3-tree-wide.snapshot" ; do
        if [[ -d "$cand" ]]; then
            SNAPSHOT="$cand"
            break
        fi
    done
fi

if [[ -z "$SNAPSHOT" || ! -d "$SNAPSHOT" ]]; then
    echo "info: R23 F6 symbol-existence gate: pristine snapshot not found" \
         "(set STEALTHVM_PRISTINE_QEMU=<path to r19-qemu-11.0.3-tree-wide.snapshot>" \
         "or pass it as \$1 to enable) -- skipping"
    exit 0
fi

if [[ ! -d "$PATCH_DIR" ]]; then
    echo "FAIL: patches dir not found: $PATCH_DIR" >&2
    exit 2
fi

TMP="$(mktemp -d 2>/dev/null || mktemp -d -t stealthvm-r23-f6)"
trap 'rm -rf "$TMP"' EXIT

# ---------------------------------------------------------------------
# 1. Pristine identifier universe.
# ---------------------------------------------------------------------
find "$SNAPSHOT" -type f \( -name '*.c' -o -name '*.h' \) -print0 \
    | xargs -0 grep -hoE '\b[A-Za-z_][A-Za-z0-9_]*\b' 2>/dev/null \
    | sort -u > "$TMP/pristine.ids"

# ---------------------------------------------------------------------
# 2. Built-in whitelist.
#    Covers C keywords, C stdlib, glib, compiler intrinsics, and the
#    cross-TU QEMU macros that are brought in via osdep.h / glib.h /
#    qemu/compiler.h but are NOT part of the pristine snapshot subset
#    (which only snapshots a dozen hw/* and include/hw/* files).
# ---------------------------------------------------------------------
cat > "$TMP/whitelist.ids" <<'WL_EOF'
_Alignas
_Alignof
_Atomic
_Bool
_Noreturn
_Static_assert
_Thread_local
ABS
ALIGN
ARRAY_SIZE
BIT
BITS_PER_LONG
BIT_ULL
CHAR_BIT
DIV_ROUND_UP
GArray
GBytes
GHashTable
GList
GMutex
GPtrArray
GSList
GString
GThread
GENMASK
GENMASK_ULL
MAKE_64BIT_MASK
MAX
MIN
NULL
QEMU_ALIGNED
QEMU_BUILD_BUG_MSG
QEMU_BUILD_BUG_ON
QEMU_IS_ALIGNED
QEMU_LOCK_GUARD
QEMU_NORETURN
QEMU_PACKED
QEMU_UNUSED
QEMU_WARN_UNUSED_RESULT
ROUND_DOWN
ROUND_UP
ROUND_UP_POW_OF_2
__atomic_load_n
__atomic_store_n
__attribute__
__builtin_clz
__builtin_clzl
__builtin_clzll
__builtin_constant_p
__builtin_ctz
__builtin_ctzl
__builtin_ctzll
__builtin_expect
__builtin_memcpy
__builtin_offsetof
__builtin_popcount
__builtin_popcountl
__builtin_popcountll
__builtin_unreachable
__inline__
__thread
abort
asm
assert
atoi
atol
auto
bool
break
bsearch
calloc
case
char
clearerr
const
container_of
continue
default
do
double
else
enum
exit
extern
false
fclose
feof
ferror
fflush
fgetc
fgets
float
fopen
for
fprintf
fputc
fputs
fread
free
fscanf
fseek
ftell
fwrite
gchar
gconstpointer
gint
gint16
gint32
gint64
gint8
goto
gpointer
gboolean
gsize
gssize
guint
guint16
guint32
guint64
guint8
g_array_append_val
g_array_append_vals
g_array_free
g_array_new
g_array_set_size
g_array_sized_new
g_assert
g_assert_cmpint
g_assert_cmpstr
g_assert_cmpuint
g_assert_not_reached
g_auto
g_autofree
g_autoptr
g_bytes_new
g_bytes_unref
g_calloc
g_critical
g_debug
g_error
g_free
g_getenv
g_hash_table_destroy
g_hash_table_insert
g_hash_table_lookup
g_hash_table_new
g_hash_table_remove
g_info
g_list_append
g_list_free
g_list_prepend
g_malloc
g_malloc0
g_message
g_new
g_new0
g_printerr
g_ptr_array_add
g_ptr_array_free
g_ptr_array_new
g_renew
g_setenv
g_slist_append
g_slist_free
g_slist_prepend
g_steal_pointer
g_strcmp0
g_strconcat
g_strdup
g_strdup_printf
g_strfreev
g_strjoin
g_strndup
g_strsplit
g_str_equal
g_str_has_prefix
g_str_has_suffix
g_warning
getc
getchar
getenv
hwaddr
if
inline
int
int16_t
int32_t
int64_t
int8_t
intmax_t
intptr_t
likely
long
malloc
memcmp
memcpy
memmove
memset
offsetof
off_t
printf
ptrdiff_t
putc
putchar
qsort
realloc
register
return
scanf
setenv
short
signed
sizeof
snprintf
sprintf
sscanf
ssize_t
size_t
static
strcat
strchr
strcmp
strcpy
strdup
strlen
strncat
strncmp
strncpy
strnlen
strrchr
strstr
strtod
strtol
strtoll
strtok
strtok_r
strtoul
strtoull
struct
switch
true
typedef
uint16_t
uint32_t
uint64_t
uint8_t
uintmax_t
uintptr_t
union
unlikely
unsigned
va_arg
va_copy
va_end
va_list
va_start
void
volatile
vprintf
vsnprintf
vsprintf
while
WL_EOF

# ---------------------------------------------------------------------
# 3. autovirt-base.patch added identifiers.
#    Harvest every whole-word identifier from +lines in autovirt-base;
#    this is the "added, not required-to-exist" allowlist that v*.patch
#    may legitimately reference.
# ---------------------------------------------------------------------
if [[ -f "$PATCH_DIR/autovirt-base.patch" ]]; then
    awk '
        /^diff --git / || /^--- / { in_hunk = 0; next }
        /^\+\+\+/                { in_hunk = 0; next }
        /^@@ /                   { in_hunk = 1; next }
        !in_hunk { next }
        /^\+/ {
            line = substr($0, 2)
            # strip trailing // line comment
            p = index(line, "//")
            if (p > 0) line = substr(line, 1, p - 1)
            # skip pure block-comment continuations
            if (line ~ /^[[:space:]]*\*/) next
            if (line ~ /^[[:space:]]*\/\*/) next
            while (match(line, /[A-Za-z_][A-Za-z0-9_]*/)) {
                print substr(line, RSTART, RLENGTH)
                line = substr(line, RSTART + RLENGTH)
            }
        }
    ' "$PATCH_DIR/autovirt-base.patch" | sort -u > "$TMP/autovirt.ids"
else
    : > "$TMP/autovirt.ids"
fi

# ---------------------------------------------------------------------
# Per-patch analysis function.
# ---------------------------------------------------------------------
#   extract_candidates PATCH_PATH LABEL
#     Writes TSV "kind\tline\tident" to stdout.
#     kind in {FIELD, CALL}.
extract_candidates() {
    local patch="$1"
    awk '
        BEGIN { in_hunk = 0 }
        /^diff --git / || /^--- / { in_hunk = 0; next }
        /^\+\+\+/                { in_hunk = 0; next }
        /^@@ /                   { in_hunk = 1; next }
        !in_hunk { next }
        /^\+/ {
            line = substr($0, 2)
            # strip trailing // line comment
            p = index(line, "//")
            if (p > 0) line = substr(line, 1, p - 1)
            # skip pure block-comment continuation lines
            if (line ~ /^[[:space:]]*\*/) next
            if (line ~ /^[[:space:]]*\/\*/) next
            # strip a single-line /* ... */ in the middle of a line
            while (1) {
                p = index(line, "/*")
                if (p == 0) break
                q = index(substr(line, p), "*/")
                if (q == 0) {
                    line = substr(line, 1, p - 1)
                    break
                }
                line = substr(line, 1, p - 1) substr(line, p + q + 1)
            }
            # strip string literals so they do not feed candidate matches
            gsub(/"[^"]*"/, "", line)
            # extract -> arrow field accesses (x->Y).  The R21-class
            # regression (x86ms->numa_nodes) lives here.
            s = line
            while (match(s, /->[A-Za-z_][A-Za-z0-9_]*/)) {
                ident = substr(s, RSTART + 2, RLENGTH - 2)
                printf "FIELD\t%d\t%s\n", NR, ident
                s = substr(s, RSTART + RLENGTH)
            }
            # extract function calls: identifier immediately followed by (
            s = line
            while (match(s, /[A-Za-z_][A-Za-z0-9_]*\(/)) {
                ident = substr(s, RSTART, RLENGTH - 1)
                printf "CALL\t%d\t%s\n", NR, ident
                s = substr(s, RSTART + RLENGTH)
            }
            # R25 F1: extract dot-style field accesses (RHS .ident).
            # The char IMMEDIATELY before the dot gates emission:
            #   alnum / `)` / `]`   -> RHS member access -> DOT_FIELD
            #   space/`{`/`,`/SOL    -> designated-init LHS or free-
            #                           floating, deliberately skipped
            # Chained-dot access (foo.bar.baz) emits DOT_FIELD for the
            # first segment via this scan; the second segment, once
            # matched, has RSTART == 1 in the advanced s and is not
            # emitted -- a conservative false-negative that current
            # patches never exercise.  Each DOT_FIELD is then run
            # through the same allow rules as FIELD/CALL, with a last-
            # resort PATCH_FIELDS fallback added in the filter awk.
            s = line
            while (match(s, /\.[A-Za-z_][A-Za-z0-9_]*/)) {
                ident = substr(s, RSTART + 1, RLENGTH - 1)
                if (RSTART > 1) {
                    prev = substr(s, RSTART - 1, 1)
                    if (prev ~ /[A-Za-z0-9_)\]]/) {
                        printf "DOT_FIELD\t%d\t%s\n", NR, ident
                    }
                }
                s = substr(s, RSTART + RLENGTH)
            }
        }
    ' "$patch"
}

#   harvest_self_defined PATCH_PATH
#     Identifiers DEFINED by the patch (function definitions, extern
#     declarations, #define macros, typedefs, local struct tags) rather
#     than every word in the diff.  CALL candidates fall back to this
#     set so a patch can define a helper and call it in the same hunk,
#     but naively using "every word on +lines" would absorb R21-class
#     bugs (the stale call `acpi_has_iommu()` would be in SA too and
#     silently pass).  We only recognise identifiers that look like
#     they are being INTRODUCED here.
harvest_self_defined() {
    local patch="$1"
    awk '
        BEGIN { in_hunk = 0 }
        /^diff --git / || /^--- / { in_hunk = 0; next }
        /^\+\+\+/                { in_hunk = 0; next }
        /^@@ /                   { in_hunk = 1; next }
        !in_hunk { next }
        /^\+/ {
            line = substr($0, 2)
            # strip trailing // line comment
            p = index(line, "//")
            if (p > 0) line = substr(line, 1, p - 1)
            # skip pure block-comment continuation lines
            if (line ~ /^[[:space:]]*\*/) next
            if (line ~ /^[[:space:]]*\/\*/) next
            # strip inline /* ... */ pieces
            while (1) {
                p = index(line, "/*")
                if (p == 0) break
                q = index(substr(line, p), "*/")
                if (q == 0) { line = substr(line, 1, p - 1); break }
                line = substr(line, 1, p - 1) substr(line, p + q + 1)
            }

            # (a) #define NAME ...  -> macro definition
            if (match(line, /^[[:space:]]*#[[:space:]]*define[[:space:]]+[A-Za-z_][A-Za-z0-9_]*/)) {
                tok = substr(line, RSTART, RLENGTH)
                sub(/^[[:space:]]*#[[:space:]]*define[[:space:]]+/, "", tok)
                print tok
            }

            # (b) extern <stuff> NAME ...  -> declaration (brings NAME in)
            # (c) <storage?> <type words>+ <*>? NAME ( ...  -> function def
            # Function-definition shape: line (after + and leading
            # whitespace) starts with one or more type-ish tokens
            # (storage class, modifiers, type names, pointer stars) and
            # ends with NAME immediately followed by "(".  This filters
            # out plain call lines like `+    build_foo(x);` (no type
            # word before the name) while still catching
            # `+static void build_foo(X *x)` and
            # `+void build_foo(X *x)` and
            # `+GArray *build_foo(void)`.
            if (match(line, /^[[:space:]]*(static[[:space:]]+|inline[[:space:]]+|const[[:space:]]+)*[A-Za-z_][A-Za-z0-9_]*[[:space:]]+([A-Za-z_][A-Za-z0-9_]*[[:space:]]+)*\**[[:space:]]*[A-Za-z_][A-Za-z0-9_]*[[:space:]]*\(/)) {
                m = substr(line, RSTART, RLENGTH)
                # drop trailing "("
                sub(/[[:space:]]*\([[:space:]]*$/, "", m)
                # extract trailing identifier
                if (match(m, /[A-Za-z_][A-Za-z0-9_]*$/)) {
                    print substr(m, RSTART, RLENGTH)
                }
            }

            # (d) typedef ... NAME;  -> typedef introduces NAME
            if (match(line, /^[[:space:]]*typedef[[:space:]].*[A-Za-z_][A-Za-z0-9_]*[[:space:]]*;/)) {
                # extract the last identifier before ;
                tail = substr(line, RSTART, RLENGTH)
                sub(/[[:space:]]*;.*$/, "", tail)
                if (match(tail, /[A-Za-z_][A-Za-z0-9_]*$/)) {
                    print substr(tail, RSTART, RLENGTH)
                }
            }

            # (e) <type>+ NAME [= ...;]  -> file-scope variable def.
            # Keep this narrow: require that the line starts (after
            # whitespace) with "static" or with a type-ish token AND
            # ends with ";" (so we do not accidentally catch
            # "+    uint32_t sockets = x86ms->numa_nodes;" as a defn of
            # "numa_nodes" -- that would absorb the exact R21 bug class
            # we are catching).  We extract only the first identifier
            # before "=" or ";".
            if (match(line, /^[[:space:]]*(static[[:space:]]+)?[A-Za-z_][A-Za-z0-9_]*[[:space:]]+(\*[[:space:]]*)?[A-Za-z_][A-Za-z0-9_]*[[:space:]]*(=|\[|;)/)) {
                m = substr(line, RSTART, RLENGTH)
                # strip trailing "= / [ / ;" segment
                sub(/[[:space:]]*(=|\[|;).*$/, "", m)
                if (match(m, /[A-Za-z_][A-Za-z0-9_]*$/)) {
                    print substr(m, RSTART, RLENGTH)
                }
            }
        }
    ' "$patch" | sort -u
}

#   harvest_patch_fields PATCH_PATH
#     Identifiers legitimately INTRODUCED by this patch as struct field
#     names.  R25 F1 only: DOT_FIELD candidates emitted by
#     extract_candidates fall back to this set (per-patch PF) as a
#     last-resort allow, after pristine / autovirt / whitelist /
#     stealthvm_* checks.  Two concerns are captured with the same
#     comment- and string-stripping hygiene as extract_candidates:
#
#       (a) designated-initializer LHS:  `+   .ident = ...`
#           The char before the dot must NOT be alnum/`)`/`]` (else it
#           would be an RHS comparison like `x.ident == y`), and the
#           char after `=` must NOT be another `=` (else it is the
#           equality operator `==`, not an initializer).
#
#       (b/c/d) struct-body field decls, via a two-state machine:
#           -  in_struct=0: a +line that matches
#                  struct ([NAME][[:space:]]*)? {
#              opens the struct body.  If `}` is on the SAME line
#              (v14 single-line idiom), the fields are emitted
#              immediately and state stays at 0.  Otherwise state goes
#              to 1 and `buf` captures the tail after `{`.
#           -  in_struct=1: every subsequent +line is appended to buf
#              (prefixed with newline).  A +line containing `}` chops
#              buf at the `}`, emits fields, and resets state to 0.
#           state resets at every diff/---/@@ boundary, so struct
#           bodies never leak across files or hunks.
#
#     emit_fields_from(body) splits the body text on `;`, then each
#     piece on `,`.  The first comma-piece must look like
#         ^[[:space:]]*TYPE_WORD[[:space:]]+
#     (a type keyword followed by whitespace); its LAST identifier-
#     token is the field name (array suffix `[N]` stripped first).
#     Subsequent comma-pieces drop a leading `*` / whitespace and take
#     their first identifier as the field name.  This yields the full
#     {data_type, local_v, xccd_v, xsock_v, xboth_v} set for v14 and
#     {osi, osys} for autovirt-base.
#
#     Forward decls (`+struct MachineState;`) and pointer params
#     (`+struct BIOSLinker *linker`) never match the struct-open regex
#     because it requires `{`, so they do not open state.
#
#     PATCH_FIELDS is INTENTIONALLY narrower than "every +line word":
#     it only harvests names that the patch declares (rule a-d), so
#     a stale typo-style RHS dot access (e.g. `foo.data_typex` when
#     the struct declares `data_type`) is still flagged.
harvest_patch_fields() {
    local patch="$1"
    awk '
        function emit_fields_from(body,    n, parts, i, piece, subparts, m, j, first_piece, rest, name) {
            n = split(body, parts, ";")
            for (i = 1; i <= n; i++) {
                piece = parts[i]
                sub(/^[[:space:]]+/, "", piece)
                sub(/[[:space:]]+$/, "", piece)
                if (piece == "") continue
                m = split(piece, subparts, ",")
                if (m == 0) continue
                first_piece = subparts[1]
                sub(/^[[:space:]]+/, "", first_piece)
                # First sub-piece must begin with TYPE_WORD + whitespace.
                if (!match(first_piece, /^[A-Za-z_][A-Za-z0-9_]*[[:space:]]+/)) continue
                rest = substr(first_piece, RLENGTH + 1)
                # Strip array suffix and trailing whitespace.
                sub(/\[.*$/, "", rest)
                sub(/[[:space:]]+$/, "", rest)
                # Last identifier-token is the field name.
                if (match(rest, /[A-Za-z_][A-Za-z0-9_]*$/)) {
                    name = substr(rest, RSTART, RLENGTH)
                    if (name != "") print name
                }
                # Subsequent comma-pieces are additional names in the
                # same declaration: strip leading ws/*, then array
                # suffix, then take the first identifier.
                for (j = 2; j <= m; j++) {
                    name = subparts[j]
                    sub(/^[[:space:]*]+/, "", name)
                    sub(/\[.*$/, "", name)
                    if (match(name, /^[A-Za-z_][A-Za-z0-9_]*/)) {
                        print substr(name, RSTART, RLENGTH)
                    }
                }
            }
        }
        BEGIN { in_hunk = 0; in_struct = 0; buf = "" }
        /^diff --git / || /^--- / { in_hunk = 0; in_struct = 0; buf = ""; next }
        /^\+\+\+/                { in_hunk = 0; in_struct = 0; buf = ""; next }
        /^@@ /                   { in_hunk = 1; in_struct = 0; buf = ""; next }
        !in_hunk { next }
        /^\+/ {
            line = substr($0, 2)
            # strip trailing // line comment
            p = index(line, "//")
            if (p > 0) line = substr(line, 1, p - 1)
            # skip pure block-comment continuation lines
            if (line ~ /^[[:space:]]*\*/) next
            if (line ~ /^[[:space:]]*\/\*/) next
            # strip inline /* ... */ pieces
            while (1) {
                p = index(line, "/*")
                if (p == 0) break
                q = index(substr(line, p), "*/")
                if (q == 0) { line = substr(line, 1, p - 1); break }
                line = substr(line, 1, p - 1) substr(line, p + q + 1)
            }
            # strip string literals
            gsub(/"[^"]*"/, "", line)

            # Rule (a): designated-initializer LHS -- `.ident = ...`
            # Runs on every +line regardless of in_struct state.
            s = line
            while (match(s, /\.[A-Za-z_][A-Za-z0-9_]*[[:space:]]*=/)) {
                ok = 1
                if (RSTART > 1) {
                    prev = substr(s, RSTART - 1, 1)
                    if (prev ~ /[A-Za-z0-9_)\]]/) ok = 0
                }
                # Reject if the char after `=` is another `=` (so this
                # is an equality operator `==`, not a designated init).
                nextpos = RSTART + RLENGTH
                if (ok && nextpos <= length(s)) {
                    nextc = substr(s, nextpos, 1)
                    if (nextc == "=") ok = 0
                }
                if (ok) {
                    m2 = substr(s, RSTART, RLENGTH)
                    sub(/^\./, "", m2)
                    sub(/[[:space:]]*=.*$/, "", m2)
                    if (m2 != "") print m2
                }
                s = substr(s, RSTART + RLENGTH)
            }

            # Rules (b/c/d): struct-body field decls via state machine.
            if (in_struct == 0) {
                # struct-open: "struct [NAME] {"  on this +line
                if (match(line, /struct[[:space:]]*([A-Za-z_][A-Za-z0-9_]*[[:space:]]*)?\{/)) {
                    after = substr(line, RSTART + RLENGTH)
                    cp = index(after, "}")
                    if (cp > 0) {
                        # Single-line struct { ... } (v14 idiom):
                        # emit fields and keep in_struct at 0.
                        body = substr(after, 1, cp - 1)
                        emit_fields_from(body)
                    } else {
                        # Multi-line struct { ... (autovirt-base idiom):
                        # buffer tail and switch to in_struct=1.
                        in_struct = 1
                        buf = after
                    }
                }
            } else {
                # in_struct == 1: accumulate until `}` is seen.
                cp = index(line, "}")
                if (cp > 0) {
                    buf = buf "\n" substr(line, 1, cp - 1)
                    emit_fields_from(buf)
                    in_struct = 0
                    buf = ""
                } else {
                    buf = buf "\n" line
                }
            }
        }
    ' "$patch" | sort -u
}

# ---------------------------------------------------------------------
# Main loop.
# ---------------------------------------------------------------------
shopt -s nullglob
patches=( "$PATCH_DIR"/v*.patch )
if [[ -f "$PATCH_DIR/autovirt-base.patch" ]]; then
    patches+=( "$PATCH_DIR/autovirt-base.patch" )
fi
if [[ ${#patches[@]} -eq 0 ]]; then
    echo "FAIL: no patches found under $PATCH_DIR" >&2
    exit 2
fi

total_violations=0
total_patches=0
total_candidates=0
total_dot_candidates=0

for patch in "${patches[@]}"; do
    total_patches=$(( total_patches + 1 ))
    label="${patch#${REPO_ROOT}/}"
    base="$(basename "$patch")"
    if [[ "$base" == "autovirt-base.patch" ]]; then
        is_autovirt=1
    else
        is_autovirt=0
    fi

    # Build this patch's SELF_DEFINED set (function defs, #define,
    # extern decls, typedefs, file-scope variables).  Deliberately
    # narrower than "every word on +lines" so a stale CALL in a +line
    # is still caught -- see harvest_self_defined() above.
    harvest_self_defined "$patch" > "$TMP/self.ids"

    # R25 F1: build this patch's PATCH_FIELDS set (designated-init LHS
    # + struct-body field decls).  Last-resort allow for DOT_FIELD
    # candidates only; FIELD and CALL paths are unchanged.
    harvest_patch_fields "$patch" > "$TMP/fields.ids"

    # Extract candidate identifiers and filter.
    extract_candidates "$patch" > "$TMP/candidates.tsv"
    cand_count="$(wc -l < "$TMP/candidates.tsv" | tr -d ' ')"
    total_candidates=$(( total_candidates + cand_count ))
    dot_count="$(awk -F'\t' '$1 == "DOT_FIELD" { c++ } END { print (c ? c : 0) }' "$TMP/candidates.tsv")"
    total_dot_candidates=$(( total_dot_candidates + dot_count ))

    awk -v patch_label="$label" \
        -v is_autovirt="$is_autovirt" \
        -v wl="$TMP/whitelist.ids" \
        -v pr="$TMP/pristine.ids" \
        -v av="$TMP/autovirt.ids" \
        -v sa="$TMP/self.ids" \
        -v pf="$TMP/fields.ids" '
        BEGIN {
            while ((getline x < wl) > 0) WL[x] = 1
            close(wl)
            while ((getline x < pr) > 0) PR[x] = 1
            close(pr)
            while ((getline x < av) > 0) AV[x] = 1
            close(av)
            while ((getline x < sa) > 0) SA[x] = 1
            close(sa)
            while ((getline x < pf) > 0) PF[x] = 1
            close(pf)
            violations = 0
        }
        {
            kind = $1; line = $2; ident = $3
            if (ident == "") next
            # stealthvm_* / STEALTHVM_* namespace is always allowed
            if (ident ~ /^stealthvm_/) next
            if (ident ~ /^STEALTHVM_/) next
            # pure numeric tokens can leak through the .field matcher via
            # e.g. "2.5"; skip bare digits (regex above already requires
            # leading [A-Za-z_], so this is a defence-in-depth guard).
            if (ident ~ /^[0-9]+$/) next
            if (ident in WL) next
            if (ident in PR) next
            if (is_autovirt == 0 && (ident in AV)) next
            # FIELD candidates NEVER fall back to SELF_ADDED: a patch
            # cannot invent a struct field, so a name that only exists
            # on the patch side is precisely the R21-class bug we want
            # to catch.
            if (kind == "CALL" && (ident in SA)) next
            # R25 F1: DOT_FIELD candidates fall back to this patchs
            # own introduced field names (designated-init LHS + struct
            # body decls) as the LAST-RESORT allow.  All the stricter
            # pristine/autovirt/whitelist checks above still get first
            # bite, so a stale typo in a dot access is still caught
            # unless the patch itself declares that exact name.
            if (kind == "DOT_FIELD" && (ident in PF)) next
            if (kind == "DOT_FIELD") {
                printf "STALE_DOT_FIELD\t%s:L%d\t%s\t%s\n", patch_label, line, kind, ident
            } else {
                printf "STALE_SYMBOL\t%s:L%d\t%s\t%s\n", patch_label, line, kind, ident
            }
            violations++
        }
        END {
            exit (violations > 0 ? 1 : 0)
        }
    ' "$TMP/candidates.tsv" >> "$TMP/violations.log" && rc=0 || rc=$?

    if [[ $rc -ne 0 ]]; then
        # Count violations found by this patch (both STALE_SYMBOL and
        # STALE_DOT_FIELD tag classes).
        v=$(grep -cE "^(STALE_SYMBOL|STALE_DOT_FIELD)[[:space:]]${label//\//\\/}:" "$TMP/violations.log" 2>/dev/null || echo 0)
        total_violations=$(( total_violations + v ))
    fi
done

if [[ -s "$TMP/violations.log" ]]; then
    echo "" >&2
    echo "R25 F1 (R23 F6 base): STALE_SYMBOL / STALE_DOT_FIELD violations (identifier on a +line does not resolve):" >&2
    sort -u "$TMP/violations.log" >&2
fi

echo ""
printf "info: scanned %d patch(es), %d candidate identifier(s) under %s\n" \
    "$total_patches" "$total_candidates" "$PATCH_DIR"
printf "info: dot-field candidates: %d\n" "$total_dot_candidates"
printf "info: pristine snapshot: %s (%d unique identifiers)\n" \
    "$SNAPSHOT" "$(wc -l < "$TMP/pristine.ids" | tr -d ' ')"
printf "info: autovirt-added whitelist: %d identifier(s)\n" \
    "$(wc -l < "$TMP/autovirt.ids" | tr -d ' ')"

if [[ $total_violations -eq 0 ]]; then
    echo "ok  : every +line identifier resolves against pristine, autovirt-base, patch-fields, or the whitelist"
    exit 0
else
    uniq_v=$(sort -u "$TMP/violations.log" | wc -l | tr -d ' ')
    echo "FAIL: $uniq_v unique STALE_SYMBOL / STALE_DOT_FIELD violation(s) -- see stderr above" >&2
    exit 1
fi
