# ADR-0004：PV 集中到專案的 `volumes/` 目錄，code repo 以 symlink 掛入

- **狀態**：已接受（2026-12-07）
- **範圍**：kind / k3d 環境的 local-path StorageClass、PV 在主機上的位置，以及 code repo 如何以 PV 掛進 Pod。外部 K8s（`ENV_TYPE=k8s`）不受影響。
- **相關**：[ADR-0001](0001-project-data-oci-artifact.md)（`kde proj data`）、[ADR-0002](0002-k3d-own-local-path-provisioner.md)（k3d 自帶 local-path-provisioner、kind 升級到 v0.33.0）、[ADR-0003](0003-reset-restore-to-committed-state.md)（`kde reset`）

## 背景

### 現在 PV 放在哪裡

kind / k3d 把 `environments/<env>/namespaces/` 掛進節點，local-path StorageClass 的 pathPattern 是 `{{ .PVC.Namespace }}/{{ .PVC.Name }}`。每個 PVC 因此對應到 `namespaces/<proj>/<pvc>/`，與 `project.env`、pipeline 腳本、code repo 放在同一層。

hot reload 就是利用這一點：`deploy.sh` 建立一個**與 code repo 目錄同名**的 PVC，PV 剛好落在 repo 上，Pod 掛到的就是主機上的 code。

### 混在同一層造成的問題

專案目錄的第一層同時有：

| 種類 | 例子 |
|---|---|
| 進版控的定義 | `project.env`、`deploy.sh`、以 `!` 加回來的 `k8s-yaml/` |
| code repo（也是 PV） | `aio/`、`party/` |
| data PV | `mysql-data-pvc/`、`mssql-data/`、`restful-fs-pvc/` |
| 其他 | 手動放的備份、`*.old`、PVC 比 clone 早建立時留下的空目錄 |

只看目錄分不出哪些是 data PV：

- **`kde proj data`**（ADR-0001）只能向叢集查詢 PVC 清單。環境沒在跑時，要先啟動環境、部署、查詢、再 undeploy，才能存檔
- **`kde reset`**（ADR-0003）預覽時環境多半已停止，只能用「被 ignore、不是 git repo、不以 `.` 開頭」**推測**哪些專案有資料

### 驗證過的事實

**anyong-workspace 的現況**（2026-12-05 檢視）：

- 16 個環境只有 `anyong` 是 kind，其餘都是外部 K8s
- 實際使用中的 workspace 有 20 個 code repo、約一百個 data PV 目錄
- pipeline 腳本只在三個專案直接碰 PV 目錄：
  - `yuanta`、`yuantafinance-gosu`：chart 以寫死的 `/opt/local-path-provisioner/<ns>/<dir>` 直接掛 hostPath
  - `yuantafinance-cc3-server`：`deploy.sh` 第一次部署時，把初始資料複製到 `media/`、解壓到 `mysql-db/`
- 有三個與 code PVC 同名、但不是 repo 的空目錄（`bar/aio-k8s-gateway-api`、`tcbs/aio`、`default/aio`）。就是「PVC 比 clone 早建立，provisioner 建了空目錄」的結果

**symlink 實驗**（2026-12-05，暫時的 kind 叢集，provisioner 與 kde 使用的版本相同：`kindest/local-path-provisioner:v20250214-acbabc1a`）。設定：pathPattern 為 `{{ .PVC.Namespace }}/volumes/{{ .PVC.Name }}`，`volumes/repo -> ../repo`（相對路徑）。

- **只建 link 會失敗**：provisioner 的 helper pod 只掛 PV 的上一層（`volumes/`），在它看來 `../repo` 是斷掉的 link，`mkdir -p` 回報 `File exists`，PVC 停在 Pending
- **改寫 provisioner 的 `setup` 腳本，路徑是 symlink 時不 mkdir 之後**：

  | 項目 | 結果 |
  |---|---|
  | link 掛進 Pod | ✅ Pod 看到 repo 的內容，Pod 寫的檔案出現在主機的 repo |
  | 沒有 link 的 PVC | ✅ 照常在 `volumes/<pvc>/` 建立實體目錄 |
  | 主機改檔（hot reload） | ✅ Pod 立即讀到 |
  | 刪除 Pod 與 PVC | ✅ repo 與 link 都還在 |
  | link 已存在時重新建立 PVC（等同 `kde stop` 後重建叢集） | ✅ |
  | 節點容器 `docker restart` | ✅ code 與 data 都正常 |

**k3d 實測**（2026-12-07，暫時的 k3d 叢集，k3d v5.8.3、k3s v1.31.5，ADR-0002 自帶的 `rancher/local-path-provisioner:v0.0.38`，helper 映像 `busybox:1.38.0`）：

- **pathPattern 先被擋下**：v0.0.33 起 provisioner 要求渲染結果以 `<ns>/<pvc>/` 開頭（路徑穿越保護），`{{ .PVC.Namespace }}/volumes/{{ .PVC.Name }}/` 不符合，所有 PVC 都停在 Pending，有沒有 link 都一樣：
  ```
  pathPattern must start with {{ .PVC.Namespace }}/{{ .PVC.Name }}/: demo/volumes/repo/
  ```
  StorageClass 加上 `allowUnsafePathPattern: "true"` 後才會繼續。kind 原本的 provisioner 早於這項檢查，所以 kind 實驗沒有遇到
- **helper pod 的掛載方式與 kind 相同**：只掛 `VOL_DIR` 的上一層。只建 link 時同樣失敗，錯誤訊息不同（`mkdir: can't create directory ...: No such file or directory`，busybox 版本不同），原因相同
- 加上 `allowUnsafePathPattern` 並改寫 `setup` 腳本後，上表 6 項全部 ✅。kubelet 以 hostPath 掛載 `/var/lib/rancher/k3s/storage/<ns>/volumes/<repo>`，會順著相對 link 掛到 repo

**kind v0.33.0 實測**（2026-12-07，節點 `kindest/node:v1.37.0`，內建 provisioner `kindest/local-path-provisioner:v20260820-69b56db7`，由上游 v0.0.34 build）：結果與 k3d 相同。沒加 `allowUnsafePathPattern` 時被路徑檢查擋下；只建 link、不改 `setup` 時錯誤為 `File exists`；兩者都處理後上表 6 項全部 ✅。kind 改過的 ConfigMap 在節點 `docker restart` 後不會被還原。

**上一層目錄的擁有者**（2026-12-07，kind v0.33.0，主機使用者 uid 1000）：helper pod 以 hostPath（`type: DirectoryOrCreate`）掛 PV 的上一層，這一層不存在時由 kubelet 建立。

| 情況 | 自動建立的上一層 | 主機使用者能否在裡面建檔、建 link |
|---|---|---|
| 新配置，`volumes/` 不存在 | `volumes/`：root、0755 | ❌ Permission denied |
| 新配置，使用者已建好 `volumes/` | 維持使用者擁有，不會被改 | ✅ |
| 舊配置，`namespaces/<ns>/` 不存在 | `<ns>/`：root、0755 | ❌（既有問題） |

PV 目錄本身（`<pvc>/`）由 `setup` 的 `mkdir -m 0777` 建立，三種情況都是 root、0777，使用者可以寫入。

## 決策

### PV 的位置

1. **kind / k3d 的 local-path pathPattern 改為 `{{ .PVC.Namespace }}/<PV_DIR>/{{ .PVC.Name }}/`**。所有 PV 都落在 `namespaces/<proj>/<PV_DIR>/<pvc>/`，預設 `PV_DIR=volumes`。
   - StorageClass 同時加上 `allowUnsafePathPattern: "true"`，否則 v0.0.33 起的 provisioner 會拒絕這個 pattern（見上方 k3d 實測）。ADR-0002 修訂第 6 點已配合：只有設定了 `PV_DIR` 才開啟
   - 關閉這個檢查不會造成路徑穿越：pattern 只用 namespace 與 PVC 名稱（Kubernetes 不允許含 `/` 或為 `..`），加上決策 4 檢查過的 `PV_DIR`。**pathPattern 不可以加入 PVC 的 annotation 或 label**，那是這個檢查真正要防的情況

2. **`PV_DIR` 是環境層級的設定**，寫在 `k8s.env`，或環境同層的 `.env`（依既有的載入順序，`.env` 覆寫 `k8s.env`）。
   - 不做成 project 層級：同一個環境只有一個 StorageClass，pathPattern 讀不到 `project.env`。要做到每個專案不同，得替每個專案建 StorageClass，或在每個 chart 的 PVC 加註記
   - **建議寫在 `k8s.env`**：PV_DIR 決定 data 在哪裡，應該跟著 workspace 進版控，每台機器一致。`.env` 適合只在本機試用

3. **相容既有環境：`PV_DIR` 沒有設定時，維持舊的配置（PV 直接放在專案目錄下）**。
   - `kde create` 建立新環境時，在 `k8s.env` 寫入 `PV_DIR=volumes`，新環境預設採用新配置
   - 既有環境的 `k8s.env` 沒有這一行，升級 kde 之後行為不變，資料不會因為位置改變而「消失」
   - 也可以明確寫 `PV_DIR=.` 表示舊配置
   - anyong-workspace 不需要任何修改，anyong 分支也不需要與 main 不同的程式

4. **`PV_DIR` 必須是專案目錄底下的相對路徑**：不可以是絕對路徑，也不可以含 `..`。節點只掛了 `namespaces/`，超出這個範圍 provisioner 寫不到。kde 在建立或啟動環境時檢查，不合法就報錯。

5. **變更 `PV_DIR` 在下一次建立叢集時生效**（`kde stop` 會刪除節點容器，`kde start` 重建叢集並重新建立 StorageClass）。已經建立的 PV 不會移動。**kde 不自動搬移既有資料**，由使用者依文件手動搬移，或用 `kde proj data save` / `restore` 搬移（存檔以 PVC 名稱記錄，不依賴路徑）。

### code repo 以 symlink 掛入

6. **code repo 留在原位**（`namespaces/<proj>/<repo>/`），`kde proj fetch`、`REPO_DIR`、pipeline 的路徑都不變。kde 在 `<PV_DIR>/<repo>` 建立指向它的 **相對路徑** symlink，與 repo 同名的 PVC 就會掛到 repo。
   - 必須是相對路徑：節點裡沒有主機的絕對路徑
   - 「PVC 與 repo 同名就掛到 code」沿用目前的慣例，chart 與 `deploy.sh` 不用改

7. **專案目錄第一層的每個 git repo 都建 link**，不需要設定。
   - 不論 repo 是 `kde proj fetch` 還是使用者自己 clone 的，都會處理到
   - 部署設定 repo（只有 pipeline 讀）也會有 link，但沒有 PVC 使用，不影響任何東西

8. **建 link 的時機是每次部署前，以及 pipeline 的每個 stage 開始前**。kde 不知道使用者何時 clone，只要部署時 repo 已存在即可；在 pipeline 內 clone 的情況，也會在下一個 stage 前補上。
   - **建 link 之前，先以使用者身分 `mkdir -p <PV_DIR>`**。否則第一個 PVC 建立時，kubelet 會把 `<PV_DIR>` 建成 root 擁有、0755，之後 kde 無法在裡面建 link，使用者也無法手動搬移資料（見上方「上一層目錄的擁有者」）
   - 已經被建成 root 擁有的 `<PV_DIR>`，kde 無法自行修正，提示使用者以 `sudo chown` 改回，或刪除後重新部署

9. **`<PV_DIR>/<repo>` 已經是實體目錄時**（先部署、後 clone）：
   - 空目錄：換成 link，並提示需要 redeploy 才會掛到 code
   - 不是空的：不動，提示使用者確認內容，因為可能是資料

10. **改寫 provisioner 的 `setup` 腳本**：`VOL_DIR` 是 symlink 時直接結束，不執行 `mkdir`。kind 以 patch `local-path-config` 達成，與現有的 `teardown` 改寫相同；k3d 寫進 ADR-0002 自帶的 provisioner manifest。舊配置（`PV_DIR=.`）也套用，沒有副作用。kind（v0.33.0 內建的 provisioner 由上游 v0.0.34 build）與 k3d（v0.0.38）版本不同，兩邊各自驗證。

### 對其他功能的影響

11. **判定 data 的規則**（新配置下）：`<PV_DIR>/` 底下的**實體目錄是 data，symlink 是 code**，再扣除 `KDE_DATA_EXCLUDE`。不需要查詢叢集。舊配置維持 ADR-0001 的做法（查詢叢集的 PVC 清單）。
12. **`kde proj data`**：目前的判定先檢查 `<目錄>/.git`，這個檢查會順著 link，所以指向 git repo 的 link 已經被視為 code 而略過；只有指向非 git 目錄的 link 會中止存檔，這個行為維持不變。新配置下，判定、打包、還原的位置都改成 `<專案>/<PV_DIR>/<pvc>`，存檔內的路徑仍是 `<pvc>/...`，與配置無關，所以兩種配置的存檔可以互相還原。舊配置（未設定 `PV_DIR`）維持現有行為。新配置下，環境沒在跑時可以直接打包，不必啟動環境、部署再 undeploy。ADR-0001 決策 4、9 已對應修訂。
13. **`kde reset`**：新配置下，「有 data 的專案」由 `<PV_DIR>/` 的實體目錄決定，不再推測。刪除 `<PV_DIR>/` 時 `rm -rf` 不會跟著 symlink 刪到 repo，repo 依 ADR-0003 原本的規則處理。

## 考慮過的選項

| 選項 | 結論 | 理由 |
|---|---|---|
| 維持現狀，用目錄推測 data | 不採用 | reset 只能說「可能有」；`kde proj data` 必須查詢叢集，環境沒在跑時流程繁瑣 |
| 在 `project.env` 設定 PV 路徑 | 不採用 | StorageClass 的 pathPattern 讀不到 `project.env`；每個專案一個 StorageClass 成本太高 |
| code repo 一起搬進 `volumes/` | 不採用 | `kde proj fetch`、`REPO_DIR`、pipeline、文件都要改，使用者也習慣 repo 在專案目錄 |
| 只替 `project.env` 列出的 repo 建 link | 不採用 | 多一個要維護的設定，忘了加就掛到空目錄 |
| 只在 `kde proj fetch` 時建 link | 不採用 | 使用者自己 clone、或在 pipeline 內 clone 時不會建立 |
| 沒設定 `PV_DIR` 時預設 `volumes`（既有環境也套用） | 不採用 | 既有環境下次啟動後，PV 會建在新位置，服務拿到空的資料庫 |
| **`volumes/` + 相對 symlink，未設定時維持舊配置** | **採用** | code 留在原位；data 位置明確；既有 workspace 不受影響 |

## 影響

**正面**

- data 的位置明確：`<PV_DIR>/` 的實體目錄就是 data，`kde proj data` 與 reset 不用再查叢集或推測
- `.gitignore` 一條規則就能排除所有 data（現有範本的 `environments/*/namespaces/*/*/` 已經涵蓋）
- 既有 workspace（anyong-workspace）不需要任何修改

**負面與風險**

- **依賴改寫 provisioner 的 `setup` 腳本**：provisioner 改版若改變 helper pod 的掛載方式，需要重新驗證
- **新配置要關閉 provisioner 的路徑檢查**（`allowUnsafePathPattern`）：在 kde 的 pattern 下沒有路徑穿越的風險（決策 1），但以後修改 pathPattern 時要記得這個前提
- **與 repo 同名的 data PVC 會掛到 code**：沿用既有慣例，但在新配置下規則變成隱含的，要寫進文件
- **寫死 `/opt/local-path-provisioner/...` 的 chart 不受 pathPattern 影響**：例如 `yuanta`、`yuantafinance-gosu` 以 hostPath 直接掛載。改用新配置時，這些 chart 的路徑要一起改，否則資料不在 `<PV_DIR>/`，kde 掃描不到
- **pipeline 直接寫入 PV 目錄的腳本要改路徑**：例如 `yuantafinance-cc3-server` 把初始資料放到專案目錄的 `media/`、`mysql-db/`
- 同一個 workspace 在不同機器用 `.env` 設了不同的 `PV_DIR` 時，data 的位置會不同。`kde proj data` 的存檔以 PVC 名稱記錄，restore 依當下的 `PV_DIR` 放置，不受影響

## 未決事項

1. 既有環境要改用新配置時，是否提供搬移指令（目前決定不自動搬移）
2. 不在 workspace 裡的 chart（從 registry 拉取）是否有寫死 `/opt/local-path-provisioner/...`，無法逐一檢查，只能在文件中提醒
