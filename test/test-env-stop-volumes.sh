#!/bin/bash

# 測試 kde stop 刪除節點容器時一併刪除匿名 volume（docker rm -v）
#
# kde stop 會 docker rm 節點容器，kde start 每次都重建叢集，所以舊節點的
# 匿名 volume（kind 的 /var、k3s 映像宣告的四個 VOLUME）不會再被使用。
# 沒帶 -v 時它們會在每次 stop 後殘留。
#
# docker 以 shell 函式攔截並記錄參數，不會真的操作容器。

echo "===== kde stop 刪除匿名 volume 測試 ====="
echo ""

TEST_ROOT=$(mktemp -d)
trap "rm -rf ${TEST_ROOT}" EXIT

export KDE_PATH=${TEST_ROOT}
export ENVIROMENTS_PATH=${KDE_PATH}/environments
export KDE_SCRIPTS_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")/../scripts" && pwd)"
export KUBE_CONFIG_DIR=kubeconfig
export VOLUMES_DIR=namespaces

source ${KDE_SCRIPTS_PATH}/utils/environment/k8s.sh
source ${KDE_SCRIPTS_PATH}/utils/environment/kind.sh
source ${KDE_SCRIPTS_PATH}/utils/environment/k3d.sh

# 環境存在與否、是否在跑不是這個測試的重點，一律視為存在且在跑
exit_if_env_not_exist() { :; }
exit_if_env_not_running() { :; }
load_enviroment_env() { :; }

DOCKER_LOG=${TEST_ROOT}/docker.log

# docker ps 回傳假的節點容器名稱，其他子指令只記錄參數
docker() {
    if [[ "$1" == "ps" ]]; then
        echo "node-1 node-2"
        return 0
    fi
    echo "$*" >> ${DOCKER_LOG}
}

TOTAL_TESTS=0
PASSED_TESTS=0
FAILED_TESTS=0

check() {
    local test_name=$1
    local expected=$2
    TOTAL_TESTS=$((TOTAL_TESTS + 1))
    if grep -qxF -- "${expected}" ${DOCKER_LOG}; then
        echo "  ✓ ${test_name}"
        PASSED_TESTS=$((PASSED_TESTS + 1))
    else
        echo "  ✗ ${test_name}"
        echo "    預期有一行：${expected}"
        echo "    實際呼叫："
        sed 's/^/      /' ${DOCKER_LOG}
        FAILED_TESTS=$((FAILED_TESTS + 1))
    fi
}

check_no_plain_rm() {
    local test_name=$1
    TOTAL_TESTS=$((TOTAL_TESTS + 1))
    # 任何 rm 呼叫都必須帶 -v
    if grep -E '^rm( |$)' ${DOCKER_LOG} | grep -vqE '(^| )-v( |$)'; then
        echo "  ✗ ${test_name}"
        echo "    有不帶 -v 的 docker rm："
        grep -E '^rm( |$)' ${DOCKER_LOG} | sed 's/^/      /'
        FAILED_TESTS=$((FAILED_TESTS + 1))
    else
        echo "  ✓ ${test_name}"
        PASSED_TESTS=$((PASSED_TESTS + 1))
    fi
}

for type in kind k3d; do
    echo "--- ${type}：一般 stop ---"
    : > ${DOCKER_LOG}
    stop_${type} test-env > /dev/null
    check "${type} 先 stop 節點容器" "stop node-1 node-2"
    check "${type} rm 帶 -v" "rm -v node-1 node-2"
    check_no_plain_rm "${type} 沒有不帶 -v 的 rm"

    echo "--- ${type}：stop -f ---"
    : > ${DOCKER_LOG}
    stop_${type} test-env -f > /dev/null
    check "${type} -f 時 rm 帶 -f -v" "rm -f -v node-1 node-2"
    check_no_plain_rm "${type} -f 時沒有不帶 -v 的 rm"
    echo ""
done

echo "===== 結果：${PASSED_TESTS}/${TOTAL_TESTS} 通過 ====="
if [[ ${FAILED_TESTS} -gt 0 ]]; then
    exit 1
fi
