#!/bin/bash

# 測試 k3d 停用 k3s 內建 local-storage、改由 kde 安裝 local-path-provisioner 的設定
# （見 docs/adr/0002-k3d-own-local-path-provisioner.md）
#
# 不需要 Docker 與 k3d 叢集：docker / kubectl / helm 都以 stub 取代。

echo "===== k3d local-path-provisioner 設定測試 ====="
echo ""

TEST_ROOT=$(mktemp -d)
trap "rm -rf ${TEST_ROOT}" EXIT

# 模擬 kde.sh 的全域變數
export KDE_PATH=${TEST_ROOT}
export ENVIROMENTS_PATH=${KDE_PATH}/environments
export KDE_SCRIPTS_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")/../scripts" && pwd)"
export KUBE_CONFIG_DIR=kubeconfig
export VOLUMES_DIR=namespaces

ENV_SCRIPTS=${KDE_SCRIPTS_PATH}/utils/environment
MANIFEST=${ENV_SCRIPTS}/k3d-local-path-provisioner.yaml

source ${ENV_SCRIPTS}/k8s.sh
source ${ENV_SCRIPTS}/k3d.sh

TOTAL_TESTS=0
PASSED_TESTS=0
FAILED_TESTS=0

pass() {
    TOTAL_TESTS=$((TOTAL_TESTS + 1))
    PASSED_TESTS=$((PASSED_TESTS + 1))
    echo "  ✓ $1"
}

fail() {
    TOTAL_TESTS=$((TOTAL_TESTS + 1))
    FAILED_TESTS=$((FAILED_TESTS + 1))
    echo "  ✗ $1"
    [[ -n "$2" ]] && echo "    $2"
}

# assert_file_has <名稱> <檔案> <固定字串>
assert_file_has() {
    if grep -qF -- "$3" "$2"; then
        pass "$1"
    else
        fail "$1" "預期包含：$3"
    fi
}

# assert_file_lacks <名稱> <檔案> <固定字串>
assert_file_lacks() {
    if grep -qF -- "$3" "$2"; then
        fail "$1" "不應包含：$3"
    else
        pass "$1"
    fi
}

assert_eq() {
    if [[ "$2" == "$3" ]]; then
        pass "$1"
    else
        fail "$1" "預期：$3，實際：$2"
    fi
}

setup_env() {
    ENV_NAME=$1
    export ENV_PATH=${ENVIROMENTS_PATH}/${ENV_NAME}
    mkdir -p ${ENV_PATH}
    cat > ${ENV_PATH}/k8s.env <<EOF
ENV_NAME=${ENV_NAME}
ENV_TYPE=k3d
K8S_CONTAINER_NAME=k3d-${ENV_NAME}-serverlb
DOCKER_NETWORK=kde-${ENV_NAME}
STORAGE_CLASS=local-path
EOF
    cat > ${ENV_PATH}/.env <<EOF
K8S_API_SERVER_PORT=6443
K8S_INGRESS_NGINX_PORT=8088
EOF
}

echo "測試 1：預設 k3d-config 模板對 server 節點停用 local-storage"
(
    FAILED_TESTS=0
    setup_env env1
    load_enviroment_env env1
    init_k3d_config > /dev/null
    RENDERED=${ENV_PATH}/k3d-config.yaml
    # 取出未註解的 options 區塊（到下一個頂層 key 或註解為止）
    awk '/^options:/{f=1; print; next} f && /^[^ ]/{f=0} f' ${RENDERED} > ${TEST_ROOT}/options.yaml
    assert_file_has "options.k3s.extraArgs 存在" ${TEST_ROOT}/options.yaml "extraArgs:"
    assert_file_has "帶有 --disable=local-storage" ${TEST_ROOT}/options.yaml '- arg: "--disable=local-storage"'
    assert_file_has "nodeFilters 套用到所有 server" ${TEST_ROOT}/options.yaml "- server:*"
    assert_file_has "PVC 掛載點不變" ${RENDERED} ":/var/lib/rancher/k3s/storage"
    exit ${FAILED_TESTS}
)
FAILED_TESTS=$((FAILED_TESTS + $?))

echo ""
echo "測試 2：local-path-provisioner manifest 內容與 kind 一致、版本固定"
(
    FAILED_TESTS=0
    assert_file_has "namespace 為 local-path-storage" ${MANIFEST} "namespace: local-path-storage"
    assert_file_has "sharedFileSystemPath 沿用 k3s 掛載點" ${MANIFEST} '"sharedFileSystemPath": "/var/lib/rancher/k3s/storage"'
    assert_file_lacks "不使用 nodePathMap" ${MANIFEST} "nodePathMap"
    assert_file_has "teardown 略過刪除" ${MANIFEST} 'echo "[INFO] Skipping data deletion for ${VOL_DIR}"'
    assert_file_lacks "teardown 不含 rm -rf" ${MANIFEST} 'rm -rf'
    assert_file_has "reclaimPolicy 為 Delete" ${MANIFEST} "reclaimPolicy: Delete"
    assert_file_has "volumeBindingMode 為 Immediate" ${MANIFEST} "volumeBindingMode: Immediate"
    assert_file_lacks "沒有上游的 WaitForFirstConsumer StorageClass" ${MANIFEST} "WaitForFirstConsumer"
    assert_file_has "設為預設 StorageClass" ${MANIFEST} 'storageclass.kubernetes.io/is-default-class: "true"'
    assert_file_has "pathPattern 為 <namespace>/<pvc>/" ${MANIFEST} 'pathPattern: "{{ .PVC.Namespace }}/{{ .PVC.Name }}/"'
    assert_file_has "archiveOnDelete 關閉" ${MANIFEST} "archiveOnDelete: 'false'"
    assert_eq "只有一個 StorageClass" "$(grep -c '^kind: StorageClass' ${MANIFEST})" "1"
    assert_file_has "provisioner image 固定版本" ${MANIFEST} "image: docker.io/rancher/local-path-provisioner:v0.0.38"
    assert_file_has "helper pod image 固定版本" ${MANIFEST} "image: docker.io/library/busybox:1.38.0"
    # 每個 image 都要有明確的 tag，且不是 latest
    UNPINNED=$(grep -E '^\s*image:' ${MANIFEST} | grep -vE 'image: [^ ]+:[^ /]+$' ; grep -E '^\s*image:.*:latest' ${MANIFEST})
    assert_eq "所有 image 都有固定 tag" "${UNPINNED}" ""
    assert_file_lacks "manifest 不碰 kube-system" ${MANIFEST} "kube-system"
    exit ${FAILED_TESTS}
)
FAILED_TESTS=$((FAILED_TESTS + $?))

echo ""
echo "測試 3：偵測 k3s 內建 local-storage 是否仍啟用（docker stub）"
(
    FAILED_TESTS=0
    # STUB_SERVERS：docker ps 回傳的 server 容器；STUB_ENABLED：哪些容器有內建 manifest
    docker() {
        case "$1" in
            ps)
                echo "$*" >> ${TEST_ROOT}/docker-ps-args
                for c in ${STUB_SERVERS}; do echo ${c}; done
                ;;
            exec)
                local container=$2
                [[ "$3 $4 $5" == "test -e ${K3D_BUILTIN_LOCAL_STORAGE_MANIFEST}" ]] || return 2
                [[ " ${STUB_ENABLED} " == *" ${container} "* ]]
                ;;
        esac
    }

    STUB_SERVERS="k3d-envx-server-0" STUB_ENABLED="k3d-envx-server-0"
    assert_eq "單一 server 啟用 → true" "$(is_k3d_builtin_local_storage_enabled envx)" "true"

    STUB_SERVERS="k3d-envx-server-0" STUB_ENABLED=""
    assert_eq "單一 server 已停用 → false" "$(is_k3d_builtin_local_storage_enabled envx)" "false"

    STUB_SERVERS="k3d-envx-server-0 k3d-envx-server-1" STUB_ENABLED="k3d-envx-server-1"
    assert_eq "多 server 中任一啟用 → true" "$(is_k3d_builtin_local_storage_enabled envx)" "true"

    STUB_SERVERS="" STUB_ENABLED=""
    assert_eq "沒有 server 容器 → false" "$(is_k3d_builtin_local_storage_enabled envx)" "false"

    assert_file_has "只篩選該環境的 server 節點（不含 serverlb）" ${TEST_ROOT}/docker-ps-args 'name=^k3d-envx-server-[0-9]+$'
    exit ${FAILED_TESTS}
)
FAILED_TESTS=$((FAILED_TESTS + $?))

echo ""
echo "測試 4：內建 local-storage 仍啟用時，start_k3d 中止且不安裝預設服務"
(
    FAILED_TESTS=0
    setup_env env4
    load_enviroment_env env4
    K3D_IMAGE=stub
    init_k3d_config() { :; }
    docker() { return 0; }
    exec_script_in_deploy_env() { echo called >> ${TEST_ROOT}/exec-called; }
    is_k3d_builtin_local_storage_enabled() { echo "true"; }

    OUTPUT=$( (start_k3d) 2>&1 )
    EXIT_CODE=$?
    assert_eq "start_k3d 以非 0 結束" "${EXIT_CODE}" "1"
    if [[ -f ${TEST_ROOT}/exec-called ]]; then
        fail "沒有執行預設服務安裝"
    else
        pass "沒有執行預設服務安裝"
    fi
    if [[ "${OUTPUT}" == *'- arg: "--disable=local-storage"'* && "${OUTPUT}" == *"${ENV_PATH}/k3d-config.template.yaml"* ]]; then
        pass "錯誤訊息說明要加的設定與模板路徑"
    else
        fail "錯誤訊息說明要加的設定與模板路徑" "實際輸出：${OUTPUT}"
    fi

    # 對照組：已停用時會執行安裝
    is_k3d_builtin_local_storage_enabled() { echo "false"; }
    ( start_k3d ) > /dev/null 2>&1
    assert_eq "已停用時 start_k3d 正常結束" "$?" "0"
    assert_eq "已停用時執行預設服務安裝" "$(cat ${TEST_ROOT}/exec-called 2>/dev/null)" "called"
    exit ${FAILED_TESTS}
)
FAILED_TESTS=$((FAILED_TESTS + $?))

echo ""
echo "測試 5：預設服務安裝腳本（kubectl / helm stub）"
(
    FAILED_TESTS=0
    STUB_BIN=${TEST_ROOT}/bin
    mkdir -p ${STUB_BIN}
    # kubectl stub：記錄參數；apply -f - 時把 stdin 存下來
    cat > ${STUB_BIN}/kubectl <<EOF
#!/bin/bash
echo "kubectl \$*" >> ${TEST_ROOT}/calls
if [[ "\$1" == "apply" && "\$3" == "-" ]]; then
    cat > ${TEST_ROOT}/applied.yaml
fi
exit 0
EOF
    cat > ${STUB_BIN}/helm <<EOF
#!/bin/bash
echo "helm \$*" >> ${TEST_ROOT}/calls
exit 0
EOF
    chmod +x ${STUB_BIN}/kubectl ${STUB_BIN}/helm

    SCRIPT=$(get_k3d_install_default_services_script)
    PATH=${STUB_BIN}:${PATH} bash -c "${SCRIPT}" > /dev/null 2>&1
    assert_eq "安裝腳本正常結束" "$?" "0"
    if diff -q ${TEST_ROOT}/applied.yaml ${MANIFEST} > /dev/null 2>&1; then
        pass "kubectl apply 的內容即 repo 內的 manifest"
    else
        fail "kubectl apply 的內容即 repo 內的 manifest"
    fi
    assert_file_has "等待 provisioner 就緒" ${TEST_ROOT}/calls "kubectl -n local-path-storage rollout status deployment/local-path-provisioner"
    assert_file_lacks "不再修改 kube-system 內建元件" ${TEST_ROOT}/calls "kube-system"
    assert_file_lacks "不再刪除 StorageClass" ${TEST_ROOT}/calls "delete storageclass"
    assert_file_has "仍會安裝 ingress-nginx" ${TEST_ROOT}/calls "helm install ingress-nginx"
    if grep -qE 'https?://' <(grep -v 'kubernetes.github.io/ingress-nginx' ${TEST_ROOT}/calls); then
        fail "安裝 provisioner 不從網路下載 manifest"
    else
        pass "安裝 provisioner 不從網路下載 manifest"
    fi

    # 沒有帶入 manifest 時要失敗，不可以靜默略過
    rm -f ${TEST_ROOT}/calls
    PATH=${STUB_BIN}:${PATH} bash ${ENV_SCRIPTS}/k3d-install-default-services.sh > /dev/null 2>&1
    assert_eq "缺少 manifest 時以非 0 結束" "$?" "1"
    assert_eq "缺少 manifest 時不呼叫 kubectl / helm" "$(cat ${TEST_ROOT}/calls 2>/dev/null)" ""

    # kubectl apply 失敗時要中止，不繼續安裝 ingress
    cat > ${STUB_BIN}/kubectl <<EOF
#!/bin/bash
echo "kubectl \$*" >> ${TEST_ROOT}/calls
[[ "\$1" == "apply" ]] && exit 1
exit 0
EOF
    rm -f ${TEST_ROOT}/calls
    PATH=${STUB_BIN}:${PATH} bash -c "${SCRIPT}" > /dev/null 2>&1
    assert_eq "kubectl apply 失敗時以非 0 結束" "$?" "1"
    assert_file_lacks "kubectl apply 失敗時不安裝 ingress-nginx" ${TEST_ROOT}/calls "helm install"
    exit ${FAILED_TESTS}
)
FAILED_TESTS=$((FAILED_TESTS + $?))

echo ""
echo "===== 測試結果 ====="
if [[ ${FAILED_TESTS} -eq 0 ]]; then
    echo "全部通過"
    exit 0
else
    echo "失敗：${FAILED_TESTS} 項"
    exit 1
fi
