#!/usr/bin/env bash
# H3: 테스트가 실행하는 모듈은 host 를 바꾸는 명령에 닿을 수 없다.
#
# PATH 맨 앞에 host 를 바꾸는 명령의 미끼를 두고 테스트를 실행한다. 미끼는 불렸다는 기록만
# 남긴다. 하나라도 불리면 권한 있는 CI 에서는 실제 거버너, 커널 모듈, 서비스가 바뀌었을 것이다.
#
#   route    대역의 모듈이 여러 방법으로 명령을 불러도 미끼에 닿지 않고, 그 테스트는 실패한다
#   files    임시 디렉터리 밖의 파일을 고치는 호출은 거부된다
#   suites   거버너와 커널 모듈을 다루는 실제 테스트(05, 01·02)와 07 의 훅 테스트
#   denied   허용 목록을 쓸 수 없는 테스트의 deny_host_tools 와, 그것을 쓰는 테스트
set -uo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$ROOT" || exit 2
W="$(mktemp -d "${TMPDIR:-/tmp}/isolation.XXXXXX")" || exit 2
trap 'rm -rf -- "$W"' EXIT
passed=0 failed=0
is() {
    if eval "$2"; then printf 'ok   - %s\n' "$1"; passed=$((passed + 1)); return; fi
    printf 'FAIL - %s  (%s)\n' "$1" "$2"; failed=$((failed + 1))
    [[ ! -s "${3:-}" ]] || tail -n 8 "$3" | sed 's/^/       | /'
}

DANGEROUS=(cpupower modprobe rmmod insmod lsmod systemctl service mount umount mountpoint sysctl sudo virsh qemu-img
    update-grub grub-mkconfig grub2-mkconfig update-initramfs mkinitcpio dracut apt-get dnf pacman zypper usermod
    chown chgrp swtpm swtpm_setup ldconfig reboot)
mkdir "$W/decoy"
for name in "${DANGEROUS[@]}"; do
    printf '#!/bin/sh\necho "%s $*" >>"%s/reached"\n' "$name" "$W" >"$W/decoy/$name"
done
chmod +x "$W"/decoy/*
export PATH="$W/decoy:$PATH"
[[ "$(type -P cpupower)" == "$W/decoy/cpupower" ]] || { echo "setup error: the decoys are not first on PATH" >&2; exit 2; }
untouched() { [[ ! -e "$W/reached" ]]; }

# ── route ───────────────────────────────────────────────────
# sudo, flock, systemctl 은 sandbox.sh 가 항상 대역으로 바꾼다. 나머지는 모두 미등록이다.
unregistered=()
for name in "${DANGEROUS[@]}"; do
    case "$name" in sudo|systemctl) ;; *) unregistered+=("$name") ;; esac
done
cat >"$W/route.sh" <<SH
source "$ROOT/tests/sandbox.sh"
cat >"\$R/module.sh" <<'MODULE'
for name in ${unregistered[*]}; do
    "\$name" direct 2>/dev/null || true
    sudo "\$name" sudo 2>/dev/null || true
    sudo env LC_ALL=C "\$name" sudo-env 2>/dev/null || true
    env "\$name" env 2>/dev/null || true
    bash -c '"\$1" child || true' bash "\$name" 2>/dev/null
    (exec "\$name" exec) 2>/dev/null || true
    echo xargs | xargs "\$name" 2>/dev/null || true
    if command -v "\$name" >/dev/null; then echo "visible: \$name"; fi
done
systemctl restart libvirtd
sudo systemctl stop libvirtd
MODULE
run module.sh
cp "\$S/out" "$W/route.out"
grep -v '^sandbox' "\$S/log" >"$W/route.log"
sort -u "\$S/unregistered" >"$W/route.unregistered"
ok "the module ended"
finish
SH
bash "$W/route.sh" >"$W/route" 2>&1; rc=$?
is "no route from a sandboxed module reaches a command of the host" untouched "$W/reached"
is "... and none of them looks installed" '! grep -q "^visible" "$W/route.out"' "$W/route.out"
listed() { local name; for name in "${unregistered[@]}"; do grep -qx "$1$name $2" "$W/route.unregistered" || { echo "not recorded: $1$name"; return 1; }; done; }
is "every direct call, every call through sudo and every call in a child shell is recorded" \
    'listed "" direct && listed "sudo " sudo && listed "sudo env LC_ALL=C " sudo-env && listed "" child' "$W/route.unregistered"
is "a test that made such a call fails, even if the module hid the error" \
    '[[ $rc == 1 ]] && grep -q "FAIL - the module called something outside the sandbox" "$W/route"' "$W/route"
is "registered stubs still answer" 'grep -qx "systemctl restart libvirtd" "$W/route.log" && grep -qx "sudo systemctl stop libvirtd" "$W/route.log"' "$W/route.log"

# ── files ───────────────────────────────────────────────────
mkdir "$W/outside"; echo original >"$W/outside/file"
cat >"$W/files.sh" <<SH
source "$ROOT/tests/sandbox.sh"
cat >"\$R/module.sh" <<'MODULE'
out="$W/outside"; echo changed >own
for command in 'cp own \$out/file' 'mv own \$out/new' 'tee \$out/file' 'rm -f \$out/file' 'sed -i s/original/changed/ \$out/file' \\
    'touch \$out/new' 'mkdir \$out/new' 'dd if=own of=\$out/file' 'install -m 0644 own \$out/file' 'ln -s own \$out/new' \\
    'chmod 000 \$out/file' 'truncate -s 0 \$out/file' "cp own ../../\${out#"\${TMPDIR%/*/*}/"}/file"; do
    eval "set -- \$command"
    "\$@" </dev/null >/dev/null 2>&1 && echo "accepted: \$command"
    sudo "\$@" </dev/null >/dev/null 2>&1 && echo "accepted with sudo: \$command"
done
sudo cat "\$out/file" >/dev/null 2>&1 && echo "accepted with sudo: cat"
echo ok >"\$TMPDIR/scratch" && sed -i s/ok/fine/ "\$TMPDIR/scratch" && sed '/^x/d' "\$TMPDIR/scratch"
MODULE
run module.sh
cp "\$S/out" "$W/files.out"; sort -u "\$S/unregistered" >"$W/files.unregistered"
finish
SH
bash "$W/files.sh" >"$W/files" 2>&1; rc=$?
is "files outside the sandbox are not changed" \
    '[[ "$(cat "$W"/outside/file)" == original && "$(ls -A "$W/outside")" == file ]]' "$W/files.out"
is "... and the attempts are recorded" '[[ $rc == 1 && $(grep -c "^sudo " "$W/files.unregistered") -ge 12 && $(grep -vc "^sudo " "$W/files.unregistered") -ge 12 ]]' "$W/files.unregistered"
is "... and refused, also through a relative path" '! grep -q "^accepted" "$W/files.out"' "$W/files.out"
is "work inside the sandbox is not restricted" 'grep -qx fine "$W/files.out"' "$W/files.out"

# ── suites ──────────────────────────────────────────────────
suites=(check-performance-module check-iommu-setup check-deploy-hook-isolation) pids=()
for name in "${suites[@]}"; do bash "tests/$name.sh" >"$W/$name" 2>&1 & pids+=("$!"); done
n=0
for name in "${suites[@]}"; do
    wait "${pids[n]}"; rc=$?; n=$((n + 1))
    is "$name passes with the decoys on PATH" '[[ $rc == 0 ]]' "$W/$name"
done
is "... and never reaches one" untouched "$W/reached"

# ── denied ──────────────────────────────────────────────────
denied=()   # chown 과 chgrp 는 대역 안의 파일에도 쓰이고, 나머지 둘은 읽기만 한다
for name in "${DANGEROUS[@]}"; do
    case "$name" in sudo|lsmod|mountpoint|chown|chgrp) ;; *) denied+=("$name") ;; esac
done
cat >"$W/denied.sh" <<SH
set -Eeuo pipefail
source "$ROOT/tests/sandbox-tools.sh"
deny_host_tools "$W/denied"
mkdir "$W/own"; printf '#!/bin/sh\necho "own stub"\n' >"$W/own/swtpm"; chmod +x "$W/own/swtpm"
PATH="$W/own:\$PATH"
for name in ${denied[*]}; do
    "\$name" direct || true
    sudo "\$name" sudo || true
    sudo -n -u root LC_ALL=C "\$name" sudo-env || true
done
sudo -n true && sudo echo "sudo runs the rest"
if command -v driverctl; then echo "visible: driverctl"; fi
SH
env -u BASH_ENV bash "$W/denied.sh" >"$W/denied.out" 2>&1; rc=$?
is "deny_host_tools: neither a direct call nor sudo reaches a command of the host" '[[ $rc == 0 ]] && untouched' "$W/denied.out"
refused() { local name; for name in "${denied[@]}"; do
    [[ "$name" == swtpm || "$(grep -cxE "$name (direct|sudo|sudo-env)" "$W/denied/refused")" == 3 ]] || { echo "not refused: $name"; return 1; }; done; }
is "... each call is refused and recorded" refused "$W/denied/refused"
is "... a stub of the test comes first, sudo runs other commands, and a missing tool stays missing" \
    '[[ "$(grep -c "^own stub" "$W/denied.out")" == 3 ]] && grep -qx "sudo runs the rest" "$W/denied.out" && ! grep -q "^visible" "$W/denied.out"' "$W/denied.out"

# 이 테스트들은 모듈 08 이후도 실행한다. 여기서는 미끼에 닿는지만 보고, 결과는 각 테스트가 판정한다.
suites=() pids=()
for file in tests/*.sh; do
    if [[ "$file" != tests/sandbox-tools.sh && "$file" != "tests/${0##*/}" ]] && grep -q 'deny_host_tools "' "$file"; then
        name="${file##*/}"; suites+=("${name%.sh}"); bash "$file" >"$W/${name%.sh}" 2>&1 & pids+=("$!")
    fi
done
is "the tests that run modules without the allowlist use deny_host_tools" '(( ${#suites[@]} >= 11 ))'
n=0
for name in "${suites[@]}"; do
    wait "${pids[n]}"; rc=$?; n=$((n + 1))
    (( rc == 0 )) || printf 'info - %s ended with %d here: %s\n' "$name" "$rc" "$(tail -n 1 "$W/$name" | cut -c1-120)"
done
is "... and none of them reaches a command of the host" untouched "$W/reached"

printf 'check-test-isolation.sh: %d passed, %d failed\n' "$passed" "$failed"
(( failed == 0 )) || exit 1
