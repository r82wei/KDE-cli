#!/bin/bash

# kde proj data 的整合測試：真的 docker、真的 ORAS 與 tar 容器、本機暫時的 registry。
#
# 這是 ADR-0001 決策 10、12「layer 去重」唯一的驗證：打包必須是確定性的，
# 內容沒變時 layer digest 要相同。也驗證 uid/gid/權限/mtime 能完整還原、
# 推到 registry 後 digest 不變、刪除一份存檔不會刪掉別份共用的 layer。
#
# 沒有 docker 時略過（exit 0）。不需要叢集：is_project_deployed 換成假的，
# 服務的停止與部署由 test-project-data-save.sh 負責。
#
# 暫存目錄放在 repo 底下（可用 KDE_TEST_DOCKER_TMPDIR 指定），不用 /tmp：
# 在容器裡執行測試時（例如 code-server），docker daemon 看到的 /tmp 不是這個 shell 的 /tmp。
# 建立的容器一律以 kde-data-test- 開頭，結束時（包括失敗）一定清掉。

echo "===== kde proj data 整合測試 ====="
echo ""

if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
    echo "略過：沒有可用的 docker"
    exit 0
fi

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${REPO_ROOT}/scripts/utils/project-data.sh"

export ORAS_IMAGE=${ORAS_IMAGE:-ghcr.io/oras-project/oras:v1.4.0}
export KDE_DATA_TAR_IMAGE=${KDE_DATA_TAR_IMAGE:-debian:13.8-slim}
REGISTRY_IMAGE=registry:2.8.3
REGISTRY_NAME=kde-data-test-registry-$$

TMP_PARENT=${KDE_TEST_DOCKER_TMPDIR:-${REPO_ROOT}/.data-test-tmp}
mkdir -p "${TMP_PARENT}"
T=$(mktemp -d "${TMP_PARENT}/integration.XXXXXX")

cleanup() {
    docker rm -f "${REGISTRY_NAME}" >/dev/null 2>&1 || true
    # 測試資料裡有 uid 999 的檔案，主機使用者刪不掉，在容器內以 root 刪
    docker run --rm --name "kde-data-test-cleanup-$$" --user 0:0 --network none \
        -v "${TMP_PARENT}:${TMP_PARENT}" --entrypoint rm "${KDE_DATA_TAR_IMAGE}" \
        -rf -- "${T}" >/dev/null 2>&1 || true
    rm -rf "${T}" 2>/dev/null || true
    rmdir "${TMP_PARENT}" 2>/dev/null || true
}
trap cleanup EXIT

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

# 以 root 在容器內執行指令（測試資料的擁有者是其他 uid）
as_root() {
    docker run --rm --name "kde-data-test-sh-$$-${RANDOM}" --user 0:0 --network none \
        -v "${T}:${T}" --entrypoint bash "${KDE_DATA_TAR_IMAGE}" -c "$1"
}

# 目錄內容的指紋：每個項目的路徑、uid、gid、權限、mtime、大小、連結目標，以及檔案內容的雜湊
fingerprint() {
    as_root "cd '$1' && find . -printf '%p %U %G %m %T@ %s %l\n' | LC_ALL=C sort && find . -type f -exec sha256sum {} + | LC_ALL=C sort -k2"
}

# 某份存檔中某個 volume 的 layer digest
layer_digest() {
    load_project_data_index p1 >/dev/null 2>&1
    printf '%s' "${DATA_INDEX_LAYERS[$1]}" | awk -F'\t' -v t="$2.tar.gz" '$1 == t {print $2}'
}

blob_count() { find "$(get_project_data_layout p1)/blobs" -type f | wc -l; }

# ---------- 暫時的 registry ----------
echo "--- 啟動暫時的 registry（${REGISTRY_IMAGE}）---"
PORT=""
for p in $(seq 5050 5099); do
    if docker run -d --name "${REGISTRY_NAME}" -p "127.0.0.1:${p}:5000" "${REGISTRY_IMAGE}" >/dev/null 2>&1; then
        PORT=${p}
        break
    fi
    docker rm -f "${REGISTRY_NAME}" >/dev/null 2>&1 || true
done
if [[ -z "${PORT}" ]]; then
    echo "❌ 找不到可用的 port 啟動 registry"
    exit 1
fi
echo "  registry：localhost:${PORT}"

# ---------- workspace ----------
export HOME=${T}/home
export KDE_PATH=${T}/ws
export CUR_ENV=dev
export ENVIROMENTS_PATH=${KDE_PATH}/environments
export VOLUMES_DIR=namespaces
export ENV_TYPE=kind
# ORAS 容器以 host network 連到只在主機 localhost 上的 registry；localhost 預設走 plain HTTP
export KDE_DATA_REPOSITORY=localhost:${PORT}/kde-data
export KDE_DATA_ORAS_NETWORK=host
P=${ENVIROMENTS_PATH}/dev/namespaces/p1
mkdir -p "${HOME}" "${P}"
echo "KDE_PIPELINE_STAGES=deploy" > "${P}/project.env"
is_project_deployed() { echo "false"; }
is_project_data_tty() { echo "false"; }

# data-a：uid 999、權限 0600 的檔案、子目錄、symlink；data-b：一般檔案
as_root "
    set -e
    mkdir -p '${P}/data-a/sub' '${P}/data-b'
    echo secret > '${P}/data-a/db'
    echo nested > '${P}/data-a/sub/x'
    ln -s db '${P}/data-a/link'
    chown -R 999:999 '${P}/data-a'
    chmod 600 '${P}/data-a/db'
    chmod 750 '${P}/data-a/sub'
    echo b1 > '${P}/data-b/f1'
    touch -h -d @1700000000 '${P}/data-a/db' '${P}/data-a/link' '${P}/data-a/sub/x' '${P}/data-b/f1'
    touch -d @1700000100 '${P}/data-a/sub' '${P}/data-a' '${P}/data-b'
"
ORIG_A=$(fingerprint "${P}/data-a")
ORIG_B=$(fingerprint "${P}/data-b")
check "測試資料：db 屬於 999:999、權限 600" grep -q "^./db 999 999 600 1700000000" <<< "${ORIG_A}"

DATA_INCLUDE=(data-a data-b)
DATA_CODE_DIRS=()

# ---------- 存檔與確定性 ----------
echo "--- 存檔 ---"
create_project_data p1 s1 >/dev/null 2>&1; RC=$?
check "create_project_data s1 成功" test ${RC} -eq 0
check "layout 的檔案屬於主機使用者" test -z "$(find "$(get_project_data_dir p1)" ! -user "$(id -u)" | head -n 1)"
check "暫存目錄已清掉" test -z "$(find "$(get_project_data_dir p1)" -maxdepth 1 -name 'tmp.*')"
BLOBS_S1=$(blob_count)
A1=$(layer_digest s1 data-a)
B1=$(layer_digest s1 data-b)
check "s1 有兩個 volume 的 layer" test -n "${A1}" -a -n "${B1}"

echo "--- 確定性：內容不變時連續存兩次 ---"
sleep 1
create_project_data p1 s2 >/dev/null 2>&1; RC=$?
check "create_project_data s2 成功" test ${RC} -eq 0
check "data-a 的 layer digest 相同" test "$(layer_digest s2 data-a)" == "${A1}"
check "data-b 的 layer digest 相同" test "$(layer_digest s2 data-b)" == "${B1}"
# s2 只會多出自己的 OCI manifest 與 kde-data-manifest 兩個 blob
check "blobs/ 沒有多出重複的 layer（只多 2 個 blob）" test "$(blob_count)" -eq $((BLOBS_S1 + 2))

echo "--- 只改其中一個 volume ---"
as_root "echo b2 > '${P}/data-b/f2'"
create_project_data p1 s3 >/dev/null 2>&1; RC=$?
check "create_project_data s3 成功" test ${RC} -eq 0
check "data-a 的 layer digest 不變" test "$(layer_digest s3 data-a)" == "${A1}"
check "data-b 的 layer digest 改變" test "$(layer_digest s3 data-b)" != "${B1}"
as_root "rm -f '${P}/data-b/f2' && touch -d @1700000100 '${P}/data-b'"

# ---------- 刪除一份存檔 ----------
echo "--- 刪除 s2（與 s1 共用全部 layer）---"
load_project_data_index p1
S2_MANIFEST_BLOB=${DATA_INDEX_MANIFEST[s2]}
S2_DIGEST=${DATA_INDEX_DIGEST[s2]}
delete_project_data p1 s2 >/dev/null 2>&1; RC=$?
check "delete_project_data s2 成功" test ${RC} -eq 0
check "s2 不在 tag 清單中" test "$(get_project_data_tags p1 | paste -sd' ' -)" == "s1 s3"
check "只屬於 s2 的 manifest blob 不見了" test ! -e "${S2_MANIFEST_BLOB}"
check "只屬於 s2 的 OCI manifest 不見了" test ! -e "$(get_project_data_layout p1)/blobs/sha256/${S2_DIGEST#sha256:}"
check "共用的 data-a layer 還在" test -f "$(get_project_data_layout p1)/blobs/sha256/${A1#sha256:}"
check "共用的 data-b layer 還在" test -f "$(get_project_data_layout p1)/blobs/sha256/${B1#sha256:}"

echo "--- 從本機 layout 還原 s1 ---"
mv "${P}/data-a" "${P}/orig-a"
mv "${P}/data-b" "${P}/orig-b"
DATA_REF=s1 DATA_FORCE=false
OUT=$(restore_project_data p1 2>&1); RC=$?
check "restore s1 成功" test ${RC} -eq 0
check "data-a 的內容、uid/gid、權限、mtime 都相同" test "$(fingerprint "${P}/data-a")" == "${ORIG_A}"
check "data-b 的內容、uid/gid、權限、mtime 都相同" test "$(fingerprint "${P}/data-b")" == "${ORIG_B}"
[[ ${RC} -eq 0 ]] || echo "${OUT}" | sed 's/^/    /'

echo "--- 還原後再存一次，layer digest 仍相同 ---"
create_project_data p1 s4 >/dev/null 2>&1
check "data-a 的 layer digest 相同" test "$(layer_digest s4 data-a)" == "${A1}"
check "data-b 的 layer digest 相同" test "$(layer_digest s4 data-b)" == "${B1}"

# ---------- registry ----------
echo "--- 推送 s1 到暫時的 registry ---"
load_project_data_index p1
S1_DIGEST=${DATA_INDEX_DIGEST[s1]}
OUT=$(push_project_data p1 s1 2>&1); RC=$?
check "push 成功" test ${RC} -eq 0
[[ ${RC} -eq 0 ]] || echo "${OUT}" | sed 's/^/    /'
REMOTE_DIGEST=$(run_project_data_oras "${KDE_PATH}" "${KDE_PATH}" registry resolve "${KDE_DATA_REPOSITORY}/dev/p1:s1" 2>/dev/null)
check "registry 上的 manifest digest 與本機相同" test "${REMOTE_DIGEST}" == "${S1_DIGEST}"
check "data.env 引用 registry 上的 digest" test "$(read_project_data_manifest "${P}/data.env" KDE_DATA_REF)" == "${KDE_DATA_REPOSITORY}/dev/p1@${S1_DIGEST}"
DATA_REMOTE=true
check "list --remote 列出 s1" grep -q "^  s1$" <<< "$(list_project_data p1 2>&1)"
DATA_REMOTE=false

echo "--- 刪掉本機 layout 後，從 registry 還原 ---"
rm -rf "$(get_project_data_dir p1)"
as_root "rm -rf '${P}/data-a' '${P}/data-b'"
DATA_REF="" DATA_FORCE=false
OUT=$(restore_project_data p1 2>&1); RC=$?
check "依 data.env 從 registry 還原成功" test ${RC} -eq 0
[[ ${RC} -eq 0 ]] || echo "${OUT}" | sed 's/^/    /'
check "拉回來的存檔放進本機 layout（tag s1，digest 相同）" test "$(load_project_data_index p1 >/dev/null 2>&1; echo "${DATA_INDEX_DIGEST[s1]}")" == "${S1_DIGEST}"
check "data-a 完整還原" test "$(fingerprint "${P}/data-a")" == "${ORIG_A}"
check "data-b 完整還原" test "$(fingerprint "${P}/data-b")" == "${ORIG_B}"

echo "--- 本機已有時不連 registry ---"
docker stop "${REGISTRY_NAME}" >/dev/null 2>&1
as_root "rm -rf '${P}/data-a' '${P}/data-b'"
OUT=$(restore_project_data p1 2>&1); RC=$?
check "registry 停了仍能還原（用本機的副本）" test ${RC} -eq 0
check "data-a 完整還原" test "$(fingerprint "${P}/data-a")" == "${ORIG_A}"

echo "--- 沒有留下容器 ---"
check "沒有殘留的 kde-data- 容器（registry 以外）" test -z "$(docker ps -a --format '{{.Names}}' | grep '^kde-data-' | grep -v "^${REGISTRY_NAME}$")"

echo ""
echo "===== 結果：${PASSED_TESTS}/${TOTAL_TESTS} 通過 ====="
if [[ ${FAILED_TESTS} -gt 0 ]]; then
    exit 1
fi
