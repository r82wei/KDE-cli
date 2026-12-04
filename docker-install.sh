#!/bin/bash

# 透過 docker 安裝 kde：開一個以 root 執行的輔助容器，在裡面跑 local-install.sh，
# 把這份 repo（含未 commit 的修改）裝到主機上。只要能用 docker，就不需要 sudo。
#
# 兩種執行位置，自動判斷：
#
#   主機上：安裝到 KDE_INSTALL_LIB_DIR（預設 /usr/local/lib/kde），並建立
#           KDE_INSTALL_BIN_DIR（預設 /usr/local/bin）底下的 kde symlink。
#
#   kde code-server 容器內：安裝到「code-server 掛進來的那個主機 kde 目錄」，主機與
#           本容器的 kde 同時更新。code-server 掛了 docker.sock（DooD），輔助容器其實
#           跑在主機上；local-install.sh 只清內容、不換目錄 inode，所以 code-server
#           那個唯讀 bind mount 會即時看到新版本，不必重啟。
#           主機路徑一律以 `docker inspect` 查本容器的掛載得出，不假設容器內外路徑
#           相同，因此 repo 以 src:dst 形式掛載也能運作。
#
# 用法：bash docker-install.sh
#
# 可覆寫的環境變數：
#   KDE_INSTALL_LIB_DIR / KDE_INSTALL_BIN_DIR
#                          主機模式的安裝路徑（與 local-install.sh 同名同義）
#   KDE_DOCKER_INSTALL_IMAGE
#                          輔助容器使用的映像。預設：容器內沿用本 code-server 容器的
#                          映像（本機必定已存在）；主機上用 debian:stable-slim
#   KDE_DOCKER_INSTALL_DOCKERENV
#                          判斷「在容器內」的標記檔（預設 /.dockerenv；供測試覆寫）

set -eo pipefail

KDE_LIB_IN_CONTAINER="/usr/local/lib/kde"
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if ! docker info >/dev/null 2>&1; then
    echo "❌ 無法連線 docker（docker 未安裝、未啟動，或沒有 docker.sock 權限）" >&2
    exit 1
fi

# 把容器內路徑換算成主機路徑：取最長前綴相符的掛載（MOUNTS 每行 dst<TAB>src）
to_host_path() {
    local path="$1" best_dst="" best_src="" dst src
    while IFS=$'\t' read -r dst src; do
        [[ -z "${dst}" ]] && continue
        if [[ "${path}" == "${dst}" || "${path}" == "${dst}/"* ]]; then
            if [[ ${#dst} -gt ${#best_dst} ]]; then
                best_dst="${dst}"; best_src="${src}"
            fi
        fi
    done <<< "${MOUNTS}"
    [[ -z "${best_dst}" ]] && return 1
    echo "${best_src}${path#"${best_dst}"}"
}

# 權限：輔助容器以 root 安裝，檔案擁有者是 root，與 sudo bash local-install.sh 相同。
# cp -r 會保留來源的權限位元，repo 裡若有 600 之類的檔案，裝完就只有 root 讀得到；
# 因此安裝後一律 chmod -R a+rX，確保一般使用者（與掛載它的容器）都能讀取與執行。
#
# 輔助容器內的掛載一律「主機路徑 → 同一路徑」：local-install.sh 建的 symlink 指向
# ${LIB_DIR}/kde.sh，路徑必須在主機上也成立。
if [[ -f "${KDE_DOCKER_INSTALL_DOCKERENV:-/.dockerenv}" ]]; then
    MODE="container"

    # 未指定 --hostname 時，容器的 hostname 就是它的短 container ID
    SELF="$(hostname)"
    if ! MOUNTS="$(docker inspect -f '{{range .Mounts}}{{.Destination}}{{"\t"}}{{.Source}}{{"\n"}}{{end}}' "${SELF}" 2>/dev/null)"; then
        echo "❌ 找不到本容器（docker inspect ${SELF} 失敗）" >&2
        echo "   這支腳本在容器內只支援 kde code-server 容器" >&2
        exit 1
    fi

    HOST_LIB="$(to_host_path "${KDE_LIB_IN_CONTAINER}")" || {
        echo "❌ ${KDE_LIB_IN_CONTAINER} 不是從主機掛進來的" >&2
        echo "   這個容器用的是映像內建的 kde，主機安裝更新不會反映到這裡" >&2
        exit 1
    }
    HOST_REPO="$(to_host_path "${REPO_DIR}")" || {
        echo "❌ repo 目錄 ${REPO_DIR} 不在任何主機掛載底下，主機上的 docker 讀不到它" >&2
        exit 1
    }

    # code-server 是用 repo 裡的 ./kde.sh 啟動的：掛進來的就是 repo 本身，修改已即時生效
    if [[ "${HOST_LIB}" == "${HOST_REPO}" ]]; then
        echo "ℹ️  ${KDE_LIB_IN_CONTAINER} 掛的就是這份 repo（${HOST_REPO}），修改已即時生效，不需要安裝"
        exit 0
    fi

    IMAGE="${KDE_DOCKER_INSTALL_IMAGE:-$(docker inspect -f '{{.Config.Image}}' "${SELF}")}"
    # 主機的 kde symlink 位置無從得知（且早已存在），BIN_DIR 指到輔助容器內的暫存路徑
    BIN_ARGS=(-e KDE_INSTALL_BIN_DIR=/tmp/bin)
    VIEW_LIB="${KDE_LIB_IN_CONTAINER}"
else
    MODE="host"
    HOST_REPO="${REPO_DIR}"
    HOST_LIB="${KDE_INSTALL_LIB_DIR:-/usr/local/lib/kde}"
    HOST_BIN="${KDE_INSTALL_BIN_DIR:-/usr/local/bin}"
    for p in "${HOST_LIB}" "${HOST_BIN}"; do
        if [[ "${p}" != /* ]]; then
            echo "❌ 安裝路徑必須是絕對路徑：${p}" >&2
            exit 1
        fi
    done
    IMAGE="${KDE_DOCKER_INSTALL_IMAGE:-debian:stable-slim}"
    BIN_ARGS=(-v "${HOST_BIN}:${HOST_BIN}" -e "KDE_INSTALL_BIN_DIR=${HOST_BIN}")
    VIEW_LIB="${HOST_LIB}"
fi

echo "執行位置        : $([[ "${MODE}" == "host" ]] && echo 主機 || echo code-server 容器內)"
echo "來源 repo（主機）: ${HOST_REPO}"
echo "安裝目標（主機）: ${HOST_LIB}"
[[ "${MODE}" == "host" ]] && echo "kde 指令（主機）: ${HOST_BIN}/kde"
echo "輔助容器映像    : ${IMAGE}"
echo "⚠️  安裝期間 kde 會短暫不完整，完成前請勿執行 kde"

docker run --rm \
    -u 0 \
    --entrypoint bash \
    -v "${HOST_REPO}:/src:ro" \
    -v "${HOST_LIB}:${HOST_LIB}" \
    -e "KDE_INSTALL_LIB_DIR=${HOST_LIB}" \
    "${BIN_ARGS[@]}" \
    -w /src \
    "${IMAGE}" \
    -c 'bash local-install.sh && chmod -R a+rX "${KDE_INSTALL_LIB_DIR}"'

VERSION="$(grep -m1 '^export KDE_VERSION=' "${VIEW_LIB}/kde.sh" 2>/dev/null | cut -d= -f2)" || true
if [[ "${MODE}" == "host" ]]; then
    echo "✓ 已更新主機的 kde（${VERSION:-版本未知}）"
else
    echo "✓ 已更新主機與本容器的 kde（${VERSION:-版本未知}）"
fi
