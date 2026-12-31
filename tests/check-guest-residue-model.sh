#!/usr/bin/env bash
# Behaviour of the guest scripts, tested with Windows PowerShell 5.1:
#   1. tests/guest-residue-model.ps1 runs copies of guest/*.ps1 on a simulated
#      guest. No real registry, device, service, log or WMI command is reached.
#   2. The first-boot command of guest/unattend.xml.template starts the script
#      it names (a stand-in with the parameters of verify.ps1).
#
# GUEST_DIR=<dir> tests other scripts, for example the ones before a fix.
# Exit: 0 passed, 1 failed, 2 setup error, 77 no Windows PowerShell 5.1.
set -uo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"

command -v powershell.exe >/dev/null 2>&1 && command -v cygpath >/dev/null 2>&1 \
    || { echo "SKIP: needs Windows PowerShell 5.1 (run under Git Bash or Cygwin on Windows)"; exit 77; }
version="$(powershell.exe -NoProfile -Command '$PSVersionTable.PSVersion.ToString()' </dev/null | tr -d '\r')"
[[ "$version" == 5.1.* ]] || { echo "SKIP: needs Windows PowerShell 5.1, found '$version'"; exit 77; }

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$(cygpath -w "$ROOT/tests/guest-residue-model.ps1")" \
    -GuestDir "$(cygpath -w "${GUEST_DIR:-$ROOT/guest}")" </dev/null
result=$?
(( result == 0 || result == 1 )) || { echo "setup error: model test exited $result"; exit 2; }

T="$(mktemp -d)" || exit 2
trap 'rm -rf -- "$T"' EXIT
mkdir -p "$T/guest"
command="$(sed -n 's|.*<Path>\(.*\)</Path>.*|\1|p' "$ROOT/guest/unattend.xml.template" | tr -d '\r')"
[[ "$command" == *'C:\StealthVM\guest\verify.ps1'* && "$command" != *$'\n'* ]] || { echo "setup error: first-boot command not found in the template"; exit 2; }
# the real param() block, then a marker instead of the checks
{
    tr -d '\r' <"$ROOT/guest/verify.ps1" | sed '/^\$ErrorActionPreference/,$d'
    printf '%s\n' 'if (-not $ResidueStrict -or -not $JsonOut) { exit 4 }' '[IO.File]::WriteAllText($JsonOut, "started"); exit 3'
} >"$T/guest/verify.ps1"
printf '@%s\r\n@exit /b %%ERRORLEVEL%%\r\n' "${command//'C:\StealthVM'/"$(cygpath -w "$T")"}" >"$T/first-boot.cmd"
MSYS2_ARG_CONV_EXCL='*' cmd.exe /d /c "$(cygpath -w "$T/first-boot.cmd")" </dev/null
rc=$?
if (( rc == 3 )) && [[ "$(cat "$T/firstboot-report.json" 2>/dev/null)" == started ]]; then
    echo "ok: the first-boot command starts its script and passes both options"
else
    echo "FAIL: the first-boot command did not start its script (rc=$rc): $command"
    result=1
fi
exit "$result"
