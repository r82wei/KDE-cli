#!/bin/bash

# kde proj data：把專案的 data（PVC 目錄）存成本機的 OCI layout，可選擇推到 registry，
# 並能在同一台或另一台 VM 的同一個 workspace 還原。
# 設計與理由見 docs/adr/0001-project-data-oci-artifact.md。
#
# 注意：本檔會被 scripts/project/command.sh source，而該檔又被 kde.sh source，
# kde.sh 開了 set -eo pipefail，因此所有可能回傳非零的呼叫都必須用 `|| rc=$?`
# 或包在 if 條件中承接，不可裸呼叫。

# 存檔內描述檔的名稱。不以 . 開頭，理由同 openclaw.sh 的 OPENCLAW_BACKUP_MANIFEST_NAME：
# 隱藏起來只會讓使用者用 ls 看不到。
PROJECT_DATA_MANIFEST_NAME=kde-data-manifest

# 本機保留的份數（不含標記為長期保留的），可用 KDE_DATA_KEEP 覆寫
PROJECT_DATA_KEEP_DEFAULT=5

# OCI artifact 的類型與各 layer 的 media type
PROJECT_DATA_ARTIFACT_TYPE=application/vnd.kde.data.v1
PROJECT_DATA_MANIFEST_MEDIA_TYPE=application/vnd.kde.data.manifest.v1
PROJECT_DATA_LAYER_MEDIA_TYPE=application/vnd.oci.image.layer.v1.tar+gzip

# 打包／解包／ORAS 容器的名稱前綴（容器以 --rm 執行，結束即消失）
PROJECT_DATA_CONTAINER_PREFIX=kde-data

# ---------------------------------------------------------------------------
# 參數
# ---------------------------------------------------------------------------

show_project_data_help() {
    echo "usage: kde proj data <project_name> <action> [option]"
    echo ""
    echo "保存與還原專案的 data（PVC 目錄）。只支援 kind / k3d 環境。"
    echo "data 以叢集上的 PVC 清單為準；PVC 對應的目錄本身是 git repo 時當成 code，不保存。"
    echo ""
    echo "action:"
    echo "  save    [-t|--tag <tag>] [-y|--yes] [--push]"
    echo "                      存檔到本機 .kde-data/<env>/<project>/。會依原本的狀態停止服務"
    echo "                      （或先啟動環境並部署），存完回到原本的狀態"
    echo "  push    [<tag>]     把本機的一份存檔推到 KDE_DATA_REPOSITORY（預設最新一份），並寫入 data.env"
    echo "  restore [<tag>|<ref>] [-f|--force]"
    echo "                      還原存檔（專案必須沒在跑）。不帶參數時讀 data.env 的 KDE_DATA_REF；"
    echo "                      不含 / 的是本機 tag，含 / 的是 registry reference"
    echo "  list    [--remote]  列出本機的存檔；--remote 改列 registry 上的 tag"
    echo ""
    echo "option:"
    echo "  -t, --tag <tag>     save 的 tag（預設為時間戳 YYYYMMDD-HHMMSS）"
    echo "  -y, --yes           save 時不詢問，直接停止服務，或直接啟動環境並部署"
    echo "      --push          save 完直接推送，不詢問"
    echo "  -f, --force         restore 時目標目錄非空也繼續（舊目錄改名為 <dir>.bak-<時間戳>，不刪除）"
    echo "      --remote        list 時列出 registry 上的 tag"
    echo "  -h, --help          顯示此說明"
    echo ""
    echo "設定（kde.env 或 project.env）："
    echo "  KDE_DATA_REPOSITORY  registry 位置，例如 registry.example.com/kde-data（push、從 registry 還原、list --remote 需要）"
    echo "  KDE_DATA_EXCLUDE     不保存的 PVC 名稱，逗號分隔"
    echo "  KDE_DATA_KEEP        本機保留的份數（預設 ${PROJECT_DATA_KEEP_DEFAULT}）"
}

# tag 的規則同 OCI distribution spec
is_valid_data_tag() {
    if [[ "$1" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}$ ]]; then
        echo "true"
    else
        echo "false"
    fi
}

# 解析 kde proj data <project> 之後的參數（action 與旗標），結果回填到 DATA_* 全域變數。
# 回傳 0=成功、1=參數錯誤、2=已顯示說明應結束
#
# 旗標不跨 action 通用：每個旗標只對一個 action 有意義，用錯 action 一律報錯，
# 不靜默吃掉（例如 restore --push 很可能是使用者搞錯了指令）。
parse_project_data_args() {
    DATA_ACTION=""
    DATA_TAG=""
    DATA_REF=""
    DATA_YES=false
    DATA_PUSH=false
    DATA_FORCE=false
    DATA_REMOTE=false

    if [[ $# -eq 0 ]]; then
        show_project_data_help
        return 2
    fi

    case "$1" in
        -h|--help)
            show_project_data_help
            return 2
            ;;
        save|push|restore|list)
            DATA_ACTION="$1"
            shift
            ;;
        *)
            echo "❌ 未知的 action：$1" >&2
            show_project_data_help >&2
            return 1
            ;;
    esac

    local positional_set=false
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help)
                show_project_data_help
                return 2
                ;;
            -t|--tag)
                if [[ "${DATA_ACTION}" != "save" ]]; then
                    echo "❌ $1 只能用在 save" >&2
                    return 1
                fi
                if [[ $# -lt 2 || -z "$2" ]]; then
                    echo "❌ $1 需要一個 tag" >&2
                    return 1
                fi
                if [[ $(is_valid_data_tag "$2") != "true" ]]; then
                    echo "❌ 無效的 tag：$2（只能用英數字、.、_、-，不能以 . 或 - 開頭，最長 128 字元）" >&2
                    return 1
                fi
                DATA_TAG="$2"
                shift 2
                ;;
            -y|--yes)
                if [[ "${DATA_ACTION}" != "save" ]]; then
                    echo "❌ $1 只能用在 save" >&2
                    return 1
                fi
                DATA_YES=true
                shift
                ;;
            --push)
                if [[ "${DATA_ACTION}" != "save" ]]; then
                    echo "❌ $1 只能用在 save" >&2
                    return 1
                fi
                DATA_PUSH=true
                shift
                ;;
            -f|--force)
                if [[ "${DATA_ACTION}" != "restore" ]]; then
                    echo "❌ $1 只能用在 restore" >&2
                    return 1
                fi
                DATA_FORCE=true
                shift
                ;;
            --remote)
                if [[ "${DATA_ACTION}" != "list" ]]; then
                    echo "❌ $1 只能用在 list" >&2
                    return 1
                fi
                DATA_REMOTE=true
                shift
                ;;
            -*)
                echo "❌ 未知的選項：$1" >&2
                show_project_data_help >&2
                return 1
                ;;
            *)
                # 位置參數：push 的 tag、restore 的 tag 或 reference，各只收一個
                if [[ "${positional_set}" == "true" ]]; then
                    echo "❌ 多餘的參數：$1" >&2
                    return 1
                fi
                case "${DATA_ACTION}" in
                    push)
                        if [[ $(is_valid_data_tag "$1") != "true" ]]; then
                            echo "❌ 無效的 tag：$1" >&2
                            return 1
                        fi
                        DATA_TAG="$1"
                        ;;
                    restore)
                        DATA_REF="$1"
                        ;;
                    *)
                        echo "❌ ${DATA_ACTION} 不接受參數：$1" >&2
                        return 1
                        ;;
                esac
                positional_set=true
                shift
                ;;
        esac
    done

    return 0
}

# ---------------------------------------------------------------------------
# 前置檢查與路徑
# ---------------------------------------------------------------------------

# 只支援 kind / k3d：PVC 目錄要在 workspace 的專案目錄底下才帶得走
exit_if_project_data_unsupported() {
    if [[ "${ENV_TYPE}" == "kind" || "${ENV_TYPE}" == "k3d" ]]; then
        return 0
    fi
    echo "❌ kde proj data 只支援 kind 與 k3d 環境（目前環境 ${CUR_ENV} 的 ENV_TYPE=${ENV_TYPE:-未設定}）" >&2
    echo "   外部 K8s 的 PVC 不在 workspace 的專案目錄裡，kde 沒辦法打包它們" >&2
    return 1
}

# 本機存放位置：.kde-data/<env>/<proj>
get_project_data_dir() {
    echo "${KDE_PATH}/.kde-data/${CUR_ENV}/$1"
}

# 本機的 OCI layout（所有存檔共用一個，沒有變動的 PVC layer 只存一份）
get_project_data_layout() {
    echo "$(get_project_data_dir "$1")/layout"
}

# registry 上的 repository：${KDE_DATA_REPOSITORY}/<env>/<proj>
get_project_data_repository() {
    local base=${KDE_DATA_REPOSITORY%/}
    while [[ "${base}" == */ ]]; do
        base=${base%/}
    done
    if [[ -z "${base}" ]]; then
        echo "❌ 沒有設定 KDE_DATA_REPOSITORY，不知道要推到哪個 registry" >&2
        echo "   請在 kde.env（整個 workspace 共用）或專案的 project.env 加上，例如：" >&2
        echo "   KDE_DATA_REPOSITORY=registry.example.com/kde-data" >&2
        return 1
    fi
    echo "${base}/${CUR_ENV}/$1"
}

# workspace 是 git repo 時，.kde-data/ 必須被 ignore。
# 存檔可能含客戶資料，被 commit 就會跟著 workspace 散布給所有能 clone 的人。
exit_if_project_data_not_ignored() {
    if [[ "$(git -C "${KDE_PATH}" rev-parse --is-inside-work-tree 2>/dev/null)" != "true" ]]; then
        return 0
    fi
    if git -C "${KDE_PATH}" check-ignore -q .kde-data 2>/dev/null; then
        return 0
    fi
    echo "❌ workspace 的 .gitignore 沒有排除 .kde-data/" >&2
    echo "   存檔放在 .kde-data/，內容是 PVC 的資料（可能含客戶資料），" >&2
    echo "   沒有排除就可能被 commit 進團隊共用的 workspace repo。" >&2
    echo "   請在 ${KDE_PATH}/.gitignore 加上這一行後再執行：" >&2
    echo "" >&2
    echo "   /.kde-data" >&2
    return 1
}
