# 호스트 타이밍 도구와 TSC 기록

이 문서는 모듈 16(`16-timing-hardening.sh`)과 모듈 21(`21-preempt-timer-latency.sh`)이
필요로 하는 호스트 도구, `cpuid`/`msr-tools` 충돌, TSC 기록의 신선도 조건을 정리합니다.

## 모듈 16: AUR `cpuid`

모듈 16은 CPUID leaf 0x15/0x16과 ARAT 비트를 읽기 위해 `cpuid` 명령을 사용합니다.
Arch 계열에서는 AUR의 `cpuid` 패키지가 필요합니다(`sudo pacman -S cpuid`가 아니라
`yay -S --needed cpuid`).

```bash
yay -S --needed cpuid
command -v cpuid && cpuid --version
cpuid -1 -l 0x15 -r
```

공식 `extra/msr-tools`에도 `/usr/bin/cpuid`가 들어 있지만 이는 다른 도구이며 CPUID
0x15를 온전히 읽지 못합니다. 모듈 16의 `cpuid`를 이것으로 대체할 수 없습니다.
AUR `cpuid`와 `msr-tools`는 같은 `/usr/bin/cpuid` 파일을 소유하고 AUR 패키지가
`conflicts=('msr-tools')`를 선언하므로 평소처럼 함께 설치하면 충돌합니다.

`cpuid`가 없으면 모듈 16은 이 문서와 AUR 패키지 이름을 안내하고 exit 127로 중단합니다.

## 모듈 16 → 06: TSC 기록 신선도

모듈 16은 `/opt/stealthvm/tsc-env`에 현재 부팅 ID, 기록 시각, 설정 주파수/허용치,
host TSC를 기록합니다. 모듈 06은 이 기록을 다음 조건을 모두 만족할 때만 사용합니다.

- `TSC_BOOT_ID`가 현재 부팅 ID와 같음
- `TSC_RECORDED_AT`이 현재보다 과거이고 86400초(24시간) 이내
- `CPUID_TSC_FREQ`/`TSC_TOLERANCE_PPM`이 기록 당시 설정과 같음
- host TSC가 기록값과 허용 오차 안

조건이 맞지 않으면 06은 중단하지 않고 경고 후 XML에서 `frequency`만 생략합니다.
따라서 이미 `frequency`가 들어간 XML은 이후 재부팅이나 24시간 경과로 그 값이
사라지지 않습니다. 이 검사는 06을 다시 실행할 때만 적용됩니다.

TSC 기록을 갱신한 뒤 XML을 만들 때는 다음 래퍼를 사용합니다.

```bash
cd '/home/er/다운로드/StealthVM-feat-stealth-r23'
sudo bash scripts/refresh-tsc-and-generate-xml.sh
```

이 래퍼는 모듈 16을 먼저 실행하고 성공한 경우에만 모듈 06을 실행합니다.
직접 실행하려면 같은 순서를 `&&`로 연결합니다.

```bash
sudo bash modules/16-timing-hardening.sh &&
sudo bash modules/06-xml-generate.sh
```

저장된 도메인 정의까지 갱신하려면 별도로 `module 07-deploy.sh define`을 실행합니다.
이 명령은 finalize 리포트 검사를 통과해야 하며, 실행 중인 VM에 반영하려면 재시작이
필요합니다.

24시간 상한을 늘리거나 이전 부팅 기록을 허용하는 것은 이 신선도 검사를 약화시키므로
권장하지 않습니다. 별도의 설정 knob은 없습니다.

## 모듈 21: `cpuid`와 `msr-tools` 공존

모듈 21의 preflight는 `rdmsr`를 요구하고, `pt_verify_support()`는 IA32_VMX_PINBASED_CTLS
(MSR 0x481)을 읽어 VMX preemption timer 지원을 확인합니다. 모듈 21은 기본 비활성입니다.

공식 `msr-tools` 패키지를 설치하면 `/usr/bin/cpuid`가 AUR `cpuid`와 충돌합니다.
대신 다음 도우미로 **`rdmsr`/`wrmsr`만** `/usr/local/bin`에 설치합니다.

```bash
cd '/home/er/다운로드/StealthVM-feat-stealth-r23'
sudo bash scripts/install-msr-tools-rdmsr.sh
command -v rdmsr wrmsr
sudo rdmsr -p 0 -f 38:38 0x481   # 1이면 VMX preemption timer 지원
```

이 스크립트는 공식 `msr-tools` 패키지를 `pacman -Sw`로 내려받기만 하고, 패키지에서
`rdmsr`/`wrmsr`만 꺼내 `/usr/local/bin`에 설치합니다. `/usr/bin/cpuid`는 건드리지
않으며, `msr` 커널 모듈을 `/etc/modules-load.d/stealthvm-msr.conf`에 등록하고
가능하면 즉시 적재합니다.

직접 분리 설치하려면 같은 방식으로 패키지 파일에서 두 실행 파일만 추출해
`/usr/local/bin`에 복사하고 `msr` 모듈을 적재하면 됩니다. pacman 추적이 필요하면
`/usr/bin/cpuid`를 제외한 로컬 `msr-tools-nocpuid` 패키지를 만들어 설치하는 방법도
있지만, 자동 업데이트는 되지 않습니다.

모듈 21의 파서는 `rdmsr -c -u 0x481`이 아니라 `rdmsr -c 0x481`을 사용해
`VMX bit38`을 올바르게 읽습니다. 활성화 후에는
`STEALTHVM_PREEMPT_TIMER_ENABLE="1"`을 설정하고 모듈 21을 실행하십시오.
