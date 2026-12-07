#!/bin/bash

# 測試 kde proj data 判斷專案是否在跑（is_project_deployed、exit_if_project_deployed）
# 用假的 docker 與 is_env_running，不連叢集。

echo "===== kde proj data 專案狀態測試 ====="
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

CUR_ENV=dev
ENVIROMENTS_PATH=/ws/environments
KUBE_CONFIG_DIR=kubeconfig

STUB_ENV_RUNNING=true
is_env_running() { echo "${STUB_ENV_RUNNING}"; }

# 假的 docker：依 STUB_NS / STUB_PODS 模擬 kubectl 的輸出
STUB_NS=true
STUB_PODS=""
STUB_FAIL=false
DOCKER_CALLED=false
docker() {
    DOCKER_CALLED=true
    if [[ "${STUB_FAIL}" == "true" ]]; then
        return 1
    fi
    if [[ "${STUB_NS}" != "true" ]]; then
        return 0
    fi
    [[ -n "${STUB_PODS}" ]] && printf '%s\n' "${STUB_PODS}"
    return 0
}

echo "--- is_project_deployed ---"
STUB_ENV_RUNNING=false; DOCKER_CALLED=false
check "環境沒在跑 → false" test "$(is_project_deployed p1)" == "false"
STUB_ENV_RUNNING=true
STUB_NS=false
check "namespace 不存在 → false" test "$(is_project_deployed p1)" == "false"
STUB_NS=true; STUB_PODS=""
check "namespace 存在但沒有 Pod → false" test "$(is_project_deployed p1)" == "false"
STUB_PODS="pod/web-1"
check "有 Pod → true" test "$(is_project_deployed p1)" == "true"
STUB_PODS="pod/mysql-0"   # Terminating 的 Pod 仍會被 get pods 列出
check "有 Terminating 的 Pod → true" test "$(is_project_deployed p1)" == "true"
STUB_FAIL=true
check "查詢失敗 → 視為 true" test "$(is_project_deployed p1 2>/dev/null)" == "true"
check "查詢失敗 → 狀態為 error" test "$(get_project_deploy_state p1)" == "error"
STUB_FAIL=false

echo "--- 查詢指令 ---"
SCRIPT_FILE=$(mktemp)
run_project_data_kubectl() { echo "$1" > "${SCRIPT_FILE}"; echo ""; }
get_project_deploy_state p1 >/dev/null
check "以 --ignore-not-found 查 namespace" grep -q "get namespace 'p1' --ignore-not-found" "${SCRIPT_FILE}"
check "查 namespace 內的 Pod" grep -q "kubectl -n 'p1' get pods" "${SCRIPT_FILE}"
unset -f run_project_data_kubectl; rm -f "${SCRIPT_FILE}"
source "${REPO_ROOT}/scripts/utils/project-data.sh"
is_env_running() { echo "${STUB_ENV_RUNNING}"; }

echo "--- exit_if_project_deployed ---"
STUB_ENV_RUNNING=true; STUB_NS=true; STUB_PODS="pod/web-1"
MSG=$(exit_if_project_deployed p1 2>&1); RC=$?
check "已部署 → 回傳 1" test ${RC} -eq 1
check "提示 kde proj undeploy" grep -q "kde proj undeploy p1" <<< "${MSG}"
STUB_PODS=""
exit_if_project_deployed p1 >/dev/null 2>&1; RC=$?
check "沒部署 → 回傳 0" test ${RC} -eq 0

echo ""
echo "===== 結果：${PASSED_TESTS}/${TOTAL_TESTS} 通過 ====="
if [[ ${FAILED_TESTS} -gt 0 ]]; then
    exit 1
fi
