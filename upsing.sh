#!/usr/bin/env bash
# upsing —— 从 GitHub Release 安装 / 更新 sing-box 的官方 .deb 包
#
#   bash upsing.sh           安装 Release 列表里的第一个版本（可能是 alpha / beta 预发布版）；已是这个版本就什么都不做
#   bash upsing.sh ut        装 10ta/sing-box-ut 标为 latest 的版本（带 XHTTP 拆分上下行的版本，仅 amd64 / arm64）
#   bash upsing.sh link      把本脚本装成快捷命令 upsing：以后直接 upsing / upsing ut
#   FORCE=1 bash upsing.sh   版本相同也重新安装（可与 ut 一起用）
#   GITHUB_TOKEN=… bash upsing.sh   用 token 请求 API（限额 60 → 5000 次/小时；token 不进命令行）
#
# 只装程序、不改配置。装了新版本才会重启 sing-box（所有连接会断开一下）。日志：/var/log/upsing.log
set -uo pipefail

LOG="/var/log/upsing.log"
FORCE="${FORCE:-0}"

log() { echo "$*" | tee -a "$LOG"; }
fail() { log "[错误] $*"; exit 1; }

[[ $EUID -eq 0 ]] || { echo "[错误] 请用 root 运行"; exit 1; }

# ut 版每次发布都标为 latest，直接问它；不能取列表第一个：同一天的版本 GitHub 按文字排，ut.9 在 ut.14 前面。
# 官方的 latest 是正式版，要装预发布版只能看列表
case "${1:-}" in
    "")   REPO="SagerNet/sing-box"; QUERY="?per_page=5" ;;
    ut)   REPO="10ta/sing-box-ut"; QUERY="/latest" ;;
    link) install -m 755 "${BASH_SOURCE[0]:-}" /usr/local/bin/upsing 2>/dev/null \
              || { echo "[错误] 要先把脚本下载成文件再 link（不能是管道运行）"; exit 1; }
          echo "已安装快捷命令 upsing：官方版 upsing，ut 版 upsing ut（脚本有更新时重新 link 一次）"; exit 0 ;;
    *)    echo "用法: upsing.sh [ut|link]"; exit 1 ;;
esac

# 自动探测架构，映射到 sing-box release 文件命名规则
case "$(uname -m)" in
    x86_64)        ARCH="linux_amd64" ;;
    aarch64|arm64) ARCH="linux_arm64" ;;
    armv7l)        ARCH="linux_armv7" ;;
    *)             echo "[错误] 不支持的架构: $(uname -m)"; exit 1 ;;
esac

# 临时目录：/tmp 常是小 tmpfs，满了 curl 只会报 (23) 写入失败；挑第一个还有 100 MB 的目录
WORK=""
for d in "${TMPDIR:-/tmp}" /var/tmp /root; do
    [[ -d "$d" && -w "$d" ]] || continue
    avail=$(df -Pk "$d" 2>/dev/null | awk 'NR==2{print $4}')
    (( ${avail:-0} >= 102400 )) || continue
    WORK=$(mktemp -d -p "$d" upsing.XXXXXX) && break
done
[[ -n "$WORK" ]] || { echo "[错误] /tmp、/var/tmp、/root 都不足 100 MB 可用空间：df -h 看看，或先跑 diskfree"; exit 1; }
trap 'rm -rf "$WORK"' EXIT

# 用法：fetch <输出文件> <超时秒> <URL>；设置 HTTP_CODE，失败时 FETCH_ERR 写明原因
fetch() {
    local out="$1" max="$2" url="$3" rc
    FETCH_ERR=""
    if [[ -n "${GITHUB_TOKEN:-}" && "$url" == https://api.github.com/* ]]; then
        HTTP_CODE=$(printf 'header = "Authorization: Bearer %s"\n' "$GITHUB_TOKEN" \
            | curl -sSL -m "$max" -K - -D "$WORK/headers" -o "$out" -w "%{http_code}" "$url")
    else
        HTTP_CODE=$(curl -sSL -m "$max" -D "$WORK/headers" -o "$out" -w "%{http_code}" "$url")
    fi
    rc=$?
    case $rc in
        0)  ;;
        23) FETCH_ERR="写不进临时文件（磁盘满？）：$(df -h "$WORK" | awk 'NR==2{print $6" 剩 "$4}')" ;;
        28) FETCH_ERR="超时（${max} 秒）" ;;
        6|7|35) FETCH_ERR="连不上 GitHub（curl 退出码 ${rc}，DNS / 网络 / 代理）" ;;
        *)  FETCH_ERR="curl 退出码 ${rc}" ;;
    esac
    [[ -z "$FETCH_ERR" && "$HTTP_CODE" != 200 ]] && FETCH_ERR="HTTP ${HTTP_CODE}"
    if [[ "$HTTP_CODE" == 403 || "$HTTP_CODE" == 429 ]] && grep -qi '^x-ratelimit-remaining: *0' "$WORK/headers" 2>/dev/null; then
        local reset
        reset=$(grep -i '^x-ratelimit-reset:' "$WORK/headers" | tr -dc '0-9')
        FETCH_ERR+="：API 限额用完，$(date -d "@${reset:-0}" '+%H:%M') 恢复（或设 GITHUB_TOKEN）"
    fi
    [[ -z "$FETCH_ERR" ]]
}

: > "$LOG"
log "===== $(date '+%Y-%m-%d %H:%M:%S') 开始执行 ====="
log "架构: $(uname -m) -> ${ARCH}，来源: ${REPO}"

log "[1/4] 查询 GitHub 上的最新版本..."
if ! fetch "$WORK/releases.json" 30 "https://api.github.com/repos/${REPO}/releases${QUERY}"; then
    [[ "$HTTP_CODE" =~ ^[45] ]] && { head -c 300 "$WORK/releases.json" 2>/dev/null | tee -a "$LOG"; echo; }
    fail "GitHub API 请求失败：${FETCH_ERR}"
fi

TAG=$(grep -m1 '"tag_name":' "$WORK/releases.json" | sed -E 's/.*"tag_name": *"([^"]+)".*/\1/')
[[ -n "$TAG" ]] || fail "没能解析出 tag_name"
VERSION="${TAG#v}"

CURRENT=""
command -v sing-box >/dev/null && CURRENT=$(sing-box version 2>/dev/null | sed -n '1s/.*version //p')
log "[2/4] 最新版本 ${VERSION}，本机 ${CURRENT:-未安装}"
if [[ "$CURRENT" == "$VERSION" && "$FORCE" != 1 ]]; then
    log "已是最新版本，不安装、不重启（要重装：FORCE=1 bash upsing.sh）"
    exit 0
fi

# 文件名以发布里的为准：官方带版本号，ut 版不带
DOWNLOAD_URL=$(grep -oE "https://github.com/${REPO}/releases/download/${TAG}/sing-box_([^/\"]*_)?${ARCH}\.deb" "$WORK/releases.json" | head -n1)
[[ -n "$DOWNLOAD_URL" ]] || fail "${VERSION} 没有 ${ARCH} 的 .deb 包"
DEB_NAME="${DOWNLOAD_URL##*/}"
log "[3/4] 下载 ${DEB_NAME}"
if ! fetch "$WORK/${DEB_NAME}" 300 "${DOWNLOAD_URL}"; then
    fail "下载失败：${FETCH_ERR}"
fi
log "下载完成，$(wc -c < "$WORK/${DEB_NAME}") 字节"

log "[4/4] 安装"
dpkg -i "$WORK/${DEB_NAME}" 2>&1 | tee -a "$LOG"
[[ ${PIPESTATUS[0]} -eq 0 ]] || fail "dpkg 安装失败，sing-box 没有重启（还是原来的版本）"

if systemctl is-enabled --quiet sing-box 2>/dev/null || systemctl is-active --quiet sing-box 2>/dev/null; then
    systemctl restart sing-box && log "已重启 sing-box" || fail "sing-box 重启失败：journalctl -u sing-box -n 50"
else
    log "sing-box 服务没有启用，没有重启（配置好 /etc/sing-box/config.json 后自己启用）"
fi
log "===== $(date '+%Y-%m-%d %H:%M:%S') 完成：$(sing-box version 2>/dev/null | head -n1) ====="
