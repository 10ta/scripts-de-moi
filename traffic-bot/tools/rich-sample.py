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


def t(sec: int, fmt: str, fallback: str) -> str:
    return f'<tg-time unix="{int(time.time()) + sec}" format="{fmt}">{fallback}</tg-time>'


D, H = 86400, 3600
R = ' align="right"'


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


def details(cdt_open=False, d1_open=False, cdt_sum="剩 143 GB · 日均可用 5.7 GB", d1_write="2,208"):
    o = lambda x: "<details open>" if x else "<details>"
    return "".join([
        f"{o(cdt_open)}<summary>🛡 <b>阿里云 CDT</b> · {cdt_sum}</summary>"
        f"<p>熔断线 160 GB（关机）· 距熔断 103 GB<br>launch-advisor · Running · 有公网 IP · 速率 0.18 GB/h"
        f"<br>本月应付 0.35 / 熔断 2 USD（账单延迟几小时）<br>🔄 {t(18 * D, 'r', '18天后')}重置</p></details>",
        f"<details><summary>🖥 <b>BWH</b> · 剩 1643 GB · 日均可用 117 GB</summary>"
        f"<p>🔄 {t(14 * D, 'r', '14天后')}重置（{t(14 * D, 'DT', '12月27日 07:52')}）</p></details>",
        "<details><summary>🌐 <b>CloudFront</b> · 2 个分发 · 预计月底 114 GB / 1.18M 次</summary>"
        f"<p>日均可用 54.2 GB / 527.4K 次 · 🔄 {t(18 * D, 'r', '18天后')}</p></details>",
        "<details><summary>⚡ <b>Workers &amp; Pages</b> · 今日 1,214 · 账期 13.1K</summary>"
        f"<table compact><tr><th>Worker</th><th{R}>24h 调用</th><th{R}>CPU P90</th></tr>"
        f"<tr><td>sabonner</td><td{R}>1,466</td><td{R}>2 ms</td></tr>"
        f"<tr><td>sonde</td><td{R}>593</td><td{R}>3.8 ms</td></tr></table>"
        "<p>上限 10 ms/次 · Workers 888 + Pages 326 · 🔄 16小时后</p></details>",
        f"{o(d1_open)}<summary>🗄 <b>D1</b> · 3 个库 · 读 27.1K · 写 {d1_write}</summary>"
        f"<table compact><tr><th>库</th><th{R}>读</th><th{R}>写</th><th{R}>大小</th></tr>"
        f"<tr><td>sabonner</td><td{R}>14.8K</td><td{R}>105</td><td{R}>180 KB</td></tr>"
        f"<tr><td>sonde</td><td{R}>9,893</td><td{R}>2,103</td><td{R}>1.0 MB</td></tr>"
        f"<tr><td>passeur</td><td{R}>2,422</td><td{R}>0</td><td{R}>172 KB</td></tr></table>"
        "<p>超额当天查询报错，不扣费</p></details>",
        "<details><summary>📈 <b>CDN</b> · 本月 838.2K 次 · 9.95 GB</summary>"
        "<p>今日 27.6K 次 · 130.84 MB · 免费计划无上限</p></details>",
        "<details><summary>🔴 <b>Oracle</b> · 剩 9.88 TB</summary>"
        "<p>出站日均可用 548.72 GB · 🔄 18天后</p></details>",
    ])


FOOT = "<footer>无资源：Lightsail · R2 · 每 24 小时播报 · 告警线 80% / 95%</footer>"

NORMAL = "".join([
    "<h3>📊 定时播报</h3>",
    f"<p>✅ <b>全部正常</b> · 最高 阿里云 CDT <b>28.7%</b> · {t(0, 'wDT', '现在')}</p>",
    table([row("阿里云 CDT", "57.4 GB / 200 GB", "28.7%", "18天"), row("D1 写入", "2.2K / 100K", "2.2%", "16时")]),
    "<p>💰 本月账单 · AWS <b>$0.00</b> / 线 $1 · 阿里云 <b>0.35</b> / 熔断 2 USD</p>",
    "<p>🛡 CDT 守护中 · 距熔断 <b>103 GB</b> · 实例 Running</p>",
    "<hr/>", details(), FOOT,
])

HOT = "".join([
    "<h3>🔥 定时播报 · 2 项需要关注</h3>",
    f"<p>{t(0, 'wDT', '现在')}</p>",
    "<blockquote><b>阿里云 CDT 96.1%</b> · 距熔断 2.2 GB，今晚可能关机"
    "<br><b>D1 写入 83.0%</b> · 16 小时后重置</blockquote>",
    table([row("阿里云 CDT", "192.2 GB / 200 GB", "96.1%", "18天", hot=True),
           row("D1 写入", "83K / 100K", "83.0%", "16时", hot=True)]),
    "<p>💰 本月账单 · AWS <b>$0.00</b> / 线 $1 · 阿里云 <b>1.62</b> / 熔断 2 USD</p>",
    "<p>🛡 CDT 守护中 · 距熔断 <b>2.2 GB</b> · 实例 Running</p>",
    "<hr/>", details(cdt_open=True, d1_open=True, cdt_sum="剩 7.8 GB · 日均可用 0.1 GB", d1_write="83K"), FOOT,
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
