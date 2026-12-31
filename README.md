# StealthVM

**Configuration QA VM Builder** — KVM/QEMU 가상 머신 자동 구축 도구

> 커널 보안 연구·견고성 분석을 위한 테스트베드 환경 구축 자동화

## Overview

StealthVM 는 KVM/QEMU host-passthrough QA 게스트를 네이티브 머신에 가깝게 구성하는
자동화 도구다. 모듈 `00..40`이 CPU/펌웨어/타이밍/MSR/ACPI/TPM 표면을, 게스트
PowerShell 스크립트가 게스트-내부 아티팩트를 다룬다. 두 계층으로 나뉜다:

- **stock `kvm.ko` 로 활성(커널 재빌드 불필요)** — SMBIOS/ACPI 위조, CPUID
  하이퍼바이저-비트 off + KVM PV 숨김(`HV_POLICY=hidden` 기본), CPUID 0x1F SKU
  레지스트리 방출, NIC/OUI 하드닝, CPU 핀닝/hugepages, swtpm/OVMF.
- **패치된 `kvm.ko`/`qemu` 요구(기본 VM 설치와 별도)** — CPUID
  0x15/0x16 forwarding, RDTSC/VMEXIT host-gap 보정 + exit-class, INVD/WBINVD 캐시
  충실도, VMCALL fallback #UD, MSR #GP shaping(`ignore_msrs=0` 베이스라인), HV
  persona(features 모드), AMD Zen4/5 persona, ACPI deep tables(QEMU 11.0.3).

관측 축별 "지원 / 부분 / 미지원 / 게스트 이미지 의존 / 실측 필요" 판정과 경로:행
근거는 **[하드웨어 패리티 매트릭스](docs/baremetal-readiness-matrix.md)** 를 보라.
이 도구는 **"전부 우회"를 주장하지 않는다** — 실제 벤더 서명 TPM attestation,
호스트 TSX active 시 per-guest XBEGIN #UD, 공유 호스트 타이밍, 게스트-내부 상태
(레지스트리·커널 이미지·VBS)는 KVM 단독으로 보장 불가다(매트릭스 "KVM 단독 불가"
절 참조).

| 표면 그룹 | 대표 메커니즘 | 모듈 |
|-----------|---------------|------|
| CPUID 하이퍼바이저 비트/벤더 leaf | `hypervisor` feature disable + `<kvm hidden>` + `HV_POLICY=hidden` | 06, 11 |
| CPUID 0x0B/0x1F 토폴로지 | SKU 레지스트리 + `x-force-cpuid-0x1f`(하이브리드 strict fail-closed) | 06, 11 (`lib/sku-topology.sh`) |
| CPUID 0x15/0x16 · RDTSC · INVD/WBINVD | 패치된 kvm.ko (forwarding / host-gap 보정 / 호스트 전역 flush 기본 비활성) | 08, 19 |
| MSR #GP / 그룹별 fidelity | `ignore_msrs=0` + msr-gp-shaping, AMD VM_CR/DEBUGCTL, HV MSR | 01, 25, 28, 08 |
| 펌웨어 (SMBIOS/ACPI/DMI) | SMBIOS Type 0..22 위조 + OVMF ACPI OEM + QEMU ACPI v3..v20 (WAET/DMAR/IVRS/ICH9 정책 포함) | 03, 09, 10, 31, 35 |
| 하드웨어 passthrough (GPU/NVMe/NIC/USB) | VFIO full passthrough + virtio 블랙리스트 | 02, 06, 12 |
| host MMIO 판독 에뮬 / VM별 EDID | VFIO MMIO read blob(opt-in, QA) + HDMI 더미 EDID 재작성 | 08, 39, 40 |
| 타이밍 | CPU 핀닝/hugepages + TSC 10 ppm 게이트 + rdtsc-flatten | 05, 16, 19 |
| TPM / 측정부팅 | swtpm 제조사 위조 + EK/PCR0 + OVMF Secure Boot 요청 (키 등록·부팅 별도 검증) | 03, 04, 13 |
| HV persona / 중첩 | TLFS v8/v9 persona(모듈 30: 기본 `STEALTHVM_HV_V9_ENABLE=1`, 단 `KVM_PATCH=true` 전까지 strict NO-OP), nested enlightenment(모듈 32: 노브 기본 전부 OFF) | 17, 30, 32 |
| AMD Zen4/Zen5 persona | SMBIOS/ACPI/MSR/PCI/RAPL/CPPC/IBS corpus | 33–38 |
| 게스트 아티팩트 | verify.ps1 / cleanup.ps1 (게스트 이미지 의존) | Guest Scripts |

## Quick Start

```bash
# 1. 클론 (R23 개발 브랜치)
git clone --branch feat/stealth-r23 https://github.com/Ranile053/StealthVM.git
cd StealthVM

# 2. 설정 파일 생성 및 편집
cp stealthvm.conf.example stealthvm.conf
nano stealthvm.conf    # 하드웨어에 맞게 수정

# 3. 실행 (대화형 메뉴)
chmod +x install.sh
./install.sh

# 또는 전체 자동 설치
sudo ./install.sh --full

# 패치 정적 불변식만 검사 (빌드/부팅 아님)
./install.sh --self-check
```

> Arch/EndeavourOS에서는 설치 전에 `sudo pacman -Syu`로 동기화 DB를 갱신한다.
> 모듈 01은 배포판별 패키지 이름을 사용하며, 설치 실패 시 실행한 명령과 저장소에서 찾지 못한 패키지를 출력한다.

## R23 후속 변경과 검증 범위

`--full`과 메뉴 1에서 모든 단계에 동의하면 사전 검사 후 **01, 02, 03, 05, 06, 07**을 호출한다.
04의 별도 TPM 초기화는 생략한다. 08·09·16·19는 자동 실행하지 않는다.
`KVM_PATCH=true`와 `STEALTHVM_KVM_BUILD=1`은 08을 별도로 실행했을 때의 설정이다.
완료 메시지로 커널 빌드·설치·적재나 게스트 부팅을 입증할 수 없다.

최초 OS 설치 ISO는 `stealthvm.conf.example`의 `WINDOWS_ISO` 또는 `--full` 실행 중 입력으로 지정한다. 기존 QA finalize 리포트가 있으면 ISO가 설정돼 있어도 일반 배포를 수행하며, OS를 새로 설치하려면 `--full --reinstall`을 명시한다. 호스트 TPM passthrough(`STEALTHVM_ALLOW_TPM_PASSTHROUGH`), 외부 swtpm 소켓(`STEALTHVM_TPM_EXTERNAL`), OVMF VARS 템플릿·machine type·디스크 크기 같은 운영 노브도 같은 예시 파일에 한국어 주석과 안전한 기본값으로 정리돼 있다.

`bash install.sh --self-check`와 `bash install.sh --consistency check`는 같은 검사 20개를 집계한다.
`QEMU_ACPI_VERIFY_TREE`가 지정되면 체인 적용 시험 한 개를 추가한다.
종료 코드 0은 요청한 검사 통과, 1은 실패·필수 파일 누락, 2는 검증 미완료다.
각 검사에서 77은 선행 조건 미충족이다. QEMU 스냅샷, QEMU·Linux 원본 트리,
Python과 모델 파일은 서로 다른 조건이다. 기본 설치는 1에서 중단하고 2에서는 경고 후 계속한다.
개별 도구의 선택적 하위 검사도 로그에서 확인한다. [빌드 증빙 규약](docs/kvm-build-validation.md)을 참조한다.

모듈 08은 `patches/kvm`의 패치 44개를 `priority` 순서로 적용한다. 적용 전에 소스를
백업하고 실패하면 복원한다. 마지막 [host-MMIO 패치](patches/kvm/host-mmio-read-emulation.patch)도
항상 이 순서에 포함되며 기능은 기본적으로 꺼져 있다. QEMU 패치 27개(ACPI 20, AMD PCI 2,
memory 2, SMBIOS 3)는 별도다. 파일 수와 hunk 수는 적용 성공 횟수를 뜻하지 않는다.

다음 회귀 시험은 대역과 임시 파일을 사용한다. 실제 서비스와 커널 동작은 별도 증빙이 필요하다.

```bash
# 저장소 루트에서 실행
bash tests/check-sgx-passthrough.sh
bash tests/check-distro-packages.sh
bash tests/check-deploy-resources.sh
bash tests/check-deploy-hook-isolation.sh
bash tests/check-host-write-safety.sh
bash tests/check-host-rollback.sh
bash tests/check-resource-limits.sh
bash tests/check-model-gate-status.sh
python3 -B tests/check-release-inventory.py
bash tests/build-unverified-artifacts-test.sh
python3 -B probe/x86-state/tests/run_tests.py Sources Runner Validator -v
```

## Requirements

### 하드웨어
- **CPU**: AMD-V (SVM) 또는 Intel VT-x + VT-d (IOMMU) 지원
- **GPU**: 패스스루용 별도 dGPU (NVIDIA/AMD) + 호스트용 iGPU 또는 2nd GPU
- **RAM**: 32GB+ 권장 (게스트 16GB + 호스트 + hugepages)
- **저장장치**: NVMe SSD ×2 권장 (각각 호스트/게스트 전용)

### 소프트웨어
- **OS**: 모듈 02의 initramfs 처리 대상은 Arch Linux(Manjaro·EndeavourOS·Garuda·Artix 포함 — mkinitcpio, 또는 EndeavourOS 기본인 dracut + `dracut-rebuild`), Debian 계열, Fedora
- **커널**: 패치 대상 Linux 7.3.11 (Arch `7.3.11-arch1-2`). 배포 전 Python 3, libvirt의 `virt-xml-validate`와 대상 버전 스키마가 필요하다.

## Project Structure

```
StealthVM/
├── install.sh                 # 메인 런처 (대화형 메뉴 + --full / --module / --self-check / --help)
├── stealthvm.conf.example      # 설정 템플릿 (R23 기본: KVM_PATCH=true, STEALTHVM_KVM_BUILD=1, HV_POLICY=hidden)
├── conf/stealthvm.conf.d/      # install.sh 가 lexical 순서로 dispatch 하는 conf 조각
│   ├── 30-r11-amd.conf        # AMD Zen4/Zen5 persona + ACPI/platform 토글
│   └── 32-hv-nested.conf      # R12 Hyper-V nested enlightenment 노브 (기본 전부 OFF)
├── lib/
│   ├── common.sh              # 공통 유틸(log_module_start / require_cmd 등, R13)
│   ├── sku-topology.sh        # R23 SKU 레지스트리 (0x0B/0x1F 토폴로지 단일 진실원천)
│   └── tsx-policy.sh          # TSX_CTRL(0x122) ↔ guest CPUID RTM/HLE 정합 결정기
├── modules/                   # 00..40 (install.sh glob 순서로 실행; 00 이 먼저)
│   ├── 00-profile-env.sh      # STEALTHVM_PROFILE_* 유도 (11 에서 추출, R13)
│   ├── 01..07                 # base/IOMMU-VFIO/OVMF/TPM/성능/XML 생성/배포
│   ├── 08-kvm-patch.sh        # patches/kvm 적용 + kvm.ko 재빌드/설치 (fail-closed)
│   ├── 09-qemu-acpi-hardening.sh  # QEMU 11.0.3 ACPI 패치 적용 (autovirt-base + v3..v20)
│   ├── 10..13                 # SMBIOS/CPUID/NIC/TPM 심화 (R4)
│   ├── 14..18                 # 메모리레이아웃/PMU-LBR/타이밍/HV-MSR/IOMMU-ACPI (R5–R6.1)
│   ├── 19..23                 # RDTSC shaping/PCI 토폴로지/preempt-timer/pcihp/VM-UUID (R7–R8.1)
│   ├── 24..29                 # fastpath-nested/perf-MSR#GP/AppArmor/anchor-migration/sidechan/coherence (R9–R10)
│   ├── 30..32                 # HV v9 persona/ACPI deep tables/HV nested (R10–R12)
│   ├── 33..38                 # AMD SMBIOS/MSR/ACPI/platform/IBS/RAPL persona (R11–R20)
│   └── 39..40                 # host MMIO 판독 에뮬(opt-in, QA) / VM별 HDMI 더미 EDID (R23)
├── patches/
│   ├── kvm/                   # Linux 7.3.11 커널 패치 (apply-order = patches/kvm/README.md)
│   ├── qemu-acpi/             # autovirt-base + v3..v20 ACPI 패치 (QEMU 11.0.3)
│   ├── host-mmio/             # VFIO MMIO 판독 에뮬레이션 안내서 (패치는 kvm/에 포함)
│   ├── qemu-memory/           # e820-normalize + pci-hole-randomize
│   ├── qemu-smbios/           # v1-amd-genoa, v2-type4-fidelity, v3-smbios-36 (SMBIOS)
│   └── qemu-amd-pci/          # amd-root-complex + amd-psp
├── probe/x86-state/           # 신규 저수준 x86 상태 프로브 (CPL3+CPL0 JSONL)
├── scripts/                   # acpi/ (aml_randomizer·spoof_acpi) + probe/ 자체점검
├── templates/                 # tpm/ · rdtsc/ · libvirt-hooks/ · anchor-helper 등
├── tests/                     # 정적 게이트 (install.sh --self-check 가 호출)
├── guest/
│   ├── verify.ps1             # 게스트 내 10축 점검 (exit 0/1/2, UNKNOWN 분리)
│   └── cleanup.ps1            # 게스트 아티팩트 제거 (기본 인벤토리, -Apply opt-in)
└── docs/
    ├── baremetal-readiness-matrix.md  # ★ 관측 축별 패리티/준비도 매트릭스
    ├── DETECTION-VECTORS.md   # 구성 점검 항목 × 소스 상세 (라운드별)
    ├── kvm-build-validation.md        # 정적 게이트 범위/한계, --self-check 계약
    ├── r22/r23/r24-release-notes.md, r23-apic-topology.md, r23-cpuid-tsc-fidelity-notes.md
    └── research/              # AutoVirt ACPI 분석 + 보안 Addendum
```

> 이 저장소 체크아웃은 문서 감사용 **부분 트리**다(모듈/패치/conf/README 중심). 위
> 레이아웃은 전체 트리 기준이며 `scripts/`·`templates/`·`tests/`·일부 `patches/*`
> 하위는 다른 문서가 가리키는 실제 경로다.

## Modules

### 01 — Base Setup
KVM, QEMU, libvirt, swtpm 등 기본 패키지를 설치합니다. KVM 모듈 옵션은 **`ignore_msrs=0`** 을 기록합니다(`modules/01-base-setup.sh:21`) — 구현되지 않은 MSR 접근이 silent-zero 가 아니라 아키텍처 기본 `#GP` 를 따르는 베이스라인. 이 `#GP` 베이스라인 위에 `patches/kvm/msr-gp-shaping.patch`(모듈 25/08)가 HW whitelist 기반 선택적 shaping 을 얹습니다. (`ignore_msrs` 는 모든 kvm.ko 가 지원하는 표준 param 이라 패치 없이 항상 안전하게 기록됩니다.)

패키지 이름은 배포판마다 다릅니다. Arch 계열(`/etc/os-release` 의 `ID` 가 `arch`, `manjaro`, `endeavouros`, `garuda`, `artix`)은 공식 저장소의 실제 이름을 씁니다.

- `iasl` → `acpica` (모듈 01·03·09)
- `bridge-utils` → `iproute2` (`ip`/`bridge`; `bridge-utils` 는 공식 저장소에서 제거됨)
- `iptables-nft` → `iptables` (nft 백엔드)
- 모듈 09 의 `xxd` 는 이미 설치돼 있으면 그대로 두고, 없을 때만 `tinyxxd` 를 추가
- `cpuid` → AUR `cpuid` (모듈 16; 공식 저장소에는 없음). 공식 `msr-tools`의 `/usr/bin/cpuid`는 CPUID 0x15를 읽지 못하고 AUR 패키지와 파일이 충돌하므로 대체할 수 없습니다. 모듈 21용 `rdmsr`/`wrmsr`는 `scripts/install-msr-tools-rdmsr.sh`로 분리 설치합니다. 자세한 절차는 [docs/host-timing-prerequisites.md](docs/host-timing-prerequisites.md).

설치가 실패하면 실행한 명령 전체와 종료 코드를 출력하고, Arch 에서는 저장소에서 해석되지 않는 대상을 따로 알려 줍니다. Arch/EndeavourOS 에서는 설치 전에 `sudo pacman -Syu` 로 동기화 DB 를 갱신하십시오. 이름 목록 회귀 시험은 `bash tests/check-distro-packages.sh` 이며, Arch/EndeavourOS host 에서는 `/var/lib/pacman/sync` 의 동기화 DB 와도 대조합니다.

### 02 — IOMMU / VFIO

GRUB 변경 전에 PCI 주소와 중복을 검사한다. GPU는 vendor/device ID, 부팅 GPU 여부,
GPU·오디오로 한정된 IOMMU 그룹도 확인한다. 그룹을 조회할 수 없으면 GPU 지정을 거부한다.
모델 전체에 영향을 주는 `vfio-pci.ids`를 추가하지 않으며 GRUB에 기존 정책이 있으면 중단한다.
다른 설정 파일의 정책, 장치 사용 여부, 실제 연결은 별도 확인 대상이다.
원본과 백업을 비교한 뒤 GRUB 후보를 교체한다. 갱신 실패 시 원본 복구와 재생성을 시도한다.
이 롤백에는 후속 initramfs 작업이 포함되지 않는다.

#### initramfs 에 VFIO 모듈 등록

GRUB을 바꾸기 전에 initramfs 생성기와 바꿀 설정 파일을 먼저 확인한다. 쓸 수 없는 상태면 GRUB도 그대로 두고 멈춘다.

| host | 생성기 | 모듈 02가 쓰는 파일 | 다시 만드는 명령 |
|---|---|---|---|
| Arch 계열 (mkinitcpio) | `mkinitcpio` | `/etc/mkinitcpio.conf.d/vfio-stealthvm.conf` — 배포판의 `/etc/mkinitcpio.conf`는 고치지 않는다 | `mkinitcpio -P` |
| EndeavourOS 기본 (dracut + eos-dracut) | `dracut` | `/etc/dracut.conf.d/vfio-stealthvm.conf` — `/etc/mkinitcpio.conf`가 없어도 된다 | `dracut-rebuild` |
| Debian 계열 | initramfs-tools, dracut | `/etc/initramfs-tools/modules`, `/etc/dracut.conf.d/vfio-stealthvm.conf` | `update-initramfs -u -k all` 또는 `dracut -f --regenerate-all` |
| Fedora | dracut | `/etc/dracut.conf.d/vfio-stealthvm.conf` | `dracut -f --regenerate-all` |

- Arch 계열에서 mkinitcpio와 dracut(`dracut-rebuild`)이 모두 있으면 둘 다 등록하고, pacman 훅과 같은 순서(`dracut-rebuild` 다음 `mkinitcpio -P`)로 다시 만든다. mkinitcpio 없이 dracut만 있는데 `dracut-rebuild`가 없으면 이미지를 다시 만들 방법을 알 수 없어 멈춘다.
- mkinitcpio는 기본 설정 뒤에 `/etc/mkinitcpio.conf.d/*.conf`를 이름순(`sort -V`)으로 이어 붙여 읽는다. 모듈 02의 drop-in은 그때까지의 `MODULES` 앞에 `vfio_pci vfio vfio_iommu_type1`을 넣는다. 그보다 뒤에 읽히는 drop-in이 `MODULES=(...)`로 다시 정하면 그 파일을 알리고 멈춘다. 그 파일을 `MODULES+=(...)`로 바꾸면 된다.
- preset의 `ALL_config`(또는 `<이름>_config`)는 설정을 `-c`로 넘겨 drop-in을 끈다. 그 값이 `/etc/mkinitcpio.conf`이면 예전처럼 그 파일 끝에 줄을 덧붙이고 `/etc/mkinitcpio.conf.stealthvm.bak.*` 백업을 남긴다. 그 줄을 주석 처리하면(지금 mkinitcpio의 preset 기본값) 다음부터 drop-in을 쓴다. 다른 파일이면 멈춘다.
- 읽거나 쓰는 생성기 설정(기본 설정, drop-in, preset)은 경로의 모든 단계가 root 소유이고 그룹이나 다른 사용자가 쓸 수 없어야 한다. 심볼릭 링크는 그런 디렉터리 안에서만 따라가고(8단계까지), 깨진 링크·순환 링크·디렉터리·host 루트 밖을 가리키는 링크는 거부한다. 모듈 02의 drop-in 자리에 있는 링크는 따라가지 않는다. drop-in 디렉터리가 링크이면 mkinitcpio가 그 안을 읽지 않으므로 거부한다.
- 설정 파일은 같은 디렉터리의 임시 파일에 쓰고 문법을 확인한 뒤 rename으로 바꾼다. Arch 계열에서는 생성기 실행이나 initramfs 확인(`lsinitcpio`·`lsinitrd` 목록에 `vfio-pci`가 있는지)이 실패하면 바꾼 설정 파일을 원래대로 되돌린다(`lib/file-txn.sh`). 이미 만들어진 initramfs는 다시 만들지 않는다.
- 이전 버전이 `/etc/mkinitcpio.conf` 끝에 붙인 줄은 그대로 둔다. drop-in과 겹쳐도 mkinitcpio는 같은 모듈을 한 번만 넣는다.

등록을 풀려면 drop-in을 지우고 이미지를 다시 만든다: `sudo rm /etc/mkinitcpio.conf.d/vfio-stealthvm.conf && sudo mkinitcpio -P`, 또는 `sudo rm /etc/dracut.conf.d/vfio-stealthvm.conf && sudo dracut-rebuild`.

### 03 — Custom OVMF Build

Secure Boot 지원 빌드, 인증서 파일 확보, VARS 내 키 등록과 부팅 결과를 구분한다.
06의 `secure-boot`·`enrolled-keys` 요청만으로 등록을 판정하지 않는다.
템플릿 출처, 실제 VARS의 등록 상태와 게스트 부팅 결과가 없으면 미검증이다.

### 04 — TPM Setup

04의 별도 상태 디렉터리는 기본 libvirt `emulator`의 저장소와 다르다.
04는 공용 런처를 설치하지 않는다. 임시 검증·EK·PCR 작업은 기존 소켓을 인수하지 않고
직접 시작한 자식만 종료한다. 기존 설치의 런처와 훅은 자동으로 삭제하지 않는다.

### 05 — Performance

05는 `GUEST_CPUS`가 필요하다. 06은 이 값이 비어 있으면 vCPU 고정을 생략한다.
고정 시 단일 연속 범위의 길이가 `VM_VCPUS`와 같고 온라인 CPU만 포함하며
`HOST_CPUS`와 겹치지 않아야 한다. `1G`와 `2M` 사이에 자동 폴백은 없다.
05는 해당 크기의 `free_hugepages - resv_hugepages`를 검사하고 전역 풀을 조정하지 않는다.
기본 16 GiB에는 1 GiB 16장 또는 2 MiB 8192장이 필요하다. 검사 후 다른 예약이 생길 수 있다.

`STEALTHVM_PERF_HOST_TUNING=false`는 governor와 IRQ 변경을 막는다.
별도 옵션인 CPU 격리·GRUB 설정과 슬라이스·마운트 구성까지 막지는 않는다.
IRQ 변경을 요청하면 식별 가능한 항목만 실행별로 백업하고 기록 전후에 대조한다.
실패 시 같은 장치에서 변경한 항목을 역순으로 복원하고 오류를 반환한다.
성공한 전역 튜닝은 VM 종료 시 자동으로 원복되지 않는다.

### 06 — XML Generator

모듈 10의 공유 env와 XML 조각 중 하나라도 있으면 두 파일, VM 이름, UUID와 조각의
SHA-256이 일치해야 한다. 이전 형식이나 다른 VM의 파일이 섞이면 중단한다.
두 파일은 신뢰할 수 있는 생성자가 관리해야 한다. 다이제스트는 작성자를 인증하지 않는다.
도메인 스키마 검증 실패 또는 도구 부재 시 기존 XML을 유지한다.
검증된 후보는 목적지와 같은 디렉터리에서 교체한다. VARS 초기화는 libvirt에 맡긴다.

### 07 — Deploy

`all`은 기본 활성인 QA 보고서 검사, 후보 이름·UUID·TPM·스키마 검사와 libvirt 조회 후
디스크를 준비한다. 다른 UUID, 활성 도메인, managed save가 있는 기존 정의는 교체하지 않는다.
재정의 전 비활성 XML과 그 XML이 가리키는 파일 기반 NVRAM을 백업한다.
경로 변경, 복사 실패와 사본 불일치도 중단 사유다. 백업은 전체 VM 스냅샷이 아니다.

`disk`·`iso`도 QA 보고서 검사를 거친다. 보고서 생략 설정은 도메인 UUID 검사를 끄지 않는다.
`emulator`는 libvirt만 관리한다. 07은 `external`을 거부하며 물리 TPM은 독점 사용에
대한 명시적 동의가 필요하다. `all`은 호스트 훅을 설치하지 않는다. 별도 `hook` 동작은
관리자 훅을 보존·호출하며 TPM과 governor를 바꾸지 않는다. 구형 훅은 시작 전에 검토한다.
디스크 생성 또는 정의 실패 시 새 이미지의 소유권과 도메인 부재가 확인돼야 회수한다.
정의 후 시작 실패 또는 조회 불확실 시에는 정의와 디스크를 보존한다.
동시 관리자 변경, 외부 저장소 및 스냅샷 복구는 자동 처리 범위 밖이다.

#### 외부 모니터가 없을 때: GPU 없이 VNC로 설치

GPU를 넘기면 설치 화면은 그 GPU의 출력으로만 나가고, 설치용 XML에는 VNC/VGA가 들어가지
않는다. 외부 모니터 없이 노트북 내장 패널(호스트 iGPU)만 있는 경우에는 설치 단계에서만
GPU 패스스루를 빼고 VNC로 접속한다.

1. VM을 정상 종료한다. 화면이 없어 ACPI 종료가 되지 않으면 `sudo virsh destroy <VM>`을 쓴다.
2. GPU 설정을 백업하고 GPU 관련 값을 비운다.

```bash
cp -p stealthvm.conf stealthvm.conf.with-gpu.bak
sed -i -E \
  's/^(GPU_PCI|GPU_AUDIO_PCI|GPU_VENDOR_ID|GPU_DEVICE_ID|GPU_AUDIO_DEVICE_ID)=.*/\1=""/' \
  stealthvm.conf
```

3. VNC/VGA가 포함된 설치용 XML을 다시 만들고 시작한다.

```bash
sudo bash modules/06-xml-generate.sh
sudo bash modules/07-deploy.sh install /path/to/windows.iso
```

4. VNC 주소를 확인한다. `vnc://127.0.0.1:5900`이면 display 번호는 `0`이라
   `gvncviewer 127.0.0.1:0`으로 접속한다. 포트가 `5901`이면 `127.0.0.1:1`이다.

```bash
sudo virsh domdisplay DESKTOP-C0C2D456
# vnc://127.0.0.1:5900
gvncviewer 127.0.0.1:0
# 또는 virt-manager 에서 해당 VM 콘솔 열기
```

`virsh domdisplay`가 “그래픽 디스플레이를 찾을 수 없음”을 출력하면 GPU가 아직 넘어가
있거나 VNC가 없는 정의로 시작한 것이다.

5. VNC로 Windows를 설치한 뒤 Windows 안에서 RDP(Pro)나 Parsec 같은 원격 접속을 켠다.
   GPU를 되돌리면 최종 VM에는 VNC가 없으므로, 모니터가 없으면 이 원격 접속으로 들어간다.
   `guest/finalize-qa-image.ps1` 실행과 QA 리포트 복사도 이때 한다.
6. VM을 종료하고 GPU 설정을 되돌린 뒤 최종 정의를 적용한다.

```bash
cp -p stealthvm.conf.with-gpu.bak stealthvm.conf
sudo bash modules/06-xml-generate.sh
sudo bash modules/07-deploy.sh all
```

### 08 — KVM Patch

사전 검사 통과만으로 모듈 08의 실행이나 커널 모듈의 빌드·설치·적재를 확인할 수 없다.
`KVM_PATCH=true`로 모듈 08을 별도 실행한다. `HOST_MMIO_EMULATION=true`와
`STEALTHVM_KVM_BUILD=1`을 함께 지정하면 기존 `.config`에서 `CONFIG_KVM_VFIO_MMIO_EMU=y`를
요청하고 `make olddefconfig`와 `make syncconfig` 후 빌드 입력을 확인한다.
설정 준비에 실패하면 빌드와 모듈 설치를 진행하지 않는다. 검토 전용 실행(`STEALTHVM_KVM_BUILD=0`)은
설정을 바꾸지 않는다. 기본값 `HOST_MMIO_EMULATION=false`로 빌드할 때 이전 활성 설정이
남아 있으면 중단한다. [빌드 및 비활성화 절차](patches/host-mmio/README.md#build-and-apply)를 참고한다.

별도 실행 시 설정에 따라 패치 적용 또는 빌드·설치까지 수행한다. 설치 중 파일 교체나
`depmod`가 실패하면 이번 실행에서 바꾼 모듈을 역순으로 되돌린다. 색인을 건드린 경우
파일 복구가 완료돼야 기존 세대의 색인을 다시 만든다. 복구에 성공해도 설치는 실패로 끝난다.
복구 실패 시 로그의 백업 위치에서 파일과 색인 세대를 확인해야 한다. 적재는 별도 단계다.

### 09 — QEMU ACPI 하드닝 (R3, 고급)
QEMU 소스를 직접 패치하여 ACPI 표면 지문을 제거합니다. AML 바이트 랜덤화, 누락된 테이블(HPET/MCFG/WAET 등) 보강, host OEM ID 이식, AML SHA256 해시 검증, TPM2 EventLog 플레이스홀더, DMAR/IVRS placeholders 등을 수행합니다.

### 10 — SMBIOS 완전 하드닝 (R4-D1, 신규)
Types 0/1/2/3/4/11/17/22 를 QEMU `-smbios` + libvirt sysinfo 로 완전 채웁니다. 월별 노트북 프로필 로테이션(Dell XPS 15 9510 / Lenovo ThinkPad T14 G3 / HP EliteBook 840 G9 / Samsung Galaxy Book 3 Pro) + `Default string`·`00000000`·`To be filled by O.E.M.` placeholder 검사. SMBIOS_SEED 로 재현 가능한 serial 생성.

### 11 — CPUID 심화 설정 (R4-D2, 신규)
`host-passthrough` + preflight 교차검증: 호스트 CPU vendor ↔ `CPUID_VENDOR` ↔ `SMBIOS_CPU_MANUFACTURER` 가 일치해야 통과. VM_SOCKETS×VM_CORES×VM_THREADS 가 CPUID_BRAND 의 코어수와 일치해야 통과. 06 은 libvirt XML로 단일 `-cpu`를 만들고, QEMU `-global host-x86_64-cpu...`로 `kvm-pv-enforce-cpuid=on`, `enforce=on`, `model-id=<CPUID_BRAND>`를 같은 CPU 객체에 적용합니다. `HV_POLICY=hidden`에서는 Hyper-V 그룹과 `hypervclock` 타이머도 비활성화합니다. **R23 CPUID-TSC**: 같은 단일 `<cpu>` 에 CPUID 0x1F(v2 Extended Topology)를 `-global host-x86_64-cpu.x-force-cpuid-0x1f=on` 으로 방출합니다(`CPUID_1F_MODE` + `lib/sku-topology.sh` 레지스트리: `auto`=0x1F-capable SKU(Intel 12세대+ 클라이언트)에만, `force|on`=강제, `off|no`=미적용, AMD force=fail-closed; die/cluster 수를 부풀리지 않고 0xB 와 일관). 이 0x1F 와 `HV_POLICY=hidden`(기본값)은 커널 재빌드 없이 기본 ON 입니다. 커널 패치가 필요한 항목은 위의 모듈 08과 증빙 규약을 따른다.

### 12 — NIC 하드닝 (R4-D3, 신규)
IEEE MA-L 검증된 OUI 풀(Intel/Realtek/Broadcom/Lenovo)에서 랜덤 선택하여 MAC 생성. 물리 Ethernet 감지 시 `macvtap` passthrough, 없으면 e1000e 폴백. virtio-net 은 블랙리스트 — 06 의 `validate_xml()` 이 전수 재검사.

### 13 — TPM / 타이밍 심화
별도 설정 경로다. 04에서 만든 상태가 기본 게스트에 연결됐거나 제조사 서명·측정 부팅이 검증됐다는 의미는 없다. 07은 외부 런처를 호출하지 않는다.

### 14–40 — 심화/번들 모듈 (R5–R23)

메뉴 letter(대화형) 또는 `--module <name>` 으로 실행합니다. 상세 설계는 각 라운드
문서(`docs/`) 및 `patches/*/README.md` 참조.

| 모듈 | 라운드 / 메뉴 | 요약 |
|------|---------------|------|
| 00 | R9 (자동) | `STEALTHVM_PROFILE_*` 유도, `/opt/stealthvm/profile-env`(0600) 작성 |
| 14–15 | R5.1 · `f` | E820 overlay + ECAM/PCI-hole 랜덤화 · MTRR/PAT/SMRR/SMM/PMU/LBR MSR shaping |
| 16–18 | R6.1 · `g` | TSC/LAPIC/HPET 일관성(**TSC 10 ppm 게이트**) · Hyper-V MSR shaping · DMAR/IVRS |
| 19–20 | R7.1 · `h` | RDTSC host-gap 평탄화 + exit-class · PCI 토폴로지↔RMRR BDF 교차검증 |
| 21–23 | R8.1 · `i` | preempt-timer fire-latency · pcihp AML 식별자 제거 · per-VM UUID→KVM anchor |
| 24–28 | R9.1 · `j` | VMX fastpath / nested-VMX mask / perf-MSR #GP / AppArmor / anchor 마이그 / sidechan MSR |
| 29 | R10 | persona↔MSR↔ACPI cross-module coherence 게이트(불일치 시 bail-out) |
| 30–31 | R10 · `k` | Hyper-V TLFS v9 persona(기본 `STEALTHVM_HV_V9_ENABLE=1`; `KVM_PATCH=true` 전까지 strict NO-OP, 끄려면 `STEALTHVM_HV_V9_ENABLE=0`) · ACPI deep tables v7–v12(QEMU) |
| 32 | R12 · `m` | Hyper-V nested enlightenment(sysfs `hv_*`, **기본 전부 OFF**) |
| 33–38 | R11–R20 · `l` | AMD Zen4/Zen5 persona: SMBIOS/MSR/ACPI(SRAT/HMAT/PPTT/IVRS)/platform/IBS/RAPL |
| 39 | R23 · `--module` | host MMIO 판독 에뮬레이션(opt-in `HOST_MMIO_EMULATION`, QA 전용; `CONFIG_KVM_VFIO_MMIO_EMU` + 규칙 스테이징). 전용 메뉴·자동 번들 없음 |
| 40 | R23 · `n` | VM별 HDMI 더미 EDID 프로파일 재작성(opt-in `EDID_PROFILE_ENABLE`; EDID 1.4/CTA-861 유효, host 소비자용 산출물) |

**TSC 대조** · 16은 CPUID.15 유도값과 `CPUID_TSC_FREQ` 차이를 올림해 기본 10 ppm을 넘으면 중단한다. 설정이 비면 비교를 건너뛴다. 06은 같은 부팅에서 24시간 이내 생성된 동일 주파수·허용치의 기록만 사용한다. 없거나 오래되면 XML에서 `frequency`를 생략하고 미검증으로 표시한다. 실제 시계 정확도는 측정하지 않는다. 기록 갱신 절차와 호스트 `cpuid`/`msr-tools` 준비는 [docs/host-timing-prerequisites.md](docs/host-timing-prerequisites.md) 참고.

## Guest Scripts

Windows 게스트에서 실행하는 PowerShell 스크립트:

### verify.ps1
VM 구성 점검 항목 10축을 점검하고 통과율을 표시합니다:
- SMBIOS/WMI, ACPI 테이블, PCI 디바이스, 디스크/네트워크(MAC 프리픽스)
- 레지스트리, 드라이버, TPM(제조사/SpecVersion), Secure Boot, 타이밍(QPC 기반 지터), HV counters

수집 실패 항목은 **UNKNOWN** 으로 별도 집계되어(무음 통과 금지) exit code 로 전파됩니다:
`0`=전부 clean, `1`=아티팩트 검출, `2`=필수 데이터 누락/수집 실패(`guest/verify.ps1:449-461`).

### cleanup.ps1
VM 아티팩트 제거 스크립트. **기본 실행은 읽기 전용 인벤토리**이며 아무것도 바꾸지 않습니다 — 실제 제거는 **`-Apply`(opt-in)** 로만 수행합니다(`guest/cleanup.ps1:13-19`). 대상:
- VirtIO/QEMU 드라이버·서비스 잔여물 — 단, **부팅-임계 저장소 드라이버(viostor/vioscsi, Start=Boot/System)는 항상 보존**(삭제 시 INACCESSIBLE_BOOT_DEVICE)
- 레지스트리 VM 흔적(VBox/VMware/SPICE/QEMU; 부팅-임계 VEN_1AF4 enum 과 현재 연결된 장치의 Enum 키는 보존)
- Guest Agent 서비스, 유령 디바이스/드라이버 패키지(해석 불가 INF 는 보존)
- 이벤트 로그·WMI 는 기본 미변경(인벤토리만); `-Apply` 에서만 clear/recompile, 실패는 명시 보고

## Configuration

`stealthvm.conf.example` 을 복사하여 편집합니다. 주요 설정:

```bash
# 물리 머신의 dmidecode 출력으로 채울 것
SMBIOS_SYS_MANUFACTURER="ASUSTeK COMPUTER INC."
SMBIOS_SYS_PRODUCT="ROG STRIX B550-F GAMING"

# GPU를 지정할 때는 해당 장치의 4자리 16진수 ID도 필요하다.
GPU_PCI=""
GPU_VENDOR_ID=""
GPU_DEVICE_ID=""

# NVMe passthrough (lspci -nn | grep NVMe)
NVME_PCI="03:00.0"

# CPU 핀닝 (lscpu -e 로 토폴로지 확인)
GUEST_CPUS="4-19"
HOST_CPUS="0-3"
```

### R23 / R23.5 표준 프로필 키

| 키 | 기본값 | 의미 |
|----|--------|------|
| `KVM_PATCH` | `true` | 모듈 08 이 patches/kvm 적용 |
| `STEALTHVM_KVM_BUILD` | `1` | 08 별도 실행 시 빌드·설치. `0`=패치만(증빙 레코드 요구) |
| `HV_POLICY` | `hidden` | `<hyperv>` 미렌더(HV 벤더 시그니처 제거, RDTSC 보정과 정합). `features`=Windows enlightenment(보정 포기) |
| `CPUID_TIMING_PASSTHROUGH` | `true` | 패치된 kvm.ko 에 host CPUID 0x15/0x16 forwarding 활성(빌드 성공 후 modprobe.d 기록) |
| `STEALTHVM_CACHE_FIDELITY` | `false` | 활성 시 모든 온라인 호스트 CPU에 writeback+invalidate를 요청하는 근사 동작 |
| `STEALTHVM_VMCALL_FALLBACK_UD` | `true` | 미인식 VMCALL/VMMCALL → #UD(PV 숨긴 게스트 한정) |
| `CPUID_1F_MODE` | `auto` | 0x1F 방출: `auto`=Intel 12세대+ 만, `force\|on`=강제, `off\|no`=미적용, AMD force=`die` |
| `GUEST_PHYS_BITS_LIMIT` | (빈 값) | 게스트 CPUID 물리 주소 폭 상한(36~52). VFIO/IOMMU 도메인이 CPU 폭보다 좁은 host 에서 그 폭(예: 41)으로 설정 |
| `CPUID_STRICT` | `true` | vendor/topology/brand·per-core 스레드·하이브리드 불일치 시 `die` |
| `TSC_TOLERANCE_PPM` | `10` | \|`CPUID_TSC_FREQ` − host TSC\| 가 이 ppm 초과면 모듈 16 `die` |
| `NET_MODEL` | `e1000e` | `e1000e\|rtl8139` 화이트리스트(virtio-* 자동 거부) |
| `STEALTHVM_UUID_HELPER_DEPLOY` | `false` | AR-35 cross-mm helper 배포(opt-in, 증빙 레코드 요구) |

AMD persona 는 `conf/stealthvm.conf.d/30-r11-amd.conf`, Hyper-V nested 노브는
`conf/stealthvm.conf.d/32-hv-nested.conf`(기본 전부 OFF)에서 토글합니다.
이 조각들은 `install.sh`(`check_config` → `stealthvm_load_conf_d`)가 `stealthvm.conf`
를 읽은 **뒤** 사전순으로 소싱하므로(메뉴·`--full`·`--module` 모두 동일), 조각에
설정한 값이 `stealthvm.conf` 의 기본값을 덮어씁니다. AMD 스택은 opt-in 입니다:
`30-r11-amd.conf` 의 `STEALTHVM_PROFILE_NAME=genoa-9654` 줄 주석을 해제해야 활성화되며
(기본은 주석 처리되어 Intel 빌드가 유지됨), `STEALTHVM_PERSONA`/`STEALTHVM_AMD_PROFILE`
는 그 이름에서 자동 유도됩니다(별도 선택자를 직접 설정하지 마십시오).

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

## R23 / R23.5 — 현재 표준 프로필

R23 CPUID-TSC 워크스트림(PR #30–#31 기반 위에 R23.5 에서 기본값을 전환, QEMU-ACPI
정합은 R23→R24 에서 정리)의 핵심 변화. 근거는
[docs/r23-cpuid-tsc-fidelity-notes.md](docs/r23-cpuid-tsc-fidelity-notes.md),
[docs/r23-apic-topology.md](docs/r23-apic-topology.md),
[patches/kvm/README.md](patches/kvm/README.md),
[patches/qemu-acpi/README.md](patches/qemu-acpi/README.md).

- **모듈 08의 설정과 실행은 별도다.** `--full`은 커널 패치 빌드를 수행하지 않는다.
- **`HV_POLICY=hidden` 기본.** `<hyperv>` 를 렌더하지 않아 Hyper-V 벤더 시그니처를
  제거하고, VM-공유 reference-TSC page 와 per-vCPU RDTSC 보정의 비호환을 피한다.
  Windows enlightenment 가 필요하면 `features` 로 전환(RDTSC 보정 포기 감수).
- **`ignore_msrs=0` + MSR #GP shaping.** 모듈 01 이 `ignore_msrs=0`(아키텍처 #GP
  베이스라인)을 기록하고, 그 위에 `msr-gp-shaping` 이 HW whitelist 기반 선택적 #GP +
  허용 MSR 의 plausible 값(RAPL_POWER_UNIT/UCODE_REV 등)을 얹는다.
- **VMCALL fallback #UD.** 백엔드 없는(PV 숨김) 게스트의 미인식 VMCALL/VMMCALL 을
  베어메탈처럼 #UD 로(Intel/AMD 공통 핸들러). PV 광고 게스트는 upstream -ENOSYS 유지.
- **타이밍 10 ppm 게이트.** 모듈 16 은 `CPUID_TSC_FREQ` 가 CPUID.15 유도값 와
  `TSC_TOLERANCE_PPM`(기본 10) ppm 초과로 다르면 `die`(올림 비교 — 10.4 ppm 은 통과
  아님). 비우면 경고 후 비교만 skip.
- **모델-aware RDPMC 고정 카운터 + 조건부 4번째 fixed counter.**
  `stealthvm_pmu_fixed_counters`(모듈 15)가 `STEALTHVM_PROFILE` 코퍼스/override 로
  CPUID 0xA.EDX[4:0] 를 맞춘다. `0`=KVM/QEMU 보고 값 유지. 패치된 KVM 에서
  `stealthvm_pmu_fixed_counters>=4`, Intel PMU v5 이상, host CPUID 0xA.ECX bit 3 이
  모두 참일 때 fixed counter 3(TOPDOWN.SLOTS, MSR 0x30C, RDPMC `0x40000003`)을
  실제로 노출·에뮬레이션한다. 그 밖의 host/guest 에서는 upstream 3개 고정 카운터
  동작을 보존한다. FIXED_CTR_CTRL 예약 마스크는 `nr_arch_fixed_counters` 로
  동적화(R9.1 B3). **미검증:** 실제 `kvm.ko`/`kvm-intel.ko` 빌드·적재와 KVM guest
  RDPMC/PMI 실측은 아직 수행하지 않았다(정적 적용·C 모델 148건만 통과).
- **TSX_CPUID ↔ RTM/HLE 정합.** `lib/tsx-policy.sh` 가 효과적 `IA32_TSX_CTRL`
  (0x122) bit0/bit1 에 맞춰 guest CPUID RTM/HLE 를 `disable` 로 정합시킨다
  (sidechan-msrs / tsx-ctrl-write-shadow). **정직한 한계**: KVM 은 per-guest XBEGIN
  #UD 를 만들 수 없다 — 완전 패리티는 호스트 TSX off(`tsx=off`)가 필요하며,
  preflight 가 호스트 TSX 상태를 탐지해 경고하되 **보장하지 않는다**.
- **Intel `IA32_FEATURE_CONTROL`** · `FEATURE_CONTROL_INIT=false`가 기본이다.
  이 옵션을 켜면 호스트가 복원하는 0과 리셋 0을 구분할 수 없어 0 보존이 미검증이다.
- **하이브리드 P+E APIC 토폴로지.** stock QEMU 11.0.3/libvirt 에서는 per-core SMT
  폭 차등·CPUID 0x1A·비대칭 APIC-ID 레이아웃을 생성할 경로가 없어 하이브리드
  SKU 는 계속 `CPUID_STRICT=true` 에서 fail-closed 로 차단한다. 진단 메시지에
  QEMU `hw/i386/x86.c`, `hw/core/machine-smp.c`, `target/i386/cpu.c` 근거를 추가하고
  `tests/check-hybrid-fail-closed.sh` 로 “가짜 대칭/가짜 0x1F” 회귀를 금지한다.
  상세는 `docs/r23-apic-topology.md` 의 하이브리드 절을 참조.
- **Windows QA 이미지 finalization 파이프라인.** `guest/finalize-qa-image.ps1` 이
  기본 진입점으로 cleanup을 `-Apply`(always-apply)하고 strict verify까지 수행하며,
  잔재가 남으면 비영(0) 종료코드로 실패한다. VMware/VBox/Parallels/Hyper-V IS 잔재,
  고스트 PnP 디바이스, 미사용 드라이버/서비스/레지스트리 항목을 제거하되 부팅
  스토리지·활성 NIC 드라이버는 fail-safe로 보호한다. JSON 리포트는
  `overall_pass`, residue 목록, 보호 항목, evidence SHA-256을 포함하며 비밀/제품키/
  MachineGuid는 기록하지 않는다. 게스트 배포(module 07)는 최신·동일 VM 바인딩의
  clean 리포트(`STEALTHVM_QA_FINALIZE_REPORT`)를 요구하며 누락/불일치/노후/not-clean
  시 fail-closed. `unattend.xml.template`·`sysprep-generalize.ps1`는 새 컴퓨터 이름과
  machine GUID를 `sysprep /generalize`로 재생성하는 순서를 강제한다. 상세:
  `docs/qa-image-finalization.md`, `guest/README.md`.
- **ACPI WAET 정책 + 네이티브 ACPI diff.** `ACPI_WAET_MODE=keep|omit|native`를
  제공한다. `patches/qemu-acpi/v18-waet-mode.patch`가 QEMU 11.0.3의
  `build_waet()` 호출과 RSDT 등록을 조건부로 만들고, module 09가 정책을 해석해
  `/opt/stealthvm/acpi-waet-env`에 기록하며, module 06이 도메인별
  `<qemu:env name='STEALTHVM_ACPI_WAET_MODE' .../>`로 QEMU에 전달한다.
  `native`는 `STEALTHVM_HW_PROFILE_JSON`의 `acpi.present.WAET` 불리언(레거시
  `hardware_profile.acpi.waet` 폴백)을 읽어 `keep`/`omit`으로 해석하며
  파일/필드 누락·비불리언이면 fail-closed다. `scripts/acpi/acpi-native-diff.py`는
  실제 네이티브/guest ACPI 덤프를 테이블 서명·OEM ID·길이·체크섬·바이트 해시로
  비교한다(동적 테이블 allowlist 지원, 스킵 시 비영). WAET 생략은 Windows PM 타이머
  보정에 영향을 줄 수 있어 실기 Windows 부팅·부하 검증 항목으로 남겨 두었다.
- **DMAR/IVRS IOMMU + ICH9/PCH 칩셋 ACPI 정책 (R23 F8).** `ACPI_DMAR_MODE` /
  `ACPI_IVRS_MODE=keep|omit|native`(`patches/qemu-acpi/v19-dmar-mode.patch`)가
  Intel VT-d / AMD-Vi 테이블 방출을 테이블별로 조건화하고, `native`는 위
  매니페스트의 `acpi.present.{DMAR,IVRS}`(또는 `acpi.iommu_table_present`)를 읽어
  해석한다. `ICH9_PROFILE`(`off|auto|<profile>`,
  `patches/qemu-acpi/v20-ich9-profile.patch`)은 q35 ICH9 사우스브리지의 SMBus
  `device_id`만 대상 PCH 세대(cml-h/tgl-lp/tgl-h/adl-s/adl-p/rpl-s/mtl-p/arl-hx)로
  바꾼다(vendor/class/revision/prog-if 유지). 모두 module 09가 env로 해석하고
  module 06이 도메인별 `<qemu:env>`로 per-VM 주입하며, 패치된
  `QEMU_ACPI_BUILD=true` 빌드에서만 적용된다. 상세:
  `docs/r23-acpi-chipset-coverage-audit.md`.
  `arl-hx`(0x7f23)는 Core Ultra 9 275HX/HM870 800 Series용이며 현재
  `STEALTHVM_PROFILE` corpus에 Arrow Lake 행이 없어 명시 지정 전용이다.
- **호스트 덤프 기반 하드웨어 신원 매니페스트.** `scripts/hardware_profile.py
  dump|validate|env`가 Linux sysfs/tools에서 CPU·SMBIOS·ACPI table presence(WAET·
  DMAR·IVRS 포함)·NIC(MAC/OUI)·TPM·disk·GPU/audio/USB controller를 수집해
  JSON 스키마 버전 1 매니페스트로 만들고, 누락값은 `null`+warning으로만 기록한다.
  `STEALTHVM_HW_PROFILE_JSON`을 지정하면 `lib/common.sh`의 `load_config()`가
  설정 파일을 읽은 **뒤** `lib/hardware-profile.sh`를 통해 매니페스트를 다시 적용해
  `CPUID_*`, `VM_SOCKETS/CORES/THREADS`, `SMBIOS_*`, `NIC_MAC_OUI`, `TPM_*` 및
  `STEALTHVM_HW_*` provenance 값을 authoritative하게 export하고, module 29가 최종
  `hwprofile_strict_check`로 CPUID/SMBIOS/NIC/TPM/disk/ACPI WAET·DMAR·IVRS 값을
  재검증한다. 빈 값이면 기존 프로필 전용 동작 그대로다. 매핑은
  `templates/hardware-profile.map.json`, 상세 스키마/수집 경로는
  `docs/hardware-profile.md`.
- **Intel VMX `IA32_DEBUGCTL`(0x1D9) read-back fidelity.** `kvm_intel` opt-in
  `debugctl_fidelity=1`(module 08을 따로 실행하면 빌드·설치 성공 후 modprobe
  fragment로 활성화; `STEALTHVM_INTEL_DEBUGCTL_FIDELITY="false"`로 opt-out)이
  per-vCPU guest-visible shadow를 둔다. 게스트 `RDMSR/WRMSR 0x1D9`의 XOR-3
  토글은 shadow로 그대로 되읽히지만, VMCS `GUEST_IA32_DEBUGCTL`에는 BTF(bit1)를
  절대 기록하지 않고 LBR(bit0)/FREEZE_LBRS_ON_PMI는 실제 LBR 가상화가
  지원·활성일 때만 기록한다. 따라서 BTF 단독/미지원 LBR 쓰기는 LBR 하드웨어나
  perf event를 깨우지 않는다. 예약 비트는 upstream과 동일하게 #GP이며,
  host-initiated KVM_GET/SET_MSR·migration·nested vmcs12 전환도 shadow를
  일관되게 운반한다. 게이트 off이면 upstream과 동일하다.
  패치: `patches/kvm/intel-debugctl-fidelity.patch`, 설계/검증:
  `patches/kvm/README.md`, `tests/check-intel-debugctl-fidelity.sh`.
- **숨김 KVM PV 강제 fail-closed 가드.** `RDMSR 0x4b564d00`이 베어메탈처럼
  #GP가 되려면 `<kvm><hidden state='on'/></kvm>`와
  `host-x86_64-cpu.kvm-pv-enforce-cpuid=on`이 둘 다 유지돼야 한다.
  `lib/common.sh`의 `stealthvm_pv_enforce_check_xml`이 XML을 파싱해 두 조건과
  단일 CPU/금지 override 부재를 검사하며, module 06은 렌더링 직후 교체 전에,
  module 07은 `define`/`start`/`all` 직전에(저장된 정의 포함), module 29는 최종
  coherence에서 검증한다. `KVM_PV_ENFORCE_CPUID`를 끄려는 설정은 오류로 거부되며,
  운영 체크리스트는 `docs/pv-msr-enforce-checklist.md`에 있다.
- **선택적 Intel SGX 패스스루.** `SGX_MODE="off"`(기본) 또는 `"passthrough"`.
  passthrough는 Intel 호스트의 `sgx`/`vmx`·`sgx_lc`, `kvm_intel.sgx`,
  `/dev/sgx_vepc`·`/dev/sgx_provision`, `CONFIG_X86_SGX_KVM`, libvirt ≥ 9.5.0,
  EPC 용량을 사전 점검하고(확인 불가는 INCOMPLETE로 진행 차단), libvirt의
  네이티브 `<memory model='sgx-epc'>`로 virtual EPC를 구성해 QEMU 11.0.3의
  `memory-backend-epc` + `sgx-epc.0.memdev` 인자로 변환되게 한다. EPC 크기/노드/
  provisionkey는 `SGX_EPC_SIZE`, `SGX_EPC_NODE`, `SGX_PROVISIONKEY`로 제어한다.
  off 모드에서 호스트가 SGX를 노출하면 반쪽 노출을 막기 위해 게스트 SGX
  CPUID를 명시적으로 숨긴다. 기본 프로파일(`adl-p`, i7-11800H)은 SGX가 없어
  passthrough를 쓸 수 없고, `icx-sp`/`spr-sp`/`off` 프로파일과 해당 CPU 브랜드가
  필요하다. 상세·호스트 준비·한계: `docs/sgx-passthrough.md`.
- **host MMIO 판독 에뮬레이션 (모듈 08·39, opt-in QA 전용).** `HOST_MMIO_EMULATION=true`
  이면 `modules/39-host-mmio-emulation.sh`가 `HOST_MMIO_EMULATION_RULES`(gpa/size/blob
  + 선택 flags/vfio_fd/bdf/bar/sha256)를 커널과 동일 규칙으로 fail-closed 검증해
  interface 디렉터리(`/run/stealthvm/mmio-emu`)에 원자적으로 스테이징하고 JSON
  매니페스트를 만든다. 실제 커널 등록(`KVM_REGISTER_MMIO_READ_EMU` ioctl)은 VM fd 를
  쥔 특권 applier 가 수행하며, 전제는 `CONFIG_KVM_VFIO_MMIO_EMU=y` + 대상 구간이 KVM
  으로 트랩되는 MMIO(예: vfio-pci `x-no-mmap=on`). 전용 메뉴·자동 번들 없음(`--module
  39-host-mmio-emulation.sh`). 상세: `docs/r23-host-mmio-emulation.md`,
  `patches/host-mmio/README.md`.
- **VM별 HDMI 더미 EDID 프로파일 (모듈 40, opt-in).** `EDID_PROFILE_ENABLE=true`
  (메뉴 `n`)이면 `modules/40-edid-profile.sh`가 물리 HDMI 더미 플러그의 기저 EDID 를
  받아 VM 할당 GPU 시리얼을 신원 시드로 삼아 EDID 1.4/CTA-861 유효한 모니터 신원
  (0xFF 시리얼 디스크립터 + 32비트 시리얼)을 결정적으로 재작성한다(엔진
  `scripts/edid/vm_edid_profile.py`, 표준 라이브러리만). VFIO 풀 passthrough 에 EDID
  를 주입하는 일반 QEMU 인자는 없으므로 산출물은 host 소비자용 파일이며(커널
  `drm.edid_firmware`/커넥터 `edid_override`), module 06 은 도메인 metadata 에 경로만
  참조로 기록한다. GPU 시리얼/시드는 비밀 취급(로그·매니페스트에 sha256/마스킹만).
  상세: `docs/r23-edid-profile-generator.md`.
- **`probe/x86-state`.** CPL3+CPL0 에서 CPUID/CR/SIDT/SGDT/RDPMC/VMREAD/XBEGIN/MSR
  거동을 JSONL 로 기록하는 저수준 프로브. **아직 KVM/실하드웨어에서 실행 안 됨**
  (TCG 에뮬만) — 첫 KVM 실행에서 RDPMC/트랜잭션/VMREAD/실 MSR 을 먼저 확인할 것.
- **제거/교정.** `tsc-adjust-multisocket.patch`(dead+unsound)와 perf-msrs-gp-shaping
  의 비컴파일 `FEATURE_CONTROL 0x3A` dead-case 를 R23 에서 제거. QEMU-ACPI 헬퍼
  `v12.5-env-helpers`→`v12a`, `v9-mcfg-base`→`v12b` 로 collation-안전 rename(R24).

## 검증 상태와 알려진 한계

| 구분 | 현재 확인 가능한 범위와 승인에 필요한 증빙 |
|---|---|
| 모듈 27과 이관 | 제거 시 타이머·서비스의 소유 경로와 정지 상태를 확인한다. 대기 자료가 있으면 삭제하지 않는다. SET 응답 오류는 이미 반영됐을 수 있다. `OUTCOME_UNKNOWN`이면 `recv/.<uuid>.set-pending/input` 사본과 대상 상태를 대조할 때까지 자동 재시도를 막는다. `/run` 자료는 재부팅 후 유지되지 않는다. |
| 시계와 VMX | `STEALTHVM_FASTPATH_SHAPE_ENABLED=0`, `STEALTHVM_PREEMPT_TIMER_ENABLE=0`이 기본이다. 19의 arm/fire 지연도 기본 0이다. 만료 처리, 선행 기한과 즉시 종료 보존, Hyper-V reference TSC의 VM 전체 중지·재개 갱신은 미검증이다. |
| 토폴로지 | CPU 열거와 XML 시험은 BSP/AP 시작·종료, 실패 정리와 재시작을 확인하지 않는다. BERT·Intel PPTT는 실게스트에서 검증하지 않았으므로 `STEALTHVM_ACPI_DEEP_BERT_PPTT=0`으로 함께 끈다. MADT v7은 기존 방출 함수를 사용한다. AMD PPTT v15는 Core까지만 생성한다. |
| 메모리·장치 | 중첩 TLB 기능 표시는 memslot 변경 후 원격 무효화 완료의 증거가 아니다. AMD PSP 표본은 MSI 벡터를 등록하지만 인터럽트를 전달하지 않는다. 초기화 실패 정리는 별도 검증 대상이다. |
| AMD 전력 관리 | CPPC_ENABLE은 해당 게스트 쓰기를 수락하되 버리고 읽을 때 1을 반환한다. CPPC_REQ의 별도 상태와 구분한다. 전력 제어와 이관을 입증하지 않는다. |
| 프로브 | 사용자 측정과 마지막 runner 기록이 필요하다. 0건이나 불완전한 수집은 거부한다. 이번 실행이 적재한 모듈의 해제 실패는 종료 코드 4다. |

기존 설치의 설정·서비스·적재 모듈은 예제 기본값 변경으로 갱신되지 않는다.
정적 시험은 실제 커널 빌드, 모듈 적재, 장치 전달, 게스트 부팅·이관 결과를 보증하지 않는다.

**KVM 단독으로 보장 불가(설계상):** ① 게스트 설치 에이전트·레지스트리·디바이스
이름·커널 이미지/VBS 상태(게스트 이미지 의존) ② 실제 벤더 서명 TPM EK/attestation
③ 호스트 TSX active 시 per-guest XBEGIN #UD ④ 공유 호스트 타이밍 ⑤ 하이브리드 P/E
정확 토폴로지(upstream 경로 부재, strict fail-closed). RDTSC host-gap 보정은 nested
L2 / HW TSC scaling / 활성 HV reference-TSC page 조합에서 **자동 off**. 축별 상세는
아래 매트릭스를 보라.

## 하드웨어 패리티 매트릭스

관측 15축(CPUID 0x1.ECX[31] · 0x40000000 · 레지스트리 · 디바이스/파이프 이름 · NIC
OUI · APIC 0x0B/0x1F · 0x15/0x16 · 사이클 베이스라인 · RDTSC/INVD/WBINVD · RDMSR/WRMSR
그룹 · VMCALL/하이퍼콜 · CR/SIDT/SGDT/…/XBEGIN · TPM/측정부팅/attestation · ACPI/LAPIC
· 게스트 커널 이미지)별로 **지원 / 부분 / 미지원 / 게스트 이미지 의존 / 실측 필요**
판정과 경로:행 근거, 남은 공백을 정리한 문서:

➡ **[docs/baremetal-readiness-matrix.md](docs/baremetal-readiness-matrix.md)**

## 문서

| 문서 | 내용 |
|------|------|
| [docs/baremetal-readiness-matrix.md](docs/baremetal-readiness-matrix.md) | 관측 축별 패리티/준비도 매트릭스(+KVM 단독 불가·운영자 실측 절차) |
| [docs/DETECTION-VECTORS.md](docs/DETECTION-VECTORS.md) | 구성 점검 항목 × 소스(라운드별 vector 표) |
| [docs/kvm-build-validation.md](docs/kvm-build-validation.md) | 정적 게이트 범위/한계, `--self-check` 계약, 배포 게이트 |
| [docs/r23-cpuid-tsc-fidelity-notes.md](docs/r23-cpuid-tsc-fidelity-notes.md) | CPUID 0x15/0x16/0x1F, HV reference-TSC, RDTSC exit-class, INVD/WBINVD |
| [docs/r23-apic-topology.md](docs/r23-apic-topology.md) | SKU 레지스트리 + 0x0B/0x1F + 하이브리드 한계 |
| [docs/r22-release-notes.md](docs/r22-release-notes.md) · [r23](docs/r23-release-notes.md) · [r24](docs/r24-release-notes.md) | qemu-acpi 패치셋 정리/rename, static 게이트 |
| [patches/kvm/README.md](patches/kvm/README.md) · [patches/qemu-acpi/README.md](patches/qemu-acpi/README.md) | 패치 apply-order/의존성/적용 상태 |
| [probe/x86-state/README.md](probe/x86-state/README.md) | 저수준 x86 상태 프로브 사용법·검증 상태 |
| [docs/qa-image-finalization.md](docs/qa-image-finalization.md) · [guest/README.md](guest/README.md) | Windows QA 이미지 cleanup/verify/finalize·sysprep·host 배포 게이트 |
| [docs/hardware-profile.md](docs/hardware-profile.md) | 하드웨어 신원 매니페스트 schema·dump/validate/env·프로젝트 매핑·로더 API |
| [scripts/acpi/README-acpi-native-diff.md](scripts/acpi/README-acpi-native-diff.md) | 네이티브 vs 게스트 ACPI 덤프 비교 도구 사용법 |
| [docs/pv-msr-enforce-checklist.md](docs/pv-msr-enforce-checklist.md) | 숨김 KVM PV `kvm-pv-enforce-cpuid=on` 유지·검증 운영 체크리스트 |
| [docs/host-timing-prerequisites.md](docs/host-timing-prerequisites.md) | 모듈 16/21 호스트 도구(`cpuid`·`rdmsr`), TSC 기록 신선도, `cpuid`/`msr-tools` 공존 |
| [docs/sgx-passthrough.md](docs/sgx-passthrough.md) | 선택적 Intel SGX 패스스루 요구사항·EPC/XML 배선·호스트 준비·한계 |
| [docs/r23-host-mmio-emulation.md](docs/r23-host-mmio-emulation.md) · [docs/r23-edid-profile-generator.md](docs/r23-edid-profile-generator.md) | host MMIO 판독 에뮬(모듈 39)·VM별 EDID 프로파일(모듈 40) 설계·배선·한계 |
| [docs/r23-acpi-chipset-coverage-audit.md](docs/r23-acpi-chipset-coverage-audit.md) | DMAR/IVRS 방출 정책 + ICH9/PCH `device_id` 매핑 커버리지(R23 F8) |
| [docs/core-modules-migration.md](docs/core-modules-migration.md) · [docs/domain-xml-and-deploy.md](docs/domain-xml-and-deploy.md) | 코어 모듈 재구성 이관 노트 · 도메인 XML 생성/배포(06·07) 경로 |

---

> 아래는 **릴리스 히스토리(R5–R14)** 다. 당시 설계 의도의 기록이며 현재 제품의
> 관측 결과가 아니다. R15–R24 의 상세는 위 `docs/` 문서로 이관됐다. 일부 "현재형"
> 서술은 이후 라운드에서 갱신/제거됐을 수 있으니 위 섹션과 매트릭스를 우선하라.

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
- VMX preemption timer 경로는 `apic_timer_fn` 을 대체하므로 fire-latency shaping 미적용 (R7.2 drop 에서 preempt-timer VMEXIT handler 에 `stealthvm_tsc_deadline_fire_delay` 호출 예정 — 심볼은 이미 `EXPORT_SYMBOL_GPL`).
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
3. `modules/21-preempt-timer-latency.sh` — reads `/opt/stealthvm/rdtsc-env` (verify only; `stealthvm_tsc_deadline_fire_ns` is owned/pushed by module 19's `stealthvm-rdtsc-shape.service`, F-10).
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

- **KVM 패치 44개**를 모듈 08의 `apply_r1_r12_patches()`가 고정 `priority` 순서로 적용한다.
  `kconfig-hv-stealth` → `00-stealthvm-params-def`로 시작해 `intel-debugctl-fidelity` →
  `7.3.11-kvm-port-fixes` → `host-mmio-read-emulation`으로 끝난다.
  [전체 적용 순서](patches/kvm/README.md#apply-order)는 모듈 08과 함께 검증한다.
- **QEMU ACPI patches** (모듈 09 적용 순서 = `sort -V`, `autovirt-base` 는 루프 이전에 선적용): autovirt-base → v3-delta → v4-iommu → v5-dsdt-iommu → v6-pcihp-cleanup → v7-madt-x2apic → v8-srat-x2apic-affinity → v10-oem-uniformity → v11-dmar-cap-mask → v12a-env-helpers → v12b-mcfg-base → v12-bert-pptt → v13-amd-srat-ccd → v14-amd-hmat-ccd → v15-amd-pptt → v16-ivrs-cap-mask → v17-amd-mcfg-ivrs → v18-waet-mode → v19-dmar-mode → v20-ich9-profile. 마지막 세 개(v18/v19/v20)는 게이트 `-`(항상 적용)이며, env 미설정 시 상류와 바이트 동일하다.

## R11 — AMD Zen4/Zen5 persona corpus

R11 ships a full AMD-side persona for the SMBIOS/ACPI/MSR surfaces that had been Intel-only through R10, letting the config stack wear an EPYC Genoa, Bergamo, Siena, or Turin face instead of only an Intel Xeon/ADL persona.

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

`modules/33-amd-smbios.sh` emits a Type 4 Processor Information record matching the chosen SKU: processor manufacturer `"Advanced Micro Devices, Inc."`, processor family `0x6B` (AMD Zen, `patches/qemu-smbios/v1-amd-genoa.patch`), processor ID = CPUID.01H.EAX reencoded to little-endian family/model/stepping, voltage/external-clock/current-speed drawn from the corpus, serial/asset/part numbers tied to the SMBIOS seed. Host-OEM uniformity (R9.1 X in the Intel side) is preserved on AMD here.

### ACPI deep tables

`modules/35-amd-acpi-deep.sh` wires the AMD-specific ACPI patch set into the module 09 QEMU patch pass:

- `v13-amd-srat-ccd` — SRAT affinity entries matched to the SKU's CCD/CCX layout (per-CCD proximity domains).
- `v14-amd-hmat-ccd` — HMAT latency/bandwidth matrix with intra-CCD vs inter-CCD numbers from real EPYC dumps.
- `v15-amd-pptt` — PPTT with Package → CCD → CCX → Core. No separate Thread nodes.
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
