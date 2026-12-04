#!/bin/bash

# 測試 kde proj data 的前置檢查與路徑（scripts/utils/project-data.sh）

echo "===== kde proj data 前置檢查測試 ====="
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

ok() { "$@" >/dev/null 2>&1; }
not_ok() { ! "$@" >/dev/null 2>&1; }

echo "--- 環境類型 ---"
ENV_TYPE=kind; check "kind 通過" ok exit_if_project_data_unsupported
ENV_TYPE=k3d; check "k3d 通過" ok exit_if_project_data_unsupported
ENV_TYPE=k8s; check "k8s 失敗" not_ok exit_if_project_data_unsupported
ENV_TYPE=; check "空字串失敗" not_ok exit_if_project_data_unsupported
ENV_TYPE=k8s
MSG=$(exit_if_project_data_unsupported 2>&1)
check "錯誤訊息說明原因" grep -q "workspace" <<< "${MSG}"

echo "--- 路徑 ---"
KDE_PATH=/ws
CUR_ENV=dev
check "data 目錄" test "$(get_project_data_dir p1)" == "/ws/.kde-data/dev/p1"
check "layout 目錄" test "$(get_project_data_layout p1)" == "/ws/.kde-data/dev/p1/layout"

echo "--- KDE_DATA_REPOSITORY ---"
KDE_DATA_REPOSITORY=""
check "未設定 → 失敗" not_ok get_project_data_repository p1
MSG=$(get_project_data_repository p1 2>&1)
check "錯誤訊息提到 kde.env" grep -q "kde.env" <<< "${MSG}"
KDE_DATA_REPOSITORY="reg.example.com/kde-data"
check "組出 repository" test "$(get_project_data_repository p1)" == "reg.example.com/kde-data/dev/p1"
KDE_DATA_REPOSITORY="reg.example.com/kde-data/"
check "結尾 / 不會產生 //" test "$(get_project_data_repository p1)" == "reg.example.com/kde-data/dev/p1"
KDE_DATA_REPOSITORY="reg.example.com/kde-data//"
check "結尾多個 / 也不會產生 //" test "$(get_project_data_repository p1)" == "reg.example.com/kde-data/dev/p1"

echo "--- .kde-data 是否被 ignore ---"
KDE_PATH=${TEST_ROOT}/ws-ignored
mkdir -p "${KDE_PATH}"
git init -q "${KDE_PATH}"
echo "/.kde-data" > "${KDE_PATH}/.gitignore"
check "有 /.kde-data → 通過" ok exit_if_project_data_not_ignored

KDE_PATH=${TEST_ROOT}/ws-not-ignored
mkdir -p "${KDE_PATH}"
git init -q "${KDE_PATH}"
echo "/.openclaw*" > "${KDE_PATH}/.gitignore"
check "沒有 → 失敗" not_ok exit_if_project_data_not_ignored
MSG=$(exit_if_project_data_not_ignored 2>&1)
check "錯誤訊息給出要加的那一行" grep -qx "   /.kde-data" <<< "${MSG}"
check "錯誤訊息說明風險" grep -q "commit" <<< "${MSG}"

KDE_PATH=${TEST_ROOT}/ws-not-git
mkdir -p "${KDE_PATH}"
check "workspace 不是 git repo → 通過" ok exit_if_project_data_not_ignored

echo ""
echo "===== 結果：${PASSED_TESTS}/${TOTAL_TESTS} 通過 ====="
if [[ ${FAILED_TESTS} -gt 0 ]]; then
    exit 1
fi
