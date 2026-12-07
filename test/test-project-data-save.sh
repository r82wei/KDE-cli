#!/bin/bash

# 測試 kde proj data save 的流程（ADR-0001 決策 9）
#
# docker、run_kde、execute_pipeline、undeploy_project、get_project_data_pvcs 都換成假的，
# 呼叫依序記錄在 LOG；環境與專案的狀態用旗標檔模擬，假的 start/stop/deploy/undeploy 會改變它們。
# 不會真的啟動任何容器。

echo "===== kde proj data save 測試 ====="
echo ""

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export KDE_SCRIPTS_PATH="${REPO_ROOT}/scripts"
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

show_on_failure() {
    if [[ ${FAILED_TESTS} -gt $1 ]]; then
        echo "    --- 呼叫順序 ---"
        sed 's/^/    /' "${LOG}"
        echo "    --- 輸出 ---"
        echo "${OUTPUT}" | sed 's/^/    /'
    fi
}

# ---------- workspace ----------
export KDE_PATH=${TEST_ROOT}/ws
export ENVIROMENTS_PATH=${KDE_PATH}/environments
export CUR_ENV=dev
export VOLUMES_DIR=namespaces
export ENV_TYPE=kind
export ORAS_IMAGE=oras:test
export KDE_DATA_TAR_IMAGE=tar:test
P=${ENVIROMENTS_PATH}/dev/namespaces/p1
mkdir -p "${P}/data-mysql-0" "${P}/aio/.git"
echo "x" > "${P}/data-mysql-0/ibdata1"

LOG=${TEST_ROOT}/calls.log
STATE=${TEST_ROOT}/state
mkdir -p "${STATE}"

# ---------- 假的外部呼叫 ----------
is_env_running() { [[ -f "${STATE}/env" ]] && echo true || echo false; }
get_project_deploy_state() {
    if [[ ! -f "${STATE}/env" ]]; then echo false; return; fi
    [[ -f "${STATE}/deployed" ]] && echo true || echo false
}
run_kde() {
    echo "kde $*" >> "${LOG}"
    case "$1" in
        create|start)
            [[ -f "${STATE}/start-fail" ]] && return 1
            touch "${STATE}/env" ;;
        stop) rm -f "${STATE}/env" ;;
    esac
    return 0
}
execute_pipeline() {
    echo "pipeline" >> "${LOG}"
    if [[ -f "${STATE}/deploy-fail" ]]; then
        touch "${STATE}/deployed"   # 部分部署
        return 1
    fi
    touch "${STATE}/deployed"
}
undeploy_project() {
    echo "undeploy" >> "${LOG}"
    [[ -f "${STATE}/undeploy-fail" ]] && return 1
    rm -f "${STATE}/deployed"
}
get_project_data_pvcs() {
    echo "pvcs" >> "${LOG}"
    [[ -f "${STATE}/pvcs-fail" ]] && return 1
    [[ -f "${STATE}/pvcs-empty" ]] && return 0
    printf 'aio\tlocal-path\ndata-mysql-0\tlocal-path\n'
}
docker() {
    echo "docker $*" >> "${TEST_ROOT}/docker.log"
    local args=("$@")
    if [[ " $* " == *" tar:test "* ]]; then
        echo "pack ${args[-3]}" >> "${LOG}"
        [[ -f "${STATE}/pack-fail" ]] && return 1
        echo "tgz" > "${args[-2]}/${args[-3]}.tar.gz"
        return 0
    fi
    if [[ " $* " == *" oras:test push "* ]]; then
        echo "oras push" >> "${LOG}"
        [[ -f "${STATE}/oras-fail" ]] && return 1
        return 0
    fi
    return 0
}
LAYOUT_RAW=""
read_project_data_layout_raw() { [[ -n "${LAYOUT_RAW}" ]] && printf '%s\n' "${LAYOUT_RAW}"; return 0; }
prune_project_data() { echo "prune" >> "${LOG}"; }
push_project_data() { echo "push $2" >> "${LOG}"; }
STUB_TTY=false
is_project_data_tty() { echo "${STUB_TTY}"; }
PROJECT_DATA_POLL_INTERVAL=0

# 重設狀態。$1=env|deployed|none
reset_state() {
    rm -rf "${STATE}"; mkdir -p "${STATE}"
    : > "${LOG}"; : > "${TEST_ROOT}/docker.log"
    case "$1" in
        deployed) touch "${STATE}/env" "${STATE}/deployed" ;;
        env) touch "${STATE}/env" ;;
    esac
    DATA_TAG="t1"; DATA_YES=true; DATA_PUSH=false; STUB_TTY=false; LAYOUT_RAW=""
    rm -rf "${KDE_PATH}/.kde-data"
}

# 執行 save。$1 是送進 stdin 的回答
RC=0
run_save() {
    RC=0
    OUTPUT=$(save_project_data p1 2>&1 <<< "${1:-}") || RC=$?
}

calls() { grep -vE '^(prune|push)' "${LOG}" | paste -sd' ' -; }

# ---------- 三種原始狀態 ----------
echo "--- 專案在跑 ---"
reset_state deployed; F=${FAILED_TESTS}
run_save
check "回傳 0" test ${RC} -eq 0
check "查詢 PVC → undeploy → 打包 → 存進 layout → pipeline" test "$(calls)" == "pvcs undeploy pack data-mysql-0 oras push pipeline"
check "沒有呼叫 kde start/create/stop" bash -c "! grep -q '^kde' '${LOG}'"
check "結束時專案在跑" test -f "${STATE}/deployed"
check "印出判定結果" grep -qE "aio +code（git repo）" <<< "${OUTPUT}"
check "印出保存的目錄" grep -q "data-mysql-0" <<< "${OUTPUT}"
check "暫存目錄已清掉" test -z "$(find "${KDE_PATH}/.kde-data" -name 'tmp.*' 2>/dev/null)"
check "執行保留規則" grep -qx "prune" "${LOG}"
show_on_failure ${F}

echo "--- 環境在跑、專案沒在跑 ---"
reset_state env; F=${FAILED_TESTS}
run_save
check "回傳 0" test ${RC} -eq 0
check "pipeline → 查詢 PVC → undeploy → 打包；最後沒有再 pipeline" test "$(calls)" == "pipeline pvcs undeploy pack data-mysql-0 oras push"
check "結束時專案沒在跑" test ! -f "${STATE}/deployed"
check "結束時環境在跑" test -f "${STATE}/env"
show_on_failure ${F}

echo "--- 環境沒在跑 ---"
reset_state none; F=${FAILED_TESTS}
run_save
check "回傳 0" test ${RC} -eq 0
check "kde create → pipeline → PVC → undeploy → 打包 → kde stop" test "$(calls)" == "kde create dev pipeline pvcs undeploy pack data-mysql-0 oras push kde stop dev"
check "結束時環境沒在跑" test ! -f "${STATE}/env"
show_on_failure ${F}

# ---------- 詢問 ----------
echo "--- 詢問 ---"
reset_state deployed; DATA_YES=false; STUB_TTY=true
run_save n; MSG_DEPLOYED=${OUTPUT}
check "回答 n → 回傳 0" test ${RC} -eq 0
check "回答 n → 什麼都沒呼叫" test ! -s "${LOG}"
reset_state env; DATA_YES=false; STUB_TTY=true
run_save n; MSG_ENV=${OUTPUT}
reset_state none; DATA_YES=false; STUB_TTY=true
run_save n; MSG_NONE=${OUTPUT}
check "專案在跑：會暫時停止服務並重新部署" grep -q "暫時停止服務.*重新部署" <<< "${MSG_DEPLOYED}"
check "專案沒在跑：需要先部署，存檔後解除部署" grep -q "需要先部署" <<< "${MSG_ENV}"
check "環境沒在跑：需要先啟動環境，存檔後停止環境" grep -q "需要先啟動環境" <<< "${MSG_NONE}"
check "三種提示各不相同" test "${MSG_DEPLOYED}" != "${MSG_ENV}" -a "${MSG_ENV}" != "${MSG_NONE}"
check "都說明結束後回到原本的狀態" bash -c "grep -q '回到' <<< '${MSG_DEPLOYED}' && grep -q '回到' <<< '${MSG_ENV}' && grep -q '回到' <<< '${MSG_NONE}'"
check "提示 pipeline 不可以再次 init" grep -q "不可以再次 init" <<< "${MSG_ENV}"
reset_state deployed; DATA_YES=false; STUB_TTY=true
run_save y
check "回答 y → 繼續存檔" grep -q "pack data-mysql-0" "${LOG}"
reset_state deployed; DATA_YES=false; STUB_TTY=false
run_save
check "沒帶 -y 且 stdin 不是終端 → 回傳 1" test ${RC} -eq 1
check "沒帶 -y 且 stdin 不是終端 → 什麼都沒呼叫" test ! -s "${LOG}"
check "提示要帶 -y" grep -q -- "-y" <<< "${OUTPUT}"

# ---------- 失敗時一定回到原狀 ----------
echo "--- kde create 失敗 ---"
reset_state none; touch "${STATE}/start-fail"; F=${FAILED_TESTS}
run_save
check "回傳 1" test ${RC} -eq 1
check "沒有部署" bash -c "! grep -q pipeline '${LOG}'"
show_on_failure ${F}

echo "--- 準備時部署失敗（環境原本沒在跑）---"
reset_state none; touch "${STATE}/deploy-fail"; F=${FAILED_TESTS}
run_save
check "回傳 1" test ${RC} -eq 1
check "部分部署被 undeploy，接著 kde stop" test "$(calls)" == "kde create dev pipeline undeploy kde stop dev"
check "沒有打包" bash -c "! grep -q pack '${LOG}'"
show_on_failure ${F}

echo "--- PVC 查詢失敗 ---"
reset_state env; touch "${STATE}/pvcs-fail"; F=${FAILED_TESTS}
run_save
check "回傳 1" test ${RC} -eq 1
check "恢復原狀（undeploy），沒有打包" test "$(calls)" == "pipeline pvcs undeploy"
show_on_failure ${F}

echo "--- DATA_INCLUDE 為空 ---"
reset_state deployed; touch "${STATE}/pvcs-empty"; F=${FAILED_TESTS}
run_save
check "回傳 1" test ${RC} -eq 1
check "沒有打包，專案仍在跑" test "$(calls)" == "pvcs" -a -f "${STATE}/deployed"
show_on_failure ${F}

echo "--- undeploy 失敗 ---"
reset_state deployed; touch "${STATE}/undeploy-fail"; F=${FAILED_TESTS}
run_save
check "回傳 1" test ${RC} -eq 1
check "沒有打包" bash -c "! grep -q pack '${LOG}'"
show_on_failure ${F}
reset_state env; touch "${STATE}/undeploy-fail"; F=${FAILED_TESTS}
run_save
check "原本沒在跑的專案仍嘗試恢復原狀（再 undeploy 一次）" test "$(calls)" == "pipeline pvcs undeploy undeploy"
show_on_failure ${F}

echo "--- 打包失敗 ---"
reset_state deployed; touch "${STATE}/pack-fail"; F=${FAILED_TESTS}
run_save
check "回傳 1" test ${RC} -eq 1
check "仍然恢復原狀（pipeline）" test "$(calls)" == "pvcs undeploy pack data-mysql-0 pipeline"
check "失敗時不執行保留規則與推送" bash -c "! grep -qE '^(prune|push)' '${LOG}'"
show_on_failure ${F}

echo "--- ORAS 失敗 ---"
reset_state deployed; touch "${STATE}/oras-fail"; F=${FAILED_TESTS}
run_save
check "回傳 1" test ${RC} -eq 1
check "仍然恢復原狀（pipeline）" test "$(calls)" == "pvcs undeploy pack data-mysql-0 oras push pipeline"
check "暫存目錄已清掉" test -z "$(find "${KDE_PATH}/.kde-data" -name 'tmp.*' 2>/dev/null)"
show_on_failure ${F}

echo "--- 恢復原狀時部署失敗 ---"
reset_state deployed; DATA_PUSH=true
F=${FAILED_TESTS}
# 第一次 pipeline 就是恢復原狀那次
touch "${STATE}/deploy-fail"
rm -f "${STATE}/deployed"; touch "${STATE}/deployed"
run_save
check "回傳 1" test ${RC} -eq 1
check "存檔有完成（有存進 layout）" grep -qx "oras push" "${LOG}"
check "印出要手動執行的指令" grep -q "kde proj deploy p1" <<< "${OUTPUT}"
check "存檔完成後仍推送" grep -qx "push t1" "${LOG}"
show_on_failure ${F}
ENV_TYPE=k3d
reset_state deployed; touch "${STATE}/deploy-fail"
run_save
check "k3d 上部署失敗時提到 ADR-0002" grep -q "ADR-0002" <<< "${OUTPUT}"
ENV_TYPE=kind

# ---------- 其他 ----------
echo "--- 打包容器的參數 ---"
reset_state deployed
run_save
check "以 --user 0:0 執行" grep -q -- "--user 0:0 .*tar:test" "${TEST_ROOT}/docker.log"
check "tar 參數含 --sort=name" grep -q -- "--sort=name" "${TEST_ROOT}/docker.log"
check "tar 參數含 --numeric-owner" grep -q -- "--numeric-owner" "${TEST_ROOT}/docker.log"
check "gzip -n" grep -q -- "gzip -n" "${TEST_ROOT}/docker.log"
check "存進 layout 用 --oci-layout 與 artifact type" grep -q -- "push --oci-layout ${KDE_PATH}/.kde-data/dev/p1/layout:t1 --artifact-type application/vnd.kde.data.v1" "${TEST_ROOT}/docker.log"
check "manifest 的 media type" grep -q "kde-data-manifest:application/vnd.kde.data.manifest.v1" "${TEST_ROOT}/docker.log"
check "volume 的 media type" grep -q "data-mysql-0.tar.gz:application/vnd.oci.image.layer.v1.tar+gzip" "${TEST_ROOT}/docker.log"

echo "--- tag 已存在 ---"
reset_state deployed
LAYOUT_RAW=$'T\tt1\tsha256:aaa'
run_save
check "回傳 1" test ${RC} -eq 1
check "什麼都沒呼叫" test ! -s "${LOG}"

echo "--- 推送 ---"
reset_state deployed; DATA_PUSH=true; F=${FAILED_TESTS}
run_save
check "--push → 推送在恢復原狀之後" test "$(paste -sd' ' "${LOG}")" == "pvcs undeploy pack data-mysql-0 oras push pipeline prune push t1"
show_on_failure ${F}
reset_state deployed; STUB_TTY=false
run_save
check "非互動且沒帶 --push → 不推送" bash -c "! grep -q '^push' '${LOG}'"
check "提示之後可以 push" grep -q "kde proj data p1 push t1" <<< "${OUTPUT}"
reset_state deployed; DATA_YES=true; STUB_TTY=true; KDE_DATA_REPOSITORY=reg.example.com/kde
run_save y
check "互動時詢問，回答 y → 推送" grep -qx "push t1" "${LOG}"
unset KDE_DATA_REPOSITORY

echo ""
echo "===== 結果：${PASSED_TESTS}/${TOTAL_TESTS} 通過 ====="
if [[ ${FAILED_TESTS} -gt 0 ]]; then
    exit 1
fi
