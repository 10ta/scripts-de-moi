#!/usr/bin/env bash
# cfst-ddns —— 定时找出最好的 CDN（Cloudflare / CloudFront / Fastly…）优选 IP，更新到 Cloudflare 上的 DNS 记录
# 由 systemd 调度（cfst-ddns.timer 每 5 分钟触发 cfst-ddns@auto.service），配置在 /etc/cfst-ddns.env
#
# 用法：cfst-ddns.sh [auto|check|pool|full|use|release|bot|stats]
#   auto   按 env 里的时间表决定这一轮做什么，不到时间就什么都不做（timer 用这个）
#   check  巡检：只测当前在用的 IP，变差了才升级为 pool
#   pool   复测榜单：重测上次全量扫描留下的榜单，选最好的；榜单全不达标才升级为 full
#   full   全量扫描：测约 6000 个 IP 的延迟，重建榜单，再测速选最好的
#   模式后面加 :实例 只跑这一个实例（如 full:cft-down）
#   use:实例      手动切到榜单第 USE_RANK 名（Telegram 按钮调用），保留 MANUAL_HOLD 分钟
#   release:实例  取消手动指定，恢复自动
#   bot    常驻：收 Telegram 命令（/pool 看榜单、点按钮切换），由 cfst-ddns-bot.service 运行
#
# 联网情况：
#   cfst       直接连各个 CF IP（不解析域名），必须直连 → sing-box TUN 里 exclude_uid 放行
#   上传测速   curl --resolve 直接连各个 CF IP（不解析域名），同样必须直连
#   API 请求   api.cloudflare.com、api.telegram.org（需要解析域名）→ 可经 API_PROXY 走代理
set -euo pipefail

VERSION="2026.12.14"
SELF=$(readlink -f "$0")
MODE_ARG="${1:-auto}"                    # 模式，可带实例：full / full:cft-down
MODE=${MODE_ARG%%:*}
ONLY=""; [[ "$MODE_ARG" == *:* ]] && ONLY=${MODE_ARG#*:}
case "$MODE" in auto|check|pool|full|stats|use|release|bot) ;; *) echo "失败: 用法 cfst-ddns.sh [auto|check|pool|full|use|release][:实例]、stats[:天数] 或 bot" >&2; exit 1 ;; esac

# ---------- 实例：INSTANCES 里每个实例各自测速、各自更新一条记录 ----------
# 实例 = 测哪个 CDN（<前缀>_CDN）+ 按什么选（<前缀>_RANK_BY）+ 更新哪条记录（<前缀>_RECORD_NAME）。
# 前缀是实例名大写、- 换成 _（cf-up → CF_UP）。实例的配置 = <前缀>_XXX > CDN 内置预设 > 全局的 XXX > 默认值；
# CDN 不是 cloudflare 的实例，OWN_KEYS 里的项不继承全局。
# 没写 INSTANCES 时沿用旧的 TARGETS：每个 CDN 名就是一个实例（cloudflare 直接用全局配置，cloudfront 用 CLOUDFRONT_ 前缀）
KNOWN_CDNS="cloudflare cloudfront fastly"
TARGET_KEYS="CDN LABEL RECORD_NAME ZONE_ID TTL IPFILE IPLIST_URL IPLIST_JQ IP_EXCLUDE IP_SAMPLE CFST_ARGS RANK_BY
  MIN_SPEED SPEED_TOLERANCE LATENCY_SPLIT PICK_PER_GROUP UPLOAD_URL UP_SECONDS FULL_AT PEAK_HOURS PEAK_EVERY
  OFFPEAK_EVERY HEALTH_RATIO SWITCH_MARGIN FULL_MIN_GAP TG_NOTIFY TG_NOTIFY_CHECK
  SEEDS_DNS SEEDS_URL SEED_PICK_PER_GROUP SEED_DOH SEED_ALLOW_OUTSIDE
  RETEST_PINGS HEALTH_LOSS LOSS_MARGIN POOL_AT TRACK_DAYS PROVEN_KEEP MANUAL_HOLD MIX_DT
  RETEST_ROUNDS RETEST_GAP SPEED_RECHECK FLOOR_LOSS DEGRADED_SWITCH_MAX"
OWN_KEYS="LABEL RECORD_NAME IPFILE IPLIST_URL IPLIST_JQ IP_EXCLUDE IP_SAMPLE CFST_ARGS UPLOAD_URL SEEDS_DNS SEEDS_URL RANK_BY"   # CDN 不是 cloudflare 的实例不继承全局
target_prefix() { tr 'a-z-' 'A-Z_' <<<"$1" | tr -cd 'A-Z0-9_'; }
internal_name() {
  case "$1" in
    RECORD_NAME) echo CF_RECORD_NAME ;; ZONE_ID) echo CF_ZONE_ID ;; TTL) echo CF_TTL ;;
    IPFILE) echo CFST_IPFILE ;; LABEL) echo TARGET_LABEL ;; CDN) echo CFST_CDN ;; *) echo "$1" ;;
  esac
}
# 内置预设：IP 列表来源都是各家官方发布的地址
preset() {
  case "$1:$2" in
    cloudflare:LABEL)      echo Cloudflare ;;
    cloudfront:LABEL)      echo CloudFront ;;
    cloudfront:IPLIST_URL) echo https://d7uri8nf7uskq.cloudfront.net/tools/list-cloudfront-ips ;;
    cloudfront:IPLIST_JQ)  echo '.CLOUDFRONT_GLOBAL_IP_LIST[]' ;;   # 只要边缘节点，不要 REGIONAL_EDGE
    # 中国大陆节点（宁夏/北京及国内运营商段）：海外账号的分发在这些节点上不可用，但延迟最低，会占满榜单
    cloudfront:IP_EXCLUDE) echo '^(52\.82\.|111\.13\.|116\.129\.|118\.193\.|119\.147\.|120\.52\.|120\.232\.|120\.253\.|180\.163\.|58\.254\.|36\.103\.)' ;;
    cloudfront:IP_SAMPLE)  echo 4000 ;;                              # 约 1.6 万个 /24，每次全量随机抽一部分
    fastly:LABEL)          echo Fastly ;;
    fastly:IPLIST_URL)     echo https://api.fastly.com/public-ip-list ;;
    fastly:IPLIST_JQ)      echo '.addresses[]' ;;
  esac
}
# 实例用哪个 CDN：<前缀>_CDN；没写时实例名本身是 CDN 名（旧的 TARGETS 写法）
cdn_of() {
  local p v; p=$(target_prefix "$1"); v="${p}_CDN"
  if [[ -n "${!v:-}" ]]; then echo "${!v}"; elif [[ " $KNOWN_CDNS " == *" $1 "* ]]; then echo "$1"; else echo "$1"; fi
}
instances() { echo "${INSTANCES:-${TARGETS:-cloudflare}}"; }
load_target() {
  local t=$1 p k var src v cdn
  p=$(target_prefix "$t"); cdn=$(cdn_of "$t")
  for k in $TARGET_KEYS; do
    var=$(internal_name "$k"); src="${p}_${k}"
    if [[ -n "${!src+x}" ]]; then v=${!src}
    elif v=$(preset "$cdn" "$k") && [[ -n "$v" ]]; then :
    elif [[ "$cdn" != cloudflare && " $OWN_KEYS " == *" $k "* ]]; then v=""
    elif [[ "$t" != cloudflare && "$k" == RECORD_NAME ]]; then v=""   # 记录名永远不继承：别让两个实例改同一条
    else continue                                       # 继承全局
    fi
    export "$var=$v"
  done
  # 实例名不是 CDN 名时，显示名默认用实例名（两个 Cloudflare 实例要分得清）
  if [[ "$t" != "$cdn" ]]; then v="${p}_LABEL"; [[ -n "${!v:-}" ]] || export TARGET_LABEL="$t"; fi
  export CFST_TARGET="$t" CFST_CDN="$cdn"
}

# stats：汇总各实例的 history.csv，比较「官方扫描」和「种子」谁选出的 IP 更好
show_stats() {
  local days=$1 f since
  since=$(( $(date +%s) - days * 86400 ))
  for f in "$STATE_DIRECTORY"/*/history.csv; do
    [[ -f "$f" ]] || continue
    echo "========== $(basename "$(dirname "$f")")：最近 ${days} 天 =========="
    awk -F, -v since="$since" '
      $1 < since { next }
      { p = ($2 == 1) ? "晚高峰" : "非高峰"; lat = ($4 == "latency"); u = lat ? "ms" : "MB/s"; unit[p] = u
        n[p]++; if ($6 ~ /^种子/) pick_seed[p]++
        if ($9 != "-") { so[p] += $9; co[p]++ }
        if ($12 != "-") { ss[p] += $12; cs[p]++ }
        if ($9 != "-" && $12 != "-") { both[p]++
          if (lat ? ($12 < $9) : ($12 > $9)) { sw[p]++; win[p "|" $11]++ } else ow[p]++ } }
      END {
        split("晚高峰 非高峰", ps, " ")
        for (i = 1; i <= 2; i++) { p = ps[i]; if (!n[p]) continue
          printf "【%s】测速 %d 轮，最终选中种子 IP %d 轮\n", p, n[p], pick_seed[p]
          if (co[p]) printf "  官方扫描最佳：平均 %.2f %s（%d 轮有结果）\n", so[p] / co[p], unit[p], co[p]
          if (cs[p]) printf "  种子最佳：    平均 %.2f %s（%d 轮有结果）\n", ss[p] / cs[p], unit[p], cs[p]
          if (both[p]) printf "  同一轮里比较 %d 次：种子更好 %d 次，官方更好或持平 %d 次\n", both[p], sw[p], ow[p]
          for (k in win) { split(k, kk, "|"); sub(/^种子:/, "", kk[2]); if (kk[1] == p) printf "    种子胜出来源 %s：%d 次\n", kk[2], win[k] } }
      }' "$f"
  done
}

if [[ "$MODE" == stats ]]; then
  export STATE_DIRECTORY="${STATE_DIRECTORY:-/var/lib/cfst-ddns}"
  show_stats "${ONLY:-7}"
  exit 0
fi

# ---------- Telegram 命令（bot 模式，由 cfst-ddns-bot.service 常驻运行）----------
#   /pool [实例]   各实例的榜单：排名、机房、延迟、丢包、速度、样本数；每个排名一个按钮，点了就切过去
#   /use 实例 N    切到这个实例榜单的第 N 名（只有一个实例时可省略实例）
#   /auto [实例]   取消手动指定，恢复自动
# 只认 TG_CHAT_ID 这个会话发来的命令。用 getUpdates 长轮询收消息：同一个 bot token 不能同时被别的程序收消息
# （或设了 webhook），否则会 409 冲突——这时给命令单独建一个 bot，填 TG_CMD_BOT_TOKEN
run_bot() {
  export STATE_DIRECTORY="${STATE_DIRECTORY:-/var/lib/cfst-ddns}"
  export TZ="${TIMEZONE:-Asia/Taipei}"
  BOT_TOKEN="${TG_CMD_BOT_TOKEN:-${TG_BOT_TOKEN:-}}"
  [[ -n "$BOT_TOKEN" && -n "${TG_CHAT_ID:-}" ]] || { echo "失败: bot 需要 TG_BOT_TOKEN（或 TG_CMD_BOT_TOKEN）和 TG_CHAT_ID" >&2; exit 1; }
  TARGETS=$(instances)
  local off resp code u
  off=$(cat "$STATE_DIRECTORY/bot.offset" 2>/dev/null || echo 0)
  bot_api setMyCommands 30 --data-urlencode 'commands=[{"command":"pool","description":"查看优选 IP 榜单，点按钮切换"},{"command":"use","description":"切到榜单第 N 名：/use 实例 N"},{"command":"auto","description":"取消手动指定，恢复自动"}]' >/dev/null || true
  echo "cfst-ddns bot 已启动（v${VERSION}），实例：${TARGETS}；只接受会话 ${TG_CHAT_ID} 的命令"
  while :; do
    resp=$(bot_api getUpdates 70 -d timeout=50 -d "offset=$off" --data-urlencode 'allowed_updates=["message","callback_query"]') || resp=""
    if ! jq -e '.ok' >/dev/null 2>&1 <<<"$resp"; then
      code=$(jq -r '.error_code // empty' <<<"$resp" 2>/dev/null) || code=""
      if [[ "$code" == 409 ]]; then
        echo "警告: 收消息冲突（409）：这个 bot token 正被别的程序收消息，或设了 webhook。给命令单独建一个 bot，填 TG_CMD_BOT_TOKEN" >&2
        [[ -n "${BOT_ONCE:-}" ]] && exit 1; sleep 60
      else
        echo "警告: 收消息失败：${resp:0:200}" >&2
        [[ -n "${BOT_ONCE:-}" ]] && exit 1; sleep 10
      fi
      continue
    fi
    while IFS= read -r u; do
      [[ -n "$u" ]] || continue
      off=$(( $(jq -r '.update_id' <<<"$u") + 1 )); echo "$off" > "$STATE_DIRECTORY/bot.offset"   # 先记下：处理出错也不会反复收到同一条
      bot_handle "$u" </dev/null || echo "警告: 处理消息出错" >&2
    done < <(jq -c '.result[]' <<<"$resp")
    [[ -n "${BOT_ONCE:-}" ]] && exit 0
  done
}
bh() { sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' <<<"$1"; }
bot_api() {   # bot_api 方法 超时秒数 [curl 参数...]；token 经标准输入交给 curl，不出现在命令行里
  local m=$1 tmo=$2; shift 2
  local px=(); [[ -n "${API_PROXY:-}" ]] && px=(-x "$API_PROXY")
  printf 'url = "https://api.telegram.org/bot%s/%s"\n' "$BOT_TOKEN" "$m" \
    | curl -sS --connect-timeout 10 -m "$tmo" "${px[@]}" -K - "$@" 2>&1
}
bot_say() {   # bot_say HTML 正文 [reply_markup JSON]
  local a=(--data-urlencode "chat_id=$TG_CHAT_ID" --data-urlencode "text=$1" -d parse_mode=HTML -d disable_web_page_preview=true)
  [[ -n "${2:-}" ]] && a+=(--data-urlencode "reply_markup=$2")
  bot_api sendMessage 30 "${a[@]}" >/dev/null || true
}
valid_target() { [[ -n "$1" && " $TARGETS " == *" $1 "* ]]; }
target_val() { ( load_target "$1"; v=$(internal_name "$2"); echo "${!v:-$3}" ); }   # target_val 目标 键 默认值
bot_list() {   # 一个目标的榜单，一条消息 + 按钮
  local t=$1 f="$STATE_DIRECTORY/$1/top.csv" st="$STATE_DIRECTORY/$1/state" lab stamp mode pk rk cur hold now txt kb hdr tbl mn
  lab=$(target_val "$t" LABEL "$t")
  if [[ ! -s "$f" ]]; then bot_say "<b>$(bh "$lab")</b>：还没有榜单（等下一次复测或全量扫描）"; return; fi
  read -r _ stamp mode pk rk < "$f"
  cur=$(awk -F= '$1 == "BASE_IP" { v = $2 } END { print v }' "$st" 2>/dev/null) || cur=""
  hold=$(awk -F= '$1 == "MANUAL_UNTIL" { v = $2 } END { print v + 0 }' "$st" 2>/dev/null) || hold=0
  now=$(date +%s)
  case "$mode" in pool) mn="复测榜单" ;; full) mn="全量扫描" ;; *) mn=$mode ;; esac
  case "$rk" in latency) hdr="#  机房   ms  loss   n 来源" ;; mixed) hdr="#  机房   ms  loss    ⬇    ⬆   n 来源" ;;
    *) hdr="#  机房   ms  loss   MB/s   n 来源" ;; esac
  tbl=$(awk -F, -v cur="$cur" -v rk="$rk" 'NR > 1 { src = ($6 ~ /^种子/) ? "种子" : "官方"; mk = ($1 == cur) ? " ◀" : ""
      if (rk == "mixed") printf "%-2d %-4s %4.0f %5.2f %4.1f %4.1f %3s %s%s\n", NR - 1, $2, $3, $4, $8 + 0, $9 + 0, $7, src, mk
      else if (rk == "latency") printf "%-2d %-4s %4.0f %5.2f %3s %s%s\n", NR - 1, $2, $3, $4, $7, src, mk
      else printf "%-2d %-4s %4.0f %5.2f %6.2f %3s %s%s\n", NR - 1, $2, $3, $4, $5 + 0, $7, src, mk }' "$f")
  txt="<b>$(bh "$lab") · 榜单</b>  <i>$(date -d "@$stamp" '+%m-%d %H:%M') ${mn}$([[ "$pk" == 1 ]] && echo " · 晚高峰")</i>"
  txt+=$'\n'"<pre>$(bh "$hdr"$'\n'"$tbl")</pre>"
  txt+=$'\n'"◀ 当前解析 · n 样本数 · 点按钮切过去，保留 $(target_val "$t" MANUAL_HOLD 240) 分钟"
  (( hold > now )) && txt+=$'\n'"🔒 手动指定中，保留到 $(date -d "@$hold" '+%H:%M')（/auto ${t} 恢复自动）"
  kb=$(awk -F, -v t="$t" -v st="$stamp" 'NR > 1 { printf "{\"text\":\"#%d %s\",\"callback_data\":\"u|%s|%d|%s\"}\n", NR - 1, $2, t, NR - 1, st }' "$f" \
       | jq -sc '{inline_keyboard: [range(0; length; 4) as $i | .[$i:$i + 4]]}')
  bot_say "$txt" "$kb"
}
bot_use_run() {   # bot_use_run 目标 名次 [榜单时间] → 输出「状态|一句话」
  local out rc colo
  out=$(USE_RANK="$2" USE_STAMP="${3:-}" bash "$SELF" "use:$1" </dev/null 2>&1) && rc=0 || rc=$?
  printf '%s\n' "$out" | sed "s/^/[use:$1] /" >&2
  if (( rc == 75 )); then echo "busy|⏳ 正在测速，稍后再试"
  elif (( rc != 0 )); then
    echo "fail|❌ $(grep -m1 '^失败: ' <<<"$out" | sed -E -e 's/^失败: //' -e 's/\b([0-9]{1,3}\.){3}[0-9]{1,3}\b/***/g')"
  elif grep -q '^已经是这个 IP' <<<"$out"; then echo "same|已经是第 $2 名，保留时间已重新计算"
  else colo=$(awk -F, -v n="$2" 'NR == n + 1 { print $2 }' "$STATE_DIRECTORY/$1/top.csv" 2>/dev/null); echo "ok|✅ $(target_val "$1" LABEL "$1") 已切到第 $2 名（$colo）"
  fi
}
bot_help() {
  bot_say "<b>cfst-ddns 命令</b>
/pool — 看各实例的榜单，点按钮切换
/pool 实例 — 只看一个实例
/use 实例 N — 切到第 N 名（只有一个实例时可省略实例）
/auto [实例] — 取消手动指定，恢复自动
实例：$(bh "$TARGETS")"
}
bot_handle() {
  local u=$1 chat text cb data kind t n st res cmd a1 a2 x
  if jq -e '.callback_query' >/dev/null 2>&1 <<<"$u"; then
    chat=$(jq -r '.callback_query.message.chat.id // empty' <<<"$u"); cb=$(jq -r '.callback_query.id' <<<"$u")
    data=$(jq -r '.callback_query.data // ""' <<<"$u")
    if [[ "$chat" != "$TG_CHAT_ID" ]]; then echo "忽略：会话 ${chat:-?} 不是 TG_CHAT_ID"; return 0; fi
    IFS='|' read -r kind t n st <<<"$data"
    if [[ "$kind" == u ]] && valid_target "$t"; then res=$(bot_use_run "$t" "$n" "$st"); else res="fail|按钮无效"; fi
    local a=(-d "callback_query_id=$cb" --data-urlencode "text=${res#*|}")
    [[ "${res%%|*}" == fail ]] && a+=(-d show_alert=true)
    bot_api answerCallbackQuery 30 "${a[@]}" >/dev/null || true
    return 0
  fi
  chat=$(jq -r '.message.chat.id // empty' <<<"$u"); text=$(jq -r '.message.text // ""' <<<"$u")
  [[ -n "$chat" ]] || return 0
  if [[ "$chat" != "$TG_CHAT_ID" ]]; then echo "忽略：会话 $chat 不是 TG_CHAT_ID"; return 0; fi
  read -r cmd a1 a2 _ <<<"$text"; cmd=${cmd%%@*}
  case "$cmd" in
    /pool|/list)
      if [[ -n "$a1" ]]; then valid_target "$a1" && bot_list "$a1" || bot_say "没有这个实例：$(bh "$a1")（可选：$(bh "$TARGETS")）"
      else for t in $TARGETS; do bot_list "$t"; done; fi ;;
    /use)
      if [[ "$a1" =~ ^[0-9]+$ && -n "$a2" ]]; then x=$a1; a1=$a2; a2=$x; fi            # /use 2 cloudfront 也认
      if [[ "$a1" =~ ^[0-9]+$ && -z "$a2" && $(wc -w <<<"$TARGETS") -eq 1 ]]; then a2=$a1; a1=$TARGETS; fi
      if ! valid_target "$a1" || [[ ! "$a2" =~ ^[1-9][0-9]*$ ]]; then bot_say "用法：/use 实例 N（实例：$(bh "$TARGETS")）"; return 0; fi
      res=$(bot_use_run "$a1" "$a2")
      # 切换成功时 use 模式自己会发简报；简报关了、或者没切（已经是它 / 正在测速 / 失败）时在这里回一句
      [[ "${res%%|*}" != ok || "$(target_val "$a1" TG_NOTIFY all)" == off ]] && bot_say "$(bh "${res#*|}")" ;;
    /auto)
      for t in ${a1:-$TARGETS}; do
        valid_target "$t" || { bot_say "没有这个实例：$(bh "$t")"; continue; }
        if bash "$SELF" "release:$t" </dev/null >/dev/null 2>&1; then bot_say "✅ $(bh "$(target_val "$t" LABEL "$t")") 已恢复自动"
        else bot_say "⏳ $(bh "$(target_val "$t" LABEL "$t")") 正在测速，稍后再试"; fi
      done ;;
    /start|/help) bot_help ;;
    /*) bot_help ;;
  esac
  return 0
}
if [[ "$MODE" == bot ]]; then run_bot; exit 0; fi

if [[ -z "${CFST_TARGET:-}" ]]; then
  TARGETS=$(instances); [[ -n "$ONLY" ]] && TARGETS="$ONLY"
  export STATE_DIRECTORY="${STATE_DIRECTORY:-$(mktemp -d)}"
  mkdir -p "$STATE_DIRECTORY"; cd "$STATE_DIRECTORY"
  exec 9>.lock
  if ! flock -n 9; then
    echo "另一轮测速正在进行，跳过"
    [[ "$MODE" == use || "$MODE" == release ]] && exit 75   # Telegram 命令据此回复「正在测速，稍后再试」
    exit 0
  fi
  rc=0
  for tgt in $TARGETS; do
    ( load_target "$tgt"; exec bash "$SELF" "$MODE" ) || rc=1
  done
  exit $rc
fi

# ---------- 以下是单个实例的流程 ----------
TARGET_LABEL="${TARGET_LABEL:-$CFST_TARGET}"
need() { [[ -n "${!1:-}" ]] || { echo "失败: [$TARGET_LABEL] 缺少配置 $2" >&2; exit 1; }; }
need CF_API_TOKEN CF_API_TOKEN
need CF_ZONE_ID CF_ZONE_ID
CFST_CDN="${CFST_CDN:-$CFST_TARGET}"
if [[ "$CFST_TARGET" == cloudflare ]]; then need CF_RECORD_NAME CF_RECORD_NAME
else need CF_RECORD_NAME "$(target_prefix "$CFST_TARGET")_RECORD_NAME（这个实例要更新的记录）"; fi
[[ " $KNOWN_CDNS " == *" $CFST_CDN "* || -n "${IPLIST_URL:-}${CFST_IPFILE:-}" ]] \
  || { echo "失败: [$TARGET_LABEL] 不认识的 CDN「$CFST_CDN」：用 $(target_prefix "$CFST_TARGET")_CDN 指定（$KNOWN_CDNS），或配上 IPLIST_URL" >&2; exit 1; }
CFST_DIR="${CFST_DIR:-/opt/cfst-ddns}"
CFST_IPFILE="${CFST_IPFILE-$CFST_DIR/ip.txt}"
CFST_ARGS="${CFST_ARGS--tl 250}"
IPLIST_URL="${IPLIST_URL:-}"; IPLIST_JQ="${IPLIST_JQ:-}"; IP_EXCLUDE="${IP_EXCLUDE:-}"; IP_SAMPLE="${IP_SAMPLE:-0}"
CF_TTL="${CF_TTL:-60}"
RANK_BY="${RANK_BY:-download}"           # download=按下载速度  upload=按上传速度  latency=只看延迟/丢包  mixed=上下行都测，按短板选
MIX_DT="${MIX_DT:-}"                     # mixed 时每个 IP 下载测几秒（cfst -dt），空 = 用 CFST_ARGS 里的 -dt
PROBE_SECONDS="${PROBE_SECONDS:-2}"      # 本轮没测到当前 IP 某个方向的速度时，补测几秒（0 = 不补测，面板显示上次测到的）
MIN_SPEED="${MIN_SPEED:-0}"              # MB/s；选中的 IP 速度低于此值就不更新
SPEED_TOLERANCE="${SPEED_TOLERANCE:-0}"  # %；速度在最快的这个比例以内时，选延迟更低的
LATENCY_SPLIT="${LATENCY_SPLIT:-0}"      # ms；>0 时按这个延迟把候选分成两段
PICK_PER_GROUP="${PICK_PER_GROUP:-5}"    # 全量扫描时每段取几个进榜单（不分段时就是总数）
UPLOAD_URL="${UPLOAD_URL-https://speed.cloudflare.com/__up}"    # 上传测速地址，接受 POST
UP_SECONDS="${UP_SECONDS:-5}"            # 每个 IP 上传测速几秒
# 种子：第三方已经筛过的优选 IP，作为官方扫描之外的补充候选（都要在你的线路上重测）
SEEDS_DNS="${SEEDS_DNS:-}"               # 优选域名，空格分隔，解析出来的 IP 当种子
SEEDS_URL="${SEEDS_URL:-}"               # 网页/接口地址，空格分隔，抓取其中所有 IPv4 当种子
SEED_PICK_PER_GROUP="${SEED_PICK_PER_GROUP:-3}"   # 每段给种子留几个测速名额（和官方的 PICK_PER_GROUP 分开算）
SEED_ALLOW_OUTSIDE="${SEED_ALLOW_OUTSIDE:-0}"     # 1 = 不在官方网段的种子也保留（多半是第三方反代 IP），标「段外」
SEED_DOH="${SEED_DOH:-https://dns.alidns.com/resolve}"   # 解析优选域名用的 DoH（直连，避开 fakeip，拿到你所在运营商的线路）
# 调度
TIMEZONE="${TIMEZONE:-Asia/Taipei}"      # 下面所有时间按这个时区算，日志和简报里的时间也用它
FULL_AT="${FULL_AT:-18:30}"              # 每天几点全量扫描，可写多个，空格分隔
PEAK_HOURS="${PEAK_HOURS-19-24}"         # 晚高峰时段 [开始, 结束)，写成空值 = 不区分（没写这一项才用默认 19-24）
PEAK_EVERY="${PEAK_EVERY:-30}"           # 晚高峰每隔多少分钟巡检一次
OFFPEAK_EVERY="${OFFPEAK_EVERY:-120}"    # 其余时间每隔多少分钟巡检一次
HEALTH_RATIO="${HEALTH_RATIO:-70}"       # %；当前 IP 速度 ≥ 基准 × 这个比例算健康
SWITCH_MARGIN="${SWITCH_MARGIN:-20}"     # %；新 IP 比当前 IP 好这么多才切换
FULL_MIN_GAP="${FULL_MIN_GAP:-120}"      # 分钟；距上次全量扫描不到这么久，就不因榜单不达标而补扫
POOL_AT="${POOL_AT:-}"                   # 每天几点不管健不健康都复测一次榜单（如晚高峰中段 "20:30"），可写多个
# 稳定性与历史
RETEST_PINGS="${RETEST_PINGS:-0}"        # 巡检、复测、全量候选每个 IP 测几次延迟（cfst -t）；0 = 和全量扫描一样（cfst 默认 4 次）
HEALTH_LOSS="${HEALTH_LOSS:-1}"          # 巡检时当前 IP 丢包率超过它就算变差；1 = 不看丢包
LOSS_MARGIN="${LOSS_MARGIN:-0.05}"       # 只看延迟时：第一名丢包率比当前低这么多就切换
TRACK_DAYS="${TRACK_DAYS:-7}"            # 排名用近几天同一时段（晚高峰 / 非高峰）的测量：延迟、速度取中位数，丢包取平均；0 = 只看本轮
PROVEN_KEEP="${PROVEN_KEEP:-5}"          # 晚高峰历史表现最好的几个 IP，每次复测 / 全量都进候选，不会因为一次没挤进前几名就丢掉
MANUAL_HOLD="${MANUAL_HOLD:-240}"        # 分钟；Telegram 手动切换后保留这么久（当前 IP 还能用就不自动换走）
RETEST_ROUNDS="${RETEST_ROUNDS:-3}"      # RETEST_PINGS 分几轮测（每轮之间隔 RETEST_GAP 秒），连续握手太多次会被限速、测出假丢包
RETEST_GAP="${RETEST_GAP:-15}"           # 秒
SPEED_RECHECK="${SPEED_RECHECK:-3}"      # 前几名和当前 IP 里测速结果在门槛附近的再测一次、取较好的；0 = 不复测
# 高峰降级：没有 IP 达到 -tl / -tlr / MIN_SPEED 时不算失败，改成和当前 IP 比，好出切换门槛才换
FLOOR_LOSS="${FLOOR_LOSS:-0.5}"          # 降级时的硬底线：丢包率超过它的 IP 一律不要（连不上、速度为 0 的本来就不要）
DEGRADED_SWITCH_MAX="${DEGRADED_SWITCH_MAX:-3}"   # 降级时 6 小时内最多因此切换几次（当前 IP 已经不能用时不受限）
# 其他
PROGRESS_EVERY="${PROGRESS_EVERY:-15}"   # 测速期间每隔多少秒往日志打一次进度
API_PROXY="${API_PROXY:-}"               # API 请求用的代理，如 socks5h://127.0.0.1:2080；留空则直连
TG_BOT_TOKEN="${TG_BOT_TOKEN:-}"
TG_CHAT_ID="${TG_CHAT_ID:-}"
TG_NOTIFY="${TG_NOTIFY:-all}"            # all=每次都发  change=只在 IP 变化或失败时发  off=不发
TG_NOTIFY_CHECK="${TG_NOTIFY_CHECK:-off}"  # on=巡检结果正常时也发一条  off=不发
SONDE_URL="${SONDE_URL:-}"               # Sonde 面板的 Worker 地址，留空不上报（每次真正测速后上报一份，已脱敏）
SONDE_TOKEN="${SONDE_TOKEN:-}"
WORK="$STATE_DIRECTORY/$CFST_TARGET"     # systemd 下是 /var/lib/cfst-ddns/<实例>
SHARED="$STATE_DIRECTORY/.shared/$CFST_CDN"   # 同一个 CDN 的实例共用：测量历史 track.csv、全量扫描的延迟结果
TRACK="$SHARED/track.csv"
LAT_SANE="${LAT_SANE:-2}"                # ms；能连通的 IP 延迟中位数低于它，判定测速流量被本机代理接管（被接管时约 1ms）
API="https://api.cloudflare.com/client/v4/zones/${CF_ZONE_ID}/dns_records"
export TZ="$TIMEZONE"

CURL_BASE=(-sS --retry 2 --retry-delay 3 --connect-timeout 10 -m 30)
[[ -n "$API_PROXY" ]] && CURL_BASE+=(-x "$API_PROXY")

# -dd（关掉下载测速）由脚本自己按 RANK_BY 决定，不要写进 CFST_ARGS
[[ " $CFST_ARGS " == *" -dd "* ]] && { echo "失败: [$TARGET_LABEL] CFST_ARGS 里不要写 -dd：只看延迟请设 RANK_BY=latency" >&2; exit 1; }
case "$RANK_BY" in
  download) METRIC="下载" ;;
  upload)   METRIC="上传" ;;
  latency)  METRIC="" ;;
  mixed)    METRIC="混合" ;;
  *) echo "失败: [$TARGET_LABEL] RANK_BY 只能是 download / upload / latency / mixed，当前是 \"$RANK_BY\"" >&2; exit 1 ;;
esac

mode_name() { case "$1" in check) echo 巡检 ;; pool) echo 复测榜单 ;; full) echo 全量扫描 ;; *) echo "$1" ;; esac; }

# 运行状态，结束时用来写日志和 Telegram 简报
KIND=""; REASON=""; WHY=""; PATH_DESC=""; IP=""; OLD_IP=""; LAT=""; LOSS=""; SPEED=""; GROUP=""; SRC=""; COMPARE=""; DL=""; UL=""; SCORE=""
PID=""; t=0; ERR_AT=""; QUICK=""; SCAN_NOTE=""; LAT_RELAXED=""; UP_OK=0; UP_ERR=""; NOGOOD=""; NEXT=""; FASTEST=""; PING_T=""; HOLD=""
RUN_START=$(date +%s); PROBE_DL=""; PROBE_UL=""; PROBE_TS=""
CUR_IP=""; CUR_COLO=""; CUR_LAT=""; CUR_LOSS=""; CUR_DL=""; CUR_UL=""; CUR_LAT_TS=""; CUR_DL_TS=""; CUR_UL_TS=""
DEGRADED=""; DEG_REPEAT=""; RECOVERED=""; RECHECK_BELOW=""

# ---------- 状态文件：上次全量/巡检时间、当前 IP 的基准速度 ----------
STATE="$WORK/state"
state_get() { [[ -f "$STATE" ]] && awk -v k="$1" 'index($0, k "=") == 1 { v = substr($0, length(k) + 2) } END { print v }' "$STATE" || true; }
state_set() {
  local kv k tmp="$STATE.tmp"
  if [[ -f "$STATE" ]]; then cp "$STATE" "$tmp"; else : > "$tmp"; fi
  for kv in "$@"; do
    k=${kv%%=*}
    awk -v k="$k" 'index($0, k "=") != 1' "$tmp" > "$tmp.2"; mv "$tmp.2" "$tmp"
    echo "$kv" >> "$tmp"
  done
  mv "$tmp" "$STATE"
}

# ---------- Telegram 简报（HTML） ----------
# 结构：标题（结果）→ 流程 → 引用块（节点与成绩，最醒目）→ 说明 → 前 5 名表格 → 可展开的参数细节 → 页脚
# 脱敏：简报里不出现 IP、域名、网址。IP 用 CF 机房代码（LAX、HKG…）区分，种子来源只标「种子」
h() { sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' <<<"$1"; }   # HTML 转义
# 兜底：发出去之前把漏网的 IPv4、网址、常见后缀的域名替换掉
scrub() {
  sed -E -e 's#[a-zA-Z][a-zA-Z0-9+.-]*://[^ <>"）)]*#***#g' \
         -e 's/\b([0-9]{1,3}\.){3}[0-9]{1,3}(\/[0-9]{1,2})?\b/***/g' \
         -e 's/\b[0-9a-fA-F]{1,4}(:[0-9a-fA-F]{0,4}){2,7}(\/[0-9]{1,3})?\b/***/g' \
         -e 's/\b([a-zA-Z0-9-]+\.)+(com|net|org|xyz|io|dev|app|cn|me|top|cc|co|info|cloud|site|tech|link|one|uk|jp|kr|hk|tw|us|de|fr)\b/***/g' <<<"$1"
}
src_name() { sed -E -e 's/^种子:.*\(段外\)$/种子（段外）/' -e 's/^种子:.*/种子/' <<<"$1"; }
colo_of() {     # IP → 机房代码（cfst 结果第 7 列「地区码」）
  local r cc
  r=$(row_of "$1" result.csv 2>/dev/null); [[ -n "$r" ]] || r=$(row_of "$1" latency.all.csv 2>/dev/null)
  IFS=, read -r _ _ _ _ _ _ cc _ <<<"$r"; cc=${cc%$'\r'}
  [[ -z "$cc" || "$cc" == N/A ]] && cc=$(colo_cached "$1")
  [[ -n "$cc" && "$cc" != N/A ]] && echo "$cc" || echo "?"
}

# ---------- 当前解析的 IP：延迟、丢包、下载、上传，简报和面板每次都要有 ----------
# 本轮测到的优先（时间 ≥ RUN_START）；本轮没测的方向，先用 PROBE_SECONDS 补测（能测的话），
# 还没有就用历史里这个 IP 最近一次的值（同一个 CDN 的实例共用历史，另一个实例测过的也算），并标出是多久前测的
# 补测：cfst 直接跑（不走 run_cfst，它出错会 die，收尾阶段不能 die），结果也记进历史
probe_current() {
  local ip=$1 need_dl=$2 need_ul=$3 args=() i r="" lat="" loss="" d="" u="" now pk
  (( PROBE_SECONDS > 0 )) || return 0
  echo "$ip" > probe.txt
  if [[ -n "$need_dl" ]]; then
    for ((i = 0; i < ${#LAT_ARGS[@]}; i++)); do
      [[ "${LAT_ARGS[i]}" == -dt ]] && { i=$((i + 1)); continue; }
      args+=("${LAT_ARGS[i]}")
    done
    timeout $((PROBE_SECONDS * 3 + 30)) "$CFST_DIR/cfst" "${args[@]}" -f probe.txt -dn 1 -dt "$PROBE_SECONDS" -o probe.dl.csv -p 0 >probe.log 2>&1 || true
    r=$(row_of "$ip" probe.dl.csv 2>/dev/null) || r=""
    [[ -n "$r" ]] && { IFS=, read -r _ _ _ loss lat d _ <<<"$r"; d=${d%$'\r'}; }
  fi
  if [[ -n "$need_ul" ]]; then
    r=$(row_of "$ip" latency.all.csv 2>/dev/null) || r=""
    [[ -n "$r" ]] || r="$ip,4,4,0,${lat:-0},0,"
    echo "$r" > probe.c
    upload_pass probe.ul.csv probe.c "$PROBE_SECONDS" >/dev/null 2>&1 || true
    u=$(awk -F, 'NR == 2 && $6 + 0 > 0 { print $6 }' probe.ul.csv 2>/dev/null) || u=""
    [[ -n "$lat" ]] || IFS=, read -r _ _ _ loss lat _ <<<"$r"
  fi
  rm -f probe.txt probe.c probe.dl.csv probe.ul.csv probe.log
  [[ -n "$d$u" ]] || return 0
  echo "  补测当前 IP（${PROBE_SECONDS}s）：${d:+下载 $d MB/s }${u:+上传 $u MB/s}"
  now=$(date +%s)
  [[ -n "$d" ]] && { PROBE_DL=$d; PROBE_TS=$now; }
  [[ -n "$u" ]] && { PROBE_UL=$u; PROBE_TS=$now; }
  # 有可信的延迟才记进历史（排名要用延迟）
  awk -v l="${lat:-0}" -v s="$LAT_SANE" 'BEGIN{exit !(l+0 >= s+0)}' || return 0
  pk=$(is_peak && echo 1 || echo 0)
  mkdir -p "$SHARED"; echo "$now,$pk,$ip,$lat,$loss,$d,$u" >> "$TRACK"
}
# 收集到全局变量 CUR_*：CUR_IP CUR_COLO CUR_LAT CUR_LOSS CUR_DL CUR_UL，以及每项的测量时间 CUR_*_TS（空 = 没有）
cur_collect() {
  local r v ts can_dl="" can_ul="" probe=1 need_dl="" need_ul=""
  CUR_IP=$OLD_IP; [[ "$KIND" != failed && -n "$IP" ]] && CUR_IP=$IP
  CUR_COLO=""; CUR_LAT=""; CUR_LOSS=""; CUR_DL=""; CUR_UL=""; CUR_LAT_TS=""; CUR_DL_TS=""; CUR_UL_TS=""
  [[ -n "$CUR_IP" && -d "$WORK" ]] || return 0
  cd "$WORK" || return 0
  CUR_COLO=$(colo_of "$CUR_IP")
  [[ "$CFST_CDN" == cloudflare || " $CFST_ARGS " == *" -url "* ]] && can_dl=1
  [[ -n "$UPLOAD_URL" ]] && can_ul=1
  # 不补测：手动切换（Telegram 等着回复）、被终止、测速被代理接管、当前 IP 本轮连不上
  [[ "$MODE" == use || -n "$QUICK" || "$REASON" == *接管* ]] && probe=""
  local fresh_all=""; [[ -f latency.all.csv && $(stat -c %Y latency.all.csv) -ge $RUN_START ]] && fresh_all=1
  if [[ -n "$fresh_all" && "$CUR_IP" == "$OLD_IP" && -z "$(row_of "$CUR_IP" latency.all.csv)" ]]; then
    CUR_LOSS=1; CUR_LAT_TS=$(date +%s); probe=""
  fi
  if [[ -n "$probe" ]]; then
    read -r v ts <<<"$(last_known "$CUR_IP" 6)"; [[ -n "$can_dl" && ( -z "$ts" || "$ts" -lt "$RUN_START" ) ]] && need_dl=1
    read -r v ts <<<"$(last_known "$CUR_IP" 7)"; [[ -n "$can_ul" && ( -z "$ts" || "$ts" -lt "$RUN_START" ) ]] && need_ul=1
    [[ -n "$need_dl$need_ul" ]] && { probe_current "$CUR_IP" "$need_dl" "$need_ul" || true; }
  fi
  if [[ -z "$CUR_LOSS" ]]; then
    read -r v ts <<<"$(last_known "$CUR_IP" 4)"
    if [[ -n "$ts" && "$ts" -ge "$RUN_START" ]]; then
      CUR_LAT=$v; CUR_LAT_TS=$ts; CUR_LOSS=$(last_known "$CUR_IP" 5 | cut -d' ' -f1)
    elif [[ -n "$fresh_all" ]] && r=$(row_of "$CUR_IP" latency.all.csv) && [[ -n "$r" ]]; then
      IFS=, read -r _ _ _ CUR_LOSS CUR_LAT _ <<<"$r"; CUR_LAT_TS=$(date +%s)
    elif [[ -n "$ts" ]]; then
      CUR_LAT=$v; CUR_LAT_TS=$ts; CUR_LOSS=$(last_known "$CUR_IP" 5 | cut -d' ' -f1)
    fi
  fi
  read -r CUR_DL CUR_DL_TS <<<"$(last_known "$CUR_IP" 6)"
  read -r CUR_UL CUR_UL_TS <<<"$(last_known "$CUR_IP" 7)"
  [[ -n "$PROBE_DL" ]] && { CUR_DL=$PROBE_DL; CUR_DL_TS=$PROBE_TS; }
  [[ -n "$PROBE_UL" ]] && { CUR_UL=$PROBE_UL; CUR_UL_TS=$PROBE_TS; }
  return 0
}
# 测量时间 → 「（3 小时前）」；本轮测的输出空
age_text() {
  local ts=$1 d
  [[ -n "$ts" ]] || return 0
  (( ts >= RUN_START )) && return 0
  d=$(( $(date +%s) - ts ))
  if (( d < 3600 )); then echo "（$(( d / 60 )) 分钟前）"
  elif (( d < 86400 )); then echo "（$(( d / 3600 )) 小时前）"
  else echo "（$(( d / 86400 )) 天前）"; fi
}
# ---------- 简报版式（Telegram rich message）----------
# 标题（结果）→ 灰色流程与时间 → 结论（引用块 / 💡）→ 当前 IP 一行表 → 前 5 名表 → 折叠：筛选与参数 → 页脚
RA=' align="right"'
# 当前解析的 IP：一行带表头的小表（延迟 · 丢包 · ⬇ · ⬆），排名用的那项加粗；本轮没测的标出多久前测的
cur_table() {
  local lat loss dl ul bl="" bd="" bu=""
  case "$RANK_BY" in latency) bl=1 ;; download) bd=1 ;; upload) bu=1 ;; mixed) bd=1; bu=1 ;; esac
  _b() { [[ -n "$1" ]] && echo "<b>$2</b>" || echo "$2"; }
  if [[ "$CUR_LOSS" == 1 && -z "$CUR_LAT" ]]; then lat="<b>连不上</b>"; loss="1"
  elif [[ -n "$CUR_LAT" ]]; then lat="$(_b "$bl" "$(h "$CUR_LAT") ms")$(age_text "$CUR_LAT_TS")"; loss=$(h "${CUR_LOSS:-?}")
  else lat="—"; loss="—"; fi
  if [[ -n "$CUR_DL" ]]; then dl="$(_b "$bd" "$(h "$CUR_DL")")$(age_text "$CUR_DL_TS")"; else dl="—"; fi
  if [[ -n "$CUR_UL" ]]; then ul="$(_b "$bu" "$(h "$CUR_UL")")$(age_text "$CUR_UL_TS")"; else ul="—"; fi
  printf '<table compact><tr><th>当前</th><th%s>延迟</th><th%s>丢包</th><th%s>⬇ MB/s</th><th%s>⬆ MB/s</th></tr>' "$RA" "$RA" "$RA" "$RA"
  printf '<tr><td><b>%s</b></td><td%s>%s</td><td%s>%s</td><td%s>%s</td><td%s>%s</td></tr></table>' \
    "$(h "${CUR_COLO:-?}")" "$RA" "$lat" "$RA" "$loss" "$RA" "$dl" "$RA" "$ul"
}

top_table() {   # 前 5 名（HTML 表格）；用排名 + 机房代码代替 IP，选用 / 保持的那行加粗、速度高亮，原来的标「原」
  local by="${METRIC:+按${METRIC}}"; [[ "$RANK_BY" == mixed ]] && by="按上下行短板"
  awk -F, -v s="$LATENCY_SPLIT" -v m="$METRIC" -v rk="$RANK_BY" -v pick="$IP" -v cur="$OLD_IP" -v kind="$KIND" \
      -v by="$by" -v R="$RA" '
    function td(x) { return "<td" R ">" x "</td>" }
    FILENAME == ARGV[1] { lab[$1] = $2; next }
    FNR == 1 { printf "<table striped compact><caption>📊 前 5 名%s</caption><tr><th>#</th><th>机房</th><th%s>ms</th><th%s>丢包</th>", (by != "" ? " · " by : ""), R, R
               if (rk == "mixed") printf "<th%s>⬇</th><th%s>⬆</th>", R, R
               else if (m != "") printf "<th%s>MB/s</th>", R
               if (s + 0 > 0) printf "<th%s>段</th>", R
               printf "<th>来源</th></tr>"; next }
    FNR <= 6 {
      cc = $7; sub(/\r$/, "", cc); if (cc == "" || cc == "N/A") cc = "?"
      l = ($1 in lab) ? lab[$1] : "官方"
      if (l ~ /^种子/) l = (l ~ /\(段外\)$/) ? "种子（段外）" : "种子"
      hot = (kind != "failed" && $1 == pick); mk = ""
      if (hot) mk = (pick == cur) ? " ◀ 保持" : " ◀ 选用"; else if ($1 == cur) mk = " ◀ 原"
      sp = ""
      if (rk == "mixed") sp = sprintf("%.1f", $6) "|" sprintf("%.1f", $9); else if (m != "") sp = sprintf("%.2f", $6)
      if (hot) { cc = "<b>" cc "</b>"; l = "<b>" l mk "</b>" } else l = l mk
      printf "<tr><td>%d</td><td>%s</td>%s%s", FNR - 1, cc, td(sprintf("%.0f", $5)), td(sprintf("%.2f", $4))
      if (sp != "") { n = split(sp, a, "|"); for (i = 1; i <= n; i++) printf "%s", td(hot ? "<mark><b>" a[i] "</b></mark>" : a[i]) }
      if (s + 0 > 0) printf "%s", td(($5 + 0 < s + 0) ? "&lt;" s : "≥" s)
      printf "<td>%s</td></tr>", l }
    END { if (FNR > 1) printf "</table>" }' "$WORK/origin.map" "$WORK/result.csv" 2>/dev/null
}

# 参数一行 → 键值表：「分段 150ms」拆成 键「分段」值「150ms」；没有空格的（如「按下载」）算作「排名」
brief_kv() {
  local item k v out=""
  while IFS= read -r item; do
    [[ -n "$item" ]] || continue
    if [[ "$item" == *" "* ]]; then k=${item%% *}; v=${item#* }; else k="排名"; v=$item; fi
    out+="<tr><td>$(h "$k")</td><td${RA}>$(h "$v")</td></tr>"
  done < <(sed 's/ · /\n/g' <<<"$1")
  [[ -n "$out" ]] && echo "<table compact>${out}</table>"
}

# rich 文档 → 纯文本（rich 发不出去时的退路）：块级标签换行，单元格之间空格，其余标签去掉
rich_plain() {
  sed -E -e 's#</(h3|p|tr|caption|footer|blockquote|summary|table)>|<br>|<hr/>#\n#g' -e 's#</t[dh]>#  #g' -e 's/<[^>]*>//g' \
         -e 's/&lt;/</g' -e 's/&gt;/>/g' -e 's/&amp;/\&/g' <<<"$1" | sed '/^ *$/d'
}

# 发一条 Telegram 消息。bot token 经标准输入交给 curl（-K -），不出现在命令行里（/proc/*/cmdline 谁都能读）
# 被终止时（QUICK）只试一次、最多 10 秒，赶在 systemd 的停止期限之前
tg_send() {   # tg_send 正文 [额外 curl 参数...]
  local text=$1; shift
  local cb=("${CURL_BASE[@]}"); [[ -n "$QUICK" ]] && cb+=(--retry 0 -m 10)
  printf 'url = "https://api.telegram.org/bot%s/sendMessage"\n' "$TG_BOT_TOKEN" \
    | curl "${cb[@]}" -K - --data-urlencode "chat_id=${TG_CHAT_ID}" --data-urlencode "text=${text}" \
        -d disable_web_page_preview=true "$@" 2>&1
}

# 发 rich message（Bot API 10.1 sendRichMessage）；skip_entity_detection：主机名不被识别成链接
tg_rich() {   # tg_rich HTML
  local cb=("${CURL_BASE[@]}"); [[ -n "$QUICK" ]] && cb+=(--retry 0 -m 10)
  printf 'url = "https://api.telegram.org/bot%s/sendRichMessage"\n' "$TG_BOT_TOKEN" \
    | curl "${cb[@]}" -K - --data-urlencode "chat_id=${TG_CHAT_ID}" \
        --data-urlencode "rich_message=$(jq -nc --arg h "$1" '{html: $h, skip_entity_detection: true}')" 2>&1
}

# 同一个失败原因 FAIL_QUIET 秒内只通知一次（原因里的数字不算，比如「扫描的 3 个 IP」和「扫描的 5 个 IP」算同一个）。
# 成功一次就清掉，下次失败照常通知
FAIL_QUIET=7200
fail_repeated() {
  local key last_key last_at now
  [[ -d "$WORK" ]] || return 1
  key=$(tr -d '0-9.' <<<"$REASON" | cksum | cut -d' ' -f1)
  now=$(date +%s); last_key=$(state_get FAIL_KEY); last_at=$(state_get FAIL_AT); last_at=${last_at:-0}
  if [[ "$key" == "$last_key" ]] && (( now - last_at < FAIL_QUIET )); then return 0; fi
  state_set "FAIL_KEY=$key" "FAIL_AT=$now"
  return 1
}

notify() {
  [[ -n "$TG_BOT_TOKEN" && -n "$TG_CHAT_ID" && "$TG_NOTIFY" != off ]] || return 0
  [[ "$KIND" == skip || -z "$KIND" ]] && return 0
  [[ "$MODE" == use && "$KIND" == failed ]] && return 0      # 手动切换失败由 Telegram 命令那边回复
  if [[ "$KIND" == failed ]]; then
    if fail_repeated; then echo "同样的失败 $((FAIL_QUIET / 3600)) 小时内已经通知过，这次不发 Telegram"; return 0; fi
  elif [[ -f "$STATE" ]] && [[ -n "$(state_get FAIL_KEY)" ]]; then
    state_set "FAIL_KEY=" "FAIL_AT=0"
  fi
  if [[ -z "$RECOVERED" ]]; then                        # 刚恢复达标的那一轮总是发
    if [[ -n "$DEG_REPEAT" && "$KIND" == unchanged ]]; then
      echo "降级中、结果没变，进入降级时已经通知过，这次不发 Telegram"; return 0
    fi
    [[ "$KIND" == healthy && "$TG_NOTIFY_CHECK" != on ]] && return 0
    [[ "$TG_NOTIFY" == change && "$KIND" == healthy ]] && return 0
    [[ "$TG_NOTIFY" == change && "$KIND" == unchanged && -z "$DEGRADED" ]] && return 0
  fi

  local l title msg box="" stat="" top cmp brief kv resp why
  l=$(h "$TARGET_LABEL")
  case "$KIND" in
    updated)   title="🔄 ${l} · 优选 IP 已更新"; [[ -n "$DEGRADED" ]] && title="🔄 ${l} · 高峰降级，换到更好的 IP" ;;
    unchanged) title="☑️ ${l} · 优选 IP 无变化"; [[ -n "$DEGRADED" ]] && title="🟠 ${l} · 高峰普遍变差，保持当前 IP" ;;
    healthy)   title="🩺 ${l} · 巡检正常" ;;
    *)         title="❌ ${l} · 更新失败" ;;
  esac
  msg="<h3>${title}</h3><footer>${PATH_DESC:+$(h "$PATH_DESC") · }$(date '+%m-%d %H:%M')</footer>"

  # 结论：失败原因 / 换了哪个机房放引用块；没换时的原因放 💡 一行
  if [[ "$KIND" == failed ]]; then
    box="⚠️ <b>$(h "$REASON")</b>"
    [[ -n "$CUR_IP" ]] && box+="<br>当前解析保持不变"
  elif [[ "$KIND" == updated ]]; then
    if [[ -n "$OLD_IP" ]]; then box="🔀 机房 $(h "$(colo_of "$OLD_IP")") ➜ <b>$(h "$(colo_of "$IP")")</b>"
    else box="🆕 新建解析 · 机房 <b>$(h "$(colo_of "$IP")")</b>"; fi
    [[ -n "$WHY" ]] && box+="<br>$(h "$WHY")"
  fi
  [[ -n "$box" ]] && msg+="<blockquote>${box}</blockquote>"
  [[ -n "$WHY" && "$KIND" != failed && "$KIND" != updated ]] && msg+="<p>💡 $(h "$WHY")</p>"
  [[ -n "$RECOVERED" ]] && msg+="<p>✅ 已恢复：重新有 IP 达标（降级持续 ${RECOVERED} 分钟）</p>"

  # 当前解析的 IP 一定有一行延迟 / 丢包 / 下载 / 上传（本轮没测的标出是多久前测的）
  if [[ -n "$CUR_IP" ]]; then
    msg+=$(cur_table)
    if [[ "$KIND" != failed ]]; then
      [[ -n "$METRIC" && -n "$SPEED" && "$MODE" != check ]] && stat="排名用 $(h "$(sed 's/^ *//' <<<"$(speed_text)")")"
      [[ -n "$GROUP" ]] && stat+="${stat:+ · }$(h "$GROUP")"
      [[ -n "$SRC" ]] && stat+="${stat:+ · }$(h "$(src_name "$SRC")")"
    fi
    [[ -n "$stat" ]] && msg+="<footer>${stat}</footer>"
  fi

  if [[ "$KIND" != healthy && -s "$WORK/result.csv" && $(wc -l < "$WORK/result.csv") -ge 3 ]]; then
    top=$(top_table); msg+=$top
  fi
  if [[ -n "$COMPARE" && -n "$IP" && "$KIND" != healthy && "$KIND" != failed ]]; then
    cmp=$(sed 's/（[^）]*）//g' <<<"$COMPARE")             # 去掉种子来源（域名）
    msg+="<p>🆚 $(h "$cmp")</p>"
  fi
  [[ -n "$DEGRADED" && -z "$DEG_REPEAT" ]] && msg+="<p>🔕 降级期间结果没变就不再发，切换或恢复时再通知</p>"

  # 筛选与参数默认折叠；cfst 参数里的测速地址去掉
  brief=$(sed -E 's/ -url [^ ]+//' <<<"$(config_brief)")
  kv=$(brief_kv "${brief% · cfst *}")
  msg+="<hr/><details><summary>🔎 <b>筛选与参数</b></summary>"
  [[ -n "$SCAN_NOTE" && "$KIND" != healthy ]] && msg+="<p>延迟筛选：$(h "$SCAN_NOTE")</p>"
  msg+="${kv}<footer>$(h "cfst${brief##* · cfst}")</footer></details>"
  msg+="<footer>🖥 $(h "$(cat /proc/sys/kernel/hostname)") · 用时 ${t} s · v${VERSION}</footer>"
  msg=$(scrub "$msg")

  resp=$(tg_rich "$msg") || true
  if jq -e '.ok' >/dev/null 2>&1 <<<"$resp"; then echo "已发送 Telegram 简报"; return; fi
  why=$(jq -r '.description // empty' <<<"$resp" 2>/dev/null) || true
  echo "警告: Telegram rich 简报发送失败: ${why:-${resp:0:200}}，改发纯文本" >&2
  # 退路：去掉标签按行发纯文本，至少别丢了这条简报
  resp=$(tg_send "$(rich_plain "$msg")") || true
  jq -e '.ok' >/dev/null 2>&1 <<<"$resp" && echo "已改用纯文本重发简报"
}

# ---------- Sonde 面板上报（和简报一样脱敏：IP 换成机房代码，种子不带域名）----------
sonde_report() {
  [[ -n "$SONDE_URL" && -n "$SONDE_TOKEN" ]] || return 0
  [[ "$KIND" == skip || -z "$KIND" ]] && return 0
  [[ "$MODE" == use && "$KIND" == failed ]] && return 0
  local top="[]" cur="" old="" body series iv
  [[ -n "$IP" ]] && cur=$(colo_of "$IP")
  [[ -n "$OLD_IP" ]] && old=$(colo_of "$OLD_IP")
  [[ "$KIND" == failed && -n "$old" ]] && cur=$old        # 失败时解析没动，显示当前解析的机房
  # 当前解析的 IP：每次都报（失败、保留现有解析时也有），*_age 是秒数，null = 本轮测的
  local current="null" now; now=$(date +%s)
  if [[ -n "$CUR_IP" ]]; then
    current=$(jq -nc --arg c "$CUR_COLO" --arg l "$CUR_LAT" --arg s "$CUR_LOSS" --arg d "$CUR_DL" --arg u "$CUR_UL" \
      --arg lt "$CUR_LAT_TS" --arg dt "$CUR_DL_TS" --arg ut "$CUR_UL_TS" --argjson now "$now" --argjson rs "$RUN_START" \
      --arg src "$(src_name "$(label_of "$CUR_IP")")" '
      def num: tonumber? // null;
      def age: if . == "" then null else (tonumber as $t | if $t >= $rs then null else $now - $t end) end;
      {colo: $c, lat: ($l | num), loss: ($s | num), dl: ($d | num), ul: ($u | num),
       lat_age: ($lt | age), dl_age: ($dt | age), ul_age: ($ut | age), src: $src,
       speed: (if $d != "" and $u != "" then ([($d | num), ($u | num)] | min) else (($d | num) // ($u | num)) end)}') || current="null"
  fi
  if [[ "$KIND" != healthy && -s "$WORK/result.csv" ]]; then
    top=$(awk -F, -v s="$LATENCY_SPLIT" -v pick="$IP" -v cur="$OLD_IP" -v kind="$KIND" -v rk="$RANK_BY" '
      FILENAME == ARGV[1] { lab[$1] = $2; next }
      FNR > 1 && FNR <= 6 {
        cc = $7; sub(/\r$/, "", cc); if (cc == "" || cc == "N/A") cc = "?"
        g = (s + 0 > 0) ? (($5 + 0 < s + 0) ? "<" s : "≥" s) : ""
        l = ($1 in lab) ? lab[$1] : "官方"
        if (l ~ /^种子/) l = (l ~ /\(段外\)$/) ? "种子（段外）" : "种子"
        mk = ""; if (kind != "failed" && $1 == pick) mk = "pick"; else if ($1 == cur) mk = "old"
        sp = $6; sub(/\r$/, "", sp); u = $9; sub(/\r$/, "", u); d = ""; up = ""
        if (rk == "download") d = sp; else if (rk == "upload") up = sp
        else if (rk == "mixed") { d = sp; up = u; sp = (d + 0 < u + 0) ? d : u }
        printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", cc, $5 + 0, sp + 0, $4 + 0, g, l, mk, d, up }' \
      "$WORK/origin.map" "$WORK/result.csv" 2>/dev/null \
      | jq -Rsc 'split("\n") | map(select(length > 0) | split("\t")
          | {colo: .[0], lat: (.[1] | tonumber), speed: (.[2] | tonumber), loss: (.[3] | tonumber),
             group: .[4], src: .[5], mark: .[6], dl: (.[7] | tonumber? // null), ul: (.[8] | tonumber? // null)})') || top="[]"
  fi
  # 巡检只测当前 IP，没有榜单：沿用上一次复测 / 全量扫描的榜单和延迟筛选，面板上的卡片保持同样的行数
  local scan params last="$WORK/sonde_last.json" top_ts cmp
  scan=$(scrub "$SCAN_NOTE"); params=$(scrub "$(sed -E 's/ -url [^ ]+//' <<<"$(config_brief)")")
  top_ts=$(date +%s)
  cmp=$(scrub "$(sed 's/（[^）]*）//g' <<<"$COMPARE")")
  if [[ "$MODE" != check && "$top" != "[]" ]]; then
    jq -nc --argjson top "$top" --arg scan "$scan" --arg cmp "$cmp" --argjson ts "$top_ts" \
      '{top: $top, scan: $scan, compare: $cmp, ts: $ts}' > "$last" 2>/dev/null || true
  elif [[ -s "$last" ]]; then
    top=$(jq -c '.top' "$last" 2>/dev/null || echo '[]'); scan=$(jq -r '.scan' "$last" 2>/dev/null || echo "$scan")
    [[ -n "$cmp" ]] || cmp=$(jq -r '.compare // ""' "$last" 2>/dev/null || echo "")
    top_ts=$(jq -r '.ts' "$last" 2>/dev/null || echo "$top_ts")
  fi
  # 还没有保存过榜单（更新后第一次只跑了巡检）：至少把这次测的当前 IP 放进去
  if [[ "$top" == "[]" && -n "$IP" && "$KIND" != failed ]]; then
    top=$(jq -nc --arg c "$cur" --arg lat "$LAT" --arg sp "$SPEED" --arg loss "$LOSS" --arg g "$GROUP" --arg src "$(src_name "$SRC")" \
      '[{colo: $c, lat: ($lat | tonumber? // 0), speed: ($sp | tonumber? // 0), loss: ($loss | tonumber? // 0),
         group: ($g | sub(" ?段$"; "") | sub("ms"; "")), src: $src, mark: "pick"}]')
  fi
  # 曲线：当前解析的 IP 本轮测到的延迟、丢包、下载、上传（旧数据不画）；speed 是选中 IP 排名用的速度
  series=$(jq -nc --argjson c "$current" --arg sp "$SPEED" --arg m "$METRIC" --arg ok "$([[ "$KIND" != failed && -n "$IP" ]] && echo 1)" '
    ($c // {}) as $c
    | (if $c.lat != null and $c.lat_age == null then {lat: $c.lat} else {} end)
    + (if $c.loss != null and $c.lat_age == null then {loss: $c.loss} else {} end)
    + (if $c.dl != null and $c.dl_age == null then {dl: $c.dl} else {} end)
    + (if $c.ul != null and $c.ul_age == null then {ul: $c.ul} else {} end)
    + (if $ok == "1" and $m != "" then {speed: ($sp | tonumber? // 0)} else {} end)') || series="{}"
  iv=$(( (PEAK_EVERY > OFFPEAK_EVERY ? PEAK_EVERY : OFFPEAK_EVERY) * 60 ))
  body=$(jq -nc \
    --arg source "cfst-ddns:$CFST_TARGET" --argjson iv "$iv" --argjson series "$series" --argjson top "$top" \
    --arg label "$TARGET_LABEL" --arg kind "$KIND" --arg path "$PATH_DESC" --arg colo "$cur" --arg old "$old" \
    --arg metric "$METRIC" --arg rank "$RANK_BY" --arg speed "$SPEED" --arg lat "$LAT" --arg loss "$LOSS" --arg group "$GROUP" \
    --arg src "$(src_name "$SRC")" --arg why "$(scrub "$WHY")" --arg reason "$(scrub "$REASON")" \
    --arg compare "$cmp" --arg ver "$VERSION" \
    --arg host "$(cat /proc/sys/kernel/hostname)" --argjson t "${t:-0}" --arg peak "$(is_peak && echo 1)" \
    --arg scan "$scan" --arg params "$params" --argjson top_ts "$top_ts" --arg mode "$MODE" --argjson current "$current" --arg deg "$DEGRADED" \
    '{source: $source, ts: now | floor, interval: $iv, series: $series,
      data: {label: $label, kind: $kind, path: $path, colo: $colo, old_colo: $old, metric: $metric, rank_by: $rank,
             speed: ($speed | tonumber? // null), lat: ($lat | tonumber? // null), loss: ($loss | tonumber? // null),
             group: $group, src: $src, why: $why, reason: $reason, compare: $compare, top: $top,
             version: $ver, host: $host, elapsed: $t, peak: ($peak == "1"),
             scan: $scan, params: $params, top_ts: $top_ts, mode: $mode, current: $current, degraded: ($deg == "1")}}') || { echo "警告: Sonde 上报数据生成失败" >&2; return 0; }
  if printf 'header = "Authorization: Bearer %s"\n' "$SONDE_TOKEN" \
       | curl "${CURL_BASE[@]}" --retry 0 -m 8 -K - -o /dev/null -w '%{http_code}' -X POST "$SONDE_URL/ingest" \
           -H 'Content-Type: application/json' --data-binary "$body" 2>/dev/null | grep -q '^200$'; then
    echo "已上报 Sonde"
  else
    echo "警告: Sonde 上报失败" >&2
  fi
}

# ---------- 收尾：无论成功失败都走这里 ----------
die() { REASON="$*"; echo "失败: $*" >&2; exit 1; }
finish() {
  local rc=$?
  [[ -n "$PID" ]] && kill "$PID" 2>/dev/null
  if [[ $rc -ne 0 ]]; then
    KIND=failed
    [[ -n "$REASON" ]] || REASON="脚本异常退出（退出码 ${rc}${ERR_AT:+，$ERR_AT}），详见 journalctl -t cfst-ddns --since today"
  fi
  [[ "$KIND" == skip || -z "$KIND" ]] || cur_collect || true
  t=$SECONDS
  notify || true
  sonde_report || true
}
trap finish EXIT
# 意外失败（set -e 触发）时记下是哪一行、哪条命令，写进失败原因
set -E
trap 'ERR_AT="第 ${LINENO} 行：${BASH_COMMAND:0:80}"' ERR
trap 'REASON="被终止（超时或手动停止）"; QUICK=1; exit 143' TERM INT

# cf 方法 URL [JSON] —— 调 Cloudflare API，结果放在全局变量 RESP；success 不为 true 就失败
cf() {
  local args=("${CURL_BASE[@]}" -K - -X "$1" "$2" -H "Content-Type: application/json")
  [[ $# -ge 3 ]] && args+=(--data "$3")
  # token 经标准输入交给 curl，不出现在命令行里
  RESP=$(printf 'header = "Authorization: Bearer %s"\n' "$CF_API_TOKEN" | curl "${args[@]}" 2>&1) \
    || die "连不上 Cloudflare API：${RESP:0:200}"
  jq -e '.success' >/dev/null 2>&1 <<<"$RESP" \
    || die "Cloudflare API 返回错误：$(jq -c '.errors' <<<"$RESP" 2>/dev/null || echo "${RESP:0:200}")"
}

# ---------- 调度（auto 模式） ----------
is_peak() {
  [[ "$PEAK_HOURS" == *-* ]] || return 1
  local h s e
  h=$((10#$(date +%H))); s=$((10#${PEAK_HOURS%-*})); e=$((10#${PEAK_HOURS#*-}))
  if (( s < e )); then (( h >= s && h < e )); else (( h >= s || h < e )); fi
}
full_due() {
  local now last tt at
  now=$(date +%s); last=$(state_get LAST_FULL); last=${last:-0}
  # 还没有榜单 → 先做全量；但上次全量失败了（比如直连不通）就隔 FULL_MIN_GAP 再试，免得每 5 分钟扫一遍几千个 IP
  if [[ ! -s "$WORK/pool.csv" ]]; then (( now - last >= FULL_MIN_GAP * 60 )); return; fi
  for tt in $FULL_AT; do
    at=$(date -d "today $tt" +%s 2>/dev/null) || continue
    if (( at <= now && last < at )); then return 0; fi
  done
  return 1
}
# POOL_AT：到点后一小时内复测一次榜单（不管当前 IP 健不健康），拿到晚高峰当时的数据；错过一小时就等明天
pool_due() {
  [[ -n "$POOL_AT" && -s "$WORK/pool.csv" ]] || return 1
  local now last tt at
  now=$(date +%s); last=$(state_get LAST_POOL); last=${last:-0}
  for tt in $POOL_AT; do
    at=$(date -d "today $tt" +%s 2>/dev/null) || continue
    if (( at <= now && now - at < 3600 && last < at )); then return 0; fi
  done
  return 1
}
check_due() {
  local now last iv
  now=$(date +%s); last=$(state_get LAST_CHECK); last=${last:-0}
  if is_peak; then iv=$PEAK_EVERY; else iv=$OFFPEAK_EVERY; fi
  (( now - last >= iv * 60 - 90 ))                      # 留 90 秒余量，免得因为几秒误差错过一个周期
}

# ---------- cfst 相关 ----------
# cfst 不在终端里时，进度帧之间没有换行，首尾相连写进 cfst.log。
# 这里从日志里解析出当前阶段和进度，翻译成一行人话给 journal。
progress() {
  local log tail phase cur avail hdr lim queue
  log=$(sed 's/\x1b\[[0-9;]*m//g' cfst.log 2>/dev/null) || true
  phase=$(grep -aoE '开始(延迟|下载)测速' <<<"$log" | tail -n1) || true
  tail=$(tail -c 2000 <<<"$log")
  if [[ -n "$phase" ]]; then tail="${tail##*"$phase"}"; fi   # 只看当前阶段，别读到上一阶段的残留
  cur=$(grep -aoE '[0-9]+ / [0-9]+ \[' <<<"$tail" | tail -n1 | tr -d ' [') || true
  case "$phase" in
    开始延迟测速)
      avail=$(grep -aoE '可用: *[0-9]+' <<<"$tail" | tail -n1 | grep -oE '[0-9]+') || true
      echo "  [${1}s] 延迟测速：已测 ${cur:-0/?} 个 IP，可连通 ${avail:-0} 个（限制条件最后统一筛）" ;;
    开始下载测速)
      hdr=$(grep -aoE '开始下载测速.{0,80}' <<<"$log" | tail -n1) || true
      lim=$(grep -aoE '下限：[0-9.]+' <<<"$hdr" | grep -oE '[0-9.]+$') || true
      queue=$(grep -aoE '队列：[0-9]+' <<<"$hdr" | grep -oE '[0-9]+$') || true
      if awk -v l="${lim:-0}" 'BEGIN{exit !(l+0>0)}'; then
        echo "  [${1}s] 下载测速：已找到 ${cur:-0/?} 个 ≥${lim}MB/s 的 IP（在 ${queue:-?} 个候选里按延迟逐个测，凑够才结束）"
      else
        echo "  [${1}s] 下载测速：已测 ${cur:-0/?} 个 IP"
      fi ;;
    *) echo "  [${1}s] 准备中" ;;
  esac
}
cfst_tail() { tail -c 1500 cfst.log | tr '\r' '\n' | sed 's/\x1b\[[0-9;]*m//g' | tail -n 5 | cut -c1-300; }

# run_cfst 输出文件 cfst参数...  —— 后台跑 cfst，定时打进度，出错就退出
run_cfst() {
  local out=$1; shift
  rm -f "$out"; t=0
  "$CFST_DIR/cfst" "$@" -o "$out" -p 0 >cfst.log 2>&1 &
  PID=$!
  while kill -0 "$PID" 2>/dev/null; do
    sleep 1; t=$((t + 1))
    if (( t % PROGRESS_EVERY == 0 )); then progress "$t"; fi
  done
  if ! wait "$PID"; then PID=""; cfst_tail >&2; die "cfst 运行出错"; fi
  PID=""
}

rows() { [[ -s "$1" ]] && echo $(($(wc -l < "$1") - 1)) || echo 0; }   # CSV 去掉表头的行数
split_on() { awk -v s="$LATENCY_SPLIT" 'BEGIN{exit !(s+0>0)}'; }
group_of() { awk -v l="$1" -v s="$LATENCY_SPLIT" 'BEGIN{ if (s+0>0) printf (l+0<s+0 ? "<%sms 段" : "≥%sms 段"), s }'; }
row_of()   { awk -F, -v ip="$1" 'NR>1 && $1==ip { print; exit }' "$2"; }

# 延迟限制条件（来自 CFST_ARGS 的 -tl / -tll / -tlr）的一句话描述
limits_desc() {
  local s
  if awk -v a="$TL" 'BEGIN{exit !(a+0 >= 9999)}'; then s="延迟不限"; else s="延迟 ≤${TL}ms"; fi
  awk -v a="$TLL" 'BEGIN{exit !(a+0 > 0)}' && s+=" 且 ≥${TLL}ms"
  awk -v a="$TLR" 'BEGIN{exit !(a+0 < 1)}' && s+=" · 丢包率 ≤${TLR}"
  echo "$s"
}

# 某个 IP 本轮的延迟情况（给"为什么没入选"用）
ip_lat_desc() {
  local r loss lat
  r=$(row_of "$1" latency.all.csv)
  if [[ -z "$r" ]]; then echo "连不上（TCP 握手全部失败）"; return; fi
  IFS=, read -r _ _ _ loss lat _ <<<"$r"
  echo "延迟 ${lat}ms · 丢包率 ${loss}"
}

# ping_rounds 输出文件 IP列表 次数 —— 每个 IP 测这么多次延迟，分 RETEST_ROUNDS 轮、轮间隔 RETEST_GAP 秒，合并成一份 cfst 格式的结果。
# 连续握手几十次容易被对端限速，测出来的丢包是假的；分几轮测，丢包才是线路本身的
ping_rounds() {
  local out=$1 list=$2 total=$3 rounds=$RETEST_ROUNDS i per left
  (( rounds < 1 )) && rounds=1; (( rounds > total )) && rounds=$total
  if (( rounds <= 1 )); then
    run_cfst "$out" "${LAT_ARGS[@]}" -t "$total" -f "$list" -dd; [[ -s "$out" ]] || : > "$out"; return 0
  fi
  : > ping.rounds; left=$total
  for ((i = 1; i <= rounds; i++)); do
    per=$(( left / (rounds - i + 1) )); left=$((left - per))
    if (( i > 1 )); then sleep "$RETEST_GAP"; fi
    run_cfst ping.round.csv "${LAT_ARGS[@]}" -t "$per" -f "$list" -dd
    [[ -s ping.round.csv ]] || : > ping.round.csv
    # 这一轮没出现的 IP = 全部握手失败：发了 per 次、收到 0 次
    awk -F, -v OFS=, -v per="$per" 'FILENAME == ARGV[1] { if (FNR > 1) { s[$1] = $2; r[$1] = $3; l[$1] = $5 }; next }
      NF { ip = $1; sub(/\r$/, "", ip); if (ip in s) print ip, s[ip], r[ip], r[ip] * l[ip]; else print ip, per, 0, 0 }' ping.round.csv "$list" >> ping.rounds
  done
  awk -F, -v OFS=, '{ if (!($1 in s)) o[++n] = $1; s[$1] += $2; r[$1] += $3; ls[$1] += $4 }
    END { for (i = 1; i <= n; i++) { ip = o[i]; if (r[ip] > 0) printf "%s,%d,%d,%.2f,%.2f,0.00,N/A\n", ip, s[ip], r[ip], 1 - r[ip] / s[ip], ls[ip] / r[ip] } }' ping.rounds \
    | sort -t, -k4,4g -k5,5g > ping.merged
  if [[ -s ping.merged ]]; then { echo 'IP 地址,已发送,已接收,丢包率,平均延迟,下载速度(MB/s),地区码'; cat ping.merged; } > "$out"; else : > "$out"; fi
  echo "  分 ${rounds} 轮测完，每轮间隔 ${RETEST_GAP}s"
  rm -f ping.rounds ping.round.csv ping.merged
}

# ping_list 文件 [relax] —— 测这些 IP 的延迟。cfst 不带 -tl/-tll/-tlr 跑，拿到全部能连通的 IP（latency.all.csv），
# 再由脚本按限制条件筛到 latency.csv：这样能说清楚每个 IP 是连不上还是超出限制。
# 带 relax 时（复测、全量），一个都不满足就降级：只去掉丢包超过 FLOOR_LOSS 的，剩下的和当前 IP 比（见 select_and_update）
ping_list() {
  if [[ -n "$PING_T" ]]; then ping_rounds latency.all.csv "$1" "$PING_T"
  else run_cfst latency.all.csv "${LAT_ARGS[@]}" -f "$1" -dd; fi
  [[ -s latency.all.csv ]] || : > latency.all.csv            # 一个都连不上时 cfst 不写文件
  lat_filter "$(awk 'NF' "$1" | wc -l)" "${2:-}"
}
# lat_filter 测了几个 [relax] —— 把 latency.all.csv 按限制条件筛到 latency.csv，写日志和 SCAN_NOTE
lat_filter() {
  local reach pass min seed med
  # 测速流量被本机代理（如 sing-box TUN 没排除这个用户）接管时，TCP 握手在本机完成，延迟只有 1ms 左右。
  # 这时测出来的全是假的：直接失败，不改 DNS，不记历史
  med=$(awk -F, 'NR > 1 { print $5 + 0 }' latency.all.csv 2>/dev/null | sort -g \
        | awk '{ v[NR] = $1 } END { if (NR) printf "%.1f", (NR % 2) ? v[(NR + 1) / 2] : (v[NR / 2] + v[NR / 2 + 1]) / 2 }') || med=""
  if [[ -n "$med" ]] && awk -v m="$med" -v s="$LAT_SANE" 'BEGIN{exit !(m+0 < s+0)}'; then
    die "测速流量被本机代理接管了（延迟中位数 ${med}ms，不可能这么低）：sing-box TUN 的 exclude_uid 要包含这个用户的 UID $(id -u)，保留现有解析"
  fi
  LAT_RELAXED=""
  if [[ -s latency.all.csv ]]; then
    awk -F, -v tl="$TL" -v tll="$TLL" -v tlr="$TLR" \
      'NR == 1 || ($5 + 0 <= tl + 0 && $5 + 0 >= tll + 0 && $4 + 0 <= tlr + 0)' latency.all.csv > latency.csv
  else : > latency.csv; fi
  reach=$(rows latency.all.csv); pass=$(rows latency.csv)
  min=$(awk -F, 'NR > 1 && (m == "" || $5 + 0 < m) { m = $5 + 0 } END { if (m != "") printf "%.0f", m }' latency.all.csv)
  echo "  测了 $1 个 IP：可连通 ${reach} 个${min:+（最低延迟 ${min}ms）}，满足限制条件（$(limits_desc)）${pass} 个"
  SCAN_NOTE="可连通 ${reach}${min:+（最低 ${min}ms）}，满足 $(limits_desc) 的 ${pass} 个"
  # 种子单独统计：到底是连不上、超出限制，还是被官方 IP 比下去了
  if [[ "$MODE" != check && -s seeds.txt ]]; then
    seed=$(awk -F, '
      FILENAME == ARGV[1] { s[$1] = 1; n++; next }
      FILENAME == ARGV[2] { if (FNR > 1 && ($1 in s)) { r++; if (m == "" || $5 + 0 < m) m = $5 + 0 }; next }
      FNR > 1 && ($1 in s) { p++ }
      END { printf "%d %d %d %s", n, r + 0, p + 0, (m == "" ? "" : sprintf("%.0f", m)) }' seeds.txt latency.all.csv latency.csv)
    read -r sn sr sp sm <<<"$seed"
    echo "  其中种子 ${sn} 个：可连通 ${sr} 个${sm:+（最低延迟 ${sm}ms）}，满足限制条件 ${sp} 个"
    SCAN_NOTE+="；种子 ${sn} 个，可连通 ${sr}，满足 ${sp}"
  fi
  if (( pass == 0 && reach > 0 )) && [[ "${2:-}" == relax ]]; then
    awk -F, -v f="$FLOOR_LOSS" 'NR == 1 || $4 + 0 <= f + 0' latency.all.csv > latency.csv
    pass=$(rows latency.csv)
    if (( pass > 0 )); then
      LAT_RELAXED=1
      echo "  没有 IP 满足限制条件，本轮降级：用丢包 ≤${FLOOR_LOSS} 的 ${pass} 个 IP 继续，和当前 IP 比"
      SCAN_NOTE+="；无 IP 满足限制，降级到丢包 ≤${FLOOR_LOSS}"
    else
      : > latency.csv
      echo "  没有 IP 满足限制条件，丢包也都超过 FLOOR_LOSS=${FLOOR_LOSS}"
    fi
  fi
}

# ---------- 来源：官方扫描 / 种子 ----------
# origin.map：榜单里每个 IP 是从哪来的（"官方" 或 "种子:来源名"），第一次发现时记下，之后一直沿用
label_of() { local l; l=$(awk -F, -v ip="$1" '$1==ip { print $2; exit }' origin.map 2>/dev/null) || l=""; echo "${l:-官方}"; }

# 只保留落在官方网段里的 IP（防止公共优选域名被劫持、污染后混进别的 IP）
# in_ranges 网段文件 < "ip,来源" 行
in_ranges() {
  awk -F, '
    function n(s,  a) { split(s, a, "."); return ((a[1] * 256 + a[2]) * 256 + a[3]) * 256 + a[4] }
    { sub(/\r$/, "") }                                  # cfst 自带的 ip.txt 是 Windows 换行
    FNR == NR { if ($0 !~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(\/[0-9]+)?$/) next
                split($0, c, "/"); len = (c[2] == "") ? 32 : c[2] + 0; sz = 2 ^ (32 - len)
                net[++k] = int(n(c[1]) / sz) * sz; size[k] = sz; next }
    { if ($1 !~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ || seen[$1]++) next
      x = n($1); for (i = 1; i <= k; i++) if (x >= net[i] && x < net[i] + size[i]) { print; break } }' "$1" -
}

# 采集种子，写到 seeds.txt（"ip,种子:来源"）
collect_seeds() {
  local d u lab ips raw all ok u2 host b
  : > seeds.txt
  [[ -n "$SEEDS_DNS$SEEDS_URL" ]] || return 0
  : > seeds.raw
  for d in $SEEDS_DNS; do
    # 直连国内 DoH：不经过 sing-box 的 fakeip，拿到的是你所在运营商那条线路的解析结果
    ips=$(curl -sS --noproxy '*' --connect-timeout 5 -m 10 -H 'accept: application/dns-json' \
            "${SEED_DOH}?name=${d}&type=1" 2>/dev/null | jq -r '.Answer[]? | select(.type == 1) | .data' 2>/dev/null) || ips=""
    if [[ -z "$ips" ]]; then ips=$(getent ahostsv4 "$d" 2>/dev/null | awk '{ print $1 }' | sort -u) || ips=""; fi
    printf '%s\n' $ips | awk -v l="种子:$d" 'NF { print $1 "," l }' >> seeds.raw
    echo "  种子 $d：$(printf '%s\n' $ips | grep -c .) 个"
  done
  for u in $SEEDS_URL; do
    u2=${u#*://}; host=${u2%%/*}; host=${host#www.}; b=""
    [[ "$u2" == */* ]] && { b=${u2##*/}; b=${b%%\?*}; b=${b%.html}; b=${b%.json}; }
    lab="种子:${host}${b:+/$b}"
    raw=$(curl "${CURL_BASE[@]}" "$u" 2>/dev/null) || raw=""
    ips=$(grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' <<<"$raw" | sort -u) || ips=""
    printf '%s\n' $ips | awk -v l="$lab" 'NF { print $1 "," l }' >> seeds.raw
    echo "  种子 ${lab#种子:}：$(printf '%s\n' $ips | grep -c .) 个"
  done
  all=$(awk -F, '!s[$1]++' seeds.raw | wc -l)
  prepare_iplist
  if [[ -s "$CFST_IPFILE" ]]; then
    in_ranges "$CFST_IPFILE" < seeds.raw > seeds.txt
    if [[ "$SEED_ALLOW_OUTSIDE" == 1 ]]; then
      # 段外种子：不是该 CDN 自己的 IP（常见是第三方反代），流量会先经过别人的服务器，标出来便于区分
      awk -F, -v OFS=, 'FILENAME == ARGV[1] { in_[$1] = 1; next }
        $1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && !($1 in in_) && !s[$1]++ { print $1, $2 "(段外)" }' seeds.txt seeds.raw >> seeds.txt
    fi
  else
    echo "警告: 没有官方网段列表可以校验种子，本轮不用种子" >&2
  fi
  ok=$(wc -l < seeds.txt)
  local inside; inside=$(grep -vc '(段外)$' seeds.txt) || inside=0
  if [[ "$SEED_ALLOW_OUTSIDE" == 1 ]]; then
    echo "  种子共 ${all} 个：官方网段内 ${inside} 个，段外 $((ok - inside)) 个（SEED_ALLOW_OUTSIDE=1，保留）"
  else
    echo "  种子共 ${all} 个，落在官方网段内 ${inside} 个$( (( all > inside )) && echo "（$((all - inside)) 个不在官方网段，已丢弃；SEED_ALLOW_OUTSIDE=1 可保留）")"
  fi
  rm -f seeds.raw
}

# latency.csv 每行加上来源列，写到 labeled.csv：已知的沿用 origin.map，本轮种子标种子，其余是官方扫描
label_rows() {
  touch origin.map seeds.txt
  awk -F, -v OFS=, '
    FILENAME == ARGV[1] { if (!($1 in m)) m[$1] = $2; next }
    FILENAME == ARGV[2] { if (!($1 in sd)) sd[$1] = $2; next }
    FNR > 1 { print $0, (($1 in m) ? m[$1] : (($1 in sd) ? sd[$1] : "官方")) }' origin.map seeds.txt latency.csv > labeled.csv
}

# 从 latency.csv 挑候选：每段官方取前 k 个、种子取前 SEED_PICK_PER_GROUP 个（各按延迟），写到 candidates.lab
pick_candidates() {
  local k=$1 nlo nhi ns
  label_rows
  awk -F, -v s="$LATENCY_SPLIT" -v k="$k" -v ks="$SEED_PICK_PER_GROUP" -v cur="$OLD_IP" '$1 != cur {
      g = (s + 0 > 0 && $5 + 0 >= s + 0) ? "hi" : "lo"
      c = ($8 ~ /^种子/) ? "seed" : "off"
      if (cnt[g c]++ < ((c == "seed") ? ks : k)) print }' labeled.csv > candidates.lab
  add_proven
  ns=$(grep -c ',种子:' labeled.csv) || ns=0
  if split_on; then
    read -r nlo nhi < <(awk -F, -v s="$LATENCY_SPLIT" '{ if ($5 + 0 < s + 0) a++; else b++ } END { print a + 0, b + 0 }' labeled.csv)
    echo "  参与挑选 $((nlo + nhi)) 个（其中种子 ${ns} 个）：<${LATENCY_SPLIT}ms 段 ${nlo} 个，≥${LATENCY_SPLIT}ms 段 ${nhi} 个"
  else
    echo "  参与挑选 $(rows latency.csv) 个（其中种子 ${ns} 个）"
  fi
}

# ---------- 历史：$TRACK（同一个 CDN 的实例共用）记下每次测到的每个 IP ----------
# 格式：时间,是否晚高峰,IP,延迟,丢包,下载,上传（没测的方向留空）
# 用途：① 排名用近 TRACK_DAYS 天同一时段的中位数，偶然一次测得快的不会压过一直稳定的；
#       ② 晚高峰表现最好的几个 IP 每次都进候选（PROVEN_KEEP），好 IP 跨天积累，不用每晚重新淘金；
#       ③ 面板 / 简报里本轮没测的方向，显示这个 IP 上次测到的值
# 第一次运行时从旧版（每个目标一份）的 track.csv 导入，并丢掉延迟低于 LAT_SANE 的假数据（测速被代理接管时记下的）
track_init() {
  mkdir -p "$SHARED"
  [[ -f "$TRACK" ]] && return 0
  local old="$STATE_DIRECTORY/$CFST_CDN/track.csv" rk=""
  if [[ -s "$old" ]]; then
    rk=$(awk 'NR == 1 { print $5 }' "$STATE_DIRECTORY/$CFST_CDN/top.csv" 2>/dev/null) || rk=""
    [[ -z "$rk" && "$CFST_TARGET" == "$CFST_CDN" ]] && rk=$RANK_BY     # 旧版同名目标，配置没变
    awk -F, -v OFS=, -v rk="$rk" -v sane="$LAT_SANE" '$4 + 0 >= sane + 0 {
        sp = $6; print $1, $2, $3, $4, $5, (rk == "download" ? sp : ""), (rk == "upload" ? sp : "") }' "$old" > "$TRACK"
    echo "  历史：从旧版导入 $(wc -l < "$TRACK") 条（丢掉了 $(( $(wc -l < "$old") - $(wc -l < "$TRACK") )) 条延迟低于 ${LAT_SANE}ms 的假数据）"
    mv "$old" "$old.imported"
  else
    : > "$TRACK"
  fi
}
# 一行结果的下载 / 上传速度（按 RANK_BY：download 第 6 列是下载，upload 第 6 列是上传，mixed 第 6 列下载、第 9 列上传）
track_add() {
  [[ -s result.csv ]] || return 0          # TRACK_DAYS=0 也记（面板要显示当前 IP 上次测到的值），只是排名不用历史
  local now pk
  now=$(date +%s); pk=$(is_peak && echo 1 || echo 0)
  awk -F, -v OFS=, -v now="$now" -v pk="$pk" -v rk="$RANK_BY" -v sane="$LAT_SANE" '
    NR > 1 && $4 + 0 < 1 && $5 + 0 >= sane + 0 { sp = $6; sub(/\r$/, "", sp); ul = $9; sub(/\r$/, "", ul)
      d = (rk == "download" || rk == "mixed") ? sp : ""; u = (rk == "upload") ? sp : (rk == "mixed" ? ul : "")
      print now, pk, $1, $5 + 0, $4 + 0, d, u }' result.csv >> "$TRACK"
  track_trim
}
track_trim() {
  awk -F, -v cut=$(( $(date +%s) - (TRACK_DAYS > 0 ? TRACK_DAYS : 1) * 86400 )) '$1 >= cut' "$TRACK" | tail -n 30000 > "$TRACK.tmp" && mv "$TRACK.tmp" "$TRACK"
}
# 把 result.csv 的延迟、丢包、速度换成近 TRACK_DAYS 天同一时段的统计值，第 8 列写样本数。
# 本轮连不上（丢包 1）或测速为 0 的保留本轮的值：现在不能用的，历史再好也不选
track_smooth() {
  (( TRACK_DAYS > 0 )) && [[ -s "$TRACK" && -s result.csv ]] || return 0
  local pk; pk=$(is_peak && echo 1 || echo 0)
  awk -F, -v OFS=, -v pk="$pk" -v rk="$RANK_BY" '
    function med(s,   a, n, i, j, x) {
      n = split(s, a, " ")
      for (i = 2; i <= n; i++) { x = a[i] + 0; for (j = i - 1; j >= 1 && a[j] + 0 > x; j--) a[j + 1] = a[j]; a[j + 1] = x }
      return (n % 2) ? a[(n + 1) / 2] + 0 : (a[n / 2] + a[n / 2 + 1]) / 2 }
    FILENAME == ARGV[1] { if ($2 == pk) { L[$3] = L[$3] " " $4; S[$3] += $5; N[$3]++
        if ($6 != "") D[$3] = D[$3] " " $6; if ($7 != "") U[$3] = U[$3] " " $7 }; next }
    FNR == 1 { print; next }
    { ip = $1; sp = $6; sub(/\r$/, "", sp); c = $7; sub(/\r$/, "", c); $7 = c; ul = $9; sub(/\r$/, "", ul)
      ok = ($4 + 0 < 1) && (rk == "latency" || sp + 0 > 0) && (rk != "mixed" || ul + 0 > 0)
      if ((ip in N) && N[ip] > 1 && ok) {
        $4 = sprintf("%.2f", S[ip] / N[ip]); $5 = sprintf("%.2f", med(L[ip]))
        if (rk == "download" || rk == "mixed") { if (ip in D) $6 = sprintf("%.2f", med(D[ip])) }
        if (rk == "upload") { if (ip in U) $6 = sprintf("%.2f", med(U[ip])) }
        if (rk == "mixed") { if (ip in U) $9 = sprintf("%.2f", med(U[ip])) } }
      $8 = (ip in N) ? N[ip] : 1; print }' "$TRACK" result.csv > result.tmp && mv result.tmp result.csv
  echo "  排名用近 ${TRACK_DAYS} 天$([[ $pk == 1 ]] && echo 晚高峰 || echo 非高峰)的测量（延迟${METRIC:+、速度}取中位数，丢包取平均；样本数见结果里的 n=）"
}
# 晚高峰（没设高峰时段就是全部时间）历史表现最好的 PROVEN_KEEP 个 IP，至少有 2 次样本：
# 按速度时比平均速度（mixed 比上下行里较小的那个），只看延迟时先比平均丢包、再比平均延迟
proven_ips() {
  (( TRACK_DAYS > 0 && PROVEN_KEEP > 0 )) && [[ -s "$TRACK" ]] || return 0
  local pk=""; [[ "$PEAK_HOURS" == *-* ]] && pk=1
  awk -F, -v pk="$pk" -v rk="$RANK_BY" '(pk == "" || $2 == pk) {
      if (rk == "latency") { N[$3]++; L[$3] += $4; S[$3] += $5; next }
      v = (rk == "download") ? $6 : (rk == "upload") ? $7 : (($6 == "" || $7 == "") ? "" : ($6 + 0 < $7 + 0 ? $6 : $7))
      if (v != "") { N[$3]++; P[$3] += v } }
    END { for (ip in N) if (N[ip] >= 2) printf "%s %.4f\n", ip, (rk != "latency") ? -P[ip] / N[ip] : S[ip] / N[ip] * 10000 + L[ip] / N[ip] }' "$TRACK" \
    | sort -k2,2g | awk -v n="$PROVEN_KEEP" 'NR <= n { print $1 }'
}
# 某个 IP 某一项最近一次的测量（列：4 延迟 5 丢包 6 下载 7 上传）→ 「值 时间」，没有输出空
last_known() {
  [[ -s "$TRACK" ]] || return 0
  awk -F, -v ip="$1" -v c="$2" '$3 == ip && $c != "" { v = $c; t = $1 } END { if (t != "") print v, t }' "$TRACK"
}
# 把历史表现好、本轮也通过了延迟筛选的 IP 加进候选（已经在候选里的不重复）
add_proven() {
  local ips n=0 ip
  ips=$(proven_ips) || ips=""
  [[ -n "$ips" ]] || return 0
  for ip in $ips; do
    [[ "$ip" == "$OLD_IP" ]] && continue                 # 当前 IP 由 add_current 负责
    awk -F, -v ip="$ip" '$1 == ip { f = 1 } END { exit !f }' candidates.lab && continue
    awk -F, -v ip="$ip" '$1 == ip { print; f = 1; exit } END { exit !f }' labeled.csv >> candidates.lab && n=$((n + 1))
  done
  (( n )) && echo "  晚高峰历史表现好的 IP：加进候选 $n 个"
  return 0
}

# 当前 IP 也一起测，好跟新候选比较（它没通过延迟筛选就不管它）
add_current() {
  [[ -n "$OLD_IP" ]] || return 0
  awk -F, -v ip="$OLD_IP" '$1 == ip { f = 1 } END { exit !f }' candidates.lab && return 0
  awk -F, -v ip="$OLD_IP" '$1 == ip { print; exit }' labeled.csv >> candidates.lab
}

# 定下候选：写 candidates.csv（给测速用）、新榜单 pool.csv、来源表 origin.map
finish_candidates() {
  cut -d, -f1-7 candidates.lab > candidates.csv
  { head -n1 latency.csv; cat candidates.csv; } > pool.csv
  awk -F, -v OFS=, '{ print $1, $8 }' candidates.lab > origin.map
  local cur=""
  [[ -n "$OLD_IP" ]] && awk -F, -v ip="$OLD_IP" '$1 == ip { f = 1 } END { exit !f }' candidates.lab && cur="，含当前 IP"
  echo "  候选 $(wc -l < candidates.csv) 个：官方 $(grep -vc ',种子:' candidates.lab) 个，种子 $(grep -c ',种子:' candidates.lab) 个${cur}"
}

# 全量扫描时每个 IP 只测了几次延迟（cfst 默认 4 次），丢包率只有 0、0.25、0.5 几档。
# 候选定下来以后用 RETEST_PINGS 次重测一遍，丢包才分得清「偶尔丢一个」和「一直在丢」
reping_candidates() {
  (( RETEST_PINGS > 0 )) && [[ -s candidates.csv ]] || return 0
  cut -d, -f1 candidates.csv > reping.txt
  echo "候选延迟复测: $(wc -l < reping.txt) 个 IP，每个 ${RETEST_PINGS} 次"
  ping_rounds reping.csv reping.txt "$RETEST_PINGS"
  awk -F, -v OFS=, -v n="$RETEST_PINGS" '
    FILENAME == ARGV[1] { if (FNR > 1) { s[$1] = $2; r[$1] = $3; lo[$1] = $4; la[$1] = $5 }; next }
    { if ($1 in s) { $2 = s[$1]; $3 = r[$1]; $4 = lo[$1]; $5 = la[$1] } else { $2 = n; $3 = 0; $4 = "1.00" }; print }' \
    reping.csv candidates.csv > candidates.tmp && mv candidates.tmp candidates.csv
  rm -f reping.txt reping.csv
}

# 上传测速：对 candidates.csv（或第 2 个参数给的文件）里每个 IP 用 curl 直连上传 UP_SECONDS 秒，结果写到第 1 个参数（默认 result.csv）
upload_pass() {
  local out=${1:-result.csv} cands=${2:-candidates.csv} secs=${3:-$UP_SECONDS}
  local scheme rest hostport host port addr n=0 total row ip lat r rc code size tt pre tcp sp full g
  scheme=${UPLOAD_URL%%://*}; rest=${UPLOAD_URL#*://}; hostport=${rest%%/*}
  host=${hostport%%:*}; port=${hostport#*:}
  [[ "$port" == "$hostport" ]] && { [[ "$scheme" == http ]] && port=80 || port=443; }
  truncate -s 64M upload.bin      # 稀疏文件，不占磁盘空间
  full=$(stat -c %s upload.bin)
  total=$(wc -l < "$cands")
  UP_OK=0; UP_ERR=""
  echo "上传测速: ${total} 个 IP，每个 ${secs}s，地址 ${UPLOAD_URL}"
  echo 'IP 地址,已发送,已接收,丢包率,平均延迟,上传速度(MB/s),地区码' > "$out"
  while IFS= read -r row; do
    n=$((n + 1))
    IFS=, read -r ip _ _ _ lat _ <<<"$row"
    [[ "$ip" == *:* ]] && addr="[$ip]" || addr="$ip"
    rc=0
    # --resolve 把域名钉到这个 IP 上：不查 DNS、不走代理；超时（退出码 28）是正常结束方式
    r=$(curl -sS -v --noproxy '*' -o /dev/null \
          -w '%{http_code} %{size_upload} %{time_total} %{time_pretransfer}' \
          -H 'Expect:' -H 'Content-Type: application/octet-stream' \
          --resolve "$host:$port:$addr" --connect-timeout 5 -m $((secs + 3)) \
          -X POST -T upload.bin "$UPLOAD_URL" 2>curl.err) || rc=$?
    read -r code size tt pre <<<"${r:-000 0 0 0}"
    tcp=0; grep -q '^\* Connected to' curl.err && tcp=1   # curl 把 TLS 握手也算进"连接"，只能从详细日志看 TCP 连没连上
    # 只按真正传输的那段时间算（去掉 TCP/TLS 握手），单位 MB/s
    sp=$(awk -v s="${size:-0}" -v t="${tt:-0}" -v p="${pre:-0}" \
           'BEGIN{ d=t-p; printf "%.2f", (d>0.2 && s>0) ? s/d/1048576 : 0 }')
    if (( rc == 28 )) && [[ "$code" == 000 ]] && awk -v s="${size:-0}" 'BEGIN{exit !(s>0)}'; then
      :                                               # 时间到时还在上传 → 有效
    elif (( rc == 0 )) && [[ "$code" == 2* ]] && [[ "$size" == "$full" ]]; then
      :                                               # 64MB 全部传完 → 有效
    else
      if (( rc == 55 || rc == 56 )); then UP_ERR="服务器中途断开（curl 退出码 $rc，测速地址可能不接受大文件上传）"
      elif (( rc != 0 && rc != 28 )); then UP_ERR="连接失败（curl 退出码 $rc）"
      elif [[ "$code" != 000 && "$code" != 2* ]]; then UP_ERR="服务器返回 HTTP $code"
      elif (( rc == 28 && tcp == 0 )); then UP_ERR="TCP 连接超时"
      elif (( rc == 28 )) && [[ "$scheme" == https ]] && ! grep -qiE 'SSL connection using|TLS handshake, Finished' curl.err; then
        UP_ERR="TLS 握手超时（TCP 连上了但握手卡住：这个 IP 上该域名可能被干扰）"
      elif (( rc == 28 )); then UP_ERR="超时，一点数据都没传出去"
      elif (( rc == 35 )); then UP_ERR="TLS 握手失败（curl 35）"
      else UP_ERR="服务器提前结束（只收了 $(awk -v s="$size" 'BEGIN{printf "%.1f", s/1048576}') MB，测速地址不适合上传测速）"
      fi
      sp="0.00"
    fi
    g=$(group_of "$lat")
    if [[ "$sp" == "0.00" ]]; then
      echo "  [上传 ${n}/${total}] $(printf '%-16s %7sms' "$ip" "$lat")${g:+ $g}  失败：${UP_ERR:-速度为 0}"
    else
      UP_OK=$((UP_OK + 1))
      echo "  [上传 ${n}/${total}] $(printf '%-16s %7sms' "$ip" "$lat")${g:+ $g}  ${sp} MB/s"
    fi
    awk -F, -v OFS=, -v sp="$sp" '{ $6 = sp; print }' <<<"$row" >> "$out"
  done < "$cands"
  rm -f upload.bin curl.err
}

# download_pass 输出 候选文件 [秒数] —— cfst 下载测速（候选已按限制条件筛过，这里不让 cfst 再筛一遍）
download_pass() {
  local out=$1 n args=() i
  cut -d, -f1 "$2" > dl.txt; n=$(wc -l < dl.txt)
  for ((i = 0; i < ${#LAT_ARGS[@]}; i++)); do        # 指定秒数时替换 -dt
    if [[ -n "${3:-}" && "${LAT_ARGS[i]}" == -dt ]]; then i=$((i + 1)); continue; fi
    args+=("${LAT_ARGS[i]}")
  done
  [[ -n "${3:-}" ]] && args+=(-dt "$3")
  echo "下载测速: ${n} 个 IP"
  run_cfst "$out" "${args[@]}" -f dl.txt -dn "$n"
  [[ -s "$out" ]] || echo 'IP 地址,已发送,已接收,丢包率,平均延迟,下载速度(MB/s),地区码' > "$out"
  rm -f dl.txt
}

# mixed：下载、上传各测一遍，result.csv 第 6 列下载、第 9 列上传。候选的延迟、丢包以 candidates.csv 为准
mixed_pass() {   # mixed_pass [候选文件] [输出]
  local cands=${1:-candidates.csv} out=${2:-result.csv}
  download_pass mix.dl.csv "$cands" "$MIX_DT"
  upload_pass mix.ul.csv "$cands"
  awk -F, -v OFS=, '
    FILENAME == ARGV[1] { if (FNR > 1) { d[$1] = sprintf("%.2f", $6); c[$1] = $7 }; next }
    FILENAME == ARGV[2] { if (FNR > 1) u[$1] = sprintf("%.2f", $6); next }
    FNR == 1 { print "IP 地址,已发送,已接收,丢包率,平均延迟,下载速度(MB/s),地区码,样本数,上传速度(MB/s),短板分"; next }
    { cc = ($1 in c) ? c[$1] : "N/A"; sub(/\r$/, "", cc)
      print $1, $2, $3, $4, $5, (($1 in d) ? d[$1] : 0), cc, "", (($1 in u) ? u[$1] : 0), "" }' \
    mix.dl.csv mix.ul.csv <(echo header; cat "$cands") > "$out"
  rm -f mix.dl.csv mix.ul.csv
}

# mixed 的短板分：下载、上传各除以本轮该方向的最高值，取较小的那个（0~1），写到第 10 列
mix_score() {
  awk -F, -v OFS=, 'NR == FNR { if (FNR > 1) { if ($6 + 0 > md) md = $6 + 0; if ($9 + 0 > mu) mu = $9 + 0 }; next }
    FNR == 1 { print; next }
    { a = (md > 0) ? ($6 + 0) / md : 0; b = (mu > 0) ? ($9 + 0) / mu : 0; $10 = sprintf("%.3f", (a < b) ? a : b); print }' \
    result.csv result.csv > result.tmp && mv result.tmp result.csv
}

# speed_raw 候选文件 输出 —— 测速（不排序、不平滑），格式和 result.csv 一样
speed_raw() {
  case "$RANK_BY" in
    upload)   upload_pass "$2" "$1" ;;
    download) download_pass "$2" "$1" ;;
    mixed)    mixed_pass "$1" "$2" ;;
  esac
}

# 测速只测几秒，高峰时一次抖动就可能把好 IP 刷下去。速度前 SPEED_RECHECK 名和当前 IP 里，
# 低于 RECHECK_BELOW（默认 MIN_SPEED × (1 + SWITCH_MARGIN%)，即门槛附近）的再测一次，取较好的那次。
# mixed 按上下行里较小的那个（短板）判断，复测后两个方向各取较好的
speed_recheck() {
  (( SPEED_RECHECK > 0 )) && [[ -n "$METRIC" && $(rows result.csv) -ge 1 ]] || return 0
  local below ok=$UP_OK err=$UP_ERR n mx=""
  [[ "$RANK_BY" == mixed ]] && mx=1
  below=${RECHECK_BELOW:-$(awk -v f="$MIN_SPEED" -v m="$SWITCH_MARGIN" 'BEGIN { printf "%.2f", f * (1 + m / 100) }')}
  awk -v b="$below" 'BEGIN { exit !(b + 0 > 0) }' || return 0
  tail -n +2 result.csv | awk -F, -v OFS=, -v mx="$mx" '{ d = $6; sub(/\r$/, "", d); u = $9; sub(/\r$/, "", u)
      v = (mx && u + 0 < d + 0) ? u + 0 : d + 0; print v, $0 }' | sort -t, -k1,1gr -s \
    | awk -F, -v k="$SPEED_RECHECK" -v cur="$OLD_IP" -v b="$below" '(NR <= k || $2 == cur) && $1 + 0 < b + 0' \
    | cut -d, -f2-8 > recheck.csv
  n=$(wc -l < recheck.csv)
  if (( n == 0 )); then rm -f recheck.csv; return 0; fi
  echo "速度复测: ${n} 个 IP 的结果低于 ${below} MB/s（门槛附近），再测一次取较好的"
  speed_raw recheck.csv recheck.out.csv
  awk -F, -v OFS=, -v mx="$mx" '
    FILENAME == ARGV[1] { if (FNR > 1) { v = $6; sub(/\r$/, "", v); r[$1] = v + 0; w = $9; sub(/\r$/, "", w); q[$1] = w + 0 }; next }
    FNR == 1 { print; next }
    { sp = $6; sub(/\r$/, "", sp); up = $9; sub(/\r$/, "", up)
      if (($1 in r) && r[$1] > sp + 0) { printf "  %s：%s%s → %.2f MB/s\n", $1, (mx ? "下载 " : ""), sp, r[$1] > "/dev/stderr"; $6 = sprintf("%.2f", r[$1]) }
      if (mx && ($1 in q) && q[$1] > up + 0) { printf "  %s：上传 %s → %.2f MB/s\n", $1, up, q[$1] > "/dev/stderr"; $9 = sprintf("%.2f", q[$1]) }
      print }' recheck.out.csv result.csv 2> recheck.log > result.tmp && mv result.tmp result.csv
  if [[ -s recheck.log ]]; then cat recheck.log; else echo "  复测没有更好的结果，保持第一次的"; fi
  [[ "$RANK_BY" == upload || -n "$mx" ]] && { UP_OK=$((ok + UP_OK)); UP_ERR=${err:-$UP_ERR}; }
  rm -f recheck.csv recheck.out.csv recheck.log
}

# 对 candidates.csv 测速（或只按延迟），结果写到 result.csv，并排好序
speed_test() {
  if [[ "$RANK_BY" == latency ]]; then { head -n1 latency.csv; cat candidates.csv; } > result.csv
  else speed_raw candidates.csv result.csv; speed_recheck; fi
  fill_colo
  [[ $(rows result.csv) -ge 1 ]] || return 0
  track_add
  [[ "$MODE" == check ]] || track_smooth
  if [[ -z "$METRIC" ]]; then   # 只看延迟：丢包少的在前，同丢包延迟低的在前
    { head -n1 result.csv; tail -n +2 result.csv | sort -t, -k4,4g -k5,5g -s; } > result.tmp && mv result.tmp result.csv
    return 0
  fi
  if [[ "$RANK_BY" == mixed ]]; then
    mix_score
    # 丢包比最好的高出 LOSS_MARGIN 以上的排到后面（丢包对上下行都伤）；其余按短板分从高到低
    awk -F, -v OFS=, -v lm="$LOSS_MARGIN" 'NR == FNR { if (FNR > 1 && (m == "" || $4 + 0 < m)) m = $4 + 0; next }
      FNR == 1 { print "0,0," $0; next } { print (($4 + 0 > m + lm + 1e-9) ? 1 : 0) "," (-$10) "," $0 }' result.csv result.csv \
      | { IFS= read -r h; echo "${h#0,0,}"; sort -t, -k1,1n -k2,2g -s | cut -d, -f3-; } > result.tmp && mv result.tmp result.csv
    FASTEST=$(sed -n 2p result.csv | cut -d, -f1)
    if awk -v t="$SPEED_TOLERANCE" 'BEGIN{exit !(t+0>0)}'; then   # 短板分在第一名的容差以内的，选丢包少、延迟低的
      awk -F, -v tol="$SPEED_TOLERANCE" '
        NR == 1 { print; next }
        { row[++n] = $0; sc[n] = $10 + 0; la[n] = $5 + 0; lo[n] = $4 + 0 }
        END {
          pick = 1
          for (i = 2; i <= n; i++) if (lo[i] <= lo[1] && sc[i] >= sc[1] * (1 - tol / 100) && (lo[i] < lo[pick] || (lo[i] == lo[pick] && la[i] < la[pick]))) pick = i
          print row[pick]; for (i = 1; i <= n; i++) if (i != pick) print row[i]
        }' result.csv > result.tmp && mv result.tmp result.csv
    fi
    return 0
  fi
  # 按速度从高到低排序（表头保持在第一行）
  { head -n1 result.csv; tail -n +2 result.csv | sort -t, -k6,6gr -s; } > result.tmp && mv result.tmp result.csv
  FASTEST=$(sed -n 2p result.csv | cut -d, -f1)
  # 速度容差：在 "速度 ≥ 最快 × (1 - 容差%)" 的 IP 里选延迟最低的，挪到第一行
  if awk -v t="$SPEED_TOLERANCE" 'BEGIN{exit !(t+0>0)}'; then
    awk -F, -v tol="$SPEED_TOLERANCE" '
      NR == 1 { print; next }
      { row[++n] = $0; sp[n] = $6 + 0; la[n] = $5 + 0; lo[n] = $4 + 0 }
      END {
        pick = 1
        for (i = 2; i <= n; i++) if (sp[i] >= sp[1] * (1 - tol / 100) && (lo[i] < lo[pick] || (lo[i] == lo[pick] && la[i] < la[pick]))) pick = i
        print row[pick]; for (i = 1; i <= n; i++) if (i != pick) print row[i]
      }' result.csv > result.tmp && mv result.tmp result.csv
  fi
}

# ---------- 机房代码 ----------
# cfst 只在下载测速时记下机房（结果第 7 列「地区码」），按上传测速或只看延迟时这一列是 N/A。
# 这里对缺机房的 IP 发一个 HEAD 请求，从响应头读：Cloudflare 的 cf-ray（…-LAX），CloudFront 的 x-amz-cf-pop（HKG62-C1）。
# 结果缓存在 colo.cache（6 小时）：任播 IP 的机房很少变，巡检时基本不用再发请求。
COLO_TTL=21600
colo_target() {   # 输出 "host port"：用测速地址的域名；没有就用 speed.cloudflare.com（只对 Cloudflare 有效）
  local u="" rest hostport host port
  if [[ "$RANK_BY" == upload && -n "$UPLOAD_URL" ]]; then u=$UPLOAD_URL
  else u=$(grep -oE -- '-url [^ ]+' <<<" $CFST_ARGS " | cut -d' ' -f2 || true); fi
  [[ -n "$u" ]] || { [[ "$CFST_CDN" == cloudflare ]] && u="https://speed.cloudflare.com/" || return 1; }
  rest=${u#*://}; hostport=${rest%%/*}; host=${hostport%%:*}; port=${hostport#*:}
  [[ "$port" == "$hostport" ]] && { [[ "$u" == http://* ]] && port=80 || port=443; }
  echo "$host $port $([[ "$u" == http://* ]] && echo http || echo https)"
}
colo_cached() { awk -F, -v ip="$1" -v now="$(date +%s)" -v ttl="$COLO_TTL" '$1 == ip && now - $3 < ttl { c = $2 } END { if (c != "") print c }' colo.cache 2>/dev/null || true; }
colo_lookup() {   # colo_lookup IP host port scheme → 机房代码（失败输出空）
  local ip=$1 addr hdr c
  [[ "$ip" == *:* ]] && addr="[$ip]" || addr="$ip"
  hdr=$(curl -sS -I --noproxy '*' --connect-timeout 3 -m 5 --resolve "$2:$3:$addr" "$4://$2/" 2>/dev/null | tr -d '\r') || true
  c=$(sed -nE 's/^[Cc][Ff]-[Rr][Aa][Yy]: *[0-9a-f]+-([A-Z]{3}).*/\1/p; s/^[Xx]-[Aa][Mm][Zz]-[Cc][Ff]-[Pp][Oo][Pp]: *([A-Z]{3}).*/\1/p' <<<"$hdr" | head -n1)
  echo "$c"
}
fill_colo() {
  [[ -s result.csv ]] || return 0
  local t host port scheme ip cc n=0 miss
  touch colo.cache
  # 结果里已有机房的（下载测速）直接记进缓存
  awk -F, -v OFS=, -v now="$(date +%s)" 'NR > 1 { c = $7; sub(/\r$/, "", c); if (c != "" && c != "N/A") print $1, c, now }' result.csv >> colo.cache
  miss=$(awk -F, 'NR > 1 { c = $7; sub(/\r$/, "", c); if (c == "" || c == "N/A") print $1 }' result.csv | awk 'NR <= 20')
  [[ -n "$OLD_IP" ]] && miss+=$'\n'"$OLD_IP"
  if [[ -n "$miss" ]] && t=$(colo_target); then
    read -r host port scheme <<<"$t"
    while IFS= read -r ip; do
      [[ -n "$ip" && -z "$(colo_cached "$ip")" ]] || continue
      cc=$(colo_lookup "$ip" "$host" "$port" "$scheme")
      [[ -n "$cc" ]] && { echo "$ip,$cc,$(date +%s)" >> colo.cache; n=$((n + 1)); }
    done <<<"$miss"
  fi
  # 写回结果第 7 列（简报、面板、日志都从这里读）
  awk -F, -v OFS=, -v now="$(date +%s)" -v ttl="$COLO_TTL" '
    FILENAME == ARGV[1] { if (now - $3 < ttl) m[$1] = $2; next }
    FNR == 1 { print; next }
    { c = $7; sub(/\r$/, "", c); if ((c == "" || c == "N/A") && ($1 in m)) $7 = m[$1]; print }' colo.cache result.csv > result.tmp && mv result.tmp result.csv
  # 缓存只留每个 IP 最新的一条，最多 2000 条
  tac colo.cache | awk -F, '!s[$1]++ && ++n <= 2000' | tac > colo.tmp && mv colo.tmp colo.cache
  (( n )) && echo "  机房：查到 $n 个 IP 的机房代码"
  return 0
}

print_results() {
  if [[ "$RANK_BY" == mixed ]]; then echo "结果（IP / 延迟ms / 丢包 / 下载MB/s / 上传MB/s / 短板分）："
  else echo "结果（IP / 延迟ms / 丢包${METRIC:+ / ${METRIC}MB/s}）："; fi
  touch origin.map
  awk -F, -v s="$LATENCY_SPLIT" -v m="$METRIC" -v rk="$RANK_BY" -v cur="$OLD_IP" '
    FILENAME == ARGV[1] { lab[$1] = $2; next }
    FNR > 1 && FNR <= 13 {
    g = (s+0>0) ? (($5+0 < s+0) ? "  <" s "ms" : "  ≥" s "ms") : ""
    c = ($1 == cur) ? "  ← 当前" : ""
    l = "  " (($1 in lab) ? lab[$1] : "官方")
    n = ($8 != "") ? "  n=" $8 : ""
    if (rk == "mixed") printf "  %-16s %8s %6s %8s %8s %6s%s%s%s%s\n", $1, $5, $4, $6, $9, $10, g, l, n, c
    else if (m != "") printf "  %-16s %8s %6s %8s%s%s%s%s\n", $1, $5, $4, $6, g, l, n, c
    else         printf "  %-16s %8s %6s%s%s%s%s\n", $1, $5, $4, g, l, n, c }' origin.map result.csv
}

# 读一行结果到 IP / LAT / LOSS / SPEED / DL / UL / SCORE / GROUP。
# SPEED 是排名用的速度：download = 下载，upload = 上传，mixed = 上下行里较小的那个（短板）
load_row() {
  local c8
  IFS=, read -r IP _ _ LOSS LAT SPEED _ c8 UL SCORE _ <<<"$1"
  SPEED="${SPEED%$'\r'}"; SPEED="${SPEED:-0}"; UL="${UL%$'\r'}"; SCORE="${SCORE%$'\r'}"; GROUP=$(group_of "$LAT")
  DL=""
  case "$RANK_BY" in
    download) DL=$SPEED; UL="" ;;
    upload)   UL=$SPEED ;;
    mixed)    DL=$SPEED; UL=${UL:-0}; SPEED=$(awk -v a="$DL" -v b="$UL" 'BEGIN{ print (a+0 < b+0) ? a : b }') ;;
    *)        SPEED=""; UL="" ;;
  esac
}

# 选中 IP 的速度，一段文字：「  下载 6.2MB/s」「  下 6.2 / 上 3.1 MB/s」，只看延迟时为空
speed_text() {
  case "$RANK_BY" in
    mixed) echo "  下 ${DL:-0} / 上 ${UL:-0} MB/s" ;;
    latency) ;;
    *) echo "  ${METRIC} ${SPEED}MB/s" ;;
  esac
}

# 本轮官方扫描最佳 vs 种子最佳，写进日志、简报和 history.csv（stats 命令用它来汇总）
record_compare() {
  local oi ov si ss sv u val
  read -r oi ov si ss sv < <(awk -F, -v m="$RANK_BY" '
    FILENAME == ARGV[1] { lab[$1] = $2; next }
    FNR > 1 { l = ($1 in lab) ? lab[$1] : "官方"; c = (l ~ /^种子/) ? "s" : "o"
      v = (m == "latency") ? $5 + 0 : (m == "mixed") ? (($6 + 0 < $9 + 0) ? $6 + 0 : $9 + 0) : $6 + 0
      if (m != "latency" && v <= 0) next
      if (!(c in bv) || (m == "latency" ? v < bv[c] : v > bv[c])) { bv[c] = v; bi[c] = $1; bl[c] = l } }
    END { printf "%s %s %s %s %s\n", ("o" in bi) ? bi["o"] : "-", ("o" in bv) ? bv["o"] : "-",
                  ("s" in bi) ? bi["s"] : "-", ("s" in bl) ? bl["s"] : "-", ("s" in bv) ? bv["s"] : "-" }' origin.map result.csv)
  if [[ "$RANK_BY" == latency ]]; then u=ms; val=$LAT; else u=MB/s; val=$SPEED; fi
  [[ "$RANK_BY" == mixed ]] && u="MB/s（短板）"
  if [[ "$si" != - || -n "$SEEDS_DNS$SEEDS_URL" ]]; then
    COMPARE="官方最佳 $([[ $ov != - ]] && echo "$ov $u" || echo 无) · 种子最佳 $([[ $sv != - ]] && echo "$sv $u（${ss#种子:}）" || echo 无)"
    echo "对比: $COMPARE"
  fi
  echo "$(date +%s),$(is_peak && echo 1 || echo 0),$MODE,$RANK_BY,$IP,$SRC,$val,$oi,$ov,$si,$ss,$sv" >> history.csv
  if (( $(wc -l < history.csv) > 6000 )); then tail -n 5000 history.csv > history.tmp && mv history.tmp history.csv; fi
}

# 这个实例正在用的主要参数，一行，写进日志和简报
config_brief() {
  local b args
  case "$RANK_BY" in download) b="按下载" ;; upload) b="按上传 ${UP_SECONDS}s" ;; mixed) b="上下行短板（上传 ${UP_SECONDS}s）" ;; *) b="只看延迟" ;; esac
  split_on && b+=" · 分段 ${LATENCY_SPLIT}ms"
  b+=" · 每段官方 ${PICK_PER_GROUP}"
  [[ -n "$SEEDS_DNS$SEEDS_URL" ]] && b+="+种子 ${SEED_PICK_PER_GROUP}"
  [[ -n "$METRIC" ]] && b+=" · 底线 ${MIN_SPEED}MB/s · 容差 ${SPEED_TOLERANCE}%"
  [[ -z "$METRIC" || "$RANK_BY" == mixed ]] && b+=" · 丢包差 ${LOSS_MARGIN}"
  b+=" · 切换 ${SWITCH_MARGIN}% · 健康 ${HEALTH_RATIO}%"
  awk -v x="$HEALTH_LOSS" 'BEGIN{exit !(x+0 < 1)}' && b+="/丢包≤${HEALTH_LOSS}"
  (( RETEST_PINGS > 0 )) && b+=" · 复测 ${RETEST_PINGS} 次"
  (( TRACK_DAYS > 0 )) && b+=" · 近 ${TRACK_DAYS} 天中位数"
  args=$(sed -E 's#(-url )https?://([^/ ]+)[^ ]*#\1\2/…#' <<<"$CFST_ARGS")
  echo "$b · cfst ${args:-默认}"
}

# 当前 IP 为什么不在测速结果里
missing_reason() {
  if [[ -n "$(row_of "$OLD_IP" latency.csv)" ]]; then echo "当前 IP 满足限制条件，但测速没有结果"
  elif [[ -z "$(row_of "$OLD_IP" latency.all.csv)" ]]; then echo "当前 IP 本轮连不上（TCP 握手全部失败），换掉"
  else echo "当前 IP 本轮$(ip_lat_desc "$OLD_IP")，限制条件：$(limits_desc)，换掉"
  fi
}

# 榜单快照 top.csv：Telegram /pool 列表和按钮切换都从这里读（第一行「# 时间 模式 是否晚高峰 RANK_BY」，
# 之后每行「IP,机房,延迟,丢包,速度,来源,样本数,下载,上传」，最多 10 行；速度是排名用的，mixed 是上下行里较小的）。
# 按钮带着时间，榜单更新后旧按钮会失效
save_top() {
  awk -F, -v OFS=, -v rk="$RANK_BY" 'FILENAME == ARGV[1] { lab[$1] = $2; next }
    FNR > 1 && FNR <= 11 { l = ($1 in lab) ? lab[$1] : "官方"; c = $7; sub(/\r$/, "", c); sp = $6; sub(/\r$/, "", sp); u = $9; sub(/\r$/, "", u)
      d = ""; up = ""
      if (rk == "download") d = sp; else if (rk == "upload") up = sp
      else if (rk == "mixed") { d = sp; up = u; sp = (d + 0 < u + 0) ? d : u }
      print $1, c, $5 + 0, $4 + 0, sp, l, ($8 != "" ? $8 : 1), d, up }' origin.map result.csv > top.tmp
  { echo "# $(date +%s) $MODE $(is_peak && echo 1 || echo 0) $RANK_BY"; cat top.tmp; } > top.csv
  rm -f top.tmp
}

# ---------- 高峰降级状态 ----------
# DEGRADED_AT（state）= 进入降级的时间，0 = 没在降级。降级期间结果不变时不发 Telegram，只在进入、切换和恢复时发
full_gap_ok() { local last; last=$(state_get LAST_FULL); (( $(date +%s) - ${last:-0} >= FULL_MIN_GAP * 60 )); }
degraded_switches() {   # 6 小时内降级切换的次数；带 list 参数时输出这些时间（写回 state 用）
  local cut=$(( $(date +%s) - 21600 )) x out=()
  for x in $(state_get DEG_SWITCHES); do (( x >= cut )) && out+=("$x"); done
  if [[ "${1:-}" == list ]]; then echo "${out[*]}"; else echo "${#out[@]}"; fi
}
degraded_mark() {       # 按本轮的 DEGRADED 更新状态，判断是刚进入降级还是刚恢复
  local since; since=$(state_get DEGRADED_AT); since=${since:-0}
  if [[ -n "$DEGRADED" ]]; then
    if (( since > 0 )); then DEG_REPEAT=1; else state_set "DEGRADED_AT=$(date +%s)"; fi
  elif (( since > 0 )); then
    RECOVERED=$(( ($(date +%s) - since) / 60 )); state_set "DEGRADED_AT=0" "DEG_SWITCHES="
    echo "已恢复：重新有 IP 达标（降级持续 ${RECOVERED} 分钟）"
  fi
}

# ---------- 选 IP 并更新 DNS（pool / full 共用） ----------
select_and_update() {
  local c k cip cs cl closs ks kl kloss best action hold_until
  NOGOOD=""; HOLD=""
  if [[ $(rows result.csv) -lt 1 ]]; then
    [[ " $CFST_ARGS " == *" -sl "* ]] && die "测速没有结果：没有任何 IP 达到 -sl 下载速度下限"
    if [[ "$MODE" == pool ]]; then NOGOOD=1; return; fi
    die "测速没有结果（全部超出延迟/丢包条件？）"
  fi
  print_results
  save_top

  c=$(sed -n 2p result.csv); IFS=, read -r cip _ _ closs cl cs _ _ cu csc _ <<<"$c"; cs=${cs%$'\r'}
  best=$(awk -F, -v ip="$FASTEST" -v rk="$RANK_BY" 'NR>1 && $1==ip { print (rk == "mixed") ? $10 : $6; exit }' result.csv)
  k=""; [[ -n "$OLD_IP" ]] && k=$(row_of "$OLD_IP" result.csv)
  local ku="" ksc=""
  ks=0; kl=0; kloss=1; [[ -n "$k" ]] && IFS=, read -r _ _ _ kloss kl ks _ _ ku ksc _ <<<"$k" && ks=${ks%$'\r'}

  local why_missing=""; [[ -z "$k" && -n "$OLD_IP" ]] && why_missing=$(missing_reason)
  [[ -z "$OLD_IP" ]] && why_missing="还没有解析记录，新建"
  # Telegram 手动指定的 IP：保留期内只要它还能用（测到了、速度不为 0、没有全丢包）就不换走
  hold_until=$(state_get MANUAL_UNTIL); hold_until=${hold_until:-0}
  if [[ -n "$k" && "$(state_get MANUAL_IP)" == "$OLD_IP" ]] && (( $(date +%s) < hold_until )) \
     && awk -v s="$ks" -v u="${ku:-1}" -v l="$kloss" -v m="$METRIC" -v rk="$RANK_BY" 'BEGIN{exit !((m == "" || s+0 > 0) && (rk != "mixed" || u+0 > 0) && l+0 < 1)}'; then
    HOLD=1; action=keep
    WHY="Telegram 手动指定，保留到 $(date -d "@$hold_until" '+%H:%M')（发 /auto 提前恢复自动）"
  else
  # 切换门槛：新 IP 明显更好才换，避免在差不多的 IP 之间来回跳
  read -r action WHY < <(awk -v mode="$RANK_BY" -v same="$([[ "$cip" == "$OLD_IP" ]] && echo 1)" -v miss="$why_missing" \
      -v kin="$([[ -n "$k" ]] && echo 1)" -v cs="$cs" -v cl="$cl" -v ks="$ks" -v kl="$kl" \
      -v closs="${closs:-0}" -v kloss="${kloss:-1}" -v lm="$LOSS_MARGIN" \
      -v cu="${cu:-0}" -v ku="${ku:-0}" -v csc="${csc:-0}" -v ksc="${ksc:-0}" \
      -v best="${best:-0}" -v tol="$SPEED_TOLERANCE" -v m="$SWITCH_MARGIN" -v floor="$MIN_SPEED" 'BEGIN {
    if (same)  { print "keep 当前 IP 就是第一名"; exit }
    if (!kin)  { print "switch " miss; exit }
    if (mode == "mixed") {
      # 上下行都要：先看当前 IP 能不能用，再比丢包，最后比短板分（下载、上传各占本轮最高值的比例，取小的）
      kmin = (ks + 0 < ku + 0) ? ks : ku; cmin = (cs + 0 < cu + 0) ? cs : cu
      if (ks + 0 <= 0 || ku + 0 <= 0) { printf "switch 当前 IP 测速失败（下 %s / 上 %s MB/s）\n", ks, ku; exit }
      if (kloss - closs >= lm - 1e-9) { printf "switch 丢包 %s → %s\n", kloss, closs; exit }
      if (kmin + 0 < floor + 0 && cmin + 0 >= floor + 0) { printf "switch 当前 IP 较慢的方向只有 %s MB/s，低于底线 %s\n", kmin, floor; exit }
      if (csc + 0 >= ksc * (1 + m/100) && ksc + 0 > 0 || ksc + 0 <= 0 && csc + 0 > 0) {
        printf "switch 短板 %.0f%% → %.0f%%（下 %s / 上 %s → 下 %s / 上 %s MB/s）\n", ksc * 100, csc * 100, ks, ku, cs, cu; exit }
      if (tol + 0 > 0 && ksc + 0 >= best * (1 - tol/100) && cl + 0 <= kl * (1 - m/100)) {
        printf "switch 上下行相当（短板 %.0f%% vs %.0f%%），延迟 %s → %s ms\n", ksc * 100, csc * 100, kl, cl; exit }
      printf "keep 第一名短板 %.0f%%，当前 %.0f%%（下 %s / 上 %s MB/s），未达切换门槛 %s%%\n", csc * 100, ksc * 100, ks, ku, m
      exit
    }
    if (mode == "latency") {
      # 只看延迟（上行用）：先比丢包，丢包差不多（相差小于 LOSS_MARGIN）再比延迟
      dl = kloss - closs
      if (dl >= lm - 1e-9) { printf "switch 丢包 %s → %s\n", kloss, closs; exit }
      if (dl <= -lm) { printf "keep 第一名丢包 %s 比当前 %s 多\n", closs, kloss; exit }
      if (cl+0 <= kl * (1 - m/100)) printf "switch 丢包相当，延迟 %s → %s ms，低了 %.0f%%\n", kl, cl, (1 - cl/kl) * 100
      else printf "keep 第一名延迟只低 %.0f%%，未达切换门槛 %s%%\n", (kl > 0 ? (1 - cl/kl) * 100 : 0), m
      exit
    }
    if (ks+0 <= 0)           { print "switch 当前 IP 测速失败"; exit }
    if (ks+0 < floor+0 && cs+0 >= floor+0) { printf "switch 当前 IP 只有 %s MB/s，低于底线 %s\n", ks, floor; exit }
    if (cs+0 >= ks * (1 + m/100)) { printf "switch 速度 %s → %s MB/s，快了 %.0f%%\n", ks, cs, (cs/ks - 1) * 100; exit }
    if (tol+0 > 0 && ks+0 >= best * (1 - tol/100) && cl+0 <= kl * (1 - m/100)) {
      printf "switch 速度相当（%s vs %s MB/s），延迟 %s → %s ms\n", ks, cs, kl, cl; exit }
    if (cs+0 < ks+0) printf "keep 第一名 %s MB/s 比当前 %s MB/s 慢，延迟 %s → %s ms 只低 %.0f%%，未达切换门槛 %s%%\n", cs, ks, kl, cl, (kl > 0 ? (1 - cl/kl) * 100 : 0), m
    else printf "keep 第一名 %s MB/s，比当前 %s MB/s 只快 %.0f%%，未达切换门槛 %s%%\n", cs, ks, (cs/ks - 1) * 100, m
  }')
  fi

  if [[ "$action" == keep ]]; then load_row "${k:-$c}"; else load_row "$c"; fi
  # 高峰降级：没有 IP 达到延迟限制（ping_list 已降级）或选中的也低于 MIN_SPEED。不算失败：上面已经按「比当前好出门槛才换」决定了，
  # 这里只限制降级时的切换次数，免得在一堆差不多差的 IP 之间来回跳
  DEGRADED=""
  if [[ -z "$HOLD" ]]; then
    if [[ -n "$LAT_RELAXED" ]] || { [[ -n "$METRIC" ]] && awk -v s="$SPEED" -v m="$MIN_SPEED" 'BEGIN{exit !(s+0 > 0 && s+0 < m+0)}'; }; then
      DEGRADED=1
    fi
  fi
  if [[ -n "$DEGRADED" && "$MODE" == pool ]] && full_gap_ok; then
    NOGOOD=1; return                                    # 先补一次全量扫描，也许能找到达标的
  fi
  if [[ -n "$DEGRADED" && "$action" == switch && -n "$k" ]] \
     && awk -v s="$ks" -v u="${ku:-1}" -v l="$kloss" -v f="$FLOOR_LOSS" -v m="$METRIC" -v rk="$RANK_BY" \
          'BEGIN{exit !((m == "" || s+0 > 0) && (rk != "mixed" || u+0 > 0) && l+0 <= f+0)}'; then
    local recent; recent=$(degraded_switches)
    if (( recent >= DEGRADED_SWITCH_MAX )); then
      action=keep; load_row "$k"
      WHY="6 小时内已降级切换 ${recent} 次（上限 DEGRADED_SWITCH_MAX=${DEGRADED_SWITCH_MAX}），先保持当前 IP；本来会换：${WHY}"
    fi
  fi
  [[ -n "$FASTEST" && "$IP" != "$FASTEST" && "$action" == switch ]] \
    && echo "（速度在最快的 ${SPEED_TOLERANCE}% 以内，选了丢包更少、延迟更低的这个；最快的是 ${FASTEST}）"
  SRC=$(label_of "$IP")
  echo "选中: $IP  延迟 ${LAT}ms${GROUP:+（$GROUP）}  丢包 $LOSS$(speed_text)  来源 $SRC"
  echo "说明: $WHY"
  record_compare

  # 兜底：选中的 IP 速度为 0 时不动现有解析（测速地址坏了；手动指定保留中的不受限制）。低于 MIN_SPEED 是高峰降级，见上面
  if [[ -n "$METRIC" && -z "$HOLD" ]] && awk -v s="$SPEED" 'BEGIN{exit !(s+0<=0)}'; then
    [[ ( "$RANK_BY" == upload || "$RANK_BY" == mixed ) && "$UP_OK" -eq 0 ]] \
      && die "上传测速全部失败：${UP_ERR:-未知原因}（检查 UPLOAD_URL，或改成自建的上传地址），保留现有解析"
    die "${METRIC}速度全部为 0（测速地址可能不可用），保留现有解析"
  fi
  if [[ -n "$DEGRADED" ]]; then
    local lim; if [[ -n "$LAT_RELAXED" ]]; then lim=$(limits_desc); else lim="${METRIC} ${MIN_SPEED} MB/s"; fi
    if [[ "$action" == keep ]]; then WHY="高峰普遍变差，没有 IP 达到 ${lim}，当前仍是最好的之一（${WHY}）"
    else WHY="高峰普遍变差，没有 IP 达到 ${lim}，换到比当前好的（${WHY}）"; fi
    echo "降级: $WHY"
  fi
  [[ -z "$HOLD" ]] && degraded_mark

  state_set "BASE_IP=$IP" "BASE_SPEED=$SPEED" "BASE_LAT=$LAT" "BASE_DL=$DL" "BASE_UL=$UL"
  if [[ "$IP" == "$OLD_IP" ]]; then
    KIND=unchanged
    echo "解析保持 $IP，无需更新"
    return
  fi
  BODY=$(jq -nc --arg t "$TYPE" --arg n "$CF_RECORD_NAME" --arg c "$IP" --argjson ttl "$CF_TTL" \
    '{type:$t, name:$n, content:$c, ttl:$ttl, proxied:false}')
  if [[ -n "$REC_ID" ]]; then cf PATCH "$API/$REC_ID" "$BODY"; else cf POST "$API" "$BODY"; fi
  KIND=updated
  [[ -n "$DEGRADED" ]] && state_set "DEG_SWITCHES=$(degraded_switches list) $(date +%s)"
  echo "已更新 $CF_RECORD_NAME ($TYPE): ${OLD_IP:-<新建>} -> $IP"
}

# ---------- 三级流程 ----------
# 巡检：只测当前 IP。健康就结束，变差了升级为复测榜单
do_check() {
  local k base_ip base_sp base_lat need
  [[ -s pool.csv ]] || { echo "还没有榜单"; NEXT=full; return; }
  [[ -n "$OLD_IP" ]] || { echo "当前没有解析记录"; NEXT=pool; return; }
  echo "巡检当前 IP: $OLD_IP"
  echo "$OLD_IP" > check.txt
  (( RETEST_PINGS > 0 )) && PING_T=$RETEST_PINGS
  ping_list check.txt
  if [[ $(rows latency.csv) -lt 1 ]]; then
    echo "当前 IP 本轮$(ip_lat_desc "$OLD_IP")，限制条件：$(limits_desc)"; NEXT=pool; return
  fi
  base_ip=$(state_get BASE_IP); base_sp=$(state_get BASE_SPEED); base_lat=$(state_get BASE_LAT)
  if [[ "$base_ip" != "$OLD_IP" ]]; then base_sp=""; base_lat=""; fi   # 基准不是这个 IP 的，作废
  need=$(awk -v b="${base_sp:-0}" -v r="$HEALTH_RATIO" -v f="$MIN_SPEED" \
           'BEGIN{ n = b * r / 100; if (n < f+0) n = f+0; printf "%.2f", n }')
  RECHECK_BELOW=$need                                   # 低于健康线时先再测一次，一次抖动不触发复测榜单
  tail -n +2 latency.csv > candidates.csv
  speed_test
  k=$(row_of "$OLD_IP" result.csv)
  [[ -n "$k" ]] || { echo "当前 IP 测速没有结果"; NEXT=pool; return; }
  load_row "$k"; SRC=$(label_of "$IP")

  # 丢包：上行最怕丢包，丢包率超过 HEALTH_LOSS 直接算变差
  if awk -v l="$LOSS" -v h="$HEALTH_LOSS" 'BEGIN{exit !(h+0 < 1 && l+0 > h+0)}'; then
    echo "变差：丢包率 ${LOSS}，超过 HEALTH_LOSS=${HEALTH_LOSS}"; NEXT=pool; return
  fi

  if [[ -z "$METRIC" ]]; then
    # 只看延迟：延迟没有比基准高出太多就算健康
    if [[ -z "$base_lat" ]] || awk -v l="$LAT" -v b="$base_lat" -v r="$HEALTH_RATIO" 'BEGIN{exit !(l+0 <= b*100/r)}'; then
      WHY="延迟 ${LAT} ms${base_lat:+（基准 ${base_lat} ms）}"
      [[ -n "$base_lat" ]] || state_set "BASE_IP=$IP" "BASE_LAT=$LAT"
      KIND=healthy; echo "健康：$WHY"; degraded_mark; return
    fi
    echo "变差：延迟 ${LAT} ms，基准 ${base_lat} ms"; NEXT=pool; return
  fi

  if [[ "$RANK_BY" == mixed ]]; then
    # 上下行各自对比自己的基准：任何一个方向掉到 max(基准 × HEALTH_RATIO, MIN_SPEED) 以下就算变差
    local bd bu nd nu
    bd=$(state_get BASE_DL); bu=$(state_get BASE_UL); [[ "$base_ip" == "$OLD_IP" ]] || { bd=""; bu=""; }
    nd=$(awk -v b="${bd:-0}" -v r="$HEALTH_RATIO" -v f="$MIN_SPEED" 'BEGIN{ n = b * r / 100; if (n < f+0) n = f+0; printf "%.2f", n }')
    nu=$(awk -v b="${bu:-0}" -v r="$HEALTH_RATIO" -v f="$MIN_SPEED" 'BEGIN{ n = b * r / 100; if (n < f+0) n = f+0; printf "%.2f", n }')
    if awk -v d="$DL" -v u="$UL" -v a="$nd" -v b="$nu" 'BEGIN{exit !(d+0 > 0 && u+0 > 0 && d+0 >= a+0 && u+0 >= b+0)}'; then
      WHY="下载 ${DL} / 上传 ${UL} MB/s${bd:+，基准 ${bd} / ${bu}}，健康线 ${nd} / ${nu}"
      [[ -n "$bd" ]] || state_set "BASE_IP=$IP" "BASE_SPEED=$SPEED" "BASE_LAT=$LAT" "BASE_DL=$DL" "BASE_UL=$UL"
      KIND=healthy; echo "健康：$WHY"; degraded_mark; return
    fi
    echo "变差：下载 ${DL} / 上传 ${UL} MB/s，健康线 ${nd} / ${nu}${bd:+（基准 ${bd} / ${bu} 的 ${HEALTH_RATIO}%）}"
    NEXT=pool; return
  fi

  if awk -v s="$SPEED" -v n="$need" 'BEGIN{exit !(s+0 > 0 && s+0 >= n+0)}'; then
    WHY="${METRIC} ${SPEED} MB/s${base_sp:+，基准 ${base_sp} MB/s}，健康线 ${need} MB/s"
    [[ -n "$base_sp" ]] || state_set "BASE_IP=$IP" "BASE_SPEED=$SPEED" "BASE_LAT=$LAT"
    KIND=healthy; echo "健康：$WHY"; degraded_mark; return
  fi
  echo "变差：${METRIC} ${SPEED} MB/s，健康线 ${need} MB/s${base_sp:+（基准 ${base_sp} 的 ${HEALTH_RATIO}%）}"
  NEXT=pool
}

# 复测时这轮暂时连不上、超出限制的旧榜单成员留在榜单里（下次复测再给机会），只有全量扫描才重建榜单。
# 否则晚高峰丢包一阵，榜单就会越复测越少。通过了延迟筛选但没挤进前几名的照常淘汰，榜单不会无限变大
keep_pool_members() {
  local n
  awk -F, 'FILENAME == ARGV[1] { s[$1] = 1; next } FILENAME == ARGV[2] { p[$1] = 1; next }
    FNR > 1 && !($1 in s) && !($1 in p) { print }' latency.csv pool.csv pool.old > pool.keep
  n=$(wc -l < pool.keep); cat pool.keep >> pool.csv
  awk -F, 'FILENAME == ARGV[1] { s[$1] = 1; next } !($1 in s)' origin.map origin.old > origin.keep
  cat origin.keep >> origin.map
  rm -f pool.old origin.old pool.keep origin.keep
  rm -f pool.old origin.old
  (( n )) && echo "  榜单里 $n 个 IP 这轮没通过延迟筛选，暂时保留（全量扫描时重建榜单）"
  return 0
}

# 复测榜单：重测上次留下的榜单（加上当前 IP 和本轮的新种子），选最好的
do_pool() {
  [[ -s pool.csv ]] || { echo "还没有榜单"; NEXT=full; return; }
  state_set "LAST_POOL=$(date +%s)"
  collect_seeds
  { tail -n +2 pool.csv | cut -d, -f1; cut -d, -f1 seeds.txt; proven_ips; if [[ -n "$OLD_IP" ]]; then echo "$OLD_IP"; fi; } \
    | awk 'NF && !seen[$0]++' > pool.txt
  (( RETEST_PINGS > 0 )) && PING_T=$RETEST_PINGS
  echo "复测榜单: $(wc -l < pool.txt) 个 IP（榜单 + 种子 + 历史好的 + 当前 IP）${PING_T:+，每个测 ${PING_T} 次延迟}"
  cp pool.csv pool.old; cp origin.map origin.old
  ping_list pool.txt relax
  if [[ $(rows latency.csv) -lt 1 ]]; then
    rm -f pool.old origin.old; echo "榜单里没有能用的 IP（都连不上或丢包超过 FLOOR_LOSS）"; NEXT=full; return
  fi
  if [[ -n "$LAT_RELAXED" ]] && full_gap_ok; then
    rm -f pool.old origin.old; echo "榜单里没有满足限制条件的 IP，补一次全量扫描"; NEXT=full; return
  fi
  pick_candidates "$PICK_PER_GROUP"
  add_current
  finish_candidates
  keep_pool_members
  speed_test
  select_and_update
  if [[ -n "$NOGOOD" ]]; then echo "榜单里没有达标的 IP，补一次全量扫描"; NEXT=full; fi
}

# 把网段展开成 /24（cfst 每个 /24 随机测 1 个 IP）；比 /24 小的网段、单个 IP、IPv6 原样保留
expand_24() {
  awk -F'[./]' '
    NF == 5 && $0 !~ /:/ && $5+0 <= 24 {
      cnt = 2 ^ (24 - $5); base = int((($1 * 256 + $2) * 256 + $3) / cnt) * cnt
      for (i = 0; i < cnt; i++) { b = base + i; printf "%d.%d.%d.0/24\n", int(b / 65536), int(b / 256) % 256, b % 256 }
      next }
    { print }'
}

# 设了 IPLIST_URL 的实例（如 CloudFront）：每天从官方地址更新一次 IP 列表，存到状态目录
prepare_iplist() {
  [[ -n "$IPLIST_URL" ]] || return 0
  local f="$WORK/iplist.txt" raw="" list="" n
  if [[ ! -s "$f" ]] || (( $(date +%s) - $(stat -c %Y "$f") > 86400 )); then
    echo "更新 IP 列表: $IPLIST_URL"
    raw=$(curl "${CURL_BASE[@]}" "$IPLIST_URL" 2>/dev/null) || raw=""
    if [[ -n "$IPLIST_JQ" ]]; then list=$(jq -r "$IPLIST_JQ" <<<"$raw" 2>/dev/null) || list=""; else list=$raw; fi
    list=$(tr -d '\r' <<<"$list" | grep -E '^[0-9a-fA-F:.]+(/[0-9]+)?$') || list=""
    if [[ -n "$list" && -n "$IP_EXCLUDE" ]]; then list=$(grep -vE "$IP_EXCLUDE" <<<"$list") || list=""; fi
    if [[ -n "$list" ]]; then
      n=$(wc -l <<<"$list")
      expand_24 <<<"$list" > "$f.tmp" && mv "$f.tmp" "$f"
      echo "  ${n} 个网段（已排除 IP_EXCLUDE）→ $(wc -l < "$f") 个 /24"
    elif [[ -s "$f" ]]; then
      echo "警告: IP 列表更新失败，沿用上次的列表" >&2
    else
      die "下载 IP 列表失败：$IPLIST_URL"
    fi
  fi
  CFST_IPFILE="$f"
}

# 全量扫描的延迟测速，同一个 CDN 的实例共用：scan.txt（官方网段这一批）的结果存到 $SHARED，
# SHARE_TTL 秒内另一个实例用同样的扫描列表和参数做全量时直接拿来用，不再扫一遍几千个 IP（发包量不随实例数翻倍）。
# extra.txt（种子、这个实例的当前 IP、榜单、历史好的）里扫描结果没有的，每次单独测，合并进 latency.all.csv
SHARE_TTL=1800
shared_scan() {
  local key args=() i now REUSED=""
  for ((i = 0; i < ${#LAT_ARGS[@]}; i++)); do      # 只和延迟测速有关的参数进 key（-url / -dt / -dn / -sl 不影响）
    case "${LAT_ARGS[i]}" in -url|-dt|-dn|-sl) i=$((i + 1)) ;; *) args+=("${LAT_ARGS[i]}") ;; esac
  done
  key=$( { sort -u scan.txt; echo "${args[*]}"; } | cksum | cut -d' ' -f1)
  now=$(date +%s); mkdir -p "$SHARED"
  # 只沿用别的实例做的（自己刚扫过又手动 full，是想要新结果）
  local by=""; [[ -f "$SHARED/scan.key" ]] && read -r _ by < "$SHARED/scan.key"
  if [[ -s "$SHARED/scan.csv" && "$(cut -d' ' -f1 "$SHARED/scan.key" 2>/dev/null)" == "$key" && -n "$by" && "$by" != "$CFST_TARGET" ]] \
     && (( now - $(stat -c %Y "$SHARED/scan.csv") < SHARE_TTL )); then
    cp "$SHARED/scan.csv" latency.all.csv; REUSED=1
    echo "  沿用 $(( (now - $(stat -c %Y "$SHARED/scan.csv")) / 60 )) 分钟前同一 CDN 另一个实例（${by}）的全量扫描结果（$(rows latency.all.csv) 个可连通），不再重扫"
  else
    run_cfst latency.all.csv "${LAT_ARGS[@]}" -f scan.txt -dd
    [[ -s latency.all.csv ]] || : > latency.all.csv
    cp latency.all.csv "$SHARED/scan.csv"; echo "$key $CFST_TARGET" > "$SHARED/scan.key"
  fi
  # 沿用时，extra 里的全部重测（扫描结果是别的实例当时测的）；新扫描时只测扫描里没覆盖的
  if [[ -n "${REUSED:-}" ]]; then cp extra.txt extra.need
    awk -F, 'FILENAME == ARGV[1] { s[$1] = 1; next } FNR == 1 || !($1 in s)' extra.txt latency.all.csv > latency.tmp && mv latency.tmp latency.all.csv
  else awk -F, 'FILENAME == ARGV[1] { if (FNR > 1) s[$1] = 1; next } !($1 in s)' latency.all.csv extra.txt > extra.need; fi
  if [[ -s extra.need ]]; then
    run_cfst extra.csv "${LAT_ARGS[@]}" -f extra.need -dd
    if [[ -s extra.csv ]]; then
      if [[ -s latency.all.csv ]]; then tail -n +2 extra.csv >> latency.all.csv; else cp extra.csv latency.all.csv; fi
    fi
  fi
  if [[ -s latency.all.csv ]]; then   # 合并后重新按丢包、延迟排序
    { head -n1 latency.all.csv; tail -n +2 latency.all.csv | sort -t, -k4,4g -k5,5g; } > latency.tmp && mv latency.tmp latency.all.csv
  fi
  rm -f extra.need extra.csv
}

# 全量扫描：官方网段（可抽样）+ 种子 + 上一轮榜单，测延迟，重建榜单，再测速选最好的
do_full() {
  local total
  state_set "LAST_FULL=$(date +%s)"
  prepare_iplist
  [[ -s "$CFST_IPFILE" ]] || die "IP 列表不存在或为空：$CFST_IPFILE"
  expand_24 < "$CFST_IPFILE" > all24.txt
  total=$(wc -l < all24.txt)
  # IP_SAMPLE：网段太多时分批轮换，每天测下一批，几天覆盖全部；上一轮榜单、历史好的 IP 和种子总会一起测，好的不会丢
  if (( IP_SAMPLE > 0 && total > IP_SAMPLE )); then
    local batches idx
    batches=$(( (total + IP_SAMPLE - 1) / IP_SAMPLE )); idx=$(( $(date +%s) / 86400 % batches ))
    # 用 awk 切片、读完全部输入：tail | head 里 head 提前退出会让上游收到 SIGPIPE，pipefail 下整个脚本跟着退出
    sort -t. -k1,1n -k2,2n -k3,3n all24.txt | awk -v a=$((idx * IP_SAMPLE)) -v n="$IP_SAMPLE" 'NR > a && NR <= a + n' > scan.txt
    echo "官方网段：${total} 个 /24 分 ${batches} 批轮换（IP_SAMPLE=${IP_SAMPLE}），今天第 $((idx + 1)) 批 $(wc -l < scan.txt) 个，${batches} 天覆盖一遍"
  else
    cp all24.txt scan.txt
    echo "官方网段：${total} 个 /24"
  fi
  rm -f all24.txt
  collect_seeds
  # 种子（解析结果随时在变）和这个实例自己的：当前 IP（一定参加，好跟新候选比较）、上一轮榜单、历史表现好的
  { cut -d, -f1 seeds.txt
    if [[ -n "$OLD_IP" ]]; then echo "$OLD_IP"; fi
    if [[ -s pool.csv ]]; then tail -n +2 pool.csv | cut -d, -f1; fi
    proven_ips; } | awk 'NF && !s[$0]++' > extra.txt
  echo "延迟测速（全量）: cfst $CFST_ARGS -dd"
  shared_scan
  lat_filter "$(sort -u scan.txt extra.txt | wc -l)" relax
  rm -f extra.txt
  [[ $(rows latency.csv) -ge 1 ]] || die "延迟测速：扫描的 $(wc -l < scan.txt) 个 IP 全部连不上（TCP 端口 ${TP}），检查本机网络或 sing-box 的 exclude_uid"
  pick_candidates "$PICK_PER_GROUP"
  add_current
  finish_candidates
  reping_candidates
  speed_test
  select_and_update
}

# 手动切换（Telegram 按钮 / 命令调用）：切到 top.csv 里第 USE_RANK 名，保留 MANUAL_HOLD 分钟
do_use() {
  local stamp line ip cc lat loss sp src n
  [[ -s top.csv ]] || die "还没有榜单，等下一次复测或全量扫描"
  stamp=$(head -n1 top.csv | awk '{ print $2 }')
  [[ -z "${USE_STAMP:-}" || "$USE_STAMP" == "$stamp" ]] || die "榜单已经更新过，按钮失效了，请重新发 /pool 再选"
  [[ "${USE_RANK:-}" =~ ^[1-9][0-9]*$ ]] || die "没有指定第几名"
  line=$(sed -n "$((USE_RANK + 1))p" top.csv)
  [[ -n "$line" ]] || die "榜单里没有第 ${USE_RANK} 名"
  local d u
  IFS=, read -r ip cc lat loss sp src n d u <<<"$line"
  IP=$ip; LAT=$lat; LOSS=$loss; SPEED=${sp:-0}; GROUP=$(group_of "$lat"); SRC=$src; DL=$d; UL=$u
  [[ "$RANK_BY" == latency ]] && SPEED=""
  local hold_end=$(( $(date +%s) + MANUAL_HOLD * 60 ))
  WHY="Telegram 手动切到榜单第 ${USE_RANK} 名，保留到 $(date -d "@$hold_end" '+%H:%M')（发 /auto 提前恢复自动）"
  echo "手动切换: 第 ${USE_RANK} 名 $IP（$cc）"
  state_set "MANUAL_IP=$IP" "MANUAL_UNTIL=$hold_end" "BASE_IP=$IP" "BASE_SPEED=$SPEED" "BASE_LAT=$LAT" "BASE_DL=$DL" "BASE_UL=$UL"
  if [[ "$IP" == "$OLD_IP" ]]; then KIND=unchanged; echo "已经是这个 IP，只设置了保留时间"; return; fi
  BODY=$(jq -nc --arg t "$TYPE" --arg n "$CF_RECORD_NAME" --arg c "$IP" --argjson ttl "$CF_TTL" \
    '{type:$t, name:$n, content:$c, ttl:$ttl, proxied:false}')
  if [[ -n "$REC_ID" ]]; then cf PATCH "$API/$REC_ID" "$BODY"; else cf POST "$API" "$BODY"; fi
  KIND=updated
  echo "已更新 $CF_RECORD_NAME ($TYPE): ${OLD_IP:-<新建>} -> $IP"
}

# ---------- 主流程 ----------
mkdir -p "$WORK"; cd "$WORK"; touch origin.map
track_init
read -ra ARGS <<<"$CFST_ARGS"
# 拆出延迟限制条件：cfst 延迟测速时不带它们，由脚本自己筛（见 ping_list）
TL=9999; TLL=0; TLR=1; TP=443; LAT_ARGS=()
for ((i = 0; i < ${#ARGS[@]}; i++)); do
  case "${ARGS[i]}" in
    -tl)  TL=${ARGS[i+1]:-9999}; i=$((i + 1)) ;;
    -tll) TLL=${ARGS[i+1]:-0}; i=$((i + 1)) ;;
    -tlr) TLR=${ARGS[i+1]:-1}; i=$((i + 1)) ;;
    -tp)  TP=${ARGS[i+1]:-443}; LAT_ARGS+=("${ARGS[i]}" "${ARGS[i+1]}"); i=$((i + 1)) ;;
    *)    LAT_ARGS+=("${ARGS[i]}") ;;
  esac
done
[[ -n "$IPLIST_URL" && -s iplist.txt ]] && CFST_IPFILE="$WORK/iplist.txt"

# 非 Cloudflare 实例的必填项检查（cfst 默认的下载测速地址在 Cloudflare 上，换 CDN 必须自己给）
P=$(target_prefix "$CFST_TARGET"); [[ "$CFST_TARGET" == cloudflare ]] && P=""
if [[ "$CFST_CDN" != cloudflare ]]; then
  [[ -n "$IPLIST_URL" || -n "$CFST_IPFILE" ]] || die "[$TARGET_LABEL] 没有 IP 来源：请设置 ${P}_IPLIST_URL 或 ${P}_IPFILE"
  if [[ ( "$RANK_BY" == download || "$RANK_BY" == mixed ) && " $CFST_ARGS " != *" -url "* ]]; then
    die "[$TARGET_LABEL] 下载测速需要在 ${P}_CFST_ARGS 里用 -url 指定一个该 CDN 上的测速文件"
  fi
fi
if [[ ( "$RANK_BY" == upload || "$RANK_BY" == mixed ) && -z "$UPLOAD_URL" ]]; then
  die "[$TARGET_LABEL] 上传测速需要设置 ${P:+${P}_}UPLOAD_URL（该 CDN 上一个接受 POST 的地址）"
fi

if [[ "$MODE" == release ]]; then
  state_set "MANUAL_UNTIL=0"; echo "[$TARGET_LABEL] 已取消手动指定，恢复自动"; KIND=skip; exit 0
fi
if [[ "$MODE" == auto ]]; then
  if full_due; then MODE=full; state_set "LAST_FULL=$(date +%s)"   # 先记下，后面查 API 失败也算尝试过
  elif pool_due; then MODE=pool
  elif check_due; then MODE=check
  else KIND=skip; exit 0                                 # 还没到时间，安静退出
  fi
fi
echo "########## ${TARGET_LABEL} ##########  cfst-ddns ${VERSION}"
echo "参数: $(config_brief)"
if is_peak; then echo "$(date '+%m-%d %H:%M') 晚高峰（${PEAK_HOURS}），每 ${PEAK_EVERY} 分钟巡检"
else echo "$(date '+%m-%d %H:%M') 非高峰，每 ${OFFPEAK_EVERY} 分钟巡检"; fi
[[ "$MODE" == use ]] || state_set "LAST_CHECK=$(date +%s)"

# 先读当前解析：巡检要测它，复测和全量要拿它做比较
if grep -q ':' "$CFST_IPFILE" 2>/dev/null; then TYPE=AAAA; else TYPE=A; fi
cf GET "${API}?type=${TYPE}&name=${CF_RECORD_NAME}"
REC_ID=$(jq -r '.result[0].id // empty' <<<"$RESP")
OLD_IP=$(jq -r '.result[0].content // empty' <<<"$RESP")
if (( $(jq '.result | length' <<<"$RESP") > 1 )); then
  echo "警告: $CF_RECORD_NAME 有 $(jq '.result | length' <<<"$RESP") 条 $TYPE 记录，只会更新第一条；其余的请到 Cloudflare 控制台删掉" >&2
fi
echo "当前解析: $CF_RECORD_NAME ($TYPE) = ${OLD_IP:-<无>}${API_PROXY:+（API 经代理 $API_PROXY）}"

rm -f result.csv latency.csv latency.all.csv candidates.csv candidates.txt
if [[ "$MODE" == use ]]; then
  PATH_DESC="手动切换（Telegram）"; do_use; t=$SECONDS; exit 0
fi
while :; do
  PATH_DESC+="${PATH_DESC:+ → }$(mode_name "$MODE")"
  echo "===== $(mode_name "$MODE") ====="
  NEXT=""
  case "$MODE" in
    check) do_check ;;
    pool)  do_pool ;;
    full)  do_full ;;
  esac
  [[ -n "$NEXT" ]] || break
  if [[ "$NEXT" == full && "$MODE" == pool ]] && ! full_gap_ok; then
    die "榜单里没有能用的 IP，且 ${FULL_MIN_GAP} 分钟内刚做过全量扫描，本轮不再补扫，保留现有解析"
  fi
  MODE=$NEXT
done
t=$SECONDS
echo "完成，用时 ${t}s"
