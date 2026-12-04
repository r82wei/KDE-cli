#!/bin/bash

# kde reset：把 environments/<env>/ 還原成 workspace 目前 commit 的樣子（docs/adr/0003）
#
# 不再維護「要刪哪些檔名」的清單，一律由 git 判斷環境目錄裡哪些東西與 commit 不同，分成三類：
#
#   1. 被 ignore 的狀態（kubeconfig、pki、.env、PVC 資料、專案的 code repo）
#      → 刪除，這就是 reset 本身
#   2. 還沒 git add 的檔案 → 由使用者決定是否刪除
#   3. 已追蹤但與 commit 不同（修改、刪除、已 git add 但還沒 commit）
#      → 由使用者決定是否以 git restore 還原
#
# 所有清單的路徑都相對於環境目錄，以 git 的 -z（NUL 分隔）讀取，檔名含空白或換行也不會被拆開。
# 結果放在全域陣列：
#   RESET_IGNORED_ITEMS、RESET_UNTRACKED_ITEMS、RESET_MODIFIED_ITEMS、RESET_MODIFIED_STATUS

# 刪除用的容器名稱前綴（容器以 --rm 執行，結束即消失）
RESET_CONTAINER_PREFIX=kde-reset

# 對環境目錄執行 git。--literal-pathspecs：檔名就是檔名，
# 以 : 開頭或含 * 的檔名不會被 git 當成 pathspec 語法。
reset_git() {
    local env_dir=$1
    shift
    git --literal-pathspecs -C "${env_dir}" "$@"
}

# workspace 是否位於 git work tree 之內（包含位於上層 repo 之內）
is_git_work_tree() {
    if [[ "$(git -C "$1" rev-parse --is-inside-work-tree 2>/dev/null)" == "true" ]]; then
        echo "true"
    else
        echo "false"
    fi
}

# 環境目錄所屬的 repo 必須就是 workspace 的 repo。
# 環境目錄自己若是另一個 repo（或位於另一個 repo 之內），git 的判斷會以那個 repo 為準，
# 結果就不是「還原成 workspace 的 commit」。
is_env_in_workspace_repo() {
    local env_dir=$1
    local ws_top env_top
    ws_top=$(git -C "${KDE_PATH}" rev-parse --show-toplevel 2>/dev/null) || { echo "false"; return; }
    env_top=$(git -C "${env_dir}" rev-parse --show-toplevel 2>/dev/null) || { echo "false"; return; }
    if [[ "${ws_top}" == "${env_top}" ]]; then
        echo "true"
    else
        echo "false"
    fi
}

# 把環境目錄的第一層項目（含隱藏檔）放進 RESET_TOP_ENTRIES，當成 git 的 pathspec。
#
# 不直接用 "."：整個環境目錄都還沒 git add 時（例如第一個 commit 之前），
# git ls-files --directory 會把它收合成 "./"，也就是「刪掉整個環境目錄」。
# 改成逐一給第一層的項目，收合最多只到第一層，清單才能逐項列出。
collect_reset_top_entries() {
    local env_dir=$1 entry
    RESET_TOP_ENTRIES=()
    while IFS= read -r -d '' entry; do
        RESET_TOP_ENTRIES+=("${entry}")
    done < <(find "${env_dir}" -mindepth 1 -maxdepth 1 -printf '%P\0' 2>/dev/null)
}

# 依 git 把環境目錄的內容分成三類，結果寫入全域陣列（見檔頭）
collect_reset_items() {
    local env_dir=$1 item status
    RESET_IGNORED_ITEMS=()
    RESET_UNTRACKED_ITEMS=()
    RESET_MODIFIED_ITEMS=()
    RESET_MODIFIED_STATUS=()

    collect_reset_top_entries "${env_dir}"

    if [[ ${#RESET_TOP_ENTRIES[@]} -gt 0 ]]; then
        # 第一類：被 ignore 的。--directory 讓整個被 ignore 的目錄（PVC、code repo）
        # 列成一項，而不是展開成裡面的每個檔案。巢狀的 code repo 在這裡就是一般的
        # 被 ignore 目錄；不像 git clean 預設會跳過它們。
        while IFS= read -r -d '' item; do
            RESET_IGNORED_ITEMS+=("${item}")
        done < <(reset_git "${env_dir}" ls-files -z --others --ignored --exclude-standard --directory -- "${RESET_TOP_ENTRIES[@]}")

        # 第二類：還沒 git add、也沒被 ignore 的
        while IFS= read -r -d '' item; do
            RESET_UNTRACKED_ITEMS+=("${item}")
        done < <(reset_git "${env_dir}" ls-files -z --others --exclude-standard --directory -- "${RESET_TOP_ENTRIES[@]}")
    fi

    # 第三類：已追蹤但與 commit 不同。以 HEAD 為準（不是 index），
    # 所以「已 git add 但還沒 commit」的修改與新檔案也算在內。
    # 刪除的檔案不在第一層項目裡，所以這裡用 "." 當 pathspec。
    if reset_git "${env_dir}" rev-parse --verify -q HEAD >/dev/null; then
        while IFS= read -r -d '' status && IFS= read -r -d '' item; do
            RESET_MODIFIED_STATUS+=("${status}")
            RESET_MODIFIED_ITEMS+=("${item}")
        done < <(reset_git "${env_dir}" diff -z --relative --no-renames --name-status HEAD -- .)
    else
        # 還沒有任何 commit：index 裡的每個檔案都是「已 git add 但還沒 commit」
        while IFS= read -r -d '' item; do
            RESET_MODIFIED_STATUS+=("A")
            RESET_MODIFIED_ITEMS+=("${item}")
        done < <(reset_git "${env_dir}" ls-files -z -- .)
    fi
}

# 第三類的狀態代碼轉成說明文字
get_reset_status_label() {
    case "$1" in
        M) echo "已修改" ;;
        D) echo "已刪除" ;;
        A) echo "已 git add 但還沒 commit" ;;
        T) echo "類型已改變" ;;
        *) echo "$1" ;;
    esac
}

# $1 這個相對路徑是否在 $2 之下（或就是它）。$2 是 git 列出的項目，目錄以 / 結尾。
is_reset_path_under() {
    local path=$1 entry=${2%/}
    if [[ "${path}" == "${entry}" || "${path}" == "${entry}"/* ]]; then
        echo "true"
    else
        echo "false"
    fi
}

# 列出環境目錄裡、會被刪除的巢狀 git repo（專案的 code repo），逐一檢查有沒有救不回來的東西。
# 只看本機已有的 remote-tracking ref，不 fetch：reset 不應該連網，也不應該改動 repo。
#
# 輸出：每個有問題的 repo 一行（已縮排），沒有問題的不輸出。
# $2.. 是會被刪除的項目（第一類，加上使用者可能選擇刪除的第二類）。
get_reset_repo_warnings() {
    local env_dir=$1
    shift
    local deleted=("$@")
    local git_path repo rel entry under problems changes ahead stashes

    while IFS= read -r -d '' git_path; do
        repo=$(dirname "${git_path}")
        rel=${repo#"${env_dir}"/}

        under=false
        for entry in "${deleted[@]}"; do
            if [[ $(is_reset_path_under "${rel}" "${entry}") == "true" ]]; then
                under=true
                break
            fi
        done
        [[ "${under}" == "true" ]] || continue

        # safe.directory：repo 的擁有者可能不是目前的使用者（例如在容器裡 clone 的），
        # 否則 git 會以 dubious ownership 拒絕，檢查就失效了。這裡只讀不寫。
        problems=()
        if ! changes=$(git -c safe.directory='*' -C "${repo}" status --porcelain 2>/dev/null); then
            echo "    ${rel}/：無法檢查（git status 失敗），請自行確認"
            continue
        fi
        if [[ -n "${changes}" ]]; then
            problems+=("有未 commit 的修改")
        fi
        # 所有本機分支上、任何 remote-tracking ref 都到不了的 commit，就是還沒 push 的
        ahead=$(git -c safe.directory='*' -C "${repo}" rev-list --count --branches --not --remotes 2>/dev/null || echo "?")
        if [[ "${ahead}" != "0" ]]; then
            problems+=("有 ${ahead} 個 commit 沒有 push 到任何 remote")
        fi
        stashes=$(git -c safe.directory='*' -C "${repo}" stash list 2>/dev/null | wc -l | tr -d ' ')
        if [[ "${stashes}" != "0" ]]; then
            problems+=("有 ${stashes} 個 stash")
        fi

        if [[ ${#problems[@]} -gt 0 ]]; then
            local joined="" problem
            for problem in "${problems[@]}"; do
                joined+="${joined:+、}${problem}"
            done
            echo "    ${rel}/：${joined}"
        fi
    done < <(find "${env_dir}" -mindepth 2 -name .git -prune -print0 2>/dev/null)
}

# 驗證每個要刪除的路徑都在環境目錄底下（不含環境目錄本身）。有任何一個不符合就回傳 1，
# 並印出是哪一個；呼叫端必須在刪除任何東西之前中止。
#
# 路徑來自 git，正常情況下一定在環境目錄內；這是最後一道防線，刪除是以 root 執行的。
# 只解析上層目錄而不解析項目本身：項目若是指向外面的 symlink，刪掉的是 symlink，
# 不是它指向的東西（rm -rf 不會跟著 symlink 走），所以這是安全的；
# 但上層目錄若是指向外面的 symlink，刪掉的就是外面的東西，必須擋下。
validate_reset_paths() {
    local env_dir=$1
    shift
    local env_real path parent_real name
    env_real=$(readlink -f "${env_dir}")

    for path in "$@"; do
        path=${path%/}
        name=$(basename "${path}")
        if [[ -z "${path}" || "${path}" == /* || "${path}" == "." \
            || "${path}" == ".." || "${path}" == ../* || "${path}" == */.. || "${path}" == */../* \
            || "${name}" == "." || "${name}" == ".." ]]; then
            echo "❌ 要刪除的路徑不在 ${env_dir}/ 底下：${path}" >&2
            return 1
        fi
        parent_real=$(readlink -m "${env_real}/$(dirname "${path}")")
        if [[ "${parent_real}" != "${env_real}" && "${parent_real}" != "${env_real}"/* ]]; then
            echo "❌ 要刪除的路徑不在 ${env_dir}/ 底下：${path}（實際位置 ${parent_real}/${name}）" >&2
            return 1
        fi
    done
}

# 在容器內以 root 刪除環境目錄底下的路徑（相對於環境目錄）。
#
# 為什麼用容器：PVC 裡的檔案常屬於其他 uid（例如 mysql 為 999），主機使用者刪不掉。
# 容器只掛載環境目錄本身，即使驗證有漏洞，也碰不到環境目錄以外的東西。
# 掛載到與主機相同的路徑，錯誤訊息裡的路徑才看得懂。
delete_reset_paths_in_container() {
    local env_dir=$1
    shift
    local env_real
    env_real=$(readlink -f "${env_dir}")

    [[ $# -gt 0 ]] || return 0
    validate_reset_paths "${env_dir}" "$@" || return 1

    docker run --rm \
        --name "${RESET_CONTAINER_PREFIX}-${ENV_NAME:-env}-$$" \
        --user 0:0 \
        --network none \
        --entrypoint rm \
        -v "${env_real}:${env_real}" \
        -w "${env_real}" \
        "${KDE_DEPLOY_ENV_IMAGE}" \
        -rf -- "$@"
}

# 把第三類的檔案還原成 commit 的版本（在主機上執行，這些是使用者自己的檔案）
restore_reset_paths() {
    local env_dir=$1
    shift
    [[ $# -gt 0 ]] || return 0
    if reset_git "${env_dir}" rev-parse --verify -q HEAD >/dev/null; then
        # 對「已 git add 但 HEAD 沒有」的檔案，--staged --worktree 會把它從 index 與工作目錄移除
        reset_git "${env_dir}" restore --source=HEAD --staged --worktree -- "$@"
    else
        # 還沒有任何 commit：「commit 的樣子」就是不存在
        reset_git "${env_dir}" rm -q -f -- "$@"
    fi
}

# 詢問 y/N，回答 y 才回傳 0。
# 用 echo -n 而不是 read -p：read 的 prompt 只在 stdin 是終端時才輸出（見 openclaw.sh 的 backup_openclaw）。
ask_reset_yes_no() {
    local answer
    echo -n "$1 (y/N) "
    read -r answer || true
    [[ "${answer}" == "y" || "${answer}" == "Y" ]]
}

# 列出可能有 PVC 資料、會被 reset 刪掉的專案（ADR-0003 決策 6）：
# 被 ignore 的項目中，namespaces/<proj>/<dir>/ 這一層、不是 git repo（code）也不以 . 開頭（快取）的目錄。
# 不查詢叢集（reset 時環境多半已停止或即將停止），所以是「可能」：用來提示先執行 kde proj data save。
# 輸出：專案名稱，一行一個，已排序、不重複。
get_reset_data_projects() {
    local env_dir=$1
    shift
    local item rel proj dir
    for item in "$@"; do
        rel=${item%/}
        [[ "${rel}" == namespaces/*/* ]] || continue
        proj=${rel#namespaces/}
        dir=${proj#*/}
        proj=${proj%%/*}
        # 只看專案目錄的第一層子目錄
        [[ "${dir}" != */* && "${dir}" != .* && -n "${dir}" ]] || continue
        [[ -d "${env_dir}/${rel}" && ! -e "${env_dir}/${rel}/.git" ]] || continue
        echo "${proj}"
    done | LC_ALL=C sort -u
}
