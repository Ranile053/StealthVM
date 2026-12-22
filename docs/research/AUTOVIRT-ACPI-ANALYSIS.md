# AutoVirt ACPI 스푸프 분석 보고서

# AutoVirt ACPI 스푸핑 전면 분석

## 한 줄 요약
AutoVirt ACPI 스푸프는 1차 문자열 지문(`BOCHS`/`BXPC`/`QEMU` OEM 헤더, `S%.02X` PCI 이름, `WAET` 테이블, `\DBUG` 메서드, FADT Hypervisor Vendor Identity)은 확실히 제거하지만, **네 개의 모순되는 OEM 페르소나**(ASUS Notebook DSL + Intel `U Rvp` OEMID + Desktop FADT + 손대지 않은 `BOCHS`/`BXPCSSDT` 배터리 SSDT), 포트 `0x510`에서 아직 리터럴 `"QEMU"`를 반환하는 fw_cfg 서명, `LEqual(_OSI, 1)` 비교 버그로 사실상 동작하지 않는 `OSYS` 블록, 그리고 호스트 FACP 바이트를 바이너리에 그대로 굽는 설계가 겹쳐 있어, XSDT를 걸어 OEM 일관성만 확인하는 안티치트에는 오히려 더 유니크한 서명을 남기는 반쪽 스푸프다.

## 공격 표면: ACPI는 어디서 지문이 생기나
ACPI 지문은 다섯 층에서 발생한다.

(1) **정적 테이블 헤더** — `RSDP`, `XSDT`, `FADT`, `DSDT`, `MADT`, `MCFG`, `HPET`, `SSDT` 각 36바이트 헤더에는 Signature, Length, Revision, Checksum, OEM ID(6B), OEM Table ID(8B), OEM Revision(4B), Creator ID(4B), Creator Revision(4B)이 들어 있다. 실 OEM BIOS는 **테이블마다 다른 OEM Table ID**(`FACP    `, `APIC    `, `HPET    `, `MCFG    `)를 쓰지만, 스톡 QEMU는 전부 `BOCHS `/`BXPC    `로 균일하다. Linux `/sys/firmware/acpi/tables/*`나 Windows `EnumSystemFirmwareTables('ACPI', ...)`로 평문 열람된다.

(2) **FADT 고유 필드** — Preferred_PM_Profile(오프셋 45), Hypervisor Vendor Identity(오프셋 268-275, rev 6+), SCI_INT, SMI_CMD, PM1a/b 포트, C2/C3 latency(`plvl2_lat`/`plvl3_lat`). 스톡 QEMU는 Preferred_PM_Profile=0(Unspecified), HV Identity=`"QEMU"`, C2/C3 latency=0xFFF(지원 안 함)으로 모두 특유의 조합이다.

(3) **DSDT/SSDT 디바이스 네임스페이스** — `\_SB.PCI0` 하위 디바이스 이름, `_HID`/`_CID`/`_UID`, `_CRS`, `_STA`. 스톡 QEMU는 PCI를 `S00`, `S08`, `S10`처럼 `S` + 2 hex 패턴으로 이름 지어 `grep -E '^Device\s*\(S[0-9A-F]'`로 즉시 매칭된다. `\DBUG` 메서드와 `\_SB.PCI0.FWCF`(PNP0C02 `QEMU0002`) 디바이스도 QEMU 전용이다.

(4) **메서드 바이트코드 구조** — `_OSI` 처리, `OSYS` 변수, `_CST`(C-state) 존재 여부, `_PRW`, `Notify` 핸들러. 실 Intel 레퍼런스 DSDT는 `_OSI("Windows XXXX")`를 2015 이후까지 매핑하고 `OSYS`로 조건 분기한다.

(5) **포트 I/O와 fw_cfg** — `0x510/0x511/0x514`의 fw_cfg 셀렉터/데이터/DMA 포트는 key 0에서 리터럴 `"QEMU"` 4바이트를, DMA 시그니처로 `0x51454D5520434647`(`"QEMU CFG"`)를 반환한다. Linux `/sys/firmware/qemu_fw_cfg/`에도 노출되고, Windows 게스트는 `inB(0x511)` 네 번으로 QEMU임을 확인한다.

## 변경 지점 전수조사 (파일별)

**정적 QEMU 패치 (Intel/AMD 공통)**:
- `include/hw/acpi/aml-build.h`: `ACPI_BUILD_APPNAME6` `BOCHS ` → `INTEL `(AMD: `ALASKA`), `ACPI_BUILD_APPNAME8` `BXPC    ` → `U Rvp   `(AMD: `A M I   `).
- `hw/acpi/aml-build.c`: `acpi_table_begin()`에서 per-table `desc->oem_id`/`desc->oem_table_id`를 무시하고 매크로 강제 주입, Creator ID를 리터럴 `"ACPI"`로 변경, `build_fadt()`에서 Preferred_PM_Profile `0 /* Unspecified */` → `1 /* Desktop */`, Hypervisor Vendor Identity `"QEMU"` → 8바이트 제로.
- `hw/acpi/pcihp.c`: `get_mimic_pci_name()` 추가, `aml_device("S%.02X", devfn)` → `aml_device("%s", mimic_name)`.
- `hw/i386/acpi-build.c`: `plvl2_lat` 0xFFF→`0x0065`, `plvl3_lat` 0xFFF→`0x03E9`, `build_dbg_aml()` 삭제, `build_cpus_aml()` 삭제, `build_memory_hotplug_aml()` 삭제, `fw_cfg_add_acpi_dsdt()` 삭제, `acpi_add_table()` + `build_waet()` 삭제, `DRAC`→`MCFG`, `GPE0`→`GPER`, `_UID` 문자열 `"GPE0 resources"`→`aml_int(0)`, `_OSI`/`OSYS` Windows 블록 삽입(q35 분기만).
- `hw/i386/fw_cfg.c`: `smbios_set_defaults("QEMU", ...)` → `"Unknown"`.
- `hw/nvram/fw_cfg.c`: `FW_CFG_DMA_SIGNATURE` `0x51454D5520434647`(`"QEMU CFG"`) → `0x51434F4D20434647`(`"QCOM CFG"`). **`FW_CFG_SIGNATURE` key 0의 `"QEMU"` 4바이트는 변경 없이 주석만 추가.**
- `include/standard-headers/linux/qemu_fw_cfg.h`: 같은 DMA 시그니처 변경(Linux UAPI 미러, 런타임 효과 없음).

**AMD 전용 추가**: `include/hw/pci/pci.h`에서 `PCI_DEVICE_ID_INTEL_ICH9_6` 0x2930→0x790B(AMD FCH SMBus), `ICH9_8` 0x2918→0x790E(FCH LPC), `P35_MCH` 0x29C0→0x14D8, `AMD_SATA` 0x43F6 추가. `hw/isa/lpc_ich9.c`에서 ICH9 LPC devfn 31→20, SMB rev 0x02→0x71, LPC rev 0x2→0x51, PIRQ 경로 `PCI0.SF8.PIRQ`→`PCI0.LPCB.PIRQ`. `target/i386/cpu.c`에서 CPUID leaf 6 ECX APERFMPERF 비트 설정.

**EDK2(OVMF)**: `MdeModulePkg/MdeModulePkg.dec`의 PCDs 다섯 개(`PcdAcpiDefaultOemId` `"INTEL "`, `PcdAcpiDefaultOemTableId` `0x2020207076525F55`(`"U_Rvp   "` with underscore!), `PcdAcpiDefaultOemRevision` 0x2, `PcdAcpiDefaultCreatorId` 0x20202020(네 개 공백!), `PcdAcpiDefaultCreatorRevision` 0x01000013)에 전부 `# Dynamically modified via 'edk2.sh'` 주석 부착.

**빌드 타임 셸**: `resources/scripts/Linux/modules/qemu.sh::spoof_acpi()`가 호스트 FACP 오프셋 10/16/28/45 바이트를 `dd`로 읽어 sed로 aml-build.{h,c}에 주입, 배터리 SSDT를 호스트에서 grep으로 찾아 `$OUT_DIR/firmware/`로 복사.

**정적 AML 블롭 (patches/QEMU/)**: `spoofed_devices.dsl`(`CUSTOM.aml`, OEM `_ASUS_`/`Notebook`), `fake_battery.dsl`(`SSDT1.aml`, OEM `BOCHS`/`BXPCSSDT`, Length 0xA1, Revision 0x01).

## 스푸핑된 ACPI 디바이스들 (`spoofed_devices.dsl`)
`CUSTOM.aml`은 OEM ID `_ASUS_`, OEM Table ID `Notebook`을 선언한다. `Scope(_SB)` 아래에 `PWRB`(관례상 `_HID=PNP0C0C`), `SLPB`(`PNP0C0E`), `ACAD`(`ACPI0003`), 두 개의 타이머 `PIT0`와 `TIMR`을 꽂는다. `Scope(_SB.PCI0)` 아래에 `EC0`(`PNP0C09`)를 두고 `PFAN` PowerResource, `FAN0`(`PNP0C0B`), ThermalZone `TZ0`을 포함한다.

구조 모순 다섯 개: (1) **타이머가 둘**. 실 보드는 8254 PIT(`PNP0100`) + RTC(`PNP0B00`) 하나씩이며 `_SB` 바로 아래에 두 개를 두지 않는다. (2) **`EC0`가 `_SB.PCI0` 아래**. 실 Intel 노트북은 EC가 LPC에 걸려 `\_SB.PCI0.LPCB.EC0`다. (3) **`ACAD`가 `_SB` 바로 아래**. 규격상 합법이지만 Intel 노트북 관례는 `\_SB.PCI0.LPCB.ACAD`. (4) **이 DSL은 노트북 템플릿인데 FADT Preferred_PM_Profile은 Desktop(1) 하드코드**. `spoof_acpi`가 Mobile(2)로 다시 쓰지 못하면 즉시 모순. (5) **`_HID`, `_UID`, `_STA`, `_CRS` 리소스 바디가 추출본에 노출되지 않아** 실제 IRQ/IO/메모리 범위가 호스트와 정렬되는지 확인 불가.

## 가짜 배터리 (`fake_battery.dsl`)
`SSDT1.aml`은 161바이트(Length 0xA1), Revision 0x01, Checksum 0x80. **헤더 OEM ID는 `BOCHS`, OEM Table ID는 `BXPCSSDT`, OEM Revision 0x00000001 — 패치가 하나도 안 닿았다.** `-acpitable file=...` 경로로 생 AML이 들어가 `acpi_table_begin()`의 OEM 리라이터를 **완전히 우회**한다. FACP/DSDT는 `INTEL `/`U Rvp   `로 서명되는 반면 이 SSDT만 혼자 `BOCHS`/`BXPCSSDT`로 등록되어, XSDT를 걸으면서 테이블마다 OEM 일관성을 확인하는 가장 간단한 안티-VM 체크가 바로 터진다.

내용은 `Scope(_SB.PCI0)` 아래 `Device(BAT0)`로 `_HID=PNP0C0A`, `_UID=Zero`, `_STA=Return(0x1F)`, 13-요소 `_BIF`, 4-요소 `_BST`. 문제는 쌓인다.

- **`_BIF`**: 전력 단위 1(mAh), 설계 0x1770(6000), **마지막 완전 충전도 0x1770(= 영원히 SoH 100.00%)**, 설계 전압 0x39D0(15312 mV, 4S LiIon), 경고 0x0258(600), 로우 0x012C(300), granularity 0x3C/0x3C, **모델 `""`, 시리얼 `""`, OEM 정보 `""`**, 타입 `"LION"`.
- **`_BST`**: 리터럴 패키지 `{0, 0, 0x1770, 0x39D0}`. `OperationRegion` 없음, Field 접근자 없음, EC 참조 없음, `Notify(BAT0, 0x80)` 트리거 없음. **전압/전류 샘플이 몇 시간 동안 바이트 단위로 완전히 고정**된다.
- **100% SoH**: 실 리튬이온 팩은 공장 컨디셔닝 사이클 한 번만 돌아도 Last Full Charge가 설계보다 1~3% 깎인다. `powercfg /batteryreport`에서 0 사이클 100.00%는 Vanguard/BE/EAC의 노트북 경험 체크에 걸린다.
- **빈 OEM 문자열**: 실 배터리는 `_BIF[9]="DELL XPS9570"`/`"SMP"`, `[10]="3ICP5/57/80 0345"`류 시리얼, `[12]="Dell Inc."`. WMI `Win32_PortableBattery.Chemistry/SmartBatteryVersion`이 NULL로 돌아온다.
- **`_BIX` 부재**: `_OSI` 블록이 Windows 2015(0x07DF)까지 응답하는데 2015년 노트북이 ACPI 4.0(2009)의 `_BIX` 없이 `_BIF`만 들고 있는 조합은 비정상. battmeter.sys는 `_BIX`를 먼저 시도하다 fallback하며 로그.
- **위치**: BAT0는 `_SB.PCI0` 바로 아래. 실 노트북은 `\_SB.PCI0.LPCB.EC0.BAT0`. 배터리 텔레메트리는 EC SMBus에서 올라오기 때문.
- **짝 AC 어댑터 없음**: `ACAD`의 `_PSR`/`_PCL`이 추출본에 안 보인다. Windows BatterySubsystem은 `_PSR→1`인 ACPI0003 없이 state=0(완충) 조합을 AC로 attribute 못 함.
- **용량 모순**: 6000 mAh × 15.312 V ≈ **91.8 Wh**는 15-17인치 게이밍/워크스테이션급. OEM Table ID `U Rvp`(Intel U-시리즈 저전력 울트라북 RVP, 45-55 Wh 데이터시트)와 2배 가까이 어긋난다.
- **정적 블롭**: `spoof_acpi`의 grep이 호스트 배터리 SSDT를 못 찾으면 **이 161바이트 블롭이 모든 AutoVirt 설치에서 바이트 단위로 동일하게 출하**된다. 서버 사이드 안티치트가 해싱하면 설치 기반을 전 세계적으로 클러스터링한다.

## FADT / DSDT 수정 (`acpi-build.c`, `aml-build.c`)

**변경 1 — OEM 식별자 집중화**: `acpi_table_begin()`가 호출자가 넘긴 `desc->oem_id`/`desc->oem_table_id`를 완전히 무시하고 하드코드 매크로 `ACPI_BUILD_APPNAME6`/`APPNAME8`을 때려 박는다. QEMU의 공식 `-machine oem-id=`/`oem-table-id=` 옵션이 조용히 무력화된다. 실 Intel/AMI 펌웨어는 테이블마다 다른 OEM Table ID를 쓰는 패턴인데 **균일한 `U Rvp   ` 또한 서명**이다.

**변경 2 — Creator ID 리터럴 `"ACPI"`**: `g_array_append_vals(array, "ACPI", 4)`. 실 ASL 컴파일러 코드는 MS `MSFT`, Intel iASL `INTL`, AMI `AMI `, QEMU 원본 `BXPC`. `"ACPI"`는 어느 상용 펌웨어에도 없는 유니크 서명. `modules/qemu.sh`가 호스트 바이트 28-31로 리라이트하지만 그 sed는 `/g` **앵커 없는 글로벌 치환**이라 aml-build.c의 다른 모든 `"ACPI"` 리터럴도 함께 변경된다.

**변경 3 — FADT 플래그 블록**:
- Preferred_PM_Profile 오프셋 45: `0 /* Unspecified */, 1` → `1 /* Desktop */, 1`. `spoof_acpi`가 호스트 바이트 45=2(Mobile)면 리터럴 코멘트 매칭으로 리라이트하지만, 공백 하나만 어긋나도 사일런트 no-op. Workstation(3), Enterprise Server(4-7), Tablet(10) 등 모두 Desktop으로 붕괴.
- `plvl2_lat = 0xfff` → `0x0065`(101 µs), `plvl3_lat = 0xfff` → `0x03e9`(1001 µs). 101/1001은 ACPI 규격 임계값(100/1000)에서 **정확히 1씩 높아** C2/C3 미지원 센티넬. 어느 실 BIOS도 정확히 101/1001을 쓰지 않는다. **더 큰 문제: CPU hotplug AML을 삭제했기 때문에 `_CST` 객체 자체가 어디에도 없어** FADT는 latency를 광고하는데 프로세서에는 `_CST`가 없는 비일관성.
- Hypervisor Vendor Identity(바이트 268-275): `build_append_padded_str(tbl, "QEMU", 8, '\0')` → `build_append_int_noprefix(tbl, 0, 8)`. Pafish/Al-Khaser 상단 체크 무력화. 정확한 8바이트 제로가 베어메탈 평균은 아니지만 "QEMU"보단 훨씬 약한 서명.

**삭제 1 — WAET 테이블**: `acpi_add_table + build_waet` 짝 삭제. WAET는 MS가 정의한 하이퍼바이저 힌트 테이블로 존재 자체가 QEMU/Hyper-V 지문. 무조건 win. 단 Windows 게스트 ABI 변경(일부 반가상 타이머 코드 경로가 WAET 유무로 분기).

**삭제 2 — `\DBUG` 메서드**: `build_dbg_aml(dsdt)` 삭제. QEMU 포트 0x402 디버그 전용 객체. 정당한 win.

**삭제 3 — CPU 핫플러그 AML**: `build_cpus_aml(dsdt, ..., "\\_GPE._E02", ...)` 삭제. `\_GPE._E02` 핸들러 사라짐. 부작용: **`_CPC`(Collaborative Processor Performance Control)도 사라진다**. AMD 패치의 CPUID leaf 6 ECX APERFMPERF 설정과 조합되면 **FADT는 P-state 하드웨어를 광고하는데 DSDT는 기술하지 못하는** 비일관성.

**삭제 4 — 메모리 핫플러그 AML**: `\_GPE._E03` + memhp PRES/MHPD 사라짐. balloon/pc-dimm 라이브 증설 불가. 기능 회귀.

**삭제 5 — fw_cfg DSDT 노드**: `\_SB.PCI0.FWCF`(PNP0C02 `QEMU0002`) 디바이스가 네임스페이스에서 사라진다. 하지만 **포트 0x510/0x511/0x514는 여전히 매핑되어 있고 key 0에서 리터럴 `"QEMU"`를 반환한다** — 반쪽 조치.

**리네임 두 건**:
- `build_q35_dram_controller()`: `aml_device("DRAC")` → `aml_device("MCFG")`, `_HID=PNP0C01`. `MCFG`는 **PCIe Memory-Mapped Config의 ACPI 테이블 시그니처라 디바이스 이름으로 쓰면 테이블 시그니처를 섀도잉**한다. 실 Intel은 `MCHC`를 쓰는데 공교롭게도 `get_mimic_pci_name`이 PCI 00:00.0을 `MCHC`로 이름 짓는다 — **한 DSDT에 DRAM 컨트롤러가 두 번 다른 이름**.
- `GPE0` → `GPER`, `_UID` 문자열 `"GPE0 resources"` → `aml_int(0)`. `_UID` 변경은 개선. 하지만 `_HID=PNP0A06`("Extended I/O bus")는 실 보드가 GPE 레지스터 예약에 쓰는 ID가 아니다(관례는 `PNP0C02`).

## PCI 슬롯 이름 변조 (`pcihp.c::get_mimic_pci_name`)
새 헬퍼가 `build_append_pci_bus_devices()`의 유일 호출 지점에서 `aml_device("S%.02X", devfn)`를 대체한다. 슬롯/함수 매핑: 0→`MCHC`, 2.0/2.1→`GFX0`/`HDAU`, 3→`GLAN`, 4→`HDEF`, 5→`XHC1`, 6→`SAT0`, 29→`EHC1`, 31.0/31.2/31.3→`LPCB`/`SAT1`/`SBUS`, else→`RP%02X`.

**핵심 누출**: 슬롯 31 func 1/4/5/6/7은 fallback `S31%X`로 **여전히 `S310`-`S317` 생성** → `grep -E '^Device\s*\(S[0-9A-F]'`에 걸림. 실 Intel PCH가 TCO(1F.4), SPI(1F.5), ME(1F.6)를 이 범위에 몰아넣는다.

**구조 문제**: (a) **버스 컨텍스트 미전달** — 루트 버스/보조 버스 구분 없이 동일 테이블 적용되어 PCIe 루트 포트 뒤에서 `MCHC`/`LPCB`가 재출현 가능. (b) **디바이스-무관 매핑** — 슬롯 2에 virtio-net이 있어도 `GFX0`가 된다. `_HID`/`_CID`-이름 교차 검증에 즉시 터짐. (c) `char mimic_name[5]` + sprintf는 과도하게 빠듯. (d) **AMD 패치가 ICH9 LPC/SATA/SMB를 devfn 31→20으로 옮겼지만 switch에 slot 20 케이스 없음** → AMD 빌드는 LPC를 `RPA0`로 이름 짓는다. 동시에 AMD `lpc_ich9.c`는 PIRQ 경로를 `PCI0.LPCB.PIRQ`로 바꿨는데 — **그 `LPCB`는 존재하지 않는다**. AMD 빌드 내 교차 파일 비일관성.

## fw_cfg 서명 (`fw_cfg.c`)
가장 뼈아픈 반쪽 조치가 여기 있다:
```
-#define FW_CFG_DMA_SIGNATURE 0x51454d5520434647ULL /* "QEMU CFG" */
+#define FW_CFG_DMA_SIGNATURE 0x51434f4d20434647ULL /* "QCOM CFG" */
...
-    fw_cfg_add_bytes(s, FW_CFG_SIGNATURE, (char *)"QEMU", 4);
+    fw_cfg_add_bytes(s, FW_CFG_SIGNATURE, (char *)"QEMU", 4); // "QEMU"
```
DMA 시그니처는 바뀌었지만 **`FW_CFG_SIGNATURE` key 0(포트 0x510/0x511에서 가장 흔히 읽히는 값)은 그대로 리터럴 `"QEMU"`**다. 디프에 `// "QEMU"` 주석까지 추가되어 **작성자가 알고도 남겨둔** 흔적 — SeaBIOS 핸드쉐이크 호환 때문으로 보인다.

Pafish/al-khaser/VMDE/Vanguard/BE/EAC의 VM 체크는 사실상 전부 `outw(0x0000, 0x510); for(i=0;i<4;i++) sig[i]=inb(0x511);`의 두 I/O. 결과는 **여전히 `"QEMU"` 4바이트**. Linux 게스트의 `/sys/firmware/qemu_fw_cfg/`도 생성된다.

DMA 시그니처 `"QCOM CFG"`의 자체 문제: (a) `" CFG"` 접미사 유지로 `grep ' CFG$'` 매칭. (b) `Q`로 시작하는 구조 보존. (c) **Qualcomm은 x86 펌웨어를 만들지 않는다** — x86 보드에 QCOM 서명은 그 자체로 이상. (d) **key 0 `"QEMU"`와 DMA `"QCOM"` 두 형제 서명 간 모순 자체가 탐지 신호**.

`etc/table-loader`, `etc/acpi/rsdp`, `etc/smbios/smbios-anchor`, `bootorder`, `genroms/*` 같은 fw_cfg 파일 디렉터리(key 0x0019)도 손대지 않았다. 실 하드웨어엔 이 인터페이스 자체가 없어 파일 목록 존재만으로도 QEMU 지문.

## 호스트 → 게스트 ACPI 이식 (`modules/qemu.sh::spoof_acpi`)
설계 아이디어는 "하드코드 대신 빌드 시 호스트 라이브 ACPI를 뽑아 들여라"다. 흐름:
1. `dd` with skip=10 count=6으로 `OEMID`, skip=16 count=8으로 `OEM_Table_ID`, skip=28 count=4로 `Creator_ID`, skip=45 count=1로 `Preferred_PM_Profile` 추출.
2. `sed -i -e "s/\(#define ACPI_BUILD_APPNAME6 \)\"[^\"]*\"/\1\"$OEMID\"/" ... $h` — 안전(앵커됨).
3. `sed -i 's/"ACPI"/"'"$Creator_ID"'"/g' $c` — **글로벌 비앵커, 비멱등**.
4. `if [[ $Preferred_PM_Profile -eq 2 ]]; then sed -i 's/1 \/\* Desktop \*\/, 1/2 \/\* Mobile \*\/, 1/' "$c"; fi` — **코멘트 바이트 단위 매칭**.
5. `Battery_SSDT=$(grep -aliE 'Battery|Capacity|Discharge|Charge' /sys/firmware/acpi/tables/SSDT* | head -n 1)` → 발견 시 **파일 통째 복사**.

**실패 모드**가 지뢰밭이다:
- **루트 미보유 / Secure Boot**: `/sys/firmware/acpi/tables/FACP`가 0400이면 dd는 빈 출력. 반환 체크 없음. `$OEMID=""` → `#define ACPI_BUILD_APPNAME6 ""` → **6바이트 NUL OEMID 테이블이 유니크 지문** 생성.
- **중첩 VM 호스트**: 호스트가 Hyper-V이면 FACP OEMID는 `VRTUAL`, Creator_ID는 `MSFT`. 호스트가 QEMU/KVM이면 **`BOCHS `/`BXPC` — AutoVirt가 지우려 했던 바로 그 값을 다시 베이킹**한다. `systemd-detect-virt` 가드 없음.
- **셸 메타문자**: `/`, `&`, `\`, 개행이 호스트 OEM에 섞이면 sed 깨짐, `&`는 매칭 텍스트로 확장.
- **멱등성 상실**: 재실행 시 Creator_ID sed가 `"ACPI"`를 못 찾아 사일런트 no-op.
- **공백 드리프트**: 업스트림 QEMU 하나만 바꿔도 Desktop→Mobile sed 사일런트 실패.
- **배터리 SSDT 휴리스틱**: `-a`로 바이너리 바이트 매칭 노이즈. **호스트 특유 EC OpRegion 주소, GPE 바인딩, `_HID` 참조가 그대로 게스트로 넘어가 게스트 리소스 공간에서 유효하지 않을 수 있다**. 그 외 **호스트 배터리 `_BIF`의 모델/시리얼/OEM 문자열이 그대로 복사** — 노트북 배터리 시리얼은 디바이스 단위 유니크한 지문이라 최악의 host leak.
- **누락 필드**: OEM Revision(FACP offset 24)과 Creator Revision(offset 32)은 추출 **안 함**. QEMU는 `build_append_int_noprefix(array, 1, 4)`로 하드코드 1 유지. 반면 EDK2는 `0x2`와 `0x01000013`을 쓴다 — **QEMU 빌드 FADT와 OVMF 빌드 RSDP가 OemRevision에서 불일치**해 또 하나의 교차-소스 서명.

## OEM ID / Creator ID 통일 정책
AutoVirt는 "모든 ACPI 테이블이 동일한 OEM ID/Table ID를 공유한다"는 정책을 채택했다. 실 OEM BIOS는 OEM ID는 공유하되 **OEM Table ID는 테이블마다 다르게 쓰는 경향**(`FACP    `, `APIC    `, `HPET    `)이다. 전부 `U Rvp   `로 균일한 조합은 실 하드웨어에서 발생하지 않으며, XSDT 항목별 OEM Table ID 다양성을 검사하면 즉시 플래그.

세 비일관성: (1) **Creator ID 리터럴 `"ACPI"`** — 실 ASL 코드 아님. sed도 `/g`로 다른 리터럴 함께 변질. (2) **OEM Revision/Creator Revision = 1** — 실 Intel은 `0x20240927`, AMI는 `0x01072009`, EDK2는 `0x01000013`. (3) **보조 AML 블롭 미동기** — `fake_battery.dsl`은 `BOCHS`/`BXPCSSDT`, `spoofed_devices.dsl`은 `_ASUS_`/`Notebook`. 결과: **같은 게스트에 세 OEM 페르소나 공존**. `acpidump | grep "OEM ID" | sort -u | wc -l`이 실 하드웨어 1을 반환해야 하는데 여기선 **3**.

## `_OSI` Windows 호환 및 `OSYS`
`build_dsdt`의 q35 분기에 OSI/OSYS 블록 추가:
```c
aml_append(sb_scope, aml_name_decl("OSYS", aml_int(0x03E8)));
for (unsigned n = 0; n < ARRAY_SIZE(win_osi); n++) {
    Aml *osi = aml_if(aml_equal(aml_call1("_OSI", aml_string(...)), aml_int(1)));
    aml_append(osi, aml_store(aml_int(win_osi[n].osys), aml_name("OSYS")));
    aml_append(sb_scope, osi);
}
```
`win_osi` 배열: Windows 2001(0x07D1), 2001 SP1(0x07D1 — SP1 bump 없음), SP2(0x07D2), 2001.1(0x07D3), 2006(0x07D6), 2009(0x07D9), 2012(0x07DC), 2013(0x07DD), 2015(0x07DF). 총 9개.

**치명적 비교 버그**: ACPI 6.5 §5.7.2.2에 따라 `_OSI`는 **0 또는 Ones(0xFFFFFFFF)**를 반환한다. Windows ACPI.sys와 Linux ACPICA 모두 Ones 리턴. `LEqual(Ones, 1)`은 False. **모든 If 블록이 실행되지 않고 OSYS는 영원히 0x03E8(1000, 어느 실 Windows 코드도 아닌 값)에 고정**된다. kernel이 `\_SB.OSYS`를 읽으면 **어떤 실 DSDT에도 없는 유니크한 0x3E8**이 나온다 — 이 하나로 "AutoVirt" 서명 형성.

**버그를 고쳐도** 테이블이 Windows 2015(0x07DF)에서 끝난다. Windows 10 1909+는 `"Windows 2018"`, Windows 11 22H2는 `"Windows 2022"`(0x07E6)를 발행. OSYS가 Win11을 못 도달.

**스코프 오류**: OSYS는 `\_SB.OSYS`에 선언. 실 Intel/AMI/Insyde는 전역 `\OSYS`(또는 `Scope(\)`).

**리더 없음**: OSYS 쓰기 9회, 읽기 0회. 실 DSDT는 OSYS로 `_PRW`, backlight, GPE 라우팅, EC fixup 수십 메서드를 분기.

**바이트코드 패턴 이탈**: Intel 레퍼런스는 `If(_OSI("..."))` 또는 `If(LEqual(_OSI("..."), Ones))`. AutoVirt는 `If(LEqual(_OSI("..."), One))` — **바이트 패턴(0xA0..0x93..._OSI...0x01)이 어느 공개 Intel DSDT에도 없음**. 정적 바이트 서명 스캐너로 메서드 실행 없이 검출.

**비대칭**: i440fx 분기엔 OSI/OSYS 블록 없음. pc-i440fx 게스트는 Intel OEM 문자열을 가지는데 OSYS는 없는 **더 강한 모순**.

## Intel vs AMD 차이
세 축에서 분기한다.

- **OEM 페르소나**: Intel `INTEL `/`U Rvp   `(엔지니어링 레퍼런스, 리테일 SKU 아님). AMD `ALASKA`/`A M I   `(American Megatrends 표준).
- **칩셋 PCI IDs (AMD만)**: `ICH9_6` 0x2930→0x790B, `ICH9_8` 0x2918→0x790E, `P35_MCH` 0x29C0→0x14D8, `AMD_SATA` 0x43F6. ICH9 SMB rev 0x02→0x71, LPC rev 0x2→0x51.
- **devfn 재배치 (AMD만)**: ICH9 LPC/SATA/SMB devfn 31→20(AMD FCH 캐노니컬).

**공유되는 식별자**(양쪽 바이트 단위 동일):
- Creator ID 리터럴 `"ACPI"`, FADT plvl2_lat=0x0065, plvl3_lat=0x03E9, Preferred_PM_Profile=1, HV Identity = 8바이트 0, `get_mimic_pci_name` 테이블, `_OSI/OSYS` 블록, `DRAC→MCFG`, `GPE0→GPER`, WAET/DBG/fw_cfg DSDT/hotplug 삭제.

**AMD 내부 모순**: `lpc_ich9.c`가 PIRQ 경로를 `PCI0.LPCB.PIRQ`로 바꿨는데, `get_mimic_pci_name`은 devfn 20에 케이스가 없어 fallback `RPA0` 생성. **`LPCB` 디바이스는 존재하지 않고 PIRQ 필드는 유효하지 않은 네임스페이스 경로를 참조**. iasl 엄격 모드면 로드 실패, 느슨 모드면 사일런트 제로.

**IOMMU 부재**: Intel은 DMAR, AMD는 IVRS 미발행. 둘 다 동일 공백 — 플랫폼별 특유성 사라짐.

**교차 벤더 상관성**: Creator ID `"ACPI"`와 plvl2/3_lat 0x65/0x3E9가 **Intel 박스와 AMD 박스에 바이트 단위로 동일**하게 출현. 어느 실 하드웨어도 Intel RVP와 AMD 리테일에서 이 조합을 공유하지 않음.

## 호스트 정보 유출 표면 (⚠️)
**리스크 최상위 섹션.** 설계상 `spoof_acpi`는 호스트 FACP OEMID/OEM Table ID/Creator ID와 호스트 배터리 SSDT를 **빌드 시점에 QEMU 바이너리와 `firmware/*-battery.aml`에 굽는다**. 결과물은 **빌더 머신의 지문이 영구히 박힌 바이너리**.

누출 벡터:
1. **OEMID (6B)**: `INTEL `, `DELL  `, `ASUSTeK`, `LENOVO` 같은 OEM 벤더가 매 테이블 OEM 필드에 노출. OVMF.fd 공유자는 호스트 OEM 벤더를 광고.
2. **OEM Table ID (8B)**: `B460M   `, `U Rvp   `, `Z390-A  ` 같은 SKU 수준 문자열. 호스트 모델 가족 특정.
3. **Creator ID (4B)**: `AMI `, `MSFT`, `INTL`, `HPQO`, `DELL`. 호스트 펌웨어 벤더 즉시 식별.
4. **Preferred_PM_Profile (1B)**: 노트북 vs 데스크톱 구분 + OEMID 조합 → 특정 OEM SKU로 좁힘.
5. **배터리 SSDT 전체**: 호스트에서 통째 복사. 포함된 `_BIF` 모델 번호(idx 9), 시리얼 번호(idx 10), OEM 정보(idx 12)는 **디바이스 수준 유니크한 지문**. 노트북 배터리 시리얼은 같은 모델의 두 사용자를 구별. OVMF/qemu 공유 시 **물리적 배터리 신원을 통째로 공개**.
6. **EDK2 측 PCD**: `# Dynamically modified via 'edk2.sh'` 주석으로 미루어 edk2.sh도 같은 호스트 데이터를 OVMF 바이너리에 베이킹. OVMF.fd가 가장 빈번 공유 아티팩트라 위험도 최상위. BGRT 비트맵 복사 여부는 edk2.sh 소스 확인 필요 — 만약 복사한다면 **호스트 부트 로고 픽셀이 유니크한 지문**.
7. **상관 벡터**: 같은 호스트에서 빌드된 여러 AutoVirt 게스트는 동일 OEM 지문 공유 → 두 "익명" VM이 같은 호스트에서 왔는지 확인하는 서버 사이드 correlation이 쉬움.

**문서화 상태**: fetched 소스에 사용자 README 없음. `modules/qemu.sh`에 "이 바이너리는 호스트 지문을 담고 있으니 공유하지 마시오" 경고 없음.

## 쉘 코드 품질 / 리스크 (`spoof_acpi`)
bash 품질은 주변 C 패치에 한참 미치지 못한다.

1. **`set -euo pipefail` 없음**: `dd`, `sed`, `grep`, `od` 어느 실패도 체크 안 됨.
2. **sed 구분자 `/` + 호스트 문자열**: 호스트 OEMID에 `/`/`&`/`\`가 섞이면 명령어가 깨지거나 `&`가 매치 텍스트로 확장되어 문자열 복제.
3. **글로벌 비앵커 Creator ID**: `sed -i 's/"ACPI"/"$Creator_ID"/g' $c`는 aml-build.c의 모든 `"ACPI"` 리터럴 변경.
4. **Desktop→Mobile 리터럴 매칭**: 코멘트 공백 드리프트에 사일런트 실패.
5. **멱등성 상실**: 두 번째 실행 시 Creator_ID sed는 no-op.
6. **백업 없음**: `sed -i.bak` 없이 파괴적 in-place. 실패 재시도 시 복구 불가.
7. **중첩 VM 가드 없음**: `systemd-detect-virt --quiet` / CPUID HV 비트 / DMI sys_vendor 교차 참조 모두 없음.
8. **폭 검증 없음**: `[[ ${#OEMID} -eq 6 ]]` 없음. 짧은 읽기, EACCES, 임베디드 NUL 체크 안 함.
9. **sed exit status 체크 없음**: 패턴 미스 시 사일런트 성공.
10. **배터리 SSDT grep-head-n1**: `-a` 바이너리 매칭 노이즈 + 임의 선택.

최소 수정: `set -euo pipefail` + 각 sed `grep -q` 전검 + sed 구분자 `|` + `printf '%q'` 이스케이프 + Creator ID 라인 기반 타겟 치환 + `systemd-detect-virt` 가드 + 길이 검증 + 백업 + OemRevision/CreatorRevision도 호스트 추출 + 배터리 SSDT 복사 대신 호스트 OEMID 매치하는 헤더로 재합성.

## 종합
AutoVirt의 ACPI 스푸핑은 **1차 지문 제거는 성공적**이다. BOCHS/BXPC OEM 문자열, FADT "QEMU" HV Identity, `S%.02X` PCI 이름(슬롯 31 fallback 제외), WAET, DBUG, fw_cfg DSDT 노드, CPU/memory hotplug `_E02`/`_E03` 핸들러 — Pafish/al-khaser/VMDE 표준 체크리스트의 상위 10개 중 8개를 해결한다. OSYS/_OSI 블록 추가와 Preferred_PM_Profile 전환은 구조적으로 올바른 방향이다.

**그러나 2차 상관 탐지에는 패배**한다. 네 개의 모순되는 OEM 페르소나(DSDT `INTEL`/`U Rvp` + DSL `_ASUS_`/`Notebook` + SSDT1 `BOCHS`/`BXPCSSDT` + FADT Desktop Profile), 포트 0x510에서 여전한 `"QEMU"` 서명, `LEqual(_OSI, 1)` 비교 버그로 영원히 0x03E8에 고정된 OSYS, 100.00% SoH + 빈 OEM + 정적 _BST의 BAT0, 모든 테이블의 Creator ID `"ACPI"` + OEM Revision 1, AMD 패치의 `LPCB`/`get_mimic_pci_name` 내부 불일치 — 이 모두는 XSDT를 걸어 OEM 일관성을 확인하고, _BST를 주기적으로 샘플링하며, 테이블 헤더를 교차 상관시키는 Vanguard/BE/EAC/Denuvo 급 안티치트에 그대로 노출된다.

**가장 심각한 리스크는 호스트 지문의 바이너리 영구 각인**이다. 사용자가 OVMF.fd 또는 qemu 바이너리를 공유하면 호스트 OEMID/OEM Table ID/Creator ID/Preferred_PM_Profile/**배터리 시리얼 번호**가 그대로 유출된다. 사용자 문서에 이 경고가 없다면 "익명" 아티팩트 공유가 지문 유출 사고로 이어진다.

**핵심 수정 우선순위**:
1. `fake_battery.dsl` 호스트별 재합성(OEMID 동기, 랜덤화된 serial/model/OEM, EC 기반 OpRegion으로 _BST 드리프트).
2. `spoofed_devices.dsl` OEM을 FACP와 동기 또는 완전 제거.
3. fw_cfg key 0의 `"QEMU"` 리터럴 교체(SeaBIOS 핸드쉐이크 후 `fw_cfg_modify_bytes`).
4. `_OSI` 비교를 `aml_if(aml_call1("_OSI", ...))` 로 수정, 테이블을 Windows 2022(0x07E6)까지 확장, OSYS를 `\OSYS`로 이동, 디폴트를 0으로.
5. Creator ID 리터럴을 `"INTL"`/`"MSFT"`/`"AMI "` 중 플랫폼 일관적으로.
6. OEM Revision/Creator Revision을 FACP 오프셋 24/32에서 추출해 동기.
7. `get_mimic_pci_name` AMD 지원: slot 20 케이스, 버스 컨텍스트 전달, 디바이스 class 기반 네이밍.
8. `spoof_acpi`에 `set -euo pipefail` + nested-VM 가드 + sed 앵커링 + 백업 + 길이 검증.
9. README에 "이 바이너리는 호스트 지문을 담고 있으니 공유 시 전면 재빌드 필수" 경고.

현재 상태는 스크립트 키디 안티-VM은 격파하지만, 커밋 수준 안티치트에는 "AutoVirt로 빌드한 VM"이라는 **고유 서명을 오히려 새로 만든다**. 네 OEM 페르소나와 fw_cfg 포트 문자열만 통일해도 세 단계는 올라간다.

---

## 탐지 매트릭스 (상세)

| # | 탐지 프로브 | 소스 / 구현 | 결과 | 비고 |
|---|---|---|---|---|
| 1 | `strings qemu-system-x86_64 \| grep BOCHS` | aml-build.h 매크로 | **무력화** | APPNAME6 `BOCHS ` → `INTEL ` (AMD: `ALASKA`) |
| 2 | `strings qemu-system-x86_64 \| grep BXPC` | aml-build.h 매크로 | **무력화** | APPNAME8 `BXPC    ` → `U Rvp   ` (AMD: `A M I   `) |
| 3 | `acpidump -b \| strings \| grep BOCHS` | SSDT1.aml 생 블롭 | **여전히 노출** | fake_battery SSDT는 `-acpitable`로 raw 로드, OEM `BOCHS`/`BXPCSSDT` 유지 |
| 4 | `acpidump -b \| grep "_ASUS_"` | spoofed_devices.dsl (CUSTOM.aml) | **여전히 노출** | CUSTOM.aml OEM `_ASUS_`/`Notebook`은 재합성 안 됨 |
| 5 | `outw(0x0000,0x510); inb(0x511)×4` | hw/nvram/fw_cfg.c | **여전히 노출** | FW_CFG_SIGNATURE key 0에 `"QEMU"` 리터럴 유지, 주석만 추가 |
| 6 | FADT 268-275 (Hypervisor Vendor Identity) | hw/acpi/aml-build.c build_fadt | **무력화** | `"QEMU"` → 8바이트 0 |
| 7 | DMA 핸드쉐이크 at port 0x514 | hw/nvram/fw_cfg.c | **부분** | `QEMU CFG` → `QCOM CFG`, `" CFG"` 접미사 유지 + x86에 Qualcomm 매직 비정상 |
| 8 | `/sys/firmware/qemu_fw_cfg/` presence | sysfs 자동 생성 | **여전히 노출** | fw_cfg 포트 살아있음 |
| 9 | `acpidump \| iasl -d \| grep '^Device\s*\(S[0-9A-F]'` | pcihp.c get_mimic_pci_name | **거의 무력화** | `S00-S30` 전부 Intel 네임으로, **슬롯 31 func 1/4/5/6/7은 `S31X` fallback으로 여전히 매칭** |
| 10 | WAET 테이블 in XSDT | hw/i386/acpi-build.c | **무력화** | `build_waet` + `acpi_add_table` 삭제 |
| 11 | `\DBUG` 메서드 in DSDT | build_dbg_aml 호출 삭제 | **무력화** | QEMU 포트 0x402 디버그 객체 제거 |
| 12 | `\_SB.PCI0.FWCF` (QEMU0002) device | fw_cfg_add_acpi_dsdt 호출 삭제 | **무력화** | DSDT 열거 못 찾음 (포트는 살아있음) |
| 13 | `_GPE._E02` CPU hotplug handler | build_cpus_aml 삭제 | **무력화** | 단, `_CPC` 사라짐 → P-state 비일관성 |
| 14 | `_GPE._E03` memory hotplug handler | build_memory_hotplug_aml 삭제 | **무력화** | balloon/pc-dimm 증설 불가 |
| 15 | `acpidump \| grep "OEM ID" \| sort -u \| wc -l` (일관성) | 세 소스 미동기 | **여전히 노출** | DSDT `INTEL`+FACP `INTEL`+SSDT1 `BOCHS`+CUSTOM `_ASUS_` → 최소 3개 유니크 |
| 16 | `_OSI("Windows 2020")` on Win11 guest | acpi-build.c OSI 테이블 Windows 2015에서 끝남 | **여전히 노출** | `_OSI("Windows 2022")` 반환 0 → OSYS 비트업 못 함 |
| 17 | `\_SB.OSYS` 리터럴 값 읽기 | `LEqual(_OSI, 1)` 비교 버그 | **여전히 노출 (악화)** | `_OSI`는 Ones 리턴 → 모든 If 실행 안 됨 → OSYS 영원히 0x3E8 (유니크 서명) |
| 18 | OSYS at `\OSYS` 글로벌 스코프 | sb_scope 내부 선언 | **여전히 노출** | `\_SB.OSYS`에 위치 → 외부 AML 참조 실패 |
| 19 | OSYS 쓰기/읽기 비율 | 리더 없음 | **여전히 노출** | 쓰기 9회 읽기 0회 — 실 DSDT는 수십 분기 |
| 20 | `LEqual(_OSI(...), One)` 바이트 패턴 | aml_equal(..., aml_int(1)) | **여전히 노출** | 어느 공개 Intel DSDT에도 없는 유니크 바이트코드 |
| 21 | Battery `_BIF[9]` model empty | fake_battery.dsl 리터럴 | **여전히 노출** | 빈 문자열 → `Win32_PortableBattery` NULL |
| 22 | Battery `_BIF[10]` serial empty | fake_battery.dsl 리터럴 | **여전히 노출** | 빈 문자열 → Battery Report 플래그 |
| 23 | Battery `_BIF[12]` OEM empty | fake_battery.dsl 리터럴 | **여전히 노출** | 빈 문자열 |
| 24 | Battery Design == LastFullCharge (SoH 100%) | 둘 다 0x1770 | **여전히 노출** | SoH 100.00% 영구 → `powercfg /batteryreport` 플래그 |
| 25 | Battery `_BST` time-series drift | 리터럴 Package `{0,0,0x1770,0x39D0}` | **여전히 노출** | 몇 시간 샘플링 시 바이트 제로 드리프트 |
| 26 | Battery parent scope | `_SB.PCI0.BAT0` | **여전히 노출** | 실 노트북은 `_SB.PCI0.LPCB.EC0.BAT0` |
| 27 | `_BIX` 메서드 존재 | fake_battery.dsl에 없음 | **여전히 노출** | ACPI 4.0(2009) 표준 대체 메서드 미구현, OSYS Win2015 광고와 모순 |
| 28 | Battery `_STA` 메서드 vs 리터럴 | `Return(0x1F)` 리터럴 | **여전히 노출** | 실 펌웨어는 EC OpRegion 읽음 → 타이밍 프로브로 ~ns 감지 |
| 29 | SSDT 바이트 해시 (hashable fingerprint) | 정적 블롭, 바이트 단위 동일 | **여전히 노출** | 모든 AutoVirt 설치 전체 클러스터링 가능 |
| 30 | Design capacity vs OEM Table ID 모순 | 91.8 Wh + `U Rvp` 울트라북 RVP | **여전히 노출** | SMBIOS Type 22 교차 검증 즉시 플래그 |
| 31 | OEM Revision 유니폼 (= 1) | aml-build.c `build_append_int_noprefix(array, 1, 4)` | **여전히 노출** | 실 OEM은 date-BCD, 전역 1은 QEMU 유물 |
| 32 | Creator ID 리터럴 `"ACPI"` | aml-build.c 하드코드 | **sed 성공 시 완화, 실패 시 노출** | 실 ASL 코드 아님; 호스트 FACP+28 리라이트는 글로벌 비앵커 |
| 33 | C-state latency 101/1001 센티넬 | init_common_fadt_data | **여전히 노출** | ACPI 임계값(100/1000)에서 정확히 +1 → "거짓 센티넬" 서명 |
| 34 | FADT latency 광고 vs `_CST` 부재 | CPU hotplug AML 삭제됨 | **여전히 노출** | `plvl2/3_lat` 광고하는데 `_CST` 어디에도 없음 — Windows 전원 서브시스템 감지 |
| 35 | Preferred_PM_Profile=Desktop + 노트북 DSL | FADT=1 + spoofed_devices EC/FAN/TZ/BAT | **여전히 노출** | `spoof_acpi` sed 실패 시 영구 Desktop + 배터리 |
| 36 | `MCHC` + `MCFG` 공존 (메모리 컨트롤러 2x) | pcihp 00:00.0 + build_q35_dram_controller | **여전히 노출** | 한 DSDT에 DRAM 컨트롤러 두 다른 이름 — 실 펌웨어 없음 |
| 37 | `MCFG` device vs `MCFG` ACPI 테이블 시그니처 | build_q35_dram_controller | **여전히 노출** | 디바이스 이름이 테이블 시그니처 섀도잉 |
| 38 | AMD devfn 20 LPC named `RPA0` | get_mimic_pci_name 미대응 | **여전히 노출** | `PCI0.LPCB.PIRQ` 참조 → 존재하지 않는 디바이스 |
| 39 | DSDT fuzzy hash (ssdeep/TLSH) vs QEMU 코퍼스 | AML 코드젠 패턴 보존 | **여전히 노출** | 문자열 교체는 바이트의 <1% — 구조 매칭 임계값 통과 |
| 40 | `\GPE0` 또는 `\GPER` device 이름 패턴 | GPE0 → GPER 리네임 | **부분** | GPE0 지문은 사라졌지만 GPER는 AutoVirt 특유 새 서명 |
| 41 | `_HID=PNP0A06` for GPE resource stub | aml-build.c GPER | **여전히 노출** | 실 보드는 `PNP0C02` motherboard resources |
| 42 | i440fx DSDT에 OSYS 블록 없음 | q35-only 분기 | **여전히 노출** | pc-i440fx 게스트는 Intel OEM + OSYS 부재 더 강한 모순 |
| 43 | DMAR (Intel VT-d) 테이블 부재 | 미발행 | **여전히 노출** | Intel 플랫폼이라면 광고되어야 함 |
| 44 | IVRS (AMD-Vi) 테이블 부재 | AMD 패치에 미발행 | **여전히 노출** | AMD FCH 광고와 모순 |
| 45 | 호스트 OEMID 바이너리 각인 (shared binary) | spoof_acpi dd+sed | **host leak** | OVMF.fd/qemu 바이너리에 빌더 머신 벤더 노출 |
| 46 | 호스트 배터리 serial/model 복사 | grep-head-n1 배터리 SSDT | **critical host leak** | 디바이스 수준 유니크 — 공유 아티팩트가 물리 배터리 신원 유출 |
| 47 | FADT Hypervisor Vendor zero bytes 자체 | build_fadt 8바이트 0 | **부분** | "QEMU"보다 약하지만 베어메탈 평균 아님 |
| 48 | SMBIOS manufacturer `"Unknown"` | hw/i386/fw_cfg.c | **여전히 노출** | 안티치트 블랙리스트에 `Unknown` 리터럴 등재 — 일부 샘플 |
| 49 | fw_cfg FILE_DIR enumeration (key 0x0019) | 미변경 | **여전히 노출** | `etc/acpi/rsdp`, `bootorder`, `genroms/*` 리스트 자체가 QEMU 지문 |
| 50 | EDK2 PcdAcpiDefaultCreatorId = 0x20202020 (4공백) | MdeModulePkg.dec 정적 값 | **edk2.sh 실패 시 노출** | 어느 실 펌웨어도 공백 4개 Creator ID 안 씀 |
| 51 | 중첩 VM 호스트에서 BOCHS 재베이킹 | spoof_acpi nested-VM 가드 없음 | **구조적 노출** | KVM 호스트에서 빌드 시 BOCHS/BXPC가 그대로 다시 들어감 |
| 52 | Secure Boot 로 FACP 읽기 실패 → 빈 OEMID | dd 반환 체크 없음 | **구조적 노출** | `#define ACPI_BUILD_APPNAME6 ""` → 6바이트 NUL = 유니크 지문 |
