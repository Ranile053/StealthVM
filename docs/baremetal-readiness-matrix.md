# 베어메탈 패리티 / 관측 준비도 매트릭스 (R23 / R23.5)

host-passthrough QA 게스트를 **네이티브 머신과 구분 불가능하게** 만들 수 있는가를
관측 축별로 평가한다. 각 행은 현재 상태 · 소스 근거(경로:행) · 아직 부족한 것 ·
정직한 판정을 담는다.

> **"전부 우회됨" 이라고 말하지 않는다.** 이 매트릭스의 목적은 *해결되지 않은
> 것*을 명확히 드러내는 것이다. 어떤 항목은 커널 재빌드를 요구하지만 이 환경에서는
> compile/link/boot 를 검증하지 못했고(정적·모델·적용-전용 검증만 수행), 어떤
> 항목은 KVM/QEMU 로는 원천적으로 보장 불가능하다. 아래 "KVM 단독으로는 결코
> 보장할 수 없는 것" 절을 반드시 함께 읽을 것.

## 상태 범례

| 토큰 | 의미 |
|------|------|
| **지원** | 커널 재빌드 없이 QEMU/libvirt(stock kvm.ko) 측에서 활성, 정적/모델 검증됨 |
| **부분** | 메커니즘은 있으나 범위 한정·일부 벡터 미해결·조건부 off 존재 |
| **미지원** | 현재 소스로 해결되지 않음(설계상 불가 포함) |
| **게스트 이미지 의존** | 호스트(KVM/QEMU)가 아니라 게스트 OS 이미지/게스트 스크립트 실행 여부에 달림 |
| **실측 필요** | 메커니즘은 shipped + 적용/모델 검증됐으나 실제 커널 빌드·게스트 부팅·하드웨어 타이밍은 **미검증** |

`shipped`/적용확인은 "소스가 저장소에 있다 / pristine 트리에 clean 적용된다"는 뜻이며,
compile·link·boot·제품별 통과를 의미하지 않는다
([docs/kvm-build-validation.md](kvm-build-validation.md),
[docs/DETECTION-VECTORS.md](DETECTION-VECTORS.md)).

---

## 1. CPUID `0x1.ECX[31]` 하이퍼바이저-존재 비트

- **상태: 지원** (QEMU/libvirt 측, 커널 재빌드 불필요)
- **근거**: `modules/06-xml-generate.sh:633` —
  `<feature policy='disable' name='hypervisor'/>` 가 생성 XML 단일 `<cpu>` 에 들어가
  CPUID.1:ECX[31] 을 0 으로 내린다. 같은 블록의 `<kvm><hidden state='on'/>`
  (`modules/06-xml-generate.sh:670-671`) + `kvmclock present='no'`(694) 가 KVM PV
  표면을 함께 숨긴다.
- **미해결/주의**: ECX[31]=0 자체는 1비트 플립이지만, 이것이 *일관*하려면
  0x40000000 벤더 leaf 부재(아래 2), 타이밍(8/9), MSR(10) 가 모두 베어메탈과
  맞아야 한다. 비트만 끄고 나머지가 VM 티를 내면 오히려 "ECX[31]=0 인데 VM-exit
  타이밍" 이라는 상관 지문이 된다.
- **판정**: 직접 비트는 설정만으로 제거된다(지원). 단독 통과 보장이 아니라
  나머지 축과의 **정합성**이 관건이다.

## 2. CPUID `0x40000000` 하이퍼바이저 벤더/브랜드 leaf

- **상태: 지원**(기본 `HV_POLICY=hidden` 에서 leaf 자체를 노출 안 함) /
  **부분**(양성 persona 를 원할 때)
- **근거**: 기본값 `HV_POLICY="${HV_POLICY:-hidden}"`
  (`stealthvm.conf.example:264`). hidden 에서 `<hyperv>` 블록 미렌더 →
  `KVMKVMKVM`(KVM PV)·`Microsoft Hv` 모두 미노출.
  `docs/r23-cpuid-tsc-fidelity-notes.md:36-44` — reference-TSC page 와 per-vCPU
  TSC-offset 보정의 비호환 때문에 hidden 이 기본이다. features 모드를 고르면
  `<hyperv><vendor_id value=...>`(`modules/06-xml-generate.sh:660`) 로 `Microsoft Hv`
  persona 를 켤 수 있으나 RDTSC 보정과 비호환을 감수한다.
- **미해결**: `VMwareVMware` / `XenVMMXenVMM` / `VBoxVBoxVBox` / `QEMU` / `TCG` /
  `bhyve` 등 **타 하이퍼바이저 벤더 흉내는 범위 밖**이며 하지 않는다(그럴 이유가
  없음 — 목표는 베어메탈처럼 보이는 것). "leaf 를 통째로 숨김" 은 ECX[31]=0 과
  짝이 맞아야만 일관(1 과 연동).
- **판정**: 기본 프로필은 하이퍼바이저 벤더 leaf 를 보이지 않게 하여 베어메탈과
  정합(지원). Windows enlightenment(Hyper-V 가장)를 원하면 부분(타이밍 보정 포기).

## 3. 게스트 레지스트리 지표 (VMware Tools / VBox GA / Hyper-V IS / Parallels Tools)

- **상태: 게스트 이미지 의존 (기본 finalization 파이프라인으로 강제됨)**
- **근거**: `guest/cleanup.ps1` + `guest/lib/GuestResidue.ps1`이 VMware Tools,
  VirtualBox Guest Additions, Parallels Tools, 불필요한 Hyper-V Integration
  Services 및 Uninstall/Services/Enum/DriverStore 레지스트리 잔재를 공통 모델로
  수집·제거한다. 기본 진입점 `guest/finalize-qa-image.ps1`은 cleanup을
  `-Apply`(always-apply)로 수행하고 strict verify 후 JSON 리포트를 생성하며,
  잔재가 남으면 비영 종료코드로 실패한다. 서비스나 장치 상태를 모두 읽지 못하면
  아무것도 지우지 않고 코드 2로 끝난다. module 07은 최신·동일 VM 바인딩의
  clean 리포트(`STEALTHVM_QA_FINALIZE_REPORT`) 없이는 배포를 거부한다
  (`docs/qa-image-finalization.md`, `guest/README.md`).
- **미해결**: 이 축은 호스트가 아니라 **게스트에서 파이프라인을 실제로 실행**해야
  효과가 있으며 KVM/QEMU가 강제할 수 없다. 실제 Windows에서 cleanup/sysprep/
  `pnputil` 실행은 아직 미검증이다.
- **판정**: 깨끗한 이미지 + finalization 리포트가 기본 요구사항이 됐다. 기존
  이미지도 sysprep 전에 파이프라인을 실행하고, host deploy gate가 clean 리포트를
  확인해야 한다. 호스트 단독 보장은 불가(게스트 이미지 의존).

## 4. 게스트 디바이스/파이프 이름 (`\\.\VBoxMiniRdrDN`, `\\.\pipe\VBoxTrayIPC`, `\\.\vmci`, `\\.\prl_pci`)

- **상태: 게스트 이미지 의존 (공통 residue 모델·finalization gate 포함)**
- **근거**: `guest/lib/GuestResidue.ps1`의 커버리지가 VMware/VirtualBox/Parallels/
  Hyper-V IS 제품·서비스·드라이버 바이너리, PnP `VEN_1AF4/1B36/80EE/15AD`·ACPI
  QEMU/VBox enum, ghost(비존재) PnP 디바이스, DriverStore 미사용 드라이버를
  포함한다. 부팅 스토리지(`viostor/vioscsi/storvsc` 등)와 활성 NIC 드라이버는
  fail-safe로 보호한다. finalization이 적용 후 strict verify로 잔재 0을 요구한다.
- **미해결**: QEMU/VBox/VMware 잔존물 제거는 실제 Windows에서의 실행 검증이 필요하다.
  host-controlled 디바이스 이름/모델(예: QEMU 기본 문자열)은 게스트 내부에서
  바꿀 수 없으므로 하드웨어 프로필/host XML에서 맞춰야 한다.
- **판정**: clean 이미지에서는 구조상 부재이며, 기존 이미지는 finalization
  파이프라인이 제거·검증한다. KVM/QEMU 단독 책임은 아니며 게스트 이미지 의존.

## 5. NIC MAC OUI 프리픽스 및 NIC 하드닝

- **상태: 지원**(설정 측), passthrough 시 **실물** 사용
- **근거**: `modules/12-nic-hardening.sh` — IEEE MA-L 검증 OUI 풀
  (Intel/Realtek/Broadcom/Lenovo) 랜덤 MAC, 물리 Ethernet 감지 시 `macvtap`
  passthrough·없으면 `e1000e`, **virtio-net 블랙리스트**; `NET_MODEL` 화이트리스트
  `e1000e|rtl8139`(`stealthvm.conf.example:~440` 부근, virtio 자동 거부).
  `modules/06-xml-generate.sh` `validate_xml()` 가 virtio-net 전수 재검사.
  guest 점검: `guest/verify.ps1` 5절(MAC 프리픽스 `52:54:00`,`00:16:3E`,
  `08:00:27`,`00:0C:29`,`00:50:56`,`00:1C:14` + NIC 이름).
- **미해결**: 에뮬레이트 e1000e 에 랜덤 "실제 OUI" 를 붙여도 그 OUI 의 실제
  컨트롤러 펌웨어/레지스터 거동까지 재현하지는 않는다. 완전 패리티는 **물리 NIC
  passthrough**(실물 MAC·실물 PCI config). macvtap 은 L2 를 공유할 뿐.
- **판정**: 설정 지문(52:54:00 등)은 제거되며 virtio 는 차단된다(지원). 가장 강한
  패리티는 PCIe NIC passthrough.

## 6. APIC ID 토폴로지 — CPUID `0x0B` / `0x1F` (하이브리드 SKU 한계 포함)

- **상태: 부분** (대칭 SKU 지원 / 하이브리드 정확 방출 **미지원**, strict fail-closed)
- **근거**: `docs/r23-apic-topology.md` 전체. 단일 진실원천 레지스트리
  `lib/sku-topology.sh`; 0x1F 는 가짜 die/cluster 대신 upstream 프로퍼티
  `-global host-x86_64-cpu.x-force-cpuid-0x1f=on` 으로 0x0B 와 동일 SMT/CORE
  계층만 방출(`modules/06-xml-generate.sh`, `CPUID_1F_MODE=auto` →
  Intel 12세대+ 클라이언트만; AMD force 는 `die`). `<topology dies='1'>` 유지.
  preflight `validate_topology`/`validate_cpuid_1f`(`modules/11-cpuid-hardening.sh`).
- **미해결**: libvirt `<topology>`·QEMU `-smp` 는 **모든 코어 동일 스레드 수**만
  표현 → 하이브리드(P=2T,E=1T)의 비대칭 SMT 를 0x0B/0x1F APIC ID 레이아웃에
  정확히 방출할 upstream 경로가 없다
  (`docs/r23-apic-topology.md:184-206`, `encode_topo_cpuid1f()` 단일
  `threads_per_core`). 따라서 하이브리드 SKU + 대칭 XML 은 `CPUID_STRICT=true`
  에서 **fail-closed(차단)**.
- **검증**: `tests/check-apic-topology-model.sh`(76 checks, rc0),
  `tests/check-sku-topology-registry.sh`(787 checks, rc0) — 정적/모델 실행.
  **실측 필요**: 실 libvirt define→start, 게스트 `cpuid -1 -l 0x1f/-l 0xb` 덤프
  (`docs/r23-apic-topology.md:268-283`).
- **QEMU 11.0.3 소스 결론(NOT SOLVABLE):** `hw/i386/x86.c:42-57` 의
  `X86CPUTopoInfo` 는 `threads_per_core` 하나만 가지며, `hw/core/machine-smp.c:210-236`
  은 `sockets*dies*clusters*modules*cores*threads == maxcpus` 인 대칭 곱만 허용한다.
  `target/i386/cpu.c:418-473, 8662-8691` 의 CPUID 0x0B/0x1F EBX 값도 같은
  `threads_per_core` 를 모든 vCPU 에 동일하게 방출하고, 0x1A(Hybrid Information)
  leaf 는 switch 에 아예 없다(`cpu.c:8869-8878`, default 0 at `9170-9176`).
  따라서 stock QEMU/libvirt 만으로 P:SMT2 + E:SMT1 을 **정확히** 표현할 경로가 없다.
- **개선:** 하이브리드 SKU 의 fail-closed 를 유지하되 진단 메시지에 위 QEMU 소스
  근거와 안전한 대안(대칭 Intel/AMD SKU 로 `CPUID_BRAND`·물리 코어·0x0B/0x1F 정합)을
  명시하고, `tests/check-hybrid-fail-closed.sh`(47 checks)로 가짜 0x1F·hybrid feature·
  0x1A·비대칭 APIC-ID 생성 회귀를 금지한다. `CPUID_STRICT=false` 는 비권장 override 로만
  남는다.
- **판정**: 대칭 SKU 는 정합(지원), 하이브리드는 구조적으로 미지원이며 진단/회귀
  가드가 강화됐다. 실 libvirt define/start 및 guest 0x0B/0x1F/0x1A 덤프는 미검증.

## 7. CPUID `0x16`(base/max/bus MHz) 및 `0x15`(TSC/크리스털)

- **상태: 부분 · 실측 필요** (표준 프로필 기본 ON, 패치된 kvm.ko 요구)
- **근거**: `patches/kvm/cpuid-timing-passthrough.patch`
  (`patches/kvm/README.md:86-104`) — host 0x15/0x16 을 kvm_cpuid() 최종 경계에서
  forwarding; 명시적 guest entry 우선, guest max basic leaf + host 지원 경계 존중,
  **미지원 시 0 창작 안 함**. 커널 param `cpuid_timing_passthrough` 기본 0=upstream;
  `modules/08-kvm-patch.sh` 가 빌드·설치 성공 후에만
  `/etc/modprobe.d/kvm-stealthvm-cpuid16.conf` 기록
  (`stealthvm.conf.example:417-428`, `CPUID_TIMING_PASSTHROUGH="true"`).
  별도로 `tsc-frequency`(KVM_SET_TSC_KHZ)·invtsc 는 0x15/0x16 과 무관
  (`stealthvm.conf.example` CPUID_TSC_FREQ 주석).
- **미해결/미검증**: 이 환경은 커널 빌드 능력이 없어 compile/link/boot 및 게스트가
  forwarding 된 0x15/0x16 을 실제로 관측하는지 **미검증**
  (`docs/r23-cpuid-tsc-fidelity-notes.md:162-173`). 39-패치 시리즈 pristine
  linux-6.6 clean 적용만 확인(apply-only).
- **판정**: 메커니즘 shipped + 적용/모델 검증. 실제 효과는 승인된 Linux 빌드
  호스트에서 **실측 필요**.

## 8. CPUID/RDTSC 사이클 베이스라인 관측

- **상태: 부분 · 실측 필요**
- **근거**: CPU 핀닝/hugepages/IRQ 어피니티(`modules/05-performance.sh`),
  invtsc require·x2apic(`modules/06-xml-generate.sh:634-635`),
  rdtsc-flatten host-gap 보정(아래 9). 게스트 측 지터 측정:
  `guest/verify.ps1` 10절(QPC 기반 10000 샘플 tight/fence P50/P99 — **RDTSC 원시
  사이클이 아니라 QueryPerformanceCounter 기반**).
- **미해결**: 타이밍 채널은 문서상 **UNVERIFIABLE (DV-16)**
  (`docs/DETECTION-VECTORS.md:44-62`) — 과거 사이클 수치는 예시일 뿐 임계값으로 쓸
  수 없다. 공유 호스트에서 VM-exit 비용·noisy-neighbor·스케줄링 지터는 원천적으로
  남는다. 베이스라인 자체(물리 CPUID 100-250cyc vs VM 수백~수천cyc)는 보정 대상이
  아님.
- **판정**: 분포를 베어메탈 쪽으로 좁힐 수는 있으나 공유 호스트 타이밍의 완전
  동일성은 보장 불가. 실제 native-vs-guest 측정 필수(실측 필요).

## 9. `RDTSC`/`RDTSCP` — `CPUID` / `INVD` / `WBINVD` 주변

- **상태: 부분 · 실측 필요** (패치된 kvm.ko 요구; 일부 조합 자동 off)
- **근거**: `patches/kvm/rdtsc-flatten.patch`(`patches/kvm/README.md:19-25`) —
  NATURAL exit 에서만 host VMEXIT→VMENTRY gap 만큼 `l1_tsc_offset` 에서 bounded
  surplus 차감, `WRMSR(IA32_TSC)`/`RDMSR==X` 2-exit shadow window 보존, guest TSC
  단조 비감소(`README.md` R7.1 BLOCKER1). exit-class: 비싼 flush exit 는
  보정 제외(`stealthvm_rdtsc_special_exit`,
  `docs/r23-cpuid-tsc-fidelity-notes.md:57-62`).
  `patches/kvm/invd-wbinvd-fidelity.patch`(README.md:105-129) — 게스트 INVD/WBINVD
  를 선택 시 호스트 전역 `wbinvd_on_all_cpus()` 로 실제 writeback+invalidate; raw `invd()`
  절대 미사용; `stealthvm_cache_fidelity` 기본 0=upstream.
  모듈 19의 캐시 동작도 기본 비활성이다.
- **미해결(정직한 한계)**:
  1. nested L2 / HW TSC scaling / 활성 HV reference-TSC page 조합에서 host-gap
     보정은 **자동 off**(정확 보정 불가, `README.md:330`, R7.1 known limits).
  2. INVD 잔여 차이 — INVD 는 "writeback 없는 무효화" 가 정상인데 host-safe 방법이
     없어 writeback+invalidate 로 **근사**(`docs/DETECTION-VECTORS.md:269-274`).
  3. kvmclock master-clock 을 주 clocksource 로 쓰는 게스트는 bounded 편차 가능.
  4. compile/boot 및 WBINVD 주변 실제 캐시-미스 delta 크기 **미검증**
     (`docs/r23-cpuid-tsc-fidelity-notes.md:166-170`).
- **판정**: 설계는 음수/고정 delta 와 WBINVD 평탄화를 제거하도록 되어 있으나,
  자동-off 경로·INVD 근사·런타임 미검증이 남는다(부분·실측 필요).

## 10. `RDMSR`/`WRMSR` 그룹

- **상태: 부분** (MSR 별로 상이)
- **근거(MSR 별)**:
  - `IA32_FEATURE_CONTROL 0x3A` — `ignore_msrs=0` + 선택적 #GP 위에,
    `patches/kvm/feature-control-init.patch`(R23.1)가 초기값을 모델링한다.
    `feature_control_init=1`(기본 false이며 `FEATURE_CONTROL_INIT=true` 선택 시, 빌드·설치
    성공 후 `options kvm feature_control_init=1` 기록)일 때 `vmx_vcpu_after_set_cpuid`
    이후 guest RDMSR 이 hidden-nested 프로필에서 `LOCKED`(0x1), nested VMX 노출
    프로필에서 `LOCKED|VMX_OUTSIDE_SMX`(0x5)를 반환한다. guest LOCK 이후 WRMSR 는
    upstream #GP 유지. 복원값 0은 리셋과 구분하지 못해 보존을 보장하지 않는다. SGX/SGX-LC/LMCE 등 예상 밖 능력 비트가 노출되면 fail-closed 로
    upstream 0 유지. `test-feature-control-init.sh` 17 checks + `msr-arch-fidelity-model.py`
    57 ok로 모델 검증했으며, 실제 `kvm.ko` 빌드/적재·게스트 RDMSR 실측은 미검증.
    AMD 는 0x3A 미구현으로 기존 #GP 유지.
  - `IA32_TSC_ADJUST 0x3B` — upstream 이 이미 충실(guest WRMSR→adjust_tsc_offset,
    RDMSR 반환, 단일 소켓 0). per-socket `tsc-adjust-multisocket.patch` 는 **R23 에서
    제거**(dead + unsound: env 가 커널에 전달된 적 없고 shadow 가 TSC-offset 과
    불일치)(`patches/kvm/README.md:49-64`, `modules/16`,
    `tests/msr-arch-fidelity-model.py`).
  - `IA32_DEBUGCTL 0x1D9` — **AMD** `svm-msr-fidelity.patch`: `!lbrv` 경로에서
    예약비트 검증 후 per-vCPU shadow 로 RDMSR 왕복 보존(`save.dbgctl` 미변경).
    **Intel** `intel-debugctl-fidelity.patch`(R23.1, `kvm_intel debugctl_fidelity=1`):
    upstream `vmx_set_msr`가 BTF/LBR 비트를 지우던 문제를 per-vCPU guest-visible
    shadow로 보완한다. XOR-3 read-back은 보존하되 VMCS에는 BTF를 절대 쓰지 않고
    LBR은 실제 LBR 가상화가 지원·활성일 때만 기록하며, BTF 단독 쓰기로 perf event를
    arm하지 않는다. host-initiated/migration·nested vmcs12 경로도 shadow를 운반한다.
    게이트 off이면 upstream과 동일하다. 정적/모델 43-check는 통과했고 실제 Intel
    실리콘 실측은 미검증이다(`patches/kvm/README.md` R23.1 항목).
  - `MSR_KVM_WALL_CLOCK_NEW 0x4b564d00` — 기본 hidden 프로필에서 `#GP`가 되려면
    `<kvm><hidden state='on'/></kvm>`와 `host-x86_64-cpu.kvm-pv-enforce-cpuid=on`이
    모두 필요하다. XML 가드(`stealthvm_pv_enforce_check_xml`)가 module 06 렌더링,
    module 07 define/start, module 29 coherence에서 둘 다 검증하며 끄는 설정을
    거부한다. 운영 체크리스트: `docs/pv-msr-enforce-checklist.md`.
  - `IA32_LSTAR 0xC0000082` — host-passthrough 에서 게스트 소유 syscall MSR 로
    **아키텍처적으로 왕복**(전용 shaping 없음). "IA32_LSTAR + HV-hidden contracts"
    로 계약만 명시(`install.sh:410`, `install.sh:271`).
  - `VM_CR 0xC0010114` — AMD `svm-msr-fidelity.patch`: guest read 에 SVM_LOCK(또는
    SVM_LOCK|SVM_DIS)를 OR 하여 CPUID 가 부인한 SVM 능력을 VM_CR 이 광고하지 않게.
    host-initiated(마이그레이션) read 는 raw 유지(`patches/kvm/README.md:154-165,
    183-185`). `vm_cr_fidelity` 기본 0.
  - `HV_X64_MSR_*`(0x40000000..0xFF) — 기본 `HV_POLICY=hidden` 에서 **부재**.
    features 모드일 때 `hv-msr-shape.patch`/`hv-persona-full.patch` 가 TLFS v5/v8
    corpus·per-seed hypercall page·VP_INDEX·TIME_REF_COUNT anchor 등 shaping
    (`docs/DETECTION-VECTORS.md:145-174`).
- **미해결**: 0x3A 초기값 모델과 0x3B/0x1D9/0xC0010114 효과는 패치된 kvm.ko 빌드·
  적재·게스트 실측이 남아 있다. LSTAR 는 전용 실측 없음(왕복 가정). HV MSR 는 hidden
  기본에서 미노출이므로 "Windows enlightenment 가 필요 없다"는 전제 하에서만 정합.
- **판정**: 각 MSR 이 upstream-faithful / 선택적 #GP / 초기값 gated 모델(0x3A) /
  AMD/Intel shadow / hidden 부재로 처리되어 **그룹 전체 일괄 "우회"가 아님**. 특히
  0x3A 의 "항상 0/unlocked" 지적은 조건부 초기값 모델로 해소됐지만 실기 검증은 남는다.

## 11. `VMCALL` / Hyper-V 하이퍼콜 인터페이스

- **상태: 부분 · 실측 필요**
- **근거**: `patches/kvm/vmcall-fallback-ud.patch`(`patches/kvm/README.md:130-153`)
  — 미인식 `VMCALL`(Intel)/`VMMCALL`(AMD)을 베어메탈처럼 **#UD** 로
  (`kvm_queue_exception(UD_VECTOR)`, RIP 미전진). 단 (a) -ENOSYS fallback 이고
  (b) Xen/HV 가 아니며 (c) KVM PV 시그니처(KVMKVMKVM) 없음(`kvm_cpuid.base==0`)
  일 때만. PV 광고 게스트는 upstream -ENOSYS 유지(strict no-op). 기본 하드닝
  프로필이 PV 를 숨기므로(`<kvm><hidden>`, kvm-pv-enforce-cpuid) 기본 활성.
  `stealthvm_vmcall_fallback_ud` 기본 0=upstream(`stealthvm.conf.example:445-470`).
  HV 하이퍼콜 표면은 features 모드일 때만(10 의 HV_X64_MSR_* 참조).
- **미해결**: 커널 빌드/부팅 후 실제 #UD 전달 **미검증**(실측 필요). HV
  하이퍼콜(하이드 기본) 은 베어메탈 목표에서는 오히려 미노출이 정답.
- **판정**: 기본 프로필(PV 숨김)에서 미인식 VMCALL #UD 로 베어메탈 정합을 목표.
  런타임 실측 전까지 부분.

## 12. `MOV CR0/CR3/CR4`, `SIDT/SGDT`, `SLDT/SMSW/STR`, `XGETBV`, `RDPMC`, `VMREAD`, `XBEGIN/XEND`

- **상태: 부분** (일부 벡터는 **미지원**)
- **근거/벡터별**:
  - `MOV CR0/CR3/CR4` — 아키텍처(CPL0 전용). 특별 shaping 불필요/없음.
    probe: `probe/x86-state/README.md:94`.
  - `SIDT/SGDT` — ring0 의 base/limit 은 게스트 OS 자신이 로드한 GDT/IDT 주소이며
    하이퍼바이저 주소가 아니다. CPL3 + UMIP 활성 시 KVM 이 반환하는 dummy 값은 물리
    UMIP 하드웨어 동작과 같은 방향이다. 따라서 임의 주소로 shaping 하는 것은 오히려
    게스트 OS·아키텍처와 모순되므로 **별도 shaping 이 필요하지 않다**(구조적 결함 아님).
    정적 검증은 `tests/cr-desc-aux-invariants-test.sh`, 실측은 `probe/x86-state` 로
    수행한다(`probe/x86-state/README.md:95,134-138`). 실제 guest 실측은 미검증.
  - `SLDT/SMSW/STR` — 아키텍처(`probe/.../README.md:96`), 특별 shaping 없음.
  - `XGETBV` — osxsave 조건부 ok/#UD(아키텍처, `README.md:97`).
  - `RDPMC` — 모델-aware fixed-counter: `stealthvm_pmu_fixed_counters`
    (`modules/15-pmu-lbr-hardening.sh`), `STEALTHVM_PROFILE` 코퍼스 기반, CPUID
    0xA.EDX[4:0]. `0`=KVM/QEMU 보고 값 유지. `patches/kvm/pmu-lbr.patch` 확장으로
    `stealthvm_pmu_fixed_counters>=4` + Intel PMU v5 이상 + host CPUID 0xA.ECX bit 3
    조건에서 **4번째 fixed counter(TOPDOWN.SLOTS, MSR 0x30C, RDPMC `0x40000003`)** 를
    실제로 제공한다. 조건이 맞지 않거나 AMD/PMU 비활성/hybrid host 이면 upstream
    3개 고정 카운터 동작을 보존한다. FIXED_CTR_CTRL 예약 마스크는
    `nr_arch_fixed_counters` 로 동적화(R9.1 B3). **남은 한계:** 실제 `kvm.ko` 빌드·
    적재·KVM guest RDPMC/PMI/perf 바인딩은 실측 미검증이며, 예시
    예시 `STEALTHVM_PERF_CAPS="0x6C7FA83"` 은 KVM 이 구현하지 않는 PERF_METRICS
    (bit 15)를 켜므로 Linux guest 가 `GLOBAL_CTRL[48]` 에서 #GP 를 받을 수 있다.
    `STEALTHVM_PERF_CAPS` 를 비우거나 bit 15 를 끈 값(예: `0x6C77A83`)을 사용해야 하며,
    그 경우 topdown-* 이벤트 대신 SLOTS 값만 읽을 수 있다.
  - `VMREAD` — VMX 밖 #UD, KVM 활성 CPU 에서 #GP/ok(`probe/.../README.md:100,
    126,148`). 아키텍처 거동.
  - `XBEGIN/XEND` — `lib/tsx-policy.sh`: 효과적 TSX_CTRL(0x122) bit0/bit1 에 맞춰
    guest CPUID RTM/HLE 를 disable 로 정합(sidechan-msrs/tsx-ctrl-write-shadow).
    **그러나 KVM 은 per-guest XBEGIN #UD 를 만들 수 없다**(per-VM VMCS TSX 제어
    부재; 레버는 호스트 전체 `IA32_TSX_CTRL.RTM_DISABLE` 뿐)
    (`lib/tsx-policy.sh:35-43,213-262`). → "CPUID RTM=0 인데 XBEGIN 성공" 은
    **호스트 TSX 가 실제로 off** 가 아닌 한 남는다(미지원).
- **미해결**: per-guest XBEGIN #UD(호스트 TSX active 시; 호스트 전역 TSX off 필요),
  공유 호스트의 물리 타이밍 동일성. RDPMC 4번째 fixed counter 와 CR/descriptor/
  XGETBV 정적 정합은 패치·모델 수준으로 해결됐지만 실기 KVM 빌드/부팅 실측이 남는다.
- **판정**: CR/descriptor/XGETBV 는 아키텍처상 정상이며 불필요한 shaping 을 하지 않는다.
  RDPMC 는 모델-aware 4-counter 확장 완료(실기 미검증). XBEGIN per-guest #UD 와 공유
  호스트 타이밍은 KVM 단독으로 해결 불가인 한계로 남는다.

## 13. TPM 측정부팅 / PCR[0..8] / Secure Boot / EK 인증서 체인 / 원격 attestation

- **상태: 부분**(제조사/EK/PCR0/SecureBoot) / **미지원**(진짜 벤더 서명 원격 attestation)
- **근거**: swtpm 제조사 위조(libtpms 재빌드로 `TPM_PT_MANUFACTURER`,
  설치 후 `tpm2_getcap` readback)(`README.md:117-118,155-156`,
  `modules/04-tpm-setup.sh`, `modules/13-tpm-timing-deep.sh`). EK 인증서 주입
  (`templates/tpm/ek-cert-inject.sh`, 기존 인증서는 백업을 검증한 뒤에만 교체), PCR0 reference
  (`templates/tpm/pcr0-reference.sh`), 응답 지연 주입기(`latency-inject.rs`).
  OVMF Secure Boot + TPM 2.0 + SMM(`modules/03-ovmf-build.sh`,
  `README.md:114-115`). guest 점검 `guest/verify.ps1` 8·9절
  (TPM Present/Ready/Manufacturer/SpecVersion, Secure Boot).
- **미해결(도구가 명시적으로 인정)**: swtpm 의 EK 는 **벤더 서명이 아니다**.
  `modules/04-tpm-setup.sh:138` — *"원격 attestation 대응이 필요하면 <제조사>
  서명 EK 인증서를 준비"*, `modules/13-tpm-timing-deep.sh:62` —
  *"TPM_EK_CERT_PATH 미설정 — 원격 attestation 대응 불가"*. TPM 점검 체인은 문서상
  **UNVERIFIABLE (DV-16)**(`docs/DETECTION-VECTORS.md:64-74`). 즉 제조사 CA 까지
  올라가는 EK 체인 검증·`TPM2_Quote` 서명 검증은 swtpm 만으로 통과 못 한다.
- **판정**: 제조사 문자열/SpecVersion/PCR0/Secure Boot 표면은 위조 가능(부분).
  **실제 벤더 서명 EK 체인과 원격 attestation 은 미지원** — 물리 TPM passthrough
  (단일 호스트 종속) 또는 운영자가 제조사 서명 EK 를 공급해야 한다. 이는 아래
  "KVM 단독 불가" 항목.
- **Intel SGX(선택적 passthrough, R23.1):** `SGX_MODE="passthrough"`는 Intel
  호스트의 SGX/VMX/LC, `kvm_intel.sgx`, `/dev/sgx_vepc`·`/dev/sgx_provision`,
  `CONFIG_X86_SGX_KVM`, libvirt ≥ 9.5.0을 사전 점검하고, libvirt 네이티브
  `<memory model='sgx-epc'>`로 EPC를 구성한다. 기본은 off이며, off에서 호스트가
  SGX를 노출하면 게스트 SGX CPUID를 숨긴다. **SGX는 에뮬레이션하지 않으므로
  SGX가 없는 호스트에서는 강제로 켤 수 없다.** 실제 SGX 호스트의 passthrough와
  enclave 실행은 미검증이며 `docs/sgx-passthrough.md`에 호스트 준비·한계를 정리했다.

## 14. ACPI 테이블 및 LAPIC 관측 (`DMAR`, `IVRS`, `WAET`, `APIC`, LAPIC MMIO)

- **상태: 부분 · 실측 필요 (WAET 정책 선택 가능, 네이티브 diff 도구 추가)**
- **근거**: `modules/09-qemu-acpi-hardening.sh` + `patches/qemu-acpi/*`
  (autovirt-base + v3..v18, QEMU **11.0.3** 고정). DMAR/IVRS 범위·Flags 는 env
  기반 v4/v5/v11/v16/v17, MADT x2APIC v7, OEM uniformity v10, BERT+PPTT v12,
  SRAT x2APIC v8. v18-waet-mode 패치는 `ACPI_WAET_MODE=keep|omit|native`에 따라
  `build_waet()`와 RSDT 등록을 조건부화하며 module 06이 도메인별 `<qemu:env>`로
  QEMU에 전달한다. `native`는 hardware manifest의 `acpi.present.WAET`를 읽고
  누락/비불리언이면 fail-closed다. `scripts/acpi/acpi-native-diff.py`가 실제
  네이티브/게스트 ACPI 덤프의 signature/OEM/length/checksum/hash 차이를 비교한다.
- **미해결/미검증**: **적용(apply)-전용 및 C 모델 검증**이다 — QEMU build·Meson·
  boot·실제 게스트 ACPI 덤프와 WAET omit의 Windows PM 타이머 영향은 **미검증**
  (`docs/kvm-build-validation.md:1-14,434-454`). 연구 문서는
  ACPI 지문이 *"줄어들 뿐 제거되지 않는다"* 고 명시
  (`docs/research/ACPI-SECURITY-ADDENDUM.md`), AutoVirt 베이스의 모순 persona·
  fw_cfg `"QEMU"`(port 0x510)·`OSYS` 버그 등 2차 상관 지문이 남을 수 있음
  (`docs/research/AUTOVIRT-ACPI-ANALYSIS.md:204`) — StealthVM 의 v* 패치가 일부를
  교정하지만 전면 제거는 주장하지 않는다. LAPIC MMIO 는 아키텍처(x2apic require,
  `modules/06:635`)로 특별 shaping 대상이 아님.
- **판정**: 테이블 표면 지문은 상당히 축소(부분)되나 전면 제거 주장 불가이며,
  런타임 ACPI 덤프 대조가 **실측 필요**.

## 15. 게스트 커널 이미지 상태 (`ntoskrnl.exe` / `securekernel.exe` / `hvix64.exe` / `hvax64.exe`, HVCI/VBS 신호)

- **상태: 게스트 이미지 의존** (KVM 단독 범위 밖)
- **근거**: 이 파일/상태는 **게스트 OS 내부**다. `hvix64.exe`(Intel)/`hvax64.exe`
  (AMD)는 게스트가 **중첩 Hyper-V / VBS** 를 켤 때만 존재하는 Hyper-V 하이퍼바이저
  이미지이고, `securekernel.exe`/HVCI 는 게스트 VBS 구성 산물이다. 호스트 KVM/QEMU
  는 어떤 커널 이미지가 깔리는지·VBS/HVCI on/off 를 **설정할 수 없다**. 간접 관측만:
  `guest/verify.ps1` 10b절(HV enlightenment counters 존재 여부).
  중첩 가상화 표면은 R12 `modules/32-hv-nested.sh`(sysfs `hv_*`, 기본 OFF)로
  관측/정합만(`conf/stealthvm.conf.d/32-hv-nested.conf`).
- **미해결**: 베어메탈 머신이 보일 법한 커널/VBS 상태를 호스트가 강제 불가. 게스트
  이미지 빌드(VBS 정책, 커널 바이너리)에서 결정된다.
- **판정**: 전적으로 게스트 이미지 의존. KVM 하드닝의 축이 아니며, QA 이미지 설계
  단계에서 다뤄야 한다.

---

## KVM 단독으로는 결코 보장할 수 없는 것 (정직한 범위)

1. **게스트 설치 에이전트 / 레지스트리 / 디바이스 이름 / 커널 이미지 상태**
   (축 3·4·15). 호스트가 아니라 게스트 OS 이미지와 `guest/*.ps1` 실행 여부에
   달렸다. 깨끗한 이미지 + cleanup.ps1 `-Apply` 로 다룰 수 있을 뿐이다.
2. **실제 벤더 서명 TPM EK / 원격 attestation**(축 13). swtpm EK 는 자가 서명이라
   제조사 CA 체인·`TPM2_Quote` 검증을 통과하지 못한다
   (`modules/04-tpm-setup.sh:138`, `modules/13-tpm-timing-deep.sh:62`). 물리 TPM
   passthrough(호스트 1:1 종속) 또는 운영자 공급 벤더 EK 가 유일한 길.
3. **호스트 TSX active 시 per-guest `XBEGIN` #UD**(축 12). per-VM VMCS TSX 제어가
   없어 KVM 은 게스트별로 XBEGIN 을 #UD 시킬 수 없다; 유일한 레버는 호스트 전체
   `IA32_TSX_CTRL.RTM_DISABLE`(= 호스트도 영향). 완전 패리티는 **호스트 TSX off**
   (microcode `tsx=off` / RTM fused off) 필요(`lib/tsx-policy.sh:35-43`).
4. **공유 호스트 타이밍**(축 8·9). VM-exit 비용·noisy-neighbor·스케줄링 지터는
   분포를 좁힐 수 있을 뿐 제거 불가; nested L2/HW TSC scaling/HV ref-TSC page 에선
   RDTSC 보정이 자동 off. 타이밍 판정은 문서상 UNVERIFIABLE(DV-16).
5. **하이브리드 P/E 정확 토폴로지**(축 6). upstream QEMU/libvirt 에 per-core-type
   스레드 수를 APIC ID(0x0B/0x1F)로 방출하는 경로가 없어 대칭 XML 로는 재현 불가 →
   strict fail-closed.
6. **커널-패치 의존 벡터의 런타임 효과**(축 7·9·11, 그리고 10 의 커널 측). 이
   환경은 `kvm.ko` 를 **빌드/부팅하지 못했다**; 표준 프로필은 설치 중 빌드
   (fail-closed)하나 compile/link/boot/hardware-timing 은 승인된 Linux 빌드
   호스트에서만 확정된다(`docs/r23-cpuid-tsc-fidelity-notes.md:162-173`).

---

## 운영자 검증 절차 (실측)

### A. `probe/x86-state` (신규 저수준 상태 프로브)
- 게스트에서 root 로: `bash tools/run-x86-state-probe.sh --output probe.jsonl`
  → CPL3 + CPL0 양쪽에서 CPUID/CR/SIDT/SGDT/SLDT/STR/SMSW/XGETBV/RDPMC/VMREAD/
  XBEGIN/MSR 거동을 JSONL 로 기록(`probe/x86-state/README.md:13-65`).
- **주의(도구 자체 명시)**: *"Not yet run on KVM or on real hardware"*. TCG 에뮬
  에서만 돌렸으므로 RDPMC 값·트랜잭션·VMREAD 완료·실 MSR 내용은 **첫 KVM 실행에서
  가장 먼저 확인**할 것; TCG 결과는 KVM 레퍼런스가 아니다
  (`probe/x86-state/README.md:11,198-218`).
- 네이티브(물리)에서도 같은 프로브를 떠서 **native-vs-guest JSONL 을 직접 대조**
  (`mov_cr3`/`sgdt.base`/카운터 값은 실행마다 바뀌므로 비교 제외,
  `probe/.../README.md:108-110`).

### B. 게스트 PowerShell
- `guest/verify.ps1`(관리자) — SMBIOS/WMI·ACPI·PCI·디스크·네트워크(MAC)·레지스트리·
  드라이버·TPM·Secure Boot·타이밍(QPC)·HV counters 10축. exit 0/1/2, 수집 실패는
  **UNKNOWN**(= 무음 통과 금지, `guest/verify.ps1`의 `Register-Unknown`).
- `guest/cleanup.ps1` — **기본 인벤토리(읽기 전용)**, 실제 제거는 `-Apply`;
  부팅-임계 virtio 저장소 드라이버는 항상 보존. 이벤트 로그 비우기
  (`-ClearEventLog`)와 WMI MOF 재컴파일(`-RecompileWmiMof`)은 `-Apply`에 들어 있지
  않은 별도 옵션이며 백업 폴더와 승인 번호가 필요하다.

### C. 네이티브 대비 직접 측정(예시 명령)
- `cpuid -1 -l 0x1f` / `-l 0xb` — 0x1F 가 0xB 와 동일 SMT/CORE 계층·INVALID 종료인지
  (`docs/r23-apic-topology.md:276-279`).
- `rdmsr 0x3A 0x3B 0x1D9 0xC0010114 0x606` — #GP/값 패턴, VM_CR SVM_LOCK 등.
- `iasl -d /sys/firmware/acpi/tables/DSDT && grep -cE 'PCNT|_E01|BOCHS|QEMU' DSDT.dsl`
  → 0 기대(`README.md` R8.1 D2b 검증).
- `perf stat -e msr/tsc_deadline_arm/ -I 1` — latency 히스토그램 multi-bin.
- CPUID/`WBINVD` 전후 RDTSC/RDTSCP delta 가 **음수가 아니고** cache-miss-dominated
  현실값인지(축 9, 하드웨어에서만 확정).
- 두 co-resident VM 에서 `rdmsr 0x40000020`(HV TIME_REF_COUNT) 이 boottime drift
  이상으로 달라지는지(features 모드 한정).

### D. 정적 게이트 (빌드/부팅 아님)
- `install.sh --self-check` — 13개 static 게이트(+opt-in chain-apply smoke). 트리
  없으면 tree-dependent 게이트가 exit 77(SKIP) → 집계 **exit 2 (INCOMPLETE, "완전
  통과 아님")**; RC=0 은 모든 전제 트리가 있을 때만
  (`docs/r24-release-notes.md:210-299`, `docs/kvm-build-validation.md:18-36`).
- 이들은 패치 텍스트/식별자/적용 순서만 본다 — **compile·link·boot·게스트 거동은
  검증하지 않는다**(`docs/kvm-build-validation.md:1-14`).

### E. 최종 주의
이 저장소 상태에서 확정된 것은 **정적 분석 · 모델 테스트 · pristine 트리 clean
적용(apply-only)** 뿐이다. 실제 `kvm.ko` 빌드/적재, 게스트 부팅, 실하드웨어 타이밍은
**수행되지 않았다**. 베어메탈 패리티 주장은 승인된 격리 Linux 빌드 호스트에서 위
A–C 를 실측해 확인해야 한다.
