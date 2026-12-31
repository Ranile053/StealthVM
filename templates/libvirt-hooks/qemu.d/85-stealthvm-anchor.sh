#!/usr/bin/env bash
# templates/libvirt-hooks/qemu.d/85-stealthvm-anchor.sh -- StealthVM R10 D2
#
# Libvirt QEMU hook: anchor-state migration + snapshot-resume lifecycle.
#
# Lifecycle mapping (source=SRC, destination=DST):
#
#   prepare/begin           SRC: no-op. DST: no-op (QEMU not yet forked; the
#                                real --set fires at migrate/begin with
#                                EXTRA_ARG=end|"" below).
#   migrate/begin  EXTRA=begin|<other>
#                           SRC side pre-migrate: capture live anchor state
#                                via `--get <qemu_pid>` into
#                                  ${COOKIE_DIR}/send/<uuid>-<ts>.cookie
#   migrate/begin  EXTRA=end|""
#                           DST side ("prepare phase via libvirt phase arg"):
#                                read ${COOKIE_DIR}/recv/<uuid>-*.cookie and
#                                apply via `--set <qemu_pid>`. The helper
#                                enforces UUID match and unlinks on success.
#   release/end             SRC post-migration (or any shutdown): purge this
#                                VM's leftover send cookies unconditionally.
#   reconnect/begin         Snapshot resume. If a recv cookie is waiting for
#                                this UUID, --set; otherwise --get the current
#                                live state so a subsequent migration has
#                                something to hand off.
#
# Cookie transport SRC->DST is OUT OF SCOPE for this hook -- operators
# rsync/scp between send/ and recv/ themselves (or wire up
# STEALTHVM_ANCHOR_COOKIE_TRANSPORT below). The hook does NO network I/O.
#
# Failure policy: EVERY path exits 0. An anchor error must never abort a
# libvirt migration or domain start; the dest just falls back to the kernel
# default anchor (equivalent to pre-R10 behaviour).
#
# Pairs with:
#   - templates/stealthvm-anchor-helper.c         (R10 D1, 32B UAPI)
#   - templates/systemd/tmpfiles.d/stealthvm-anchor.conf
#   - templates/systemd/stealthvm-anchor-cookie-gc.{service,timer}
#   - modules/27-anchor-migration.sh              (installs the helper + dirs)
#   - templates/libvirt-hooks/qemu.d/80-stealthvm-vm-uuid.sh (runs just before
#     this hook; seeds KVM_QUEUE_STEALTHVM_VM_UUID so the dest kvm-vm has the
#     right UUID BEFORE --set runs).

set -u

VM_NAME="${1:-}"
OP="${2:-}"
SUB_OP="${3:-}"
EXTRA_ARG="${4:-}"

# SV-071: VM_NAME is interpolated into filesystem paths below
# (e.g. /var/lib/libvirt/qemu/${VM_NAME}.xml, ${VM_NAME}.pid). Refuse any
# name containing a path separator or parent-dir token before it can traverse.
case "${VM_NAME}" in
    */*|*..*) exit 0 ;;
esac

# --- Config -----------------------------------------------------------------
HELPER="${STEALTHVM_ANCHOR_HELPER:-/usr/local/sbin/stealthvm-anchor-helper}"
COOKIE_DIR="${STEALTHVM_ANCHOR_COOKIE_DIR:-/run/stealthvm/anchor-cookies}"
SEND_DIR="${COOKIE_DIR}/send"
RECV_DIR="${COOKIE_DIR}/recv"
HOOK_ENABLED="${STEALTHVM_ANCHOR_HOOK_ENABLE:-1}"
TRANSPORT="${STEALTHVM_ANCHOR_COOKIE_TRANSPORT:-}"
LOG="/var/log/stealthvm/anchor-hook.log"
# AR-62: modules/27-anchor-migration.sh records the operator's SET policy
# (strict|force|lazy) in this 0600 root-owned env file. The hook PARSES it
# (anchor_set_policy below) so a 'strict' deployment records destination-side
# anchor state-loss as a distinct, operator-visible failure instead of the
# silent default-anchor fallback. State-loss events are appended here:
ENV_FILE="${STEALTHVM_ANCHOR_ENV_FILE:-/opt/stealthvm/anchor-migration-env}"
STATE_LOSS_LOG="/var/log/stealthvm/anchor-state-loss.log"

install -d -m 0700 -o root -g root "$(dirname "${LOG}")" 2>/dev/null || true

# --- Logging ----------------------------------------------------------------
# Never log raw UUIDs at full width -- truncate to the opaque tag the 80-hook
# already uses. Guest name is operator-visible (process arg) so logging it is
# fine.
log() {
    printf '[%s] %s/%s/%s/%s: %s\n' \
        "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" \
        "${VM_NAME:-?}" "${OP:-?}" "${SUB_OP:-?}" "${EXTRA_ARG:-}" \
        "$*" \
        >> "${LOG}" 2>/dev/null || true
    chmod 0600 "${LOG}" 2>/dev/null || true
}

uuid_tag() {
    # SHA256-truncate for log lines so filename scrapes of /var/log don't
    # harvest raw guest UUIDs.
    printf '%s' "$1" | sha256sum 2>/dev/null | cut -c1-16
}

redact_cookie() {
    # AR-47: cookie filenames embed the raw guest UUID (<uuid>-<ts>.cookie).
    # The hook previously logged the full cookie PATH, defeating the tag-only
    # log policy. Rewrite the UUID prefix to its opaque tag so log lines keep a
    # correlatable-but-non-identifying reference (<recvdir>/<tag>-<ts>.cookie).
    local p="${1:-}" dir base u rest
    [[ -n "${p}" ]] || { printf '<none>'; return 0; }
    dir="$(basename "$(dirname "${p}")")"
    base="$(basename "${p}")"
    u="${base%%-*}"
    rest="${base#*-}"
    printf '%s/%s-%s' "${dir}" "$(uuid_tag "${u}")" "${rest}"
}

# --- Fail-fast preconditions (all soft) ------------------------------------
[[ "${HOOK_ENABLED}" == "1" ]] || exit 0
[[ -n "${VM_NAME}" ]]          || exit 0
[[ -n "${OP}" ]]               || exit 0
[[ -x "${HELPER}" ]]           || { log "helper absent at ${HELPER}"; exit 0; }

# --- stdin capture ----------------------------------------------------------
# Libvirt pipes the inactive/live domain XML on stdin. Read once; several
# branches want the UUID out of it. On non-piped invocations (reconnect, some
# distro variants) stdin is a tty -- leave STDIN_XML empty and fall back to
# virsh / the libvirt XML cache.
STDIN_XML=""
if [[ ! -t 0 ]]; then
    STDIN_XML="$(cat 2>/dev/null || true)"
fi

# --- Helpers ----------------------------------------------------------------
extract_uuid() {
    # Pull the first <uuid>...</uuid> out of an XML blob.
    local xml="$1"
    [[ -n "${xml}" ]] || return 1
    local u
    u=$(printf '%s' "${xml}" \
        | sed -n 's|.*<uuid>\([^<]*\)</uuid>.*|\1|p' \
        | head -n1 \
        | tr -d '[:space:]')
    [[ "${u}" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]] || return 1
    printf '%s' "${u}"
}

get_vm_uuid() {
    local u="" candidate
    if [[ -n "${STDIN_XML}" ]]; then
        u=$(extract_uuid "${STDIN_XML}" 2>/dev/null || true)
    fi
    if [[ -z "${u}" ]]; then
        candidate="/var/lib/libvirt/qemu/${VM_NAME}.xml"
        if [[ -r "${candidate}" ]]; then
            u=$(extract_uuid "$(cat "${candidate}" 2>/dev/null)" 2>/dev/null || true)
        fi
    fi
    # AR-65: do NOT fall back to `virsh domuuid` here. This hook runs
    # SYNCHRONOUSLY inside libvirtd's qemu-hook call; invoking virsh re-enters
    # libvirtd -- which is blocked waiting for this hook to return -- and can
    # deadlock the daemon. Resolve the UUID only from the piped stdin XML and
    # the on-disk domain XML cache above (no libvirt re-invocation). If both are
    # unavailable the caller records the state as unverified and preserves it
    # (no anchor action), rather than risking a daemon hang.
    [[ -n "${u}" ]] || return 1
    printf '%s' "${u}"
}

get_qemu_pid() {
    # /run/libvirt/qemu/<name>.pid is the libvirt-maintained pidfile. On older
    # distros it's under /var/run. If both are missing, fall back to pgrep on
    # `-name <vm>` which is reasonably specific but not bullet-proof.
    local pidfile pid=""
    for pidfile in \
        "/run/libvirt/qemu/${VM_NAME}.pid" \
        "/var/run/libvirt/qemu/${VM_NAME}.pid"; do
        if [[ -r "${pidfile}" ]]; then
            pid="$(tr -cd '0-9' < "${pidfile}" 2>/dev/null || true)"
            [[ -n "${pid}" ]] && break
        fi
    done
    if [[ -z "${pid}" ]] && command -v pgrep >/dev/null 2>&1; then
        # Match `-name <vm>` or `-name guest=<vm>,...` as libvirt writes it.
        pid="$(pgrep -f -- "-name[= ]\\(guest=\\)\\?${VM_NAME}\\([,[:space:]]\\|$\\)" 2>/dev/null | head -n1 || true)"
    fi
    [[ -n "${pid}" && -d "/proc/${pid}" ]] || return 1
    printf '%s' "${pid}"
}

ensure_dirs() {
    install -d -m 0700 -o root -g root "${COOKIE_DIR}" 2>/dev/null || true
    install -d -m 0700 -o root -g root "${SEND_DIR}"   2>/dev/null || true
    install -d -m 0700 -o root -g root "${RECV_DIR}"   2>/dev/null || true
}

timestamp() { date -u +'%Y%m%dT%H%M%SZ'; }

cookie_send_path()        { printf '%s/%s-%s.cookie' "${SEND_DIR}" "$1" "$2"; }
cookie_latest_in_recv()   { ls -1t "${RECV_DIR}/${1}-"*.cookie 2>/dev/null | head -n1 || true; }

run_transport() {
    # Optional operator script. Called as: TRANSPORT <uuid> <vm_name> <cookie>.
    # Non-zero exit is logged but NEVER aborts the hook (fail-safe: anchor
    # handoff is best-effort). The script is responsible for placing the
    # cookie into the destination's ${COOKIE_DIR}/recv/<uuid>-<ts>.cookie.
    local uuid="$1" name="$2" path="$3" rc
    [[ -n "${TRANSPORT}" ]]  || return 0
    [[ -x "${TRANSPORT}" ]]  || { log "transport ${TRANSPORT} not executable"; return 0; }
    "${TRANSPORT}" "${uuid}" "${name}" "${path}" 2>>"${LOG}"
    rc=$?
    [[ "${rc}" -eq 0 ]] || log "transport rc=${rc} tag=$(uuid_tag "${uuid}")"
}

anchor_set_policy() {
    # AR-62: return the SET policy recorded by modules/27-anchor-migration.sh.
    # PARSE (never source) the single policy line out of the 0600 env file so a
    # tampered/extra line can't execute. If the file is absent or unreadable
    # (hook present without the module's env, or an operator removed it) fall
    # back to the pre-AR-62 behaviour -- treat it as non-strict -- so we never
    # fabricate strict state-loss records we cannot attribute to a real policy.
    local p=""
    if [[ -r "${ENV_FILE}" ]]; then
        p=$(sed -n 's/^[[:space:]]*STEALTHVM_ANCHOR_SET_POLICY=\([A-Za-z]*\).*/\1/p' \
            "${ENV_FILE}" 2>/dev/null | head -n1)
    fi
    case "${p}" in
        strict|force|lazy) printf '%s' "${p}" ;;
        *)                 printf 'lazy' ;;
    esac
}

record_state_loss() {
    # AR-62: under the 'strict' policy, a destination --set that cannot apply the
    # migrated anchor (no recv cookie was delivered, or the helper rejected it)
    # is a state-continuity LOSS. This hook STILL exits 0 -- its documented
    # contract (see header: "EVERY path exits 0") is that an anchor error must
    # never abort a libvirt migration or domain start; returning non-zero here
    # would turn a missing best-effort cookie into a FAILED VM start, a
    # regression. 'strict' therefore means the loss is recorded as a DISTINCT,
    # operator-visible failure (a dedicated append-only log + an unmistakable
    # log line) instead of the silent "dest will use default anchor" fallback
    # that upper layers read as success.
    local tag="$1" reason="$2"
    install -d -m 0700 -o root -g root "$(dirname "${STATE_LOSS_LOG}")" 2>/dev/null || true
    {
        printf '[%s] strict-state-loss %s/%s/%s reason=%s tag=%s\n' \
            "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" \
            "${OP:-?}" "${SUB_OP:-?}" "${EXTRA_ARG:-}" "${reason}" "${tag}"
    } >> "${STATE_LOSS_LOG}" 2>/dev/null || true
    chmod 0600 "${STATE_LOSS_LOG}" 2>/dev/null || true
    log "STATE-LOSS(strict) reason=${reason} tag=${tag} recorded -> ${STATE_LOSS_LOG}"
}

# --- Actions ----------------------------------------------------------------
do_get() {
    local uuid pid path ts tag
    if ! uuid=$(get_vm_uuid); then
        log "--get: cannot resolve uuid; skipping"
        return 0
    fi
    if ! pid=$(get_qemu_pid); then
        log "--get: no qemu pid (domain not running?); skipping tag=$(uuid_tag "${uuid}")"
        return 0
    fi
    ensure_dirs
    ts=$(timestamp)
    path=$(cookie_send_path "${uuid}" "${ts}")
    tag=$(uuid_tag "${uuid}")
    # Helper returns 0 on success; any non-zero is a soft failure.
    if "${HELPER}" --get "${pid}" "${path}" >>"${LOG}" 2>&1; then
        chmod 0600 "${path}" 2>/dev/null || true
        log "--get ok pid=${pid} tag=${tag} cookie=$(redact_cookie "${path}")"
        run_transport "${uuid}" "${VM_NAME}" "${path}"
    else
        local rc=$?
        log "--get FAILED rc=${rc} pid=${pid} tag=${tag}"
        # Do NOT leave a half-written cookie around if the helper bailed
        # between open() and fsync() -- the helper's atexit cleans up, but
        # belt-and-suspenders in case it died from a signal we didn't catch.
        [[ -e "${path}" ]] && rm -f "${path}" 2>/dev/null || true
    fi
    return 0
}

do_set() {
    local uuid pid path tag rc
    if ! uuid=$(get_vm_uuid); then
        log "--set: cannot resolve uuid; skipping"
        return 0
    fi
    tag=$(uuid_tag "${uuid}")
    if [[ -d "$RECV_DIR/.${uuid}.set-pending" ]]; then
        log "--set BLOCKED pending tag=$tag"
        return 0
    fi
    path=$(cookie_latest_in_recv "${uuid}")
    if [[ -z "${path}" || ! -r "${path}" ]]; then
        log "--set: no recv cookie for tag=${tag}; skipping (dest will use default anchor)"
        # AR-62: no anchor state was delivered to this destination. Under strict
        # this is a recorded state-loss; the migration/start still proceeds.
        if [[ "$(anchor_set_policy)" == "strict" ]]; then
            record_state_loss "${tag}" "no-recv-cookie"
        fi
        return 0
    fi
    if ! pid=$(get_qemu_pid); then
        # AR-62: NOT recorded as strict state-loss -- the recv cookie is still
        # present and preserved, so reconnect/begin can retry the --set once the
        # incoming QEMU is up. Recording here would be a false positive on the
        # normal start-up race.
        log "--set: no qemu pid (incoming QEMU not up yet?); skipping tag=${tag}"
        return 0
    fi
    # 응답을 받지 못해도 SET이 이미 반영됐을 수 있다. 같은 VM에 대한
    # 중복 호출과 결과 미확인 상태의 자동 재시도를 막는다.
    local pending="$RECV_DIR/.${uuid}.set-pending"
    if ! (umask 077; mkdir -- "$pending") 2>/dev/null; then
        log "--set BLOCKED pending or inaccessible tag=$tag"
        return 0
    fi
    # helper가 오류 종료 시에도 입력을 지울 수 있어 먼저 복구 사본을 보존한다.
    if ! cp -- "$path" "$pending/input" || ! cmp -s -- "$path" "$pending/input"; then
        log "--set BLOCKED unable to preserve input tag=$tag"
        return 0
    fi
    # Helper exit 42 = UUID mismatch (hard fail, cookie belongs to a different
    # guest); 4 = ioctl failed; 5 = cookie I/O. All are soft at the hook level.
    if "${HELPER}" --set "${pid}" "${path}" >>"${LOG}" 2>&1; then
        log "--set ok pid=${pid} tag=${tag} cookie=$(redact_cookie "${path}")"
        # AR-44: consume (delete) the cookie ONLY on verified success. The
        # helper unlinks on success; belt-and-suspenders if it survived.
        if rm -f -- "$path" "$pending/input"; then
            rmdir -- "$pending" || log "--set pending cleanup failed tag=$tag"
        else
            log "--set cookie cleanup failed tag=$tag"
        fi
    else
        rc=$?
        if (( rc != 42 && rc != 5 )); then
            # 격리 디렉터리는 GC의 TTL 탐색 깊이 밖이다. 미확인 건은 수동 대조한다.
            log "--set OUTCOME_UNKNOWN rc=$rc tag=$tag (automatic retry blocked)"
            return 0
        fi
        log "--set FAILED rc=$rc tag=$tag (input retained for review)"
        if [[ "$(anchor_set_policy)" == "strict" ]]; then
            record_state_loss "${tag}" "helper-rc-${rc}"
        fi
    fi
    return 0
}

do_release_cleanup() {
    # Unconditionally purge this VM's send cookies. Rationale per the task:
    # by the time libvirt fires release/end, any legitimate transport has
    # already consumed the cookie. What remains is either (a) an aborted
    # migration whose cookie never reached a dest, or (b) a cookie whose dest
    # is already up with the anchor applied. Either way the file is garbage.
    local uuid tag f count=0
    if ! uuid=$(get_vm_uuid); then
        # Can't resolve UUID at release/end on some libvirt versions (the
        # domain is already undefined). Nothing targeted to clean; the
        # cookie-gc.timer sweeps by TTL regardless.
        return 0
    fi
    tag=$(uuid_tag "${uuid}")
    shopt -s nullglob
    for f in "${SEND_DIR}/${uuid}-"*.cookie; do
        rm -f "${f}" 2>/dev/null && count=$((count + 1))
    done
    shopt -u nullglob
    [[ "${count}" -gt 0 ]] && log "release cleanup removed ${count} send cookie(s) tag=${tag}"
    return 0
}

do_reconnect() {
    # Snapshot-resume path. Libvirt fires reconnect/begin when it reattaches
    # to an already-running QEMU (either after libvirtd restart or after a
    # saved-state resume). We treat the latter as "the anchor was frozen with
    # the snapshot and now needs re-applying":
    #   - if a recv cookie is waiting, this is the resume case -> --set
    #   - otherwise just capture the current live state so the next migration
    #     or snapshot has something to hand off.
    local uuid path tag
    if ! uuid=$(get_vm_uuid); then
        log "reconnect: cannot resolve uuid; skipping"
        return 0
    fi
    tag=$(uuid_tag "${uuid}")
    if [[ -d "$RECV_DIR/.${uuid}.set-pending" ]]; then
        log "--set BLOCKED pending tag=$tag"
        return 0
    fi
    path=$(cookie_latest_in_recv "${uuid}")
    if [[ -n "${path}" && -r "${path}" ]]; then
        log "reconnect: recv cookie present for tag=${tag}; applying via --set"
        do_set
    else
        log "reconnect: no recv cookie for tag=${tag}; capturing current state via --get"
        do_get
    fi
    return 0
}

# --- Dispatch ---------------------------------------------------------------
# NOTE: EXTRA_ARG semantics mirror templates/libvirt-hooks/qemu.d/80-stealthvm-vm-uuid.sh:
#   EXTRA_ARG=end | ""   -> DESTINATION side
#   EXTRA_ARG=<other>    -> SOURCE side (begin, perform, confirm, ...)
# This matches the libvirt QEMU hook contract as observed by the 80-hook
# already shipped in this tree. If a future libvirt version changes the
# phase-name convention, both hooks need updating together.
case "${OP}/${SUB_OP}" in
    prepare/begin)
        # Task-mandated no-op on both sides. Dest-side --set is deferred to
        # migrate/begin so the kvm-vm fd exists.
        log "prepare/begin: no-op"
        exit 0
        ;;

    migrate/begin)
        case "${EXTRA_ARG}" in
            end|"")
                # Destination: QEMU is running in -incoming mode. Apply the
                # recv cookie if the operator transport has delivered one.
                do_set
                ;;
            *)
                # Source: capture live anchor state before migration starts.
                do_get
                ;;
        esac
        exit 0
        ;;

    release/end|released/end)
        # 'released/end' alias accepted in case a future libvirt renames
        # (and because the R10 task text spells it that way).
        do_release_cleanup
        exit 0
        ;;

    reconnect/begin)
        do_reconnect
        exit 0
        ;;

    *)
        # Every other op (prepare/end, start/*, started/*, stopped/*,
        # attach/*, restore/end, migrate/end, etc.) is a no-op for the
        # anchor hook. The 80-hook handles UUID seeding; this hook stays
        # narrowly scoped to anchor state.
        exit 0
        ;;
esac
