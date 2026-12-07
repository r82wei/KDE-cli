# kde proj data 子命令 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 新增 `kde proj data`，把專案的 data PVC 目錄存成本機的 OCI layout，可選擇推到 registry，並能在同一台或另一台 VM 的同一個 workspace 還原。推送之後，workspace 以 `data.env` 記錄 `repository@digest`。

**Architecture:** 比照 `kde openclaw` 的兩層結構：`scripts/project/command.sh` 只加一個 `data)` 分支做分派，`scripts/utils/project-data.sh` 承載全部邏輯並可被測試 source。打包／解包在一個帶 GNU tar 的容器裡以 root 執行（PVC 內的檔案屬於各服務的 uid，主機使用者讀不到）；本機 OCI layout 與 registry 之間的讀寫都用 ORAS 官方容器。

**Tech Stack:** Bash（`set -eo pipefail`）、Docker（DooD）、ORAS、GNU tar + gzip。

**Design:** [`docs/adr/0001-project-data-oci-artifact.md`](../../adr/0001-project-data-oci-artifact.md)。**先讀 ADR**，它說明了為什麼只帶 data、為什麼叫 `data` 而不是 snapshot、為什麼要停服務、為什麼引用用 digest。

## 指令介面

```
kde proj data <proj> save    [-t|--tag <tag>] [-y|--yes] [--push]
kde proj data <proj> push    [<tag>]
kde proj data <proj> restore [<tag>|<ref>] [-f|--force]
kde proj data <proj> list    [--remote]
kde proj data -h
```

| action | 行為 |
|---|---|
| `save` | 依原本的狀態詢問並準備（必要時啟動環境、部署）→ 向叢集查詢 PVC 清單 → undeploy → 存檔 → 回到原本的狀態。之後套用本機保留規則，再決定是否推送（流程見 Task 6） |
| `push` | 把本機的一份存檔推到 registry（預設最新一份），寫入 `data.env` |
| `restore` | **專案在跑就拒絕** → 取得存檔（先找本機，沒有才從 registry 拉）→ 比對 commit 並警告 → 解包 |
| `list` | 列出本機的存檔，標示已推送與長期保留；`--remote` 改列 registry 上的 tag |

- `save -y`：不詢問就直接停止服務，或直接啟動環境並部署
- `save --push`：存檔後直接推送，不詢問
- `restore -f`：允許覆蓋非空的目標目錄（先改名備份，不刪除）。**不會**略過「專案在跑就拒絕」的檢查

`restore` 的參數：
- 不帶參數：讀 `data.env` 的 `KDE_DATA_REF`
- 不含 `/` 的字串：本機的 tag
- 含 `/` 的字串：registry 上的 reference（`repo:tag` 或 `repo@sha256:...`）

## 已與使用者確認的決定（不需要再問）

- 指令名稱 `kde proj data`，動作 `save|push|restore|list`
- `save` 時由 kde 控制服務狀態，結束後**回到原本的狀態**（ADR 決策 9）：
  - 專案在跑：詢問 → 查詢 PVC → undeploy → 存檔 → deploy
  - 專案沒在跑：提示需要先部署，使用者回答 y 才繼續 → deploy → 查詢 PVC → undeploy → 存檔，維持未部署
  - 環境也沒在跑：同上，但先啟動環境，結束時停止環境
  - 不論存檔成功與否，都要回到原本的狀態
- **data 以叢集的 PVC 清單為準**；PVC 對應的目錄本身是 git repo（有 `.git`）就是 code，不保存（ADR 決策 4、5）
- 使用者以**黑名單** `KDE_DATA_EXCLUDE` 排除 PVC，不提供白名單（ADR 決策 6）
- 執行時**印出**會保存的目錄，以及每個沒被保存的子目錄與理由（ADR 決策 7）
- `restore` 時專案在跑就拒絕
- 存檔一律先存本機 `.kde-data/<env>/<proj>/`；`--push` 自動推送，否則在終端機詢問，非互動環境不推送
- `data.env` 只在推送後寫入
- 還原時先找本機，再找 registry
- 本機保留五份；超過時逐一詢問最舊的是否保留，保留的標記為長期保留並不再計數；詢問時標示已推送者；非互動環境不刪只警告
- 未 commit 或未 push 的 code 只警告，不打包

## 本計畫自行決定、未經使用者討論的事項

下列細節是撰寫計畫時為了能夠實作而定下的。**動工前請先跟使用者確認**；使用者若有不同決定，以使用者為準並更新本節。

1. registry 位置由 `KDE_DATA_REPOSITORY` 指定（建議寫在 `kde.env`，可在 `project.env` 覆寫），**沒有預設值**。只有推送、從 registry 還原、`list --remote` 需要它；只在本機存檔與還原時不需要。
2. 完整 reference：`${KDE_DATA_REPOSITORY}/${CUR_ENV}/${PROJECT_NAME}:<tag>`，tag 預設 `$(date +%Y%m%d-%H%M%S)`。
3. **PVC 對應的目錄不在 workspace 中時中止存檔**（例如 storageClass 不是 `local-path`，資料不在專案目錄下），除非該 PVC 已列在 `KDE_DATA_EXCLUDE`。否則存檔會無聲地少一塊，這正是選擇黑名單想避免的事。
4. 壓縮用 gzip 而不是 zstd：GNU tar 與 gzip 在 debian slim 映像裡就有，不需要額外安裝。
5. 還原時遇到非空目錄，`-f` 會把它改名成 `<dir>.bak-<時間戳>`，不刪除。
6. 版本不符（workspace commit、code commit）只警告，不阻擋、不自動 checkout。
7. 停止服務、啟動環境、部署之前的確認，都以 `-y` 略過；沒帶 `-y` 而 stdin 不是終端時直接拒絕，不等待輸入。
8. **先部署回去，再推送**：推送數 GB 可能很久，資料已經存在本機，沒有理由讓服務等推送完成。
9. 本機目錄結構：`.kde-data/<env>/<proj>/layout/` 是 OCI layout，同層的 `kept`、`pushed` 兩個檔案是 kde 自己的記錄（見 Task 7）。不把記錄檔放進 layout 目錄，避免干擾 ORAS。
10. **`.kde-data/` 沒有被 gitignore 時拒絕存檔**，並提示要在 `.gitignore` 加上 `/.kde-data`。這是為了避免把 data（可能含客戶資料）commit 進團隊共用的 repo。workspace 不是 git repo 時不檢查。
11. 本機保留規則只在 `save` 之後執行。`restore` 從 registry 拉回來的存檔也存進本機 layout，但不在還原途中觸發刪除詢問。
12. `list` 預設只列本機，`--remote` 才連 registry。

## 不在範圍內

- PV/PVC 綁定問題（ADR 未決事項 1）。`restore` 只負責把目錄放回去，之後由使用者照常 `kde proj deploy`。
- 把未 commit 或未 push 的 code 帶進存檔（只記錄並警告）。
- 不停機存檔、registry 上的保留規則。
- 外部 K8s（`ENV_TYPE=k8s`）：PVC 不在 workspace 裡，直接報錯不支援。
- k3d 的 local-path 修正（ADR-0002，另一個分支）。在它實作之前，k3d 上的 undeploy → deploy 可能因為無法建立新的 PVC 而失敗；本計畫不處理，但 Task 6 必須讓這種失敗清楚地回報出來。

## Global Constraints

- 程式碼註解與使用者訊息一律使用**繁體中文**。
- `kde.sh` 與 `scripts/` 底下的檔案在 `set -eo pipefail` 下執行。被 `kde.sh` source 的檔案中，可能回傳非零的呼叫要用 `|| rc=$?` 承接，不可寫成 `cmd; rc=$?`。
- 函式命名：`is_*()` 回傳字串 `"true"`/`"false"`（不是退出碼）；`get_*()` 回傳值；`save_*()`/`push_*()`/`restore_*()` 為動作。
- 映像要用固定版本的 tag，不可用 `latest`：同一份設定在不同時間要拉到同一個映像（見 `docs/requirements/09-gaps.md` GAP-17）。
- 新映像變數比照 `kde.sh:204-243` 的寫法：未設定時給預設值並寫入 `kde.env`。
- 詢問使用者時用 `echo -n` 加 `read`，不要用 `read -p`：`read -p` 的提示只在 stdin 是終端時才輸出，非互動環境會變成靜默等待（理由見 `scripts/utils/openclaw.sh` 的 `backup_openclaw` 註解）。
- 測試一律 stub 掉 `docker` 與 `kubectl`，不得真的啟動容器；唯一例外是 Task 11 的整合測試，且必須在沒有 docker 時自動略過。
- 測試檔放 `test/`，執行方式 `bash test/<name>.sh`，自行印出通過／失敗統計並在失敗時 `exit 1`。
- **有開 `set -e` 的測試檔，斷言一律要包在 `if` 裡**。裸露的 `grep -q` 或 `[[ ... ]]` 失敗會直接中止腳本，後面的測試不會跑，迴歸會被無聲吞掉。
- 參考寫法：`scripts/utils/openclaw.sh` 的備份／還原段落（`create_openclaw_backup`、`backup_openclaw`、`prune_openclaw_backups`、`restore_openclaw_backup`，約 900–1080 行）處理過同類問題：停止再備份、同一秒撞名、保留 N 份、還原時清空目錄內容而不是刪除目錄本身。`test/test-openclaw-backup.sh` 是測試寫法的範本。

## 現有程式碼中會用到的東西

| 名稱 | 位置 | 用途 |
|---|---|---|
| `KDE_PATH`、`ENVIROMENTS_PATH`、`VOLUMES_DIR`、`CUR_ENV` | `kde.sh` | 專案目錄 = `${ENVIROMENTS_PATH}/${CUR_ENV}/${VOLUMES_DIR}/${PROJECT_NAME}` |
| `ENV_TYPE` | 環境的 `k8s.env` | `kind` / `k3d` / `k8s` |
| `check_project_name`、`exit_if_project_not_exist`、`load_project_env` | `scripts/utils/project.sh` | 專案名稱選單、存在檢查、載入 `project.env` |
| `undeploy_project` | `scripts/utils/project.sh:311` | 解除部署 |
| `execute_pipeline` | `scripts/utils/pipeline.sh` | 部署（`redeploy` 也是 `undeploy_project` 之後呼叫它） |
| `is_env_running` | `scripts/utils/environment/k8s.sh:30` | 環境是否在跑 |
| `kde start <env>`、`kde stop <env>` | `scripts/start/command.sh`、`scripts/stop/command.sh` | 啟動與停止環境。沒有可直接呼叫的函式，以子程序執行 `kde`；`scripts/reset/command.sh` 呼叫 `kde stop ${CUR_ENV}` 是前例 |
| `exec_script_in_deploy_env_without_tty` | `scripts/utils/environment/k8s.sh:318` | 在 deploy-env 容器裡跑 kubectl，不需要 TTY（查詢 PVC、Pod 用） |
| `get_docker_config_opts` | `scripts/utils/environment/k8s.sh:355` | 掛載 `~/.docker` 的既有做法（另見 commit `4ba869c`） |

注意：判定 code **不要**依賴 `REPO_DIR` 或 `GIT_REPO_URL`，一律看 PVC 對應的目錄是否為 git repo（ADR 決策 5）。

---

### Task 1：參數解析、說明文字、映像變數

**Files:**
- Create: `scripts/utils/project-data.sh`
- Modify: `scripts/project/command.sh`（`show_help()` 加一行；`case` 加 `data)` 分支）
- Modify: `kde.sh`（新增 `ORAS_IMAGE`、`KDE_DATA_TAR_IMAGE` 的預設值）
- Test: `test/test-project-data-args.sh`

**Interfaces（Produces）:**
- `show_project_data_help()`
- `parse_project_data_args "$@"` → `0` 成功 / `1` 參數錯誤 / `2` 已顯示說明。回填全域變數：
  - `DATA_ACTION`：`save|push|restore|list`
  - `DATA_TAG`：字串（`save -t` 或 `push` 的位置參數），空字串代表用預設
  - `DATA_REF`：字串（`restore` 的位置參數），空字串代表讀 `data.env`
  - `DATA_YES`、`DATA_PUSH`（只有 `save` 接受）、`DATA_FORCE`（只有 `restore` 接受）、`DATA_REMOTE`（只有 `list` 接受）：`true`/`false`
- `is_valid_data_tag <tag>` → `"true"`/`"false"`，規則同 OCI tag：`^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}$`

**映像預設值：**
- `ORAS_IMAGE`：`ghcr.io/oras-project/oras:v<版本>`。**動工時查最新穩定版並釘死**，在 commit message 註明查詢日期。確認該版本支援 Task 7 需要的 OCI layout 操作。
- `KDE_DATA_TAR_IMAGE`：`debian:<版本>-slim`，同樣釘死版本。需要 GNU tar（要用 `--sort=name`，busybox tar 不支援，所以不能用 alpine）。

**測試要涵蓋：**
- [ ] 無 action、`-h`、`--help` → 回傳 2
- [ ] 未知 action、未知旗標 → 回傳 1
- [ ] `save -t abc` / `save --tag abc` → `DATA_TAG=abc`；`push abc` → `DATA_TAG=abc`
- [ ] `save -t 'a/b'`、`save -t '-x'`、長度 129 的 tag → 回傳 1
- [ ] `restore` 不帶參數 → `DATA_REF` 為空；`restore 20261204-120000`、`restore reg/x@sha256:...` → 帶入
- [ ] 各旗標設對應變數，預設 `false`
- [ ] 旗標不跨 action 通用：`push -y`、`restore --push`、`save -f`、`save --remote` → 回傳 1

- [ ] 寫失敗的測試 → 實作 → 測試通過 → commit

---

### Task 2：前置檢查與路徑

**Files:** Modify `scripts/utils/project-data.sh`；Test `test/test-project-data-preflight.sh`

**Interfaces（Produces）:**
- `exit_if_project_data_unsupported` → `ENV_TYPE` 不是 `kind`/`k3d` 時印錯誤並回傳 1。訊息要說明原因：外部 K8s 的 PVC 不在 workspace 目錄裡。
- `get_project_data_dir <proj>` → echo `${KDE_PATH}/.kde-data/${CUR_ENV}/<proj>`
- `get_project_data_layout <proj>` → echo `<上者>/layout`
- `get_project_data_repository <proj>` → echo `${KDE_DATA_REPOSITORY}/${CUR_ENV}/<proj>`（去掉 `KDE_DATA_REPOSITORY` 結尾的 `/`）。未設定時印錯誤（附上該寫在哪個檔案的提示）並回傳 1。
- `exit_if_project_data_not_ignored` → workspace 是 git repo，而 `git -C "${KDE_PATH}" check-ignore -q .kde-data` 不成立時，印錯誤並回傳 1。錯誤訊息要說明風險（data 可能被 commit 進共用 repo），並給出要加的那一行 `/.kde-data`。

**測試要涵蓋：**
- [ ] `ENV_TYPE=kind`、`k3d` 通過；`k8s`、空字串失敗
- [ ] `KDE_DATA_REPOSITORY` 未設定 → 失敗；有結尾 `/` 時不會產生 `//`
- [ ] `.gitignore` 有 `/.kde-data` → 通過；沒有 → 失敗；workspace 不是 git repo → 通過

- [ ] 寫失敗的測試 → 實作 → 測試通過 → commit

---

### Task 3：找出 data 目錄

這是最需要小心的一步：漏掉 data 會讓存檔不完整，多抓了則會把 code 一起打包。依據見 ADR 決策 4–7。

**Files:** Modify `scripts/utils/project-data.sh`；Test `test/test-project-data-volumes.sh`

**Interfaces（Produces）:**
- `get_project_data_pvcs <proj>` → 向叢集查詢 namespace `<proj>` 的 PVC，每行一筆 `<pvc 名稱><TAB><storageClassName>`。**只在專案已部署時呼叫**；查詢失敗回傳 1。
- `classify_project_data_dirs <project_path> <pvc 清單檔>` → 決定要保存哪些目錄，回填兩個全域陣列：
  - `DATA_INCLUDE`：要保存的目錄名（依名稱排序）
  - `DATA_IGNORED`：每筆 `<目錄名><TAB><理由>`
  
  有無法處理的 PVC 時回傳 1（見規則 4）。
- `print_project_data_classification` → 把上面兩個陣列印給使用者看

**判定規則（對每個 PVC）：**
1. PVC 名稱在 `KDE_DATA_EXCLUDE`（`project.env`，逗號分隔）中 → 忽略，理由「列在 KDE_DATA_EXCLUDE」
2. 專案目錄下同名的目錄存在，而且**本身是 git repo**（`-e <dir>/.git`；worktree 的 `.git` 是檔案，所以不能用 `-d`）→ 忽略，理由「code（git repo）」
3. 同名目錄存在、不是 git repo → **保存**
4. 同名目錄不存在（例如 storageClass 不是 `local-path`，資料不在 workspace 裡）→ **中止存檔**，印出 PVC 名稱與 storageClass，並說明：若確定不需要保存，把它加進 `KDE_DATA_EXCLUDE`

**另外列出非 PVC 的子目錄：** 專案目錄下每個不對應任何 PVC 的第一層子目錄（包括以 `.` 開頭的），放進 `DATA_IGNORED`，理由「不是 PVC」。這些目錄本來就不會保存，列出來是為了讓使用者發現判定錯誤（例如以為是 data 的目錄其實不是 PVC）。

`KDE_DATA_EXCLUDE` 列了不存在的 PVC 名稱時，印警告（可能是打錯字），但不中止。

**印出的格式**（示意，措辭可調整）：

```
將保存的 data：
  data-mysql-0      (1.2G)
  data-mongodb-0    (340M)
忽略的資料夾：
  aio               code（git repo）
  cache-redis       列在 KDE_DATA_EXCLUDE
  .npm              不是 PVC
```

**測試要涵蓋**（在 `/tmp` 底下建假的專案目錄，PVC 清單用檔案提供，不需要叢集）：
- [ ] PVC `aio`（目錄有 `.git/`）、`data-mysql-0`、`data-mongodb-0`，另有非 PVC 的 `.npm/` → 保存兩個 data，`aio` 與 `.npm` 在忽略清單中且理由正確
- [ ] `.git` 是檔案（worktree）時，仍判定為 code
- [ ] 兩個 PVC 目錄都是 git repo → 兩個都判定為 code
- [ ] `KDE_DATA_EXCLUDE=data-mongodb-0` → 它在忽略清單中，理由為列在 KDE_DATA_EXCLUDE
- [ ] PVC 的目錄不存在 → 回傳 1；把它加進 `KDE_DATA_EXCLUDE` 後 → 回傳 0
- [ ] `KDE_DATA_EXCLUDE` 含不存在的 PVC 名稱 → 有警告，回傳 0
- [ ] 沒有任何要保存的 PVC → `DATA_INCLUDE` 為空，回傳 0（由呼叫端決定要不要報錯）
- [ ] 目錄名含空白時不會被拆開
- [ ] `get_project_data_pvcs` 用 stub 的 kubectl 測試：輸出格式正確；查詢失敗回傳 1

- [ ] 寫失敗的測試 → 實作 → 測試通過 → commit

---

### Task 4：manifest

**Files:** Modify `scripts/utils/project-data.sh`；Test `test/test-project-data-manifest.sh`

**Interfaces（Produces）:**
- 常數 `PROJECT_DATA_MANIFEST_NAME=kde-data-manifest`（檔名不以 `.` 開頭，理由同 `openclaw.sh:29` 的註解）
- `write_project_data_manifest <project_path> <out_file> <volumes...>` → 寫出 `KEY=VALUE` 檔：

```
KDE_DATA_FORMAT=1
KDE_DATA_ENV=<CUR_ENV>
KDE_DATA_PROJECT=<proj>
KDE_DATA_CREATED_AT=<date -Iseconds>
KDE_DATA_WORKSPACE_COMMIT=<sha 或空字串>
KDE_DATA_WORKSPACE_DIRTY=<true|false>
KDE_DATA_CODE_COMMIT=<sha 或空字串>
KDE_DATA_CODE_DIRTY=<true|false>
KDE_DATA_CODE_PUSHED=<true|false>
KDE_DATA_PVCS=<保存的 PVC，逗號分隔>
```

- `read_project_data_manifest <file> <key>` → echo 值，讀不到回傳空字串。不可用 `source`，manifest 可能來自 registry，屬於不受信任的輸入。

**判定方式：**
- workspace dirty：`git -C "${KDE_PATH}" status --porcelain` 有輸出
- code dirty：`git -C "<repo 目錄>" status --porcelain` 有輸出
- code pushed：`git -C "<repo 目錄>" rev-list HEAD --not --remotes` 沒有輸出。只看本機的 remote-tracking ref，**不要 fetch**（不連網路）；警告文字要說明這是依本機記錄判斷
- 不是 git repo → commit 為空字串、dirty 為 `false`、pushed 為 `false`

**存檔時要警告**（不阻擋）：
- workspace dirty：存檔對應的環境定義沒被 commit 釘住
- code dirty：未 commit 的修改不會被帶走
- code 未 push：另一台 VM 拿不到這個 commit

**測試要涵蓋：**
- [ ] 乾淨的 workspace 與 repo：commit 正確、dirty 為 `false`
- [ ] 修改一個被追蹤的檔案後 dirty 為 `true`
- [ ] 有 remote 且 HEAD 已在 remote 上 → pushed `true`；本機多一個 commit → `false`；沒有 remote → `false`
- [ ] repo 目錄不存在：`CODE_COMMIT` 為空，不報錯
- [ ] `read_project_data_manifest` 讀到正確值；值裡有 `=` 時完整保留；不存在的 key 回傳空字串
- [ ] 惡意內容（例如 `KDE_DATA_ENV=$(touch /tmp/pwned)`）不會被執行

- [ ] 寫失敗的測試 → 實作 → 測試通過 → commit

---

### Task 5：判斷專案是否在跑

**Files:** Modify `scripts/utils/project-data.sh`；Test `test/test-project-data-guard.sh`

**Interfaces（Produces）:**
- `is_project_deployed <proj>` → `"true"`/`"false"`
  - 環境沒在跑（`is_env_running` 為 `false`）→ `"false"`：沒有東西在寫入
  - 環境在跑：namespace 存在且有任何 Pod（不論狀態）→ `"true"`
- `exit_if_project_deployed <proj>` → 已部署時印錯誤並回傳 1，提示先執行 `kde proj undeploy <proj>`（`restore` 用）

用 stub 的 `kubectl`／`docker` 測試，不要真的連叢集。在 deploy-env 容器裡跑 kubectl（`exec_script_in_deploy_env_without_tty`），不要假設主機有 kubectl（見 GAP-04）。

**測試要涵蓋：**
- [ ] 環境沒在跑 → `false`
- [ ] namespace 不存在 → `false`
- [ ] namespace 存在但沒有 Pod → `false`
- [ ] 有 Pod（含 `Terminating`）→ `true`

- [ ] 寫失敗的測試 → 實作 → 測試通過 → commit

---

### Task 6：save

**Files:** Modify `scripts/utils/project-data.sh`；Test `test/test-project-data-save.sh`

**Interfaces（Produces）:**
- `pack_project_data_volume <project_path> <volume> <out_dir>` → 產生 `<out_dir>/<volume>.tar.gz`
- `create_project_data <proj> <tag>` → 只做「打包並存進本機 layout」，不管服務的停止與部署
- `save_project_data <proj>` → 完整流程，回傳 0/1

- `restore_project_original_state <proj>` → 依記錄的原始狀態把專案與環境恢復原狀（見下方）

**`save_project_data` 流程**（依據 ADR 決策 9）：

1. `exit_if_project_data_unsupported`、`exit_if_project_data_not_ignored`
2. 決定 tag（`DATA_TAG` 或時間戳）；本機 layout 已有同名 tag → 報錯，不覆蓋
3. **記錄原始狀態**：`was_env_running`（`is_env_running`）、`was_deployed`（`is_project_deployed`）
4. **詢問**。依原始狀態說明接下來會做什麼，以及結束後會恢復原狀：

   | 原始狀態 | 提示內容 |
   |---|---|
   | 專案在跑 | 會暫時停止服務，存檔後重新部署 |
   | 環境在跑、專案沒在跑 | 需要先部署才能從叢集取得 PVC 清單；存檔後會解除部署 |
   | 環境沒在跑 | 需要先啟動環境並部署；存檔後會解除部署並停止環境 |

   帶 `-y` → 不詢問。沒帶 `-y` 而 stdin 不是終端 → 拒絕，回傳 1。回答不是 `y` → 回傳 0，什麼都沒做。
5. **準備**：
   - `was_env_running=false` → `kde start ${CUR_ENV}`；失敗 → 回傳 1
   - `was_deployed=false` → `execute_pipeline` 部署；失敗 → 恢復原狀後回傳 1
6. **判定 data**：`get_project_data_pvcs` → `classify_project_data_dirs` → `print_project_data_classification`。查詢或判定失敗，或 `DATA_INCLUDE` 為空 → 恢復原狀後回傳 1
7. **undeploy**：`undeploy_project`；失敗 → 恢復原狀後回傳 1，不存檔
8. **存檔**：`create_project_data`，記下結果但**不要立刻 return**
9. **恢復原狀**：**不論第 8 步成功與否**都執行 `restore_project_original_state`
10. 第 8 步失敗 → 回傳 1（在第 9 步之後）
11. 執行本機保留規則（Task 7 的 `prune_project_data`）
12. 決定是否推送：`--push` → 推送；沒帶且 stdin 是終端 → 詢問；否則不推送，並提示之後可用 `kde proj data <proj> push <tag>`
13. 回傳值：第 8 步存檔失敗、第 9 步恢復失敗、第 12 步推送失敗，任一發生就回傳 1

**`restore_project_original_state`：** 從「目前已部署或已解除部署」恢復到原始狀態。要能從第 5–9 步任何一個失敗點呼叫，所以依**目前**的狀態判斷該做什麼，不要假設一定走到了哪一步：

| 原始狀態 | 要做的事 |
|---|---|
| 專案在跑 | 目前沒部署就 `execute_pipeline` |
| 環境在跑、專案沒在跑 | 目前有部署就 `undeploy_project` |
| 環境沒在跑 | 目前有部署就 `undeploy_project`，接著 `kde stop ${CUR_ENV}` |

任何一步失敗都印出錯誤，並告訴使用者要手動執行哪個指令才能回到原狀；若在 k3d 上部署失敗，另外提到 ADR-0002 的已知問題。恢復失敗不影響已完成的存檔。

**`create_project_data` 流程：**
1. 使用 Task 3 的 `DATA_INCLUDE`（由 `save_project_data` 第 6 步產生）。`create_project_data` 本身**不查詢叢集**，因為呼叫時專案已經解除部署
2. 建立暫存目錄，寫 manifest（會給出 Task 4 的警告）
3. 逐一打包：在 `KDE_DATA_TAR_IMAGE` 容器內以 root（`--user 0`）執行。**打包結果必須是確定性的**，內容沒變時 layer digest 要相同，去重才會生效：

   ```bash
   tar --sort=name --numeric-owner --format=posix \
       --pax-option=exthdr.name=%d/PaxHeaders/%f,delete=atime,delete=ctime \
       -C <project_path> -cf - <volume> | gzip -n > <out>.tar.gz
   ```

   保留檔案的 uid/gid/權限/mtime（還原後 mysql 等服務要能讀），去掉 atime/ctime；`gzip -n` 不寫入檔名與時間戳。
4. 用 ORAS 以 `--oci-layout` 推進本機 layout（`<layout>:<tag>`）。manifest 和每個 `.tar.gz` 各是一個 layer：
   - `--artifact-type application/vnd.kde.data.v1`
   - manifest：media type `application/vnd.kde.data.manifest.v1`
   - volume：`application/vnd.oci.image.layer.v1.tar+gzip`，檔名（`org.opencontainers.image.title`）即 `<volume>.tar.gz`
5. 不論成功失敗都清掉暫存目錄。容器以 root 寫出的檔案，主機使用者可能刪不掉：在容器內刪，或打包時直接把輸出 `chown` 回 `$(id -u):$(id -g)`。layout 目錄裡的檔案也要是主機使用者擁有。

**測試要涵蓋**（stub `docker`、`kde`（start/stop）、`undeploy_project`、`execute_pipeline`、`get_project_data_pvcs`，記錄呼叫順序）：

三種原始狀態的完整流程，`-y`：
- [ ] 專案在跑 → 查詢 PVC → undeploy → 打包 → pipeline；沒有呼叫 `kde start`／`kde stop`
- [ ] 環境在跑、專案沒在跑 → pipeline → 查詢 PVC → undeploy → 打包；**最後沒有再呼叫 pipeline**
- [ ] 環境沒在跑 → `kde start` → pipeline → 查詢 PVC → undeploy → 打包 → `kde stop`

詢問：
- [ ] 三種狀態的提示內容各不相同，且都說明結束後會恢復原狀
- [ ] 沒帶 `-y`、回答 `n` → 什麼都沒呼叫，回傳 0
- [ ] 沒帶 `-y`、stdin 不是終端 → 拒絕，什麼都沒呼叫，回傳 1

失敗時一定回到原狀：
- [ ] `kde start` 失敗 → 不部署，回傳 1
- [ ] 準備時部署失敗（環境原本沒在跑）→ undeploy（若有部分部署）並 `kde stop`，回傳 1
- [ ] PVC 查詢失敗、或 `DATA_INCLUDE` 為空 → 恢復原狀，回傳 1，沒有打包
- [ ] undeploy 失敗 → 不打包，回傳 1；原本沒在跑的專案仍嘗試恢復原狀
- [ ] **打包或 ORAS 失敗 → 仍然恢復原狀**（專案原本在跑就呼叫 pipeline），最後回傳 1
- [ ] 恢復原狀時部署失敗 → 本機 layout 裡有這份存檔，印出要手動執行的指令，回傳 1

其他：
- [ ] 判定結果（保存與忽略的目錄及理由）有印出來
- [ ] 打包容器以 `--user 0` 執行，tar 參數包含 `--sort=name`、`--numeric-owner`
- [ ] tag 已存在 → 回傳 1，什麼都沒呼叫
- [ ] `--push` → 存檔後呼叫推送，且推送在恢復原狀**之後**；非互動且沒帶 `--push` → 不推送、不詢問

- [ ] 寫失敗的測試 → 實作 → 測試通過 → commit

---

### Task 7：本機存放與保留規則

**Files:** Modify `scripts/utils/project-data.sh`；Test `test/test-project-data-store.sh`

**本機結構：**

```
.kde-data/<env>/<proj>/
├── layout/     OCI layout（oci-layout、index.json、blobs/），所有存檔共用
├── kept        長期保留的 tag，一行一個
└── pushed      已推送的存檔，一行一筆：<tag><TAB><repository>@<digest>
```

**Interfaces（Produces）:**
- `get_project_data_tags <proj>` → 本機的 tag，**由舊到新**排序（依 manifest 的 `KDE_DATA_CREATED_AT`，不要依 tag 字串排序，因為使用者可以自訂 tag）
- `is_project_data_kept <proj> <tag>`、`is_project_data_pushed <proj> <tag>` → `"true"`/`"false"`
- `mark_project_data_kept <proj> <tag>`、`mark_project_data_pushed <proj> <tag> <ref@digest>`
- `delete_project_data <proj> <tag>` → 從 layout 移除該 tag，並**回收不再被任何 manifest 引用的 blob**
- `prune_project_data <proj>` → 保留規則

**保留規則：**
- 常數 `PROJECT_DATA_KEEP_DEFAULT=5`，可用 `KDE_DATA_KEEP` 覆寫
- 只計算**沒有**標記長期保留的存檔。超過上限時，由舊到新逐一詢問「保留或刪除」，直到不超過上限：
  - 詢問時顯示 tag、建立時間、大小，以及是否已推送（已推送者註明「刪除本機副本後仍可從 registry 取回」）
  - 回答保留 → `mark_project_data_kept`，不再計數，繼續詢問下一份
  - 回答刪除 → `delete_project_data`
- stdin 不是終端 → 一律不刪，印警告說明本機已超過上限幾份，以及如何手動處理

**blob 回收是這個 task 的重點：** 多份存檔共用 layer，刪除一個 tag 時，只能刪掉**沒有被其他任何 manifest 引用**的 blob。刪錯會讓其他存檔無法還原。動工時先確認所選 ORAS 版本對 OCI layout 的刪除與回收支援到什麼程度；不支援的部分自己實作（讀 `index.json` 與各 manifest，算出仍被引用的 digest 集合）。需要 `jq` 時放在固定版本的容器裡跑，不要假設主機有 `jq`。

**測試要涵蓋**（可用假的 OCI layout 結構，不需要真的 ORAS）：
- [ ] 六份沒標記的存檔、互動回答「刪除」 → 刪掉最舊的一份
- [ ] 六份存檔、回答「保留」 → 最舊的被標記，接著詢問下一份
- [ ] 已標記保留的不計數，也不被詢問
- [ ] 非互動 → 一份都沒刪，有警告
- [ ] 已推送的存檔在詢問文字中有標示
- [ ] **兩份存檔共用一個 layer，刪除其中一份後，共用的 layer 還在，另一份仍完整**
- [ ] 刪除後，只屬於被刪存檔的 blob 確實不見了
- [ ] 使用者自訂的 tag（例如 `bug-1234`）依建立時間排序，不依字串排序

- [ ] 寫失敗的測試 → 實作 → 測試通過 → commit

---

### Task 8：push

**Files:** Modify `scripts/utils/project-data.sh`；Test `test/test-project-data-push.sh`

**Interfaces（Produces）:**
- `push_project_data <proj> [<tag>]` → 預設推送最新一份
- `write_project_data_ref <project_path> <ref@digest> <tag>` → 寫 `data.env`

**流程：**
1. `get_project_data_repository`（未設定 → 報錯）
2. 確認本機有該 tag
3. 用 ORAS 從本機 layout 複製到 `<repository>:<tag>`，並取得 digest。digest 應與本機 manifest 的 digest 相同；不同就報錯（代表發生了非預期的轉換）
4. `mark_project_data_pushed`
5. `write_project_data_ref` 寫出：

   ```
   KDE_DATA_REF=<repository>@sha256:...
   KDE_DATA_TAG=<tag>
   KDE_DATA_PUSHED_AT=<date -Iseconds>
   ```

   並提示使用者 commit `data.env`，這個 commit 就是能重現此系統的 workspace 版本。

**registry 認證：** 比照 `get_docker_config_opts` 與 commit `4ba869c` 掛載 `~/.docker`，用 `--registry-config` 指定。若 config 裡有 `credsStore` 或 `credHelpers`，印警告：容器內讀不到 credential helper 的認證，請改用 `docker login` 直接存放認證，或在容器內 `oras login`。**不要**把帳密放進指令列參數。

**測試要涵蓋**（stub `docker`）：
- [ ] `KDE_DATA_REPOSITORY` 未設定 → 回傳 1，沒有呼叫 ORAS
- [ ] tag 不存在 → 回傳 1
- [ ] 不帶 tag → 推送最新一份（依建立時間）
- [ ] 成功後 `data.env` 的 `KDE_DATA_REF` 是 `@sha256:` 形式，不是 tag；`pushed` 有記錄
- [ ] ORAS 失敗 → 回傳 1、不寫 `data.env`、不記錄 pushed
- [ ] 沒有 `~/.docker` 時不掛載；config 含 `credsStore` 時印出警告

- [ ] 寫失敗的測試 → 實作 → 測試通過 → commit

---

### Task 9：restore

**Files:** Modify `scripts/utils/project-data.sh`；Test `test/test-project-data-restore.sh`

**Interfaces（Produces）:**
- `resolve_project_data_source <proj>` → 決定要還原哪一份，必要時從 registry 拉進本機 layout，最後 echo 本機 layout 中的 tag
- `restore_project_data <proj>` → 完整流程，回傳 0/1

**取得存檔：**
- `DATA_REF` 為空 → 讀 `data.env` 的 `KDE_DATA_REF`；沒有 → 報錯。以其中的 digest 在本機 layout 尋找；本機沒有 → 從 registry 拉進本機 layout（tag 用 `KDE_DATA_TAG`）
- `DATA_REF` 不含 `/` → 本機 tag；不存在 → 報錯
- `DATA_REF` 含 `/` → registry reference；先看本機有沒有相同 digest，沒有才拉
- 從 registry 拉回來時，確認拉到的 digest 與要求的一致

**流程：**
1. `exit_if_project_data_unsupported`；`exit_if_project_not_exist`（專案目錄與 `project.env` 必須已經存在，也就是 workspace 已經 clone 過來）
2. `exit_if_project_deployed`（**一律檢查**，`-f` 不略過）
3. `resolve_project_data_source`
4. 用 ORAS 從本機 layout 取出到暫存目錄，讀 manifest：
   - `KDE_DATA_FORMAT` 不是 `1` → 報錯
   - `KDE_DATA_PROJECT` 與目前專案不同 → 報錯
   - `KDE_DATA_ENV` 與 `CUR_ENV` 不同 → 警告
   - workspace commit 與目前 `HEAD` 不同 → 警告，並印出兩個 commit
   - code commit 與 repo 目前的 `HEAD` 不同 → 警告，並提示 `git -C <repo> checkout <commit>`
5. 對 manifest 列出的每個 volume：
   - **volume 名稱要驗證**：只允許 `^[A-Za-z0-9._-]+$`，且不可為 `.`、`..`。manifest 可能來自 registry，不能讓它把檔案寫到專案目錄以外
   - 目標目錄不存在或為空 → 直接解包
   - 非空且沒帶 `-f` → 報錯並列出是哪些目錄；**在動任何一個目錄之前先全部檢查完**，避免還原到一半
   - 非空且帶 `-f` → 改名為 `<volume>.bak-<時間戳>` 後再解包
6. 解包在 `KDE_DATA_TAR_IMAGE` 容器內以 root 執行，`tar --numeric-owner -xpf`，`-C` 指向專案目錄
7. 完成後提示：下一步執行 `kde proj deploy <proj>`；若部署後 PVC 卡在 Pending 或資料沒出現，提到 PV 綁定是已知的未決問題（ADR 未決事項 1），k3d 另見 ADR-0002

**測試要涵蓋：**
- [ ] 沒有 `data.env` 也沒給參數 → 回傳 1
- [ ] 專案已部署 → 即使帶 `-f` 也回傳 1，且沒有呼叫 ORAS
- [ ] `data.env` 的 digest 本機已有 → 不連 registry
- [ ] 本機沒有 → 從 registry 拉，之後本機 layout 有這份
- [ ] 本機 tag 不存在 → 回傳 1
- [ ] manifest 的 project 不符 → 回傳 1，且沒有解包
- [ ] commit 不符 → 有警告，流程繼續
- [ ] volume 名稱為 `../x` 或 `a/b` → 回傳 1，且沒有解包
- [ ] 兩個 volume 其中一個目標非空、沒帶 `-f` → 回傳 1，**兩個都沒被動到**
- [ ] 帶 `-f` → 舊目錄改名為 `.bak-*`，內容仍在
- [ ] 解包容器以 `--user 0` 執行，參數含 `--numeric-owner`

- [ ] 寫失敗的測試 → 實作 → 測試通過 → commit

---

### Task 10：list

**Files:** Modify `scripts/utils/project-data.sh`；Test 併入 `test/test-project-data-store.sh` 或另開

- `list_project_data <proj>`：
  - 預設列出本機存檔（由新到舊）：tag、建立時間、大小、是否已推送、是否長期保留，並標示 `data.env` 目前引用的是哪一份（比對 digest）。本機沒有存檔時印「沒有存檔」並回傳 0
  - `--remote`：用 ORAS 列出 registry 上的 tag。repository 不存在時印「沒有存檔」並回傳 0

- [ ] 寫失敗的測試 → 實作 → 測試通過 → commit

---

### Task 11：整合測試（真的 docker、不需要外部 registry）

**Files:** Test `test/test-project-data-integration.sh`

沒有 docker 時印「略過」並 `exit 0`。用本機暫時的 registry 容器（`registry:2`，釘版本）跑完整流程，結束時一定要清掉容器與暫存目錄。

**要驗證：**
- [ ] 建一個假專案，data 目錄內放一個擁有者為 uid 999、權限 `0600` 的檔案（用容器建立）
- [ ] `create_project_data` → 從本機 layout 還原到另一個目錄後，內容、uid/gid、權限、mtime 都相同
- [ ] **確定性**：內容不變時連續存兩次，每個 volume 的 layer digest 相同，本機 `blobs/` 沒有多出重複的 layer
- [ ] 只改其中一個 volume 後再存，只有那個 volume 的 layer digest 改變
- [ ] 推送到暫時的 registry 後，registry 上的 manifest digest 與本機相同
- [ ] 刪掉本機 layout 後，從 registry 還原成功
- [ ] 刪除一份存檔後，與它共用 layer 的另一份仍能完整還原

這個測試是 ADR 決策 10、12「layer 去重」唯一的驗證。如果確定性做不到，回報使用者，不要改用非確定性的做法了事。

- [ ] 寫測試 → 修正實作直到通過 → commit

---

### Task 12：前置驗證（需要使用者協助，可與 Task 1–11 並行）

下列事項無法在本機測試中驗證，**整理成清單交給使用者確認**，不要自行假設結果：

- [ ] `docker.anyong.com.tw` 是否接受非 image 類型的 OCI artifact（`artifactType`）。若不接受，退而包成 `FROM scratch` 的 image；這是設計變更，要先回報使用者
- [ ] registry 與前面 reverse proxy 的單一 layer 大小上限、上傳 timeout，能否承受數 GB 的 layer
- [ ] 存檔用的 repository 路徑與權限（客戶環境的存檔應限制存取對象）
- [ ] 對一個沒在跑的 kind 專案（以及環境也沒在跑的情況）執行 `save`，確認判定結果正確，且結束後專案與環境都回到原本的狀態
- [ ] 一次真實流程：在 VM A 對某個在跑的 kind 專案執行 `save --push`（確認服務有被停止再部署回去）→ commit `data.env`；在 VM B clone workspace → `kde start` → `restore` → `deploy`，確認資料正確出現。**這一步會實際碰到 ADR 未決事項 1（PV 綁定）**，請記錄觀察到的現象回報使用者

---

### Task 13：文件與範本

依 `CLAUDE.md`〈Updating Documentation〉的要求，全部都要更新：

- [ ] `templates/init/.gitignore`：加上 `/.kde-data`（前導斜線是必要的，理由同檔案中 `/.openclaw*` 的註解）
- [ ] `scripts/project/command.sh` 的 `show_help()`（Task 1 已加，這裡確認措辭）
- [ ] `docs/core/project.md`：新增 data 一節，含 `KDE_DATA_REPOSITORY`、`KDE_DATA_EXCLUDE`、`KDE_DATA_KEEP`、`data.env`、`.kde-data/` 的說明，以及「只支援 kind/k3d」、「data 以叢集的 PVC 為準，PVC 目錄是 git repo 就當成 code」、「save 會依原本的狀態停止服務或先部署，結束後恢復原狀」、「pipeline 部署時不可以再次 init」、「credential helper 限制」
- [ ] `docs/core/workspace.md`：資料夾結構加上 `.kde-data/` 與專案目錄下的 `data.env`；說明前者要 gitignore、後者要進版控。**既有 workspace 需要手動在 `.gitignore` 加上 `/.kde-data`**，要寫清楚
- [ ] `docs/core/quick-reference.md` 與 `.claude/skills/kde-usage/references/quick-reference.md`：**兩份一起改**，改完 diff 兩者確認一致
- [ ] `.claude/skills/kde-usage/SKILL.md`
- [ ] `CLAUDE.md` 的測試表格：新增一列 project data，列出新的測試檔
- [ ] 確認 `templates/init/.gitignore` 沒有把 `data.env` 排除（目前的規則不會，但要確認）

---

## 完成條件

- `for t in test/test-*.sh; do bash "$t"; done` 全部通過（需要時先 `export KDE_SCRIPTS_PATH="$PWD/scripts"`）
- Task 12 的清單已交給使用者，並附上目前能確認與不能確認的項目
- 回報時列出所有偏離本計畫的地方與理由
