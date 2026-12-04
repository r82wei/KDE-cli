#!/bin/bash

# 測試 kde reset：把環境目錄還原成 workspace 目前 commit 的樣子（docs/adr/0003）
#
# 在暫存目錄建一個真的 git workspace，環境目錄裡放：
#   - 被 ignore 的狀態：kubeconfig、.env、PVC 目錄、巢狀的 code repo（有未 push 的 commit）
#   - 還沒 git add 的檔案
#   - 被修改的已追蹤檔案
#
# docker 換成假的：刪除用的容器（--entrypoint rm）改成直接在主機上 rm，並記錄參數；
# 其他 docker 呼叫只記錄。不會真的啟動任何容器。
# 有 / 沒有終端的兩種情況：沒有終端時直接執行；需要終端的詢問用 script(1) 模擬。

echo "===== kde reset 測試 ====="
echo ""

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_ROOT=$(mktemp -d)
trap "rm -rf ${TEST_ROOT}" EXIT

TOTAL_TESTS=0
PASSED_TESTS=0
FAILED_TESTS=0

check() {
    local test_name=$1
    shift
    TOTAL_TESTS=$((TOTAL_TESTS + 1))
    if "$@"; then
        echo "  ✓ ${test_name}"
        PASSED_TESTS=$((PASSED_TESTS + 1))
    else
        echo "  ✗ ${test_name}"
        FAILED_TESTS=$((FAILED_TESTS + 1))
    fi
}

# 失敗時印出輸出，方便除錯
show_output_on_failure() {
    if [[ ${FAILED_TESTS} -gt $1 ]]; then
        echo "    --- 輸出 ---"
        echo "${OUTPUT}" | sed 's/^/    /'
    fi
}

GIT_ID=(-c user.name=test -c user.email=test@example.com)

# ---------- 假的 docker ----------

FAKE_BIN=${TEST_ROOT}/bin
DOCKER_LOG=${TEST_ROOT}/docker.log
RUNNING_FLAG=${TEST_ROOT}/running
mkdir -p ${FAKE_BIN}
cat > ${FAKE_BIN}/docker <<EOF
#!/bin/bash
echo "\$*" >> ${DOCKER_LOG}
# 刪除用的容器：照參數在主機上執行 rm（-w 是工作目錄，-rf -- 之後是路徑）
if [[ "\$1" == "run" && " \$* " == *" --entrypoint rm "* ]]; then
    workdir=""
    args=("\$@")
    for ((i = 0; i < \${#args[@]}; i++)); do
        if [[ "\${args[\$i]}" == "-w" ]]; then
            workdir=\${args[\$((i + 1))]}
        fi
        if [[ "\${args[\$i]}" == "-rf" && "\${args[\$((i + 1))]}" == "--" ]]; then
            cd "\${workdir}" && rm -rf -- "\${args[@]:\$((i + 2))}"
            exit \$?
        fi
    done
    exit 1
fi
# 環境是否在執行：kubectl get nodes 回傳 True
if [[ " \$* " == *"kubectl get nodes"* && -f ${RUNNING_FLAG} ]]; then
    echo True
fi
exit 0
EOF
chmod +x ${FAKE_BIN}/docker

# ---------- 建立 workspace ----------

# make_ws <dir> [nocommit]：建立 workspace 並 commit 定義，再放上與 commit 不同的東西
make_ws() {
    local ws=$1
    local e1=${ws}/environments/e1
    rm -rf ${ws}
    mkdir -p ${e1}/namespaces/p1 ${ws}/environments/e2
    git init -q ${ws}
    cp ${REPO_ROOT}/templates/init/.gitignore ${ws}/
    cat > ${ws}/kde.env <<EOT
KDE_DEPLOY_ENV_IMAGE=test/deploy-env:fake
EOT
    cat > ${e1}/k8s.env <<EOT
ENV_NAME=e1
ENV_TYPE=kind
K8S_CONTAINER_NAME=e1-control-plane
DOCKER_NETWORK=kde-e1
EOT
    echo "echo init" > ${e1}/init.sh
    echo "KDE_PIPELINE_STAGES=deploy" > ${e1}/namespaces/p1/project.env
    echo "echo deploy" > ${e1}/namespaces/p1/deploy.sh
    cat > ${ws}/environments/e2/k8s.env <<EOT
ENV_NAME=e2
ENV_TYPE=kind
EOT
    if [[ "$2" != "nocommit" ]]; then
        git -C ${ws} add -A
        git -C ${ws} "${GIT_ID[@]}" commit -qm init
    fi

    # 被 ignore 的狀態
    mkdir -p ${e1}/kubeconfig ${e1}/namespaces/p1/pvc-data/mysql
    echo "kubeconfig" > ${e1}/kubeconfig/config
    echo "API_PORT=6443" > ${e1}/.env
    echo "data" > ${e1}/namespaces/p1/pvc-data/mysql/ibdata1
    echo "API_PORT=1" > ${ws}/environments/e2/.env

    # 巢狀的 code repo：有一個 commit 沒有 push
    git init -q --bare ${TEST_ROOT}/remote-$(basename ${ws}).git
    git clone -q ${TEST_ROOT}/remote-$(basename ${ws}).git ${e1}/namespaces/p1/app 2>/dev/null
    echo "v1" > ${e1}/namespaces/p1/app/main.go
    git -C ${e1}/namespaces/p1/app add -A
    git -C ${e1}/namespaces/p1/app "${GIT_ID[@]}" commit -qm v1
    git -C ${e1}/namespaces/p1/app push -q origin HEAD 2>/dev/null
    echo "v2" > ${e1}/namespaces/p1/app/main.go
    git -C ${e1}/namespaces/p1/app "${GIT_ID[@]}" commit -qam v2
    # 另一個 code repo：全部 push 了，不該被警告
    git clone -q ${TEST_ROOT}/remote-$(basename ${ws}).git ${e1}/namespaces/p1/clean 2>/dev/null

    # 還沒 git add 的檔案
    echo "echo new" > ${e1}/namespaces/p1/new.sh
    # 被修改的已追蹤檔案
    echo "KDE_PIPELINE_STAGES=build,deploy" > ${e1}/namespaces/p1/project.env

    # 環境目錄以外的東西，reset 不可以碰
    echo "outside" > ${ws}/outside.txt
}

# reset 的輸出中，取出某一類（【1】【2】【3】）的清單
section() {
    echo "${OUTPUT}" | awk -v h="【$1】" 'index($0, h) == 1 {on = 1; next} on && /^$/ {exit} on {print}'
}

run_reset() {
    : > ${DOCKER_LOG}
    OUTPUT=$(cd ${TEST_ROOT} && PATH=${FAKE_BIN}:${PATH} bash ${REPO_ROOT}/kde.sh -C ${WS} reset "$@" </dev/null 2>&1)
}

# 透過 script(1) 給一個假的終端，依序回答 $1 裡的答案（以空白分隔）
run_reset_tty() {
    local answers=$1
    shift
    : > ${DOCKER_LOG}
    local cmd="cd ${TEST_ROOT} && PATH=${FAKE_BIN}:${PATH} bash ${REPO_ROOT}/kde.sh -C ${WS} reset $*"
    OUTPUT=$( (for a in ${answers}; do sleep 0.5; echo "${a}"; done; sleep 1) | script -qec "${cmd}" /dev/null 2>&1)
}

E1() { echo ${WS}/environments/e1; }

# ---------- 測試 ----------

echo "--- 非互動且沒帶 -y：拒絕 ---"
WS=${TEST_ROOT}/ws-noninteractive
make_ws ${WS}
run_reset e1; RC=$?
F=${FAILED_TESTS}
check "結束碼不為 0" test ${RC} -ne 0
check "說明要帶 -y" grep -q -- "-y" <<< "${OUTPUT}"
check "沒有刪除任何東西" test -f $(E1)/kubeconfig/config
check "沒有啟動刪除容器" bash -c "! grep -q -- '--entrypoint rm' ${DOCKER_LOG}"
show_output_on_failure ${F}

echo "--- 三類分類與預覽 ---"
WS=${TEST_ROOT}/ws-preview
make_ws ${WS}
run_reset e1 -y; RC=$?
F=${FAILED_TESTS}
check "結束碼為 0" test ${RC} -eq 0
check "【1】有 .env" grep -qx "    .env" <<< "$(section 1)"
check "【1】有 kubeconfig/" grep -qx "    kubeconfig/" <<< "$(section 1)"
check "【1】有 PVC 目錄" grep -qx "    namespaces/p1/pvc-data/" <<< "$(section 1)"
check "【1】有巢狀的 code repo" grep -qx "    namespaces/p1/app/" <<< "$(section 1)"
check "【1】沒有 k8s.env、init.sh、project.env" bash -c "! grep -qE 'k8s.env|init.sh|project.env' <<< \"$(section 1)\""
check "【2】是 new.sh" test "$(section 2)" == "    namespaces/p1/new.sh"
check "【3】是被修改的 project.env" test "$(section 3)" == "    namespaces/p1/project.env（已修改）"
check "警告有未 push commit 的 code repo" grep -q "namespaces/p1/app/：.*沒有 push" <<< "${OUTPUT}"
check "全部 push 的 code repo 沒有被警告" bash -c "! grep -q 'namespaces/p1/clean/：' <<< \"${OUTPUT//\"/}\""
check "提示 .env 會被清除" grep -q "\.env 會被清除" <<< "${OUTPUT}"
check "提示 PVC 資料會被清除" grep -q "PVC 資料" <<< "${OUTPUT}"
check "預覽提示先用 kde proj data 存檔" grep -q "kde proj data p1 save" <<< "${OUTPUT}"
check "只列出有 PVC 資料的專案一次" test "$(grep -c 'kde proj data .* save' <<< "${OUTPUT}")" -eq 1
show_output_on_failure ${F}

echo "--- -y：只處理第一類 ---"
F=${FAILED_TESTS}
check "kubeconfig 被刪除" test ! -e $(E1)/kubeconfig
check ".env 被刪除" test ! -e $(E1)/.env
check "PVC 目錄被刪除" test ! -e $(E1)/namespaces/p1/pvc-data
check "code repo 被刪除" test ! -e $(E1)/namespaces/p1/app
check "k8s.env、init.sh 留著" test -f $(E1)/k8s.env -a -f $(E1)/init.sh
check "deploy.sh 留著" test -f $(E1)/namespaces/p1/deploy.sh
check "還沒 git add 的 new.sh 保留" test -f $(E1)/namespaces/p1/new.sh
check "被修改的 project.env 保留修改" grep -q "build,deploy" $(E1)/namespaces/p1/project.env
check "workspace 其他地方沒有被動到" test -f ${WS}/outside.txt
check "其他環境沒有被動到" test -f ${WS}/environments/e2/.env
check "刪除容器以 root、只掛載環境目錄" grep -q -- "--user 0:0 --network none --entrypoint rm -v $(readlink -f $(E1)):$(readlink -f $(E1)) " ${DOCKER_LOG}
check "刪除用 kde.env 的映像" grep -q "test/deploy-env:fake -rf --" ${DOCKER_LOG}
show_output_on_failure ${F}

echo "--- -y --untracked ---"
WS=${TEST_ROOT}/ws-untracked
make_ws ${WS}
run_reset e1 -y --untracked; RC=$?
F=${FAILED_TESTS}
check "結束碼為 0" test ${RC} -eq 0
check "new.sh 被刪除" test ! -e $(E1)/namespaces/p1/new.sh
check "project.env 保留修改" grep -q "build,deploy" $(E1)/namespaces/p1/project.env
show_output_on_failure ${F}

echo "--- -y --modified ---"
WS=${TEST_ROOT}/ws-modified
make_ws ${WS}
git -C ${WS} rm -q environments/e1/init.sh
echo "staged" > $(E1)/staged.sh
git -C ${WS} add environments/e1/staged.sh
run_reset e1 -y --modified; RC=$?
F=${FAILED_TESTS}
check "結束碼為 0" test ${RC} -eq 0
check "【3】列出已刪除的 init.sh" grep -q "init.sh（已刪除）" <<< "$(section 3)"
check "【3】列出已 add 未 commit 的 staged.sh" grep -q "staged.sh（已 git add 但還沒 commit）" <<< "$(section 3)"
check "project.env 還原成 commit 的版本" test "$(cat $(E1)/namespaces/p1/project.env)" == "KDE_PIPELINE_STAGES=deploy"
check "被刪除的 init.sh 還原" test -f $(E1)/init.sh
check "已 add 未 commit 的 staged.sh 移除" test ! -e $(E1)/staged.sh
check "new.sh 保留" test -f $(E1)/namespaces/p1/new.sh
show_output_on_failure ${F}

echo "--- -y --untracked --modified：與 commit 完全一致 ---"
WS=${TEST_ROOT}/ws-all
make_ws ${WS}
run_reset e1 -y --untracked --modified; RC=$?
F=${FAILED_TESTS}
check "結束碼為 0" test ${RC} -eq 0
check "git status（含 ignored）沒有任何差異" test -z "$(git -C ${WS} status --porcelain --ignored -- environments/e1)"
check "環境目錄還在" test -f $(E1)/k8s.env
run_reset e1 -y
check "再執行一次：已經一致" grep -q "已經與 commit 一致" <<< "${OUTPUT}"
show_output_on_failure ${F}

echo "--- 環境在執行中：先停止 ---"
WS=${TEST_ROOT}/ws-running
make_ws ${WS}
touch ${RUNNING_FLAG}
run_reset e1 -y; RC=$?
rm -f ${RUNNING_FLAG}
F=${FAILED_TESTS}
check "結束碼為 0" test ${RC} -eq 0
check "呼叫了 kde stop（docker stop 節點容器）" grep -q "^stop" ${DOCKER_LOG}
check "停止在刪除之前" test "$(grep -n -m1 '^stop' ${DOCKER_LOG} | cut -d: -f1)" -lt "$(grep -n -m1 -- '--entrypoint rm' ${DOCKER_LOG} | cut -d: -f1)"
show_output_on_failure ${F}

echo "--- 外部 K8s 環境：拒絕 ---"
WS=${TEST_ROOT}/ws-k8s
make_ws ${WS}
sed -i 's/ENV_TYPE=kind/ENV_TYPE=k8s/' $(E1)/k8s.env
run_reset e1 -y; RC=$?
F=${FAILED_TESTS}
check "結束碼不為 0" test ${RC} -ne 0
check "說明外部 K8s 不支援" grep -q "外部 K8s" <<< "${OUTPUT}"
check "kubeconfig 沒有被刪除" test -f $(E1)/kubeconfig/config
show_output_on_failure ${F}

echo "--- workspace 不是 git repo：報錯 ---"
WS=${TEST_ROOT}/ws-nogit
make_ws ${WS}
rm -rf ${WS}/.git
run_reset e1 -y; RC=$?
F=${FAILED_TESTS}
check "結束碼不為 0" test ${RC} -ne 0
check "提示 git init 或 kde init" grep -q "git init（或 kde init）" <<< "${OUTPUT}"
check "沒有刪除任何東西" test -f $(E1)/kubeconfig/config
show_output_on_failure ${F}

echo "--- 第一個 commit 之前：全部都是第二類 ---"
WS=${TEST_ROOT}/ws-nocommit
make_ws ${WS} nocommit
run_reset e1 -y; RC=$?
F=${FAILED_TESTS}
check "結束碼為 0" test ${RC} -eq 0
check "【2】逐項列出，不是收合成 ./" bash -c "grep -qx '    k8s.env' <<< \"$(section 2)\" && ! grep -q '\./' <<< \"$(section 2)\""
check "被 ignore 的 kubeconfig 被刪除" test ! -e $(E1)/kubeconfig
check "-y 沒有刪除還沒 git add 的 k8s.env" test -f $(E1)/k8s.env
show_output_on_failure ${F}

echo "--- 路徑越界：中止 ---"
WS=${TEST_ROOT}/ws-escape
make_ws ${WS}
# 假的 git：列出被 ignore 的項目時多回傳一個 ../ 開頭的路徑
FAKE_GIT_BIN=${TEST_ROOT}/bin-git
mkdir -p ${FAKE_GIT_BIN}
cat > ${FAKE_GIT_BIN}/git <<EOF
#!/bin/bash
$(command -v git) "\$@" || exit \$?
if [[ " \$* " == *" --ignored "* ]]; then
    printf '../e2/.env\0'
fi
EOF
chmod +x ${FAKE_GIT_BIN}/git
: > ${DOCKER_LOG}
OUTPUT=$(cd ${TEST_ROOT} && PATH=${FAKE_GIT_BIN}:${FAKE_BIN}:${PATH} bash ${REPO_ROOT}/kde.sh -C ${WS} reset e1 -y </dev/null 2>&1); RC=$?
F=${FAILED_TESTS}
check "結束碼不為 0" test ${RC} -ne 0
check "指出越界的路徑" grep -q "不在 .* 底下：../e2/.env" <<< "${OUTPUT}"
check "沒有啟動刪除容器" bash -c "! grep -q -- '--entrypoint rm' ${DOCKER_LOG}"
check "環境目錄裡的東西也沒有被刪" test -f $(E1)/kubeconfig/config
check "其他環境的 .env 還在" test -f ${WS}/environments/e2/.env
show_output_on_failure ${F}

echo "--- validate_reset_paths ---"
source ${REPO_ROOT}/scripts/utils/reset.sh
VD=${TEST_ROOT}/validate/env
mkdir -p ${VD}/sub ${TEST_ROOT}/validate/outside
ln -s ${TEST_ROOT}/validate/outside ${VD}/link
ln -s ${TEST_ROOT}/validate/outside ${VD}/sub/link-to-outside
check "一般路徑通過" validate_reset_paths ${VD} ".env" "kubeconfig/" "sub/a b" "sub/link-to-outside"
for bad in "" "." "./" ".." "../x" "sub/../../x" "/etc/passwd" "sub/.." "link/file"; do
    check "拒絕「${bad}」" bash -c "! (source ${REPO_ROOT}/scripts/utils/reset.sh; validate_reset_paths ${VD} '${bad}' 2>/dev/null)"
done

echo "--- 互動：依序回答 ---"
if command -v script >/dev/null 2>&1; then
    WS=${TEST_ROOT}/ws-tty-cancel
    make_ws ${WS}
    run_reset_tty "n" e1
    F=${FAILED_TESTS}
    check "第【1】類回答 n：取消" grep -q "已取消" <<< "${OUTPUT}"
    check "取消後沒有刪除任何東西" test -f $(E1)/kubeconfig/config
    show_output_on_failure ${F}

    WS=${TEST_ROOT}/ws-tty
    make_ws ${WS}
    run_reset_tty "y n y" e1
    F=${FAILED_TESTS}
    check "第【1】類 y：kubeconfig 被刪除" test ! -e $(E1)/kubeconfig
    check "第【2】類 n：new.sh 保留" test -f $(E1)/namespaces/p1/new.sh
    check "第【3】類 y：project.env 還原" test "$(cat $(E1)/namespaces/p1/project.env)" == "KDE_PIPELINE_STAGES=deploy"
    show_output_on_failure ${F}

    WS=${TEST_ROOT}/ws-tty-flag
    make_ws ${WS}
    run_reset_tty "y n" e1 --untracked
    F=${FAILED_TESTS}
    check "帶 --untracked：第【2】類不詢問、直接刪除" test ! -e $(E1)/namespaces/p1/new.sh
    check "第【3】類照樣詢問（回答 n）：保留修改" grep -q "build,deploy" $(E1)/namespaces/p1/project.env
    show_output_on_failure ${F}
else
    echo "  - 沒有 script(1)，略過互動測試"
fi

echo "--- get_reset_data_projects：哪些專案可能有 PVC 資料 ---"
(
    source ${REPO_ROOT}/scripts/utils/reset.sh
    d=${TEST_ROOT}/data-projects
    mkdir -p ${d}/namespaces/pa/data-0 ${d}/namespaces/pb/app/.git ${d}/namespaces/pc/.npm ${d}/namespaces/pd/data-1
    echo x > ${d}/namespaces/pd/file.tar
    get_reset_data_projects ${d} namespaces/pb/app/ namespaces/pd/data-1/ namespaces/pa/data-0/ namespaces/pc/.npm/ namespaces/pd/file.tar kubeconfig/
) > ${TEST_ROOT}/data-projects.out
check "只列出有非 code、非 . 開頭目錄的專案，已排序" test "$(paste -sd' ' ${TEST_ROOT}/data-projects.out)" == "pa pd"

echo ""
echo "===== 結果：${PASSED_TESTS}/${TOTAL_TESTS} 通過 ====="
if [[ ${FAILED_TESTS} -gt 0 ]]; then
    exit 1
fi
