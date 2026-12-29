# Intel SGX passthrough

`SGX_MODE="passthrough"`는 host의 Intel SGX와 virtual EPC(Enclave Page Cache)를 KVM guest에 노출한다. 기본값은 `off`이고 EPC를 할당하지 않는다.

SGX 에뮬레이션은 없다. host가 지원하지 않거나 지원 여부를 확인할 수 없으면 XML 생성과 배포가 중단된다.

> **검증 범위:** 소스 분석, libvirt XML 스키마, 모의 host 테스트로만 확인했다. SGX 하드웨어, libvirt, QEMU에서 실행한 적은 없다. 자세한 내용은 [검증 범위](#검증-범위)에 있다.

## 설정 절차

1. BIOS와 커널을 [host 요구사항](#host-요구사항)에 맞춘다.
2. QEMU 실행 계정이 `/dev/sgx_vepc`를 열 수 있게 한다([QEMU 계정 권한](#qemu-계정-권한)).
3. `stealthvm.conf`를 수정한다. 기본 프로파일(`adl-p`)과 기본 브랜드(i7-11800H)는 SGX가 없는 CPU이므로 함께 바꿔야 한다.

   ```bash
   STEALTHVM_PROFILE="icx-sp"   # icx-sp, spr-sp, off 중 host에 맞는 것
   CPUID_BRAND="Intel(R) Xeon(R) Platinum 8380 CPU @ 2.30GHz"   # 실제 host CPU
   SGX_MODE="passthrough"
   SGX_EPC_SIZE="64M"
   ```

4. 프로파일을 다시 쓰고 XML을 생성해 배포한다. `STEALTHVM_PROFILE`을 바꿨다면 profile-env를 읽는 다른 모듈(11, 24, 25, 28, 29)도 다시 실행한다.

   ```bash
   sudo bash modules/00-profile-env.sh
   sudo bash modules/06-xml-generate.sh
   sudo bash modules/07-deploy.sh all
   ```

5. [guest에서 확인](#guest에서-확인)한다.

## 설정값

| 키 | 기본값 | 허용값 | 의미 |
|---|---|---|---|
| `SGX_MODE` | `off` | `off`, `passthrough` | 아래 값은 모두 `passthrough`일 때만 쓴다 |
| `SGX_EPC_SIZE` | `64M` | 정수 + `K`, `M`, `G` | guest EPC 크기. 2 MiB 배수여야 한다. libvirt가 2 MiB로 올림하기 때문이다 |
| `SGX_EPC_PREALLOC` | `on` | `on` | libvirt가 sgx-epc를 항상 `prealloc=on`으로 만들어 `off`는 거부한다 |
| `SGX_EPC_NODE` | `0` | `0` | EPC를 붙일 guest NUMA 노드. 생성 도메인의 노드는 하나다 |
| `SGX_PROVISIONKEY` | `off` | `off`, `on` | guest enclave의 PROVISIONKEY 사용 허용 |
| `SGX_KERNEL_CONFIG` | 빈 값 | 파일 경로 | 커널 config를 자동으로 찾지 못할 때 지정 |

커널 config는 `/proc/config.gz`, `/boot/config-<release>`, `/lib/modules/<release>/config`, `/lib/modules/<release>/build/.config` 순서로 찾는다.

## host 요구사항

| 항목 | 요구 | 확인 방법 |
|---|---|---|
| CPU | SGX가 있는 Intel CPU | `/proc/cpuinfo`의 `sgx`, `vmx` 플래그 |
| BIOS | SGX는 "Enabled"("Software Enabled" 아님), VT-x 활성화 | `dmesg`에 `SGX disabled by BIOS`가 없음 |
| BIOS Launch Control | Linux guest에서 enclave를 쓰려면 잠금 해제 | `/proc/cpuinfo`의 `sgx_lc` 플래그 |
| 커널 | `CONFIG_X86_SGX=y`, `CONFIG_X86_SGX_KVM=y`, `nosgx` 부트 옵션 없음 | `grep X86_SGX /boot/config-$(uname -r)` |
| KVM | `kvm_intel.sgx=Y`(기본값). 적재할 때만 바꿀 수 있다 | `cat /sys/module/kvm_intel/parameters/sgx` |
| 장치 노드 | `/dev/sgx_vepc`, `/dev/sgx_provision` | `ls -l /dev/sgx_*` |
| EPC 용량 | 노드 하나의 EPC가 `SGX_EPC_SIZE` 이상 | `cat /sys/devices/system/node/node*/x86/sgx_total_bytes` |
| QEMU | 7.0.0 이상(프로젝트 기준 11.0.3) | `qemu-system-x86_64 --version` |
| libvirt | 9.5.0 이상 | `virsh --version` |

### QEMU 계정 권한

QEMU는 시작할 때 `/dev/sgx_vepc`를 열 수 있어야만 `memory-backend-epc`를 등록한다. libvirt는 QEMU 실행 계정으로 이를 검사하고 결과를 캐시한다. systemd의 udev 규칙은 이 노드를 그룹 `sgx`, 모드 `0660`으로 만든다. 따라서 계정이 그룹에 없으면 host가 정상이어도 libvirt는 SGX를 미지원으로 보고한다. 노드가 root 전용으로 만들어지는 배포판에서는 `SUBSYSTEM=="misc", KERNEL=="sgx_vepc", GROUP="sgx", MODE="0660"` 규칙을 먼저 추가한다.

```bash
sudo usermod -aG sgx libvirt-qemu      # Fedora/RHEL 계열은 qemu 계정
sudo systemctl stop libvirtd           # 분리형 데몬이면 virtqemud
sudo rm /var/cache/libvirt/qemu/capabilities/*.xml
sudo systemctl start libvirtd
virsh domcapabilities --virttype kvm --emulatorbin <도메인의 emulator 경로> | grep '<sgx'
```

`<sgx supported='yes'>`가 나와야 한다. 장치 권한이나 `kvm_intel.sgx`를 바꿔도 캐시는 자동으로 무효화되지 않으므로 직접 지운다.

AppArmor를 쓰는 host에서 libvirt가 11.3.0보다 낮으면 `virt-aa-helper`가 SGX 노드를 프로파일에 넣지 않는다. libvirt 10.0.0 기준으로 `/etc/apparmor.d/abstractions/libvirt-qemu.d/`에 다음 규칙을 추가한다.

```
/dev/sgx_vepc rw,
/dev/sgx_provision r,
```

## off 모드

`-cpu host`는 KVM이 지원하는 feature를 모두 켜며, SGX도 예외가 아니다. EPC 없이 두면 guest에는 SGX 비트(CPUID leaf 7)가 보이는데 EPC 섹션(leaf 0x12의 하위 리프 2)은 비어 있다. 이 상태를 막기 위해 host CPU에 `sgx` 플래그가 있으면 SGX만 숨긴다.

```xml
<feature policy='disable' name='sgx'/>
<feature policy='disable' name='sgxlc'/>
```

- QEMU의 feature 의존성에 따라 `sgx`를 끄면 leaf 0x12의 하위 기능도 함께 꺼진다. 다른 CPU feature는 바뀌지 않는다.
- libvirt 8.10.0 미만은 이 이름을 모르므로 `-global host-x86_64-cpu.sgx=off`와 `sgxlc=off`를 대신 쓴다.
- host CPU에 `sgx` 플래그가 없으면 아무것도 추가하지 않는다. 생성 XML은 이 기능이 없던 때와 바이트 단위로 같다.
- `FEATURE_CONTROL_INIT` 패치는 guest에 SGX가 보이면 MSR 0x3A를 잠그지 않는다. 이 설정은 기본 비활성이다. 활성 시 호스트가 복원한 값 0이 바뀔 수 있다.

## passthrough 모드

### 도메인 XML

16 GiB, 16 vCPU, 64 MiB EPC일 때 추가되는 요소다.

```xml
<maxMemory unit='KiB'>16842752</maxMemory>

<cpu mode='host-passthrough' ...>
  <feature policy='require' name='sgx'/>
  <feature policy='require' name='sgxlc'/>             <!-- host에 sgx_lc가 있을 때만 -->
  <feature policy='disable' name='sgx-provisionkey'/>  <!-- SGX_PROVISIONKEY=on이면 require -->
  <numa>
    <cell id='0' cpus='0-15' memory='16777216' unit='KiB'/>
  </numa>
</cpu>

<memory model='sgx-epc'>
  <target>
    <size unit='KiB'>65536</size>
    <node>0</node>
  </target>
</memory>
```

- `<maxMemory>`와 NUMA 셀은 libvirt가 메모리 장치에 요구한다. QEMU 자체는 EPC에 `-maxmem`이 필요 없다. EPC는 `<maxMemory>`에서 RAM을 뺀 여유분에 들어가야 하므로 값은 RAM + EPC다.
- 셀을 생략하면 libvirt가 RAM에서 EPC를 뺀 크기로 셀을 만들어 1 GiB hugepage 배수가 깨진다. 그래서 RAM 전체 크기로 직접 적는다.
- `slots`는 DIMM 전용이라 생략한다. libvirt 9.4.0까지는 필수 속성이어서 최소 버전이 9.5.0이다.
- 기존 템플릿의 `<serial type='none'/>`과 `<console type='none'/>`은 libvirt에 없는 형식이라 passthrough에서만 뺀다. [기본 모드의 기존 문제](#알려진-한계)를 참고한다.

### QEMU 인자

libvirt는 위 XML을 다음 인자로 바꾼다. libvirt 소스와 그 테스트 fixture(`sgx-epc.x86_64-7.0.0.args`)에서 도출한 것이며 실제로 실행해 얻은 출력이 아니다.

```
-machine pc-q35-8.2,...,sgx-epc.0.memdev=memepc0,sgx-epc.0.node=0
-cpu host,...,sgx=on,sgxlc=on,sgx-provisionkey=off
-m size=16777216k,maxmem=16842752k
-object {"qom-type":"memory-backend-epc","id":"memepc0","prealloc":true,"size":67108864}
-numa node,nodeid=0,cpus=0-15,memdev=ram-node0
```

QEMU 11.0.3 문서의 `-object memory-backend-epc,id=mem1,size=64M,prealloc=on -M sgx-epc.0.memdev=mem1,sgx-epc.0.node=0`과 같은 구성이다.

### `<qemu:commandline>`을 쓰지 않는 이유

문법만 보면 가능하다. QEMU는 여러 `-M`/`-machine`을 하나로 합치고, libvirt는 `<qemu:arg>`를 그대로 명령줄 끝에 붙인다. 하지만 libvirt가 SGX 도메인임을 알 수 없어 `/dev/sgx_vepc`를 device cgroup, mount namespace, 보안 드라이버(DAC, SELinux, AppArmor)에 열어 주지 않는다. 그러면 QEMU는 `memory-backend-epc` 형식 자체를 등록하지 못한다. 이를 피하려면 host 전체의 `qemu.conf`를 완화해야 하므로 libvirt 네이티브 장치를 쓴다. 기존 `<qemu:arg>`와 `<qemu:env>`는 그대로 유지된다.

## 검사

### host preflight

`stealthvm_sgx_host_preflight`(`lib/sgx-policy.sh`)가 실행한다. FAIL과 INCOMPLETE 모두 진행을 막는다.

| 신호 | 조건에 맞지 않을 때 | 확인할 수 없을 때 |
|---|---|---|
| cpuinfo 벤더가 GenuineIntel | FAIL | INCOMPLETE |
| cpuinfo의 `sgx`, `vmx` 플래그 | FAIL | INCOMPLETE |
| cpuinfo의 `sgx_lc` 플래그 | 경고 | INCOMPLETE |
| `kvm_intel` 적재 | INCOMPLETE | INCOMPLETE |
| `kvm_intel.sgx` 값 | FAIL(파라미터가 없을 때 포함) | INCOMPLETE |
| `/dev/sgx_vepc`, `/dev/sgx_provision` | FAIL | FAIL |
| 커널 config의 `CONFIG_X86_SGX_KVM=y` | FAIL | INCOMPLETE(아래 예외) |
| 가장 큰 노드의 EPC 용량 ≥ 요청 크기 | FAIL | 경고 |
| libvirt 9.5.0 이상 | FAIL | INCOMPLETE |

- **config 예외:** config 파일을 찾지 못해도 `kvm_intel.sgx=Y`이고 `/dev/sgx_vepc`가 있으면 통과한다. 둘 다 `CONFIG_X86_SGX_KVM=y`일 때만 빌드되는 코드가 만든다. `SGX_KERNEL_CONFIG`로 지정한 파일을 읽을 수 없으면 이 예외를 적용하지 않는다.
- **EPC 용량:** libvirt는 첫 번째 EPC 섹션 크기와 비교한다. 소켓마다 EPC 크기가 다르면 preflight를 통과해도 `virsh define`에서 거부될 수 있다.
- **테스트용 경로:** `STEALTHVM_SGX_SYSROOT`를 지정하면 `/proc`, `/sys`, `/dev`, `/boot`, `/lib`를 그 아래에서 읽는다. 결과가 실제 host 검증이 아니라는 경고가 나온다. 운영에서는 쓰지 않는다.

### 프로파일

guest에 선언한 CPU에 SGX가 있어야 한다. 값은 `templates/profile-corpus.sh`의 `profile_sgx()`가 정한다.

| 프로파일 | `STEALTHVM_PROFILE_SGX` | passthrough |
|---|---|---|
| `icx-sp`, `spr-sp` | `1` | 허용 |
| `off` | `host` | 허용(host를 따름) |
| `adl-p`, `rpl-s`, `skx-sp`, `clx-sp` | `0` | 거부 |
| AMD | 없음 | 거부 |

`CPUID_BRAND`가 11세대 이후 클라이언트 Core이면 거부한다. `CPUID_STRICT="false"`이면 경고만 한다.

### 실행 위치

| 모듈 | 검사 |
|---|---|
| 06 | 설정, 프로파일, host. 실패하면 기존 XML을 바꾸지 않는다 |
| 07 | XML과 `SGX_MODE`의 일치, host, `virsh domcapabilities`. `all`은 디스크와 TPM을 만들기 전에 검사한다 |
| 11 | 설정, 프로파일 |
| 29 | 설정, 프로파일, 이미 생성된 XML. 다른 모드로 만든 XML은 INCOMPLETE이고 `STEALTHVM_COHERENCE_STRICT=1`이면 실패한다 |

## Launch Control과 PROVISIONKEY

- **Launch Control:** QEMU는 host의 LC 설정을 바꾸지 않는다. BIOS가 LC를 잠근 host에서도 SGX VM은 만들 수 있지만 `sgxlc`를 노출할 수 없다. Linux guest 드라이버는 `sgx_lc`를 요구하므로 `/dev/sgx_enclave`가 생기지 않는다. preflight는 이 경우 경고만 한다.
- **guest 펌웨어:** QEMU는 fw_cfg `etc/msr_feature_control`에 SGX와 LC 비트를 넣고, OVMF가 이를 읽어 MSR 0x3A에 쓰고 잠근다. 이 처리가 없는 펌웨어에서는 guest dmesg에 `SGX disabled by BIOS`가 나온다.
- **PROVISIONKEY:** 플랫폼마다 고유한 키다. `-cpu host`는 이 비트도 자동으로 켜므로 기본값에서 명시적으로 끈다. 꺼져 있으면 KVM은 이 키를 요청하는 enclave의 ECREATE에 #GP를 주입한다. DCAP 원격 증명처럼 이 키가 필요한 VM에서만 `SGX_PROVISIONKEY="on"`으로 바꾼다.
- `on`으로 설정해도 QEMU가 `/dev/sgx_provision`을 열지 못하면 QEMU는 오류 없이 비트를 끈다. libvirt의 mount namespace를 껐다면 권한을 직접 줘야 한다. guest에서 확인한다.

## EPC 휘발성과 마이그레이션

- EPC 내용은 VM 종료, 재부팅, 저장/복원, 마이그레이션에서 사라진다. enclave는 다시 만들어야 한다.
- 봉인(sealing) 키와 증명 키는 물리 CPU에 묶여 있다. 다른 host로 옮기면 봉인한 데이터를 풀 수 없다.
- QEMU와 KVM은 SGX VM의 라이브 마이그레이션을 막지 않는다. guest 소프트웨어가 EPC 손실과 키 변경을 처리하지 못하면 마이그레이션하지 않는다.
- EPC는 hotplug할 수 없다. 크기를 바꾸려면 06과 07을 다시 실행하고 VM을 완전히 껐다 켠다.
- guest에 준 EPC는 host가 회수할 수 없다. 모든 SGX VM의 EPC 합계와 host enclave 사용량이 물리 EPC를 넘지 않게 한다. prealloc이므로 EPC가 부족하면 VM 시작이 실패한다.

## 보안 고려사항

- **식별:** PROVISIONKEY를 허용하면 guest가 물리 플랫폼을 안정적으로 식별할 수 있다. 같은 host의 VM들을 서로 연결할 수 있다는 뜻이다.
- **가시성:** host는 guest enclave의 메모리를 읽을 수 없다. enclave 안의 동작은 host 쪽 검사와 메모리 덤프로 확인할 수 없다.
- **자원 고갈:** 회수할 수 없는 EPC를 큰 VM 하나가 차지하면 host와 다른 VM의 enclave가 실행되지 않는다.
- **장치 권한:** `sgx` 그룹은 `/dev/sgx_vepc`뿐 아니라 host의 `/dev/sgx_enclave`에도 접근할 수 있다. QEMU 계정 외에는 추가하지 않는다.
- **부채널:** SGX 완화는 host의 microcode와 BIOS에 달려 있고 guest에서 고칠 수 없다. 증명 결과도 host의 패치 수준을 반영한다.

## guest에서 확인

Linux guest 커널에는 `CONFIG_X86_SGX=y`가 필요하다.

```bash
grep -ow -e sgx -e sgx_lc /proc/cpuinfo | sort -u
dmesg | grep -i sgx
ls -l /dev/sgx_enclave /dev/sgx_provision
cpuid -1 -l 0x12
```

| 확인 | 기대 결과 |
|---|---|
| CPU 플래그 | `sgx`. host에 있으면 `sgx_lc`도 나온다 |
| dmesg | `sgx: EPC section 0x...-0x...` 한 줄. 끝 - 시작 + 1이 `SGX_EPC_SIZE`와 같다 |
| `/dev/sgx_enclave` | `sgx_lc`가 있을 때 생긴다 |
| `/dev/sgx_provision` | `SGX_PROVISIONKEY="off"`여도 생긴다. 노드가 있다고 키를 쓸 수 있는 것은 아니다 |
| `cpuid` 하위 리프 1 | EAX 비트 4가 PROVISIONKEY 허용 여부 |
| `cpuid` 하위 리프 2 | EPC 주소와 크기 |

플래그와 장치만으로는 enclave 실행이 증명되지 않는다. Linux 소스의 `tools/testing/selftests/sgx`나 Intel SGX SDK 예제로 실제 enclave를 실행한다. Windows guest에서는 EPC가 ACPI 장치 `INT0E0C`로 나타난다.

host에서는 `/var/log/libvirt/qemu/<VM>.log`에서 실제 QEMU 인자를 확인할 수 있다.

`SGX_MODE="off"`에서는 guest의 `/proc/cpuinfo`에 `sgx`가 없어야 한다.

## 알려진 한계

- SGX를 에뮬레이션하지 않는다. SGX가 없거나 BIOS에서 꺼진 host에서는 `-cpu`로 강제해도 켤 수 없다.
- EPC 섹션은 하나이고 guest NUMA 노드 0에 붙는다. 어느 host 노드의 EPC를 쓸지는 지정하지 않는다.
- guest에서 보이는 구성이 달라진다. 노드 1개짜리 SRAT와 ACPI 장치 `INT0E0C`가 추가된다.
- define 후 `virsh dumpxml`의 `<memory>`는 RAM + EPC로 표시된다.
- **기본 모드의 기존 문제:** 템플릿의 `<serial type='none'/>`과 `<console type='none'/>`은 libvirt 스키마에 맞지 않고 파서도 거부하는 값이다. libvirt 소스대로라면 `SGX_MODE="off"`로 생성한 XML은 `virsh define`에서 거부된다. SGX 변경 이전부터 있던 문제이며, 기본 XML을 바꾸지 않는다는 요구에 따라 고치지 않았다. 해결하려면 `modules/06-xml-generate.sh` 템플릿에서 두 줄을 지운다.

## 검증 범위

`tests/check-sgx-passthrough.sh`는 실제 모듈을 모의 host에서 실행하고 `tests/sgx_passthrough_model.py`로 XML을 검사한다. SGX 하드웨어, libvirt, QEMU는 필요 없다.

```bash
bash tests/check-sgx-passthrough.sh
```

`xmllint`와 libvirt 스키마가 있으면 passthrough XML을 스키마로도 검증한다. 스키마 경로는 `STEALTHVM_LIBVIRT_RNG`로 바꿀 수 있다.

| 항목 | 방법 |
|---|---|
| 기본 모드 XML이 바뀌지 않음 | 변경 전 생성기와 바이트 비교 |
| 설정 오류, 미지원 host, 프로파일 충돌 차단 | 모의 `/proc`, `/sys`, `/dev` |
| passthrough XML 형식 | libvirt 9.5.0, 10.0.0, 12.10.0의 `domain.rng` |
| libvirt define 규칙과 QEMU 인자 | 소스를 옮긴 모델. libvirt의 sgx-epc fixture와 대조 |
| CPUID 노출 결과 | QEMU 소스를 옮긴 모델 |

실제 SGX host에서 확인해야 할 항목:

- preflight와 `virsh define --validate` 통과, VM 부팅
- guest의 EPC 인식과 enclave 실행
- LC가 잠긴 host, `SGX_PROVISIONKEY="on"`, 재부팅 후 enclave 재생성
- SGX host에서 off 모드로 만든 guest에 SGX가 보이지 않음

## 소스 근거

libvirt 줄 번호는 10.0.0 기준이다.

| 내용 | 위치 |
|---|---|
| EPC 문법, LC, 마이그레이션, 에뮬레이션 불가 | QEMU `docs/system/i386/sgx.rst` |
| `-cpu host`의 자동 활성화, SGX feature 의존성 | QEMU `target/i386/cpu.c:9563`, `:2003-2016` |
| CPUID leaf 0x12와 EPC 섹션 | QEMU `target/i386/cpu.c:8730-8785` |
| PROVISIONKEY와 `/dev/sgx_provision` | QEMU `target/i386/kvm/kvm.c:6425-6452` |
| `/dev/sgx_vepc`를 열 수 있을 때만 형식 등록 | QEMU `backends/hostmem-epc.c:68-76` |
| `-M`과 `-machine` 병합 | QEMU `system/vl.c:3405-3416` |
| fw_cfg `etc/msr_feature_control` | QEMU `hw/i386/fw_cfg.c:178-212` |
| ACPI EPC 장치, SRAT | QEMU `hw/i386/acpi-build.c:1228`, `:1461` |
| `kvm_intel.sgx`, `CONFIG_X86_SGX_KVM` | Linux `arch/x86/kvm/vmx/sgx.c:14-15`, `vmx.c:7880`, `:8479`, `arch/x86/kvm/Makefile:27` |
| BIOS, `nosgx`, LC 잠금 처리 | Linux `arch/x86/kernel/cpu/feat_ctl.c:103-212` |
| `/dev/sgx_enclave`의 `sgx_lc` 요구 | Linux `arch/x86/kernel/cpu/sgx/driver.c:153` |
| PROVISIONKEY 차단 | Linux `arch/x86/kvm/vmx/sgx.c:164-171`, `Documentation/virt/kvm/api.rst` 7.25 |
| guest EPC를 회수할 수 없음 | Linux `Documentation/arch/x86/sgx.rst` "Virtual EPC" |
| `<maxMemory>`와 NUMA 셀 요구 | libvirt `src/qemu/qemu_domain.c:9170` |
| `sgx-epc`의 QEMU 인자 | libvirt `src/qemu/qemu_command.c:3403`, `:6900-6910` |
| EPC 크기와 첫 섹션 비교 | libvirt `src/qemu/qemu_validate.c:5071` |
| SGX 노드의 cgroup, namespace, DAC 허용 | libvirt `src/qemu/qemu_cgroup.c:565`, `qemu_namespace.c:381`, `src/security/security_dac.c:2057` |
| `sgx-epc` 지원 버전, `slots` 생략 | libvirt `NEWS.rst` 8.10.0, 9.5.0 |
