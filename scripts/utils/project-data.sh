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
    echo "  delete  <tag> [-y|--yes]"
    echo "                      刪除一份本機存檔（不影響 registry 上的副本）。非互動環境要帶 -y"
    echo ""
    echo "option:"
    echo "  -t, --tag <tag>     save 的 tag（預設為時間戳 YYYYMMDD-HHMMSS）"
    echo "  -y, --yes           save 時不詢問，直接停止服務，或直接啟動環境並部署；delete 時不確認，直接刪除"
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
        save|push|restore|list|delete)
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
                if [[ "${DATA_ACTION}" != "save" && "${DATA_ACTION}" != "delete" ]]; then
                    echo "❌ $1 只能用在 save 或 delete" >&2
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
                    push|delete)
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

    if [[ "${DATA_ACTION}" == "delete" && -z "${DATA_TAG}" ]]; then
        echo "❌ delete 需要指定要刪除的 tag（可用 kde proj data <project> list 查看）" >&2
        return 1
    fi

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

# ---------------------------------------------------------------------------
# 容器：ORAS 與打包
# ---------------------------------------------------------------------------

# stdin 是否為終端。包成函式是為了讓測試可以替換
is_project_data_tty() {
    if [[ -t 0 ]]; then
        echo "true"
    else
        echo "false"
    fi
}

# 連 registry 時給 docker run 的參數（DATA_ORAS_DOCKER_OPTS）與給 oras 的參數（DATA_ORAS_AUTH_ARGS）。
#
# 認證比照 get_docker_config_opts：主機有 ~/.docker/config.json 就唯讀掛進去，用 --registry-config 指定。
# 帳密不放進指令列參數（會出現在 ps 與 shell 歷史裡）。
# config 使用 credential helper（credsStore / credHelpers）時，容器內沒有那支 helper 程式，讀不到認證。
#
# KDE_DATA_ORAS_NETWORK：ORAS 容器連 registry 時用的 docker network（預設用 docker 的預設網路）。
# registry 只在主機的 localhost 上時（例如測試用的暫時 registry）設為 host。
prepare_project_data_registry_opts() {
    DATA_ORAS_DOCKER_OPTS=()
    DATA_ORAS_AUTH_ARGS=()
    if [[ -n "${KDE_DATA_ORAS_NETWORK}" ]]; then
        DATA_ORAS_DOCKER_OPTS+=(--network "${KDE_DATA_ORAS_NETWORK}")
    fi
    local config="${HOME}/.docker/config.json"
    if [[ -f "${config}" ]]; then
        DATA_ORAS_DOCKER_OPTS+=(-v "${config}:/kde-docker/config.json:ro")
        DATA_ORAS_AUTH_ARGS+=(--registry-config /kde-docker/config.json)
        if [[ "${DATA_ORAS_AUTH_WARNED}" != "true" ]] && grep -qE '"(credsStore|credHelpers)"' "${config}" 2>/dev/null; then
            DATA_ORAS_AUTH_WARNED=true
            echo "⚠️  ${config} 使用 credential helper（credsStore / credHelpers），容器內的 ORAS 讀不到這些認證" >&2
            echo "   若推送或拉取時認證失敗，請讓認證直接存在 config.json 裡（移除 credsStore 後重新 docker login）" >&2
        fi
    fi
    return 0
}

# 執行 ORAS 容器。$1=要掛載的目錄（以相同路徑掛載）；$2=工作目錄；$3=registry|local；其餘為 oras 參數。
# 以主機使用者身分執行，寫進 layout 的檔案才會屬於主機使用者。
# local：只動本機 layout，不需要網路（--network none）。
run_project_data_oras() {
    local dir=$1 workdir=$2 mode=$3
    shift 3
    local -a opts=(--rm --name "${PROJECT_DATA_CONTAINER_PREFIX}-oras-$$-${RANDOM}" --user "$(id -u):$(id -g)" -e HOME=/tmp
        -v "${dir}:${dir}" -w "${workdir}")
    local -a extra=()
    if [[ "${mode}" == "registry" ]]; then
        prepare_project_data_registry_opts
        opts+=("${DATA_ORAS_DOCKER_OPTS[@]}")
        extra=("${DATA_ORAS_AUTH_ARGS[@]}")
    else
        opts+=(--network none)
    fi
    docker run "${opts[@]}" "${ORAS_IMAGE}" "$@" "${extra[@]}" </dev/null
}

# 讀本機 layout 的內容（一個容器跑完所有 tag，避免每個 tag 啟動一次容器）。輸出：
#   T<TAB><tag><TAB><manifest digest>
#   L<TAB><title><TAB><layer digest><TAB><size>     （屬於上一個 T）
# layout 不存在時沒有輸出。
read_project_data_layout_raw() {
    local layout=$1
    [[ -f "${layout}/index.json" ]] || return 0
    # shellcheck disable=SC2016
    docker run --rm --name "${PROJECT_DATA_CONTAINER_PREFIX}-oras-$$-${RANDOM}" \
        --user "$(id -u):$(id -g)" -e HOME=/tmp --network none \
        -v "${layout}:${layout}" -w "${layout}" \
        --entrypoint sh "${ORAS_IMAGE}" -c '
            set -e
            for t in $(oras repo tags --oci-layout "$1"); do
                d=$(oras resolve --oci-layout "$1:$t")
                printf "T\t%s\t%s\n" "$t" "$d"
                oras manifest fetch --oci-layout "$1@$d" --format go-template="$2"
            done' _ "${layout}" \
            '{{range .content.layers}}L{{"\t"}}{{index .annotations "org.opencontainers.image.title"}}{{"\t"}}{{.digest}}{{"\t"}}{{.size}}{{"\n"}}{{end}}' \
        </dev/null
}

# 把本機 layout 的內容讀進全域變數：
#   DATA_INDEX_TAGS          tag，由舊到新（依 manifest 的 KDE_DATA_CREATED_AT，不依 tag 字串：tag 可以自訂）
#   DATA_INDEX_DIGEST[tag]   manifest digest
#   DATA_INDEX_SIZE[tag]     所有 layer 的大小合計（bytes）
#   DATA_INDEX_CREATED[tag]  KDE_DATA_CREATED_AT
#   DATA_INDEX_MANIFEST[tag] kde-data-manifest 在 layout 裡的 blob 檔路徑
#   DATA_INDEX_LAYERS[tag]   每行 <title><TAB><digest><TAB><size>
load_project_data_index() {
    local proj=$1 layout raw kind a b c d tag="" created epoch
    layout=$(get_project_data_layout "${proj}")
    declare -gA DATA_INDEX_DIGEST=() DATA_INDEX_SIZE=() DATA_INDEX_CREATED=() DATA_INDEX_MANIFEST=() DATA_INDEX_LAYERS=()
    DATA_INDEX_TAGS=()

    if ! raw=$(read_project_data_layout_raw "${layout}"); then
        echo "❌ 無法讀取本機存檔：${layout}" >&2
        return 1
    fi

    local -a tags=()
    while IFS=$'\t' read -r kind a b c d; do
        case "${kind}" in
            T)
                tag=${a}
                tags+=("${tag}")
                DATA_INDEX_DIGEST[${tag}]=${b}
                DATA_INDEX_SIZE[${tag}]=0
                DATA_INDEX_LAYERS[${tag}]=""
                ;;
            L)
                [[ -n "${tag}" ]] || continue
                DATA_INDEX_SIZE[${tag}]=$(( ${DATA_INDEX_SIZE[${tag}]} + ${c:-0} ))
                DATA_INDEX_LAYERS[${tag}]+="${a}"$'\t'"${b}"$'\t'"${c}"$'\n'
                if [[ "${a}" == "${PROJECT_DATA_MANIFEST_NAME}" ]]; then
                    DATA_INDEX_MANIFEST[${tag}]="${layout}/blobs/${b%%:*}/${b#*:}"
                fi
                ;;
        esac
    done <<< "${raw}"

    # 依建立時間排序：轉成 epoch（不同時區寫出的 -Iseconds 不能直接比字串），轉不了就用原字串
    local -a keyed=()
    for tag in "${tags[@]}"; do
        created=$(read_project_data_manifest "${DATA_INDEX_MANIFEST[${tag}]:-/nonexistent}" KDE_DATA_CREATED_AT)
        DATA_INDEX_CREATED[${tag}]=${created}
        epoch=$(date -d "${created}" +%s 2>/dev/null) || epoch=${created}
        keyed+=("${epoch:-0}"$'\t'"${tag}")
    done
    if [[ ${#keyed[@]} -gt 0 ]]; then
        mapfile -t DATA_INDEX_TAGS < <(printf '%s\n' "${keyed[@]}" | LC_ALL=C sort -t $'\t' -k1,1 -k2,2 | cut -f2)
    fi
    return 0
}

# 把一個 PVC 目錄打包成 <out_dir>/<volume>.tar.gz。
#
# 在容器內以 root 執行：PVC 內的檔案屬於各服務的 uid（例如 mysql 為 999），主機使用者讀不到。
# 結果必須是確定性的：內容沒變時 layer digest 要相同，本機與 registry 的去重才會生效。
#   --sort=name、--format=posix 加上去掉 atime/ctime 的 pax 設定：順序與標頭固定
#   --numeric-owner：只記 uid/gid，不記名稱（容器裡沒有服務的使用者名稱）
#   gzip -n：不寫入檔名與時間戳
# 保留 uid/gid/權限/mtime，還原後 mysql 等服務才讀得到。輸出 chown 回主機使用者，失敗時在容器內刪掉。
pack_project_data_volume() {
    local project_path=$1 volume=$2 out_dir=$3
    # shellcheck disable=SC2016
    docker run --rm --name "${PROJECT_DATA_CONTAINER_PREFIX}-pack-$$-${RANDOM}" \
        --user 0:0 --network none \
        -v "${project_path}:${project_path}:ro" \
        -v "${out_dir}:${out_dir}" \
        --entrypoint bash "${KDE_DATA_TAR_IMAGE}" -c '
            set -o pipefail
            out="$3/$2.tar.gz"
            if tar --sort=name --numeric-owner --format=posix \
                    --pax-option=exthdr.name=%d/PaxHeaders/%f,delete=atime,delete=ctime \
                    -C "$1" -cf - "$2" | gzip -n > "${out}"; then
                chown "$4" "${out}"
            else
                rm -f "${out}"
                exit 1
            fi' _ "${project_path}" "${volume}" "${out_dir}" "$(id -u):$(id -g)" \
        </dev/null
}

# 打包 DATA_INCLUDE（由 save_project_data 產生）並存進本機 layout 的 <tag>。
# 只做打包與存放，不管服務的停止與部署；也不查詢叢集（呼叫時專案已經解除部署）。
create_project_data() {
    local proj=$1 tag=$2 project_path data_dir layout tmp rc=0 vol
    project_path="${ENVIROMENTS_PATH}/${CUR_ENV}/${VOLUMES_DIR}/${proj}"
    data_dir=$(get_project_data_dir "${proj}")
    layout=$(get_project_data_layout "${proj}")

    if [[ ${#DATA_INCLUDE[@]} -eq 0 ]]; then
        echo "❌ 沒有要保存的 data" >&2
        return 1
    fi

    # 暫存目錄放在 .kde-data 底下，不放 /tmp：docker daemon 不一定看得到這個 shell 的 /tmp
    # （例如在 code-server 容器裡執行 kde 時），而 workspace 一定是以相同路徑掛載的
    mkdir -p "${data_dir}"
    tmp=$(mktemp -d "${data_dir}/tmp.XXXXXX") || return 1

    write_project_data_manifest "${project_path}" "${tmp}/${PROJECT_DATA_MANIFEST_NAME}" "${DATA_INCLUDE[@]}" || rc=1

    local -a files=("${PROJECT_DATA_MANIFEST_NAME}:${PROJECT_DATA_MANIFEST_MEDIA_TYPE}")
    if [[ ${rc} -eq 0 ]]; then
        for vol in "${DATA_INCLUDE[@]}"; do
            echo "↓ 打包 ${vol} ..."
            if ! pack_project_data_volume "${project_path}" "${vol}" "${tmp}"; then
                echo "❌ 打包 ${vol} 失敗" >&2
                rc=1
                break
            fi
            files+=("${vol}.tar.gz:${PROJECT_DATA_LAYER_MEDIA_TYPE}")
        done
    fi

    if [[ ${rc} -eq 0 ]]; then
        echo "↓ 存進本機 ${layout}:${tag} ..."
        if ! run_project_data_oras "${data_dir}" "${tmp}" local push \
                --oci-layout "${layout}:${tag}" \
                --artifact-type "${PROJECT_DATA_ARTIFACT_TYPE}" \
                "${files[@]}" >/dev/null; then
            echo "❌ 存進本機 layout 失敗" >&2
            rc=1
        fi
    fi

    rm -rf "${tmp}"
    return ${rc}
}

# ---------------------------------------------------------------------------
# save（ADR-0001 決策 9）
# ---------------------------------------------------------------------------

# 解除部署後，等 namespace 裡的 Pod 全部消失才打包。
# undeploy.sh（例如 helm uninstall）可能不等 Pod 結束就回來，這時服務可能還在寫入。
PROJECT_DATA_UNDEPLOY_TIMEOUT_DEFAULT=300
PROJECT_DATA_POLL_INTERVAL=2

# 部署與解除部署都在子 shell 裡執行：pipeline 內部有 exit（例如 pull_if_project_repo_not_exist），
# 也會改動 KDE_PIPELINE_STAGES 等全域變數；在子 shell 裡，失敗時 save 仍能接著恢復原狀。
# 非互動時改用不配置 TTY 的 pipeline（同 kde proj deploy --no-tty）。
deploy_project_data_target() {
    (
        [[ $(is_project_data_tty) == "true" ]] || export KDE_PIPELINE_NO_TTY=true
        declare -F execute_pipeline >/dev/null || source "${KDE_SCRIPTS_PATH}/utils/pipeline.sh"
        execute_pipeline "$1"
    )
}

undeploy_project_data_target() {
    (
        [[ $(is_project_data_tty) == "true" ]] || export KDE_PIPELINE_NO_TTY=true
        undeploy_project "$1"
    )
}

wait_project_data_undeployed() {
    local proj=$1 timeout waited=0 state
    timeout=${KDE_DATA_UNDEPLOY_TIMEOUT:-${PROJECT_DATA_UNDEPLOY_TIMEOUT_DEFAULT}}
    while true; do
        state=$(get_project_deploy_state "${proj}")
        if [[ "${state}" == "false" ]]; then
            return 0
        fi
        if [[ ${waited} -ge ${timeout} ]]; then
            echo "❌ 解除部署後 ${timeout} 秒，namespace ${proj} 裡仍有 Pod（或無法查詢），不打包：資料可能還在被寫入" >&2
            return 1
        fi
        if [[ ${waited} -eq 0 ]]; then
            echo "等待 ${proj} 的 Pod 結束 ..."
        fi
        sleep "${PROJECT_DATA_POLL_INTERVAL}"
        waited=$((waited + PROJECT_DATA_POLL_INTERVAL))
    done
}

# k3d 上部署失敗時的補充說明
print_project_data_k3d_hint() {
    if [[ "${ENV_TYPE}" == "k3d" ]]; then
        echo "   k3d 已知問題：環境重啟過後可能無法建立新的 PVC（見 ADR-0002），部署失敗可能是這個原因" >&2
    fi
}

# 依 save 開始時記錄的原始狀態（DATA_SAVE_WAS_ENV_RUNNING、DATA_SAVE_WAS_DEPLOYED）恢復原狀。
#
# 要能從 save 的任何一個失敗點呼叫，所以依「目前」的狀態判斷該做什麼，不假設走到了哪一步。
# 任何一步失敗都告訴使用者要手動執行哪個指令；恢復失敗不影響已完成的存檔。
restore_project_original_state() {
    local proj=$1 rc=0 now
    now=$(get_project_deploy_state "${proj}")

    if [[ "${DATA_SAVE_WAS_DEPLOYED}" == "true" ]]; then
        if [[ "${now}" != "true" ]]; then
            echo "↑ 重新部署 ${proj}（回到原本在執行的狀態）"
            if ! deploy_project_data_target "${proj}"; then
                echo "❌ 重新部署 ${proj} 失敗，專案目前沒有在執行" >&2
                echo "   請手動執行：kde proj deploy ${proj}" >&2
                print_project_data_k3d_hint
                rc=1
            fi
        fi
        return ${rc}
    fi

    if [[ "${now}" != "false" ]]; then
        echo "↓ 解除部署 ${proj}（回到原本未部署的狀態）"
        if ! undeploy_project_data_target "${proj}"; then
            echo "❌ 解除部署 ${proj} 失敗" >&2
            echo "   請手動執行：kde proj undeploy ${proj}" >&2
            rc=1
        fi
    fi
    if [[ "${DATA_SAVE_WAS_ENV_RUNNING}" != "true" ]]; then
        echo "↓ 停止環境 ${CUR_ENV}（回到原本未啟動的狀態）"
        if ! run_kde stop "${CUR_ENV}"; then
            echo "❌ 停止環境 ${CUR_ENV} 失敗" >&2
            echo "   請手動執行：kde stop ${CUR_ENV}" >&2
            rc=1
        fi
    fi
    return ${rc}
}

# 存檔的完整流程，回傳 0/1。流程與理由見 ADR-0001 決策 9 與實作計畫 Task 6。
save_project_data() {
    local proj=$1 project_path tag state answer
    project_path="${ENVIROMENTS_PATH}/${CUR_ENV}/${VOLUMES_DIR}/${proj}"

    exit_if_project_data_unsupported || return 1
    exit_if_project_data_not_ignored || return 1

    tag=${DATA_TAG:-$(date +%Y%m%d-%H%M%S)}
    load_project_data_index "${proj}" || return 1
    if [[ -n "${DATA_INDEX_DIGEST[${tag}]}" ]]; then
        echo "❌ 本機已經有 tag 為 ${tag} 的存檔，不覆蓋。請用 -t 指定其他 tag" >&2
        return 1
    fi

    # ---- 記錄原始狀態 ----
    DATA_SAVE_WAS_ENV_RUNNING=$(is_env_running "${CUR_ENV}")
    DATA_SAVE_WAS_DEPLOYED=false
    if [[ "${DATA_SAVE_WAS_ENV_RUNNING}" == "true" ]]; then
        state=$(get_project_deploy_state "${proj}")
        if [[ "${state}" == "error" ]]; then
            echo "❌ 無法向叢集查詢專案 ${proj} 的狀態" >&2
            return 1
        fi
        DATA_SAVE_WAS_DEPLOYED=${state}
    fi

    # ---- 說明並詢問 ----
    echo "存檔 ${proj} 的 data（tag：${tag}）"
    if [[ "${DATA_SAVE_WAS_DEPLOYED}" == "true" ]]; then
        echo "  專案 ${proj} 正在執行。存檔期間會暫時停止服務（undeploy），存檔後重新部署，回到執行中的狀態。"
    elif [[ "${DATA_SAVE_WAS_ENV_RUNNING}" == "true" ]]; then
        echo "  專案 ${proj} 沒有部署。需要先部署，才能從叢集取得 PVC 清單；"
        echo "  存檔後會解除部署，回到未部署的狀態。"
    else
        echo "  環境 ${CUR_ENV} 沒有啟動。需要先啟動環境並部署 ${proj}，才能從叢集取得 PVC 清單；"
        echo "  存檔後會解除部署並停止環境，回到原本的狀態。"
    fi
    if [[ "${DATA_SAVE_WAS_DEPLOYED}" != "true" ]]; then
        echo "  注意：部署時 pipeline 不可以再次 init 或 seed，否則會改掉要保存的資料。"
    fi
    if [[ "${DATA_YES}" != "true" ]]; then
        if [[ $(is_project_data_tty) != "true" ]]; then
            echo "❌ stdin 不是終端，無法詢問確認；非互動執行請帶 -y" >&2
            return 1
        fi
        echo -n "確定要繼續嗎？(y/N) "
        read -r answer || true
        if [[ "${answer}" != "y" && "${answer}" != "Y" ]]; then
            echo "已取消"
            return 0
        fi
    fi

    # ---- 準備 ----
    if [[ "${DATA_SAVE_WAS_ENV_RUNNING}" != "true" ]]; then
        echo "↑ 啟動環境 ${CUR_ENV}"
        # create 與 start 相同，只是不會在最後開啟 k9s
        if ! run_kde create "${CUR_ENV}"; then
            echo "❌ 啟動環境 ${CUR_ENV} 失敗，沒有存檔" >&2
            echo "   環境可能只啟動了一部分，請確認後執行：kde stop ${CUR_ENV}" >&2
            return 1
        fi
    fi
    if [[ "${DATA_SAVE_WAS_DEPLOYED}" != "true" ]]; then
        echo "↑ 部署 ${proj}（取得 PVC 清單用）"
        if ! deploy_project_data_target "${proj}"; then
            echo "❌ 部署 ${proj} 失敗，沒有存檔" >&2
            print_project_data_k3d_hint
            restore_project_original_state "${proj}" || true
            return 1
        fi
    fi

    # ---- 判定 data ----
    local pvc_file classify_rc=0
    pvc_file=$(mktemp)
    if ! get_project_data_pvcs "${proj}" > "${pvc_file}"; then
        rm -f "${pvc_file}"
        restore_project_original_state "${proj}" || true
        return 1
    fi
    classify_project_data_dirs "${project_path}" "${pvc_file}" || classify_rc=$?
    rm -f "${pvc_file}"
    print_project_data_classification "${project_path}"
    if [[ ${classify_rc} -ne 0 ]]; then
        echo "❌ 有無法保存的 PVC，沒有存檔" >&2
        restore_project_original_state "${proj}" || true
        return 1
    fi
    if [[ ${#DATA_INCLUDE[@]} -eq 0 ]]; then
        echo "❌ 專案 ${proj} 沒有要保存的 data（沒有 PVC，或全部是 code、被排除）" >&2
        restore_project_original_state "${proj}" || true
        return 1
    fi

    # ---- 停止服務 ----
    echo "↓ 解除部署 ${proj}（讓 data 處於一致的狀態）"
    if ! undeploy_project_data_target "${proj}" || ! wait_project_data_undeployed "${proj}"; then
        echo "❌ 解除部署 ${proj} 失敗，沒有存檔" >&2
        restore_project_original_state "${proj}" || true
        return 1
    fi

    # ---- 存檔 ----
    # 不論成功與否，都要先恢復原狀，才回報結果
    local save_rc=0 restore_rc=0 push_rc=0
    create_project_data "${proj}" "${tag}" || save_rc=$?
    restore_project_original_state "${proj}" || restore_rc=$?
    if [[ ${save_rc} -ne 0 ]]; then
        echo "❌ 存檔失敗" >&2
        return 1
    fi
    echo "✅ 已存檔：$(get_project_data_layout "${proj}"):${tag}"

    # ---- 本機保留規則 ----
    prune_project_data "${proj}" || true

    # ---- 推送 ----
    # 放在恢復原狀之後：推送數 GB 可能很久，資料已經在本機了，服務不必等
    if [[ "${DATA_PUSH}" == "true" ]]; then
        push_project_data "${proj}" "${tag}" || push_rc=$?
    elif [[ $(is_project_data_tty) == "true" && -n "${KDE_DATA_REPOSITORY}" ]]; then
        echo -n "要推送到 registry 嗎？(y/N) "
        read -r answer || true
        if [[ "${answer}" == "y" || "${answer}" == "Y" ]]; then
            push_project_data "${proj}" "${tag}" || push_rc=$?
        else
            echo "之後可以用：kde proj data ${proj} push ${tag}"
        fi
    else
        echo "沒有推送。之後可以用：kde proj data ${proj} push ${tag}"
    fi

    if [[ ${restore_rc} -ne 0 || ${push_rc} -ne 0 ]]; then
        return 1
    fi
    return 0
}

# ---------------------------------------------------------------------------
# 本機存放與保留規則
#
# .kde-data/<env>/<proj>/
# ├── layout/   OCI layout（oci-layout、index.json、blobs/），所有存檔共用
# ├── kept      長期保留的 tag，一行一個
# └── pushed    已推送的存檔，一行一筆：<tag><TAB><repository>@<digest>
#
# kept、pushed 是 kde 自己的記錄，不放進 layout 目錄，避免干擾 ORAS。
# ---------------------------------------------------------------------------

# 本機的 tag，由舊到新
get_project_data_tags() {
    load_project_data_index "$1" || return 1
    [[ ${#DATA_INDEX_TAGS[@]} -gt 0 ]] && printf '%s\n' "${DATA_INDEX_TAGS[@]}"
    return 0
}

is_project_data_kept() {
    local file
    file="$(get_project_data_dir "$1")/kept"
    if [[ -f "${file}" ]] && grep -qxF -- "$2" "${file}"; then
        echo "true"
    else
        echo "false"
    fi
}

# 已推送的 reference（<repository>@<digest>），沒推送過回傳空字串
get_project_data_pushed_ref() {
    local file tag ref
    file="$(get_project_data_dir "$1")/pushed"
    [[ -f "${file}" ]] || return 0
    while IFS=$'\t' read -r tag ref; do
        if [[ "${tag}" == "$2" ]]; then
            echo "${ref}"
            return 0
        fi
    done < "${file}"
}

is_project_data_pushed() {
    if [[ -n "$(get_project_data_pushed_ref "$1" "$2")" ]]; then
        echo "true"
    else
        echo "false"
    fi
}

mark_project_data_kept() {
    local dir
    dir=$(get_project_data_dir "$1")
    mkdir -p "${dir}"
    if [[ $(is_project_data_kept "$1" "$2") != "true" ]]; then
        echo "$2" >> "${dir}/kept"
    fi
}

# 同一個 tag 再推一次（例如推到另一個 registry）時，以最新的一筆為準
mark_project_data_pushed() {
    local dir file
    dir=$(get_project_data_dir "$1")
    file="${dir}/pushed"
    mkdir -p "${dir}"
    remove_project_data_record "${file}" "$2"
    printf '%s\t%s\n' "$2" "$3" >> "${file}"
}

# 從記錄檔移除第一欄等於 $2 的行
remove_project_data_record() {
    local file=$1 tag=$2
    [[ -f "${file}" ]] || return 0
    awk -F'\t' -v t="${tag}" '$1 != t' "${file}" > "${file}.tmp" && mv "${file}.tmp" "${file}"
}

# bytes 轉成人看得懂的大小
format_project_data_size() {
    numfmt --to=iec --suffix=B "$1" 2>/dev/null || echo "$1 bytes"
}

# 從本機 layout 移除一份存檔。
#
# 多份存檔共用 layer：刪除時只能刪掉沒有被其他任何 manifest 引用的 blob，刪錯會讓其他存檔無法還原。
# ORAS v1.4.0 的 oras manifest delete --oci-layout 會從 index.json 移除該 manifest，
# 並回收不再被任何 manifest 引用的 blob（由 test/test-project-data-integration.sh 驗證）。
# 它是以 digest 刪除，所以先確認沒有別的 tag 指向同一個 manifest，否則那個 tag 會一起消失。
delete_project_data() {
    local proj=$1 tag=$2 layout dir digest other
    layout=$(get_project_data_layout "${proj}")
    dir=$(get_project_data_dir "${proj}")
    load_project_data_index "${proj}" || return 1
    digest=${DATA_INDEX_DIGEST[${tag}]}
    if [[ -z "${digest}" ]]; then
        echo "❌ 本機沒有 tag 為 ${tag} 的存檔" >&2
        return 1
    fi
    for other in "${DATA_INDEX_TAGS[@]}"; do
        if [[ "${other}" != "${tag}" && "${DATA_INDEX_DIGEST[${other}]}" == "${digest}" ]]; then
            echo "❌ ${tag} 與 ${other} 是同一份存檔（相同的 digest），刪除會一起刪掉 ${other}，已略過" >&2
            return 1
        fi
    done
    if ! run_project_data_oras "${layout}" "${layout}" local manifest delete --oci-layout --force "${layout}:${tag}" >/dev/null; then
        echo "❌ 刪除本機存檔 ${tag} 失敗" >&2
        return 1
    fi
    remove_project_data_record "${dir}/kept" "${tag}"
    remove_project_data_record "${dir}/pushed" "${tag}"
    return 0
}

# kde proj data <project> delete <tag> [-y]：手動刪除一份本機存檔。
# 非互動環境沒辦法靠保留規則清理（prune 只會警告），所以提供這個指令，帶 -y 才刪。
# 只刪本機，不動 registry；長期保留的存檔也可以刪，刪除前會特別提示。
delete_project_data_command() {
    local proj=$1 tag=$2 project_path ref_digest answer
    project_path="${ENVIROMENTS_PATH}/${CUR_ENV}/${VOLUMES_DIR}/${proj}"
    load_project_data_index "${proj}" || return 1
    if [[ -z "${DATA_INDEX_DIGEST[${tag}]}" ]]; then
        echo "❌ ${proj} 在本機沒有 tag 為 ${tag} 的存檔（可用 kde proj data ${proj} list 查看）" >&2
        return 1
    fi

    echo "  ${tag}  建立於 ${DATA_INDEX_CREATED[${tag}]:-?}  $(format_project_data_size "${DATA_INDEX_SIZE[${tag}]:-0}")"
    if [[ $(is_project_data_pushed "${proj}" "${tag}") == "true" ]]; then
        echo "  已推送到 $(get_project_data_pushed_ref "${proj}" "${tag}")，刪除本機副本後仍可從 registry 取回"
    else
        echo "  ⚠️  沒有推送到 registry，刪除後無法取回"
    fi
    if [[ $(is_project_data_kept "${proj}" "${tag}") == "true" ]]; then
        echo "  ⚠️  這份存檔標記為長期保留"
    fi
    ref_digest=$(read_project_data_manifest "${project_path}/data.env" KDE_DATA_REF)
    if [[ "${ref_digest}" == *@sha256:* && "${DATA_INDEX_DIGEST[${tag}]}" == "${ref_digest##*@}" ]]; then
        echo "  data.env 目前引用這份存檔；registry 上還有的話，restore 仍可從 registry 取回"
    fi

    if [[ "${DATA_YES}" != "true" ]]; then
        if [[ $(is_project_data_tty) != "true" ]]; then
            echo "❌ 非互動環境刪除存檔需要帶 -y" >&2
            return 1
        fi
        echo -n "  確定刪除這份本機存檔？(y/N) "
        answer=""
        read -r answer || true
        if [[ "${answer}" != "y" && "${answer}" != "Y" ]]; then
            echo "  已取消"
            return 0
        fi
    fi

    delete_project_data "${proj}" "${tag}" || return 1
    echo "  已刪除 ${tag}"
    return 0
}

# 本機保留規則（ADR-0001 決策 14）：沒有標記長期保留的存檔超過 KDE_DATA_KEEP 份時，
# 由舊到新逐一詢問，直到不超過上限。保留的標記為長期保留，之後不算進份數、也不再詢問。
# 非互動環境無法詢問，一律不刪，只印警告。
prune_project_data() {
    local proj=$1 keep tag answer count=0 over
    keep=${KDE_DATA_KEEP:-${PROJECT_DATA_KEEP_DEFAULT}}
    if [[ ! "${keep}" =~ ^[0-9]+$ ]]; then
        echo "⚠️  KDE_DATA_KEEP=${keep} 不是數字，改用預設值 ${PROJECT_DATA_KEEP_DEFAULT}" >&2
        keep=${PROJECT_DATA_KEEP_DEFAULT}
    fi
    load_project_data_index "${proj}" || return 1

    local -a candidates=()
    for tag in "${DATA_INDEX_TAGS[@]}"; do
        if [[ $(is_project_data_kept "${proj}" "${tag}") != "true" ]]; then
            candidates+=("${tag}")
        fi
    done
    count=${#candidates[@]}
    if [[ ${count} -le ${keep} ]]; then
        return 0
    fi
    over=$((count - keep))

    if [[ $(is_project_data_tty) != "true" ]]; then
        echo "⚠️  ${proj} 在本機有 ${count} 份存檔（不含長期保留），超過上限 ${keep} 份 ${over} 份；非互動環境不會刪除"
        echo "   要清理請執行 kde proj data ${proj} delete <tag> -y，或調高 KDE_DATA_KEEP"
        echo "   本機存檔位於 $(get_project_data_dir "${proj}")"
        return 0
    fi

    echo ""
    echo "${proj} 在本機有 ${count} 份存檔（不含長期保留），超過上限 ${keep} 份。由舊到新逐一確認："
    local i
    for ((i = 0; i < count && over > 0; i++)); do
        tag=${candidates[i]}
        echo ""
        echo "  ${tag}  建立於 ${DATA_INDEX_CREATED[${tag}]:-?}  $(format_project_data_size "${DATA_INDEX_SIZE[${tag}]:-0}")"
        if [[ $(is_project_data_pushed "${proj}" "${tag}") == "true" ]]; then
            echo "  已推送到 $(get_project_data_pushed_ref "${proj}" "${tag}")，刪除本機副本後仍可從 registry 取回"
        else
            echo "  沒有推送到 registry，刪除後無法取回"
        fi
        echo -n "  刪除這份本機存檔？（y=刪除，N=保留並標記為長期保留，之後不再詢問）(y/N) "
        answer=""
        read -r answer || true
        if [[ "${answer}" == "y" || "${answer}" == "Y" ]]; then
            if delete_project_data "${proj}" "${tag}"; then
                echo "  已刪除 ${tag}"
            fi
        else
            mark_project_data_kept "${proj}" "${tag}"
            echo "  已標記 ${tag} 為長期保留"
        fi
        over=$((over - 1))
    done
    return 0
}

# ---------------------------------------------------------------------------
# push
# ---------------------------------------------------------------------------

# 寫 data.env（進版控）。引用一律用 digest，不用 tag：tag 可以被覆寫（ADR-0001 決策 13）
write_project_data_ref() {
    local project_path=$1 ref=$2 tag=$3
    {
        echo "# 由 kde proj data push 寫入。commit 這個檔案，workspace 的 commit 就同時釘住了環境、code 與 data"
        echo "KDE_DATA_REF=${ref}"
        echo "KDE_DATA_TAG=${tag}"
        echo "KDE_DATA_PUSHED_AT=$(date -Iseconds)"
    } > "${project_path}/data.env"
}

# 把本機的一份存檔推到 registry（預設最新一份），寫入 data.env
push_project_data() {
    local proj=$1 tag=$2 repository layout local_digest out digest project_path
    project_path="${ENVIROMENTS_PATH}/${CUR_ENV}/${VOLUMES_DIR}/${proj}"
    repository=$(get_project_data_repository "${proj}") || return 1
    layout=$(get_project_data_layout "${proj}")

    load_project_data_index "${proj}" || return 1
    if [[ -z "${tag}" ]]; then
        if [[ ${#DATA_INDEX_TAGS[@]} -eq 0 ]]; then
            echo "❌ ${proj} 在本機沒有存檔，請先執行 kde proj data ${proj} save" >&2
            return 1
        fi
        tag=${DATA_INDEX_TAGS[-1]}
    fi
    local_digest=${DATA_INDEX_DIGEST[${tag}]}
    if [[ -z "${local_digest}" ]]; then
        echo "❌ 本機沒有 tag 為 ${tag} 的存檔（可用 kde proj data ${proj} list 查看）" >&2
        return 1
    fi

    # 先在這裡準備一次：認證的警告要印給使用者看，不能被下面的輸出擷取吃掉
    prepare_project_data_registry_opts
    echo "↑ 推送 ${tag} 到 ${repository}:${tag} ..."
    if ! out=$(run_project_data_oras "${layout}" "${layout}" registry cp --from-oci-layout "${layout}:${tag}" "${repository}:${tag}" 2>&1); then
        echo "${out}" >&2
        echo "❌ 推送失敗" >&2
        return 1
    fi
    digest=$(printf '%s\n' "${out}" | sed -n 's/^Digest:[[:space:]]*\(sha256:[0-9a-f]\{64\}\).*/\1/p' | tail -n 1)
    if [[ -z "${digest}" ]]; then
        echo "${out}" >&2
        echo "❌ 推送後無法取得 registry 上的 digest" >&2
        return 1
    fi
    if [[ "${digest}" != "${local_digest}" ]]; then
        echo "❌ registry 上的 digest（${digest}）與本機（${local_digest}）不同，推送過程發生了非預期的轉換" >&2
        return 1
    fi

    mark_project_data_pushed "${proj}" "${tag}" "${repository}@${digest}"
    write_project_data_ref "${project_path}" "${repository}@${digest}" "${tag}"
    echo "✅ 已推送：${repository}@${digest}"
    echo "   已寫入 ${project_path}/data.env。"
    echo "   請 commit 這個檔案：那個 workspace commit 就是能重現此系統的版本（環境 × code × data）"
    return 0
}

# ---------------------------------------------------------------------------
# restore
# ---------------------------------------------------------------------------

# volume 名稱只允許 [A-Za-z0-9._-]，且不可為 . 或 ..：
# manifest 可能來自 registry，不能讓它把檔案寫到專案目錄以外
is_valid_data_volume_name() {
    if [[ "$1" =~ ^[A-Za-z0-9._-]+$ && "$1" != "." && "$1" != ".." ]]; then
        echo "true"
    else
        echo "false"
    fi
}

# 從 registry 複製一份存檔進本機 layout。$1=proj $2=來源（repo@digest）$3=本機 tag
pull_project_data() {
    local proj=$1 src=$2 tag=$3 data_dir layout
    data_dir=$(get_project_data_dir "${proj}")
    layout=$(get_project_data_layout "${proj}")
    mkdir -p "${data_dir}"
    prepare_project_data_registry_opts
    echo "↓ 從 registry 拉取 ${src} ..." >&2
    run_project_data_oras "${data_dir}" "${data_dir}" registry cp "${src}" --to-oci-layout "${layout}:${tag}" >&2
}

# 決定要還原哪一份，必要時從 registry 拉進本機 layout，最後 echo 本機 layout 中的 tag。
# 訊息一律印到 stderr，stdout 只有 tag。
#   DATA_REF 為空      → 讀 data.env 的 KDE_DATA_REF（repository@digest）
#   DATA_REF 不含 /    → 本機的 tag
#   DATA_REF 含 /      → registry 上的 reference（repo:tag 或 repo@sha256:...）
# registry 上的存檔先以 digest 找本機，本機沒有才拉（ADR-0001 決策 16）。
resolve_project_data_source() {
    local proj=$1 ref=${DATA_REF} project_path want="" repo="" pull_tag="" t
    project_path="${ENVIROMENTS_PATH}/${CUR_ENV}/${VOLUMES_DIR}/${proj}"
    load_project_data_index "${proj}" || return 1

    if [[ -z "${ref}" ]]; then
        ref=$(read_project_data_manifest "${project_path}/data.env" KDE_DATA_REF)
        if [[ -z "${ref}" ]]; then
            echo "❌ 沒有指定要還原哪一份，${project_path}/data.env 也沒有 KDE_DATA_REF" >&2
            echo "   請指定本機的 tag（kde proj data ${proj} list）或 registry 上的 reference" >&2
            return 1
        fi
        if [[ "${ref}" != */*@sha256:* ]]; then
            echo "❌ data.env 的 KDE_DATA_REF 不是 <repository>@sha256:<digest> 的形式：${ref}" >&2
            return 1
        fi
        pull_tag=$(read_project_data_manifest "${project_path}/data.env" KDE_DATA_TAG)
        echo "依 data.env 還原：${ref}" >&2
    fi

    # 本機的 tag
    if [[ "${ref}" != */* ]]; then
        if [[ $(is_valid_data_tag "${ref}") != "true" || -z "${DATA_INDEX_DIGEST[${ref}]}" ]]; then
            echo "❌ 本機沒有 tag 為 ${ref} 的存檔（可用 kde proj data ${proj} list 查看）" >&2
            return 1
        fi
        echo "${ref}"
        return 0
    fi

    # registry 上的 reference
    if [[ "${ref}" == *@* ]]; then
        repo=${ref%@*}
        want=${ref##*@}
        if [[ ! "${want}" =~ ^sha256:[0-9a-f]{64}$ ]]; then
            echo "❌ 無效的 digest：${want}" >&2
            return 1
        fi
    else
        local last=${ref##*/}
        if [[ "${last}" != *:* ]]; then
            echo "❌ registry reference 需要帶 :<tag> 或 @sha256:<digest>：${ref}" >&2
            return 1
        fi
        repo=${ref%:*}
        [[ -n "${pull_tag}" ]] || pull_tag=${last##*:}
        prepare_project_data_registry_opts
        if ! want=$(run_project_data_oras "${KDE_PATH}" "${KDE_PATH}" registry resolve "${ref}" 2>/dev/null) \
            || [[ ! "${want}" =~ ^sha256:[0-9a-f]{64}$ ]]; then
            echo "❌ 無法在 registry 上找到 ${ref}" >&2
            return 1
        fi
    fi

    for t in "${DATA_INDEX_TAGS[@]}"; do
        if [[ "${DATA_INDEX_DIGEST[${t}]}" == "${want}" ]]; then
            echo "本機已有這份存檔（tag：${t}），不需要連 registry" >&2
            echo "${t}"
            return 0
        fi
    done

    # 本機的 tag 名稱：沿用 registry 上的 tag；已被本機另一份存檔使用（或不合法）時加上 digest 前綴
    if [[ -z "${pull_tag}" || $(is_valid_data_tag "${pull_tag}") != "true" ]]; then
        pull_tag="pulled-${want:7:12}"
    elif [[ -n "${DATA_INDEX_DIGEST[${pull_tag}]}" ]]; then
        pull_tag="${pull_tag:0:100}-${want:7:12}"
    fi
    if [[ -n "${DATA_INDEX_DIGEST[${pull_tag}]}" ]]; then
        echo "❌ 本機已經有 tag 為 ${pull_tag} 的另一份存檔，無法放入拉取的存檔" >&2
        return 1
    fi

    if ! pull_project_data "${proj}" "${repo}@${want}" "${pull_tag}"; then
        echo "❌ 從 registry 拉取 ${repo}@${want} 失敗" >&2
        return 1
    fi
    load_project_data_index "${proj}" || return 1
    if [[ "${DATA_INDEX_DIGEST[${pull_tag}]}" != "${want}" ]]; then
        echo "❌ 拉到的存檔 digest（${DATA_INDEX_DIGEST[${pull_tag}]:-無}）與要求的（${want}）不同" >&2
        return 1
    fi
    echo "${pull_tag}"
}

# 目錄是否為「空的或不存在」。讀不到內容（權限不足）時當成非空：寧可要求 -f，也不要蓋掉資料
is_project_data_target_empty() {
    local dir=$1 first
    if [[ -L "${dir}" ]]; then
        echo "false"
        return 0
    fi
    if [[ ! -e "${dir}" ]]; then
        echo "true"
        return 0
    fi
    if [[ ! -d "${dir}" ]]; then
        echo "false"
        return 0
    fi
    if ! first=$(find "${dir}" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null); then
        echo "false"
        return 0
    fi
    if [[ -z "${first}" ]]; then
        echo "true"
    else
        echo "false"
    fi
}

# 在 KDE_DATA_TAR_IMAGE 容器內以 root 解包一個 volume 到專案目錄。
# 解包前先確認 tar 裡每個成員都在 <volume>/ 底下、沒有 ..：存檔可能來自 registry。
# 容器只掛載專案目錄與那個 blob，即使檢查有漏洞，也碰不到專案目錄以外的東西。
unpack_project_data_volume() {
    local project_path=$1 volume=$2 blob=$3
    # shellcheck disable=SC2016
    docker run --rm --name "${PROJECT_DATA_CONTAINER_PREFIX}-unpack-$$-${RANDOM}" \
        --user 0:0 --network none \
        -v "${project_path}:${project_path}" \
        -v "${blob}:${blob}:ro" \
        --entrypoint bash "${KDE_DATA_TAR_IMAGE}" -c '
            set -o pipefail
            if ! tar -tzf "$2" | awk -v p="$1" '"'"'
                    { n = $0; sub(/^\.\//, "", n) }
                    n != p && n != p "/" && index(n, p "/") != 1 { bad = 1 }
                    n ~ /(^|\/)\.\.(\/|$)/ { bad = 1 }
                    END { exit bad }'"'"'; then
                echo "❌ 存檔裡的 $1 含有不在 $1/ 底下的路徑，拒絕解包" >&2
                exit 1
            fi
            tar --numeric-owner -xpzf "$2" -C "$3"' _ "${volume}" "${blob}" "${project_path}" \
        </dev/null
}

# 還原的完整流程，回傳 0/1
restore_project_data() {
    local proj=$1 project_path tag manifest value
    project_path="${ENVIROMENTS_PATH}/${CUR_ENV}/${VOLUMES_DIR}/${proj}"

    exit_if_project_data_unsupported || return 1
    if [[ ! -f "${project_path}/project.env" ]]; then
        echo "❌ ${project_path}/project.env 不存在：還原前 workspace 裡要先有這個專案的定義（clone workspace）" >&2
        return 1
    fi
    # 一律檢查，-f 不略過：還原會覆蓋 data，是破壞性的操作
    exit_if_project_deployed "${proj}" || return 1

    tag=$(resolve_project_data_source "${proj}") || return 1
    load_project_data_index "${proj}" || return 1
    manifest=${DATA_INDEX_MANIFEST[${tag}]}
    if [[ -z "${manifest}" || ! -f "${manifest}" ]]; then
        echo "❌ ${tag} 不是 kde proj data 的存檔（找不到 ${PROJECT_DATA_MANIFEST_NAME}）" >&2
        return 1
    fi

    # ---- 檢查 manifest ----
    value=$(read_project_data_manifest "${manifest}" KDE_DATA_FORMAT)
    if [[ "${value}" != "1" ]]; then
        echo "❌ 不支援的存檔格式：KDE_DATA_FORMAT=${value:-（空）}，這個版本的 kde 只認得 1" >&2
        return 1
    fi
    value=$(read_project_data_manifest "${manifest}" KDE_DATA_PROJECT)
    if [[ "${value}" != "${proj}" ]]; then
        echo "❌ 這份存檔屬於專案 ${value:-（空）}，不是 ${proj}" >&2
        return 1
    fi
    value=$(read_project_data_manifest "${manifest}" KDE_DATA_ENV)
    if [[ "${value}" != "${CUR_ENV}" ]]; then
        echo "⚠️  這份存檔來自環境 ${value:-（空）}，目前的環境是 ${CUR_ENV}"
    fi
    value=$(read_project_data_manifest "${manifest}" KDE_DATA_WORKSPACE_COMMIT)
    local head=""
    head=$(git -C "${KDE_PATH}" rev-parse -q --verify HEAD 2>/dev/null) || head=""
    if [[ -n "${value}" && "${value}" != "${head}" ]]; then
        echo "⚠️  workspace 的 commit 與存檔時不同，環境定義可能不一致："
        echo "     存檔時：${value}"
        echo "     目前：  ${head:-（沒有 commit）}"
    fi
    local -a repos=() commits=()
    IFS=',' read -r -a repos <<< "$(read_project_data_manifest "${manifest}" KDE_DATA_CODE_REPOS)"
    IFS=',' read -r -a commits <<< "$(read_project_data_manifest "${manifest}" KDE_DATA_CODE_COMMIT)"
    local i repo commit
    for i in "${!repos[@]}"; do
        repo=${repos[i]}
        commit=${commits[i]:-}
        [[ -n "${commit}" && $(is_valid_data_volume_name "${repo}") == "true" ]] || continue
        if [[ ! -e "${project_path}/${repo}/.git" ]]; then
            echo "⚠️  code repo ${repo} 不存在；存檔時的 commit 是 ${commit}（可用 kde proj pull ${proj} 取得 repo）"
            continue
        fi
        head=$(project_data_git "${project_path}/${repo}" rev-parse -q --verify HEAD 2>/dev/null) || head=""
        if [[ "${head}" != "${commit}" ]]; then
            echo "⚠️  code repo ${repo} 的 commit 與存檔時不同，data 可能與 code 對不上："
            echo "     存檔時：${commit}"
            echo "     目前：  ${head:-（沒有 commit）}"
            echo "     需要時執行：git -C ${project_path}/${repo} checkout ${commit}"
        fi
    done

    # ---- 檢查 volume ----
    local -a volumes=() blobs=() conflicts=()
    local vol title digest size line blob
    IFS=',' read -r -a volumes <<< "$(read_project_data_manifest "${manifest}" KDE_DATA_PVCS)"
    if [[ ${#volumes[@]} -eq 0 ]]; then
        echo "❌ 存檔裡沒有任何 volume" >&2
        return 1
    fi
    for vol in "${volumes[@]}"; do
        if [[ $(is_valid_data_volume_name "${vol}") != "true" ]]; then
            echo "❌ 存檔裡的 volume 名稱不合法：${vol}" >&2
            return 1
        fi
        blob=""
        while IFS=$'\t' read -r title digest size; do
            if [[ "${title}" == "${vol}.tar.gz" ]]; then
                blob="$(get_project_data_layout "${proj}")/blobs/${digest%%:*}/${digest#*:}"
            fi
        done <<< "${DATA_INDEX_LAYERS[${tag}]}"
        if [[ -z "${blob}" || ! -f "${blob}" ]]; then
            echo "❌ 存檔裡缺少 ${vol}.tar.gz" >&2
            return 1
        fi
        blobs+=("${blob}")
        if [[ $(is_project_data_target_empty "${project_path}/${vol}") != "true" ]]; then
            conflicts+=("${vol}")
        fi
    done

    # 在動任何一個目錄之前先全部檢查完，避免還原到一半
    if [[ ${#conflicts[@]} -gt 0 && "${DATA_FORCE}" != "true" ]]; then
        echo "❌ 下列目錄不是空的，還原會覆蓋它們：" >&2
        for vol in "${conflicts[@]}"; do
            echo "     ${project_path}/${vol}" >&2
        done
        echo "   要繼續請帶 -f（舊目錄會改名為 <目錄>.bak-<時間戳>，不會刪除）" >&2
        return 1
    fi
    local ts backup n
    ts=$(date +%Y%m%d-%H%M%S)
    for vol in "${conflicts[@]}"; do
        backup="${project_path}/${vol}.bak-${ts}"
        n=2
        while [[ -e "${backup}" ]]; do
            backup="${project_path}/${vol}.bak-${ts}-${n}"
            n=$((n + 1))
        done
        if ! mv "${project_path}/${vol}" "${backup}"; then
            echo "❌ 無法把 ${project_path}/${vol} 改名為 ${backup}" >&2
            return 1
        fi
        echo "已把舊的 ${vol} 改名為 $(basename "${backup}")"
    done

    # ---- 解包 ----
    for i in "${!volumes[@]}"; do
        vol=${volumes[i]}
        echo "↓ 還原 ${vol} ..."
        if ! unpack_project_data_volume "${project_path}" "${vol}" "${blobs[i]}"; then
            echo "❌ 還原 ${vol} 失敗" >&2
            return 1
        fi
    done

    echo "✅ 已還原 ${tag}：${volumes[*]}"
    echo "   下一步：kde proj deploy ${proj}"
    echo "   若部署後 PVC 卡在 Pending、或資料沒有出現，可能是 PV 綁定的問題（ADR-0001 未決事項 1，尚未實測）"
    if [[ "${ENV_TYPE}" == "k3d" ]]; then
        echo "   k3d 另見 ADR-0002：環境重啟過後可能無法建立新的 PVC"
    fi
    return 0
}

# ---------------------------------------------------------------------------
# list
# ---------------------------------------------------------------------------

# 列出存檔。預設列本機（由新到舊）；--remote 列 registry 上的 tag
list_project_data() {
    local proj=$1
    if [[ "${DATA_REMOTE}" == "true" ]]; then
        list_project_data_remote "${proj}"
        return $?
    fi

    local project_path ref_digest="" i tag notes
    project_path="${ENVIROMENTS_PATH}/${CUR_ENV}/${VOLUMES_DIR}/${proj}"
    load_project_data_index "${proj}" || return 1
    if [[ ${#DATA_INDEX_TAGS[@]} -eq 0 ]]; then
        echo "${proj} 在本機沒有存檔"
        return 0
    fi
    ref_digest=$(read_project_data_manifest "${project_path}/data.env" KDE_DATA_REF)
    [[ "${ref_digest}" == *@sha256:* ]] && ref_digest=${ref_digest##*@} || ref_digest=""

    echo "${proj} 的本機存檔（$(get_project_data_dir "${proj}")，由新到舊）："
    printf '  %-24s %-26s %10s  %s\n' "TAG" "建立時間" "大小" "備註"
    for ((i = ${#DATA_INDEX_TAGS[@]} - 1; i >= 0; i--)); do
        tag=${DATA_INDEX_TAGS[i]}
        notes=""
        if [[ $(is_project_data_pushed "${proj}" "${tag}") == "true" ]]; then
            notes+="已推送 "
        fi
        if [[ $(is_project_data_kept "${proj}" "${tag}") == "true" ]]; then
            notes+="長期保留 "
        fi
        if [[ -n "${ref_digest}" && "${DATA_INDEX_DIGEST[${tag}]}" == "${ref_digest}" ]]; then
            notes+="← data.env 目前引用"
        fi
        printf '  %-24s %-26s %10s  %s\n' "${tag}" "${DATA_INDEX_CREATED[${tag}]:-?}" \
            "$(format_project_data_size "${DATA_INDEX_SIZE[${tag}]:-0}")" "${notes}"
    done
    return 0
}

list_project_data_remote() {
    local proj=$1 repository out
    repository=$(get_project_data_repository "${proj}") || return 1
    prepare_project_data_registry_opts
    if ! out=$(run_project_data_oras "${KDE_PATH}" "${KDE_PATH}" registry repo tags "${repository}" 2>&1); then
        if grep -qiE 'not found|name unknown|NAME_UNKNOWN' <<< "${out}"; then
            echo "${repository} 上沒有存檔"
            return 0
        fi
        echo "${out}" >&2
        echo "❌ 無法列出 ${repository} 上的 tag" >&2
        return 1
    fi
    if [[ -z "${out//[[:space:]]/}" ]]; then
        echo "${repository} 上沒有存檔"
        return 0
    fi
    echo "${repository} 上的存檔："
    printf '%s\n' "${out}" | sed '/^[[:space:]]*$/d; s/^/  /'
}
