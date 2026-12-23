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
