# KDE-CLI：定位

[English](./positioning.md) | [繁體中文](./positioning.zh-TW.md)

> **狀態：** 草稿（2026-12）。這份文件說明 KDE-CLI 是什麼、適合誰，以及它押注的方向，之後會成為 README 的核心內容。

## 一句話

**KDE-CLI 讓一個團隊，包括人和 AI agent，圍繞同一個多服務的 Kubernetes 系統協作。**

系統的環境、code 與 data 都描述在一個 workspace 裡。每個角色用一個指令就能啟動這個系統，在自己負責的部分工作；agent 能讀懂它、操作它，跨越三個面向參與開發。任何狀態都可以存檔、交接、重置。主要需要安裝的只有 Docker。

## 要解決的問題

服務跑在 Kubernetes 上的團隊，本機開發通常有兩種做法：

- **Docker Compose。** 啟動快，但跟正式上線的系統不一樣。Ingress、Service、掛載的設定和儲存，在正式環境裡的行為都不同，問題要到很晚才會出現。
- **自己手動搭本機 cluster。** 每個人的 cluster、工具版本和腳本都不一樣。要讓幾個互相依賴的服務一起跑起來，靠的是口耳相傳，而不是 Git 裡的檔案。

AI agent 讓第二個問題更嚴重。agent 能寫部署腳本、也能建 cluster，但做出來的東西只存在那一次的對話裡，換一次對話或換一個模型，結果就可能不同。寫一份 skill 能讓它比較一致，但 skill 是給 agent 的指示，不是保證。而且再好的指示，也沒辦法在 agent 把資料弄壞之後，把系統帶回已知的狀態。

現有的工具各自只處理一段，也各自只服務一種角色：devcontainer 管開發者用的容器，Tilt 和 Skaffold 管 RD 的建置與部署迴圈。沒有一個工具讓整個團隊，包括 RD、DevOps、QA、SRE、PM 和 AI agent，都能從同一份描述拿到同一個跑起來的系統：cluster、跑在裡面的服務、服務保存的 data，以及把這一切帶回已知狀態的方法。

## 核心概念：系統 = 環境 × code × data

KDE-CLI 用三個面向描述一個跑起來的系統，並且分別把它們固定下來：

| 面向 | 內容 | 怎麼固定 |
|---|---|---|
| **環境** | cluster 類型、工具版本、各專案的 pipeline 與設定 | workspace Git repo 裡的檔案 |
| **code** | 各專案的 repo | Git commit |
| **data** | 各專案 persistent volume 裡的內容 | 以內容定址的 OCI artifact（`kde proj data`） |

**workspace** 是一個 Git repo，裡面放著環境，每個環境裡放著專案：

```
<workspace>/
├── kde.env                        # 工具版本、整個 workspace 的設定
└── environments/<env>/
    ├── k8s.env                    # cluster 類型與設定
    └── namespaces/<project>/      # 一個專案 = 一個 namespace
        ├── project.env            # 專案設定：repo、映像、pipeline、掛載、data
        ├── build.sh, deploy.sh …  # stage 腳本，各自在容器裡執行
        └── <repo>/                # code，掛進 pod 做熱重載
```

目標是：**一個 workspace commit，就足以重建整個系統。**

## 怎麼協作：分散式與集中式

同一個 workspace 可以用兩種方式協作：

- **分散式：** 每個人在自己的開發機上，從同一個 workspace 啟動同一個系統，透過 Git 同步彼此的修改。
- **集中式：** workspace 放在一台共用的主機上，每個人透過 code-server 開啟自己參與的專案資料夾，在同一個系統上協作。這種用法限定彼此信任的內部團隊（見「不適合誰」）。

workspace 可以隨時整合或分開。每個專案都是 workspace 裡一個獨立的目錄：要切分團隊，就建立一個新的 workspace，把專案目錄移過去；要整合，就把專案移回同一個 workspace。

不論用哪一種方式，每個角色都從同一個系統出發，做自己負責的那一段：

| 角色 | 在這個系統上做什麼 |
|---|---|
| RD | 寫 code，修改透過熱重載直接反映在 pod 裡 |
| DevOps | 調整環境、pipeline 與 infra 設定 |
| QA | 測試，並把出問題的 data 狀態交給 RD |
| SRE / Ops | 在自己的環境裡對系統做維運與監控 |
| PM | 透過 AI agent 讀 workspace，了解系統架構與開發進度 |
| AI agent | 透過 `kde` 讀懂並操作環境、code 與 data，參與 SDLC 的各個階段 |

人通常按面向分工，agent 則可以跨越三個面向。例如：還原 QA 交來的 data、重現問題、修改 code、調整 `project.env`、跑 pipeline 驗證，再把結果存檔交回去。要做到這件事，三個條件缺一不可：系統讀得懂（都是檔案）、操作得了（一組小而固定、可以非互動執行的指令），以及弄壞了回得去（存檔與重置）。

## 目前已經做到的

- **環境：** 建立、啟動、停止、移除 Kind 或 K3D cluster，或透過 kubeconfig 連接外部 cluster。每個指令只使用該環境自己的 kubeconfig，不會讀主機的 `~/.kube/config`。
- **專案與 pipeline：** 每個專案是一個 namespace，有一條由 Bash stage 組成的 pipeline，每個 stage 在你指定的容器映像裡執行。支援只跑部分 stage（`--only`、`--from`、`--to`）、手動 stage、允許失敗，以及除錯用的 shell。
- **和正式的 CI/CD 共用部署邏輯：** stage 腳本可以 source 專案 repo 裡的部署腳本，讓 KDE 和 GitLab CI 等工具用同一份 helm chart 部署，只換變數和 image 來源。開發時的部署方式就是上線時的部署方式，CI/CD 的修改也能先在本機驗證。寫法與約束見 [CI/CD pipeline](core/cicd-pipeline.md#和正式環境的-cicd-共用部署腳本)。
- **熱重載，不用重建 image：** 在 Kind 或 K3D 上，專案的 code 透過 persistent volume 掛進 pod。pod 裡的檔案監看程式會接收到主機上的修改。
- **可以存檔、還原的 data：** `kde proj data` 把專案的 volume data 存成 OCI artifact，保存在本機，可以選擇推送到 registry，並以 digest 還原。
- **重置回 commit 的狀態：** `kde reset` 把環境目錄還原成 workspace commit 描述的樣子。
- **整合的工具，全部在容器裡跑：** k9s、Headlamp、Kubernetes Dashboard、Telepresence、port 對外開放、ngrok 與 Cloudflare Tunnel，以及 code-server（可以選擇安裝 AI coding agent）。
- **人和 agent 都能用：** 指令可以非互動執行（`--no-tty`、`-y`），也有一個 Claude Code skill（`kde claude-skill`）教 agent 操作 workspace。

## 適合誰

KDE-CLI 把一個系統分成環境、code、data 三個面向。下面依這三個面向，以及跨面向的協作，各列出幾個常見的狀況。**不只一個面向**都讓你頭痛時，KDE-CLI 最有價值；如果只有其中一個，專門的工具通常更合適。

**環境：大家跑的不是同一個系統**

- 新人要花好幾天、靠別人幫忙，才能把服務跑起來。
- 本機用 Compose，跟 Ingress、Service 或 volume 有關的問題要到上線前才出現。
- 每個人的 cluster、工具版本和腳本都不一樣。

**code：改了要等很久才看得到**

- 改一行就要重建 image、重新部署。
- 好幾個互相依賴的服務要一起改、一起測。

**data：狀態無法重現，也無法交接**

- 回報 bug 時，附上的是一長串重現步驟，而不是當下的狀態。
- 每一輪測試都得先清掉上一輪留下的資料。
- 一次實驗，或 AI agent 的一次嘗試，把資料弄壞了，卻回不到已知的狀態。

**協作：每個角色各自拼湊自己的系統**

- 環境或 pipeline 改了之後，靠文件和口頭通知，每個人再各自把系統重新弄起來。
- PM 想知道系統現在長什麼樣子、做到哪裡，只能去問 RD。
- SRE 或 DevOps 想試新的設定、監控或 pipeline，卻沒有一個可以放心弄壞的系統。
- 想讓 AI agent 幫忙，但它只碰得到 code，碰不到環境和 data。

這些狀況可能分別落在 RD、DevOps、QA、SRE、PM 身上，也可能全都是同一個人遇到的。

**前提條件：**

- 你的服務在正式環境跑在 Kubernetes 上。
- 在開發機或共用的開發主機上，你可以接受 KDE-CLI 把 Docker socket 掛進它的工具容器（Docker-outside-of-Docker）。這只影響開發用的機器，跟正式環境無關。

## 不適合誰

- **不以 Kubernetes 為部署目標的專案。** 用 Docker Compose 或 devcontainer 比較簡單。
- **單一服務、沒有狀態的開發迴圈。** 單獨用 Tilt 或 Skaffold 會更好。
- **當作正式環境的 CI/CD。** KDE 的 pipeline 是給開發用的，不取代 GitHub Actions、GitLab CI 或 Argo CD。但兩者可以共用同一套部署腳本與 helm chart，見「目前已經做到的」。
- **需要帳號與權限隔離的多租戶平台。** KDE 沒有帳號與權限控管。集中式用法只適合彼此信任的內部團隊：因為 Docker socket 會掛進工具容器，能使用 code-server 的人，實際上等於擁有那台主機的完整權限。
- **禁止存取 Docker socket 的開發機。**

## 和其他工具的關係

**能力：**

| | cluster 生命週期 | 工具在容器裡 | 建置/部署迴圈 | 開發容器 / IDE | 多專案 workspace | data 快照 |
|---|---|---|---|---|---|---|
| devcontainer | – | ✓ | – | ✓ | – | – |
| DevPod | – | ✓ | – | ✓（本機、K8s、雲端） | – | – |
| Tilt | – | – | ✓（UI 最好） | – | 部分 | – |
| Skaffold | – | – | ✓（也能用在 CI） | – | profiles | – |
| Coder | – | ✓ | – | ✓（集中管理的 workspace） | – | – |
| Okteto | – | ✓ | ✓ | ✓（在 cluster 裡的開發容器） | ✓（manifest） | 部分（平台版） |
| **KDE-CLI** | ✓ | ✓ | ✓（Bash stage） | ✓（code-server） | ✓ | ✓ |

**協作方式與需要的基礎設施：**

| | 團隊怎麼協作 | 需要什麼 |
|---|---|---|
| devcontainer | 各自在本機 | Docker |
| DevPod | 各自在本機或遠端 | Docker，或雲端 / K8s 帳號 |
| Tilt、Skaffold | 各自連到一個 cluster | 已經有的 cluster |
| Coder | 集中式平台，有帳號、權限與稽核 | 控制平面，加上跑 workspace 的基礎設施 |
| Okteto | 共用的 cluster，每人或每個 PR 一個環境 | K8s cluster，加上 Okteto 平台 |
| **KDE-CLI** | 分散式（透過 Git 同步）或集中式（彼此信任的內部團隊） | Docker |

在這些工具各自擅長的那一段，KDE-CLI 並沒有比較好。它押注的是**整體**：用一套約定涵蓋從一台空機器，到一個跑起來、可以存檔、可以重置，並且整個團隊共用的多服務系統。這些工具也可以搭配使用，例如在 KDE 環境裡的專案中使用 Tilt。

Coder 和 Okteto 最接近 KDE 的協作場景，兩者也都在做給 AI agent 用的環境。差別在於：

- **它們是平台，KDE 是工具。** 它們有帳號、權限、成本控管與稽核，適合需要治理的組織，但要有人負責架設和維運。KDE 不需要平台團隊，代價是沒有權限控管。
- **它們的對象是開發者的 workspace，KDE 的對象是整個系統。** 包括 cluster 本身、各專案的服務，以及 data 的存檔與還原。

Backstage 這類內部開發者入口網站是另一個層次：它整理服務目錄與文件，但不提供跑起來的系統，可以和 KDE 一起使用。

## 押注的方向

這些是 KDE-CLI 刻意堅持的主張。正是它們讓 KDE-CLI 對某些團隊很有用，對另一些團隊則是錯的選擇。

1. **本機就用真正的 Kubernetes，用上線時的同一套方式部署。** 跟正式環境一致，值得多付出比 Compose 更重的代價。
2. **約定優於設定。** workspace 的結構、env 檔案的載入順序、volume 放在哪裡，都替你決定好了。
3. **腳本優於 DSL。** pipeline 的 stage 是在你選的容器裡跑的純 Bash，不是 Starlark 或 YAML schema。
4. **data 是系統的一部分。** 不是事後再手動重建的附屬品。
5. **agent 是參與者，它需要的是穩定、可重置的世界，而不是更聰明的指令。** 只要環境、code 與 data 都能透過同一組小而固定的指令讀取、操作和還原，agent 就能參與 SDLC 的各個階段。這比讓 agent 直接對 Kubernetes 即興發揮更安全，也更省成本。

## 研究方向

KDE-CLI 也是一個實驗：AI agent 的開發環境應該長什麼樣子。設計決策都記錄在 [`docs/adr/`](adr/) 的 ADR 裡。目前正在處理的問題：

- **完整固定一個系統：** 把 code commit 和 data digest 記錄在一起，讓一個 workspace commit 同時固定三個面向。
- **多專案系統：** 宣告專案之間的依賴、依序部署，並對整個環境而不只是單一專案做快照。
- **給 agent 的 checkpoint 與 rollback：** 一個輕量、非互動的存檔與還原迴圈，包住 agent 的每一次嘗試。
- **拋棄式的系統包：** 把整個系統（環境、code 與 data）打包成一個 image，任何人都能用 `docker run` 啟動（ADR-0005，草稿）。
- **不停機的快照：** 用存檔前的 hook 匯出資料庫，服務就不必停下來。

## 已知的缺口

- 「只需要 Docker」還沒有完全成立。主機目前還需要 `git`、`envsubst`、`openssl` 與 GNU coreutils，已計畫移除這些依賴。
- README 有英文版，但 CLI 訊息、程式註解和 `docs/` 底下的詳細文件都是繁體中文。對外的英文文字預計在正式擴大發布前完成。
- 集中式用法沒有權限控管。共用主機上的每個人都能操作所有專案，而且因為 Docker socket 會掛進工具容器，能使用 code-server 的人實際上等於擁有整台主機的權限。目前只適合彼此信任的內部團隊。
- CLI 以 Bash 實作。這讓它沒有額外的依賴，但較大的修改比較困難。

## 授權

Apache License 2.0。
