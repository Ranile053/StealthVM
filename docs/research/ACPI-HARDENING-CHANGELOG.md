# ACPI 수정안 v3 (Round-3: AML 바이트 랜덤화 + 누락 테이블 + DMA/MCHC/iasl 배너)

## Integration notes

APPLYING V3 ON TOP OF V2
========================

0. Prerequisites
   - v2 patch applied to QEMU source tree (hw/nvram/fw_cfg.{c,h},
     hw/acpi/aml-build.{c,h}, hw/i386/acpi-build.c, hw/acpi/pcihp.c)
   - python3 >= 3.6 on the BUILD HOST (required for aml_randomizer.py
     and strip_iasl_banner.py when AUTOVIRT_STRIP_IASL=1, the default)
   - iasl (acpica-tools) -- already required by v2
   - xxd (vim-common) -- already required by v2

1. Apply the delta patch
   RECOMMENDED (git, understands rename headers):
       $ cd /path/to/qemu
       $ git apply /path/to/v3.patch

   If `git apply` is not available, split the work in two:
       a. Apply the non-rename hunks (fw_cfg.{c,h}, acpi-build.c, pcihp.c)
          using `patch -p1 < v3.patch` -- this will skip the rename
          stanzas with a harmless 'malformed patch' notice and finish
          the rest cleanly.
       b. Manually rename the DSL files:
            mv patches/QEMU/fake_battery.dsl    patches/QEMU/fake_battery.dsl.tmpl
            mv patches/QEMU/spoofed_devices.dsl patches/QEMU/spoofed_devices.dsl.tmpl

2. Install the Python helpers
     $ mkdir -p "${ROOT_DIR}/acpi-fixes-v3"
     $ cp aml_randomizer.py    "${ROOT_DIR}/acpi-fixes-v3/"
     $ cp strip_iasl_banner.py "${ROOT_DIR}/acpi-fixes-v3/"
     $ chmod 0755 "${ROOT_DIR}/acpi-fixes-v3/"*.py
   (ROOT_DIR is the AutoVirt repo root, as used by spoof_acpi().)

3. Replace the spoof_acpi function in modules/qemu.sh
   Open modules/qemu.sh and replace the entire v2 spoof_acpi() body
   (from `spoof_acpi() {` to its matching column-0 `}`) with the
   function provided in updatedFiles. Surrounding functions
   (fmtr::info / fmtr::warn / fmtr::error and any other modules/qemu.sh
   content) stay unchanged.

4. Environment variables
     SPOOF_ACPI_AML_SEED=<8-hex-chars>  # pin AML randomization seed
                                        # (default: persisted in
                                        # .spoof_acpi.state/aml_seed)
     AUTOVIRT_STRIP_IASL=0              # disable iasl banner strip
                                        # (DIAGNOSTIC ONLY -- the .aml
                                        # output carries iasl's hardcoded
                                        # CreatorID='INTL' and CreatorRev=
                                        # ACPICA build date BCD and is
                                        # NOT safe to ship)
     SPOOF_ACPI_DRY_RUN=1               # print actions, don't apply
     SPOOF_ACPI_FORCE=1                 # ignore .spoof_acpi.state/stamp,
                                        # rerun all sub-patches

5. First run (from inside the QEMU source tree)
     $ cd /path/to/qemu
     $ source /path/to/modules/qemu.sh
     $ spoof_acpi   # or spoof_acpi --dry-run to preview

   First run will, in order:
     a. Validate preconditions (not a VM, iasl/xxd/python3 present,
        /sys/firmware/acpi/tables on sysfs)
     b. Read /sys/firmware/acpi/tables/FACP bytes 10-45 (OEMID,
        OEMTableID, OEM/Creator Rev, Preferred_PM_Profile)
     c. Patch include/hw/acpi/aml-build.h: ACPI_BUILD_APPNAME6 /
        APPNAME8 / CREATOR_ID macros
     d. Patch hw/acpi/aml-build.c: acpi_build_oem_rev /
        acpi_build_creator_rev initializers
     e. Patch hw/nvram/fw_cfg.c: fw_cfg_pio_signature AND
        fw_cfg_dma_signature initializers (R3-D3 lockstep)
     f. Create .dsl from .dsl.tmpl by sentinel substitution
     g. Run aml_randomizer.py on each .dsl (R3-D1 -- Local permute,
        dead stores, name randomization)
     h. Compile each .dsl with `iasl -oa -vs -vr -Sa` (quietly)
     i. Run strip_iasl_banner.py on each .aml (R3-D4 -- rewrite
        CreatorID/CreatorRev at offsets 28/32, recompute checksum)
     j. Install .aml files into $OUT_DIR/firmware/
     k. Write $OUT_DIR/firmware/bgrt-image.bmp (70B) and
        fpdt-fbpt.bin (56B) for optional R3-D2 payload wiring
     l. Write .spoof_acpi.state/stamp (fingerprint for incremental
        reruns) and .spoof_acpi.state/aml_seed (AML seed for
        reproducibility)
     m. Update .gitignore: add patches/QEMU/*.dsl, .spoof_acpi.state/,
        remove stale *.dsl.tmpl

6. Build QEMU
     $ make -jN

   The six R3-D2 ACPI tables (TPM2 / BGRT / SRAT / SLIT / WAET / FPDT)
   are now emitted directly by QEMU's acpi_build() -- no -acpitable
   needed for them. The two SSDTs (fake_battery.aml,
   spoofed_devices.aml) are still loaded via -acpitable.

7. QEMU command-line (unchanged from v2)
     -acpitable file=$OUT_DIR/firmware/fake_battery.aml
     -acpitable file=$OUT_DIR/firmware/spoofed_devices.aml

   Optional -- wire the R3-D2 BGRT/FPDT payloads to low memory:
   the R3-D2 tables reference fixed addresses 0xE0000 (BGRT image)
   and 0xE1000 (FPDT FBPT). Without payloads at those addresses, OSPMs
   tolerate the empty regions (they skip image parsing / log
   diagnostics); detectors key on the TABLES in the RSDT, not on
   payload validity. For deeper disguise, a sibling memory-reservation
   group (not in this R3) can fw_cfg the generated blobs in:
     -fw_cfg name=opt/autovirt/bgrt-bmp,file=$OUT_DIR/firmware/bgrt-image.bmp
     -fw_cfg name=opt/autovirt/fpdt-fbpt,file=$OUT_DIR/firmware/fpdt-fbpt.bin
   (The actual placement into guest memory at 0xE0000/0xE1000 is a
   SeaBIOS/OVMF side concern -- out of R3 scope.)

8. Rotating the AML randomization seed
     $ rm $QEMU_SRC/.spoof_acpi.state/aml_seed
     $ spoof_acpi                       # fresh seed generated
   Or pin a specific seed for reproducibility:
     $ SPOOF_ACPI_AML_SEED=cafebabe spoof_acpi

   Rebuilding with the SAME seed yields byte-identical .aml output
   (determinism verified by the randomizer's HMAC-SHA256 streams).
   A fresh seed changes every Local-permute, dead-store pick, and
   internal name -- the compiled .aml bytes differ throughout.

9. Verifying the strip (sanity check after a run)
     $ od -A x -t x1z -v $OUT_DIR/firmware/fake_battery.aml | head -3
   Bytes 28-31 should show the configured Creator ID (e.g. 'INTL' or
   'AMD '), not iasl's hardcoded 'INTL' -- for CPU_VIRTUALIZATION=vmx
   they happen to coincide, but bytes 32-35 (little-endian u32) will
   differ from iasl's ACPICA build-date BCD after the strip.

10. Rollback
    V2 backups live at hw/acpi/aml-build.{c,h}.autovirt.orig,
    hw/nvram/fw_cfg.c.autovirt.orig. To undo R3 cleanly:
      $ git checkout -- patches/QEMU/ hw/nvram/fw_cfg.{c,h} \
                        hw/i386/acpi-build.c hw/acpi/{aml-build.c,pcihp.c}
      $ rm -rf .spoof_acpi.state acpi-fixes-v3

CROSS-GROUP COORDINATION RESOLVED IN THIS v3
--------------------------------------------
- D1 (aml_randomizer) -> D4 (iasl banner strip): randomizer runs in
  modules/qemu.sh BEFORE _compile_one, so the strip operates on the
  seed-dependent .aml output. The strip's rewrite of CreatorID/Rev
  does not touch any randomized bytes; the two pipelines compose
  cleanly.
- D1 -> AML hash (sibling R3): a downstream hash of the compiled .aml
  will be stable per aml_seed and variable across seeds; pin the seed
  for a repeatable hash, rotate the seed for a different hash. The
  strip's CreatorID/Rev rewrite also feeds into the hash -- hashing
  should happen AFTER the strip, which _compile_one already orders
  correctly.
- D3 (DMA sig) <-> D-pio (v2): both use the same hex_id / hex_tbl
  derived from a single FACP read, gated by matching _changed() keys
  (pio_sig, dma_sig). They patch together or both stay stock -- the
  v2-era 'PIO renamed, DMA still QEMU CFG' divergence is defeated by
  construction.
- D5 (MCHC) <-> hw/acpi/pcihp.c::get_mimic_pci_name: slot 0 func 0
  continues to map to 'MCHC' in pcihp.c (ADR-only PCI function shell);
  the resource reservation lives on sibling 'PDRC' in acpi-build.c.
  The pcihp.c comment is updated to reflect this. If pcihp.c is
  changed again by a future R3+ group, keep 'MCHC' as the slot-0-func-0
  mapping or the acpi-build.c/pcihp.c contract breaks.
- D2 -> acpi_table_begin() (v2): all six new tables route through
  v2's acpi_table_begin(), so each inherits v2's XOR-stirred OEM /
  Creator Revision (TPM2 != BGRT != SRAT != SLIT != WAET != FPDT by
  signature-XOR). No new sentinels, no DSL changes.
- D2 TPM2 stub: guarded on `misc.tpm_version == TPM_VERSION_UNSPEC`,
  so a user who supplies `-tpmdev`/`-device tpm-crb` gets QEMU's own
  build_tpm2() and the stub sits out -- no double-emit.
- D2 SRAT/SLIT: guarded on `!machine->numa_state || num_nodes == 0`,
  so a user who passes `-numa` gets QEMU's authoritative build_srat()/
  build_slit() path -- no double-emit.

SAFETY REMINDER
---------------
These patches make a VM harder to detect for a specific class of
ACPI-surface fingerprinting checks used by game anti-cheat, malware,
and VM-detection tools. They do NOT defeat SMBIOS, CPUID, MAC-OUI,
HPET drift, TSC skew, or network/IPC side-channel fingerprints -- a
full-stealth VM needs companion modules outside this R3 scope. Do
NOT redistribute binaries built with spoof_acpi applied: they embed
your host machine-id-derived values and will expose your host's OEM
identity to anyone running strings(1) on the QEMU binary.


## V2 대비 변경사항

- D1 aml-randomizer: adds acpi-fixes-v3/aml_randomizer.py (deterministic ASL preprocessor: per-method Local0..6 permutation, Local7 dead-store injection, 4-char HMAC-derived internal name renames, package reordering deferred). Per-build seed persisted in .spoof_acpi.state/aml_seed; same seed yields byte-identical .aml output; rotate by deleting the seed file or setting SPOOF_ACPI_AML_SEED=<hex>.
- DSL file-naming flip: patches/QEMU/fake_battery.dsl and spoofed_devices.dsl are renamed to .dsl.tmpl (committed source with sentinels). The generated .dsl (sentinel-resolved then randomized) is now a build artifact; gitignore pattern flipped from *.dsl.tmpl to patches/QEMU/*.dsl. V2 trees without .dsl.tmpl are auto-migrated on first run.
- D2 missing-tables: adds six ACPI tables to hw/i386/acpi-build.c -- TPM2 (stub, guarded on tpm_version == TPM_VERSION_UNSPEC), BGRT (status=0), SRAT single-node fallback (guarded on !numa or num_nodes==0), SLIT paired with SRAT, WAET (Flags=0x02 -- PM timer accurate), FPDT. All route through v2's acpi_table_begin() so each gets v2's XOR-stirred OEM/Creator Revision. No MSDM/SLIC.
- D3 DMA signature: adds fw_cfg_set_dma_signature() counterpart to v2's PIO setter. New fw_cfg_dma_signature static uint64_t initialized to FW_CFG_DMA_SIGNATURE_DEFAULT (aliases the upstream macro); fw_cfg_dma_mem_read snapshots once per call to prevent torn 4+4 reads. spoof_acpi sed-patches the initializer in lockstep with PIO when FACP read succeeds; stays stock 'QEMU CFG' otherwise.
- D4 iasl-banner strip: adds acpi-fixes-v3/strip_iasl_banner.py (atomic in-place .aml rewriter: CreatorID at offset 28-31 and CreatorRevision at offset 32-35 overwritten with host-FACP-derived values; defensive banner-literal scan; ACPI checksum recomputed). Runs under python3 -I after iasl -oa -vs -vr. Gated via AUTOVIRT_STRIP_IASL (default 1).
- D5 MCHC consolidation: build_q35_dram_controller renamed from 'PCIE'/PNP0C01 to 'PDRC'/PNP0C02 with explicit _UID 1 and aml_eisaid() encoding. MCHC PCI 00:00.0 function shell remains in hw/acpi/pcihp.c::get_mimic_pci_name (slot 0 func 0). Two devices, two jobs, no name collision with any ACPI table signature. Comment in pcihp.c updated to the new cross-reference truth.
- modules/qemu.sh spoof_acpi() rewrite: integrates D1 (aml_seed + _randomize_one between sentinel sub and iasl), D3 (dma_sig_hex + lockstep sed), D4 (_strip_iasl_banner helper + modified _compile_one with -vs -vr + python3 preflight), plus D2 optional payload writer for 70-byte BGRT bitmap and 56-byte FBPT. Fingerprint stamp extended with dma_sig, strip_iasl, aml_seed keys; summary adds matching output lines.
- No new ASL sentinels; existing __OEMID__/__OEMTABLEID__/__SSDT_REV__/__BATT_* tokens survive unchanged because the randomizer runs on post-sentinel text and preserves string-literal tokens verbatim. Reserved identifiers (anything starting with _, plus PCI0/LPCB/MCHC/EC0/BAT0/AC0/FAN0/TZ0/LID0/PWRB/SLPB/ECDR/ECDB/ECSR/ECSB) are allowlisted in the randomizer and not renamed.
- Idempotency preserved: v2's _changed() gating infra is extended to dma_sig and strip_iasl; a rerun with unchanged host state and the same aml_seed produces byte-identical outputs. SPOOF_ACPI_DRY_RUN and SPOOF_ACPI_FORCE still work. Python3 becomes a hard dep ONLY when AUTOVIRT_STRIP_IASL=1 (the default); python3 preflight fails fast with an actionable message if missing.

## 알려진 미해결 이슈

- iasl's .asl auxiliary disassembly listing (iasl -Sa) still gets written to the build directory during compile, carrying full ACPICA fingerprints (build date banner, version string, Intel copyright). R3 does NOT strip or redirect this file; a build-host forensics pass over $tmp_build would still see it. Mitigation: $tmp_build is mktemp -d and cleaned via the trap on exit. For deeper sanitization, future work could pass -Sa to a redirected path or drop the flag entirely once iasl's no-asl-output mode is verified to still produce the warnings AutoVirt relies on.
- Build-host /etc/machine-id correlation: spoof_acpi uses /etc/machine-id as part of the monthly-rotation seed source for battery model selection and (if FACP is unreadable) OEM pool shuffling. The seed_hex SHA-256 digest is salted with YYYYMM and hostname so it rotates monthly, but two AutoVirt builds on the same machine-id in the same month will produce identical selections unless the user forces regeneration with SPOOF_ACPI_FORCE=1 or rotates the aml_seed. A build host whose /etc/machine-id is leaked (e.g. via a published container image) could let an adversary reproduce the build's battery/OEM selections.
- SMBIOS, CPUID, and MAC address are outside this R3's scope: anti-cheat detectors that read /sys/class/dmi/id/*, CPUID leaves (0x40000000-0x40000006 for hypervisor vendor), or MAC-OUI prefixes (52:54:00 for QEMU-default) still identify the VM. R3 defeats ACPI-surface fingerprints only. A companion module (modules/smbios.sh, modules/mac.sh, etc.) is required for full stealth.
- AML randomizer internal-name renames are 4-char HMAC-derived, so cross-build correlation of 'this guest has names ABCD, EFGH, IJKL' is possible if an adversary captures two guests built from the same aml_seed. Rotating the seed (delete .spoof_acpi.state/aml_seed) rotates all names. A future R4 could add per-method seeded-shuffle of package elements to further decorrelate.
- TPM2 stub at 0xFED40040 returns all-ones on Control Area reads (no backing device). Windows tpm.sys logs 'TPM self-test failed' at every boot -- same event as a firmware-disabled TPM on real hardware (non-fatal), but a detector that scans Event Viewer could flag it. Full mitigation requires wiring a minimal TPM CRB emulation to answer TPM2_Startup with TPM_RC_SUCCESS; out of scope for R3.
- FPDT FBPT at 0xE1000 and BGRT bitmap at 0xE0000 need a sibling memory-reservation group (not in R3) to populate the referenced regions. Without it, Windows FPDT consumer writes an ETW diagnostic 'FirmwarePerformance invalid' at boot (non-fatal); Windows BGRT consumer sets an internal 'invalid' flag and skips drawing (non-fatal). Detectors that validate the payload (not just the RSDT entry) would trip. The _spoof_acpi_r3_d2_payloads helper writes the two blobs to $OUT_DIR/firmware/ so a user can fw_cfg them in -- wiring is user-responsibility for now.
- AML randomizer's regex tokenizer is not a full ASL parser. Identifiers inside future iasl macros or ASL constructs not seen in the current templates could be mis-classified. The conservative design (len <= 4, not in RESERVED_EXPLICIT, not starting with _) covers the v2 templates exhaustively; adding new DSL constructs may require growing _RESERVED_EXPLICIT in aml_randomizer.py.
- Nested Method() declarations in a single DSL file would be rewritten twice by the Local-permutation pass (the outer method's permute applies to the nested method's body, then the nested method's own permute applies again). ASL does not support nested Methods at the control-method level, so this is a theoretical limitation only; the v2 templates have no nested Methods.
- Preferred_PM_Profile detection reads FACP byte 45 but spoof_acpi has no mechanism to propagate it to Linux's own kernel-side ACPI quirks that key off the same byte. If the host flips from Desktop to Mobile mid-build-rotation, the OSPM may see an inconsistency between QEMU's emitted FACP and other board-shape tells (SMBIOS, battery presence). Managed via the state-fingerprint _changed() gating -- mismatched runs retrigger the patch automatically.

## 적대적 검증 결과

**전체 평가**: R3 delta is structurally sound and correctly addresses R1/R2's name-collision and missing-table weaknesses (PDRC/MCHC split, TPM2/BGRT/SRAT/SLIT/WAET/FPDT stubs with spec-correct lengths, DMA signature override with torn-read snapshot, iasl CreatorID/Rev strip). However, several real problems remain: (a) the SRAT fallback silently drops APIC entries for guests with >256 CPUs because the guard is on -numa rather than CPU count, and the fallback only emits Type-0 (1-byte APIC) — real builds would need Type-2 x2APIC; (b) the aml_randomizer's identifier renamer is unscoped (global pass) and will happily rename load-bearing Method/Device names that don't appear in the reserved list (any 4-char or shorter non-underscore name including cross-SSDT External() targets and names referenced from DSDT-emitted-C AML), which can break dangling External() bindings between SSDTs; (c) "same seed -> same AML across all runs" is only true for a fixed host+month because oem_rev/creator_rev rotate monthly in spoof_acpi, so the reproducibility claim is overbroad; (d) WAET Flags=0x00000002 without bit 0 is itself an unusual retail profile and a new signature; (e) the R3 comment on fw_cfg_set_dma_signature claims memcpy "mirrors v2's PIO setter" and protects "a future endianness refactor" but memcpy of a uint64 into a uint64 is byte-identical to assignment and provides no endian protection — it's cargo-culted; (f) the v3 patch does not include the matching DMA sed hunk in modules/qemu.sh, so the "sed matches both macro-name and hex-patched form" claim is unverifiable from the delta — and the C initializer is `= FW_CFG_DMA_SIGNATURE_DEFAULT;` (an identifier), which requires a sed pattern substantially different from v2's brace-list pattern.

**구문 유효성**: True

### Python 우려사항

- Identifier renamer is unscoped: _apply_renames runs over the whole .dsl in one pass and renames every 4-char-or-shorter non-reserved, non-underscore identifier. Any Method()/Device()/Name() identifier the template introduces (e.g. 'SPDS', 'VARS', 'TEMP') that is cross-referenced from another SSDT via External() will be renamed in the defining SSDT but NOT in the external SSDT (processed separately or with a different seed per table). After rename, External() targets dangle and iasl may silently resolve or OSPM load fails.
- The reserved set omits several non-underscore ASL operators and Name keywords that happen to be <=4 chars (e.g. 'IO', 'ADR', 'TRUE' is 4 chars and listed, but 'ADR' is not). A template using Name(ADR, ...) outside the explicit list would get ADR renamed — ADR is NOT an underscore name so the `startswith('_')` gate doesn't catch it, and it's not in _RESERVED_EXPLICIT. Also missing: 'ALS0', 'KBD', 'MOU', 'IDE', 'USB', 'PWR' and other common bare device idioms used in real reference DSDTs.
- _find_method_bodies uses a regex-then-manual-brace-walk that does not track Method() nested inside another Method() correctly across ResourceTemplate / Switch cases; any method whose body contains an unbalanced '{' inside a /* comment */ that the regex missed (e.g. a line-continuation macro) would mis-pair braces. Low probability in practice but no test guard.
- Dead-store pool has only 6 unique statements; with 1-3 inserted per method and dozens of methods across two SSDTs, the empirical distribution of first-statements in generated AML becomes a fingerprint any detector corpus-comparing against real retail DSDTs can key on.
- 4-char HMAC-derived rename output always has shape [A-Z][A-Z0-9]{3} per the alphabet construction (first char forced to letter). Real firmware name pool mixes 2-4 chars, includes names ending in digits, and uses underscore prefixes for internal helpers. Uniform 4-char uppercase-biased synthetic names are themselves a pattern.
- _parse_seed pads 8 hex chars with a fixed literal 'AVRAND\x00\x00AVRAND\x00\x00AVRAND\x00\x00AV\x00\x00' — that padding is invariant across all builds, so an attacker who reverses one build's AML and recovers the HMAC inputs sees the same 'AVRAND' marker across every AutoVirt build, making the seeding scheme itself identifiable (though the resulting bytecode still varies by the 8-hex seed).

### C 우려사항

- SRAT Type-0 Processor Local APIC Affinity has a 1-byte APIC ID field; the fallback truncates to 256 CPUs but the guard is `!machine->numa_state || numa_state->num_nodes == 0`, so a non-NUMA guest with >256 vCPUs silently gets an SRAT that omits CPUs 256..N-1. Linux will log a warning; some detectors treat an SRAT whose CPU count disagrees with the MADT as pathological. Guard should be `smp.cpus <= 255` OR emit Type-2 x2APIC entries (24 bytes each) for CPUs >= 256.
- fw_cfg_set_dma_signature's `memcpy(&fw_cfg_dma_signature, &sig, sizeof(...))` is byte-identical to `fw_cfg_dma_signature = sig;` on every ABI QEMU supports; both are uint64_t so no endian or alignment reinterpretation happens. The comment claiming it protects against 'a future layout or endianness refactor' is incorrect — a refactor that changes the storage type would break both equally.
- fw_cfg_dma_mem_read snapshot read `const uint64_t sig = fw_cfg_dma_signature;` is NOT atomic on 32-bit hosts. QEMU MMIO handlers typically hold BQL, so this is probably safe in practice, but there is no __atomic_load nor comment acknowledging the host-bitness assumption.
- build_bgrt_r3 Image Address = 0xE0000. On OVMF/q35 the 0xE0000-0xFFFFF region is BIOS shadow and may be mapped read-only or unmapped depending on build. Comment asserts 'memory-backed on q35 under both SeaBIOS and OVMF' — this is not uniformly true under OVMF SMM-protected builds. With Status=0 OSPMs skip parsing per spec, so the risk is a detector that validates the pointer by issuing a raw read.
- build_srat_single_node uses `ms->ram_size` as the memory range length — this is the initial RAM size and omits hotpluggable memory ranges. A guest with -m 4G,maxmem=16G gets an SRAT whose memory affinity does not cover the full possible range; upstream build_srat() handles this correctly. Detection impact likely low; functional impact is a potential kernel log line.
- WAET Flags = 0x00000002 (PM Timer accurate) but bit 0 (RTC good) intentionally clear. Real retail OEM firmware generally sets bit 0 as well. This is a new, specific signature — the comment acknowledges the trade-off but notes a detector keyed on 'WAET present but RTC-good clear' would flag it.
- build_q35_dram_controller previously emitted the DRAM controller PCI device shell; v3 repurposes it as a motherboard-resource reservation (PDRC) with PNP0C02 and _UID 1, and relies on pcihp.c's get_mimic_pci_name() to still emit MCHC at 00:00.0. The patch does not touch pcihp.c beyond a comment update, so this hinges on an assumption that the pcihp.c enumeration actually fires for PCI 00:00.0 on q35 under AutoVirt. If the PCI 00:00.0 slot is not enumerated (no device instantiated), MCHC will be missing entirely and the Intel-reference shape is still incomplete.
- TPM2 stub Control Area at 0xFED40040 with no device backing: Windows tpm.sys will read 0xFF from the Control Area and report 'firmware TPM disabled' state. Linux tpm_crb.ko will probe, fail to find a valid Interface Identifier register, and log 'tpm_crb: can't request region for resource'. The TABLE presence defeats detectors that enumerate RSDT only, but any detector that opens /dev/tpm0 or checks tpm registry keys will still see no TPM — so this stub is narrowly targeted.

### Bash 우려사항

- The v3 delta does NOT include the corresponding modules/qemu.sh sed hunk for fw_cfg_dma_signature despite listing it as an updated file. The R3 header comment in fw_cfg.c claims an 'idempotent sed pattern matches both the initial macro-name initializer form and any prior hex-patched form', but the actual initializer uses an identifier (`= FW_CFG_DMA_SIGNATURE_DEFAULT;`), not a brace list — the v2 PIO sed pattern `s|(static uint8_t fw_cfg_pio_signature\[4\][[:space:]]*=[[:space:]]*)\{[^}]*\}[[:space:]]*;|\1${sig_bytes};|` does NOT transfer: a uint64 scalar initializer needs `s|(static uint64_t fw_cfg_dma_signature[[:space:]]*=[[:space:]]*)(FW_CFG_DMA_SIGNATURE_DEFAULT|0x[0-9A-Fa-f]+ULL?)[[:space:]]*;|\1${hex}ULL;|`. Unverifiable from the delta — must inspect modules/qemu.sh R3 content.
- 8-byte DMA signature endianness: upstream FW_CFG_DMA_SIGNATURE = 0x51454D5520434647 = 'QEMU CFG' when the u64 is read via big-endian MMIO (offset 0 size 4 -> 0x51454D55 = 'QEMU'). If the bash sed packs host OEMID[0..3]+OEMTableID[0..3] in natural order 'O0 O1 O2 O3 T0 T1 T2 T3' as `0xO0O1O2O3T0T1T2T3ULL`, offset 0 reads 'O0 O1 O2 O3' and offset 4 reads 'T0 T1 T2 T3' — correct. If packed little-endian it would read reversed. Caller must explicitly document which byte order the sed produces; this risk is unverifiable from the C delta alone.
- The v2 sed pattern for the PIO initializer uses `[[:space:]]*` only between tokens, so if a reformat ever inserts a comment between `=` and the `{` the pattern fails silently. Pre-existing from v2, inherited.
- spoof_acpi.sh monthly-rotation of oem_rev_c and cre_rev_c via SHA(machine-id+YYYYMM) means the AML emitted on day 0 of month N differs from day 0 of month N+1 for the same host and the same aml_seed. The CHECKS item 7 'same seed -> same AML across all runs' is therefore false — it holds only within a (host, YYYYMM) tuple. Needs documentation or pinning of oem_rev in .spoof_acpi.state alongside aml_seed for true reproducibility.

### 그룹 간 불일치

- strip_iasl_banner.py --creator-rev is a required argument but the delta does not show how spoof_acpi.sh invokes it. For reproducibility and consistency with acpi_build_creator_rev (the in-C global that acpi_table_begin writes into every QEMU-generated table header), the invocation MUST pass the same u32 value as cre_rev_c computed earlier in spoof_acpi.sh. If spoof_acpi passes a different value (e.g. from `date +%Y%m%d`), QEMU-emitted tables and AutoVirt SSDT .aml files will have mismatched CreatorRevisions — itself a detection vector since real firmware tables all share one Creator Rev from the same toolchain.
- The aml_randomizer renames non-reserved identifiers globally per-file, but fake_battery.dsl and spoofed_devices.dsl share identifiers via External() bindings (\_SB.PCI0.LPCB.EC0, \_SB.PCI0.LPCB.EC0.BAT0, ACS, BRMC, FSPD, BCNT). If the randomizer is run separately on each .dsl.tmpl with no shared rename map, BAT0.ACS referenced from spoofed_devices.dsl's FAN0._FST via `^BAT0.ACS` will point to the renamed-in-fake_battery name, but spoofed_devices.dsl's token 'ACS' gets a DIFFERENT 4-char hash. Load fails.  'ACS', 'BRMC', 'BCNT', 'BLFC', 'FSPD' need to be added to _RESERVED_EXPLICIT or both files must be randomized with a shared seed+symbol-table.
- PDRC in acpi-build.c is in \_SB.PCI0 scope and claims PNP0C02 motherboard resources; MCHC in pcihp.c is also in \_SB.PCI0 at ADR=0. Both scope-local names coexist, but _UID uniqueness is scoped per _HID: if any future legacy PNP0C02 instance gets added (comment reserves _UID 0 for it), the two PNP0C02 devices must not collide on _UID. Currently PDRC uses _UID 1 and no other PNP0C02 exists — but the comment plans for one. Risk is forward-compatibility, not current bug.

### 새로 생긴 탐지 벡터

- BGRT Status=0 with Image Address 0xE0000 and X=960/Y=540 offsets: exact centered-on-1080p values are the same every build. Any detector that corpus-matches BGRT (Status, X, Y, Address) tuples against real OEM firmware pools will see 'not displayed + 960/540 + 0xE0000' as an AutoVirt signature.
- FPDT FBPT pointer at fixed 0xE1000 across all builds; detectors enumerate FPDT then verify FBPT header signature at the pointed-to address — a zeroed region fails the 'FBPT' signature check and leaves a Windows Event Log trail.
- TPM2 stub Control Area at exact Intel default 0xFED40040 with no device backing: Windows tpm.sys initialization fails in a specific way (CrbReset timeout) that leaves a kernel-level signature.
- SRAT single-node emitted on every non-NUMA guest with Proximity Domain = 0, all CPUs Flags=Enabled, memory affinity base=0 length=exact ram_size: these exact tuples are a fingerprint distinct from real OEM single-socket SRAT, which typically also carries vendor-specific HMAT or _PXM augmentation.
- WAET Flags = exactly 0x00000002 (PM Timer only, no RTC good): grep-able against real retail-board WAET corpus which commonly sets bit 0 as well.
- aml_randomizer dead-store pool: 6 unique statements inserted 1-3 times per method; empirical frequency histogram of first-statements becomes a fingerprint.
- aml_randomizer 4-char rename pattern [A-Z][A-Z0-9]{3} without digit prefixes and without underscores: pattern-inconsistent with real firmware which includes names like 'CPU0', 'PEG0', '_T_0' etc.
- PDRC with _UID=1 (comment reserves _UID 0 for a nonexistent legacy device): a detector that enumerates all PNP0C02 instances and verifies _UID starts at 0 will flag the gap.
- iasl CreatorID defaults to 'INTL' for AutoVirt Intel builds matching real Intel firmware, BUT the CreatorRevision written by strip_iasl_banner.py is a single uint32 passed per-invocation. Real firmware ships DIFFERENT CreatorRevisions for OS-emitted tables (DSDT/SSDT from firmware ASL) vs. BIOS-emitted (FACP/MADT/MCFG). AutoVirt's SSDTs and QEMU-emitted tables likely share one Creator Rev — a shared-literal tell.

