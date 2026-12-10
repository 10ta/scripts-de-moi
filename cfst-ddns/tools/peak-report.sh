#!/usr/bin/env bash
# 晚高峰断线排查（只读：不测速、不改 DNS、不写任何文件）。在跑 cfst-ddns 和 sing-box 的那台机器上运行：
#   bash cfst-ddns/tools/peak-report.sh [天数，默认 5] [sing-box 的 systemd 单元名或日志文件，默认 sing-box]
# 输出三段：
#   ① 各机房在晚高峰 / 非高峰的测量汇总（来自 track.csv：每次测过的每个 IP）
#   ② cfst-ddns 晚高峰的事件：每天的健康 / 变差 / 降级 / 切换 / 失败次数，以及除「健康」外的每一条
#   ③ sing-box 晚高峰的错误：集体断线（同一秒很多条流一起断 = 复用的底层连接坏了）、xmux 熔断 / 剔除、
#      按出站 × 错误类型汇总、按 10 分钟分桶
# 晚高峰和 cfst-ddns 一样按 /etc/cfst-ddns.env 的 TIMEZONE 算（journal 按这个时区显示，不用系统时区）
set -uo pipefail
shopt -s nullglob
DAYS=${1:-5}; SB_SRC=${2:-sing-box}
SD=${STATE_DIRECTORY:-/var/lib/cfst-ddns}
IFS="|" read -r PEAK TZONE < <( (set -a; . /etc/cfst-ddns.env >/dev/null 2>&1; echo "${PEAK_HOURS-19-24}|${TIMEZONE:-Asia/Taipei}") )
[[ "$PEAK" == *-* ]] || PEAK=19-24
TZONE=${TZONE:-Asia/Taipei}
PS=$((10#${PEAK%-*})); PE=$((10#${PEAK#*-}))
SINCE=$(( $(date +%s) - DAYS * 86400 ))
# 小时 h 是否在晚高峰（和 cfst-ddns.sh 的 is_peak 同一规则，跨午夜也认）
INPEAK='function inpeak(h) { h += 0; return (ps < pe) ? (h >= ps && h < pe) : (h >= ps || h < pe) }'
# 从一行里取出「日期 时间」：journal 的 short-iso（2026-12-10T21:30:05）和 sing-box 自己的（2026-12-10 21:30:05）都认
# sing-box 的连接耗时（[ID 45.27s]、[ID 749ms]、[ID 1m5.2s]）→ 秒
DURS='function durs(x,   t, v) { t = 0; while (match(x, /^[0-9.]+(h|ms|m|s|µs|us|ns)/)) { v = substr(x, 1, RLENGTH); x = substr(x, RLENGTH + 1)
    if (v ~ /ms$/) t += v / 1000; else if (v ~ /h$/) t += v * 3600; else if (v ~ /m$/) t += v * 60; else if (v ~ /s$/ && v !~ /(µ|u|n)s$/) t += v + 0 }
  return t }
function agebk(a) { return (a < 10) ? "<10s" : (a < 30) ? "10-30s" : (a < 60) ? "30-60s" : (a < 120) ? "1-2m" : (a < 300) ? "2-5m" : ">5m" }'
TSOF='function tsof(l) { if (match(l, /20[0-9][0-9]-[0-9][0-9]-[0-9][0-9][T ][0-9][0-9]:[0-9][0-9]:[0-9][0-9]/)) return substr(l, RSTART, RLENGTH); return "" }'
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

echo
if [[ -f "$SB_SRC" ]]; then
  echo "③ sing-box 晚高峰错误（日志文件 ${SB_SRC}）"
  sbin() { case "$SB_SRC" in *.gz) zcat -- "$SB_SRC" ;; *) cat -- "$SB_SRC" ;; esac; }
else
  echo "③ sing-box 晚高峰错误（单元 ${SB_SRC}）"
  sbin() { jctl -u "$SB_SRC" 2>&1; }
fi
# 一条连接的 ID 在 [ID 耗时] 里：从 outbound 那行记下 ID → 出站，报错那行用 ID 找回它走的哪个出站
sb=$(sbin | awk -v ps="$PS" -v pe="$PE" "$INPEAK $TSOF $DURS"'
  { nr++; ts = tsof($0); if (ts == "") next
    if (first == "") first = ts; last = ts
    h = substr(ts, 12, 2); hn = (h + 1) % 24
    if (!inpeak(h) && !inpeak(hn)) next                 # 高峰前一小时也看：连接可能是那时建的
    id = ""; age = -1
    if (match($0, /\[[0-9]+ [^]]+\]/)) { x = substr($0, RSTART + 1, RLENGTH - 2); sp = index(x, " "); id = substr(x, 1, sp - 1); age = durs(substr(x, sp + 1)) }
    if (id != "" && match($0, /outbound\/[a-z0-9_-]+\[[^]]*\]/)) ob[id] = substr($0, RSTART + 9, RLENGTH - 9)
    if (!inpeak(h)) next
    d = substr(ts, 6, 5); b = d " " substr(ts, 12, 4) "0"; sec = substr(ts, 6, 14) }
  /xmux: breaker tripped/ { brk[b]++; nbrk++; next }
  /upload stream ended by server/ { send[sec]++; nsend++; next }
  /xmux: evicted connection/ { c = "?"; if (match($0, /cause=[a-z_]+/)) c = substr($0, RSTART + 6, RLENGTH - 6); ev[c]++; nev++; next }
  / ERROR / {
    k = "其他"
    if ($0 ~ /stream error/) k = ($0 ~ /INTERNAL_ERROR/) ? "H2 流被重置(INTERNAL_ERROR)" : "H2 流错误"
    else if ($0 ~ /reset by peer/) k = "TCP 被重置"
    else if ($0 ~ /i\/o timeout|deadline exceeded|timed out|timeout/) k = "超时"
    else if ($0 ~ /handshake|tls:/) k = "TLS 握手"
    else if ($0 ~ /EOF/) k = "EOF"
    else if ($0 ~ /refused/) k = "拒绝连接"
    else if ($0 ~ /no route|unreachable/) k = "不可达"
    o = (id in ob) ? ob[id] : "?"
    tot++; bk[b]++; kind[o " | " k]++
    if (k ~ /^H2/) { s2[sec]++; so[sec] = o
      if (age >= 0) { ab[agebk(age)]++; if (!(sec in amin) || age < amin[sec]) amin[sec] = age; if (age > amax[sec]) amax[sec] = age } } }
  END {
    printf "S\t读到 %d 行，时间范围 %s ～ %s\n", nr, first, last
    for (x in kind) printf "K\t%6d  %s\n", kind[x], x
    for (x in bk) printf "B\t%6d  %s  熔断 %d\n", bk[x], x, brk[x]
    nm = 0; ns = 0
    for (x in s2) if (s2[x] >= 5) { nm++; if (x in send) ns++
      printf "M\t%4d 条  %s  存活 %.0f-%.0fs  同秒上行被服务端结束 %d 条  %s\n", s2[x], x, amin[x], amax[x], send[x], so[x] }
    split("<10s 10-30s 30-60s 1-2m 2-5m >5m", ao, " ")
    printf "A\tH2 流断开时已存活："; for (i = 1; i <= 6; i++) printf "  %s %d", ao[i], ab[ao[i]]; print ""
    printf "X\t集体断线（同一秒 ≥5 条 H2 流一起断）%d 次，其中同一秒上行也被服务端结束的 %d 次；上行被服务端结束共 %d 条；xmux 熔断 %d 次；剔除连接 %d 次", nm, ns, nsend, nbrk, nev
    for (c in ev) printf "（%s %d）", c, ev[c]; print "" }')
grep '^S' <<<"$sb" | cut -f2-
if ! grep -q '^[KBM]' <<<"$sb"; then
  echo "（晚高峰没有 ERROR：看上面的时间范围——trace 级别日志量很大，journald 可能早把前几天轮转掉了；或者单元名 / 文件不对）"
else
  grep '^X' <<<"$sb" | cut -f2-
  grep '^A' <<<"$sb" | cut -f2-
  echo "按出站 | 类型（条数）："
  grep '^K' <<<"$sb" | cut -f2- | sort -rn | head -n 20
  echo "集体断线最大的 15 次（条数 时间 存活时长范围 同秒上行被服务端结束 出站）："
  grep '^M' <<<"$sb" | cut -f2- | sort -rn | head -n 15
  echo "错误最多的 15 个 10 分钟（条数 日期 时间 熔断次数）："
  grep '^B' <<<"$sb" | cut -f2- | sort -rn | head -n 15
fi
