#!/bin/bash

# kde reset：把環境目錄還原成 workspace 目前 commit 的樣子（docs/adr/0003-reset-restore-to-committed-state.md）
#
# 注意：本檔是被 kde.sh source 進去的，而 kde.sh 開了 set -e。

source ${KDE_SCRIPTS_PATH}/utils/reset.sh

show_help() {
    echo "usage:"
    echo "  kde reset [env_name] [-y] [--untracked] [--modified]"
    echo ""
    echo "把 environments/<env_name>/ 還原成 workspace 目前 commit 的樣子（等同剛 clone 下來的狀態）。"
    echo "workspace 必須是 git repo；外部 K8s 環境（ENV_TYPE=k8s）不支援。環境在執行中會先停止。"
    echo ""
    echo "與 commit 不同的東西分三類："
    echo "  1. 被 ignore 的狀態（kubeconfig、pki、.env、PVC 資料、專案的 code repo）  刪除（這就是 reset 本身）"
    echo "  2. 還沒 git add 的檔案                                                    詢問是否刪除"
    echo "  3. 已追蹤但被修改、刪除或已 git add 未 commit 的檔案                      詢問是否還原成 commit 的版本"
    echo ""
    echo "option:"
    echo "  -y, --yes      不詢問，直接刪除第一類；第二、三類保留（除非另外帶下面兩個旗標）"
    echo "  --untracked    第二類直接刪除，不詢問"
    echo "  --modified     第三類直接還原，不詢問"
    echo ""
    echo "stdin 不是終端時（腳本、CI、AI agent）必須帶 -y，否則拒絕執行，不會等待輸入。"
}

RESET_OPT_YES=false
RESET_OPT_UNTRACKED=false
RESET_OPT_MODIFIED=false
RESET_ENV=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help)
            show_help
            exit 0
            ;;
        -y|--yes)
            RESET_OPT_YES=true
            ;;
        --untracked)
            RESET_OPT_UNTRACKED=true
            ;;
        --modified)
            RESET_OPT_MODIFIED=true
            ;;
        -*)
            echo "❌ 未知的選項：$1" >&2
            show_help
            exit 1
            ;;
        *)
            if [[ -n "${RESET_ENV}" ]]; then
                echo "❌ 只能指定一個環境：${RESET_ENV}、$1" >&2
                exit 1
            fi
            RESET_ENV=$1
            ;;
    esac
    shift
done
RESET_ENV=${RESET_ENV:-${CUR_ENV}}

if [[ -z "${RESET_ENV}" || $(is_env_exist ${RESET_ENV}) == "false" ]]; then
    echo "環境 ${RESET_ENV} 不存在"
    exit 1
fi

RESET_ENV_DIR=${ENVIROMENTS_PATH}/${RESET_ENV}

# 外部 K8s（ADR-0003 決策 11、GAP-14）：還原會刪掉使用者提供的 kubeconfig，而且叢集不在本機
load_enviroment_env ${RESET_ENV}
if [[ "${ENV_TYPE}" == "k8s" ]]; then
    echo "❌ 外部 K8s 環境（${RESET_ENV}）不支援 kde reset" >&2
    echo "   叢集不在本機，reset 沒有意義；而且還原會刪掉你提供的 kubeconfig" >&2
    exit 1
fi

# workspace 必須是 git repo（決策 2），reset 以 commit 為準，沒有替代做法
if ! command -v git >/dev/null 2>&1; then
    echo "❌ kde reset 需要 git，請先安裝 git" >&2
    exit 1
fi
if [[ $(is_git_work_tree "${KDE_PATH}") == "false" ]]; then
    echo "❌ workspace 不是 git repo：${KDE_PATH}" >&2
    echo "   kde reset 會把環境還原成 commit 的樣子，需要 workspace 是 git repo。" >&2
    echo "   請先執行 git init（或 kde init），並 commit 環境與專案的定義檔" >&2
    exit 1
fi
if [[ $(is_env_in_workspace_repo "${RESET_ENV_DIR}") == "false" ]]; then
    echo "❌ ${RESET_ENV_DIR} 不屬於 workspace 的 git repo（它自己是另一個 repo？），無法判斷要還原成什麼" >&2
    exit 1
fi

# 非互動（決策 10、GAP-20）：沒帶 -y 就拒絕，不能停在 read 上等不會來的輸入
if [[ ! -t 0 && "${RESET_OPT_YES}" != "true" ]]; then
    echo "❌ stdin 不是終端，無法詢問確認" >&2
    echo "   非互動執行請帶 -y（只刪除被 ignore 的狀態）；" >&2
    echo "   要一併刪除還沒 git add 的檔案加 --untracked，還原被修改的檔案加 --modified" >&2
    exit 1
fi

# ---------- 預覽 ----------

collect_reset_items "${RESET_ENV_DIR}"

if [[ ${#RESET_IGNORED_ITEMS[@]} -eq 0 && ${#RESET_UNTRACKED_ITEMS[@]} -eq 0 && ${#RESET_MODIFIED_ITEMS[@]} -eq 0 ]]; then
    echo "環境 ${RESET_ENV} 已經與 commit 一致，不需要重置"
    exit 0
fi

echo "將把 environments/${RESET_ENV}/ 還原成 workspace 目前 commit 的樣子"
echo ""

if [[ ${#RESET_IGNORED_ITEMS[@]} -gt 0 ]]; then
    echo "【1】被 ignore 的狀態（會刪除）："
    for item in "${RESET_IGNORED_ITEMS[@]}"; do
        echo "    ${item}"
    done
    echo ""
fi
if [[ ${#RESET_UNTRACKED_ITEMS[@]} -gt 0 ]]; then
    echo "【2】還沒 git add 的檔案（$(if [[ "${RESET_OPT_UNTRACKED}" == "true" ]]; then echo "會刪除"; elif [[ "${RESET_OPT_YES}" == "true" ]]; then echo "保留，要刪除請加 --untracked"; else echo "稍後詢問是否刪除"; fi)）："
    for item in "${RESET_UNTRACKED_ITEMS[@]}"; do
        echo "    ${item}"
    done
    echo ""
fi
if [[ ${#RESET_MODIFIED_ITEMS[@]} -gt 0 ]]; then
    echo "【3】已追蹤但與 commit 不同（$(if [[ "${RESET_OPT_MODIFIED}" == "true" ]]; then echo "會還原"; elif [[ "${RESET_OPT_YES}" == "true" ]]; then echo "保留，要還原請加 --modified"; else echo "稍後詢問是否還原"; fi)）："
    for i in "${!RESET_MODIFIED_ITEMS[@]}"; do
        echo "    ${RESET_MODIFIED_ITEMS[$i]}（$(get_reset_status_label "${RESET_MODIFIED_STATUS[$i]}")）"
    done
    echo ""
fi

# 救不回來的東西（決策 6）
echo "⚠️  刪除後無法復原："
# 第二類可能被刪，所以也一起檢查
RESET_REPO_WARNINGS=$(get_reset_repo_warnings "${RESET_ENV_DIR}" "${RESET_IGNORED_ITEMS[@]}" "${RESET_UNTRACKED_ITEMS[@]}")
if [[ -n "${RESET_REPO_WARNINGS}" ]]; then
    echo "  - 下列 code repo 會連同整個目錄一起刪除，其中有沒 commit 或沒 push 的修改"
    echo "    （只比對本機的 remote-tracking ref，沒有 fetch）："
    echo "${RESET_REPO_WARNINGS}"
fi
if [[ ${#RESET_IGNORED_ITEMS[@]} -gt 0 ]]; then
    echo "  - PVC 資料一律清除（存在環境目錄底下、被 ignore 的資料都會刪除）"
fi
# 有 PVC 資料的專案，提示可以先存檔（決策 6）。存檔放在 workspace 根目錄的 .kde-data/，reset 不會碰到
RESET_DATA_PROJECTS=$(get_reset_data_projects "${RESET_ENV_DIR}" "${RESET_IGNORED_ITEMS[@]}")
if [[ -n "${RESET_DATA_PROJECTS}" ]]; then
    echo "  - 下列專案可能有 PVC 資料。要保留的話，先取消，執行下面的指令存檔後再 reset"
    echo "    （存檔放在 workspace 的 .kde-data/，reset 不會刪除；之後用 kde proj data <專案> restore 還原）："
    if [[ "${RESET_ENV}" != "${CUR_ENV}" ]]; then
        echo "      kde use ${RESET_ENV}"
    fi
    while IFS= read -r RESET_DATA_PROJECT; do
        echo "      kde proj data ${RESET_DATA_PROJECT} save"
    done <<< "${RESET_DATA_PROJECTS}"
fi
for item in "${RESET_IGNORED_ITEMS[@]}"; do
    if [[ "${item}" == ".env" ]]; then
        echo "  - .env 會被清除，port 等本機設定下次啟動時要重新輸入"
        break
    fi
done
echo ""

# ---------- 詢問 ----------

RESET_DO_UNTRACKED=false
RESET_DO_MODIFIED=false

if [[ ${#RESET_IGNORED_ITEMS[@]} -gt 0 && "${RESET_OPT_YES}" != "true" ]]; then
    if ! ask_reset_yes_no "確定要重置環境 ${RESET_ENV}，刪除第【1】類？"; then
        echo "已取消"
        exit 0
    fi
fi
if [[ ${#RESET_UNTRACKED_ITEMS[@]} -gt 0 ]]; then
    if [[ "${RESET_OPT_UNTRACKED}" == "true" ]]; then
        RESET_DO_UNTRACKED=true
    elif [[ "${RESET_OPT_YES}" != "true" ]] && ask_reset_yes_no "要刪除第【2】類（還沒 git add 的檔案）嗎？"; then
        RESET_DO_UNTRACKED=true
    fi
fi
if [[ ${#RESET_MODIFIED_ITEMS[@]} -gt 0 ]]; then
    if [[ "${RESET_OPT_MODIFIED}" == "true" ]]; then
        RESET_DO_MODIFIED=true
    elif [[ "${RESET_OPT_YES}" != "true" ]] && ask_reset_yes_no "要把第【3】類還原成 commit 的版本嗎？"; then
        RESET_DO_MODIFIED=true
    fi
fi

if [[ ${#RESET_IGNORED_ITEMS[@]} -eq 0 && "${RESET_DO_UNTRACKED}" != "true" && "${RESET_DO_MODIFIED}" != "true" ]]; then
    echo "沒有要處理的項目"
    exit 0
fi

# ---------- 執行 ----------

# 環境在跑就先停止（決策 4）。放在確認之後：使用者取消時不該順手把環境關掉。
if [[ $(is_env_running ${RESET_ENV}) == "true" ]]; then
    # run_kde 定義在 kde.sh，確保用的是同一份 kde，而不是 PATH 上的版本
    run_kde stop ${RESET_ENV}
fi

# 停止之後重新分類一次：確認是針對「類別」，停止的過程若動到檔案，以現況為準
collect_reset_items "${RESET_ENV_DIR}"

RESET_DELETE_ITEMS=("${RESET_IGNORED_ITEMS[@]}")
if [[ "${RESET_DO_UNTRACKED}" == "true" ]]; then
    RESET_DELETE_ITEMS+=("${RESET_UNTRACKED_ITEMS[@]}")
fi

# 先驗證全部路徑，再動任何東西：有一個越界就整個中止
if ! validate_reset_paths "${RESET_ENV_DIR}" "${RESET_DELETE_ITEMS[@]}"; then
    echo "❌ 已中止，沒有刪除或還原任何東西" >&2
    exit 1
fi

if [[ ${#RESET_DELETE_ITEMS[@]} -gt 0 ]]; then
    echo "刪除 ${#RESET_DELETE_ITEMS[@]} 個項目（在容器內以 root 執行）"
    if ! delete_reset_paths_in_container "${RESET_ENV_DIR}" "${RESET_DELETE_ITEMS[@]}"; then
        echo "❌ 刪除失敗" >&2
        exit 1
    fi
fi

if [[ "${RESET_DO_MODIFIED}" == "true" && ${#RESET_MODIFIED_ITEMS[@]} -gt 0 ]]; then
    echo "還原 ${#RESET_MODIFIED_ITEMS[@]} 個已追蹤的檔案"
    restore_reset_paths "${RESET_ENV_DIR}" "${RESET_MODIFIED_ITEMS[@]}"
fi

echo "✅ 環境 ${RESET_ENV} 已還原成 commit 的樣子"
if [[ ${#RESET_UNTRACKED_ITEMS[@]} -gt 0 && "${RESET_DO_UNTRACKED}" != "true" ]]; then
    echo "   保留了還沒 git add 的檔案（第【2】類）"
fi
if [[ ${#RESET_MODIFIED_ITEMS[@]} -gt 0 && "${RESET_DO_MODIFIED}" != "true" ]]; then
    echo "   保留了與 commit 不同的已追蹤檔案（第【3】類）"
fi
