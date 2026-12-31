# 모듈 00–05 변경 사항과 이전 방법

이미 `stealthvm.conf`를 만들어 쓰고 있는 host를 위한 안내다. 모듈 15–40과 guest 도구는 [platform-modules-migration.md](platform-modules-migration.md)를 본다. 설정 이름은 바뀌지 않았다. 대신 예전에는 조용히 지나가던 문제 몇 가지가 이제 이유를 알리고 멈춘다.

## 1. 실행하기 전에 확인할 것

| 대상 | 달라진 점 | 할 일 |
|---|---|---|
| `.stealthvm-identity.env` | 읽거나 쓸 수 없으면 설정 로드가 실패한다. 예전에는 모듈마다 새 VM 이름과 UUID가 생겼다. | 파일이 root 소유라면 `sudo chown <사용자> .stealthvm-identity.env`. 이전 실행에서 이름이 다른 VM이나 TPM 디렉터리가 생기지 않았는지도 본다. |
| `conf/stealthvm.conf.d/*.conf` | 설치기와 모든 모듈이 같은 함수로 `stealthvm.conf` 다음에 C 로케일의 이름순으로 읽는다. 읽을 수 없거나 실패하는 조각이 있으면 이름을 알리고 멈춘다. 예전에는 설치기만 경고하고 계속했다. | 직접 만든 조각이 있으면 지금부터 적용된다. `이름=값`은 `stealthvm.conf`를 덮어쓰고, `: "${이름=값}"`은 빠진 값만 채운다. 마지막 명령이 `[[ … ]] && …`처럼 실패로 끝날 수 있으면 `if`로 바꾼다. |
| `conf/stealthvm.conf.d/30-r11-amd.conf` | `STEALTHVM_AMD_IBS_SHADOW_RESET`과 `STEALTHVM_AMD_PSP`도 빠졌을 때만 0으로 채운다. 예전에는 AMD 프로필이면 항상 0으로 덮어썼다. | `stealthvm.conf`에 1을 적어 두었다면 이제 적용된다. 원하지 않으면 0으로 바꾼다. |
| `STEALTHVM_CONF` | 저장소의 `stealthvm.conf`가 아닌 파일을 가리키면 멈춘다. 예전에는 00만 그 파일을 읽었다. | 값을 해제하거나 그 내용을 `stealthvm.conf`로 옮긴다. |
| `/opt/stealthvm/profile-env` | `--full`, 메뉴 7, 번들 g–m이 매번 다시 만들고 `STEALTHVM_PROFILE`과 같은지 확인한다. `STEALTHVM_PROFILE_ENV_FILE`과 `PROFILE_ENV_FILE`은 같은 설정의 두 이름이라 값이 다르면 멈춘다. | 경로를 바꾸려면 한쪽만 지정한다. 메뉴 l은 AMD 프로필(genoa, bergamo, siena, turin)에서만 실행된다. |
| `/etc/default/grub` | 도구가 넣은 값을 `# stealthvm-managed` 주석에 적고 그 값만 바꾸거나 지운다. 이번 부팅에서 지운 값은 `# stealthvm-removed`에 적는다. `GRUB_CMDLINE_LINUX`와 `GRUB_CMDLINE_LINUX_DEFAULT`를 모두 본다. | 예전 버전이 넣은 값에는 기록이 없다. 설정과 값이 다르면 "conflicting GRUB parameter"로 멈추므로 그 매개변수를 한 번 직접 지운다. 05가 만든 `(D4)` 블록은 `05-performance.sh boot`가 옮긴다. |
| `/etc/mkinitcpio.conf` (Arch 계열) | 02가 이 파일을 고치지 않고 `/etc/mkinitcpio.conf.d/vfio-stealthvm.conf`를 쓴다. 파일이 심볼릭 링크여도 경로 전체가 root 소유이고 다른 사용자가 쓸 수 없으면 읽는다. EndeavourOS처럼 dracut(`dracut-rebuild`)을 쓰는 host에서는 `/etc/dracut.conf.d/vfio-stealthvm.conf`를 쓰고 `dracut-rebuild`로 다시 만든다. 예전에는 이 파일이 링크이거나 없으면 "mkinitcpio 설정이 일반 파일이 아님"으로 멈췄다. 생성기와 설정은 이제 GRUB을 바꾸기 전에 확인한다. | 뒤에 읽히는 drop-in의 `MODULES=(...)`는 `MODULES+=(...)`로 바꾼다. preset의 `ALL_config`는 주석 처리하면 drop-in을 쓴다. 예전 버전이 기본 설정 끝에 붙인 줄은 그대로 둬도 된다. |
| `NVME_PCI`, `NIC_PCI`, `USB_PCI` | 장치 종류와 IOMMU 그룹을 확인하고, host가 쓰는 디스크나 기본 경로 NIC이면 거부한다. NIC은 그 위의 bond, bridge, VLAN까지 따라간다. `NVME_PCI`는 NVMe 컨트롤러만 받고 SATA 컨트롤러는 거부한다. 07도 define과 start 직전에 같은 검사를 한다. | `sudo bash modules/02-iommu-vfio.sh check`로 미리 본다. 아무것도 바꾸지 않는다. 같은 그룹의 다른 장치는 함께 넘기거나 `vfio-pci`나 `pci-stub`에 묶어 둔다. |
| `SMBIOS_SYS_UUID` | 비어 있으면 06이 한 번 만들어 `.stealthvm-identity.env`에 저장하고 07이 그 값을 쓴다. 예전에는 06이 실행할 때마다 새 값을 만들어 07이 배포를 거부했다. | 이미 쓰는 VM이 있으면 그 UUID를 `stealthvm.conf`에 적는다. |
| `VM_VCPUS`, `VM_SOCKETS`, `VM_CORES`, `VM_THREADS` | 매니페스트를 쓰지 않아도 06이 `VM_VCPUS`와 나머지 세 값의 곱을 비교하고, 다르면 XML을 만들지 않는다. | 네 값을 함께 맞춘다. 비워 둔 값은 차례로 16, 1, 8, 2로 본다. |
| vTPM (모듈 04) | 기존 상태를 항상 보존하고, 있는지 확인할 수 없으면 멈춘다. 상태의 사본을 읽어 제조사와 EK 인증서를 확인한 뒤에만 완료로 표시한다. 설정 파일에 적힌 `STEALTHVM_TPM_REINIT`은 무시한다. | 다시 초기화할 때만 그 실행에 `STEALTHVM_TPM_REINIT=1`을 준다. EK, SRK와 guest가 봉인한 비밀은 되돌릴 수 없다. |
| 시스템 `libtpms` | 04의 `--patch-source`는 이제 `/opt/stealthvm/libtpms`에만 설치한다. | 예전 버전으로 실행한 적이 있으면 `/usr`에 바뀐 `libtpms`가 남아 있다. `ldconfig -p`로 확인하고 배포판 패키지를 다시 설치한다. |
| `OVMF_BUILD_CUSTOM="false"` | 배포판의 Secure Boot용 CODE와 VARS를 한 쌍으로 고른다. `OVMF_CODE`의 기본 경로는 무시한다. 함께 지정한 쌍은 `/opt/stealthvm/ovmf` 아래에 있어도 그대로 쓴다. | 다른 파일을 쓰려면 `OVMF_CODE`와 `OVMF_VARS_TEMPLATE`을 함께 지정한다. |
| `/opt/stealthvm/ovmf` | 03이 CODE, VARS와 함께 `OVMF.sha256`을 남긴다. 교체하다 실패하면 이전 파일을 모두 되돌린다. 06은 CODE가 이 기록과 다르면 멈춘다. | 기록이 없는 예전 산출물에는 경고만 한다. 03을 다시 실행하면 기록이 생긴다. |
| `STEALTHVM_QEMU_BIN` | 예제의 기본 경로를 모듈 09의 설치 경로로 고쳤다. | 기존 설정의 `/opt/stealthvm/qemu/bin/…`을 `/opt/stealthvm/qemu-acpi/bin/qemu-system-x86_64`로 바꾼다. |
| SUSE | 모듈 01이 패키지를 설치하기 전에 멈춘다. | 예전에는 01이 끝난 뒤 02에서 멈췄다. |

## 2. 설치 순서

`install.sh --full`은 00 → 01 → 02 → 05 `boot` → 03 → 05 → 06 → 07 순서로 실행한다. passthrough 장치를 지정했다면 07 직전에 02 `check`도 실행한다. 묻지 않고 진행하려면 `--full --yes`를 쓴다. 이때는 편집을 마친 `stealthvm.conf`가 있어야 한다.

finalize 리포트가 있으면 설정에 `WINDOWS_ISO`가 남아 있어도 일반 배포를 한다. 리포트가 없고 ISO가 있으면 OS 최초 설치를 시작한다. 리포트가 있는데 다시 설치하려면 `--full --reinstall`을 쓴다. 기존 디스크와 도메인은 지우지 않으므로 남아 있으면 07이 거부한다.

재부팅해야 하는 단계에서는 오래 걸리는 03을 시작하기 전에 멈추고 **종료 코드 3**을 돌려준다. IOMMU가 꺼져 있거나, hugepage가 모자라거나, 커널 매개변수가 아직 적용되지 않았거나, 설정에서 지운 매개변수가 실행 중인 커널에 남아 있는 경우다. 재부팅한 뒤 같은 명령을 다시 실행하면 된다. 2M hugepage를 부팅할 때 예약하지 않는 설정이면 재부팅으로 해결되지 않으므로, 예약 방법을 알리고 실패한다.

모듈을 따로 실행할 때 쓸 수 있는 동작:

| 명령 | 하는 일 |
|---|---|
| `02-iommu-vfio.sh check` | passthrough 장치만 확인한다. 코드 3은 IOMMU가 꺼져 있어 그룹을 보지 못했다는 뜻이다. |
| `05-performance.sh boot` | 커널 매개변수만 정리한다. |
| `05-performance.sh runtime` | hugepage 확인, libvirt, 거버너, IRQ만 처리한다. |
| `05-performance.sh verify` | 실행 중인 VM의 emulator 핀을 `HOST_CPUS`와 비교한다. |

`--module 06-xml-generate.sh`처럼 06을 따로 실행할 때는 `profile-env`가 갱신되지 않는다. 프로필을 바꿨다면 00을 먼저 실행한다.

번들(메뉴 g–m)의 마지막 줄은 모듈이 끝까지 실행된 것과 정합성이 확인된 것을 구분한다. 모듈 29는 확인하지 못한 항목이 있어도 0으로 끝날 수 있으므로, 설치기는 29가 이번에 쓴 `/opt/stealthvm/coherence-env`의 `STEALTHVM_COHERENCE_OK`가 1일 때만 통과로 적는다. 그 밖에는 경고하고 남은 항목을 보여 준다.

## 3. 새 설정

| 이름 | 기본값 | 뜻 |
|---|---|---|
| `STEALTHVM_HW_PROFILE_SCOPE` | `auto` | `STEALTHVM_HW_PROFILE_JSON`의 쓰임. `acpi`는 `ACPI_*_MODE=native` 판정에만, `identity`는 CPU·SMBIOS·NIC·TPM 값에도 쓴다. `auto`는 ACPI 값만 든 파일을 `acpi`로 본다. |
| `STEALTHVM_KVM_NESTED` | `0` | host 전체의 중첩 가상화. `0`은 예전처럼 끄고 `1`은 켠다. `keep`은 값을 정하지 않는다. 이 도구가 전에 쓴 `nested=` 줄은 지우고 관리자의 다른 `modprobe.d` 파일은 그대로 두므로, KVM을 다음에 적재할 때부터 관리자의 설정이나 커널 기본값이 적용된다. |
| `STEALTHVM_TPM_REINIT` | (없음) | 04가 기존 vTPM을 지우고 다시 만들게 한다. 실행할 때 환경 변수로만 줄 수 있고 그 실행에만 유효하다. |
| `LIBTPMS_REV`, `LIBTPMS_COMMIT` | `v0.9.6` | `--patch-source`가 받을 리비전. 바꿀 정의가 없는 리비전이면 아무것도 바꾸지 않고 멈춘다. v0.9.6도 여기에 해당한다. |

## 4. 하드웨어 매니페스트

- 덤프가 `null`로 남긴 값은 이름을 알리고 `stealthvm.conf`의 값을 유지한다. CPU 항목은 빠질 수 없다.
- 매니페스트의 `cpu.physical_cores`는 host 전체의 코어 수다. `VM_CORES`는 이 값을 소켓 수로 나눈 소켓당 코어 수가 되고, `VM_VCPUS`는 항상 `VM_SOCKETS * VM_CORES * VM_THREADS`다. `SMBIOS_CPU_VERSION`과 `SMBIOS_CPU_MANUFACTURER`도 같은 CPU를 따른다.
- 하이브리드(P+E) CPU나 꺼진 CPU가 있는 host는 이 형태로 나타낼 수 없어 거부한다. `cpu.sockets`, `cpu.physical_cores`, `cpu.threads_per_core`를 뺀 매핑을 만들어 `STEALTHVM_HW_PROFILE_MAP`으로 지정하고, `VM_*` 네 값은 직접 정한다.
- `GUEST_CPUS`와 `HOST_CPUS`는 바뀌지 않는다. `VM_VCPUS`와 개수가 다르면 경고하므로 직접 맞춘다.
- 설정을 읽을 때는 파일을 쓰지 않는다. `/opt/stealthvm/hardware-profile.env`는 root로 실행하는 모듈 00만 쓴다.
- 기본 매핑은 현재 디렉터리와 관계없이 이 저장소의 `templates/hardware-profile.map.json`이다.

## 5. 되돌리기

| 바뀐 것 | 되돌리는 방법 |
|---|---|
| 커널 매개변수 | 05가 넣은 값은 `KERNEL_CMDLINE_PATCH="false"`로 두고 `05-performance.sh boot`를 실행하면 사라진다. 원본은 `/etc/default/grub.stealthvm.bak.*`에 있다. |
| `/etc/libvirt/qemu.conf` | `/etc/libvirt/qemu.conf.stealthvm.bak.*` |
| initramfs의 VFIO 등록 (Arch 계열) | `/etc/mkinitcpio.conf.d/vfio-stealthvm.conf`나 `/etc/dracut.conf.d/vfio-stealthvm.conf`를 지우고 `mkinitcpio -P`나 `dracut-rebuild`를 실행한다. preset이 drop-in을 꺼서 02가 `/etc/mkinitcpio.conf`를 고쳤거나 예전 버전이 고쳤다면 원본은 `/etc/mkinitcpio.conf.stealthvm.bak.*`에 있다. 생성기나 initramfs 확인이 실패하면 02가 바꾼 설정 파일을 스스로 되돌린다. |
| CPU 거버너, IRQ | `/opt/stealthvm/perf-restore/cpu-governor.bak`, `irq-affinity.*.json`에 이전 값이 있다. 자동 복원은 하지 않는다. |
| `stealthvm.slice` | 예전 버전이 만든 파일이다. 내용이 지금 설정으로 만들었을 것과 같고 systemd가 `inactive`라고 답할 때만 `05-performance.sh boot`가 지운다. 아니면 남겨 두고 이유를 알린다. |
| `/etc/modules-load.d/vfio.conf` | 예전 버전이 만들었을 수 있다. 관리자가 만든 파일일 수도 있어 도구가 지우지 않는다. |

## 6. 회귀 테스트

아래 테스트는 저장소 사본과 host 디렉터리 대역에서 실행된다. 모듈은 대역과 허용 목록에 있는 읽기·파일 도구만 `PATH`에서 찾을 수 있다. 그 밖의 명령은 실행되지 않고, 불렀다는 사실만으로 테스트가 실패한다. 그래서 root로 실행하는 CI에서도 host의 거버너나 커널 모듈이 바뀌지 않는다. root 권한은 필요 없다. Python 3.8 이상이 없으면 77(미실행)로 끝난다. `install.sh --self-check`는 이 가운데 `check-finalize-gate.sh`만 실행한다(`check-guest-finalize-pipeline.sh`가 부른다).

| 테스트 | 대상 |
|---|---|
| `tests/check-identity-store.sh` | 신원 저장소 |
| `tests/check-config-loading.sh` | `conf.d`, 매니페스트, `profile-env` 경로 |
| `tests/check-conf-d-loading.sh` | 같은 조각을 설치기와 모듈로 읽었을 때의 값과 종료 코드 |
| `tests/check-installer-flow.sh` | `--full`과 메뉴의 실행 순서, 프로필 갱신, 재부팅 안내, 리포트와 ISO의 선택, 정합성 결과, self-check 집계 |
| `tests/check-iommu-setup.sh` | 모듈 01·02, 장치 검사, GRUB 편집, Arch 계열 initramfs 설정(mkinitcpio drop-in·preset·링크·권한·롤백, EndeavourOS의 dracut) |
| `tests/check-ovmf-build.sh` | 모듈 03 |
| `tests/check-tpm-state-safety.sh` | 모듈 04 |
| `tests/check-performance-module.sh` | 모듈 05 |
| `tests/check-finalize-gate.sh` | 07의 리포트 게이트와 리포트 검사의 기준이 같은지 |
| `tests/check-test-isolation.sh` | 위 테스트가 host의 `cpupower`, `modprobe`, `systemctl` 등에 닿지 않는지 |

모듈 08 이후를 실행하는 테스트는 모듈이 쓰는 명령을 미리 정할 수 없어 허용 목록 대신 `tests/sandbox-tools.sh`의 `deny_host_tools`를 쓴다. host에 설치된 변경 명령(`cpupower`, `modprobe`, `systemctl` 등)을 거부하고, `sudo`로 권한을 올리지 않는다. 절대 경로로 부른 명령과 파일 쓰기는 막지 못하므로 이런 테스트는 root로 실행하지 않는다.

`VMTEST_REV=<커밋>`을 주면 그 커밋의 파일로 실행한다. 고치기 전 코드에서 테스트가 정말 실패하는지 확인할 때 쓴다. 오래 걸리는 테스트는 `VMTEST_SECTION=<이름>`으로 한 부분만 실행할 수 있다. 이름은 각 파일의 `sections` 줄에 있다.
