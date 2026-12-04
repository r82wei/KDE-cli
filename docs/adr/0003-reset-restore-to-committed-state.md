# ADR-0003：`kde reset` 改為把環境還原成剛 clone workspace 時的樣子

- **狀態**：已接受（2026-12-04）
- **範圍**：`kde reset <env>` 的行為，以及 `kde init` 建立 git repo。
- **相關**：[ADR-0001](0001-project-data-oci-artifact.md)（`.gitignore` 決定定義與狀態，位於分支 `docs/project-snapshot-adr`）；`docs/requirements/09-gaps.md` 的 GAP-12、GAP-14、GAP-20。

## 背景

### 現在的 `kde reset`

`scripts/reset/command.sh` 用**檔名**決定刪什麼：

1. 停止環境
2. 刪除 `environments/<env>/` 底下除了 `namespaces/` 與 `*.template.yaml` 以外的**所有**東西
3. 詢問是否保留 `namespaces/`；不保留就 `rm -rf` 整個環境目錄

問題：

- **會刪掉進版控的定義**：第 2 步連 `k8s.env`、`init.sh` 一起刪。它們是環境的定義，不是狀態
- **選「不保留」會刪掉所有專案定義**：`project.env`、pipeline 腳本、`values.yaml` 跟 PVC 資料一起消失
- **檔名清單與 `.gitignore` 是兩套規則**：workspace 的 `.gitignore` 已經區分了定義與狀態（ADR-0001），reset 卻另外維護一份清單，兩者會漂移
- **權限**：PVC 內的檔案可能屬於其他 uid（例如 mysql 為 999），以主機使用者 `rm -rf` 會失敗
- 頂層 help 的描述與實際行為不符（GAP-12）；外部 K8s 環境的文件說不支援 reset，程式碼卻沒擋（GAP-14）

### reset 應該是「還原」，不是「刪除」

workspace 是 git repo，commit 記錄的就是環境與專案的定義。被 `.gitignore` 排除的，是在這台機器上產生的狀態（kubeconfig、pki、`.env`、PVC 資料、code repo）。

所以「重置環境」最自然的定義是：**讓環境目錄回到剛 clone workspace 時的樣子**。定義由 git 決定要留什麼，不需要另外的清單。

## 決策

### reset 的定義

1. **`kde reset <env>` 把 `environments/<env>/` 還原成 workspace 目前 commit 的樣子**，等同剛 clone 下來的狀態。範圍只限這個環境目錄，不動 workspace 的其他地方。
2. **workspace 必須是 git repo**。不是 git repo 時報錯，提示執行 `git init`（或 `kde init`），不提供替代做法。
3. 不再詢問「是否保留 namespaces」。專案定義已經 commit，還原後自然留下；PVC 資料與 code repo 屬於狀態，一律清除。

### 流程

4. 環境在跑就先停止（`kde stop` 會刪除節點容器，叢集隨之消失）。
5. **先預覽，分三類列出與 commit 不同的東西**：

   | 類別 | 例子 | 處理 |
   |---|---|---|
   | **被 ignore 的狀態** | kubeconfig、pki、`.env`、`kind-config.yaml`、PVC 資料、專案的 code repo | 刪除。這就是 reset 本身，使用者確認後執行 |
   | **還沒 `git add` 的檔案** | 剛寫好的 `deploy.sh`、新專案的 `project.env` | **詢問使用者**是否刪除 |
   | **已追蹤但被修改或刪除的檔案** | 改過但還沒 commit 的 `project.env`、`values.yaml` | **詢問使用者**是否還原成 commit 的版本 |

   第二、三類是使用者的工作成果，刪了救不回來，所以由使用者自己決定。

6. **預覽時明確警告救不回來的東西**：
   - **code repo 裡沒 commit 或沒 push 的修改**：逐一檢查每個 repo，列出有這種情況的。code repo 是巢狀的 git repo，reset 會連同它一起刪除
   - **PVC 資料**：`kde proj data` 實作後，提示可以先用 `kde proj data <proj> save` 保存
   - **`.env`**：port 等本機設定下次啟動時要重新輸入

7. **刪除在容器內以 root 執行**，避免 PVC 內其他 uid 的檔案刪不掉。被刪除的路徑必須都在 `environments/<env>/` 底下；還原已追蹤的檔案則用 `git restore`，在主機上執行。

### `kde init` 建立 git repo

8. **`kde init` 在 workspace 還不是 git repo 時執行 `git init`**，讓新建立的 workspace 一開始就符合 reset 的前提。已經是 git repo（包括位於上層 repo 之內）時不動。
9. **`kde init` 只做 `git init`，不自動建立第一個 commit**。commit 的作者與內容應由使用者決定。在第一個 commit 之前，環境目錄裡的所有東西都會被當成「還沒 `git add`」，reset 會逐一詢問。

### 非互動環境與外部 K8s

10. **非互動環境**（GAP-20）：
    - 沒帶 `-y` 時拒絕，不等待輸入
    - 帶 `-y` 時只處理第一類（被 ignore 的狀態）；第二、三類一律保留
    - 要在非互動環境處理第二類，另外帶 `--untracked`；第三類帶 `--modified`
    - 互動環境下也可以帶這兩個旗標，代表該類不再詢問、直接處理
11. **外部 K8s 環境（`ENV_TYPE=k8s`）拒絕 reset**（GAP-14）：還原會刪掉使用者提供的 kubeconfig，而且叢集不在本機，reset 沒有意義。與既有文件「外部 K8s 不支援 reset」一致。

## 考慮過的選項

| 選項 | 結論 | 理由 |
|---|---|---|
| 維持檔名清單，把 `k8s.env`、`init.sh` 加進保留清單 | 不採用 | 仍是與 `.gitignore` 平行的第二套規則；使用者自己加的定義檔（例如 `!` 加回來的目錄）不會被保留 |
| 只刪被 ignore 的狀態（`git clean -X`），其餘不動 | 不採用 | 不是完整的還原；沒 `git add` 與被修改的檔案會留下，環境不等於剛 clone 時的樣子 |
| 三類全部直接還原，不詢問 | 不採用 | 沒 `git add` 的檔案與未 commit 的修改是使用者的工作成果，刪了救不回來 |
| 保留 code repo（`git clean` 預設不刪巢狀 repo） | 不採用 | 與「還原成剛 clone 時的樣子」不符；改為預覽時警告有未 commit／未 push 修改的 repo |
| **以 git 判定，三類分別處理，第二、三類詢問使用者** | **採用** | 規則只有一套（git）；reset 的結果可預期；使用者的工作成果由使用者決定 |

## 影響

**正面**

- 不會再誤刪 `k8s.env`、`init.sh` 等進版控的定義，也不會因為選錯選項而失去所有專案定義
- reset 後的環境與剛 clone 下來的一致，可預期、可重現
- 規則跟著 `.gitignore` 走，使用者用 `!` 加回來的目錄自動被視為定義

**負面與風險**

- **code repo 會被刪除**：比現在「保留 namespaces」選項更激進。靠預覽與逐一警告未 commit／未 push 的 repo 降低風險
- **PVC 資料一律清除**：沒有「保留資料」的選項。需要保留時，先用 `kde proj data save`（ADR-0001）
- **workspace 必須是 git repo**：既有不是 git repo 的 workspace 會無法 reset，要先 `git init`
- **`.env` 被清除**：port 等本機設定要重新輸入
- 需要在 `docs/core/`、quick-reference、skill、`kde.sh` 的 help 說明新行為，並修正 GAP-12 的描述
