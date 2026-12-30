# 모듈 15–40과 guest 도구의 변경 사항과 이전 방법

이미 이 모듈들을 설치해 쓰고 있는 host를 위한 안내다. 모듈 00–05는 [core-modules-migration.md](core-modules-migration.md)를 본다. 예전에는 일부만 적용하고도 성공으로 끝나던 경우가 이제 이전 상태로 되돌리거나 이유를 알리고 멈춘다.

## 1. 실행하기 전에 확인할 것

| 대상 | 달라진 점 | 할 일 |
|---|---|---|
| 기본값이 아닌 `STEALTHVM_PREFIX`나 `*_ENV_FILE` | 모듈 19, 21, 24, 25, 27, 28, 32는 systemd 유닛과 스크립트에 실제 경로를 적고, 모듈 26은 그 경로를 읽는 AppArmor 규칙을 더한다. 예전에는 `/opt/stealthvm`가 고정되어 있었다. | 경로를 바꿔 설치한 host에서는 해당 모듈을 다시 실행한다. 모듈 26은 `/srv` 같은 최상위 폴더 자체를 `STEALTHVM_PREFIX`로 받지 않는다. QEMU가 그 아래를 모두 읽게 되기 때문이다. |
| `STEALTHVM_PROFILE_ENV_FILE`, `PROFILE_ENV_FILE` | 같은 파일을 가리키는 두 이름이다. 값이 서로 다르면 멈춘다. | 하나만 설정한다. |
| `conf/stealthvm.conf.d/30-r11-amd.conf` | `stealthvm.conf`에 있는 값을 덮어쓰지 않고 빠진 값만 채운다. | 이 조각을 고쳐 켜 둔 기능은 `stealthvm.conf`로 옮긴다. |
| libvirt 훅 (모듈 23) | libvirt 6.5.0부터는 libvirt가 `qemu.d`를 직접 실행하므로 `/etc/libvirt/hooks/qemu` 중계 스크립트를 설치하지 않고, 예전에 설치한 것은 원래 훅으로 되돌린다. | 누가 만든 훅인지 알 수 없거나 `qemu.backup`이 이미 있으면 아무것도 바꾸지 않고 멈춘다. 두 파일을 확인해 정리한 뒤 다시 실행한다. |
| AppArmor 로컬 규칙 (모듈 26) | 이 도구의 표시가 짝이 맞지 않으면 바꾸지 않고, 규칙을 다시 읽지 못하면 원본을 복원하고 실패한다. | 알려 주는 파일에서 표시 사이의 내용을 직접 확인한다. |
| 프로필 병합 (모듈 33) | 기존 키를 확인할 수 없으면 `profile-env`를 바꾸지 않는다. | 오류가 나면 모듈 00으로 `profile-env`를 다시 만든다. |
| MMIO 규칙 (모듈 39) | `manifest.json`의 `managed`에 적힌 규칙만 바꾸거나 지운다. 직접 등록한 `rule-*.json`은 남는다. | 예전 매니페스트에는 `managed`가 없어 멈춘다. 확인한 뒤 매니페스트와 모듈 39가 만든 규칙을 지우고 다시 실행한다. [자세한 설명](../patches/host-mmio/README.md) |
| EDID (모듈 40) | 이름은 다르지만 같은 파일 이름이 되는 다른 VM의 결과를 덮어쓰지 않는다. 매니페스트가 없는 EDID도 마찬가지다. | VM 이름이나 `EDID_OUTPUT_DIR`을 바꾸거나, 필요 없는 파일을 옮긴다. |
| vTPM EK 인증서 (`ek-cert-inject.sh`) | `tpm2_getcap`이 필요하다. 기존 인덱스가 있는지 확인하지 못하거나 백업을 검증하지 못하면 바꾸지 않는다. | `tpm2-tools`를 설치한다. |
| guest 정리 | `cleanup.ps1 -Apply`는 이벤트 로그와 WMI 저장소를 건드리지 않는다. | [qa-image-finalization.md](qa-image-finalization.md)의 별도 옵션, 종료 코드, 보고서 항목을 본다. |

## 2. 실패했을 때 남는 것

- 모듈 15, 17, 20, 22, 23, 26, 33의 설정 파일은 한 묶음으로 바뀐다. 먼저 `STEALTHVM_RUN_DIR`(기본 `/var/lib/stealthvm/run`)에 원본을 백업하고, 실패하면 복원해 내용을 대조한다.
- KVM 패치를 적용하는 모듈(17, 19, 21, 23, 24, 27, 28)은 패치, 빌드, 설치 중 하나라도 실패하면 커널 소스와 설치된 모듈을 같은 방식으로 되돌린다. 성공하면 빌드된 `kvm.ko`, `kvm-intel.ko`, `kvm-amd.ko`를 모두 설치한다. 예전의 23과 28은 `kvm.ko`만 설치했다.
- 복원을 확인하지 못했거나 강제로 종료되면 `<모듈>.txn.*` 폴더가 남는다. 그 안의 `paths`에 원래 경로가 적혀 있다. 확인한 뒤 직접 지운다.
- 모듈 19, 21, 24, 25, 27, 28, 32의 환경 파일, 스크립트, 유닛은 하나씩 바뀐다. 도중에 실패하면 원인을 고치고 모듈을 다시 실행한다.
- 모듈 22는 파일을 쓴 결과(`files=`)와 DSDT 검사 결과(`verify=`)를 요약에 따로 적는다. 검사만 실패하면 파일은 남는다. 다음 모듈 09 빌드에 필요하기 때문이다.

## 3. 종료 코드

| 모듈 | 코드 | 뜻 |
|---|---|---|
| 29 | 0 | 어긋난 값이 없다. 마지막 줄이 `result: INCOMPLETE`이면 비교하지 못한 항목이 있으므로 정합이 확인된 것은 아니다. `result:` 줄이 없으면 이 프로필에서는 검사하지 않은 것이다. |
| 32 (`STEALTHVM_HV_NESTED_UNINSTALL=1`) | 1 | 초기화하거나 지우지 못한 항목이 있다. 설치 기록을 남겨 두므로 다시 실행할 수 있다. |
| 34 | 73 | 모듈 08에 넘길 빌드 요청 파일을 쓰지 못했다. 예전에는 이 경우에도 성공으로 끝났다. |
| 37 | 66 | AMD CPU가 아니거나 IBS가 없어서 아무것도 쓰지 않았거나, IBS MSR 열 개를 모두 쓰지는 못했다. 몇 개를 썼는지 알린다. |
| 38 | 74 | 매개변수는 있지만 커널이 값을 거부했다. 매개변수가 없는 `kvm.ko`이면 `result=deferred`와 0이다. |

## 4. 회귀 테스트

아래 테스트는 저장소 사본과 host 디렉터리 대역에서 실행되므로 host를 바꾸지 않고 root 권한도 필요 없다. 종료 코드 2는 입력 파일이 없다는 뜻이고, 77은 필요한 도구나 원본 트리가 없어 확인하지 못했다는 뜻이다. 둘 다 통과가 아니다. `install.sh --self-check`의 게이트 목록에는 아직 없다.

| 테스트 | 대상 |
|---|---|
| `tests/check-file-txn.sh` | 여러 파일의 백업과 복원 (`lib/file-txn.sh`) |
| `tests/check-kvm-patch-rollback.sh` | KVM 패치 적용과 되돌리기 (`lib/kvm-patch.sh`) |
| `tests/check-publish-rollback.sh` | 모듈 15, 20, 22 |
| `tests/check-service-env-paths.sh` | 사용자가 바꾼 경로 (19, 21, 24, 25, 27, 28, 32) |
| `tests/check-module-results.sh` | 모듈 19, 32, 34, 37, 38의 결과 보고 |
| `tests/check-libvirt-hook-ownership.sh` | 모듈 23의 훅 |
| `tests/check-apparmor-rollback.sh` | 모듈 26 (되돌리기, 사용자가 바꾼 경로) |
| `tests/check-coherence-result.sh` | 모듈 29의 판정 |
| `tests/check-profile-env-merge.sh` | 모듈 33의 병합 |
| `tests/check-host-mmio-staging.sh` | 모듈 39 |
| `tests/check-edid-publish.sh` | 모듈 40 |
| `tests/check-guest-residue-model.sh` | guest 정리 도구 (Windows에서만) |

`VMTEST_REV=<커밋>`을 주면 그 커밋의 파일로 실행한다. 고치기 전 코드에서 테스트가 정말 실패하는지 확인할 때 쓴다. guest 테스트에는 쓸 수 없다.
