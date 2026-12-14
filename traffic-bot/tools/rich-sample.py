#!/usr/bin/env python3
"""播报改版打样：用 sendRichMessage 发两条样例（全部正常 / 有项越线），只看排版，数据是固定的。
用法：python3 rich-sample.py [env 文件，默认 /etc/traffic-bot.env]
只用标准库；token 放在 POST 地址里交给 urllib，不出现在命令行参数中。"""
import json
import sys
import time
import urllib.error
import urllib.request

ENV = sys.argv[1] if len(sys.argv) > 1 else "/etc/traffic-bot.env"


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


def main():
    env = load_env(ENV)
    token = env.get("BOT_TOKEN", "")
    chat = env.get("ALLOWED_CHAT_IDS", "").replace(" ", "").split(",")[0]
    if not token or not chat:
        sys.exit(f"{ENV} 里没有 BOT_TOKEN 或 ALLOWED_CHAT_IDS")
    url = f"https://api.telegram.org/bot{token}/sendRichMessage"
    for name, html in (("全部正常", NORMAL), ("有项越线", HOT)):
        body = json.dumps({"chat_id": int(chat), "rich_message": {"html": html}}).encode()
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
