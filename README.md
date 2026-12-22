# StealthVM

**Anti-Detect VM Builder** — KVM/QEMU 가상 머신 자동 구축 도구

> 커널 보안 연구·견고성 분석을 위한 테스트베드 환경 구축 자동화

## Overview

기존 도구(AutoVirt 등)가 커버하지 못하는 **8대 VM 탐지 축**을 모두 대응합니다:

| 탐지 축 | 대응 | 모듈 |
|---------|------|------|
| CPUID (hypervisor bit, vendor) | KVM 숨김 + Hyper-V enlightenment | XML Generator |
| MSR (KVM 전용 레지스터) | ignore_msrs + PV enforce | Base Setup |
| 타이밍 (RDTSC VM exit) | CPU 핀닝 + hugepages + TSC passthrough | Performance |
| 하드웨어 (PCI/USB) | GPU/NVMe/NIC/USB 풀 passthrough | XML Generator |
| 펌웨어 (SMBIOS/ACPI/DMI) | SMBIOS 위조 + OVMF ACPI OEM 패치 | OVMF Build + XML |
| 레지스트리/WMI | 게스트 클린업 스크립트 | Guest Scripts |
| TPM/측정부팅 | swtpm 제조사 위조 + 물리 TPM passthrough | TPM Setup |
| 메모리/하이퍼바이저 | Hyper-V 행세 + KVM 소스 패치 | KVM Patch |
| **메모리 레이아웃** | E820 overlay + ECAM/PCI hole 랜덤화 + MTRR/PAT/SMRR/SMM/PMU/LBR shaping | **R5 (모듈 14/15)** |
| **타이밍 / HV MSR / IOMMU** | TSC/LAPIC/HPET 일관성 + Hyper-V enlightenment MSR shaping + DMAR/IVRS 생성 | **R6.1 (모듈 16/17/18)** |
| **RDTSC / PCI 토폴로지 / HV persona** | RDTSC bimodal jitter 평탄화 + TSC_DEADLINE VMX preemption-timer + PCI topology↔RMRR BDF 교차검증 + DSDT ACPI0030/AMDI0030 + Hyper-V TLFS v8 persona (HvCallGetVpIndexFromApicId, VP_ASSIST_PAGE, TIME_REF_COUNT, sgdt stub) | **R7.1 (모듈 19/20)** |
| **Preempt-timer / pcihp / VM_UUID / MSR #GP** | VMX preemption-timer VMEXIT fire-latency, pcihp AML 식별자 제거, KVM_SET_STEALTHVM_VM_UUID ioctl + libvirt hook, MSR #GP selective shaping (HW whitelist) | **R8.1 (모듈 21/22/23)** |

## Quick Start

```bash
# 1. 클론
git clone https://github.com/Ranile053/StealthVM.git
cd StealthVM

# 2. 설정 파일 생성 및 편집
cp stealthvm.conf.example stealthvm.conf
nano stealthvm.conf    # 하드웨어에 맞게 수정

# 3. 실행 (대화형 메뉴)
chmod +x install.sh
./install.sh

# 또는 전체 자동 설치
sudo ./install.sh --full
```

## Requirements

### 하드웨어
- **CPU**: AMD-V (SVM) 또는 Intel VT-x + VT-d (IOMMU) 지원
- **GPU**: 패스스루용 별도 dGPU (NVIDIA/AMD) + 호스트용 iGPU 또는 2nd GPU
- **RAM**: 32GB+ 권장 (게스트 16GB + 호스트 + hugepages)
- **저장장치**: NVMe SSD ×2 권장 (각각 호스트/게스트 전용)

### 소프트웨어
- **OS**: Arch Linux (기본), Debian/Ubuntu, Fedora, openSUSE
- **커널**: Linux 5.15+ (VFIO, hugepages 지원)

## Project Structure

```
StealthVM/
├── install.sh                 # 메인 런처 (대화형 메뉴)
├── stealthvm.conf.example     # 설정 파일 템플릿
├── lib/
│   └── common.sh              # 공통 유틸리티
├── modules/
│   ├── 01-base-setup.sh       # KVM/QEMU/libvirt 패키지 설치
│   ├── 02-iommu-vfio.sh       # IOMMU + VFIO 설정 + initramfs
│   ├── 03-ovmf-build.sh       # 커스텀 OVMF 빌드 (ACPI OEM 패치)
│   ├── 04-tpm-setup.sh        # swtpm 설정 + 제조사 위조 (R4-D4 확장)
│   ├── 05-performance.sh      # CPU 핀닝, hugepages, 거버너 (R4-D4 커널 cmdline/NUMA)
│   ├── 06-xml-generate.sh     # 안티디텍트 libvirt XML 생성기 (R4 D1+D2+D3+D4 통합)
│   ├── 07-deploy.sh           # VM 디스크 생성 + 정의 + 시작
│   ├── 08-kvm-patch.sh        # KVM 소스 패치 (고급)
│   ├── 09-qemu-acpi-hardening.sh  # QEMU 소스 ACPI 하드닝 (AML 랜덤화·host OEM)
│   ├── 10-smbios-hardening.sh # R4-D1: Types 0/1/2/3/4/11/17/22 완전 하드닝 + 월별 프로필
│   ├── 11-cpuid-hardening.sh  # R4-D2: 벤더/토폴로지/brand 교차검증 + PV-MSR enforce
│   ├── 12-nic-hardening.sh    # R4-D3: OUI 풀 랜덤 MAC + macvtap passthrough + virtio 블랙리스트
│   ├── 13-tpm-timing-deep.sh  # R4-D4: libtpms 재빌드 + EK cert + PCR0 + 응답 지연 + GRUB
│   ├── 14-memory-layout-hardening.sh  # R5-D1+D3: E820 overlay + ECAM/PCI hole 랜덤화
│   ├── 15-pmu-lbr-hardening.sh        # R5-D2+D4: MTRR/PAT/SMM/PMU/LBR MSR shaping
│   ├── 16-timing-hardening.sh         # R6-D1: TSC/CPUID 0x15-0x16/ARAT/HPET 일관성
│   ├── 17-hv-msr-hardening.sh         # R6-D2: Hyper-V MSR shaping + 비밀 salt + systemd-apply
│   └── 18-iommu-acpi.sh               # R6-D3: DMAR/IVRS + per-seed RMRR/BDFs
├── patches/
│   ├── qemu-acpi/             # QEMU ACPI v2+v3 패치 번들 + DSL 템플릿
│   ├── qemu-memory/           # R5-D1+D3: e820-normalize + pci-hole-randomize (qemu v11.0.3)
│   └── kvm/                   # R5-D2+D4: mtrr-shaping + smm-latency + pmu-lbr (linux 6.6+)
├── scripts/
│   ├── acpi/                  # aml_randomizer.py / strip_iasl_banner.py / spoof_acpi.sh
│   └── probe/                 # R5 자체점검 (mtrr-pat-check.sh)
├── templates/
│   ├── hooks/
│   │   └── qemu               # libvirt QEMU 훅 스크립트
│   └── tpm/                   # R4-D4: EK 인증서 주입, PCR0 reference, TPM 응답 지연 주입기
│       ├── ek-cert-inject.sh
│       ├── pcr0-reference.sh
│       └── latency-inject.rs
├── guest/
│   ├── verify.ps1             # 게스트 내 탐지 벡터 검증
│   └── cleanup.ps1            # 게스트 VM 아티팩트 제거
└── docs/
    ├── DETECTION-VECTORS.md   # 탐지 벡터 상세 문서
    └── research/              # AutoVirt ACPI 분석 보고서 + R1→R2→R3 변경 이력
```

## Modules

### 01 — Base Setup
KVM, QEMU, libvirt, swtpm 등 기본 패키지를 설치하고 KVM 모듈 옵션(`ignore_msrs`, `report_ignored_msrs`)을 설정합니다.

### 02 — IOMMU / VFIO
IOMMU 커널 파라미터, VFIO 모듈 로딩, GPU vfio-pci 바인딩, initramfs 갱신을 자동화합니다. CPU 격리(`isolcpus`)와 hugepages 커널 파라미터도 여기서 설정합니다.

### 03 — Custom OVMF Build
edk2 소스에서 OVMF 를 직접 빌드합니다. **핵심**: ACPI 테이블의 OEM ID 를 `BOCHS`/`BXPC` 에서 실제 OEM 값(`ALASKA`/`AMI` 등)으로 패치합니다. Secure Boot + TPM 2.0 + SMM 활성화.

### 04 — TPM Setup
swtpm 초기화 및 제조사 ID 위조를 수행합니다. 옵션으로 libtpms 소스를 패치하여 `TPM_PT_MANUFACTURER` 반환값을 실제 TPM 칩 벤더(Infineon/STMicro/Intel/AMD)로 변경합니다.

### 05 — Performance
CPU 핀닝(vcpupin), hugepages 할당, IRQ 어피니티 조정, CPU 거버너 설정, cgroup 슬라이스 생성을 수행합니다. **타이밍 사이드채널 완화**의 핵심 모듈입니다.

### 06 — XML Generator (핵심)
모든 안티디텍트 설정이 반영된 완전한 libvirt 도메인 XML 을 생성합니다:
- SMBIOS 전체 위조 (Type 0/1/2/3/4/17)
- Hyper-V enlightenment 전체 활성화
- KVM hidden state
- CPU host-passthrough + invtsc
- GPU/NVMe/NIC/USB passthrough
- TPM 2.0 (swtpm 또는 passthrough)
- virtio 디바이스 완전 제거
- `nodefaults` + 최소 에뮬레이션

### 07 — Deploy
가상 디스크 생성, swtpm 시작, VM 도메인 정의, libvirt 훅 설치, Windows ISO 연결, VM 시작을 자동화합니다.

### 08 — KVM Patch (고급)
KVM 소스 패치 가이드를 제공합니다:
- CPUID Hyper-V MaxLeaf 제한
- KVM PV MSR 완전 차단 (enforce_cpuid = true)
- steal time 보고 비활성화

### 09 — QEMU ACPI 하드닝 (R3, 고급)
QEMU 소스를 직접 패치하여 ACPI 표면 지문을 제거합니다. AML 바이트 랜덤화, 누락된 테이블(HPET/MCFG/WAET 등) 보강, host OEM ID 이식, AML SHA256 해시 검증, TPM2 EventLog 플레이스홀더, DMAR/IVRS placeholders 등을 수행합니다.

### 10 — SMBIOS 완전 하드닝 (R4-D1, 신규)
Types 0/1/2/3/4/11/17/22 를 QEMU `-smbios` + libvirt sysinfo 로 완전 채웁니다. 월별 노트북 프로필 로테이션(Dell XPS 15 9510 / Lenovo ThinkPad T14 G3 / HP EliteBook 840 G9 / Samsung Galaxy Book 3 Pro) + `Default string`·`00000000`·`To be filled by O.E.M.` placeholder 검사. SMBIOS_SEED 로 재현 가능한 serial 생성.

### 11 — CPUID 심화 은닉 (R4-D2, 신규)
`host-passthrough` + preflight 교차검증: 호스트 CPU vendor ↔ `CPUID_VENDOR` ↔ `SMBIOS_CPU_MANUFACTURER` 가 일치해야 통과. VM_SOCKETS×VM_CORES×VM_THREADS 가 CPUID_BRAND 의 코어수와 일치해야 통과. 결과로 `-cpu host,kvm-pv-enforce-cpuid=on,model-id=...,tsc-frequency=...,-kvmclock,-kvm-asyncpf,...` 를 06 이 생성합니다.

### 12 — NIC 하드닝 (R4-D3, 신규)
IEEE MA-L 검증된 OUI 풀(Intel/Realtek/Broadcom/Lenovo)에서 랜덤 선택하여 MAC 생성. 물리 Ethernet 감지 시 `macvtap` passthrough, 없으면 e1000e 폴백. virtio-net 은 블랙리스트 — 06 의 `validate_xml()` 이 전수 재검사.

### 13 — TPM / 타이밍 심화 (R4-D4, 신규)
`TPM_PT_MANUFACTURER` 를 libtpms 재빌드로 실제 Infineon/STM/Nuvoton/Intel/AMD 값으로 교체 (설치 직후 `tpm2_getcap` readback 검증). EK 인증서 주입(`templates/tpm/ek-cert-inject.sh`), PCR0 reference 시드(`templates/tpm/pcr0-reference.sh`), 응답 지연 주입기(`templates/tpm/latency-inject.rs` -> LD_PRELOAD). 커널 cmdline 에 `tsc=reliable` + `isolcpus` + `hugepages` 삽입(선택적).

## Guest Scripts

Windows 게스트에서 실행하는 PowerShell 스크립트:

### verify.ps1
VM 탐지 벡터 10개 축을 자동 점검하고 통과율을 표시합니다:
- SMBIOS/WMI, ACPI 테이블, PCI 디바이스, 디스크/네트워크
- 레지스트리, 드라이버, TPM, Secure Boot, 타이밍

### cleanup.ps1
VM 아티팩트를 자동 제거합니다:
- VirtIO/QEMU 드라이버 잔여물
- 레지스트리 VM 흔적
- Guest Agent 서비스
- 유령 디바이스/드라이버 패키지

## Configuration

`stealthvm.conf.example` 을 복사하여 편집합니다. 주요 설정:

```bash
# 물리 머신의 dmidecode 출력으로 채울 것
SMBIOS_SYS_MANUFACTURER="ASUSTeK COMPUTER INC."
SMBIOS_SYS_PRODUCT="ROG STRIX B550-F GAMING"

# GPU passthrough BDF (lspci -nn | grep VGA)
GPU_PCI="01:00.0"

# NVMe passthrough (lspci -nn | grep NVMe)
NVME_PCI="03:00.0"

# CPU 핀닝 (lscpu -e 로 토폴로지 확인)
GUEST_CPUS="4-11"
HOST_CPUS="0-3"
```

## vs AutoVirt

| 기능 | AutoVirt | StealthVM |
|------|:--------:|:---------:|
| 패키지 설치 | ✅ | ✅ |
| GPU passthrough | ✅ | ✅ |
| CPUID 숨김 | ✅ | ✅ |
| **SMBIOS 위조** | ❌ | ✅ |
| **ACPI OEM 패치** | ❌ | ✅ |
| **Hyper-V enlightenment** | ❌ | ✅ |
| **NVMe/NIC/USB passthrough** | ❌ | ✅ |
| **CPU 핀닝/hugepages** | ❌ | ✅ |
| **TPM 제조사 위조** | ⚠️ 기초 | ✅ |
| **KVM 소스 패치** | ❌ | ✅ |
| **게스트 검증/클린업** | ❌ | ✅ |
| **libvirt 훅** | ❌ | ✅ |
| **E820 overlay + ECAM 랜덤화** | ❌ | ✅ R5 |
| **MTRR/PAT/SMRR/SMM 지터/PMU/LBR shaping** | ❌ | ✅ R5 |

## R5 → R5.1 (2025-12)

**Correctness fixes**
- `apply_r5_kvm_patches` now uses a `cp -al` hardlink shim instead of
  symbolic-link trickery. The old shim never resolved `patch -p1` paths
  and GNU patch's atomic-rename would have overwritten the links anyway,
  so all three R5 KVM patches silently did nothing. Hardlinks give patch
  real files to replace; only patched files get new inodes.
- `write_modprobe_conf` now detects the host CPU vendor and only emits
  `options kvm_amd enable_lbrv=...` on AMD. `enable_lbrv` is a SVM-only
  module parameter, so R5 on Intel hosts produced a modprobe rejection
  that silently disabled the whole R5 modprobe stanza.

**Fingerprint depth**
- SMRR_PHYSBASE/PHYSMASK pulled from an 8-entry Intel BIOS 2019-2024
  TSEG pool with size-matched PHYSMASK (no more 0xAB800000 constant).
- TURBO_RATIO_LIMIT bins are now per-SKU and monotonically non-increasing
  across core-count boundaries (no more flat 8-byte fill).
- IA32_PERF_CAPABILITIES is dispatched per CPUID brand to the
  microarchitecture-correct value (SKL / ICL+ / ADL+).
- MTRRCAP VCNT and WC are dispatched per microarch; AMD Zen2+ correctly
  reports WC=1 (R5 forced WC=0).
- pci-hole64-size is now drawn from power-of-2 {32, 64, 128} GiB only;
  real UEFI firmware never reports 47 or 91 GiB.
- ECAM base is vendor-matched: AMD hosts get {0xE0, 0xF0}_000000 only.
- SMI entry latency is now a heavy-tailed three-bucket mixture
  (85% @ 5-15us, 10% @ 50-200us, 5% @ 500-2000us), not a flat 20-50us.
- `STEALTHVM_MEMLAYOUT_NO_RESMEM_END` is tri-state (on/off/auto);
  `auto` falls back to stock, closing the inverse fingerprint.


## R6.1 — 타이밍 / HV MSR / IOMMU ACPI 하드닝

R6.1은 R6 검증자가 짚은 5개 블로커와 5개 신규 지문을 봉합한 번들입니다.

### 블로커 수정

1. **module 06 source order** — `lib/common.sh` 소스가 die/warn 호출 블록 **이전**으로 이동
2. **invalid `pmttmr` timer 제거** — libvirt 스키마 밖. ACPI PM 타이머 부재는 QEMU 측 ACPI 패치에서 처리
3. **TSC single authority** — 모듈 17이 CPUID 0x16 재유도를 중단, 모듈 16의 `/opt/stealthvm/tsc-env` HOST_TSC_HZ를 소스로 함
4. **ARAT 동적 정책** — host ARAT=1에서만 require, 0에서는 disable. HPET 존재와 짝맞춤
5. **`apply_qemu_patches` 재구성** — 정의되지 않은 헬퍼를 호출하는 대신 모듈 09 재실행으로 위임

### 새 지문 수정

1. **RMRR 범위 시드 유도** — USB base {0x9B..0xA2}_000000, iGPU base {0x79..0x7F}_000000 pool에서 sha256(seed|rmrr|tag)로 선택. BDF도 벤더별 분기
2. **DMAR Flags 분포** — brand별 ADL/RPL/SKX/CLX/ICX/AMD 분류 후 Flags를 분포 추첨
3. **Hyper-V 하이퍼콜 페이지 지터** — NOP 인코딩 permutation + prologue 길이 3-16바이트 + 중간 slack NOPs + 랜덤 tail padding. SHA256이 per-seed 유일
4. **Salt 비밀화** — `/etc/modprobe.d/`에서 제거, `/etc/stealthvm/hv-salt` (0400 root) + `stealthvm-hv-salt.service`가 sysfs로 push
5. **env 스키마 통합** — 모듈 16/17/18/06이 `/opt/stealthvm/{tsc-env,hv-env,iommu-env}`를 일관된 네이밍으로 공유


## R7.1 — RDTSC + PCI 토폴로지 + HV persona (2026-12-21)

R7.1 완성. R7 draft 의 8개 blocker 중 치명적인 3개가 봉합됐고 교차검증 2건이 반영됐다.

### BLOCKER 1 — rdtsc-flatten WRMSR/RDMSR 불변 보존
`arch/x86/kvm/x86.c` 의 post-exit hide hook 이 `MSR_IA32_TSC` WRMSR/RDMSR VMEXIT 에서는 `l1_tsc_offset` 를 건드리지 않도록 세 단계 gate 추가:
- `kvm_set_msr_common`/`kvm_get_msr_common` 의 `MSR_IA32_TSC` case 에서 per-vcpu flag `stealthvm_rdtsc_tsc_msr_pending` 셋.
- post_exit 가 flag 를 소비하고 return (gates a/b).
- 추가로 2-exit shadow window (gate c) 로 `WRMSR; <unrelated exit>; RDMSR` 패턴 보호.
- vendor-neutral (VMX `EXIT_REASON_MSR_{READ,WRITE}`, SVM `SVM_EXIT_MSR` 양쪽 공통 dispatcher 통과).

### BLOCKER 7 — HV TIME_REF_COUNT anchor 반-호스트부팅 & 비-시드-고정
`stealthvm_hv_init_partition_anchor()` 신규. `anchor = ktime_get_boottime_ns() - sha256(STEALTHVM_SEED | vm_uuid | sysctl_bootid)[0..7] mod (365일 ns)`
- sysctl_bootid 는 매 호스트 재부팅마다 커널이 재생성 → anchor 재부팅 stable 아님.
- vm_uuid 로 per-VM uniqueness.
- crypto_shash 실패 시 jhash2 fallback (seed_offset=0 금지).
- `memzero_explicit` 로 stack 상 seed 흔적 제거.
- CRASH_CTL reset 경로가 anchor 를 0 으로 clear 후 재초기화 (raw ktime 미사용).

### BLOCKER 8 + 교차검증 — VP index 3면 정합
세 VP index 노출 surface 를 R6.1 `stealthvm_hv_shape_vp_index()` 로 통일:
1. `HvCallGetVpIndexFromApicId` (0x0074) 응답.
2. VP-assist-page offset 0x08 (`put_unaligned_le32` 로 little-endian 기록).
3. `HvCallSendSyntheticClusterIpi(_Ex)` recipient array 를 shape→raw 로 역변환 후 `kvm_hv_send_ipi()` 호출 (fast XMM + slow GPA 양쪽 처리).

### 교차검증 — TLFS v5 vs v8 충돌
`stealthvm_hv_tlfs_v8` 커널 기본값 `false`. `stealthvm_hv_fill_tlfs_v8()` 가 R6.1 가 이미 append 한 0x40000080..0x40000085 slot 을 (function, index) 로 찾아 **replace-in-place**. Leaf count 불변, `kvm_find_cpuid_entry` 가 반환하는 slot 이 유일.

### 교차 그룹 — env 파일 소유권 분리
- `/opt/stealthvm/iommu-env` ← **모듈 18 전유**: `STEALTHVM_DSDT_IOMMU_HID`, `STEALTHVM_RMRR_RANGES`.
- `/opt/stealthvm/pci-topology-env` ← **모듈 20 전유**: `STEALTHVM_PCI_*_BDF`, `STEALTHVM_PCIHP_HID`, `STEALTHVM_PCI_TOPO_SNIPPET`, `STEALTHVM_RMRR_BDF_LIST`.
- `/opt/stealthvm/rdtsc-env` ← **모듈 19 전유, 0600 root:root**: `RDTSC_*`, `TSC_DEADLINE_*`.
- 모듈 06 은 iommu-env 먼저 source 후 pci-topology-env source → 어떤 순서에서도 HID stomp 불가.

### Reshape — rdtsc-env 비밀 노출 차단
세 값은 `SHA256(STEALTHVM_SEED | tag)` 결정론적 유도이므로 joint codomain (~1.8M) 으로 seed 역탐 가능. 완화책:
- `/opt/stealthvm/rdtsc-env` 및 `${STEALTHVM_PREFIX}/seed` 모두 `0600 root:root`.
- `/etc/modprobe.d/kvm-stealthvm-r7.conf` 는 **마스터 gate (`stealthvm_rdtsc_hide_vmexit=1`)만** 포함 — per-seed 값이 dmesg/audit/`modinfo -F parm` 로 새지 않도록.
- `stealthvm-rdtsc-shape.service` (oneshot) 가 boot 시 0600 env 를 읽어 `/sys/module/kvm/parameters/*` 로 inject. 하드닝: `ProtectSystem=strict`, `CapabilityBoundingSet=CAP_SYS_MODULE`, `ReadOnlyPaths=${rdtsc-env}`, `ReadWritePaths=/sys/module/kvm/parameters`.
- sysfs-live 로그는 값 대신 `<redacted>` 출력, apply 스크립트 종료 전 `unset` 로 환경에서 scrub.

### R7.1 — DSDT PEHP CRS 오버랩 수정
R7 draft 는 `Device(PEHP){ _HID=ACPI0033 }` 에 `Memory32Fixed(0xFEC00000, 0x1000)` 를 걸었으나 IOAPIC 윈도우와 겹친다. 실제 Intel OEM DSDT 는 ACPI0033 에 MMIO `_CRS` 를 주지 않는다 (hotplug 명령/제어 레지스터는 per-port PCIe config space 로 접근). R7.1 은 빈 resource template 를 emit.

### 알려진 제약 (R7.1)
- VMX preemption timer 경로는 `apic_timer_fn` 을 우회하므로 fire-latency shaping 미적용 (R7.2 drop 에서 preempt-timer VMEXIT handler 에 `stealthvm_tsc_deadline_fire_delay` 호출 예정 — 심볼은 이미 `EXPORT_SYMBOL_GPL`).
- `modules/16-timing-hardening.sh` 생성 `tsc-adjust.env` 는 여전히 소비자 없음.
- `ignore_msrs=1` silent-zero, `stealthvm_lock_perf_msrs` silent-drop fingerprint 는 R7.1 범위 밖.
- QEMU pcihp 고유 식별자 (`PCNT`, per-slot `_E01`) 는 Device(PEHP) 주입 후에도 남음 — 완전 제거는 pcihp off + 정적 슬롯 템플릿 필요 (별도 drop).

### 파일 트리 추가
```
├── modules/
│   ├── 19-rdtsc-shaping.sh           # R7.1 D1 (0600 env + systemd oneshot)
│   └── 20-pci-topology-hardening.sh  # R7.1 D2 (env 분리; HID 소유권 m18)
├── patches/
│   ├── kvm/
│   │   ├── rdtsc-flatten.patch       # R7.1 D1 (WRMSR invariant)
│   │   ├── tsc-deadline-latency.patch
│   │   └── hv-persona-full.patch     # R7.1 D3 (B7+B8+cross-group)
│   └── qemu-acpi/
│       └── v5-dsdt-iommu.patch       # R7.1 D2 (PEHP CRS fix)
└── templates/
    └── rdtsc/
        ├── stealthvm-rdtsc-shape-apply
        └── stealthvm-rdtsc-shape.service
```

## R8.1 Bundle

| Design | File(s) | Status |
|---|---|---|
| D1 preempt-timer latency | `patches/kvm/preempt-timer-latency.patch`, `patches/kvm/tsc-adjust-multisocket.patch`, `modules/21-preempt-timer-latency.sh` | shipped |
| D2b pcihp eradication + Intel PCH topology | `patches/qemu-acpi/v6-pcihp-cleanup.patch`, `modules/22-pcihp-hardening.sh` | shipped |
| D3 per-VM UUID -> KVM anchor | `patches/kvm/stealthvm-uuid-ioctl.patch`, `templates/stealthvm-set-vm-uuid.c`, `templates/libvirt-hooks/qemu.d/80-stealthvm-vm-uuid.sh`, `modules/23-vm-uuid-plumbing.sh` | shipped |
| D4 KVM MSR #GP shaping | `patches/kvm/msr-gp-shaping.patch`, `templates/stealthvm-msr-model-corpus.sh`, `modules/01-base-setup.sh` (conditional) | shipped |

### Apply order
1. `modules/01-base-setup.sh` — conditional modprobe config (shaping only when patched kvm.ko loaded).
2. `modules/02..20` — unchanged R7.1 flow.
3. `modules/21-preempt-timer-latency.sh` — reads `/opt/stealthvm/rdtsc-env`.
4. `modules/22-pcihp-hardening.sh` — reads `/opt/stealthvm/smbios-env`; emits XML + QEMU marker.
5. `modules/23-vm-uuid-plumbing.sh` — installs `/usr/local/sbin/stealthvm-set-vm-uuid` + libvirt hook.

Install via `./install.sh` -> `i`.

### R7.1 README:308-312 closures
- line 309 VMX preempt-timer fire-latency — closed by D1.
- line 310 tsc-adjust.env orphan — closed by D1 (consumer in m16).
- line 311 KVM MSR shaping — partial closure by D4; silent-drop on perf-MSR writes still open.
- line 312 hv-persona-full.patch:373 build fail + shared anchor — closed by D3.

### Verification
- D1: `guest> perf stat -e msr/tsc_deadline_arm/ -I 1` — latency histogram multi-bin.
- D2b: `guest> iasl -d /sys/firmware/acpi/tables/DSDT && grep -cE 'PCNT|_E01|DEVNO|PRMV' DSDT.dsl` -> 0; `grep 'Name (_ADR' DSDT.dsl` -> only 0x001{C,D,B,A}00xx.
- D3: `guest> rdmsr 0x40000020` on two co-resident VMs returns values differing by more than boottime drift.
- D4: `guest> rdmsr 0x606` -> 0x000A0E03 (ADL) or 0x000A1003 (Xeon-SP), not 0; `rdmsr 0xdeadbeef` -> #GP.

## Disclaimer

이 도구는 **커널 보안 연구, 견고성 분석, 가상화 보안 연구** 목적으로 제작되었습니다. 연구자가 완전히 통제하는 격리 테스트베드 환경에서의 사용을 전제합니다.

## License

GPL-3.0

## R9.1 - VMX fastpath + nested VMX + perf-MSR #GP + anchor migration + sidechan MSRs

R9.1 is a corrected re-spin of R9 that addresses four audit-blocker
findings and three cross-group / reshape findings from the R9 review.
Deployments that applied an earlier R9 draft MUST re-run modules
24/25/27/28 to pick up the following corrections; the kernel-side
patches change ioctl struct size (D3) and reserved-bit computation
(D2) so partial installs can diverge silently from the documented
behaviour.

### Blocker summary (closed in R9.1)

| ID | Vector                                                    | Fix                                                                                                                                                                     |
|----|-----------------------------------------------------------|-------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| B1 | anchor-migration leaked host CLOCK_BOOTTIME epoch         | Cookie now carries elapsed_ns not absolute anchor_ns; dest reconstructs new_start = now - elapsed. Version-gated UAPI (v1).                                             |
| B2 | PERF_GLOBAL_CTRL reserved mask hard-coded to 4 GP PMCs    | Mask computed dynamically from vcpu_to_pmu(vcpu)->nr_arch_gp_counters; ICX/SPR (8 GP) no longer #GP legitimate writes to bits 4-7.                                      |
| B3 | FIXED_CTR_CTRL reserved mask hard-coded to 3 fixed PMCs   | Mask computed dynamically from nr_arch_fixed_counters (4 bits per ctr); ICL+ (4 fixed, TOPDOWN.SLOTS) accepted. ANY_THREAD (bit 63) folded out to avoid fingerprint.    |
| B4 | ADL IA32_ARCH_CAPABILITIES value did not match prose/HW   | Full corpus rewritten against public msr-tools dumps (2024-era ucode). Added companion IA32_TSX_CTRL shaping consistent with ARCH_CAP bit 7.                            |

### Cross-group + reshape summary

| ID | Vector                                                    | Fix                                                                                                                                                                     |
|----|-----------------------------------------------------------|-------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| X1 | nested VMX MISC rate forced to 5 on all hosts             | Rate now cross-checked against L0 at module init; pre-Haswell hosts get pass-through + warn. Independent module param stealthvm_nested_vmx_misc_rate.                   |
| X2 | nested VMX procbased_ctls2 over-clear (RDRAND/RDSEED)     | Per-profile clear-mask preserves bits present on all Broadwell+ silicon (RDRAND_EXITING, RDSEED_EXITING, TSC_SCALING); only variable bits (30, 31) cleared per profile. |
| X3 | handle_fastpath_preemption_timer promoted to global T sym | Function stays `static`; gate implemented via __always_inline helpers so no new kallsyms entry appears.                                                                 |
| X4 | modules/25 wrote /etc/modprobe.d/ by default (audit tell) | Primary path is sysfs oneshot driven from /opt/stealthvm/perf-msrs-env (0600). modprobe.d file only when STEALTHVM_PERF_MSR_GP_SHAPING=1 (opt-in); stale file scrubbed.  |

### Deployment steps

1. Ensure modules/11-cpuid-hardening.sh has run; it writes
   /opt/stealthvm/profile-env (0600) which 24 and 28 both source.
2. Build + install the five patched KVM patches:
     patches/kvm/fastpath-preempt-timer.patch
     patches/kvm/nested-vmx-msr-mask.patch
     patches/kvm/perf-msrs-gp-shaping.patch
     patches/kvm/anchor-migration.patch
     patches/kvm/sidechan-msrs.patch
   (modules/24 and modules/27 apply them in-tree when KVM_PATCH=true).
3. Run the bundle: `./install.sh j`.
4. Reboot (patched kvm.ko / kvm_intel.ko take effect at module load).
5. Verify:
     cat /sys/module/kvm/parameters/stealthvm_perf_msr_gp_shaping   # Y
     cat /sys/module/kvm/parameters/stealthvm_sidechan_msrs_enable  # Y
     cat /sys/module/kvm/parameters/stealthvm_sidechan_msrs_profile # 1 (adl)
     cat /sys/module/kvm_intel/parameters/stealthvm_fastpath_shape_enabled # Y
     cat /sys/module/kvm_intel/parameters/stealthvm_nested_vmx_mask_profile # 1
     ls /etc/modprobe.d/kvm-stealthvm-r9.conf  # must NOT exist in default deploy

### Anchor migration operator protocol

- Source host at libvirt migrate/begin EXTRA_ARG="begin": hook invokes
  `stealthvm-anchor-helper --get <qemu_pid> <cookie_path>`. Cookie file
  carries VERSION=1 and ELAPSED_NS=<u64>.
- Operator transports the cookie out-of-band (rsync / scp) from
  /var/lib/stealthvm/anchor-cookies/send/ on the source to
  /var/lib/stealthvm/anchor-cookies/recv/ on the destination.
- Destination host at libvirt started/begin: hook invokes
  `stealthvm-anchor-helper --set <qemu_pid> <cookie_path>` with
  STEALTHVM_ANCHOR_SET_POLICY honoured. Dest kernel computes
  new_start = ktime_get_boottime_ns() - elapsed_ns.
- Failure modes:
     -ENOTTY       anchor-migration.patch not applied; non-fatal, skip.
     -EOPNOTSUPP   cookie version != 1; helper logs, skips.
     -EBUSY        dest already lazy-armed; strict policy skips, force overrides.
     -ERANGE       dest boottime < elapsed_ns; rare; retry after dest uptime grows.

### Known compatibility boundaries

- Pre-Haswell host silicon (IA32_VMX_MISC rate < 5): module 24 logs a
  pr_warn_once and forces pass-through for IA32_VMX_MISC[4:0] regardless
  of override. Operators should set STEALTHVM_NESTED_VMX_MASK_PROFILE=0
  on such hosts; the Broadwell-successor personas would themselves be
  fingerprints.
- kvm.ko hot-reload with running VMs: modules/25 skips live reload when
  virsh reports active guests. Setting value takes effect at next boot.
- Hyper-V partition anchor non-migrated boot: preserved via R7.1
  stealthvm_hv_init_partition_anchor; R9.1 D3 only affects migration.

## R10 — anchor-helper ABI + SPR + TSX/MCU write-shadow + HV v9 + ACPI v7-v12
+
+### Overview
+
+R10 closes the four classes of fingerprint the R9.1 audit surfaced:
+
+1. **D1 — anchor-helper ABI lockstep.** `templates/stealthvm-anchor-helper.c` is rewritten against the real UAPI (`struct stealthvm_anchor_state = { u8 vm_uuid[16]; u64 elapsed_ns; u32 flags; u32 version }`, 32B v=1). SET writes `version=1` before the ioctl (the R9 draft left it zero, so the kernel's mandatory `version != STEALTHVM_ANCHOR_STATE_VERSION` check returned `-EINVAL` on every migration — dest TRC silently reset). `tests/anchor-helper-abi-test.sh` + `tests/anchor-helper-abi-check.c` + `tests/anchor-abi-manifest.expected` + `templates/uapi-stealthvm-anchor.h` form a CI harness that fails the install if helper source and kernel UAPI drift. Cookies move to `/run/stealthvm/anchor-cookies` (tmpfs, cleared on reboot) with a systemd-tmpfiles entry and a `stealthvm-anchor-cookie-gc.timer` enforcing `STEALTHVM_ANCHOR_COOKIE_TTL_SEC`. UUID mismatch on SET exits 42 before the ioctl.
+
+2. **D2 — SPR nested-VMX + TSX/MCU write-shadow + preempt-disable + cross-module coherence.** `patches/kvm/nested-vmx-msr-mask-spr.patch` adds profile=4 (clear BIT(31) only; preserve BUS_LOCK_DETECTION). `patches/kvm/tsx-ctrl-write-shadow.patch` adds a per-vCPU u32 shadow for MSR 0x122 so `wrmsr 0x122 <v>; rdmsr 0x122` returns `<v & 0x3>` instead of the R9 D4 static corpus constant. `patches/kvm/mcu-opt-ctrl-shadow.patch` adds a feature-gated u64 shadow for MSR 0x123 (bit [0] RNGDS_MITG_DIS) — profiles that clear ARCH_CAP bit 9 still #GP. `patches/kvm/nested-vmx-preempt-disable.patch` reads IA32_VMX_MISC at `late_initcall` time and forces profile=OFF with `pr_err` when host rate < 5 (closes the pre-Haswell auto-disable gap README X1 already promised). `modules/29-profile-coherence.sh` runs after 24/28 and halts the install when STEALTHVM_PROFILE_* in `/opt/stealthvm/profile-env` disagrees with `/opt/stealthvm/fastpath-env`, `/opt/stealthvm/sidechan-env`, or `/opt/stealthvm/smbios-env`'s chipset tag.
+
+3. **D3 — Hyper-V TLFS v9 persona.** Five patches (`hv-reference-tsc`, `hv-stimer-defaults`, `hv-synic-simp-siefp`, `hv-cpuid-40000005-6`, `hv-crash-ctl`) extend `patches/kvm/hv-persona-full.patch`. `modules/30-hv-v9-persona.sh` pushes per-profile GPA placements (SIMP/SIEFP) and STIMER defaults from `templates/hv-v9/{reference-tsc-corpus.sh,stimer-corpus.sh}`.
+
+4. **D4 — ACPI deep tables v7–v12.** Six QEMU ACPI patches (`v7-madt-x2apic`, `v8-srat-x2apic-affinity`, `v9-mcfg-base`, `v10-oem-uniformity`, `v11-dmar-cap-mask`, `v12-bert-pptt`). `modules/31-acpi-deep-tables.sh` toggles each via `STEALTHVM_ACPI_DEEP_*` and ties them into the module 09 QEMU patch pass.
+
+### Install
+
+```bash
+./install.sh    # option k) R10 bundle
+```
+
+This runs modules in the order **11 → ABI preflight → 24 → 25 → 26 → 27 → 28 → 29 → 30 → 31 → 06**. Option j (R9.1) is left unchanged for operators who do not want D2-D4.
+
+### Defaults
+
+Every new `kvm.ko` module param ships default=0 (strict NO-OP). `STEALTHVM_PROFILE=auto` derives the profile from `CPUID_BRAND` via the mapping table in `modules/11-cpuid-hardening.sh`. Rollback: set `STEALTHVM_PROFILE=off`, `STEALTHVM_ANCHOR_MIGRATION_UNINSTALL=1`, `systemctl disable stealthvm-anchor-cookie-gc.timer`.
+
+### Apply order
+
+- **KVM patches:** anchor-migration → nested-vmx-msr-mask-spr → nested-vmx-preempt-disable → tsx-ctrl-write-shadow → mcu-opt-ctrl-shadow → hv-reference-tsc → hv-stimer-defaults → hv-synic-simp-siefp → hv-cpuid-40000005-6 → hv-crash-ctl.
+- **QEMU ACPI patches:** v2-cumulative → v3-delta → v4-iommu → v5-dsdt-iommu → v6-pcihp-cleanup → v7-madt-x2apic → v8-srat-x2apic-affinity → v9-mcfg-base → v10-oem-uniformity → v11-dmar-cap-mask → v12-bert-pptt.


Scope (R11 D2-D5 + R11.1 hardening)

AMD EPYC persona bundle across KVM / QEMU / shell modules, with every R11.1
fingerprint reshape baked in.

Stacked against #8 (feat/stealth-r10).
D2 — AMD CPU persona (SMBIOS + CPUID)

    patches/kvm/amd-cpuid-persona.patch: AuthenticAMD vendor, Fam19h Model 11h (Genoa/Bergamo), Fam1Ah (Turin Zen5)
    patches/qemu-smbios/v1-amd-genoa.patch: SMBIOS Type 4 Family2=0xC0 (Zen5), Family=0xB5 (Zen4)
    modules/33-amd-smbios.sh: dmidecode + libvirt override materializer (single profile-env source, R11.1 C3)
    templates/profile-corpus.sh: AMD persona functions appended to R9 Intel corpus

D3 — AMD MSR shaping

    patches/kvm/amd-msr-corpus.patch: K7_HWCR / LS_CFG / DE_CFG / IBS MSRs with read-mask + write-shadow; cross-vendor shim
    modules/34-amd-msr-shaping.sh + templates/profile-corpus.d/amd-msr/{genoa-9654,bergamo-9754,siena-8534pn,turin-9755}.env

D4 — AMD ACPI deep tables (6 QEMU patches)

    v13-amd-srat-ccd.patch: per-CCD proximity domains
    v14-amd-hmat-ccd.patch: HMAT with DDR5-4800 CL40 ≥18ns physical floor (R11.1 N3 fix: R11 had 12ns, below tCL=16.67ns — physically impossible fingerprint)
    v15-amd-pptt.patch: four-level PPTT (Package → CCD → CCX → Core) when persona is AMD
    v16-ivrs-cap-mask.patch: IVHD flags byte (offset 4, 0x5E for Zen4) and EXT_FEATURES MMIO (offset 0x30, 0x24246CBF) now DISTINGUISHED (R11.1 B3 fix: R11 collapsed them into the same register)
    v17-amd-mcfg-ivrs.patch: SP5 MCFG 0xE0000000
    modules/35-amd-acpi-deep.sh

D5 — AMD microcode / PCI / PSP / RAPL / CPPC

    patches/kvm/amd-microcode-version.patch: per-persona patch_level
    patches/qemu-amd-pci/v1-amd-root-complex.patch: SP5 root complex 0x1022:0x14A4 @ 00:00.0
    patches/qemu-amd-pci/v2-amd-psp.patch: PSP/CCP @ 00:60.5 (0x1022:0x1485), 1 MiB BAR0 at 0x80000000, class 0x108000, rev 0x01 (R11.1 B5/N5 fix: R11 had zero-BAR which trips ccp.ko probe)
    patches/kvm/amd-rapl.patch: AMD RAPL MSRs with nanosecond-granularity emulator (R11.1 N6 fix: R11 had 1-second step)
    patches/kvm/amd-cppc.patch: CPPC with 50µs convergence shadow (R11.1 N7 fix: R11 had zero-delay)
    templates/amd-pci-topology.sh: full Genoa BDF map, virtio downstream at 01:xx.x (R11.1 B5 collision fix)

Cross-cutting (R11.1 C1/C2/C3)

    lib/profile-env.sh + stealthvm_require_vendor_rewrite_active() shared gate helper
    Single profile-env source for both libvirt override and /opt/stealthvm/profile-env
    All R11 knobs behind STEALTHVM_AMD_{ACPI,PLATFORM}_ENABLE=0 defaults (opt-in)

What's DEFERRED to R12

Hyper-V TLFS v9 nested enlightenments (R11 D1) are not in this PR. During R11.1 adversarial validation we re-fetched arch/x86/kvm/hyperv.c at v6.6 via gh api (raw.githubusercontent.com was 429-ing) and discovered:

    v6.6 KVM already implements HVCALL_FLUSH_VIRTUAL_ADDRESS_LIST(_EX), _SPACE(_EX), and HVCALL_SEND_IPI(_EX) natively via kvm_hv_flush_tlb / kvm_hv_send_ipi — R11 D1's new handlers would duplicate them with the wrong return type (R11: negative int, upstream: positive u64 with HV_STATUS_* in [15:0]).
    HV_VMX_ENLIGHTENED_CLEAN_FIELD_* is BIT(0..15), _ALL == 0xFFFF. TLFS v9 does NOT introduce new clean_field bits. The R11 D1 claim of POSTED_INTR_DESC / VMX_CONTROL_1 / HOST_GRP4 as new v2 bits has no upstream header basis.
    Direct VP Synic bit position in CPUID 0x4000000A.EDX needs TLFS v9 §2.4.4 cross-check; v6.6 hyperv-tlfs.h does not yet name the symbol.

See docs/r12-scope.md for the R12 D1a/D1b/D1c rewrites. R12 corpus fetch MUST use gh api (raw.githubusercontent.com rate-limits our IP).
Validation

    R11 workflow wf_5348745a-ca9: 19 agents, 5 layers, shipable=False → 6 blockers, 7 fingerprints, 5 cross-group issues
    R11.1 workflow wf_ac13251b-9c2: 21 agents, resolved all AMD-side blockers (B3, B5) + reshapes (N2-N7) + cross-group (C1, C2, C3); HV-side (B1, B2, B4, B6) deferred pending corpus re-verify
    All AMD patches apply cleanly against v6.6 KVM / QEMU v11.0.3
    4 new shell modules bash -n clean
    Defaults OFF; opt-in via conf

    R11에서 유보한 Hyper-V TLFS v9 nested enlightenment observability 작업
(see docs/r12-scope.md)을 v6.6 KVM 상류에 재앵커하고 신규
CONFIG_KVM_HYPERV_STEALTH 마스터 게이트 뒤로 묶었다. default n 빌드는
바이트-포-바이트 upstream, =y 기본값에서는 다섯 knob 전부 0 이라 opt-in
전까지 관측가능 동작도 upstream 과 동일.

전부 observational: 모든 (hc.code, hc.fast) HV_STATUS 튜플과 exit
path 를 v6.6 upstream 과 바이트-포-바이트 보존하면서 분류/카운트/트레이스만
추가.
Patches (patches/kvm/)

    kconfig-hv-stealth — CONFIG_KVM_HYPERV_STEALTH 추가 (depends on KVM_HYPERV && (KVM_INTEL || KVM_AMD), default n). 다섯 module_param_named,
    네 tracepoint, 두 UAPI ioctl 표면 전부 이 게이트 뒤로 숨긴다.
    D1a hv-nested-fastpath-xmm — kvm_hv_hypercall() 스위치 바디 옆에
    observational fast-path 분류기 + trace_kvm_hv_hypercall_fast_decision.
    upstream hyperv.c:2518-2527 fast-path 블록은 바이트-포-바이트 보존.
    벤더 중립.
    D1b hv-evmcs-trace-counter — eVMCS ENLIGHTENMENTSCONTROL (bit 15)
    / 0xFFFF all-clean per-vCPU 카운터, KVM_GET_HV_EVMCS_STATS vcpu ioctl
    (_IOR(KVMIO, 0xFA)), trace_kvm_hv_evmcs_dirty. Intel 전용; AMD-SVM 은
    ioctl -ENOTTY.
    D1c hv-directhypercall-toggle — 3-state (0/1/2) hv_directhypercall
    모듈 파라미터로 HV_X64_NESTED_DIRECT_FLUSH CPUID advertise 와 honor
    policy 를 토글. 모드 2 는 자격있는 hypercall 마다 VP_ASSIST_PAGE refresh
    를 강제하고 refresh 실패 시 HV_STATUS_INVALID_HYPERCALL_INPUT 반환
    (fail-closed). 벤더 중립.
    D1d hv-enlighten-vmentry-mode — observation-only
    VP_ASSIST_PAGE.enlighten_vmentry 바이트 미러 +
    KVM_GET_HV_ENLIGHTEN_VMENTRY_STATE ioctl (_IOR(KVMIO, 0xF9)) +
    trace_kvm_hv_enlighten_vmentry. R12 초안의 mode 2 (force-slow) 는
    observation-only 계약 유지를 위해 drop; 0 과 1 만 허용.
    D1e hv-amd-nested-enlightened-tlb — HV_X64_NESTED_ENLIGHTENED_TLB
    (CPUID 0x4000000A EAX bit 22, TLFS v9 S10.5.5, AMD 전용) advertise 게이트.
    모드 1 은 R11 D2 stealthvm_amd_persona_enabled() 로 게이트, 모드 2 는
    diagnostic (persona 검사 생략). R11 D2 심볼에 build-time hard dependency
    (링커가 심볼 해결 실패 시 즉시 빌드 깨짐).

User-space 표면 (R12.1 rename sweep)

내부 C 심볼은 cross-TU 유일성을 위해 stealthvm_ prefix 유지, module_param_named(hv_X, stealthvm_hv_X, ...) 로 노출명 분리.
Surface 	Path
sysfs params 	/sys/module/kvm/parameters/hv_{fastpath_xmm,evmcs_trace,directhypercall,enlighten_vmentry_mode,amd_nested_tlb}
tracepoints 	/sys/kernel/tracing/events/kvm/kvm_hv_{hypercall_fast_decision,evmcs_dirty,directhypercall,enlighten_vmentry}
UAPI ioctl 	KVM_GET_HV_EVMCS_STATS (0xFA), KVM_GET_HV_ENLIGHTEN_VMENTRY_STATE (0xF9) — R9 가 예약한 0xFB-0xFE 와 충돌 없음
systemd unit 	kvm-hv-nested.service
apply helper 	/usr/local/sbin/kvm-hv-nested-apply
User-space 지원 파일

    include/linux/stealthvm-params.h — 커널-측 cross-TU 선언 통합
    (stealthvm_amd_persona_enabled extern + R12 D1 심볼 선언)
    modules/32-hv-nested.sh — /opt/stealthvm/hv-nested-env 영속 + sysfs
    push + systemd oneshot 생성/제거 (uninstall path 포함). R11 C2
    vendor_rewrite gate 가 닫혀 있으면 D1e 를 0 으로 clamp.
    conf/stealthvm.conf.d/32-hv-nested.conf — 다섯 knob 기본값 전부 0.
    install.sh — 신규 메뉴 m (R12 bundle) 엔트리.

Apply order

kconfig-hv-stealth → D1a → D1b → D1c → D1d → D1e (cumulative fuzz 는
patch(1) 가 자동 해결). v6.6 상류에 dry-run + 실제 apply 모두 rc=0
검증 통과.
Test plan

    CONFIG_KVM_HYPERV_STEALTH=n 빌드 → unpatched upstream 과 .text
    diff 동일 확인.
    CONFIG_KVM_HYPERV_STEALTH=y + R11 D2 미적용 빌드 → D1e fallback
    stub 동작으로 clean link 확인.
    CONFIG_KVM_HYPERV_STEALTH=y + 모든 knob=0 → upstream 과 동작
    동일 확인 (tracepoint/ioctl/CPUID 변화 없음).
    각 knob 를 1 로 echo → sysfs/tracepoint 노출 확인 + Windows Server
    2022 guest 에서 KVM 지문 제거 확인.
    D1c 모드 2 fail-closed: VP_ASSIST_PAGE refresh 실패 induction →
    HV_STATUS_INVALID_HYPERCALL_INPUT 반환 확인.


