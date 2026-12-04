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

# ---------------------------------------------------------------------------
# 找出 data 目錄（ADR-0001 決策 4–7）
# ---------------------------------------------------------------------------

# 在 deploy-env 容器裡執行 kubectl。
# 不用 exec_script_in_deploy_env_without_tty：它把錯誤吞掉、一律回傳 0，
# 這裡需要分辨「查詢失敗」與「查到空的」——前者若被當成後者，存檔會無聲地少一塊。
run_project_data_kubectl() {
    local kubeconfig="${ENVIROMENTS_PATH}/${CUR_ENV}/${KUBE_CONFIG_DIR}/config"
    docker run --rm \
        --net "${DOCKER_NETWORK}" \
        -e KUBECONFIG=/.kube/config \
        -v "${kubeconfig}:/.kube/config" \
        "${KDE_DEPLOY_ENV_IMAGE}" \
        bash -c "$1" </dev/null
}

# 向叢集查詢 namespace <proj> 的 PVC，每行一筆 <pvc 名稱><TAB><storageClassName>。
# 只在專案已部署時呼叫；查詢失敗回傳 1。
get_project_data_pvcs() {
    local proj=$1 out
    # shellcheck disable=SC2016
    if ! out=$(run_project_data_kubectl "kubectl -n '${proj}' get pvc -o jsonpath='{range .items[*]}{.metadata.name}{\"\\t\"}{.spec.storageClassName}{\"\\n\"}{end}'"); then
        echo "❌ 無法向叢集查詢 ${proj} 的 PVC 清單" >&2
        return 1
    fi
    printf '%s\n' "${out}" | sed '/^[[:space:]]*$/d'
}

# KDE_DATA_EXCLUDE（逗號分隔）轉成陣列 DATA_EXCLUDE_LIST，去掉每項前後的空白
parse_project_data_exclude() {
    DATA_EXCLUDE_LIST=()
    local item
    local -a items=()
    IFS=',' read -r -a items <<< "${KDE_DATA_EXCLUDE}"
    for item in "${items[@]}"; do
        item="${item#"${item%%[![:space:]]*}"}"
        item="${item%"${item##*[![:space:]]}"}"
        [[ -n "${item}" ]] && DATA_EXCLUDE_LIST+=("${item}")
    done
    return 0
}

# $1 是否在其餘參數之中
is_project_data_in_list() {
    local needle=$1 item
    shift
    for item in "$@"; do
        if [[ "${item}" == "${needle}" ]]; then
            echo "true"
            return 0
        fi
    done
    echo "false"
}

# 決定要保存哪些目錄。結果放在全域陣列：
#   DATA_INCLUDE    要保存的目錄名（依名稱排序）
#   DATA_IGNORED    每筆 <目錄名><TAB><理由>
#   DATA_CODE_DIRS  專案目錄下第一層所有的 git repo（不論是不是 PVC），manifest 用來記錄 code commit
# 有無法處理的 PVC 時回傳 1。
#
# 判定規則（對每個 PVC）：
#   1. 名稱在 KDE_DATA_EXCLUDE 中 → 忽略
#   2. 同名目錄存在且本身是 git repo（.git 可能是目錄，也可能是 worktree 的檔案）→ code，忽略
#   3. 同名目錄存在、不是 git repo → 保存
#   4. 同名目錄不存在 → 中止：資料不在 workspace 裡（例如 storageClass 不是 local-path），
#      無聲地略過就等於存檔少一塊
classify_project_data_dirs() {
    local project_path=$1 pvc_file=$2
    local name sc dir rc=0
    local -a pvc_names=() include=()

    DATA_INCLUDE=()
    DATA_IGNORED=()
    DATA_CODE_DIRS=()
    parse_project_data_exclude

    while IFS=$'\t' read -r name sc; do
        [[ -n "${name}" ]] || continue
        pvc_names+=("${name}")
        dir="${project_path}/${name}"
        if [[ $(is_project_data_in_list "${name}" "${DATA_EXCLUDE_LIST[@]}") == "true" ]]; then
            DATA_IGNORED+=("${name}"$'\t'"列在 KDE_DATA_EXCLUDE")
        elif [[ -e "${dir}/.git" ]]; then
            DATA_IGNORED+=("${name}"$'\t'"code（git repo）")
        elif [[ -L "${dir}" ]]; then
            # symlink（例如 kde proj link 建的）打包時只會收進連結本身，資料不會跟著走
            echo "❌ PVC ${name} 對應的 ${dir} 是 symlink，打包時資料不會跟著走" >&2
            echo "   若確定不需要保存，把它加進 project.env 的 KDE_DATA_EXCLUDE" >&2
            rc=1
        elif [[ -d "${dir}" ]]; then
            include+=("${name}")
        else
            echo "❌ PVC ${name}（storageClass：${sc:-未設定}）的資料不在專案目錄裡：${dir} 不存在" >&2
            echo "   kde 只能保存 local-path 放在專案目錄底下的 PVC。" >&2
            echo "   若確定不需要保存，把它加進 project.env 的 KDE_DATA_EXCLUDE（逗號分隔）" >&2
            rc=1
        fi
    done < "${pvc_file}"

    for name in "${DATA_EXCLUDE_LIST[@]}"; do
        if [[ $(is_project_data_in_list "${name}" "${pvc_names[@]}") == "false" ]]; then
            echo "⚠️  KDE_DATA_EXCLUDE 中的 ${name} 不是這個專案的 PVC（打錯字？）" >&2
        fi
    done

    # 專案目錄下不對應任何 PVC 的第一層子目錄：本來就不會保存，列出來讓使用者發現判定錯誤
    local -a others=()
    while IFS= read -r -d '' name; do
        others+=("${name}")
    done < <(find "${project_path}" -mindepth 1 -maxdepth 1 \( -type d -o -type l \) -printf '%P\0' 2>/dev/null | LC_ALL=C sort -z)
    for name in "${others[@]}"; do
        if [[ -e "${project_path}/${name}/.git" ]]; then
            DATA_CODE_DIRS+=("${name}")
        fi
        if [[ -d "${project_path}/${name}" && $(is_project_data_in_list "${name}" "${pvc_names[@]}") == "false" ]]; then
            DATA_IGNORED+=("${name}"$'\t'"不是 PVC")
        fi
    done

    if [[ ${#include[@]} -gt 0 ]]; then
        mapfile -t DATA_INCLUDE < <(printf '%s\n' "${include[@]}" | LC_ALL=C sort)
    fi
    return ${rc}
}

# 把 DATA_INCLUDE 與 DATA_IGNORED 印給使用者看（ADR-0001 決策 7）
print_project_data_classification() {
    local project_path=$1 name reason size entry
    echo "將保存的 data："
    if [[ ${#DATA_INCLUDE[@]} -eq 0 ]]; then
        echo "  （無）"
    fi
    for name in "${DATA_INCLUDE[@]}"; do
        # PVC 裡可能有主機使用者讀不到的子目錄，du 只算得到讀得到的部分
        size=$(du -sh "${project_path}/${name}" 2>/dev/null | cut -f1) || true
        printf '  %-24s (%s)\n' "${name}" "${size:-?}"
    done
    if [[ ${#DATA_IGNORED[@]} -gt 0 ]]; then
        echo "忽略的資料夾："
        for entry in "${DATA_IGNORED[@]}"; do
            name=${entry%%$'\t'*}
            reason=${entry#*$'\t'}
            printf '  %-24s %s\n' "${name}" "${reason}"
        done
    fi
}

# ---------------------------------------------------------------------------
# manifest
# ---------------------------------------------------------------------------

# 對 repo 執行 git。safe.directory：code repo 常是在容器裡 clone 的，擁有者不是目前的使用者，
# git 會以 dubious ownership 拒絕。這裡只讀不寫。
project_data_git() {
    git -c safe.directory='*' -C "$@"
}

# 寫出存檔的 manifest（KEY=VALUE）。
# $1=專案目錄 $2=輸出檔 $3..=要保存的 PVC
# code repo 取自 DATA_CODE_DIRS（classify_project_data_dirs 產生）。有多個 repo 時，
# KDE_DATA_CODE_* 的值以逗號分隔，順序與 KDE_DATA_CODE_REPOS 相同。
# 未 commit、未 push 只警告，不阻擋（ADR-0001 決策 3）。
write_project_data_manifest() {
    local project_path=$1 out=$2
    shift 2
    local -a volumes=("$@")
    local proj ws_commit="" ws_dirty=false
    proj=$(basename "${project_path}")

    if [[ "$(git -C "${KDE_PATH}" rev-parse --is-inside-work-tree 2>/dev/null)" == "true" ]]; then
        ws_commit=$(git -C "${KDE_PATH}" rev-parse -q --verify HEAD 2>/dev/null) || ws_commit=""
        if [[ -n "$(git -C "${KDE_PATH}" status --porcelain 2>/dev/null)" ]]; then
            ws_dirty=true
            echo "⚠️  workspace 有未 commit 的修改：這份存檔對應的環境定義沒有被 commit 釘住"
        fi
    fi

    local repo dir commit dirty pushed unpushed
    local repos="" commits="" dirties="" pusheds="" sep=""
    for repo in "${DATA_CODE_DIRS[@]}"; do
        dir="${project_path}/${repo}"
        commit=""
        dirty=false
        pushed=false
        if [[ -e "${dir}/.git" ]]; then
            commit=$(project_data_git "${dir}" rev-parse -q --verify HEAD 2>/dev/null) || commit=""
            if [[ -n "$(project_data_git "${dir}" status --porcelain 2>/dev/null)" ]]; then
                dirty=true
                echo "⚠️  code repo ${repo} 有未 commit 的修改：這些修改不會被帶走"
            fi
            # 只看本機的 remote-tracking ref，不 fetch（不連網路）
            if [[ -n "${commit}" ]] \
                && unpushed=$(project_data_git "${dir}" rev-list HEAD --not --remotes 2>/dev/null) \
                && [[ -z "${unpushed}" ]]; then
                pushed=true
            else
                echo "⚠️  code repo ${repo} 的 commit 還沒 push（依本機的 remote-tracking ref 判斷，沒有 fetch）：另一台 VM 拿不到這個 commit"
            fi
        fi
        repos+="${sep}${repo}"
        commits+="${sep}${commit}"
        dirties+="${sep}${dirty}"
        pusheds+="${sep}${pushed}"
        sep=","
    done
    if [[ -z "${repos}" ]]; then
        dirties=false
        pusheds=false
    fi

    local pvcs="" v
    sep=""
    for v in "${volumes[@]}"; do
        pvcs+="${sep}${v}"
        sep=","
    done

    {
        echo "KDE_DATA_FORMAT=1"
        echo "KDE_DATA_ENV=${CUR_ENV}"
        echo "KDE_DATA_PROJECT=${proj}"
        echo "KDE_DATA_CREATED_AT=$(date -Iseconds)"
        echo "KDE_DATA_WORKSPACE_COMMIT=${ws_commit}"
        echo "KDE_DATA_WORKSPACE_DIRTY=${ws_dirty}"
        echo "KDE_DATA_CODE_REPOS=${repos}"
        echo "KDE_DATA_CODE_COMMIT=${commits}"
        echo "KDE_DATA_CODE_DIRTY=${dirties}"
        echo "KDE_DATA_CODE_PUSHED=${pusheds}"
        echo "KDE_DATA_PVCS=${pvcs}"
    } > "${out}"
}

# 讀 KEY=VALUE 檔裡的一個 key，讀不到回傳空字串。
# 不可用 source：manifest 可能來自 registry，屬於不受信任的輸入。
read_project_data_manifest() {
    local file=$1 key=$2 line
    [[ -f "${file}" ]] || { echo ""; return 0; }
    while IFS= read -r line || [[ -n "${line}" ]]; do
        line=${line%$'\r'}
        if [[ "${line}" == "${key}="* ]]; then
            echo "${line#*=}"
            return 0
        fi
    done < "${file}"
    echo ""
}

# ---------------------------------------------------------------------------
# 專案是否在跑
# ---------------------------------------------------------------------------

# 專案的部署狀態：true / false / error（環境在跑但查詢失敗）
#   環境沒在跑 → false：沒有東西在寫入
#   環境在跑：namespace 存在且有任何 Pod（不論狀態，Terminating 也算）→ true
get_project_deploy_state() {
    local proj=$1 out
    if [[ $(is_env_running "${CUR_ENV}") != "true" ]]; then
        echo "false"
        return 0
    fi
    # --ignore-not-found：namespace 不存在時輸出空字串、回傳 0；連不上叢集時才回傳非零，兩者才分得開
    if ! out=$(run_project_data_kubectl "ns=\$(kubectl get namespace '${proj}' --ignore-not-found -o name) || exit 1; [ -z \"\${ns}\" ] && exit 0; kubectl -n '${proj}' get pods --no-headers -o name"); then
        echo "error"
        return 0
    fi
    if [[ -n "${out//[[:space:]]/}" ]]; then
        echo "true"
    else
        echo "false"
    fi
}

# 專案是否已部署。查詢失敗時當成已部署（並警告）：寧可拒絕還原，也不要覆蓋正在被寫入的資料
is_project_deployed() {
    local state
    state=$(get_project_deploy_state "$1")
    if [[ "${state}" == "error" ]]; then
        echo "⚠️  無法向叢集查詢專案 $1 的 Pod，視為已部署" >&2
        echo "true"
    else
        echo "${state}"
    fi
}

# restore 用：專案已部署時拒絕。kde 不自動停止服務，由使用者自己 undeploy，等於多一道確認
exit_if_project_deployed() {
    if [[ $(is_project_deployed "$1") == "true" ]]; then
        echo "❌ 專案 $1 正在執行，還原會覆蓋它正在使用的資料" >&2
        echo "   請先執行：kde proj undeploy $1" >&2
        return 1
    fi
    return 0
}
