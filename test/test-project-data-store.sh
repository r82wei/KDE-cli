#!/bin/bash

# 測試 kde proj data 的本機存放、保留規則與 list
#
# 本機 layout 用假的：read_project_data_layout_raw 換成讀 FAKE_TAGS（<tag> <digest> <建立時間>），
# 每份存檔的 manifest 寫成 layout/blobs 底下的檔案，與真的 layout 位置相同。
# 刪除（oras manifest delete）由假的 docker 從 FAKE_TAGS 移除那一行。
# blob 回收（共用的 layer 不能被刪）依賴真的 ORAS，在 test-project-data-integration.sh 驗證。

echo "===== kde proj data 本機存放測試 ====="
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

export KDE_PATH=${TEST_ROOT}/ws
export CUR_ENV=dev
export ENVIROMENTS_PATH=${KDE_PATH}/environments
export VOLUMES_DIR=namespaces
export ORAS_IMAGE=oras:test
mkdir -p "${ENVIROMENTS_PATH}/dev/namespaces/p1"
LAYOUT=$(get_project_data_layout p1)
DIR=$(get_project_data_dir p1)
FAKE_TAGS=${TEST_ROOT}/tags

# 建立一份假的存檔：$1=tag $2=建立時間
add_fake() {
    local hex
    hex=$(printf '%s' "$1" | sha256sum | cut -c1-64)
    mkdir -p "${LAYOUT}/blobs/sha256"
    printf 'KDE_DATA_FORMAT=1\nKDE_DATA_CREATED_AT=%s\n' "$2" > "${LAYOUT}/blobs/sha256/m${hex:1}"
    echo '{}' > "${LAYOUT}/index.json"
    printf '%s\t%s\t%s\n' "$1" "sha256:${hex}" "m${hex:1}" >> "${FAKE_TAGS}"
}

read_project_data_layout_raw() {
    local tag digest mhex
    [[ -f "${FAKE_TAGS}" ]] || return 0
    while IFS=$'\t' read -r tag digest mhex; do
        printf 'T\t%s\t%s\n' "${tag}" "${digest}"
        printf 'L\t%s\tsha256:%s\t%s\n' "${PROJECT_DATA_MANIFEST_NAME}" "${mhex}" 100
        printf 'L\tdata-0.tar.gz\tsha256:shared\t1048576\n'
    done < "${FAKE_TAGS}"
}

DOCKER_LOG=${TEST_ROOT}/docker.log
docker() {
    echo "$*" >> "${DOCKER_LOG}"
    if [[ "$*" == *" manifest delete "* ]]; then
        local ref=${!#}
        local tag=${ref##*:}
        awk -F'\t' -v t="${tag}" '$1 != t' "${FAKE_TAGS}" > "${FAKE_TAGS}.tmp" && mv "${FAKE_TAGS}.tmp" "${FAKE_TAGS}"
    fi
    return 0
}

STUB_TTY=true
is_project_data_tty() { echo "${STUB_TTY}"; }

reset_fake() {
    rm -rf "${DIR}" "${FAKE_TAGS}"
    : > "${DOCKER_LOG}"
    STUB_TTY=true
    unset KDE_DATA_KEEP
}

# 六份存檔：s1 最舊
add_six() {
    local i
    for i in 1 2 3 4 5 6; do
        add_fake "s${i}" "2026-12-0${i}T10:00:00+08:00"
    done
}

tags() { get_project_data_tags p1 | paste -sd' ' -; }

echo "--- 依建立時間排序 ---"
reset_fake
add_fake "bug-1234" "2026-12-03T10:00:00+08:00"
add_fake "20261201-100000" "2026-12-01T10:00:00+08:00"
add_fake "aaa" "2026-12-05T10:00:00+08:00"
add_fake "zzz" "2026-12-02T10:00:00+08:00"
check "自訂 tag 依建立時間排序，不依字串" test "$(tags)" == "20261201-100000 zzz bug-1234 aaa"
add_fake "tz" "2026-12-03T03:30:00+00:00"   # 等於 +08:00 的 11:30，比 bug-1234 晚
check "不同時區的建立時間換算後再比較" test "$(tags)" == "20261201-100000 zzz bug-1234 tz aaa"
load_project_data_index p1
check "大小是所有 layer 的合計" test "${DATA_INDEX_SIZE[aaa]}" == "1048676"
check "讀到建立時間" test "${DATA_INDEX_CREATED[aaa]}" == "2026-12-05T10:00:00+08:00"

echo "--- 記錄 ---"
reset_fake
add_six
check "預設沒有 kept" test "$(is_project_data_kept p1 s1)" == "false"
mark_project_data_kept p1 s1
mark_project_data_kept p1 s1
check "mark kept" test "$(is_project_data_kept p1 s1)" == "true"
check "重複標記只記一次" test "$(grep -c . "${DIR}/kept")" -eq 1
check "預設沒有 pushed" test "$(is_project_data_pushed p1 s2)" == "false"
mark_project_data_pushed p1 s2 "reg/x@sha256:aaa"
mark_project_data_pushed p1 s2 "reg/y@sha256:aaa"
check "mark pushed" test "$(is_project_data_pushed p1 s2)" == "true"
check "同一個 tag 以最新一筆為準" test "$(get_project_data_pushed_ref p1 s2)" == "reg/y@sha256:aaa"

echo "--- 六份、回答刪除 ---"
reset_fake
add_six
OUT=$(prune_project_data p1 <<< "y")
check "刪掉最舊的一份" test "$(tags)" == "s2 s3 s4 s5 s6"
check "以 oras manifest delete 刪除" grep -q "manifest delete --oci-layout --force ${LAYOUT}:s1" "${DOCKER_LOG}"
check "只詢問一次" test "$(grep -c '刪除這份本機存檔' <<< "${OUT}")" -eq 1

echo "--- 六份、回答保留 ---"
reset_fake
add_six
OUT=$(prune_project_data p1 <<< "n")
check "最舊的被標記為長期保留" test "$(is_project_data_kept p1 s1)" == "true"
check "沒有刪除任何一份" test "$(tags)" == "s1 s2 s3 s4 s5 s6"
check "保留之後不再超過上限，沒有詢問下一份" test "$(grep -c '刪除這份本機存檔' <<< "${OUT}")" -eq 1

echo "--- 上限 4：先保留、再刪除 ---"
reset_fake
add_six
KDE_DATA_KEEP=4
OUT=$(prune_project_data p1 <<< $'n\ny')
check "s1 保留，接著詢問 s2 並刪除" test "$(tags)" == "s1 s3 s4 s5 s6"
check "s1 被標記" test "$(is_project_data_kept p1 s1)" == "true"
check "詢問兩次" test "$(grep -c '刪除這份本機存檔' <<< "${OUT}")" -eq 2
unset KDE_DATA_KEEP

echo "--- 已標記保留的不計數，也不被詢問 ---"
reset_fake
add_six
mark_project_data_kept p1 s1
OUT=$(prune_project_data p1 <<< "y")
check "s1 + 五份未標記 → 不詢問" test -z "${OUT}"
check "一份都沒刪" test "$(tags)" == "s1 s2 s3 s4 s5 s6"
add_fake s7 "2026-12-07T10:00:00+08:00"
OUT=$(prune_project_data p1 <<< "y")
check "第七份 → 詢問的是 s2（略過已標記的 s1）" grep -q "^  s2 " <<< "${OUT}"
check "s1 還在、s2 被刪" test "$(tags)" == "s1 s3 s4 s5 s6 s7"

echo "--- 非互動 ---"
reset_fake
add_six
STUB_TTY=false
OUT=$(prune_project_data p1 < /dev/null)
check "一份都沒刪" test "$(tags)" == "s1 s2 s3 s4 s5 s6"
check "有警告" grep -q "超過上限" <<< "${OUT}"
check "沒有呼叫 manifest delete" bash -c "! grep -q 'manifest delete' '${DOCKER_LOG}'"

echo "--- 已推送的存檔在詢問文字中有標示 ---"
reset_fake
add_six
mark_project_data_pushed p1 s1 "reg/x@sha256:aaa"
OUT=$(prune_project_data p1 <<< "y")
check "標示已推送，可從 registry 取回" grep -q "已推送到 reg/x@sha256:aaa，刪除本機副本後仍可從 registry 取回" <<< "${OUT}"
check "刪除後 pushed 記錄也移除" test "$(is_project_data_pushed p1 s1)" == "false"
reset_fake
add_six
OUT=$(prune_project_data p1 <<< "y")
check "沒推送的標示無法取回" grep -q "沒有推送到 registry，刪除後無法取回" <<< "${OUT}"

echo "--- delete_project_data ---"
reset_fake
add_six
delete_project_data p1 nope >/dev/null 2>&1; RC=$?
check "tag 不存在 → 回傳 1" test ${RC} -eq 1
# 兩個 tag 指向同一個 manifest
printf 's7\t%s\t%s\n' "$(awk -F'\t' '$1=="s6"{print $2"\t"$3}' "${FAKE_TAGS}")" >> "${FAKE_TAGS}"
delete_project_data p1 s6 >/dev/null 2>&1; RC=$?
check "另一個 tag 指向同一個 manifest → 拒絕" test ${RC} -eq 1
check "兩個 tag 都還在" test "$(tags)" == "s1 s2 s3 s4 s5 s6 s7"

echo "--- delete 指令（delete_project_data_command）---"
DATA_YES=false
reset_fake
add_six
OUT=$(delete_project_data_command p1 nope 2>&1); RC=$?
check "tag 不存在 → 回傳 1" test ${RC} -eq 1
check "提示用 list 查看" grep -q "list" <<< "${OUT}"
OUT=$(delete_project_data_command p1 s1 <<< "n"); RC=$?
check "回答 n → 回傳 0" test ${RC} -eq 0
check "回答 n → 沒有刪除" test "$(tags)" == "s1 s2 s3 s4 s5 s6"
check "沒推送的警告無法取回" grep -q "刪除後無法取回" <<< "${OUT}"
OUT=$(delete_project_data_command p1 s1 <<< "y"); RC=$?
check "回答 y → 回傳 0" test ${RC} -eq 0
check "回答 y → 刪除 s1" test "$(tags)" == "s2 s3 s4 s5 s6"
STUB_TTY=false
OUT=$(delete_project_data_command p1 s2 < /dev/null 2>&1); RC=$?
check "非互動沒帶 -y → 回傳 1" test ${RC} -eq 1
check "非互動沒帶 -y → 沒有刪除" test "$(tags)" == "s2 s3 s4 s5 s6"
check "非互動沒帶 -y → 提示要 -y" grep -q -- "-y" <<< "${OUT}"
mark_project_data_kept p1 s2
mark_project_data_pushed p1 s2 "reg/x@$(awk -F'\t' '$1=="s2"{print $2}' "${FAKE_TAGS}")"
printf 'KDE_DATA_REF=reg/x@%s\n' "$(awk -F'\t' '$1=="s2"{print $2}' "${FAKE_TAGS}")" > "${ENVIROMENTS_PATH}/dev/namespaces/p1/data.env"
DATA_YES=true
OUT=$(delete_project_data_command p1 s2 < /dev/null 2>&1); RC=$?
check "非互動帶 -y → 回傳 0" test ${RC} -eq 0
check "非互動帶 -y → 刪除 s2" test "$(tags)" == "s3 s4 s5 s6"
check "提示長期保留" grep -q "長期保留" <<< "${OUT}"
check "提示已推送、可從 registry 取回" grep -q "仍可從 registry 取回" <<< "${OUT}"
check "提示 data.env 引用這份" grep -q "data.env 目前引用" <<< "${OUT}"
check "kept 記錄一併移除" test "$(is_project_data_kept p1 s2)" == "false"
check "pushed 記錄一併移除" test "$(is_project_data_pushed p1 s2)" == "false"
rm -f "${ENVIROMENTS_PATH}/dev/namespaces/p1/data.env"
DATA_YES=false
STUB_TTY=true

echo "--- list（本機）---"
reset_fake
DATA_REMOTE=false
OUT=$(list_project_data p1)
check "沒有存檔 → 印「沒有存檔」" grep -q "沒有存檔" <<< "${OUT}"
add_six
mark_project_data_pushed p1 s2 "reg/x@$(awk -F'\t' '$1=="s2"{print $2}' "${FAKE_TAGS}")"
mark_project_data_kept p1 s1
printf 'KDE_DATA_REF=reg/x@%s\n' "$(awk -F'\t' '$1=="s2"{print $2}' "${FAKE_TAGS}")" > "${ENVIROMENTS_PATH}/dev/namespaces/p1/data.env"
OUT=$(list_project_data p1); RC=$?
check "回傳 0" test ${RC} -eq 0
check "由新到舊" test "$(grep -oE '^  s[0-9]' <<< "${OUT}" | tr -d ' ' | paste -sd' ' -)" == "s6 s5 s4 s3 s2 s1"
check "標示已推送" grep -qE "^  s2 .*已推送" <<< "${OUT}"
check "標示長期保留" grep -qE "^  s1 .*長期保留" <<< "${OUT}"
check "標示 data.env 目前引用的那份" grep -qE "^  s2 .*data.env 目前引用" <<< "${OUT}"
check "其他份沒有標示 data.env" test "$(grep -c 'data.env 目前引用' <<< "${OUT}")" -eq 1
check "顯示建立時間" grep -qE "^  s6 +2026-12-06T10:00:00\+08:00" <<< "${OUT}"
rm -f "${ENVIROMENTS_PATH}/dev/namespaces/p1/data.env"

echo "--- list --remote ---"
DATA_REMOTE=true
KDE_DATA_REPOSITORY=""
list_project_data p1 >/dev/null 2>&1; RC=$?
check "沒有 KDE_DATA_REPOSITORY → 回傳 1" test ${RC} -eq 1
KDE_DATA_REPOSITORY=reg.example.com/kde
docker() {
    echo "$*" >> "${DOCKER_LOG}"
    case "${STUB_REMOTE}" in
        missing) echo "Error: repository not found: NAME_UNKNOWN" >&2; return 1 ;;
        fail) echo "Error: unauthorized" >&2; return 1 ;;
        *) printf 'v1\nv2\n' ;;
    esac
}
STUB_REMOTE=ok; : > "${DOCKER_LOG}"
OUT=$(list_project_data p1); RC=$?
check "列出 registry 上的 tag" test ${RC} -eq 0 -a "$(grep -c '^  v' <<< "${OUT}")" -eq 2
check "用 oras repo tags 查詢 <repository>/<env>/<proj>" grep -q "repo tags reg.example.com/kde/dev/p1" "${DOCKER_LOG}"
STUB_REMOTE=missing
OUT=$(list_project_data p1); RC=$?
check "repository 不存在 → 沒有存檔，回傳 0" test ${RC} -eq 0
check "repository 不存在 → 印「沒有存檔」" grep -q "沒有存檔" <<< "${OUT}"
STUB_REMOTE=fail
list_project_data p1 >/dev/null 2>&1; RC=$?
check "其他錯誤 → 回傳 1" test ${RC} -eq 1
DATA_REMOTE=false

echo ""
echo "===== 結果：${PASSED_TESTS}/${TOTAL_TESTS} 通過 ====="
if [[ ${FAILED_TESTS} -gt 0 ]]; then
    exit 1
fi
