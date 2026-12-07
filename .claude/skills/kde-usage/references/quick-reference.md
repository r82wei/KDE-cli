# KDE-CLI 指令快速查詢

## 環境管理

### 基礎指令

```bash
# 初始化 KDE workspace（不是 git repo 時會執行 git init，不建立 commit）
kde init

# 列出所有環境
kde list
kde ls

# 顯示當前環境
kde current
kde cur

# 顯示 KDE 版本
kde version
kde -v
```

### 環境生命週期

```bash
# 建立/啟動環境
kde start <env_name> [kind|k3d|k8s] [config]
kde create <env_name> [kind|k3d|k8s] [config]

# 停止環境
kde stop [env_name] [-f|--force]

# 重啟環境
kde restart [env_name] [-f|--force]

# 切換環境
kde use [env_name]

# 查看環境狀態
kde status [json]

# 移除環境
kde remove <env_name>
kde rm <env_name>

# 重置環境：把 environments/<env>/ 還原成 workspace 目前 commit 的樣子（需為 git repo，不支援外部 K8s）
kde reset [env_name]                         # 預覽後逐類詢問
kde reset [env_name] -y                      # 不詢問，只刪除被 ignore 的狀態（非互動必須帶 -y）
kde reset [env_name] -y --untracked          # 一併刪除還沒 git add 的檔案
kde reset [env_name] -y --modified           # 一併把被修改的已追蹤檔案還原成 commit 的版本
```

**`kde reset` 的三類處理**（環境在執行中會先停止）：

| 類別 | 例子 | 處理 |
|---|---|---|
| 被 ignore 的狀態 | kubeconfig、pki、`.env`、`kind-config.yaml`、PVC 資料、專案的 code repo | 刪除（在容器內以 root 執行） |
| 還沒 `git add` 的檔案 | 剛寫好的 `deploy.sh`、新專案的 `project.env` | 詢問；`--untracked` 直接刪除 |
| 已追蹤但與 commit 不同 | 改過但還沒 commit 的 `project.env`、`values.yaml` | 詢問；`--modified` 以 `git restore` 還原 |

預覽會警告救不回來的東西：有未 commit 或未 push 修改的 code repo（只比對本機的 remote-tracking ref，不 fetch）、PVC 資料（並列出可能有 PVC 資料的專案，提示先執行 `kde proj data <project> save`；存檔在 `.kde-data/`，reset 不會刪除）、`.env` 裡的 port 等本機設定。`-y` 不詢問：第二、三類保留，除非另外帶 `--untracked`、`--modified`。stdin 不是終端又沒帶 `-y` 時直接拒絕，不等待輸入。

### 環境選項說明

**環境類型**:
- `kind` - Kind 本地開發環境（預設）
- `k3d` / `k3s` - K3D 本地開發環境
- `k8s` - 外部 Kubernetes 環境

**範例**:
```bash
# 建立 Kind 環境
kde start dev-env kind
kde start dev-env --kind

# 建立 K3D 環境
kde start test-env k3d
kde start test-env --k3d

# 連接外部 K8s 環境
kde start prod-env k8s
kde start prod-env --k8s

# 使用自訂配置檔案
kde start custom-env kind ./custom-config.yaml
```

## 專案管理

### 基礎指令

```bash
# 列出專案
kde project list
kde project ls
kde proj ls
kde namespace ls
kde ns ls

# 建立專案
kde project create <project_name>
kde proj create <project_name>

# 刪除專案
kde project remove <project_name>
kde project rm <project_name>
kde proj rm <project_name>
```

### Git 整合

```bash
# 從 Git 抓取專案
kde project fetch <project_name> <git_url> <branch>
kde proj fetch <project_name> <git_url> <branch>

# 更新專案（git pull）
kde project pull [project_name]
kde proj pull [project_name]

# 強制重新抓取（刪除後重新 clone）
kde project pull [project_name] --force
kde project pull [project_name] -f
```

### 專案部署

```bash
# 執行 Pipeline（部署）
kde project pipeline [project_name]
kde project deploy [project_name]
kde proj deploy [project_name]

# Pipeline 進階選項
kde project pipeline <project_name> --from <step>    # 從特定步驟開始
kde project pipeline <project_name> --to <step>      # 執行到特定步驟
kde project pipeline <project_name> --only <step>    # 只執行特定步驟
kde project pipeline <project_name> --manual         # 觸發 MANUAL_ONLY 階段並自動執行 script
kde project pipeline <project_name> --shell          # 進入互動式環境除錯（隱含 --manual）
kde project pipeline <project_name> --no-tty         # 不使用 TTY 模式執行（AI agent / CI 適用）

# 解除部署
kde project undeploy <project_name>
kde proj undeploy <project_name>

# 重新部署（undeploy + pipeline）
kde project redeploy <project_name>
kde proj redeploy <project_name>
```

### 何時用 deploy，何時用 redeploy

**直接用 `deploy`**（不需要先清除現有部署）：
- 首次部署專案
- 修改程式碼、image、env var、K8s manifest，且 `deploy.sh` 使用 `kubectl apply -f` 或 `helm upgrade`（支援就地更新）
- 修改程式碼且使用 Kind volume mount + hot reload（watcher 自動重啟，甚至不需要重新 deploy）

**用 `redeploy`**（= `undeploy` + `deploy`，需要先清除現有資源）：
- 需要執行 `undeploy.sh` 才能乾淨重建的情況（例如 `deploy.sh` 使用 `kubectl create` 而非 `apply`）
- StatefulSet 有不相容的欄位變更，`kubectl apply` 無法就地更新
- 部署狀態損壞、資源卡住，需要完整重建

### 專案容器

```bash
# 進入開發容器（預設）
kde project exec <project_name>
kde project exec <project_name> develop
kde project exec <project_name> dev
kde proj exec <project_name>

# 進入部署容器
kde project exec <project_name> deploy
kde project exec <project_name> dep

# 指定端口
kde project exec <project_name> develop 3000
kde project exec <project_name> deploy 8080

# 掛載額外 Volume（可重複使用 -v）
kde proj exec <project_name> -v /local/path:/container/path
kde proj exec <project_name> develop -v /path1:/path1 -v /path2:/path2
kde proj exec <project_name> deploy 8080 -v /data:/data

# 非互動式執行指令（不使用 TTY，適合 AI agent / 腳本）
kde proj exec <project_name> --command "ls -la"
kde proj exec <project_name> deploy --command "kubectl get pods"

# 組合使用 -v 與 --command
kde proj exec <project_name> --command "ls /data" -v /local/data:/data
```

### 專案監控

```bash
# 查看 Pod 日誌（預設 100 行）
kde project tail <project_name>
kde proj tail <project_name>

# 指定 Pod 和行數
kde project tail <project_name> <pod_name> [line_count]
kde proj tail <project_name> <pod_name> 200

# 非互動式模式（AI agent / 腳本，不需要 TTY）
kde proj tail <project_name> <pod_name> --no-tty
kde proj tail <project_name> <pod_name> 200 --no-tty

# 列出專案的 Pods
kde project pod <project_name>

# 進入 Pod Shell
kde project pod-exec <project_name> [pod_name]
kde project pod-exec <project_name> <pod_name> --command "<script>"   # 非互動式執行指定指令（AI agent 適用）
kde project pod-exec -h                                               # 查看詳細說明
```

### 專案 data（PVC 資料）的保存與還原

只支援 kind / k3d。data 以叢集上的 PVC 為準，PVC 對應的目錄是 git repo 時當成 code，不保存。

```bash
# 存檔到本機 .kde-data/<env>/<project>/（會依原本的狀態停止服務，或先啟動環境並部署；結束後回到原本的狀態）
kde proj data <project_name> save                 # 詢問後執行（非互動必須帶 -y）
kde proj data <project_name> save -y --push       # 不詢問，存完直接推到 registry
kde proj data <project_name> save -t bug-1234     # 自訂 tag（預設為時間戳）

# 推送本機的存檔到 KDE_DATA_REPOSITORY（預設最新一份），寫入專案目錄的 data.env（要 commit）
kde proj data <project_name> push [<tag>]

# 還原（專案必須沒在跑，請先 kde proj undeploy）；先找本機，沒有才從 registry 拉
kde proj data <project_name> restore                         # 依 data.env 的 KDE_DATA_REF
kde proj data <project_name> restore <tag>                   # 本機的 tag
kde proj data <project_name> restore <repo>@sha256:<digest>  # registry 上的存檔
kde proj data <project_name> restore <tag> -f                # 目標目錄非空時，舊目錄改名為 .bak-<時間戳>

# 列出存檔
kde proj data <project_name> list                 # 本機（標示已推送、長期保留、data.env 引用的那份）
kde proj data <project_name> list --remote        # registry 上的 tag

# 刪除一份本機存檔（不動 registry）；非互動環境要帶 -y
kde proj data <project_name> delete <tag> [-y]
```

| 設定 | 位置 | 說明 |
|---|---|---|
| `KDE_DATA_REPOSITORY` | `kde.env`（可在 `project.env` 覆寫） | 推送的 registry，例如 `registry.example.com/kde-data`，沒有預設值 |
| `KDE_DATA_EXCLUDE` | `project.env` | 不保存的 PVC，逗號分隔（只有黑名單） |
| `KDE_DATA_KEEP` | `kde.env` / `project.env` | 本機保留份數（預設 5），超過時逐一詢問刪除或長期保留；非互動環境只警告，用 `delete <tag> -y` 清理 |

workspace 的 `.gitignore` 必須有 `/.kde-data`（既有 workspace 請手動加上），否則 `save` 會拒絕。pipeline 部署時不可以再次 init 或 seed。詳見 [專案文件](../../../../docs/core/project.md)。

## 開發工具

### K9s 終端機管理工具

```bash
# 啟動 K9s
kde k9s

# 指定端口
kde k9s -p <port>
kde k9s --port <port>

# 指定 Namespace
kde k9s -n <namespace>
kde k9s --namespace <namespace>

# 組合使用
kde k9s -p 8080 -n myapp
```

**K9s 快捷鍵**:
- `1-9` - 切換資源視圖
- `d` - 描述資源
- `l` - 查看日誌
- `s` - 進入 Shell
- `e` - 編輯資源
- `Ctrl-K` - 刪除資源
- `q` - 返回上層
- `Ctrl-C` - 退出

### Headlamp K8S Web UI Dashboard

```bash
# 啟動 Headlamp（預設端口 4466）
kde headlamp

# 指定端口
kde headlamp -p <port>
kde headlamp --port <port>

# 背景執行
kde headlamp -d
kde headlamp -p 8080 -d
```

### K8S Dashboard Web UI

```bash
# 啟動 Dashboard（預設 HTTPS，端口 8443）
kde dashboard

# 指定端口
kde dashboard -p <port>
kde dashboard --port <port>

# 使用 HTTP（不安全模式）
kde dashboard --insecure
kde dashboard -p 8080 --insecure
```

### Code Server

```bash
# 啟動 Code Server（預設端口 8080）
kde code-server

# 指定端口
kde code-server -p <port>
kde code-server --port <port>

# 背景執行
kde code-server -d
kde code-server --daemon

# -d 啟動的容器會套用 --restart unless-stopped：
# 主機重開機後會自動啟動（前提是 docker 服務本身有設定開機啟動）
# 手動 docker stop 過的容器不會被自動拉回；要完全停用自動重啟：
docker update --restart=no <name>

# 指定容器名稱（同時啟動多個實例時用來區分，預設 code-server）
kde code-server -n <name>
kde code-server --name <name>

# 指定掛載目錄/檔案（預設當前路徑）與開啟的資料夾（預設第一個目錄型掛載）
kde code-server -v <mount_dir>
kde code-server -v <mount_dir> -w <open_dir>

# -v 可重複指定多次，掛載多個資料夾或單一檔案
kde code-server -v ~/proj-a -v ~/proj-b -v ~/.gitconfig
# 未指定 -w 時開啟第一個「目錄型」掛載（此例為 ~/proj-a）

# -v 支援 docker 風格的 src[:dst[:ro|rw]]：dst 指定 container 內掛載路徑，可加 :ro/:rw
# src 未帶 dst 時 container 路徑 = host 路徑；dst 必須是絕對路徑
kde code-server -v ./aio -v .claude:/home/coder/.claude:ro
# 此例開啟第一個目錄型掛載 ./aio 的 container 路徑

# 啟動時安裝 AI agent（-a 可重複指定多次，目前支援 claude、codex）
kde code-server -a claude
kde code-server --agent claude --agent codex
# 已安裝的 agent 會跳過；agent 裝在容器的 ~/.local/bin，隨 code-server 設定目錄持久保存
# 安裝失敗只會警告，不會阻擋 code-server 啟動
# 強制重裝：
KDE_CODE_SERVER_AI_AGENTS_REINSTALL=true kde code-server -a claude
# 注意：-a 需要此功能上線後才建置的映像檔，較舊的快取映像檔會讓 -a 靜默失效；
# 請先執行 docker pull r82wei/kde-code-server:latest

# 組合使用
kde code-server -p 9090 -d

# 同時啟動多個實例（用不同的 port 與 -n 名稱）
kde code-server -d -p 8080 -n code-server-a
kde code-server -d -p 8081 -n code-server-b

# 只掛載/開啟某個 project 目錄（隔離，不掛整個 workspace）
cd environments/dev/namespaces/api && kde code-server -d   # 預設掛當前路徑
kde code-server -d -v ./environments/dev/namespaces/api    # 明確指定
```

> 註：`kde code-server` 會自動把主機當前的 kde-cli 掛載進容器，容器內 `kde` 版本與主機一致。
> 若主機未安裝 kde-cli，也可直接 `docker run r82wei/kde-code-server:latest`（用 image 內建版本），詳見 README 的「免安裝」章節。

### OpenClaw

```bash
# 一次性初始化精靈（必須先跑過才能 run，不需要 gateway 已啟動）
# 精靈已釘住第一個 agent 的名稱為 main，不會再問；改成別的名字會讓 provider 憑證
# 寫進 config roster 認不得的 agent，聊天時回 401 Missing bearer
kde openclaw onboard
kde openclaw onboard -f    # 已初始化時跳過覆寫確認

# 背景常駐啟動 gateway（主機側預設端口 18789，容器內固定 18789）
kde openclaw run
kde openclaw run -p 19000
OPENCLAW_PORT=19000 kde openclaw run    # 環境變數；-p 優先於此，兩者都優先於內建預設

# 互動進入 OpenClaw TUI
kde openclaw tui

# 進入容器的 bash（exec 不代入 openclaw，指令原封不動交給 bash -c）
kde openclaw exec                                # 互動進入 bash
kde openclaw exec "openclaw doctor"              # 非互動執行指令
kde openclaw exec --command "openclaw doctor"     # 等效寫法（指令只能給一次）

# 查看 gateway 容器日誌（容器存在即可，已 crash 退出也看得到）
kde openclaw log                # 最後 100 行，印完就結束
kde openclaw log -f             # 跟隨（--follow 亦可）
kde openclaw log --tail 500     # 改行數

# 取得 dashboard 的 auth token（stdout 只有 token，gateway 沒在跑也能取）
kde openclaw token
kde openclaw token | xclip -sel clip

# 首次用瀏覽器連 dashboard：需要一次性的裝置配對，此指令鑄 owner 配對連結
# （約 10 分鐘失效、只能用一次、只綁定第一個打開它的瀏覽器 profile）
kde openclaw dashboard
kde openclaw dashboard --json   # 原始 JSON

# 停止並移除容器（冪等，容器不存在時不視為錯誤）
kde openclaw stop

# 先 stop 再 run；未指定 port 時沿用現有容器目前發布的 port（不會悄悄退回預設）
kde openclaw restart
kde openclaw restart -p 20000     # 明確指定時以指定值為準（-p 18789 也勝過沿用）

# 拉取映像的最新版本；映像真的變了才重啟（沒新版不會白白中斷 gateway）
# 需要這個是因為 docker run 預設不問 registry：本地有 latest 就直接用舊的
# 手動備份 .openclaw-home（容器運行中會先問過，-f 略過）
# 會停止容器再備份再啟動回來：停掉之後才沒有行程在寫 sqlite，快照才一致
kde openclaw backup

kde openclaw upgrade

# 從備份還原資料與映像版本（備份由 upgrade 自動建立，保留最新 3 份）
# 不改 kde.env：映像釘選寫在本機的 .openclaw-image（釘選生效時會印出該路徑），upgrade 會解除
kde openclaw downgrade            # 列出備份並互動選擇
kde openclaw downgrade --list     # 只看有哪些備份
kde openclaw downgrade 2 -f       # 直接還原第 2 份，略過確認

# 刪除 workspace 的 .openclaw-home（容器運行中則拒絕，需先 stop）
kde openclaw reset
kde openclaw reset -f
```

> Dashboard 與 gateway 共用同一 port，開 `http://localhost:<port>` 即可存取。
> `OPENCLAW_PORT` 刻意不寫入 `kde.env`（kde.env 隨 workspace 版控同步，port 是每台機器各自的環境條件，同步只會互相干擾）；`OPENCLAW_IMAGE` 則會寫入 `kde.env`。
> `run` 偵測到尚未初始化會報錯並提示先執行 `onboard`，不會自動代跑。
> 容器內的 agent 一啟動就有 `kde-usage` skill（CLI 自帶的那份以唯讀掛到 `~/.agents/skills`，不需要 `kde claude-skill install`，也不會隨 CLI 升級而過期）。以 `kde openclaw exec "openclaw skills list" | grep kde-usage` 確認。
> 容器也會帶入 `KDE_PATH`，所以容器內的 `kde` 在**任何 cwd** 下都指向掛進來的 workspace——OpenClaw agent 的 cwd 是它自己的家目錄 `~/.openclaw/workspace`，不帶這個變數的話它跑 `kde` 只會得到「kde.env 不存在，請先執行 kde init」。
> 詳細說明見 [OpenClaw 文檔](../../../../docs/core/dev-tools/openclaw.md)。

### 容器環境操作

```bash
# 進入 K8s 節點容器（互動式）
kde exec [env_name]

# 在 K8s 節點容器執行指定指令（非互動式，不使用 TTY）
kde exec [env_name] --command "<command>"

# 範例
kde exec --command "kubectl get nodes"
kde exec dev-env --command "kubectl get pods -A"

# 載入 Docker 映像（Kind/K3D only）
kde load-image <image> [env_name]
```

### Port Forward

```bash
# 互動式選擇
kde expose

# 直接指定參數
kde expose <namespace> service <service_name> <target_port> <local_port>
kde expose <namespace> pod <pod_name> <target_port> <local_port>

# 背景執行
kde expose -d <namespace> service <service_name> <target_port> <local_port>

# 範例
kde expose myapp service myapp-svc 8080 3000
kde expose myapp pod myapp-pod 8080 3000
```

## 雲端代理工具

### Ngrok

```bash
# 連接到 Ingress
kde ngrok ingress

# 連接到 Service
kde ngrok service

# 連接到 Pod
kde ngrok pod

# 連接到自訂 URL
kde ngrok http://localhost:8080
kde ngrok http://192.168.1.100:3000
```

### Cloudflare Tunnel

```bash
# 快速模式（隨機網址，無需登入）
kde cloudflare-tunnel url -q
kde cloudflare-tunnel url --quick

# 自訂域名模式（需要 Cloudflare 帳號）
kde cloudflare-tunnel service -d myapp.example.com
kde cloudflare-tunnel service --domain myapp.example.com

# 連接到 Service
kde cloudflare-tunnel service -d <domain>
kde cloudflare-tunnel service -n <namespace> -s <service> -p <port>

# 連接到 Pod
kde cloudflare-tunnel pod -d <domain>
kde cloudflare-tunnel pod -n <namespace> --pod <pod_name> -p <port>

# 連接到自訂 URL
kde cloudflare-tunnel url -u http://localhost:8080
kde cloudflare-tunnel url -u http://192.168.1.1 -d myapp.example.com

# 指定 Docker 網路
kde cloudflare-tunnel url -u http://localhost:8080 --network host
```

**選項說明**:
- `-q, --quick` - 使用快速模式（隨機網址）
- `-d, --domain` - 指定自訂域名
- `-u, --url` - 指定目標 URL
- `-n, --namespace` - 指定 Namespace
- `-s, --service` - 指定 Service 名稱
- `--pod` - 指定 Pod 名稱
- `-p, --port` - 指定端口
- `--network` - 指定 Docker 網路

### Telepresence

```bash
# 列出連線狀態
kde telepresence list [namespace]

# Replace 模式（攔截流量 + 停止遠端 Pod）
kde telepresence replace [namespace] [workload]

# Intercept 模式（攔截流量 + 不停止遠端 Pod）
kde telepresence intercept [namespace] [workload]

# Wiretap 模式（複製流量 + 不攔截）
kde telepresence wiretap [namespace] [workload]

# Ingest 模式（僅連線 K8s 環境，不攔截流量）
kde telepresence ingest [namespace] [workload]

# 卸載代理程式
kde telepresence uninstall [namespace]

# 停止所有連線
kde telepresence clear
```

**模式說明**:
- **Replace**: 攔截流量並停止遠端 Pod 運行
- **Intercept**: 攔截流量但不停止遠端 Pod
- **Wiretap**: 複製流量但不攔截（觀察模式）
- **Ingest**: 僅連線環境，不攔截流量

## 其他工具

### Claude Code Skill

```bash
# 安裝 KDE Claude Code 技能（只需執行一次）
kde claude-skill install

# 更新到最新版本
kde claude-skill update

# 確認安裝狀態
kde claude-skill status
```

安裝後 Claude Code 會自動在 KDE workspace 環境下載入 skill，了解 `kde` 指令的正確操作方式。詳細說明請參考 [Claude Code Skill 文件](../../../../docs/core/dev-tools/claude-skill.md)。

### Alias（Tmux 快捷方式）

```bash
# 建立 alias 到當前目錄
kde alias <name>

# 建立 alias 到指定目錄
kde alias <name> <path>

# 範例
kde alias workspace ~/projects/myworkspace
kde alias myproject
```

**注意**: 需要安裝 tmux 才能使用此功能

## 常用工作流程範例

### 快速開始開發環境

```bash
# 1. 初始化 KDE
kde init

# 2. 建立並啟動開發環境
kde start dev-env kind

# 3. 建立專案（互動式，包含 git clone）
kde project create myapp

# 4. 部署專案
kde project deploy myapp

# 5. 查看日誌
kde project tail myapp
```

### 本地開發與除錯

**方式 A：Hot Reload 模式（Kind + Volume Mount）**

使用 local-path 將專案目錄掛載進 Pod，搭配 watch 模式（nodemon、air 等），
修改程式碼即自動重啟，**不需要 redeploy**：

```bash
# 修改程式碼後確認 watcher 有接收到變更
kde project tail myapp
```

**方式 B：Pipeline Deploy 模式**

```bash
# deploy.sh 使用 kubectl apply -f 或 helm upgrade 時，直接 deploy 即可
kde project deploy myapp

# 需要先清除現有資源才能重建時，才用 redeploy（undeploy + deploy）
kde project redeploy myapp

# 查看運行狀態
kde k9s
```

### 多環境管理

```bash
# 建立多個環境
kde create dev-env kind
kde create test-env k3d
kde create staging-env k8s

# 列出所有環境
kde list

# 切換環境
kde use dev-env
kde use test-env

# 查看當前環境
kde current

# 查看所有環境狀態
kde status
```

### 外部存取設定

```bash
# 方式 1: 使用 Ngrok（快速測試）
kde ngrok service

# 方式 2: 使用 Cloudflare Tunnel（安全穩定）
kde cloudflare-tunnel service -d myapp.example.com

# 方式 3: Port Forward（本地存取）
kde expose myapp service myapp-svc 8080 3000

# 方式 4: 建立 Ingress
kde project ingress myapp
```

### Telepresence 本地開發

```bash
# 1. 啟動 Telepresence Intercept
kde telepresence intercept myapp myapp-deployment

# 2. 選擇要開發的專案
# （系統會顯示選單）

# 3. 系統自動進入開發容器
# （可以存取 K8s 環境內的所有服務）

# 4. 完成後停止連線
kde telepresence clear
```

### 專案集合部署

```bash
# 1. 從 Git 抓取專案集合
kde projects fetch https://github.com/user/projects.git main

# 2. 更新所有專案
kde projects pull

# 3. 連結專案
kde projects link

# 4. 進入專案集合環境
kde projects exec
```

## 環境變數

### 主要環境變數

```bash
KDE_PATH              # KDE 工作區根目錄（可由呼叫端帶入，見下方說明）
KDE_CLI_PATH          # KDE CLI 安裝目錄
KDE_SCRIPTS_PATH      # KDE 腳本目錄
ENVIROMENTS_PATH      # 環境目錄路徑
CUR_ENV               # 當前環境名稱
KUBECONFIG            # Kubernetes 配置檔案路徑
```

> **`KDE_PATH` 是唯一可以「帶入」的**：其餘都由 `kde` 自行推導。帶入時 `kde` 直接採用該值，
> 不再由 `$PWD` 往上找 `kde.env`；未帶入（或為空字串）才走原本的往上找。
>
> 這個出口是為了容器內的 agent：`$PWD` 推導的前提是「執行 kde 的人就站在 workspace 裡」，
> 對人類成立，對 OpenClaw agent 不成立（它的 cwd 是 `~/.openclaw/workspace`）。
> `kde openclaw` 因此會把 `KDE_PATH` 帶進容器，讓 `kde` 在任何 cwd 下都指向同一個 workspace。

給人用的等效寫法是全域旗標 `-C` / `--workspace`：

```bash
kde -C ~/KDE-workspace status        # 從任何目錄操作指定的 workspace
kde --workspace ~/KDE-workspace ls   # 等效的長旗標
kde -C ./workspace current           # 相對路徑會被絕對化
kde -C ~/new-workspace init          # 在任意路徑初始化一個新 workspace
```

| 規則 | 說明 |
|---|---|
| 位置 | 必須寫在 command **之前**（`kde -C <path> <command>`） |
| 優先序 | `-C` > 帶入的 `KDE_PATH` > `$PWD` 往上找 |
| 不往上找 | 明確指定就照字面採用。否則 `kde -C <ws>/sub init` 會往上找到 `<ws>`，把模板灌進父目錄 |
| 絕對化 | 內部會 `readlink -f`。`KDE_PATH` 會被烤進容器的 `-v` 與 `--workdir`，相對路徑會讓 Docker 直接失敗 |
| 為什麼不是 `-w` | `kde code-server -w/--workdir` 已經是「code-server 開哪個資料夾」，而兩者可以同時出現在一行（`kde -C ~/ws code-server -w /ws/proj`）。`-C` 沿用 git / make 的慣例 |

指定的路徑不對時，錯誤訊息會跟「推導不到」分開講——因為對明確指定的路徑建議 `kde init`
是錯的建議（那會把模板灌進你剛剛指錯的地方）：

```
❌ 指定的 workspace 目錄不存在：/tmp/nope
❌ 指定的 workspace 沒有 kde.env：/tmp
   若要在該路徑初始化：kde -C /tmp init
```

### 環境配置變數

```bash
ENV_NAME              # 環境名稱
ENV_TYPE              # 環境類型（kind/k3d/k8s）
K8S_CONTAINER_NAME    # K8s 容器名稱
DOCKER_NETWORK        # Docker 網路名稱
STORAGE_CLASS         # 儲存類別
```

### 映像環境變數

```bash
KIND_IMAGE                      # Kind 映像
K3D_IMAGE                       # K3D 映像
KDE_DEPLOY_ENV_IMAGE           # 部署環境映像
NGROK_PROXY_IMAGE              # Ngrok 代理映像
CLOUDFLARE_TUNNEL_PROXY_IMAGE  # Cloudflare Tunnel 映像
K8S_UI_DASHBOARD_IMAGE         # Dashboard 映像
K9S_IMAGE                      # K9s 映像
TELEPRESENCE_IMAGE             # Telepresence 映像
CODE_SERVER_IMAGE              # Code Server 映像
```

## 配置檔案結構

### 工作區根目錄

```
KDE_PATH/
├── kde.env           # 主要環境變數配置
├── current.env       # 當前環境配置
├── ngrok.env         # Ngrok 配置（可選）
├── environments/     # 環境目錄
└── docs/            # 文件目錄（kde init 後建立）
```

### 環境目錄結構

```
environments/<env_name>/
├── k8s.env              # 環境基本配置
├── .env                 # 環境本地配置
├── kubeconfig/          # Kubernetes 配置
│   └── config
├── kind-config.template.yaml  # Kind 配置模板（可選，自訂配置用）
├── kind-config.yaml     # Kind 配置（Kind 環境，每次 start 從模板重新渲染，勿手動修改）
├── k3d-config.yaml      # K3D 配置（K3D 環境，每次 start 從模板重新渲染，勿手動修改）
├── pki/                 # PKI 憑證目錄
└── namespaces/          # 專案目錄
    └── <project_name>/
        ├── project.env      # 專案配置
        ├── build.sh         # 建置腳本
        ├── deploy.sh        # 部署腳本
        ├── undeploy.sh      # 卸載腳本
        └── <repo_name>/     # Git 倉庫內容
```

> kind/k3d 配置模板中的 `${VAR}` 可引用 `kde.env`、`k8s.env`、`.env` 的變數；
> 修改這些檔案或模板後，`kde stop` + `kde start` 重啟環境即生效。
> 要調整 port 或掛載等配置，請改模板或環境變數檔，不要直接改生成的 `kind-config.yaml` / `k3d-config.yaml`。

### 專案配置檔案 (project.env)

```bash
GIT_REPO_URL=https://github.com/user/repo.git
GIT_REPO_BRANCH=main
DEVELOP_IMAGE=node:18
DEPLOY_IMAGE=r82wei/deploy-env:1.0.0
```

## 常見選項參數

### 通用選項

```bash
-h, --help          # 顯示說明
-v, --version       # 顯示版本
-f, --force         # 強制執行
-d, --daemon        # 背景執行
```

### 端口選項

```bash
-p, --port <port>   # 指定端口
--insecure          # 使用 HTTP 而非 HTTPS
```

### Namespace 選項

```bash
-n, --namespace <ns>  # 指定 Namespace
```

## 指令別名速查

### 環境管理別名

```bash
kde ls          → kde list
kde cur         → kde current
kde rm          → kde remove
```

### 專案管理別名

```bash
kde proj        → kde project
kde namespace   → kde project
kde ns          → kde project
kde projs       → kde projects
```

### 專案指令別名

```bash
kde proj ls     → kde project list
kde proj rm     → kde project remove
kde proj dep    → kde project deploy
```

## 故障排除

### 檢查環境狀態

```bash
# 查看所有環境狀態
kde status

# 查看當前環境
kde current

# 檢查 K8s 連線
kubectl get nodes
kubectl get pods -A
```

### 重啟環境

```bash
# 重啟當前環境
kde restart

# 重啟指定環境
kde restart <env_name>

# 強制停止後重啟
kde stop <env_name> --force
kde start <env_name>
```

### 環境清理

```bash
# 重置環境：還原成 workspace 目前 commit 的樣子（PVC 資料與 code repo 一併清除，專案定義保留）
kde reset <env_name>

# 完全移除環境
kde remove <env_name>

# 清理 Docker 資源
docker system prune -a
```

### 查看日誌

```bash
# 查看專案 Pod 日誌
kde project tail <project_name>

# 查看特定 Pod 日誌
kubectl logs <pod_name> -n <namespace>

# 查看事件
kubectl get events -A
```

### 網路除錯

```bash
# 進入 K8s 節點容器（互動式）
kde exec

# 非互動式執行指令（AI agent / 腳本）
kde exec --command "kubectl get nodes"
kde exec --command "ip addr"

# 檢查網路配置
ip addr
ip route

# 檢查 DNS
nslookup kubernetes.default
```

## 最佳實踐

### 命名慣例

- **環境名稱**: `dev-env`, `test-env`, `prod-env`
- **專案名稱**: 使用小寫字母和連字號（如 `my-app`, `api-service`）
- **映像標籤**: `dev`, `test`, `prod`

### 環境選擇

- **本地開發**: 使用 `kind` 或 `k3d`
- **測試環境**: 使用 `k3d`（較輕量）
- **生產環境**: 使用外部 `k8s`

### 開發工作流程

1. 使用 `kde project exec` 進入開發容器
2. 在容器內進行開發和測試
3. 重新部署：
   - Hot reload 模式（Kind + volume mount）：修改程式碼後 `kde proj tail` 確認 watcher 接收到變更，不需要重新 deploy
   - `deploy.sh` 用 `kubectl apply` 或 `helm upgrade`：直接 `kde proj deploy` 即可
   - 需要清除現有部署再重建：`kde proj redeploy`
4. 使用 `kde k9s` 或 `kde dashboard` 監控狀態

### 安全性建議

- 生產環境使用 HTTPS (Dashboard)
- 定期更新 Token 和憑證
- 限制 Dashboard 和工具的存取
- 使用 Cloudflare Tunnel 而非 Ngrok（生產環境）
- 妥善管理 `ngrok.env` 等敏感配置

### 效能優化

- 定期清理不需要的映像和容器
- 使用 `kde load-image` 預載常用映像
- 監控資源使用（`kubectl top nodes/pods`）
- 適當配置資源限制

## 快速參考卡片

### 環境管理
```bash
kde init                           # 初始化
kde start <env> [kind|k3d|k8s]    # 建立/啟動
kde use <env>                      # 切換
kde status                         # 查看狀態
kde reset <env> [-y]               # 還原成 commit 的樣子
kde rm <env>                       # 移除
```

### 專案管理
```bash
kde proj create <name>             # 建立專案
kde proj fetch <name> <url> <br>   # 抓取專案
kde proj deploy <name>             # 部署專案
kde proj exec <name>               # 進入容器
kde proj tail <name>               # 查看日誌
```

### 開發工具
```bash
kde k9s                           # 終端機管理
kde dashboard                     # Web UI
kde exec                          # 進入節點
kde expose                        # Port Forward
```

### 雲端代理
```bash
kde ngrok service                 # Ngrok
kde cloudflare-tunnel service     # Cloudflare
kde telepresence intercept        # Telepresence
```

## 進階主題

更多詳細資訊，請參考：

- [環境管理詳細指南](./environment-management.md)
- [專案管理詳細指南](./project-management.md)
- [開發工具詳細指南](./operations-tools.md)
- [雲端代理工具詳細指南](./cloud-proxy-tools.md)
- [CICD Pipeline 指南](./cicd-pipeline.md)
- [工作區管理](./workspace.md)
