# KVM 소스 패치 (R5)

**대상**: Linux 커널 v6.6+ `arch/x86/kvm/` (StealthVM 모듈 08 이 커널 소스 트리를 `$BUILD_DIR/kvm` 으로 flat-copy)
**적용자**: `modules/15-pmu-lbr-hardening.sh::apply_r5_kvm_patches` (library 모드로 모듈 08 에서 호출)
**의존**: `PMU_LBR_HARDENING="true"` + `KVM_PATCH="true"`

## 패치 목록

- `mtrr-shaping.patch` — `arch/x86/kvm/mtrr.c`
  - `kvm_mtrr_get_msr` MSR 0xFE (MTRRCAP) 에 VCNT / SMRR / WC 비트 shaping
  - R5.1: vendor-matched (AMD Zen2+ WC=1, Intel SKL+ VCNT=10)
- `smm-latency.patch` — `arch/x86/kvm/smm.c`
  - `enter_smm` 에 heavy-tail multi-modal jitter 삽입
  - R5.1: 85% fast (5-15us) + 10% medium (50-200us) + 5% slow (500-2000us)
  - sleep-legal context (local_irq_disable 이전)
- `pmu-lbr.patch` — `arch/x86/kvm/pmu.c` + `arch/x86/kvm/vmx/pmu_intel.c`
  - MSR 0x345 (IA32_PERF_CAPABILITIES) shaping — 브랜드별 micro-arch 값
  - MSR 0xCE (PLATFORM_INFO) + 0x1AD (TURBO_RATIO_LIMIT) 생성 — SKU 매칭
  - `enable_lbrv` module_param: AMD/SVM 전용 (Intel 호스트에서는 lbrv on 효과를 CPUID.7.EDX + DEBUGCTL 로 대신)

## 적용 방식 (R5.1 fix)

`apply_r5_kvm_patches` 는 다음과 같이 작동합니다:

1. `cp -al $BUILD_DIR/kvm $shim/arch/x86/kvm` (하드링크 복사 — cross-FS 시 `cp -a` 폴백)
2. 각 패치에 대해:
   - `patch --dry-run -p1 -d $shim < <patch>` 로 사전 확인
   - 성공 시 `patch -p1 -d $shim < <patch>` 로 실제 적용
   - 실패 시 `log_warn` 후 다음 패치로 (no die)
3. `cp -a $shim/arch/x86/kvm/. $BUILD_DIR/kvm/` 로 결과 복사

**과거 R5 버그**: `$shim/{a,b}/arch/x86/kvm` 심볼릭 링크 레이아웃 — `patch -p1` 은 a/ 접두를 벗기고 `arch/x86/kvm/...` 를 $shim 바로 아래에서 찾았으므로 모든 패치가 조용히 실패. R5.1 에서 수정.

## 알려진 drift

- v6.13+ 커널 함수명 변경 가능 (`kvm_mtrr_get_msr` → `kvm_mtrr_get_mtrrcap` 등)
- `--fuzz=3 -F3` 으로 함수 리팩토링 일부 흡수
- 실패 시 `log_warn` 로만 보고하므로, 커널 메이저 업데이트 후에는 반드시 패치 리베이스 확인
