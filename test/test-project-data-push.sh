#!/bin/bash

# 測試 kde proj data push（假的 docker，不連 registry）

echo "===== kde proj data push 測試 ====="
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

export HOME=${TEST_ROOT}/home
export KDE_PATH=${TEST_ROOT}/ws
export CUR_ENV=dev
export ENVIROMENTS_PATH=${KDE_PATH}/environments
export VOLUMES_DIR=namespaces
export ORAS_IMAGE=oras:test
P=${ENVIROMENTS_PATH}/dev/namespaces/p1
mkdir -p "${P}" "${HOME}"
LAYOUT=$(get_project_data_layout p1)

D_OLD=sha256:$(printf 'a%.0s' $(seq 1 64))
D_NEW=sha256:$(printf 'b%.0s' $(seq 1 64))
D_OTHER=sha256:$(printf 'c%.0s' $(seq 1 64))
# 兩份存檔：tag 字串順序與建立時間相反，確認預設推的是「最新建立」的那份
mkdir -p "${LAYOUT}/blobs/sha256"
echo "KDE_DATA_CREATED_AT=2026-12-02T10:00:00+08:00" > "${LAYOUT}/blobs/sha256/m1"
echo "KDE_DATA_CREATED_AT=2026-12-01T10:00:00+08:00" > "${LAYOUT}/blobs/sha256/m2"
read_project_data_layout_raw() {
    printf 'T\taaa-new\t%s\nL\tkde-data-manifest\tsha256:m1\t10\n' "${D_NEW}"
    printf 'T\tzzz-old\t%s\nL\tkde-data-manifest\tsha256:m2\t10\n' "${D_OLD}"
}

DOCKER_LOG=${TEST_ROOT}/docker.log
STUB_FAIL=false
STUB_DIGEST=""
docker() {
    echo "$*" >> "${DOCKER_LOG}"
    if [[ "${STUB_FAIL}" == "true" ]]; then
        echo "Error: unauthorized" >&2
        return 1
    fi
    local src
    for src in "$@"; do :; done
    # 回報與本機相同的 digest（除非測試指定）
    local tag=${src##*:}
    local d=${STUB_DIGEST}
    if [[ -z "${d}" ]]; then
        [[ "${tag}" == "aaa-new" ]] && d=${D_NEW} || d=${D_OLD}
    fi
    echo "Copied [oci-layout] ${LAYOUT}:${tag} => ${src}"
    echo "Digest: ${d}"
}

reset() {
    : > "${DOCKER_LOG}"
    rm -f "${P}/data.env" "$(get_project_data_dir p1)/pushed"
    rm -rf "${HOME}/.docker"
    STUB_FAIL=false
    STUB_DIGEST=""
    KDE_DATA_REPOSITORY=reg.example.com/kde-data
}

echo "--- KDE_DATA_REPOSITORY 未設定 ---"
reset; KDE_DATA_REPOSITORY=""
push_project_data p1 >/dev/null 2>&1; RC=$?
check "回傳 1" test ${RC} -eq 1
check "沒有呼叫 ORAS" test ! -s "${DOCKER_LOG}"

echo "--- tag 不存在 ---"
reset
push_project_data p1 nope >/dev/null 2>&1; RC=$?
check "回傳 1" test ${RC} -eq 1
check "沒有呼叫 ORAS" test ! -s "${DOCKER_LOG}"

echo "--- 不帶 tag ---"
reset
OUT=$(push_project_data p1 2>&1); RC=$?
check "回傳 0" test ${RC} -eq 0
check "推送最新建立的一份（aaa-new）" grep -q "cp --from-oci-layout ${LAYOUT}:aaa-new reg.example.com/kde-data/dev/p1:aaa-new" "${DOCKER_LOG}"
check "data.env 的 KDE_DATA_REF 是 @sha256: 形式" test "$(read_project_data_manifest "${P}/data.env" KDE_DATA_REF)" == "reg.example.com/kde-data/dev/p1@${D_NEW}"
check "data.env 記錄 tag" test "$(read_project_data_manifest "${P}/data.env" KDE_DATA_TAG)" == "aaa-new"
check "data.env 記錄推送時間" test -n "$(read_project_data_manifest "${P}/data.env" KDE_DATA_PUSHED_AT)"
check "pushed 有記錄" test "$(get_project_data_pushed_ref p1 aaa-new)" == "reg.example.com/kde-data/dev/p1@${D_NEW}"
check "提示 commit data.env" grep -q "commit" <<< "${OUT}"

echo "--- 指定 tag ---"
reset
push_project_data p1 zzz-old >/dev/null 2>&1; RC=$?
check "回傳 0" test ${RC} -eq 0
check "推送指定的 tag" grep -q "${LAYOUT}:zzz-old" "${DOCKER_LOG}"

echo "--- ORAS 失敗 ---"
reset; STUB_FAIL=true
push_project_data p1 >/dev/null 2>&1; RC=$?
check "回傳 1" test ${RC} -eq 1
check "不寫 data.env" test ! -f "${P}/data.env"
check "不記錄 pushed" test "$(is_project_data_pushed p1 aaa-new)" == "false"

echo "--- registry 上的 digest 不同 ---"
reset; STUB_DIGEST=${D_OTHER}
push_project_data p1 >/dev/null 2>&1; RC=$?
check "回傳 1" test ${RC} -eq 1
check "不寫 data.env" test ! -f "${P}/data.env"

echo "--- 認證 ---"
reset
push_project_data p1 >/dev/null 2>&1
check "沒有 ~/.docker 時不掛載" bash -c "! grep -qE 'docker/config.json|registry-config' '${DOCKER_LOG}'"
reset
mkdir -p "${HOME}/.docker"
echo '{"auths":{"reg.example.com":{"auth":"eDp5"}}}' > "${HOME}/.docker/config.json"
OUT=$(push_project_data p1 2>&1)
check "有 config.json 時唯讀掛載" grep -q -- "-v ${HOME}/.docker/config.json:/kde-docker/config.json:ro" "${DOCKER_LOG}"
check "以 --registry-config 指定" grep -q -- "--registry-config /kde-docker/config.json" "${DOCKER_LOG}"
check "沒有 credsStore 時不警告" bash -c "! grep -q 'credential helper' <<< '${OUT}'"
check "帳密不出現在指令列" bash -c "! grep -qE -- '(-u|--username|-p|--password) ' '${DOCKER_LOG}'"
reset
mkdir -p "${HOME}/.docker"
echo '{"auths":{},"credsStore":"desktop"}' > "${HOME}/.docker/config.json"
OUT=$(push_project_data p1 2>&1)
check "config 含 credsStore 時印出警告" grep -q "credential helper" <<< "${OUT}"
reset
mkdir -p "${HOME}/.docker"
echo '{"credHelpers":{"gcr.io":"gcloud"}}' > "${HOME}/.docker/config.json"
OUT=$(push_project_data p1 2>&1)
check "config 含 credHelpers 時印出警告" grep -q "credential helper" <<< "${OUT}"
reset
KDE_DATA_ORAS_NETWORK=host
push_project_data p1 >/dev/null 2>&1
check "KDE_DATA_ORAS_NETWORK 指定 network" grep -q -- "--network host" "${DOCKER_LOG}"
unset KDE_DATA_ORAS_NETWORK

echo ""
echo "===== 結果：${PASSED_TESTS}/${TOTAL_TESTS} 通過 ====="
if [[ ${FAILED_TESTS} -gt 0 ]]; then
    exit 1
fi
