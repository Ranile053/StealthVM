#!/usr/bin/env bash
# modules/40-edid-profile.sh
# StealthVM R23 B-1 — per-VM HDMI-dummy EDID display-profile generator.
#
# A physical HDMI dummy plug on a lab GPU supplies a base EDID; the GPU serial
# assigned to the VM seeds a deterministic, EDID-1.4/CTA-861-valid per-VM monitor
# identity so multiple headless passthrough VMs no longer share one display
# identity. The parse/rewrite/derive engine is scripts/edid/vm_edid_profile.py
# (stdlib-only, hermetic, unit-tested); this module owns host-side procurement
# (sysfs EDID discovery, GPU-serial sourcing, secret seed) and output wiring.
#
# OPT-IN: disabled by default (EDID_PROFILE_ENABLE=false). With the default the
# module is a no-op and changes nothing, so existing installs are unaffected.
#
# NOTE ON QEMU WIRING (verified against upstream qemu-11.0.3):
#   There is NO generic QEMU argument to inject an operator-supplied EDID binary
#   into a full VFIO GPU passthrough device. hw/vfio/display.c EDID support is
#   for *mdev vGPU* devices that expose a VFIO_REGION_SUBTYPE_GFX_EDID region,
#   and even then QEMU *generates* the EDID from xres/yres via
#   qemu_edid_generate() rather than loading a blob. A dummy plug's EDID is read
#   by the GPU over DDC/I2C and surfaced to the guest by the GPU itself. The
#   per-VM EDID produced here is therefore a HOST-SIDE consumer artifact (e.g.
#   kernel drm.edid_firmware / connector edid_override, a separate kernel
#   workstream). Module 06 records the artifact paths in domain metadata as a
#   reference pointer only; it injects no qemu:arg. See
#   docs/r23-edid-profile-generator.md.

set -Eeuo pipefail

STEALTHVM_ROOT="${STEALTHVM_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
# shellcheck source=../lib/common.sh
. "${STEALTHVM_ROOT}/lib/common.sh"

MODULE_NAME="40-edid-profile"
MODULE_TAG="[edid]"

# AR-16 discipline: human-readable diagnostics go to STDERR only. The resolve_*
# helpers echo their single DATA value to stdout (captured via command
# substitution); logs must never contaminate that capture.
log()  { printf '%s %s %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*" >&2; }
warn() { printf '%s %s WARN %s\n' "$(date +%H:%M:%S)" "${MODULE_TAG}" "$*" >&2; }
have() { command -v "$1" >/dev/null 2>&1; }

EDID_TOOL="${EDID_TOOL:-${STEALTHVM_ROOT}/scripts/edid/vm_edid_profile.py}"

# ---------------------------------------------------------------------------
# secret masking — a GPU serial / seed must NEVER reach logs or the manifest in
# plaintext. Everything human-visible is the sha256 prefix only.
# ---------------------------------------------------------------------------
edid_mask() {
    local secret="$1" h
    if have sha256sum; then
        h=$(printf '%s' "${secret}" | sha256sum | awk '{print $1}')
        printf 'sha256:%s' "${h:0:12}"
    elif have openssl; then
        h=$(printf '%s' "${secret}" | openssl dgst -sha256 2>/dev/null | awk '{print $NF}')
        printf 'sha256:%s' "${h:0:12}"
    elif have cksum; then
        # L2: last-resort deterministic provenance tag when no SHA-256 tool is
        # present. NOT cryptographic (CRC32), but a stable non-secret fingerprint
        # so logs/manifests can still correlate runs instead of collapsing to an
        # opaque "<masked>" that loses all provenance. The prefix makes the
        # weaker algorithm explicit.
        h=$(printf '%s' "${secret}" | cksum | awk '{print $1}')
        printf 'cksum:%s' "${h}"
    else
        printf '<masked>'
    fi
}

# ---------------------------------------------------------------------------
# python resolver — some hosts ship a non-functional python3 stub; probe it.
# ---------------------------------------------------------------------------
edid_resolve_python() {
    local cand
    for cand in python3 python; do
        if command -v "$cand" >/dev/null 2>&1 && "$cand" -I -c 'import sys' >/dev/null 2>&1; then
            printf '%s' "$cand"
            return 0
        fi
    done
    return 1
}

# ---------------------------------------------------------------------------
# base EDID resolution
#   1) EDID_BASE_FILE (explicit) wins.
#   2) else discover from a DRM HDMI connector sysfs edid node. A dummy plug
#      produces a NON-EMPTY edid file; a disconnected port produces a 0-byte
#      file, which we reject. EDID_DUMMY_CONNECTOR=auto scans card*-HDMI-A-*;
#      a specific value (e.g. card1-HDMI-A-1) targets one connector.
# Echoes the chosen path on stdout; fail-closed (die) if none usable.
# ---------------------------------------------------------------------------
edid_resolve_base() {
    local explicit="${EDID_BASE_FILE:-}"
    if [[ -n "${explicit}" ]]; then
        [[ -r "${explicit}" ]] || die "EDID_BASE_FILE 지정됨(${explicit}) 그러나 읽을 수 없음"
        [[ -s "${explicit}" ]] || die "EDID_BASE_FILE 가 비어 있음(0바이트): ${explicit}"
        printf '%s' "${explicit}"
        return 0
    fi

    local conn="${EDID_DUMMY_CONNECTOR:-auto}" node
    local -a candidates=()
    if [[ "${conn}" == "auto" ]]; then
        local g
        for g in /sys/class/drm/card*-HDMI-A-*/edid; do
            [[ -e "${g}" ]] && candidates+=("${g}")
        done
    else
        candidates+=("/sys/class/drm/${conn}/edid")
    fi

    (( ${#candidates[@]} > 0 )) || die "기저 EDID 소스 없음: EDID_BASE_FILE 미설정이고 /sys/class/drm/card*-HDMI-A-*/edid 후보 없음 (HDMI 더미 플러그 연결 및 커넥터 확인, 또는 EDID_BASE_FILE 지정)"

    for node in "${candidates[@]}"; do
        if [[ -r "${node}" && -s "${node}" ]]; then
            printf '%s' "${node}"
            return 0
        fi
    done
    die "기저 EDID 비어 있음/읽기 불가: 후보 [${candidates[*]}] 모두 0바이트이거나 접근 불가 (더미 플러그 미연결 추정) — fail-closed"
}

# ---------------------------------------------------------------------------
# GPU serial procurement (source priority + failure policy)
#   GPU_SERIAL_SOURCE = override | nvidia-smi | sysfs | auto(default)
#     override   : GPU_SERIAL_OVERRIDE (operator-provided, treated as secret)
#     nvidia-smi : nvidia-smi --query-gpu=serial --format=csv,noheader
#                  (consumer GeForce often returns empty/"N/A"/"[Not Supported]"
#                   — those are treated as unavailable, NOT a serial)
#     sysfs      : read GPU_SERIAL_SYSFS_PATH (no standard sysfs serial node for
#                  consumer GPUs, so an explicit path is required)
#     auto       : override -> nvidia-smi -> sysfs, first that yields a value
#   fail-closed if nothing yields a non-empty serial.
# Echoes the raw serial on stdout (captured into a 0600 temp file by the caller);
# logs expose only the masked digest.
# ---------------------------------------------------------------------------
edid_gpu_serial_from_nvidia_smi() {
    local out
    have nvidia-smi || return 1
    # M3: scope the query to the VM's assigned GPU (GPU_PCI) instead of blindly
    # taking GPU #0's serial. On a multi-GPU host the passthrough GPU is usually
    # vfio-bound and invisible to nvidia-smi, so an unscoped `head -n1` could
    # return the HOST GPU's serial -- the opposite of stealthvm.conf's intent
    # ("VM에 할당된 GPU 시리얼"). nvidia-smi --id accepts a PCI bus id. When
    # GPU_PCI is set the query is scoped; if it then yields nothing (the GPU is
    # vfio-bound / not an nvidia device) this returns 1 so the caller falls
    # through to sysfs/override rather than silently using the wrong GPU.
    # A failed query is no serial either: nvidia-smi prints its error ("No devices were
    # found") to stdout.
    if [[ -n "${GPU_PCI:-}" ]]; then
        out="$(nvidia-smi --id="${GPU_PCI}" --query-gpu=serial --format=csv,noheader 2>/dev/null)" || return 1
    else
        out="$(nvidia-smi --query-gpu=serial --format=csv,noheader 2>/dev/null)" || return 1
    fi
    out="${out%%$'\n'*}"
    out="${out#"${out%%[![:space:]]*}"}"   # ltrim
    out="${out%"${out##*[![:space:]]}"}"    # rtrim
    case "${out}" in
        ""|"N/A"|"[N/A]"|"[Not Supported]"|"Unknown Error") return 1 ;;
    esac
    printf '%s' "${out}"
}

edid_gpu_serial_from_sysfs() {
    local path="${GPU_SERIAL_SYSFS_PATH:-}" val
    [[ -n "${path}" && -r "${path}" ]] || return 1
    val="$(head -n1 "${path}" 2>/dev/null || true)"
    val="${val#"${val%%[![:space:]]*}"}"
    val="${val%"${val##*[![:space:]]}"}"
    [[ -n "${val}" ]] || return 1
    printf '%s' "${val}"
}

edid_resolve_gpu_serial() {
    local src="${GPU_SERIAL_SOURCE:-auto}" val=""
    case "${src}" in
        override)
            val="${GPU_SERIAL_OVERRIDE:-}"
            [[ -n "${val}" ]] || die "GPU_SERIAL_SOURCE=override 이지만 GPU_SERIAL_OVERRIDE 비어 있음"
            ;;
        nvidia-smi)
            val="$(edid_gpu_serial_from_nvidia_smi)" || die "GPU_SERIAL_SOURCE=nvidia-smi 조달 실패 (nvidia-smi 미설치/빈 시리얼/미지원) — GPU_SERIAL_OVERRIDE 사용 검토"
            ;;
        sysfs)
            val="$(edid_gpu_serial_from_sysfs)" || die "GPU_SERIAL_SOURCE=sysfs 조달 실패 (GPU_SERIAL_SYSFS_PATH 미설정/읽기 불가/빈 값)"
            ;;
        auto)
            if [[ -n "${GPU_SERIAL_OVERRIDE:-}" ]]; then
                val="${GPU_SERIAL_OVERRIDE}"
            elif val="$(edid_gpu_serial_from_nvidia_smi)"; then
                :
            elif val="$(edid_gpu_serial_from_sysfs)"; then
                :
            else
                die "GPU 시리얼 조달 실패(auto): override/nvidia-smi/sysfs 모두 값 없음 — GPU_SERIAL_OVERRIDE 지정 필요"
            fi
            ;;
        *)
            die "알 수 없는 GPU_SERIAL_SOURCE='${src}' (override|nvidia-smi|sysfs|auto)"
            ;;
    esac
    printf '%s' "${val}"
}

# resolved source LABEL for the manifest (no secret).
# M3: the label must reflect the source that ACTUALLY produced the serial, not
# merely which tool is installed. edid_resolve_gpu_serial runs inside a command
# substitution (subshell), so it cannot hand a variable back; instead the label
# re-walks the SAME auto priority with the SAME success predicate (a source
# "wins" only if it really yields a serial). Because edid_gpu_serial_from_nvidia_smi
# now returns non-zero when the GPU_PCI-scoped query is empty, auto correctly
# labels the run auto:sysfs when nvidia-smi cannot serve the assigned GPU.
edid_gpu_serial_source_label() {
    local src="${GPU_SERIAL_SOURCE:-auto}"
    if [[ "${src}" == "auto" ]]; then
        if [[ -n "${GPU_SERIAL_OVERRIDE:-}" ]]; then printf 'auto:override'
        elif edid_gpu_serial_from_nvidia_smi >/dev/null 2>&1; then printf 'auto:nvidia-smi'
        elif edid_gpu_serial_from_sysfs      >/dev/null 2>&1; then printf 'auto:sysfs'
        else printf 'auto:none'; fi
    else
        printf '%s' "${src}"
    fi
}

# ---------------------------------------------------------------------------
# secret seed: EDID_SEED_FILE > STEALTHVM_EDID_SEED > STEALTHVM_SEED. fail-closed.
# ---------------------------------------------------------------------------
edid_resolve_seed() {
    if [[ -n "${EDID_SEED_FILE:-}" ]]; then
        [[ -r "${EDID_SEED_FILE}" ]] || die "EDID_SEED_FILE 읽기 불가: ${EDID_SEED_FILE}"
        head -n1 "${EDID_SEED_FILE}"
        return 0
    fi
    if [[ -n "${STEALTHVM_EDID_SEED:-}" ]]; then printf '%s' "${STEALTHVM_EDID_SEED}"; return 0; fi
    if [[ -n "${STEALTHVM_SEED:-}" ]];      then printf '%s' "${STEALTHVM_SEED}";      return 0; fi
    die "비밀 시드 없음: EDID_SEED_FILE / STEALTHVM_EDID_SEED / STEALTHVM_SEED 중 하나 설정 필요"
}

# stable VM UUID for derivation (same source module 06 uses). fail-closed if
# empty — a random UUID would break determinism across runs.
edid_resolve_vm_uuid() {
    local u="${SMBIOS_SYS_UUID:-${VM_UUID:-}}"
    [[ -n "${u}" ]] || die "VM UUID 없음(SMBIOS_SYS_UUID/VM_UUID) — 결정적 파생 불가 (stealthvm.conf 의 SMBIOS_SYS_UUID 확인)"
    printf '%s' "${u}"
}

# filesystem-safe basename from VM_NAME.
edid_safe_vmname() {
    local n="${VM_NAME:-vm}"
    n="$(printf '%s' "${n}" | tr -c 'A-Za-z0-9._-' '_')"
    printf '%s' "${n:-vm}"
}

# ---------------------------------------------------------------------------
# full derive: resolve inputs, run the engine, verify outputs. The engine replaces
# the EDID and its manifest as a pair, and refuses if they belong to another VM.
# Echoes nothing; returns 0 on success, die on failure.
# ---------------------------------------------------------------------------
edid_run_derive() {
    local py base_edid serial seed vm_uuid vm_fname out_edid out_manifest src_label
    py="$(edid_resolve_python)" || die "동작하는 python3/python 인터프리터 없음"
    [[ -r "${EDID_TOOL}" ]] || die "EDID 엔진 없음: ${EDID_TOOL}"

    base_edid="$(edid_resolve_base)"
    serial="$(edid_resolve_gpu_serial)"
    seed="$(edid_resolve_seed)"
    vm_uuid="$(edid_resolve_vm_uuid)"
    vm_fname="$(edid_safe_vmname)"
    src_label="$(edid_gpu_serial_source_label)"

    [[ -n "${serial}" ]] || die "조달된 GPU 시리얼이 비어 있음"
    [[ -n "${seed}" ]]   || die "비밀 시드가 비어 있음"

    local out_dir="${EDID_OUTPUT_DIR:-/opt/stealthvm/edid}"
    install -d -m 0755 "${out_dir}" 2>/dev/null || die "출력 디렉터리 생성 실패: ${out_dir}"
    out_edid="${out_dir}/${vm_fname}.edid"
    out_manifest="${out_dir}/${vm_fname}.manifest.json"

    log "base EDID     : ${base_edid}"
    log "GPU serial    : $(edid_mask "${serial}") (source=${src_label})"
    log "seed          : $(edid_mask "${seed}")"
    log "VM            : ${VM_NAME:-<unset>} / ${vm_uuid}"
    log "output        : ${out_edid}"

    # The seed and the serial go to the engine in private files, not in its arguments, which any
    # user can see in the process list. The subshell's EXIT trap removes them however it ends (failed
    # write, die, signal) and leaves the traps of whoever sourced this file alone.
    (
        secrets="$(mktemp -d "${TMPDIR:-/tmp}/stealthvm-edid.XXXXXX")" || die "임시 폴더 생성 실패"
        trap 'rm -rf -- "${secrets}"' EXIT
        { printf '%s' "${seed}" > "${secrets}/seed" && printf '%s' "${serial}" > "${secrets}/serial"; } \
            || die "시드와 시리얼을 임시 파일에 쓰지 못함"
        "${py}" -I "${EDID_TOOL}" derive \
            --base-edid "${base_edid}" \
            --gpu-serial-file "${secrets}/serial" \
            --gpu-serial-source "${src_label}" \
            --vm-name "${VM_NAME:-vm}" \
            --vm-uuid "${vm_uuid}" \
            --seed-file "${secrets}/seed" \
            --out-edid "${out_edid}" \
            --out-manifest "${out_manifest}" \
            --edid-mode "${EDID_FILE_MODE:-0644}" \
            --manifest-mode "${EDID_MANIFEST_MODE:-0640}" \
            || die "EDID 파생 실패 (엔진 rc=$?) — 위 오류 확인"
    ) || exit 1

    [[ -s "${out_edid}" ]]     || die "출력 EDID 미생성: ${out_edid}"
    [[ -s "${out_manifest}" ]] || die "출력 매니페스트 미생성: ${out_manifest}"
    log "완료: ${out_edid} + ${out_manifest}"

    EDID_OUT_EDID="${out_edid}"
    EDID_OUT_MANIFEST="${out_manifest}"
}

edid_write_summary() {
    local summary="${STEALTHVM_RUN_DIR:-/var/lib/stealthvm/run}/${MODULE_NAME}.summary"
    if ! { install -d -m 0755 "$(dirname "${summary}")" && {
        printf 'module: %s\n' "${MODULE_NAME}"
        printf 'timestamp: %s\n' "$(date -Iseconds)"
        printf 'enabled: %s\n' "${EDID_PROFILE_ENABLE:-false}"
        printf 'vm_name: %s\n' "${VM_NAME:-<unset>}"
        printf 'out_edid: %s\n' "${EDID_OUT_EDID:-<none>}"
        printf 'out_manifest: %s\n' "${EDID_OUT_MANIFEST:-<none>}"
        printf 'gpu_serial_source: %s\n' "$(edid_gpu_serial_source_label)"
    } > "${summary}"; } 2>/dev/null; then
        warn "요약을 쓰지 못함: ${summary}"
        return 0
    fi
    log "summary at ${summary}"
}

main() {
    if [[ "${EDID_PROFILE_ENABLE:-false}" != "true" && "${EDID_PROFILE_ENABLE:-0}" != "1" ]]; then
        log "EDID_PROFILE_ENABLE 미설정(opt-in) — no-op (기존 동작 불변)"
        return 0
    fi
    edid_run_derive
    edid_write_summary
    log "done"
}

# LIB mode: export the helpers for tests/check-edid-profile.sh WITHOUT running
# main() or sourcing a config. Mirrors modules/18-iommu-acpi.sh.
if [[ "${STEALTHVM_LIB:-0}" == "1" ]]; then
    STEALTHVM_EDID_PROFILE_LIB=1
    export STEALTHVM_EDID_PROFILE_LIB
    export -f edid_mask edid_resolve_python edid_resolve_base \
              edid_gpu_serial_from_nvidia_smi edid_gpu_serial_from_sysfs \
              edid_resolve_gpu_serial edid_gpu_serial_source_label \
              edid_resolve_seed edid_resolve_vm_uuid edid_safe_vmname \
              edid_run_derive edid_write_summary
    return 0 2>/dev/null || exit 0
fi

# Standalone / install.sh path: load config (so direct `--module` invocation and
# a fresh shell both see VM_NAME / SMBIOS_SYS_UUID / EDID_* knobs), apply safe
# defaults (conf wins), then run.
load_config "${STEALTHVM_CONF:-${STEALTHVM_ROOT}/stealthvm.conf}"

: "${STEALTHVM_PREFIX:=/opt/stealthvm}"
: "${EDID_PROFILE_ENABLE:=false}"
: "${EDID_DUMMY_CONNECTOR:=auto}"
: "${GPU_SERIAL_SOURCE:=auto}"
: "${EDID_OUTPUT_DIR:=${STEALTHVM_PREFIX}/edid}"
: "${STEALTHVM_RUN_DIR:=/var/lib/stealthvm/run}"

log_module_start "${MODULE_NAME}" "per-VM HDMI-dummy EDID display-profile"
main "$@"
log_module_end "${MODULE_NAME}"

