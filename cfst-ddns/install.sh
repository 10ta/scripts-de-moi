#!/usr/bin/env bash
# 安装 / 更新 cfst-ddns。重复运行即可把 cfst 升级到最新版，不会覆盖已有配置。
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "请用 root 运行"; exit 1; }
cd "$(dirname "$0")"

DIR=/opt/cfst-ddns
GH_PROXY="${GH_PROXY:-}"   # GitHub 下载慢时可设为你的反代前缀，如 GH_PROXY=https://xxx/
ENV=/etc/cfst-ddns.env

command -v curl >/dev/null && command -v jq >/dev/null || apt-get install -y curl jq

# ---------- 专用用户的固定 UID ----------
# sing-box TUN 靠 exclude_uid 放行这个用户直连，所以 UID 必须固定、而且和 sing-box 配置一致。
# 取值顺序：环境变量 CFST_UID > /etc/cfst-ddns.env 里的 CFST_UID= > 首次安装时询问（直接回车 = 950）> 950。
# 定下来后写进 /etc/cfst-ddns.env；已有用户的 UID 不一样就改过来（update.sh 不会询问，按上面的顺序取）
env_uid() { [[ -f "$ENV" ]] || return 0; sed -n 's/^CFST_UID=["'\'']\{0,1\}\([0-9]*\).*/\1/p' "$ENV" | tail -n1; }
WANT="${CFST_UID:-$(env_uid)}"
if [[ -z "$WANT" && ! -f "$ENV" && -t 0 ]]; then
  read -r -p "测速专用用户 cfst-ddns 的 UID（要填进 sing-box TUN 的 exclude_uid）[950]: " WANT
fi
WANT="${WANT:-950}"
[[ "$WANT" =~ ^[1-9][0-9]*$ ]] || { echo "CFST_UID 必须是正整数，当前是「$WANT」"; exit 1; }
CFST_UID=$WANT
owner_of() { getent passwd "$1" | cut -d: -f1; }
gowner_of() { getent group "$1" | cut -d: -f1; }

if ! id cfst-ddns >/dev/null 2>&1; then
  if [[ -n "$(owner_of "$CFST_UID")" ]]; then
    echo "UID $CFST_UID 已被 $(owner_of "$CFST_UID") 占用，请换一个：CFST_UID=951 ./install.sh"; exit 1
  fi
  if getent group cfst-ddns >/dev/null; then groupmod -g "$CFST_UID" cfst-ddns 2>/dev/null || true
  elif [[ -z "$(gowner_of "$CFST_UID")" ]]; then groupadd --system --gid "$CFST_UID" cfst-ddns
  else groupadd --system cfst-ddns; fi
  useradd --system --uid "$CFST_UID" --gid cfst-ddns --no-create-home \
    --home-dir /var/lib/cfst-ddns --shell /usr/sbin/nologin cfst-ddns
  echo "UID：已创建测速用户 cfst-ddns（UID ${CFST_UID}）"
elif [[ "$(id -u cfst-ddns)" != "$CFST_UID" ]]; then
  OLD_UID=$(id -u cfst-ddns)
  if [[ -n "$(owner_of "$CFST_UID")" ]]; then
    echo "⚠ UID：想把 cfst-ddns 的 UID 从 $OLD_UID 改成 $CFST_UID，但 $CFST_UID 已被 $(owner_of "$CFST_UID") 占用，保持 $OLD_UID。"
    echo "  换一个没占用的：在 $ENV 里写 CFST_UID=<UID>，再运行一次"
    CFST_UID=$OLD_UID
  else
    # 改 UID 前停掉正在用这个用户的服务（timer 后面会照常重启）
    systemctl stop cfst-ddns.timer cfst-ddns-bot.service 'cfst-ddns@*' 2>/dev/null || true
    pkill -u cfst-ddns 2>/dev/null || true; sleep 1
    usermod -u "$CFST_UID" cfst-ddns
    if [[ "$(getent group cfst-ddns | cut -d: -f3)" != "$CFST_UID" && -z "$(gowner_of "$CFST_UID")" ]]; then
      groupmod -g "$CFST_UID" cfst-ddns
    fi
    [[ -d /var/lib/cfst-ddns ]] && chown -R cfst-ddns:cfst-ddns /var/lib/cfst-ddns
    echo "UID：cfst-ddns 的 UID 已从 $OLD_UID 改成 $CFST_UID（状态目录的属主已一起改）"
  fi
else
  echo "UID：测速用户 cfst-ddns 的 UID 是 $CFST_UID"
fi

case "$(uname -m)" in
  x86_64)  ARCH=amd64 ;;
  aarch64) ARCH=arm64 ;;
  armv7l)  ARCH=armv7 ;;
  i?86)    ARCH=386 ;;
  *) echo "不支持的架构: $(uname -m)"; exit 1 ;;
esac

mkdir -p "$DIR"
# cfst 已装过就不再下载；想顺便升级 cfst：UPDATE_CFST=1 ./install.sh
if [[ -x "$DIR/cfst" && -s "$DIR/ip.txt" && -z "${UPDATE_CFST:-}" ]]; then
  echo "cfst 已安装，跳过下载（升级 cfst：UPDATE_CFST=1 ./install.sh）"
else
  echo "下载 cfst (linux_${ARCH}) ..."
  TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
  curl -fL "${GH_PROXY}https://github.com/XIU2/CloudflareSpeedTest/releases/latest/download/cfst_linux_${ARCH}.tar.gz" \
    | tar -xz -C "$TMP"
  # 压缩包里可能多一层 cfst_linux_<arch>/ 目录，按文件名找
  BIN=$(find "$TMP" -type f -name cfst | head -n1)
  [[ -n "$BIN" ]] || { echo "压缩包里没找到 cfst"; exit 1; }
  SRC=$(dirname "$BIN")
  install -m 755 "$SRC/cfst" "$DIR/cfst"
  install -m 644 "$SRC/ip.txt" "$SRC/ipv6.txt" "$DIR/"
fi

install -m 755 cfst-ddns.sh "$DIR/cfst-ddns.sh"

TIMER_WAS_ON=""; BOT_WAS_ON=""
systemctl is-enabled --quiet cfst-ddns.timer 2>/dev/null && TIMER_WAS_ON=1
systemctl is-enabled --quiet cfst-ddns-bot.service 2>/dev/null && BOT_WAS_ON=1
install -m 644 'cfst-ddns@.service' cfst-ddns.timer cfst-ddns-bot.service /etc/systemd/system/
ENV_KEPT=""
if [[ -f "$ENV" ]]; then ENV_KEPT=1
else install -m 600 cfst-ddns.env.example "$ENV"; fi
# 把定下来的 UID 记进 env（下次更新照这个来；改 UID 就改这一行再运行 update.sh）
if grep -q '^CFST_UID=' "$ENV"; then sed -i "s/^CFST_UID=.*/CFST_UID=$CFST_UID/" "$ENV"
else printf '\n# 测速专用用户 cfst-ddns 的固定 UID（install.sh / update.sh 按它创建或修改用户；sing-box TUN 的 exclude_uid 要包含它）\nCFST_UID=%s\n' "$CFST_UID" >> "$ENV"; fi

# ---------- 检查 sing-box TUN 有没有放行这个 UID（只检查、不改 sing-box 配置）----------
# 没放行时，测速流量会被 TUN 接管：延迟全是 1ms 左右、IP 都是代理出口的，测出来的全是假的
singbox_configs() {
  local argv a prev="" out=()
  argv=$(systemctl show -p ExecStart --value sing-box 2>/dev/null | sed -n 's/.*argv\[\]=\([^;]*\);.*/\1/p' | head -n1)
  for a in $argv; do
    case "$prev" in
      -c|--config) out+=("$a") ;;
      -C|--config-directory) out+=("$a"/*.json) ;;
    esac
    prev=$a
  done
  (( ${#out[@]} )) || out=(/etc/sing-box/config.json)
  for a in "${out[@]}"; do [[ -f "$a" ]] && echo "$a"; done
  return 0
}
SB_STATUS=""
if command -v sing-box >/dev/null 2>&1 || systemctl cat sing-box >/dev/null 2>&1; then
  mapfile -t SB_FILES < <(singbox_configs)
  if (( ${#SB_FILES[@]} == 0 )); then SB_STATUS=unknown
  elif ! jq -s . "${SB_FILES[@]}" >/dev/null 2>&1; then SB_STATUS=unknown
  else
    SB_STATUS=$(jq -rs --argjson u "$CFST_UID" '
      [.[] | .. | objects | select(.type? == "tun")] as $t
      | if ($t | length) == 0 then "notun"
        elif all($t[]; ((.exclude_uid // []) | index($u)) != null
              or any((.exclude_uid_range // [])[]; (split(":") | map(tonumber)) as [$a, $b] | $u >= $a and $u <= $b))
        then "ok" else "missing" end' "${SB_FILES[@]}" 2>/dev/null) || SB_STATUS=unknown
  fi
  case "$SB_STATUS" in
    ok) echo "UID：sing-box TUN 的 exclude_uid 已包含 $CFST_UID" ;;
    missing)
      echo "⚠ exclude_uid：sing-box TUN 没有放行 UID $CFST_UID（${SB_FILES[*]}），测速会被代理接管、结果全是假的。"
      echo "  在 tun inbound 的 exclude_uid 里加上 $CFST_UID，例如 \"exclude_uid\": [65534, $CFST_UID]，然后 systemctl restart sing-box"
      echo "  （本脚本不改 sing-box 配置；重启 sing-box 会让经它代理的连接断一下）" ;;
    unknown) echo "⚠ exclude_uid：没能读懂 sing-box 配置，请手动确认 tun inbound 的 exclude_uid 包含 $CFST_UID" ;;
  esac
fi
systemctl daemon-reload
if [[ -n "$TIMER_WAS_ON" ]]; then systemctl restart cfst-ddns.timer; echo "已重启 cfst-ddns.timer（新的调度方式已生效）"; fi
if [[ -n "$BOT_WAS_ON" ]]; then systemctl restart cfst-ddns-bot.service; echo "已重启 cfst-ddns-bot（Telegram 命令）"; fi

cat <<EOF

安装完成，测速用户 cfst-ddns 的 UID 是 ${CFST_UID}（记在 $ENV 的 CFST_UID）。接下来：
  1. sing-box 的 tun inbound 里加上  "exclude_uid": [${CFST_UID}]  然后重启 sing-box$([[ "$SB_STATUS" == ok ]] && echo "（已加好）")
  2. 编辑配置        nano /etc/cfst-ddns.env
  3. 手动全量跑一次  systemctl start cfst-ddns@full   （立即返回，测速在后台进行）
                     其他模式：cfst-ddns@check 巡检 / cfst-ddns@pool 复测榜单
  4. 看进度和结果    journalctl -ft cfst-ddns --output cat
  5. 没问题就启用    systemctl enable --now cfst-ddns.timer
                     （每 5 分钟检查一次时间表，按 env 里的 FULL_AT / PEAK_* 决定做什么）
  6. 可选：Telegram 命令（/pool 看榜单、点按钮切换）
                     systemctl enable --now cfst-ddns-bot
EOF
if [[ -n "$ENV_KEPT" ]]; then
  echo
  echo "注意：/etc/cfst-ddns.env 已存在，没有覆盖。新版本新增的配置项请参照 cfst-ddns.env.example 补进去"
  echo "      （不补也能跑，都有默认值）。可以这样对比缺了哪些："
  echo "      bash -c \"comm -23 <(grep -oE '^#?[A-Z_]+=' cfst-ddns.env.example | tr -d '#' | sort -u) <(grep -oE '^[A-Z_]+=' /etc/cfst-ddns.env | sort -u)\""
  echo "      （列出的是 env 里还没有的配置项，不管用的是 bash 还是 fish 都能直接粘贴）"
fi
