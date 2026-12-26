# StealthVM

**Anti-Detect KVM/QEMU Builder** — 가상 머신의 하이퍼바이저 지문을 체계적으로 제거하는 자동화 도구

> 커널 보안 연구·견고성 분석·가상화 공격면 연구 전용. 완전히 통제되는 격리 테스트베드에서만 사용하십시오.

**Status (R25, Dec 2026)**: 38 modules · 45 patches · 8 static gates all RC=0

## Overview

StealthVM 은 KVM/QEMU/libvirt 위에 가상 머신을 **"정상 베어메탈로 보이도록"** 자동으로 조립한다. 각 모듈이 하나씩 특정 지문 벡터를 봉합하며, 결과물은 CPUID·MSR·RDTSC·SMBIOS·ACPI·PCI·TPM·Hyper-V enlightenment 서피스 전반에서 upstream QEMU 기본값과 구분되지 않는 상태의 VM 이다.

AutoVirt·Red-Pill-Detector·YAVB 같은 기존 도구가 커버하지 못하는 **깊이와 넓이**:

- **커널 패치**: 24 개 KVM 패치가 RDTSC/MSR/SMM/PMU/LBR/Hyper-V/AMD/nested-VMX 지문을 소스 레벨에서 교정.
- **QEMU 패치**: 21 개 패치가 ACPI 테이블(FADT/MADT/SRAT/HMAT/PPTT/BERT/DMAR/IVRS/MCFG/WAET) 과 메모리 레이아웃(E820/ECAM/PCI-hole), AMD SP5 루트 복합체, SMBIOS Genoa persona 를 호스트와 정합.
- **38 orchestration modules**: TPM·OVMF·CPU 핀닝·hugepages·libvirt XML·IOMMU·SMBIOS·NIC·AppArmor·systemd 훅의 전 플로우.
- **8 static gates**: 모든 패치가 `make` 없이 컴파일-가능 상태인지 CI-safe 로 검증.

## Quick Start

```bash
# 1. 클론
git clone https://github.com/Ranile053/StealthVM.git
cd StealthVM

# 2. 설정 파일 생성 (836 줄 템플릿 — 아래 Configuration 섹션 참조)
cp stealthvm.conf.example stealthvm.conf
nano stealthvm.conf                 # SMBIOS/GPU_PCI/NVME_PCI/CPU 핀닝 등을 하드웨어에 맞게 수정

# 3. 사전 점검 (파일 수정 없이 8 개 static gate 실행)
chmod +x install.sh tests/*.sh
./install.sh --self-check

# 4. 전체 자동 설치
sudo ./install.sh --full

# 또는 대화형 메뉴
./install.sh
```

**설치 전 반드시 설정**: `VM_NAME`, `VM_RAM`, `VM_VCPUS` (= `VM_SOCKETS*VM_CORES*VM_THREADS`), `SMBIOS_SYS_*`, `GPU_PCI`, `NVME_PCI`, `GUEST_CPUS`/`HOST_CPUS` (겹치면 안 됨), `HUGEPAGE_*`, `CPUID_VENDOR`, `CPUID_BRAND`, `STEALTHVM_SEED` (공통 루트 시드), `STEALTHVM_PROFILE` (SKU 식별자, `auto` 로 두면 `CPUID_BRAND` 에서 추론).

## Requirements

### 하드웨어
- **CPU**: Intel VT-x + VT-d (IOMMU) 또는 AMD-V (SVM) + AMD-Vi. x2APIC·x86_64·NX·XSAVE 필수.
- **GPU**: 패스스루용 별도 dGPU (NVIDIA/AMD) + 호스트용 iGPU 또는 2nd GPU.
- **RAM**: 32 GB+ 권장 (게스트 16 GB + 호스트 + 1G hugepages).
- **저장**: NVMe SSD ×2 권장 (호스트 / 게스트 전용).

### 소프트웨어
- **OS**: Arch Linux (기본), Debian/Ubuntu 22.04+, Fedora 38+, openSUSE Tumbleweed.
- **커널**: Linux 5.15+ (VFIO/hugepages). KVM 소스 패치 사용 시 **v6.6** 트리 (R12 이후 upstream 재검증 기준).
- **빌드체인**: `gcc`, `patch`, `iasl`, `rustc` (TPM latency injector), `python3` (ACPI AML randomizer).

### 설치가 수정하는 호스트 상태
- `/etc/default/grub` (IOMMU / `isolcpus` / `hugepages` / `tsc=reliable`)
- `/etc/modprobe.d/` (`kvm_amd enable_lbrv`, `vfio-pci ids`)
- `/etc/stealthvm/` (0400 secrets: `hv-salt`, `hv-seed`)
- `/opt/stealthvm/` (0600 state tree: `profile-env`, `tsc-env`, `rdtsc-env`, `iommu-env`, `pci-topology-env`, `amd-acpi-env`, ...)
- `/etc/apparmor.d/local/abstractions/stealthvm-kvm` (선택, 모듈 26)
- `/etc/libvirt/hooks/qemu.d/*` (VM UUID / anchor / salt 훅)
- `/etc/systemd/system/` (`stealthvm-hv-salt`, `stealthvm-rdtsc-shape`, `stealthvm-anchor-cookie-gc.timer`, `stealthvm-amd-platform` 등)

## Detection Vector Coverage

| 탐지 축 | 완화 전략 | 핵심 모듈 / 패치 |
|---|---|---|
| CPUID hypervisor bit, HV vendor | KVM 숨김 + Hyper-V persona 전체 광고 | m11, `hv-persona-full.patch`, `amd-cpuid-persona.patch` |
| CPUID topology / brand / TSC-freq 자기모순 | preflight 교차검증 (vendor↔brand↔socket×core×thread↔TSC) | m11 |
| MSR silent-zero (ignore_msrs=1) 지문 | 모델 조건부 #GP + plausible emulation | m25, `msr-gp-shaping.patch`, `perf-msrs-gp-shaping.patch` |
| RDTSC VMEXIT cost 노출 | post-exit l1_tsc_offset shim + 2-exit shadow window | m19, `rdtsc-flatten.patch`, `tsc-deadline-latency.patch` |
| MTRR/PAT/SMRR/SMI 지터 | per-microarch 코퍼스 + heavy-tail SMI mixture | m15, `mtrr-shaping.patch`, `smm-latency.patch` |
| PMU / LBR / PERF_CAPABILITIES | brand-resolved MSR 0x345/0xCE/0x1AD + CPUID.1:EDX[21] | m15, `pmu-lbr.patch`, `perf-msrs-gp-shaping.patch` |
| 메모리 레이아웃 (E820 / ECAM / PCI-hole) | UEFI-style overlay + power-of-2 hole + vendor-matched ECAM | m14, `e820-normalize.patch`, `pci-hole-randomize.patch` |
| IOMMU DMAR / RMRR / IVRS | per-seed RMRR + brand-conditioned DMAR Flags + IVHD 0x5E spoof | m18, m20, v4/v5/v11/v16 |
| ACPI MADT dual-emit (type 0 + type 9) | APIC-ID > 255 에서 type 9 only, companion HMAT | m31, `v7-madt-x2apic.patch`, `v8-srat-x2apic-affinity.patch` |
| ACPI BERT/PPTT 누락 | 테이블 추가 + AMD-shaped 4-level PPTT | m31, m35, `v12-bert-pptt.patch`, `v15-amd-pptt.patch` |
| ACPI OEM 분산 (BOCHS/BXPC) | fw_cfg_set_pio_signature + OEM uniformity | m03 (OVMF), m09, `autovirt-base.patch`, `v10-oem-uniformity.patch` |
| SMBIOS 완전 하드닝 (Types 0/1/2/3/4/11/17/22) | 월별 노트북/서버 persona 로테이션 + 교차 검증 | m10, m33, `v1-amd-genoa.patch` |
| PCI 토폴로지 ↔ RMRR BDF ↔ DSDT HID 정합 | 벤더별 BDF 코퍼스 + segment HID + PEHP CRS | m20, m22, `v5-dsdt-iommu.patch`, `v6-pcihp-cleanup.patch` |
| PCI-hotplug 식별자 (PCNT/_E01/S00..S1F) | 완전 제거 + Intel PCH RPxx 정적 템플릿 | m22, `v6-pcihp-cleanup.patch` |
| TPM 제조사 (SWTPMnnnn) | libtpms 재빌드 + EK/PCR0/latency 주입 | m04, m13 |
| TPM 응답 즉시성 | Rust cdylib LD_PRELOAD (Infineon SLB9670 지연 분포) | m13, `templates/tpm/latency-inject.rs` |
| Hyper-V TLFS v5 vs v8 vs v9 persona 불일치 | per-leaf replace-in-place + reference-TSC v9 + STIMER defaults + SIMP/SIEFP 레이아웃 | m17, m30, `hv-*` 10 개 패치 |
| Hyper-V nested enlightenment (TLB flush / IPI / evmcs) | observational trace + 5 개 nested patches (default OFF) | m32, `hv-nested-*.patch` x5 |
| per-VM uniqueness (VP_INDEX / TIME_REF_COUNT) | KVM_SET_STEALTHVM_VM_UUID ioctl + anchor cookie | m23, m27, `stealthvm-uuid-ioctl.patch`, `anchor-migration.patch` |
| AMD persona (microcode / RAPL / CPPC / SP5) | MSR shadow + CPPC emulation + SP5 북브리지 + PSP BAR | m33-m38, `amd-*.patch` x7, `v1-amd-root-complex.patch`, `v2-amd-psp.patch` |
| AMD multi-CCD topology (SRAT/HMAT/PPTT) | CCD 프록시미티 + MPDA + SLLBI 4-block | m35, v13/v14/v15/v16/v17 |
| AMD IBS MSR 윈도우 (0xC0011030..39) | host-side shadow reset — guest quiescent 보장 | m37 |
| NIC VM-vendor OUI | IEEE MA-L 검증된 OUI 풀 → macvtap passthrough | m12 |
| VMX preempt-timer fire-latency | preempt-timer-latency ndelay() shim | m21, `preempt-timer-latency.patch` |
| nested-VMX cap self-report | per-profile clear/preserve mask (MSR 0x485/0x48B/0x48C) | m24, `nested-vmx-msr-mask*.patch` |
| side-channel MSRs (ARCH_CAP/TSX_CTRL/MCU_OPT_CTRL) | profile-stable corpus + write-shadow | m28, `sidechan-msrs.patch`, `tsx-ctrl-write-shadow.patch`, `mcu-opt-ctrl-shadow.patch` |
| 레지스트리 / WMI / 드라이버 흔적 (게스트) | Windows PowerShell 클린업 + verify | `guest/cleanup.ps1`, `guest/verify.ps1` |

## Project Structure

```
StealthVM/
├── install.sh                   # 메인 런처 (대화형 메뉴 + --full / --self-check)
├── stealthvm.conf.example       # 836-line 설정 템플릿
├── conf.d/                      # /etc/stealthvm/conf.d 스타일 dispatcher 조각 (R13)
├── lib/
│   └── common.sh                # log_* / die / detect_distro / detect_cpu 공통 유틸
├── modules/                     # 39 orchestration scripts (00-38)
├── patches/
│   ├── kvm/                     # 24 KVM 소스 패치 (v6.6 upstream)
│   ├── qemu-acpi/               # 16 QEMU ACPI 패치 + autovirt-base.patch + DSL 템플릿
│   ├── qemu-amd-pci/            # 2 AMD SP5 북브리지 / PSP 패치
│   ├── qemu-memory/             # 2 E820 overlay / PCI-hole 패치
│   └── qemu-smbios/             # 1 AMD Genoa SMBIOS persona
├── scripts/
│   ├── acpi/                    # AML randomizer, iasl banner stripper, spoof_acpi
│   └── probe/                   # mtrr-pat-check (R5.1 자체점검)
├── templates/
│   ├── apparmor/                # libvirt-qemu stealthvm-kvm abstraction
│   ├── hooks/qemu               # 레거시 라이프사이클 훅
│   ├── libvirt-hooks/qemu.d/    # 현대 chain-dispatcher 훅 (80-vm-uuid, 85-anchor)
│   ├── hv-salt/                 # 0400 salt 설치 헬퍼
│   ├── hv-v9/                   # TLFS v9 코퍼스 (reference-TSC / STIMER)
│   ├── rdtsc/                   # RDTSC/TSC_DEADLINE systemd oneshot
│   ├── sidechan/                # ARCH_CAP / TSX_CTRL / VMX_PROCBASED_CTLS2 코퍼스
│   ├── systemd/                 # anchor-cookie GC, hv-salt, tmpfiles.d
│   ├── tpm/                     # EK cert inject, PCR0 reference, Rust latency injector
│   ├── profile-corpus.sh        # 프로파일 코퍼스 단일 출처
│   ├── profile-corpus.d/        # Intel 16 SKU + AMD 4 SKU per-SKU MSR overlays
│   ├── amd-pci-topology.sh      # AMD EPYC SKU 별 PCI 토폴로지 코퍼스
│   ├── stealthvm-anchor-helper.c
│   ├── stealthvm-set-vm-uuid.c
│   ├── stealthvm-msr-model-corpus.sh
│   └── uapi-stealthvm-anchor.h  # UAPI 폴백 헤더
├── tests/                       # 8 static gates + 3 helpers (ABI/conf/anchor)
├── guest/
│   ├── verify.ps1               # Windows 안티-디텍션 점검기
│   └── cleanup.ps1              # VirtIO/QEMU 잔여물 제거
└── docs/
    ├── DETECTION-VECTORS.md     # 탐지 벡터 × 모듈 매트릭스
    ├── kvm-build-validation.md  # 8 static gates 레퍼런스
    ├── r{12,13,22,23,24,25}-release-notes.md
    └── research/                # AutoVirt ACPI 분석 + R1→R2→R3 변경 이력
```

## Modules (39 total, grouped)

### 기초 (00-07)
| # | File | 역할 |
|---|---|---|
| 00 | `00-profile-env.sh` | **R13**: profile 단일 출처 `/opt/stealthvm/profile-env` (0600) 생성 |
| 01 | `01-base-setup.sh` | KVM/QEMU/libvirt/OVMF/swtpm/iasl 패키지 설치 (Arch/Debian/Fedora) |
| 02 | `02-iommu-vfio.sh` | `*_iommu=on`, VFIO 바인딩, `isolcpus`, hugepages 커널 cmdline |
| 03 | `03-ovmf-build.sh` | BOCHS/BXPC → 실제 OEM (ALASKA/AMI 등) 교체 OVMF 빌드 |
| 04 | `04-tpm-setup.sh` | libtpms 재빌드 (`TPM_PT_MANUFACTURER` readback 검증) + EK/PCR0/latency 주입 |
| 05 | `05-performance.sh` | CPU 핀닝, hugepages, IRQ 어피니티, `tsc=reliable`/`nohz_full` 커널 cmdline |
| 06 | `06-xml-generate.sh` | **핵심**: SMBIOS/CPUID/NIC/TPM/TSC/IOMMU/PCI-topology 하위 env 통합 → libvirt XML |
| 07 | `07-deploy.sh` | qcow2 생성, swtpm 시작, 도메인 정의 + start |

### 소스 패치 오케스트레이션 (08-09)
| # | File | 역할 |
|---|---|---|
| 08 | `08-kvm-patch.sh` | **R13**: `patches/kvm/*.patch` 정렬 루프 → 커널 소스 패치 + `kvm.ko` 재빌드 |
| 09 | `09-qemu-acpi-hardening.sh` | **R22 F1 + R25 F5**: autovirt-base + v3..v17 체인; entry-level `.autovirt-applied` sentinel (R25) |

### R4 — 하드웨어 persona 심화 (10-13)
| # | File | 역할 |
|---|---|---|
| 10 | `10-smbios-hardening.sh` | **R4-D1**: Types 0/1/2/3/4/11/17/22 월별 노트북 persona 로테이션 |
| 11 | `11-cpuid-hardening.sh` | **R4-D2**: topology/TSC-freq/brand 자기모순 사전 검증 + vendor 교차 |
| 12 | `12-nic-hardening.sh` | **R4-D3**: IEEE MA-L OUI 풀 + macvtap 판정 + virtio 블랙리스트 |
| 13 | `13-tpm-timing-deep.sh` | **R4-D4**: libtpm-latency.so (rustc) 빌드 + swtpm 소스 재패치 |

### R5 — 메모리 레이아웃 + MSR shaping (14-15)
| # | File | 역할 |
|---|---|---|
| 14 | `14-memory-layout-hardening.sh` | **R5.1 D1+D3**: ECAM 벤더-분리 풀, pci-hole64 power-of-2, E820/PCI-hole 랜덤화 |
| 15 | `15-pmu-lbr-hardening.sh` | **R5.1 D2+D4**: SKU 별 turbo bins, perf_caps, SMRR TSEG 풀, heavy-tail SMI 지터 |

### R6 — 타이밍 / HV MSR / IOMMU ACPI (16-18)
| # | File | 역할 |
|---|---|---|
| 16 | `16-timing-hardening.sh` | **R6.1 D1**: TSC/LAPIC/HPET coherence (`tsc-env` / `tsc-adjust.env` 단일 권위) |
| 17 | `17-hv-msr-hardening.sh` | **R6.1 D2**: hypercall-page per-seed stub + partition salt (0400) + sysfs push |
| 18 | `18-iommu-acpi.sh` | **R6.1 D3**: per-seed RMRR, 벤더별 BDF, brand-conditioned DMAR Flags |

### R7 — RDTSC / PCI 토폴로지 / HV persona full (19-20)
| # | File | 역할 |
|---|---|---|
| 19 | `19-rdtsc-shaping.sh` | **R7.1 D1**: per-seed RDTSC jitter + TSC_DEADLINE arm/fire (`rdtsc-env` 0600) |
| 20 | `20-pci-topology-hardening.sh` | **R7 D2**: xHCI/iGPU BDF + PCIHP HID + RMRR BDF 리스트 (18 소비, 06 소비) |

### R8 — preempt-timer / pcihp / VM-UUID / MSR #GP (21-23)
| # | File | 역할 |
|---|---|---|
| 21 | `21-preempt-timer-latency.sh` | **R8.1 D1**: VMX preempt-timer host 지원 검증 + `preempt-timer-latency` KVM 패치 |
| 22 | `22-pcihp-hardening.sh` | **R8 D2**: PCNT/_E01/S00..S1F/_GPE._L01/_L02 제거 + Intel PCH RPxx 템플릿 |
| 23 | `23-vm-uuid-plumbing.sh` | **R8.1 D3**: `KVM_SET_STEALTHVM_VM_UUID` helper + libvirt qemu.d 훅 |

### R9 — nested VMX / perf-MSR #GP / AppArmor / anchor migration / side-channel (24-28)
| # | File | 역할 |
|---|---|---|
| 24 | `24-fastpath-nested.sh` | **R9 D1**: fastpath-preempt-timer + nested-vmx-msr-mask 패치 오케스트레이터 |
| 25 | `25-perf-msrs-gp.sh` | **R9.1 D2**: perf-msrs pre-dispatch #GP gate (audit-hardened, 0600 state) |
| 26 | `26-apparmor.sh` | **R9 D3**: libvirt-qemu `stealthvm-kvm` AppArmor abstraction |
| 27 | `27-anchor-migration.sh` | **R9 D3**: live-migration-aware anchor cookie + 선택 KVM 패치 |
| 28 | `28-sidechan-msrs.sh` | **R9.1 D4**: `IA32_ARCH_CAPABILITIES` + `IA32_TSX_CTRL` profile-stable shaping |

### R10 — profile 통합 / HV v9 / ACPI deep tables (29-31)
| # | File | 역할 |
|---|---|---|
| 29 | `29-profile-coherence.sh` | **R10 D2**: profile/sidechan/fastpath/smbios env 가 같은 persona 쓰는지 검증 |
| 30 | `30-hv-v9-persona.sh` | **R10 D3**: TLFS v9 reference-TSC + STIMER defaults + SYNIC SIMP/SIEFP + CPUID 0x40000005/6 |
| 31 | `31-acpi-deep-tables.sh` | **R10 D4**: MADT/SRAT x2APIC, MCFG base, OEM uniformity, DMAR cap mask, BERT/PPTT 토글 |

### R11-R12 — HV nested / AMD persona (32-36)
| # | File | 역할 |
|---|---|---|
| 32 | `32-hv-nested.sh` | **R12.1 D1**: fastpath-xmm / evmcs-trace / directhypercall / enlighten-vmentry-mode / AMD nested-TLB (모두 기본 OFF) |
| 33 | `33-amd-smbios.sh` | **R11 C3**: AMD persona SMBIOS 봉투 + libvirt `<qemu:commandline>` bridge |
| 34 | `34-amd-msr-shaping.sh` | **R11 D3**: AMD Zen4/Zen5 MSR sysfs knob (amd_persona/amd_patch_level/amd_rapl_tdp_w) |
| 35 | `35-amd-acpi-deep.sh` | **R11 D4 + R16 F8**: v13 SRAT/CCD + v14 HMAT + v15 Zen4 PPTT + v16 IVRS + v17 SP5/SP6 MCFG |
| 36 | `36-amd-platform.sh` | **R11 D5 + R16 F8**: AMD microcode (MSR 0x8B) / RAPL / CPPC + SP5 root complex + PSP stub |

### R17-R20 — AMD IBS / RAPL (37-38)
| # | File | 역할 |
|---|---|---|
| 37 | `37-amd-ibs-shaping.sh` | **R17**: AMD IBS 10-MSR 윈도우 (0xC0011030..39) host-side shadow reset |
| 38 | `38-amd-rapl.sh` | **R20 F4**: AMD RAPL 운영자 오버라이드 (`stealthvm_amd_rapl_tdp_uw` / `amd_rapl_taskspec` / `amd_rapl_canonical` sysfs live push) |

## Patch Set

### KVM (`patches/kvm/`) — 24 patches, Linux v6.6

**인프라**
- `00-stealthvm-params-def.patch` — StealthVM 모듈 파라미터 단일 출처 (`stealthvm_params.c`)
- `kconfig-hv-stealth.patch` — `CONFIG_KVM_HYPERV_STEALTH` (default n) + Makefile 와이어

**R5 — MTRR/PAT/SMRR/SMI/PMU/LBR**
- `mtrr-shaping.patch`, `smm-latency.patch`, `pmu-lbr.patch`

**R6.1 — Hyper-V MSR shaping**
- `hv-msr-shape.patch` — TSC/APIC freq, VP_INDEX crc, GUEST_OS_ID strict, TLFS v5 synthesis

**R7.1 — RDTSC + TSC_DEADLINE + HV persona full**
- `rdtsc-flatten.patch` — post-exit `l1_tsc_offset` shim + 2-exit shadow window
- `tsc-deadline-latency.patch` — WRMSR(0x6E0) arm + fire latency (VMCS 0x482E)
- `hv-persona-full.patch` — HvCallGetVpIndexFromApicId, cluster-IPI, VP_ASSIST, TIME_REF_COUNT sha256 anchor

**R8.1 — preempt-timer / UUID / MSR #GP**
- `preempt-timer-latency.patch`, `tsc-adjust-multisocket.patch`
- `stealthvm-uuid-ioctl.patch` — `KVM_SET_STEALTHVM_VM_UUID` + `KVM_QUEUE_STEALTHVM_VM_UUID`
- `msr-gp-shaping.patch` — MODEL-conditional allowlist (SKX/CLX/ICX/ADL/RPL/SPR/CFL)

**R9 — fastpath / nested-VMX / perf-MSR / anchor migration / side-channel**
- `fastpath-preempt-timer.patch` — gate `vmx_exit_handlers_fastpath` for preemption timer + WRMSR
- `nested-vmx-msr-mask.patch`, `nested-vmx-msr-mask-spr.patch`, `nested-vmx-preempt-disable.patch`
- `perf-msrs-gp-shaping.patch` — pre-dispatch #GP (0x345 post-lock, 0xCE/0x38E RO, 0x38F/0x38D dynamic)
- `anchor-migration.patch` — `KVM_{GET,SET}_STEALTHVM_ANCHOR_STATE`
- `sidechan-msrs.patch` — IA32_ARCH_CAPABILITIES + IA32_TSX_CTRL fixed-u64 corpus

**R10 — HV TLFS v9 / write-shadows**
- `hv-reference-tsc.patch`, `hv-stimer-defaults.patch`, `hv-synic-simp-siefp.patch`
- `hv-cpuid-40000005-6.patch`, `hv-crash-ctl.patch`
- `tsx-ctrl-write-shadow.patch`, `mcu-opt-ctrl-shadow.patch`

**R12 — HV nested enlightenment (default OFF)**
- `hv-nested-fastpath-xmm.patch` — observational classifier + tracepoint
- `hv-evmcs-trace-counter.patch` — L1 eVMCS clean-fields observation
- `hv-directhypercall-toggle.patch` — tri-state CPUID 0x4000000A bit 17
- `hv-enlighten-vmentry-mode.patch` — eVMCS `enlighten_vmentry` observation
- `hv-amd-nested-enlightened-tlb.patch` — AMD persona CPUID 0x4000000A bit 22

**R11 — AMD persona**
- `amd-cpuid-persona.patch` — CPUID 0x0/0x1/0x80000008/1D/1E/1F
- `amd-msr-corpus.patch` — Zen4 shadow for `[0xC0010000, 0xC001FFFF]`
- `amd-microcode-version.patch` — MSR 0x8B (MSR_AMD64_PATCH_LEVEL)
- `amd-cppc.patch` — MSRs 0xC00102B0..B4 (CPPC CAP1/ENABLE/CAP2/REQ/STATUS)
- `amd-rapl.patch` — MSRs 0xC0010299/9A/9B (energy counters)

### QEMU-ACPI (`patches/qemu-acpi/`) — 16 patches + autovirt-base, 11.0.3

| Patch | 역할 | 특이사항 |
|---|---|---|
| `autovirt-base.patch` | fw_cfg_set_pio_signature + 하위 패치용 공통 스캐폴딩 | shared base — v3~v17 가 전부 의존 |
| `v3-delta.patch` | DMA-path twin of fw_cfg PIO vendor-signature setter | R23 pristine rewrite |
| `v4-iommu.patch` | DMAR/IVRS 빌더 — INTR_REMAP 강제, RMRR 범위 파싱 | R6.1 D3 |
| `v5-dsdt-iommu.patch` | DSDT Device(IOMU)/IOMX/PEHP + 벤더별 `_CRS` MMIO | **F4 baseline** (fuzz=3 re-anchors) |
| `v6-pcihp-cleanup.patch` | PCNT/_E01/S00..S1F/_GPE 제거 + Intel RPxx 템플릿 | **F4 baseline** |
| `v7-madt-x2apic.patch` | MADT type 0 dual-emit 수정 — APIC-ID > 255 에서 type 9 only | R23 pristine rewrite |
| `v8-srat-x2apic-affinity.patch` | SRAT type 2 per-CPU (die index) + multi-die HMAT | R23 pristine rewrite |
| `v10-oem-uniformity.patch` | 모든 ACPI 테이블 OEM 헤더 통일 (`ALASKA`/`INTEL`/`_ASUS_`/`DELL`) | R10 D4 |
| `v11-dmar-cap-mask.patch` | DMAR `VTD_CAP_REG`/`VTD_ECAP_REG` 벤더별 silicon 값 | R10 D4 |
| `v12-bert-pptt.patch` | BERT (WHEA/APEI) + PPTT (scheduler topology) 추가 | R23 pristine rewrite |
| `v12a-env-helpers.patch` | `hw/acpi/stealthvm.c` — v13/v14/v15/v17 공용 helper | **R24 F1** (v12.5→v12a 개명) |
| `v12b-mcfg-base.patch` | MCFG base 칩셋 persona 오버라이드 테이블 | **R24 F6** (v9→v12b 개명), **F4 baseline** |
| `v13-amd-srat-ccd.patch` | AMD multi-CCD proximity-domain (Genoa/Bergamo/Siena/Turin) | **F4 baseline** |
| `v14-amd-hmat-ccd.patch` | AMD HMAT (MPDA per-CCD + SLLBI 4-block: local 12/14 ns, cross 85/90 ns) | R24 HMAT env vars |
| `v15-amd-pptt.patch` | AMD 4-level PPTT (socket/CCD/CCX/core + per-core L1D/L1I/L2) | **F4 baseline**, R23 F1 |
| `v16-ivrs-cap-mask.patch` | IVHD flags byte 0xD1 → 0x5E (real Zen4 Genoa) | R20 F1 |
| `v17-amd-mcfg-ivrs.patch` | per-socket MCFG default (SP5 → 0xE0000000, SP6 → 0xC0000000) + IOMMU BDF pin | **F4 baseline** |

**F4 baseline**: 6 패치가 `patch -F3` 재적용 시 context 가 다른 위치에 재앵커됨. Module 09 의 entry-level `.autovirt-applied` sentinel (R25 F5) 이 production 에서 재적용 자체를 차단해 완화.

### QEMU-AMD-PCI (`patches/qemu-amd-pci/`) — 2 patches

- `v1-amd-root-complex.patch` — `hw/pci-host/amd_sp5.c` (NEW) AMD SP5 북브리지 (vendor 0x1022 / dev 0x14B1 Genoa Northbridge) + `-global q35-pcihost.amd-persona=on` fallback
- `v2-amd-psp.patch` — `TYPE_AMD_PSP` PCI 디바이스 (vendor 0x1022 / dev 0x1485, class 0x108000) + bar0 1 MiB

### QEMU-Memory (`patches/qemu-memory/`) — 2 patches

- `e820-normalize.patch` — UEFI-style E820 overlay + `STEALTHVM_MEMLAYOUT_NO_RESMEM_END` tri-state
- `pci-hole-randomize.patch` — `STEALTHVM_ECAM_BASE/SIZE` / `STEALTHVM_MAX_RAM_BELOW_4G` / `STEALTHVM_PCI_HOLE64_SIZE` env 로 `q35_host_initfn()` + `pc_machine_initfn()` 오버라이드

### QEMU-SMBIOS (`patches/qemu-smbios/`) — 1 patch

- `v1-amd-genoa.patch` — AMD EPYC Genoa/Bergamo/Siena/Turin persona 벤더 테이블, Type 4 `processor_manufacturer_str` + `family2` (0xB3 Zen / 0xC0 Zen5)

## Static Verification Tier (8 gates, all RC=0 on R25)

패치가 `patch -F3` 로는 깨끗이 적용되지만 `make` 시점에 깨지는 class 를 CI-safe 로 봉합. `tests/*.sh` 가 패치/모듈/설정 트리를 **텍스트 레벨**로 검증하므로 Windows CI 에서도 실행 가능.

| # | Gate | 무엇을 잡나 | Era |
|---|---|---|---|
| 1 | `check-qemu-patch-counts.sh` | `@@ -A,B +C,D @@` 헤더가 body 와 실제로 일치하는지 | R20 F6 |
| 2 | `check-kvm-symbol-collisions.sh` | 중복 var def (S1), storage-class 충돌 (S2), 중복 `module_param` (S3), 중복 `EXPORT_SYMBOL` (S4), undefined extern (S5), orphan `MODULE_PARM_DESC` (S6) | R19 F7 + R20 F6 |
| 3 | `check-qemu-patch-pristine-symbols.sh` | +라인의 identifier (arrow `x->Y`, call `Y(`, **dot `x.Y`** R25 F1) 가 pristine QEMU 11.0.3 에 존재하는지 | R23 F6 + R25 F1 |
| 4 | `check-stealthvm-env-collisions.sh` | STEALTHVM_* env default literal 충돌 + 미문서화 env | R24 F3 |
| 5 | `check-qemu-apply-order.sh` | `sort` vs `sort -V` 양쪽 콜레이션에서 체인 적용 결과 동일한지 | R24 F4 |
| 6 | `check-qemu-patch-module-wiring.sh` | 모든 `v*.patch` 가 module 09 `gate_for` 에 있고, 모든 entry 가 실제 파일 참조하는지 | **R25 F3** |
| 7 | `check-qemu-patch-apply-idempotent.sh` | `--fuzz=3` 재적용 시 silent DOUBLE_APPLY — baseline allowlist 밖이면 fail | **R25 F4** |
| 8 | `check-qemu-acpi-chain.sh` | 풀 체인 dynamic apply smoke (QEMU 소스 트리 필요; 없으면 CI-safe skip) | R21 F6 → R24 F2 |

**실행**: `./install.sh --self-check` 가 8 개를 모두 돌린다. 개별 실행: `bash tests/<gate>.sh`. 모든 gate 는 pristine QEMU 트리가 없으면 CI-safe skip (exit 0).

## Configuration (`stealthvm.conf.example`, 836 lines)

설정은 46 개 그룹으로 나뉘어 있고, 대부분은 `""` 혹은 `auto` 로 두면 `STEALTHVM_SEED` 로부터 유도된다. **반드시 설정해야 하는 변수** (아래 묶음) 20 개를 제외하면 그대로 둬도 동작한다.

### 반드시 설정
```bash
# VM 식별 / 리소스
VM_NAME="win11-stealth"
VM_RAM="16"                              # GiB; hugepage 수와 일치
VM_VCPUS="8"
VM_SOCKETS=1; VM_CORES=4; VM_THREADS=2   # 곱 = VM_VCPUS 필수 (R4-D2 preflight)

# SMBIOS — dmidecode 출력 그대로 복사 권장
SMBIOS_SYS_MANUFACTURER="ASUSTeK COMPUTER INC."
SMBIOS_SYS_PRODUCT="ROG STRIX B550-F GAMING"
SMBIOS_CPU_MANUFACTURER="GenuineIntel"
# (전 블록은 example 파일 참조)

# SMBIOS 프로파일 — 월별 로테이션(""), 혹은 고정 (dell_xps_15_9510 등)
SMBIOS_PROFILE=""
SMBIOS_SEED=""                           # VM_NAME sha256 로부터 자동 유도

# GPU / NVMe
GPU_PCI="01:00.0"
GPU_AUDIO_PCI="01:00.1"
GPU_VENDOR_ID="10de"
GPU_DEVICE_ID="2504"
NVME_PCI="03:00.0"

# NIC
NIC_PASSTHROUGH_MODE="auto"              # auto/direct/none

# CPU 핀닝
GUEST_CPUS="4-11"
HOST_CPUS="0-3"
ISOLATE_CPUS="true"

# Hugepages
HUGEPAGE_SIZE="1G"
HUGEPAGE_COUNT="16"                      # VM_RAM / 1G

# CPUID (R4-D2 교차검증)
CPUID_VENDOR="GenuineIntel"              # SMBIOS_CPU_MANUFACTURER 와 호스트 CPU 와 일치
CPUID_BRAND="Intel(R) Core(TM) i7-12700K CPU @ 3.60GHz"
CPUID_TSC_FREQ="3600000"
CPUID_STRICT="true"

# 공통 시드 — R5+ 전 모듈의 유도 소스
STEALTHVM_SEED=""                        # 비우면 VM_NAME+machine-id+YYYYMM

# profile persona — R10 single source of truth
STEALTHVM_PROFILE="auto"                 # auto/off/adl/adl-p/rpl/rpl-s/skx/clx/icx/spr/genoa/...

# 호스트 CPU 벤더
STEALTHVM_HOST_VENDOR="auto"             # /proc/cpuinfo 폴백

# 마스터 게이트
KVM_PATCH="true"                         # R5+ KVM 패치 전체의 strict NO-OP 게이트
QEMU_PATCH="true"                        # QEMU 소스 패치
QEMU_ACPI_BUILD="true"                   # module 09 ACPI 하드닝
MEMLAYOUT_HARDENING="true"               # R5 D1/D3
PMU_LBR_HARDENING="true"                 # R5 D2/D4

# TPM
TPM_TYPE="swtpm"                         # swtpm/passthrough
TPM_MANUFACTURER="IFX"                   # IFX/STM/INTC/AMD/NTC
TPM_MANUFACTURER_FULL="Infineon"

# ACPI OEM
ACPI_OEM_ID="ALASKA"
ACPI_OEM_TABLE_ID="A M I"
ACPI_CREATOR_ID="AMI "
```

### 피쳐 플래그 — 과거 라운드 호환 유지
R13 이후 모든 R{N} shaping 모듈은 default 가 빈 문자열/0 이어서, 설정하지 않으면 R{N-1} 과 **byte-identical** 로 동작한다. 추가 shaping 을 켜려면 해당 변수를 `1`/`true` 로 설정하거나 특정 값을 지정하면 된다.

주요 피쳐 플래그:
```bash
STEALTHVM_ACPI_DEEP_ENABLE="0"        # R10 D4 MADT/SRAT/MCFG/OEM/DMAR/BERT
STEALTHVM_HV_V9_ENABLE="0"            # R10 D3 TLFS v9 persona
STEALTHVM_PERF_MSR_GP_SHAPING="0"     # R9.1 D2 (initramfs modprobe 필요 시만)
STEALTHVM_AMD_IBS_SHADOW_RESET="0"    # R17 — AMD 전용
STEALTHVM_HMAT=""                     # R24 — v14 HMAT emission (빈 값이면 off)
STEALTHVM_AMD_HMAT_LOCAL_RD_NS=""     # R24 — Zen 4 기본값 사용
# ... (총 10 개의 STEALTHVM_AMD_HMAT_* dial)
```

**전체 변수 목록은 `stealthvm.conf.example` 과 `patches/qemu-acpi/README.md` 참조.**

## Guest Scripts (Windows 11)

VM 안에서 관리자 권한으로 실행:

### `guest/verify.ps1`
10 개 탐지 축을 자동 점검하고 PASS/FAIL 통과율을 표시: SMBIOS/WMI, ACPI 테이블, PCI 디바이스, 디스크/네트워크, 레지스트리, 드라이버, TPM, Secure Boot, 타이밍.

### `guest/cleanup.ps1`
설치 후 1회 실행 권장: VirtIO/QEMU 드라이버 잔여물 제거, 레지스트리 VM 흔적 삭제, Guest Agent 서비스 비활성화, 유령 디바이스/드라이버 패키지 제거.

## Operator Workflows

### 첫 설치 (전체 자동)
```bash
cp stealthvm.conf.example stealthvm.conf
nano stealthvm.conf                     # Required 블록 수정
sudo ./install.sh --self-check          # 8 gates 검증 (호스트 상태 안 건드림)
sudo ./install.sh --full                # 전체 플로우: 01→38 순차 실행
sudo reboot                             # IOMMU + isolcpus + hugepages 적용
sudo virsh start win11-stealth
# → guest/verify.ps1 로 검증
```

### 대화형 (선택 실행)
```bash
sudo ./install.sh                       # 메뉴 UI
# 1 = 전체 설치, 2 = 선택 모듈, 3 = 재설치, 9 = self-check
```

### 재설치 / 업데이트
R5+ 의 모듈은 대부분 idempotent 하다. 특히 module 09 는 R25 F5 이후 `.autovirt-applied` sentinel 로 재실행을 차단한다. 강제 재적용:
```bash
sudo rm /opt/stealthvm/.autovirt-applied
sudo rm /opt/stealthvm/qemu-${QEMU_VERSION}/.autovirt-applied
sudo ./install.sh --module 09
```

### 개발자 self-check (파일 수정 없음)
```bash
./install.sh --self-check
# 또는 개별 gate:
bash tests/check-qemu-patch-apply-idempotent.sh
bash tests/check-qemu-patch-module-wiring.sh
# 모두 pristine QEMU 트리 미존재 시 CI-safe skip (exit 0)
```

### 로그 / 디버깅
```bash
# 설치 로그
/var/log/stealthvm-install.log
# libvirt 훅 로그 (VM UUID / anchor)
/var/log/libvirt/hooks/*.log
# 모듈별 state
ls -la /opt/stealthvm/           # profile-env, tsc-env, rdtsc-env, iommu-env, ...
sudo cat /etc/stealthvm/hv-salt  # 0400 root — salt 확인
```

## Round History (compressed)

| R | Theme | 주요 산출 |
|---|---|---|
| R1-R3 | 기초 anti-detect 파이프라인 | AutoVirt 대비 SMBIOS/ACPI/Hyper-V 확장 |
| R4 (D1-D4) | SMBIOS / CPUID / NIC / TPM 심화 | 월별 persona 로테이션, preflight 교차검증 |
| R5.1 | 메모리 레이아웃 + MSR shaping | ECAM/E820 랜덤화, SMRR TSEG 풀, heavy-tail SMI |
| R6.1 | 타이밍 / HV MSR / IOMMU ACPI | TSC coherence, HV hypercall-page, per-seed RMRR |
| R7.1 | RDTSC + PCI 토폴로지 + HV persona full | post-exit TSC shim, TLFS v8, PCI topology↔RMRR BDF |
| R8.1 | preempt-timer / pcihp / VM-UUID / MSR #GP | VMX preempt-timer fire-latency, PCNT/_E01 제거, per-VM UUID ioctl |
| R9 | fastpath / nested-VMX / AppArmor / anchor migration / side-channel | 5 개 추가 KVM 패치 + migration-aware anchor |
| R10 | profile 통합 / HV v9 / ACPI deep tables | single source of truth profile, TLFS v9 reference-TSC |
| R11 | AMD persona 전체 | AMD CPUID/MSR/CPPC/microcode/RAPL + SP5 북브리지 + PSP |
| R12 / R12.1 | HV nested enlightenment + Kconfig 분리 | fastpath-xmm/evmcs/directhypercall/enlighten-vmentry/AMD-TLB, `CONFIG_KVM_HYPERV_STEALTH` |
| R13 | Build-correctness pass (no new features) | v6.6 upstream + fresh-checkout 재검증 101 결함 fix |
| R14-R17 | AMD MSR / microcode / IBS | AMD 심화 |
| R18 | KVM static gate | `check-kvm-symbol-collisions.sh` 도입 (R18 F6) |
| R19 | 체인 apply smoke | `check-qemu-acpi-chain.sh` |
| R20 | AMD RAPL / qemu-acpi F1 cap mask | 모듈 38 + v11/v16/v17 F1 |
| R21 | autovirt-base ship | `autovirt-base.patch` repo-local |
| R22 | tree-hygiene | v2-cumulative 제거, 레거시 compat 폐기 |
| R23 | pristine QEMU rewrite + pristine-symbol gate | v3/v7/v8/v12/v15 rewrite, `check-qemu-patch-pristine-symbols.sh` |
| R24 | 파일명 콜레이션 안전성 + 2 new gates | v12.5→v12a, v9→v12b, env-collisions + apply-order |
| R25 | dot-access coverage + module-wiring + apply-idempotent + m09 entry sentinel | 3 new features on existing gate, 2 new gates, actual production mitigation |

**상세**: `docs/r{12,13,22,23,24,25}-release-notes.md`.

## vs AutoVirt

| 기능 | AutoVirt | StealthVM R25 |
|---|:---:|:---:|
| 패키지 설치 / GPU passthrough / CPUID 숨김 | ✅ | ✅ |
| SMBIOS 완전 하드닝 (Types 0/1/2/3/4/11/17/22 + persona 로테이션) | ❌ | ✅ |
| ACPI OEM 패치 (BOCHS → ALASKA/INTEL/DELL 통일) | ❌ | ✅ |
| Hyper-V enlightenment (v5/v8/v9 persona) | ❌ | ✅ |
| NVMe/NIC/USB passthrough | ❌ | ✅ |
| CPU 핀닝 / hugepages | ❌ | ✅ |
| TPM 제조사 위조 (libtpms 재빌드 + EK/PCR0/latency) | ⚠️ 기초 | ✅ |
| KVM 소스 패치 (24 patches) | ❌ | ✅ |
| 게스트 검증 / 클린업 (PowerShell) | ❌ | ✅ |
| libvirt 훅 체인 | ❌ | ✅ |
| E820 overlay + ECAM/PCI-hole 랜덤화 | ❌ | ✅ R5 |
| MTRR/PAT/SMRR/SMM/PMU/LBR shaping (per-microarch) | ❌ | ✅ R5 |
| RDTSC post-exit TSC shim | ❌ | ✅ R7 |
| VMX preempt-timer fire-latency | ❌ | ✅ R8 |
| per-VM UUID → KVM anchor | ❌ | ✅ R8 |
| MSR #GP shaping (silent-zero 대체) | ❌ | ✅ R8/R9 |
| AMD persona 전체 (Zen4/Zen5 + SP5/SP6 + PSP + RAPL) | ❌ | ✅ R11-R20 |
| Hyper-V TLFS v9 persona | ❌ | ✅ R10 |
| Hyper-V nested enlightenment (opt-in) | ❌ | ✅ R12 |
| ACPI deep tables (MADT x2APIC, SRAT, HMAT, PPTT, BERT, DMAR, IVRS) | ❌ | ✅ R10/R11 |
| Static verification tier (8 gates) | ❌ | ✅ R18-R25 |

## Troubleshooting

### `--self-check` 가 fail
- `check-qemu-patch-apply-idempotent.sh` NEW DOUBLE_APPLY: 새 패치가 `--fuzz=3` 재적용 시 재앵커 중. 해당 패치의 context 를 유일하게 다듬거나, `BASELINE_DOUBLE_APPLY` 에 추가 (rationale 주석 필수).
- `check-qemu-patch-module-wiring.sh` MISSING_WIRING: 새 패치의 `gate_for[...]` 엔트리를 `modules/09-qemu-acpi-hardening.sh` 에 추가.
- `check-qemu-patch-pristine-symbols.sh` STALE_SYMBOL / STALE_DOT_FIELD: +라인의 identifier 가 pristine QEMU 11.0.3 에 없음. 심볼 오타이거나 `autovirt-base` 로 추가해야 함.

### `./install.sh --full` 중 module 09 가 fail
- `./install.sh --self-check` 로 패치 체인 사전 검증. pass 하면 `/tmp/stealthvm-m09-*.log` 확인.
- `.autovirt-applied` sentinel 존재 시 (R25 F5): module 09 가 재실행을 차단. 강제 재적용은 `sudo rm $QEMU_DIR/.autovirt-applied`.

### `virsh start` 가 AppArmor DENIED
- `modules/26-apparmor.sh` 가 실행됐는지 확인. `STEALTHVM_APPARMOR_ENABLE=true` 필요.
- `sudo aa-status | grep libvirt` → `libvirt-<uuid>` 프로파일에 `stealthvm-kvm` abstraction 포함되어야 함.

### 게스트에서 `tpm2_getcap` 가 여전히 SWTPMnnnn 리턴
- `modules/04` 가 `TPM_PATCH_SOURCE=true` 로 실행됐는지 확인 (libtpms 소스 패치 + 재빌드 필요).
- `tpm2_getcap -c properties-fixed TPM_PT_MANUFACTURER` 값이 설정한 `TPM_MANUFACTURER` 와 일치해야 함.

### Windows 에서 `vgk.sys` / `EasyAntiCheat_EOS.sys` 가 VM detect
- `guest/verify.ps1` 로 축별 통과율 확인. 특히:
  - CPUID 0x40000000 `KVMKVMKVM` 노출 → `11-cpuid-hardening.sh` 재실행 + `HV_VENDOR_ID` 설정 재검증.
  - TPM 벤더 `SWTM` → `modules/04` `TPM_MANUFACTURER` + readback 체크.
  - ACPI OEM `BOCHS/BXPC` → `modules/03` (OVMF) + `modules/09` (QEMU) 둘 다 필요.

## Development

### 패치 추가 흐름
1. `patches/<subsystem>/<name>.patch` 작성 (`patch -p1` 포맷, unified diff).
2. `./install.sh --self-check` → 8 gate 중 어느 것이 fail 하는지 확인.
3. 필요 시 `modules/09-qemu-acpi-hardening.sh` 의 `gate_for` 맵에 엔트리 추가.
4. 새 env 변수 사용 시 `stealthvm.conf.example` + `patches/qemu-acpi/README.md` 둘 다에 문서화 (gate 4 가 체크).
5. pristine QEMU 트리에 없는 identifier 사용 시 `autovirt-base.patch` 로 선행 추가 (gate 3 이 체크).
6. 라운드 종료 시 `docs/r{N}-release-notes.md` 작성.

### 테스트 스타일
- 모든 테스트는 pristine 트리 미존재 시 `exit 0` (CI-safe skip).
- `set -Eeuo pipefail` 필수.
- `info:` / `warn:` / `err:` / `ok:` / `FAIL:` 로그 프리픽스.
- Exit code 규약: 0 clean, 1 violation, 2 setup error.

### 코드 스타일
- Bash: POSIX 지향 + bash array. shellcheck 통과 (`conf-example-lint.sh` 가 체크).
- C: KVM/QEMU 는 원 프로젝트 스타일 (Linux kernel / QEMU codingstyle).
- Python: `scripts/acpi/*.py` 는 PEP 8.

## Documentation

- [`docs/DETECTION-VECTORS.md`](docs/DETECTION-VECTORS.md) — 탐지 벡터 × 모듈 매트릭스 (Vanguard / EAC / CrowdStrike)
- [`docs/kvm-build-validation.md`](docs/kvm-build-validation.md) — 8 static gates 상세 레퍼런스
- [`docs/r25-release-notes.md`](docs/r25-release-notes.md) — 최신 라운드 상세
- [`patches/qemu-acpi/README.md`](patches/qemu-acpi/README.md) — ACPI 패치 체인 적용 순서 + env 변수 문서
- [`patches/qemu-acpi/autovirt-requirements.md`](patches/qemu-acpi/autovirt-requirements.md) — AutoVirt base 심볼 요구사항

## Disclaimer

이 도구는 **커널 보안 연구, 견고성 분석, 가상화 보안 연구** 목적으로 제작되었다. 연구자가 완전히 통제하는 격리 테스트베드 환경에서의 사용을 전제한다. 상용 안티-치트/안티-바이러스/안티-봇 시스템을 **우회할 목적으로 사용하는 것은 각 서비스의 이용약관 위반이며**, 저자는 그러한 사용에 어떠한 책임도 지지 않는다.

## License

GPL-3.0
