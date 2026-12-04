#!/bin/bash

# 測試 docker-install.sh：容器內 → 主機路徑換算、主機模式，以及組出的 docker run 參數
#
# 用假的 docker 指令（放在 PATH 最前面）模擬 docker info / inspect / run，
# 不需要真的 docker，也不會碰到 /usr/local。

echo "===== docker-install 測試 ====="
echo ""

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_ROOT="/tmp/kde-test-docker-install"
FAKE_BIN="${TMP_ROOT}/bin"
RUN_LOG="${TMP_ROOT}/run.log"
MARKER="${TMP_ROOT}/dockerenv"

TOTAL=0; PASS=0; FAIL=0
check() { # $1=描述 $2=條件結果(0/1)
    TOTAL=$((TOTAL+1))
    if [[ "$2" -eq 0 ]]; then echo "✅ $1"; PASS=$((PASS+1));
    else echo "❌ $1"; FAIL=$((FAIL+1)); fi
}

rm -rf "${TMP_ROOT}"
mkdir -p "${FAKE_BIN}"
touch "${MARKER}"

# 假 docker：掛載清單由 FAKE_MOUNTS 決定（每行 dst<TAB>src），run 的參數逐行寫入 RUN_LOG
cat > "${FAKE_BIN}/docker" <<'EOF'
#!/bin/bash
case "$1" in
    info) exit 0 ;;
    inspect)
        if [[ "$3" == *Mounts* ]]; then printf '%b' "${FAKE_MOUNTS}"; else echo "fake/code-server:test"; fi ;;
    run) shift; printf '%s\n' "$@" > "${RUN_LOG}" ;;
esac
EOF
chmod +x "${FAKE_BIN}/docker"

run_docker_install() { # $1=FAKE_MOUNTS
    rm -f "${RUN_LOG}"
    FAKE_MOUNTS="$1" RUN_LOG="${RUN_LOG}" PATH="${FAKE_BIN}:${PATH}" \
        KDE_DOCKER_INSTALL_DOCKERENV="${MARKER}" \
        bash "${REPO_ROOT}/docker-install.sh" > "${TMP_ROOT}/out.log" 2>&1
}

# 斷言 run 參數中有某一行（完全相符）
has_arg() { grep -qxF -- "$1" "${RUN_LOG}" 2>/dev/null; }

bash -n "${REPO_ROOT}/docker-install.sh"
check "docker-install.sh 語法正確" $?

# ---- 情境 1：repo 以 src:dst 掛載，主機路徑與容器路徑不同 ----
MOUNTS="/home/coder\t/host/ws/.code-server/cs\n"
MOUNTS+="/workspace\t/host/src\n"
MOUNTS+="/usr/local/lib/kde\t/opt/host-kde\n"
# 讓 REPO_ROOT 落在 /workspace 底下：用一個更長的掛載把 REPO_ROOT 對到主機路徑
MOUNTS+="${REPO_ROOT}\t/host/src/KDE-cli\n"
run_docker_install "${MOUNTS}"
check "情境 1：回傳 0" $?
has_arg "/host/src/KDE-cli:/src:ro"
check "情境 1：來源用最長前綴掛載換算出的主機路徑" $?
has_arg "/opt/host-kde:/opt/host-kde" && has_arg "KDE_INSTALL_LIB_DIR=/opt/host-kde"
check "情境 1：安裝目標為掛載來源的主機路徑（同路徑掛進輔助容器）" $?
has_arg 'bash local-install.sh && chmod -R a+rX "${KDE_INSTALL_LIB_DIR}"'
check "情境 1：安裝後補上 a+rX 權限" $?
has_arg "KDE_INSTALL_BIN_DIR=/tmp/bin"
check "情境 1：不動主機的 bin symlink" $?
has_arg "fake/code-server:test"
check "情境 1：預設沿用本容器的映像" $?

# ---- 情境 2：repo 在掛載的子目錄底下（前綴換算要保留剩餘路徑） ----
PARENT="$(dirname "${REPO_ROOT}")"
run_docker_install "/usr/local/lib/kde\t/usr/local/lib/kde\n${PARENT}\t/host/parent\n"
check "情境 2：回傳 0" $?
has_arg "/host/parent/$(basename "${REPO_ROOT}"):/src:ro"
check "情境 2：子目錄路徑正確接在主機掛載後" $?

# ---- 情境 3：kde 目錄掛的就是 repo 本身 → 不安裝 ----
run_docker_install "/usr/local/lib/kde\t/host/repo\n${REPO_ROOT}\t/host/repo\n"
check "情境 3：回傳 0" $?
[[ ! -f "${RUN_LOG}" ]]
check "情境 3：不執行 docker run" $?

# ---- 情境 4：kde 目錄不是掛載（映像內建） → 報錯 ----
run_docker_install "${REPO_ROOT}\t/host/repo\n"
[[ $? -ne 0 && ! -f "${RUN_LOG}" ]]
check "情境 4：kde 未從主機掛載時失敗且不執行 docker run" $?

# ---- 情境 5：repo 不在任何掛載底下 → 報錯 ----
run_docker_install "/usr/local/lib/kde\t/usr/local/lib/kde\n"
[[ $? -ne 0 && ! -f "${RUN_LOG}" ]]
check "情境 5：repo 不在掛載底下時失敗" $?

# ---- 情境 6：主機模式（預設路徑） ----
run_host_install() { # 其餘參數：額外的環境變數設定（VAR=value ...）
    rm -f "${RUN_LOG}"
    env RUN_LOG="${RUN_LOG}" PATH="${FAKE_BIN}:${PATH}" \
        KDE_DOCKER_INSTALL_DOCKERENV="${TMP_ROOT}/nope" "$@" \
        bash "${REPO_ROOT}/docker-install.sh" > "${TMP_ROOT}/out.log" 2>&1
}
run_host_install
check "情境 6：主機模式回傳 0" $?
has_arg "${REPO_ROOT}:/src:ro"
check "情境 6：來源直接用 repo 路徑" $?
has_arg "/usr/local/lib/kde:/usr/local/lib/kde" && has_arg "KDE_INSTALL_LIB_DIR=/usr/local/lib/kde"
check "情境 6：預設安裝到 /usr/local/lib/kde" $?
has_arg "/usr/local/bin:/usr/local/bin" && has_arg "KDE_INSTALL_BIN_DIR=/usr/local/bin"
check "情境 6：建立主機 /usr/local/bin/kde symlink" $?
has_arg "debian:stable-slim"
check "情境 6：預設使用 debian:stable-slim" $?

# ---- 情境 7：主機模式覆寫安裝路徑與映像 ----
run_host_install KDE_INSTALL_LIB_DIR=/opt/kde KDE_INSTALL_BIN_DIR=/opt/bin KDE_DOCKER_INSTALL_IMAGE=my/img
check "情境 7：回傳 0" $?
has_arg "/opt/kde:/opt/kde" && has_arg "KDE_INSTALL_LIB_DIR=/opt/kde" \
    && has_arg "/opt/bin:/opt/bin" && has_arg "KDE_INSTALL_BIN_DIR=/opt/bin" && has_arg "my/img"
check "情境 7：沿用 local-install.sh 的路徑變數與自訂映像" $?

# ---- 情境 8：主機模式拒絕相對路徑 ----
run_host_install KDE_INSTALL_LIB_DIR=relative/kde
[[ $? -ne 0 && ! -f "${RUN_LOG}" ]]
check "情境 8：相對安裝路徑失敗且不執行 docker run" $?

rm -rf "${TMP_ROOT}"

echo ""
echo "===== 結果：${PASS}/${TOTAL} 通過 ====="
[[ ${FAIL} -eq 0 ]]
