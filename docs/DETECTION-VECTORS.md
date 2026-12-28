# VM Detection Vectors — 안티치트 탐지 벡터 상세

## 탐지 축 × 안티치트 매트릭스

**런타임 판정은 UNVERIFIABLE이다.** Vanguard와 EAC 열의 ✅와 ⚠️는
기존 문서의 분류다. 이 검토에서는 제품별
검사 여부, 허용 정책, 탐지율 또는 패치의 효과를 측정하지 않았다.
`—`는 제품별 자료가 없다는 뜻이다.

| 탐지 벡터 | Vanguard (기존 분류) | EAC (기존 분류) | 저장소의 관련 항목 |
|-----------|:------------------:|:---------------:|-------------------|
| CPUID leaf 0x1 ECX[31] | ✅ 검사 | ✅ 검사 | `kvm=off` + Hyper-V |
| CPUID leaf 0x40000000 | ✅ 벤더 확인 | ✅ 벤더 확인 | 벤더 식별자 · 중첩 가상화 항목은 R12 D1e 참조 |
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
| 메모리 배치, PMU와 MSR | — | — | R5·R5.1 |
| Hyper-V MSR, 파티션과 vCPU 상태 | — | — | R6–R7.1 |
| VM UUID, 타이머와 마이그레이션 | — | — | R8–R9.1 · AR-34/35 검증 보류 |
| CPU 프로필과 ACPI 테이블 | — | — | R10·R11 · QEMU 11.0.3 체인 적용 확인, 빌드 미검증 |
| 중첩 가상화, Kconfig와 UAPI | — | — | R12·R12.1 · B09–B11 조건부 코드 확인 |
| 패치 형식과 공통 선언 | — | — | R13·R14 · 소스 이력 확인 |
| 정적 검사와 배포 차단 | — | — | [빌드 검증 범위와 한계](kvm-build-validation.md) |

[라운드별 상세 표](#round-details)는 각 항목의 소스와 패치 이력을 정리한다.
`shipped`는 해당 파일이 저장소에 포함됐다는 의미다. 적용, 컴파일, 링크,
부팅 또는 제품별 검증에 성공했다는 뜻으로 해석할 수 없다.

## CPUID 탐지 상세

CPUID 값만으로 실행 환경의 물리적 구성이나 특정 제품의 허용 여부를
확정할 수 없다. 이 문서에 인용한 값과 실제 게스트의 일치 여부는 미측정이다.

## 타이밍 채널

**UNVERIFIABLE (DV-16)** · 아래 수치는 과거 문서의 예시다. 측정 환경, 원시 표본,
반복 횟수와 분포가 제공되지 않아 성능 개선 폭이나 탐지 임계값으로 쓸 수 없다.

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
```

## TPM 탐지 체인

**UNVERIFIABLE (DV-16)** · 이번 검토에서는 게스트와 원격 검증기를 실행하지 않았다.
기존 예시의 제조사 문자열이나 인증서 유형만으로 서비스의 승인·거부를 단정할 수 없다.

| 검토 항목 | 이번 검토에서 확보하지 못한 증거 |
|-----------|----------------------------------|
| `TPM2_GetCapability` | 게스트가 반환한 제조사 속성 |
| EK 인증서 체인 | 실제 인증서, 신뢰 저장소와 체인 검증 결과 |
| `TPM2_Quote` | 서명, nonce, 측정값과 검증기 판정 |

## 기존 하드웨어 구성 예시

아래 구성별 탐지 결과와 호환성은 측정하지 않았다.

### Tier S

- CPU: AMD Ryzen 7/9 (Zen 3+) — IOMMU 그룹 분리 우수
- MB: ASUS/MSI X570/B550
- GPU: NVIDIA RTX 30xx/40xx (전용 2nd GPU)
- Storage: NVMe SSD ×2 (컨트롤러 passthrough)
- NIC: Intel I225-V (PCIe passthrough)
- USB: PCIe USB3 카드 (컨트롤러 passthrough)
- TPM: Infineon SLB9670 dTPM 2.0
- RAM: 32GB+ DDR4

### Tier A

- GPU: 단일 GPU + Looking Glass
- Storage: SATA SSD (sata bus로 연결)
- NIC: e1000e 에뮬레이션 + MAC 위조
- TPM: swtpm (소스 패치)

---

## R12–R13 소스 변경 확인

아래 표의 ✅는 해당 변경이 패치나 스크립트에 존재함을 뜻한다.
조건부 컴파일 결과와 런타임 노출 여부는 확인하지 않았다.

| 탐지 벡터 (Vector) | 노출 경로 (Surface) | 상태 (Status) |
|--------------------|---------------------|---------------|
| Hyper-V nested hypercall u64 status drift (HVCALL_POST_MESSAGE / RETRIEVE_DEBUG_DATA 범위) | `hv_fastpath_xmm` 통합 reject (R12 D1a) | ✅ R12 (fast-path classifier) |
| eVMCS clean_fields 0xFFFF VMware-Tools-in-nested 시그니처 | `hv_evmcs_trace` 카운터 + 0xFA ioctl (R12 D1b) | ✅ R12 (관측 전용) |
| DirectHypercall VP_ASSIST cache 타이밍 왕복 차 | `hv_directhypercall` 정책 디스패처 (R12 D1c) | ✅ R12 (fingerprint test mode 지원) |
| `enlighten_vmentry` 전환 횟수 관측성 | `hv_enlighten_vmentry_mode` 카운터 + 0xF9 ioctl (R12 D1d) | ✅ R12 (R12.1: mode 2 force-slow 제거) |
| AMD persona CPUID 0x4000000A EAX bit 22 (NESTED_ENLIGHTENED_TLB) 부재 | `hv_amd_nested_tlb` + vendor_rewrite 게이트 (R12 D1e) | ✅ R12 (AMD persona 전용 advertise) |
| B09/M19 · 모듈 파라미터 | `00-stealthvm-params-def.patch`의 D1 등록 5개 | ✅ 조건부 등록 확인 |
| B10 · 추적 이벤트 | DirectHypercall 및 VMENTRY 패치의 `TRACE_EVENT` | ✅ 조건부 정의 확인 |
| B11 · UAPI | 두 통계 ioctl의 선언, 분기 및 처리 코드 | ✅ 조건부 코드 확인 |
| B27 · TSX_CTRL 중복 case | `tsx-ctrl-write-shadow.patch`에 기존 case 삭제 행이 있음 | ✅ 변경 확인, 빌드 미검증 |
| B19 · 프로필 생성 | `modules/00-profile-env.sh`가 있고 `install.sh`에서 호출 | ✅ 연결 확인, 실행 미검증 |

---

<a id="round-details"></a>

## 라운드별 상세 표

각 행은 해당 라운드에서 다룬 문제와 소스 변경 이력을 요약한다.
`shipped`는 소스 포함 상태다. 과거 문제 설명과 설계 의도는 현재 제품의
관측 결과가 아니다. AR-34·AR-35의 한계와 AR-37의 경로 교정·적용 검증 범위는
[빌드 검증 문서](kvm-build-validation.md)에 별도로 기록했다. AR-37은 이전
include 경로와 v12a Meson·v1-amd-genoa SMBIOS 컨텍스트를 교정해 임시 QEMU
11.0.3 사본에서 22개 패치 순차 적용을 확인했으며, 컴파일·링크·런타임은
여전히 검증하지 않았다.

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
| VP_INDEX CRC collision (host boot time 기반 VP_INDEX 재사용) | RDMSR 0x40000002 (HV_X64_MSR_VP_INDEX) 이 여러 VM 에서 collide | VM별 해시 관련 코드 | `modules/17-hv-msr-hardening.sh` | `patches/kvm/hv-msr-shape.patch` | shipped |

### R7 — Hyper-V persona full

| vector | detection_surface | shaping_mechanism | module_file | patch_file | status |
|--------|-------------------|-------------------|-------------|------------|--------|
| VP_INDEX routing (HvCallGetVpIndexFromApicId) | HV hypercall 0x0046 이 upstream KVM 에서 unimplemented 반환 | R6.1 관련 코드 참조 | `modules/19-rdtsc-shaping.sh` | `patches/kvm/hv-persona-full.patch` | shipped |
| VP_ASSIST_PAGE (MSR 0x40000073) 레이아웃 부재 | RDMSR 0x40000073 매핑 후 page layout 검사 | VP_ASSIST_PAGE 전체 TLFS v8 layout (apic_assist, vtl_entry_reason, …) 구현 | `modules/19-rdtsc-shaping.sh` | `patches/kvm/hv-persona-full.patch` | shipped |
| TIME_REF_COUNT (MSR 0x40000020) 공유 anchor | 여러 VM 가 동일 host boot time anchor 를 읽음 | 파티션별 기준값 관련 코드 | `modules/19-rdtsc-shaping.sh` | `patches/kvm/hv-persona-full.patch` | shipped |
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
| VM UUID 인터페이스 | UUID 전달 및 초기화 | 패치의 선언과 사용자 공간 도구를 별도로 관리 | `modules/23-vm-uuid-plumbing.sh` | `patches/kvm/stealthvm-uuid-ioctl.patch` | shipped · AR-34/35 미검증 |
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
| AppArmor 정책 | 도구 접근 권한 | 로컬 정책 템플릿 | `modules/26-apparmor.sh` | 해당 없음 | shipped · 실행 미검증 |
| Anchor migration | 마이그레이션 전후 상태 | 관련 인터페이스와 도구 포함 | `modules/27-anchor-migration.sh` | `patches/kvm/anchor-migration.patch` | shipped · AR-35 미검증 |
| Sidechan MSRs (0x121 ARCH_CAPABILITIES-SRBDS / 0x123 등) 미shape | RDMSR 0x121 / 0x123 corpus 가 실제 silicon 과 다름 | per-silicon sidechan MSR shadow table 추가 (R9: 0x121/0x123 range 만; R10 에서 0x122 확장) | `modules/28-sidechan-msrs.sh` | `patches/kvm/sidechan-msrs.patch` | shipped |

### R9.1 — TSX_CTRL 및 프로필 정합성

| vector | detection_surface | shaping_mechanism | module_file | patch_file | status |
|--------|-------------------|-------------------|-------------|------------|--------|
| B27 · TSX_CTRL 중복 분기 | R9 및 R10 패치의 case 중복 이력 | R10 패치에 이전 case 삭제 행 포함 | 해당 없음 | `patches/kvm/tsx-ctrl-write-shadow.patch` | shipped · 소스 확인 |
| cross-group profile coherence (persona↔MSR↔ACPI) 미검증 | AMD persona + Intel MSR corpus 혼용 → persona mismatch 지문 | `profile-coherence.sh` 자체점검 스크립트가 persona vs MSR/ACPI/SMBIOS 교차검증, 불일치 시 `install.sh` 에서 bail-out | `modules/29-profile-coherence.sh` | *(해당 없음 — module/userspace only)* | shipped |

### R10 — Anchor-helper ABI, SPR nested, TSX_CTRL/MCU_OPT_CTRL, ACPI deep v7-v12

| vector | detection_surface | shaping_mechanism | module_file | patch_file | status |
|--------|-------------------|-------------------|-------------|------------|--------|
| Anchor-helper ABI | 사용자 공간과 커널의 자료형 호환성 | 선언만으로 ABI 호환성을 입증할 수 없음 | `modules/23-vm-uuid-plumbing.sh` | `patches/kvm/stealthvm-uuid-ioctl.patch` | shipped · ABI 미검증 |
| SPR (Sapphire Rapids) nested VMX capability mask 부재 | RDMSR 0x480..0x491 corpus 가 SPR silicon 에서 pre-SPR 값 반환 | SPR 전용 nested VMX mask 테이블 (R9 base 를 SPR SKU 로 확장) | `modules/24-fastpath-nested.sh` | `patches/kvm/nested-vmx-msr-mask-spr.patch` | shipped |
| TSX_CTRL write-shadow (MSR 0x122) 미shape | WRMSR 0x122 가 guest 에서 즉시 반영 → 실제 HW 는 bit 1 (TSX_CPUID_CLEAR) 쓰기 후 CPUID[7].EBX 재인식 | TSX_CTRL write-shadow: WRMSR 0x122 를 trap, bit mask 적용 후 CPUID 재shape | `modules/28-sidechan-msrs.sh` | `patches/kvm/tsx-ctrl-write-shadow.patch` | shipped |
| MCU_OPT_CTRL (MSR 0x123) shadow 미shape | RDMSR/WRMSR 0x123 가 silicon 별 HW ucode 패치 상태와 불일치 | per-silicon MCU_OPT_CTRL shadow table + stealthvm_vm_uuid 로 가짜 ucode state seed | `modules/28-sidechan-msrs.sh` | `patches/kvm/mcu-opt-ctrl-shadow.patch` | shipped |
| ACPI deep tables v7-v12 (MADT x2APIC / SRAT x2APIC affinity / MCFG base / OEM uniformity / DMAR cap mask / BERT+PPTT) | ACPI corpus probe 가 upstream QEMU 기본값 (기본 OEM/MCFG/BERT 누락) 감지 | QEMU ACPI 패치 v7-v12 번들: x2APIC MADT/SRAT, MCFG base 랜덤, OEM uniformity, DMAR cap mask, BERT+PPTT 추가 | `modules/31-acpi-deep-tables.sh` | `patches/qemu-acpi/v7-madt-x2apic.patch`, `v8-srat-x2apic-affinity.patch`, `v12b-mcfg-base.patch`, `v10-oem-uniformity.patch`, `v11-dmar-cap-mask.patch`, `v12-bert-pptt.patch` | shipped |

### R11 — AMD persona (Zen4/Zen5)

| vector | detection_surface | shaping_mechanism | module_file | patch_file | status |
|--------|-------------------|-------------------|-------------|------------|--------|
| AMD persona (Zen4/Zen5) 부재 — Intel-only shaping | CPUID 0x80000000+ 이 host vendor 이지만 persona 는 Intel (ADL/RPL) 로 응답 → 교차검증 실패 | `stealthvm_amd_persona` extern + Zen4/Zen5 전용 CPUID shaping + microcode revision + SMBIOS persona | `modules/33-amd-smbios.sh`, `modules/36-amd-platform.sh` | `patches/kvm/amd-cpuid-persona.patch`, `patches/kvm/amd-microcode-version.patch` | shipped · R13 G10 공통 선언 확인 |
| SMBIOS/ACPI deep AMD (Genoa/Siena SKU + IVRS/MCFG + Root Complex + PSP) | SMBIOS Type 0/1/2/4 이 Intel brand/manufacturer + ACPI IVRS 미포함 | AMD Genoa SMBIOS 프로필 + ACPI SRAT/HMAT/PPTT CCD 토폴로지 + IVRS cap mask + MCFG IVRS + Root Complex + PSP PCI 노드 | `modules/33-amd-smbios.sh`, `modules/35-amd-acpi-deep.sh` | `patches/qemu-smbios/v1-amd-genoa.patch`, `patches/qemu-acpi/v13-amd-srat-ccd.patch`, `v14-amd-hmat-ccd.patch`, `v15-amd-pptt.patch`, `v16-ivrs-cap-mask.patch`, `v17-amd-mcfg-ivrs.patch`, `patches/qemu-amd-pci/v1-amd-root-complex.patch`, `v2-amd-psp.patch` | shipped · QEMU 11.0.3 체인 적용 확인, 빌드 미검증 |
| AMD CPUID/MSR corpus (RAPL 0xC001029{9..C} / CPPC 0xC00102B0+ / microcode 0x8B) | RDMSR corpus 가 Intel MSR 로 응답하거나 silent-zero | AMD RAPL / CPPC / microcode MSR 별 shadow table + brand-resolved stepping | `modules/34-amd-msr-shaping.sh` | `patches/kvm/amd-msr-corpus.patch`, `patches/kvm/amd-rapl.patch`, `patches/kvm/amd-cppc.patch`, `patches/kvm/amd-microcode-version.patch` | shipped · R13 G10 소스 확인 |

### R12 — Hyper-V TLFS v9 nested enlightenments (D1a-e) + Kconfig gate

| vector | detection_surface | shaping_mechanism | module_file | patch_file | status |
|--------|-------------------|-------------------|-------------|------------|--------|
| D1a — Fast-path XMM hypercall classifier (HVCALL_POST_MESSAGE / RETRIEVE_DEBUG_DATA 범위에서 `fast=1` 미처리 → VMEXIT-userspace round-trip 지문) | nested hypercall fast path 에서 ~10us round-trip vs cycles-level fast reject | unified reject classifier: fast=1 on undefined-ABI codes 를 사전에 `HV_STATUS_INVALID_HYPERCALL_INPUT` 로 reject (no new HVCALL_*) | `modules/30-hv-v9-persona.sh`, `modules/32-hv-nested.sh` | `patches/kvm/hv-nested-fastpath-xmm.patch` | shipped |
| D1b — eVMCS clean_fields 전체 0xFFFF (VMware-Tools-in-nested 지문) | nested-VMX host 가 매 VMENTER 마다 16 bit 전체 set → 실제 KVM-on-KVM 과 구분 가능 | ENLIGHTENMENTSCONTROL (bit 15) 에 trace counter 배치 + UAPI 0xFA `KVM_GET_HV_EVMCS_STATS` 로 집계 (관측 전용) | `modules/32-hv-nested.sh` | `patches/kvm/hv-evmcs-trace-counter.patch` | shipped |
| D1c — DirectHypercall VP_ASSIST cache round-trip 타이밍 차 | opt-in 전/후 cache-hit 타이밍 분포 차이 | 2단계 policy dispatcher: mode 0 upstream, mode 1 trace 전용, mode 2 force-trap (cache-hit 통일); `bool` 반환 + 기존 u64 HV_STATUS_* 보존 | `modules/32-hv-nested.sh` | `patches/kvm/hv-directhypercall-toggle.patch` | shipped |
| D1d — enlighten_vmentry 전환 횟수 관측성 (fast ↔ slow path 전환 카운트 노출) | nested-VMX attacker 가 fast/slow 전환으로 VMENTER cost 차이 측정 | mode 1 observation-only counter + trace + UAPI 0xF9 `KVM_GET_HV_ENLIGHTEN_VMENTRY_STATE` (R12.1: mode 2 force-slow 제거 — slow-path 강제 자체가 fingerprint 가 되므로) | `modules/32-hv-nested.sh` | `patches/kvm/hv-enlighten-vmentry-mode.patch` | shipped |
| D1e — AMD persona CPUID 0x4000000A EAX bit 22 (NESTED_ENLIGHTENED_TLB) 부재 → bare-metal EPYC 과 불일치 | AMD persona 에서 CPUID 0x4000000A.EAX bit 22 가 0 | `stealthvm_hv_amd_nested_tlb` 모듈 param + vendor_rewrite 게이트: AMD persona 에서만 bit 22 를 OR | `modules/32-hv-nested.sh` | `patches/kvm/hv-amd-nested-enlightened-tlb.patch` | shipped |
| C1 · `CONFIG_KVM_HYPERV_STEALTH` | D1 관련 모듈 등록, 추적 이벤트와 UAPI | B09·B10·B11의 조건부 구문 확인. `=n`과 `=y` 결과 및 바이너리 동일성 미검증 | 해당 없음 | `patches/kvm/kconfig-hv-stealth.patch`, `00-stealthvm-params-def.patch` 및 D1 패치 | shipped · R13 G06 |

### R12.1 — sysfs / UAPI 이름 정규화

| vector | detection_surface | shaping_mechanism | module_file | patch_file | status |
|--------|-------------------|-------------------|-------------|------------|--------|
| sysfs 이름 변경 | 모듈 파라미터 | 공통 패치에 D1 등록이 모여 있음 | 해당 없음 | `patches/kvm/00-stealthvm-params-def.patch` | shipped |
| UAPI 이름 변경 | ioctl 선언 | 코드에 선언이 있음. ABI 호환성은 미검증 | 해당 없음 | `patches/kvm/hv-evmcs-trace-counter.patch`, `patches/kvm/hv-enlighten-vmentry-mode.patch` | shipped |

### R13–R14 — 빌드 관련 수정 이력

| vector | detection_surface | shaping_mechanism | module_file | patch_file | status |
|--------|-------------------|-------------------|-------------|------------|--------|
| 패치 헤더 재생성 | 범위가 없는 `@@` 표기 | R14 (`e435095`) 이후 지정된 세 파일의 범위 헤더는 각각 4·4·7개. KVM 패치 전체에서 단독 `@@` 0건 | `modules/08-kvm-patch.sh` | `patches/kvm/mtrr-shaping.patch`, `smm-latency.patch`, `pmu-lbr.patch` | shipped · R14 형식 확인 |
| KVM 공통 심볼 | 외부 선언과 정의 | R13 G05 공통 정의 포함. S5가 이름을 대조하는 범위에서 미정의 항목 0건 | `modules/08-kvm-patch.sh` | `patches/kvm/00-stealthvm-params-def.patch` | shipped · 링크 미검증 |
| QEMU 공통 함수 | R13 G09 소스 이력 | 공통 함수 패치가 있고 v8에는 로컬 `_stub` 정의와 호출도 남아 있음. 식별자 검사로 시그니처나 링크를 확정할 수 없음 | `modules/09-qemu-acpi-hardening.sh` | `patches/qemu-acpi/v12a-env-helpers.patch`, `v8-srat-x2apic-affinity.patch` | shipped · QEMU 11.0.3 적용 확인, 링크 미검증 |
| AMD 공통 선언 | 중복 정의 이력 | R13 G10 공통 저장소 및 외부 참조 확인 | `modules/34-amd-msr-shaping.sh`, `modules/36-amd-platform.sh` | `patches/kvm/amd-cpuid-persona.patch`, `patches/kvm/amd-msr-corpus.patch` | shipped · 링크 미검증 |

### R23 — CPUID timing leaves (0x15/0x16/0x1F), HV reference-TSC, RDTSC exit-class, INVD/WBINVD cache fidelity

`status` 범례:
**shipped (QEMU/libvirt)** = 커널 재빌드 없이 표준 QA 프로파일에서 활성(QEMU/libvirt 측,
stock kvm.ko).
**표준 기본 (kernel build)** = 표준 프로필 기본값(`KVM_PATCH=true` + `STEALTHVM_KVM_BUILD=1`)이
설치 중 패치된 kvm.ko 를 빌드·설치·적재한다. 빌드/설치 실패는 module 08 에서 fail-closed(die)
— stock kvm.ko 로의 조용한 fallback 없음. 이 툴킷 환경에는 커널 빌드 능력이 없어
compile/boot/hardware-timing 은 미검증이며, 승인된 격리 Linux 빌드 호스트에서 확정된다
(아래 "패치된 kvm.ko 빌드 (표준 프로필 기본)" 참조).

| vector | detection_surface | shaping_mechanism | module_file | patch_file | status |
|--------|-------------------|-------------------|-------------|------------|--------|
| CPUID 0x1F (v2 Extended Topology) 부재 — 최신 Intel host-passthrough 에서 0xB 만 있고 0x1F 가 없으면 bare-metal 과 불일치 | 게스트 CPUID.0:EAX≥0x1F 를 광고하는 Intel 호스트에서 leaf 0x1F 전부 0 | QEMU `-global host-x86_64-cpu.x-force-cpuid-0x1f=on` (stock-QEMU prop) 로 libvirt 단일 `<cpu>` 에 0x1F 방출. PR #31 SKU 레지스트리 판단(`CPUID_1F_MODE=auto` → 0x1F-capable SKU, 즉 Intel 12세대+ 에만; `force\|on` 강제; `off\|no` 미적용; AMD force 는 fail-closed). die/cluster 수를 부풀리지 않고 0xB 와 일관된 토폴로지만 노출 | `modules/06-xml-generate.sh` (`sku_cpuid_1f_decision`), `lib/sku-topology.sh` 레지스트리 | *(QEMU stock prop — no kernel patch)* | shipped (기본 ON, QEMU-side) |
| HV reference-TSC page — Hyper-V 가장 persona 가 0x40000000 features 에 reference-TSC page 를 광고하면 VM-공유 TSC page 가 per-vCPU TSC offset 보정(rdtsc-flatten)을 무력화 | reference-TSC page 활성 시 게스트가 per-vCPU offset 과 다른 VM-공유 timestamp 로 역산 → 보정 no-op | 기본 `HV_POLICY=hidden` — HV persona/reference-TSC page 미방출. per-vCPU TSC offset 보정이 유효해지고 HV 벤더 시그니처도 제거. (`features` 모드를 선택하면 `<hyperv>` + reference-TSC 로 Windows enlightenment 를 얻지만 RDTSC 보정과 비호환임을 감수) | `modules/06-xml-generate.sh` (`resolve_hv_policy`) | *(policy — HV persona 패치 미적용)* | shipped (기본 hidden) |
| CPUID 0x16(Processor Frequency)·0x15(TSC/crystal) = 0 — host-passthrough 인데 base/max/bus MHz, TSC/crystal ratio 가 전부 0 | 물리 CPU 는 0x15/0x16 non-zero; KVM upstream 은 0 | 패치된 kvm.ko 가 host 의 real 0x15/0x16 을 forwarding (guest max basic leaf + host 지원 경계 존중, 명시적 guest entry 우선, 미지원 시 0 창작 안 함). `cpuid_timing_passthrough` param(`stealthvm_params.c` 단일 소스), 커널 기본 0=upstream; module 08 이 빌드 성공 후 `options kvm cpuid_timing_passthrough=1` 기록 | `modules/08-kvm-patch.sh` (modprobe.d writer) | `patches/kvm/cpuid-timing-passthrough.patch` | 표준 기본 (kernel build) |
| RDTSC/RDTSCP ↔ CPUID VMEXIT 보정 불일치 — RDTSC 는 보정되나 CPUID round-trip host-gap 이 남아 둘의 delta 가 VM-특유, 혹은 과보정으로 음수/고정 delta | RDTSC/CPUID 교차 측정에서 host-gap 누출 또는 음수/고정 delta | rdtsc-flatten host-gap accounting(Linux v6.6 `l1_tsc_offset` 경로) + exit-class: 비싼 flush exit 는 보정에서 제외(special-exit)하여 실제 비용을 게스트 TSC 에 남김, 단조성 보존. module 19 가 `stealthvm_rdtsc_hide_vmexit=1` 기록 | `modules/19-rdtsc-shaping.sh` | `patches/kvm/rdtsc-flatten.patch` | 표준 기본 (kernel build) |
| INVD/WBINVD NOP — noncoherent-DMA 없는 일반 VM 에서 게스트 INVD 는 NOP, WBINVD 는 flush 없이 반환 → 캐시 미-무효화 + ~고정 vmexit 타이밍 | WBINVD 후 캐시-미스 타이밍 부재 + ~32-cycle 고정 delta | 패치된 kvm.ko 가 모든 게스트 INVD/WBINVD 에 host-safe `wbinvd_on_all_cpus()`(writeback+invalidate) 실행 — raw `invd()` 절대 미사용; `need_emulate_wbinvd` early-return 이전에 수행(일반 VM 도 flush); special-exit 로 RDTSC 보정 제외해 실제 캐시-미스 비용 노출. `stealthvm_cache_fidelity` param 기본 0=upstream; module 19 가 `STEALTHVM_CACHE_FIDELITY=true` 일 때 `stealthvm_cache_fidelity=1` 기록 | `modules/19-rdtsc-shaping.sh` | `patches/kvm/invd-wbinvd-fidelity.patch` | 표준 기본 (kernel build) |

INVD 잔여 차이(정직한 한계): 게스트 INVD 는 "writeback 없는 무효화"를 의도하지만, 호스트의
수정(dirty) 라인을 선별적으로 버리는 host-safe 방법이 없으므로 writeback+invalidate 로
근사한다. 즉 게스트가 버리려던 수정 라인은 먼저 writeback 된다 — 호스트 안전과 맞바꾼
의도적 근사이며 `pr_debug_ratelimited` 로 INVD/WBINVD 를 구분 로깅한다. 또한
`wbinvd_on_all_cpus()` 는 호스트 전 CPU 캐시를 flush 하므로 게스트가 WBINVD 를 남발하면
noisy-neighbor 성능 영향이 있다(`STEALTHVM_CACHE_FIDELITY=false` 로 opt-out 가능).

#### 패치된 kvm.ko 빌드 (표준 프로필 기본)

위 "표준 기본 (kernel build)" 세 벡터(0x15/0x16 forwarding, RDTSC exit-class,
INVD/WBINVD flush)는 패치된 kvm.ko 를 요구한다. 표준 프로필 기본값은 이제
`KVM_PATCH="true"` + `STEALTHVM_KVM_BUILD="1"` 이다(`stealthvm.conf.example`). 일반 설치
흐름(`sudo ./install.sh --full` 또는 모듈 08 직접 실행)이 다음을 수행한다:

1. **preflight 통과.** `install.sh` 의 `run_preflight_gate` → `self_check` →
   `tests/check-build-unverified-artifacts.sh` 가 표준 기본값에서 통과한다. 새 정책:
   정적으로 검출 가능한 구조 결함(AR-34/AR-37)과 읽을 수 없는 입력은 **항상 차단**하지만,
   정적 결함이 없고 `STEALTHVM_KVM_BUILD=1` 로 **설치 중 실제 빌드를 수행하는 경로**는 사전
   증빙 파일 없이 통과시키고 빌드 성패는 module 08 의 실제 `make` 가 판정한다. 빌드만 생략
   하고 검토만 하는 경로(`STEALTHVM_KVM_BUILD=0`)는 여전히
   `STEALTHVM_BUILD_VERIFIED_RECORD` 증빙 파일을 요구한다. **어떤 분기에서도 정적 결함은
   증빙 파일로 우회되지 않는다.**
2. **module 08: 패치 적용 + 빌드 + 설치 + depmod + param.** 전체 KVM 패치 시리즈(39개)를
   priority 순서로 적용하고(실패 시 백업 롤백, fail-closed), `make -C <src>
   M=arch/x86/kvm modules` 로 kvm.ko 를 빌드, `/lib/modules/$(uname -r)/updates/` 에
   vermagic 확인 후 설치, `depmod -a`, `/etc/modprobe.d/kvm-stealthvm-cpuid16.conf` 에
   `options kvm cpuid_timing_passthrough=1` 기록. 빌드/설치/툴체인 실패는 `die`
   (fail-closed, AR-29/AR-31) — 조용한 stock-kvm.ko fallback 없음, 깨진 빌드에 대한 성공
   보고 없음.
3. **module 19: RDTSC + 캐시 충실도 param.** `/etc/modprobe.d/kvm-stealthvm-r7.conf` 에
   `options kvm stealthvm_rdtsc_hide_vmexit=1`(+ `STEALTHVM_CACHE_FIDELITY=true` 이면
   `stealthvm_cache_fidelity=1`)을 기록하고, sysfs/`stealthvm-rdtsc-shape.service` 로
   per-seed 값을 적용(둘 다 param 존재를 self-guard).
4. **재적재.** 재부팅 또는 `modprobe -r kvm_intel kvm_amd kvm && modprobe kvm_intel`
   (또는 `kvm_amd`) 후 패치된 kvm.ko 가 적재된다.

빌드 전제(커널 헤더/소스, `gcc/make/bc/cpio/flex/bison/elfutils-libelf/openssl`, `patch`)가
없으면 module 08 이 `die` 한다(fail-closed). 전체 39-패치 시리즈가 module 08 priority
순서대로 `patch -p1 -F3 -N` 로 pristine linux-6.6 에 **전부 clean 적용**됨을 확인했다
(apply-only; compile/link/boot 은 빌드 호스트에서 검증). 개별 R23 커널 벡터의 적용/구조
게이트: `tests/check-kvm-cpuid16-forward.sh`, `tests/rdtsc-flatten-accounting-test.sh`,
`tests/check-invd-wbinvd-fidelity.sh`.

**AR 상태(정직한 분리):**

* **AR-34** `patches/kvm/stealthvm-uuid-ioctl.patch` — `kvm_vm_ioctl()` 본문 안의 함수/파일
  범위 정의 문제는 **PR #30 에서 교정**되어 함수·자료가 파일 범위로 이동했고,
  `check-build-unverified-artifacts.sh` 의 `detect_ar34` 가 더 이상 발화하지 않는다
  (정적 heuristic 통과; 실제 compile 은 빌드 호스트에서 module 08 의 `make` 가 판정).
* **AR-35** `templates/stealthvm-anchor-helper.c`, `templates/stealthvm-set-vm-uuid.c` —
  별도 프로세스 helper 의 cross-mm 제약(VM 생성 mm 과 다른 호출자에게 `-EIO`)은 **아직
  미해결된 별도 설계 이슈**이다. helper 는 컴파일되고 실패 시 명시적으로(exit 4, errno)
  종료하며 쿠키를 성공 시에만 unlink 하므로 설치를 깨지 않는다(best-effort). 이 제약은
  표준 커널 빌드 경로와 **분리**되어, AR-35 만을 이유로 기본 설치를 막지 않는다. 게이트
  에서 helper 배포 증빙은 별도 opt-in(`STEALTHVM_UUID_HELPER_DEPLOY=true`)으로만 요구
  된다(기본 off → AR-35 를 unresolved 로 가시화하되 비차단). 모듈 23/27 은
  `STEALTHVM_VM_UUID_ENABLE`/`STEALTHVM_ANCHOR_MIGRATION_ENABLE` 로 helper 를 설치한다.
* **AR-37** `patches/qemu-acpi/*` 등 — QEMU 11.0.3 이 재배치한 `#include` 경로는 **PR #30
  에서 교정**됨(`hw/core/boards.h`, `system/numa.h`, `hw/core/qdev-properties.h`,
  `system/memory.h`). `QEMU_ACPI_BUILD` 기본값은 `false`(이번 범위 밖)이며, true 로
  선택하면 AR-37 정적 게이트가 여전히 적용된다.
