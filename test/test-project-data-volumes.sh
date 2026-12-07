#!/bin/bash

# 測試 kde proj data 如何找出 data 目錄（ADR-0001 決策 4–7）
#
# PVC 清單用檔案提供，不需要叢集；get_project_data_pvcs 用假的 docker 測試。

echo "===== kde proj data 判定 data 目錄測試 ====="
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

# DATA_IGNORED 中某個目錄的理由
reason_of() {
    local entry
    for entry in "${DATA_IGNORED[@]}"; do
        if [[ "${entry%%$'\t'*}" == "$1" ]]; then
            echo "${entry#*$'\t'}"
            return 0
        fi
    done
    echo "<不在忽略清單>"
}

# 建立假專案：$1=目錄名，其餘為 <子目錄>[:git|:gitfile]
make_project() {
    local p="${TEST_ROOT}/$1" spec name kind
    shift
    mkdir -p "${p}"
    for spec in "$@"; do
        name=${spec%%:*}
        kind=""
        [[ "${spec}" == *:* ]] && kind=${spec#*:}
        mkdir -p "${p}/${name}"
        echo x > "${p}/${name}/f"
        case "${kind}" in
            git) mkdir -p "${p}/${name}/.git" ;;
            gitfile) echo "gitdir: /elsewhere" > "${p}/${name}/.git" ;;
        esac
    done
    echo "KDE_PIPELINE_STAGES=deploy" > "${p}/project.env"
    echo "${p}"
}

pvcs() {
    local f="${TEST_ROOT}/pvcs-${RANDOM}"
    printf '%s\n' "$@" > "${f}"
    echo "${f}"
}

RC=0
classify() {
    RC=0
    ERR=$(classify_project_data_dirs "$1" "$2" 2>&1 >/dev/null; exit 0)
    classify_project_data_dirs "$1" "$2" 2>/dev/null || RC=$?
}

echo "--- 一般情況 ---"
KDE_DATA_EXCLUDE=""
P=$(make_project p1 aio:git data-mysql-0 data-mongodb-0 .npm)
F=$(pvcs $'aio\tlocal-path' $'data-mysql-0\tlocal-path' $'data-mongodb-0\tlocal-path')
classify "${P}" "${F}"
check "回傳 0" test ${RC} -eq 0
check "保存兩個 data，依名稱排序" test "${DATA_INCLUDE[*]}" == "data-mongodb-0 data-mysql-0"
check "aio 是 code" test "$(reason_of aio)" == "code（git repo）"
check ".npm 不是 PVC" test "$(reason_of .npm)" == "不是 PVC"
check "DATA_CODE_DIRS 有 aio" test "${DATA_CODE_DIRS[*]}" == "aio"
OUT=$(print_project_data_classification "${P}")
check "印出保存的目錄" grep -q "data-mysql-0" <<< "${OUT}"
check "印出忽略的目錄與理由" grep -qE "aio +code（git repo）" <<< "${OUT}"
check "印出 .npm 不是 PVC" grep -qE "\.npm +不是 PVC" <<< "${OUT}"

echo "--- .git 是檔案（worktree）---"
P=$(make_project p2 aio:gitfile data-0)
F=$(pvcs $'aio\tlocal-path' $'data-0\tlocal-path')
classify "${P}" "${F}"
check "仍判定為 code" test "$(reason_of aio)" == "code（git repo）"
check "保存 data-0" test "${DATA_INCLUDE[*]}" == "data-0"

echo "--- 兩個 PVC 都是 git repo ---"
P=$(make_project p3 web:git api:git)
F=$(pvcs $'web\tlocal-path' $'api\tlocal-path')
classify "${P}" "${F}"
check "web 是 code" test "$(reason_of web)" == "code（git repo）"
check "api 是 code" test "$(reason_of api)" == "code（git repo）"
check "沒有要保存的" test ${#DATA_INCLUDE[@]} -eq 0
check "沒有要保存的時回傳 0" test ${RC} -eq 0
check "DATA_CODE_DIRS 有兩個" test "${DATA_CODE_DIRS[*]}" == "api web"

echo "--- KDE_DATA_EXCLUDE ---"
P=$(make_project p4 data-mysql-0 data-mongodb-0)
F=$(pvcs $'data-mysql-0\tlocal-path' $'data-mongodb-0\tlocal-path')
KDE_DATA_EXCLUDE=" data-mongodb-0 "
classify "${P}" "${F}"
check "被排除的在忽略清單" test "$(reason_of data-mongodb-0)" == "列在 KDE_DATA_EXCLUDE"
check "只保存 data-mysql-0" test "${DATA_INCLUDE[*]}" == "data-mysql-0"

echo "--- PVC 的目錄不存在 ---"
KDE_DATA_EXCLUDE=""
P=$(make_project p5 data-0)
F=$(pvcs $'data-0\tlocal-path' $'nfs-data\tnfs-client')
classify "${P}" "${F}"
check "回傳 1" test ${RC} -eq 1
check "錯誤訊息有 PVC 名稱與 storageClass" grep -q "nfs-data.*nfs-client" <<< "${ERR}"
check "錯誤訊息提示 KDE_DATA_EXCLUDE" grep -q "KDE_DATA_EXCLUDE" <<< "${ERR}"
KDE_DATA_EXCLUDE="nfs-data"
classify "${P}" "${F}"
check "加進 KDE_DATA_EXCLUDE 後回傳 0" test ${RC} -eq 0

echo "--- KDE_DATA_EXCLUDE 有不存在的名稱 ---"
KDE_DATA_EXCLUDE="data-0,typo-pvc"
P=$(make_project p6 data-0 data-1)
F=$(pvcs $'data-0\tlocal-path' $'data-1\tlocal-path')
classify "${P}" "${F}"
check "回傳 0" test ${RC} -eq 0
check "有警告" grep -q "typo-pvc" <<< "${ERR}"

echo "--- PVC 目錄是 symlink ---"
KDE_DATA_EXCLUDE=""
P=$(make_project p7)
mkdir -p "${TEST_ROOT}/elsewhere"
ln -s "${TEST_ROOT}/elsewhere" "${P}/linked"
F=$(pvcs $'linked\tlocal-path')
classify "${P}" "${F}"
check "symlink 的 PVC → 回傳 1" test ${RC} -eq 1

echo "--- 目錄名含空白 ---"
P=$(make_project p8 data-0 "my cache")
F=$(pvcs $'data-0\tlocal-path')
classify "${P}" "${F}"
check "含空白的目錄完整出現在忽略清單" test "$(reason_of "my cache")" == "不是 PVC"
check "只保存 data-0" test "${DATA_INCLUDE[*]}" == "data-0"

echo "--- get_project_data_pvcs（假的 docker）---"
docker() {
    echo "$*" > "${TEST_ROOT}/docker-args"
    if [[ "${STUB_KUBECTL_FAIL}" == "true" ]]; then
        echo "error: connection refused" >&2
        return 1
    fi
    printf 'data-mysql-0\tlocal-path\n\naio\tlocal-path\n'
}
ENVIROMENTS_PATH=/ws/environments
CUR_ENV=dev
KUBE_CONFIG_DIR=kubeconfig
DOCKER_NETWORK=kde-dev
KDE_DEPLOY_ENV_IMAGE=deploy-env:test
STUB_KUBECTL_FAIL=false
OUT=$(get_project_data_pvcs p1); RC=$?
check "回傳 0" test ${RC} -eq 0
check "每行 <名稱><TAB><storageClass>，去掉空行" test "${OUT}" == $'data-mysql-0\tlocal-path\naio\tlocal-path'
check "查詢的是專案的 namespace" grep -q "kubectl -n 'p1' get pvc" "${TEST_ROOT}/docker-args"
check "掛載環境的 kubeconfig" grep -q "/ws/environments/dev/kubeconfig/config:/.kube/config" "${TEST_ROOT}/docker-args"
STUB_KUBECTL_FAIL=true
get_project_data_pvcs p1 >/dev/null 2>&1; RC=$?
check "查詢失敗 → 回傳 1" test ${RC} -eq 1

echo ""
echo "===== 結果：${PASSED_TESTS}/${TOTAL_TESTS} 通過 ====="
if [[ ${FAILED_TESTS} -gt 0 ]]; then
    exit 1
fi
