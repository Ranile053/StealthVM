# 도메인 XML 생성과 배포 (모듈 06, 07)

`modules/06-xml-generate.sh`가 만드는 정의와 `modules/07-deploy.sh`가 배포하는 순서를 설명한다. SGX 설정은 [sgx-passthrough.md](sgx-passthrough.md)에 있다.

## OS 최초 설치

QA finalize 리포트는 설치가 끝난 guest에서만 만들 수 있다. 처음 설치할 때는 게이트를 끄지 말고 `install`을 쓴다.

1. `modules/06-xml-generate.sh`
2. `modules/07-deploy.sh install <iso>`: ISO로 부팅한다. GPU를 넘기지 않는 VM에는 설치 화면용 VNC(host의 localhost)와 VGA를 임시로 넣는다.
3. guest에서 `guest/finalize-qa-image.ps1`을 실행하고 리포트를 `STEALTHVM_QA_FINALIZE_REPORT` 경로로 복사한다.
4. VM을 종료하고 `modules/07-deploy.sh all`을 실행한다. 리포트를 검사한 뒤 설치용 CD, VNC, VGA가 없는 06의 정의로 바꾼다.

- `install`은 도메인과 디스크가 아직 없는 VM에만 동작한다. 설치가 중간에 끊겼으면 같은 명령을 다시 실행한다. 이때는 그 설치용 정의가 쓰던 디스크만 이어서 쓴다.
- `install.sh --full`은 finalize 리포트가 있으면 `WINDOWS_ISO`가 남아 있어도 `all`을 부른다. 리포트가 있는데 다시 설치하려면 `--full --reinstall`을 쓴다. 기존 디스크와 도메인이 남아 있으면 07이 거부한다.
- `SMBIOS_SYS_UUID`가 비어 있으면 06이 만든 UUID를 `.stealthvm-identity.env`에 저장하고 화면에 알린다. finalize할 때 이 값을 `-VmUuid`로 넘긴다. 저장된 값도 없으면 07은 멈춘다.
- NVMe를 통째로 넘기는 VM은 디스크 파일이 없으므로 디스크가 비어 있는지 검사하지 않는다.
- 설치용 정의는 `start`로 시작할 수 없다. 재배포(`all`, `define`, `disk`, `start`, `iso`)에는 그대로 리포트가 필요하다.
- GPU를 넘기지 않으면 `all`이 적용하는 정의에는 화면이 없다. RDP 같은 원격 접속을 설치 중에 켜 둔다.

## 선택 설정

`stealthvm.conf`에 없어도 기본값으로 동작한다.

| 설정 | 기본값 | 의미 |
|---|---|---|
| `STEALTHVM_MACHINE_TYPE` | `pc-q35-8.2` | 버전이 붙은 q35 머신 타입. 지정하지 않았고 QEMU가 기본값을 지원하지 않으면 그 QEMU의 최신 q35를 쓰고 경고한다. |
| `STEALTHVM_DISK_SIZE` | `128G` | 새 디스크 크기. 단위(`M`, `G`, `T`)를 붙인다. 기존 디스크는 바꾸지 않는다. |
| `OVMF_VARS_TEMPLATE` | CODE의 짝 | `OVMF_CODE`와 같은 빌드의 VARS 파일. |

## 펌웨어

정의에는 CODE와 VARS 템플릿의 경로를 직접 적는다. libvirt의 자동 선택(`<os firmware='efi'>`)과 섞지 않는다. 자동 선택은 디스크립터가 있는 펌웨어만 찾고, 섞은 정의를 거부하는 libvirt 버전이 있다.

- `OVMF_CODE`와 `OVMF_VARS_TEMPLATE`을 함께 지정하면 그 쌍을 그대로 쓴다. 모듈 03과 06은 같은 규칙으로 고른다.
- `OVMF_BUILD_CUSTOM="true"`: `OVMF_CODE`(기본값은 모듈 03의 산출물)를 쓴다.
- 그 밖: `OVMF_CODE`가 모듈 03의 산출물 경로이고 VARS가 그 디렉터리의 것이 아니면 무시하고, SMM을 지원하는 배포판 파일을 찾는다.
- CODE나 VARS가 없으면 XML을 만들지 않는다.
- 모듈 03의 산출물이면 함께 저장된 `OVMF.sha256`과 대조한다. CODE가 다르면 두 빌드가 섞였을 수 있으므로 멈춘다. VARS가 다르면 Secure Boot 키를 등록한 것일 수 있으므로 경고한다.

Secure Boot는 VARS 템플릿에 키가 등록돼 있어야 켜진다. Debian과 Ubuntu의 `OVMF_VARS_4M.ms.fd`, Fedora의 `OVMF_VARS.secboot.fd`에는 키가 있다. 모듈 03의 산출물에는 없으므로 직접 등록해야 한다.

## 공유 env 파일

`/opt/stealthvm`의 `profile-env`, `iommu-env`, `acpi-*-env`, `ich9-profile-env`는 VM 하나의 설정으로 만들지만 이름에 VM이 없다. 06은 다음을 확인한다.

- 파일이 있는데 읽을 수 없으면 중단한다. `profile-env`는 0600 root이므로 06도 root로 실행한다. 이때 다른 모듈도 모두 root로 실행한다. 사용자를 섞으면 VM 이름과 UUID를 보관하는 `.stealthvm-identity.env`(0600)를 읽지 못할 수 있다.
- `STEALTHVM_ENV_VM="<VM_NAME>"` 줄이 있고 값이 현재 VM과 다르면 중단한다. 이 줄이 없으면 검사하지 않는다.
- `stealthvm.conf`가 파일보다 나중에 바뀌었으면 경고한다.
- `profile-env`의 프로필이 `STEALTHVM_PROFILE`과 다르면 중단한다.

## 07이 확인하는 것

- **설정과 정의:** 디스크 종류와 경로, passthrough 장치의 주소, 이름, UUID, TPM이 현재 설정과 같은지 본다. 다르면 디스크를 만들거나 VM을 정의·시작하지 않고, 06을 다시 실행하라고 알린다. define 전에는 06의 파일을, start 전에는 libvirt가 실제로 시작할 정의를 검사한다. managed save 이미지가 있으면 그 이미지에 든 정의다. 시작할 정의에 `virsh edit`으로 더한 PCI 장치는 허용하되 아래 검사를 똑같이 한다.
- **passthrough 장치:** define 전과 start 바로 전에 02와 같은 검사를 한다. 장치 종류, GPU의 ID와 부팅 GPU 여부, host가 디스크를 마운트·스왑·LVM·암호화·RAID·ZFS 등에 쓰는지, NIC나 그 위의 bond·bridge·VLAN이 host의 기본 경로인지, 같은 IOMMU 그룹에 host가 쓰는 장치가 있는지 본다. 조회에 실패하면 거부한다.
- **찾지 못하는 것:** 디스크를 배타적으로 열지 않는 프로그램, PPPoE·터널·Open vSwitch를 거치는 기본 경로, 검사한 뒤 libvirt가 장치를 떼어 내기 전에 바뀐 상태.
- **디스크 소유자:** libvirt가 보고한 QEMU 계정, `/etc/libvirt/qemu.conf`의 `user`와 `group`, 있는 계정(`libvirt-qemu`, `qemu`) 순으로 정한다. 찾지 못하면 디스크를 만들지 않는다.
- **NVRAM:** 한 번도 시작하지 않은 도메인에는 파일이 없으므로 경고하고 정의만 백업한다. 파일이 있는데 복사하지 못했거나 있는지 확인할 수 없으면 중단한다. 파일 시스템 오류를 "없음"으로 보지 않는다.
- **finalize 리포트:** 기준은 [qa-image-finalization.md](qa-image-finalization.md#host-deploy-gate-modules07-deploysh)에 있다.
- **훅:** `hook`은 기존 관리자 훅을 `qemu.stealthvm-preserved`로 보존하고 먼저 부른다. 기존 훅을 확인하거나 읽을 수 없으면, 또는 심볼릭 링크이면 바꾸지 않는다. 이 훅은 관리자 훅을 부르기만 하므로 설치하지 않아도 된다.

## XML에 적용하지 않는 설정

- `pci-topology-env`의 슬롯 값. guest xHCI는 `02:00.0`에 고정돼 있고, 파일이 있으면 06이 경고한다.
- `HV_NO_NONARCH_CORESHARING`. libvirt의 `<hyperv>`에 해당 요소가 없다.
- `kvm.halt-poll-ns`. KVM 모듈 파라미터라서 QEMU 인자로는 효과가 없다.

## 시험

| 시험 | 내용 |
|---|---|
| `tests/check-domain-xml-schema.sh` | 06을 설정 조합마다 실행하고 libvirt 스키마와 define 규칙의 모델로 검사한다. `virt-xml-validate`가 있으면 설치된 스키마로도 검사한다. |
| `tests/check-deploy-paths.sh` | 07의 최초 설치, 설정과 정의의 대조, 시작할 정의의 선택, NVRAM, 디스크 소유자, passthrough 장치 검사 |
| `tests/check-deploy-resources.sh` | 디스크 생성·회수, 재정의, TPM 백엔드 |
| `tests/check-finalize-gate.sh` | finalize 리포트 게이트 |
| `tests/check-deploy-hook-isolation.sh` | 훅의 보존과 실행 |
| `tests/check-profile-corpus.sh` | 프로필 코퍼스와 오버레이의 일치 |

시험은 libvirt와 QEMU를 실행하지 않는다. 실제 host에서는 `virsh define --validate`와 부팅을 따로 확인해야 한다.
