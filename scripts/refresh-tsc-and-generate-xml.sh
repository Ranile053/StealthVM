#!/usr/bin/env bash
# Refresh the TSC evidence record (module 16) immediately before generating
# domain XML (module 06). Module 06 accepts only a current-boot record younger
# than 24 hours; this wrapper keeps that freshness rule while avoiding a manual
# rerun after a reboot or expiry.
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"

if [[ "$(id -u)" -ne 0 ]]; then
    printf 'refresh-tsc-and-generate-xml: root 권한이 필요합니다 (sudo).\n' >&2
    exit 1
fi

cd -- "$ROOT"
printf '16: TSC 기록 갱신\n'
bash "${ROOT}/modules/16-timing-hardening.sh"
printf '06: 갱신된 TSC 기록으로 도메인 XML 생성\n'
bash "${ROOT}/modules/06-xml-generate.sh"
