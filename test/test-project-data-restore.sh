#!/bin/bash

# 測試 kde proj data restore
#
# 本機 layout 用假的（同 test-project-data-store.sh）；docker 換成假的：
#   解包容器 → 在主機上建立 <volume>/restored，並記錄參數
#   oras cp（從 registry 拉）→ 在假的 layout 加上一份存檔
#   oras resolve → 回傳 STUB_REMOTE_DIGEST

echo "===== kde proj data restore 測試 ====="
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

show_on_failure() {
    if [[ ${FAILED_TESTS} -gt $1 ]]; then
        echo "    --- 輸出 ---"
        echo "${OUTPUT}" | sed 's/^/    /'
    fi
}

GIT_ID=(-c user.name=test -c user.email=test@example.com)
export HOME=${TEST_ROOT}/home
export KDE_PATH=${TEST_ROOT}/ws
export CUR_ENV=dev
export ENVIROMENTS_PATH=${KDE_PATH}/environments
export VOLUMES_DIR=namespaces
export ENV_TYPE=kind
export ORAS_IMAGE=oras:test
export KDE_DATA_TAR_IMAGE=tar:test
P=${ENVIROMENTS_PATH}/dev/namespaces/p1
mkdir -p "${P}" "${HOME}"
echo "KDE_PIPELINE_STAGES=deploy" > "${P}/project.env"
git init -q "${KDE_PATH}"
git -C "${KDE_PATH}" add -A
git -C "${KDE_PATH}" "${GIT_ID[@]}" commit -qm init
WS_HEAD=$(git -C "${KDE_PATH}" rev-parse HEAD)
git init -q "${P}/app"
echo v1 > "${P}/app/x"
git -C "${P}/app" add -A
git -C "${P}/app" "${GIT_ID[@]}" commit -qm v1
APP_HEAD=$(git -C "${P}/app" rev-parse HEAD)

LAYOUT=$(get_project_data_layout p1)
FAKE_TAGS=${TEST_ROOT}/tags
DOCKER_LOG=${TEST_ROOT}/docker.log
D1=sha256:$(printf '1%.0s' $(seq 1 64))
D2=sha256:$(printf '2%.0s' $(seq 1 64))

# 建立一份假的存檔：$1=tag $2=digest $3=PVCS $4..=額外的 manifest 行
add_fake() {
    local tag=$1 digest=$2 pvcs=$3 hex vol
    shift 3
    hex=$(printf '%s' "${tag}" | sha256sum | cut -c1-64)
    mkdir -p "${LAYOUT}/blobs/sha256"
    {
        echo "KDE_DATA_FORMAT=1"
        echo "KDE_DATA_ENV=dev"
        echo "KDE_DATA_PROJECT=p1"
        echo "KDE_DATA_CREATED_AT=2026-12-01T10:00:00+08:00"
        echo "KDE_DATA_WORKSPACE_COMMIT=${WS_HEAD}"
        echo "KDE_DATA_CODE_REPOS=app"
        echo "KDE_DATA_CODE_COMMIT=${APP_HEAD}"
        echo "KDE_DATA_PVCS=${pvcs}"
        printf '%s\n' "$@"
    } | awk -F= '!seen[$1]++' > "${LAYOUT}/blobs/sha256/m${hex:1}"
    # 額外的行要覆蓋預設值：放前面讓 awk 保留
    if [[ $# -gt 0 ]]; then
        { printf '%s\n' "$@"; cat "${LAYOUT}/blobs/sha256/m${hex:1}"; } | awk -F= '!seen[$1]++' > "${LAYOUT}/m.tmp"
        mv "${LAYOUT}/m.tmp" "${LAYOUT}/blobs/sha256/m${hex:1}"
    fi
    printf '%s\t%s\tm%s\t%s\n' "${tag}" "${digest}" "${hex:1}" "${pvcs}" >> "${FAKE_TAGS}"
    local IFS=','
    for vol in ${pvcs}; do
        echo "tgz" > "${LAYOUT}/blobs/sha256/v-${tag}-${vol//\//_}"
    done
    echo '{}' > "${LAYOUT}/index.json"
}

read_project_data_layout_raw() {
    local tag digest mhex pvcs vol
    [[ -f "${FAKE_TAGS}" ]] || return 0
    while IFS=$'\t' read -r tag digest mhex pvcs; do
        printf 'T\t%s\t%s\n' "${tag}" "${digest}"
        printf 'L\t%s\tsha256:%s\t10\n' "${PROJECT_DATA_MANIFEST_NAME}" "${mhex}"
        local IFS=','
        for vol in ${pvcs}; do
            printf 'L\t%s.tar.gz\tsha256:v-%s-%s\t10\n' "${vol}" "${tag}" "${vol//\//_}"
        done
    done < "${FAKE_TAGS}"
}

STUB_REMOTE_DIGEST=${D2}
docker() {
    echo "$*" >> "${DOCKER_LOG}"
    local args=("$@")
    if [[ " $* " == *" tar:test "* ]]; then
        # 解包：最後三個參數是 volume、blob、專案目錄
        mkdir -p "${args[-1]}/${args[-3]}"
        echo restored > "${args[-1]}/${args[-3]}/restored"
        return 0
    fi
    if [[ " $* " == *" oras:test cp "* ]]; then
        # 從 registry 拉：最後一個參數是 <layout>:<tag>
        local dst=${args[-1]}
        add_fake "${dst##*:}" "${STUB_REMOTE_DIGEST}" "data-0"
        return 0
    fi
    if [[ " $* " == *" oras:test resolve "* ]]; then
        echo "${STUB_REMOTE_DIGEST}"
        return 0
    fi
    return 0
}

STUB_DEPLOYED=false
is_project_deployed() { echo "${STUB_DEPLOYED}"; }

reset() {
    rm -rf "$(get_project_data_dir p1)" "${FAKE_TAGS}" "${P}/data.env" "${P}"/data-* "${P}"/*.bak-*
    : > "${DOCKER_LOG}"
    STUB_DEPLOYED=false
    STUB_REMOTE_DIGEST=${D2}
    DATA_REF=""
    DATA_FORCE=false
}

RC=0
run_restore() {
    RC=0
    OUTPUT=$(restore_project_data p1 2>&1) || RC=$?
}

unpacked() { grep -c " tar:test " "${DOCKER_LOG}"; }
pulled() { grep -c " oras:test cp " "${DOCKER_LOG}"; }

echo "--- 沒有 data.env 也沒給參數 ---"
reset
run_restore
check "回傳 1" test ${RC} -eq 1
check "說明沒有 KDE_DATA_REF" grep -q "KDE_DATA_REF" <<< "${OUTPUT}"

echo "--- 專案已部署 ---"
reset; add_fake t1 "${D1}" data-0; STUB_DEPLOYED=true; DATA_REF=t1; DATA_FORCE=true
run_restore
check "即使帶 -f 也回傳 1" test ${RC} -eq 1
check "沒有呼叫 ORAS 或解包" test ! -s "${DOCKER_LOG}"
check "提示先 undeploy" grep -q "kde proj undeploy p1" <<< "${OUTPUT}"

echo "--- data.env 的 digest 本機已有 ---"
reset; add_fake t1 "${D1}" data-0
printf 'KDE_DATA_REF=reg.example.com/kde/dev/p1@%s\nKDE_DATA_TAG=t1\n' "${D1}" > "${P}/data.env"
F=${FAILED_TESTS}
run_restore
check "回傳 0" test ${RC} -eq 0
check "不連 registry" test "$(pulled)" -eq 0
check "解包 data-0" test -f "${P}/data-0/restored"
check "提示下一步 deploy" grep -q "kde proj deploy p1" <<< "${OUTPUT}"
show_on_failure ${F}

echo "--- 本機沒有，從 registry 拉 ---"
reset; add_fake t1 "${D1}" data-0
printf 'KDE_DATA_REF=reg.example.com/kde/dev/p1@%s\nKDE_DATA_TAG=t2\n' "${D2}" > "${P}/data.env"
F=${FAILED_TESTS}
run_restore
check "回傳 0" test ${RC} -eq 0
check "從 registry 以 digest 拉取" grep -q "cp reg.example.com/kde/dev/p1@${D2} --to-oci-layout ${LAYOUT}:t2" "${DOCKER_LOG}"
check "之後本機 layout 有這份（tag 沿用 KDE_DATA_TAG）" grep -q "^t2	${D2}" "${FAKE_TAGS}"
show_on_failure ${F}

echo "--- 拉到的 digest 與要求的不同 ---"
reset
printf 'KDE_DATA_REF=reg.example.com/kde/dev/p1@%s\nKDE_DATA_TAG=t2\n' "${D2}" > "${P}/data.env"
STUB_REMOTE_DIGEST=${D1}
run_restore
check "回傳 1" test ${RC} -eq 1
check "沒有解包" test "$(unpacked)" -eq 0

echo "--- registry reference（repo:tag）---"
reset; add_fake t1 "${D1}" data-0; DATA_REF="reg.example.com/kde/dev/p1:t1"; STUB_REMOTE_DIGEST=${D1}
run_restore
check "先 resolve 出 digest，本機已有就不拉" test ${RC} -eq 0 -a "$(pulled)" -eq 0
reset; DATA_REF="reg.example.com/kde/dev/p1:v9"; STUB_REMOTE_DIGEST=${D2}
run_restore
check "本機沒有 → 以 digest 拉取，tag 沿用 v9" grep -q "cp reg.example.com/kde/dev/p1@${D2} --to-oci-layout ${LAYOUT}:v9" "${DOCKER_LOG}"
reset; DATA_REF="reg.example.com/kde/dev/p1"
run_restore
check "沒有 tag 也沒有 digest → 回傳 1" test ${RC} -eq 1

echo "--- 本機 tag ---"
reset; add_fake t1 "${D1}" data-0; DATA_REF=nope
run_restore
check "不存在 → 回傳 1" test ${RC} -eq 1
check "沒有解包" test "$(unpacked)" -eq 0

echo "--- manifest 檢查 ---"
reset; add_fake t1 "${D1}" data-0 "KDE_DATA_PROJECT=other"; DATA_REF=t1
run_restore
check "project 不符 → 回傳 1" test ${RC} -eq 1
check "project 不符 → 沒有解包" test "$(unpacked)" -eq 0
reset; add_fake t1 "${D1}" data-0 "KDE_DATA_FORMAT=2"; DATA_REF=t1
run_restore
check "格式不是 1 → 回傳 1" test ${RC} -eq 1
reset; add_fake t1 "${D1}" data-0 "KDE_DATA_ENV=staging" "KDE_DATA_WORKSPACE_COMMIT=$(printf 'f%.0s' $(seq 1 40))" "KDE_DATA_CODE_COMMIT=$(printf 'e%.0s' $(seq 1 40))"; DATA_REF=t1
F=${FAILED_TESTS}
run_restore
check "commit 不符 → 流程繼續" test ${RC} -eq 0 -a -f "${P}/data-0/restored"
check "警告環境不同" grep -q "來自環境 staging" <<< "${OUTPUT}"
check "警告 workspace commit 不同，印出兩個 commit" grep -q "目前：  ${WS_HEAD}" <<< "${OUTPUT}"
check "警告 code commit 不同，提示 checkout" grep -q "git -C ${P}/app checkout eeee" <<< "${OUTPUT}"
show_on_failure ${F}

echo "--- volume 名稱 ---"
reset; add_fake t1 "${D1}" "../x"; DATA_REF=t1
run_restore
check "../x → 回傳 1" test ${RC} -eq 1
check "../x → 沒有解包" test "$(unpacked)" -eq 0
reset; add_fake t1 "${D1}" "a/b"; DATA_REF=t1
run_restore
check "a/b → 回傳 1" test ${RC} -eq 1
reset; add_fake t1 "${D1}" "data-0,.."; DATA_REF=t1
run_restore
check ".. → 回傳 1，第一個也沒有解包" test ${RC} -eq 1 -a "$(unpacked)" -eq 0

echo "--- 目標目錄非空 ---"
reset; add_fake t1 "${D1}" "data-0,data-1"; DATA_REF=t1
mkdir -p "${P}/data-0" "${P}/data-1"
echo old > "${P}/data-1/old"
run_restore
check "沒帶 -f → 回傳 1" test ${RC} -eq 1
check "列出非空的目錄" grep -q "${P}/data-1" <<< "${OUTPUT}"
check "兩個都沒被動到" test ! -e "${P}/data-0/restored" -a ! -e "${P}/data-1/restored" -a -f "${P}/data-1/old"
check "沒有解包" test "$(unpacked)" -eq 0
DATA_FORCE=true
run_restore
check "帶 -f → 回傳 0" test ${RC} -eq 0
BAK=$(ls -d "${P}"/data-1.bak-* 2>/dev/null)
check "舊目錄改名為 .bak-*，內容仍在" test -n "${BAK}" -a -f "${BAK}/old"
check "空的 data-0 直接解包，沒有改名" test -f "${P}/data-0/restored" -a -z "$(ls -d "${P}"/data-0.bak-* 2>/dev/null)"
check "data-1 解包" test -f "${P}/data-1/restored"

echo "--- 解包容器 ---"
check "以 --user 0:0 執行" grep -q -- "--user 0:0 .*tar:test" "${DOCKER_LOG}"
check "參數含 --numeric-owner -xpzf" grep -q -- "--numeric-owner -xpzf" "${DOCKER_LOG}"
check "不連網路" grep -q -- "--network none .*tar:test" "${DOCKER_LOG}"

echo "--- 專案沒有 project.env ---"
reset; add_fake t1 "${D1}" data-0; DATA_REF=t1
mv "${P}/project.env" "${P}/project.env.bak"
run_restore
check "回傳 1" test ${RC} -eq 1
mv "${P}/project.env.bak" "${P}/project.env"

echo ""
echo "===== 結果：${PASSED_TESTS}/${TOTAL_TESTS} 通過 ====="
if [[ ${FAILED_TESTS} -gt 0 ]]; then
    exit 1
fi
