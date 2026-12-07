# ADR-0001：以 OCI artifact 保存與搬移專案的 data

- **狀態**：已接受（2026-12-04）；決策 4、9 由 [ADR-0004](0004-pv-volumes-dir-with-code-links.md) 修訂（2026-12-07，只適用於設定了 `PV_DIR` 的環境）
- **範圍**：data 怎麼保存、怎麼搬到另一台 VM。k3d 的儲存設定另見 [ADR-0002](0002-k3d-own-local-path-provisioner.md)。
- **實作計畫**：[`docs/superpowers/plans/2026-12-04-project-data.md`](../superpowers/plans/2026-12-04-project-data.md)

## 背景

### 目標

在另一台 VM 上，用同一個 KDE workspace，重現某個專案在時間點 T 的系統。T 可以是：

- **T0**：init 剛完成的初始狀態
- **任意 T**：運行到一半，要搬到別處繼續

使用者可能是同一個人在自己的不同 VM 之間搬，也可能是把某個系統狀態交給團隊其他人（例如 QA 重現問題）。

### 系統由三個面向組成

```
系統 = 環境 × code × data
```

| 面向 | 定義 | 例子 |
|---|---|---|
| **環境** | 運行的環境，包含設定 | `k8s.env`、`project.env`、`values.yaml`、configmap、pipeline 腳本、基礎 image、叢集 |
| **code** | 特定版本的程式碼，包含它的部署形狀 | repo 原始碼、repo 內的 Helm chart |
| **data** | 初始化及運行時產生的資料 | DB、上傳檔等 PVC 內容 |

**三者都相同才是同一個系統，也才能還原；任何一個不同，就是另一個系統。**

下列東西存在於 workspace 中，但**不屬於系統身分**：

| 類別 | 例子 | 重現時怎麼處理 |
|---|---|---|
| 位置綁定 | `.env`（網域、CORS）、kubeconfig、pki、`developer.UID` | 每台 VM 各自設定 |
| 衍生物 | `node_modules`、`dist`、`.npm`、由 code 建出的 image | 由 pipeline 重建 |
| 叢集狀態 | Secret、PV/PVC 等 K8s 物件 | 由 pipeline 重建 |

### 在 workspace 中的實際位置

`VOLUMES_DIR=namespaces`，local-path StorageClass 的 `pathPattern` 是 `{{ .PVC.Namespace }}/{{ .PVC.Name }}`。因此一個專案的三個面向都在同一個目錄裡：

```
environments/<env>/namespaces/<proj>/
├── project.env、*.sh、values.yaml …   環境定義（進 git）
├── .env                              位置綁定（gitignore）
├── <repo>/                           code 的 PVC，也是 git repo（gitignore）
└── <pvc>/                            data 的 PVC（gitignore）
```

workspace 的 `.gitignore` 以 `environments/*/namespaces/*/*/` 把所有子目錄當成 volume 排除，屬於環境定義的子目錄再用 `!` 加回來。**`.gitignore` 決定了什麼是定義、什麼是狀態。**

### 現況缺口

| 面向 | 怎麼釘住 | 現況 |
|---|---|---|
| 環境 | workspace commit | 可以 |
| code | repo commit | `project.env` 只記 `GIT_REPO_BRANCH`，釘不到 commit |
| data | 無 | PVC 目錄被 `.gitignore` 排除，沒有任何機制帶走 |

## 決策

### 範圍與內容

1. **以專案為單位**（一個 namespace 目錄）。三個面向本來就集中在這個目錄裡，一個專案就是一個系統。
2. **只保存 git 釘不住的東西**。一份存檔包含：
   - data PVC 目錄（整份）
   - 一份 manifest，記錄對應的 workspace commit 與 code commit

   不包含環境定義、衍生物、位置綁定。
3. **code 只記錄 commit，不打包**。manifest 記錄的 code commit，是唯一確定能與這份 data 一起運作的版本。未 commit 或未 push 的 code 不帶進存檔，使用者需要時自行 commit 並 push；存檔時偵測到這兩種情況只警告，不阻擋。

### 什麼是 data

4. **data 是專案 namespace 中的 PVC，以叢集為準**。存檔時向叢集查詢該 namespace 的 PVC 清單，每個 PVC 對應專案目錄下同名的子目錄。不以「專案目錄下有哪些子目錄」來推測：快取、建置產出等非 PVC 的目錄會被誤判成 data。

   **修訂（ADR-0004）**：環境設定了 `PV_DIR` 時，所有 PV 都在 `<專案>/<PV_DIR>/` 底下，該目錄內的**實體目錄就是 data，symlink 是 code**，再扣除 `KDE_DATA_EXCLUDE`，不需要查詢叢集。上面「推測會誤判」的問題在這個配置下不存在，因為 `<PV_DIR>/` 裡只有 PV。未設定 `PV_DIR` 的環境維持本決策原本的做法。
5. **PVC 對應的目錄本身是 git repo（有 `.git`），就是 code，不保存**。不依賴 `REPO_DIR` 或 `GIT_REPO_URL` 等設定，專案有多個 repo 時也能全部認出來。
6. **使用者以黑名單 `KDE_DATA_EXCLUDE` 排除不想保存的 PVC**，不提供白名單。data 就是 PVC，所以需要調整的只會是「某個 PVC 不想保存」（例如當快取用的 PVC）。兩者出錯時的後果不同：chart 之後新增了 PVC 而使用者忘了更新設定時，白名單會**無聲地少存**，直到在別處還原才發現資料缺了一塊；黑名單最壞只是存檔變大，資料仍然完整。
7. **執行時印出判定結果**：會保存哪些目錄，以及專案目錄下每個沒被保存的子目錄與理由（是 code、在 `KDE_DATA_EXCLUDE` 中、不是 PVC）。判定錯誤時，使用者能在當下發現。

### 指令名稱：`kde proj data`

8. 指令為 `kde proj data <proj> save|push|restore|list|delete`。

   不用 `snapshot`：VM 的 snapshot 會連記憶體狀態一起保存，使用者可能誤以為這裡也是。這裡保存的是停止服務後磁碟上的 data，不含任何執行中的狀態。

   不用 `backup`：雖然與 `kde openclaw backup` 一致，但沒說清楚範圍，使用者可能以為 code 與設定也包含在內。`data` 直接說明對象，也正好對應三角模型的其中一個頂點。

### 存檔流程與一致性

9. **存檔時由 kde 控制服務的狀態，結束後回到原本的狀態**：

   | 原本的狀態 | 流程 | 結束時 |
   |---|---|---|
   | 專案在跑 | 詢問 → 查詢 PVC → undeploy → 存檔 | deploy |
   | 環境在跑，專案沒在跑 | 提示需要先部署 → deploy → 查詢 PVC → undeploy → 存檔 | 維持未部署 |
   | 環境沒在跑 | 提示需要先啟動環境並部署 → 啟動環境 → deploy → 查詢 PVC → undeploy → 存檔 | 維持未部署，並停止環境 |

   - 每一種情況都會先詢問使用者，使用者同意才繼續
   - 不論存檔成功與否，都要回到原本的狀態

   要先部署，是因為 PVC 清單只能從叢集查詢（決策 4）；要先 undeploy 再存檔，是為了讓 data 處於一致的狀態。local-path 的 teardown 已改成不刪資料，undeploy 之後 PVC 目錄仍在。

   查詢、undeploy、存檔連續執行還有另一個目的：確保 manifest 記錄的 code commit，就是剛才實際在跑這份 data 的 code。如果 undeploy 和存檔之間切換了分支，記到的 commit 就會跟 data 對不上（例如 data 已經被另一個分支的 migration 改過）。

   **修訂（ADR-0004）**：設定了 `PV_DIR` 的環境不需要查詢 PVC（見決策 4 的修訂），流程簡化為：

   | 原本的狀態 | 流程 | 結束時 |
   |---|---|---|
   | 專案在跑 | 詢問 → undeploy → 存檔 | deploy |
   | 環境在跑，專案沒在跑 | 直接存檔 | 維持未部署 |
   | 環境沒在跑 | 直接存檔 | 維持停止 |

   專案沒在跑時，data 已經處於一致的狀態，不必為了查詢 PVC 而啟動環境與部署。專案在跑時仍要先 undeploy，理由與上面相同。未設定 `PV_DIR` 的環境維持原本的流程。

### 存放：先存本機，push 是選擇性的

10. **存檔一律先存在本機**，格式為 OCI layout，位置是 workspace 根目錄的 `.kde-data/<env>/<proj>/`（gitignore）。每個專案共用一個 layout，所以沒有變動的 PVC layer 在本機也只存一份。
11. **推到 registry 是選擇性的**：存檔時帶 `--push` 就自動推送；沒帶時，在終端機執行會詢問是否推送，非互動環境則不推送也不詢問。之後也可以用 `kde proj data <proj> push` 推送既有的存檔。
12. **registry 上的格式是 OCI artifact**，每個 PVC 目錄一個 layer。本機與 registry 上的 digest 相同，推送只是複製。
13. **workspace 只記錄已推送的引用**：推送之後，在專案目錄的 `data.env`（進版控）寫入 `repository@digest`。只存在本機的存檔不寫入，因為別人拿不到。引用一律用 digest，不用 tag，因為 tag 可以被覆寫。這樣一個 workspace commit 就能同時釘住環境、code、data。

### 本機保留規則

14. **每個專案在本機保留最新五份**。超過時，逐一詢問最舊的幾份是否保留：
    - 選擇保留的，標記為長期保留，之後不算進五份，也不再詢問
    - 詢問時標示哪幾份已推送到 registry（刪掉本機副本仍可從 registry 取回）
    - 非互動環境無法詢問，一律不刪，只印警告
    - 另外提供 `kde proj data <proj> delete <tag>` 手動刪除一份本機存檔（不動 registry）。互動時確認後刪除；非互動環境要帶 `-y`，讓 agent 與 CI 也能清理

### 還原

15. **還原時，專案必須沒在跑**。還原會覆蓋現有的 data，是破壞性的操作。kde 不自動停止服務，由使用者自己 undeploy，等於多一道確認。
16. **先找本機，再找 registry**：以 digest 比對，本機有就直接使用，沒有才從 registry 拉取。

### 工具

17. **工具在容器中執行**：推送與拉取用 [ORAS](https://oras.land/) 的官方 image，打包與解包也在容器中進行，維持「主機只需要 Docker」。

## 考慮過的選項

**存放方式**

| 選項 | 結論 | 理由 |
|---|---|---|
| data 直接進 workspace git（含 Git LFS） | 不採用 | DB 檔案大且為二進位，歷史只會膨脹；workspace 是團隊共用的，data 可能含客戶資料，不該跟設定一起被所有人 clone；設定要長期版控，存檔多半用完即丟 |
| 只靠重跑 init 重建 data | 不足 | 只能重現 T0，無法搬移運行中的狀態；也要求 init 完全確定 |
| 另架儲存服務（S3、NFS） | 不採用 | 多一套基礎設施，違反只需要 Docker 的原則；權限要另外管理 |
| 只推 registry，本機不留 | 不採用 | 每次存檔都要上傳，同一台 VM 上存檔再還原也要經過網路 |
| **本機 OCI layout + 選擇性推到 registry** | **採用** | 已有 registry（`docker.anyong.com.tw`）；有權限控管；layer 在本機與 registry 都能去重；只需要 Docker |

**判定哪些是 data**

| 選項 | 結論 | 理由 |
|---|---|---|
| 排除法：專案目錄下的子目錄，扣掉已知的環境與 code，其餘都當 data | 不採用 | 衍生物只能靠名稱（例如 `.` 開頭）辨認，不以 `.` 開頭的快取會被誤判；code 只能靠 `REPO_DIR` 認出一個 |
| 專案沒在跑時用排除法，在跑時用 PVC 清單 | 不採用 | 兩套規則，結果可能不一致；專案沒在跑的情況改為先部署 |
| **一律以叢集的 PVC 清單為準** | **採用** | data 的定義就是 PVC 的內容，叢集上的資訊最準確 |
| 白名單（`KDE_DATA_VOLUMES`） | 不採用 | 新增 PVC 時忘了更新，會無聲地少存 |
| **黑名單（`KDE_DATA_EXCLUDE`）** | **採用** | 出錯時只會多存，資料仍然完整 |

**code 的處理**

| 選項 | 結論 | 理由 |
|---|---|---|
| 要求先 commit 並 push，否則拒絕 | 不採用 | 使用者需要時自然會 commit，不必強制 |
| 未 commit 的修改打包成 git bundle 放進存檔 | 不採用 | 增加複雜度；使用者需要時會自行 commit |
| **只記錄 commit，不乾淨或未 push 時警告** | **採用** | 最單純，問題可見 |

## 影響

**正面**

- 一個 workspace commit 就能完整描述一個系統，可以交給別人重現
- 團隊共用 workspace 時不會順帶散布 data，拿得到存檔的人由 registry 權限決定
- 同一台 VM 上存檔與還原不需要網路；大型存檔只傳、只存有變動的 PVC
- 判定 data 的依據是叢集，不需要使用者額外設定，判定結果也會印出來

**負面與風險**

- **存檔要停服務**，會中斷正在使用的系統
- **專案沒在跑時，存檔要先部署**，耗時較長；若環境也沒在跑，還要先啟動環境
- **每次存檔與還原時都可能重新部署**：pipeline 在部署時不可以再次 init 或 seed，否則會改掉要存檔或剛還原的資料
- **本機磁碟用量**：一份存檔可能數 GB，保留五份就可能數十 GB
- **`.kde-data/` 必須被 gitignore**：既有的 workspace 沒有這條規則，若被 commit，就會把 data（可能含客戶資料）推進團隊共用的 repo
- **未 push 的 code 無法重現**：存檔只記錄 commit，另一台 VM 必須能從 code 的 remote 取得它
- **registry 限制**：GB 級的單一 layer 可能碰到 registry 或 reverse proxy 的上傳大小與 timeout 限制，需要先確認
- **認證**：容器內的 ORAS 只能讀到 `~/.docker/config.json` 裡直接存的認證；主機若使用 credential helper（`credsStore`），容器內讀不到
- **敏感資料**：存檔可能含客戶資料，registry 的 repository 權限要依環境設定
- **只適用本地叢集**（kind、k3d）：外部 K8s 的 PVC 不在 workspace 目錄裡
- **k3d 依賴 ADR-0002**：undeploy 再 deploy 時 PVC 會刪除後重建，而 k3d 目前重啟過後就無法建立新的 PVC。在 ADR-0002 實作之前，k3d 上的存檔流程不可靠

## 未決事項

1. **叢集狀態**：在全新叢集上，PVC 由 pipeline 重新建立，local-path 會依 `pathPattern` 指向已還原的目錄，預期可以正確綁定，但尚未實測。前提是 PVC 名稱固定，不可帶隨機字串。
2. **不停機存檔**：例如 DB 層級的 dump，需要時再設計。
3. **registry 上的保留規則**：本機保留五份已決定；registry 上要留多久、誰可以刪，尚未決定。
