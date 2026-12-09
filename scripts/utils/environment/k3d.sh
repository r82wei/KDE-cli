#!/bin/bash

is_k3d_init() {
    ENV_NAME=$1
    if [[ -f ${ENVIROMENTS_PATH}/${ENV_NAME}/k3d-config.yaml ]]; then
        echo "true"
    else
        echo "false"
    fi
}

get_k3d_containers() {
    ENV_NAME=$1
    # 只比對 k3d 自己建立的節點容器：k3d-<env>-server-N、k3d-<env>-agent-N、k3d-<env>-serverlb。
    # 結尾必須加 $ 錨點：stop 會 docker rm -v 這些容器，不能誤刪名稱相近的其他容器。
    echo $(docker ps --format "{{.Names}}" --filter "name=^k3d-$(escape_regex "${ENV_NAME}")-((server|agent)-[0-9]+|serverlb)$")
}

stop_k3d() {
    ENV_NAME=$1
    # 如果 enviroments 底下不存在 $1 環境，則退出
    exit_if_env_not_exist ${ENV_NAME}
    load_enviroment_env ${ENV_NAME}
    exit_if_env_not_running ${ENV_NAME}
    containers=$(get_k3d_containers ${ENV_NAME})
    # rm 一律帶 -v，一併刪除節點容器的匿名 volume（k3s 映像宣告的
    # /var/lib/cni、/var/lib/kubelet、/var/lib/rancher/k3s、/var/log）。
    # kde start 每次都會重建叢集，舊節點的匿名 volume 不會再被使用，
    # 不刪就會在每次 stop 後殘留。具名 volume（例如 k3d-<env>-images）不受 -v 影響。
    if [[ "$2" == "-f" || "$2" == "--force" ]]; then
        echo "強制刪除 k8s 容器: ${containers}"
        docker rm -f -v ${containers}
    else
        echo "停止 k8s 容器: ${containers}"
        docker stop ${containers}
        echo "刪除 k8s 容器: ${containers}"
        docker rm -v ${containers}
    fi
}

create_k3d_env(){
    CONFIG_PATH=$1

    # 如果 $1 存在，則使用指定的 k3d 的 config 路徑
    if [[ -n "${CONFIG_PATH}" ]]; then
        if [[ ! -f "${CONFIG_PATH}" ]]; then
            echo "指定的 k3d 的 config 路徑不存在"
            exit 1
        fi
        cp ${CONFIG_PATH} ${ENV_PATH}/k3d-config.template.yaml
    fi

    # 設定 K8S container 名稱
    export K8S_CONTAINER_NAME=k3d-${ENV_NAME}-serverlb
    echo "K8S_CONTAINER_NAME=${K8S_CONTAINER_NAME}" >> ${K8S_ENV_FILE_PATH}

    # 設定 DOCKER_NETWORK
    export DOCKER_NETWORK="kde-${ENV_NAME}"
    echo "DOCKER_NETWORK=${DOCKER_NETWORK}" >> ${K8S_ENV_FILE_PATH}

    # 設定 STORAGE_CLASS
    export STORAGE_CLASS=local-path
    echo "STORAGE_CLASS=${STORAGE_CLASS}" >> ${K8S_ENV_FILE_PATH}
}

# k3s 啟動時把內建 addon 的 manifest 寫進這個路徑；以 --disable=local-storage 啟動時不會寫入。
# 這個檔案在 k3d cluster create 回傳前就已確定，
# 不像 API 上的 Addon / Deployment 要等 k3s 的 deploy controller 處理，不會有時序問題。
K3D_BUILTIN_LOCAL_STORAGE_MANIFEST=/var/lib/rancher/k3s/server/manifests/local-storage.yaml

get_k3d_server_containers() {
    ENV_NAME=$1
    docker ps --format "{{.Names}}" --filter "name=^k3d-$(escape_regex "${ENV_NAME}")-server-[0-9]+$"
}

# 檢查 k3s 內建的 local-storage 是否仍然啟用（任一 server 節點有內建 manifest 即視為啟用）
is_k3d_builtin_local_storage_enabled() {
    ENV_NAME=$1
    for container in $(get_k3d_server_containers ${ENV_NAME}); do
        if docker exec ${container} test -e ${K3D_BUILTIN_LOCAL_STORAGE_MANIFEST}; then
            echo "true"
            return
        fi
    done
    echo "false"
}

show_k3d_builtin_local_storage_error() {
    echo "❌ k3s 內建的 local-storage 仍然啟用，已中止安裝預設服務" >&2
    echo "" >&2
    echo "   kde 會自行安裝 local-path-provisioner（local-path-storage namespace），" >&2
    echo "   不可以與 k3s 內建的 local-storage 同時存在。" >&2
    echo "   通常是自訂模板 ${ENV_PATH}/k3d-config.template.yaml 缺少停用參數，請在模板加上：" >&2
    echo "" >&2
    echo "   options:" >&2
    echo "     k3s:" >&2
    echo "       extraArgs:" >&2
    echo "         - arg: \"--disable=local-storage\"" >&2
    echo "           nodeFilters:" >&2
    echo "             - server:*" >&2
    echo "" >&2
    echo "   修改後重建叢集（kde stop 會移除節點容器，kde start 會依模板重新建立）：" >&2
    echo "     kde stop ${ENV_NAME}" >&2
    echo "     kde start ${ENV_NAME}" >&2
}

# 組出在 deploy-env 容器中執行的預設服務安裝腳本。
# 容器內看不到 repo 的檔案，所以把 manifest 內容以變數帶入腳本開頭。
get_k3d_install_default_services_script() {
    local manifest
    manifest=$(< ${KDE_SCRIPTS_PATH}/utils/environment/k3d-local-path-provisioner.yaml)
    printf 'K3D_LOCAL_PATH_PROVISIONER_MANIFEST=%q\n' "${manifest}"
    cat ${KDE_SCRIPTS_PATH}/utils/environment/k3d-install-default-services.sh
}

init_k3d_config() {
    # 如果 ${ENV_PATH}/k3d-config.template.yaml 存在，則使用 ${ENV_PATH}/k3d-config.template.yaml 設定 k3d-config.yaml
    # 否則使用預設的 k3d-config.yaml 模板 ${KDE_SCRIPTS_PATH}/utils/environment/k3d-config.yaml 設定 k3d-config.yaml
    if [[ -f ${ENV_PATH}/k3d-config.template.yaml ]]; then
        CONFIG_TEMPLATE_PATH=${ENV_PATH}/k3d-config.template.yaml
        echo "使用自訂模板: ${CONFIG_TEMPLATE_PATH}"
    else
        CONFIG_TEMPLATE_PATH=${KDE_SCRIPTS_PATH}/utils/environment/k3d-config.yaml
        echo "使用預設模板: ${CONFIG_TEMPLATE_PATH}"
    fi
    
    # 設定 k3d-config.yaml
    envsubst < ${CONFIG_TEMPLATE_PATH} > ${ENV_PATH}/k3d-config.yaml
}

start_k3d() {
    # 每次啟動都重新渲染 k3d-config.yaml，
    # 讓 k8s.env / .env / 模板的修改在重啟後生效（手動修改 k3d-config.yaml 會被覆蓋，請改模板）
    init_k3d_config

    # Ensure Docker network
    if [ -z "$( docker network ls | awk '{print $2}' | grep ^$DOCKER_NETWORK$ )" ]; then
        docker network create $DOCKER_NETWORK
    fi

    # Install K3S
    docker run \
    --rm \
    -it \
    --net $DOCKER_NETWORK \
    -v /var/run/docker.sock:/var/run/docker.sock \
    -v ${ENV_PATH}/${KUBE_CONFIG_DIR}:/root/.kube \
    -v ${ENV_PATH}/k3d-config.yaml:/config.yaml \
    ${K3D_IMAGE} \
    sh -c "k3d cluster create --config=/config.yaml && sed "s/0.0.0.0:[0-9]*/$K8S_CONTAINER_NAME:6443/ig" /root/.kube/config > /root/.kube/config.new && mv /root/.kube/config.new /root/.kube/config && chown $(id -u):$(id -g) /root/.kube/config"

    if [ $? -ne 0 ]; then
        echo "k3d 初始化失敗"
        exit 1
    fi

    # k3s 內建的 local-storage 若仍啟用，不可以再安裝 kde 的 local-path-provisioner，
    # 否則會有兩個 provisioner 同時處理 rancher.io/local-path
    if [[ $(is_k3d_builtin_local_storage_enabled ${ENV_NAME}) == "true" ]]; then
        show_k3d_builtin_local_storage_error
        exit 1
    fi

    script=$(get_k3d_install_default_services_script)
    exec_script_in_deploy_env "${script}"

    if [[ -f ${ENV_PATH}/init.sh ]]; then
        script=$(< ${ENV_PATH}/init.sh)
        exec_script_in_deploy_env "${script}"
    fi

    echo "k3d 初始化已完成"
}

k3d_load_image() {
    IMAGE=$1
    ENV_NAME=$2

    docker run \
    --rm \
    -it \
    --net $DOCKER_NETWORK \
    -e KIND_EXPERIMENTAL_DOCKER_NETWORK=${DOCKER_NETWORK} \
    -v /var/run/docker.sock:/var/run/docker.sock \
    -v ${ENV_PATH}/${KUBE_CONFIG_DIR}:/root/.kube \
    -v ${ENV_PATH}/k3d-config.yaml:/config.yaml \
    ${K3D_IMAGE} \
    sh -c "k3d image import ${IMAGE} -c ${ENV_NAME}"
}
