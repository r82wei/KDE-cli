#!/bin/bash

# 測試 kde stop 只會刪除該環境自己的節點容器
#
# stop_kind / stop_k3d 用 docker ps --filter "name=<regex>" 找出節點容器，再 docker rm -v。
# 曾經發生過的事故：kind 的條件寫成 "^<env>-(control-plane|worker)*"，`*` 讓整組
# 變成可有可無，實際只比對前綴 "^<env>-"。kde stop anyong 因此把 code-server 容器
# anyong-workspace 連同它的匿名 volume 一起刪掉。
#
# docker 以 shell 函式攔截：ps 會把 --filter 的 regex 用 grep -E 套到一份假的容器清單上
# （docker 的 name filter 也是 regex 比對），其他子指令只記錄參數，不會真的操作容器。

echo "===== kde stop 節點容器比對測試 ====="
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

# 主機上「正在跑」的容器：各環境的節點，加上名稱相近、絕對不能被刪的容器
RUNNING_CONTAINERS=(
    # kind 環境 anyong 的節點
    anyong-control-plane
    anyong-control-plane2
    anyong-worker
    anyong-worker2
    anyong-external-load-balancer
    # 不屬於 anyong 環境的節點
    anyong-workspace                 # code-server，事故中被誤刪的那個
    anyong-dev-control-plane         # 另一個 kind 環境 anyong-dev
    anyong-control-plane-backup
    my-anyong-control-plane
    # k3d 環境 dev 的節點
    k3d-dev-server-0
    k3d-dev-agent-0
    k3d-dev-agent-1
    k3d-dev-serverlb
    # 不屬於 k3d 環境 dev 的節點
    k3d-dev-tools
    k3d-dev-server-0-old
    k3d-dev2-server-0
    k3d-dev-x-server-0
    dev-workspace
    # 環境名稱含 regex 特殊字元：`.` 未跳脫時會比對到任意字元
    a.b-control-plane            # kind 環境 a.b 的節點
    axb-control-plane            # 另一個 kind 環境 axb，不屬於 a.b
    k3d-v1.2-server-0            # k3d 環境 v1.2 的節點
    k3d-v1x2-server-0            # 另一個 k3d 環境 v1x2，不屬於 v1.2
)

docker() {
    if [[ "$1" == "ps" ]]; then
        local regex=""
        while [[ $# -gt 0 ]]; do
            if [[ "$1" == "--filter" && "$2" == name=* ]]; then
                regex=${2#name=}
            fi
            shift
        done
        printf '%s\n' "${RUNNING_CONTAINERS[@]}" | grep -E -- "${regex}"
        return 0
    fi
    echo "$*" >> ${DOCKER_LOG}
}

TOTAL_TESTS=0
PASSED_TESTS=0
FAILED_TESTS=0

# 比對兩份以空白分隔的名稱清單（不計順序）
check_set() {
    local test_name=$1
    local expected=$2
    local actual=$3
    TOTAL_TESTS=$((TOTAL_TESTS + 1))
    local e a
    e=$(tr ' ' '\n' <<< "${expected}" | sed '/^$/d' | sort | tr '\n' ' ')
    a=$(tr ' ' '\n' <<< "${actual}" | sed '/^$/d' | sort | tr '\n' ' ')
    if [[ "${e}" == "${a}" ]]; then
        echo "  ✓ ${test_name}"
        PASSED_TESTS=$((PASSED_TESTS + 1))
    else
        echo "  ✗ ${test_name}"
        echo "    預期：${e}"
        echo "    實際：${a}"
        FAILED_TESTS=$((FAILED_TESTS + 1))
    fi
}

# 從 docker 呼叫紀錄取出 rm 的容器名稱（去掉 rm 與旗標）
removed_containers() {
    grep -E '^rm( |$)' ${DOCKER_LOG} | tr ' ' '\n' | grep -vE '^(rm|-f|-v)$' | tr '\n' ' '
}

KIND_ANYONG="anyong-control-plane anyong-control-plane2 anyong-worker anyong-worker2 anyong-external-load-balancer"
K3D_DEV="k3d-dev-server-0 k3d-dev-agent-0 k3d-dev-agent-1 k3d-dev-serverlb"

echo "--- kind ---"
check_set "anyong 只找到自己的節點" "${KIND_ANYONG}" "$(get_kind_containers anyong)"
check_set "anyong-dev 只找到自己的節點" "anyong-dev-control-plane" "$(get_kind_containers anyong-dev)"

check_set "a.b 只找到自己的節點（「.」只比對字面值）" "a.b-control-plane" "$(get_kind_containers a.b)"

: > ${DOCKER_LOG}
stop_kind anyong > /dev/null
check_set "stop anyong 只刪自己的節點（不含 anyong-workspace）" "${KIND_ANYONG}" "$(removed_containers)"

: > ${DOCKER_LOG}
stop_kind anyong -f > /dev/null
check_set "stop anyong -f 只刪自己的節點" "${KIND_ANYONG}" "$(removed_containers)"
echo ""

echo "--- k3d ---"
check_set "dev 只找到自己的節點" "${K3D_DEV}" "$(get_k3d_containers dev)"
check_set "dev2 只找到自己的節點" "k3d-dev2-server-0" "$(get_k3d_containers dev2)"

check_set "v1.2 只找到自己的節點（「.」只比對字面值）" "k3d-v1.2-server-0" "$(get_k3d_containers v1.2)"
check_set "server 節點清單只有 server-N" "k3d-dev-server-0" "$(get_k3d_server_containers dev)"
check_set "v1.2 的 server 節點清單（「.」只比對字面值）" "k3d-v1.2-server-0" "$(get_k3d_server_containers v1.2)"

: > ${DOCKER_LOG}
stop_k3d dev > /dev/null
check_set "stop dev 只刪自己的節點" "${K3D_DEV}" "$(removed_containers)"

: > ${DOCKER_LOG}
stop_k3d dev -f > /dev/null
check_set "stop dev -f 只刪自己的節點" "${K3D_DEV}" "$(removed_containers)"
echo ""

echo "===== 結果：${PASSED_TESTS}/${TOTAL_TESTS} 通過 ====="
if [[ ${FAILED_TESTS} -gt 0 ]]; then
    exit 1
fi
