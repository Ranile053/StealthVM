# R23 ws2b — VFIO 테스트 디바이스의 KVM MMIO 판독 에뮬레이션

Linux **7.3.11 x86_64**용 QA 기능이다. 게스트의 특정 물리 주소(GPA) 구간에서
항상 같은 바이트를 읽도록 테스트용 응답을 등록한다. 커널의
`CONFIG_KVM_VFIO_MMIO_EMU`와 모듈 08·39가 함께 읽는 `HOST_MMIO_EMULATION`은 기본적으로 꺼져 있다.

## 1. 구성과 데이터 흐름

| 구성 요소 | 역할 |
|---|---|
| [모듈 08](../modules/08-kvm-patch.sh) | KVM 패치 44개를 순서대로 적용한다. 빌드 시 명시적으로 요청한 경우에만 MMIO 기능을 켠다. |
| [커널 패치](../patches/kvm/host-mmio-read-emulation.patch) | VM별 MMIO 버스에 규칙을 등록하고 조회·해제한다. |
| [제어 도구](../scripts/host/mmio_emulation_ctl.py) | 원본 blob을 검증하고 규칙 파일과 매니페스트를 게시한다. |
| [모듈 39](../modules/39-host-mmio-emulation.sh) | 설정을 읽고 도구와 훅을 설치하거나 제거한다. 게시 후 `check`를 실행한다. |
| [libvirt QEMU 훅](../templates/libvirt-hooks/qemu.d/90-stealthvm-mmio.sh) | 설정된 도메인의 시작·재연결·종료 이벤트를 처리한다. |
| [특권 applier](../scripts/host/mmio_emulation_applier.py) | 게시된 데이터를 재검증하고 해당 VM에 필요한 변경만 요청한다. |

모듈 39를 실행하면 다음 시작에 쓸 파일이 준비된다. **스테이징이 끝나도 실행 중인
VM에는 변화가 없다.** 훅 또는 운영자가 `apply`를 호출해야 커널에 등록된다.

## 2. 커널에서 처리되는 접근

x86의 트랩된 MMIO 판독은 `arch/x86/kvm/x86.c`의 `vcpu_mmio_read()`에서
`kvm_io_bus_read(vcpu, KVM_MMIO_BUS, ...)`를 거친다. 등록 규칙은
`struct kvm_io_device` 한 개로 이 버스에 연결된다. 규칙이 처리하면 해당 요청은
userspace VMM으로 나가지 않는다. 처리하지 못하면 기존 경로를 따른다.

* 요청 전체가 구간 안에 있으면 시작점에서의 오프셋에 따라 blob을 바이트 그대로
  반환한다. 1·2·4·8바이트 접근을 모델로 검사한다.
* 구간 끝을 넘는 버스 요청은 `-EOPNOTSUPP`로 돌려보낸다. KVM이 큰 접근을 여러
  요청으로 나눌 때는 각 요청에 대해 판정한다.
* 구간이 blob보다 길면 나머지 바이트는 0이다. `repeat`를 지정하면 처음부터 반복한다.
* 구간 안 쓰기는 기본적으로 수용한 뒤 버린다. `write-passthrough`를 지정하면
  기존 쓰기 경로로 보낸다. 두 경우 모두 응답 blob은 바뀌지 않는다.

`virt/kvm/mmio_emu.c`는 `virt/kvm/coalesced_mmio.c`의 수명 관리 방식을 따른다.
등록 시 커널이 blob을 복사하고 `slots_lock` 아래에서 겹침을 확인한 다음
`kvm_io_bus_register_dev()`를 호출한다. 규칙 목록과 핸들 카운터도 이 락으로
보호한다. 판독 중에는 버스의 SRCU 보호 아래 불변 데이터를 사용한다.
`kvm_io_bus_unregister_dev()`는 유예 기간이 지난 뒤 소멸자를 호출한다.
VM이 파괴되면 `kvm_destroy_vm()`에서 버스와 함께 남은 규칙도 해제한다.

### 적용 범위

**KVM에 트랩되는 구간에서만 동작한다.** 예를 들어 VMM이 지원하는 경우
`x-no-mmap=on`으로 구성한 vfio-pci BAR 또는 `VFIO_REGION_INFO_FLAG_MMAP`이
없는 영역이 해당한다. mmap된 BAR는 CPU가 EPT/NPT로 직접 접근하므로
이 경로에서 읽기 요청을 관찰할 수 없다. VMM의 `pread`를 거치는
`vfio_pci_core_read()` → `vfio_pci_bar_rw()` 경로도 직접 매핑된 접근을 보지 못한다.
KVM 버스를 사용하면 BAR 오프셋을 GPA로 변환해 추적할 필요가 없다.

**VFIO 디바이스를 닫아도 규칙은 남는다.** 장치 분리나 BAR 재배치 전에 규칙을
해제하거나 VM을 종료한다. GPA가 실제 테스트 영역을 가리키는지는 운영자가 확인한다.
TDX 게스트와 32비트 x86은 지원하지 않는다. 감지된 `tdx-guest`는 applier가 거부한다.
자세한 커널 제약은 [패치 README](../patches/host-mmio/README.md)에 있다.

## 3. Linux 7.3.11 UAPI

`include/uapi/linux/kvm.h`의 `struct kvm_mmio_read_emu`는 x86_64에서 72바이트다.
필드 순서는 `gpa, size, blob_addr, blob_len, bar_offset`(각 u64), `vfio_fd`(s32),
`bar_index, flags, handle`(각 u32), `reserved[2]`(u64 두 개)다.

| VM ioctl | 번호 | 방향 | x86_64 요청값 | 의미 |
|---|---|---|---|---|
| `KVM_REGISTER_MMIO_READ_EMU` | `0xf0` | `_IOWR` | `0xc048aef0` | 응답을 복사하고 0이 아닌 커널 핸들을 반환한다. |
| `KVM_UNREGISTER_MMIO_READ_EMU` | `0xf1` | `_IOW` | `0x4048aef1` | 해당 핸들의 규칙을 해제한다. |
| `KVM_GET_MMIO_READ_EMU` | `0xf2` | `_IOWR` | `0xc048aef2` | 규칙 정보를 반환한다. 출력 버퍼가 충분하면 blob도 복사한다. |

`KVM_MMIO_READ_EMU_REPEAT`는 비트 0, `KVM_MMIO_READ_EMU_WRITE_PASSTHROUGH`는
비트 1이다. 나머지 비트와 `reserved`는 0이어야 한다. GPA와 길이는 8바이트
단위이며 끝 주소의 u64 덧셈이 넘치면 거부한다. 구간은 **최소 8바이트, 최대 16 MiB**다. blob은 1바이트 이상, 구간 길이 이하,
최대 64 KiB다. 이미 등록된 규칙과 겹치면 `EEXIST`로 거부한다.
applier는 `NR_IOBUS_DEVS`에 맞춰 최대 1,000개까지 검사한다. 버스를 공유하는
다른 장치 때문에 실제 등록 가능한 개수는 더 적을 수 있다.

`vfio_fd`, `bar_index`와 `bar_offset`은 참고 정보다. 커널은 음수가 아닌 fd가
열려 있는지만 확인하며 참조를 유지하지 않는다. 설정 당시의 fd 번호가 QEMU에서
어떤 파일을 가리킬지 보장할 수 없어 applier는 **항상 `vfio_fd=-1`**을 전달한다.
BAR 번호(미지정 시 `0xffffffff`)와 오프셋은 보존한다. `bdf`는 스테이징 메타데이터다.

## 4. 설치 및 설정

모듈 08은 [KVM 적용 순서](../patches/kvm/README.md#apply-order)의 마지막에
`host-mmio-read-emulation.patch`를 적용한다. 개별 패치를 다시 적용하지 않는다.
`STEALTHVM_KERNEL_SRC`는 호스트 커널과 버전이 맞고 `.config`가 준비된 쓰기 가능한
7.3.11 빌드 트리로 지정한다. `KVM_PATCH=true`, `STEALTHVM_KVM_BUILD=1`,
`HOST_MMIO_EMULATION=true`로 설정하고 `sudo bash modules/08-kvm-patch.sh`를 실행한다.
레거시 sed 방식은 사용할 수 없다.

모듈 08은 `scripts/config`로 옵션을 켜고 `make olddefconfig` 후
`CONFIG_KVM_VFIO_MMIO_EMU=y`가 유지되는지 확인한다. 이어 `make syncconfig` 후
`include/config/auto.conf`와 `include/generated/autoconf.h`를 검사한다. 설정 준비가
실패하면 빌드와 모듈 설치를 진행하지 않는다. 소스 트리 패치와 설정 변경은 점검을 위해
남을 수 있다. `STEALTHVM_KVM_BUILD=0`은 설정을
바꾸지 않고 [수동 빌드 절차](../patches/host-mmio/README.md#build-and-apply)를 안내한다.
사전 검사만으로 빌드나 적재 여부를 알 수 없다. 모듈 39를 사용하기 전에 일치하는
KVM 모듈을 적재했는지 확인한다.

호스트에 `/usr/bin/python3`(3.8 이상), Bash, `qemu.d`를 지원하는 libvirt가 필요하다.
QEMU 재빌드는 필요 없다.

신뢰할 수 있는 `stealthvm.conf`에 테스트 게스트와 실제 트랩 구간에 맞춰 설정한다.
다음 예는 128바이트 파일을 256바이트 구간에서 반복한다.

```bash
VM_NAME="qa-mmio"
HOST_MMIO_EMULATION=true
HOST_MMIO_EMULATION_INTERFACE_DIR=/run/stealthvm/mmio-emu
HOST_MMIO_EMULATION_HOOK_POLICY=fail-safe
HOST_MMIO_EMULATION_RESET=true
HOST_MMIO_EMULATION_RULES=(
    "gpa=0xfe000000 size=256 blob=fixtures/dev-id-128.bin blob_len=128 bar=0 flags=repeat,write-passthrough"
)
```

`blob`의 상대 경로 기준은 저장소 루트다. 규칙의 각 값에는 공백을 넣을 수 없다.
`sha256=`에 기대하는 64자리 해시를 추가하면 원본 파일도 대조한다. 설정은
셸에서 읽으므로 관리자만 변경할 수 있어야 한다. 저장소 루트에서 실행한다.

```bash
sudo bash modules/39-host-mmio-emulation.sh
```

| 설치 경로 | 모드 | 용도 |
|---|---|---|
| `/usr/local/sbin/stealthvm-mmio-applier` | 0755 | 독립 실행 가능한 Python 도구 |
| `/opt/stealthvm/mmio-applier-env` | 0600 | `VM_NAME`, `INTERFACE_DIR`, `POLICY` |
| `/etc/libvirt/hooks/qemu.d/90-stealthvm-mmio.sh` | 0755 | 도메인별 훅 |

설치 대상이 다른 관리자의 파일이면 덮어쓰지 않는다. 경로를 확인한 뒤 기존
설치 파일 세 개를 백업하고 변경한다. 설치나 게시가 실패하면 설치 파일을 복원한다.
제어 도구는 별도의 트랜잭션으로 스테이징을 관리한다. 게시 후 `check` 단계에서
실패하면 게시 파일과 설치 설정을 모두 점검하고 다시 실행한다.
기존 `/etc/libvirt/hooks/qemu`와 다른 `qemu.d` 파일은 건드리지 않는다.
첫 훅을 설치했다면 libvirtd 또는 virtqemud가 새 훅을 인식하는지 확인한다.
기본 인터페이스 디렉터리는 `/run` 아래에 있으므로 재부팅 뒤 VM 시작 전에 다시 게시한다.

## 5. 매니페스트와 소유권

기본 `/run/stealthvm/mmio-emu`에 `rule-<handle>.json`과 `manifest.json`을
0600으로 쓴다. 두 종류의 파일 모두 **blob 원문**을 포함한다. 진단용으로 공유하지 않는다.

* 제어 도구의 `apply`는 디렉터리의 `.lock`을 잡고 규칙 파일과 매니페스트를 한 묶음으로
  게시한다. 중단된 게시의 백업이 남으면 applier는 적용을 거부한다. 다음 제어 도구 실행이
  저널에 따라 복구한다.
* `manifest.json`의 `rules`가 적용 목록이다. `managed`는 모듈 39가 교체·삭제할 수 있는
  규칙 파일의 핸들이다. 기존 내용과 일치할 때만 그 파일을 관리한다. `HOST_MMIO_EMULATION_RESET=true`는
  모듈 규칙을 교체하며 별도 등록된 파일을 보존한다. `HOST_MMIO_EMULATION_RESET=false`는
  다른 규칙까지 매니페스트에 포함하므로 목록 전체를 확인한다.
* applier는 잠금 아래 경로·소유권·쓰기 권한·파일 종류, 버전 `stealthvm-mmio-emu-1`,
  디렉터리, 개수, 핸들 중복과 소유 목록을 확인한다. 각 항목과 개별 파일의 내용이 같아야 한다.
  숫자 범위, 정렬, 겹침, 플래그와 마스크, 소문자 `blob_hex`를 디코딩한 길이와 SHA-256도
  다시 검사한다. 한 건이 잘못되어도 VM에 접근하지 않는다.
* `register`로 개별 파일만 만든 경우에는 `manifest --out "$dir/manifest.json"`으로
  목록을 게시해야 한다. 이 명령은 디렉터리의 모든 규칙을 포함한다. 매니페스트 없이
  남은 개별 파일만 보고 자동 등록하지 않는다.

## 6. 도메인과 VM 확인

`--domain`은 `/run/libvirt/qemu/<이름>.pid`를 우선한다. 잘못된 pidfile이나 다른
이름의 프로세스는 거부한다. 파일이 없을 때만 `/proc`에서 사용자 세션을 제외하고
정확한 QEMU `-name`과 실행 파일이 일치하는 한 프로세스를 찾는다. 지원하는 실행 파일
이름은 `qemu-system-x86_64`, `qemu-kvm`, `kvm`이다. `--pid`는 운영자가 명시적으로
선택한 VMM용이며 도메인 이름으로 대상을 찾는 단계를 생략한다.

현재 프로세스의 PID와 `/proc/self`의 번호가 일치하는지 확인한다. 대상의 주 스레드,
PID 네임스페이스, 시작 시각, 단 하나의 `anon_inode:kvm-vm` fd도 확인한다.
vCPU fd와 통계 fd는 대상이 아니다. `virt/kvm/kvm_main.c`의 `kvm_vm_ioctl()`은
`kvm->mm != current->mm`이면 `EIO`를 반환한다. 다른 프로세스가 VM fd를 복제해도
VM을 만든 주소 공간이 달라서 호출할 수 없다.

기존 applier는 root 권한으로 QEMU 주 스레드를 `ptrace`로 잠시 정지하고 QEMU의
주소 공간에서 VM ioctl을 요청한다. 대상과 fd를 재확인하고 `KVM_CHECK_EXTENSION`과
핸들 0의 `GET` 결과로 fd와 패치 지원을 확인한다. 종료 시 임시 버퍼를 해제하고
레지스터와 신호 마스크를 복원한다. 호스트 보안 정책, 다른 디버거 또는 바쁜 주 스레드
때문에 실패할 수 있다. `--timeout`(기본 10초)은 잠금과 안전한 정지 지점 대기에
적용한다. 이미 시작한 호출 전체의 제한 시간은 아니다. 작업 중 applier를 강제 종료하면
QEMU가 손상될 수 있다. vCPU는 계속 실행하므로 변경 도중에는 중간 상태가 보일 수 있다.

## 7. 훅과 실패 정책

훅은 root 소유 0600 설정 파일을 한 번 읽고 값을 문자열로 처리한다. 이름이 정확히
일치할 때만 동작한다. 설정이 없거나 신뢰할 수 없으면 어떤 게스트도 선택하지 않는다.
표준 출력은 비워 앞선 훅의 XML을 보존한다. 데몬을 다시 호출하는 `virsh`를 사용하지 않는다.

| 이벤트 | 동작 | applier 실패 시 훅 종료 코드 |
|---|---|---|
| `started/begin` | `apply --domain=...` | 기본 `fail-safe`는 0, `fail-closed`는 1 |
| `reconnect/begin` | 같은 규칙을 다시 확인하고 차이만 적용 | 항상 0 |
| `release/end` | `cleanup`으로 종료한 프로세스 상태만 정리 | 항상 0 |
| 다른 이벤트 또는 다른 게스트 | 동작 없음 | 0 |

기본 정책은 QA 픽스처 오류가 VM 가용성에 미치는 영향을 줄인다. 필수 픽스처인 경우
`fail-closed`를 선택하면 시작 실패를 libvirt에 전달한다. 실행 중인 게스트의 재연결
실패는 VM 중단으로 이어질 수 있어 두 정책 모두 오류를 기록하고 성공으로 반환한다.
`/var/log/stealthvm/mmio-hook.log`(0600)에서 이벤트와 반환값을 확인한다. 적용 실패 후
남은 규칙이 없거나 이전 규칙 또는 일부만 남을 수 있다. 실제 적용 여부는 `status --verify`로 확인한다.

## 8. 상태, 복구와 운영 명령

`/run/stealthvm/mmio-applier`(0700)의 `vm-<PID>.json`(0600)에 부팅 ID, PID,
프로세스 시작 시각, 도메인, 커널 핸들, 규칙 정보와 SHA-256을 저장한다.
blob 원문은 상태와 로그에 남기지 않는다. 스테이징 핸들과 커널 핸들은 독립적이다.

상태 잠금 아래 부팅 ID와 프로세스가 같은지 확인하고 `GET`으로 실제 규칙을 대조한다.
동일한 규칙은 유지하고 없어진 규칙을 다시 등록한다. 변경 직전에 `interrupted=true`로
계획을 저장한다. 변경 후 읽어서 검증하고 상태 파일을 원자적으로 교체한다.
실패하면 가능한 범위에서 기존 규칙을 복원하고 다시 읽는다. 결과가 불확실하면
종료 코드 7을 반환한다. 확인 없이 성공으로 간주하지 않는다.

커널에 전체 핸들 목록을 요청하는 API가 없어 상태가 없거나 중단되면 초기 핸들과
마지막 기록 이후의 제한된 범위(각각 기본 256개), 알려진 핸들을 조회한다. 복구 중
기록이나 스테이징과 내용이 같고 `vfio_fd=-1`인 규칙은 기존 적용분으로 간주한다. 다른 등록자가
만든 동일한 규칙은 구별할 수 없다. 범위 밖에 남은 규칙은 발견하지 못할 수 있어
`EEXIST`가 나면 상태를 확인한다. `remove --all`은 검색된 다른 등록자의 규칙도
해제하므로 일반 정리에는 `remove`만 사용한다.

```bash
tool=/usr/local/sbin/stealthvm-mmio-applier
dir=/run/stealthvm/mmio-emu
"$tool" abi
sudo "$tool" --interface-dir "$dir" check
sudo "$tool" --interface-dir "$dir" apply --domain qa-mmio --dry-run
sudo "$tool" --interface-dir "$dir" apply --domain qa-mmio
sudo "$tool" --interface-dir "$dir" status --domain qa-mmio --json
sudo "$tool" --interface-dir "$dir" status --domain qa-mmio --verify
sudo "$tool" remove --domain qa-mmio
sudo "$tool" cleanup
```

`--domain qa-mmio` 대신 확인한 `--pid "$qemu_pid"`를 쓸 수 있다.
`--dry-run`과 일반 `status`는 기록을 기준으로 표시하며 QEMU를 정지하지 않는다.
`--state-dir`를 바꾸면 같은 VM의 모든 명령에 동일한 경로를 사용한다.

| 종료 코드 | 의미 |
|---|---|
| 0 | 완료 또는 변경할 사항 없음 |
| 1 | 파일·경로·검증·로컬 입출력 오류 |
| 2 | 인자 오류 |
| 3 | 대상 없음, 모호함, 종료, PID·VM fd 불일치 |
| 4 | 권한·연결·ioctl 거부 또는 변경 실패 후 복원 완료 |
| 5 | 지원하지 않는 아키텍처 또는 커널 인터페이스 |
| 6 | 잠금 또는 주 스레드 대기 시간 초과, 일시 중지 상태 |
| 7 | 결과 불확실, 복원 실패 또는 상태 저장 미완료 |
| 8 | `status`에서 불일치 또는 스테이징 오류 발견 |

비활성화하려면 `HOST_MMIO_EMULATION=false`로 바꾸고 모듈 39를 다시 실행한다.
모듈 08은 이때 커널 설정을 자동으로 바꾸지 않으며 활성 설정이 남아 있으면 빌드를 거부한다.
재빌드 전 소스 트리에서 `scripts/config --disable CONFIG_KVM_VFIO_MMIO_EMU`와
`make olddefconfig && make syncconfig`를 실행한다.
모듈 39는 설치한 파일과 관리하는 스테이징만 제거한다. 실행 중인 VM의 판독 동작은
유지한다. 바로 해제하려면 비활성화 전에 `remove`를 실행하거나 비활성화 후 저장소의
`sudo python3 -I scripts/host/mmio_emulation_applier.py remove --domain qa-mmio`를 사용한다.

## 9. 검증 범위

```bash
python3 tests/mmio_applier_test.py
bash tests/check-host-mmio-applier.sh
bash tests/check-host-mmio-staging.sh
STEALTHVM_PRISTINE_LINUX="$linux_tree" bash tests/check-kvm-source-tree.sh
STEALTHVM_PRISTINE_LINUX="$linux_tree" bash tests/check-host-mmio-emulation.sh
```

마지막 두 명령의 `linux_tree`는 원본 Linux 7.3.11 또는 7.3.11-arch1 소스 경로다.
소스 트리 검사는 복사본에 모듈 08의 전체 패치를 적용하고 재실행해 중복 적용이 없는지 확인한다.
마지막 검사는 모델, 제어 도구, UAPI 번호, 심볼 및 복사본의 `git apply --check -p1`을 검사한다.
원본 트리나 Git이 없으면 77로 끝나며 전체 통과로 간주하지 않는다.

오프라인 테스트는 합성 `/proc`, 모의 KVM, C로 컴파일한 UAPI, 일반 자식 프로세스의
신호·정지·복원, 임시 호스트의 설치와 훅을 확인한다. 실제 커널 빌드·부팅,
패치된 KVM의 ioctl, QEMU와 libvirt의 실제 생명주기, 게스트 MMIO와 VFIO 장치
동작은 이번 검증에서 실행하지 않았다. [별도 실기 테스트](../tests/live-host-mmio-applier.py)는
패치된 호스트에서 작은 VMM과 선택적 QEMU를 검사하며 libvirt 및 VFIO 검증은 별도로 필요하다.
