#!/bin/bash

# 測試專案容器的 ~/.docker 掛載（get_docker_config_opts）
#
# 三個專案 exec 函式（TTY、TTY+port、no-tty）與 telepresence 的版本都要：
#   - ~/.docker 存在時：掛載它，並設 DOCKER_CONFIG 指向它
#   - ~/.docker 不存在時：完全不掛（否則 docker 會在主機上以 root 建出空目錄）
#
# HOME 指到 /tmp 底下的假目錄，docker 以 shell 函式攔截，不會真的啟動容器。

echo "===== 專案容器 ~/.docker 掛載測試 ====="
echo ""

TMP_ROOT="/tmp/kde-test-docker-config"
rm -rf "${TMP_ROOT}"

export HOME="${TMP_ROOT}/home"
export KDE_PATH="${TMP_ROOT}/ws"
export ENVIROMENTS_PATH="${KDE_PATH}/environments"
export CUR_ENV="test-env"
export ENV_NAME="test-env"
export VOLUMES_DIR="volumes"
export DOCKER_NETWORK="kde-test"
export KUBECONFIG="${ENVIROMENTS_PATH}/${ENV_NAME}/kubeconfig/config"
export KDE_DEPLOY_ENV_IMAGE="test-image:latest"
export KDE_ENV_FILE="${KDE_PATH}/kde.env"

PROJ="${ENVIROMENTS_PATH}/${ENV_NAME}/volumes/test-project"
mkdir -p "${HOME}" "${PROJ}" "${ENVIROMENTS_PATH}/${ENV_NAME}/kubeconfig"
touch "${KUBECONFIG}" "${KDE_ENV_FILE}" "${ENVIROMENTS_PATH}/${ENV_NAME}/.env" "${PROJ}/.env"
echo "ENV_NAME=test-env" > "${ENVIROMENTS_PATH}/${ENV_NAME}/k8s.env"
echo "PROJECT_NAME=test-project" > "${PROJ}/project.env"

source "$(dirname "${BASH_SOURCE[0]}")/../scripts/utils/environment/k8s.sh"
set +e   # k8s.sh 不設 -e，但保險起見：斷言失敗不應中止整支測試

docker() { [[ "$1" == "run" ]] && echo "DOCKER_ARGS: $*"; }

TOTAL=0; PASS=0; FAIL=0
check() { # $1=描述 $2=條件結果(0/1)
    TOTAL=$((TOTAL+1))
    if [[ "$2" -eq 0 ]]; then echo "✅ $1"; PASS=$((PASS+1));
    else echo "❌ $1"; FAIL=$((FAIL+1)); fi
}

run_fn() { # $1=函式名
    case "$1" in
        exec_script_in_container_with_project_and_port)
            "$1" "test-project" "test-image" "true" "3000" 2>&1 ;;
        *)
            "$1" "test-project" "test-image" "true" 2>&1 ;;
    esac
}

FNS=(exec_script_in_container_with_project
     exec_script_in_container_with_project_and_port
     exec_script_in_container_with_project_no_tty)

# ---- ~/.docker 不存在 ----
for fn in "${FNS[@]}"; do
    out=$(run_fn "$fn")
    ! grep -q "\.docker" <<< "$out" && ! grep -q "DOCKER_CONFIG" <<< "$out"
    check "~/.docker 不存在：${fn} 不掛載" $?
done

# ---- ~/.docker 存在 ----
mkdir -p "${HOME}/.docker"
for fn in "${FNS[@]}"; do
    out=$(run_fn "$fn")
    grep -qF -- "-v ${HOME}/.docker:${HOME}/.docker " <<< "$out" \
        && grep -qF -- "-e DOCKER_CONFIG=${HOME}/.docker " <<< "$out"
    check "~/.docker 存在：${fn} 掛載並設 DOCKER_CONFIG" $?
done

# ---- telepresence：同名函式 exec_script_in_container_with_project 會覆蓋 k8s.sh 的版本 ----
# 在子 shell 載入，避免影響上面的函式；依賴 k8s.sh 先載入（與 kde.sh 的順序相同）
run_telepresence() {
    (
        export NAMESPACE=test-ns WORKLOAD=test-wl
        source "$(dirname "${BASH_SOURCE[0]}")/../scripts/utils/telepresence.sh"
        exec_script_in_container_with_project "test-project" "test-image" "true" 2>&1
    )
}
out=$(run_telepresence)
grep -qF -- "-v ${HOME}/.docker:${HOME}/.docker " <<< "$out" \
    && grep -qF -- "-e DOCKER_CONFIG=${HOME}/.docker " <<< "$out"
check "~/.docker 存在：telepresence 掛載並設 DOCKER_CONFIG" $?

rm -rf "${HOME}/.docker"
out=$(run_telepresence)
! grep -q "\.docker" <<< "$out" && ! grep -q "DOCKER_CONFIG" <<< "$out"
check "~/.docker 不存在：telepresence 不掛載" $?

rm -rf "${TMP_ROOT}"

echo ""
echo "===== 結果：${PASS}/${TOTAL} 通過 ====="
[[ ${FAIL} -eq 0 ]]
