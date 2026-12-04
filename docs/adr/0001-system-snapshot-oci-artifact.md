# ADR-0001：以 OCI artifact 保存與搬移系統的 data

- **狀態**：已接受（2026-12-04）
- **範圍**：只決定 data 怎麼保存、怎麼搬到另一台 VM。叢集狀態（PV/PVC 綁定）尚未決定，見〈未決事項〉。
- **實作計畫**：[`docs/superpowers/plans/2026-12-04-project-snapshot.md`](../superpowers/plans/2026-12-04-project-snapshot.md)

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
| 叢集狀態 | Secret、PV/PVC 等 K8s 物件 | 由 pipeline 重建（PV 綁定問題見〈未決事項〉） |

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

1. **快照單位是專案**（一個 namespace 目錄）。三個面向本來就集中在這個目錄裡，一個專案就是一個系統。
2. **快照內容只放 git 釘不住的東西**：
   - data PVC 目錄（整份）
   - 一份 manifest，記錄對應的 workspace commit 與 code commit

   不放環境定義、衍生物、位置綁定。
3. **以 OCI artifact 存放在 registry**，每個 PVC 目錄是一個 layer。兩次快照之間沒變的 PVC，layer digest 相同，不會重複上傳或下載。
4. **workspace 只記引用**：進版控的檔案記下 artifact 的 `repository@digest`。這樣一個 workspace commit 就能同時釘住環境、code、data。引用一定用 digest，不用 tag，因為 tag 可以被覆寫。
5. **一致性靠停服務**：拍快照前專案必須是解除部署的狀態。local-path 的 teardown 已改成不刪資料，undeploy 之後 PVC 目錄仍在。
6. **工具在容器中執行**：推送與拉取用 [ORAS](https://oras.land/) 的官方 image，打包與解包也在容器中進行，維持「主機只需要 Docker」。

## 考慮過的選項

| 選項 | 結論 | 理由 |
|---|---|---|
| data 直接進 workspace git（含 Git LFS） | 不採用 | DB 檔案大且為二進位，歷史只會膨脹；workspace 是團隊共用的，data 可能含客戶資料，不該跟設定一起被所有人 clone；設定要長期版控，快照多半用完即丟 |
| 只靠重跑 init 重建 data | 不足 | 只能重現 T0，無法搬移運行中的狀態；也要求 init 完全確定 |
| 另架儲存服務（S3、NFS） | 不採用 | 多一套基礎設施，違反只需要 Docker 的原則；權限要另外管理 |
| 本機 tar + scp | 保留為日後選項 | 適合單人在兩台 VM 之間搬，但不利團隊共用。OCI 格式也能存成本機目錄（OCI layout），之後可以用同一種格式支援 |
| **OCI artifact + registry** | **採用** | 已有 registry（`docker.anyong.com.tw`）；有權限控管；layer 天然去重；只需要 Docker |

## 影響

**正面**

- 一個 workspace commit 就能完整描述一個系統，可以交給別人重現
- 團隊共用 workspace 時不會順帶散布 data，拿得到快照的人由 registry 權限決定
- 大型快照只傳有變動的 PVC

**負面與風險**

- **拍快照要停服務**，會中斷正在使用的系統
- **還原後要重新部署**：pipeline 在部署時不可以再次 init 或 seed，否則會改掉剛還原的資料
- **registry 限制**：GB 級的單一 layer 可能碰到 registry 或 reverse proxy 的上傳大小與 timeout 限制，需要先確認
- **認證**：容器內的 ORAS 只能讀到 `~/.docker/config.json` 裡直接存的認證；主機若使用 credential helper（`credsStore`），容器內讀不到
- **敏感資料**：快照可能含客戶資料，registry 的 repository 權限要依環境設定
- **快照會累積**，需要保留與清理規則
- **只適用本地叢集**（kind、k3d）：外部 K8s 的 PVC 不在 workspace 目錄裡

## 未決事項

1. **叢集狀態**：在新 VM 上，把 PVC 目錄放回去再部署時，PV/PVC 能否正確綁定。同一叢集重複使用 volume 時已有 PV 卡在 `Released` 的問題（見 workspace 的 `release-pv.sh`）。
2. **code 未 commit 的修改**：目前只記錄是否有未 commit 的修改，不把 diff 帶進快照。
3. **不停機快照**：例如 DB 層級的 dump，需要時再設計。
4. **保留規則**：快照要留多久、誰可以刪。
5. **本機檔案格式**：是否提供不經 registry 的匯出與匯入（OCI layout）。
