#!/usr/bin/env bash
# M15/L5: 배포 게이트(modules/07-deploy.sh)와 리포트 검사(check-finalize-report-schema.py)는 같은
# 리포트를 인정하고 같은 리포트를 거부한다. 완전한 샘플에서 한 곳씩 바꾼 리포트를 두 검사에 준다.
# 신선도와 VM 바인딩은 게이트만 본다. guest, libvirt, root 권한은 쓰지 않는다.
# check-guest-finalize-pipeline.sh 가 이 테스트를 부르므로 install.sh --self-check 에도 들어간다.
source "$(dirname "$0")/sandbox.sh"
uuid=12345678-90ab-cdef-1234-567890abcdef   # 샘플의 VM
{
    printf '%s\n' 'set -euo pipefail' 'log_info() { :; }' 'log_ok() { echo "OK $*"; }' \
        'log_warn() { echo "WARN $*"; }' 'die() { echo "DIE $*"; exit 1; }'
    source_of modules/07-deploy.sh | sed -n '/>>>STEALTHVM_FINALIZE_GATE_BEGIN/,/<<<STEALTHVM_FINALIZE_GATE_END/p'
    echo require_finalization_report
} >"$R/gate.sh"
grep -q '^require_finalization_report() {' "$R/gate.sh" || setup_error "no gate block in modules/07-deploy.sh"

# add NAME LABEL GATE SCHEMA [환경 변수...] [-- 인자...]: 사례 하나를 실행한다.
#   GATE    pass, 또는 게이트의 메시지에 있어야 할 문구
#   SCHEMA  pass, refuse, 또는 - (리포트 검사가 다루지 않는 사례)
#   인자    make-finalize-report.py 의 것. $S/NAME.json 이 이미 있으면 그 파일을 쓴다.
names=()
declare -A label gate schema
add() {
    local name="$1"; local -a env=()
    names+=("$name"); label[$name]="$2" gate[$name]="$3" schema[$name]="$4"
    shift 4
    while (( $# )) && [[ "$1" != -- ]]; do env+=("$1"); shift; done
    if (( $# )); then shift; fi
    while (( $(jobs -rp | wc -l) >= 8 )); do wait -n; done
    {
        [[ -e "$S/$name.json" ]] || "$PYTHON" -B -I "$ROOT/tests/make-finalize-report.py" "$S/$name.json" "$@"
        RUN_ENV=(VM_NAME=win11-qa SMBIOS_SYS_UUID="$uuid" STEALTHVM_QA_FINALIZE_REPORT="$S/$name.json" ${env[@]+"${env[@]}"})
        in_sandbox "$REAL_BASH" "$R/gate.sh"
        echo "gate rc=$?"
        "$PYTHON" -B -I "$ROOT/tests/check-finalize-report-schema.py" "$S/$name.json"
        echo "schema rc=$?"
    } >"$S/$name.log" 2>&1 </dev/null &
}

# ── 두 검사가 함께 정하는 것: 구조, 타입, 증거값, 판정의 일관성 ──
add complete "a complete report" pass pass
add bom "... with a byte order mark" pass pass -- --bom
add null-uuid "... without a UUID, bound to the image identity" pass pass \
    STEALTHVM_QA_IMAGE_IDENTITY=win11-qa-gold-2026Q4 -- image_identity.vm_uuid=null
broken() { add "$1" "$2" "$3" refuse -- "${@:4}"; }
broken pass-text "overall_pass as text" "overall_pass missing or not of type bool" 'overall_pass="true"'
broken version-2 "another schema version" "unsupported schema_version" 'schema_version="2.0"'
broken version-number "a schema version that is a number" "schema_version missing or not of type str" schema_version=1.0
broken other-schema "another schema" "스키마 불일치(other.report)" 'schema="other.report"'
broken no-summary "no summary" "summary missing" summary-
broken no-checks "no checks" "checks missing" checks-
broken no-host-field "a field missing in host" "host.os_build missing" host.os_build-
broken no-mode-field "a field missing in mode" "mode.strict_verify missing" mode.strict_verify-
broken no-count "a count missing in a check" "checks[0].residue_count missing" checks.0.residue_count-
broken check-text "a check that is not an object" "checks[0] is not an object" 'checks.0="clean"'
broken count-text "a count as text" "summary.unknown is not a count" 'summary.unknown="0"'
broken count-bool "a count that is true" "checks[1].protected_count is not a count" checks.1.protected_count=true
broken count-negative "a negative count" "summary.residue_items is not a count" summary.residue_items=-1
broken count-fraction "a fractional count" "summary.categories_total is not a count" summary.categories_total=6.0
broken pass-empty "a pass without any check" "overall_pass contradicts" 'checks=[]'
broken pass-listed "a pass with a listed residue" "overall_pass contradicts" 'residue_items=[{"category":"service","name":"vmci"}]'
broken pass-summary "a pass with residue in the summary" "overall_pass contradicts" summary.residue_items=2
broken pass-category "a pass with a category that has residue" "overall_pass contradicts" summary.categories_residue=1
broken pass-check "a pass with residue in a check" "overall_pass contradicts" checks.2.residue_count=1
broken edited "a verdict edited afterwards" "evidence_sha256 does not match" --keep-evidence 'checks.1.result="skipped"'
broken moved "the identity of another report" "evidence_sha256 does not match" --keep-evidence 'image_identity.image_id="gold-2"'
broken evidence-upper "an evidence value in capitals" "evidence_sha256 does not match" "evidence_sha256=\"$(printf 'A%.0s' {1..64})\""
broken name-newline "a VM name with a line break" "image_identity.vm_name is not plain text" 'image_identity.vm_name="win11-qa\nvm_uuid=x"'
broken id-number "an image ID that is not text" "image_identity.image_id is not plain text" image_identity.image_id=7
broken time-date "a date without a time" "generated_utc is not a UTC time" 'generated_utc="2026-12-29"'
broken time-zone "a time with an offset" "generated_utc is not a UTC time" 'generated_utc="2026-12-29T06:58:37+09:00"'
broken time-impossible "an impossible date" "generated_utc is not a UTC time" 'generated_utc="2026-13-40T06:58:37Z"'
wait
echo '[]' >"$S/list.json"; : >"$S/empty.json"; head -c 900 "$S/complete.json" >"$S/cut.json"
"$PYTHON" -I -c 'import sys; open(sys.argv[2], "wb").write(open(sys.argv[1], encoding="utf-8").read().encode("utf-16"))' \
    "$S/complete.json" "$S/utf16.json"
broken list "JSON that is not an object" "not a JSON object"
broken empty "an empty file" "not valid JSON"
broken cut "a file that was not copied to the end" "not valid JSON"
broken utf16 "a file in UTF-16" "not valid JSON"

# ── 게이트만 보는 것: 판정, 신선도, 바인딩, opt-out ──────────
only() { add "$1" "$2" "$3" - "${@:4}"; }
add residue "a consistent report with residue" "CLEAN 이 아님" pass -- overall_pass=false summary.residue_items=1 \
    summary.categories_residue=1 summary.categories_clean=5 checks.1.residue_count=1 'checks.1.result="residue"' \
    'residue_items=[{"category":"service","name":"vmci"}]'
only stale "a report older than seven days" "오래됨" -- --age 169
only almost-stale "... and one of almost seven days" pass -- --age 167
only max-age "STEALTHVM_QA_FINALIZE_MAX_AGE_HOURS" "오래됨" STEALTHVM_QA_FINALIZE_MAX_AGE_HOURS=1 -- --age 2
only max-age-text "... that is not a number" "시간 수를 숫자로" STEALTHVM_QA_FINALIZE_MAX_AGE_HOURS=1week
only future "a report from the future" "미래" -- --age -1
only clock-drift "... within the clock drift" pass -- --age -0.05
echo x >"$S/directory"; only missing "no report" "리포트 없음" STEALTHVM_QA_FINALIZE_REPORT="$S/none.json"
only no-path "no report path" "비어 있습니다" STEALTHVM_QA_FINALIZE_REPORT=
only other-name "a report of another VM" "VM 이름 불일치" VM_NAME=other-vm
only name-case "the VM name in another case" pass VM_NAME=WIN11-QA
only other-uuid "a report with another UUID" "UUID 불일치" SMBIOS_SYS_UUID=deadbeef-0000-4000-8000-000000000000
only name-only "a report bound by name only" "바인딩 토큰이 없습니다" SMBIOS_SYS_UUID=
only name-only-allowed "... if that is allowed" pass SMBIOS_SYS_UUID= STEALTHVM_QA_ALLOW_NAME_ONLY_BINDING=1
only image "the image identity instead of a UUID" pass SMBIOS_SYS_UUID= STEALTHVM_QA_IMAGE_IDENTITY=win11-qa-gold-2026Q4
only other-image "another image identity" "image identity 불일치" STEALTHVM_QA_IMAGE_IDENTITY=gold-1
only opt-out "STEALTHVM_ALLOW_UNFINALIZED_IMAGE=1" pass STEALTHVM_ALLOW_UNFINALIZED_IMAGE=1 STEALTHVM_QA_FINALIZE_REPORT=
only opt-out-gate "STEALTHVM_QA_FINALIZE_GATE=0" pass STEALTHVM_QA_FINALIZE_GATE=0 STEALTHVM_QA_FINALIZE_REPORT=
wait

# expected NAME: 두 판정이 기대와 같다.
expected() {
    local log="$S/$1.log"
    if [[ "${gate[$1]}" == pass ]]; then grep -qx "gate rc=0" "$log" || return 1
    else grep -qx "gate rc=1" "$log" && grep -F "DIE " "$log" | grep -qF -- "${gate[$1]}" || return 1; fi
    case "${schema[$1]}" in
        pass) grep -qx "schema rc=0" "$log" ;;
        refuse) grep -qxE "schema rc=[12]" "$log" && ! grep -q "Traceback" "$log" ;;
    esac
}
for name in "${names[@]}"; do
    cp "$S/$name.log" "$S/out"
    case "${gate[$name]}:${schema[$name]}" in
        pass:pass) verdict="both accept it" ;;
        *:refuse) verdict="both refuse it" ;;
        pass:-) verdict="accepted" ;;
        *) verdict="refused" ;;
    esac
    is "${label[$name]}: $verdict" 'expected "$name"'
done
run_fixture() { "$PYTHON" -B -I "$ROOT/tests/check-finalize-report-schema.py" "$ROOT/tests/fixtures/sample-finalize-report.json" >"$S/out" 2>&1; }
is "the committed sample passes the report check" run_fixture

# ── L5: 기능 검사를 실행하지 못한 종합 게이트는 PASS 가 아니다 ──
# 이 사본에는 guest/ 가 없을 수 있으므로 정적 검사 부분은 빼고 실행한다.
mkdir -p "$R/tests"
source_of tests/check-guest-finalize-pipeline.sh | sed '/^echo "== files =="/,/^# Functional tests/d' >"$R/tests/pipeline.sh"
for result in 0:0:PASS 77:77:INCOMPLETE 1:1:FAIL 2:1:FAIL; do
    IFS=: read -r functional want word <<<"$result"
    echo "exit $functional" >"$R/tests/check-finalize-gate.sh"
    run tests/pipeline.sh
    is "functional tests that end with $functional make the pipeline gate end with $want ($word)" \
        '[[ $rc == "$want" ]] && said "^RESULT: $word"'
done
finish
