# PV MSR enforcement 운영 점검표

hidden KVM PV 프로필에서 guest 의 `RDMSR 0x4b564d00`(`MSR_KVM_WALL_CLOCK_NEW`)은
**#GP** 여야 한다. 아래 속성이 빠져도 VM 은 오류 없이 기동하므로, 증상이 아니라
이 목록으로 확인한다.

## 유지할 것

- [ ] `<features>` 안에 `<kvm><hidden state='on'/></kvm>`
- [ ] `<qemu:commandline>` 안에 연속된 두 인자: `-global` 다음
      `host-x86_64-cpu.kvm-pv-enforce-cpuid=on` (`=true`, `=1` 등 다른 표기는 거부됨)
- [ ] `<cpu mode='host-passthrough' …>` — 다른 mode 에는 위 `-global` 이 적용되지 않는다
- [ ] raw `-cpu` 인자를 추가하지 않는다 — libvirt 의 `kvm=off` 가 사라진다
- [ ] host 의 `kvm` 모듈은 `ignore_msrs=0`
- [ ] `stealthvm.conf` 의 `KVM_PV_ENFORCE_CPUID` 는 `on` (끄는 옵션이 아니다)
- [ ] 위 속성을 XML 에서 직접 고치거나 지우지 않는다. `virsh edit`, virt-manager 도
      마찬가지다. 변경은 `stealthvm.conf` → 모듈 06 → 모듈 07 순서로 한다

## 빠졌을 때의 증상

| 빠진 것 | 증상 |
|---|---|
| `kvm-pv-enforce-cpuid=on` | `RDMSR 0x4b564d00` 이 #GP 대신 0 을 반환한다 |
| `<hidden state='on'/>` | KVM PV CPUID 가 guest 에 노출되고, 거기에 광고된 기능의 PV MSR 은 enforce 가 켜져 있어도 #GP 가 나지 않는다 |
| `ignore_msrs=0` | KVM 이 처리하지 않는 MSR 접근이 #GP 대신 0 을 반환한다 |

`<hidden>` 만 빠지면 `RDMSR 0x4b564d00` 은 그대로 #GP 일 수 있다(모듈 06 이
kvmclock 도 끄기 때문). RDMSR 만 보지 말고 CPUID 도 함께 확인한다.

## 확인 방법

`<VM>` 은 도메인 이름이다. 1, 2 는 저장소 루트에서 실행하며 종료코드 0 이면 통과,
1 이면 위반, 2 면 검증 불가다.

1. 생성된 파일

   ```bash
   bash -c '. lib/common.sh && stealthvm_pv_enforce_check_xml "$1"' _ /opt/stealthvm/<VM>.xml
   ```

2. libvirt 에 저장된 정의 (`virsh start` 가 실제로 쓰는 쪽)

   ```bash
   sudo virsh dumpxml --inactive <VM> > /tmp/<VM>-defined.xml
   bash -c '. lib/common.sh && stealthvm_pv_enforce_check_xml "$1"' _ /tmp/<VM>-defined.xml
   ```

3. 실행 중인 QEMU — `kvm=off` 가 든 `-cpu` 값과
   `host-x86_64-cpu.kvm-pv-enforce-cpuid=on` 이 모두 나와야 한다

   ```bash
   sudo cat "/proc/$(sudo cat /run/libvirt/qemu/<VM>.pid)/cmdline" | tr '\0' '\n' \
     | grep -nE 'kvm=off|kvm-pv-enforce-cpuid'
   ```

4. host — `N` 이어야 한다

   ```bash
   cat /sys/module/kvm/parameters/ignore_msrs
   ```

5. guest (Linux, msr-tools 와 cpuid 필요)

   ```bash
   sudo modprobe msr && sudo rdmsr 0x4b564d00   # 정상: "cannot read MSR" 오류. 0 이 나오면 회귀
   cpuid -1 -r -l 0x40000000                    # ebx=0x4b4d564b("KVMK") 가 보이면 hidden 이 빠진 것
   cpuid -1 -r -l 0x40000100                    # HV_POLICY=features 면 여기도 확인
   ```

## 가드가 막았을 때

모듈 06(생성), 07(`define`/`start` 직전), 29(정합성)가 같은 규칙으로 검사하고 위반
사유를 한 줄씩 출력한다. 규칙 전문은 `lib/common.sh` 의
`stealthvm_pv_enforce_check_xml` 위 주석에 있다. 건너뛰는 옵션은 없다.

- XML 파일이나 저장된 정의가 위반: 모듈 06 → `07-deploy.sh define` → `start`
- managed save 이미지가 위반: `sudo virsh managedsave-remove <VM>` 후 다시 시작한다.
  저장된 실행 상태는 사라진다
- "검증 불가": XML 을 읽을 수 없거나 동작하는 `python3` 가 없다
- 모듈 29 가 `INCOMPLETE`: 아직 XML 이 없다. 모듈 06 실행 후 29 를 다시 실행한다

## 가드가 보지 못하는 것

- 모듈 07 을 거치지 않는 `virsh define/start`, virt-manager, libvirt autostart
- 이미 실행 중인 VM (다음 시작 때 검사된다)
- host 의 `ignore_msrs` 값과 guest 의 실제 RDMSR 결과 — 위 3~5 로 직접 확인한다
