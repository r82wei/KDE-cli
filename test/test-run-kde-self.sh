#!/bin/bash

# 測試子命令內部再呼叫 kde 時，用的是同一份 kde.sh，而不是 PATH 上的 kde
#
# restart/reset 以前直接寫 kde stop / kde start，會執行 PATH 上已安裝的版本：
# 在 repo 裡用 bash kde.sh 測試時，叢集其實是被舊版程式重建的。
# 現在一律透過 kde.sh 定義的 run_kde。
#
# 做法：在 PATH 最前面放一個假的 kde，被呼叫就留下紀錄；執行 restart 後
# 確認紀錄是空的。環境刻意不初始化，stop 會在「環境未啟動」停下，不碰 docker。

echo "===== 子命令呼叫同一份 kde 測試 ====="
echo ""

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_ROOT=$(mktemp -d)
trap "rm -rf ${TEST_ROOT}" EXIT

TOTAL_TESTS=0
PASSED_TESTS=0
FAILED_TESTS=0

pass() { TOTAL_TESTS=$((TOTAL_TESTS + 1)); PASSED_TESTS=$((PASSED_TESTS + 1)); echo "  ✓ $1"; }
fail() { TOTAL_TESTS=$((TOTAL_TESTS + 1)); FAILED_TESTS=$((FAILED_TESTS + 1)); echo "  ✗ $1"; }

# 假的 kde
FAKE_BIN=${TEST_ROOT}/bin
FAKE_LOG=${TEST_ROOT}/fake-kde.log
mkdir -p ${FAKE_BIN}
cat > ${FAKE_BIN}/kde <<EOF
#!/bin/bash
echo "\$*" >> ${FAKE_LOG}
EOF
chmod +x ${FAKE_BIN}/kde

# 最小的 workspace：一個未初始化的 kind 環境
WS=${TEST_ROOT}/ws
mkdir -p ${WS}/environments/e1
touch ${WS}/kde.env
cat > ${WS}/environments/e1/k8s.env <<EOF
ENV_NAME=e1
ENV_TYPE=kind
K8S_CONTAINER_NAME=e1-control-plane
DOCKER_NETWORK=kde-e1
EOF

echo "--- kde restart ---"
OUTPUT=$(cd ${WS} && PATH=${FAKE_BIN}:${PATH} bash ${REPO_ROOT}/kde.sh -C ${WS} restart e1 </dev/null 2>&1) || true

if [[ ! -s ${FAKE_LOG} ]]; then
    pass "restart 沒有呼叫 PATH 上的 kde"
else
    fail "restart 沒有呼叫 PATH 上的 kde"
    echo "    PATH 上的 kde 被呼叫："
    sed 's/^/      /' ${FAKE_LOG}
fi

if echo "${OUTPUT}" | grep -q "環境 e1 未啟動"; then
    pass "restart 的 stop 由同一份 kde.sh 執行"
else
    fail "restart 的 stop 由同一份 kde.sh 執行"
    echo "    實際輸出："
    echo "${OUTPUT}" | sed 's/^/      /'
fi

# 靜態檢查：scripts/ 底下不可以把 kde 當成指令直接執行。
# 排除註解、echo/printf 的說明文字，以及 openclaw 容器內的 kde wrapper（那是給容器內使用的）。
echo "--- 靜態檢查 ---"
OFFENDERS=$(grep -rnE '^[[:space:]]*kde[[:space:]]+[a-z]' ${REPO_ROOT}/scripts \
    | grep -v '/dockerfiles/' || true)
if [[ -z "${OFFENDERS}" ]]; then
    pass "scripts/ 沒有直接以 kde 開頭的指令"
else
    fail "scripts/ 沒有直接以 kde 開頭的指令"
    echo "    請改用 run_kde："
    echo "${OFFENDERS}" | sed 's/^/      /'
fi

echo ""
echo "===== 結果：${PASSED_TESTS}/${TOTAL_TESTS} 通過 ====="
if [[ ${FAILED_TESTS} -gt 0 ]]; then
    exit 1
fi
