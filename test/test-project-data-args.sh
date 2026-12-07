#!/bin/bash

# 測試 kde proj data 的參數解析（scripts/utils/project-data.sh 的 parse_project_data_args）

echo "===== kde proj data 參數解析測試 ====="
echo ""

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${REPO_ROOT}/scripts/utils/project-data.sh"

TOTAL_TESTS=0
PASSED_TESTS=0
FAILED_TESTS=0

check() {
    local name=$1
    shift
    TOTAL_TESTS=$((TOTAL_TESTS + 1))
    if "$@"; then
        PASSED_TESTS=$((PASSED_TESTS + 1))
        echo "  ✓ ${name}"
    else
        FAILED_TESTS=$((FAILED_TESTS + 1))
        echo "  ✗ ${name}"
    fi
}

# 執行解析並記下回傳值（不讓說明文字洗版）
RC=0
parse() {
    RC=0
    parse_project_data_args "$@" >/dev/null 2>&1 || RC=$?
}

echo "--- 說明與錯誤 ---"
parse; check "沒有 action → 2" test ${RC} -eq 2
parse -h; check "-h → 2" test ${RC} -eq 2
parse --help; check "--help → 2" test ${RC} -eq 2
parse save -h; check "save -h → 2" test ${RC} -eq 2
parse snapshot; check "未知 action → 1" test ${RC} -eq 1
parse save --bogus; check "未知旗標 → 1" test ${RC} -eq 1
parse list extra; check "list 不接受位置參數 → 1" test ${RC} -eq 1
parse push a b; check "push 只收一個 tag → 1" test ${RC} -eq 1

echo "--- 預設值 ---"
parse save
check "save → 0" test ${RC} -eq 0
check "DATA_ACTION=save" test "${DATA_ACTION}" == "save"
check "DATA_TAG 預設為空" test -z "${DATA_TAG}"
check "DATA_YES 預設 false" test "${DATA_YES}" == "false"
check "DATA_PUSH 預設 false" test "${DATA_PUSH}" == "false"
check "DATA_FORCE 預設 false" test "${DATA_FORCE}" == "false"
check "DATA_REMOTE 預設 false" test "${DATA_REMOTE}" == "false"

echo "--- tag ---"
parse save -t abc; check "save -t abc" test ${RC} -eq 0 -a "${DATA_TAG}" == "abc"
parse save --tag abc; check "save --tag abc" test ${RC} -eq 0 -a "${DATA_TAG}" == "abc"
parse push abc; check "push abc → DATA_TAG=abc" test ${RC} -eq 0 -a "${DATA_TAG}" == "abc"
parse push; check "push 不帶 tag → 空字串" test ${RC} -eq 0 -a -z "${DATA_TAG}"
parse save -t 'a/b'; check "tag 含 / → 1" test ${RC} -eq 1
parse save -t '-x'; check "tag 以 - 開頭 → 1" test ${RC} -eq 1
parse save -t; check "-t 沒有值 → 1" test ${RC} -eq 1
LONG_TAG=$(printf 'a%.0s' $(seq 1 129))
parse save -t "${LONG_TAG}"; check "tag 長度 129 → 1" test ${RC} -eq 1
parse save -t "${LONG_TAG:0:128}"; check "tag 長度 128 → 0" test ${RC} -eq 0
check "is_valid_data_tag bug-1234" test "$(is_valid_data_tag bug-1234)" == "true"
check "is_valid_data_tag .x" test "$(is_valid_data_tag .x)" == "false"

echo "--- restore 的參數 ---"
parse restore; check "restore 不帶參數 → DATA_REF 空" test ${RC} -eq 0 -a -z "${DATA_REF}"
parse restore 20261204-120000; check "restore <tag>" test ${RC} -eq 0 -a "${DATA_REF}" == "20261204-120000"
parse restore "reg/x@sha256:abc"; check "restore <ref>" test ${RC} -eq 0 -a "${DATA_REF}" == "reg/x@sha256:abc"

echo "--- 旗標 ---"
parse save -y; check "save -y" test "${DATA_YES}" == "true"
parse save --yes --push; check "save --yes --push" test "${DATA_YES}" == "true" -a "${DATA_PUSH}" == "true"
parse restore -f; check "restore -f" test "${DATA_FORCE}" == "true"
parse restore --force x; check "restore --force x" test "${DATA_FORCE}" == "true" -a "${DATA_REF}" == "x"
parse list --remote; check "list --remote" test "${DATA_REMOTE}" == "true"

echo "--- 旗標不跨 action ---"
parse push -y; check "push -y → 1" test ${RC} -eq 1
parse restore --push; check "restore --push → 1" test ${RC} -eq 1
parse save -f; check "save -f → 1" test ${RC} -eq 1
parse save --remote; check "save --remote → 1" test ${RC} -eq 1
parse list -t x; check "list -t → 1" test ${RC} -eq 1

echo "--- delete ---"
parse delete s1; check "delete s1 → DATA_TAG=s1" test ${RC} -eq 0 -a "${DATA_TAG}" == "s1" -a "${DATA_YES}" == "false"
parse delete s1 -y; check "delete s1 -y → DATA_YES=true" test ${RC} -eq 0 -a "${DATA_YES}" == "true"
parse delete -y s1; check "delete -y s1（旗標在前）" test ${RC} -eq 0 -a "${DATA_TAG}" == "s1"
parse delete; check "delete 沒有 tag → 1" test ${RC} -eq 1
parse delete -y; check "delete -y 沒有 tag → 1" test ${RC} -eq 1
parse delete a b; check "delete 只收一個 tag → 1" test ${RC} -eq 1
parse delete "a/b"; check "delete 無效 tag → 1" test ${RC} -eq 1
parse delete s1 --push; check "delete --push → 1" test ${RC} -eq 1
parse restore -y; check "restore -y → 1" test ${RC} -eq 1

echo ""
echo "===== 結果：${PASSED_TESTS}/${TOTAL_TESTS} 通過 ====="
if [[ ${FAILED_TESTS} -gt 0 ]]; then
    exit 1
fi
