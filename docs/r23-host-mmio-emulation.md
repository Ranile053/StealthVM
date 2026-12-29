# R23 ws2b — VFIO 테스트 디바이스용 KVM MMIO 판독 에뮬레이션 (Linux v6.6)

## 1. 개요

QA 랩에서 VFIO 로 할당한 테스트 디바이스의 게스트 MMIO **판독**을 결정적으로
재현하기 위한 **opt-in** 커널 기능이다. QA 운영자가 VM·(선택적) VFIO 디바이스·
게스트 물리 주소 구간·응답 바이트열(blob)을 등록하면, 등록 구간 안의 게스트
MMIO 판독은 등록된 blob 바이트를 반환하고, 등록되지 않은 구간은 기존 passthrough
동작을 그대로 유지한다. 다른 StealthVM 워크스트림이 만드는 바이너리 픽스처(예:
128/256바이트 블롭)를 테스트 게스트에 제공하기 위한 것이다.

기본값은 **OFF**다 (`CONFIG_KVM_VFIO_MMIO_EMU=n`, `HOST_MMIO_EMULATION="false"`).
하드웨어 호환성 테스트 픽스처 전용이며 표준 하드닝 프로필에서는 쓰지 않는다.

## 2. 구성 요소

| 레이어 | 파일 | 역할 |
|--------|------|------|
| 커널 패치 | `patches/host-mmio/0001-kvm-vfio-mmio-read-emulation.patch` | KVM 인커널 MMIO 판독 에뮬레이션 (아래 상세) |
| 패치 README | `patches/host-mmio/README.md` | 패치 요약·적용·앵커·전제 |
| 제어 도구 | `scripts/host/mmio_emulation_ctl.py` | blob 검증 + 규칙 register/get/list/unregister + JSON 매니페스트 (fail-closed) |
| 설치 모듈 | `modules/39-host-mmio-emulation.sh` | opt-in. 설정 규칙을 검증·스테이징, 매니페스트 생성 |
| 동작 모델 | `tests/mmio_emulation_model.py` | 커널 판독/쓰기 의미론의 순수 Python 모델 + self-test |
| 회귀 게이트 | `tests/check-host-mmio-emulation.sh` | 모델·도구·패치 앵커·git apply 검증 (exit 0/1/2/77) |
| 설정 | `stealthvm.conf.example` | opt-in 키 문서화 |

데이터 흐름(제어 평면과 데이터 평면 분리):

```
[blob 픽스처] ─▶ mmio_emulation_ctl.py (검증·스테이징)
                     │  rule-<handle>.json + manifest.json
                     ▼
            interface-dir  ──▶ 특권 applier (VM fd 보유)
                                   │ KVM_REGISTER_MMIO_READ_EMU ioctl
                                   ▼
            [KVM]  virt/kvm/mmio_emu.c  ──register──▶ KVM_MMIO_BUS (kvm_io_device)
                                                         ▲
   게스트 MMIO read ─▶ EPT/NPT fault ─▶ x86.c vcpu_mmio_read() ─▶ kvm_io_bus_read()
                                                         │ 등록 구간 → blob 반환(in-kernel)
                                                         └ 미등록 구간 → 기존 경로(userspace/VMM)
```

## 3. 선택한 커널 지점과 이유

### 3.1 KVM 인커널 MMIO 버스 (`KVM_MMIO_BUS`)

각 규칙을 `struct kvm_io_device` 로 만들어 stock 함수
`kvm_io_bus_register_dev()` 로 VM 의 `KVM_MMIO_BUS` 에 올린다. 근거는 실제 판독
경로다. x86 에서 EPT/NPT MMIO fault 는 다음을 거친다(pristine v6.6 확인):

- `arch/x86/kvm/x86.c:7260` `vcpu_mmio_read()`
- `arch/x86/kvm/x86.c:7270` `… && kvm_io_bus_read(vcpu, KVM_MMIO_BUS, addr, n, v)`

즉 KVM 은 MMIO 판독을 **userspace VMM 으로 내보내기 전에** 인커널 버스를 먼저
조회한다. 버스에 등록된 디바이스가 그 구간을 claim 하면 판독은 전적으로 인커널
에서 결정적으로 처리되고 VMM/디바이스까지 가지 않는다. 이는 인커널
ioapic/pit/coalesced-MMIO 가 쓰는 바로 그 메커니즘이므로, 패치는 실존·안정
심볼에만 앵커한다. 수명·소유권 모델은 `virt/kvm/coalesced_mmio.c` 를 그대로
따른다(자체 리스트 + `kvm_io_bus_register_dev` + `.destructor`).

### 3.2 대안 1 — VFIO BAR fault 경로

VMM 이 BAR 접근을 트랩하면 `pread(vfio_fd, …)` 가
`drivers/vfio/pci/vfio_pci_core.c:1564 vfio_pci_core_read()` →
`vfio_pci_rw()` → `drivers/vfio/pci/vfio_pci_rdwr.c:227 vfio_pci_bar_rw()`
로 처리된다. 여기에 훅을 걸어 등록 BAR 오프셋 구간의 판독을 blob 으로 가로챌
수도 있다. 선택하지 않은 이유:

- 디바이스 fd + BAR 오프셋 축이라 과제의 1차 식별자인 **GPA 구간**과 직접
  대응하지 않는다(별도 BAR→GPA 매핑 추적 필요).
- 접근이 VMM 의 `pread` 로 들어와야만 동작한다 — 이 역시 **트랩되는** 구간에서만
  성립하므로, KVM_MMIO_BUS 대비 전제조건 이점이 없다.
- KVM 경로가 더 상위에서 가로채므로(VMM 의 VFIO 핸들러에 도달하기 전),
  "KVM MMIO exit 와 정합" 요구에 더 정확히 부합한다.

이 경로는 전제조건 설명을 위한 교차 근거로만 사용한다(§7).

### 3.3 대안 2 — configfs/sysfs vs ioctl

규칙은 특정 VM(그리고 그 VM 의 MMIO 버스·주소공간)에 매여야 하고, 수명이 VM
생명주기와 묶여야 한다. v6.6 KVM 의 VM 범위 제어면은 **VM fd 에 대한 ioctl** 이
관례다(`kvm_vm_ioctl`, 예: `KVM_REGISTER_COALESCED_MMIO`). 전역 configfs/sysfs
노드는 (a) 어느 VM 인지 식별이 모호하고 (b) VM close 자동 정리가 자연스럽지
않다. 따라서 VM fd ioctl 3종을 `kvm_vm_ioctl` 의 `CONFIG_KVM_MMIO` 블록 바로 뒤
(자체 `#ifdef CONFIG_KVM_VFIO_MMIO_EMU`)에 추가했다. 구현 TU 는 기능이 arch
중립(MMIO 버스가 generic)이므로 `virt/kvm/` 에 둔다.

## 4. 규칙 수명주기

- **등록** `KVM_REGISTER_MMIO_READ_EMU`:
  `kvm_vm_ioctl_register_mmio_read_emu()` 가 검증(§6) → `kzalloc`(blob flex
  array) → `copy_from_user` → `slots_lock` 획득 → 기존 규칙과 겹침 검사 →
  `kvm_io_bus_register_dev(kvm, KVM_MMIO_BUS, base, size, &rule->dev)` →
  `list_add_tail` → 0 이 아닌 핸들 반환(out 파라미터).
- **해제** `KVM_UNREGISTER_MMIO_READ_EMU`: `slots_lock` 아래 핸들로 규칙을 찾아
  `kvm_io_bus_unregister_dev()` 호출. 이 함수는 축소된 버스를 설치하고
  `synchronize_srcu_expedited(&kvm->srcu)` 로 유예기간을 기다린 뒤
  `.destructor`(=`mmio_emu_destructor`, `list_del`+`kfree`)를 호출한다. 따라서
  진행 중이던 판독자가 해제된 규칙을 참조할 수 없다(use-after-free 방지).
- **VM close 자동 정리**: `kvm_destroy_vm()`(`virt/kvm/kvm_main.c:1301`)은
  1316–1322 에서 모든 버스를 `kvm_io_bus_destroy()` 하며, 이때 각 디바이스의
  `.destructor` 가 호출되어 규칙이 `list_del`+`kfree` 된다. 리스트 헤드는
  `struct kvm` 에 내장되어 VM 과 함께 해제되므로 별도 teardown 이 필요 없다
  (coalesced_mmio 와 동일 계약).
- **동시성**: 리스트·핸들 카운터는 `slots_lock`(mutex) 아래에서만 변경된다.
  핫 경로(read/write)는 버스의 SRCU 아래에서 호출되고, 규칙과 blob 은 등록 후
  불변이므로 추가 락이 없다.
- **핸들**: 0 이 아닌 `u32`. 카운터 증가 + 현재 사용 중 핸들 회피로 유일성 보장.

## 5. 판독/쓰기 흐름과 정책

판독 핸들러 `mmio_emu_read()`:

- 접근 `[addr, addr+len)` 이 등록 구간 `[base, base+size)` 에 **완전히 포함**될
  때만 serve 한다. 1/2/4/8바이트 어떤 `len` 이든 `mmio_emu_fill()` 로
  `blob[off…]` 를 바이트 단위로 채운다. KVM 에뮬레이터가 이 raw 바이트에서
  리틀엔디안 스칼라를 조립하므로, blob 은 "게스트가 각 오프셋에서 관찰할 그대로의
  바이트"다(엔디안 변환 로직 불필요).
- **경계 교차**(구간 안에서 시작해 밖으로 넘어가는 접근)는 `-EOPNOTSUPP` 로
  거부 → 버스가 거래 전체를 기존 경로로 떨어뜨린다. 반쪽만 에뮬레이트한 값을
  절대 반환하지 않는다(fail-safe).
- **길이 초과**(구간이 blob 보다 긺): `blob_len` 이후 바이트는 기본 `0`
  (zero-fill), `KVM_MMIO_READ_EMU_REPEAT` 이면 `blob[pos % blob_len]`(wrap).

쓰기 핸들러 `mmio_emu_write()`:

- `KVM_MMIO_READ_EMU_WRITE_PASSTHROUGH` 이면 항상 `-EOPNOTSUPP`(기존 경로로 →
  VMM/디바이스).
- 아니면 구간 안 쓰기는 수용 후 폐기(`return 0`) — 결정적 read-only 픽스처 의미.
  경계 교차 쓰기는 판독과 동일하게 fall-through.

## 6. UAPI (`include/uapi/linux/kvm.h`)

```c
struct kvm_mmio_read_emu {
    __u64 gpa;         /* in: 에뮬레이트 구간의 게스트 물리 base */
    __u64 size;        /* in: 구간 길이(byte) */
    __u64 blob_addr;   /* in: 응답 바이트의 __user 포인터(register) /
                        *     GET 의 출력 버퍼(선택) */
    __u64 blob_len;    /* in/out: blob_addr 의 유효 바이트 수 */
    __u64 bar_offset;  /* in: 참고용 VFIO BAR 내 오프셋 */
    __s32 vfio_fd;     /* in: 구간이 속한 VFIO 디바이스 fd, 또는 -1 */
    __u32 bar_index;   /* in: 참고용 VFIO_PCI_BARx 인덱스, 또는 ~0 */
    __u32 flags;       /* in: KVM_MMIO_READ_EMU_* */
    __u32 handle;      /* out: 핸들(register) / in: 대상(get/unreg) */
    __u64 reserved[2]; /* 0 이어야 함 */
};

#define KVM_MMIO_READ_EMU_REPEAT            (1 << 0)
#define KVM_MMIO_READ_EMU_WRITE_PASSTHROUGH (1 << 1)

#define KVM_REGISTER_MMIO_READ_EMU   _IOWR(KVMIO, 0xd2, struct kvm_mmio_read_emu)
#define KVM_UNREGISTER_MMIO_READ_EMU _IOW(KVMIO,  0xd3, struct kvm_mmio_read_emu)
#define KVM_GET_MMIO_READ_EMU        _IOWR(KVMIO, 0xd4, struct kvm_mmio_read_emu)
```

ioctl 번호 `0xd2`–`0xd4` 는 pristine v6.6 에서 미사용(최고 stock 번호는
`KVM_S390_ZPCI_OP` = `0xd1`).

## 7. 안전성 / 검증 (fail-closed 거부 규칙)

| 조건 | 결과 |
|------|------|
| `size == 0` 또는 `blob_len == 0` | `-EINVAL` |
| `blob_len > size` | `-EINVAL` |
| `size > 16 MiB`(`KVM_MMIO_EMU_MAX_SIZE`) 또는 `> INT_MAX` | `-EINVAL` |
| `blob_len > 64 KiB`(`KVM_MMIO_EMU_MAX_BLOB`) | `-EINVAL` |
| `gpa` 또는 `size` 가 8바이트 미정렬 | `-EINVAL` |
| `gpa + size` u64 wrap | `-EINVAL` |
| 미지원 flag 비트 / `reserved[]` 비영 | `-EINVAL` |
| 기존 규칙과 구간 겹침 | `-EEXIST` |
| `vfio_fd >= 0` 인데 열린 fd 아님 | `-EBADF` |

- `vfio_fd` 는 운영자 bookkeeping 으로만 쓰며 **레퍼런스를 잡지 않는다**(잡으면
  디바이스 close 를 막음). `bar_index`/`bar_offset` 도 참고값.
- 커널 로그에 blob 바이트를 출력하지 않는다(민감정보 최소화).

## 8. 지원 / 미지원 범위와 전제조건 (MVP)

**지원**
- KVM 으로 트랩되는 게스트 물리 MMIO 구간의 판독 에뮬레이션.
- 구체적으로: vfio-pci BAR 를 VMM 이 `x-no-mmap=on` 으로 매핑했거나,
  `VFIO_REGION_INFO_FLAG_MMAP`(`include/uapi/linux/vfio.h:276`) 이 없는 영역.
- VM close 시 모든 규칙 자동 정리.

**미지원 / 한계 (전제조건)**
- **mmap 된 BAR 는 가로채지 못한다.** mmap 된 BAR 는 CPU 가 EPT/NPT 로 디바이스
  메모리를 직접 접근하므로 KVM 도 VFIO 드라이버도 개별 판독을 보지 못한다. 이는
  설계상 한계이지 버그가 아니다 — 트랩되는 구간을 쓰도록 VMM 을 구성해야 한다.
- **디바이스 close 자동 정리는 미지원.** 규칙 수명은 VM 과 명시적 해제에만
  매인다. blob 은 자기완결적 스냅샷이라 VFIO 디바이스 생존 여부와 무관하며,
  디바이스가 먼저 사라져도 use-after-free 가 없다(안전). VFIO 디바이스 close 에
  규칙을 자동 연동하려면 VFIO 레퍼런스 보유 + release notifier 가 필요한데, 이는
  v6.6 에서 이 용도로 깔끔히 export 되어 있지 않아 MVP 범위에서 제외했다.
- **판독만.** 쓰기는 drop 또는 passthrough 정책만 제공(쓰기값 저장/반영 없음).
- 구간/ blob 상한(16 MiB / 64 KiB)은 테스트 픽스처 규모 기준의 bounded 값.

## 9. 빌드 · 등록 절차

### 9.1 커널

```sh
cd <linux-6.6>
git apply -p1 <repo>/patches/host-mmio/0001-kvm-vfio-mmio-read-emulation.patch
scripts/config --enable CONFIG_KVM_VFIO_MMIO_EMU
make olddefconfig
make -j"$(nproc)" M=virt/kvm      # arch/x86/kvm 포함 통상 빌드
```

### 9.2 사용자 공간 (검증·스테이징)

```sh
# 단독 사용 (interface-dir 주입 → 어느 호스트에서나 단위 테스트 가능)
python3 -I scripts/host/mmio_emulation_ctl.py --interface-dir /run/stealthvm/mmio-emu \
    register --gpa 0xfe000000 --size 128 --blob fixtures/dev-id-128.bin \
             --sha256 <hex> --vfio-fd 9 --bdf 0000:65:00.0 --bar 0 --flags repeat
python3 -I scripts/host/mmio_emulation_ctl.py --interface-dir /run/stealthvm/mmio-emu list
python3 -I scripts/host/mmio_emulation_ctl.py --interface-dir /run/stealthvm/mmio-emu manifest

# 모듈 경유 (opt-in): stealthvm.conf 에서
#   HOST_MMIO_EMULATION="true"
#   HOST_MMIO_EMULATION_RULES=( "gpa=0xfe000000 size=128 blob=fixtures/..." ... )
bash modules/39-host-mmio-emulation.sh
```

### 9.3 커널 등록(개념) — 특권 applier

제어 도구/모듈은 규칙을 검증·스테이징만 한다. 실제 커널 등록은 VM fd 를 쥔
applier(VMM 훅)가 매니페스트를 읽어 ioctl 로 수행한다:

```c
struct kvm_mmio_read_emu e = {
    .gpa = 0xfe000000, .size = 128,
    .blob_addr = (uintptr_t)blob, .blob_len = 128,
    .vfio_fd = dev_fd, .bar_index = 0, .flags = KVM_MMIO_READ_EMU_REPEAT,
};
ioctl(vm_fd, KVM_REGISTER_MMIO_READ_EMU, &e);   /* e.handle 반환 */
```

## 10. 정적 / 모델 테스트 결과

`tests/check-host-mmio-emulation.sh` (이 환경에서 실행):

- **A. 동작 모델** `tests/mmio_emulation_model.py` self-test **35/35 통과** —
  1/2/4/8바이트 판독, 경계 교차 fall-through, zero-fill/REPEAT, 쓰기
  drop/passthrough, 다중 비겹침, 겹침·0길이·초과·정렬위반·blob>size·미지원 flag
  거부, 해제 후 미매칭, 미등록 passthrough.
- **B. 제어 도구 왕복** register/list/get/manifest/unregister + 매니페스트
  rule_count 확인, 그리고 fail-closed 거부(overlap, 정렬, 16MiB 초과, 미지원
  flag, sha256 불일치, blob-len 불일치, 없는 핸들 get/unregister) 전부 통과.
- **C. blob 변환 일치** 도구가 기록한 바이트 == 픽스처 파일 == 모델 `fill()`.
- **D. 패치 심볼** 패치가 실존 심볼/ioctl 을 참조(`kvm_io_bus_register_dev`,
  `KVM_MMIO_BUS`, `KVM_REGISTER_MMIO_READ_EMU`, `struct kvm_mmio_read_emu`,
  `CONFIG_KVM_VFIO_MMIO_EMU` 등) 확인.
- **E. pristine v6.6 앵커 + git-apply** (`STEALTHVM_PRISTINE_LINUX` 지정 시):
  앵커 심볼이 pristine 에 존재하고(`struct kvm_io_device`, `KVM_MMIO_BUS`,
  `kvm_io_bus_register_dev/unregister_dev`, `kvm_coalesced_mmio_init`,
  `coalesced_mmio_destructor`, x86.c `kvm_io_bus_read`), `git apply --check -p1`
  이 **통과**. 트리 미지정 시 이 부분만 77(SKIP), 나머지는 통과.

패치 적용 검증(별도 수행): pristine v6.6 사본에 `git apply -p1 --check` 및
`patch -p1 --dry-run -F0` 모두 **통과**, 적용 결과가 생성 트리와 바이트 동일.

기존 게이트 baseline 비교:

| 게이트 | baseline(변경 전) | 변경 후 |
|--------|------------------|---------|
| `conf-example-lint.sh` | PASS (0) | PASS (0) |
| `check-stealthvm-env-collisions.sh` | SKIP (77, `patches/qemu-acpi` 없음=트림) | SKIP (77, 동일) |
| `check-shell-safety.sh` | **FAIL (1)** — 기존 `install.sh:799` 구문오류 | PASS (0) |

`install.sh:799` 의 `--consistency check)` 는 따옴표 없는 공백을 가진 case
패턴이라 bash 구문 오류였고(파일 전체가 `bash -n` 실패), 이는 본 작업과 무관한
**기존 결함**이었다. shell-safety 게이트와 self_check 와이어링을 막으므로,
문서화된 2-토큰 CLI(`--consistency check`)를 보존하며 최소 수정했다(§보고서).

## 11. 실기 미검증 항목 (명시)

이 환경에는 커널 툴체인·`/dev/kvm`·libvirt/QEMU·GPU/VFIO 하드웨어가 없다. 다음은
**실행 미검증**이며 소스 수준 검토로만 보장한다:

- 커널 **빌드**(컴파일·링크) — `make` 미수행.
- `kvm.ko` **적재** 및 ioctl 동작 — 모듈 로드/ioctl 미수행.
- 실제 게스트에서의 **MMIO exit → 버스 조회 → blob 반환** 런타임 경로.
- vfio-pci 트랩 구간에서의 end-to-end 결정성.

정적으로 보장되는 것: 패치가 pristine v6.6 에 깨끗이 적용되고(앵커 실존),
사용 심볼이 해당 헤더에 존재하며, 판독/쓰기/검증 의미론이 모델·도구 테스트로
일관됨.

