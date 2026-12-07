#!/bin/bash

# 測試 kde proj data 的 manifest（write_project_data_manifest、read_project_data_manifest）

echo "===== kde proj data manifest 測試 ====="
echo ""

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${REPO_ROOT}/scripts/utils/project-data.sh"

TEST_ROOT=$(mktemp -d)
trap 'rm -rf "${TEST_ROOT}"' EXIT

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

GIT_ID=(-c user.name=test -c user.email=test@example.com)
M=${TEST_ROOT}/manifest
get() { read_project_data_manifest "${M}" "$1"; }

# workspace（git repo）與專案、code repo（有 remote）
KDE_PATH=${TEST_ROOT}/ws
CUR_ENV=dev
P=${KDE_PATH}/environments/dev/namespaces/p1
mkdir -p "${P}/data-0"
git init -q "${KDE_PATH}"
printf '/environments/*/namespaces/*/*/\n' > "${KDE_PATH}/.gitignore"
echo "KDE_PIPELINE_STAGES=deploy" > "${P}/project.env"
git -C "${KDE_PATH}" add -A
git -C "${KDE_PATH}" "${GIT_ID[@]}" commit -qm init
WS_HEAD=$(git -C "${KDE_PATH}" rev-parse HEAD)

git init -q --bare "${TEST_ROOT}/remote.git"
git clone -q "${TEST_ROOT}/remote.git" "${P}/app" 2>/dev/null
echo v1 > "${P}/app/main.go"
git -C "${P}/app" add -A
git -C "${P}/app" "${GIT_ID[@]}" commit -qm v1
git -C "${P}/app" push -q origin HEAD 2>/dev/null
APP_HEAD=$(git -C "${P}/app" rev-parse HEAD)

DATA_CODE_DIRS=(app)

echo "--- 乾淨的 workspace 與 repo ---"
OUT=$(write_project_data_manifest "${P}" "${M}" data-0 data-1)
check "FORMAT=1" test "$(get KDE_DATA_FORMAT)" == "1"
check "ENV" test "$(get KDE_DATA_ENV)" == "dev"
check "PROJECT" test "$(get KDE_DATA_PROJECT)" == "p1"
check "CREATED_AT 有值" test -n "$(get KDE_DATA_CREATED_AT)"
check "WORKSPACE_COMMIT 正確" test "$(get KDE_DATA_WORKSPACE_COMMIT)" == "${WS_HEAD}"
check "WORKSPACE_DIRTY=false" test "$(get KDE_DATA_WORKSPACE_DIRTY)" == "false"
check "CODE_REPOS=app" test "$(get KDE_DATA_CODE_REPOS)" == "app"
check "CODE_COMMIT 正確" test "$(get KDE_DATA_CODE_COMMIT)" == "${APP_HEAD}"
check "CODE_DIRTY=false" test "$(get KDE_DATA_CODE_DIRTY)" == "false"
check "CODE_PUSHED=true" test "$(get KDE_DATA_CODE_PUSHED)" == "true"
check "PVCS 逗號分隔" test "$(get KDE_DATA_PVCS)" == "data-0,data-1"
check "沒有警告" test -z "${OUT}"

echo "--- 修改被追蹤的檔案 ---"
echo "KDE_PIPELINE_STAGES=build,deploy" > "${P}/project.env"
echo v2 > "${P}/app/main.go"
OUT=$(write_project_data_manifest "${P}" "${M}" data-0)
check "WORKSPACE_DIRTY=true" test "$(get KDE_DATA_WORKSPACE_DIRTY)" == "true"
check "CODE_DIRTY=true" test "$(get KDE_DATA_CODE_DIRTY)" == "true"
check "警告 workspace 未 commit" grep -q "workspace 有未 commit" <<< "${OUT}"
check "警告 code 未 commit" grep -q "app 有未 commit" <<< "${OUT}"
git -C "${KDE_PATH}" checkout -q -- .
git -C "${P}/app" checkout -q -- .

echo "--- 本機多一個 commit ---"
echo v3 > "${P}/app/main.go"
git -C "${P}/app" "${GIT_ID[@]}" commit -qam v3
OUT=$(write_project_data_manifest "${P}" "${M}" data-0)
check "CODE_PUSHED=false" test "$(get KDE_DATA_CODE_PUSHED)" == "false"
check "警告未 push，並說明是依本機記錄判斷" grep -q "還沒 push.*沒有 fetch" <<< "${OUT}"

echo "--- 沒有 remote ---"
git init -q "${P}/solo"
echo x > "${P}/solo/x"
git -C "${P}/solo" add -A
git -C "${P}/solo" "${GIT_ID[@]}" commit -qm x
DATA_CODE_DIRS=(solo)
write_project_data_manifest "${P}" "${M}" data-0 >/dev/null
check "沒有 remote → CODE_PUSHED=false" test "$(get KDE_DATA_CODE_PUSHED)" == "false"

echo "--- 多個 repo ---"
DATA_CODE_DIRS=(app solo)
write_project_data_manifest "${P}" "${M}" data-0 >/dev/null
check "CODE_REPOS 逗號分隔" test "$(get KDE_DATA_CODE_REPOS)" == "app,solo"
check "CODE_COMMIT 依相同順序" test "$(get KDE_DATA_CODE_COMMIT)" == "$(git -C "${P}/app" rev-parse HEAD),$(git -C "${P}/solo" rev-parse HEAD)"

echo "--- repo 目錄不存在 ---"
DATA_CODE_DIRS=(missing)
write_project_data_manifest "${P}" "${M}" data-0 >/dev/null 2>&1; RC=$?
check "不報錯" test ${RC} -eq 0
check "CODE_COMMIT 為空" test -z "$(get KDE_DATA_CODE_COMMIT)"
check "CODE_DIRTY=false" test "$(get KDE_DATA_CODE_DIRTY)" == "false"
check "CODE_PUSHED=false" test "$(get KDE_DATA_CODE_PUSHED)" == "false"
DATA_CODE_DIRS=()
write_project_data_manifest "${P}" "${M}" data-0 >/dev/null 2>&1; RC=$?
check "沒有 code repo 也不報錯" test ${RC} -eq 0 -a -z "$(get KDE_DATA_CODE_REPOS)"

echo "--- workspace 不是 git repo ---"
KDE_PATH=${TEST_ROOT}/not-git
mkdir -p "${KDE_PATH}"
write_project_data_manifest "${P}" "${M}" data-0 >/dev/null 2>&1
check "WORKSPACE_COMMIT 為空" test -z "$(get KDE_DATA_WORKSPACE_COMMIT)"
check "WORKSPACE_DIRTY=false" test "$(get KDE_DATA_WORKSPACE_DIRTY)" == "false"

echo "--- read_project_data_manifest ---"
cat > "${M}" <<'EOT'
KDE_DATA_FORMAT=1
KDE_DATA_ENV=$(touch /tmp/kde-data-pwned-test)
KDE_DATA_X=a=b=c
KDE_DATA_CRLF=v
EOT
printf 'KDE_DATA_WIN=w\r\n' >> "${M}"
rm -f /tmp/kde-data-pwned-test
check "值裡有 = 時完整保留" test "$(get KDE_DATA_X)" == "a=b=c"
check "不存在的 key 回傳空字串" test -z "$(get KDE_DATA_NOPE)"
check "惡意內容原樣讀出" test "$(get KDE_DATA_ENV)" == '$(touch /tmp/kde-data-pwned-test)'
check "惡意內容沒有被執行" test ! -e /tmp/kde-data-pwned-test
check "去掉 CRLF 的 \\r" test "$(get KDE_DATA_WIN)" == "w"
check "檔案不存在回傳空字串" test -z "$(read_project_data_manifest "${TEST_ROOT}/nope" KDE_DATA_FORMAT)"

echo ""
echo "===== 結果：${PASSED_TESTS}/${TOTAL_TESTS} 通過 ====="
if [[ ${FAILED_TESTS} -gt 0 ]]; then
    exit 1
fi
