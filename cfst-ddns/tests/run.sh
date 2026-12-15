#!/usr/bin/env bash
# cfst-ddns 离线测试：用假的 cfst 和假的 curl（Cloudflare API / Telegram / DoH / Sonde）跑完整流程，不联网、不用 root。
# 用法：bash cfst-ddns/tests/run.sh        需要：bash、jq、awk、flock
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
SCRIPT="$HERE/../cfst-ddns.sh"
PASS=0 FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  ✔ %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  ✘ %s\n' "$1"; [[ -n "${2:-}" ]] && printf '%s\n' "$2" | sed 's/^/      /'; }
check() { if eval "$2"; then ok "$1"; else bad "$1" "$(tail -n 15 "$T/out.log" 2>/dev/null)"; fi; }

# ---------- 假 cfst：按 $T/table（ip,延迟,丢包,下载,机房[,上传]）出结果；网段按前三段匹配表里第一个 IP ----------
make_fakes() {
  mkdir -p "$T/bin" "$T/opt" "$T/state"
  cat > "$T/opt/cfst" <<'EOF'
#!/usr/bin/env bash
f=; out=; dd=; prev=; n=4
for a in "$@"; do [[ $prev == -f ]] && f=$a; [[ $prev == -o ]] && out=$a; [[ $prev == -t ]] && n=$a; [[ $a == -dd ]] && dd=1; prev=$a; done
echo "cfst $*" >> "$T/cfst.calls"
rows=$(while read -r e; do
  [[ -n "$e" ]] || continue
  if [[ $e == */* ]]; then p=${e%.*}.; r=$(grep -m1 "^${p//./\\.}" "$T/table") || continue
  else r=$(grep -m1 "^${e//./\\.}," "$T/table") || continue; fi
  IFS=, read -r ip lat loss sp colo _ <<<"$r"
  [[ -z $dd && -e "$T/speed.$ip" ]] && { sp=$(head -n1 "$T/speed.$ip"); sed -i 1d "$T/speed.$ip"; [[ -s "$T/speed.$ip" ]] || rm -f "$T/speed.$ip"; }   # 逐次给出的速度
  rv=$(awk -v n="$n" -v l="$loss" 'BEGIN { printf "%d", n * (1 - l) + 0.5 }'); (( rv > 0 )) || continue   # 真 cfst 不输出全丢的
  if [[ -n $dd ]]; then echo "$ip,$n,$rv,$loss,$lat,0.00,N/A"; else echo "$ip,$n,$rv,$loss,$lat,$sp,$colo"; fi
done < "$f" | awk -F, '!s[$1]++')
[[ -n "$rows" ]] || exit 0                      # 真 cfst 一个结果都没有时不写文件
{ echo 'IP 地址,已发送,已接收,丢包率,平均延迟,下载速度(MB/s),地区码'
  if [[ -n $dd ]]; then sort -t, -k4,4g -k5,5g <<<"$rows"; else sort -t, -k6,6gr <<<"$rows"; fi; } > "$out"
EOF
  # ---------- 假 curl：记下每次的命令行（检查 token 不在里面），读 -K - 传进来的 url / header ----------
  cat > "$T/bin/curl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$T/argv.log"
url=; hdr=; m=GET; data=; text=; head=; kb=; bin=; prev=; res=; up=; rich=
for a in "$@"; do
  [[ $prev == --resolve ]] && res=$a; [[ $prev == -T ]] && up=1
  [[ $prev == -X ]] && m=$a; [[ $prev == --data ]] && data=$a
  [[ $prev == -H && $a == Authorization:* ]] && hdr=$a      # 老写法（token 在命令行里）也认，token 检查另外做
  [[ $prev == --data-urlencode && $a == text=* ]] && text=${a#text=}
  [[ $prev == --data-urlencode && $a == reply_markup=* ]] && kb=${a#reply_markup=}
  [[ $prev == --data-urlencode && $a == rich_message=* ]] && rich=${a#rich_message=}
  [[ $prev == --data-binary ]] && bin=$a
  [[ $a == -I ]] && head=1
  [[ -z $url && $a =~ ^https?:// ]] && url=$a
  [[ $prev == -K && $a == - ]] && while IFS= read -r l; do
      [[ $l =~ ^url\ =\ \"(.*)\"$ ]] && url=${BASH_REMATCH[1]}
      [[ $l =~ ^header\ =\ \"(.*)\"$ ]] && hdr=${BASH_REMATCH[1]}
    done
  prev=$a
done
if [[ -n $head ]]; then printf 'HTTP/2 200\r\ncf-ray: 8abc-HKG\r\n'; exit 0; fi
# 上传测速：--resolve 钉的 IP 查表，第 6 列是上传速度（没写就是下载的一半）；为 0 时模拟连不上
if [[ -n $up ]]; then
  ip=${res##*:}; ip=${ip#[}; ip=${ip%]}; echo "UPLOAD $ip" >> "$T/up.calls"
  r=$(grep -m1 "^${ip//./\\.}," "$T/table"); IFS=, read -r _ _ _ sp _ ul <<<"$r"; ul=${ul:-$(awk -v s="${sp:-0}" 'BEGIN{print s/2}')}
  if awk -v u="$ul" 'BEGIN{exit !(u+0 <= 0)}'; then echo "* connect fail" >&2; printf '000 0 0 0'; exit 7; fi
  echo "* Connected to x" >&2
  awk -v u="$ul" 'BEGIN{ s = 67108864; printf "200 %d %.4f 0.1000", s, s / (u * 1048576) + 0.1 }'; exit 0
fi
case "$url" in
  *dns.alidns.com*) n=$(sed -E 's/.*name=([^&]*).*/\1/' <<<"$url"); cat "$T/doh.$n" 2>/dev/null || echo '{"Status":3}' ;;
  *api.telegram.org/bot*/sendMessage)
    printf '%s\n' "$text" >> "$T/tg.log"; [[ -n $kb ]] && printf 'KB %s\n' "$kb" >> "$T/tg.log"
    printf -- '-----\n' >> "$T/tg.log"; echo '{"ok":true}' ;;
  *api.telegram.org/bot*/sendRichMessage)   # 记下 HTML，块级标签后换行，按行 grep 和以前一样
    [[ -e "$T/rich_fail" ]] && { echo '{"ok":false,"description":"Bad Request: rich messages are not supported"}'; exit 0; }
    jq -r .html <<<"$rich" | sed -E 's#</(h3|p|tr|footer|blockquote|caption|summary)>#&\n#g' >> "$T/tg.log"
    printf -- '-----\n' >> "$T/tg.log"; echo '{"ok":true}' ;;
  *api.telegram.org/bot*/getUpdates) cat "$T/updates.json" 2>/dev/null || echo '{"ok":true,"result":[]}' ;;
  *api.telegram.org/bot*/answerCallbackQuery) printf 'ANSWER %s\n-----\n' "$text" >> "$T/tg.log"; echo '{"ok":true}' ;;
  *api.telegram.org/bot*/setMyCommands) echo '{"ok":true}' ;;
  *api.cloudflare.com*)
    if [[ -e "$T/cf_fail" || $hdr != "Authorization: Bearer $CF_API_TOKEN" ]]; then
      echo '{"success":false,"errors":[{"code":10000,"message":"Authentication error"}]}'; exit 0; fi
    if [[ $m == GET ]]; then
      n=$(sed -E 's/.*name=([^&]*).*/\1/' <<<"$url")
      if [[ -s "$T/dns.$n" ]]; then echo "{\"success\":true,\"result\":[{\"id\":\"r1\",\"content\":\"$(cat "$T/dns.$n")\"}]}"
      else echo '{"success":true,"result":[]}'; fi
    else n=$(jq -r .name <<<"$data"); jq -r .content <<<"$data" > "$T/dns.$n"; echo '{"success":true,"result":{}}'; fi ;;
  */ingest) printf '%s\n' "$bin" > "$T/sonde.json"; printf 200 ;;
  *) cat "$T/page" 2>/dev/null ;;
esac
EOF
  chmod +x "$T/opt/cfst" "$T/bin/curl"
}

# 每个场景一个干净的环境
fresh() {
  T=$(mktemp -d); export T
  make_fakes
  printf '%s\n' 104.17.0.0/24 104.18.0.0/24 104.19.0.0/24 104.20.0.0/24 104.21.0.0/24 104.22.0.0/24 > "$T/opt/ip.txt"
  printf '%s\n' 104.17.0.9,52,0.00,8.20,HKG 104.18.0.9,175,0.00,7.60,LAX 104.19.0.9,60,0.00,6.00,HKG \
                104.20.0.9,170,0.00,12.00,SJC 104.21.0.9,80,0.00,5.00,NRT 104.22.0.9,190,0.00,4.00,LHR > "$T/table"
  echo 104.17.0.9 > "$T/dns.cf.example.com"
  export PATH="$T/bin:$PATH" CFST_DIR="$T/opt" STATE_DIRECTORY="$T/state" TIMEZONE=UTC PROGRESS_EVERY=999
  export CF_API_TOKEN=cf-SECRET-token CF_ZONE_ID=zone CF_RECORD_NAME=cf.example.com TARGETS=cloudflare
  export TG_BOT_TOKEN=123:BOT-SECRET TG_CHAT_ID=1 TG_NOTIFY=all TG_NOTIFY_CHECK=off
  export RANK_BY=download LATENCY_SPLIT=150 PICK_PER_GROUP=3 MIN_SPEED=1 SPEED_TOLERANCE=0 SWITCH_MARGIN=20
  export CFST_ARGS="-tl 250 -dt 5" FULL_MIN_GAP=120 FULL_AT=00:00 PEAK_HOURS=""
  export TRACK_DAYS=0 PROVEN_KEEP=5 RETEST_PINGS=0 HEALTH_LOSS=1 LOSS_MARGIN=0.05 MANUAL_HOLD=240
  export RETEST_ROUNDS=3 RETEST_GAP=0 SPEED_RECHECK=3 FLOOR_LOSS=0.5 DEGRADED_SWITCH_MAX=3
  unset SEEDS_DNS SEEDS_URL SEED_ALLOW_OUTSIDE SONDE_URL SONDE_TOKEN POOL_AT USE_RANK USE_STAMP BOT_ONCE IP_SAMPLE INSTANCES PROBE_SECONDS
}
run() { bash "$SCRIPT" "$@" >> "$T/out.log" 2>&1; }
dns() { cat "$T/dns.cf.example.com"; }
count() { local n; n=$(grep -c -- "$1" "$2" 2>/dev/null); echo "${n:-0}"; }   # grep -c 没匹配时也输出 0
scans() { count '-f scan.txt' "$T/cfst.calls"; }
tg_count() { count "$1" "$T/tg.log"; }
st() { awk -F= -v k="$1" '$1 == k { v = $2 } END { print v }' "$T/state/cloudflare/state"; }
pool_size() { echo $(( $(wc -l < "$T/state/cloudflare/pool.csv") - 1 )); }

echo "全量扫描选最快的并更新 DNS"
fresh; run full
check "DNS 改成最快的 104.20.0.9" '[[ $(dns) == 104.20.0.9 ]]'
check "发了「已更新」简报" '(( $(tg_count 已更新) == 1 ))'
check "简报里没有 IP 和域名" '! grep -qE "104\.|example\.com" "$T/tg.log"'
check "token 没出现在任何 curl 命令行里" '! grep -qE "SECRET" "$T/argv.log"'
check "简报是 rich message（标题、前 5 名表格、折叠的参数）" 'grep -q "<h3>" "$T/tg.log" && grep -q "<caption>📊 前 5 名" "$T/tg.log" && grep -q "<details>" "$T/tg.log"'

echo "rich 简报发不出去时改发纯文本"
fresh; touch "$T/rich_fail"; run full; rm -f "$T/rich_fail"
check "退回纯文本，简报没丢" '(( $(tg_count 已更新) == 1 )) && ! grep -q "<h3>" "$T/tg.log"'

echo "巡检健康时不发简报（TG_NOTIFY_CHECK=off）"
run check
check "日志写了健康" 'grep -q "^健康" "$T/out.log"'
check "没有多发简报" '(( $(grep -c -- "-----" "$T/tg.log") == 1 ))'

echo "直连不通、还没有榜单：不会每 5 分钟全量扫描（P1）"
fresh; : > "$T/table"
run auto; run auto; run auto
check "3 次 auto 只扫描 1 次" '(( $(scans) == 1 ))'
check "失败简报只发 1 条" '(( $(tg_count 更新失败) == 1 ))'
FULL_MIN_GAP=0 run auto
check "过了 FULL_MIN_GAP 会重试" '(( $(scans) == 2 ))'
check "同样的失败 2 小时内不重复发简报" '(( $(tg_count 更新失败) == 1 ))'

echo "复测时暂时连不上的旧成员留在榜单里（P2）"
fresh; PICK_PER_GROUP=3 run full
before=$(pool_size)
printf '%s\n' 104.17.0.9,52,0.00,8.20,HKG 104.18.0.9,175,0.00,7.60,LAX 104.20.0.9,170,0.00,12.00,SJC > "$T/table"
run pool
check "榜单大小不变（$before 个）" '(( $(pool_size) == before ))'
check "日志说明暂时保留" 'grep -q "暂时保留" "$T/out.log"'

echo "速度容差：速度相当时切到延迟低的"
fresh
printf '%s\n' 104.17.0.9,190,0.00,8.79,LHR 104.18.0.9,55,0.00,7.50,HKG > "$T/table"
SPEED_TOLERANCE=20 run full
check "切到 104.18.0.9" '[[ $(dns) == 104.18.0.9 ]]'
check "说明写「速度相当」" 'grep -q "速度相当" "$T/out.log"'

echo "速度容差：第一名更慢、延迟又没低够时保留，说明不出现负数"
fresh
printf '%s\n' 104.17.0.9,190,0.00,8.79,LHR 104.18.0.9,170,0.00,7.50,HKG > "$T/table"
SPEED_TOLERANCE=20 run full
check "保留 104.17.0.9" '[[ $(dns) == 104.17.0.9 ]]'
check "说明写「比当前 … 慢」" 'grep -q "比当前 8.79 MB/s 慢" "$T/out.log"'
check "没有「只快 -」" '! grep -q "只快 -" "$T/out.log"'

echo "没有 IP 满足延迟限制时，全量扫描降级继续"
fresh; CFST_ARGS="-tl 40" run full
check "日志写了降级" 'grep -q "本轮降级" "$T/out.log"'
check "仍然更新了 DNS" '[[ $(dns) == 104.20.0.9 ]]'

echo "种子：段外的默认丢弃，SEED_ALLOW_OUTSIDE=1 时保留"
fresh
echo '{"Status":0,"Answer":[{"type":1,"data":"104.18.0.9"},{"type":1,"data":"1.2.3.4"}]}' > "$T/doh.seed.example"
SEEDS_DNS=seed.example run full
check "丢弃 1 个段外种子" 'grep -q "1 个不在官方网段，已丢弃" "$T/out.log"'
fresh
echo '{"Status":0,"Answer":[{"type":1,"data":"104.18.0.9"},{"type":1,"data":"1.2.3.4"}]}' > "$T/doh.seed.example"
SEEDS_DNS=seed.example SEED_ALLOW_OUTSIDE=1 run full
check "保留 1 个段外种子" 'grep -q "段外 1 个" "$T/out.log"'

echo "只看延迟（上行）：先比丢包，再比延迟"
fresh; export RANK_BY=latency
printf '%s\n' 104.17.0.9,52,0.25,0,HKG 104.18.0.9,175,0.00,0,LAX > "$T/table"
run full
check "当前 IP 丢包 0.25，切到不丢包的（即使延迟高）" '[[ $(dns) == 104.18.0.9 ]] && grep -q "switch\|丢包 0.25 → 0.00" "$T/out.log"'
printf '%s\n' 104.18.0.9,175,0.00,0,LAX 104.19.0.9,160,0.00,0,HKG > "$T/table"
run pool
check "丢包相同、延迟只低 9%，保留" '[[ $(dns) == 104.18.0.9 ]]'
export RANK_BY=download

echo "复测多测几次延迟（RETEST_PINGS）、巡检看丢包（HEALTH_LOSS）"
fresh; RETEST_PINGS=30 run full
check "全量候选 30 次分 3 轮复测" '(( $(count "-t 10 -f reping.txt" "$T/cfst.calls") == 3 ))'
printf '%s\n' 104.20.0.9,170,0.25,12.00,SJC 104.17.0.9,52,0.00,8.20,HKG > "$T/table"
RETEST_PINGS=30 HEALTH_LOSS=0.1 run check
check "巡检也分 3 轮" '(( $(count "-t 10 -f check.txt" "$T/cfst.calls") == 3 ))'
RANK_BY=latency RETEST_PINGS=30 HEALTH_LOSS=0.1 run check
check "3 轮合并出丢包率（每轮 10 次收 8 次 → 0.20）" 'grep -q "变差：丢包率 0.20" "$T/out.log"'
RETEST_ROUNDS=1 RETEST_PINGS=30 run check
check "RETEST_ROUNDS=1 时一次测完" 'grep -q -- "-t 30 -f check.txt" "$T/cfst.calls"'
check "丢包 0.25 超过 HEALTH_LOSS=0.1 → 复测榜单" 'grep -q "超过 HEALTH_LOSS" "$T/out.log" && grep -q "===== 复测榜单" "$T/out.log"'

echo "高峰降级：全部低于 MIN_SPEED 时和当前 IP 比，比当前好出门槛就换，不算失败"
fresh; export MIN_SPEED=10
printf '%s\n' 104.17.0.9,52,0.00,2.00,HKG 104.20.0.9,170,0.00,3.00,SJC > "$T/table"
run full
check "换到比当前快 50% 的 104.20.0.9" '[[ $(dns) == 104.20.0.9 ]]'
check "简报标题写高峰降级，没有失败简报" '(( $(tg_count "高峰降级，换到更好的 IP") == 1 && $(tg_count 更新失败) == 0 ))'
check "记下了进入降级的时间" '(( $(st DEGRADED_AT) > 0 ))'
printf '%s\n' 104.20.0.9,170,0.00,3.00,SJC 104.17.0.9,52,0.00,3.30,HKG > "$T/table"
run pool
check "只快 10%，保持当前" '[[ $(dns) == 104.20.0.9 ]] && grep -q "当前仍是最好的之一" "$T/out.log"'
check "降级中结果没变：不再发 Telegram" '(( $(grep -c -- "-----" "$T/tg.log") == 1 ))'
printf '%s\n' 104.20.0.9,170,0.00,12.00,SJC 104.17.0.9,52,0.00,8.20,HKG > "$T/table"
run pool
check "重新达标：发恢复简报，清掉降级状态" '(( $(tg_count "已恢复：重新有 IP 达标") == 1 && $(st DEGRADED_AT) == 0 ))'
export MIN_SPEED=1

echo "高峰降级：复测榜单不达标且可以全量时，先补全量扫描"
fresh; export MIN_SPEED=50
run full
FULL_MIN_GAP=0 run pool
check "复测 → 全量扫描" 'grep -q "补一次全量扫描" "$T/out.log" && grep -q "===== 全量扫描" "$T/out.log"'
check "全量后按当前 IP 比较，换到最快的" '[[ $(dns) == 104.20.0.9 ]] && (( $(tg_count 更新失败) == 0 ))'
export MIN_SPEED=1

echo "高峰降级：6 小时内的切换次数有上限（DEGRADED_SWITCH_MAX）"
fresh; export MIN_SPEED=50 DEGRADED_SWITCH_MAX=1
run full
check "第一次降级切换照常" '[[ $(dns) == 104.20.0.9 ]]'
printf '%s\n' 104.20.0.9,170,0.00,12.00,SJC 104.17.0.9,52,0.00,30.00,HKG > "$T/table"
run pool
check "第二次超过上限，保持当前" '[[ $(dns) == 104.20.0.9 ]] && grep -q "6 小时内已降级切换 1 次" "$T/out.log"'
printf '%s\n' 104.17.0.9,52,0.00,30.00,HKG > "$T/table"
run pool
check "当前 IP 连不上了，不受上限限制" '[[ $(dns) == 104.17.0.9 ]]'
export MIN_SPEED=1 DEGRADED_SWITCH_MAX=3

echo "高峰降级：复测榜单时没有 IP 满足延迟限制，丢包超过 FLOOR_LOSS 的不要"
fresh; run full
printf '%s\n' 104.20.0.9,170,0.60,12.00,SJC 104.17.0.9,52,0.25,8.20,HKG 104.18.0.9,175,0.00,9.00,LAX > "$T/table"
CFST_ARGS="-tl 100 -tlr 0.1" run pool
check "降级到丢包 ≤0.5，不报失败" 'grep -q "本轮降级" "$T/out.log" && (( $(tg_count 更新失败) == 0 ))'
check "丢包 0.6 的当前 IP 被换到 104.18.0.9" '[[ $(dns) == 104.18.0.9 ]]'

echo "测速抖动：门槛附近的再测一次，取较好的（SPEED_RECHECK）"
fresh
printf '%s\n' 104.17.0.9,52,0.00,8.20,HKG 104.20.0.9,170,0.00,12.00,SJC > "$T/table"
printf '%s\n' 0.30 12.00 > "$T/speed.104.20.0.9"
run full
check "104.20.0.9 第一次 0.30，复测 12.00，被选中" '[[ $(dns) == 104.20.0.9 ]] && grep -q "0.30 → 12.00" "$T/out.log"'
fresh
printf '%s\n' 104.17.0.9,52,0.00,8.20,HKG 104.20.0.9,170,0.00,12.00,SJC > "$T/table"
printf '%s\n' 0.30 12.00 > "$T/speed.104.20.0.9"
SPEED_RECHECK=0 run full
check "SPEED_RECHECK=0 不复测，保持当前" '[[ $(dns) == 104.17.0.9 ]]'

echo "定时复测（POOL_AT）"
fresh; run full
export POOL_AT=$(date -u -d '-1 min' +%H:%M)
run auto
check "到点后复测一次榜单" '(( $(count "===== 复测榜单" "$T/out.log") == 1 ))'
run auto
check "同一个时间点只复测一次" '(( $(count "===== 复测榜单" "$T/out.log") == 1 ))'
unset POOL_AT

echo "历史：按近几天的中位数排名，偶然一次快的压不过一直稳定的"
fresh; export TRACK_DAYS=7
now=$(date +%s); mkdir -p "$T/state/cloudflare"
for i in 1 2 3 4; do echo "$((now - i * 3600)),0,104.17.0.9,52,0,8.00" >> "$T/state/cloudflare/track.csv"
                     echo "$((now - i * 3600)),0,104.20.0.9,170,0,3.00" >> "$T/state/cloudflare/track.csv"; done
printf '%s\n' 104.17.0.9,52,0.00,6.00,HKG 104.20.0.9,170,0.00,9.00,SJC > "$T/table"
run full
check "本轮 9.00 的那个历史只有 3.00，保留一直 8.00 的" '[[ $(dns) == 104.17.0.9 ]]'
check "结果里写了样本数" 'grep -q "n=5" "$T/out.log"'

echo "历史表现好的 IP 每次都进候选（PROVEN_KEEP）"
fresh; export TRACK_DAYS=7 PICK_PER_GROUP=1
now=$(date +%s); mkdir -p "$T/state/.shared/cloudflare"
for i in 1 2; do echo "$((now - i * 3600)),0,104.22.0.9,190,0,20.00," >> "$T/state/.shared/cloudflare/track.csv"; done
run full
check "延迟排不进前 1 的历史好 IP 也进了候选" 'grep -q "历史表现好的 IP：加进候选 1 个" "$T/out.log"'
check "按历史中位数它最快，选中它" '[[ $(dns) == 104.22.0.9 ]]'
export PICK_PER_GROUP=3

echo "网段多时分批轮换（IP_SAMPLE）"
fresh; IP_SAMPLE=2 run full
check "6 个 /24 分 3 批" 'grep -q "分 3 批轮换" "$T/out.log"'

echo "网段很多时分批切片不会因 SIGPIPE 中断（pipefail）"
fresh; awk 'BEGIN { for (i = 0; i < 30000; i++) printf "%d.%d.%d.0/24\n", 100 + int(i / 65536), int(i / 256) % 256, i % 256 }' > "$T/opt/ip.txt"
IP_SAMPLE=1000 run full; rc=$?
check "全量扫描正常结束" '(( rc == 0 )) && grep -q "分 30 批轮换" "$T/out.log"'

echo "意外失败时，失败原因写出是哪一行"
fresh; printf "#!/usr/bin/env bash\nexit 3\n" > "$T/bin/cut"; chmod +x "$T/bin/cut"
run full
check "失败简报里有行号" 'grep -q "脚本异常退出（退出码 [0-9]*，第 [0-9]* 行" "$T/tg.log"'
rm -f "$T/bin/cut"

echo "手动切换（use）与保留（MANUAL_HOLD）"
fresh; run full
check "榜单快照写好了" '[[ -s "$T/state/cloudflare/top.csv" ]]'
second=$(sed -n 3p "$T/state/cloudflare/top.csv" | cut -d, -f1)
USE_RANK=2 run use
check "切到第 2 名" '[[ $(dns) == "$second" ]]'
check "记下了保留时间" '(( $(st MANUAL_UNTIL) > $(date +%s) ))'
check "发了简报，路径写手动切换" 'grep -q "手动切换（Telegram）" "$T/tg.log"'
run pool
check "保留期内复测不会换走" '[[ $(dns) == "$second" ]] && grep -q "Telegram 手动指定，保留到" "$T/out.log"'
run release
run pool
check "release 后恢复自动，换回最快的" '[[ $(dns) == 104.20.0.9 ]]'
USE_RANK=2 USE_STAMP=123 run use; rc=$?
check "旧按钮（榜单时间不对）失败" '(( rc != 0 )) && grep -q "按钮失效" "$T/out.log"'
check "手动切换失败不发失败简报" '(( $(tg_count 更新失败) == 0 ))'
( cd "$T/state" && flock .lock sleep 3 ) & sleep 0.5
USE_RANK=1 run use; rc=$?
check "正在测速时返回 75" '(( rc == 75 ))'
wait

echo "Telegram 命令：/pool 列表和按钮、点按钮切换、只认自己的会话"
fresh; run full
stamp=$(head -n1 "$T/state/cloudflare/top.csv" | awk '{ print $2 }')
cat > "$T/updates.json" <<EOF
{"ok":true,"result":[
 {"update_id":10,"message":{"chat":{"id":1},"text":"/pool"}},
 {"update_id":11,"message":{"chat":{"id":999},"text":"/use 2"}},
 {"update_id":12,"callback_query":{"id":"cb1","data":"u|cloudflare|2|$stamp","message":{"chat":{"id":1}}}}
]}
EOF
second=$(sed -n 3p "$T/state/cloudflare/top.csv" | cut -d, -f1)
BOT_ONCE=1 run bot
check "/pool 发了榜单" 'grep -q "Cloudflare · 榜单" "$T/tg.log"'
check "列表不含 IP" '! grep -A12 "Cloudflare · 榜单" "$T/tg.log" | grep -qE "([0-9]{1,3}\.){3}[0-9]{1,3}"'
check "带了切换按钮" 'grep -q "u|cloudflare|1|$stamp" "$T/tg.log"'
check "点按钮切到第 2 名" '[[ $(dns) == "$second" ]]'
check "按钮回了提示" 'grep -q "ANSWER ✅ Cloudflare 已切到第 2 名" "$T/tg.log"'
check "别的会话发来的命令被忽略" 'grep -q "忽略：会话 999" "$T/out.log"'
check "记下了 offset" '[[ $(cat "$T/state/bot.offset") == 13 ]]'
check "bot 的 token 也不在命令行里" '! grep -q "SECRET" "$T/argv.log"'
echo '{"ok":true,"result":[{"update_id":13,"callback_query":{"id":"cb2","data":"u|cloudflare|1|42","message":{"chat":{"id":1}}}}]}' > "$T/updates.json"
BOT_ONCE=1 run bot
check "旧按钮弹出失效提示" 'grep -q "ANSWER ❌ 榜单已经更新过" "$T/tg.log"'
echo '{"ok":false,"error_code":409,"description":"Conflict"}' > "$T/updates.json"
BOT_ONCE=1 run bot
check "409 冲突写清楚原因" 'grep -q "收消息冲突（409）" "$T/out.log"'

echo "失败时上报当前 IP 的测量值"
fresh; export SONDE_URL=https://sonde.example SONDE_TOKEN=sonde-SECRET
printf '%s\n' 104.17.0.9,56,0.00,0.00,HKG 104.18.0.9,170,0.00,0.00,LAX > "$T/table"
run full
check "Sonde：失败，机房是当前解析的" '[[ $(jq -r .data.kind "$T/sonde.json") == failed && $(jq -r .data.colo "$T/sonde.json") == HKG ]]'
check "Sonde：带上当前 IP 的延迟" '[[ $(jq -r .data.current.lat "$T/sonde.json") == 56 ]]'
check "简报写了当前 IP 的测量值" 'grep -q "🕒 56 ms" "$T/tg.log"'
check "前 5 名表有丢包列" 'grep -q "loss" "$T/tg.log"'
unset SONDE_URL SONDE_TOKEN

echo "Cloudflare API 报错：不改 DNS，失败简报不重复"
fresh; touch "$T/cf_fail"
run full; run full
check "DNS 没变" '[[ $(dns) == 104.17.0.9 ]]'
check "失败简报只发 1 条" '(( $(tg_count 更新失败) == 1 ))'
rm -f "$T/cf_fail"; run full
check "恢复后正常更新" '[[ $(dns) == 104.20.0.9 ]]'
touch "$T/cf_fail"; run full
check "恢复过一次后，再失败会重新通知" '(( $(tg_count 更新失败) == 2 ))'

echo "上传模式：curl 直连每个候选上传"
fresh; export RANK_BY=upload
printf '%s\n' 104.17.0.9,52,0.00,8.00,HKG,2.00 104.18.0.9,175,0.00,7.60,LAX,1.00 104.19.0.9,60,0.00,6.00,HKG,6.00 > "$T/table"
run full
check "按上传选中 104.19.0.9" '[[ $(dns) == 104.19.0.9 ]]'
export RANK_BY=download

echo "mixed：上下行都测，按短板选"
fresh; export RANK_BY=mixed SONDE_URL=https://sonde.example SONDE_TOKEN=sonde-SECRET
# 104.20 下载最快但上传很差；104.19 两边都不错
printf '%s\n' 104.17.0.9,52,0.00,8.00,HKG,2.00 104.19.0.9,60,0.00,7.00,HKG,5.00 104.20.0.9,170,0.00,12.00,SJC,1.00 \
              104.21.0.9,80,0.00,3.00,NRT,6.00 > "$T/table"
run full
check "选中短板最好的 104.19.0.9" '[[ $(dns) == 104.19.0.9 ]]'
check "说明写了短板" 'grep -q "说明: switch\|说明: 短板" "$T/out.log" || grep -q "短板" "$T/out.log"'
check "简报前 5 名有上下行两列" 'grep -q "⬇" "$T/tg.log" && grep -q "按上下行短板" "$T/tg.log"'
check "Sonde：当前 IP 有下载和上传" 'jq -e ".data.current.dl == 7 and .data.current.ul == 5" "$T/sonde.json" >/dev/null'
check "Sonde：榜单行带 dl / ul" 'jq -e ".data.top[0].ul == 5" "$T/sonde.json" >/dev/null'
check "Sonde：曲线有丢包、下载、上传" '[[ $(jq -r ".series | has(\"loss\") and has(\"dl\") and has(\"ul\")" "$T/sonde.json") == true ]]'
run check
check "mixed 巡检：上下行都达标算健康" 'grep -q "^健康：下载 7.00 / 上传 5.00" "$T/out.log"'
printf '%s\n' 104.17.0.9,52,0.00,8.00,HKG,2.00 104.19.0.9,60,0.00,7.00,HKG,0.50 104.20.0.9,170,0.00,12.00,SJC,1.00 \
              104.21.0.9,80,0.00,3.00,NRT,6.00 > "$T/table"
run check
check "mixed 巡检：上传掉到健康线以下就复测" 'grep -q "^变差：下载 7.00 / 上传 0.50" "$T/out.log"'
unset SONDE_URL SONDE_TOKEN; export RANK_BY=download

echo "实例：同一个 CDN 两个实例，各改各的记录，全量扫描共用"
fresh; unset TARGETS CF_RECORD_NAME; export INSTANCES="cf-up cf-mix" SONDE_URL=https://sonde.example SONDE_TOKEN=sonde-SECRET
export CF_UP_CDN=cloudflare CF_MIX_CDN=cloudflare CF_UP_RANK_BY=latency CF_UP_RECORD_NAME=up.example.com CF_MIX_RANK_BY=mixed CF_MIX_RECORD_NAME=mix.example.com
echo 104.17.0.9 > "$T/dns.up.example.com"; echo 104.17.0.9 > "$T/dns.mix.example.com"
printf '%s\n' 104.17.0.9,52,0.20,8.00,HKG,2.00 104.19.0.9,60,0.00,7.00,HKG,5.00 104.20.0.9,170,0.00,12.00,SJC,1.00 \
              104.21.0.9,55,0.00,3.00,NRT,6.00 > "$T/table"
run full
check "cf-up 按丢包 / 延迟选了 104.21.0.9" '[[ $(cat "$T/dns.up.example.com") == 104.21.0.9 ]]'
check "cf-mix 按短板选了 104.19.0.9" '[[ $(cat "$T/dns.mix.example.com") == 104.19.0.9 ]]'
check "官方网段只扫了一遍" '(( $(scans) == 1 ))'
check "第二个实例沿用了扫描结果" 'grep -q "沿用 0 分钟前同一 CDN 另一个实例（cf-up）的全量扫描结果" "$T/out.log"'
check "状态目录按实例分" '[[ -s "$T/state/cf-up/state" && -s "$T/state/cf-mix/state" ]]'
check "历史按 CDN 共用" '[[ -s "$T/state/.shared/cloudflare/track.csv" ]]'
check "简报标题用实例名" 'grep -q "cf-up · " "$T/tg.log" && grep -q "cf-mix · " "$T/tg.log"'
check "只看延迟的 Cloudflare 实例也查得到机房" 'awk "/cf-up · /,/-----/" "$T/tg.log" | grep -q "机房 <b>[A-Z]"'
check "Sonde 来源用实例名" '[[ $(jq -r .source "$T/sonde.json") == cfst-ddns:cf-mix ]]'
check "只看延迟的实例也显示当前 IP 的下载、上传（补测或共用历史）" 'awk "/cf-up · /,/-----/" "$T/tg.log" | grep -qE "⬇ [0-9].*⬆ [0-9]"'
check "token 没出现在任何 curl 命令行里" '! grep -qE "SECRET" "$T/argv.log"'
unset INSTANCES CF_UP_CDN CF_MIX_CDN CF_UP_RANK_BY CF_UP_RECORD_NAME CF_MIX_RANK_BY CF_MIX_RECORD_NAME SONDE_URL SONDE_TOKEN

echo "测速流量被本机代理接管：不改 DNS，说清楚 exclude_uid"
fresh; printf '%s\n' 104.17.0.9,1,0.00,80.00,ICN 104.18.0.9,1,0.00,80.00,ICN 104.20.0.9,1,0.00,90.00,ICN > "$T/table"
run full
check "DNS 没变" '[[ $(dns) == 104.17.0.9 ]]'
check "失败原因提到 exclude_uid" 'grep -q "exclude_uid" "$T/tg.log"'
check "假数据没记进历史" '[[ ! -s "$T/state/.shared/cloudflare/track.csv" ]]'

echo "旧版历史导入：丢掉延迟 < 2ms 的假数据"
fresh; export TRACK_DAYS=7; now=$(date +%s); mkdir -p "$T/state/cloudflare"
for i in 1 2; do echo "$((now - i * 3600)),0,104.17.0.9,1,0,80.00" >> "$T/state/cloudflare/track.csv"
                 echo "$((now - i * 3600)),0,104.19.0.9,61,0,6.00" >> "$T/state/cloudflare/track.csv"; done
run full
check "导入时丢掉了 2 条" 'grep -q "丢掉了 2 条延迟低于 2ms 的假数据" "$T/out.log"'
check "共用历史里没有 1ms 的行" '! awk -F, "\$4 + 0 < 5" "$T/state/.shared/cloudflare/track.csv" | grep -q .'
check "旧文件改名保留" '[[ -f "$T/state/cloudflare/track.csv.imported" ]]'
export TRACK_DAYS=0

echo "当前 IP 本轮没测的项：显示上次的值和多久前"
fresh; export RANK_BY=latency PROBE_SECONDS=0 SONDE_URL=https://sonde.example SONDE_TOKEN=sonde-SECRET
now=$(date +%s); mkdir -p "$T/state/.shared/cloudflare"
echo "$((now - 3 * 3600)),0,104.21.0.9,80,0,9.50,4.20" > "$T/state/.shared/cloudflare/track.csv"
printf '%s\n' 104.17.0.9,52,0.30,8.20,HKG 104.21.0.9,80,0.00,5.00,NRT > "$T/table"
run full
check "选了不丢包的 104.21.0.9" '[[ $(dns) == 104.21.0.9 ]]'
check "简报写了 3 小时前的下载、上传" 'grep -q "⬇ 9.50（3 小时前） · ⬆ 4.20（3 小时前）" "$T/tg.log"'
check "Sonde：dl_age 约 3 小时，延迟是本轮的" '[[ $(jq -r ".data.current.dl_age / 3600 | floor" "$T/sonde.json") == 3 && $(jq -r .data.current.lat_age "$T/sonde.json") == null ]]'
check "Sonde：旧值不画进曲线" '[[ $(jq -r ".series | has(\"dl\")" "$T/sonde.json") == false && $(jq -r ".series | has(\"loss\")" "$T/sonde.json") == true ]]'
unset SONDE_URL SONDE_TOKEN PROBE_SECONDS; export RANK_BY=download

echo "全部失败保留现有解析时，也补测当前 IP"
fresh; export MIN_SPEED=10
printf '%s\n' 104.17.0.9,56,0.00,6.40,HKG,3.20 104.18.0.9,170,0.00,7.00,LAX > "$T/table"
run full
check "下载本轮测过，只补测上传" 'grep -q "补测当前 IP（2s）：上传 3.20 MB/s" "$T/out.log"'
check "失败简报里有当前 IP 的整行" 'sed "s/<[^>]*>//g" "$T/tg.log" | grep -qE "🕒 56 ms · 丢包 0(\.00)? · ⬇ 6.40 · ⬆ 3.20 MB/s"'
export MIN_SPEED=1 RANK_BY=latency CFST_ARGS="-tl 30 -dt 5"
sleep 1; run full
check "只看延迟时补测下载和上传" 'grep -q "补测当前 IP（2s）：下载 6.40 MB/s 上传 3.20 MB/s" "$T/out.log"'
export RANK_BY=download CFST_ARGS="-tl 250 -dt 5"

echo
echo "通过 $PASS 项，失败 $FAIL 项"
(( FAIL == 0 ))
