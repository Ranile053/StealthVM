# R23 — 게스트 APIC ID 토폴로지 모델 정합성 (CPUID 0x0B / 0x1F, 하이브리드 SKU, VM_THREADS)

> **검증 범위** · 모듈 06은 지정된 단일 연속 CPU 범위의 수량·온라인 상태·HOST_CPUS 중복을 검사한다.
> 렌더 시험은 BSP/AP의 INIT·SIPI, CPU별 시작·종료, 실패 후 정리나 재시작을 실행하지 않는다.
> 이 전이들의 순서와 결과를 기록한 게스트 증빙이 없으면 SMP 기동은 미검증으로 남긴다.
> Intel v12 PPTT의 코어 leaf 표시와 자식 관계는 모순되므로 기본값에서 BERT/PPTT를 함께 끈다.
> AMD v15는 Core까지만 만들며 v7은 MADT의 CPU별 방출 방식을 바꾸지 않는다.

StealthVM R23 후속 유지보수. host-passthrough QA 게스트의 "게스트가 보는" CPU
토폴로지(CPUID leaf 0x0B / 0x1F, per-core SMT, 하이브리드 P/E 구성)를 SKU
레지스트리 하나로 통일하고, preflight 검증과 도메인 XML 생성이 같은 판단을
쓰도록 맞춘다.

본 문서는 QEMU 11.0.3 소스의 경로:행을 근거로
설계 결정을 남긴다. 이 환경에는 libvirt/virsh/qemu-system-x86_64 가 없고 커널/
QEMU 빌드도 불가하므로, 아래 "검증" 절은 정적 분석 + 자체 렌더/스텁 하네스로
실제 실행한 것과, 실하드웨어/런타임에서 추가 확인이 필요한 것을 명확히 구분한다.

## 1. 문제 (코드 근거)

### 1.1 생성 XML 이 항상 `dies='1'` → CPUID 0x1F 미생성

`modules/06-xml-generate.sh` 의 `<topology>` 는 `dies='1'` 하드코딩이고
`clusters` 속성이 없다. QEMU 에서 leaf 0x1F 는 다음 경로로만 채워진다:

- `target/i386/cpu.h:2735-2739` — `x86_has_cpuid_0x1f(cpu)` =
  `cpu->force_cpuid_0x1f || x86_has_extended_topo(cpu->env.avail_cpu_topo)`.
- `include/hw/i386/topology.h:200-204` — `x86_has_extended_topo()`
  는 `CPU_TOPOLOGY_LEVEL_MODULE` 또는 `..._DIE` 비트가 있을 때만 true.
- `hw/i386/x86-common.c:283-289` — MODULE 비트는 `ms->smp.modules>1`,
  DIE 비트는 `ms->smp.dies>1` 일 때만 set.
- `target/i386/cpu.c:10329-10339` — 기본 토폴로지는 THREAD/CORE/
  SOCKET 비트만 set (`x86_cpu_init_default_topo`).
- `target/i386/cpu.c:8869-8876` — leaf 0x1F 는 `x86_has_cpuid_0x1f()`
  가 false 면 `*eax=*ebx=*ecx=*edx=0` 반환.
- `target/i386/kvm/kvm.c:1896-1900` — `x86_has_cpuid_0x1f()` 가
  false 면 KVM CPUID 엔트리 구성에서 0x1F 를 제거(`cpuid_i--`).

따라서 libvirt `<topology ... dies='1'>`(= `smp.dies=1`, `smp.modules=1`) 이면
확장 레벨 비트가 서지 않아 게스트 CPUID 0x1F 는 전부 0 이다. libvirt `<topology>`
의 선택 속성 `dies`(6.1+), `clusters`(10.1+)가 각각 QEMU `smp.dies`, `smp.modules`
(module/cluster 레벨)에 대응한다.

### 1.2 `validate_topology()` 의 검증 공백 (R23 이전)

- `expected = sockets*cores*threads` 가 `VM_VCPUS` 와 같은지만 검사.
- 브랜드 테이블이 `brand → 물리 코어 수` 만 매핑하고 `brand_cores != sockets*cores`
  만 비교 → **per-core 스레드 수 검사 없음, 하이브리드 모델 없음**.
- 부분 문자열(`case *"i9-12900"*`) 매칭이라 `i9-12900K/KF` 를 16c/32t 로 오분류
  (실제 8P+8E=16c/24t), `i7-14700K` 를 16c/32t 그룹(실제 8P+12E=20c/28t)으로,
  `i5-9600`/`i7-9700`(무-HT)을 12t/16t 그룹으로 잘못 분류.

## 2. 설계 결정

### 2.1 0x1F 를 `dies`/`clusters` 가 아니라 `x-force-cpuid-0x1f` 로 연다

`dies='2'`/`clusters='2'` 를 leaf 트리거용으로 넣으면 실제 하드웨어에 없는
die/cluster 계층을 게스트에 보고하게 되어 APIC ID 비트 레이아웃·ACPI PPTT·
토폴로지 프로파일이 왜곡된다. 대신 업스트림 프로퍼티를 쓴다:

- `target/i386/cpu.c:10680` —
  `DEFINE_PROP_BOOL("x-force-cpuid-0x1f", X86CPU, force_cpuid_0x1f, false)`.
- `target/i386/cpu.c:418-473` `encode_topo_cpuid1f()` — `avail_cpu_topo`
  비트맵을 순회해 SMT/CORE/… 레벨을 인코딩하고 SOCKET 에서 INVALID(전 필드 0)로
  종료. THREAD/CORE/SOCKET 비트만 있어도 force 가 켜지면 0x0B 와 동일한 SMT/CORE
  계층을 그대로 인코딩한다.
- `target/i386/cpu.c:9669-9672` — force 가 켜져 있고 Intel(또는
  `!vendor_cpuid_only`)이면 `cpuid_min_level` 을 0x1F 로 올려 게스트 최대 basic
  leaf 가 0x1F 를 포함하게 한다.
- `target/i386/kvm/kvm.c:1902-1919` — 0x1F 엔트리는 `!(ecx&0xff00)`
  (INVALID 레벨)까지 stateful subleaf 로 방출.

적용 방식은 이미 쓰고 있는 `-global host-x86_64-cpu.<prop>=<val>` 패턴(기존
`kvm-pv-enforce-cpuid=on`, `enforce=on`, `model-id=...` 과 동일)으로 단일
host-passthrough CPU 객체에:

```
<qemu:arg value='-global'/>
<qemu:arg value='host-x86_64-cpu.x-force-cpuid-0x1f=on'/>
```

`-cpu` 를 새로 추가하지 않으므로 `tests/check-cpu-single.sh` 의 "정확히 하나의
libvirt CPU 객체" 계약을 유지한다. `<topology dies='1'>` 은 그대로 둔다(= QEMU
기본 1 die, 가짜 계층 없음).

### 2.2 SKU 레지스트리 — 단일 진실 원천 (`lib/sku-topology.sh`)

module 06(XML 생성)과 module 11(preflight)이 같은 표를 쓰도록 `lib/sku-topology.sh`
하나를 양쪽에서 source 한다(표 복제 금지). 레코드 스키마:

| 필드 | 의미 |
|------|------|
| `vendor` | `intel` \| `amd` |
| `total_cores` | 물리 코어 수 (p_cores + e_cores) |
| `total_threads` | 논리 CPU 수 |
| `p_cores` / `e_cores` | Performance / Efficiency 코어 수 (비하이브리드는 e=0) |
| `p_threads` / `e_threads` | P/E 코어당 스레드 (비하이브리드는 코어당 스레드, e_threads=0) |
| `hybrid` | 1 = P+E 혼합 SMT, 0 = 대칭 |
| `cpuid_1f` | 1 = 실제 HW 가 CPUID 0x1F 확장 토폴로지 열거, 0 = 미열거 |

불변식(정합성 테스트로 고정): `p_cores+e_cores==total_cores`;
`hybrid==1 ⇒ total_threads==p_cores*p_threads+e_cores*e_threads`(p_threads=2,
e_threads=1); `hybrid==0 ⇒ total_threads==total_cores*p_threads`(e_cores=0).

브랜드 문자열 → SKU 토큰 추출은 정규식으로 하고(Intel `i[3579]-[0-9]{3,5}[A-Za-z]{0,3}`,
AMD `Ryzen [3579] [0-9]{3,4}[A-Za-z0-9]{0,3}`), **정확 토큰** 으로 레지스트리를
조회한다. 부분 문자열 매칭을 쓰지 않으므로 `i5-12600`≠`i5-12600K`,
`i9-12900`≠(16c/32t 오분류), `i7-14700K`≠`i7-13700K` 가 보장된다.

### 2.3 확정 SKU 표 (구성 / 스레드 / 0x1F capable)

아래는 주요 SKU 그룹 요약이다. 접미사 변형 전체(148키)와 SKU별 근거는
`lib/sku-topology.sh` 레지스트리와 2.6절의 독립 감사 결과를 참조하라.

| SKU (토큰/변형) | vendor | 물리 c | 논리 t | 구성 | hybrid | 0x1F |
|---|---|---|---|---|---|---|
| i3-10100, i3-10300 | intel | 4 | 8 | 4×2 | - | no |
| i3-12100 | intel | 4 | 8 | 4×2 (ADL-S) | - | **yes** |
| i5-10400(F)/10500/11400(F)/11500/11600(K/KF) | intel | 6 | 12 | 6×2 | - | no |
| i5-12600 (non-K) | intel | 6 | 12 | 6P×2 (ADL-S) | - | **yes** |
| i5-9600(K) | intel | 6 | 6 | 6×1 (무-HT) | - | no |
| i7-9700(K/F) | intel | 8 | 8 | 8×1 (무-HT) | - | no |
| i7-10700(K/KF)/11700(K/KF)/11800H, i9-9900(K/KF)/11900(K/KF) | intel | 8 | 16 | 8×2 | - | no |
| i5-12600K/KF | intel | 10 | 16 | 6P+4E | yes | **yes** |
| i7-12700/F/K/KF | intel | 12 | 20 | 8P+4E | yes | **yes** |
| i5-13600K/KF, i5-14600K/KF | intel | 14 | 20 | 6P+8E | yes | **yes** |
| i7-13700K/KF | intel | 16 | 24 | 8P+8E | yes | **yes** |
| i9-12900/K/KF | intel | 16 | 24 | 8P+8E | yes | **yes** |
| i7-14700K/KF | intel | 20 | 28 | 8P+12E | yes | **yes** |
| i9-13900K/KF, i9-14900K/KF | intel | 24 | 32 | 8P+16E | yes | **yes** |
| Ryzen 5 5600X/7600X | amd | 6 | 12 | 6×2 (SMT2) | - | no |
| Ryzen 7 5700X/5800X/7700X | amd | 8 | 16 | 8×2 | - | no |
| Ryzen 9 5900X/7900X | amd | 12 | 24 | 12×2 | - | no |
| Ryzen 9 5950X/7950X | amd | 16 | 32 | 16×2 | - | no |

**0x1F capable 판단 근거**: Intel Alder Lake(12세대) 이후 클라이언트는 실제
하드웨어에서 CPUID 0x1F(V2 확장 토폴로지)를 열거한다 — 하이브리드 SKU 뿐 아니라
P-only ADL(i3-12100, i5-12600 non-K)도 ADL 다이로 0x1F 를 보고하므로 `yes`.
11세대(Rocket Lake/Tiger Lake) 이하 Intel 은 0x1F 를 열거하지 않고 0x0B 만
쓰므로 `no`. AMD Zen3/Zen4 는 0x1F 를 쓰지 않으므로 전부 `no`(기존 topoext
fragment 경로 유지). 실기 CPUID 덤프(InstLatx64)로 확인한 최대 기본 leaf 는
Intel 9/10세대 `0x16`, 11세대 `0x1B`, 12~14세대 `0x20`; AMD Zen3/Zen4 `0x10`
이다. Zen4 는 `0x8000001E` 외에 `0x80000026` 도 열거한다. 불확실 시 보수적으로 `no`.

### 2.6 독립 레지스트리 감사 (Opus 5.6, 2026-12-28)

통합 구현과 별도로, 레지스트리 `lib/sku-topology.sh` 만으로 구성한 중립
워크스페이스에서 Opus 5.6 이 SKU 데이터 팩트체크·순수 함수 검토·단위 테스트를
독립 수행했다(감사 보고서: `.claude-runs/apic-topology-r23-20261228-0409/review56/report.md`).

- **수치 오류 없음**: 기존 18행 61키의 코어·스레드·P/E·`1f` 값은 공개 사양과 모두
  일치했다.
- **변형 87키 추가(61→148키)**: Intel `F/KF/KS/T/E/TE`, Ryzen 숫자만 있는 모델과
  `X3D/XT/G` 계열. `Ryzen 9 5900XT` 는 16c/32t 라서 5900X 가 아니라 5950X 행에
  등재했다. 같은 번호라도 구성이 다른 변형(`i3-10100Y` 2c/4t, `i5-10400H` 4c/8t,
  `i5-12600H` 4P+8E, `i7-12700H` 6P+8E, `i9-12900H` 6P+8E)은 묶지 않았고, 모바일
  변형은 `i7-11800H` 외에는 등재하지 않았다.
- **동작 변화**: 새로 등재된 12~14세대 SKU 35개(`i7-13700`, `i7-14700`,
  `i9-12900F` 등)는 `auto` 판정이 `off`→`on` 으로 바뀐다. 미등재 AMD 브랜드에
  `force`/`on` 을 주면 선언 벤더가 비어 있거나 `GenuineIntel` 이어도 rc3 으로
  거부한다.
- **함수 결함 5건 수정**(공개 함수 이름·출력 형식·rc 계약 불변):
  1. `sku_extract_token`: 대문자 브랜드(`INTEL(R) CORE(TM) I7-11800H`) 추출 실패 수정.
  2. `sku_extract_token`: 토큰 중간 절단 수정(`i7-117000`→`i7-11700` 오조회, `i7-1185G7`→`i7-1185G`). 양끝 영숫자 경계 검사 + 접미사 숫자 허용.
  3. `sku_normalize_token`: 터키어 `tr_TR` 로캘에서 `i` 가 `İ` 로 변환되어 Intel 조회가 전부 실패하던 문제 수정.
  4. `sku_topo_field`: 호출자 `IFS` 에 따라 잘못된 값을 반환하던 문제 수정(함수 내 `IFS` 고정).
  5. `sku_cpuid_1f_decision`: 미등재 AMD 브랜드에 벤더 미지정 `force` 시 `on` 을 반환하던 문제 수정(브랜드 문자열로 AMD 판정).
- **독립 테스트**: `tests/check-sku-topology-registry.sh` — 787 checks. 감사 전
  라이브러리에서는 112건 실패함을 확인해 회귀 검출력을 검증했다.

### 2.4 preflight 검증 강화 (`validate_topology`, `validate_cpuid_1f`)

- **숫자 검증**: `VM_SOCKETS/CORES/THREADS/VCPUS` 를 산술 전에 `^[0-9]+$` + `>0`
  으로 검사하고, 위반 시 offending 변수명을 담아 die. 빈 값/공백/0/음수/`1+1`
  거부. (빈 값을 잡기 위해 읽을 때 `${VAR-기본}` 사용 — `:-` 는 빈 값을 기본값으로
  가려버리므로 쓰지 않는다.)
- **구조적**: `VM_VCPUS == sockets*cores*threads` 불일치는 항상 die(<topology>↔
  <vcpu> 모순).
- **대칭 SKU**: `VM_THREADS == per-core SMT`, `sockets*cores == total_cores`.
  불일치 시 `CPUID_STRICT=true` → die, `false` → 경고 후 계속(기대값 vs 설정값과
  수정할 변수를 메시지에 명시).
- **하이브리드 SKU**: 기대 논리 CPU = `sockets*(p_cores*p_threads+e_cores*e_threads)`.
  아래 2.5 의 이유로 `CPUID_STRICT=true` 에서 fail-closed(die), `false` 는 구체
  수치 경고 후 계속.
- **미등재 브랜드**: 기존 계약대로 warn 후 skip(return 0).
- **CPUID_1F_MODE**: `auto|force|on|off|no` 검증(잘못된 값 fail-closed), force/on
  을 AMD(선언 벤더 또는 AMD SKU)에 적용하면 거부(die). module 06/11 이 동일한
  `sku_cpuid_1f_decision()` 을 호출한다.

### 2.5 하이브리드 한계와 fail-closed 근거

libvirt `<topology sockets=S cores=C threads=T>` 와 QEMU `-smp` 는 **모든 코어에
동일한 T**(per-core 스레드)를 적용한다. 하이브리드(P=2T, E=1T)는 코어별 SMT 폭이
다르므로 대칭 토폴로지 한 벌로는 (혼합 SMT) 와 (물리 코어 수) 를 동시에 표현할 수
없다. 예: i5-12600K(6P+4E=10c, 논리 16):

| 대칭 설정 | 논리 CPU | 물리 코어 | 문제 |
|---|---|---|---|
| cores=10, threads=2 | 20 | 10 | 논리 20 ≠ 16 (과다 보고) |
| cores=8, threads=2 | 16 | 8 | 물리 8 ≠ 10 |
| cores=16, threads=1 | 16 | 16 | 물리 16 ≠ 10 |
| cores=10, threads=1 | 10 | 10 | 논리 10 ≠ 16 |

stock QEMU/libvirt(패치 없이)에는 per-core-type 스레드 수를 APIC ID 토폴로지
(0x0B/0x1F)에 방출하는 경로가 없다(`encode_topo_cpuid1f()` 는 `topo_info` 의
단일 `threads_per_core` 만 쓴다 — `target/i386/cpu.c:418-473`,
`include/hw/i386/topology.h:216-219`). 따라서 진짜 비대칭 하이브리드 토폴로지를
정확히 재현할 수 없음을 확인했고, 여기서 컴파일 검증 불가한 QEMU/KVM 패치를 새로
쓰지 않는다. 결론: 하이브리드 SKU + 현재 대칭 XML 경로 조합은
`CPUID_STRICT=true` 에서 **fail-closed** 로 차단하고, 메시지에 SKU 구성(P/E/
스레드), 기대 논리 CPU, 대칭 설정 시 보고 수, 해결책(대칭 SKU 사용 / 지원 전까지
보류 / strict=false 감수)을 담는다.

## 3. 변경 파일

- `lib/sku-topology.sh` (신규) — SKU 레지스트리 + 토큰 추출/조회 + 0x1F 판단.
- `modules/11-cpuid-hardening.sh` — 레지스트리 source; `_require_pos_int`,
  재작성된 `validate_topology`, 신규 `validate_cpuid_1f`; summary/주석 갱신.
- `modules/06-xml-generate.sh` — 레지스트리 source; preflight 후 `cpuid_1f_cmdline`
  계산; XMLEOF heredoc 에 `${cpuid_1f_cmdline}` 주입; `<topology>` 주석.
- `stealthvm.conf.example` — VM_* 주석, SKU 표(270행 부근), `CPUID_STRICT` 설명,
  신규 `CPUID_1F_MODE`.
- `tests/check-apic-topology-model.sh` (신규) — WP4 회귀 테스트.
- `tests/check-sku-topology-registry.sh` (신규, 독립 감사) — 레지스트리 불변식·
  SKU별 조회 결과·오매칭 방지·0x1F 모드 계약 787 checks.

## 4. 검증 매트릭스 (실제 실행)

`tests/check-apic-topology-model.sh` (76 checks, rc 0). root/libvirt/qemu 불필요.
`tests/check-sku-topology-registry.sh` (787 checks, rc 0) — 독립 감사 테스트.

1. 대칭 정상(rc0): i7-11800H 1×8×2=16, i5-10400 1×6×2=12, i7-9700 1×8×1=8,
   i5-9600 1×6×1=6, i3-12100 1×4×2=8, Ryzen 9 7950X 1×16×2=32.
2. VM_THREADS 불일치: i7-11800H threads=1 → strict die / non-strict warn rc0;
   i7-9700 threads=2 → die; i5-10400 threads=1 → die.
3. 물리코어/하이브리드: i7-11800H cores=6 → die; 12600K {10×2=20, 8×2=16,
   16×1=16, 10×1=10} 모두 strict die; 13900K 24×2=48 → die; 12600K non-strict
   → warn rc0.
4. SKU 구분: i9-12900K → 16c/24t 하이브리드 die(메시지 기대 논리 CPU=24, 32 아님);
   i7-14700K → 20c/28t; i7-13700K → 16c/24t; i5-12600(non-K) → 6c/12t 대칭 rc0.
5. 숫자 검증: abc/0/빈 값/`1+1`/`-1`/공백 → 변수명 담아 die.
6. 미등재 브랜드 → warn rc0.
6b. CPUID_1F_MODE: bogus → die; force+AMD → die; auto+12600K → ON;
   auto+11800H → OFF; force+11800H → ON+override 경고; off+12600K → OFF.
7. XML 렌더(모듈 06 XMLEOF heredoc 추출 + 실제 lib 사용): auto-noncap/off-capable/
   auto-amd → x-force 부재, auto-capable/force-noncap → x-force 1회,
   모든 경우 raw `-cpu` 0·정확히 하나의 `<cpu>`·`<topology dies='1'>` 유지·
   clusters/dies>1 없음·topology 곱==VM_VCPUS. invalid mode → fail-closed(무 XML).
   Python `xml.etree.ElementTree` 로 qemu:arg 쌍/`-global` 페어링/x-force 유무
   교차검증(python3 3.15 사용 가능 환경에서 통과; 미설치 시 grep 검증으로 대체,
   self-skip 없음).
8. 레지스트리 정합성: 전 SKU 불변식(p+e==tc, hybrid/비하이브리드 스레드 식) 통과.

### 기존 테스트 회귀 (실제 실행, 변경 전/후)

- `bash -n` 전체 추적 셸: 변경 전/후 모두 rc0.
- `tests/check-cpu-single.sh`: 전/후 rc0 (기본 brand=i7-11800H/auto → 0x1F off →
  commandline EXPECTED 바이트 동일; `${cpuid_1f_cmdline}` 빈 값은 blank-line
  strip 으로 흡수).
- `tests/check-hv-policy-preflight.sh`: 전/후 rc0 (47 checks; show_summary 에
  추가한 `CPUID 0x1F mode` 줄은 순수 파라미터 확장이라 추출-실행 테스트에 안전).
- `tests/check-shell-safety.sh`: 전/후 rc0 (신규 lib/test 포함 전수 스캔).
- `tests/conf-example-lint.sh`, `tests/check-stealthvm-env-collisions.sh`: 전/후 rc0.

### 변경과 무관한 baseline 실패 (환경 제약, 전/후 동일)

- `anchor-helper-abi-test.sh` rc1 — root 필요(또는 `--no-root`).
- `check-anchor-migration-cohesion.sh` — 실 저장소에서는 rc0. README 가 제외된
  중립화 워크스페이스에서만 rc2 였다.
- `check-kvm-cpuid16-forward.sh` / `check-kvm-struct-anchor-apply.sh` /
  `check-qemu-apply-order.sh` / `check-qemu-patch-pristine-symbols.sh` rc77 —
  빌드된 커널/QEMU 트리 전제(prerequisite unavailable). 전부 CPU 토폴로지와 무관.

## 5. 하드웨어/런타임에서 추가 확인이 필요한 항목 (미실행)

이 환경에는 libvirt/virsh/qemu-system-x86_64 와 KVM 이 없어 **런타임 검증은
수행하지 못했다**. 다음은 실하드웨어에서 확인할 것:

1. 실제 libvirt 로 생성 XML 을 `virsh define` → `virsh start` 하여 수용되는지,
   그리고 QEMU argv 최종본에 `-global host-x86_64-cpu.x-force-cpuid-0x1f=on` 이
   정확히 한 번 들어가는지(`-cpu` 는 libvirt 가 만든 하나만).
2. 0x1F-capable SKU(예: i5-12600K 또는 ADL 호스트) 게스트에서 `cpuid -1 -l 0x1f`
   / `cpuid -1 -l 0xb` 덤프를 떠서, 0x1F 가 0x0B 와 동일한 SMT/CORE 계층을 보고
   하고 INVALID 레벨에서 종료하는지, 0x1F off(auto/11세대) 에서는 leaf 0x1F 가
   전부 0 인지.
3. `dies='1'` 유지로 게스트 APIC ID 비트 레이아웃·ACPI PPTT 가 왜곡되지 않는지.
4. 하이브리드 SKU 를 실제로 정확히 방출하려면 별도의 비대칭 토폴로지 방출 경로
   (upstream 미지원)가 필요 — 현재는 fail-closed 가 맞는지 호스트에서 재확인.

---

# R23 — guest APIC-ID 토폴로지와 하이브리드 P+E 실현 가능성

이 문서는 StealthVM 의 SKU 토폴로지 모델(`lib/sku-topology.sh`)과 preflight/XML 경로
(`modules/11-cpuid-hardening.sh`, `modules/06-xml-generate.sh`)가 왜 하이브리드
Intel SKU(P 코어 SMT2 + E 코어 SMT1)를 **fail-closed** 로 거부하는지, 그 판단의
QEMU 소스 근거와 운영자를 위한 안전한 대안을 기록한다.

평가 대상 스택: QEMU **11.0.3** (읽기 전용 소스
`upstream/qemu-11.0.3`) + libvirt `<cpu>`/`<topology>` 대칭 모델 + host-passthrough.

## 결론: stock QEMU 11.0.3 / libvirt 로는 충실히 표현 불가 (NOT SOLVABLE)

코어별 SMT 폭이 다른 하이브리드 토폴로지를 guest 에 **일관되게**(CPUID
0x0B/0x1F 열거 + 0x1A core-type + 물리 코어 수 + brand string 이 서로 모순 없이)
노출하는 경로가 QEMU 11.0.3 에는 존재하지 않는다. 부분적으로도 "충실한 일부"를
만들 수 없다 — 억지로 0x1F 를 켜면 대칭 열거가 하이브리드 brand 와 어긋나
오히려 자기모순 신호가 된다. 따라서 **가짜로 만들지 않고** 기존 fail-closed 를
유지하며, 진단/테스트/문서만 강화한다.

## QEMU 11.0.3 소스 근거 (file:line, 읽기 전용)

1. **토폴로지는 단일 대칭곱 — 스칼라 `threads_per_core` 하나**
   `hw/i386/x86.c:42-57` `init_topo_info()`:
   ```c
   topo_info->dies_per_pkg    = ms->smp.dies;
   topo_info->modules_per_die = ms->smp.modules;
   topo_info->cores_per_module= ms->smp.cores;
   topo_info->threads_per_core= ms->smp.threads;   // ← 스칼라 1개, 머신 전역
   ```
   모든 vCPU 가 `x86_cpu_pre_plug()`(`hw/i386/x86-common.c:281`)에서 동일한
   `x86ms`(= `-smp`)로 이 함수를 호출한다. 코어마다 다른 SMT 폭을 담을 필드가 없다.
   `include/hw/i386/topology.h:58-62` 의 `X86CPUTopoInfo` 자체가
   `{dies_per_pkg, modules_per_die, cores_per_module, threads_per_core}` 스칼라뿐이다.

2. **-smp 파서가 비대칭을 거부**
   `hw/core/machine-smp.c:210-236`:
   `total_cpus = drawers*books*sockets*dies*clusters*modules*cores*threads` 이고
   `total_cpus != maxcpus` 이면 "product of the hierarchy must match maxcpus" 로
   하드 에러. 즉 "6코어 2스레드 + 4코어 1스레드" 같은 혼합을 애초에 입력할 수 없다.

3. **CPUID 0x1F 가 그 스칼라를 전 vCPU 에 동일 방출**
   `target/i386/cpu.c:378-396` `num_threads_by_topo_level()` 는 CORE 레벨에서
   `topo_info->threads_per_core` 를 반환하고, `encode_topo_cpuid1f()`
   (`cpu.c:418-473`)가 이를 EBX 에 넣는다. per-vCPU 로 바뀌는 값은
   `*edx = cpu->apic_id`(`cpu.c:470`) 뿐이다.

4. **CPUID 0x0B 도 동일**
   `target/i386/cpu.c:8662-8691`: SMT 서브리프에서 `*ebx = topo_info->threads_per_core`,
   per-vCPU 는 `*edx = cpu->apic_id` 뿐.

5. **APIC-ID 비트 레이아웃이 그 스칼라에서 파생**
   `include/hw/i386/topology.h:76-78` `apicid_smt_width()` =
   `bitwidth(threads_per_core)`. 모든 논리 CPU 의 SMT 필드 폭이 동일하다.

6. **CPUID 0x1A(Hybrid Information) 미구현**
   `target/i386/cpu.c` 의 leaf switch 는 `case 0x1F:`(`cpu.c:8869`) 다음이
   `case 0x24:`(`cpu.c:8878`)로, **`case 0x1A` 가 없다**. 처리되지 않는 leaf 는
   `default: /* reserved values: zero */`(`cpu.c:9170-9176`)로 0,0,0,0 을 반환한다.
   즉 하이브리드 OS 가 코어 타입(P/E)을 읽으려 0x1A 를 조회해도 0 만 돌아온다.

7. **Hybrid 기능 비트(CPUID.7.0.EDX[15]) 이름 미정의**
   `target/i386/cpu.c:1219-1230` `FEAT_7_0_EDX.feat_names` 배열에서 `feat_names[15]`
   (= CPUID.7.0.EDX[15] Hybrid 비트) 자리가 `NULL`.
   따라서 libvirt `<feature name='hybrid'>` 나 `-cpu +hybrid` 로 제어할 수 없다.

8. **x-force-cpuid-0x1f 는 bool 토글일 뿐**
   `target/i386/cpu.c:10680` `DEFINE_PROP_BOOL("x-force-cpuid-0x1f", ...)`,
   `cpu.h:2735-2739` `x86_has_cpuid_0x1f()`. 이는 leaf 0x1F "방출 여부"만 바꾸며
   내용은 여전히 `encode_topo_cpuid1f()` 의 대칭 열거다. `cpu.c:9663-9672` 도
   `cpuid_min_level` 만 0x1F 로 올릴 뿐 SMT 폭을 바꾸지 않는다.

9. **트리 전역에 x86 하이브리드 모델 없음**
   `*.c/*.h/*.json/*.hx` 에서 "hybrid" 검색 시 PCI/USB/qemu-guest-agent/edk2 의
   무관한 매치만 나오고 `target/i386`·`hw/i386` 에는 코어 타입/하이브리드 모델이 없다.

## 그래서 모델이 하는 일

`lib/sku-topology.sh` 는 하이브리드 SKU(`hybrid=1`, 예: i5-12600K = 6P+4E)의 기대
논리 CPU 를 `P*2 + E*1` 로 계산한다. 이 값은 항상 `total_cores*1 < 기대 < total_cores*2`
구간에 있어(아래 증명), 어떤 대칭 `<topology cores=C threads=T>`(T∈{1,2}) 로도
`C==물리코어수` 와 `C*T==기대논리` 를 **동시에** 만족시킬 수 없다.

> 증명: 하이브리드는 P≥1, E≥1. 기대 = 2P+E, 물리 = P+E.
> 물리×2 = 2P+2E > 2P+E = 기대 (E≥1), 물리×1 = P+E < 2P+E = 기대 (P≥1).
> 따라서 기대는 (물리×1, 물리×2) 사이의 값이라 균일 T∈{1,2} 로 도달 불가.
> cores'=기대/2 = P+E/2 는 E 가 홀수면 비정수, 짝수여도 P+E/2 ≠ P+E=물리.

`modules/11-cpuid-hardening.sh::validate_topology()` 는 `hybrid=1` 을 만나면
`CPUID_STRICT=true`(기본)에서 위 근거를 담아 **die(fail-closed)** 한다.
`CPUID_STRICT=false` 는 운영자가 명시적으로 위험을 수용하는 override 로, 조용히
통과하지 않고 "guest 보고 논리 CPU ≠ 실제 SKU 사양" 경고와 "0x1F 를 켜도 대칭,
0x1A=0" 경고를 크게 남긴 뒤 계속한다.

## 안전한 대안 (문서화된 권장 경로)

1. **대칭(비-하이브리드) SKU 로 모델링.** 하이브리드 host 의 P 코어만 노출하고
   싶으면, P 코어 수와 같은 **대칭 Intel SKU**(레지스트리의 `hybrid=0`) 또는
   AMD SKU 를 `CPUID_BRAND` 로 쓰고 `VM_CORES=<물리코어>` `VM_THREADS=<per-core SMT>`
   를 맞춘다. 그러면 brand string·물리 코어 수·CPUID 0x0B/0x1F 가 서로 일관된다.
   예: 8 P 코어를 SMT2 로 노출 → i9-11900K(8c/16t, hybrid=0) 또는 i7-11700K 계열.
2. **정확한 하이브리드 열거가 필수라면 보류.** QEMU 가 코어별 SMT 폭과 CPUID 0x1A
   를 지원할 때까지 하이브리드 brand 를 쓰지 않는다.

## 측정 한계 (정직한 경계)

이 환경에서는 실제 guest 런타임 측정을 할 수 없다(libvirt/QEMU/KVM 비기동). 위
결론은 모두 **QEMU 11.0.3 소스의 정적 근거**에 기반한다. 특히 host-passthrough 에서
KVM 이 host 의 CPUID.7.0.EDX[15](Hybrid) 비트를 guest 로 전달하는지는 host/KVM
런타임 동작이라 여기서 확인할 수 없다. 다만 QEMU 는 leaf 0x1A 를 소스상 0 으로
방출하고 그 비트를 이름으로 제어할 수단도 없으므로, 설령 비트가 새어 나가도 그것은
0x1A=0·대칭 0x1F 와 어긋나는 **자기모순** 신호일 뿐 충실한 하이브리드가 아니다.
위 "안전한 대안" 1(일치하는 하드웨어의 대칭 SKU)은 이 문제 자체가 발생하지 않는다.

## cpuid_1f 세대 플래그 근거 (레지스트리 `cpuid_1f` 열)

실기 CPUID 덤프(InstLatx64)의 최대 기본 leaf 기준: Intel 9/10세대 0x16, 11세대 0x1B,
12~14세대 0x20(0x1F 가 SMT/Core 레벨 열거), AMD Zen3/Zen4 0x10(0x1F 비대상, 0xB +
0x8000001E topoext, Zen4 는 0x80000026 도 열거). 따라서 Intel 12세대+ 클라이언트만
`cpuid_1f=1`, 11세대 이하 및 AMD = 0.
