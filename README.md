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
`host-passthrough` + preflight 교차검증: 호스트 CPU vendor ↔ `CPUID_VENDOR` ↔ `SMBIOS_CPU_MANUFACTURER` 가 일치해야 통과. VM_SOCKETS×VM_CORES×VM_THREADS 가 CPUID_BRAND 의 코어수와 일치해야 통과. 06 은 libvirt XML로 단일 `-cpu`를 만들고, QEMU `-global host-x86_64-cpu...`로 `kvm-pv-enforce-cpuid=on`, `enforce=on`, `model-id=<CPUID_BRAND>`를 같은 CPU 객체에 적용합니다. `HV_POLICY=hidden`에서는 Hyper-V 그룹과 `hypervclock` 타이머도 비활성화합니다. **R23 CPUID-TSC**: 같은 단일 `<cpu>` 에 CPUID 0x1F(v2 Extended Topology)를 `-global host-x86_64-cpu.x-force-cpuid-0x1f=on` 으로 방출합니다(`CPUID_1F_MODE` + `lib/sku-topology.sh` 레지스트리: `auto`=0x1F-capable SKU(Intel 12세대+ 클라이언트)에만, `force|on`=강제, `off|no`=미적용, AMD force=fail-closed; die/cluster 수를 부풀리지 않고 0xB 와 일관). 이 0x1F 와 `HV_POLICY=hidden`(기본값)은 커널 재빌드 없이 기본 ON 입니다. 호스트 CPUID 0x15/0x16 forwarding·RDTSC exit-class·INVD/WBINVD 캐시 충실도는 패치된 kvm.ko 를 요구하며, **표준 프로필 기본값**이 이를 설치 중 빌드·설치합니다(`KVM_PATCH=true` + `STEALTHVM_KVM_BUILD=1`; 빌드/설치/툴체인 실패 시 fail-closed, stock kvm.ko 로 조용히 폴백하지 않음). 절차·검증은 `docs/DETECTION-VECTORS.md` "패치된 kvm.ko 빌드 (표준 프로필 기본)" 와 `docs/kvm-build-validation.md` 를 참조하세요.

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

### BLOCKER 1 / 누적-계정 수정 — rdtsc-flatten host-gap 측정 + v6.6 정합
R23+ 수정: hide hook 이 보상해야 하는 구간은 **host 측 VMEXIT→VMENTRY gap 뿐**이다.
`stealthvm_rdtsc_post_exit()` 가 VMEXIT 시점 host TSC 를 `stealthvm_rdtsc_last_exit_tsc` 에
기록하고, 직후 `stealthvm_rdtsc_pre_enter()` 가 `host_gap = rdtsc_ordered() - last_exit_tsc`
(= guest 미실행 구간) 만큼만 `l1_tsc_offset` 에서 bounded surplus 를 뺀다. 이전 리비전은
반대 구간(pre_enter..post_exit = vendor run = guest workload 포함)을 재서 뺐기 때문에 긴
workload 뒤 guest TSC 가 역행/정체 → CPUID/INVD/WBINVD 주변 RDTSC/RDTSCP delta 가 음수가
됐다. 새 설계는 `surplus <= host_gap` 를 보장(`stealthvm_rdtsc_calc_subtract`)하므로 모든
exit·반복 실행에서 guest TSC 는 단조 비감소.
- **v6.6 정합**: offset 변경은 `kvm_vcpu_write_tsc_offset(vcpu, l1_offset)` 정식 경로로
  `l1_tsc_offset` 와 `tsc_offset`(nested 재계산 포함)를 함께 갱신하고 vendor callback
  `static_call(kvm_x86_write_tsc_offset)(vcpu)`(v6.6 **1-인자** 프로토타입)를 호출. 이전
  코드의 2-인자 호출은 빌드 불가 + `tsc_offset` 미갱신 버그였다.
- **WRMSR/RDMSR 불변**: `kvm_{set,get}_msr_common` 의 `MSR_IA32_TSC`/`MSR_IA32_TSC_ADJUST`
  case 가 `stealthvm_rdtsc_tsc_msr_pending` 을 셋하면, 다음 `pre_enter` 가 보정 계산 전에
  이를 소비해 `last_tsc_msr_exit = exit_counter` 로 기록하고 해당 진입과 이후 2-exit shadow
  window 동안 보상 skip. `WRMSR(X); <0..2 무관 exit>; RDMSR==X` 보존. vendor-neutral
  (VMX `EXIT_REASON_MSR_{READ,WRITE}`, SVM `SVM_EXIT_MSR`).
- **경계·토글 안전성**: `kvm_arch_vcpu_ioctl_run` 시작과 `vcpu_block` 진입 시 exit snapshot 을
  폐기해 userspace 체류·halt/idle 시간을 보상하지 않는다. 한 `vcpu_run()` 안의 in-kernel
  exit(예: CPUID)는 계속 보상된다. pre_enter 는 feature off 에서도 snapshot/pending 을
  소비하고 post_exit 도 off 일 때 상태를 지워 disable→re-enable 후 stale 값이 발화하지 않는다.
- **안전 gate (`stealthvm_rdtsc_compensation_safe`)**: nested L2(`is_guest_mode`), HW TSC
  scaling(`l1_tsc_scaling_ratio != kvm_caps.default_tsc_scaling_ratio`), 활성 Hyper-V
  reference-TSC page(`hv_tsc_page_status` SET/GUEST/HOST_CHANGED)에서는 보상을 끄고(no-op)
  제약으로 문서화. host TSC 역행(마이그레이션) 시에도 빼지 않는다.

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
- `/etc/modprobe.d/kvm-stealthvm-r7.conf` 는 **마스터 gate (`stealthvm_rdtsc_hide_vmexit=1`)만** 포함 — per-seed 값이 dmesg/audit/`modinfo -F parm` 로 새지 않도록. (R23+: 이 modprobe.d 작성은 `KVM_PATCH=true` 일 때만 — stock kvm.ko 는 해당 파라미터가 없어 `modprobe kvm` 이 unknown-param 으로 거부되므로. load 후 sysfs/서비스 경로는 param 존재 여부를 self-guard 한다.)
- `stealthvm-rdtsc-shape.service` (oneshot) 가 boot 시 0600 env 를 읽어 `/sys/module/kvm/parameters/*` 로 inject. 하드닝: `ProtectSystem=strict`, `CapabilityBoundingSet=CAP_SYS_MODULE`, `ReadOnlyPaths=${rdtsc-env}`, `ReadWritePaths=/sys/module/kvm/parameters`.
- sysfs-live 로그는 값 대신 `<redacted>` 출력, apply 스크립트 종료 전 `unset` 로 환경에서 scrub.

### R7.1 — DSDT PEHP CRS 오버랩 수정
R7 draft 는 `Device(PEHP){ _HID=ACPI0033 }` 에 `Memory32Fixed(0xFEC00000, 0x1000)` 를 걸었으나 IOAPIC 윈도우와 겹친다. 실제 Intel OEM DSDT 는 ACPI0033 에 MMIO `_CRS` 를 주지 않는다 (hotplug 명령/제어 레지스터는 per-port PCIe config space 로 접근). R7.1 은 빈 resource template 를 emit.

### 알려진 제약 (R7.1)
- rdtsc-flatten host-gap 보상은 nested L2 / HW TSC scaling / 활성 HV reference-TSC page 조합에서 자동 off (정확 보상 불가 — 위 BLOCKER 1 참조). TSC-deadline 타이머는 guest TSC 기준이라 단조성 유지 시 정상(최대 `cap` cycle 지연). kvmclock master-clock 을 주 clocksource 로 쓰는 guest 는 bounded(≤`stealthvm_rdtsc_max_subtract_cycles`) 편차 가능 → 하드웨어 검증 권장 항목.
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
  /run/stealthvm/anchor-cookies/send/ on the source to
  /run/stealthvm/anchor-cookies/recv/ on the destination. (The 85-hook
  and module 27 use the same tmpfs path; see STEALTHVM_ANCHOR_COOKIE_DIR.)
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

### Overview

R10 closes the four classes of fingerprint the R9.1 audit surfaced:

1. **D1 — anchor-helper ABI lockstep.** `templates/stealthvm-anchor-helper.c` is rewritten against the real UAPI (`struct stealthvm_anchor_state = { u8 vm_uuid[16]; u64 elapsed_ns; u32 flags; u32 version }`, 32B v=1). SET writes `version=1` before the ioctl (the R9 draft left it zero, so the kernel's mandatory `version != STEALTHVM_ANCHOR_STATE_VERSION` check returned `-EINVAL` on every migration — dest TRC silently reset). `tests/anchor-helper-abi-test.sh` + `tests/anchor-helper-abi-check.c` + `tests/anchor-abi-manifest.expected` + `templates/uapi-stealthvm-anchor.h` form a CI harness that fails the install if helper source and kernel UAPI drift. Cookies move to `/run/stealthvm/anchor-cookies` (tmpfs, cleared on reboot) with a systemd-tmpfiles entry and a `stealthvm-anchor-cookie-gc.timer` enforcing `STEALTHVM_ANCHOR_COOKIE_TTL_SEC`. UUID mismatch on SET exits 42 before the ioctl.

2. **D2 — SPR nested-VMX + TSX/MCU write-shadow + preempt-disable + cross-module coherence.** `patches/kvm/nested-vmx-msr-mask-spr.patch` adds profile=4 (clear BIT(31) only; preserve BUS_LOCK_DETECTION). `patches/kvm/tsx-ctrl-write-shadow.patch` adds a per-vCPU u32 shadow for MSR 0x122 so `wrmsr 0x122 <v>; rdmsr 0x122` returns `<v & 0x3>` instead of the R9 D4 static corpus constant. `patches/kvm/mcu-opt-ctrl-shadow.patch` adds a feature-gated u64 shadow for MSR 0x123 (bit [0] RNGDS_MITG_DIS) — profiles that clear ARCH_CAP bit 9 still #GP. `patches/kvm/nested-vmx-preempt-disable.patch` reads IA32_VMX_MISC at `late_initcall` time and forces profile=OFF with `pr_err` when host rate < 5 (closes the pre-Haswell auto-disable gap README X1 already promised). `modules/29-profile-coherence.sh` runs after 24/28 and halts the install when STEALTHVM_PROFILE_* in `/opt/stealthvm/profile-env` disagrees with `/opt/stealthvm/fastpath-env`, `/opt/stealthvm/sidechan-env`, or `/opt/stealthvm/smbios-env`'s chipset tag.

3. **D3 — Hyper-V TLFS v9 persona.** Five patches (`hv-reference-tsc`, `hv-stimer-defaults`, `hv-synic-simp-siefp`, `hv-cpuid-40000005-6`, `hv-crash-ctl`) extend `patches/kvm/hv-persona-full.patch`. `modules/30-hv-v9-persona.sh` pushes per-profile GPA placements (SIMP/SIEFP) and STIMER defaults from `templates/hv-v9/{reference-tsc-corpus.sh,stimer-corpus.sh}`.

4. **D4 — ACPI deep tables v7–v12.** Six QEMU ACPI patches (`v7-madt-x2apic`, `v8-srat-x2apic-affinity`, `v12b-mcfg-base` (renamed from `v9-mcfg-base` in R24 F6 to land after its `v12a-env-helpers` dependency), `v10-oem-uniformity`, `v11-dmar-cap-mask`, `v12-bert-pptt`). `modules/31-acpi-deep-tables.sh` toggles each via `STEALTHVM_ACPI_DEEP_*` and ties them into the module 09 QEMU patch pass.

### Install

```bash
./install.sh    # option k) R10 bundle
```

This runs modules in the order **11 → ABI preflight → 24 → 25 → 26 → 27 → 28 → 29 → 30 → 31 → 06**. Option j (R9.1) is left unchanged for operators who do not want D2-D4.

### Defaults

Every new `kvm.ko` module param ships default=0 (strict NO-OP). `STEALTHVM_PROFILE=auto` derives the profile from `CPUID_BRAND` via the mapping table in `modules/11-cpuid-hardening.sh`. Rollback: set `STEALTHVM_PROFILE=off`, `STEALTHVM_ANCHOR_MIGRATION_UNINSTALL=1`, `systemctl disable stealthvm-anchor-cookie-gc.timer`.

### Apply order

- **KVM patches:** anchor-migration → nested-vmx-msr-mask-spr → nested-vmx-preempt-disable → tsx-ctrl-write-shadow → mcu-opt-ctrl-shadow → hv-reference-tsc → hv-stimer-defaults → hv-synic-simp-siefp → hv-cpuid-40000005-6 → hv-crash-ctl.
- **QEMU ACPI patches:** autovirt-base → v3-delta → v4-iommu → v5-dsdt-iommu → v6-pcihp-cleanup → v7-madt-x2apic → v8-srat-x2apic-affinity → v10-oem-uniformity → v11-dmar-cap-mask → v12-bert-pptt → v12a-env-helpers → v12b-mcfg-base → v13-amd-srat-ccd → v14-amd-hmat-ccd → v15-amd-pptt → v16-ivrs-cap-mask → v17-amd-mcfg-ivrs.

## R11 — AMD Zen4/Zen5 persona corpus

R11 ships a full AMD-side persona for the SMBIOS/ACPI/MSR surfaces that had been Intel-only through R10, letting the stealth stack wear an EPYC Genoa, Bergamo, Siena, or Turin face instead of only an Intel Xeon/ADL persona.

### Profiles

`STEALTHVM_PROFILE_NAME` picks the AMD SKU:

- `genoa-9654` / `genoa-9354` — Zen4 Genoa (96c / 32c, SP5).
- `bergamo-9754` — Zen4c Bergamo (128c, SP5).
- `siena-8534pn` — Zen4 Siena (64c, SP6).
- `turin-9755` — Zen5 Turin (128c, SP5).

### D2 — persona externs (central storage)

The old per-module file-scope copies of the AMD persona variables are now resolved against single-definition storage in `patches/kvm/stealthvm_params.c`. Ten R11 externs live there:

- `stealthvm_amd_persona`
- `stealthvm_amd_cpuid_vendor`
- `stealthvm_amd_cpuid_brand`
- `stealthvm_amd_cpuid_fms`
- `stealthvm_amd_topology`
- `stealthvm_amd_cache_topology`
- `stealthvm_amd_ccd_layout`
- `stealthvm_amd_core_count`
- `stealthvm_amd_thread_count`
- `stealthvm_amd_socket`

All modules (24/25/27/28/29/30 that touch AMD paths) now `extern` these instead of redeclaring, closing the duplicate-storage fingerprint R10 D2 cross-module coherence check flagged.

### D5 — microcode / RAPL / CPPC externs

Three further external symbols land in `stealthvm_params.c` for the AMD performance/power surfaces:

- `stealthvm_amd_microcode_revision` — matches the SKU's shipped microcode revision.
- `stealthvm_amd_rapl` — RAPL energy-reporting MSR corpus (MSR_RAPL_POWER_UNIT, MSR_PKG_ENERGY_STATUS, MSR_CORE_ENERGY_STATUS).
- `stealthvm_amd_cppc` / `stealthvm_amd_cppc_caps` / `stealthvm_amd_cppc_req` — Collaborative Processor Performance Control (MSR 0xC00102B0..0xC00102B3) with per-SKU nominal/highest/lowest/guaranteed performance tuples.

### SMBIOS Type 4 shaping

`modules/33-amd-smbios.sh` emits a Type 4 Processor Information record matching the chosen SKU: processor manufacturer `"Advanced Micro Devices, Inc."`, processor family `0xB3` (Zen), processor ID = CPUID.01H.EAX reencoded to little-endian family/model/stepping, voltage/external-clock/current-speed drawn from the corpus, serial/asset/part numbers tied to the SMBIOS seed. Host-OEM uniformity (R9.1 X in the Intel side) is preserved on AMD here.

### ACPI deep tables

`modules/35-amd-acpi-deep.sh` wires the AMD-specific ACPI patch set into the module 09 QEMU patch pass:

- `v13-amd-srat-ccd` — SRAT affinity entries matched to the SKU's CCD/CCX layout (per-CCD proximity domains).
- `v14-amd-hmat-ccd` — HMAT latency/bandwidth matrix with intra-CCD vs inter-CCD numbers from real EPYC dumps.
- `v15-amd-pptt` — PPTT with correct CCD → CCX → core cluster → thread hierarchy.
- `v16-ivrs-cap-mask` — IVRS IOMMU capability mask matched to the SP5/SP6 IOMMU revision.
- `v17-amd-mcfg-ivrs` — joint MCFG/IVRS base coherence so the two tables cross-validate.

Each table is toggled via `STEALTHVM_ACPI_DEEP_*` just like the Intel v7–v12 set.

### MSR corpus

`modules/34-amd-msr-shaping.sh` installs four AMD MSR corpora:

- `amd-rapl` — RAPL triplets per SKU (already covered via the D5 extern).
- `amd-cppc` — CPPC caps/req matching the SKU's P-state envelope.
- `amd-microcode-version` — PMU-gated microcode version MSR (0x8B) returning the shipped revision.
- `amd-msr-corpus` — remaining per-SKU non-architectural MSRs (HWCR, TOP_MEM, VM_CR, etc.) pulled from real EPYC rdmsr sweeps.

All four corpora are consumed by the central `stealthvm_params.c` externs rather than kept as per-file constants.

## R12 — Hyper-V TLFS v9 nested enlightenments

R12 is the Hyper-V surface enlargement pass: five new patches extend `patches/kvm/hv-persona-full.patch` with the TLFS v9 nested-virtualization enlightenments a modern Hyper-V root partition exposes.

### D1 — patches

- `D1a hv-nested-fastpath-xmm` — fastpath hypercall ABI through XMM0..XMM5 (as opposed to GPR-only), matching TLFS v9 §15.3.1. Opt-in via `stealthvm_hv_fastpath_xmm`.
- `D1b hv-evmcs-trace-counter` — enlightened-VMCS access-trace counter exposed through the KVM-stats channel; feeds the UAPI ioctl listed below.
- `D1c hv-directhypercall-toggle` — toggle for the DirectHypercall facility (TLFS v9 §15.10), letting the guest issue direct hypercalls without the slow trampoline when `stealthvm_hv_directhypercall=1`.
- `D1d hv-enlighten-vmentry-mode` — three-mode enlightened VM-entry state machine (off / passthrough / shaped) controlled by `stealthvm_hv_enlighten_vmentry_mode`.
- `D1e hv-amd-nested-enlightened-tlb` — AMD-side nested-enlightened-TLB enlightenment (TLFS v9 §15.5.2) so the AMD persona paths in R11 can carry the matching Hyper-V surface.

### Kconfig gate

A new master gate `CONFIG_KVM_HYPERV_STEALTH=y` wraps every R12 patch. When =n all five R12 sysfs nodes disappear and all five ioctls return `-ENOTTY`; when =y the behaviour still defaults to OFF so the enlightenments are strictly opt-in.

### R12.1 — sysfs names

The five new `kvm.ko` module parameters (strict NO-OP default):

- `hv_fastpath_xmm`
- `hv_evmcs_trace`
- `hv_directhypercall`
- `hv_enlighten_vmentry_mode`
- `hv_amd_nested_tlb`

### UAPI ioctls

Two new ioctls on the `KVMIO` number space, carrying R12.1 counters out to userspace:

- `KVM_GET_HV_EVMCS_STATS` (`_IOR(KVMIO, 0xF9, struct kvm_hv_evmcs_stats)`) — returns the eVMCS access-trace counter plus per-field hit buckets.
- `KVM_GET_HV_ENLIGHTEN_VMENTRY_STATE` (`_IOR(KVMIO, 0xFA, struct kvm_hv_enlighten_vmentry_state)`) — reports the current mode + the shaped-state diff vs. hardware VMCS.

### Defaults & orchestration

All five sysfs nodes ship default=0 (OFF). Opt in by dropping an override into `conf/stealthvm.conf.d/32-hv-nested.conf`. `modules/32-hv-nested.sh` is the orchestrator: on each install it sources the conf.d override, writes the five sysfs values, and emits an `stealthvm-hv-nested.service` oneshot so the values survive reboot.

## R13 — Build-correctness & cross-stack coherence

R13 is a build-pass and cross-stack coherence sweep across R11 + R12 + the R10 holdovers:

### Kconfig build pass

Every new `=y` combination links; every new `=n` combination still builds and exposes zero sysfs nodes. R13 adds CI matrix entries for `CONFIG_KVM_HYPERV_STEALTH={y,n}` × `CONFIG_STEALTHVM_AMD_PERSONA={y,n}` × `CONFIG_STEALTHVM_INTEL_PERSONA={y,n}`.

### KVM linkage: central `stealthvm_params.c`

All 33 externs touched by R7–R12 now have single-definition storage in `patches/kvm/stealthvm_params.c`, resolving the duplicate-storage tells R10 D2 only partially covered. Each module (24/25/27/28/29/30/32/33/34/35) `extern`s rather than redeclares.

### QEMU linkage

- `v12a-env-helpers` — new helper pass that threads `STEALTHVM_PROFILE_*` env values into the QEMU ACPI patch order, so v7–v17 pick up the same profile envelope as the KVM side. (R24 F1 renamed it from `v12.5-env-helpers` so the filename sorts before `v9`/`v17` under both glob and `sort -V`.)
- `v13-amd-srat-ccd` — now links against the central `stealthvm_amd_ccd_layout` extern rather than carrying its own copy of the CCD layout corpus.

### AMD persona unify

The following module files are deduped against the central externs: `amd-cpuid-persona`, `amd-cppc`, `amd-rapl`, `amd-microcode`, `amd-msr-corpus`. R13 collapses the per-file corpora into lookup tables consumed from `stealthvm_params.c`.

### `lib/common.sh` helpers

Two new shared helpers:

- `log_module_start <id> <description>` — standard one-line banner so module ordering is grep-able.
- `require_cmd <cmd> [<package-hint>]` — single point for the "command missing" error message R7–R12 modules re-implemented several times.

### `modules/00-profile-env.sh` extraction

The `STEALTHVM_PROFILE_*` derivation logic that lived inside `11-cpuid-hardening.sh` is extracted into `modules/00-profile-env.sh`, so R11/R12/R13 modules can source the profile env without pulling in the full CPUID pass.

### `install.sh` conf.d dispatcher + `--help` self-list

`install.sh` now dispatches the `conf/stealthvm.conf.d/*.conf` fragments in lexical order and prints a self-list of the available modules and bundles with `--help`.

### R14 deferred

Three items slip to R14:

- Pre-R12 KVM patch regen against the final `stealthvm_params.c` layout (the R11 patches still reference the old file-scope symbols in a handful of hunks).
- `docs/DETECTION-VECTORS.md` full matrix refresh so every R10/R11/R12 vector gets a row.
- README R10 raw diff cleanup — closed by this F10 pass.
