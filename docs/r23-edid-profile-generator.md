# R23 B-1 — VM별 HDMI 더미 EDID 디스플레이 프로파일 생성기

GPU passthrough QA 랩은 물리 GPU에 HDMI 더미 플러그를 꽂아 헤드리스로 운용한다.
여러 테스트 VM이 같은 더미 EDID를 그대로 받으면 디스플레이 신원이 전부 동일해져
다중 VM 픽스처를 구분할 수 없다. 이 기능은 **물리 더미 플러그의 기저 EDID를 받아,
VM에 할당된 GPU 시리얼을 신원 시드로 사용해 VM별로 결정적이고 EDID 1.4 / CTA-861
규격에 유효한 모니터 신원을 재작성**한다.

- 엔진: `scripts/edid/vm_edid_profile.py` (Python 3, 표준 라이브러리만, 외부 의존성 없음)
- 운영 모듈: `modules/40-edid-profile.sh` (opt-in, 기본 비활성)
- 설정: `stealthvm.conf.example` 의 "R23 B-1" 블록
- 테스트: `tests/check-edid-profile.sh` + `tests/edid-profile-model.py`

이 워크스트림은 **호스트 커널 패치를 포함하지 않는다**(별도 워크스트림). 산출물은
호스트 소비자용 파일이다(아래 §5 참조).

---

## 1. EDID 1.4 / CTA-861 레이아웃

생성기가 파싱·재작성하는 범위다. 바이트 오프셋은 업스트림 `qemu-11.0.3
hw/display/edid-generate.c` 와 교차검증했다.

### 1.1 기본 블록 (128바이트)

| 오프셋 | 크기 | 필드 | 비고 |
|---|---|---|---|
| 0–7 | 8 | 헤더 | 고정값 `00 FF FF FF FF FF FF 00` |
| 8–9 | 2 | 제조사 PNP ID | 5비트×3 압축, **big-endian**. `c = ((code>>shift)&0x1f)+'@'` |
| 10–11 | 2 | 제품 코드 | **little-endian** 16비트 |
| 12–15 | 4 | 시리얼 번호 | **little-endian** 32비트 (0 = 미사용) |
| 16 | 1 | 제조 주(week) | 1–54 유효, 0/0xFF 특수 |
| 17 | 1 | 제조 연도 | `1990 + 바이트값` |
| 18–19 | 2 | EDID 버전/리비전 | 1.3 = `01 03`, 1.4 = `01 04` |
| 20 | 1 | 비디오 입력 정의 | 디지털=bit7 |
| 21–24 | 4 | 화면 크기/감마/기능 | |
| 25–34 | 10 | 색도 좌표 | |
| 35–53 | 19 | 기본/표준 타이밍 | |
| 54–71 | 18 | 디스크립터 #1 | |
| 72–89 | 18 | 디스크립터 #2 | |
| 90–107 | 18 | 디스크립터 #3 | |
| 108–125 | 18 | 디스크립터 #4 | |
| 126 | 1 | 확장 블록 수 N | |
| 127 | 1 | 체크섬 | 블록 128바이트 합 mod 256 == 0 |

**디스크립터 판별**: 바이트 `[o:o+2]`(픽셀 클럭 LE16)가 0이면 **디스플레이
디스크립터**(바이트 `[o+3]` = 태그), 0이 아니면 **상세 타이밍 디스크립터**(DTD).

디스플레이 디스크립터 태그:

| 태그 | 의미 | 본 기능 취급 |
|---|---|---|
| `0xFF` | 제품 시리얼 문자열(ASCII) | **재작성 대상** |
| `0xFC` | 제품명(ASCII) | 보존 |
| `0xFE` | 비규격 ASCII 문자열 | 보존 |
| `0xFD` | 디스플레이 범위 제한 | 보존 |
| `0xF7` | 추가 표준 타이밍 | 보존 |
| `0x10` | 더미(미사용 슬롯) | 0xFF 없을 때 재사용 가능 |

ASCII 텍스트 디스크립터는 바이트 `[o+5:o+18]`(13바이트)에 내용을 담고, 13바이트
미만이면 `0x0A`(개행)로 종단한 뒤 `0x20`(공백)으로 패딩한다(QEMU 동작과 동일).

### 1.2 CTA-861 확장 블록 (128바이트, N개)

| 오프셋 | 필드 | 비고 |
|---|---|---|
| 0 | 확장 태그 | CTA-861 = `0x02` |
| 1 | CTA 리비전 | 보통 3 |
| 2 | DTD 시작 오프셋 `d` | `4`=데이터블록 없음, `0`=DTD 없음 |
| 3 | 플래그 | bit7 underscan, bit6 basic audio, bit5/4 YCbCr, bits3-0 native DTD 수 |
| 4 … d-1 | 데이터 블록 모음 | 각 블록: 상위 3비트=태그, 하위 5비트=길이 |
| 127 | 체크섬 | 합 mod 256 == 0 |

데이터 블록 태그: 1=오디오, 2=비디오, 3=벤더(HDMI VSDB = IEEE OUI `00-0C-03`),
4=스피커 배치. 생성기는 CTA 블록을 **바이트 단위로 보존**하되, 파싱으로
오디오/HDMI VSDB 존재 여부를 매니페스트에 기록한다.

---

## 2. VM별 파생 알고리즘

```
msg    = "stealthvm-edid-v1" \0 <GPU시리얼> \0 <VM_NAME> \0 <VM_UUID>
digest = HMAC-SHA-256(key = <비밀 시드>, msg)

시리얼 32비트 = little-endian(digest[0:4]) 또는 0이면 1
시리얼 문자열 = "VMQA-" + base32(digest[4:12])[:7]   (총 ≤ 12바이트)
```

- **키가 비밀 시드**이므로, 시드를 모르면 GPU 시리얼·VM 식별자를 알아도 결과를
  예측할 수 없다(HMAC). 도메인 분리 태그 `stealthvm-edid-v1` 로 버전을 고정한다.
- **결정성**: 같은 `(시드, GPU 시리얼, VM_NAME, VM_UUID)` → 항상 같은 바이트.
- **발산**: 넷 중 하나라도 다르면 → 다른 시리얼/다른 EDID.
- 시리얼 문자열 접두사 `VMQA-`(VM QA 랩)는 식별용 고정 태그다. base32(RFC 4648,
  A–Z 2–7)만 쓰므로 공백·개행이 없어 13바이트 텍스트 디스크립터에 안전하게 들어간다.

### 2.1 재작성 규칙 (보존 원칙)

재작성하는 바이트는 **단 두 곳**이다:

1. 32비트 시리얼 번호 — 기본 블록 바이트 12–15 (LE)
2. `0xFF` 시리얼 문자열 디스크립터의 텍스트(18바이트 슬롯)

그 외 **전부 보존**: 제조사 PNP ID, 제품 코드, 제품명(0xFC), 픽셀 클럭/타이밍,
기능 플래그, 색도 좌표, 주/연도, 그리고 **모든 CTA-861 확장 블록(오디오 데이터
블록·HDMI VSDB 포함)을 바이트 단위로 보존**한다. 모델 테스트가 "변경된 오프셋은
{12–15} ∪ {0xFF 슬롯} ∪ {127 체크섬}뿐"임을 바이트 비교로 검증한다.

**0xFF 디스크립터 슬롯 선정**:
1. 기존 `0xFF` 디스크립터가 있으면 그 자리를 재작성(`rewritten`).
2. 없으면 더미(`0x10`) 또는 완전 0인 미사용 슬롯을 재사용(`replaced-dummy` /
   `added-empty-slot`).
3. 네 슬롯이 전부 타이밍/제품명/범위/ASCII 로 차 있으면 **유효 데이터 덮어쓰기를
   거부하고 fail-closed**.

**주/연도 정책**: 기본적으로 기저 EDID 값을 **보존**한다(실물 더미 플러그의
주/연도는 이미 유효하므로 임의 변경은 불필요). 매니페스트에
`week_year_policy: "preserved-from-base"` 로 근거를 남긴다. 파싱 단계에서 week가
1–54·0·0xFF 범위를 벗어나면 손상 입력으로 fail-closed.

### 2.2 체크섬/검증

- 기본 블록 재작성 후 바이트 127을 `(0x100 - (합[0:127] & 0xFF)) & 0xFF` 로
  재계산 → 합 mod 256 == 0.
- 확장 블록은 수정하지 않으므로 체크섬은 이미 유효(파싱 시 검증됨).
- 재작성 직후 **내장 파서로 전체 EDID를 다시 검증**(헤더·확장 태그·모든 블록
  체크섬·총 길이 `128*(1+N)`·시리얼 라운드트립). 실패 시 fail-closed.

손상 입력은 모두 fail-closed: 헤더 불일치, 블록 체크섬 불일치, 길이 불일치, 선언
확장 수와 실제 길이 불일치, 확장 블록 체크섬 불일치.

---

## 3. 원본 EDID / 시리얼 보존 · 비밀 처리

- **원본 GPU 시리얼은 평문으로 남기지 않는다.** 출력 EDID에는 *파생* 시리얼만
  기록되므로 원본은 들어가지 않는다(구조적 보장). 매니페스트에는
  `gpu_serial_sha256`(전체 해시)과 `gpu_serial_masked`(해시 앞 12자)만 기록한다.
- **비밀 시드**도 평문 미기록. 매니페스트에 `seed_fingerprint`(SHA-256 앞 16자)만.
- 운영 모듈은 로그에 `sha256:<12자>` 마스킹만 출력한다(원본 금지).
- 모듈은 시드/시리얼을 **0600 임시 파일**로 엔진에 전달해 프로세스 목록(argv)
  노출을 피하고, 성공/실패 모든 경로에서 임시 파일을 삭제한다.
- 추가 방어(부분문자열 가드): 현실적 길이(≥4자)의 원본 시리얼이 출력 EDID/
  매니페스트에 평문으로 존재하면 fail-closed. (1–3자 토큰은 임의 블롭에 우연히
  존재하므로 검사에서 제외 — 실제 하드웨어 시리얼이 아님. 1차 보장은 어디까지나
  "파생 시리얼만 기록"하는 구조이며, 부분문자열 가드는 보조 수단이다.)

---

## 4. 설정 / 사용법

### 4.1 설정 키 (`stealthvm.conf`)

| 키 | 기본값 | 설명 |
|---|---|---|
| `EDID_PROFILE_ENABLE` | `false` | opt-in. true/1 일 때만 모듈 40 동작 |
| `EDID_DUMMY_CONNECTOR` | `auto` | `auto`=`/sys/class/drm/card*-HDMI-A-*/edid` 스캔, 또는 특정 커넥터 |
| `EDID_BASE_FILE` | (빈값) | 명시 기저 EDID 파일(설정 시 커넥터 자동 탐색보다 우선) |
| `GPU_SERIAL_SOURCE` | `auto` | `override`\|`nvidia-smi`\|`sysfs`\|`auto` |
| `GPU_SERIAL_OVERRIDE` | (빈값) | 운영자 제공 시리얼(비밀) |
| `GPU_SERIAL_SYSFS_PATH` | (빈값) | sysfs 조달용 명시 경로 |
| `EDID_OUTPUT_DIR` | `/opt/stealthvm/edid` | 산출물 디렉터리(0755) |
| `EDID_SEED_FILE` | (빈값) | 비밀 시드 파일 |
| `STEALTHVM_EDID_SEED` / `STEALTHVM_SEED` | (빈값) | 시드(파일 다음 우선순위) |

**GPU 시리얼 조달 우선순위/실패 정책** (`auto`):
`override` → `nvidia-smi --query-gpu=serial --format=csv,noheader` → `sysfs`.
컨슈머 GeForce는 nvidia-smi가 빈 값/`N/A`/`[Not Supported]`를 흔히 반환하므로
미조달로 간주하고 다음 소스로 넘어간다(사실상 `GPU_SERIAL_OVERRIDE` 필요).
컨슈머 GPU는 표준 시리얼 sysfs 노드가 없어 `GPU_SERIAL_SYSFS_PATH` 명시가 필요하다.
어떤 소스도 값을 못 주면 fail-closed.

**비밀 시드 우선순위**: `EDID_SEED_FILE` > `STEALTHVM_EDID_SEED` > `STEALTHVM_SEED`.
하나도 없으면 fail-closed(추측 가능한 신원 생성 거부).

### 4.2 산출물

- `<EDID_OUTPUT_DIR>/<VM_NAME>.edid` (0644) — VM별 EDID 바이너리
- `<EDID_OUTPUT_DIR>/<VM_NAME>.manifest.json` (0640) — 입력 출처, 파생 방식/해시,
  파생 시리얼 문자열·32비트 값, EDID SHA-256, 블록 수, 블록별 체크섬 검증 결과,
  보존 항목(제조사/제품/주·연도/CTA 오디오·HDMI VSDB)

> 권한 참고: Linux 타깃에서 `os.chmod` 로 0644/0640 을 정확히 적용한다. Windows/
> NTFS 작업 환경에서는 모드 비트가 0644 로 collapse 되어 보고된다(파일시스템 한계).

### 4.3 실행

```sh
# 대화형 메뉴: n) EDID 프로파일 생성
sudo ./install.sh          # → n

# 단독 실행
sudo ./install.sh --module 40-edid-profile.sh

# 엔진 직접 사용(디버그/CI)
python3 -I scripts/edid/vm_edid_profile.py parse  --base-edid dummy.edid
python3 -I scripts/edid/vm_edid_profile.py derive --base-edid dummy.edid \
    --gpu-serial-file serial.txt --vm-name DESKTOP-A \
    --vm-uuid <uuid> --seed-file seed.txt \
    --out-edid A.edid --out-manifest A.manifest.json
```

---

## 5. QEMU/도메인 배선 — 호스트 소비자용 산출물 (검증된 사실)

**VFIO 풀 GPU passthrough 장치에 운영자 제공 EDID 바이너리를 주입하는 일반 QEMU
인자는 없다.** 업스트림 `qemu-11.0.3` 소스 확인 결과:

- `hw/vfio/display.c` 의 EDID 지원은 파일 헤더가 명시하듯 **mdev 기반 vGPU 전용**
  이며, 장치가 `VFIO_REGION_SUBTYPE_GFX_EDID` 리전을 노출할 때만 동작한다
  (`vfio_display_edid_init`). 풀 PCI 함수 passthrough GPU는 이 리전을 노출하지
  않는다.
- 그 경로마저 `qemu_edid_generate()` 로 `xres/yres` 에서 EDID를 **합성 생성**할 뿐,
  외부 EDID 바이너리를 로드하지 않는다. `vfio-pci` 에 "EDID 파일 로드" 속성은 없다
  (`xres/yres` 속성은 `"xres and yres properties need edid support"` 로 리전 존재를
  요구).

따라서 더미 플러그의 EDID는 GPU가 DDC/I2C로 읽어 게스트 드라이버에 노출하며,
VM별 EDID는 **호스트 측 소비자 산출물**이다. 실제 적용 경로는 호스트 커널 설비
(예: `drm.edid_firmware=` 커널 파라미터로 `/lib/firmware/edid/...` 지정, 또는
커넥터 `edid_override` debugfs)로, **별도 커널 워크스트림**이다(이 작업 범위 밖).

모듈 06은 이 사실에 맞춰 **최소 배선**만 한다: `EDID_PROFILE_ENABLE=true` 이고
매니페스트가 존재하면 도메인 `<metadata>` 의 `stealthvm:config` 안에
`<stealthvm:edid consumer='host'>` 요소로 EDID/매니페스트 **경로만 참조**로 기록한다
(`qemu:arg` 주입 없음). 기능 비활성 시 `edid_meta` 가 빈 문자열이므로 모듈 06의
도메인 XML은 **바이트 단위로 기존과 동일**하다.

---

## 6. 테스트 결과

실행 환경: Windows 11 호스트 + Git Bash + Python 3.15.2. 모델/정적 검증만 수행
가능(libvirt/QEMU/GPU/커널 빌드 불가).

| 테스트 | 결과 |
|---|---|
| `tests/edid-profile-model.py` | 59 passed, 0 failed |
| `tests/check-edid-profile.sh` | 전 그룹 통과 (모델 + bash -n + LIB + end-to-end + 배선) |
| `tests/check-shell-safety.sh` | PASS (신규 .sh 2개 staging 후 스캔, 104개 클린) |
| `tests/check-stealthvm-env-collisions.sh` | PASS |
| `tests/conf-example-lint.sh` | PASS |
| `tests/check-apic-topology-model.sh` | PASS (모듈 06 heredoc 렌더, 76 checks) |
| `tests/check-cpu-single.sh` / `check-qemu-waet-mode.sh` / `cr-desc-aux-invariants-test.sh` | PASS |

**기존 환경 실패(내 작업과 무관, baseline과 동일)**:
- `tests/check-r23-module-gating.sh` — `guest/cleanup.ps1` 부재(중립화)로 EXIT 2.
- `tests/check-hybrid-fail-closed.sh` — `docs/r23-apic-topology.md` 부재(중립화 docs
  제외)로 1 failure. 둘 다 stash 후 baseline에서 동일하게 재현됨.

검증 항목(엔진): 파서 추출(헤더/PNP/제품코드/시리얼/디스크립터/CTA 오디오·HDMI
VSDB), 블록 체크섬, 손상 입력 5종 fail-closed, 결정성(동일 입력→동일 바이트),
발산(VM/시드/GPU 시리얼 차이→상이), 재작성 후 체크섬 mod256==0, 기본+CTA 보존,
원본 시리얼 미노출, 디스크립터 슬롯 3종, end-to-end 매니페스트/마스킹.

---

## 7. 실기(real-hardware) 검증 필요 항목 — 이 환경에서 미검증

아래는 소스 수준에서 완결했으나 **실제 하드웨어 없이는 검증 불가**하여 미수행이다:

1. **실제 HDMI 더미 EDID 수집**: 실물 더미 플러그가 연결된 랩 GPU의
   `/sys/class/drm/card*-HDMI-A-*/edid` 자동 탐색이 실제 커넥터 명명/바이트를
   올바로 집는지. (여기서는 합성 픽스처로만 검증.)
2. **GPU 시리얼 조달**: `nvidia-smi --query-gpu=serial` 가 데이터센터 GPU에서
   실제 시리얼을 반환하는지, 컨슈머 GeForce에서 빈 값/`N/A` 폴백이 정확한지.
   sysfs 경로의 실제 포맷.
3. **게스트 디스플레이 인식**: 생성한 EDID를 호스트 커널 설비(drm.edid_firmware
   등, 별도 워크스트림)로 적용했을 때 게스트 드라이버가 재작성된 모니터 시리얼을
   올바로 읽는지, 다중 VM이 서로 다른 모니터 신원으로 열거되는지.
4. **libvirt 스키마**: 추가한 `<stealthvm:edid>` metadata 요소가 실제 libvirt
   도메인 정의/검증을 통과하는지(커스텀 네임스페이스라 통과 예상이나 미검증).
5. **권한 비트**: Linux 타깃에서 산출물 0644/0640 적용(Windows에서는 collapse되어
   정확 검증 불가).

