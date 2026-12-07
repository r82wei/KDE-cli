# ADR-0002：k3d 停用內建 local-storage，改為自行安裝 local-path-provisioner

- **狀態**：已接受（2026-12-04）；修訂（2026-12-07）：kind 也改用同一份 manifest，`allowUnsafePathPattern` 改為依 ADR-0004 決定
- **範圍**：k3d 與 kind 環境的 PVC 儲存設定（kind 自 2026-12-07 修訂起）。外部 K8s 不受影響。

## 背景

### kde 對本地 PVC 的要求

PVC 的資料放在 workspace 的 `environments/<env>/namespaces/<ns>/<pvc>/`，跟專案設定放在一起。為此 local-path 的設定必須滿足：

1. **shared filesystem 模式**：`sharedFileSystemPath` 指向掛進節點的 workspace 目錄，`pathPattern` 讓每個 PVC 的目錄為 `<namespace>/<pvc>`
2. **刪除 PVC 不刪資料**：teardown 腳本改成略過刪除
3. **`reclaimPolicy: Delete`**：PVC 刪除時一併刪除 PV 物件，叢集裡不會累積 `Released` 的 PV；資料由第 2 點保護

### 現況

kind 在 `333004f`（2025-11-03）同時加上第 2 點並改成 `Delete`，符合以上要求。k3d 沒有跟著改：只修改了 `config.json`，`reclaimPolicy` 仍是 `Retain`，teardown 仍是預設的 `rm -rf`。

| | kind | k3d |
|---|---|---|
| provisioner 來源 | kind 映像內建，kde 不另外管理 | k3s 內建（Addon `local-storage`） |
| `reclaimPolicy` | `Delete` | `Retain` |
| teardown | 略過刪除 | 預設 `rm -rf` |

### 實測：k3s 會在每次啟動時還原設定

為了評估「照 kind 的方式修改 k3d」是否可行，以暫時的 k3d 叢集（k3d v5.8.3、k3s v1.31.5）手動執行與 kde 相同的指令，再對節點容器 `docker stop` / `docker start` 重啟。這模擬的是**主機或 Docker 重啟**：k3d 節點容器的 restart policy 是 `unless-stopped`，Docker 重啟後會把它們重新啟動。

注意：`kde stop` **不會**觸發這個情況。`stop_k3d` 在 `docker stop` 之後會 `docker rm` 刪除節點容器，下一次 `kde start` 會重建整個叢集並重新套用設定。

`local-path-config` 這個 configmap 歸 k3s 的 Addon `local-storage` 管理，k3s 每次啟動都會把它蓋回預設值：

| | 套用修改後 | 重啟後 |
|---|---|---|
| teardown | 略過刪除 | `rm -rf "${VOL_DIR}"` |
| `config.json` | `sharedFileSystemPath` | `nodePathMap` |
| StorageClass | kde 建立的版本 | 不變 |
| 建立新的 PVC | 正常 | 失敗：`no node was specified`，PVC 停在 Pending |
| 刪除重啟前建立的 PVC | PV 刪除、資料保留 | PV 刪除失敗（`no NodeAffinity set`）並停在 `Released`，資料保留 |

kde 只在建立叢集時套用一次設定，叢集容器被 Docker 重新啟動時不會重新套用，因此：

- **現有的 k3d 環境在主機或 Docker 重啟之後，新的 PVC 就無法建立**，直到下一次 `kde stop` / `kde start` 重建叢集為止。現有程式碼只修改了 `config.json`，同樣會被還原，所以這是已經存在的問題。實作時已用真正的 `kde` 流程重現：建立環境 → 節點容器 `docker stop` / `docker start` → 部署新專案，PVC 停在 Pending，錯誤為 `no node was specified`。
- 重啟後刪除 PVC 時資料之所以保留，是因為 provisioner 刪除失敗，teardown 沒有機會執行。**這是碰巧的結果，不是保護機制。**
- 若改成 `Delete` 並修改 teardown，重啟後 teardown 會被還原成 `rm -rf`，只是剛好被刪除失敗擋住。依賴這種行為是不可接受的。

## 決策

**k3d 以 `--disable=local-storage` 啟動 k3s，停用內建的 local-path，改為由 kde 自行安裝 local-path-provisioner，設定與 kind 一致。**

1. k3d 設定檔對 server 節點加上 k3s 參數 `--disable=local-storage`
2. 安裝固定版本的 `rancher/local-path-provisioner`，放在 `local-path-storage` namespace（與 kind 相同）
3. configmap：
   - `sharedFileSystemPath`：`/var/lib/rancher/k3s/storage`（沿用現有掛載點，主機端目錄不變）
   - teardown：略過刪除，內容與 kind 相同
4. StorageClass `local-path`：`reclaimPolicy: Delete`、`volumeBindingMode: Immediate`、`pathPattern: "{{ .PVC.Namespace }}/{{ .PVC.Name }}/"`

   `pathPattern` 結尾的 `/` 是必要的：local-path-provisioner 自 v0.0.33 起，要求渲染結果以 `<namespace>/<pvc>/` 開頭（路徑穿越保護），沒有結尾 `/` 會報錯 `pathPattern must start with {{ .PVC.Namespace }}/{{ .PVC.Name }}/`。實際建立的目錄仍是 `<namespace>/<pvc>`，與 kind 相同。kind 原本使用的 `kindest/local-path-provisioner:v20250214-acbabc1a` 早於這項檢查，所以 kind 的 StorageClass 沒有結尾 `/` 仍可運作；修訂後 kind 也改用 v0.0.38，一併加上（見下方「修訂」）。

   ~~不採用 `allowUnsafePathPattern: "true"` 讓寫法與 kind 完全相同，因為那會關掉上游的路徑穿越保護。~~ 已由下方修訂第 6 點取代。

provisioner 的 manifest 建議放進 repo 並固定版本，不在初始化時從網路下載，避免同一份設定在不同時間裝到不同版本。

### 修訂（2026-12-07）

5. **kind 升級到 v0.33.0**（`dockerfiles/kind` 重新 build `r82wei/kind:v0.33.0`），沿用 kind 節點映像內建的 provisioner，設定方式不變（patch `local-path-config`）。
   - kind v0.33.0 的預設節點是 `kindest/node:v1.37.0`，內建的 `kindest/local-path-provisioner` 由上游 v0.0.34 build，**也有 v0.0.33 起的路徑檢查**。所以 kind 的 pathPattern 同樣加上結尾的 `/`，實際目錄不變
   - 結尾的 `/` 對舊版 provisioner 也沒有影響（路徑經正規化），`KIND_IMAGE` 仍是 v0.27.0 的 workspace 用同一份腳本照常運作
   - `KIND_IMAGE` 寫在 workspace 的 `kde.env`（進版控），既有 workspace 不會自動升級；只有新 workspace 預設 v0.33.0，既有 workspace 要手動修改 `KIND_IMAGE`
   - 不改用 k3d 那份 rancher manifest 覆蓋 kind 內建的 provisioner：kind 內建的版本與節點映像一起測試、映像預先載入、建立叢集不需要另外拉取

6. **`allowUnsafePathPattern` 依 ADR-0004 決定**：預設 pathPattern（`<ns>/<pvc>/`）不開啟，保留上游的路徑穿越保護；只有環境設定了 ADR-0004 的 `PV_DIR`（PV 放在 `<ns>/<PV_DIR>/<pvc>/`）時才開啟。
   - 這個檢查要求路徑以 `<ns>/<pvc>/` 開頭，任何把 PV 放在其他位置的 pattern 都會被擋，不開啟就無法做到 ADR-0004 的配置（2026-12-07 以 k3d 叢集實測）
   - 這個檢查防的是 pathPattern 使用 PVC 的 annotation 或 label 這類由建立 PVC 的人填寫的欄位，被填入 `..` 而指到其他目錄。kde 的 pattern 只用 namespace 與 PVC 名稱（Kubernetes 不允許含 `/` 或為 `..`），加上 kde 檢查過的 `PV_DIR`（相對路徑、不含 `..`），關閉後不會出現路徑穿越
   - 限制：pathPattern 不可以加入 annotation 或 label，否則必須重新評估

## 考慮過的選項

| 選項 | 結論 | 理由 |
|---|---|---|
| A. 照 kind 的方式修改 k3d 內建的 configmap | 不可行 | k3s 每次啟動都會還原，見上方實測 |
| A'. 每次 `kde start` 都重新套用修改 | 不採用 | 從 k3s 啟動到 kde 重新套用之間，teardown 是 `rm -rf`。這段期間的資料安全只靠上述碰巧的刪除失敗；只要有人在 kde 以外啟動叢集（例如直接 `docker start`），就不會重新套用 |
| 修改 k3s 的 manifest 檔或放置 `.skip` 檔 | 不採用 | 要在節點容器內改 k3s 管理的檔案，跟 k3s 的升級和行為綁得更緊 |
| 維持 `Retain` | 不採用 | 不解決「重啟後無法建立新 PVC」；且 `Released` 的 PV 會持續累積 |
| **B. 停用內建 local-storage，自行安裝** | **採用** | 設定不會被 k3s 覆蓋；kind 與 k3d 的儲存設定一致 |

## 影響

**正面**

- 主機或 Docker 重啟後，k3d 仍能正常建立 PVC
- 刪除 PVC 不刪資料這件事有明確保障，不依賴碰巧的行為
- kind 與 k3d 行為一致，ADR-0001 的 data 存檔（`kde proj data`）對兩者採用同一套假設

**負面與遷移**

- `--disable` 是建立叢集時的參數，**既有的 k3d 環境必須重建才會套用**。因為 `kde stop` 會刪除節點容器，升級後執行一次 `kde restart`（或 `kde stop` 再 `kde start`）就會以新設定重建叢集，主機上的資料目錄不受影響，重新部署即可。不要用 `kde reset`：ADR-0003 之後它會刪除被 ignore 的 PVC 資料與 code repo。這需要寫進升級說明
- 既有 k3d 環境中以 `Retain` 建立的 PV，以及已經 `Released` 的 PV，在重建後隨舊叢集一起消失，不需要另外處理
- 使用者若有自訂的 `environments/<env>/k3d-config.template.yaml`，裡面不會有 `--disable=local-storage`。安裝流程要偵測內建的 local-storage 是否仍然啟用，若是則報錯並說明要加上的設定，**不可以在兩個 provisioner 同時存在的狀態下繼續**
- kde 要自己維護 k3d 這邊 local-path-provisioner 的版本
- （修訂）kind 與 k3d 的 provisioner 版本不同（kind 內建的 v0.0.34、k3d 的 v0.0.38）。ADR-0004 改寫 `setup` 腳本要在兩邊各自驗證
- （修訂）kind v0.33.0 的 Kubernetes 從 v1.32 跳到 v1.37，ingress-nginx 等預設服務要一併驗證

## 驗證方式

實作完成後，以實際的 `kde start --k3d` 建立環境，確認：

1. 部署一個有 PVC 的專案 → 對節點容器 `docker stop` / `docker start`（模擬主機或 Docker 重啟）→ 再部署另一個專案，新的 PVC 能夠建立。**不能用 `kde stop` / `kde start` 驗證**：它會重建叢集，修正前的程式碼也會通過
2. `kde proj undeploy` 後，PV 物件被刪除，主機上的資料目錄保留
3. 同第 1 項的方式重啟後，`local-path-config` 的 teardown 仍是略過刪除
4. `kubectl get sc` 只有一個 `local-path`，`kube-system` 內沒有 k3s 內建的 local-path-provisioner

kind（修訂）以實際的 `kde start` 建立環境，確認：

5. 以 `r82wei/kind:v0.33.0` 建立叢集，ingress-nginx 正常
6. 部署有 PVC 的專案，目錄建立在 `namespaces/<ns>/<pvc>/`（與升級前相同）；`kde proj undeploy` 後 PV 物件刪除、資料目錄保留
7. 對節點容器 `docker restart` 後，新的 PVC 能夠建立，teardown 仍是略過刪除
8. 以舊的 `r82wei/kind:v0.27.0` 搭配結尾有 `/` 的 pathPattern，第 6 項的結果不變

第 5–8 項已於 2026-12-07 以暫時的 kind 叢集實測通過（照 `start_kind` 的步驟手動執行，本機 build 的 `r82wei/kind:v0.33.0`）：

- v0.33.0：節點 `kindest/node:v1.37.0`，provisioner `kindest/local-path-provisioner:v20260820-69b56db7`；ingress-nginx chart 4.15.1（controller v1.15.1）正常，實際經 Ingress 存取成功
- 拿掉結尾 `/` 的 StorageClass 會失敗：`pathPattern must start with {{ .PVC.Namespace }}/{{ .PVC.Name }}/: default/pvc-noslash`
- v0.27.0（provisioner `v20250214-acbabc1a`）加上結尾 `/` 後，目錄仍是 `namespaces/<ns>/<pvc>/`
