#!/usr/bin/env python3
"""消息改版打样：用 sendRichMessage 发样例，只看排版，数据是固定的。
用法：python3 rich-sample.py [traffic] [warp] [cfst] [env 文件，默认 /etc/traffic-bot.env]
不写名字 = warp + cfst（traffic-bot 的播报已经实装，发 /check 看真的）。每组两条：正常 / 有事件。
只用标准库；token 放在 POST 地址里交给 urllib，不出现在命令行参数中。"""
import json
import sys
import time
import urllib.error
import urllib.request

ARGS = sys.argv[1:]
WANT = [a for a in ARGS if a in ("traffic", "warp", "cfst")] or ["warp", "cfst"]
ENV = next((a for a in ARGS if a not in ("traffic", "warp", "cfst")), "/etc/traffic-bot.env")


def load_env(path: str) -> dict:
    env = {}
    with open(path, encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            env[k.strip()] = v.strip().strip("'\"")
    return env


R = ' align="right"'
NOW = time.strftime("%m-%d %H:%M %Z")


def row(name, used, pct, reset, hot=False):
    p = f"<b>{pct}</b>"
    if hot:
        name, p = f"<b>{name}</b>", f"<mark>{p}</mark>"
    return f"<tr><td>{name}</td><td{R}>{used}</td><td{R}>{p}</td><td{R}>{reset}</td></tr>"


HEAD = f"<tr><th>额度</th><th{R}>已用 / 总量</th><th{R}>占比</th><th{R}>重置</th></tr>"


def table(first_rows):
    rest = [
        row("BWH 流量", "357 GB / 2000 GB", "17.8%", "14天"),
        row("CF 请求", "507K / 10M", "5.1%", "18天"),
        row("CF 流量", "48.9 GB / 1024 GB", "4.8%", "18天"),
        row("Workers", "1.2K / 100K", "1.2%", "16时"),
        row("Oracle 出站", "123 GB / 10 TB", "1.2%", "18天"),
        row("D1 读取", "27.1K / 5M", "0.5%", "16时"),
        row("D1 存储", "1.4 MB / 5 GB", "0.0%", "—"),
    ]
    rows = sorted(first_rows + rest, key=lambda r: -float(r.split("%")[0].rsplit(">", 1)[1]))  # 按占比从高到低
    return "<table striped compact>" + HEAD + "".join(rows) + "</table>"


# 展开后的统一版式：① 键值表（左名右值，无表头）→ ② 需要时一张明细表（有表头）→ ③ 灰色小字说明
def kv(*pairs):
    return "<table compact>" + "".join(f"<tr><td>{k}</td><td{R}>{v}</td></tr>" for k, v in pairs) + "</table>"


def grid(head, *rows):
    th = "".join(f"<th>{h}</th>" if i == 0 else f"<th{R}>{h}</th>" for i, h in enumerate(head))
    tr = "".join("<tr>" + "".join(f"<td>{c}</td>" if i == 0 else f"<td{R}>{c}</td>" for i, c in enumerate(r))
                 + "</tr>" for r in rows)
    return f"<table compact>{th and '<tr>' + th + '</tr>'}{tr}</table>"


def block(icon, name, summary, *body, note="", opened=False):
    tag = "<details open>" if opened else "<details>"
    return (f"{tag}<summary>{icon} <b>{name}</b> · {summary}</summary>" + "".join(body)
            + (f"<footer>{note}</footer>" if note else "") + "</details>")


def details(hot=False):
    if hot:
        cdt = ("剩 14.4 GB · 距熔断 <b>4.4 GB</b>",
               kv(("熔断线", "190 GB · 关机"), ("距熔断", "<b>4.4 GB</b>"), ("日均可用", "0.2 GB"),
                  ("当前速率", "0.9 GB/h"), ("本月应付", "1.62 / 2 USD"), ("重置", "01-01 00:00 · 18天后")))
        d1w = "83K"
    else:
        cdt = ("剩 143 GB · 日均可用 5.7 GB",
               kv(("熔断线", "160 GB · 关机"), ("距熔断", "103 GB"), ("日均可用", "5.7 GB"),
                  ("当前速率", "0.18 GB/h"), ("本月应付", "0.35 / 2 USD"), ("重置", "01-01 00:00 · 18天后")))
        d1w = "2,208"
    return "".join([
        block("🛡", "阿里云 CDT", cdt[0], cdt[1],
              grid(("实例", "状态", "公网"), ("launch-advisor", "Running", "有")),
              note="账单延迟几小时", opened=hot),
        block("🖥", "BWH", "剩 1643 GB · 日均可用 117 GB",
              kv(("已用", "357 GB / 2000 GB"), ("剩余", "1643 GB"), ("日均可用", "117 GB"),
                 ("重置", "12-27 07:52 · 14天后"))),
        block("🌐", "CloudFront", "预计月底 114 GB / 1.18M 次",
              kv(("流量", "48.9 GB / 1024 GB"), ("请求", "507.2K / 10M"), ("日均可用", "54.2 GB · 527.4K 次"),
                 ("预计月底", "114 GB · 1.18M 次"), ("重置", "01-01 00:00 · 18天后")),
              note="2 个分发"),
        block("⚡", "Workers &amp; Pages", "今日 1,214 · 账期 13.1K",
              kv(("今日请求", "1,214 / 100K"), ("其中", "Workers 888 · Pages 326"), ("账期", "12-08 – 01-08 · 13.1K"),
                 ("重置", "16小时后")),
              grid(("Worker", "24h 调用", "CPU P90"), ("sabonner", "1,466", "2 ms"), ("sonde", "593", "3.8 ms")),
              note="CPU 上限 10 ms/次"),
        block("🗄", "D1", f"3 个库 · 读 27.1K · 写 {d1w}",
              kv(("读取行", "27.1K / 5M"), ("写入行", f"<b>{d1w}</b> / 100K" if hot else f"{d1w} / 100K"),
                 ("存储", "1.4 MB / 5 GB"), ("重置", "16小时后")),
              grid(("库", "读", "写", "大小"), ("sabonner", "14.8K", "105", "180 KB"),
                   ("sonde", "9,893", "2,103" if not hot else "81K", "1.0 MB"), ("passeur", "2,422", "0", "172 KB")),
              note="超额当天查询报错，不扣费", opened=hot),
        block("📈", "CDN", "本月 838.2K 次 · 9.95 GB",
              kv(("本月", "838.2K 次 · 9.95 GB"), ("今日", "27.6K 次 · 130.84 MB")),
              note="免费计划无上限，仅供参考"),
        block("🔴", "Oracle", "剩 9.88 TB",
              kv(("出站", "123 GB / 10 TB"), ("日均可用", "548.72 GB"), ("重置", "01-01 00:00 · 18天后")),
              note="ap-seoul-1"),
    ])


FOOT = "<footer>无资源：Lightsail · R2 · 每 24 小时播报 · 告警线 80% / 95%</footer>"

NORMAL = "".join([
    "<h3>📊 定时播报</h3>",
    f"<footer>{NOW}</footer>",
    "<p>✅ <b>全部正常</b> · 最高 阿里云 CDT <b>28.7%</b></p>",
    table([row("阿里云 CDT", "57.4 GB / 200 GB", "28.7%", "18天"), row("D1 写入", "2.2K / 100K", "2.2%", "16时")]),
    "<p>💰 本月账单 · AWS <b>$0.00</b> / 线 $1 · 阿里云 <b>0.35</b> / 熔断 2 USD</p>",
    "<p>🛡 CDT 守护中 · 距熔断 <b>103 GB</b> · 实例 Running</p>",
    "<hr/>", details(), FOOT,
])

HOT = "".join([
    "<h3>🔥 定时播报 · 2 项需要关注</h3>",
    f"<footer>{NOW}</footer>",
    "<blockquote><b>阿里云 CDT 92.8%</b> · 距熔断 4.4 GB，按当前速率约 5 小时后关机"
    "<br><b>D1 写入 83.0%</b> · 16 小时后重置</blockquote>",
    table([row("阿里云 CDT", "185.6 GB / 200 GB", "92.8%", "18天", hot=True),
           row("D1 写入", "83K / 100K", "83.0%", "16时", hot=True)]),
    "<p>💰 本月账单 · AWS <b>$0.00</b> / 线 $1 · 阿里云 <b>1.62</b> / 熔断 2 USD</p>",
    "<p>🛡 CDT 守护中 · 距熔断 <b>4.4 GB</b> · 实例 Running</p>",
    "<hr/>", details(hot=True), FOOT,
])


# ---------------------------------------------------------------- warp-keeper
# 结构：标题（结果 · 主机）→ 灰色时间和版本 → 结论或事件引用块 → 双栈表 → 折叠：账户、出口 IP → 页脚
def stack_table(v6_bad=False):
    v6 = ("<tr><td><b>IPv6</b></td><td><mark><b>❌ 不通</b></mark></td><td>—</td><td>—</td><td>8 ms</td></tr>" if v6_bad else
          "<tr><td>IPv6</td><td>✅ WARP</td><td>LAX（US）</td><td>6 ms</td><td>8 ms</td></tr>")
    return ("<table striped compact><tr><th>栈</th><th>状态</th><th>出口</th>"
            f"<th{R}>延迟</th><th{R}>24h 均值</th></tr>"
            "<tr><td>IPv4</td><td>✅ WARP</td><td>LAX（US）</td>"
            f"<td{R}>6 ms</td><td{R}>7 ms</td></tr>" + v6.replace("<td>6 ms", f"<td{R}>6 ms")
            .replace("<td>8 ms", f"<td{R}>8 ms").replace("<td>—</td><td>—", f"<td>—</td><td{R}>—") + "</table>")


def warp_tail(v6_bad=False):
    v6ip = "—" if v6_bad else "<code>2a09:bac1:76c0:1a98::26b:95</code>"
    return ("<details><summary>🪪 <b>WARP 账户</b> · 已用 25 天 · 自动换号 0 次</summary>"
            f"<table compact><tr><td>类型</td><td{R}>WARP</td></tr><tr><td>已用</td><td{R}>25 天</td></tr>"
            f"<tr><td>自动换号</td><td{R}>0 次</td></tr><tr><td>重载 sing-box</td><td{R}>8 次</td></tr></table></details>"
            "<details><summary>🌐 <b>出口 IP</b></summary>"
            f"<table compact><tr><td>IPv4</td><td{R}><code>104.28.195.192</code></td></tr>"
            f"<tr><td>IPv6</td><td{R}>{v6ip}</td></tr></table></details>")


WARP_OK = "".join([
    "<h3>📋 WARP 日报 · KOI2000.LA</h3>",
    f"<footer>{NOW} · sing-box 1.15.0-alpha.18-ut · warp-keeper v1.3.0</footer>",
    "<p>✅ <b>双栈正常</b> · 24 小时可用率 <b>100.0%</b>（651/651）· 7 天 100.0%</p>",
    stack_table(), "<hr/>", warp_tail(),
])

WARP_BAD = "".join([
    "<h3>❌ WARP 不可用 · KOI2000.LA</h3>",
    f"<footer>{NOW} · warp-keeper v1.3.0</footer>",
    "<blockquote><b>IPv6 不通，已持续 12 分钟</b><br>🛠 已重载 sing-box，下一轮还不通就自动换号</blockquote>",
    stack_table(v6_bad=True),
    "<p>📈 24 小时可用率 <b>98.2%</b>（639/651）· 7 天 99.7%</p>",
    "<hr/>", warp_tail(v6_bad=True),
    "<footer>💡 连续失败 3 轮会换号，两次换号至少间隔 6 小时</footer>",
])


# ---------------------------------------------------------------- cfst-ddns
# 结构：标题（结果）→ 灰色流程与时间 → 结论（变化 / 原因）→ 当前 IP 一行表 → 前 5 名表（选用的行高亮）
# → 折叠：筛选与参数 → 页脚
def cur_table(colo, lat, loss, dl, note):
    return ("<table compact><tr><th>当前</th>"
            f"<th{R}>延迟</th><th{R}>丢包</th><th{R}>⬇ MB/s</th><th{R}>⬆ MB/s</th></tr>"
            f"<tr><td><b>{colo}</b></td><td{R}>{lat} ms</td><td{R}>{loss}</td><td{R}><b>{dl}</b></td><td{R}>—</td></tr>"
            f"</table><footer>{note}</footer>")


def top5(pick, verb):
    rows = [("1", "HKG", "56", "0.03", "6.82", "官方"), ("2", "NRT", "65", "0.05", "6.81", "种子"),
            ("3", "NRT", "73", "0.25", "6.80", "官方"), ("4", "HKG", "57", "0.10", "6.80", "官方"),
            ("5", "NRT", "72", "0.25", "6.22", "官方")]
    out = []
    for n, c, ms, loss, sp_, src in rows:
        if n == pick:
            c, sp_, src = f"<b>{c}</b>", f"<mark><b>{sp_}</b></mark>", f"<b>{src} ◀ {verb}</b>"
        out.append(f"<tr><td>{n}</td><td>{c}</td><td{R}>{ms}</td><td{R}>{loss}</td><td{R}>{sp_}</td>"
                   f"<td{R}>&lt;150</td><td>{src}</td></tr>")
    return ("<table striped compact><caption>📊 前 5 名 · 按下载</caption>"
            f"<tr><th>#</th><th>机房</th><th{R}>ms</th><th{R}>丢包</th><th{R}>MB/s</th><th{R}>段</th><th>来源</th></tr>"
            + "".join(out) + "</table>")


CFST_DETAILS = ("<details><summary>🔎 <b>筛选与参数</b> · 可连通 51 · 达标 47</summary>"
                f"<table compact><tr><td>官方</td><td{R}>可连通 51（最低 57 ms）· 达标 47</td></tr>"
                f"<tr><td>种子</td><td{R}>30 个 · 可连通 30 · 达标 28</td></tr>"
                f"<tr><td>达标线</td><td{R}>延迟 ≤ 300 ms · 丢包 ≤ 0.25</td></tr>"
                f"<tr><td>排名</td><td{R}>按下载 · 分段 150 ms</td></tr>"
                f"<tr><td>每段候选</td><td{R}>官方 5 + 种子 3</td></tr>"
                f"<tr><td>底线</td><td{R}>1 MB/s · 容差 10%</td></tr>"
                f"<tr><td>切换门槛</td><td{R}>20% · 健康 80%</td></tr></table>"
                "<footer>cfst -n 200 -t 4 -dn 8 -dt 8</footer></details>")
CFST_FOOT = "<footer>SAT2621 · 用时 168 s · v2026.12.07</footer>"

CFST_SAME = "".join([
    "<h3>☑️ CFT 下行 · 优选 IP 无变化</h3>",
    f"<footer>巡检 → 复测榜单 · {NOW}</footer>",
    "<p>💡 第一名 6.82 MB/s，只比当前快 0%，未达切换门槛 20%</p>",
    cur_table("NRT", "64.23", "0", "6.17", "排名用下载 6.81 MB/s · &lt;150 ms 段 · 种子"),
    top5("2", "保持"),
    "<p>🆚 官方最佳 6.82 · 种子最佳 6.81 MB/s</p>",
    "<hr/>", CFST_DETAILS, CFST_FOOT,
])

CFST_NEW = "".join([
    "<h3>🔄 CFT 下行 · 换到 HKG</h3>",
    f"<footer>巡检 → 复测榜单 · {NOW}</footer>",
    "<blockquote>🔀 机房 NRT ➜ <b>HKG</b> · 下载 <b>4.10 → 6.82 MB/s</b>（+66%）<br>"
    "巡检时当前 IP 降到基准的 60%，复测后第一名超过切换门槛</blockquote>",
    cur_table("HKG", "56.10", "0.03", "6.82", "排名用下载 6.82 MB/s · &lt;150 ms 段 · 官方"),
    top5("1", "选用"),
    "<p>🆚 官方最佳 6.82 · 种子最佳 6.81 MB/s</p>",
    "<hr/>", CFST_DETAILS, CFST_FOOT,
])

SAMPLES = {
    "traffic": (("播报 · 全部正常", NORMAL), ("播报 · 有项越线", HOT)),
    "warp": (("warp · 日报", WARP_OK), ("warp · 不可用", WARP_BAD)),
    "cfst": (("cfst · 无变化", CFST_SAME), ("cfst · 已更新", CFST_NEW)),
}


def main():
    env = load_env(ENV)
    token = env.get("BOT_TOKEN", "")
    chat = env.get("ALLOWED_CHAT_IDS", "").replace(" ", "").split(",")[0]
    if not token or not chat:
        sys.exit(f"{ENV} 里没有 BOT_TOKEN 或 ALLOWED_CHAT_IDS")
    url = f"https://api.telegram.org/bot{token}/sendRichMessage"
    for name, html in [x for w in WANT for x in SAMPLES[w]]:
        # skip_entity_detection：主机名（如 KOI2000.LA）不会被自动识别成链接
        body = json.dumps({"chat_id": int(chat), "rich_message": {"html": html, "skip_entity_detection": True}}).encode()
        req = urllib.request.Request(url, data=body, headers={"Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=20) as r:
                ok = json.load(r).get("ok")
            print(f"{name}：{'已发送' if ok else '失败'}（{len(html)} 字符）")
        except urllib.error.HTTPError as e:
            try:
                desc = json.load(e).get("description", "")
            except ValueError:
                desc = ""
            print(f"{name}：HTTP {e.code} {desc}")


if __name__ == "__main__":
    main()
