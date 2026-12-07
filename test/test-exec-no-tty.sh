#!/bin/bash
set -eo pipefail

# 測試 exec_k8s_node_no_tty 函式行為

echo "===== exec_k8s_node_no_tty 單元測試 ====="
echo ""

export K8S_CONTAINER_NAME="test-k8s-node"

source "$(dirname "${BASH_SOURCE[0]}")/../scripts/utils/environment/k8s.sh"

TOTAL_TESTS=0
PASSED_TESTS=0
FAILED_TESTS=0

docker() {
    echo "DOCKER_ARGS: $*"
}

# 測試 1：應使用 -i 而非 -it，並傳入正確容器名稱與指令
echo "測試 1：exec_k8s_node_no_tty 應使用 -i 而非 -it"
echo "----------------------------------------------------"
TOTAL_TESTS=$((TOTAL_TESTS + 1))

output=$(exec_k8s_node_no_tty "ls -la /tmp" 2>&1)
echo "${output}"

if echo "${output}" | grep -q " -i " && \
   ! echo "${output}" | grep -q " -it " && \
   echo "${output}" | grep -q "test-k8s-node" && \
   echo "${output}" | grep -q "ls -la /tmp"; then
    echo "✅ 通過：使用非互動式模式執行指令"
    PASSED_TESTS=$((PASSED_TESTS + 1))
else
    echo "❌ 失敗：執行參數不正確"
    FAILED_TESTS=$((FAILED_TESTS + 1))
fi
echo ""

# 測試 2：包含空格的指令應正確傳遞
echo "測試 2：包含空格的指令應正確傳遞"
echo "------------------------------------"
TOTAL_TESTS=$((TOTAL_TESTS + 1))

output=$(exec_k8s_node_no_tty "kubectl get pods -n default" 2>&1)
echo "${output}"

if echo "${output}" | grep -q "kubectl get pods -n default"; then
    echo "✅ 通過：包含空格的指令正確傳遞"
    PASSED_TESTS=$((PASSED_TESTS + 1))
else
    echo "❌ 失敗：指令傳遞有誤"
    FAILED_TESTS=$((FAILED_TESTS + 1))
fi
echo ""

# 測試 3、4：exec_script_in_deploy_env 依有沒有終端機決定 -it 或 -i
# （專案沒有 undeploy.sh 時，kde proj undeploy 用它刪 namespace；CI 沒有終端機）
export KDE_DEPLOY_ENV_IMAGE="deploy-env:test" DOCKER_NETWORK="kind" KUBECONFIG="/tmp/kubeconfig"

echo "測試 3：沒有終端機時 exec_script_in_deploy_env 只用 -i"
echo "----------------------------------------------------"
TOTAL_TESTS=$((TOTAL_TESTS + 1))
output=$(exec_script_in_deploy_env "kubectl delete ns demo" < /dev/null 2>&1)
echo "${output}"
if echo "${output}" | grep -q -- "run --rm -i " && \
   ! echo "${output}" | grep -q -- " -it " && \
   echo "${output}" | grep -q "kubectl delete ns demo"; then
    echo "✅ 通過：沒有終端機時不配置 TTY"
    PASSED_TESTS=$((PASSED_TESTS + 1))
else
    echo "❌ 失敗：沒有終端機時仍配置 TTY"
    FAILED_TESTS=$((FAILED_TESTS + 1))
fi
echo ""

echo "測試 4：有終端機時 exec_script_in_deploy_env 使用 -it"
echo "----------------------------------------------------"
if command -v script >/dev/null 2>&1; then
    TOTAL_TESTS=$((TOTAL_TESTS + 1))
    K8S_SH="$(cd "$(dirname "${BASH_SOURCE[0]}")/../scripts/utils/environment" && pwd)/k8s.sh"
    # script(1) 提供一個虛擬終端機
    output=$(script -qec "bash -c 'source \"${K8S_SH}\"; docker() { echo \"DOCKER_ARGS: \$*\"; }; exec_script_in_deploy_env \"kubectl logs -f x\"'" /dev/null < /dev/null 2>&1 || true)
    echo "${output}"
    if echo "${output}" | grep -q -- "run --rm -it "; then
        echo "✅ 通過：有終端機時配置 TTY"
        PASSED_TESTS=$((PASSED_TESTS + 1))
    else
        echo "❌ 失敗：有終端機時沒有配置 TTY"
        FAILED_TESTS=$((FAILED_TESTS + 1))
    fi
else
    echo "略過：沒有 script(1)"
fi
echo ""

echo "===== 測試完成 ====="
echo "總測試數：${TOTAL_TESTS}"
echo "通過：${PASSED_TESTS}"
echo "失敗：${FAILED_TESTS}"
echo ""

if [[ ${FAILED_TESTS} -eq 0 ]]; then
    echo "🎉 所有測試都通過了！"
    exit 0
else
    echo "❌ 有 ${FAILED_TESTS} 個測試失敗"
    exit 1
fi
