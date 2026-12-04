# kde proj snapshot 子命令 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 新增 `kde proj snapshot`，把專案的 data PVC 目錄打包成 OCI artifact 推到 registry，並能在另一台 VM 的同一個 workspace 拉回來還原。workspace 裡只記錄 artifact 的 `repository@digest`。

**Architecture:** 比照 `kde openclaw` 的兩層結構：`scripts/project/command.sh` 只加一個 `snapshot)` 分支做分派，`scripts/utils/snapshot.sh` 承載全部邏輯並可被測試 source。打包／解包在一個帶 GNU tar 的容器裡以 root 執行（PVC 內的檔案屬於各服務的 uid，主機使用者讀不到）；推送／拉取用 ORAS 官方容器。

**Tech Stack:** Bash（`set -eo pipefail`）、Docker（DooD）、ORAS、GNU tar + gzip。

**Design:** [`docs/adr/0001-system-snapshot-oci-artifact.md`](../../adr/0001-system-snapshot-oci-artifact.md)。**先讀 ADR**，它說明了為什麼只帶 data、為什麼用 digest、為什麼要停服務。

## 指令介面

```
kde proj snapshot <proj> push    [-t|--tag <tag>] [-f|--force]
kde proj snapshot <proj> restore [<ref>] [-f|--force]
kde proj snapshot <proj> list
kde proj snapshot -h
```

| action | 行為 |
|---|---|
| `push` | 檢查專案未部署 → 找出 data 目錄 → 打包 → 推到 registry → 把 `ref@digest` 寫進 `snapshot.env` |
| `restore` | 未指定 `<ref>` 時讀 `snapshot.env` → 檢查專案未部署、目標目錄為空 → 拉取 → 比對 commit 並警告 → 解包 |
| `list` | 列出該專案 repository 下的 tag |

`-f` 在 `push` 時略過「專案未部署」的檢查；在 `restore` 時允許覆蓋非空的目標目錄（先改名備份，不刪除）。

## 本計畫自行決定、未經使用者討論的事項

下列細節是撰寫計畫時為了能夠實作而定下的。**動工前請先跟使用者確認**；使用者若有不同決定，以使用者為準並更新本節。

1. 指令名稱與形式：`kde proj snapshot <proj> <action>`（沿用 `COMMAND=$1 PROJECT_NAME=$2` 的分派方式）。
2. 引用檔名為專案目錄下的 `snapshot.env`（進版控）。
3. registry 位置由變數 `KDE_SNAPSHOT_REPOSITORY` 指定（建議寫在 `kde.env`，可在 `project.env` 覆寫），**沒有預設值**，未設定時報錯。
4. 完整 reference：`${KDE_SNAPSHOT_REPOSITORY}/${CUR_ENV}/${PROJECT_NAME}:<tag>`，tag 預設 `$(date +%Y%m%d-%H%M%S)`。
5. data 目錄的判定規則（見 Task 3）。
6. 壓縮用 gzip 而不是 zstd：GNU tar 與 gzip 在 debian slim 映像裡就有，不需要額外安裝。
7. 還原時遇到非空目錄，`-f` 會把它改名成 `<dir>.bak-<時間戳>`，不刪除。
8. 版本不符（workspace commit、code commit）只警告，不阻擋、不自動 checkout。

## 不在範圍內

- PV/PVC 綁定問題（ADR 未決事項 1）。`restore` 只負責把目錄放回去，之後由使用者照常 `kde proj deploy`。
- 把未 commit 的 code diff 帶進快照（只記錄 dirty 旗標）。
- 不停機快照、保留與清理規則、本機檔案（OCI layout）匯出匯入。
- 外部 K8s（`ENV_TYPE=k8s`）：PVC 不在 workspace 裡，直接報錯不支援。

## Global Constraints

- 程式碼註解與使用者訊息一律使用**繁體中文**。
- `kde.sh` 與 `scripts/` 底下的檔案在 `set -eo pipefail` 下執行。被 `kde.sh` source 的檔案中，可能回傳非零的呼叫要用 `|| rc=$?` 承接，不可寫成 `cmd; rc=$?`。
- 函式命名：`is_*()` 回傳字串 `"true"`/`"false"`（不是退出碼）；`get_*()` 回傳值；`create_*()`/`push_*()`/`restore_*()` 為動作。
- 映像要用固定版本的 tag，不可用 `latest`：同一份設定在不同時間要拉到同一個映像（見 `docs/requirements/09-gaps.md` GAP-17）。
- 新映像變數比照 `kde.sh:204-243` 的寫法：未設定時給預設值並寫入 `kde.env`。
- 測試一律 stub 掉 `docker` 與 `kubectl`，不得真的啟動容器；唯一例外是 Task 9 的整合測試，且必須在沒有 docker 時自動略過。
- 測試檔放 `test/`，執行方式 `bash test/<name>.sh`，自行印出通過／失敗統計並在失敗時 `exit 1`。
- **有開 `set -e` 的測試檔，斷言一律要包在 `if` 裡**。裸露的 `grep -q` 或 `[[ ... ]]` 失敗會直接中止腳本，後面的測試不會跑，迴歸會被無聲吞掉。
- 參考寫法：`scripts/utils/openclaw.sh` 的備份／還原段落（`create_openclaw_backup`、`restore_openclaw_backup`，約 900–1080 行）處理過同類問題：manifest 放在封包最前面、同一秒撞名、還原時清空目錄內容而不是刪除目錄本身。`test/test-openclaw-backup.sh` 是測試寫法的範本。

## 現有程式碼中會用到的東西

| 名稱 | 位置 | 用途 |
|---|---|---|
| `KDE_PATH`、`ENVIROMENTS_PATH`、`VOLUMES_DIR`、`CUR_ENV` | `kde.sh` | 專案目錄 = `${ENVIROMENTS_PATH}/${CUR_ENV}/${VOLUMES_DIR}/${PROJECT_NAME}` |
| `ENV_TYPE` | 環境的 `k8s.env` | `kind` / `k3d` / `k8s` |
| `check_project_name`、`exit_if_project_not_exist`、`load_project_env` | `scripts/utils/project.sh` | 專案名稱選單、存在檢查、載入 `project.env` |
| `git_repo_name` | `scripts/utils/project.sh:220` | 由 `GIT_REPO_URL` 推得 repo 目錄名 |
| `is_env_running` | `scripts/utils/environment/k8s.sh:30` | 環境是否在跑 |
| `exec_script_in_deploy_env` | `scripts/utils/environment/k8s.sh:307` | 在 deploy-env 容器裡跑 kubectl |
| `get_docker_config_opts` | `scripts/utils/environment/k8s.sh:355` | 掛載 `~/.docker` 的既有做法 |

注意：專案的 repo 目錄名在 `deploy.sh` 裡常寫成 `REPO_DIR`（預設 `basename -s .git ${GIT_REPO_URL}`），可以在 `project.env` 覆寫。判定 code 目錄時要先看 `REPO_DIR`，再退回 `git_repo_name`。

---

### Task 1：參數解析、說明文字、映像變數

**Files:**
- Create: `scripts/utils/snapshot.sh`
- Modify: `scripts/project/command.sh`（`show_help()` 加一行；`case` 加 `snapshot)` 分支）
- Modify: `kde.sh`（新增 `ORAS_IMAGE`、`KDE_SNAPSHOT_TAR_IMAGE` 的預設值）
- Test: `test/test-snapshot-args.sh`

**Interfaces（Produces）:**
- `show_snapshot_help()`
- `parse_snapshot_args "$@"` → `0` 成功 / `1` 參數錯誤 / `2` 已顯示說明。回填全域變數：
  - `SNAPSHOT_ACTION`：`push|restore|list`
  - `SNAPSHOT_TAG`：字串，空字串代表用預設
  - `SNAPSHOT_REF`：字串（`restore` 的位置參數），空字串代表讀 `snapshot.env`
  - `SNAPSHOT_FORCE`：`true`/`false`
- `is_valid_snapshot_tag <tag>` → `"true"`/`"false"`，規則同 OCI tag：`^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}$`

**映像預設值：**
- `ORAS_IMAGE`：`ghcr.io/oras-project/oras:v<版本>`。**動工時查最新穩定版並釘死**，在 commit message 註明查詢日期。
- `KDE_SNAPSHOT_TAR_IMAGE`：`debian:<版本>-slim`，同樣釘死版本。需要 GNU tar（要用 `--sort=name`，busybox tar 不支援，所以不能用 alpine）。

**測試要涵蓋：**
- [ ] 無 action、`-h`、`--help` → 回傳 2
- [ ] 未知 action、未知旗標 → 回傳 1
- [ ] `push -t abc` / `push --tag abc` → `SNAPSHOT_TAG=abc`
- [ ] `push -t 'a/b'`、`push -t '-x'`、長度 129 的 tag → 回傳 1
- [ ] `restore` 不帶 ref → `SNAPSHOT_REF` 為空；`restore reg/x@sha256:...` → 帶入
- [ ] `-f` 在 `push`、`restore` 都設 `SNAPSHOT_FORCE=true`；預設 `false`
- [ ] `list` 帶 `-t` → 回傳 1（`list` 不吃旗標）

- [ ] 寫失敗的測試 → 實作 → 測試通過 → commit

---

### Task 2：前置檢查（環境類型與 registry 設定）

**Files:** Modify `scripts/utils/snapshot.sh`；Test `test/test-snapshot-preflight.sh`

**Interfaces（Produces）:**
- `exit_if_snapshot_unsupported` → `ENV_TYPE` 不是 `kind`/`k3d` 時印錯誤並回傳 1。訊息要說明原因：外部 K8s 的 PVC 不在 workspace 目錄裡。
- `get_snapshot_repository <proj>` → echo `${KDE_SNAPSHOT_REPOSITORY}/${CUR_ENV}/<proj>`（去掉 `KDE_SNAPSHOT_REPOSITORY` 結尾的 `/`）。未設定時印錯誤（附上該寫在哪個檔案的提示）並回傳 1。

**測試要涵蓋：**
- [ ] `ENV_TYPE=kind`、`k3d` 通過；`k8s`、空字串失敗
- [ ] `KDE_SNAPSHOT_REPOSITORY` 未設定 → 失敗；有結尾 `/` 時不會產生 `//`

- [ ] 寫失敗的測試 → 實作 → 測試通過 → commit

---

### Task 3：找出 data 目錄

這是最需要小心的一步：漏掉 data 目錄會讓快照不完整，多抓了則會把 code 或快取一起打包。

**Files:** Modify `scripts/utils/snapshot.sh`；Test `test/test-snapshot-volumes.sh`

**Interfaces（Produces）:**
- `get_snapshot_volume_dirs <project_path>` → 每行一個目錄名（相對於專案目錄，不含路徑），依名稱排序。

**判定規則（依序）：**
1. 若 `project.env` 設了 `KDE_SNAPSHOT_VOLUMES`（逗號分隔），**只用這份清單**，不做自動判定。清單中的目錄不存在時報錯。
2. 否則取專案目錄下的**第一層子目錄**，排除：
   - 以 `.` 開頭的目錄（`.npm`、`.cache` 等快取，屬於衍生物）
   - code 目錄：`${REPO_DIR}`，未設定時用 `git_repo_name ${GIT_REPO_URL}`
   - 被 workspace git 追蹤的目錄，也就是 `.gitignore` 用 `!` 加回來的環境定義（例如 `k8s-yaml`、`docs`、`dockerfiles`）。判定方式：`git -C "${KDE_PATH}" ls-files -- "<相對路徑>"` 有輸出就排除
   - 名稱符合 `*.bak-*` 的目錄（Task 7 還原時產生的備份）
3. workspace 不是 git repo 時，跳過「被追蹤」這條規則並印一行警告。

**測試要涵蓋**（在 `/tmp` 底下建假 workspace，用真的 `git init`）：
- [ ] 一般情況：`aio/`（code）、`mysql-data/`、`mongodb-data/`、`.npm/` → 只回傳兩個 data 目錄，且排序正確
- [ ] 設了 `REPO_DIR=src` 時排除 `src/` 而不是 `aio/`
- [ ] 被 git 追蹤的 `k8s-yaml/` 被排除；未追蹤的同名結構不被排除
- [ ] `KDE_SNAPSHOT_VOLUMES=mysql-data` 時只回傳它；清單中的目錄不存在 → 回傳 1
- [ ] `mysql-data.bak-20261204-120000/` 被排除
- [ ] 沒有任何 data 目錄 → 輸出為空，回傳 0（由呼叫端決定要不要報錯）
- [ ] 目錄名含空白時不會被拆開

- [ ] 寫失敗的測試 → 實作 → 測試通過 → commit

---

### Task 4：manifest

**Files:** Modify `scripts/utils/snapshot.sh`；Test `test/test-snapshot-manifest.sh`

**Interfaces（Produces）:**
- 常數 `SNAPSHOT_MANIFEST_NAME=kde-snapshot-manifest`（檔名不以 `.` 開頭，理由同 `openclaw.sh:29` 的註解）
- `write_snapshot_manifest <project_path> <out_file> <volumes...>` → 寫出 `KEY=VALUE` 檔：

```
KDE_SNAPSHOT_FORMAT=1
KDE_SNAPSHOT_ENV=<CUR_ENV>
KDE_SNAPSHOT_PROJECT=<proj>
KDE_SNAPSHOT_CREATED_AT=<date -Iseconds>
KDE_SNAPSHOT_WORKSPACE_COMMIT=<sha 或空字串>
KDE_SNAPSHOT_WORKSPACE_DIRTY=<true|false>
KDE_SNAPSHOT_CODE_COMMIT=<sha 或空字串>
KDE_SNAPSHOT_CODE_DIRTY=<true|false>
KDE_SNAPSHOT_VOLUMES=<逗號分隔>
```

- `read_snapshot_manifest <file> <key>` → echo 值，讀不到回傳空字串。不可用 `source`，manifest 來自 registry，屬於不受信任的輸入。

**dirty 的判定：**
- workspace：`git -C "${KDE_PATH}" status --porcelain` 有輸出即為 dirty
- code：`git -C "<repo 目錄>" status --porcelain` 有輸出即為 dirty
- 不是 git repo → commit 為空字串、dirty 為 `false`

**push 時遇到 dirty 要警告**（不阻擋）：workspace dirty 代表快照對應的環境定義沒被釘住；code dirty 代表未 commit 的修改不會被帶走。

**測試要涵蓋：**
- [ ] 乾淨的 workspace 與 repo：commit 正確、dirty 為 `false`
- [ ] 修改一個被追蹤的檔案後 dirty 為 `true`
- [ ] repo 目錄不存在：`CODE_COMMIT` 為空，不報錯
- [ ] `read_snapshot_manifest` 讀到正確值；值裡有 `=` 時完整保留；不存在的 key 回傳空字串
- [ ] 惡意內容（例如 `KDE_SNAPSHOT_ENV=$(touch /tmp/pwned)`）不會被執行

- [ ] 寫失敗的測試 → 實作 → 測試通過 → commit

---

### Task 5：一致性檢查（專案必須未部署）

**Files:** Modify `scripts/utils/snapshot.sh`；Test `test/test-snapshot-guard.sh`

**Interfaces（Produces）:**
- `is_project_deployed <proj>` → `"true"`/`"false"`
  - 環境沒在跑（`is_env_running` 為 `false`）→ `"false"`：沒有東西在寫入
  - 環境在跑：namespace 存在且有任何 Pod（不論狀態）→ `"true"`
- `exit_if_project_deployed <proj>` → 已部署時印錯誤並回傳 1，提示先執行 `kde proj undeploy <proj>`，或用 `-f` 略過（並說明略過的風險：運行中的 DB 檔案可能不一致）

用 stub 的 `kubectl`／`docker` 測試，不要真的連叢集。查 Pod 的方式比照專案其他地方怎麼在 deploy-env 容器裡跑 kubectl（`exec_script_in_deploy_env`），不要假設主機有 kubectl（見 GAP-04）。

**測試要涵蓋：**
- [ ] 環境沒在跑 → `false`
- [ ] namespace 不存在 → `false`
- [ ] namespace 存在但沒有 Pod → `false`
- [ ] 有 Pod（含 `Terminating`）→ `true`

- [ ] 寫失敗的測試 → 實作 → 測試通過 → commit

---

### Task 6：push

**Files:** Modify `scripts/utils/snapshot.sh`；Test `test/test-snapshot-push.sh`

**Interfaces（Produces）:**
- `pack_snapshot_volume <project_path> <volume> <out_dir>` → 產生 `<out_dir>/<volume>.tar.gz`
- `push_snapshot <proj>` → 完成整個流程，回傳 0/1
- `write_snapshot_ref <project_path> <ref@digest> <tag>` → 寫 `snapshot.env`

**流程：**
1. `exit_if_snapshot_unsupported`、`get_snapshot_repository`
2. `SNAPSHOT_FORCE` 不是 `true` 時 `exit_if_project_deployed`
3. `get_snapshot_volume_dirs`；結果為空 → 報錯（沒有可打包的 data）
4. 印出將打包的目錄與各自大小，讓使用者看到判定結果
5. 建立暫存目錄（`mktemp -d`），寫 manifest（manifest 會先給 Task 4 的 dirty 警告）
6. 逐一打包：在 `KDE_SNAPSHOT_TAR_IMAGE` 容器內以 root 執行。**打包結果必須是確定性的**，內容沒變時 layer digest 要相同，去重才會生效：

   ```bash
   tar --sort=name --numeric-owner --format=posix \
       --pax-option=exthdr.name=%d/PaxHeaders/%f,delete=atime,delete=ctime \
       -C <project_path> -cf - <volume> | gzip -n > <out>.tar.gz
   ```

   保留檔案的 uid/gid/權限/mtime（還原後 mysql 等服務要能讀），但去掉 atime/ctime；`gzip -n` 不寫入檔名與時間戳。
7. 用 ORAS 推送。manifest 和每個 `.tar.gz` 各是一個 layer：
   - `--artifact-type application/vnd.kde.snapshot.v1`
   - manifest：media type `application/vnd.kde.snapshot.manifest.v1`
   - volume：`application/vnd.oci.image.layer.v1.tar+gzip`，檔名（`org.opencontainers.image.title`）即 `<volume>.tar.gz`
   - 用 `--format json`（或該版本對應的輸出選項）取得 digest，不要去解析人看的文字輸出
8. `write_snapshot_ref` 寫出：

   ```
   KDE_SNAPSHOT_REF=<repository>@sha256:...
   KDE_SNAPSHOT_TAG=<tag>
   KDE_SNAPSHOT_CREATED_AT=<date -Iseconds>
   ```

   並提示使用者 commit `snapshot.env`，這個 commit 就是能重現此系統的 workspace 版本。
9. 不論成功失敗都清掉暫存目錄。容器以 root 寫出的檔案，主機使用者可能刪不掉：在容器內刪，或打包時直接把輸出 `chown` 回 `$(id -u):$(id -g)`。

**registry 認證：** 把 `~/.docker/config.json` 唯讀掛進 ORAS 容器並用 `--registry-config` 指定。若檔案裡有 `credsStore` 或 `credHelpers`，印警告：容器內讀不到 credential helper 的認證，請改用 `docker login` 直接存放認證，或在容器內 `oras login`。**不要**把帳密放進指令列參數。

**檔案擁有權：** 打包容器要讀 PVC 目錄（擁有者可能是 uid 999 等），所以用 `--user 0`。ORAS 容器只讀暫存目錄，可用主機使用者的 uid 執行。

**測試要涵蓋**（stub `docker`，記錄每次呼叫的參數）：
- [ ] 已部署且沒帶 `-f` → 不呼叫任何 `docker run`，回傳 1
- [ ] 打包容器以 `--user 0` 執行，掛載專案目錄，tar 參數包含 `--sort=name`、`--numeric-owner`
- [ ] 每個 volume 打包一次；ORAS push 收到 manifest 加上每個 volume 的檔案
- [ ] 推送成功後 `snapshot.env` 的 `KDE_SNAPSHOT_REF` 是 `@sha256:` 形式，不是 tag
- [ ] ORAS 失敗 → 回傳 1、不寫 `snapshot.env`、暫存目錄被清掉
- [ ] 沒有 `~/.docker/config.json` 時不掛載（比照 `test/test-docker-config-mount.sh` 的檢查）
- [ ] config 含 `credsStore` 時印出警告

- [ ] 寫失敗的測試 → 實作 → 測試通過 → commit

---

### Task 7：restore

**Files:** Modify `scripts/utils/snapshot.sh`；Test `test/test-snapshot-restore.sh`

**Interfaces（Produces）:**
- `get_snapshot_ref <project_path>` → `SNAPSHOT_REF` 有值就用它，否則讀 `snapshot.env` 的 `KDE_SNAPSHOT_REF`；都沒有則報錯
- `restore_snapshot <proj>` → 完成整個流程，回傳 0/1

**流程：**
1. `exit_if_snapshot_unsupported`；`exit_if_project_not_exist`（專案目錄與 `project.env` 必須已經存在，也就是 workspace 已經 clone 過來）
2. `exit_if_project_deployed`（restore **一律檢查**，`-f` 不略過這項：對運行中的服務抽換資料一定會出問題）
3. ORAS pull 到暫存目錄
4. 讀 manifest：
   - `KDE_SNAPSHOT_FORMAT` 不是 `1` → 報錯
   - `KDE_SNAPSHOT_PROJECT` 與目前專案不同 → 報錯
   - `KDE_SNAPSHOT_ENV` 與 `CUR_ENV` 不同 → 警告
   - workspace commit 與目前 `HEAD` 不同 → 警告，並印出兩個 commit
   - code commit 與 repo 目前的 `HEAD` 不同 → 警告，並提示 `git -C <repo> checkout <commit>`
5. 對 manifest 列出的每個 volume：
   - **volume 名稱要驗證**：只允許 `^[A-Za-z0-9._-]+$`，且不可為 `.`、`..`。manifest 來自 registry，不能讓它把檔案寫到專案目錄以外
   - 目標目錄不存在或為空 → 直接解包
   - 非空且沒帶 `-f` → 報錯並列出是哪些目錄；**在動任何一個目錄之前先全部檢查完**，避免還原到一半
   - 非空且帶 `-f` → 改名為 `<volume>.bak-<時間戳>` 後再解包
6. 解包在 `KDE_SNAPSHOT_TAR_IMAGE` 容器內以 root 執行，`tar --numeric-owner -xpf`，`-C` 指向專案目錄
7. 完成後提示：下一步執行 `kde proj deploy <proj>`；若部署後 PVC 卡在 Pending 或資料沒出現，提到 PV 綁定是已知的未決問題（ADR 未決事項 1）

**測試要涵蓋：**
- [ ] 沒有 `snapshot.env` 也沒給 ref → 回傳 1
- [ ] 專案已部署 → 即使帶 `-f` 也回傳 1，且沒有呼叫 ORAS
- [ ] manifest 的 project 不符 → 回傳 1，且沒有解包
- [ ] commit 不符 → 有警告，流程繼續
- [ ] volume 名稱為 `../x` 或 `a/b` → 回傳 1，且沒有解包
- [ ] 兩個 volume 其中一個目標非空、沒帶 `-f` → 回傳 1，**兩個都沒被動到**
- [ ] 帶 `-f` → 舊目錄改名為 `.bak-*`，內容仍在
- [ ] 解包容器以 `--user 0` 執行，參數含 `--numeric-owner`

- [ ] 寫失敗的測試 → 實作 → 測試通過 → commit

---

### Task 8：list

**Files:** Modify `scripts/utils/snapshot.sh`；Test 併入 `test/test-snapshot-push.sh` 或另開

- `list_snapshots <proj>` → 用 ORAS 列出 `get_snapshot_repository` 的 tag。repository 不存在時印「沒有快照」並回傳 0。
- 若 `snapshot.env` 存在，另外標示目前 workspace 引用的是哪一個（比對 digest；ORAS 列 tag 時拿不到 digest 的話，至少標示 `KDE_SNAPSHOT_TAG`）。

- [ ] 寫失敗的測試 → 實作 → 測試通過 → commit

---

### Task 9：整合測試（真的 docker、不需要 registry）

**Files:** Test `test/test-snapshot-integration.sh`

沒有 docker 時印「略過」並 `exit 0`。用本機暫時的 registry 容器（`registry:2`，釘版本）跑完整流程，結束時一定要清掉容器。

**要驗證：**
- [ ] 建一個假專案，data 目錄內放一個擁有者為 uid 999、權限 `0600` 的檔案（用容器建立）
- [ ] `push` → `restore` 到另一個目錄後，內容、uid/gid、權限、mtime 都相同
- [ ] **確定性**：內容不變時連續 `push` 兩次，每個 volume 的 layer digest 相同
- [ ] 只改其中一個 volume 後再 `push`，只有那個 volume 的 layer digest 改變

這個測試是 ADR 第 3 點「layer 去重」唯一的驗證。如果確定性做不到，回報使用者，不要改用非確定性的做法了事。

- [ ] 寫測試 → 修正實作直到通過 → commit

---

### Task 10：前置驗證（需要使用者協助，可與 Task 1–9 並行）

下列事項無法在本機測試中驗證，**整理成清單交給使用者確認**，不要自行假設結果：

- [ ] `docker.anyong.com.tw` 是否接受非 image 類型的 OCI artifact（`artifactType`）。若不接受，退而包成 `FROM scratch` 的 image；這是設計變更，要先回報使用者
- [ ] registry 與前面 reverse proxy 的單一 layer 大小上限、上傳 timeout，能否承受數 GB 的 layer
- [ ] 快照用的 repository 路徑與權限（客戶環境的快照應限制存取對象）
- [ ] 一次真實流程：在 VM A 對某專案 `undeploy` → `push` → commit `snapshot.env`；在 VM B clone workspace → `kde start` → `restore` → `deploy`，確認資料正確出現。**這一步會實際碰到 ADR 未決事項 1（PV 綁定）**，請記錄觀察到的現象回報使用者

---

### Task 11：文件

依 `CLAUDE.md`〈Updating Documentation〉的要求，全部都要更新：

- [ ] `scripts/project/command.sh` 的 `show_help()`（Task 1 已加，這裡確認措辭）
- [ ] `docs/core/project.md`：新增 snapshot 一節，含 `KDE_SNAPSHOT_REPOSITORY`、`KDE_SNAPSHOT_VOLUMES`、`snapshot.env` 的說明，以及「只支援 kind/k3d」、「要先 undeploy」、「credential helper 限制」
- [ ] `docs/core/workspace.md`：資料夾結構加上 `snapshot.env`；說明它要進版控
- [ ] `docs/core/quick-reference.md` 與 `.claude/skills/kde-usage/references/quick-reference.md`：**兩份一起改**，改完 diff 兩者確認一致
- [ ] `.claude/skills/kde-usage/SKILL.md`
- [ ] `CLAUDE.md` 的測試表格：新增一列 snapshot，列出新的測試檔
- [ ] 確認 `templates/init/.gitignore` 沒有把 `snapshot.env` 排除（目前的規則不會，但要確認）

---

## 完成條件

- `for t in test/test-*.sh; do bash "$t"; done` 全部通過（需要時先 `export KDE_SCRIPTS_PATH="$PWD/scripts"`）
- Task 10 的清單已交給使用者，並附上目前能確認與不能確認的項目
- 回報時列出所有偏離本計畫的地方與理由
