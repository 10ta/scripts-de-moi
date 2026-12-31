#!/usr/bin/env bash
# 晚高峰断线排查（只读：不测速、不改 DNS、不写任何文件）。在跑 cfst-ddns 的那台机器上运行：
#   bash cfst-ddns/tools/peak-report.sh [天数，默认 5]
# 输出两段：
#   ① 各机房在晚高峰 / 非高峰的测量汇总（来自 track.csv：每次测过的每个 IP）
#   ② cfst-ddns 晚高峰的事件：每天的健康 / 变差 / 降级 / 切换 / 失败次数，以及除「健康」外的每一条
# sing-box 的错误（集体断线、xmux 熔断 / 剔除、按出站 × 类型）看 netwatch.py report
# 晚高峰和 cfst-ddns 一样按 /etc/cfst-ddns.env 的 TIMEZONE 算（journal 按这个时区显示，不用系统时区）
set -uo pipefail
shopt -s nullglob
DAYS=${1:-5}
SD=${STATE_DIRECTORY:-/var/lib/cfst-ddns}
IFS="|" read -r PEAK TZONE < <( (set -a; . /etc/cfst-ddns.env >/dev/null 2>&1; echo "${PEAK_HOURS-19-24}|${TIMEZONE:-Asia/Taipei}") )
[[ "$PEAK" == *-* ]] || PEAK=19-24
TZONE=${TZONE:-Asia/Taipei}
PS=$((10#${PEAK%-*})); PE=$((10#${PEAK#*-}))
SINCE=$(( $(date +%s) - DAYS * 86400 ))
# 小时 h 是否在晚高峰（和 cfst-ddns.sh 的 is_peak 同一规则，跨午夜也认）
INPEAK='function inpeak(h) { h += 0; return (ps < pe) ? (h >= ps && h < pe) : (h >= ps || h < pe) }'
# 从一行里取出「日期 时间」（journal 的 short-iso：2026-12-10T21:30:05）
TSOF='function tsof(l) { if (match(l, /20[0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]/)) return substr(l, RSTART, RLENGTH); return "" }'
jctl() { TZ="$TZONE" journalctl --since "-${DAYS}d" -o short-iso --no-pager "$@"; }

echo "========== 最近 ${DAYS} 天，晚高峰 ${PEAK} 点（${TZONE}）=========="
echo
echo "① 各机房测量汇总（ms / loss 取中位数 / 平均；坏样本 = 丢包 > 0.1 的次数占比）"
colos=("$SD"/*/colo.cache)
for t in "$SD"/.shared/*/track.csv; do
  echo "--- $(basename "$(dirname "$t")")"
  printf '%-6s %-5s %6s %6s %6s %6s %7s %7s\n' 时段 机房 样本 ms loss 坏样本 下载 上传
  awk -F, -v since="$SINCE" '
    function med(s,   a, n, i, j, x) {
      n = split(s, a, " "); if (!n) return "-"
      for (i = 2; i <= n; i++) { x = a[i] + 0; for (j = i - 1; j >= 1 && a[j] + 0 > x; j--) a[j + 1] = a[j]; a[j + 1] = x }
      return sprintf("%.1f", (n % 2) ? a[(n + 1) / 2] : (a[n / 2] + a[n / 2 + 1]) / 2) }
    FILENAME ~ /colo\.cache$/ { c[$1] = $2; next }
    $1 + 0 >= since + 0 {
      k = (($2 == 1) ? "高峰" : "非高峰") SUBSEP (($3 in c) ? c[$3] : "?")
      n[k]++; L[k] = L[k] " " $4; S[k] += $5; if ($5 + 0 > 0.1) bad[k]++
      if ($6 != "") D[k] = D[k] " " $6; if ($7 != "") U[k] = U[k] " " $7 }
    END { for (k in n) { split(k, p, SUBSEP)
            printf "%-6s %-5s %6d %6s %6.2f %5.0f%% %7s %7s\n", p[1], p[2], n[k], med(L[k]), S[k] / n[k], 100 * bad[k] / n[k], med(D[k]), med(U[k]) } }' \
    "${colos[@]}" "$t" | sort -k1,1 -k3,3nr
done
[[ -n "$(echo "$SD"/.shared/*/track.csv)" ]] || echo "（没有 track.csv：TRACK_DAYS=0，或还没测过）"

echo
echo "② cfst-ddns 晚高峰事件"
raw=$(jctl -t cfst-ddns 2>&1); n=$(grep -c . <<<"$raw")
echo "（journal 里读到 ${n} 行；第一行：$(head -n1 <<<"$raw" | cut -c1-80)）"
ev=$(awk -v ps="$PS" -v pe="$PE" "$INPEAK $TSOF"'
  { ts = tsof($0); if (ts == "" || !inpeak(substr(ts, 12, 2))) next
    d = substr(ts, 6, 5); tm = substr(ts, 12, 5); msg = $0; sub(/^[^ ]+ [^ ]+ [^ ]+: /, "", msg) }
  msg ~ /^##########/ { lab = msg; sub(/^#+ */, "", lab); sub(/ *#.*/, "", lab); next }
  { e = "" }
  msg ~ /^健康：/ { e = 1 } msg ~ /^变差：丢包/ { e = 2 } msg ~ /^变差：/ && e == "" { e = 3 }
  msg ~ /^降级:/ { e = 4 } msg ~ /^已更新 / { e = 5 } msg ~ /^已恢复/ { e = 6 } msg ~ /^失败: / { e = 7 }
  e == "" { next }
  { cnt[d, e]++; days[d] = 1
    if (e != 1) { gsub(/[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/, "*", msg); print "L\t" d " " tm " [" lab "] " substr(msg, 1, 90) } }
  END { for (d in days) { printf "T\t%-6s", d; for (i = 1; i <= 7; i++) printf " %8d", cnt[d, i]; print "" } }' <<<"$raw")
printf '%-6s %8s %8s %8s %8s %8s %8s %8s\n' 日期 健康 变差丢包 变差 降级 切换 恢复 失败
grep '^T' <<<"$ev" | cut -f2- | sort
echo
grep '^L' <<<"$ev" | cut -f2- | tail -n 60
