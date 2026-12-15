#!/usr/bin/env python3
"""流量监控 Telegram Bot：BWH + AWS Lightsail + AWS CloudFront + AWS 账单 + Cloudflare(Workers/Pages、R2、D1、CDN) + Oracle Cloud
                         + 阿里云 CDT

依赖：pip install "python-telegram-bot[job-queue]" boto3 requests oci

全部配置来自环境变量（systemd 部署时见 /etc/traffic-bot.env），必填：
  BOT_TOKEN、ALLOWED_CHAT_IDS
选填：AWS_ACCESS_KEY / AWS_SECRET_KEY、BWH_API_KEY / BWH_VEID、
      CLOUDFLARE_API_TOKEN / CLOUDFLARE_ACCOUNT_ID（填了才会查询并显示 Cloudflare）
      OCI_TENANCY / OCI_USER / OCI_FINGERPRINT / OCI_KEY_FILE / OCI_REGION（填了才会查询并显示 Oracle）
      CDT_STATE_PATH（默认 /var/lib/cdt-guard/state.json，文件存在才显示阿里云 CDT；
                      数据由同机的 cdt-guard 写入，bot 不需要阿里云 AK）
"""
import asyncio
import calendar
import html
import json
import logging
import math
import os
import re
import time
import warnings
from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone
from functools import wraps
from zoneinfo import ZoneInfo

import boto3
import requests
from botocore.config import Config
from telegram import Update
from telegram.constants import ParseMode
from telegram.error import BadRequest, TelegramError
from telegram.ext import Application, CommandHandler, ContextTypes

# ---------------------------------------------------------------- 配置
BOT_TOKEN = os.getenv("BOT_TOKEN", "")
AWS_ACCESS_KEY = os.getenv("AWS_ACCESS_KEY", "")  # 留空则走 boto3 默认凭证链
AWS_SECRET_KEY = os.getenv("AWS_SECRET_KEY", "")
BWH_API_KEY = os.getenv("BWH_API_KEY", "")
BWH_VEID = os.getenv("BWH_VEID", "")

BWH_TOTAL_GB = float(os.getenv("BWH_TOTAL_GB", "2000"))
BWH_NAME = os.getenv("BWH_NAME", "")  # Sonde 面板上的名称（如 Megabox）；留空则用 API 返回的套餐名，再没有就是 VPS
LIGHTSAIL_REGION = os.getenv("LIGHTSAIL_REGION", "ap-northeast-1")
# AWS 账单（CloudWatch 账单指标，需在 Billing preferences 开启 Receive CloudWatch Billing Alerts）
AWS_BILL = os.getenv("AWS_BILL", "1") not in ("0", "false", "no", "")
AWS_BILL_LIMIT_USD = float(os.getenv("AWS_BILL_LIMIT_USD", "1"))   # 本月账单越过它的 80%/95% 时告警，0 = 不告警
AWS_BILL_CACHE_MIN = float(os.getenv("AWS_BILL_CACHE_MIN", "60"))  # 账单数据每天只更新几次，不必每次都查

# CloudFront 免费额度（按 UTC 自然月）
CLOUDFRONT_LIMIT_GB = float(os.getenv("CLOUDFRONT_LIMIT_GB", "1024"))
CLOUDFRONT_LIMIT_REQUESTS = int(os.getenv("CLOUDFRONT_LIMIT_REQUESTS", "10000000"))

# Cloudflare（变量名与 wrangler 一致）
CLOUDFLARE_API_TOKEN = os.getenv("CLOUDFLARE_API_TOKEN", "")
CLOUDFLARE_ACCOUNT_ID = os.getenv("CLOUDFLARE_ACCOUNT_ID", "")
# 要统计 CDN 流量的域名 Zone ID，逗号分隔，每项可写成 "名称=ZoneID"。留空则自动列出账号下全部域名（需要 Zone Read 权限）
CLOUDFLARE_ZONES = os.getenv("CLOUDFLARE_ZONES", "")
CLOUDFLARE_PAGES_FUNCTIONS = os.getenv("CLOUDFLARE_PAGES_FUNCTIONS", "1") not in ("0", "false", "no", "")
# 账期起始日（UTC）：控制台 Workers & Pages → Usage 里显示 "Oct 8 - Nov 8" 就填 8，用来统计账期内的请求数 / CPU 时间
CLOUDFLARE_BILLING_DAY = min(max(int(os.getenv("CLOUDFLARE_BILLING_DAY", "8")), 1), 31)
CF_WORKERS_DAILY_LIMIT = int(os.getenv("CF_WORKERS_DAILY_LIMIT", "100000"))
# 每次调用的 CPU 上限（毫秒）：免费版 10ms（HTTP 请求和 Cron 都是），付费版默认 30 秒
CF_WORKERS_CPU_MS = float(os.getenv("CF_WORKERS_CPU_MS", "10"))
CF_R2_STORAGE_GB = float(os.getenv("CF_R2_STORAGE_GB", "10"))
CF_R2_CLASS_A = int(os.getenv("CF_R2_CLASS_A", "1000000"))
CF_R2_CLASS_B = int(os.getenv("CF_R2_CLASS_B", "10000000"))
# D1 免费额度：整个账号共享，每天 00:00 UTC 重置；存储为账号总量，单库另有 500MB 上限
CF_D1_ROWS_READ = int(os.getenv("CF_D1_ROWS_READ", "5000000"))
CF_D1_ROWS_WRITTEN = int(os.getenv("CF_D1_ROWS_WRITTEN", "100000"))
CF_D1_STORAGE_GB = float(os.getenv("CF_D1_STORAGE_GB", "5"))
CF_D1_DB_MAX_MB = float(os.getenv("CF_D1_DB_MAX_MB", "500"))

# Oracle Cloud（API Key 认证）。免费资源只能在 home region，所以只查一个区域
OCI_TENANCY = os.getenv("OCI_TENANCY", "")
OCI_USER = os.getenv("OCI_USER", "")
OCI_FINGERPRINT = os.getenv("OCI_FINGERPRINT", "")
OCI_KEY_FILE = os.getenv("OCI_KEY_FILE") or "/etc/traffic-bot/oci_api_key.pem"
OCI_REGION = os.getenv("OCI_REGION") or "ap-seoul-1"
OCI_EGRESS_LIMIT_TB = float(os.getenv("OCI_EGRESS_LIMIT_TB", "10"))       # 每月出站 10TB
# 闲置回收检测（默认关闭：不显示、不告警、也不查 CPU/网络指标）。设为 1 重新开启
OCI_IDLE_CHECK = os.getenv("OCI_IDLE_CHECK", "0") not in ("0", "false", "no", "")
OCI_IDLE_LINE = float(os.getenv("OCI_IDLE_LINE", "20"))   # Oracle 的回收线：7 天 CPU p95 / 网络 < 20%
OCI_IDLE_WARN = float(os.getenv("OCI_IDLE_WARN", "25"))   # CPU p95 低于它就提醒（比回收线高一点，留余量）

# 阿里云 CDT：只读 cdt-guard（scripts-de-moi/CDT-Management）每 5 分钟写出的状态快照
CDT_STATE_PATH = os.getenv("CDT_STATE_PATH", "/var/lib/cdt-guard/state.json")
CDT_STALE_MIN = float(os.getenv("CDT_STALE_MIN", "15"))  # 快照超过这么多分钟没更新就提醒（cdt-guard 可能停了）
CDT_TZ = ZoneInfo("Asia/Shanghai")
# /cdt hold|release 写的请求文件，cdt-guard（root）下一轮读取。bot 没有阿里云 AK，只能请求暂停/恢复自动开机
CDT_REQUEST_PATH = os.path.join(os.getenv("STATE_DIRECTORY", "."), "cdt-request.json")

# Sonde 面板（可选）：填了就在每次告警检查后上报一份用量（和 TG 消息一样脱敏），失败不影响 bot
SONDE_URL = os.getenv("SONDE_URL", "").rstrip("/")
SONDE_TOKEN = os.getenv("SONDE_TOKEN", "")  # CDT 免费额度按北京时间自然月重置

# 定时播报间隔（小时，0 = 关闭）
REPORT_INTERVAL_SEC = int(float(os.getenv("REPORT_INTERVAL_HOURS", "2")) * 3600)
REPORT_TZ = ZoneInfo(os.getenv("REPORT_TZ", "America/New_York"))  # 仅用于显示时间
# 报告样式：rich = Telegram rich message（总表 + 折叠块，Bot API 10.1+）；classic = 旧的 HTML 长消息。
# rich 发送失败（客户端 / 接口不支持）时自动退回 classic。告警推送始终是 classic
REPORT_STYLE = os.getenv("REPORT_STYLE", "rich").strip().lower()

# 告警：已用比例首次越过某个阈值时立刻推送；每个周期（天/月）每个阈值只推一次
ALERT_THRESHOLDS = sorted({float(x) for x in os.getenv("ALERT_THRESHOLDS", "80,95").split(",") if x.strip()})
ALERT_CHECK_SEC = max(int(float(os.getenv("ALERT_CHECK_MINUTES", "10")) * 60), 60)
# 单个来源最多查多久（秒）：超时的来源本轮显示「查询超时」，不拖住其他来源的报告和告警
PROVIDER_TIMEOUT_SEC = float(os.getenv("PROVIDER_TIMEOUT_SEC", "90"))
# 变化慢的数据缓存多久（分钟）：Cloudflare 账期累计用量、Oracle 的 compartment / 实例 / 网卡清单
SLOW_CACHE_MIN = float(os.getenv("SLOW_CACHE_MIN", "60"))
STATE_PATH = os.path.join(os.getenv("STATE_DIRECTORY", "."), "alerts.json")  # systemd 的 StateDirectory 会设置它

# 允许使用 bot 的 chat id，逗号分隔；留空 = 不限制（不推荐）
ALLOWED_CHAT_IDS = {
    int(x) for x in os.getenv("ALLOWED_CHAT_IDS", "").replace(" ", "").split(",") if x
}

# rich 消息走 do_api_request；editMessageText 在 PTB 里有同名方法会提示「请用 Bot.editMessageText」，但那个方法还不支持 rich_message
warnings.filterwarnings("ignore", message=r".*instead of 'Bot\.do_api_request")
logging.basicConfig(format="%(asctime)s - %(name)s - %(levelname)s - %(message)s", level=logging.INFO)
logging.getLogger("httpx").setLevel(logging.WARNING)  # httpx 的日志会带上 bot token
logger = logging.getLogger("traffic-bot")

BOTO_CFG = Config(connect_timeout=5, read_timeout=20, retries={"max_attempts": 3, "mode": "standard"})
HEX32 = re.compile(r"^[0-9a-fA-F]{32}$")
MONTHS = ("Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec")


# ---------------------------------------------------------------- 数据结构与工具函数
@dataclass
class Metric:
    """一个有额度的指标，用于告警"""
    key: str      # 稳定标识
    label: str    # 告警里显示的名字
    pct: float    # 已用百分比
    period: str   # 周期标识（天/月/重置时间），变化后告警记录自动清零
    detail: str   # 例如 "12,345 / 100,000"
    text: str = ""  # 自定义告警文本（如闲置提醒）；留空则用通用的"已用 x%"格式
    # 以下几项只给 Sonde 面板画「近 7 天的滚动 24 小时用量」和预算线用
    kind: str = "cycle"  # cycle = 周期内累计（按月 / 账期重置）；daily = 按天（UTC）重置的用量；size = 存储大小（不重置）
    days: float = 0      # cycle 的周期长度（天），面板据此算预算线「均匀用完时每天该用多少」
    limit: float = 0     # 额度的数值（和 unit 一起把百分比换算回用量）
    unit: str = ""       # GB / B / 次 / 行 / USD
    notify: bool = True  # False：只在报告和面板上显示，不按 80% / 95% 阈值推送告警（如 CPU P90 这种会在上限附近来回波动的即时值）
    # 以下三项给 rich 报告的总表：table 非空才进表（「57.4GB / 200GB」），short 是表里的短名，reset 是下次重置时刻
    table: str = ""
    short: str = ""
    reset: datetime = None


@dataclass
class Rich:
    """rich 报告里的一个来源：折叠块（摘要 → 键值表 → 明细表 → 补充段落 → 灰色说明），
    外加放到总表下面的行（top）和账单行里的片段（bill）。值都是拼好的 HTML，动态文本已 esc()"""
    icon: str
    name: str
    summary: str = ""
    kv: list = field(default_factory=list)      # [(名称, 值)]
    grids: list = field(default_factory=list)   # [(表头元组, [行元组, ...])]
    lines: list = field(default_factory=list)   # 补充段落（警告、提示）
    note: str = ""
    top: list = field(default_factory=list)
    bill: str = ""
    empty: bool = False   # 没有资源：只在页脚「无资源」里列个名字
    error: str = ""       # 查询失败：折叠块里放失败原因
    metrics: list = field(default_factory=list)  # 属于这一块的指标（判断要不要默认展开）


@dataclass
class Section:
    text: str
    metrics: list = field(default_factory=list)
    name: str = ""  # 来源名，collect_sections 填写（Sonde 面板用）
    group: str = ""  # Sonde 面板上的第一层名称（厂商），如 AWS、Cloudflare
    label: str = ""  # Sonde 面板上的第二层名称；查询函数可以自己定（如 BWH 的套餐名），否则用 PROVIDERS 里的
    empty: bool = False  # 没有任何实例 / 资源（Sonde 面板上不显示这张卡）
    parts: list = field(default_factory=list)  # 拆成几张卡上报：[{name, text, metrics, empty, sub, detail, notes}]，目前只有 Cloudflare 用
    bill: dict = None  # 本月已产生的费用（Sonde 顶部汇总用）：{name, amount, currency, tz, ts}
    # Sonde 卡片的三层：指标（metrics，画成进度条）→ 明细（detail，组成上面那些数的各部分，放引用块）
    # → 状态（notes，重置时间、日均可用、数据时间、提示）。都是 TG 同款的 HTML 行，和 text 分开给，面板不用再解析 text
    sub: str = ""
    detail: list = field(default_factory=list)
    notes: list = field(default_factory=list)
    rich: list = field(default_factory=list)  # rich 报告的折叠块（Cloudflare 一个来源有好几块）


def aws_client(service: str, region: str):
    return boto3.client(
        service,
        region_name=region,
        aws_access_key_id=AWS_ACCESS_KEY or None,
        aws_secret_access_key=AWS_SECRET_KEY or None,
        config=BOTO_CFG,
    )


def month_start(dt: datetime) -> datetime:
    return datetime(dt.year, dt.month, 1, tzinfo=timezone.utc)


def next_month_start(dt: datetime) -> datetime:
    return datetime(dt.year + (dt.month == 12), dt.month % 12 + 1, 1, tzinfo=timezone.utc)


def cycle_days(end: datetime) -> float:
    """按月重置的周期长度（天）：从上个月同一天同一时刻到 end"""
    y, m = (end.year - 1, 12) if end.month == 1 else (end.year, end.month - 1)
    start = end.replace(year=y, month=m, day=min(end.day, calendar.monthrange(y, m)[1]))
    return round((end - start).total_seconds() / 86400, 3)


def billing_period(now: datetime, day: int):
    """Cloudflare 账期 [起, 止)：每月 day 号 0 点（UTC）切换；短月份自动取当月最后一天"""
    def at(y: int, m: int) -> datetime:
        return datetime(y, m, min(day, calendar.monthrange(y, m)[1]), tzinfo=timezone.utc)

    y, m = now.year, now.month
    start = at(y, m)
    if start > now:
        y, m = (y - 1, 12) if m == 1 else (y, m - 1)
        start = at(y, m)
    ny, nm = (y + 1, 1) if m == 12 else (y, m + 1)
    return start, at(ny, nm)


def status_icon(pct: float) -> str:
    """已用比例 -> 状态图标"""
    if pct >= 95:
        return "🚨"
    if pct >= 80:
        return "⚠️"
    return "✅"


def fmt_bytes(n: float) -> str:
    """十进制单位，和 Cloudflare 控制台一致"""
    n = float(n)
    for unit in ("B", "KB", "MB", "GB"):
        if n < 1000:
            return f"{n:.0f}{unit}" if unit == "B" else f"{n:.2f}".rstrip("0").rstrip(".") + unit
        n /= 1000
    return f"{n:.2f}".rstrip("0").rstrip(".") + "TB"


def fmt_num(n: float) -> str:
    """次数的紧凑写法：999 / 12.3K / 1.06M"""
    n = float(n)
    if n < 1e4:
        return f"{n:,.0f}"
    if n < 999_950:
        return f"{n / 1e3:.1f}".rstrip("0").rstrip(".") + "K"
    return f"{n / 1e6:.2f}".rstrip("0").rstrip(".") + "M"


def fmt_gb(n: float) -> str:
    """GB 数值：小于 100 保留一位小数，否则取整"""
    return f"{n:.1f}GB" if n < 100 else f"{n:.0f}GB"


def fmt_ms(us: float) -> str:
    """微秒 -> 毫秒 / 秒"""
    ms = float(us) / 1000
    if ms <= 0:
        return "0ms"
    if ms < 1000:
        return f"{ms:.2f}".rstrip("0").rstrip(".") + "ms"
    return f"{ms / 1000:.2f}".rstrip("0").rstrip(".") + "s"


def fmt_date(dt: datetime) -> str:
    """Nov.1 形式；不用 strftime('%b')，避免受系统语言环境影响"""
    return f"{MONTHS[dt.month - 1]}.{dt.day}"


_slow_cache = {}  # key -> (monotonic 时间, 值)


def cached(key: str, fn):
    """变化慢的数据缓存 SLOW_CACHE_MIN 分钟；fn 抛异常时不缓存"""
    hit = _slow_cache.get(key)
    if hit and time.monotonic() - hit[0] < SLOW_CACHE_MIN * 60:
        return hit[1]
    val = fn()
    _slow_cache[key] = (time.monotonic(), val)
    return val


def bar(pct: float, width: int = 10) -> str:
    filled = min(width, max(0, round(pct / 100 * width)))
    return "▰" * filled + "▱" * (width - filled)


# ---- Telegram HTML 排版。约定：所有动态文本都经过 esc() 转义，拼出来的行本身就是 HTML
def esc(x) -> str:
    return html.escape(str(x), quote=False)


def hdr(title: str, sub: str = "") -> str:
    """区块标题：粗体 + 斜体副标题"""
    return f"<b>{esc(title)}</b>" + (f"  <i>{esc(sub)}</i>" if sub else "")


def bq(lines: list, expandable: bool = False) -> str:
    """引用块（左侧竖条），放最重要的数字；expandable=True 时默认折叠，点开才看"""
    lines = [x for x in lines if x is not None]
    if not lines:
        return ""
    tag = "blockquote expandable" if expandable else "blockquote"
    return f"<{tag}>" + "\n".join(lines) + "</blockquote>"


# ---- 脱敏：TG 消息里不出现 IP、网址、域名。实例/分发等只用它们自己的名字区分
_RE_URL = re.compile(r"[a-zA-Z][a-zA-Z0-9+.-]*://[^\s<>\"）)]*")
_RE_IP = re.compile(r"\b(?:\d{1,3}\.){3}\d{1,3}(?:/\d{1,2})?\b|\b(?:[0-9a-fA-F]{1,4}:){3,7}[0-9a-fA-F]{1,4}\b")
_RE_HOST = re.compile(r"\b(?:[a-zA-Z0-9-]+\.)+(?:com|net|org|xyz|io|dev|app|cn|me|top|cc|co|info|cloud|site|tech|link|one"
                      r"|uk|jp|kr|hk|tw|us|de|fr)\b")


def looks_like_host(x: str) -> bool:
    return bool(_RE_HOST.fullmatch(x.strip()) or _RE_IP.fullmatch(x.strip()))


def scrub(text: str) -> str:
    """发送前的兜底：错误信息等里漏出来的 IP、网址、域名一律替换掉"""
    for rx in (_RE_URL, _RE_IP, _RE_HOST):
        text = rx.sub("***", text)
    return text


def err(msg: str) -> str:
    return f"❌ <b>{esc(msg)}</b>"


def quota(name: str, pct: float, used: str, total: str, remain: str) -> list:
    """统一的额度展示：两行，已用比例 + 已用/总量 + 剩余。越线时百分比加下划线更醒目"""
    p = f"<b>{pct:.1f}%</b>"
    if pct >= 80:
        p = f"<u>{p}</u>"
    return [f"{status_icon(pct)} <b>{esc(name)}</b>  {bar(pct)}  {p}",
            f"└ <code>{esc(used)}</code> / {esc(total)} · 剩 <b>{esc(remain)}</b>"]


def fmt_dt(dt: datetime) -> str:
    """Oct.27 22:59:59 —— 重置时刻精确到秒（按 dt 自带的时区显示）"""
    return f"{fmt_date(dt)} {dt:%H:%M:%S}"


def fmt_reset(dt: datetime) -> str:
    """距重置还有多久"""
    hours = (dt - datetime.now(timezone.utc)).total_seconds() / 3600
    return f"{hours:.0f}小时" if hours < 48 else f"{math.ceil(hours / 24)}天"


def rtime(dt: datetime) -> str:
    """rich 报告里的重置时刻：12-27 07:52 · 14天后（按 REPORT_TZ 显示）"""
    return f"{dt.astimezone(REPORT_TZ):%m-%d %H:%M} · {fmt_reset(dt)}后"


_RE_UNIT = re.compile(r"(\d)(TB|GB|MB|KB|B|ms)(?![A-Za-z])")


def sp(x: str) -> str:
    """rich 报告里数字和单位之间加空格：57.4GB → 57.4 GB（只认字节和毫秒单位，次数的 K / M 不动）"""
    return _RE_UNIT.sub(r"\1 \2", x)


# ---------------------------------------------------------------- BWH
def get_bwh_data() -> Section:
    try:
        resp = requests.get(
            "https://api.64clouds.com/v1/getServiceInfo",
            params={"veid": BWH_VEID, "api_key": BWH_API_KEY},
            timeout=10,
        )
        resp.raise_for_status()
        data = resp.json()
        if data.get("error") not in (0, None):
            return Section(hdr("🖥 BWH") + "\n" + err(f"接口返回错误：{data.get('message', data.get('error'))}"))

        used_gb = data["data_counter"] / 1024**3
        remain_gb = max(BWH_TOTAL_GB - used_gb, 0)
        reset_ts = data["data_next_reset"]
        reset_dt = datetime.fromtimestamp(reset_ts, timezone.utc)
        remain_days = max(math.ceil((reset_ts - time.time()) / 86400), 1)
        pct = used_gb / BWH_TOTAL_GB * 100

        reset_line = (f"🔄 {fmt_reset(reset_dt)}后重置 <i>({fmt_dt(reset_dt.astimezone(REPORT_TZ))})</i> · "
                      f"日均可用 <b>{fmt_gb(remain_gb / remain_days)}</b>")
        lines = [hdr("🖥 BWH", "本周期"),
                 bq(quota("流量", pct, fmt_gb(used_gb), fmt_gb(BWH_TOTAL_GB), fmt_gb(remain_gb))),
                 reset_line]
        metric = Metric("bwh", "BWH 流量", pct, str(reset_ts), f"{used_gb:.1f} / {BWH_TOTAL_GB:.0f}GB",
                        days=cycle_days(reset_dt), limit=BWH_TOTAL_GB, unit="GB",
                        table=f"{fmt_gb(used_gb)} / {fmt_gb(BWH_TOTAL_GB)}", short="BWH 流量", reset=reset_dt)
        daily = fmt_gb(remain_gb / remain_days)
        rich = Rich("🖥", "BWH", f"剩 {fmt_gb(remain_gb)} · 日均可用 {daily}",
                    kv=[("已用", f"{fmt_gb(used_gb)} / {fmt_gb(BWH_TOTAL_GB)}"), ("剩余", fmt_gb(remain_gb)),
                        ("日均可用", daily), ("重置", rtime(reset_dt))])
        sec = Section("\n".join(lines), [metric], sub="本周期", notes=[reset_line], rich=[rich])
        sec.label = BWH_NAME or str(data.get("plan") or "").strip()[:24] or "VPS"
        return sec
    except Exception as e:
        # 异常信息里可能带有含 api_key 的 URL，必须脱敏后再记录/回显
        safe = str(e).replace(BWH_API_KEY, "***") if BWH_API_KEY else str(e)
        logger.error("BWH 查询失败: %s", safe)
        return Section(hdr("🖥 BWH") + "\n" + err(f"查询失败：{type(e).__name__}"))


# ---------------------------------------------------------------- AWS Lightsail
def get_aws_data() -> Section:
    """Lightsail 本月流量（入+出），按 UTC 自然月重置"""
    try:
        client = aws_client("lightsail", LIGHTSAIL_REGION)
        now = datetime.now(timezone.utc)
        start, next_reset = month_start(now), next_month_start(now)

        instances, token = [], None
        while True:
            resp = client.get_instances(**({"pageToken": token} if token else {}))
            instances += resp.get("instances", [])
            token = resp.get("nextPageToken")
            if not token:
                break
        if not instances:
            return Section(hdr("☁️ Lightsail") + "\n无活跃实例（若有实例，请检查 <code>LIGHTSAIL_REGION</code>）", empty=True)

        remain_days = max(math.ceil((next_reset - now).total_seconds() / 86400), 1)

        def metric_sum(name: str, metric: str) -> float:
            res = client.get_instance_metric_data(
                instanceName=name, metricName=metric, period=86400,
                startTime=start, endTime=now, unit="Bytes", statistics=["Sum"],
            )
            return sum(p.get("Sum", 0) for p in res.get("metricData", []))

        lines, metrics, detail, daily = [hdr("☁️ Lightsail", "本月")], [], [], []
        rows = []  # rich：每台一行
        for inst in instances:
            name = inst["name"]
            quota_gb = inst["networking"]["monthlyTransfer"]["gbPerMonthAllocated"]
            used_gb = (metric_sum(name, "NetworkIn") + metric_sum(name, "NetworkOut")) / 1024**3
            if not quota_gb:
                lines.append(f"<b>{esc(name)}</b>：已用 <b>{fmt_gb(used_gb)}</b>（无额度信息）")
                detail.append(f"🖥 <b>{esc(name)}</b> · 已用 <b>{fmt_gb(used_gb)}</b> · 无额度信息")
                rows.append((esc(name), fmt_gb(used_gb), "无额度信息"))
                continue
            remain_gb = max(quota_gb - used_gb, 0)
            pct = used_gb / quota_gb * 100
            lines.append(bq(quota(name, pct, fmt_gb(used_gb), fmt_gb(quota_gb), fmt_gb(remain_gb))
                            + [f"└ 日均可用 <b>{fmt_gb(remain_gb / remain_days)}</b>"]))
            metrics.append(Metric(f"lightsail:{name}", f"Lightsail {name} 流量", pct,
                                  now.strftime("%Y-%m"), f"{used_gb:.1f} / {quota_gb}GB",
                                  days=(next_reset - start).days, limit=float(quota_gb), unit="GB",
                                  table=f"{fmt_gb(used_gb)} / {fmt_gb(quota_gb)}", short=f"LS {name}",
                                  reset=next_reset))
            daily.append((name, fmt_gb(remain_gb / remain_days)))
            rows.append((esc(name), f"{fmt_gb(used_gb)} / {fmt_gb(quota_gb)}", fmt_gb(remain_gb / remain_days)))
        reset_line = f"🔄 {fmt_reset(next_reset)}后重置 <i>({fmt_dt(next_reset)})</i>"
        lines.append(reset_line)
        if len(daily) == 1:  # 只有一台：日均可用并进重置那一行
            notes = [f"{reset_line} · 日均可用 <b>{daily[0][1]}</b>"]
        else:
            notes = [reset_line] + [f"📅 <b>{esc(n)}</b> 日均可用 <b>{v}</b>" for n, v in daily]
        rich = Rich("☁️", "Lightsail", f"{len(rows)} 台 · {fmt_reset(next_reset)}后重置",
                    grids=[(("实例", "已用 / 额度", "日均可用"), rows)], kv=[("重置", rtime(next_reset))])
        return Section("\n".join(lines), metrics, sub="本月", detail=detail, notes=notes, rich=[rich])
    except Exception as e:
        logger.exception("AWS 查询失败")
        return Section(hdr("☁️ Lightsail") + "\n" + err(f"查询失败：{type(e).__name__}: {e}"))


# ---------------------------------------------------------------- AWS CloudFront
def get_cloudfront_data() -> Section:
    """CloudFront 本月（UTC）所有 Distribution 的出流量与请求数合计"""
    try:
        now = datetime.now(timezone.utc)
        start, next_reset = month_start(now), next_month_start(now)

        # CloudFront 是全局服务，指标只存在于 us-east-1
        cf = aws_client("cloudfront", "us-east-1")
        dist_ids = []
        for page in cf.get_paginator("list_distributions").paginate():
            dist_ids += [d["Id"] for d in page.get("DistributionList", {}).get("Items", [])]
        if not dist_ids:
            return Section(hdr("🌐 CloudFront") + "\n没有找到任何 Distribution", empty=True)

        cw = aws_client("cloudwatch", "us-east-1")
        totals = {"Requests": 0.0, "BytesDownloaded": 0.0}

        # 用 GetMetricStatistics 而不是 GetMetricData：前者算在 CloudWatch 每月 100 万次免费 API 请求里，
        # 后者按"请求的指标数"收费（$0.01 / 1000 个），每 10 分钟查一次一个月也会产生几美分
        for dist_id in dist_ids:
            for metric in totals:
                resp = cw.get_metric_statistics(
                    Namespace="AWS/CloudFront", MetricName=metric,
                    Dimensions=[{"Name": "DistributionId", "Value": dist_id}, {"Name": "Region", "Value": "Global"}],
                    StartTime=start, EndTime=now, Period=86400, Statistics=["Sum"],
                )
                totals[metric] += sum(p.get("Sum", 0) for p in resp.get("Datapoints", []))

        used_gb = totals["BytesDownloaded"] / 1024**3
        used_req = totals["Requests"]
        gb_pct = used_gb / CLOUDFRONT_LIMIT_GB * 100
        req_pct = used_req / CLOUDFRONT_LIMIT_REQUESTS * 100

        remain_days = max(math.ceil((next_reset - now).total_seconds() / 86400), 1)
        remain_gb = max(CLOUDFRONT_LIMIT_GB - used_gb, 0)
        remain_req = max(CLOUDFRONT_LIMIT_REQUESTS - used_req, 0)

        # 按本月已过时间线性外推月底用量（第 1 天数据太少，不外推）
        elapsed = (now - start).total_seconds()
        month_sec = (next_reset - start).total_seconds()
        reset_line = (f"🔄 {fmt_reset(next_reset)}后重置 <i>({fmt_dt(next_reset)})</i> · "
                      f"日均可用 <b>{fmt_gb(remain_gb / remain_days)}</b> / <b>{fmt_num(remain_req / remain_days)}</b>次")
        sub = f"本月 · {len(dist_ids)} 个分发"
        lines = [hdr("🌐 CloudFront", sub),
                 bq(quota("流量", gb_pct, fmt_gb(used_gb), fmt_gb(CLOUDFRONT_LIMIT_GB), fmt_gb(remain_gb))
                    + quota("请求", req_pct, fmt_num(used_req), fmt_num(CLOUDFRONT_LIMIT_REQUESTS),
                            fmt_num(remain_req))),
                 reset_line]
        notes = [reset_line]
        kv = [("流量", f"{fmt_gb(used_gb)} / {fmt_gb(CLOUDFRONT_LIMIT_GB)}"),
              ("请求", f"{fmt_num(used_req)} / {fmt_num(CLOUDFRONT_LIMIT_REQUESTS)}"),
              ("日均可用", f"{fmt_gb(remain_gb / remain_days)} · {fmt_num(remain_req / remain_days)} 次")]
        summary = f"剩 {fmt_gb(remain_gb)} · {fmt_num(remain_req)} 次"
        if elapsed >= 86400:  # 第 1 天数据太少，不外推
            k = month_sec / elapsed
            proj = used_gb * k / CLOUDFRONT_LIMIT_GB * 100
            warn = " ⚠️ <u>会超额</u>" if proj >= 100 else ""
            lines.append(f"📈 预计月底 <b>{fmt_gb(used_gb * k)}</b> / {fmt_num(used_req * k)}次{warn}")
            notes.append(lines[-1])
            summary = f"预计月底 {fmt_gb(used_gb * k)} · {fmt_num(used_req * k)} 次" + (" ⚠️" if warn else "")
            kv.append(("预计月底", f"{fmt_gb(used_gb * k)} · {fmt_num(used_req * k)} 次{warn}"))
        kv.append(("重置", rtime(next_reset)))
        text = "\n".join(lines)
        period = now.strftime("%Y-%m")
        days = (next_reset - start).days
        metrics = [
            Metric("cloudfront:gb", "CloudFront 出流量", gb_pct, period,
                   f"{used_gb:.1f} / {CLOUDFRONT_LIMIT_GB:.0f}GB", days=days, limit=CLOUDFRONT_LIMIT_GB, unit="GB",
                   table=f"{fmt_gb(used_gb)} / {fmt_gb(CLOUDFRONT_LIMIT_GB)}", short="CF 流量", reset=next_reset),
            Metric("cloudfront:req", "CloudFront 请求数", req_pct, period,
                   f"{used_req:,.0f} / {CLOUDFRONT_LIMIT_REQUESTS:,}", days=days,
                   limit=CLOUDFRONT_LIMIT_REQUESTS, unit="次",
                   table=f"{fmt_num(used_req)} / {fmt_num(CLOUDFRONT_LIMIT_REQUESTS)}", short="CF 请求",
                   reset=next_reset),
        ]
        rich = Rich("🌐", "CloudFront", summary, kv=kv, note=f"{len(dist_ids)} 个分发")
        return Section(text, metrics, sub=sub, notes=notes, rich=[rich])
    except Exception as e:
        logger.exception("CloudFront 查询失败")
        return Section(hdr("🌐 CloudFront") + "\n" + err(f"查询失败：{type(e).__name__}: {e}"))


# ---------------------------------------------------------------- AWS 账单
_bill_cache = {"ts": 0.0, "section": None}


def get_aws_bill_data() -> Section:
    """本月预估账单（总额 + 按服务的收费项目），来自 CloudWatch 的 AWS/Billing 指标。
    只用 ListMetrics / GetMetricStatistics，属于 CloudWatch 免费 API 请求；不用 Cost Explorer（每次调用 $0.01）。
    账单数据 AWS 每天只更新几次，所以结果缓存 AWS_BILL_CACHE_MIN 分钟"""
    if _bill_cache["section"] and time.monotonic() - _bill_cache["ts"] < AWS_BILL_CACHE_MIN * 60:
        return _bill_cache["section"]
    title = hdr("💵 AWS 账单", "本月预估")
    try:
        now = datetime.now(timezone.utc)
        start = month_start(now)
        cw = aws_client("cloudwatch", "us-east-1")  # 账单指标只在 us-east-1

        metrics = []
        for page in cw.get_paginator("list_metrics").paginate(Namespace="AWS/Billing", MetricName="EstimatedCharges"):
            metrics += page.get("Metrics", [])
        if not metrics:
            hint = ("❔ 没有账单数据。到 Billing → Billing preferences → Alert preferences "
                    "勾选 <b>Receive CloudWatch Billing Alerts</b>，约 15 分钟后生效")
            sec = Section(f"{title}\n{hint}", sub="本月预估", notes=[hint],
                          rich=[Rich("💵", "AWS 账单", "没有账单数据", lines=[hint])])
            _bill_cache.update(ts=time.monotonic(), section=sec)
            return sec

        def latest(dims: list):
            """本月最新一个数据点（月初 AWS 会把值清零重新累计）；本月还没数据时返回 (None, 0)"""
            resp = cw.get_metric_statistics(
                Namespace="AWS/Billing", MetricName="EstimatedCharges", Dimensions=dims,
                StartTime=start, EndTime=now, Period=21600, Statistics=["Maximum"],
            )
            pts = resp.get("Datapoints", [])
            if not pts:
                return None, 0.0
            p = max(pts, key=lambda x: x["Timestamp"])
            return p["Timestamp"], float(p["Maximum"])

        total, total_ts, items = None, None, []
        for m in metrics:
            dims = {d["Name"]: d["Value"] for d in m.get("Dimensions", [])}
            if dims.get("Currency", "USD") != "USD":
                continue
            ts, val = latest(m["Dimensions"])
            if "ServiceName" in dims:
                if val >= 0.005:  # 只列出有费用的服务
                    items.append((dims["ServiceName"], val))
            elif "LinkedAccount" not in dims:
                total, total_ts = val, ts

        if total is None:
            total = sum(v for _, v in items)
        box = [f"💰 总额 <b>USD {total:.2f}</b>"]
        if items:
            box += [f"└ {esc(name)} · <code>USD {val:.2f}</code>" for name, val in sorted(items, key=lambda x: -x[1])]
        else:
            box.append("└ 没有收费项目")
        lines = [title, bq(box)]
        # 面板：总额已经是上面那条「本月账单」，明细只放各项服务；没设告警线（没有那条）时总额放进状态行
        detail = [f"🧾 {esc(name)} · <code>USD {val:.2f}</code>" for name, val in sorted(items, key=lambda x: -x[1])] \
            or ["没有收费项目"]
        notes = [] if AWS_BILL_LIMIT_USD > 0 else [f"💰 总额 <b>USD {total:.2f}</b> <i>· 没设告警线</i>"]

        metrics_out = []
        if AWS_BILL_LIMIT_USD > 0:
            pct = total / AWS_BILL_LIMIT_USD * 100
            lines.append(f"🛡 告警线 USD {AWS_BILL_LIMIT_USD:g} · 已到 {status_icon(pct)} <b>{pct:.0f}%</b>")
            metrics_out.append(Metric("aws:bill", "AWS 本月账单", pct, now.strftime("%Y-%m"),
                                      f"USD {total:.2f} / {AWS_BILL_LIMIT_USD:g}",
                                      days=(next_month_start(now) - start).days, limit=AWS_BILL_LIMIT_USD, unit="USD"))
        if total_ts:
            lines.append(f"<i>🕒 数据时间 {fmt_date(total_ts.astimezone(REPORT_TZ))} "
                         f"{total_ts.astimezone(REPORT_TZ):%H:%M} · 税前预估，AWS 每天更新几次</i>")
            notes.append(f"🕒 数据时间 {fmt_date(total_ts.astimezone(REPORT_TZ))} "
                         f"{total_ts.astimezone(REPORT_TZ):%H:%M} <i>· 税前预估，AWS 每天更新几次</i>")
        bill = f"AWS <b>${total:.2f}</b>" + (f" / 线 ${AWS_BILL_LIMIT_USD:g}" if AWS_BILL_LIMIT_USD > 0 else "")
        kv = [(esc(name), f"${val:.2f}") for name, val in sorted(items, key=lambda x: -x[1])] or [("收费项目", "没有")]
        note = "税前预估，AWS 每天更新几次"
        if total_ts:
            note = f"数据时间 {total_ts.astimezone(REPORT_TZ):%m-%d %H:%M} · {note}"
        summary = f"本月 ${total:.2f}" + (f" · 告警线 ${AWS_BILL_LIMIT_USD:g}" if AWS_BILL_LIMIT_USD > 0 else "")
        rich = Rich("💵", "AWS 账单", summary, kv=kv, note=note, bill=bill)
        sec = Section("\n".join(lines), metrics_out, sub="本月预估", detail=detail, notes=notes, rich=[rich],
                      bill={"name": "AWS", "amount": round(float(total), 4), "currency": "USD", "tz": "UTC",
                            "ts": int(total_ts.timestamp()) if total_ts else int(now.timestamp())})
        _bill_cache.update(ts=time.monotonic(), section=sec)
        return sec
    except Exception as e:
        logger.exception("AWS 账单查询失败")
        hint = "（IAM 策略需要 cloudwatch:ListMetrics 和 cloudwatch:GetMetricStatistics）" \
            if "AccessDenied" in str(e) else ""
        return Section(f"{title}\n" + err(f"查询失败：{type(e).__name__}: {e}") + esc(hint))


# ---------------------------------------------------------------- Cloudflare
CF_GQL_URL = "https://api.cloudflare.com/client/v4/graphql"
CF_API_URL = "https://api.cloudflare.com/client/v4"

# R2 操作分类（来自官方定价页）。DeleteObject 等免费操作不计入
R2_CLASS_A = {
    "ListBuckets", "PutBucket", "ListObjects", "PutObject", "CopyObject", "CompleteMultipartUpload",
    "CreateMultipartUpload", "LifecycleStorageTierTransition", "ListMultipartUploads", "UploadPart",
    "UploadPartCopy", "ListParts", "PutBucketEncryption", "PutBucketCors", "PutBucketLifecycleConfiguration",
}
R2_CLASS_B = {
    "HeadBucket", "HeadObject", "GetObject", "UsageSummary", "GetBucketEncryption", "GetBucketLocation",
    "GetBucketCors", "GetBucketLifecycleConfiguration",
}
R2_FREE = {"DeleteObject", "DeleteBucket", "AbortMultipartUpload"}

# __FIELDS__ 先试 "requests cpuTimeUs"，该字段不存在时退回 "requests"
Q_WORKERS = """query { viewer { accounts(filter: {accountTag: "__ACC__"}) {
  workersInvocationsAdaptive(limit: 10000, filter: {datetime_geq: "__START__", datetime_leq: "__END__"}) {
    sum { __FIELDS__ }
    dimensions { scriptName }
  } } } }"""

# 各 Worker 的健康状况，一次请求三段（GraphQL 别名）：近 24 小时 / 近 1 小时的调用次数、错误、子请求和 CPU 分位数，
# 以及近 24 小时按结果（status）分的次数。分位数单位是微秒
Q_WORKER_HEALTH = """query { viewer { accounts(filter: {accountTag: "__ACC__"}) {
  day: workersInvocationsAdaptive(limit: 1000, filter: {datetime_geq: "__DAY__", datetime_leq: "__END__"}) {
    sum { requests errors subrequests }
    quantiles { __Q__ }
    dimensions { scriptName }
  }
  hour: workersInvocationsAdaptive(limit: 1000, filter: {datetime_geq: "__HOUR__", datetime_leq: "__END__"}) {
    sum { requests }
    quantiles { __Q__ }
    dimensions { scriptName }
  }
  status: workersInvocationsAdaptive(limit: 1000, filter: {datetime_geq: "__DAY__", datetime_leq: "__END__"}) {
    sum { requests }
    dimensions { scriptName status }
  }
} } }"""

Q_PAGES = """query { viewer { accounts(filter: {accountTag: "__ACC__"}) {
  pagesFunctionsInvocationsAdaptiveGroups(limit: 10000, filter: {datetime_geq: "__START__", datetime_leq: "__END__"}) {
    sum { __FIELDS__ }
  } } } }"""

Q_R2_STORAGE = """query { viewer { accounts(filter: {accountTag: "__ACC__"}) {
  r2StorageAdaptiveGroups(limit: 10000, orderBy: [datetime_DESC], filter: {datetime_geq: "__START__", datetime_leq: "__END__"}) {
    max { payloadSize metadataSize objectCount }
    dimensions { datetime bucketName }
  } } } }"""

Q_R2_OPS = """query { viewer { accounts(filter: {accountTag: "__ACC__"}) {
  r2OperationsAdaptiveGroups(limit: 10000, filter: {datetime_geq: "__START__", datetime_leq: "__END__"}) {
    sum { requests }
    dimensions { __DIMS__ }
  } } } }"""

Q_ZONE_1D = """query { viewer { zones(filter: {zoneTag: "__ZONE__"}) {
  httpRequests1dGroups(limit: 40, filter: {date_geq: "__START__", date_leq: "__END__"}) {
    dimensions { date }
    sum { requests bytes }
  } } } }"""

Q_ZONE_ADAPTIVE = """query { viewer { zones(filter: {zoneTag: "__ZONE__"}) {
  httpRequestsAdaptiveGroups(limit: 1, filter: {datetime_geq: "__START__", datetime_leq: "__END__"}) {
    count
    sum { edgeResponseBytes }
  } } } }"""


Q_D1_USAGE = """query { viewer { accounts(filter: {accountTag: "__ACC__"}) {
  d1AnalyticsAdaptiveGroups(limit: 10000, filter: {date_geq: "__START__", date_leq: "__END__"}) {
    sum { readQueries writeQueries rowsRead rowsWritten }
    dimensions { databaseId }
  } } } }"""

Q_D1_STORAGE = """query { viewer { accounts(filter: {accountTag: "__ACC__"}) {
  d1StorageAdaptiveGroups(limit: 10000, filter: {date_geq: "__START__", date_leq: "__END__"}) {
    max { databaseSizeBytes }
    dimensions { date databaseId }
  } } } }"""


class CFError(Exception):
    pass


def cf_headers() -> dict:
    return {"Authorization": f"Bearer {CLOUDFLARE_API_TOKEN}"}


def cf_graphql(template: str, **params) -> dict:
    query = template
    for k, v in params.items():
        query = query.replace(f"__{k.upper()}__", str(v))
    try:
        resp = requests.post(CF_GQL_URL, json={"query": query}, headers=cf_headers(), timeout=20)
    except requests.RequestException as e:
        raise CFError(f"网络错误 {type(e).__name__}")
    try:
        body = resp.json()
    except ValueError:
        raise CFError(f"HTTP {resp.status_code}，返回内容不是 JSON")
    if body.get("errors"):
        raise CFError("; ".join(str(e.get("message", "?")) for e in body["errors"]))
    if resp.status_code != 200:
        raise CFError(f"HTTP {resp.status_code}")
    return body.get("data") or {}


def cf_account(data: dict) -> dict:
    accounts = (data.get("viewer") or {}).get("accounts") or []
    if not accounts:
        raise CFError("没有返回账号数据，请检查 Account ID 与 Token 的账号范围")
    return accounts[0]


def iso(dt: datetime) -> str:
    return dt.strftime("%Y-%m-%dT%H:%M:%SZ")


def cf_hint(msg: str) -> str:
    low = msg.lower()
    if "analytics.read" in low and "zone" in low:
        return "（Token 缺少 Zone → Analytics → Read 权限）"
    if any(w in low for w in ("authoriz", "authenticat", "permission", "forbidden", "not have access", "invalid")):
        return "（请检查 Token 权限与资源范围）"
    return ""


_no_cpu = set()  # 已确认不支持 cpuTimeUs 的数据集，之后直接只查 requests，不再每轮先失败一次


def cf_invocations(template: str, dataset: str, **params):
    """返回 (行列表, 是否带 CPU 时间)。优先同时取 cpuTimeUs；该字段不存在时退回只取 requests"""
    if dataset not in _no_cpu:
        try:
            return cf_account(cf_graphql(template, fields="requests cpuTimeUs", **params)).get(dataset) or [], True
        except CFError as e:
            if "cpuTimeUs" not in str(e):  # 不是字段不存在（网络、权限问题）：不记，下轮照常先试
                raise
            logger.info("%s 不支持 cpuTimeUs（%s），之后只查请求数", dataset, e)
            _no_cpu.add(dataset)
    return cf_account(cf_graphql(template, fields="requests", **params)).get(dataset) or [], False


def sum_field(rows: list, name: str) -> int:
    return sum(int((r.get("sum") or {}).get(name) or 0) for r in rows)


def cf_period_usage(now: datetime):
    """账期内（控制台 Usage 页 "Oct 8 - Nov 8" 那一栏）的 (起, 止, 请求数, CPU 微秒或 None)。
    要扫整个账期（最长 31 天）、变化又慢，所以缓存 SLOW_CACHE_MIN 分钟；换账期时自动重新查"""
    p_start, _ = billing_period(now, CLOUDFLARE_BILLING_DAY)
    return cached(f"cf_period:{p_start:%Y-%m-%d}", lambda: _cf_period_usage(now))


def _cf_period_usage(now: datetime):
    p_start, p_end = billing_period(now, CLOUDFLARE_BILLING_DAY)
    params = dict(acc=CLOUDFLARE_ACCOUNT_ID, start=iso(p_start), end=iso(now))
    datasets = [(Q_WORKERS, "workersInvocationsAdaptive")]
    if CLOUDFLARE_PAGES_FUNCTIONS:
        datasets.append((Q_PAGES, "pagesFunctionsInvocationsAdaptiveGroups"))
    req, cpu_us, cpu_known = 0, 0, True
    for template, dataset in datasets:
        try:
            rows, cpu_ok = cf_invocations(template, dataset, **params)
        except CFError as e:
            if dataset == "workersInvocationsAdaptive":
                raise
            logger.warning("账期内 Pages Functions 查询失败，未计入：%s", e)
            continue
        req += sum_field(rows, "requests")
        if cpu_ok:
            cpu_us += sum_field(rows, "cpuTimeUs")
        else:
            cpu_known = False
    return p_start, p_end, req, (cpu_us if cpu_known else None)


# 调用结果（status）里算作出错的：被平台终止（CPU / 内存等超限）和代码抛异常；客户端断开不算
STATUS_TEXT = {"exceededCpu": "超 CPU", "exceededResources": "超资源限制", "exceededMemory": "超内存",
               "scriptThrewException": "异常", "internalError": "平台内部错误"}


_p90_ok = True  # cpuTimeP90 字段可用；第一次查失败后改为 False


def cf_worker_health(now: datetime):
    """各 Worker 近 24 小时的 CPU 分位数、调用次数、子请求、出错次数。
    返回 (TG 行, 指标, 面板明细, 面板状态行, rich 明细表)；CPU P90 按脚本各一条指标（近 1 小时，调用太少时用近 24 小时），
    上限 CF_WORKERS_CPU_MS；被平台以超 CPU / 资源限制终止过的，另加一条提醒"""
    global _p90_ok
    params = dict(acc=CLOUDFLARE_ACCOUNT_ID, day=iso(now - timedelta(days=1)), hour=iso(now - timedelta(hours=1)), end=iso(now))
    gauge = "cpuTimeP90" if _p90_ok else "cpuTimeP99"
    if _p90_ok:
        try:
            acc = cf_account(cf_graphql(Q_WORKER_HEALTH, q="cpuTimeP50 cpuTimeP90 cpuTimeP99", **params))
        except CFError as e:  # 万一 P90 这个字段不存在：退回 P50 / P99，用 P99 比上限（更保守），之后不再试
            if "cpuTimeP90" not in str(e):  # 网络、权限这类问题照常抛出，下轮再试
                raise
            logger.info("cpuTimeP90 不可用（%s），之后改用 P99", e)
            _p90_ok, gauge = False, "cpuTimeP99"
    if not _p90_ok:
        acc = cf_account(cf_graphql(Q_WORKER_HEALTH, q="cpuTimeP50 cpuTimeP99", **params))
    gname = "P90" if gauge == "cpuTimeP90" else "P99"

    def by_script(rows):
        return {(r.get("dimensions") or {}).get("scriptName") or "?": r for r in rows or []}
    day, hour = by_script(acc.get("day")), by_script(acc.get("hour"))
    bad = {}  # 脚本 -> {status: 次数}
    for r in acc.get("status") or []:
        d = r.get("dimensions") or {}
        st = d.get("status") or ""
        if st in STATUS_TEXT:
            n = int((r.get("sum") or {}).get("requests") or 0)
            if n:
                bad.setdefault(d.get("scriptName") or "?", {})[st] = n

    today = now.strftime("%Y-%m-%d")
    ms = lambda us: float(us or 0) / 1000  # noqa: E731
    fmt = lambda v: f"{v:.1f}".rstrip("0").rstrip(".") if v < 100 else f"{v:.0f}"  # noqa: E731
    tg, metrics, detail, rows = [], [], [], []
    for name, r in sorted(day.items(), key=lambda kv: -int((kv[1].get("sum") or {}).get("requests") or 0))[:6]:
        sm, q = r.get("sum") or {}, r.get("quantiles") or {}
        req = int(sm.get("requests") or 0)
        if not req:
            continue
        h = hour.get(name)
        recent = h if h and int((h.get("sum") or {}).get("requests") or 0) >= 10 else None
        g = ms(((recent or r).get("quantiles") or {}).get(gauge))
        pct = g / CF_WORKERS_CPU_MS * 100
        win = "近 1 小时" if recent else "近 24 小时"
        # 面板上的这一条只显示、不推送：P90 会在上限附近来回波动，按 80% / 95% 告警会经常响却不代表出事。
        # 推送只在两种情况：近 24 小时的 P90 也超过上限（长期超限），或者真有调用被终止（见下面）
        metrics.append(Metric(f"cloudflare:cpu:{name}", f"{name} CPU {gname}（{win}）", pct, today,
                              f"{fmt(g)} / {CF_WORKERS_CPU_MS:g}ms", kind="gauge", limit=CF_WORKERS_CPU_MS, unit="ms",
                              notify=False))
        g_day = ms(q.get(gauge))
        if g_day > CF_WORKERS_CPU_MS:  # 每天提醒一次
            metrics.append(Metric(f"cloudflare:cpu_day:{name}", f"{name} 近 24 小时 CPU {gname} 超上限", 100, today, "",
                                  f"⚠️ <b>Worker {esc(name)} 近 24 小时 CPU {gname} {fmt(g_day)}ms</b>，超过每次调用 "
                                  f"{CF_WORKERS_CPU_MS:g}ms 的上限。偶尔超出会被容忍，长期如此可能被终止"))
        errs = bad.get(name, {})
        killed = sum(n for st, n in errs.items() if st.startswith("exceeded"))
        if killed:  # 被平台终止：每天提醒一次
            metrics.append(Metric(f"cloudflare:killed:{name}", f"{name} 被终止 {killed} 次", 100, today, "",
                                  f"🛑 <b>Worker {esc(name)} 近 24 小时有 {killed} 次调用因超出 CPU / 资源限制被终止</b>"
                                  f"（CPU {gname} {fmt(g)}ms，上限 {CF_WORKERS_CPU_MS:g}ms）"))
        quant = " / ".join(fmt(ms(q.get(k))) for k in ("cpuTimeP50", "cpuTimeP90", "cpuTimeP99") if k in q)
        sub = int(sm.get("subrequests") or 0) / req
        err_txt = " · ".join(f"{STATUS_TEXT[st]} {fmt_num(n)}" for st, n in errs.items())
        warn = " ⚠️" if pct >= 100 else ""
        detail.append(f"⚡ <code>{esc(name)}</code> · {fmt_num(req)} 次 · CPU <b>{quant}</b>ms{warn} · 子请求 {sub:.1f}/次"
                      + (f" · 🛑 {err_txt}" if err_txt else ""))
        g24 = ms(q.get(gauge))
        tg.append(f"└ <code>{esc(name)}</code> {fmt_num(req)} 次 · CPU {gname} <b>{fmt(g24)}ms</b>{' ⚠️' if g24 >= CF_WORKERS_CPU_MS else ''}"
                  + (f" · 🛑 {err_txt}" if err_txt else ""))
        cpu_cell = f"{fmt(g24)}ms" + (" ⚠️" if g24 >= CF_WORKERS_CPU_MS else "")
        rows.append((esc(name), fmt_num(req), f"<b>{cpu_cell}</b>" if g24 >= CF_WORKERS_CPU_MS else cpu_cell,
                     f"🛑 {err_txt}" if err_txt else "—"))
    notes = [f"ℹ️ 各 Worker：近 24 小时调用次数 · CPU P50 / P90 / P99 · 平均每次子请求 <i>· 免费版每次调用 CPU 上限 "
             f"{CF_WORKERS_CPU_MS:g}ms、子请求 50 个</i>"] if detail else []
    if tg:
        tg.insert(0, f"🧠 <b>CPU</b> <i>近 24 小时 · 上限 {CF_WORKERS_CPU_MS:g}ms/次</i>")
    grid = ((("Worker", "24h 调用", f"CPU {gname}", "异常"), rows),) if rows else ()
    return tg, metrics, detail, notes, grid


def cf_workers_block(now: datetime):
    start = now.replace(hour=0, minute=0, second=0, microsecond=0)
    params = dict(acc=CLOUDFLARE_ACCOUNT_ID, start=iso(start), end=iso(now))

    # 今日只要请求数（CPU 时间在下面的账期汇总和各 Worker 健康里）
    rows = cf_account(cf_graphql(Q_WORKERS, fields="requests", **params)).get("workersInvocationsAdaptive") or []
    per_script, workers_total = {}, 0
    for r in rows:
        n = int((r.get("sum") or {}).get("requests") or 0)
        name = (r.get("dimensions") or {}).get("scriptName") or "?"
        per_script[name] = per_script.get(name, 0) + n
        workers_total += n

    pages_total, note = None, ""
    if CLOUDFLARE_PAGES_FUNCTIONS:
        try:
            prow = cf_account(cf_graphql(Q_PAGES, fields="requests", **params)) \
                .get("pagesFunctionsInvocationsAdaptiveGroups") or []
            pages_total = sum_field(prow, "requests")
        except CFError as e:
            logger.warning("Pages Functions 数据集查询失败：%s", e)
            note = "Pages Functions 查询失败，未计入"

    total = workers_total + (pages_total or 0)
    pct = total / CF_WORKERS_DAILY_LIMIT * 100
    reset_h = (start + timedelta(days=1) - now).total_seconds() / 3600
    detail = f"Workers {fmt_num(workers_total)}"
    if pages_total is not None:
        detail += f" + Pages {fmt_num(pages_total)}"
    detail = esc(detail) + (f"（⚠️ {esc(note)}）" if note else "")

    lines = [hdr("⚡ Workers & Pages", "今日"),
             bq(quota("请求", pct, fmt_num(total), fmt_num(CF_WORKERS_DAILY_LIMIT),
                      fmt_num(max(CF_WORKERS_DAILY_LIMIT - total, 0)))
                + [f"└ {detail}"]),
             f"🔄 {reset_h:.0f}小时后重置"]
    panel = {"sub": "今日", "detail": [f"🧮 {detail}"], "notes": [lines[-1]]}
    rich = Rich("⚡", "Workers &amp; Pages", f"今日 {fmt_num(total)}",
                kv=[("今日请求", f"{fmt_num(total)} / {fmt_num(CF_WORKERS_DAILY_LIMIT)}"), ("其中", detail)],
                note=f"CPU 上限 {CF_WORKERS_CPU_MS:g}ms/次")

    # 账期汇总：对应控制台 Usage 页下方的 Requests / CPU time 卡片
    try:
        p_start, p_end, p_req, p_cpu = cf_period_usage(now)
        period_line = f"📅 账期 <i>{fmt_date(p_start)} – {fmt_date(p_end)}</i> · 请求 <b>{fmt_num(p_req)}</b>"
        if p_cpu is not None:
            period_line += f" · CPU <b>{fmt_ms(p_cpu)}</b>"
        lines.append(period_line)
        panel["notes"].append(period_line)
        rich.summary += f" · 账期 {fmt_num(p_req)}"
        rich.kv.append(("账期", f"{p_start:%m-%d} – {p_end:%m-%d} · {fmt_num(p_req)}"
                        + (f" · CPU {fmt_ms(p_cpu)}" if p_cpu is not None else "")))
    except CFError as e:
        logger.warning("账期用量查询失败：%s", e)

    top = sorted(per_script.items(), key=lambda kv: kv[1], reverse=True)[:3]
    if len(per_script) > 1:
        lines.append("🏆 " + " · ".join(f"<code>{esc(k)}</code> {fmt_num(v)}" for k, v in top))
    rich.kv.append(("重置", f"{reset_h:.0f}小时后"))
    metric = Metric("cloudflare:workers", "Cloudflare Workers/Pages 今日请求", pct,
                    start.strftime("%Y-%m-%d"), f"{total:,} / {CF_WORKERS_DAILY_LIMIT:,}",
                    kind="daily", limit=CF_WORKERS_DAILY_LIMIT, unit="次",
                    table=f"{fmt_num(total)} / {fmt_num(CF_WORKERS_DAILY_LIMIT)}", short="Workers",
                    reset=start + timedelta(days=1))
    metrics = [metric]

    # 各 Worker 的 CPU、子请求、出错（面板上每个 Worker 一行明细 + 一条 CPU 指标）；查不到不影响上面的请求数
    try:
        h_tg, h_metrics, h_detail, h_notes, rich.grids = cf_worker_health(now)
        lines += h_tg
        metrics += h_metrics
        panel["detail"] += h_detail
        panel["notes"] += h_notes
    except CFError as e:
        logger.warning("Worker CPU / 出错数据查询失败：%s", e)
        panel["notes"].append(err(f"各 Worker 的 CPU 查询失败：{e}"))
        rich.lines.append(panel["notes"][-1])
    panel["rich"] = rich
    return lines, metrics, panel


def cf_r2_buckets():
    """账号下的 R2 存储桶名称列表；接口不可用（例如 Token 没有 R2 读取权限）时返回 None"""
    try:
        resp = requests.get(f"{CF_API_URL}/accounts/{CLOUDFLARE_ACCOUNT_ID}/r2/buckets",
                            headers=cf_headers(), params={"per_page": 1000}, timeout=15)
        body = resp.json()
    except (requests.RequestException, ValueError) as e:
        logger.warning("列出 R2 存储桶失败：%s", type(e).__name__)
        return None
    if resp.status_code != 200 or not body.get("success"):
        logger.info("R2 存储桶列表接口不可用（HTTP %s），改用分析数据推断", resp.status_code)
        return None
    return [b["name"] for b in ((body.get("result") or {}).get("buckets") or []) if b.get("name")]


def cf_r2_block(now: datetime):
    month = now.strftime("%Y-%m")
    empty = [hdr("🪣 R2"), "无存储桶实例"]
    empty_panel = {"empty": True}

    # 先问账号里有没有存储桶：没有就不用查（也避免已删除存储桶的历史数据混进来）
    buckets = cf_r2_buckets()
    if buckets is not None and not buckets:
        return empty, [], empty_panel
    names = set(buckets) if buckets else None  # None = 列不出来，只能靠分析数据推断

    box, extra, metrics = [], [], []  # box：额度（放引用块）；extra：明细和提示
    detail, notes = [], []  # 面板：明细（各存储桶、各操作）/ 状态（失败、未归类、查询出错）
    rich = Rich("🪣", "R2")
    summary = []

    # --- 存储：取每个 bucket 最新的一条快照（payload + metadata）
    try:
        params = dict(acc=CLOUDFLARE_ACCOUNT_ID, start=iso(now - timedelta(days=7)), end=iso(now))
        rows = cf_account(cf_graphql(Q_R2_STORAGE, **params)).get("r2StorageAdaptiveGroups") or []
        latest = {}  # bucket -> (datetime, bytes)
        for r in rows:
            dims, mx = r.get("dimensions") or {}, r.get("max") or {}
            bucket, dt = dims.get("bucketName") or "?", dims.get("datetime") or ""
            if names is not None and bucket not in names:
                continue
            size = int(mx.get("payloadSize") or 0) + int(mx.get("metadataSize") or 0)
            if bucket not in latest or dt > latest[bucket][0]:
                latest[bucket] = (dt, size)
        if names is None and not latest:  # 列不出存储桶，且近 7 天没有任何存储快照 → 视为没有存储桶
            return empty, [], empty_panel
        total = sum(v[1] for v in latest.values())
        limit_bytes = CF_R2_STORAGE_GB * 1e9  # 1GB 按 10^9 字节，偏保守
        pct = total / limit_bytes * 100
        box += quota("存储", pct, fmt_bytes(total), f"{CF_R2_STORAGE_GB:g}GB",
                     fmt_bytes(max(limit_bytes - total, 0)))
        if len(latest) > 1:
            top = sorted(latest.items(), key=lambda kv: kv[1][1], reverse=True)[:5]
            extra.append("📦 " + " · ".join(f"<code>{esc(b)}</code> {fmt_bytes(v[1])}" for b, v in top))
            detail += [f"📦 <code>{esc(b)}</code> · {fmt_bytes(v[1])}" for b, v in top]
            rich.grids.append((("存储桶", "大小"), [(esc(b), fmt_bytes(v[1])) for b, v in top]))
        metrics.append(Metric("cloudflare:r2_storage", "R2 存储", pct, month,
                              f"{fmt_bytes(total)} / {CF_R2_STORAGE_GB:g}GB",
                              kind="size", limit=limit_bytes, unit="B",
                              table=f"{fmt_bytes(total)} / {CF_R2_STORAGE_GB:g}GB", short="R2 存储"))
        rich.kv.append(("存储", f"{fmt_bytes(total)} / {CF_R2_STORAGE_GB:g}GB"))
        summary.append(f"存储 {fmt_bytes(total)}")
    except CFError as e:
        extra.append(err(f"存储查询失败：{e}{cf_hint(str(e))}"))
        notes.append(extra[-1])
        rich.lines.append(extra[-1])

    # --- 操作次数：本月累计，按 Class A / B 归类
    try:
        params = dict(acc=CLOUDFLARE_ACCOUNT_ID, start=iso(month_start(now)), end=iso(now))
        # 维度从详细到简单依次尝试：带 actionStatus 才能统计失败请求，带 bucketName 才能排除已删除的存储桶
        dim_sets = ["actionType actionStatus bucketName", "actionType actionStatus", "actionType"]
        if names is None:
            dim_sets = dim_sets[1:]
        gq, used_dims = None, ""
        for dset in dim_sets:
            try:
                gq, used_dims = cf_graphql(Q_R2_OPS, dims=dset, **params), dset
                break
            except CFError:
                if dset == dim_sets[-1]:
                    raise
        rows = cf_account(gq).get("r2OperationsAdaptiveGroups") or []
        a = b = other = failed = 0
        per_action = {}  # 计费操作的明细，用来查"是谁在调用 R2"
        for r in rows:
            n = int((r.get("sum") or {}).get("requests") or 0)
            rdims = r.get("dimensions") or {}
            if names is not None and "bucketName" in used_dims and rdims.get("bucketName") not in names:
                continue
            action = rdims.get("actionType") or ""
            if action in R2_CLASS_A:
                a += n
            elif action in R2_CLASS_B:
                b += n
            elif action not in R2_FREE:
                other += n
                continue
            else:
                continue
            per_action[action] = per_action.get(action, 0) + n
            if rdims.get("actionStatus", "success") != "success":
                failed += n
        pa, pb = a / CF_R2_CLASS_A * 100, b / CF_R2_CLASS_B * 100
        box += quota("Class A", pa, fmt_num(a), fmt_num(CF_R2_CLASS_A), fmt_num(max(CF_R2_CLASS_A - a, 0)))
        box += quota("Class B", pb, fmt_num(b), fmt_num(CF_R2_CLASS_B), fmt_num(max(CF_R2_CLASS_B - b, 0)))
        if per_action:
            top = sorted(per_action.items(), key=lambda kv: kv[1], reverse=True)[:4]
            extra.append("🔍 " + " · ".join(f"<code>{esc(k)}</code> {fmt_num(v)}" for k, v in top))
            detail += [f"🔍 <code>{esc(k)}</code> · {fmt_num(v)}" for k, v in top]
            rich.grids.append((("操作", "次数"), [(esc(k), fmt_num(v)) for k, v in top]))
        if failed:
            extra.append(f"⚠️ 其中 <b>{fmt_num(failed)}</b> 次为失败请求（如访问不存在的文件）")
            notes.append(extra[-1])
            rich.lines.append(extra[-1])
        if other:
            extra.append(f"❔ 另有 {fmt_num(other)} 次操作未能归类，未计入")
            notes.append(extra[-1])
            rich.lines.append(extra[-1])
        p_end = next_month_start(now)
        days = (p_end - month_start(now)).days
        metrics.append(Metric("cloudflare:r2_a", "R2 Class A 操作", pa, month, f"{a:,} / {CF_R2_CLASS_A:,}",
                              days=days, limit=CF_R2_CLASS_A, unit="次",
                              table=f"{fmt_num(a)} / {fmt_num(CF_R2_CLASS_A)}", short="R2 A 类", reset=p_end))
        metrics.append(Metric("cloudflare:r2_b", "R2 Class B 操作", pb, month, f"{b:,} / {CF_R2_CLASS_B:,}",
                              days=days, limit=CF_R2_CLASS_B, unit="次",
                              table=f"{fmt_num(b)} / {fmt_num(CF_R2_CLASS_B)}", short="R2 B 类", reset=p_end))
        rich.kv += [("A 类操作", f"{fmt_num(a)} / {fmt_num(CF_R2_CLASS_A)}"),
                    ("B 类操作", f"{fmt_num(b)} / {fmt_num(CF_R2_CLASS_B)}"), ("操作重置", rtime(p_end))]
        summary.append(f"A {fmt_num(a)} · B {fmt_num(b)}")
        notes.insert(0, f"🔄 操作次数 {fmt_reset(p_end)}后重置 <i>({fmt_dt(p_end)})</i>")
    except CFError as e:
        extra.append(err(f"操作次数查询失败：{e}{cf_hint(str(e))}"))
        notes.append(extra[-1])
        rich.lines.append(extra[-1])
    rich.summary = " · ".join(summary) or "查询失败"
    return [hdr("🪣 R2", "本月"), bq(box)] + extra, metrics, {"sub": "本月", "detail": detail, "notes": notes,
                                                              "rich": rich}


def cf_d1_databases():
    """{database_id: (名称, 字节数或 None)}；接口不可用（Token 没有 D1 读取权限）时返回 None"""
    dbs, page = {}, 1
    try:
        while True:
            resp = requests.get(f"{CF_API_URL}/accounts/{CLOUDFLARE_ACCOUNT_ID}/d1/database",
                                headers=cf_headers(), params={"page": page, "per_page": 100}, timeout=15)
            body = resp.json()
            if resp.status_code != 200 or not body.get("success"):
                logger.info("D1 数据库列表接口不可用（HTTP %s），改用分析数据", resp.status_code)
                return None
            result = body.get("result") or []
            for d in result:
                size = d.get("file_size")
                dbs[d.get("uuid")] = (d.get("name") or d.get("uuid", "?")[:8], int(size) if size is not None else None)
            if len(result) < 100:
                return dbs
            page += 1
    except (requests.RequestException, ValueError) as e:
        logger.warning("列出 D1 数据库失败：%s", type(e).__name__)
        return None


def cf_d1_block(now: datetime):
    today = now.strftime("%Y-%m-%d")
    dbs = cf_d1_databases()
    if dbs is not None and not dbs:
        return [hdr("🗄 D1"), "无数据库"], [], {"empty": True}
    names = {k: v[0] for k, v in (dbs or {}).items()}

    # --- 今日读写行数（整个账号合计，按数据库细分）
    rows = cf_account(cf_graphql(Q_D1_USAGE, acc=CLOUDFLARE_ACCOUNT_ID, start=today, end=today)) \
        .get("d1AnalyticsAdaptiveGroups") or []
    per_db = {}
    for r in rows:
        dbid = (r.get("dimensions") or {}).get("databaseId") or "?"
        sm = r.get("sum") or {}
        acc = per_db.setdefault(dbid, [0, 0, 0, 0])
        for i, k in enumerate(("rowsRead", "rowsWritten", "readQueries", "writeQueries")):
            acc[i] += int(sm.get(k) or 0)
    read = sum(v[0] for v in per_db.values())
    written = sum(v[1] for v in per_db.values())

    # --- 存储：优先用数据库列表里的 file_size，取不到时用分析数据里最近一天的快照
    sizes = {k: v[1] for k, v in (dbs or {}).items() if v[1] is not None}
    if dbs is None or len(sizes) < len(dbs):
        try:
            start = (now - timedelta(days=3)).strftime("%Y-%m-%d")
            srows = cf_account(cf_graphql(Q_D1_STORAGE, acc=CLOUDFLARE_ACCOUNT_ID, start=start, end=today)) \
                .get("d1StorageAdaptiveGroups") or []
            latest = {}
            for r in srows:
                dims = r.get("dimensions") or {}
                dbid, d = dims.get("databaseId") or "?", dims.get("date") or ""
                if dbs is not None and dbid not in dbs:
                    continue  # 已删除的数据库
                if dbid not in latest or d > latest[dbid][0]:
                    latest[dbid] = (d, int((r.get("max") or {}).get("databaseSizeBytes") or 0))
            for dbid, (_, size) in latest.items():
                sizes.setdefault(dbid, size)
        except CFError as e:
            logger.warning("D1 存储数据查询失败：%s", e)
    if dbs is None and not per_db and not sizes:
        return [hdr("🗄 D1"), "无数据库（或近 3 天没有任何数据）"], [], {"empty": True}

    storage = sum(sizes.values())
    metrics = []
    pr, pw = read / CF_D1_ROWS_READ * 100, written / CF_D1_ROWS_WRITTEN * 100
    box = quota("读取行", pr, fmt_num(read), fmt_num(CF_D1_ROWS_READ), fmt_num(max(CF_D1_ROWS_READ - read, 0)))
    box += quota("写入行", pw, fmt_num(written), fmt_num(CF_D1_ROWS_WRITTEN),
                 fmt_num(max(CF_D1_ROWS_WRITTEN - written, 0)))
    limit_bytes = CF_D1_STORAGE_GB * 1e9
    ps = storage / limit_bytes * 100
    box += quota("存储", ps, fmt_bytes(storage), f"{CF_D1_STORAGE_GB:g}GB", fmt_bytes(max(limit_bytes - storage, 0)))
    reset_h = (now.replace(hour=0, minute=0, second=0, microsecond=0) + timedelta(days=1) - now).total_seconds() / 3600
    lines = [hdr("🗄 D1", "今日 · 全账号共享"), bq(box),
             f"🔄 读写 {reset_h:.0f}小时后重置 <i>· 超额当天查询会报错，不扣费</i>"]
    panel = {"sub": "今日 · 全账号共享", "detail": [], "notes": [lines[-1]]}
    rich = Rich("🗄", "D1", "", kv=[("读取行", f"{fmt_num(read)} / {fmt_num(CF_D1_ROWS_READ)}"),
                                    ("写入行", f"{fmt_num(written)} / {fmt_num(CF_D1_ROWS_WRITTEN)}"),
                                    ("存储", f"{fmt_bytes(storage)} / {CF_D1_STORAGE_GB:g}GB"),
                                    ("重置", f"{reset_h:.0f}小时后")],
                note="全账号共享 · 超额当天查询会报错，不扣费")
    db_rows = []

    # 每个数据库一行：今日读/写行数、查询次数、大小（单库上限 500MB）
    db_max = CF_D1_DB_MAX_MB * 1e6
    per_lines = []
    for dbid in sorted(set(per_db) | set(sizes) | set(names),
                       key=lambda k: -(per_db.get(k, [0])[0])):
        r_, w_, rq, wq = per_db.get(dbid, [0, 0, 0, 0])
        size = sizes.get(dbid)
        size_txt = f"{fmt_bytes(size)}/{CF_D1_DB_MAX_MB:g}MB" if size is not None else "大小未知"
        per_lines.append(f"📁 <b>{esc(names.get(dbid, dbid[:8]))}</b> · 读 {fmt_num(r_)} · 写 {fmt_num(w_)} · "
                         f"查询 {fmt_num(rq + wq)} · <code>{esc(size_txt)}</code>")
        db_rows.append((esc(names.get(dbid, dbid[:8])), fmt_num(r_), fmt_num(w_), fmt_num(rq + wq),
                        fmt_bytes(size) if size is not None else "?"))
        # 面板上每个库的大小已经是一条进度条，这里只留今日读写
        panel["detail"].append(f"📁 <b>{esc(names.get(dbid, dbid[:8]))}</b> · 读 {fmt_num(r_)} · 写 {fmt_num(w_)} · "
                               f"查询 {fmt_num(rq + wq)}" + ("" if size is not None else " · 大小未知"))
        if size is not None:
            metrics.append(Metric(f"cloudflare:d1_db:{dbid}", f"D1 {names.get(dbid, dbid[:8])} 大小",
                                  size / db_max * 100, "size", f"{fmt_bytes(size)} / {CF_D1_DB_MAX_MB:g}MB",
                                  kind="size", limit=db_max, unit="B"))
    if per_lines:  # 每库明细默认折叠
        lines.append(bq(per_lines, expandable=len(per_lines) > 2))
    if dbs is None:
        lines.append("<i>ℹ️ Token 没有 D1 Read 权限，数据库名用 ID 前 8 位显示</i>")
        panel["notes"].append("ℹ️ Token 没有 D1 Read 权限，数据库名用 ID 前 8 位显示")
        rich.note += " · Token 没有 D1 Read 权限，库名用 ID 前 8 位"
    if db_rows:
        rich.grids.append((("库", "读", "写", "查询", "大小"), db_rows))
    rich.summary = (f"{len(db_rows)} 个库 · " if db_rows else "") + f"读 {fmt_num(read)} · 写 {fmt_num(written)}"
    tomorrow = now.replace(hour=0, minute=0, second=0, microsecond=0) + timedelta(days=1)
    panel["rich"] = rich

    metrics += [
        Metric("cloudflare:d1_read", "D1 今日读取行", pr, today, f"{read:,} / {CF_D1_ROWS_READ:,}",
               kind="daily", limit=CF_D1_ROWS_READ, unit="行",
               table=f"{fmt_num(read)} / {fmt_num(CF_D1_ROWS_READ)}", short="D1 读取", reset=tomorrow),
        Metric("cloudflare:d1_write", "D1 今日写入行", pw, today, f"{written:,} / {CF_D1_ROWS_WRITTEN:,}",
               kind="daily", limit=CF_D1_ROWS_WRITTEN, unit="行",
               table=f"{fmt_num(written)} / {fmt_num(CF_D1_ROWS_WRITTEN)}", short="D1 写入", reset=tomorrow),
        Metric("cloudflare:d1_storage", "D1 存储", ps, "size", f"{fmt_bytes(storage)} / {CF_D1_STORAGE_GB:g}GB",
               kind="size", limit=limit_bytes, unit="B",
               table=f"{fmt_bytes(storage)} / {CF_D1_STORAGE_GB:g}GB", short="D1 存储"),
    ]
    return lines, metrics, panel


def cf_zone_list():
    """返回 [(显示名, zone_id)]"""
    zones = []
    if CLOUDFLARE_ZONES.strip():
        for item in CLOUDFLARE_ZONES.split(","):
            item = item.strip()
            if not item:
                continue
            label, _, zid = item.rpartition("=")
            zid = zid.strip()
            if not HEX32.match(zid):
                raise CFError(f"CLOUDFLARE_ZONES 里的 Zone ID 格式不对：{item[:40]}")
            zones.append((label.strip() or zid[:8], zid))
        return zones

    try:
        resp = requests.get(f"{CF_API_URL}/zones", headers=cf_headers(), timeout=15,
                            params={"account.id": CLOUDFLARE_ACCOUNT_ID, "per_page": 50, "status": "active"})
        body = resp.json()
    except (requests.RequestException, ValueError) as e:
        raise CFError(f"列出域名失败 {type(e).__name__}")
    if not body.get("success"):
        msg = "; ".join(str(e.get("message", "?")) for e in body.get("errors", []))
        raise CFError(f"自动列出域名失败：{msg}。请给 Token 加 Zone Read 权限，或在配置里填 CLOUDFLARE_ZONES")
    return [(z["name"], z["id"]) for z in body.get("result", [])]


def zone_traffic(zid: str, now: datetime):
    """返回 (本月请求, 本月字节, 今日请求, 今日字节)"""
    ms, today = now.strftime("%Y-%m-01"), now.strftime("%Y-%m-%d")
    try:
        data = cf_graphql(Q_ZONE_1D, zone=zid, start=ms, end=today)
        zones = (data.get("viewer") or {}).get("zones") or []
        if not zones:
            raise CFError("没有返回数据，Token 的 Zone 范围可能不包含此域名")
        rows = zones[0].get("httpRequests1dGroups") or []
        m_req = sum(int((r.get("sum") or {}).get("requests") or 0) for r in rows)
        m_bytes = sum(int((r.get("sum") or {}).get("bytes") or 0) for r in rows)
        t_req = t_bytes = 0
        for r in rows:
            if (r.get("dimensions") or {}).get("date") == today:
                t_req = int((r.get("sum") or {}).get("requests") or 0)
                t_bytes = int((r.get("sum") or {}).get("bytes") or 0)
        return m_req, m_bytes, t_req, t_bytes
    except CFError as e:
        logger.warning("httpRequests1dGroups 失败(%s)，改用 httpRequestsAdaptiveGroups", e)

    # 备用：Adaptive 数据集（至少保留 31 天，本月累计足够）
    def adaptive(start: datetime):
        d = cf_graphql(Q_ZONE_ADAPTIVE, zone=zid, start=iso(start), end=iso(now))
        zs = (d.get("viewer") or {}).get("zones") or []
        if not zs:
            raise CFError("没有返回数据，Token 的 Zone 范围可能不包含此域名")
        rows = zs[0].get("httpRequestsAdaptiveGroups") or []
        if not rows:
            return 0, 0
        return int(rows[0].get("count") or 0), int((rows[0].get("sum") or {}).get("edgeResponseBytes") or 0)

    m_req, m_bytes = adaptive(month_start(now))
    t_req, t_bytes = adaptive(now.replace(hour=0, minute=0, second=0, microsecond=0))
    return m_req, m_bytes, t_req, t_bytes


def cf_cdn_block(now: datetime):
    sub = "本月 · 免费计划无上限，仅供参考"
    lines = [hdr("📈 CDN", sub)]
    zones = cf_zone_list()
    if not zones:
        hint = ("❔ 没有找到域名。可能原因：① 账号下没有托管域名（只用 pages.dev / R2 就没有 CDN 流量可查）；"
                "② Token 缺少 Zone Read 权限，或 Zone Resources 没包含域名。"
                "不想加权限的话，在配置里填 <code>CLOUDFLARE_ZONES=名称=ZoneID</code> 即可")
        return lines + [hint], [], {"sub": sub, "notes": [hint],
                                    "rich": Rich("📈", "CDN", "没有找到域名", lines=[hint])}
    tot_req = tot_bytes = 0
    box, detail, rows, errs = [], [], [], []
    for n, (label, zid) in enumerate(zones, 1):
        if looks_like_host(label) or label == zid[:8]:  # 自动列出的是域名、没起名的是 ID 前缀，都不发
            label = "站点" if len(zones) == 1 else f"站点 {n}"
        try:
            m_req, m_bytes, t_req, t_bytes = zone_traffic(zid, now)
        except CFError as e:
            box.append(err(f"{label}：查询失败 {e}{cf_hint(str(e))}"))
            detail.append(box[-1])
            errs.append(box[-1])
            continue
        tot_req += m_req
        tot_bytes += m_bytes
        box.append(f"🌍 <b>{esc(label)}</b> · 请求 <b>{fmt_num(m_req)}</b> · 流量 <b>{fmt_bytes(m_bytes)}</b>")
        box.append(f"└ 今日 {fmt_num(t_req)} · {fmt_bytes(t_bytes)}")
        detail.append(f"🌍 <b>{esc(label)}</b> · 请求 <b>{fmt_num(m_req)}</b> · 流量 <b>{fmt_bytes(m_bytes)}</b>"
                      f" <i>· 今日 {fmt_num(t_req)} / {fmt_bytes(t_bytes)}</i>")
        rows.append((esc(label), f"{fmt_num(m_req)} 次 · {fmt_bytes(m_bytes)}", f"{fmt_num(t_req)} 次 · {fmt_bytes(t_bytes)}"))
    lines.append(bq(box, expandable=len(zones) > 3))
    notes = []
    if len(zones) > 1:
        lines.append(f"Σ 合计 · 请求 <b>{fmt_num(tot_req)}</b> · 流量 <b>{fmt_bytes(tot_bytes)}</b>")
        notes.append(lines[-1])
    rich = Rich("📈", "CDN", f"本月 {fmt_num(tot_req)} 次 · {fmt_bytes(tot_bytes)}", lines=errs,
                note="免费计划无上限，仅供参考")
    if len(rows) == 1:
        rich.kv = [("本月", rows[0][1]), ("今日", rows[0][2])]
    elif rows:
        rich.grids = [(("站点", "本月", "今日"), rows)]
    return lines, [], {"sub": sub, "detail": detail, "notes": notes, "rich": rich}


def get_cloudflare_data() -> Section:
    if not HEX32.match(CLOUDFLARE_ACCOUNT_ID):
        return Section(hdr("🟠 Cloudflare") + "\n" + err("CLOUDFLARE_ACCOUNT_ID 格式不对（应为 32 位十六进制）"))
    now = datetime.now(timezone.utc)
    blocks, metrics, parts, riches = [], [], {}, {}
    for name, block in (("Workers & Pages", cf_workers_block), ("R2", cf_r2_block), ("D1", cf_d1_block),
                        ("CDN", cf_cdn_block)):
        try:
            blk_lines, blk_metrics, panel = block(now)
            text = "\n".join(blk_lines)
            metrics += blk_metrics
        except CFError as e:
            text = err(f"{name} 查询失败：{e}{cf_hint(str(e))}")
            blk_metrics, panel = [], {"notes": [text]}
        except Exception as e:
            logger.exception("Cloudflare %s 查询异常", name)
            text = err(f"{name} 查询异常：{type(e).__name__}")
            blk_metrics, panel = [], {"notes": [text]}
        rb = panel.get("rich") or Rich("", esc(name), empty=bool(panel.get("empty")),
                                       error="" if panel.get("empty") else text)
        rb.metrics = blk_metrics
        riches[name] = rb
        # R2 / D1 没有存储桶、数据库时 empty=True，面板上不显示
        parts[name] = {"name": name, "text": text, "metrics": blk_metrics, "empty": bool(panel.get("empty")),
                       "sub": panel.get("sub", ""), "detail": panel.get("detail", []), "notes": panel.get("notes", [])}
        blocks.append(text)
    # 面板上拆成几张卡：CDN 流量放最前，其次 D1、Workers & Pages、R2（TG 消息里的顺序不变）
    order = [parts[k] for k in ("CDN", "D1", "Workers & Pages", "R2")]  # dict 列表
    return Section("<b>🟠 Cloudflare</b>  ━━━━━━━━\n\n" + "\n\n".join(blocks), metrics, parts=order,
                   rich=[riches[k] for k in ("Workers & Pages", "D1", "R2", "CDN")])


# ---------------------------------------------------------------- Oracle Cloud
def oci_enabled() -> bool:
    return bool(OCI_TENANCY and OCI_USER and OCI_FINGERPRINT)


def p95(values: list):
    if not values:
        return None
    s = sorted(values)
    return s[max(0, math.ceil(0.95 * len(s)) - 1)]


def oci_hint(e) -> str:
    """把 OCI 的常见错误翻译成能照着改的提示"""
    status, code = getattr(e, "status", None), getattr(e, "code", "")
    if status == 401:
        return "认证失败：OCI_USER / OCI_FINGERPRINT / 私钥三者不匹配，或 API Key 已删除"
    if status == 404 or code == "NotAuthorizedOrNotFound":
        return "没有权限：检查 Policies 里给 traffic-bot-readers 的策略是否已创建"
    if status == 429:
        return "请求过于频繁，稍后会自动恢复"
    if isinstance(e, FileNotFoundError):
        return f"找不到私钥文件 {OCI_KEY_FILE}"
    if isinstance(e, PermissionError):
        return f"bot 读不了私钥文件 {OCI_KEY_FILE}（权限应为 root:trafficbot 640）"
    return f"{type(e).__name__}: {getattr(e, 'message', None) or e}"


def get_oracle_data() -> Section:
    title = hdr("🔴 Oracle Cloud", OCI_REGION)
    try:
        import oci
    except ImportError:
        return Section(f"{title}\n" + err("未安装 oci 库，请重新运行 install.sh"))

    try:
        cfg = {"user": OCI_USER, "fingerprint": OCI_FINGERPRINT, "tenancy": OCI_TENANCY,
               "region": OCI_REGION, "key_file": OCI_KEY_FILE}
        oci.config.validate_config(cfg)
        # SDK 默认的重试最多 8 次、累计 600 秒，Oracle 出问题时会把整轮报告拖住；这里限制为 3 次、60 秒
        retry = oci.retry.RetryStrategyBuilder(max_attempts=3, total_elapsed_time_seconds=60).get_retry_strategy()
        kw = dict(timeout=(5, 30), retry_strategy=retry)
        identity = oci.identity.IdentityClient(cfg, **kw)
        compute = oci.core.ComputeClient(cfg, **kw)
        monitoring = oci.monitoring.MonitoringClient(cfg, **kw)
        pager = oci.pagination.list_call_get_all_results

        # --- 列出所有 compartment 里的实例，以及 VNIC -> 实例 的对应关系（网络指标按 VNIC 统计）。
        # 清单很少变，缓存 SLOW_CACHE_MIN 分钟（新建 / 删除的实例最多晚这么久出现；实例状态也按缓存显示）
        def inventory():
            comps = [OCI_TENANCY] + [c.id for c in pager(
                identity.list_compartments, OCI_TENANCY, compartment_id_in_subtree=True,
                access_level="ANY", lifecycle_state="ACTIVE").data]
            insts, owner = [], {}
            for cid in comps:
                insts += [i for i in pager(compute.list_instances, cid).data
                          if i.lifecycle_state not in ("TERMINATED", "TERMINATING")]
                for va in pager(compute.list_vnic_attachments, cid).data:
                    if va.lifecycle_state == "ATTACHED":
                        owner[va.vnic_id] = va.instance_id
            return insts, owner

        instances, vnic_owner = cached(f"oci_inventory:{OCI_REGION}", inventory)
        if not instances:
            return Section(f"{title}\n没有找到实例（若有实例，请检查 <code>OCI_REGION</code>）", empty=True)

        now = datetime.now(timezone.utc)
        start, next_reset = month_start(now), next_month_start(now)
        week_ago = now - timedelta(days=7)

        def mql(namespace: str, query: str, since: datetime) -> dict:
            """返回 {resourceId: [(时间, 值), ...]}；没有数据时返回空 dict"""
            details = oci.monitoring.models.SummarizeMetricsDataDetails(
                namespace=namespace, query=query, start_time=since, end_time=now)
            out = {}
            for md in monitoring.summarize_metrics_data(OCI_TENANCY, details, compartment_id_in_subtree=True).data:
                rid = (md.dimensions or {}).get("resourceId", "?")
                out.setdefault(rid, []).extend((p.timestamp, p.value) for p in md.aggregated_datapoints or [])
            return out

        def by_instance(data: dict) -> dict:
            """VNIC 维度 -> 实例维度，同一时间点的值相加"""
            out = {}
            for vnic, pts in data.items():
                inst = vnic_owner.get(vnic)
                if inst:
                    bucket = out.setdefault(inst, {})
                    for ts, v in pts:
                        bucket[ts] = bucket.get(ts, 0) + v
            return out

        # --- 本月出站（VnicToNetworkBytes = 从实例发往网络的字节）
        egress = {k: sum(v.values()) for k, v in
                  by_instance(mql("oci_vcn", "VnicToNetworkBytes[1d].sum()", start)).items()}
        # --- 近 7 天：CPU（来自 Cloud Agent 监控插件）与网络（来自虚拟网卡，不依赖插件）；仅闲置检测开启时才查
        cpu, net_out, net_in = {}, {}, {}
        if OCI_IDLE_CHECK:
            cpu = {k: [v for _, v in pts] for k, pts in
                   mql("oci_computeagent", "CpuUtilization[5m].mean()", week_ago).items()}
            net_out = by_instance(mql("oci_vcn", "VnicToNetworkBytes[5m].sum()", week_ago))
            net_in = by_instance(mql("oci_vcn", "VnicFromNetworkBytes[5m].sum()", week_ago))

        lines, metrics = [title], []
        period = now.strftime("%Y-%m")
        remain_days = max(math.ceil((next_reset - now).total_seconds() / 86400), 1)

        # --- 出站流量（整个账号合计）
        limit_bytes = OCI_EGRESS_LIMIT_TB * 1e12
        out_total = sum(egress.values())
        pct = out_total / limit_bytes * 100
        lines.append(bq(quota("出站流量", pct, fmt_bytes(out_total), f"{OCI_EGRESS_LIMIT_TB:g}TB",
                              fmt_bytes(max(limit_bytes - out_total, 0)))))
        metrics.append(Metric("oci:egress", "Oracle 出站流量", pct, period,
                              f"{fmt_bytes(out_total)} / {OCI_EGRESS_LIMIT_TB:g}TB",
                              days=(next_reset - start).days, limit=limit_bytes, unit="B",
                              table=f"{fmt_bytes(out_total)} / {OCI_EGRESS_LIMIT_TB:g}TB", short="Oracle 出站",
                              reset=next_reset))
        remain_b = max(limit_bytes - out_total, 0)
        rich = Rich("🔴", "Oracle", f"剩 {fmt_bytes(remain_b)} · 日均可用 {fmt_bytes(remain_b / remain_days)}",
                    kv=[("出站", f"{fmt_bytes(out_total)} / {OCI_EGRESS_LIMIT_TB:g}TB"),
                        ("日均可用", fmt_bytes(remain_b / remain_days)), ("重置", rtime(next_reset))],
                    note=esc(OCI_REGION))
        health = {}  # 实例 id -> (CPU 单元格, 网络单元格)，闲置检测开启时才有
        lines.append(f"🔄 {fmt_reset(next_reset)}后重置 <i>({fmt_dt(next_reset)})</i> · "
                     f"出站日均可用 <b>{fmt_bytes(max(limit_bytes - out_total, 0) / remain_days)}</b>")
        notes = [lines[-1]]
        # 面板明细：每台实例一行（本月出站；开了闲置检测再加 CPU / 网络 p95）
        detail = {}
        for i in sorted(instances, key=lambda x: x.display_name):
            detail[i.id] = f"🖥 <b>{esc(i.display_name)}</b> · 出站 {fmt_bytes(egress.get(i.id, 0))}"

        # --- 闲置回收检测（默认隐藏，OCI_IDLE_CHECK=1 开启）
        if OCI_IDLE_CHECK:
            lines.append("")
            lines.append(hdr("💤 闲置检测", f"近 7 天 · 回收线 {OCI_IDLE_LINE:g}%"))
            idle = []  # 每台实例几行，放进引用块
            today = now.strftime("%Y-%m-%d")
            for i in sorted(instances, key=lambda x: x.display_name):
                name = i.display_name
                sc = i.shape_config
                if "A1" in i.shape and sc:
                    shape = f"A1 {sc.ocpus:g}C{sc.memory_in_gbs:g}G"
                elif "Micro" in i.shape:
                    shape = "AMD Micro"
                else:
                    shape = i.shape
                out_line = f"└ 本月出站 {fmt_bytes(egress.get(i.id, 0))}"
                who = f"<b>{esc(name)}</b> <i>{esc(shape)}</i>"
                if i.lifecycle_state != "RUNNING":
                    idle.append(f"⏸ {who} · 状态 <code>{esc(i.lifecycle_state)}</code>")
                    detail[i.id] = f"⏸ {who} · 状态 <code>{esc(i.lifecycle_state)}</code> · 出站 {fmt_bytes(egress.get(i.id, 0))}"
                    health[i.id] = (f"⏸ {esc(i.lifecycle_state)}", "—")
                    continue

                # 网络利用率 = 每 5 分钟收/发中较大的那个，换算成 bps 后除以实例带宽
                bw_gbps = (sc.networking_bandwidth_in_gbps if sc and sc.networking_bandwidth_in_gbps else 0.05)
                o, n_in = net_out.get(i.id, {}), net_in.get(i.id, {})
                net = [max(o.get(t, 0), n_in.get(t, 0)) * 8 / 300 / (bw_gbps * 1e9) * 100 for t in set(o) | set(n_in)]
                net95 = p95(net)
                samples = cpu.get(i.id, [])
                cpu95 = p95(samples) if len(samples) >= 288 else None  # 不足 1 天的数据不判断
                net_txt = f"网络 {net95:.2f}%" if net95 is not None else "网络 无数据"
                young = " · 开机不满 7 天" if now - i.time_created < timedelta(days=7) else ""

                if cpu95 is None:
                    why = "CPU 无数据" if not samples else "CPU 数据不足 1 天"
                    idle.append(f"❔ {who} · {why} · {net_txt}{young}")
                    idle.append("└ Cloud Agent 的 Compute Instance Monitoring 插件没在上报，无法判断")
                    idle.append(out_line)
                    detail[i.id] = f"❔ {who} · {why} · {net_txt} · 出站 {fmt_bytes(egress.get(i.id, 0))}{young}"
                    health[i.id] = (f"❔ {why}", f"{net95:.2f}%" if net95 is not None else "—")
                    continue

                net_low = net95 is None or net95 < OCI_IDLE_LINE
                at_risk = cpu95 < OCI_IDLE_WARN and net_low   # A1 的内存没监控，按最坏情况（偏低）处理
                icon = "🚨" if at_risk and cpu95 < OCI_IDLE_LINE else ("⚠️" if at_risk else "✅")
                cpu_txt = f"<b>{cpu95:.1f}%</b>" if not at_risk else f"<u><b>{cpu95:.1f}%</b></u>"
                idle.append(f"{icon} {who} · CPU p95 {cpu_txt} · {net_txt}{young}")
                idle.append(out_line)
                detail[i.id] = (f"{icon} {who} · CPU p95 {cpu_txt} · {net_txt} · "
                                f"出站 {fmt_bytes(egress.get(i.id, 0))}{young}")
                health[i.id] = (f"{icon} " + (f"<mark><b>{cpu95:.1f}%</b></mark>" if at_risk else f"{cpu95:.1f}%"),
                                f"{net95:.2f}%" if net95 is not None else "—")
                text = ""
                if at_risk:
                    where = f"已低于 {OCI_IDLE_LINE:g}% 回收线" if cpu95 < OCI_IDLE_LINE else f"接近 {OCI_IDLE_LINE:g}% 回收线"
                    text = (f"💤 <b>Oracle {esc(name)}</b>（{esc(shape)}）近 7 天 CPU p95 只有 <b>{cpu95:.1f}%</b>，"
                            f"<u>{where}</u>，有被当作闲置实例回收的风险。可以跑点持续负载把 CPU 拉上去")
                # 有风险时每天提醒一次；恢复后记录清零
                metrics.append(Metric(f"oci_idle:{i.id}", f"Oracle {name} 闲置", 100 if at_risk else 0,
                                      today, "", text))
            lines.append(bq(idle))
            lines.append("<i>ℹ️ 回收需 CPU、网络（A1 还有内存）同时偏低；内存未监控，A1 按最坏情况算</i>")
            notes.append(f"💤 闲置检测 <i>· 近 7 天 p95 · 回收线 {OCI_IDLE_LINE:g}% · A1 内存未监控，按最坏情况算</i>")
            rich.note += f" · 闲置检测：近 7 天 p95，回收线 {OCI_IDLE_LINE:g}%，A1 内存未监控按最坏情况算"
        insts = sorted(instances, key=lambda x: x.display_name)
        if OCI_IDLE_CHECK:
            rich.grids.append((("实例", "CPU p95", "网络 p95", "出站"),
                               [(esc(i.display_name), *health.get(i.id, ("—", "—")), fmt_bytes(egress.get(i.id, 0)))
                                for i in insts]))
        elif len(insts) > 1:
            rich.grids.append((("实例", "出站"), [(esc(i.display_name), fmt_bytes(egress.get(i.id, 0))) for i in insts]))
        return Section("\n".join(lines), metrics, sub=OCI_REGION, detail=list(detail.values()), notes=notes,
                       rich=[rich])
    except Exception as e:
        logger.exception("Oracle 查询失败")
        return Section(f"{title}\n" + err(f"查询失败：{oci_hint(e)}"))


# ---------------------------------------------------------------- 阿里云 CDT
def cdt_enabled() -> bool:
    return os.path.exists(CDT_STATE_PATH)


def cdt_lag_text(st: dict) -> str:
    """cdt-guard 估算的 CDT 滞后时长（算不出时为空）。不用 h:m 格式，免得被 scrub 当成 IPv6"""
    m = st.get("cdt_lag_min")
    if not isinstance(m, (int, float)):
        return ""
    return f" · 约 {m:.0f} 分钟" if m < 90 else f" · 约 {m / 60:.1f} 小时"


def get_aliyun_data() -> Section:
    """读 cdt-guard 的状态快照（不调阿里云 API）。熔断/保活事件由 cdt-guard 自己推送，这里只做展示和额度告警"""
    title = hdr("🟧 Aliyun CDT")
    try:
        with open(CDT_STATE_PATH, encoding="utf-8") as f:
            st = json.load(f)
    except PermissionError:
        return Section(f"{title}\n" + err(f"bot 读不了 {CDT_STATE_PATH}（应为 644，目录 755）"))
    except (OSError, ValueError) as e:
        return Section(f"{title}\n" + err(f"读取状态失败：{type(e).__name__}"))
    if "used_gb" not in st:
        err_msg = st.get("last_error", "")
        return Section(f"{title}\n❔ cdt-guard 还没成功查询过" + (f"\n❌ {esc(err_msg[:120])}" if err_msg else ""))

    now = datetime.now(timezone.utc)
    used, quota_gb, limit = float(st["used_gb"]), float(st["quota_gb"]), float(st["limit_gb"])
    pct = used / quota_gb * 100 if quota_gb else 0
    cn_now = now.astimezone(CDT_TZ)
    next_reset = datetime(cn_now.year + (cn_now.month == 12), cn_now.month % 12 + 1, 1, tzinfo=CDT_TZ)
    remain_days = max(math.ceil((next_reset - now).total_seconds() / 86400), 1)
    remain_to_limit = max(limit - used, 0)

    if st.get("cost_locked"):
        guard = "🛑 费用熔断（已关机）"
    elif st.get("locked"):
        guard = "🛑 流量熔断" + ("（已关机）" if st.get("mode") == "stop" else "（安全组已封禁）")
    elif st.get("hold"):
        guard = "⏸ 暂停自动开机"
    else:
        guard = "✅ 守护中"
    mode = "关机" if st.get("mode") == "stop" else "安全组封禁"
    pool = "海外/香港" if st.get("cls") == "international" else "中国内地"

    lines = [hdr("🟧 Aliyun CDT", f"本月 · {pool}")]
    guard_line = f"🛡 <b>{esc(guard)}</b> · 熔断线 {limit:g}GB（{esc(mode)}）· 距熔断 <b>{fmt_gb(remain_to_limit)}</b>"
    lines.append(bq(quota("流量", pct, fmt_gb(used), fmt_gb(quota_gb), fmt_gb(max(quota_gb - used, 0)))
                    + [guard_line]))
    host = st.get("name") or "ECS"  # 只用实例名称，不显示实例 ID 和公网 IP
    lines.append(f"🖥 <b>{esc(host)}</b> · {esc(st.get('status', '?'))} · "
                 f"{'有公网IP' if st.get('ip') else '无公网IP'} · 速率 {float(st.get('rate_gbh') or 0):.2f}GB/h")
    notes = [guard_line, lines[-1]]
    if st.get("komari_gb") is not None:  # cdt-guard 配了 Komari：实时读数 vs 滞后的 CDT 口径
        k_gb, c_gb = float(st["komari_gb"]), float(st.get("cdt_gb") or 0)
        lines.append(f"📡 实时 <b>{fmt_gb(k_gb)}</b>（Komari）· CDT 口径 {fmt_gb(c_gb)}"
                     + (f" <i>滞后 {fmt_gb(k_gb - c_gb)}{cdt_lag_text(st)}</i>" if k_gb - c_gb >= 1 else ""))
        notes.append(lines[-1])
    if st.get("komari_fail", 0) >= 3:
        lines.append(f"⚠️ <b>读不到 Komari，熔断只能靠滞后的 CDT 数据</b>：{esc(str(st.get('komari_error', ''))[:80])}")
        notes.append(lines[-1])
    detail = []
    if len(st.get("by_region") or {}) > 1:
        lines.append("🗺 " + " · ".join(f"{esc(r)} {fmt_gb(g)}" for r, g in sorted(st["by_region"].items())))
        detail = [f"🗺 {esc(r)} · {fmt_gb(g)}" for r, g in sorted(st["by_region"].items())]
    lines.append(f"🔄 {fmt_reset(next_reset)}后重置 <i>({fmt_dt(next_reset)})</i> · "
                 f"日均可用 <b>{fmt_gb(remain_to_limit / remain_days)}</b>")
    notes.append(lines[-1])
    cost_limit = float(st.get("cost_limit") or 0)
    cost_pct = None
    if cost_limit and st.get("cost_cycle") == cn_now.strftime("%Y-%m"):
        cost, cur = float(st.get("cost") or 0), st.get("currency", "USD")
        cost_pct = cost / cost_limit * 100
        lines.append(f"💰 本月应付 <b>{cost:.2f}</b> / 熔断 {cost_limit:g} {esc(cur)} <i>（账单有几小时延迟）</i>")
    if st.get("cost_error"):
        lines.append(f"⚠️ <b>账单查询失败，费用熔断暂时失效</b>：{esc(str(st['cost_error'])[:80])}")
        notes.append(lines[-1])

    age_min = (time.time() - float(st.get("updated", 0))) / 60
    stale = age_min >= CDT_STALE_MIN
    if st.get("fail"):
        lines.append(f"⚠️ <b>cdt-guard 最近 {esc(st['fail'])} 次查询失败</b>：{esc(str(st.get('last_error', ''))[:100])}")
        notes.append(lines[-1])
    if stale:
        lines.append(f"⚠️ <b>数据已 {age_min:.0f} 分钟未更新</b>，检查 <code>cdt-guard.timer</code>")
        notes.append(lines[-1])

    period = cn_now.strftime("%Y-%m")
    days = cycle_days(next_reset)
    metrics = [
        Metric("aliyun:cdt", "阿里云 CDT 流量", pct, period, f"{used:.1f} / {quota_gb:g}GB",
               days=days, limit=quota_gb, unit="GB",
               table=f"{fmt_gb(used)} / {fmt_gb(quota_gb)}", short="阿里云 CDT", reset=next_reset),
        *([Metric("aliyun:cost", "阿里云本月费用（相对费用熔断线）", cost_pct, period,
                  f"{float(st.get('cost') or 0):.2f} / {cost_limit:g} {st.get('currency', 'USD')}",
                  days=days, limit=cost_limit, unit=st.get("currency", "USD"))]
          if cost_pct is not None else []),
        # 快照长时间不更新 = 熔断失效，每天提醒一次
        Metric("aliyun:cdt_stale", "cdt-guard 状态", 100 if stale else 0, now.strftime("%Y-%m-%d"), "",
               f"⚠️ <b>cdt-guard 已 {age_min:.0f} 分钟没有更新状态</b>，阿里云 CDT 熔断可能失效。"
               f"在服务器上运行 <code>bash init.sh status</code> 检查" if stale else ""),
    ]
    # rich：守护状态放总表下面（最要紧的一行），其余进折叠块
    g_icon, g_text = guard.split(" ", 1)
    top = f"🛡 CDT {esc(g_text)} · 距熔断 <b>{fmt_gb(remain_to_limit)}</b> · 实例 {esc(st.get('status', '?'))}"
    if g_icon != "✅":
        top = f"{g_icon} <b>CDT {esc(g_text)}</b> · 距熔断 {fmt_gb(remain_to_limit)} · 实例 {esc(st.get('status', '?'))}"
    kv = [("熔断线", f"{limit:g}GB · {esc(mode)}"), ("距熔断", f"<b>{fmt_gb(remain_to_limit)}</b>"),
          ("日均可用", fmt_gb(remain_to_limit / remain_days)),
          ("当前速率", f"{float(st.get('rate_gbh') or 0):.2f}GB/h")]
    if st.get("komari_gb") is not None:
        kv.append(("实时 / CDT 口径", f"{fmt_gb(float(st['komari_gb']))} / {fmt_gb(float(st.get('cdt_gb') or 0))}"
                   + cdt_lag_text(st)))
    bill = ""
    if cost_pct is not None:
        cost, cur = float(st.get("cost") or 0), st.get("currency", "USD")
        kv.append(("本月应付", f"{cost:.2f} / {cost_limit:g} {esc(cur)}"))
        bill = f"阿里云 <b>{cost:.2f}</b> / 熔断 {cost_limit:g} {esc(cur)}"
    kv.append(("重置", rtime(next_reset)))
    grids = [(("实例", "状态", "公网 IP"), [(esc(host), esc(st.get("status", "?")), "有" if st.get("ip") else "无")])]
    if len(st.get("by_region") or {}) > 1:
        grids.append((("地域", "用量"), [(esc(r), fmt_gb(g)) for r, g in sorted(st["by_region"].items())]))
    rich = Rich("🟧", "阿里云 CDT", f"剩 {fmt_gb(max(quota_gb - used, 0))} · 距熔断 {fmt_gb(remain_to_limit)}",
                kv=kv, grids=grids, lines=[x for x in notes if x.startswith("⚠️")], top=[top], bill=bill,
                note=f"{pool} · 账单有几小时延迟")
    return Section("\n".join(lines), metrics, sub=f"本月 · {pool}", detail=detail, notes=notes, rich=[rich])


# ---------------------------------------------------------------- 汇总 / 缓存
PROVIDERS = [  # (是否启用, 查询函数, 名称, Sonde 面板上的「厂商: 名称」)
    (lambda: bool(BWH_API_KEY and BWH_VEID), get_bwh_data, "BWH", ("BandwagonHost", "VPS")),
    (lambda: True, get_aws_data, "Lightsail", ("AWS", "Lightsail")),
    (lambda: True, get_cloudfront_data, "CloudFront", ("AWS", "CloudFront")),
    (lambda: AWS_BILL, get_aws_bill_data, "AWS 账单", ("AWS", "账单")),
    (lambda: bool(CLOUDFLARE_API_TOKEN and CLOUDFLARE_ACCOUNT_ID), get_cloudflare_data, "Cloudflare", ("Cloudflare", "")),
    (oci_enabled, get_oracle_data, "Oracle Cloud", ("OracleCloud", "用量")),
    (cdt_enabled, get_aliyun_data, "Aliyun CDT", ("AlibabaCloud", "CDT")),
]

_cache = {"ts": 0.0, "data": []}
_cache_lock = None


async def run_provider(fn, name: str):
    """在线程里跑一个来源的查询（都是阻塞 IO），最多等 PROVIDER_TIMEOUT_SEC 秒；返回 (Section, 耗时秒)。
    超时后线程本身还会跑完，但结果不再等它"""
    t0 = time.monotonic()
    try:
        sec = await asyncio.wait_for(asyncio.to_thread(fn), PROVIDER_TIMEOUT_SEC)
    except asyncio.TimeoutError:
        logger.warning("%s 查询超过 %gs，本轮跳过", name, PROVIDER_TIMEOUT_SEC)
        sec = Section(f"<b>{esc(name)}</b>\n" + err(f"查询超时（超过 {PROVIDER_TIMEOUT_SEC:g} 秒），本轮跳过"))
    return sec, time.monotonic() - t0


async def collect_sections(max_age: float = 30) -> list:
    """并发查询所有已启用的来源；max_age 秒内的结果复用，避免定时播报与告警检查撞车时重复请求"""
    global _cache_lock
    if _cache_lock is None:
        _cache_lock = asyncio.Lock()
    async with _cache_lock:
        if _cache["data"] and time.monotonic() - _cache["ts"] < max_age:
            return _cache["data"]
        t0 = time.monotonic()
        active = [(fn, name, gl) for enabled, fn, name, gl in PROVIDERS if enabled()]
        done = await asyncio.gather(*(run_provider(fn, name) for fn, name, _ in active))
        results = [sec for sec, _ in done]
        for sec, (_, name, (group, label)) in zip(results, active):
            sec.name, sec.group = name, group
            sec.label = sec.label or label
        logger.info("本轮查询 %.1fs：%s", time.monotonic() - t0,
                    " · ".join(f"{name} {dt:.1f}s" for (_, name, _), (_, dt) in zip(active, done)))
        _cache["ts"], _cache["data"] = time.monotonic(), results
        return _cache["data"]


def attention(sections: list) -> str:
    """报告开头的摘要：越过最低告警线的指标全部列出来；都正常时只给一行"""
    line = min(ALERT_THRESHOLDS) if ALERT_THRESHOLDS else 80
    ms = [m for s in sections for m in s.metrics if m.pct is not None and m.notify]
    hot = sorted((m for m in ms if m.pct >= line), key=lambda m: -m.pct)
    if hot:
        rows = []
        for m in hot:
            if m.text:  # 闲置、状态过期这类提醒，没有百分比可言
                rows.append(f"⚠️ <b>{esc(m.label)}</b>")
            else:
                rows.append(f"{status_icon(m.pct)} <b>{esc(m.label)}</b> <u><b>{m.pct:.1f}%</b></u>"
                            f" · <code>{esc(m.detail)}</code>")
        return f"🔥 <b>需要关注 · {len(hot)} 项</b>\n" + bq(rows)
    quotas = [m for m in ms if not m.text]
    if not quotas:
        return ""
    top = max(quotas, key=lambda m: m.pct)
    return f"✅ <b>全部额度正常</b> · <i>最高 {esc(top.label)} {top.pct:.1f}%</i>"


SEP = "\n\n"


async def build_report(title: str = "📊 用量报告", max_age: float = 30) -> str:
    sections = await collect_sections(max_age)
    now = datetime.now(REPORT_TZ)
    head = f"<b>{esc(title)}</b>\n<i>{fmt_date(now)} {now:%H:%M} {esc(now.tzname())}</i>"
    summary = attention(sections)
    interval = f"{REPORT_INTERVAL_SEC / 3600:g}小时" if REPORT_INTERVAL_SEC > 0 else "已关闭"
    alerts = "/".join(f"{t:g}%" for t in ALERT_THRESHOLDS)
    foot = f"<i>⏱ 播报间隔 {interval} · 告警线 {alerts}</i>"
    return SEP.join([head] + ([summary] if summary else []) + [s.text for s in sections] + [foot])


# ---------------------------------------------------------------- rich 报告
# 版式：标题 → 灰色时间 → 结论（全部正常一行 / 需要关注的引用块）→ 额度总表（按占比排序）→ 账单、守护 → 分隔线
# → 每个来源一个折叠块（有问题的默认展开、排前面）→ 页脚。醒目格式（粗体行名、<mark>）只给越线的项
R_ = ' align="right"'


def _rich_table(head: tuple, rows: list, kv: bool = False) -> str:
    """第一列左对齐，其余右对齐；kv=True 时没有表头（键值表）"""
    def cells(row, tag):
        return "".join(f"<{tag}>{sp(str(c))}</{tag}>" if i == 0 else f"<{tag}{R_}>{sp(str(c))}</{tag}>"
                       for i, c in enumerate(row))
    th = "" if kv else f"<tr>{cells(head, 'th')}</tr>"
    return "<table compact>" + th + "".join(f"<tr>{cells(r, 'td')}</tr>" for r in rows) + "</table>"


def _rich_blocks(sections: list) -> list:
    blocks = []
    for s in sections:
        if s.rich:
            for b in s.rich:
                b.metrics = b.metrics or (s.metrics if len(s.rich) == 1 else [])
            blocks += s.rich
            continue
        name = esc(s.name or s.label or "?")
        if s.empty:
            blocks.append(Rich("", name, empty=True))
        else:  # 查询失败 / 超时：第一行是来源标题，后面是原因
            body = s.text.split("\n", 1)
            blocks.append(Rich("❌", name, error=body[-1], metrics=s.metrics))
    return blocks


def build_rich(sections: list, title: str = "📊 用量报告") -> str:
    now = datetime.now(REPORT_TZ)
    line = min(ALERT_THRESHOLDS) if ALERT_THRESHOLDS else 80
    blocks = _rich_blocks(sections)
    metrics = [m for s in sections for m in s.metrics]
    is_hot = lambda m: m.notify and m.pct is not None and m.pct >= line  # noqa: E731
    hot_ids = {id(m) for m in metrics if is_hot(m)}

    # 结论：越线的额度、提醒（闲置、状态过期等）、查询失败的来源
    rows = []
    for m in sorted((m for m in metrics if id(m) in hot_ids), key=lambda m: -m.pct):
        if m.text:
            rows.append(m.text)
        else:
            tail = f" · {fmt_reset(m.reset)}后重置" if m.reset else ""
            rows.append(f"<b>{esc(m.short or m.label)} {m.pct:.1f}%</b> · {sp(esc(m.table or m.detail))}{tail}")
    rows += [f"❌ <b>{b.name}</b> 查询失败" for b in blocks if b.error]
    head = [f"<h3>{'🔥 ' + esc(title.split(' ', 1)[-1]) + f' · {len(rows)} 项需要关注' if rows else esc(title)}</h3>",
            f"<footer>{now:%m-%d %H:%M} {esc(now.tzname())}</footer>"]
    if rows:
        head.append("<blockquote>" + "<br>".join(rows) + "</blockquote>")
    else:
        quotas = [m for m in metrics if m.notify and not m.text and m.pct is not None]
        top = max(quotas, key=lambda m: m.pct, default=None)
        head.append("<p>✅ <b>全部正常</b>" + (f" · 最高 {esc(top.short or top.label)} <b>{top.pct:.1f}%</b>"
                                              if top else "") + "</p>")

    # 额度总表
    table = sorted((m for m in metrics if m.table), key=lambda m: -m.pct)
    if table:
        body = []
        for m in table:
            name, pct = esc(m.short or m.label), f"<b>{m.pct:.1f}%</b>"
            if id(m) in hot_ids:
                name, pct = f"<b>{name}</b>", f"<mark>{pct}</mark>"
            reset = fmt_reset(m.reset).replace("小时", "时") if m.reset else "—"
            body.append(f"<tr><td>{name}</td><td{R_}>{sp(esc(m.table))}</td><td{R_}>{pct}</td><td{R_}>{reset}</td></tr>")
        head.append(f"<table striped compact><tr><th>额度</th><th{R_}>已用 / 总量</th><th{R_}>占比</th>"
                    f"<th{R_}>重置</th></tr>" + "".join(body) + "</table>")
    bills = [b.bill for b in blocks if b.bill]
    if bills:
        head.append("<p>💰 本月账单 · " + " · ".join(bills) + "</p>")
    head += [f"<p>{sp(t)}</p>" for b in blocks for t in b.top]

    # 折叠块：有问题的（越线、提醒、失败、有警告段落）默认展开并排前面
    shown = [b for b in blocks if not b.empty]
    opened = {id(b) for b in shown if b.error or b.lines and any("⚠️" in x or "❌" in x for x in b.lines)
              or any(id(m) in hot_ids for m in b.metrics)}
    shown.sort(key=lambda b: id(b) not in opened)
    parts = []
    for b in shown:
        summary = f"{b.icon} <b>{b.name}</b>" + (f" · {sp(b.summary)}" if b.summary else "")
        if b.error:
            summary += " · 查询失败"
        inner = []
        if b.kv:
            inner.append(_rich_table((), b.kv, kv=True))
        inner += [_rich_table(h, r) for h, r in b.grids if r]
        inner += [f"<p>{x}</p>" for x in b.lines]
        if b.error:
            inner.append(f"<p>{b.error.replace(chr(10), '<br>')}</p>")
        if b.note:
            inner.append(f"<footer>{sp(b.note)}</footer>")
        tag = "<details open>" if id(b) in opened else "<details>"
        parts.append(f"{tag}<summary>{summary}</summary>{''.join(inner)}</details>")

    foot = []
    empty = [b.name for b in blocks if b.empty]
    if empty:
        foot.append("无资源：" + " · ".join(empty))
    if len(sections) > 1:  # 单个来源的查询不写播报设置
        interval = f"每 {REPORT_INTERVAL_SEC / 3600:g} 小时播报" if REPORT_INTERVAL_SEC > 0 else "定时播报已关闭"
        foot += [interval, "告警线 " + " / ".join(f"{t:g}%" for t in ALERT_THRESHOLDS)]
    tail = ["<hr/>"] + parts if parts else []
    if foot:
        tail.append(f"<footer>{' · '.join(foot)}</footer>")
    return "".join(head + tail)


RICH_MAX = 32000  # Telegram rich message 上限 32768 字符，留点余量


async def send_report(bot_, chat_id: int, sections: list, title: str, classic: str, placeholder=None):
    """REPORT_STYLE=rich 时发 rich message（有 placeholder 就原地改它）；失败或太长时退回 classic，消息不丢"""
    if REPORT_STYLE == "rich":
        doc = scrub(build_rich(sections, title))
        if len(doc) <= RICH_MAX:
            # skip_entity_detection：实例名、主机名（如 xxx.LA）不被自动识别成链接
            kw = {"chat_id": chat_id, "rich_message": {"html": doc, "skip_entity_detection": True}}
            try:
                if placeholder is not None:
                    await bot_.do_api_request("editMessageText", api_kwargs={**kw, "message_id": placeholder.message_id})
                else:
                    await bot_.do_api_request("sendRichMessage", api_kwargs=kw)
                return
            except TelegramError as e:
                logger.warning("rich 消息发送失败，改用 classic：%s", e)
        else:
            logger.warning("rich 消息 %d 字符，超过上限，改用 classic", len(doc))
    chunks = chunk_text(classic)
    first = 0
    if placeholder is not None:
        await send_html(placeholder.edit_text, chunks[0])
        first = 1
    for c in chunks[first:]:
        await send_html(lambda t, **kw: bot_.send_message(chat_id=chat_id, text=t, **kw), c)


def strip_html(text: str) -> str:
    return html.unescape(re.sub(r"<[^>]+>", "", text))


def chunk_text(text: str, limit: int = 3900) -> list:
    """Telegram 单条消息上限 4096 字符。按空行分段拆，保证引用块、表格这些标签不会被拆开；
    单独一段就超长时（极少见），去掉这段的标签再按行拆，免得出现不成对的标签"""
    chunks, cur = [], ""
    for para in text.split(SEP):
        pieces = [para]
        if len(para) > limit:
            pieces, buf = [], ""
            for line in esc(strip_html(para)).split("\n"):
                if buf and len(buf) + len(line) + 1 > limit:
                    pieces.append(buf)
                    buf = ""
                buf = f"{buf}\n{line}" if buf else line[:limit]
            pieces.append(buf)
        for piece in pieces:
            if cur and len(cur) + len(SEP) + len(piece) > limit:
                chunks.append(cur)
                cur = ""
            cur = f"{cur}{SEP}{piece}" if cur else piece
    if cur:
        chunks.append(cur)
    return chunks or [""]


async def send_html(send, text: str):
    """用 HTML 格式发送；万一某处没转义干净导致 Telegram 解析失败，退回纯文本重发，消息不丢"""
    text = scrub(text)
    try:
        return await send(text, parse_mode=ParseMode.HTML)
    except BadRequest as ex:
        if "entit" not in str(ex).lower() and "tag" not in str(ex).lower():
            raise
        logger.warning("HTML 解析失败，改用纯文本发送：%s", ex)
        return await send(strip_html(text))


# ---------------------------------------------------------------- Sonde 上报
def sonde_report(sections: list) -> None:
    if not (SONDE_URL and SONDE_TOKEN):
        return
    providers, series = [], {}

    def card(name, group, text, metric_list, empty, sub="", detail=(), notes=()):
        metrics = []
        for m in metric_list:
            alert = bool(m.text) or not m.detail  # 闲置、状态过期这类提醒（没有用量数字）：只有触发 / 未触发
            item = {"key": m.key, "label": m.label, "pct": round(float(m.pct or 0), 2),
                    "detail": scrub(m.detail), "alert": alert}
            if not alert:
                item.update(kind=m.kind, days=m.days, limit=m.limit, unit=m.unit)
            metrics.append(item)
            if not alert and len(series) < 40:
                series[m.key] = round(float(m.pct or 0), 3)
        # sub / detail / notes：面板按「指标 → 明细（引用块）→ 状态」三层排
        providers.append({"name": name, "group": group, "ok": "❌" not in text, "empty": empty,
                          "metrics": metrics, "sub": scrub(sub),
                          "detail": [scrub(x) for x in detail], "notes": [scrub(x) for x in notes]})

    for s in sections:
        if s.parts:  # Cloudflare：每一块单独一张卡
            for pt in s.parts:
                card(pt["name"], s.group or s.name, pt["text"], pt["metrics"], pt["empty"],
                     pt["sub"], pt["detail"], pt["notes"])
        else:
            # 查询失败时只有 text（一行错误），放进状态行
            notes = s.notes or ([] if s.metrics or s.detail else s.text.split("\n")[1:])
            card(s.label or s.name or "?", s.group, s.text, s.metrics, s.empty, s.sub, s.detail, notes)
    bills = [s.bill for s in sections if s.bill]
    for b in bills:  # 账单走势也画曲线
        series[f"bill:{b['name']}"] = b["amount"]
    body = {"source": "traffic-bot", "ts": int(time.time()), "interval": ALERT_CHECK_SEC,
            "data": {"providers": providers, "thresholds": ALERT_THRESHOLDS, "bills": bills}, "series": series}
    try:
        r = requests.post(f"{SONDE_URL}/ingest", json=body, timeout=5,
                          headers={"Authorization": f"Bearer {SONDE_TOKEN}"})
        if r.status_code != 200:
            logger.warning("Sonde 上报失败：HTTP %s%s", r.status_code, "（SONDE_TOKEN 不对）" if r.status_code == 401 else "")
        else:
            logger.info("已上报 Sonde（%d 个来源）", len(providers))
    except requests.RequestException as e:
        logger.warning("Sonde 上报失败：%s", type(e).__name__)


# ---------------------------------------------------------------- 告警
def load_state() -> dict:
    try:
        with open(STATE_PATH, encoding="utf-8") as f:
            return json.load(f)
    except FileNotFoundError:
        return {}
    except (ValueError, OSError) as e:
        logger.warning("读取告警状态失败，按空状态处理：%s", e)
        return {}


def save_state(state: dict) -> None:
    try:
        tmp = STATE_PATH + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(state, f, ensure_ascii=False)
        os.replace(tmp, STATE_PATH)
    except OSError as e:
        logger.warning("保存告警状态失败（重启后可能重复告警）：%s", e)


def pick_level(pct: float) -> float:
    reached = [t for t in ALERT_THRESHOLDS if pct >= t]
    return max(reached) if reached else 0


STATE_KEEP_DAYS = 7  # 告警记录里这么多天没再出现的指标（实例删了、Worker 改名了）会被清掉


def evaluate_alerts(metrics: list, state: dict, today: str = "") -> list:
    """已用比例首次越过更高一档阈值时返回告警文本；周期变化（新的一天/月）后记录清零。会原地更新 state。
    每条记录带 seen（最后出现的 UTC 日期），超过 STATE_KEEP_DAYS 天没出现就删掉，文件不会越积越大"""
    today = today or datetime.now(timezone.utc).strftime("%Y-%m-%d")
    messages = []
    for m in metrics:
        if not m.notify:
            continue
        prev = state.get(m.key) or {}
        prev_level = prev.get("level", 0) if prev.get("period") == m.period else 0
        level = pick_level(m.pct)
        if level > prev_level:
            if m.text:
                messages.append(m.text)
            else:
                icon = "🚨" if level >= 95 else "⚠️"
                messages.append(f"{icon} <b>{esc(m.label)}</b> 已用 <u><b>{m.pct:.1f}%</b></u>"
                                f"（<code>{esc(m.detail)}</code>）· 超过 {level:g}% 阈值")
        state[m.key] = {"period": m.period, "level": level, "seen": today}
    cutoff = (datetime.strptime(today, "%Y-%m-%d") - timedelta(days=STATE_KEEP_DAYS)).strftime("%Y-%m-%d")
    for k in [k for k, v in state.items() if (v or {}).get("seen", "") < cutoff]:
        del state[k]
    return messages


async def push_sonde(sections: list) -> None:
    """有完整数据（全部来源）时上报 Sonde；只查单个来源的指令不报，免得面板上其他来源消失"""
    if SONDE_URL and SONDE_TOKEN:
        await asyncio.to_thread(sonde_report, sections)


async def sonde_job(context: ContextTypes.DEFAULT_TYPE):
    """启动后上报一次，面板上马上有数据（之后跟着告警检查每 ALERT_CHECK_MINUTES 分钟一次）"""
    await push_sonde(await collect_sections(max_age=30))


async def alert_job(context: ContextTypes.DEFAULT_TYPE):
    sections = await collect_sections(max_age=30)
    await push_sonde(sections)  # 和告警共用一次查询；没有聊天对象时也照常上报
    chats = ALLOWED_CHAT_IDS or context.application.bot_data.get("chats", set())
    if not chats:
        return
    metrics = [m for s in sections for m in s.metrics]
    old = load_state()
    state = json.loads(json.dumps(old))
    messages = evaluate_alerts(metrics, state)

    delivered = not messages
    if messages:
        now = datetime.now(REPORT_TZ)
        text = (f"🚨 <b>用量告警</b>  <i>{fmt_date(now)} {now:%H:%M}</i>\n"
                + bq(messages) + "\n<i>发 /check 查看完整报告</i>")
        for chat_id in chats:
            try:
                await send_html(lambda t, **kw: context.bot.send_message(chat_id=chat_id, text=t, **kw), text)
                delivered = True
            except Exception:
                logger.exception("告警发送失败 chat_id=%s", chat_id)
    if delivered and state != old:  # 全部发送失败时不落盘，下个周期会重试
        save_state(state)


# ---------------------------------------------------------------- Bot 指令
def restricted(func):
    """只允许 ALLOWED_CHAT_IDS 中的 chat 使用"""
    @wraps(func)
    async def wrapper(update: Update, context: ContextTypes.DEFAULT_TYPE):
        chat = update.effective_chat
        if ALLOWED_CHAT_IDS and (chat is None or chat.id not in ALLOWED_CHAT_IDS):
            logger.warning("拒绝未授权访问 chat_id=%s", chat.id if chat else None)
            return
        return await func(update, context)
    return wrapper


def schedule_report(job_queue, chat_id: int):
    if REPORT_INTERVAL_SEC <= 0:
        return
    name = f"report-{chat_id}"
    if not job_queue.get_jobs_by_name(name):
        job_queue.run_repeating(send_auto_report, interval=REPORT_INTERVAL_SEC, first=30, chat_id=chat_id, name=name)


@restricted
async def start(update: Update, context: ContextTypes.DEFAULT_TYPE):
    chat_id = update.effective_chat.id
    context.application.bot_data.setdefault("chats", set()).add(chat_id)
    schedule_report(context.job_queue, chat_id)
    interval = f"每 {REPORT_INTERVAL_SEC / 3600:g} 小时自动播报一次" if REPORT_INTERVAL_SEC > 0 else "定时播报已关闭"
    thresholds = "/".join(f"{t:g}%" for t in ALERT_THRESHOLDS)
    await update.message.reply_text(
        "流量监控助手已启动。\n"
        "/check - 查询全部\n/cloudfront - 只查 CloudFront\n/cloudflare - 只查 Cloudflare\n"
        "/bill - 只查 AWS 账单\n/oracle - 只查 Oracle Cloud\n/aliyun - 只查阿里云 CDT\n"
        f"{interval}；用量越过 {thresholds} 会立即推送告警。"
    )


@restricted
async def check(update: Update, context: ContextTypes.DEFAULT_TYPE):
    msg = await update.message.reply_text("⏳ 正在查询中...")
    classic = await build_report(max_age=10)
    await send_report(context.bot, update.effective_chat.id, await collect_sections(max_age=60), "📊 用量报告",
                      classic, placeholder=msg)
    await push_sonde(await collect_sections(max_age=60))  # 刚查过，直接用缓存


async def _single(update: Update, label: str, fn):
    msg = await update.message.reply_text(f"⏳ 正在查询 {label}...")
    section, _ = await run_provider(fn, label)
    section.name = section.name or label
    await send_report(update.get_bot(), update.effective_chat.id, [section], f"📊 {label}", section.text,
                      placeholder=msg)


@restricted
async def cloudfront_command(update: Update, context: ContextTypes.DEFAULT_TYPE):
    await _single(update, "CloudFront", get_cloudfront_data)


@restricted
async def cloudflare_command(update: Update, context: ContextTypes.DEFAULT_TYPE):
    if not (CLOUDFLARE_API_TOKEN and CLOUDFLARE_ACCOUNT_ID):
        await update.message.reply_text("未配置 CLOUDFLARE_API_TOKEN / CLOUDFLARE_ACCOUNT_ID")
        return
    await _single(update, "Cloudflare", get_cloudflare_data)


@restricted
async def bill_command(update: Update, context: ContextTypes.DEFAULT_TYPE):
    _bill_cache["ts"] = 0  # 手动查询时跳过缓存
    await _single(update, "AWS 账单", get_aws_bill_data)


@restricted
async def oracle_command(update: Update, context: ContextTypes.DEFAULT_TYPE):
    if not oci_enabled():
        await update.message.reply_text("未配置 OCI_TENANCY / OCI_USER / OCI_FINGERPRINT")
        return
    await _single(update, "Oracle Cloud", get_oracle_data)


@restricted
async def aliyun_command(update: Update, context: ContextTypes.DEFAULT_TYPE):
    arg = context.args[0].lower() if context.args else ""
    if arg in ("hold", "release"):
        hold = arg == "hold"
        tmp = CDT_REQUEST_PATH + ".tmp"
        try:
            with open(tmp, "w", encoding="utf-8") as f:
                json.dump({"hold": hold, "ts": time.time()}, f)
            os.chmod(tmp, 0o644)
            os.replace(tmp, CDT_REQUEST_PATH)
        except OSError as e:
            await update.message.reply_text(f"写请求失败：{type(e).__name__}")
            return
        await update.message.reply_text(
            "⏸ 已请求暂停 cdt-guard 自动开机，下一轮检查（≤5 分钟）生效。\n"
            "关机前先发这条；恢复自动开机：/cdt release" if hold else
            "▶️ 已请求恢复自动开机，下一轮检查（≤5 分钟）生效")
        return
    if arg:
        await update.message.reply_text("用法：/cdt 查询 · /cdt hold 暂停自动开机 · /cdt release 恢复")
        return
    if not cdt_enabled():
        await update.message.reply_text(f"没有找到 {CDT_STATE_PATH}，cdt-guard 还没安装或还没运行过")
        return
    await _single(update, "阿里云 CDT", get_aliyun_data)


async def send_auto_report(context: ContextTypes.DEFAULT_TYPE):
    report = await build_report("🔔 定时播报")
    sections = await collect_sections(max_age=60)
    await push_sonde(sections)
    await send_report(context.bot, context.job.chat_id, sections, "🔔 定时播报", report)


@restricted
async def help_command(update: Update, context: ContextTypes.DEFAULT_TYPE):
    await update.message.reply_text(
        "/start - 开启定时播报与告警\n/check - 查询全部\n"
        "/cloudfront（或 /cf）- 只查 CloudFront\n/cloudflare - 只查 Cloudflare\n"
        "/bill - 只查 AWS 账单\n/oracle（或 /oci）- 只查 Oracle Cloud\n"
        "/aliyun（或 /cdt）- 只查阿里云 CDT\n"
        "/cdt hold · /cdt release - 暂停 / 恢复 cdt-guard 自动开机（手动关机前先发 hold）"
    )


def main():
    if not BOT_TOKEN:
        raise SystemExit("请设置环境变量 BOT_TOKEN")
    if not ALLOWED_CHAT_IDS:
        logger.warning("未设置 ALLOWED_CHAT_IDS，任何人都能查询你的用量，且重启后告警推送对象会丢失！")

    logger.info("定时播报间隔：%s；告警线 %s；告警检查每 %d 分钟",
                f"{REPORT_INTERVAL_SEC / 3600:g} 小时" if REPORT_INTERVAL_SEC > 0 else "已关闭",
                "/".join(f"{t:g}%" for t in ALERT_THRESHOLDS), ALERT_CHECK_SEC // 60)
    app = Application.builder().token(BOT_TOKEN).build()
    if app.job_queue is None:
        raise SystemExit('缺少 job-queue 组件：pip install "python-telegram-bot[job-queue]"')

    app.add_handler(CommandHandler("start", start))
    app.add_handler(CommandHandler("check", check))
    app.add_handler(CommandHandler(["cloudfront", "cf"], cloudfront_command))
    app.add_handler(CommandHandler("cloudflare", cloudflare_command))
    app.add_handler(CommandHandler(["oracle", "oci"], oracle_command))
    app.add_handler(CommandHandler(["bill", "awsbill"], bill_command))
    app.add_handler(CommandHandler(["aliyun", "cdt"], aliyun_command))
    app.add_handler(CommandHandler("help", help_command))

    # 启动时直接为白名单 chat 注册定时播报，重启后无需再发 /start
    for chat_id in ALLOWED_CHAT_IDS:
        schedule_report(app.job_queue, chat_id)
    app.job_queue.run_repeating(alert_job, interval=ALERT_CHECK_SEC, first=60, name="alerts")
    if SONDE_URL and SONDE_TOKEN:
        app.job_queue.run_once(sonde_job, when=15, name="sonde-startup")
        logger.info("Sonde 上报已开启：启动 15 秒后一次，之后每 %d 分钟（随告警检查）", ALERT_CHECK_SEC // 60)

    app.run_polling(allowed_updates=[Update.MESSAGE])


if __name__ == "__main__":
    main()
