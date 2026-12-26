# VM Detection Vectors — 안티치트 탐지 벡터 상세

## 탐지 축 × 안티치트 매트릭스

| 탐지 벡터 | Vanguard (vgk.sys) | EAC (EasyAntiCheat_EOS.sys) | StealthVM 대응 |
|-----------|:------------------:|:---------------------------:|:--------------:|
| CPUID leaf 0x1 ECX[31] | ✅ 검사 | ✅ 검사 | `kvm=off` + Hyper-V |
| CPUID leaf 0x40000000 | ✅ 벤더 확인 | ✅ 벤더 확인 | `hv_vendor_id` (+ ✅ R12 D1e: HV_X64_NESTED_ENLIGHTENED_TLB 비트 on AMD persona) |
| KVM MSR (0x4B564D00) | ✅ 직접 읽기 | ⚠️ 간접 | `ignore_msrs` + `kvm=off` |
| RDTSC 타이밍 | ✅ 통계 분석 | ⚠️ 기본 | CPU 핀닝 + hugepages |
| SMBIOS Model/Mfr | ✅ WMI 쿼리 | ✅ WMI 쿼리 | 전체 SMBIOS 위조 |
| ACPI OEM ID | ✅ 레지스트리 | ✅ 레지스트리 | OVMF 소스 패치 (모듈 03) + QEMU 소스 패치 (모듈 09) |
| ACPI 전체 표면 (52 벡터) | ✅ corpus 매칭 | ✅ 심층 | 모듈 09 — AML 랜덤화·누락 테이블·fw_cfg·iasl 배너 (docs/research/AUTOVIRT-ACPI-ANALYSIS.md) |
| PCI VirtIO (1AF4) | ✅ 디바이스 열거 | ✅ 디바이스 열거 | 풀 passthrough |
| 디스크 모델 | ✅ WMI | ✅ WMI | NVMe passthrough |
| MAC 프리픽스 (52:54:00) | ✅ | ✅ | NIC passthrough / 실제 OUI |
| TPM 제조사 | ⚠️ | ✅ 심층 | swtpm 패치 / 물리 TPM |
| TPM EK 인증서 | ⚠️ | ✅ 가능 | 물리 TPM passthrough |
| 측정부팅 로그 | ⚠️ SecureBoot 필수 | ✅ TCG 로그 파싱 | 물리 TPM |
| 드라이버 열거 | ✅ vioscsi 등 | ✅ | virtio 드라이버 제거 |
| 레지스트리 아티팩트 | ✅ | ✅ | cleanup.ps1 |

## CPUID 탐지 상세

```
Leaf 0x00000001.ECX[31] — Hypervisor Present Bit
├─ 0 = bare metal (또는 숨김)
└─ 1 = hypervisor 존재
    └─ Leaf 0x40000000 에서 벤더 확인
        ├─ "KVMKVMKVM\0\0\0" = KVM
        ├─ "Microsoft Hv" = Hyper-V (허용됨)
        ├─ "VMwareVMware" = VMware
        └─ "XenVMMXenVMM" = Xen

StealthVM 전략:
  kvm=off → KVM 시그니처 완전 제거
  + hv_vendor_id=AuthenticAMD → Hyper-V 벤더 위장
  + hv_* enlightenment → Windows 가 Hyper-V 로 인식
  → Vanguard/EAC 는 Hyper-V 를 허용 (Windows VBS 때문)
```

## 타이밍 채널

```
물리 머신:
  CPUID 실행 시간: ~100-250 사이클
  MSR 읽기: ~20-50 사이클
  Port I/O: ~1000-3000 사이클

KVM VM (기본):
  CPUID: ~800-3000 사이클 (VM exit/entry)
  MSR: ~500-2000 사이클
  Port I/O: ~2000-8000 사이클

KVM VM (최적화 후):
  CPUID: ~400-1000 사이클 (CPU 핀닝 + hugepages)
  → 여전히 차이 존재하나 단일 측정으로는 판별 어려움
  → 통계적 분석(N>10000)에서는 탐지 가능
```

## TPM 탐지 체인

```
TPM2_GetCapability(TPM_PT_MANUFACTURER)
├─ 물리 TPM: "IFX " (Infineon), "STM " (STMicro), "INTC" (Intel)
├─ swtpm 기본: "SW  " (즉시 탐지)
├─ swtpm 패치: "IFX " (통과)
└─ AutoVirt: "IBM " (탐지됨)

TPM EK Certificate Chain
├─ 물리 TPM: 제조사 CA 서명 (Infineon OPTIGA Root CA 등)
├─ swtpm: 자체 서명 (swtpm-localca)
└─ 위조 불가: 제조사 개인키 없음

TPM2_Quote (Remote Attestation)
├─ 서버 nonce + AK 서명 → 서버 검증
├─ AK 는 EK 에 연결 → EK cert 필요
└─ swtpm AK 서명은 유효하나 EK cert 체인에서 실패
```

## 추천 하드웨어 조합

### Tier S (최고 은닉성)
- CPU: AMD Ryzen 7/9 (Zen 3+) — IOMMU 그룹 분리 우수
- MB: ASUS/MSI X570/B550
- GPU: NVIDIA RTX 30xx/40xx (전용 2nd GPU)
- Storage: NVMe SSD ×2 (컨트롤러 passthrough)
- NIC: Intel I225-V (PCIe passthrough)
- USB: PCIe USB3 카드 (컨트롤러 passthrough)
- TPM: Infineon SLB9670 dTPM 2.0
- RAM: 32GB+ DDR4

### Tier A (현실적 타협)
- GPU: 단일 GPU + Looking Glass
- Storage: SATA SSD (sata bus로 연결)
- NIC: e1000e 에뮬레이션 + MAC 위조
- TPM: swtpm (소스 패치)

---

## R5–R13 추가 벡터 상태 (addendum)

위 매트릭스는 R1–R4 시점에 작성되었다. R5 이후에 새로 식별된 (또는 R12 D1·R13
빌드 교정으로 실제 "닫힌") 탐지 벡터를 아래에 추적한다. 전체 R5–R12 상세 벡터
매트릭스는 M25(DETECTION-VECTORS.md 가 R4 에서 멈춤)으로 남아 있으며 R14 작업
항목이다.

| 탐지 벡터 (Vector) | 노출 경로 (Surface) | 상태 (Status) |
|--------------------|---------------------|---------------|
| Hyper-V nested hypercall u64 status drift (HVCALL_POST_MESSAGE / RETRIEVE_DEBUG_DATA 범위) | `hv_fastpath_xmm` 통합 reject (R12 D1a) | ✅ R12 (fast-path classifier) |
| eVMCS clean_fields 0xFFFF VMware-Tools-in-nested 시그니처 | `hv_evmcs_trace` 카운터 + 0xFA ioctl (R12 D1b) | ✅ R12 (관측 전용) |
| DirectHypercall VP_ASSIST cache 타이밍 왕복 차 | `hv_directhypercall` 정책 디스패처 (R12 D1c) | ✅ R12 (fingerprint test mode 지원) |
| `enlighten_vmentry` 전환 횟수 관측성 | `hv_enlighten_vmentry_mode` 카운터 + 0xF9 ioctl (R12 D1d) | ✅ R12 (R12.1: mode 2 force-slow 제거) |
| AMD persona CPUID 0x4000000A EAX bit 22 (NESTED_ENLIGHTENED_TLB) 부재 | `hv_amd_nested_tlb` + vendor_rewrite 게이트 (R12 D1e) | ✅ R12 (AMD persona 전용 advertise) |
| `/sys/module/kvm/parameters/hv_*` 4종 지문 (`=n` 빌드에서도 노출) | B09/M19 — 4개 `module_param_named` 가 `CONFIG_KVM_HYPERV_STEALTH` 밖 | 🔧 R13 blocker (B09·B10 에서 일괄 ifdef wrap) |
| `/sys/kernel/tracing/events/kvm/kvm_hv_directhypercall`, `kvm_hv_enlighten_vmentry` 노출 | B10 — 두 `TRACE_EVENT` 미게이트 | 🔧 R13 blocker (B10 수정) |
| UAPI `ioctl(fd, 0xFA, ...)` / `0xF9` 성공 응답 (`=n` 빌드 지문) | B11 — define/case/handler 3단 모두 미게이트 | 🔧 R13 blocker (B11 수정) |
| `kvm_get_msr_common` 중복 `case MSR_IA32_TSX_CTRL` → `=y` build break | B27 — R9 sidechan + R10 tsx-ctrl-write-shadow 충돌 | 🔧 R13 blocker (B27 R10 패치에서 R9 case `-` 선행 삭제) |
| `/opt/stealthvm/profile-env` 미생성 → downstream guard 무한 대기 | B19 — `modules/00-profile-env.sh` 파일 부재 | 🔧 R13 blocker (B19 추출 + install.sh dispatch) |

범례: ✅ = 소스 레벨 종결, 🔧 = R13 수정 예정 (닫는 그룹은 r13-release-notes.md 참조).

---

## R5–R13 벡터 addendum

> 위의 R1–R4 매트릭스와 "R5–R13 추가 벡터 상태" 요약은 그대로 둔 채, 아래는
> R5..R13 각 라운드에서 닫은 (혹은 부분/연기한) 개별 탐지 벡터를 라운드별
> 테이블로 풀어쓴 상세 매트릭스다. 각 행은
> `{vector, detection_surface, shaping_mechanism, module_file, patch_file, status}`
> 를 담는다.
>
> 상태 범례:
> - **shipped**: 소스/패치/모듈 모두 적용 후 재현 가능 빌드로 확인됨
> - **partial**: 패치·모듈은 ship 되었으나 R13 blocker 가 닫히기 전까지 `=y`
>   / `=n` 빌드 양쪽 중 한쪽이 깨지거나 특정 persona 에서만 유효 (예: AMD-only)
> - **deferred**: 라운드 scope 에서 잘라내어 다음 라운드(또는 R14)로 넘김

### R5 — Memory layout & MSR shaping

| vector | detection_surface | shaping_mechanism | module_file | patch_file | status |
|--------|-------------------|-------------------|-------------|------------|--------|
| MTRR/PAT/SMRR 범위 shaping (D2) | RDMSR 0x200..0x20F / 0x277 / 0x1F2-0x1F3 corpus | per-seed SMRR/MTRR mask + PAT mode shaping | `modules/15-pmu-lbr-hardening.sh` | `patches/kvm/mtrr-shaping.patch` | shipped |
| PMU/LBR/DS shaping (D4) | RDMSR 0x186-0x187, 0x309-0x30B, 0x1D9 (LBR_SELECT), 0x600 (DS_AREA) | PERF_CAPS v4 shape + LBR depth mask + DS_AREA 마스킹 | `modules/15-pmu-lbr-hardening.sh` | `patches/kvm/pmu-lbr.patch` | shipped |

### R5.1 — SMRR pool & PMU brand resolution

| vector | detection_surface | shaping_mechanism | module_file | patch_file | status |
|--------|-------------------|-------------------|-------------|------------|--------|
| SMRR pool mismatch (SMRR_PHYSBASE/MASK fixed range) | RDMSR 0x1F2/0x1F3 vs CPUID brand string | SMRR window pool 로 brand/stepping 별 랜덤 선택 | `modules/15-pmu-lbr-hardening.sh` | `patches/kvm/mtrr-shaping.patch` | shipped |
| PMU brand-resolved mismatch (PERF_CAPS 가 brand 와 불일치) | PERF_CAPS v4, PLATFORM_INFO, CPUID 0xA | brand string 에서 family/model/stepping 도출 → 그 silicon 의 PMU/LBR 값 선택 | `modules/15-pmu-lbr-hardening.sh` | `patches/kvm/pmu-lbr.patch` | shipped |

### R6 — Hyper-V MSR & hypercall page

| vector | detection_surface | shaping_mechanism | module_file | patch_file | status |
|--------|-------------------|-------------------|-------------|------------|--------|
| Hyper-V enlightenment MSR shaping (TLFS v5 corpus) | RDMSR 0x40000000..0x400000FF (HV_X64_MSR_*) | per-seed enlightenment MSR shaping + CPUID 0x40000003/4 feature leaves | `modules/17-hv-msr-hardening.sh` | `patches/kvm/hv-msr-shape.patch` | shipped |
| Hypercall page assembly fingerprint | RDMSR 0x40000001 (HYPERCALL) 쓴 뒤 code page sgdt/syscall sequence | per-seed hypercall page byte 조립 (host 지문 제거) | `modules/17-hv-msr-hardening.sh` | `patches/kvm/hv-msr-shape.patch` | shipped |

### R6.1 — HV partition salt & VP_INDEX CRC

| vector | detection_surface | shaping_mechanism | module_file | patch_file | status |
|--------|-------------------|-------------------|-------------|------------|--------|
| HV partition salt 노출 (world-readable /etc/modprobe.d 경로) | `/sys/module/kvm/parameters/stealthvm_hv_partition_salt` 가 0644 | `stealthvm-hv-salt.service` 가 부팅 시 mode 0600 으로 주입 (modprobe.d 사용 금지) | `modules/17-hv-msr-hardening.sh` | `patches/kvm/hv-msr-shape.patch` | shipped |
| VP_INDEX CRC collision (host boot time 기반 VP_INDEX 재사용) | RDMSR 0x40000002 (HV_X64_MSR_VP_INDEX) 이 여러 VM 에서 collide | SHA256(seed|uuid|bootid) 기반 per-VM VP_INDEX CRC shaping | `modules/17-hv-msr-hardening.sh` | `patches/kvm/hv-msr-shape.patch` | shipped |

### R7 — Hyper-V persona full

| vector | detection_surface | shaping_mechanism | module_file | patch_file | status |
|--------|-------------------|-------------------|-------------|------------|--------|
| VP_INDEX routing (HvCallGetVpIndexFromApicId) | HV hypercall 0x0046 이 upstream KVM 에서 unimplemented 반환 | R6.1 `shape_vp_index` 로 routing 하는 hypercall stub 구현 | `modules/19-rdtsc-shaping.sh` | `patches/kvm/hv-persona-full.patch` | shipped |
| VP_ASSIST_PAGE (MSR 0x40000073) 레이아웃 부재 | RDMSR 0x40000073 매핑 후 page layout 검사 | VP_ASSIST_PAGE 전체 TLFS v8 layout (apic_assist, vtl_entry_reason, …) 구현 | `modules/19-rdtsc-shaping.sh` | `patches/kvm/hv-persona-full.patch` | shipped |
| TIME_REF_COUNT (MSR 0x40000020) 공유 anchor | 여러 VM 가 동일 host boot time anchor 를 읽음 | per-VM partition anchor = SHA256(seed|uuid|bootid) | `modules/19-rdtsc-shaping.sh` | `patches/kvm/hv-persona-full.patch` | shipped |
| GUEST_OS_ID (MSR 0x40000000) 미설정 | WRMSR 전 RDMSR 가 0 → 공식 TLFS 미준수 | GUEST_OS_ID 기본값 + Windows persona 문자열 shaping | `modules/19-rdtsc-shaping.sh` | `patches/kvm/hv-persona-full.patch` | shipped |
| CPUID 0x40000080-5 (TLFS v8 확장 leaves) 부재 | CPUID 0x40000080..0x40000085 가 upstream KVM 에서 0 반환 | 6-leaf override + sgdt self-check in hypercall stub | `modules/19-rdtsc-shaping.sh` | `patches/kvm/hv-persona-full.patch` | shipped |
| CRASH_P0..P4 (MSR 0x40000100..0x40000104) 부재 | Windows crash 경로에서 WRMSR 후 persistent read 실패 | CRASH_P0..P4 MSR persistence + hv-crash-ctl 패치 | `modules/19-rdtsc-shaping.sh` | `patches/kvm/hv-crash-ctl.patch` | shipped |

### R7.1 — Hyper-V D3 persona state

| vector | detection_surface | shaping_mechanism | module_file | patch_file | status |
|--------|-------------------|-------------------|-------------|------------|--------|
| D3 persona 전체 (stimer defaults + reference TSC + SynIC SIMP/SIEFP + CPUID 0x40000005-6) | HV TLFS v8 compliance probe 5종 stage (stimer, ref_tsc, synic, cpuid extended, crash control) | `hv-stimer-defaults` + `hv-reference-tsc` + `hv-synic-simp-siefp` + `hv-cpuid-40000005-6` 4패치 번들로 D3 state 완성 | `modules/19-rdtsc-shaping.sh` | `patches/kvm/hv-stimer-defaults.patch`, `patches/kvm/hv-reference-tsc.patch`, `patches/kvm/hv-synic-simp-siefp.patch`, `patches/kvm/hv-cpuid-40000005-6.patch` | shipped |

### R8 — Anchor helper, RDTSC, TSC, preempt-timer, MSR#GP

| vector | detection_surface | shaping_mechanism | module_file | patch_file | status |
|--------|-------------------|-------------------|-------------|------------|--------|
| Anchor-helper (UAPI ioctl 0xF8) 부재 → VM UUID 가 KVM_CREATE_VM 이후 고정 불가 | 모든 VM 이 동일 partition anchor → 공유-anchor fingerprint | `KVM_SET_STEALTHVM_VM_UUID` (per-VM, one-shot EBUSY) + `KVM_QUEUE_STEALTHVM_VM_UUID` (/dev/kvm, 32-slot pending queue) + libvirt prepare/begin hook | `modules/23-vm-uuid-plumbing.sh` | `patches/kvm/stealthvm-uuid-ioctl.patch` | shipped |
| RDTSC bimodal jitter (VMEXIT cost spike) | RDTSC 분포 두 피크 (fast path vs VMEXIT) | NATURAL exit 에서만 host VMEXIT cost 차감 (`vcpu->arch.l1_tsc_offset`) + WRMSR/RDMSR invariant 2-exit shadow window | `modules/19-rdtsc-shaping.sh` | `patches/kvm/rdtsc-flatten.patch` | shipped |
| TSC-adjust 단일 소켓 (MSR 0x3B == 0) | 다중 소켓 guest 가 모든 소켓에서 TSC_ADJUST == 0 → firmware TSC sync 전 상태로 오해 | per-socket `stealthvm_tsc_adjust_socket_N` module param (0600) 을 `kvm_arch_vcpu_load` 에서 kick | `modules/16-timing-hardening.sh` | `patches/kvm/tsc-adjust-multisocket.patch` | shipped |
| TSC-deadline arm/fire latency 0 (WRMSR 0x6E0 즉시 반영) | 실제 HW 는 ndelay 수십 cycle + preempt-timer slack 존재 | WRMSR 0x6E0 arm latency (process-context ndelay) + apic_timer_fn fire latency via VMX preemption-timer slack (hardirq busy-wait 금지) | `modules/19-rdtsc-shaping.sh` | `patches/kvm/tsc-deadline-latency.patch` | shipped |
| Preempt-timer VMEXIT (52) fire latency 미shape | R7.1 fire-shaping 이 `apic_timer_fn` 에만 적용 → VMX preempt-timer primary 경로 bypass | `handle_preemption_timer` / `nested_vmx_preemption_timer_vmexit` 에서 `stealthvm_tsc_deadline_fire_delay` 호출 + per-vcpu split L1/L2 slack slot | `modules/21-preempt-timer-latency.sh` | `patches/kvm/preempt-timer-latency.patch` | shipped |
| MSR #GP shaping (ignore_msrs=1 silent-zero → 공통 실패 패턴) | 실제 HW 가 #GP 를 던지는 MSR 에서 VM 이 0 반환 | HW whitelist + model-specific extensions (SKX/ICX/ADL/RPL/SPR/CFL); allowlist 외에는 #GP, 허용된 MSR 은 plausible 값 (RAPL_POWER_UNIT, UCODE_REV, energy counter 등) | `modules/23-vm-uuid-plumbing.sh` | `patches/kvm/msr-gp-shaping.patch` | shipped |

### R9 — Fastpath, nested VMX, perf#GP, AppArmor, anchor migration, sidechan

| vector | detection_surface | shaping_mechanism | module_file | patch_file | status |
|--------|-------------------|-------------------|-------------|------------|--------|
| Fastpath preempt-timer VMEXIT round-trip 가시화 | VMX preempt-timer fast path 에서 L1↔L2 round-trip 비용 측정 | `handle_fastpath_preemption_timer` 에서 R8 latency shaping 재사용 + nested fast path 통합 | `modules/24-fastpath-nested.sh` | `patches/kvm/fastpath-preempt-timer.patch` | shipped |
| Nested VMX capability mask (허용된 feature 비트가 HW 와 불일치) | RDMSR 0x480..0x491 (IA32_VMX_* capability MSRs) corpus 비교 | per-silicon nested VMX mask 테이블 (ADL/RPL/SPR 이전 기준) + `nested-vmx-preempt-disable` | `modules/24-fastpath-nested.sh` | `patches/kvm/nested-vmx-msr-mask.patch`, `patches/kvm/nested-vmx-preempt-disable.patch` | shipped |
| Perf MSRs가 silent-zero → HW 는 #GP | RDMSR 0xC1..0xC8, 0x309-0x30B, 0x38F corpus | R8 `msr-gp-shaping` 의 perf 전용 확장: fixed/general PERFCTR + GLOBAL_CTRL silicon 별 #GP 테이블 | `modules/25-perf-msrs-gp.sh` | `patches/kvm/perf-msrs-gp-shaping.patch` | shipped |
| AppArmor libvirt profile 가 VM UUID ioctl 차단 | `/dev/kvm` 0xF8 (`KVM_SET_STEALTHVM_VM_UUID`) 호출이 EACCES | `libvirt-qemu` profile 에 UUID ioctl + anchor migration helper 접근 허용 (local override) | `modules/26-apparmor.sh` | *(해당 없음 — AppArmor policy only)* | shipped |
| Anchor migration (라이브 마이그레이션 중 partition anchor 재계산 실패) | migration-target host 에서 TIME_REF_COUNT 가 리셋 → guest stimer drift | anchor 를 KVM_GET/SET_STEALTHVM_VM_UUID 로 복제 + `anchor-migration` 패치 가 migration ioctl 에 anchor replay 추가 | `modules/27-anchor-migration.sh` | `patches/kvm/anchor-migration.patch` | shipped |
| Sidechan MSRs (0x121 ARCH_CAPABILITIES-SRBDS / 0x123 등) 미shape | RDMSR 0x121 / 0x123 corpus 가 실제 silicon 과 다름 | per-silicon sidechan MSR shadow table 추가 (R9: 0x121/0x123 range 만; R10 에서 0x122 확장) | `modules/28-sidechan-msrs.sh` | `patches/kvm/sidechan-msrs.patch` | shipped |

### R9.1 — Blocker fallout & cross-group coherence

| vector | detection_surface | shaping_mechanism | module_file | patch_file | status |
|--------|-------------------|-------------------|-------------|------------|--------|
| BLOCKER-7: R9 sidechan MSR range 가 R10 tsx-ctrl-write-shadow 와 `case MSR_IA32_TSX_CTRL` 중복 → `=y` 빌드 실패 | `kvm_get_msr_common` duplicate case → kvm.ko link 실패 | R10 패치가 R9 case `-` 선행 삭제 후 자신의 write-shadow case 추가 (R13 blocker B27) | *(해당 없음 — build-correctness)* | `patches/kvm/tsx-ctrl-write-shadow.patch` (R10), R13 재발행 대상 | partial (R13 G08) |
| BLOCKER-8: cross-group profile coherence (persona↔MSR↔ACPI) 미검증 | AMD persona + Intel MSR corpus 혼용 → persona mismatch 지문 | `profile-coherence.sh` 자체점검 스크립트가 persona vs MSR/ACPI/SMBIOS 교차검증, 불일치 시 `install.sh` 에서 bail-out | `modules/29-profile-coherence.sh` | *(해당 없음 — module/userspace only)* | shipped |

### R10 — Anchor-helper ABI, SPR nested, TSX_CTRL/MCU_OPT_CTRL, ACPI deep v7-v12

| vector | detection_surface | shaping_mechanism | module_file | patch_file | status |
|--------|-------------------|-------------------|-------------|------------|--------|
| Anchor-helper ABI 안정화 (R8 0xF8 ioctl 의 struct layout 미고정) | 서로 다른 커널 버전에서 struct 크기 drift → libvirt hook 실패 | 0xF8 struct 를 명시적 `__u64` 필드 + reserved pad + version byte 로 고정 | `modules/23-vm-uuid-plumbing.sh` | `patches/kvm/stealthvm-uuid-ioctl.patch` | shipped |
| SPR (Sapphire Rapids) nested VMX capability mask 부재 | RDMSR 0x480..0x491 corpus 가 SPR silicon 에서 pre-SPR 값 반환 | SPR 전용 nested VMX mask 테이블 (R9 base 를 SPR SKU 로 확장) | `modules/24-fastpath-nested.sh` | `patches/kvm/nested-vmx-msr-mask-spr.patch` | shipped |
| TSX_CTRL write-shadow (MSR 0x122) 미shape | WRMSR 0x122 가 guest 에서 즉시 반영 → 실제 HW 는 bit 1 (TSX_CPUID_CLEAR) 쓰기 후 CPUID[7].EBX 재인식 | TSX_CTRL write-shadow: WRMSR 0x122 를 trap, bit mask 적용 후 CPUID 재shape | `modules/28-sidechan-msrs.sh` | `patches/kvm/tsx-ctrl-write-shadow.patch` | shipped |
| MCU_OPT_CTRL (MSR 0x123) shadow 미shape | RDMSR/WRMSR 0x123 가 silicon 별 HW ucode 패치 상태와 불일치 | per-silicon MCU_OPT_CTRL shadow table + stealthvm_vm_uuid 로 가짜 ucode state seed | `modules/28-sidechan-msrs.sh` | `patches/kvm/mcu-opt-ctrl-shadow.patch` | shipped |
| ACPI deep tables v7-v12 (MADT x2APIC / SRAT x2APIC affinity / MCFG base / OEM uniformity / DMAR cap mask / BERT+PPTT) | ACPI corpus probe 가 upstream QEMU 기본값 (기본 OEM/MCFG/BERT 누락) 감지 | QEMU ACPI 패치 v7-v12 번들: x2APIC MADT/SRAT, MCFG base 랜덤, OEM uniformity, DMAR cap mask, BERT+PPTT 추가 | `modules/31-acpi-deep-tables.sh` | `patches/qemu-acpi/v7-madt-x2apic.patch`, `v8-srat-x2apic-affinity.patch`, `v12b-mcfg-base.patch` (renamed from `v9-mcfg-base.patch` in R24 F6), `v10-oem-uniformity.patch`, `v11-dmar-cap-mask.patch`, `v12-bert-pptt.patch` | shipped |

### R11 — AMD persona (Zen4/Zen5)

| vector | detection_surface | shaping_mechanism | module_file | patch_file | status |
|--------|-------------------|-------------------|-------------|------------|--------|
| AMD persona (Zen4/Zen5) 부재 — Intel-only shaping | CPUID 0x80000000+ 이 host vendor 이지만 persona 는 Intel (ADL/RPL) 로 응답 → 교차검증 실패 | `stealthvm_amd_persona` extern + Zen4/Zen5 전용 CPUID shaping + microcode revision + SMBIOS persona | `modules/33-amd-smbios.sh`, `modules/36-amd-platform.sh` | `patches/kvm/amd-cpuid-persona.patch`, `patches/kvm/amd-microcode-version.patch` | partial (R13 G10 — storage unify) |
| SMBIOS/ACPI deep AMD (Genoa/Siena SKU + IVRS/MCFG + Root Complex + PSP) | SMBIOS Type 0/1/2/4 이 Intel brand/manufacturer + ACPI IVRS 미포함 | AMD Genoa SMBIOS 프로필 + ACPI SRAT/HMAT/PPTT CCD 토폴로지 + IVRS cap mask + MCFG IVRS + Root Complex + PSP PCI 노드 | `modules/33-amd-smbios.sh`, `modules/35-amd-acpi-deep.sh` | `patches/qemu-smbios/v1-amd-genoa.patch`, `patches/qemu-acpi/v13-amd-srat-ccd.patch`, `v14-amd-hmat-ccd.patch`, `v15-amd-pptt.patch`, `v16-ivrs-cap-mask.patch`, `v17-amd-mcfg-ivrs.patch`, `patches/qemu-amd-pci/v1-amd-root-complex.patch`, `v2-amd-psp.patch` | partial (v14 `_stub` + v15 PPTT 시그니처 — R13 G09) |
| AMD CPUID/MSR corpus (RAPL 0xC001029{9..C} / CPPC 0xC00102B0+ / microcode 0x8B) | RDMSR corpus 가 Intel MSR 로 응답하거나 silent-zero | AMD RAPL / CPPC / microcode MSR 별 shadow table + brand-resolved stepping | `modules/34-amd-msr-shaping.sh` | `patches/kvm/amd-msr-corpus.patch`, `patches/kvm/amd-rapl.patch`, `patches/kvm/amd-cppc.patch`, `patches/kvm/amd-microcode-version.patch` | partial (R13 G10 — RAPL range 축소 + CPPC alias 제거) |

### R12 — Hyper-V TLFS v9 nested enlightenments (D1a-e) + Kconfig gate

| vector | detection_surface | shaping_mechanism | module_file | patch_file | status |
|--------|-------------------|-------------------|-------------|------------|--------|
| D1a — Fast-path XMM hypercall classifier (HVCALL_POST_MESSAGE / RETRIEVE_DEBUG_DATA 범위에서 `fast=1` 미처리 → VMEXIT-userspace round-trip 지문) | nested hypercall fast path 에서 ~10us round-trip vs cycles-level fast reject | unified reject classifier: fast=1 on undefined-ABI codes 를 사전에 `HV_STATUS_INVALID_HYPERCALL_INPUT` 로 reject (no new HVCALL_*) | `modules/30-hv-v9-persona.sh`, `modules/32-hv-nested.sh` | `patches/kvm/hv-nested-fastpath-xmm.patch` | shipped |
| D1b — eVMCS clean_fields 전체 0xFFFF (VMware-Tools-in-nested 지문) | nested-VMX host 가 매 VMENTER 마다 16 bit 전체 set → 실제 KVM-on-KVM 과 구분 가능 | ENLIGHTENMENTSCONTROL (bit 15) 에 trace counter 배치 + UAPI 0xFA `KVM_GET_HV_EVMCS_STATS` 로 집계 (관측 전용) | `modules/32-hv-nested.sh` | `patches/kvm/hv-evmcs-trace-counter.patch` | shipped |
| D1c — DirectHypercall VP_ASSIST cache round-trip 타이밍 차 | opt-in 전/후 cache-hit 타이밍 분포 차이 | 2단계 policy dispatcher: mode 0 upstream, mode 1 trace 전용, mode 2 force-trap (cache-hit 통일); `bool` 반환 + 기존 u64 HV_STATUS_* 보존 | `modules/32-hv-nested.sh` | `patches/kvm/hv-directhypercall-toggle.patch` | shipped |
| D1d — enlighten_vmentry 전환 횟수 관측성 (fast ↔ slow path 전환 카운트 노출) | nested-VMX attacker 가 fast/slow 전환으로 VMENTER cost 차이 측정 | mode 1 observation-only counter + trace + UAPI 0xF9 `KVM_GET_HV_ENLIGHTEN_VMENTRY_STATE` (R12.1: mode 2 force-slow 제거 — slow-path 강제 자체가 fingerprint 가 되므로) | `modules/32-hv-nested.sh` | `patches/kvm/hv-enlighten-vmentry-mode.patch` | shipped |
| D1e — AMD persona CPUID 0x4000000A EAX bit 22 (NESTED_ENLIGHTENED_TLB) 부재 → bare-metal EPYC 과 불일치 | AMD persona 에서 CPUID 0x4000000A.EAX bit 22 가 0 | `stealthvm_hv_amd_nested_tlb` 모듈 param + vendor_rewrite 게이트: AMD persona 에서만 bit 22 를 OR | `modules/32-hv-nested.sh` | `patches/kvm/hv-amd-nested-enlightened-tlb.patch` | shipped |
| C1 — Kconfig gate (`CONFIG_KVM_HYPERV_STEALTH`): `=n` 빌드에서 D1a-e 가 userspace-visible 표면 노출 | `/sys/module/kvm/parameters/hv_*` 5종, tracefs 4종, UAPI 2종이 `=n` 빌드에서 존재 → "stealth-aware kvm.ko" 식별 가능 | `CONFIG_KVM_HYPERV_STEALTH` (default n) + 5 module_param_named + 4 TRACE_EVENT + 2 UAPI ioctl 전부 `#if IS_ENABLED` 로 래핑; `=n` → upstream 과 byte-identical | *(해당 없음 — Kconfig+빌드 레벨)* | `patches/kvm/kconfig-hv-stealth.patch` | partial (R13 G06 — D1b/c/d/e 가 실제로 미게이트 → B09/B10/B11 가 R13 에서 닫음) |

### R12.1 — sysfs / UAPI 이름 정규화

| vector | detection_surface | shaping_mechanism | module_file | patch_file | status |
|--------|-------------------|-------------------|-------------|------------|--------|
| sysfs rename: `/sys/module/kvm/parameters/stealthvm_hv_*` → `/sys/module/kvm/parameters/hv_*` | `stealthvm_` 접두사 자체가 "stealth-aware kvm.ko" 지문 | 각 D1 패치의 `module_param(stealthvm_hv_X, ...)` → `module_param_named(hv_X, stealthvm_hv_X, ...)` 로 교체; 커널 C 심볼은 유지 | *(sysfs rename — module 변경 없음)* | `patches/kvm/hv-nested-fastpath-xmm.patch`, `hv-evmcs-trace-counter.patch`, `hv-enlighten-vmentry-mode.patch`, `hv-directhypercall-toggle.patch`, `hv-amd-nested-enlightened-tlb.patch` | shipped |
| UAPI rename: `KVM_GET_STEALTHVM_*` / `struct kvm_stealthvm_*` → `KVM_GET_HV_*` / `struct kvm_hv_*` (ioctl 번호 0xF9/0xFA 자체는 보존) | UAPI struct 이름이 `stealthvm_` 접두사 → `strings kvm.ko` 에서 노출 | struct typename + ioctl macro 만 rename; `_IOR` 인자 번호 (0xF9, 0xFA) 는 그대로 보존 → ABI break 없음 | *(UAPI rename — module 변경 없음)* | `patches/kvm/hv-evmcs-trace-counter.patch`, `patches/kvm/hv-enlighten-vmentry-mode.patch` | shipped |

### R13 — Build-correctness & cross-stack coherence

| vector | detection_surface | shaping_mechanism | module_file | patch_file | status |
|--------|-------------------|-------------------|-------------|------------|--------|
| Build-correctness: bare `@@` 훵크 마커 (mtrr-shaping / smm-latency / pmu-lbr) → `patch -p1` malformed-patch 거부 | 30 개 R5-R11 패치 중 3 종이 cumulative apply 시 거부 | R13 G08 가 3 종을 v6.6 base 로 재생성 + 나머지 25 종 재발행 (bare `@@` 재생성 자체는 R14 로 연기, R13 는 수치 fix 만) | `modules/08-kvm-patch.sh` | `patches/kvm/mtrr-shaping.patch`, `smm-latency.patch`, `pmu-lbr.patch` | deferred (R13 수치 fix → bare `@@` 재생성 R14) |
| KVM linkage: R11 D2/D5 externs + R12 D1 non-static 심볼이 "정의 없는 extern" → `=y` 빌드 link 실패 | kvm.ko `Undefined symbol: stealthvm_hv_fastpath_xmm, stealthvm_amd_persona, …` | `arch/x86/kvm/stealthvm_params.c` 신규 TU 에 R11 D2/D5 + R12 D1 non-static 정의 일괄 ship (R13 G05) | `modules/08-kvm-patch.sh` | `patches/kvm/00-stealthvm-params-def.patch` | shipped |
| QEMU helper symbols: v13-v17 이 `stealthvm_build_hmat/pptt/mcfg_base` 등 6 심볼을 호출하나 정의 없음 → `=y` 링크 실패 | `modules/09-qemu-acpi-hardening.sh` 적용 시 QEMU 빌드 실패 | `v12a-env-helpers.patch` (R13 G09 에서 `v12.5-env-helpers.patch` 로 ship, R24 F1 에서 collation-safe 이름으로 rename, R25 F2 에서 `modules/09-qemu-acpi-hardening.sh` 의 `gate_for` map 에 "-" 엔트리 추가하여 "미정의" 경고 제거) 로 env/hmat/srat/mcfg helper 정의 + v15 `stealthvm_build_pptt` 인자 교정 + v8 `_stub` 제거.  R25 F3 의 신규 `check-qemu-patch-module-wiring.sh` 가 gate_for 매핑을 매 CI 마다 정적 검증 | `modules/09-qemu-acpi-hardening.sh` | `patches/qemu-acpi/v12a-env-helpers.patch` | shipped |
| AMD persona unify: `stealthvm_amd_persona` 가 `cpuid.c` static + `svm.c` extern 의 두 저장소 → 서로 다른 persona cell 로 cross-TU 참조 실패 | AMD persona 가 cpuid 경로와 svm 경로에서 다른 값으로 응답 | `amd-cpuid-persona.patch` 의 static 제거 + `amd-msr-corpus.patch` 중복 정의 삭제 (extern 으로 통일) + AMD RAPL case range 축소 (0x298..0x29C 만) + CPPC alias 제거 (R13 G10) | `modules/34-amd-msr-shaping.sh`, `modules/36-amd-platform.sh` | `patches/kvm/amd-cpuid-persona.patch`, `patches/kvm/amd-msr-corpus.patch`, `patches/kvm/amd-rapl.patch`, `patches/kvm/amd-cppc.patch` | shipped |
