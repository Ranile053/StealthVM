#!/usr/bin/env bash
# tests/check-anchor-migration-cohesion.sh -- StealthVM R23 SV-037.
#
# Module 27 must install the 85-stealthvm-anchor.sh libvirt hook (it used
# to exist only in a comment), and the anchor-cookie directory must be the
# same tmpfs path in the module, hook, helper, tmpfiles, GC unit, config
# example and README.
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
M27="${REPO_ROOT}/modules/27-anchor-migration.sh"
HOOK="${REPO_ROOT}/templates/libvirt-hooks/qemu.d/85-stealthvm-anchor.sh"
HELPER="${REPO_ROOT}/templates/stealthvm-anchor-helper.c"
TMPFILES="${REPO_ROOT}/templates/systemd/tmpfiles.d/stealthvm-anchor.conf"
GCSVC="${REPO_ROOT}/templates/systemd/stealthvm-anchor-cookie-gc.service"
CONF="${REPO_ROOT}/stealthvm.conf.example"
README="${REPO_ROOT}/README.md"
EXPECT="/run/stealthvm/anchor-cookies"

fail=0
err() { printf 'FAIL: %s\n' "$*" >&2; fail=$(( fail + 1 )); }
ok()  { printf 'ok  : %s\n' "$*"; }

for f in "${M27}" "${HOOK}" "${HELPER}" "${TMPFILES}" "${GCSVC}" "${CONF}" "${README}"; do
    [[ -r "${f}" ]] || { echo "FAIL: missing ${f}" >&2; exit 2; }
done

grep -q "^COOKIE_DIR=\"${EXPECT}\"$" "${M27}" || err "module 27 COOKIE_DIR is not ${EXPECT}"
grep -q "COOKIE_DIR=\"\${STEALTHVM_ANCHOR_COOKIE_DIR:-${EXPECT}}\"" "${HOOK}" \
    || err "85-hook default COOKIE_DIR is not ${EXPECT}"
grep -q "DEFAULT_COOKIE_DIR\[\] = \"${EXPECT}\"" "${HELPER}" \
    || err "anchor helper default cookie dir is not ${EXPECT}"
grep -q "d ${EXPECT} " "${TMPFILES}" || err "tmpfiles entry for ${EXPECT} missing"
grep -q "d ${EXPECT}/send" "${TMPFILES}" || err "tmpfiles send dir missing"
grep -q "d ${EXPECT}/recv" "${TMPFILES}" || err "tmpfiles recv dir missing"
grep -q "ReadWritePaths=${EXPECT}" "${GCSVC}" || err "GC unit ReadWritePaths != ${EXPECT}"
grep -q "STEALTHVM_ANCHOR_COOKIE_DIR=\"${EXPECT}\"" "${CONF}" \
    || err "stealthvm.conf.example cookie dir is not ${EXPECT}"

if grep -R -n --include='*.sh' --include='*.c' --include='*.conf' --include='README.md' \
        '/var/lib/stealthvm/anchor-cookies' \
        "${REPO_ROOT}/modules" "${REPO_ROOT}/templates" "${REPO_ROOT}/conf" \
        "${REPO_ROOT}/README.md" >/dev/null 2>&1; then
    err "stale /var/lib/stealthvm/anchor-cookies reference remains"
fi

# Hook installation contract (mirror modules/23's 80-hook install).
grep -q 'HOOK_SRC="${STEALTHVM_ROOT}/templates/libvirt-hooks/qemu.d/85-stealthvm-anchor.sh"' "${M27}" \
    || err "module 27 does not point HOOK_SRC at the shipped 85-hook"
grep -q '^am_install_hook()' "${M27}" || err "module 27 missing am_install_hook()"
grep -q 'install -m 0755 -o root -g root "${HOOK_SRC}" "${HOOK_DIR}/${HOOK_FILE_NAME}"' "${M27}" \
    || err "module 27 does not install the 85-hook with 0755 root:root"
grep -q '^[[:space:]]*am_install_hook$' "${M27}" || err "module 27 main() never calls am_install_hook"
grep -q 'rm -f "${HELPER_DST}" "${ENV_FILE}" "${HOOK_DIR}/${HOOK_FILE_NAME}"' "${M27}" \
    || err "module 27 uninstall does not remove the 85-hook"
grep -q 'TMPFILES_DST="/etc/tmpfiles.d/stealthvm-anchor.conf"' "${M27}" \
    || err "module 27 does not install the tmpfiles entry"
grep -q 'GC_TIMER_DST="/etc/systemd/system/stealthvm-anchor-cookie-gc.timer"' "${M27}" \
    || err "module 27 does not install the cookie GC timer"

if ! bash -n "${M27}" 2>/dev/null || ! bash -n "${HOOK}" 2>/dev/null; then
    err "bash -n failed for module 27 or the 85-hook"
fi

if (( fail == 0 )); then
    ok "anchor hook installed by m27 and cookie dir unified at ${EXPECT}"
    exit 0
fi
printf 'FAIL: anchor-migration cohesion gate: %d issue(s)\n' "${fail}" >&2
exit 1
