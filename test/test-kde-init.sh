#!/bin/bash

# 測試 kde init 與 kde docs 的檔案複製（docs/requirements/09-gaps.md 的 GAP-02、GAP-03），
# 以及 kde init 在不是 git repo 時執行 git init（docs/adr/0003）
#
# - GAP-02：全新目錄執行 kde init 時，<workspace>/docs/ 不存在，複製文件失敗、結束碼 1
# - GAP-03：docs/kde-cli 已存在時，cp -r 會複製成 docs/kde-cli/docs/ 巢狀目錄
# - 重複 init 不可以蓋掉使用者自訂的 .gitignore，也不可以蓋掉既有的文件
# - 不是 git repo 時 git init、不建立 commit；已經是 repo（或位於上層 repo 之內）時不動
#
# 只操作暫存目錄裡的檔案，不碰 docker。

echo "===== kde init / kde docs 測試 ====="
echo ""

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_ROOT=$(mktemp -d)
trap "rm -rf ${TEST_ROOT}" EXIT

TOTAL_TESTS=0
PASSED_TESTS=0
FAILED_TESTS=0

check() {
    local test_name=$1
    shift
    TOTAL_TESTS=$((TOTAL_TESTS + 1))
    if "$@"; then
        echo "  ✓ ${test_name}"
        PASSED_TESTS=$((PASSED_TESTS + 1))
    else
        echo "  ✗ ${test_name}"
        FAILED_TESTS=$((FAILED_TESTS + 1))
    fi
}

kde() {
    bash ${REPO_ROOT}/kde.sh -C "${WS}" "$@"
}

# 拿 repo 的 docs/ 底下一個一定存在的檔案，用來確認文件確實複製過去
SAMPLE_DOC=core/quick-reference.md

echo "--- 全新目錄執行 init（GAP-02）---"
WS=${TEST_ROOT}/ws1
mkdir -p ${WS}
OUTPUT=$(kde init 2>&1); RC=$?
check "結束碼為 0" test ${RC} -eq 0
check "建立 kde.env" test -f ${WS}/kde.env
check "建立 .gitignore" test -f ${WS}/.gitignore
check "文件複製到 docs/kde-cli" test -f ${WS}/docs/kde-cli/${SAMPLE_DOC}
[[ ${RC} -ne 0 ]] && echo "${OUTPUT}" | sed 's/^/    /'

echo "--- 重複執行 init ---"
echo "# 使用者自訂的規則" >> ${WS}/.gitignore
echo "使用者改過的文件" > ${WS}/docs/kde-cli/${SAMPLE_DOC}
OUTPUT=$(kde init 2>&1); RC=$?
check "結束碼為 0" test ${RC} -eq 0
check "沒有產生巢狀的 docs/kde-cli/docs（GAP-03）" test ! -e ${WS}/docs/kde-cli/docs
check "自訂的 .gitignore 沒有被範本蓋掉" grep -q "使用者自訂的規則" ${WS}/.gitignore
check "既有的文件沒有被覆蓋" grep -q "使用者改過的文件" ${WS}/docs/kde-cli/${SAMPLE_DOC}
check "提示改用 kde docs 更新文件" grep -q "kde docs" <<< "${OUTPUT}"

echo "--- 已有 docs/（但沒有 kde-cli）的目錄執行 init ---"
WS=${TEST_ROOT}/ws2
mkdir -p ${WS}/docs
echo "專案自己的文件" > ${WS}/docs/own.md
kde init > /dev/null 2>&1; RC=$?
check "結束碼為 0" test ${RC} -eq 0
check "文件複製到 docs/kde-cli" test -f ${WS}/docs/kde-cli/${SAMPLE_DOC}
check "沒有產生巢狀的 docs/kde-cli/docs" test ! -e ${WS}/docs/kde-cli/docs
check "專案自己的 docs/own.md 還在" test -f ${WS}/docs/own.md

echo "--- kde docs 回答 n ---"
WS=${TEST_ROOT}/ws1
echo n | kde docs > /dev/null 2>&1
check "文件維持原樣" grep -q "使用者改過的文件" ${WS}/docs/kde-cli/${SAMPLE_DOC}

echo "--- kde docs 回答 y（GAP-03 的另一處）---"
echo "多出來的檔案" > ${WS}/docs/kde-cli/extra.md
echo y | kde docs > /dev/null 2>&1; RC=$?
check "結束碼為 0" test ${RC} -eq 0
check "沒有產生巢狀的 docs/kde-cli/docs" test ! -e ${WS}/docs/kde-cli/docs
check "文件被換成 kde-cli 的版本" cmp -s ${REPO_ROOT}/docs/${SAMPLE_DOC} ${WS}/docs/kde-cli/${SAMPLE_DOC}
check "舊的多餘檔案被清掉" test ! -e ${WS}/docs/kde-cli/extra.md

echo "--- git init（ADR-0003 決策 8、9）---"
WS=${TEST_ROOT}/ws-git-new
mkdir -p ${WS}
OUTPUT=$(kde init 2>&1); RC=$?
check "結束碼為 0" test ${RC} -eq 0
check "不是 git repo 時執行 git init" test -d ${WS}/.git
check "不建立 commit" bash -c "! git -C ${WS} rev-parse --verify -q HEAD >/dev/null"
check "提示已 git init" grep -q "git init" <<< "${OUTPUT}"

WS=${TEST_ROOT}/ws-git-existing
mkdir -p ${WS}
git init -q ${WS}
git -C ${WS} -c user.name=test -c user.email=test@example.com commit -q --allow-empty -m first
HEAD_BEFORE=$(git -C ${WS} rev-parse HEAD)
OUTPUT=$(kde init 2>&1); RC=$?
check "已是 git repo：結束碼為 0" test ${RC} -eq 0
check "已是 git repo：HEAD 不變" test "$(git -C ${WS} rev-parse HEAD)" == "${HEAD_BEFORE}"
check "已是 git repo：沒有提示 git init" bash -c "! grep -q 'git init' <<< '${OUTPUT}'"

PARENT=${TEST_ROOT}/parent-repo
mkdir -p ${PARENT}/sub/ws
git init -q ${PARENT}
WS=${PARENT}/sub/ws
OUTPUT=$(kde init 2>&1); RC=$?
check "位於上層 repo 之內：結束碼為 0" test ${RC} -eq 0
check "位於上層 repo 之內：不另外 git init" test ! -e ${WS}/.git

echo ""
echo "===== 結果：${PASSED_TESTS}/${TOTAL_TESTS} 通過 ====="
if [[ ${FAILED_TESTS} -gt 0 ]]; then
    exit 1
fi
