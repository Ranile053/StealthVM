# scripts/acpi/spoof_acpi.sh -- ACPI OEM/battery spoof (AutoVirt R3 origin,
#                               StealthVM-native since R24 M9).
#
# This file defines spoof_acpi(); module 09 sources it. It was inherited from
# AutoVirt's modules/qemu.sh, which set ROOT_DIR / ROOT_ESC / OUT_DIR /
# LOG_FILE / CPU_VIRTUALIZATION / SUDO_USER / USER / QEMU_SRC as globals.
#
# R24 M9: the function is now SELF-CONTAINED -- it defaults every one of those
# previously-global inputs from StealthVM conventions at the top of its subshell
# (see the "StealthVM native integration" block below), so it runs under `set -u`
# without "unbound variable" aborts whether module 09 provides the globals or it
# is invoked standalone. The fmtr::* logging shims map to lib/common.sh log_*.
# The OEM-identity seed is deterministic (STEALTHVM_SEED model), not the old
# month-rotating seed. Cross-module OEM identity contract: see
# docs/research/AUTOVIRT-ACPI-ANALYSIS.md (single-authority note).
#
# Users upgrading from v2: replace the v2 spoof_acpi() block in
# modules/qemu.sh with the function below.  A sed-safe way to do this
# in a v2 tree:
#
#   # 1. Locate and delete the old function (from 'spoof_acpi() {' to
#   #    the matching '^}' at col 0 -- function closing brace is bash,
#   #    not nested).  Then paste the function below in its place.
#
# R3 additions summary:
#   - D1: aml_seed, _randomize_one between _apply_sentinels and
#         _compile_one.  Seed persisted in .spoof_acpi.state/aml_seed.
#   - D3: dma_sig_hex, lockstep sed patch of fw_cfg_dma_signature
#         initializer with the PIO signature patch.
#   - D4: STRIP_IASL gate, python3 preflight, _strip_iasl_banner
#         helper, _compile_one uses -vs -vr and strips bytes 28-35.
#   - D2: _spoof_acpi_r3_d2_payloads writes optional BGRT bitmap and
#         FPDT FBPT blobs (the ACPI tables themselves are emitted by
#         QEMU's own acpi_build(), not here).
#   - DSL file layout: .dsl.tmpl is the committed source; .dsl is a
#         build artifact.  gitignore flipped to patches/QEMU/*.dsl.

# ── fmtr::* logging shims (R24 integration fix) ─────────────────────────────
# AutoVirt's spoof_acpi() calls fmtr::info / fmtr::warn / fmtr::error, which do
# not exist anywhere in the StealthVM tree.  Map them to lib/common.sh's log_*
# (the diagnostics sink module 09 sources BEFORE this file).  Guarded with
# `declare -F` so a real fmtr:: namespace, if ever provided upstream, is not
# overridden; falls back to a plain stderr printer when log_* is unavailable
# (e.g. this file sourced standalone, without lib/common.sh).
if ! declare -F 'fmtr::info' >/dev/null 2>&1; then
  if declare -F log_info >/dev/null 2>&1; then
    fmtr::info()  { log_info  "$@"; }
    fmtr::warn()  { log_warn  "$@"; }
    fmtr::error() { log_err   "$@"; }
  else
    fmtr::info()  { printf '[INFO]  %s\n' "$*" >&2; }
    fmtr::warn()  { printf '[WARN]  %s\n' "$*" >&2; }
    fmtr::error() { printf '[ERROR] %s\n' "$*" >&2; }
  fi
fi

spoof_acpi() {
  # AutoVirt R3 ACPI spoof.  See file header for the delta over v2.
  (
    set -euo pipefail
    # D3: bash ignores the `set -e` above when the caller tests this call
    # (`spoof_acpi || ...`, `if spoof_acpi`). The steps that patch the sources and
    # produce the tables therefore `exit 1` themselves. Do not move that to their
    # call sites: `_compile_one ... || exit 1` turns `set -e` off inside the helper.

    # ── StealthVM native integration (R24 M9) ────────────────────────────────
    # spoof_acpi() was inherited verbatim from AutoVirt's modules/qemu.sh and
    # relied on globals that the AutoVirt caller (module 09) set: ROOT_DIR,
    # OUT_DIR, QEMU_SRC, LOG_FILE, ROOT_ESC, SUDO_USER, USER, CPU_VIRTUALIZATION.
    # In the StealthVM tree those may be unset, and this subshell runs under
    # `set -u`, so a bare ${ROOT_DIR}/${OUT_DIR}/${LOG_FILE}/${ROOT_ESC}/${USER}
    # reference would abort with "unbound variable". Establish every previously
    # global input here from StealthVM conventions (explicit + overridable), so
    # the function is self-contained whether sourced by module 09 or run
    # standalone. A caller that already exports these wins (:= only fills gaps).
    : "${STEALTHVM_ROOT:=$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/../.." 2>/dev/null && pwd || printf '.')}"
    : "${ROOT_DIR:=${STEALTHVM_ROOT}}"       # repo root (scripts/acpi/, model_oem_pool.txt)
    : "${STEALTHVM_PREFIX:=/opt/stealthvm}"
    : "${OUT_DIR:=${SPOOF_ACPI_OUT_DIR:-${STEALTHVM_PREFIX}/acpi-spoof}}"
    : "${QEMU_SRC:=.}"                       # QEMU source tree (module 09 exports it)
    : "${LOG_FILE:=/dev/stderr}"            # diagnostics sink (bare $LOG_FILE used below)
    : "${ROOT_ESC:=}"                        # privilege prefix (e.g. "sudo"); empty = none
    : "${SUDO_USER:=${USER:-root}}"
    : "${USER:=${SUDO_USER:-root}}"
    # CPU virtualization vendor (svm=AMD / vmx=Intel): selects the OEM pool and
    # Creator ID. Derive from the host when the caller did not set it.
    if [[ -z "${CPU_VIRTUALIZATION:-}" ]]; then
        if   grep -qw svm /proc/cpuinfo 2>/dev/null; then CPU_VIRTUALIZATION=svm
        elif grep -qw vmx /proc/cpuinfo 2>/dev/null; then CPU_VIRTUALIZATION=vmx
        else CPU_VIRTUALIZATION=""; fi
    fi

    # ---------------- arg parsing ----------------
    local DRY_RUN=${SPOOF_ACPI_DRY_RUN:-0}
    local FORCE=${SPOOF_ACPI_FORCE:-0}
    # R3-D4: iasl banner strip (default on).  Diagnostics use --no-strip-iasl
    # or AUTOVIRT_STRIP_IASL=0 to inspect raw iasl output; those .aml
    # files will carry iasl's hardcoded CreatorID/CreatorRev and are
    # NOT safe to ship.
    local STRIP_IASL=${AUTOVIRT_STRIP_IASL:-1}
    while (( $# )); do
      case "$1" in
        --dry-run)       DRY_RUN=1 ;;
        --force)         FORCE=1 ;;
        --no-strip-iasl) STRIP_IASL=0 ;;
        --)              shift; break ;;
        *) fmtr::error "spoof_acpi: unknown arg '$1'"; exit 2 ;;
      esac
      shift
    done
    _run_sed_i() {
      local f=$1; shift
      if (( DRY_RUN )); then
        fmtr::info "[dry-run] sed -i on $f : $*"
      else
        LC_ALL=C sed -i "$@" "$f" || {
          fmtr::error "spoof_acpi: sed failed on '$f'"; exit 1
        }
      fi
    }

    # ---------------- preconditions ----------------
    if command -v systemd-detect-virt >/dev/null 2>&1 \
       && systemd-detect-virt --quiet; then
      fmtr::error "spoof_acpi: refusing to run inside a VM -- would re-bake guest OEMID"
      exit 1
    fi
    command -v iasl >/dev/null 2>&1 || {
      fmtr::error "spoof_acpi: 'iasl' (acpica-tools; Arch: acpica) not found"
      exit 1
    }
    command -v xxd  >/dev/null 2>&1 || {
      fmtr::error "spoof_acpi: 'xxd' (xxd/vim-common; Arch: tinyxxd or vim) not found -- NUL-safe FACP read needs it"
      exit 1
    }
    # R3-D4: python3 required for banner strip (and D1 randomizer,
    # which is skipped non-fatally if the script is absent).
    if (( STRIP_IASL )) && ! command -v python3 >/dev/null 2>&1; then
      fmtr::error "spoof_acpi: AUTOVIRT_STRIP_IASL=1 but 'python3' not found"
      fmtr::error "  install python3 (>=3.6) or run with AUTOVIRT_STRIP_IASL=0"
      exit 1
    fi

    if command -v findmnt >/dev/null 2>&1; then
      local src_fs
      src_fs=$(findmnt -n -o FSTYPE --target /sys/firmware/acpi/tables 2>/dev/null || true)
      if [[ -n "$src_fs" && "$src_fs" != "sysfs" ]]; then
        fmtr::error "spoof_acpi: /sys/firmware/acpi/tables is backed by '$src_fs' (not sysfs); refusing"
        exit 1
      fi
    fi

    local t=/sys/firmware/acpi/tables/FACP
    local h=include/hw/acpi/aml-build.h
    local c=hw/acpi/aml-build.c
    local fwcfg_c=hw/nvram/fw_cfg.c
    # R3: these are the GENERATED .dsl paths; the committed sources
    # live at ${batt_dsl}.tmpl and ${dev_dsl}.tmpl.
    # R24 integration fix: the DSL templates are staged by module 09
    # (apply_stealthvm_acpi) into the QEMU working source tree at
    # "$qemu_src/patches/QEMU/", NOT under the repo root.  Key them off
    # QEMU_SRC (same base the state dir below already uses), which module 09
    # exports as the QEMU source tree; falls back to cwd (".") when unset.
    local batt_dsl="${QEMU_SRC:-.}/patches/QEMU/fake_battery.dsl"
    local dev_dsl="${QEMU_SRC:-.}/patches/QEMU/spoofed_devices.dsl"
    local state_dir="${QEMU_SRC:-.}/.spoof_acpi.state"
    local stamp="${state_dir}/stamp"
    local pool_file="${ROOT_DIR}/model_oem_pool.txt"
    [[ -f "$pool_file" ]] || pool_file="${ROOT_DIR}/model_oem_pool.txt.example"

    [[ -f "$h" && -f "$c" ]] || {
      fmtr::error "spoof_acpi: expected '$h' and '$c' in QEMU tree (cwd=$(pwd))"
      exit 1
    }

    # ---------------- helpers ----------------
    _sed_rhs_escape() {
      local s=$1
      s=${s//\\/\\\\}
      s=${s//|/\\|}
      s=${s//&/\\&}
      s=${s//\"/\\\"}
      s=${s//$'\n'/\\n}
      printf '%s' "$s"
    }

    _facp_hex() {
      local off=$1 len=$2 out=''
      if [[ -r "$t" ]]; then
        out=$(LC_ALL=C xxd -p -c 999 -s "$off" -l "$len" "$t" 2>/dev/null || true)
      elif [[ -n "${ROOT_ESC:-}" ]]; then
        out=$($ROOT_ESC bash -c "LC_ALL=C xxd -p -c 999 -s '$off' -l '$len' '$t'" 2>/dev/null || true)
      fi
      out=${out//[[:space:]]/}
      if (( ${#out} != 2 * len )); then
        printf '%s' ''
      else
        printf '%s' "$out"
      fi
    }

    _hex_to_padded_ascii() {
      local hex=$1 w=$2 out='' i byte c
      for (( i=0; i<${#hex}; i+=2 )); do
        byte=${hex:i:2}
        if [[ "$byte" == "00" ]]; then out+=' '; continue; fi
        c=$(printf "\\x${byte}")
        case "$c" in
          [[:print:]]) out+="$c" ;;
          *)           out+=' ' ;;
        esac
      done
      printf '%-*.*s' "$w" "$w" "$out"
    }

    # R3-D4: strip iasl compiler fingerprints from a compiled .aml.
    # Idempotent: a second call with the same args yields the same
    # bytes (no field change, same recomputed checksum).
    _strip_iasl_banner() {
      local aml=$1 cid=$2 crev=$3
      if (( ! STRIP_IASL )); then
        fmtr::info "spoof_acpi: AUTOVIRT_STRIP_IASL=0, skipping banner strip on $(basename -- "$aml")"
        return 0
      fi
      if (( DRY_RUN )); then
        fmtr::info "[dry-run] strip_iasl_banner $(basename -- "$aml") cid='${cid}' crev='${crev}'"
        return 0
      fi
      [[ -f "$aml" ]] || {
        fmtr::error "strip_iasl_banner: '$aml' missing"; return 1;
      }
      local helper="${ROOT_DIR}/scripts/acpi/strip_iasl_banner.py"
      [[ -f "$helper" ]] || {
        fmtr::error "strip_iasl_banner: helper '$helper' missing"; return 1;
      }
      # python3 -I isolates from PYTHON* env vars and site-packages so
      # a hostile import cannot hijack the helper.
      if ! python3 -I "$helper" "$aml" \
             --creator-id "$cid" \
             --creator-rev "$crev" \
             --verbose >>"$LOG_FILE" 2>&1; then
        fmtr::error "strip_iasl_banner: helper failed on '$aml' -- see $LOG_FILE"
        return 1
      fi
      fmtr::info "spoof_acpi: stripped iasl banner from $(basename -- "$aml")"
    }

    # ---------------- self-heal R1 marker ----------------
    if (( ! DRY_RUN )); then
      LC_ALL=C sed -i '/^\/\* spoof_acpi applied \*\/$/d' "$h" || true
    fi

    # ---------------- host FACP read ----------------
    local oem_id='' oem_tbl='' oem_rev_hex='' creator_rev_hex='' pm_profile=0
    local hex_id='' hex_tbl='' hex_rev='' hex_crev='' raw_prof_hex=''
    local can_read_facp=0
    if [[ -r "$t" ]]; then can_read_facp=1
    elif [[ -n "${ROOT_ESC:-}" ]] && $ROOT_ESC test -r "$t"; then can_read_facp=1
    fi

    if (( can_read_facp )); then
      hex_id=$(  _facp_hex 10 6 || true)
      hex_tbl=$( _facp_hex 16 8 || true)
      hex_rev=$( _facp_hex 24 4 || true)
      hex_crev=$(_facp_hex 32 4 || true)
      raw_prof_hex=$(_facp_hex 45 1 || true)
      if [[ -n "$hex_id" && -n "$hex_tbl" ]]; then
        oem_id=$( _hex_to_padded_ascii "$hex_id"  6)
        oem_tbl=$(_hex_to_padded_ascii "$hex_tbl" 8)
        if [[ ${#oem_id} -ne 6 || ${#oem_tbl} -ne 8 ]]; then
          fmtr::warn "spoof_acpi: FACP OEMID/TableID bad length (${#oem_id}/${#oem_tbl}) -- using fallback pool"
          oem_id=''; oem_tbl=''
        fi
      fi
      [[ -n "$hex_rev"  ]] && oem_rev_hex="$hex_rev"
      [[ -n "$hex_crev" ]] && creator_rev_hex="$hex_crev"
      [[ -n "$raw_prof_hex" ]] && pm_profile=$(( 16#$raw_prof_hex ))
      [[ "$pm_profile" =~ ^[0-9]+$ ]] || pm_profile=0
    else
      fmtr::warn "spoof_acpi: no FACP access (SecureBoot / permissions?) -- using fallback pool"
    fi

    # R3-D3: compute 8-byte DMA signature hex from host OEMID[0..3]
    # + OEMTableID[0..3].  Left empty when FACP read failed OR the
    # OEMID/OEMTableID length validation zeroed the ASCII values; in
    # that case the DMA init stays stock "QEMU CFG".
    local dma_sig_hex=''
    if [[ -n "$hex_id" && -n "$hex_tbl" && -n "$oem_id" && -n "$oem_tbl" ]]; then
      dma_sig_hex="${hex_id:0:8}${hex_tbl:0:8}"
      dma_sig_hex=$(printf '%s' "$dma_sig_hex" | LC_ALL=C tr 'a-f' 'A-F')
    fi

    # ---------------- deterministic OEM-identity seed (R24 M9) ----------------
    # The pre-fix seed mixed in `date -u +%Y%m`, so the ACPI OEM identity
    # silently ROTATED at every UTC month boundary -- nondeterministic, and at
    # odds with acpi-native-diff.py (which keys off a stable signature) and with
    # the rest of the project's STEALTHVM_SEED model. Unify on STEALTHVM_SEED when
    # present; otherwise fall back to a host-stable (machine-id + hostname) seed
    # with NO time component, so repeated builds on the same host (or with the
    # same STEALTHVM_SEED) are byte-identical. Rotate deliberately by changing
    # STEALTHVM_SEED, not by waiting for a calendar month to tick over.
    local seed_src seed_hex
    if [[ -n "${STEALTHVM_SEED:-}" ]]; then
        seed_src="stealthvm-acpi-oem:${STEALTHVM_SEED}"
    else
        seed_src="stealthvm-acpi-oem:$(cat /etc/machine-id 2>/dev/null || echo unknown):$(hostname 2>/dev/null || echo host)"
    fi
    seed_hex=$(printf '%s' "$seed_src" | sha256sum | awk '{print $1}')
    _next_rand() {
      local s="$seed_hex"
      seed_hex=$(printf '%s' "$s" | sha256sum | awk '{print $1}')
      printf '%d' $(( 0x${s:0:8} % $1 ))
    }
    _shuffle_array() {
      local -n arr=$1
      local n=${#arr[@]} i j tmp
      for ((i=n-1; i>0; i--)); do
        j=$(_next_rand $((i+1)))
        tmp="${arr[i]}"; arr[i]="${arr[j]}"; arr[j]="$tmp"
      done
    }

    # ---------------- CPU-vendor-skewed fallback OEM pool ----------------
    local -a oem_triples_intel=(
      "DELL  |0CF5A61 |DELL  "   "LENOVO|TP-T480 |LENOVO"   "HPQOEM|SLIC-CPC|HP    "
      "ASUS  |S5401IA |ASUS  "   "ACRSYS|ACRPRDCT|ACER  "   "SECCSD|SNBOOK  |SAMSUN"
      "MSI_NB|MS-7D25 |MICRO-"   "GBT   |B550AORU|GBYTE "
    )
    local -a oem_triples_amd=(
      "GBT   |B550AORU|GBYTE "   "MSI_NB|MS-7D25 |MICRO-"   "ASUS  |X570TUF |ASUS  "
      "ACRSYS|ACRPRDCT|ACER  "   "DELL  |G5-5505 |DELL  "   "LENOVO|LEGION5 |LENOVO"
      "HPQOEM|OMENSLIC|HP    "   "SECCSD|SNBOOK  |SAMSUN"
    )
    local -a fb_pool
    case "${CPU_VIRTUALIZATION:-}" in
      svm) fb_pool=("${oem_triples_amd[@]}")   ;;
      *)   fb_pool=("${oem_triples_intel[@]}") ;;
    esac
    _shuffle_array fb_pool

    if [[ -z "$oem_id" || -z "$oem_tbl" ]]; then
      fmtr::warn "spoof_acpi: using randomized shipping-OEM fallback (FACP unreadable)"
      IFS='|' read -r oem_id oem_tbl _fb_cre <<< "${fb_pool[0]}"
      oem_id=$( printf '%-6.6s' "$oem_id")
      oem_tbl=$(printf '%-8.8s' "$oem_tbl")
    fi

    # ---------------- Creator ID ----------------
    local creator_id
    case "${CPU_VIRTUALIZATION:-}" in
      vmx) creator_id="INTL" ;;
      svm) creator_id="AMD " ;;
      *)   creator_id="INTL" ;;
    esac

    # ---------------- OEM Rev / Creator Rev ----------------
    local oem_rev_c cre_rev_c
    if [[ -n "$oem_rev_hex" ]]; then
      local b0=${oem_rev_hex:0:2} b1=${oem_rev_hex:2:2} b2=${oem_rev_hex:4:2} b3=${oem_rev_hex:6:2}
      oem_rev_c="0x${b3}${b2}${b1}${b0}"
    else
      local y=$(( 2022 + $(_next_rand 4) ))
      local m=$(( 1 + $(_next_rand 12) ))
      local d=$(( 1 + $(_next_rand 28) ))
      oem_rev_c=$(printf '0x%04d%02d%02d' "$y" "$m" "$d")
    fi
    if [[ -n "$creator_rev_hex" ]]; then
      local c0=${creator_rev_hex:0:2} c1=${creator_rev_hex:2:2} c2=${creator_rev_hex:4:2} c3=${creator_rev_hex:6:2}
      cre_rev_c="0x${c3}${c2}${c1}${c0}"
    else
      cre_rev_c=$(printf '0x%08X' $(( (oem_rev_c ^ 0x01000001) + 0x00010000 )))
    fi
    if [[ "$oem_rev_c" == "$cre_rev_c" ]]; then
      cre_rev_c=$(printf '0x%08X' $(( oem_rev_c + 1 )))
    fi

    # ---------------- R3-D1: AML randomization seed ----------------
    # Per-build seed persisted in .spoof_acpi.state/aml_seed so rebuilds
    # with the same seed are byte-identical.  Rotate by deleting that
    # file or exporting SPOOF_ACPI_AML_SEED=<8 hex>.
    # AR-59: the state dir is a PERMANENT artifact, so create it only on the
    # real path -- a dry-run must make zero permanent changes.  It is needed
    # just before the seed is persisted below (itself dry-run-gated); reads
    # of $aml_seed_file tolerate a missing dir (the -r test simply fails).
    if (( ! DRY_RUN )); then
      mkdir -p "$state_dir"
    fi
    local aml_seed_file="${state_dir}/aml_seed"
    local aml_seed=''
    if [[ -n "${SPOOF_ACPI_AML_SEED:-}" ]]; then
      aml_seed=$(printf '%s' "${SPOOF_ACPI_AML_SEED}" | LC_ALL=C tr 'A-F' 'a-f')
    elif [[ -r "$aml_seed_file" ]]; then
      aml_seed=$(LC_ALL=C tr -cd '0-9a-f' <"$aml_seed_file" | head -c 8)
    fi
    if [[ ${#aml_seed} -ne 8 ]]; then
      if command -v openssl >/dev/null 2>&1; then
        aml_seed=$(openssl rand -hex 4)
      else
        aml_seed=$(printf '%08x' $(( RANDOM * 65537 + RANDOM )))
      fi
    fi
    # D4: the seed is persisted after the iasl step, once both tables compiled.
    # The same seed fails the same way every time, so a failing one that an earlier
    # run persisted is dropped; the next run then picks a new one.
    _drop_failed_seed() {
      [[ -f "$aml_seed_file" && "$(<"$aml_seed_file")" == "$aml_seed" ]] || return 0
      rm -f -- "$aml_seed_file"
      fmtr::warn "spoof_acpi: dropped persisted AML seed ${aml_seed} (SPOOF_ACPI_AML_SEED=${aml_seed} retries it)"
    }

    # ---------------- per-sub-patch fingerprint ----------------
    declare -A FP=(
      [oem_id]="$oem_id"
      [oem_tbl]="$oem_tbl"
      [oem_rev]="$oem_rev_c"
      [creator_id]="$creator_id"
      [creator_rev]="$cre_rev_c"
      [cpu_virt]="${CPU_VIRTUALIZATION:-}"
      [pm_profile]="$pm_profile"
      [pio_sig]="${hex_id:-none}"
      [dma_sig]="${dma_sig_hex:-none}"
      [strip_iasl]="${STRIP_IASL}"
      [aml_seed]="$aml_seed"
    )
    declare -A OLD=()
    if [[ -f "$stamp" && $FORCE -eq 0 ]]; then
      local k v
      while IFS='=' read -r k v; do
        [[ -z "$k" || "$k" == \#* ]] && continue
        OLD["$k"]="$v"
      done <"$stamp"
    fi
    _changed() {
      local k=$1
      (( FORCE )) && return 0
      [[ -z "${OLD[$k]+x}" ]] && return 0
      [[ "${OLD[$k]}" != "${FP[$k]}" ]]
    }

    # ---------------- backups ----------------
    if (( ! DRY_RUN )); then
      # The stamp describes a finished run. Without this, a run that patches the
      # sources and then fails would leave the older stamp vouching for them.
      rm -f -- "$stamp"
      [[ -f "${h}.autovirt.orig"       ]] || cp "$h"       "${h}.autovirt.orig"
      [[ -f "${c}.autovirt.orig"       ]] || cp "$c"       "${c}.autovirt.orig"
      [[ -f "$fwcfg_c" && ! -f "${fwcfg_c}.autovirt.orig" ]] && cp "$fwcfg_c" "${fwcfg_c}.autovirt.orig"
    fi

    # ---------------- C/H sub-patches ----------------
    local esc6 esc8 esc_cid
    esc6=$(_sed_rhs_escape "$oem_id")
    esc8=$(_sed_rhs_escape "$oem_tbl")
    esc_cid=$(_sed_rhs_escape "$creator_id")

    if _changed oem_id; then
      _run_sed_i "$h" -E \
        "s|^(#define[[:space:]]+ACPI_BUILD_APPNAME6[[:space:]]+)\"[^\"]*\"|\\1\"${esc6}\"|"
    fi
    if _changed oem_tbl; then
      _run_sed_i "$h" -E \
        "s|^(#define[[:space:]]+ACPI_BUILD_APPNAME8[[:space:]]+)\"[^\"]*\"|\\1\"${esc8}\"|"
    fi
    if _changed creator_id || _changed cpu_virt; then
      _run_sed_i "$h" -E \
        "s|^(#define[[:space:]]+ACPI_BUILD_CREATOR_ID[[:space:]]+)\"[^\"]*\"|\\1\"${esc_cid}\"|"
    fi

    # These patterns use `|` for alternation, so it cannot also be the delimiter.
    if _changed oem_rev; then
      _run_sed_i "$c" -E \
        "s#^(uint32_t[[:space:]]+acpi_build_oem_rev)[[:space:]]*(;|=[[:space:]]*(0|0x[0-9A-Fa-f]+)[[:space:]]*;)#\\1 = ${oem_rev_c};#"
    fi
    if _changed creator_rev; then
      _run_sed_i "$c" -E \
        "s#^(uint32_t[[:space:]]+acpi_build_creator_rev)[[:space:]]*(;|=[[:space:]]*(0|0x[0-9A-Fa-f]+)[[:space:]]*;)#\\1 = ${cre_rev_c};#"
    fi

    if _changed pm_profile; then
      if (( pm_profile == 2 )); then
        fmtr::warn "Host FADT: Preferred_PM_Profile is 2 (Mobile) -- flipping QEMU build"
        _run_sed_i "$c" -E \
          "s#(build_append_int_noprefix\\([[:space:]]*[A-Za-z_][A-Za-z0-9_]*[[:space:]]*,[[:space:]]*)[12]([[:space:]]*/\\*[[:space:]]*(Desktop|Mobile)[[:space:]]*\\*/[[:space:]]*,[[:space:]]*1[[:space:]]*\\)[[:space:]]*;)#\\12 /* Mobile */, 1);#"
      else
        _run_sed_i "$c" -E \
          "s#(build_append_int_noprefix\\([[:space:]]*[A-Za-z_][A-Za-z0-9_]*[[:space:]]*,[[:space:]]*)[12]([[:space:]]*/\\*[[:space:]]*(Desktop|Mobile)[[:space:]]*\\*/[[:space:]]*,[[:space:]]*1[[:space:]]*\\)[[:space:]]*;)#\\11 /* Desktop */, 1);#"
      fi
    fi

    # v2: fw_cfg_pio_signature initializer.
    if [[ -f "$fwcfg_c" && -n "$hex_id" ]] && _changed pio_sig; then
      local s0=${hex_id:0:2} s1=${hex_id:2:2} s2=${hex_id:4:2} s3=${hex_id:6:2}
      local sig_bytes="{ 0x${s0}, 0x${s1}, 0x${s2}, 0x${s3} }"
      _run_sed_i "$fwcfg_c" -E \
        "s|(static uint8_t fw_cfg_pio_signature\\[4\\][[:space:]]*=[[:space:]]*)\\{[^}]*\\}[[:space:]]*;|\\1${sig_bytes};|"
    fi

    # R3-D3: fw_cfg_dma_signature initializer in lockstep with PIO.
    # The regex matches three initializer forms (R3 alias, direct
    # macro, prior hex-patched form) so re-runs are idempotent and
    # upgrading a previously-stock build is seamless.
    if [[ -f "$fwcfg_c" && -n "$dma_sig_hex" ]] && _changed dma_sig; then
      local dma_sig_c="0x${dma_sig_hex}ULL"
      _run_sed_i "$fwcfg_c" -E \
        "s#(static[[:space:]]+uint64_t[[:space:]]+fw_cfg_dma_signature[[:space:]]*=[[:space:]]*)(FW_CFG_DMA_SIGNATURE_DEFAULT|FW_CFG_DMA_SIGNATURE|0x[0-9A-Fa-f]+[ULul]*)([[:space:]]*;)#\\1${dma_sig_c}\\3#"
    fi

    # ---------------- model/OEM pool + nameplate randomization ----------------
    local -a batt_pool=()
    if [[ -r "$pool_file" ]]; then
      local line
      while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -z "$line" || "$line" == \#* ]] && continue
        batt_pool+=("$line")
      done < "$pool_file"
    fi
    if [[ ${#batt_pool[@]} -eq 0 ]]; then
      fmtr::warn "spoof_acpi: model_oem_pool.txt missing/empty -- using minimal built-in"
      batt_pool=(
        "DELL XPS15|SMP|11400"    "LENOVO T480|SMP|11400"   "HP PAVILION|LGC|11550"
        "ASUS S5401|LGC|15400"    "MSI MS-7D25|SIM|11400"   "GBT A520|SIM|7700"
      )
    fi
    _shuffle_array batt_pool
    local pick_model pick_oem pick_dvolt
    IFS='|' read -r pick_model pick_oem pick_dvolt <<< "${batt_pool[0]}"

    # Operator-supplied battery profile (decimal mWh/mV/mW). An unset field
    # keeps the pool/random value above. BATT_SERIAL is deliberately not read:
    # the serial is always generated fresh below.
    _batt_u32() {
      local name="$1" val="$2" n
      [[ "$val" =~ ^[0-9]+$ ]] \
        || { fmtr::error "spoof_acpi: $name='$val' must be a decimal integer"; exit 2; }
      n=$((10#$val))
      (( n <= 4294967295 )) \
        || { fmtr::error "spoof_acpi: $name=$val exceeds 32-bit"; exit 2; }
      printf '%s' "$n"
    }
    if [[ -n "${BATT_MODEL:-}" ]]; then pick_model="$BATT_MODEL"; fi
    if [[ -n "${BATT_OEM:-}" ]]; then pick_oem="$BATT_OEM"; fi
    if [[ -n "${BATT_DVOLT_MV:-}" ]]; then
      pick_dvolt=$(_batt_u32 BATT_DVOLT_MV "$BATT_DVOLT_MV")
    fi

    local pick_design pick_lfc pick_cycles pick_warn pick_low
    pick_design=$(( 38000 + $(_next_rand 54001) ))
    if [[ -n "${BATT_DESIGN_MWH:-}" ]]; then
      pick_design=$(_batt_u32 BATT_DESIGN_MWH "$BATT_DESIGN_MWH")
    fi
    local r1 r2 r
    r1=$(_next_rand 20); r2=$(_next_rand 20)
    r=$(( 78 + (r1 + r2) / 2 ))
    pick_lfc=$(( (pick_design * r) / 100 ))
    pick_cycles=$(( 45 + $(_next_rand 376) ))
    pick_warn=$((  (pick_design + 5) / 10 ))
    pick_low=$((   (pick_design + 10) / 20 ))

    local base_d=$(( pick_design / 8 )) base_c=$(( pick_design / 3 ))
    local jd=$(( $(_next_rand 31) - 15 )) jc=$(( $(_next_rand 31) - 15 ))
    local pick_rate_d=$(( base_d + (base_d * jd) / 100 ))
    local pick_rate_c=$(( base_c + (base_c * jc) / 100 ))
    local pick_volt_d=$(( pick_dvolt - (pick_dvolt * (3 + $(_next_rand 3))) / 100 ))
    local pick_volt_c=$(( pick_dvolt + (pick_dvolt * (2 + $(_next_rand 3))) / 100 ))
    local pick_start_rmc=$(( (pick_lfc * (35 + $(_next_rand 51))) / 100 ))

    if [[ -n "${BATT_LFC_MWH:-}" ]]; then
      pick_lfc=$(_batt_u32 BATT_LFC_MWH "$BATT_LFC_MWH")
    fi
    if [[ -n "${BATT_CYCLES:-}" ]]; then
      pick_cycles=$(_batt_u32 BATT_CYCLES "$BATT_CYCLES")
    fi
    if [[ -n "${BATT_RATE_D_MW:-}" ]]; then
      pick_rate_d=$(_batt_u32 BATT_RATE_D_MW "$BATT_RATE_D_MW")
    fi
    if [[ -n "${BATT_VOLT_D_MV:-}" ]]; then
      pick_volt_d=$(_batt_u32 BATT_VOLT_D_MV "$BATT_VOLT_D_MV")
    fi
    if [[ -n "${BATT_RATE_C_MW:-}" ]]; then
      pick_rate_c=$(_batt_u32 BATT_RATE_C_MW "$BATT_RATE_C_MW")
    fi
    if [[ -n "${BATT_VOLT_C_MV:-}" ]]; then
      pick_volt_c=$(_batt_u32 BATT_VOLT_C_MV "$BATT_VOLT_C_MV")
    fi
    if [[ -n "${BATT_START_RMC_MWH:-}" ]]; then
      pick_start_rmc=$(_batt_u32 BATT_START_RMC_MWH "$BATT_START_RMC_MWH")
    fi

    # The serial is always random 8-character uppercase hex; no BATT_SERIAL
    # override is accepted.
    local pick_serial
    if command -v openssl >/dev/null 2>&1; then
      pick_serial=$(openssl rand -hex 4 | tr 'a-f' 'A-F')
    else
      local a=$(( RANDOM & 0x7F ))
      local b=$(( (RANDOM & 0x7F) << 7 ))
      local d=$(( (RANDOM & 0x3FFF) << 14 ))
      pick_serial=$(printf '%08X' $(( a | b | d )))
    fi

    # ---------------- per-SSDT revisions ----------------
    local oem_rev_num=$(( oem_rev_c ))
    local ssdt_rev_batt=$(printf '0x%08X' $(( oem_rev_num ^ 0x42415400 )))
    local ssdt_rev_dev=$( printf '0x%08X' $(( oem_rev_num ^ 0x44455600 )))
    if [[ "$ssdt_rev_batt" == "$ssdt_rev_dev" ]]; then
      ssdt_rev_dev=$(printf '0x%08X' $(( oem_rev_num ^ 0x44455601 )))
    fi

    # ---------------- DSL sentinel substitution ----------------
    # R3 pipeline: .dsl.tmpl (committed, sentinel-bearing) -> .dsl
    # (generated here).  Migration path: if a v2 tree has .dsl but
    # no .tmpl, promote the .dsl to .tmpl once.
    local dsl_oem_id_trim=${oem_id%"${oem_id##*[![:space:]]}"}
    local dsl_oem_tbl_trim=${oem_tbl%"${oem_tbl##*[![:space:]]}"}

    _apply_sentinels() {
      local f=$1 ssdt_rev=$2
      local tmpl="${f}.tmpl"

      # AR-59: SEPARATE plan-computation from execution so a dry-run makes
      # ZERO permanent changes.  The legacy/older-input migration (a v2 tree
      # that has .dsl but no .dsl.tmpl) promotes the .dsl to .dsl.tmpl once;
      # that promotion is a permanent write, so in dry-run we only DESCRIBE
      # it -- no cp is performed on the plan path.
      local promote=0
      if [[ ! -f "$tmpl" && -f "$f" ]]; then
        promote=1
      fi

      if (( DRY_RUN )); then
        if (( promote )); then
          fmtr::info "[dry-run] promote legacy '$f' -> '$tmpl' (one-time), then apply sentinels (ssdt_rev=${ssdt_rev}) to $f"
        elif [[ -f "$tmpl" ]]; then
          fmtr::info "[dry-run] apply sentinels (ssdt_rev=${ssdt_rev}) to $f from $tmpl"
        else
          fmtr::warn "spoof_acpi: DSL template '${tmpl}' missing -- would skip"
        fi
        return 0
      fi

      # ---- execution (real path only below this point) ----
      if (( promote )); then
        cp "$f" "$tmpl" || exit 1
      fi
      [[ -f "$tmpl" ]] || {
        fmtr::warn "spoof_acpi: DSL template '${tmpl}' missing -- skipping"
        return 0
      }
      cp "$tmpl" "$f" || exit 1

      local E1 E2 E3 E4 E5 E6 E7 E8 E9 E10 E11 E12 E13 E14 E15 E16
      E1=$(_sed_rhs_escape "$dsl_oem_id_trim")
      E2=$(_sed_rhs_escape "$dsl_oem_tbl_trim")
      E3=$(_sed_rhs_escape "$pick_model")
      E4=$(_sed_rhs_escape "$pick_serial")
      E5=$(_sed_rhs_escape "$pick_oem")
      E6=$( printf '0x%08X' "$pick_design")
      E7=$( printf '0x%08X' "$pick_lfc")
      E8=$( printf '0x%08X' "$pick_dvolt")
      E9=$( printf '0x%08X' "$pick_warn")
      E10=$(printf '0x%08X' "$pick_low")
      E11=$(printf '0x%08X' "$pick_cycles")
      E12=$(printf '0x%08X' "$pick_rate_d")
      E13=$(printf '0x%08X' "$pick_volt_d")
      E14=$(printf '0x%08X' "$pick_rate_c")
      E15=$(printf '0x%08X' "$pick_volt_c")
      E16=$(printf '0x%08X' "$pick_start_rmc")

      LC_ALL=C sed -i \
        -e "s|__OEMID__|${E1}|g"           -e "s|__OEMTABLEID__|${E2}|g" \
        -e "s|__SSDT_REV__|${ssdt_rev}|g"  -e "s|__BATT_MODEL__|${E3}|g" \
        -e "s|__BATT_SERIAL__|${E4}|g"     -e "s|__BATT_OEM__|${E5}|g" \
        -e "s|__BATT_DESIGN__|${E6}|g"     -e "s|__BATT_LFC__|${E7}|g" \
        -e "s|__BATT_DVOLT__|${E8}|g"      -e "s|__BATT_DWARN__|${E9}|g" \
        -e "s|__BATT_DLOW__|${E10}|g"      -e "s|__BATT_CYCLES__|${E11}|g" \
        -e "s|__BATT_RATE_D__|${E12}|g"    -e "s|__BATT_VOLT_D__|${E13}|g" \
        -e "s|__BATT_RATE_C__|${E14}|g"    -e "s|__BATT_VOLT_C__|${E15}|g" \
        -e "s|__BATT_START_RMC__|${E16}|g" \
        "$f" || { fmtr::error "spoof_acpi: sentinel substitution failed on '$f'"; exit 1; }
    }
    _apply_sentinels "$batt_dsl" "$ssdt_rev_batt"
    _apply_sentinels "$dev_dsl"  "$ssdt_rev_dev"

    # ---------------- R3-D1: AML randomizer pass ----------------
    # Runs on the post-sentinel .dsl so iasl ingests a seed-dependent
    # source each build.  Local7 is reserved as scratch -- templates
    # must not use it; the randomizer fails closed with a clear
    # message if it finds a live Local7 use.
    local aml_rand="${ROOT_DIR}/scripts/acpi/aml_randomizer.py"
    if [[ ! -r "$aml_rand" ]]; then
      fmtr::warn "spoof_acpi: aml_randomizer.py missing at '$aml_rand' -- skipping R3-D1 randomization"
    else
      _randomize_one() {
        local f=$1
        [[ -f "$f" ]] || return 0
        if (( DRY_RUN )); then
          fmtr::info "[dry-run] aml_randomizer --seed $aml_seed --in $f --out $f"
          return 0
        fi
        local tmp_in
        tmp_in=$(mktemp "${f}.rand.XXXXXX") || exit 1
        cp "$f" "$tmp_in" || exit 1
        if ! python3 -I "$aml_rand" --seed "$aml_seed" --in "$tmp_in" --out "$f" \
             >>"$LOG_FILE" 2>&1; then
          fmtr::error "spoof_acpi: aml_randomizer failed on '$f' -- see $LOG_FILE"
          rm -f -- "$tmp_in"
          _drop_failed_seed
          exit 1
        fi
        rm -f -- "$tmp_in"
      }
      _randomize_one "$batt_dsl"
      _randomize_one "$dev_dsl"
      fmtr::info "spoof_acpi: AML randomization seed = ${aml_seed}  (persisted in ${aml_seed_file} once both tables compile)"
    fi

    # ---------------- iasl compile ----------------
    if (( ! DRY_RUN )); then
      $ROOT_ESC mkdir -p "$OUT_DIR/firmware" || exit 1
    fi
    local tmp_build
    tmp_build=$(mktemp -d) || exit 1
    trap 'rm -rf -- "$tmp_build"' EXIT

    _compile_one() {
      local src=$1 name
      [[ -f "$src" ]] || return 0
      name=$(basename "$src" .dsl)
      if (( DRY_RUN )); then
        fmtr::info "[dry-run] iasl -oa -vs -vr -p $name ${name}.dsl -> $OUT_DIR/firmware/${name}.aml"
        if (( STRIP_IASL )); then
          fmtr::info "[dry-run] strip iasl banner: creator_id='${creator_id}' creator_rev='${cre_rev_c}'"
        fi
        return 0
      fi
      cp "$src" "$tmp_build/${name}.dsl" || exit 1
      # -vs quiets the signon banner, -vr quiets the version banner.
      # The .aml bytes still carry iasl's CreatorID/CreatorRev at
      # offsets 28/32; _strip_iasl_banner below overwrites them.
      # iasl 20261217 removed the old -Sa option; -oa already disables all
      # optimizations, so keep the compiler flags to the supported subset.
      if ! ( cd "$tmp_build" && iasl -oa -vs -vr -p "$name" "${name}.dsl" ) >>"$LOG_FILE" 2>&1; then
        fmtr::error "spoof_acpi: iasl failed on ${name}.dsl -- see $LOG_FILE"
        _drop_failed_seed
        exit 1
      fi
      [[ -f "$tmp_build/${name}.aml" ]] || {
        fmtr::error "spoof_acpi: iasl produced no ${name}.aml"; exit 1
      }
      # Strip BEFORE install -- $tmp_build/*.aml is owned by the invoking
      # user, so the helper doesn't need elevation.
      if ! _strip_iasl_banner "$tmp_build/${name}.aml" "$creator_id" "$cre_rev_c"; then
        fmtr::error "spoof_acpi: banner strip failed on ${name}.aml"
        exit 1
      fi
      $ROOT_ESC install -m 0644 -- "$tmp_build/${name}.aml" "$OUT_DIR/firmware/${name}.aml" \
        || $ROOT_ESC cp -f -- "$tmp_build/${name}.aml" "$OUT_DIR/firmware/${name}.aml" \
        || { fmtr::error "spoof_acpi: cannot install '$OUT_DIR/firmware/${name}.aml'"; exit 1; }
      $ROOT_ESC chown "${SUDO_USER:-$USER}:${SUDO_USER:-$USER}" \
        "$OUT_DIR/firmware/${name}.aml" 2>/dev/null || true
      fmtr::info "spoof_acpi: compiled '$OUT_DIR/firmware/${name}.aml'"
    }
    _compile_one "$batt_dsl"
    _compile_one "$dev_dsl"

    # D4: both tables compiled with this seed, so later builds may reuse it.
    if (( ! DRY_RUN )); then
      printf '%s\n' "$aml_seed" >"$aml_seed_file"
      chmod 0644 "$aml_seed_file"
    fi

    # ---------------- mobile-host SSDT copy (iasl -d, not ASCII grep) ----------------
    if (( pm_profile == 2 )); then
      local host_batt_ssdt='' ssdt
      local decomp_dir="$tmp_build/ssdt-decomp"
      mkdir -p "$decomp_dir"
      for ssdt in /sys/firmware/acpi/tables/SSDT*; do
        [[ -e "$ssdt" ]] || continue
        local base; base=$(basename "$ssdt")
        local localcopy="$decomp_dir/$base.aml"
        if ! $ROOT_ESC cp -- "$ssdt" "$localcopy" 2>/dev/null; then continue; fi
        if ( cd "$decomp_dir" && iasl -d "$base.aml" ) >/dev/null 2>&1; then
          if LC_ALL=C grep -qE '\b(_BIF|_BIX|_BST)\b' "$decomp_dir/$base.dsl" 2>/dev/null; then
            host_batt_ssdt="$ssdt"; break
          fi
        fi
      done
      if [[ -n "$host_batt_ssdt" ]]; then
        local dest="$OUT_DIR/firmware/$(basename "$host_batt_ssdt")-battery.aml"
        if (( DRY_RUN )); then
          fmtr::info "[dry-run] copy host battery SSDT '$host_batt_ssdt' -> '$dest'"
        else
          if $ROOT_ESC cp -- "$host_batt_ssdt" "$dest" \
             && $ROOT_ESC chmod 0644 -- "$dest" \
             && $ROOT_ESC chown -- "${SUDO_USER:-$USER}:${SUDO_USER:-$USER}" "$dest" 2>/dev/null; then
            fmtr::info "Copied host battery SSDT '$host_batt_ssdt' -> '$dest'"
          else
            fmtr::error "Failed to copy / chmod host battery SSDT"
          fi
        fi
      else
        fmtr::warn "spoof_acpi: no SSDT containing _BIF/_BIX/_BST found; skipping host battery SSDT copy"
      fi
    fi

    # ---------------- R3-D2: optional BGRT bitmap + FPDT FBPT payloads ----------------
    # The six R3-D2 ACPI tables emitted by QEMU's acpi_build() reference
    # fixed addresses (0xE0000 BGRT image, 0xE1000 FPDT FBPT).  These
    # helper blobs are written to $OUT_DIR/firmware/ so a sibling
    # memory-reservation group (or a user-provided fw_cfg wiring) can
    # ship them into guest low memory at the referenced addresses.
    _spoof_acpi_r3_d2_payloads() {
      local out_dir="$OUT_DIR/firmware"
      (( DRY_RUN )) && {
        fmtr::info "[dry-run] R3-D2: would write bgrt-image.bmp (70B) + fpdt-fbpt.bin (56B) to ${out_dir}"
        return 0
      }
      $ROOT_ESC mkdir -p "$out_dir"
      local bmp="$out_dir/bgrt-image.bmp"
      python3 -I - "$bmp" <<'PY'
import struct, sys
path = sys.argv[1]
bfh = b'BM' + struct.pack('<IHHI', 70, 0, 0, 54)
bih = struct.pack('<IiiHHIIiiII', 40, 1, 1, 1, 32, 0, 16, 2835, 2835, 0, 0)
pix = b'\x00' * 16
with open(path, 'wb') as f:
    f.write(bfh + bih + pix)
PY
      local fbpt="$out_dir/fpdt-fbpt.bin"
      python3 -I - "$fbpt" <<'PY'
import struct, sys
path = sys.argv[1]
hdr = b'FBPT' + struct.pack('<I', 56)
rec_hdr = struct.pack('<HBBI', 0x0002, 48, 2, 0)
counters = struct.pack('<QQQQQ',
    0,
    400_000_000,
    800_000_000,
    0,
    0)
assert len(hdr) + len(rec_hdr) + len(counters) == 56
with open(path, 'wb') as f:
    f.write(hdr + rec_hdr + counters)
PY
      $ROOT_ESC chmod 0644 "$bmp" "$fbpt" 2>/dev/null || true
      $ROOT_ESC chown "${SUDO_USER:-$USER}:${SUDO_USER:-$USER}" "$bmp" "$fbpt" 2>/dev/null || true
      fmtr::info "spoof_acpi: R3-D2 payloads written (${bmp}, ${fbpt})"
    }
    if command -v python3 >/dev/null 2>&1; then
      _spoof_acpi_r3_d2_payloads || fmtr::warn "spoof_acpi: R3-D2 payload generation failed (non-fatal)"
    else
      fmtr::warn "spoof_acpi: python3 not available; skipping R3-D2 payload generation"
    fi

    # ---------------- gitignore hygiene ----------------
    # R3: .dsl is now the generated intermediate; .dsl.tmpl is the
    # committed source.  Flip the pattern so .dsl files never get
    # checked in but the .tmpl sources stay tracked.
    local -a sidecars=(
      "${h}.autovirt.orig"       "${c}.autovirt.orig"
      "${fwcfg_c}.autovirt.orig"
      "${batt_dsl}"              "${dev_dsl}"
      "$state_dir"
    )
    if [[ -d .git ]] || git -C . rev-parse --is-inside-work-tree >/dev/null 2>&1; then
      if (( ! DRY_RUN )); then
        touch .gitignore
        local pat
        for pat in '*.autovirt.orig' 'patches/QEMU/*.dsl' 'patches/QEMU/*.dsl.tmp' '.spoof_acpi.state/' 'model_oem_pool.txt'; do
          if ! LC_ALL=C grep -qxF "$pat" .gitignore 2>/dev/null; then
            printf '%s\n' "$pat" >> .gitignore
          fi
        done
        # Remove stale v2 pattern: *.dsl.tmpl is now the committed source.
        if LC_ALL=C grep -qxF '*.dsl.tmpl' .gitignore 2>/dev/null; then
          LC_ALL=C sed -i '/^\*\.dsl\.tmpl$/d' .gitignore
        fi
      else
        fmtr::info "[dry-run] would write R3 gitignore patterns (patches/QEMU/*.dsl, .spoof_acpi.state/, etc.)"
      fi
    else
      fmtr::warn "spoof_acpi: tree is not a git worktree; keep these OUT of any published artifact:"
      local sc; for sc in "${sidecars[@]}"; do fmtr::warn "    $sc"; done
    fi

    # ---------------- stamp ----------------
    if (( ! DRY_RUN )); then
      {
        printf '# spoof_acpi state -- do NOT commit (see .gitignore)\n'
        printf '# written %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        local k
        for k in oem_id oem_tbl oem_rev creator_id creator_rev \
                 cpu_virt pm_profile pio_sig dma_sig strip_iasl aml_seed; do
          printf '%s=%s\n' "$k" "${FP[$k]}"
        done
      } >"$stamp"
      chmod 0644 "$stamp"
    fi

    # ---------------- summary ----------------
    fmtr::info "---- R3 ACPI spoof summary (do NOT redistribute built binaries) ----"
    (( DRY_RUN )) && fmtr::info "  MODE         : DRY-RUN (no files modified)"
    (( FORCE ))   && fmtr::info "  MODE         : FORCE (state ignored)"
    fmtr::info "  FACP read    : $((can_read_facp))"
    fmtr::info "  OEMID        : '${oem_id}'"
    fmtr::info "  OEM TableID  : '${oem_tbl}'"
    fmtr::info "  Creator ID   : '${creator_id}'  (CPU_VIRTUALIZATION=${CPU_VIRTUALIZATION:-?})"
    fmtr::info "  OEM Rev      : ${oem_rev_c}"
    fmtr::info "  Creator Rev  : ${cre_rev_c}  (!= OEM Rev)"
    fmtr::info "  SSDT revs    : BAT=${ssdt_rev_batt}  DEV=${ssdt_rev_dev}"
    fmtr::info "  Battery      : model='${pick_model}' oem='${pick_oem}' serial='${pick_serial}'"
    fmtr::info "                 design=${pick_design} LFC=${pick_lfc} dvolt=${pick_dvolt} cycles=${pick_cycles}"
    fmtr::info "                 rate_d=${pick_rate_d}mW volt_d=${pick_volt_d}mV"
    fmtr::info "                 rate_c=${pick_rate_c}mW volt_c=${pick_volt_c}mV start_RMC=${pick_start_rmc}"
    fmtr::info "  PM_Profile   : ${pm_profile}"
    fmtr::info "  DMA sig      : ${dma_sig_hex:-stock (QEMU CFG)}"
    fmtr::info "  DMA/PIO sync : $([[ -n "$dma_sig_hex" && -n "$hex_id" ]] && echo 'yes' || echo 'both stock')"
    fmtr::info "  Strip iasl   : ${STRIP_IASL}  (AUTOVIRT_STRIP_IASL=${AUTOVIRT_STRIP_IASL:-unset})"
    fmtr::info "  AML seed     : ${aml_seed}"
    fmtr::info "  Stamp        : ${stamp}"
    fmtr::info "-----------------------------------------------------------------"
  )
}
