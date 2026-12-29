# R23 후속 C — Hyper-V enlightenment/ABI 완성 (VBS 게스트)

## 목표와 범위

VBS(Virtualization-Based Security, HVCI)를 켠 Windows QA 게스트가 **일관되고 TLFS
v8/v9 사양에 정확한** Hyper-V 인터페이스를 관측하도록, KVM 패치 큐의 미완성 Hyper-V
기능을 완성한다. 기준 소스는 읽기 전용 `upstream/linux-6.6`
(`arch/x86/kvm/hyperv.c`, `arch/x86/include/asm/hyperv-tlfs.h`,
`arch/x86/include/asm/kvm_host.h`)이며, 모든 수정은 워크스페이스 `ws3b-hv`
브랜치 `master`에만 반영한다.

이 환경에는 libvirt/virsh/qemu-system-x86_64 및 커널·QEMU 빌드가 **없다**. 따라서
소스 수준 정합성과 실행 가능한 모델/정적 테스트에 의존하며, 실행하지 않은 항목은
아래 "검증 범위"에 정직하게 분리해 기록한다.

작업 항목: WP1~WP7.

---

## WP1 — VP_ASSIST_PAGE (TLFS v9) 완전 채움

### 근거 (실제 구조체)

`upstream/linux-6.6/arch/x86/include/asm/hyperv-tlfs.h:405-422`의 `struct
hv_vp_assist_page` (`__packed`) 레이아웃:

| 오프셋 | 필드 | 소유 |
|---|---|---|
| 0x00 | `apic_assist` (u32) | KVM (PV-EOI) |
| 0x08 | `vtl_entry_reason` (u32) | KVM (VTL) |
| 0x0C | `vtl_reserved` (u32) | KVM |
| 0x10 | `vtl_ret_x64rax` (u64) | 게스트 |
| 0x18 | `vtl_ret_x64rcx` (u64) | 게스트 |
| 0x20 | `nested_control` (8B) | 게스트/L1 (DirectHypercall이 읽음) |
| 0x28 | `enlighten_vmentry` (u8) | 게스트/L1 (enlighten-vmentry가 읽음) |
| 0x30 | `current_nested_vmcs` (u64) | 게스트/L1 |
| 0x38 | `synthetic_time_unhalted_timer_expired` (u8) | KVM |
| 0x40.. | `virtualization_fault_information` / `intercept_message` / `vtl_ret_actions` | 마이그레이션 보존 |

### 구현

`patches/kvm/hv-persona-full.patch`의 `stealthvm_hv_fill_vp_assist_page()`를
`HV_X64_MSR_VP_ASSIST_PAGE` enable 경로에 배선했다. 지식(knob):
`stealthvm_hv_vp_assist_full` (기본 1).

- `knob=1`: `kvm_vcpu_map(vcpu, gpa_to_gfn(gpa), &map)`로 한 번의 일관된 매핑을
  얻어 **KVM 소유 필드만** 0으로 리셋한다 — `apic_assist`(0x00),
  `vtl_entry_reason`(0x08), `vtl_reserved`(0x0C),
  `synthetic_time_unhalted_timer_expired`(0x38). 게스트/L1 소유 필드
  (`nested_control` 0x20, `enlighten_vmentry` 0x28, `current_nested_vmcs` 0x30)와
  마이그레이션 보존 블롭은 **바이트 단위로 그대로 둔다**. `kvm_vcpu_unmap(..., true)`로
  dirty 표시.
- `knob=0`: 정확히 upstream 동작 — `__put_user(0, (u32 __user *)addr)`로
  `apic_assist` u32만 클리어.

### 왜 이전엔 배선되지 않았나

R7.1 초안 헬퍼는 "VpIndex@0x08 / SNCX@0x20"을 기록했다. 그 오프셋은 실제로는
`vtl_entry_reason`(0x08)과 `nested_control`(0x20)이므로, 기록하면 중첩 VBS 상태를
손상시킨다 — 그래서 헬퍼가 배선되지 않은 채 방치돼 있었다. WP1은 실제 TLFS 레이아웃을
존중해 이를 해소했다.

### 레이아웃 고정 (컴파일 타임)

preserve 계약을 컴파일 타임에 강제하도록 6개의 `static_assert(offsetof(...))`를 둔다:
KVM 소유 3개(`apic_assist==0x00`, `vtl_entry_reason==0x08`,
`synthetic_time_unhalted_timer_expired==0x38`)와 보존 3종자
(`nested_control==32`, `enlighten_vmentry==40`, `current_nested_vmcs==48`).
`hv-directhypercall-toggle.patch` 헤더가 "이 offsetof 검사는 persona 패치에 있다"고
명시하는 교차 계약도 이로써 참이 된다.

---

## WP2 — GUEST_OS_ID 벤더 정합성 검사

### 의미론

지식: `stealthvm_hv_guest_os_id_vendor_check` (기본 1). `HV_X64_MSR_GUEST_OS_ID`
쓰기 경로(`kvm_hv_set_msr_pw`)에 `stealthvm_hv_guest_os_id_vendor_match()`를 배선.

`vendor_match()`는 CPUID `0x40000000`의 EBX/ECX/EDX가 "Microsoft Hv" 서명인지
확인한다 — `ebx==0x7263694D`("Micr"), `ecx==0x666F736F`("osof"),
`edx==0x76482074`("t Hv"). 리프가 없으면 fail-closed(False).

게스트가 **0이 아닌** OS identity를 쓰는데 파티션이 "Microsoft Hv"를 광고하지 않으면
두 사실이 모순이므로 `kvm_inject_gp(vcpu, 0)`로 거부한다. 0 쓰기(identity clear)는
벤더 검사 대상이 아니다. host-initiated(마이그레이션) 쓰기는 strict·vendor 모두 우회.

### strict × vendor_check 동작표 (게스트 개시, `data != 0`)

| `guest_os_id_strict` | `guest_os_id_vendor_check` | CPUID 0x40000000 == "Microsoft Hv" | 결과 |
|---|---|---|---|
| 0 | 0 | — | accept (upstream) |
| 1 | 0 | — | strict 형식 검증 통과 시 accept, 아니면 #GP |
| 0 | 1 | yes | accept |
| 0 | 1 | no | **#GP (벤더)** |
| 1 | 1 | yes | strict 통과 시 accept |
| 1 | 1 | no | **#GP (벤더)** |

- `data == 0`: 항상 accept + hypercall 페이지 비활성 (벤더/strict 미적용).
- host-initiated: 항상 accept (마이그레이션).
- 두 지식은 **독립적으로 합성**된다. `vendor_check=0`이면 기존 strict-only 동작 보존.

---

## WP3 — hypercall 페이지 stub 바이트 감사

`patches/kvm/hv-msr-shape.patch`의 stub 빌더를 TLFS ABI 관점에서 감사했다. 결론:
**바이트는 정규(canonical)이며 수정 불필요**.

| 요소 | 바이트 | 비고 |
|---|---|---|
| VMCALL (Intel) | `0F 01 C1` | 정규 |
| VMMCALL (AMD) | `0F 01 D9` | 정규 |
| NOP1/2/3 | `90` / `66 90` / `0F 1F 00` | 정규 다중바이트 NOP |
| RETQ | `C3` | 정규 |

stub 구조는 `[NOP 패딩] <hypercall 명령> [NOP 패딩] RETQ`이며, 시드는 NOP 패딩만
치환한다(명령·RET 불변). 게스트의 CALL이 실제 hypercall 명령을 실행하고 복귀하므로
TLFS와 일관된다. 모델 테스트는 `tests/hv-vbs-model.py` 섹션 I + 드라이버의 WP3
co-check가 담당한다.

---

## WP4 — hypercall 상태/디스패치 (VBS 사용 경로)

### GetVpIndexFromApicId (0x0074) 수정

`hv-persona-full.patch`의 핸들러를 TLFS *rep* hypercall 규약에 맞게 고쳤다:

- 반환 타입 `int` → **`u64`** (TLFS hypercall 결과 레지스터).
- rep 입력 `HV_APIC_ID[]`는 16바이트 고정 헤더 뒤에서 시작
  (`STEALTHVM_HV_GET_VP_INDEX_HDR_LEN == 16`). 초안은 헤더를 건너뛰지 않았다.
- 결과는 reps-completed를 비트 [43:32]에 인코딩
  (`(u64)rep << HV_HYPERCALL_REP_COMP_OFFSET`). 초안의 평범한 0은 "0개 완료"를
  뜻해 게스트를 교란했다.
- APIC-id 접근자는 in-tree `kvm_xapic_id(target->arch.apic)` (u8). 초안은
  v6.6에 **존재하지 않는** `kvm_apic_id()`를 호출해 핸들러가 컴파일조차 되지
  않았다. (제약: x2APIC id > 0xFF는 8비트 xAPIC id로 축약되는 한계가 있으며 주석에
  명시.)

### 상태/디스패치 표

상태코드: `HV_STATUS_SUCCESS=0`, `HV_STATUS_INVALID_HYPERCALL_CODE=2`,
`HV_STATUS_INVALID_HYPERCALL_INPUT=3`, `HV_STATUS_INVALID_PARAMETER=5`.

| hypercall | 코드 | 처리 | 결과(u64) |
|---|---|---|---|
| HvGetVpIndexFromApicId | 0x0074 | StealthVM 핸들러 (`stealthvm_hv_get_vp_idx` 지식) | 성공: `SUCCESS \| (rep_cnt<<32)`; rep 입력/출력 fault·미매치: `INVALID_PARAMETER \| (rep<<32)`; 지식 off: `INVALID_HYPERCALL_CODE` |
| HvCallSendSyntheticClusterIpi(Ex) | 0x000b/0x0015 | upstream 디스패치 + StealthVM IPI latency/recipient unshape | upstream u64 상태 계약 보존 |
| HvCallNotifyLongSpinWait | 0x0008 | upstream | upstream |
| HvSignalEvent / HvPostMessage | 0x005d/0x005c | upstream (SynIC) | upstream |
| HvFlushVirtualAddressSpace/Ex/List | 0x0002/0x0003/0x0013/0x0014 | upstream + DirectHypercall 정책 dispatcher(상태 불변) | upstream |
| HvCallResetDebugSession / Post/RetrieveDebugData | 0x0074 범위 외 debug | upstream (fastpath 분류 시 INPUT 통일) | upstream |
| HvCallGetLogicalProcessorRunTime | — | upstream VP_RUNTIME 경로 | upstream |

StealthVM가 상태/디스패치를 실제로 바꾸는 것은 GetVpIndexFromApicId뿐이며, 나머지는
upstream u64 상태 계약을 보존한다(디스패치 분류/지연 성형만 추가).

---

## WP5 — CPUID/MSR 모델 검증

`tests/hv-vbs-model.py`(행동 모델) + `tests/check-hv-vbs-profile.sh`(드라이버).
드라이버는 모델이 선언한 상수가 패치의 C에도 **동일하게** 존재하는지 co-check 하여
모델↔C drift를 차단한다.

- CPUID `0x40000000` 벤더 서명 "Microsoft Hv".
- CPUID `0x40000005`: EAX=EBX=MaxVpIndex=`online_vcpus-1`, ECX=EDX=0
  (`online==0`이면 1로 폴백; stock의 NR_CPUS 누출 대체).
- CPUID `0x40000006`: EAX=`0x533`
  (`(1<<0)|(1<<1)|(1<<4)|(1<<5)|(1<<8)|(1<<10)`), EBX=ECX=EDX=0.
- v5(`0x40000080..0x4000008A`, 11개 append) ↔ v8(`0x40000080..0x40000085`,
  in-place replace) ↔ v9(VP_ASSIST 구조체) **우선순위**: v5 append 후 v8이
  동일 슬롯 replace(중복 없음), 0x40000086..8A는 v5 유지. v9는 CPUID 축과 직교.
- HV MSR 0x40000000..0x400000FF: feature gate(#GP, ignore_msrs 독립),
  GUEST_OS_ID roundtrip + WP2 표, VP_ASSIST 바이트 소유(WP1), TIME_REF_COUNT
  앵커 rebase, hypercall stub(WP3).

지식↔module_param 1:1 감사: 모듈 17의 `options kvm` 라인이 쓰는 22개
`stealthvm_hv_*` 파라미터가 모두 어느 패치엔가 `module_param_named`로 등록돼 있음을
확인(orphan 0). WP1/WP2 지식은 conf → 모듈 17 → modprobe → `module_param_named`로
end-to-end 배선.

---

## WP6 — Ring 3 / Ring 0 TSC 일관성 (핵심 발견 포함)

### 발견한 사양 버그 (reference-TSC 시퀀스 의미론)

`patches/kvm/hv-reference-tsc.patch`가 reference-TSC 페이지의 `tsc_sequence`를
"0xFFFFFFFF = INVALID, 짝수 = valid, 홀수 = updating"으로 구현하고 있었다. 이는
TLFS 7.8.4 및 실제 게스트 동작과 **상충**한다.

정본 증거:
- `upstream/linux-6.6/arch/x86/kvm/hyperv.c:1197-1222`
  (`kvm_hv_setup_tsc_page`): 업데이트 중 `tsc_sequence = 0`으로 표시한 뒤, publish
  시 `tsc_seq++`로 **1씩 증가**하고 wrap에서 `0xFFFFFFFF`와 `0`을 **둘 다 건너뛴다**.
  즉 invalid/updating marker는 **0**이고, 0xFFFFFFFF는 marker가 아니라 회피값이며,
  짝수/홀수 규칙은 없다.
- `templates/hv-v9/reference-tsc-corpus.sh:51,127,130`도 "0 = invalid, 비0으로
  publish"를 명시(동일 프로젝트 corpus).
- `patches/kvm/hv-msr-shape.patch:408-410`의 R6.1 writer도 `seq=0`(update) →
  `seq=1`(publish)로 **올바른** sentinel을 썼다(결함은 seq가 1로 고정된 점뿐).

영향: 실제 Windows/Linux 게스트는 `seq==0`을 invalid로 보고 TIME_REF_COUNT로
폴백하며, 그 외 비0 값은 유효 스냅샷으로 간주한 뒤 본문 전후로 seq를 재독해
변경 감지한다(짝수/홀수 판정 없음). 버그 버전은 업데이트 창에서 `0xFFFFFFFF`를
기록하는데, 게스트는 이를 비0 유효값으로 보아 **폴백하지 않고** Phase 1의 `scale=0`을
포함한 찢긴(torn) 본문을 읽을 수 있다 → ReferenceTime이 offset으로 붕괴. VBS 게스트의
VTL0/VTL1/CPL3 타임라인 일관성이 깨진다.

### 수정

최소 blast-radius 수정(Option B): `STEALTHVM_HV_REF_TSC_SEQ_INVALID`(=0xFFFFFFFF)
define은 그대로 두되(이 define은 `hv-cpuid-40000005-6.patch:73`,
`hv-stimer-defaults.patch:38`에 **context 라인**으로 존재하므로 이름/값 변경 시 그
패치들의 context가 깨진다), writer가:

- Phase 1/2: 업데이트 marker로 리터럴 `0u`를 기록 (게스트가 폴백).
- Phase 3: `seq++`로 publish, `if (seq == 0u || seq == STEALTHVM_HV_REF_TSC_SEQ_INVALID) seq = 1u;`로
  0과 0xFFFFFFFF를 건너뜀 (upstream parity). 짝수-전용 규칙 제거.

헤더·writer 주석을 TLFS 7.8.4 / upstream 규약으로 정정했다. 모든 변경은 패치의 `+`
라인 등량 치환 또는 diff 이전 헤더로, hunk 라인 수 불변 → 체인 적용 fuzz가 baseline과
**동일**함을 확인(아래 검증).

> 부수 기록: `reference-tsc-corpus.sh:130`의 `tsc_scale = (10^9 << 64)/freq`
> 주석은 ns 단위 기준이다. TLFS ReferenceTime은 100ns 단위이고 커널 writer는 추가로
> /100 하여 `(10^7 << 64)/freq`에 해당한다(패치가 정확). 모델은 100ns 식을 쓴다.

### 일관성 계약 산출물

- 모델: `tests/hv-tsc-consistency-model.py` — RDTSC CPL 독립성(및 CR4.TSD #GP),
  RDTSCP TSC_AUX 일치, CPL 전환 단조성, enlightened read의 affine/CPL-독립/단조,
  seqlock/sentinel 계약, 그리고 **구 0xFFFFFFFF-marker의 torn-read 회귀 증인** +
  수정된 0-marker 폴백, VTL0/VTL1/CPL3 단일 타임라인.
- 드라이버: `tests/check-hv-tsc-consistency.sh` — 패치의 sentinel 수정 정적 검증
  (회귀 가드) + corpus 불변식 + 모델 실행.
- 실HW 템플릿: `templates/hv-v9/tsc-consistency-corpus.sh` — 불변식 KEY=VALUE와,
  `probe/x86-state` 도구를 재사용하는 ring3/ring0 RDTSC/RDTSCP + reference-TSC
  페이지 샘플링 레시피. **실행하지 않음**(아래 참조).

---

## WP7 — 문서·설정·테스트 갱신 및 검증

- 본 문서 `docs/r23-hyperv-vbs-completion.md` (신규).
- `modules/17-hv-msr-hardening.sh`: NO-OP 주석을 wired 동작 설명으로 교체,
  두 지식을 modprobe 라인에 emit.
- `stealthvm.conf.example`: VP_ASSIST_FULL / GUEST_OS_ID_VENDOR_CHECK 노트를
  "currently a NO-OP"에서 실제 wired 동작으로 갱신.
- `conf/stealthvm.conf.d/32-hv-nested.conf`: D1c/D1d가 읽는 VP_ASSIST 필드가
  WP1에 의해 보존됨을 교차 명시.
- 이름 변경 완성: 구 파일명 `hv-profile-full.patch`·`amd-cpuid-profile.patch`는
  디스크에 없는 깨진 참조였다. workspace 전역(모듈 08/17, install.sh, 테스트 주석,
  패치 헤더 등)에서 `hv-persona-full`·`amd-cpuid-persona`로 일괄 정정(잔존 0 확인).
- `patches/kvm/README.md` (신규): 모듈 08 `priority` 배열을 미러링한 apply order
  문서. `check-msr-arch-fidelity.sh`가 존재를 요구하나 neutralized 체크아웃에
  누락돼 있어 생성. `smm-latency`/`rdtsc-flatten`/`tsc-deadline-latency`는 이
  체크아웃에 미포함으로 표기, `tsc-adjust-multisocket`은 REMOVED로 표기.

---

## 검증 범위 (정직한 경계)

### 정적으로 검증됨 (실행 완료)

패치 체인: `hv-persona-full.patch`는 pristine+선행패치(base-persona)에 **strict
`git apply` zero-fuzz**로 적용(rc=0). 하류(reference-tsc/cpuid-40000005-6/crash-ctl/
stimer-defaults/synic-simp-siefp)는 모듈 08과 동일하게 `patch -F3`로 적용되며
FAILED=0, fuzz 프로파일이 수정 전 baseline과 동일.

| 게이트 | 결과 |
|---|---|
| `tests/check-kvm-r23-wiring.sh` | PASS (WP1/WP2/WP4 배선) |
| `tests/check-kvm-symbol-collisions.sh` | PASS (38개 패치, 충돌/undefined extern/orphan DESC 없음) |
| `tests/check-kvm-struct-anchor-apply.sh` (pristine) | PASS (persona+reference-tsc struct hunk zero-fuzz, 순서) |
| `tests/check-msr-arch-fidelity.sh` (pristine) | PASS (W/C/모델/HV/STIMER/H.HONESTY/R) |
| `tests/check-hv-vbs-profile.sh` | PASS (상수 co-check, VP_ASSIST offset, WP3 stub, 지식 1:1, 모델) |
| `tests/check-hv-tsc-consistency.sh` | PASS (sentinel 수정 정적검증 + corpus + 모델) |
| `tests/hv-vbs-model.py` | MODEL PASS |
| `tests/hv-tsc-consistency-model.py` | MODEL PASS |
| `tests/check-hv-policy-preflight.sh` | PASS (47) |
| `tests/check-kvm-source-tree.sh` | PASS |
| `tests/check-kvm-cpuid16-forward.sh` (pristine) | PASS |
| `tests/check-msr-ignore-policy.sh` | PASS |

### 실행하지 않음 (런타임 미검증)

- 커널/QEMU 빌드 및 `kvm.ko` 로드 — 이 환경에 빌드 체인 없음. 따라서 패치가
  **컴파일**된다는 보장은 소스 수준 정합성(필드·심볼·시그니처 확인, static_assert
  배치)까지이며, 실제 `cc` 컴파일은 미수행. (WP1 필드명/오프셋은 upstream 헤더
  `hyperv-tlfs.h:405-422`와 대조해 유효함을 확인했다.)
- 실제 VBS Windows 게스트 부팅 및 securekernel의 인터페이스 수락.
- 실제/가상 CPU에서의 RDTSC/RDTSCP 값, CR4.TSD 거동, reference-TSC 페이지 런타임
  읽기 — `templates/hv-v9/tsc-consistency-corpus.sh`의 레시피로 실HW/KVM에서
  최초 실행해야 함.
- `git apply` 하류 패치의 fuzz는 모듈 08의 `patch -F3` 경로의 기존 특성이며, 본
  작업이 fuzz를 증가시키지 않음만 확인(동일 프로파일).

---

## 커밋

브랜치 `master`에 로컬 커밋(푸시 없음). 모든 KVM 패치 편집은 pristine linux-6.6
임시 복사본에서 `git apply --check`/`patch -F3 --dry-run`으로 검증 후 반영했다.

