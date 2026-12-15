#!/usr/bin/env python3
"""cfst-ddns netwatch：每分钟采集一次网络和 sing-box 的状态，存进 SQLite（/var/lib/cfst-ddns/netwatch.db），
供以后分析晚高峰断线。只观测：不测速、不改 DNS、不发 Telegram / Sonde。

  netwatch.py collect          采集一轮（cfst-ddns-netwatch.timer 每分钟调用，以 cfst-ddns 用户运行，探测走直连）
  netwatch.py report [天数]    汇总报告，默认 5 天（root 运行）
  netwatch.py status           采集是否正常
  netwatch.py sql "SELECT …"   只读查询，制表符分隔；lt(ts) / lh(ts) / ld(ts) / pk(ts) 把时间戳换成本地时间 / 小时 / 日期 / 是否晚高峰

每轮记下：
  probe   直连 TCP 握手（每个实例当前的 IP + 榜单里的前几名备选，各 NETWATCH_PINGS 次）：成功数、慢（≥900ms，SYN 重传过）、延迟
  e2e     经本机代理（NETWATCH_PROXY）请求 NETWATCH_URL：成没成功、耗时、走的哪个出站（从 sing-box 日志里认）
  sock    sing-box 连到各实例当前 IP 的 TCP 连接（ss -ti）：条数、新建 / 消失（= 底层连接被替换）、重传、RTT
  run     本机 TCP 重传、网卡收发字节（与上一轮的差）、cfst 是否正在测速、读了多少行 sing-box 日志
  sb_err / sb_ev / sb_min   sing-box 日志（NETWATCH_SB）里的错误（出站、类型、连接存活时长）、xmux 熔断 / 剔除 /
          新建连接、上行被服务端结束、每分钟每个出站新开的连接数
"""
import os
import re
import sys
import json
import time
import shutil
import socket
import sqlite3
import bisect
import statistics
import subprocess
import threading
import unicodedata
from collections import defaultdict
from datetime import datetime
from functools import lru_cache

try:
    from zoneinfo import ZoneInfo
except ImportError:  # Python < 3.9
    ZoneInfo = None

SD = (os.environ.get("STATE_DIRECTORY") or "/var/lib/cfst-ddns").split(":")[0]
DB = os.path.join(SD, "netwatch.db")
CURSOR = os.path.join(SD, "netwatch.cursor")
ENV_FILE = "/etc/cfst-ddns.env"
KEYS = ("TIMEZONE", "PEAK_HOURS", "NETWATCH_PINGS", "NETWATCH_ALT", "NETWATCH_PROXY",
        "NETWATCH_URL", "NETWATCH_SB", "NETWATCH_DAYS")
BACKFILL = "-3d"           # 第一次运行时补读多久以前的 sing-box 日志
CONN_TTL = 7200            # 连接 ID → 出站的对应关系保留多久（秒）
SLOW_MS = 900              # 握手 ≥ 这么久 = SYN 或 SYN-ACK 丢过一次（重传间隔 1s）
MASS_MIN = 5               # 同一秒 ≥ 这么多条 H2 流一起断 = 集体断线
READ_BUDGET = 200          # 一轮最多花多少秒读 sing-box 日志（补读时分几轮读完，不超过单元的 TimeoutStartSec）

SCHEMA = """
CREATE TABLE IF NOT EXISTS run(ts INTEGER PRIMARY KEY, dur REAL, busy INTEGER, sb_lines INTEGER, sb_first INTEGER,
  sb_last INTEGER, dt REAL, retr INTEGER, segs INTEGER, rx INTEGER, tx INTEGER, note TEXT);
CREATE TABLE IF NOT EXISTS probe(ts INTEGER, inst TEXT, ip TEXT, colo TEXT, cur INTEGER, sent INTEGER, ok INTEGER,
  slow INTEGER, lat_med REAL, lat_max REAL);
CREATE TABLE IF NOT EXISTS e2e(ts INTEGER, ok INTEGER, code INTEGER, rc INTEGER, t_tls REAL, t_total REAL, ob TEXT);
CREATE TABLE IF NOT EXISTS sock(ts INTEGER, inst TEXT, n INTEGER, new INTEGER, gone INTEGER, segs INTEGER,
  retr INTEGER, rtt_med REAL, rtt_max REAL);
CREATE TABLE IF NOT EXISTS sb_err(ts INTEGER, ob TEXT, kind TEXT, age REAL);
CREATE TABLE IF NOT EXISTS sb_ev(ts INTEGER, ob TEXT, ev TEXT);
CREATE TABLE IF NOT EXISTS sb_min(ts INTEGER, ob TEXT, conns INTEGER, PRIMARY KEY(ts, ob));
CREATE TABLE IF NOT EXISTS conn(id TEXT PRIMARY KEY, ob TEXT, ts INTEGER);
CREATE TABLE IF NOT EXISTS sock_prev(k TEXT PRIMARY KEY, ip TEXT, ts INTEGER, segs INTEGER, retr INTEGER);
CREATE TABLE IF NOT EXISTS meta(k TEXT PRIMARY KEY, v TEXT);
CREATE INDEX IF NOT EXISTS probe_ts ON probe(ts);
CREATE INDEX IF NOT EXISTS e2e_ts ON e2e(ts);
CREATE INDEX IF NOT EXISTS sock_ts ON sock(ts);
CREATE INDEX IF NOT EXISTS sb_err_ts ON sb_err(ts);
CREATE INDEX IF NOT EXISTS sb_ev_ts ON sb_ev(ts);
CREATE INDEX IF NOT EXISTS conn_ts ON conn(ts);
"""
PRUNE = ("run", "probe", "e2e", "sock", "sb_err", "sb_ev", "sb_min")

KIND = {"h2_internal": "H2 流被重置(INTERNAL_ERROR)", "h2": "H2 流错误", "tcp_reset": "TCP 被重置",
        "timeout": "超时", "tls": "TLS 握手", "eof": "EOF", "refused": "拒绝连接", "unreach": "不可达",
        "other": "其他"}


# ---------------------------------------------------------------- 配置
def load_cfg():
    """读 /etc/cfst-ddns.env（root 运行报告时）；systemd 下由 EnvironmentFile 传进环境变量，环境变量优先"""
    cfg = {}
    try:
        with open(ENV_FILE, encoding="utf-8", errors="replace") as f:
            for line in f:
                m = re.match(r"\s*(?:export\s+)?([A-Z_][A-Z0-9_]*)=(.*)$", line)
                if not m or m.group(1) not in KEYS:
                    continue
                v = m.group(2).strip()
                if len(v) >= 2 and v[0] == v[-1] and v[0] in "'\"":
                    v = v[1:-1]
                else:
                    v = re.sub(r"\s+#.*$", "", v)
                cfg[m.group(1)] = v
    except OSError:
        pass
    for k in KEYS:
        if k in os.environ:
            cfg[k] = os.environ[k]
    return cfg


def ival(cfg, key, default, lo, hi):
    try:
        return max(lo, min(hi, int(cfg.get(key, default))))
    except (TypeError, ValueError):
        return default


def tzone(cfg):
    name = cfg.get("TIMEZONE") or "Asia/Taipei"
    if ZoneInfo:
        try:
            return ZoneInfo(name)
        except Exception:
            pass
    return None   # 系统时区


def peak_fn(spec):
    """和 cfst-ddns.sh 的 is_peak 同一规则：[开始, 结束)，跨午夜也认；空 / 写错 = 不分时段"""
    m = re.fullmatch(r"\s*(\d{1,2})-(\d{1,2})\s*", spec or "")
    if not m:
        return None
    ps, pe = int(m.group(1)), int(m.group(2))
    if ps < pe:
        return lambda h: ps <= h < pe
    return lambda h: h >= ps or h < pe


# ---------------------------------------------------------------- 解析（纯函数，测试直接调用）
ANSI = re.compile(r"\x1b\[[0-9;]*m")
LEVEL = re.compile(r"\b(TRACE|DEBUG|INFO|WARN|ERROR|FATAL|PANIC)\b")
IDDUR = re.compile(r"\[(\d+) ([0-9][^\]]*)\]")
OUTB = re.compile(r"outbound/([\w-]+)\[([^\]]*)\]")
DUR = re.compile(r"(\d+(?:\.\d+)?)(ms|µs|us|ns|h|m|s)")
SBTS = re.compile(r"^([+-]\d{4}) (\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)")
GROUPS = {"selector", "urltest", "loadbalance", "fallback"}


def dur_s(x):
    """sing-box 的连接耗时：45.27s / 749ms / 1m5.2s → 秒"""
    t = 0.0
    for v, u in DUR.findall(x):
        v = float(v)
        t += {"h": v * 3600, "m": v * 60, "s": v, "ms": v / 1000}.get(u, 0.0)
    return t


def kind_of(msg):
    if "stream error" in msg:
        return "h2_internal" if "INTERNAL_ERROR" in msg else "h2"
    if "reset by peer" in msg:
        return "tcp_reset"
    if re.search(r"i/o timeout|deadline exceeded|timed out|timeout", msg):
        return "timeout"
    if "handshake" in msg or "tls:" in msg:
        return "tls"
    if "EOF" in msg:
        return "eof"
    if "refused" in msg:
        return "refused"
    if "no route" in msg or "unreachable" in msg:
        return "unreach"
    return "other"


class SbParser:
    """逐行喂 sing-box 日志（时间戳, 消息），攒下要写库的东西。连接 ID → 出站的对应关系跨轮保留（conn 表）"""

    def __init__(self, host="", known=None):
        self.host = host
        self.ob = dict(known or {})       # id -> (出站, ts)
        self.dirty = set()
        self.errs, self.evs, self.e2e_ids = [], [], []
        self.mins = defaultdict(int)
        self.lines = 0
        self.first = self.last = None

    def feed(self, ts, msg):
        self.lines += 1
        if self.first is None:
            self.first = ts
        self.last = ts
        if "\x1b" in msg:
            msg = ANSI.sub("", msg)
        hit = ("outbound/" in msg or "ERROR" in msg or "xmux:" in msg or "ended by server" in msg
               or (self.host and "inbound connection to" in msg))
        if not hit:
            return
        cid, age = None, None
        m = IDDUR.search(msg)
        if m:
            cid, age = m.group(1), dur_s(m.group(2))
        tag = None
        om = OUTB.search(msg)
        if om:
            typ, tag = om.group(1), om.group(2)
            if typ in GROUPS:
                tag = None
            if cid and tag and self.ob.get(cid, (None,))[0] != tag:
                self.ob[cid] = (tag, ts)
                self.dirty.add(cid)
            if tag and "outbound connection to" in msg:
                self.mins[(ts // 60 * 60, tag)] += 1
        if cid and self.host and ("inbound connection to " + self.host + ":") in msg:
            self.e2e_ids.append((ts, cid))
        ob = tag or (self.ob.get(cid, ("?",))[0] if cid else "?")
        ev = None
        if "xmux: breaker tripped" in msg:
            ev = "breaker"
        elif "xmux: breaker backoff reset" in msg:
            ev = "reset"
        elif "xmux: opened connection" in msg:
            ev = "opened"
        elif "xmux: evicted connection" in msg:
            c = re.search(r"cause=([a-z_]+)", msg)
            ev = "evict:" + (c.group(1) if c else "?")
        elif "upload stream ended by server" in msg:
            ev = "upend"
        if ev:
            self.evs.append((ts, ob, ev))
            return
        lv = LEVEL.search(msg[:80])
        if lv and lv.group(1) in ("ERROR", "FATAL"):
            self.errs.append((ts, ob, kind_of(msg), age if cid else None))
        if len(self.ob) > 300000:     # 补读几天的 trace 日志时别把内存撑爆
            cut = ts - CONN_TTL
            self.ob = {k: v for k, v in self.ob.items() if v[1] >= cut}
            self.dirty &= self.ob.keys()

    def e2e_outbound(self, t):
        """t 时刻发出的代理探测走的哪个出站：日志里 t-1 ～ t+15 秒内连向探测地址的那条连接"""
        got = None
        for ts, cid in self.e2e_ids:
            if t - 1 <= ts <= t + 15 and cid in self.ob:
                got = self.ob[cid][0]
        return got


def journal_line(line):
    """journalctl -o short-unix 的一行 → (ts, 消息)；不是日志行返回 None"""
    sp = line.find(" ")
    if sp <= 0:
        return None
    try:
        ts = int(float(line[:sp]))
    except ValueError:
        return None
    c = line.find(": ", sp + 1)
    return ts, (line[c + 2:] if c > 0 else line[sp + 1:]).rstrip("\n")


def sb_file_ts(line, tz, fallback):
    """sing-box 自己写的时间戳（+0800 2026-12-10 21:30:05）→ 秒；没有就用 fallback"""
    m = SBTS.match(line)
    if not m:
        return fallback
    try:
        return int(datetime.strptime(m.group(2) + " " + m.group(1), "%Y-%m-%d %H:%M:%S %z").timestamp())
    except ValueError:
        return fallback


def _ip_of(addr):
    ip = addr.rsplit(":", 1)[0].strip("[]")
    return ip[7:] if ip.startswith("::ffff:") else ip


def parse_ss(text):
    """ss -tinH state established 的输出 → {本地>对端: {ip, port, segs, retr, rtt}}"""
    socks, cur = {}, None
    for line in text.splitlines():
        if not line.strip():
            continue
        if line[0] in " \t":
            if cur:
                socks[cur]["info"] += " " + line
            continue
        addrs = [t for t in line.split() if re.search(r":\d+$", t)]
        if len(addrs) < 2:
            cur = None
            continue
        cur = addrs[0] + ">" + addrs[1]
        socks[cur] = {"ip": _ip_of(addrs[1]), "port": addrs[1].rsplit(":", 1)[1], "info": ""}
    for s in socks.values():
        info = s.pop("info")
        m = re.search(r"(?:^|\s)segs_out:(\d+)", info)
        s["segs"] = int(m.group(1)) if m else 0
        m = re.search(r"(?:^|\s)retrans:\d+/(\d+)", info)
        s["retr"] = int(m.group(1)) if m else 0
        m = re.search(r"(?:^|\s)rtt:([\d.]+)/", info)
        s["rtt"] = float(m.group(1)) if m else None
    return socks


def sock_delta(socks, prev, ip):
    """一个 IP 的连接这一轮和上一轮比：条数、新建、消失、发出的段数、重传数（只算这一分钟的增量）、RTT"""
    mine = {k: v for k, v in socks.items() if v["ip"] == ip and v["port"] == "443"}
    old = {k: v for k, v in prev.items() if v[0] == ip}
    segs = retr = 0
    for k, s in mine.items():
        if k in old and s["segs"] >= old[k][1] and s["retr"] >= old[k][2]:
            segs += s["segs"] - old[k][1]
            retr += s["retr"] - old[k][2]
        else:
            segs += s["segs"]
            retr += s["retr"]
    rtts = [s["rtt"] for s in mine.values() if s["rtt"] is not None]
    return {"n": len(mine), "new": len(mine.keys() - old.keys()), "gone": len(old.keys() - mine.keys()),
            "segs": segs, "retr": retr, "rtt_med": statistics.median(rtts) if rtts else None,
            "rtt_max": max(rtts) if rtts else None, "keys": mine}


def parse_snmp(text):
    rows = [l.split() for l in text.splitlines() if l.startswith("Tcp:")]
    if len(rows) < 2:
        return None, None
    d = dict(zip(rows[0][1:], rows[1][1:]))
    return int(d["RetransSegs"]), int(d["OutSegs"])


def parse_netdev(text, iface):
    for l in text.splitlines():
        if ":" in l and l.split(":", 1)[0].strip() == iface:
            f = l.split(":", 1)[1].split()
            return int(f[0]), int(f[8])
    return None, None


def default_iface(text):
    for l in text.splitlines()[1:]:
        f = l.split()
        if len(f) > 2 and f[1] == "00000000" and f[7] == "00000000":
            return f[0]
    return None


# ---------------------------------------------------------------- 采集
def read(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return f.read()
    except OSError:
        return ""


def kv_file(path):
    d = {}
    for l in read(path).splitlines():
        if "=" in l:
            k, v = l.split("=", 1)
            d[k.strip()] = v.strip().strip("'\"")
    return d


def targets(alt_n):
    """每个实例：当前 IP（state 的 BASE_IP）和 top.csv 里排在前面的备选 → [(实例, ip, 机房, 是否当前)]"""
    out = []
    try:
        names = sorted(os.listdir(SD))
    except OSError:
        return out
    for inst in names:
        d = os.path.join(SD, inst)
        if inst.startswith(".") or not os.path.isfile(os.path.join(d, "state")):
            continue
        colo = {}
        for l in read(os.path.join(d, "colo.cache")).splitlines():
            f = l.split(",")
            if len(f) >= 2:
                colo[f[0]] = f[1]
        top = []
        for l in read(os.path.join(d, "top.csv")).splitlines():
            f = l.split(",")
            if l.startswith("#") or len(f) < 2 or not re.fullmatch(r"[0-9a-fA-F.:]+", f[0]):
                continue
            top.append((f[0], f[1]))
            colo.setdefault(f[0], f[1])
        base = kv_file(os.path.join(d, "state")).get("BASE_IP", "")
        if base:
            out.append((inst, base, colo.get(base, "?"), 1))
        n = 0
        for ip, c in top:
            if n >= alt_n:
                break
            if ip != base:
                out.append((inst, ip, c or "?", 0))
                n += 1
    return out


def tcp_ping(ip, n, timeout=2.0, gap=0.2):
    fam = socket.AF_INET6 if ":" in ip else socket.AF_INET
    lats = []
    for i in range(n):
        if i:
            time.sleep(gap)
        s = socket.socket(fam, socket.SOCK_STREAM)
        s.settimeout(timeout)
        t = time.perf_counter()
        try:
            s.connect((ip, 443))
            lats.append((time.perf_counter() - t) * 1000)
        except OSError:
            pass
        finally:
            s.close()
    return lats


def e2e_once(proxy, url):
    t = int(time.time())
    rc, code, tls, total = -1, 0, None, None
    try:
        p = subprocess.run(["curl", "-s", "-o", "/dev/null", "-x", proxy, "-m", "10",
                            "-w", "%{http_code} %{time_appconnect} %{time_total}", url],
                           capture_output=True, text=True, timeout=20)
        rc = p.returncode
        f = p.stdout.split()
        if len(f) >= 3:
            code = int(f[0]) if f[0].isdigit() else 0
            tls, total = float(f[1]) * 1000, float(f[2]) * 1000
    except (OSError, ValueError, subprocess.TimeoutExpired):
        pass
    return [t, 1 if rc == 0 and 200 <= code < 400 else 0, code, rc, tls, total, None]


def cfst_busy():
    for p in os.listdir("/proc"):
        if p.isdigit() and read("/proc/%s/comm" % p).strip() == "cfst":
            return 1
    return 0


def meta_get(db, k, default=None):
    r = db.execute("SELECT v FROM meta WHERE k=?", (k,)).fetchone()
    return json.loads(r[0]) if r else default


def meta_set(db, k, v):
    db.execute("INSERT OR REPLACE INTO meta(k, v) VALUES(?, ?)", (k, json.dumps(v)))


def open_db():
    db = sqlite3.connect(DB, timeout=30)
    db.executescript(SCHEMA)
    return db


def read_journal(unit, parser, last_ts, notes):
    """增量读 sing-box 的 journal，返回新游标所在的 .new 文件（入库成功后才换上，入库失败下一轮重读）。
    有游标：--cursor-file 接着读；没有（第一次 / 游标失效）：--since 上次读到的时间（第一次补读 BACKFILL），
    --show-cursor 拿新游标。journalctl 不许 --since 和 --cursor-file 一起用"""
    tmp = CURSOR + ".new"
    if os.path.exists(tmp):
        os.remove(tmp)
    has_cur = os.path.exists(CURSOR)
    if has_cur:
        shutil.copyfile(CURSOR, tmp)
        sel = ["--cursor-file", tmp]
    else:
        sel = ["--since", "@%d" % (last_ts + 1) if last_ts else BACKFILL, "--show-cursor"]
    cmd = ["journalctl", "-u", unit, "-o", "short-unix", "-a", "--no-pager"] + sel
    try:
        p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, errors="replace")
    except OSError as e:
        notes.append("journalctl: %s" % e)
        return None
    cursor = None
    deadline = time.monotonic() + READ_BUDGET
    for line in p.stdout:
        if line.startswith("-- cursor: "):
            cursor = line[11:].strip()
            continue
        r = journal_line(line)
        if r and (has_cur or not last_ts or r[0] > last_ts):   # 按时间接着读时不重复入库
            parser.feed(*r)
            if time.monotonic() > deadline:
                # 补读几天的 trace 日志一轮读不完：先把读到的入库，不留游标，下一轮从读到的时间接着读
                p.kill()
                p.wait()
                if has_cur:
                    os.remove(CURSOR)
                if os.path.exists(tmp):
                    os.remove(tmp)
                notes.append("sing-box 日志补读到 %s，下一轮接着读" % time.strftime("%m-%d %H:%M", time.localtime(r[0])))
                return None
    err = p.stderr.read().strip()
    if p.wait() != 0:
        notes.append("journalctl 退出码 %d：%s" % (p.returncode, err[:160]))
        if os.path.exists(tmp):
            os.remove(tmp)
        if has_cur and "cursor" in err.lower():
            os.remove(CURSOR)     # 游标失效（日志被轮转掉）：下一轮按时间接着读
        return None
    if err:
        notes.append(err.splitlines()[0][:160])
    if not has_cur:
        if not cursor:
            return None
        with open(tmp, "w") as f:
            f.write(cursor)
    return tmp


def read_logfile(path, parser, db, tz, notes):
    pos = meta_get(db, "sb_file", [None, 0])
    try:
        st = os.stat(path)
    except OSError as e:
        notes.append("sing-box 日志文件：%s" % e)
        return None
    ino, off = pos
    if ino != st.st_ino or off > st.st_size:
        off = 0
    ts = int(time.time())
    with open(path, "rb") as f:
        f.seek(off)
        for raw in f:
            if not raw.endswith(b"\n"):
                break
            off += len(raw)
            line = raw.decode("utf-8", "replace").rstrip("\n")
            ts = sb_file_ts(line, tz, ts)
            parser.feed(ts, line)
    return [st.st_ino, off]


def collect():
    cfg = load_cfg()
    t0 = time.time()
    now = int(t0)
    pings = ival(cfg, "NETWATCH_PINGS", 10, 1, 20)
    alt_n = ival(cfg, "NETWATCH_ALT", 2, 0, 5)
    proxy = cfg.get("NETWATCH_PROXY", "").strip()
    url = cfg.get("NETWATCH_URL", "").strip() or "https://www.gstatic.com/generate_204"
    sb = cfg.get("NETWATCH_SB", "sing-box").strip()
    keep = ival(cfg, "NETWATCH_DAYS", 30, 1, 365)
    notes = []

    # 本机计数器、连接快照、cfst 是否在测速：都在这一轮开头取
    retr = segs = rx = tx = None
    try:
        retr, segs = parse_snmp(read("/proc/net/snmp"))
        iface = default_iface(read("/proc/net/route"))
        if iface:
            rx, tx = parse_netdev(read("/proc/net/dev"), iface)
    except (KeyError, ValueError, IndexError) as e:
        iface = None
        notes.append("计数器：%s" % e)
    try:
        out = subprocess.run(["ss", "-tinH", "state", "established"], capture_output=True, text=True,
                             timeout=15).stdout
        socks = parse_ss(out)
    except (OSError, subprocess.TimeoutExpired) as e:
        socks = None
        notes.append("ss：%s" % e)
    busy = cfst_busy()

    # 直连探测（每个 IP 一个线程）+ 代理探测（这一轮开头和 30 秒后各一次）
    tg = targets(alt_n)
    res = {}

    def ping_job(key, ip):
        res[key] = tcp_ping(ip, pings)

    e2e = []

    def e2e_job():
        e2e.append(e2e_once(proxy, url))
        time.sleep(max(0.0, t0 + 30 - time.time()))
        e2e.append(e2e_once(proxy, url))

    th = [threading.Thread(target=ping_job, args=(i, t[1]), daemon=True) for i, t in enumerate(tg)]
    if proxy:
        th.append(threading.Thread(target=e2e_job, daemon=True))
    for t in th:
        t.start()
    for t in th:
        t.join(50)

    db = open_db()
    known = {r[0]: (r[1], r[2]) for r in db.execute("SELECT id, ob, ts FROM conn")}
    host = re.sub(r"^[a-z]+://", "", url).split("/")[0].split(":")[0] if proxy else ""
    parser = SbParser(host, known)
    last_ts = meta_get(db, "sb_last_ts", 0)
    cur_new = file_pos = None
    if sb.startswith("/"):
        file_pos = read_logfile(sb, parser, db, tzone(cfg), notes)
    elif sb:
        cur_new = read_journal(sb, parser, last_ts, notes)
    for r in e2e:
        r[6] = parser.e2e_outbound(r[0])

    prev = meta_get(db, "sys_prev")
    dt = d_retr = d_segs = d_rx = d_tx = None
    if prev and prev.get("iface") == iface and now > prev["ts"]:
        dt = now - prev["ts"]
        if retr is not None and prev["retr"] is not None and retr >= prev["retr"]:
            d_retr, d_segs = retr - prev["retr"], segs - prev["segs"]
        if rx is not None and prev["rx"] is not None and rx >= prev["rx"] and tx >= prev["tx"]:
            d_rx, d_tx = rx - prev["rx"], tx - prev["tx"]
        if dt > 600:          # 中间停过：差值不代表一分钟
            dt = d_retr = d_segs = d_rx = d_tx = None

    with db:
        for i, (inst, ip, colo, cur) in enumerate(tg):
            lats = res.get(i)
            if lats is None:
                continue
            db.execute("INSERT INTO probe VALUES(?,?,?,?,?,?,?,?,?,?)",
                       (now, inst, ip, colo, cur, pings, len(lats), sum(1 for x in lats if x >= SLOW_MS),
                        statistics.median(lats) if lats else None, max(lats) if lats else None))
        db.executemany("INSERT INTO e2e VALUES(?,?,?,?,?,?,?)", e2e)
        if socks is not None:
            prevs = {r[0]: (r[1], r[2], r[3]) for r in db.execute("SELECT k, ip, segs, retr FROM sock_prev")}
            for inst, ip, colo, cur in tg:
                if not cur:
                    continue
                d = sock_delta(socks, prevs, ip)
                db.execute("INSERT INTO sock VALUES(?,?,?,?,?,?,?,?,?)",
                           (now, inst, d["n"], d["new"], d["gone"], d["segs"], d["retr"], d["rtt_med"], d["rtt_max"]))
                db.execute("DELETE FROM sock_prev WHERE ip=?", (ip,))
                db.executemany("INSERT OR REPLACE INTO sock_prev VALUES(?,?,?,?,?)",
                               [(k, ip, now, s["segs"], s["retr"]) for k, s in d["keys"].items()])
            db.execute("DELETE FROM sock_prev WHERE ts < ?", (now - 86400,))
        db.executemany("INSERT INTO sb_err VALUES(?,?,?,?)", parser.errs)
        db.executemany("INSERT INTO sb_ev VALUES(?,?,?)", parser.evs)
        db.executemany("INSERT INTO sb_min VALUES(?,?,?) ON CONFLICT(ts, ob) DO UPDATE SET conns = conns + excluded.conns",
                       [(k[0], k[1], v) for k, v in parser.mins.items()])
        db.executemany("INSERT OR REPLACE INTO conn VALUES(?,?,?)",
                       [(c, parser.ob[c][0], parser.ob[c][1]) for c in parser.dirty if c in parser.ob])
        db.execute("DELETE FROM conn WHERE ts < ?", ((parser.last or now) - CONN_TTL,))
        if parser.last:
            meta_set(db, "sb_last_ts", max(parser.last, last_ts or 0))
        if file_pos:
            meta_set(db, "sb_file", file_pos)
        meta_set(db, "sys_prev", {"ts": now, "iface": iface, "retr": retr, "segs": segs, "rx": rx, "tx": tx})
        if now - meta_get(db, "pruned_at", 0) > 3600:
            for t in PRUNE:
                db.execute("DELETE FROM %s WHERE ts < ?" % t, (now - keep * 86400,))
            meta_set(db, "pruned_at", now)
        note = "；".join(notes)[:500] or None
        db.execute("INSERT OR REPLACE INTO run VALUES(?,?,?,?,?,?,?,?,?,?,?,?)",
                   (now, round(time.time() - t0, 1), busy, parser.lines, parser.first, parser.last,
                    dt, d_retr, d_segs, d_rx, d_tx, note))
        last_note = meta_get(db, "last_note")
        meta_set(db, "last_note", note)
    if cur_new and os.path.exists(cur_new):
        os.replace(cur_new, CURSOR)
    db.close()
    if note and note != last_note:      # 同一个问题只在第一次出现时写日志
        print("netwatch：" + note, file=sys.stderr)


# ---------------------------------------------------------------- 报告
def open_ro(cfg):
    if not os.path.exists(DB):
        sys.exit("还没有数据：%s 不存在（cfst-ddns-netwatch.timer 启用了吗？systemctl status cfst-ddns-netwatch.timer）" % DB)
    db = sqlite3.connect("file:%s?mode=ro" % DB, uri=True, timeout=30)
    tz = tzone(cfg)
    inpeak = peak_fn(cfg.get("PEAK_HOURS", "19-24"))

    @lru_cache(maxsize=65536)
    def dtm(t5):
        return datetime.fromtimestamp(t5 * 300, tz)

    def loc(ts):          # 只用来取小时 / 日期（按 5 分钟缓存）；显示具体时间用 when()
        return dtm(int(ts) // 300)

    db.create_function("lh", 1, lambda ts: dtm(int(ts) // 300).hour if ts is not None else None)
    db.create_function("ld", 1, lambda ts: dtm(int(ts) // 300).strftime("%m-%d") if ts is not None else None)
    db.create_function("lt", 1, lambda ts: datetime.fromtimestamp(ts, tz).strftime("%m-%d %H:%M:%S")
                       if ts is not None else None)
    db.create_function("pk", 1, lambda ts: (1 if inpeak and inpeak(dtm(int(ts) // 300).hour) else 0)
                       if ts is not None else None)
    return db, tz, inpeak, loc


def when(ts, tz, f="%m-%d %H:%M"):
    return datetime.fromtimestamp(ts, tz).strftime(f)


def width(s):
    return sum(2 if unicodedata.east_asian_width(c) in "WF" else 1 for c in s)


def table(head, rows, left=1):
    rows = [[("-" if c is None else str(c)) for c in r] for r in rows]
    ws = [max([width(h)] + [width(r[i]) for r in rows]) for i, h in enumerate(head)]

    def line(cells):
        return "  ".join((c + " " * (ws[i] - width(c))) if i < left else (" " * (ws[i] - width(c)) + c)
                         for i, c in enumerate(cells)).rstrip()
    print(line(head))
    for r in rows:
        print(line(r))


def pct(a, b, nd=1):
    return None if not b else ("%." + str(nd) + "f") % (100.0 * a / b)


def med(xs):
    xs = [x for x in xs if x is not None]
    return statistics.median(xs) if xs else None


def q90(xs):
    xs = sorted(x for x in xs if x is not None)
    return xs[int(0.9 * (len(xs) - 1))] if xs else None


def f0(x):
    return None if x is None else "%.0f" % x


def mbps(b, dt):
    return None if b is None or not dt else "%.1f" % (b * 8 / dt / 1e6)


def report(days):
    cfg = load_cfg()
    db, tz, inpeak, loc = open_ro(cfg)
    now = int(time.time())
    since = now - int(days * 86400)
    peak = cfg.get("PEAK_HOURS", "19-24")
    isp = (lambda ts: inpeak(loc(ts).hour)) if inpeak else (lambda ts: False)
    hour = lambda ts: loc(ts).hour
    tzname = cfg.get("TIMEZONE") or "Asia/Taipei"
    print("========== netwatch：最近 %g 天（%s，晚高峰 %s）==========" % (days, tzname, peak or "不分"))

    runs = db.execute("SELECT ts, dur, busy, sb_lines, dt, retr, segs, rx, tx, note FROM run WHERE ts >= ? ORDER BY ts",
                      (since,)).fetchall()
    if not runs:
        print("这段时间没有采集记录。看 netwatch.py status")
        return
    run_at = {r[0]: r for r in runs}
    run_ts = [r[0] for r in runs]
    span = (runs[-1][0] - runs[0][0]) / 60 + 1
    notes = defaultdict(int)
    for r in runs:
        if r[9]:
            notes[r[9]] += 1
    errs = db.execute("SELECT ts, ob, kind, age FROM sb_err WHERE ts >= ?", (since,)).fetchall()
    evs = db.execute("SELECT ts, ob, ev FROM sb_ev WHERE ts >= ?", (since,)).fetchall()
    print("采集：%s ～ %s（%d 分钟前）；应有 %d 轮，实有 %d 轮（%s%%），其中 cfst 正在测速 %s%%（这些分钟的直连探测会偏差，下面已排除）"
          % (when(runs[0][0], tz), when(runs[-1][0], tz),
             (now - runs[-1][0]) // 60, span, len(runs), pct(len(runs), span, 0),
             pct(sum(r[2] for r in runs), len(runs), 0)))
    print("      sing-box 日志共读 %d 行，ERROR %d 条，xmux / 上行事件 %d 条；每轮平均耗时 %.1fs"
          % (sum(r[3] or 0 for r in runs), len(errs), len(evs), statistics.mean(r[1] or 0 for r in runs)))
    for n, c in sorted(notes.items(), key=lambda x: -x[1])[:5]:
        print("      问题（%d 轮）：%s" % (c, n[:150]))

    probes = db.execute("SELECT ts, inst, ip, colo, cur, sent, ok, slow, lat_med FROM probe WHERE ts >= ?",
                        (since,)).fetchall()
    insts = sorted({p[1] for p in probes})
    letters = {i: chr(65 + k) for k, i in enumerate(insts)}
    clean = [p for p in probes if not (run_at.get(p[0]) or (0, 0, 0))[2]]
    curp = defaultdict(list)            # (run ts, 实例) → 当前 IP 那一行
    for p in clean:
        if p[4]:
            curp[(p[0], p[1])].append(p)
    e2e = db.execute("SELECT ts, ok, t_total, ob FROM e2e WHERE ts >= ? ORDER BY ts", (since,)).fetchall()
    e2e_ts = [e[0] for e in e2e]
    socks = db.execute("SELECT ts, inst, n, new, gone, segs, retr, rtt_med FROM sock WHERE ts >= ?", (since,)).fetchall()

    # ---- ① 按小时
    print()
    print("① 按小时（%g 天合并）" % days + ("；实例：" + "  ".join("%s=%s" % (letters[i], i) for i in insts) if insts else ""))
    print("  网络（直连）：重传% = 本机所有 TCP 重传 / 发出段数；收发 = 默认网卡平均 Mb/s；"
          "X丢% / X慢% = 实例当前 IP 的握手失败 / ≥900ms 占比，X ms = 握手延迟中位数")
    H = defaultdict(lambda: defaultdict(list))
    for r in runs:
        h = H[hour(r[0])]
        h["runs"].append(1)
        if r[4]:
            h["dt"].append(r[4])
            h["rx"].append(r[7] or 0)
            h["tx"].append(r[8] or 0)
            if r[5] is not None:
                h["retr"].append(r[5])
                h["segs"].append(r[6])
    for (ts, inst), ps in curp.items():
        h = H[hour(ts)]
        for p in ps:
            h["sent" + inst].append(p[5])
            h["ok" + inst].append(p[6])
            h["slow" + inst].append(p[7])
            h["lat" + inst].append(p[8])
    for e in e2e:
        h = H[hour(e[0])]
        h["e2e"].append(e[1])
        if e[1]:
            h["e2et"].append(e[2])
    nday = defaultdict(set)             # 每个小时覆盖了几天（日均用；补读的 sing-box 日志也算）
    for t in [r[0] for r in runs] + [e[0] for e in errs] + [e[0] for e in evs]:
        nday[hour(t)].add(loc(t).date())
    by_sec = defaultdict(list)
    for e in errs:
        if e[2].startswith("h2"):
            by_sec[e[0]].append(e)
        H[hour(e[0])]["h2" if e[2].startswith("h2") else "err"].append(1)
    mass = {s: v for s, v in by_sec.items() if len(v) >= MASS_MIN}
    for s in mass:
        H[hour(s)]["mass"].append(1)
    upend = defaultdict(int)
    for ev in evs:
        if ev[2] == "breaker":
            H[hour(ev[0])]["brk"].append(1)
        elif ev[2].startswith("evict"):
            H[hour(ev[0])]["evict"].append(1)
        elif ev[2] == "upend":
            H[hour(ev[0])]["upend"].append(1)
            upend[ev[0]] += 1
    for s in socks:
        if s[2] or s[4]:
            h = H[hour(s[0])]
            h["sgone" + s[1]].append(s[4])
            h["ssegs" + s[1]].append(s[5])
            h["sretr" + s[1]].append(s[6])
            h["srtt" + s[1]].append(s[7])
    hours = sorted(H)
    mark = lambda h: ("*" if inpeak and inpeak(h) else " ") + "%02d" % h
    head = ["时", "轮数", "重传%", "收", "发"]
    for i in insts:
        head += [letters[i] + "丢%", letters[i] + "慢%", letters[i] + " ms"]
    rows = []
    for h in hours:
        d = H[h]
        row = [mark(h), len(d["runs"]), pct(sum(d["retr"]), sum(d["segs"]), 2),
               mbps(sum(d["rx"]), sum(d["dt"])), mbps(sum(d["tx"]), sum(d["dt"]))]
        for i in insts:
            sent = sum(d["sent" + i])
            row += [pct(sent - sum(d["ok" + i]), sent), pct(sum(d["slow" + i]), sent), f0(med(d["lat" + i]))]
        rows.append(row)
    table(head, rows)
    print()
    print("  代理：失败%% / p50 / p90 = 经本机代理的探测请求；H2断流 = sing-box 的 H2 流错误条数（日均）；"
          "集体 = 同一秒 ≥%d 条 H2 流一起断（总次数）；熔断 / 剔除 = xmux；上行结束 = 上行被服务端结束（日均）；"
          "X替换 = sing-box 到该实例当前 IP 的连接每小时消失几条（日均），X重传%% = 这些连接的重传率" % MASS_MIN)
    head = ["时", "探测数", "失败%", "p50", "p90", "H2断流", "其他错", "集体", "熔断", "剔除", "上行结束"]
    sinsts = sorted({s[1] for s in socks if s[2] or s[4]})
    for i in sinsts:
        head += [letters.get(i, i) + "替换", letters.get(i, i) + "重传%", letters.get(i, i) + "rtt"]
    rows = []
    for h in hours:
        d = H[h]
        nd = max(1, len(nday[h]))
        row = [mark(h), len(d["e2e"]), pct(len(d["e2e"]) - sum(d["e2e"]), len(d["e2e"])),
               f0(med(d["e2et"])), f0(q90(d["e2et"])), f0(len(d["h2"]) / nd), f0(len(d["err"]) / nd),
               len(d["mass"]), len(d["brk"]), len(d["evict"]), f0(len(d["upend"]) / nd)]
        for i in sinsts:
            row += [f0(sum(d["sgone" + i]) / nd), pct(sum(d["sretr" + i]), sum(d["ssegs" + i]), 2), f0(med(d["srtt" + i]))]
        rows.append(row)
    table(head, rows)

    # ---- ② 各机房
    print()
    print("② 各机房：直连握手（当前 IP + 榜单前 %s 名备选），晚高峰 vs 非高峰" % cfg.get("NETWATCH_ALT", "2"))
    C = defaultdict(lambda: [set(), 0, 0, 0, [], 0])
    for p in clean:
        k = (p[1], "高峰" if isp(p[0]) else "非高峰", p[3] or "?")
        c = C[k]
        c[0].add(p[2])
        c[1] += p[5]
        c[2] += p[5] - p[6]
        c[3] += p[7]
        c[4].append(p[8])
        c[5] += p[4]
    rows = [[k[0], k[1], k[2], len(c[0]), c[1], pct(c[2], c[1]), pct(c[3], c[1]), f0(med(c[4])), pct(c[5], len(c[4]), 0)]
            for k, c in C.items()]
    rows.sort(key=lambda r: (r[0], r[1], float(r[5] or 0)))
    table(["实例", "时段", "机房", "IP数", "握手", "丢%", "慢%", "ms", "当前%"], rows, left=3)

    # ---- ③ 集体断线
    print()

    def near_run(t):
        i = bisect.bisect_left(run_ts, t)
        best = None
        for j in (i - 1, i):
            if 0 <= j < len(run_ts) and abs(run_ts[j] - t) <= 90 and (best is None or abs(run_ts[j] - t) < abs(best - t)):
                best = run_ts[j]
        return best

    def e2e_near(t, w=60):
        i, j = bisect.bisect_left(e2e_ts, t - w), bisect.bisect_right(e2e_ts, t + w)
        got = e2e[i:j]
        return "%d/%d" % (sum(e[1] for e in got), len(got)) if got else None

    def loss_at(rt, inst):
        ps = curp.get((rt, inst)) if rt else None
        if not ps:
            return None
        return pct(sum(p[5] - p[6] for p in ps), sum(p[5] for p in ps), 0)

    def sysline(rt):
        r = run_at.get(rt)
        if not r or not r[4]:
            return None, None
        return pct(r[5], r[6], 2) if r[5] is not None else None, mbps(r[7], r[4])

    total = len(mass)
    with_up = sum(1 for s in mass if upend.get(s))
    lossy = 0
    for s in mass:
        rt = near_run(s)
        if any(float(loss_at(rt, i) or 0) >= 10 for i in insts):
            lossy += 1
    print("③ 集体断线（同一秒 ≥%d 条 H2 流一起断）共 %d 次：同一秒上行也被服务端结束的 %d 次；"
          "前后一分钟内某实例直连丢包 ≥10%% 的 %d 次" % (MASS_MIN, total, with_up, lossy))
    if mass:
        head = ["时间", "条数", "出站", "存活s", "上行结束", "代理探测"] + [letters[i] + "丢%" for i in insts] + ["重传%", "收"]
        rows = []
        for s, v in sorted(mass.items(), key=lambda x: (-len(x[1]), x[0]))[:20]:
            ages = [e[3] for e in v if e[3] is not None]
            obs = defaultdict(int)
            for e in v:
                obs[e[1]] += 1
            rt = near_run(s)
            rr, rx = sysline(rt)
            rows.append([when(s, tz, "%m-%d %H:%M:%S"), len(v),
                         max(obs, key=obs.get), "%.0f-%.0f" % (min(ages), max(ages)) if ages else None,
                         upend.get(s, 0), e2e_near(s)] + [loss_at(rt, i) for i in insts] + [rr, rx])
        table(head, rows, left=1)

    # ---- ④ 每天晚高峰
    print()
    print("④ 每天%s" % ("晚高峰" if inpeak else ""))
    D = defaultdict(lambda: defaultdict(list))
    sel = (lambda ts: isp(ts)) if inpeak else (lambda ts: True)
    for r in runs:
        if sel(r[0]) and r[4]:
            d = D[loc(r[0]).strftime("%m-%d")]
            if r[5] is not None:
                d["retr"].append(r[5])
                d["segs"].append(r[6])
            d["rx"].append(r[7] or 0)
            d["dt"].append(r[4])
    for e in e2e:
        if sel(e[0]):
            D[loc(e[0]).strftime("%m-%d")]["e2e"].append(e[1])
    for e in errs:
        if sel(e[0]) and e[2].startswith("h2"):
            D[loc(e[0]).strftime("%m-%d")]["h2"].append(1)
    for s in mass:
        if sel(s):
            D[loc(s).strftime("%m-%d")]["mass"].append(1)
    for ev in evs:
        if sel(ev[0]) and ev[2] == "breaker":
            D[loc(ev[0]).strftime("%m-%d")]["brk"].append(1)
    for (ts, inst), ps in curp.items():
        if sel(ts):
            d = D[loc(ts).strftime("%m-%d")]
            d["sent" + inst] += [p[5] for p in ps]
            d["lost" + inst] += [p[5] - p[6] for p in ps]
    head = ["日期", "代理探测", "失败%", "H2断流", "集体", "熔断", "重传%", "收"] + [letters[i] + "丢%" for i in insts]
    rows = []
    for k in sorted(D):
        d = D[k]
        rows.append([k, len(d["e2e"]), pct(len(d["e2e"]) - sum(d["e2e"]), len(d["e2e"])), len(d["h2"]),
                     len(d["mass"]), len(d["brk"]), pct(sum(d["retr"]), sum(d["segs"]), 2),
                     mbps(sum(d["rx"]), sum(d["dt"]))] +
                    [pct(sum(d["lost" + i]), sum(d["sent" + i])) for i in insts])
    table(head, rows)

    # ---- ⑤ sing-box 错误按出站 × 类型
    print()
    print("⑤ sing-box ERROR 按出站 × 类型（高峰 / 非高峰条数）")
    K = defaultdict(lambda: [0, 0])
    for e in errs:
        K[(e[1] or "?", KIND.get(e[2], e[2]))][0 if isp(e[0]) else 1] += 1
    rows = [[k[0], k[1], v[0], v[1]] for k, v in sorted(K.items(), key=lambda x: -sum(x[1]))[:20]]
    if rows:
        table(["出站", "类型", "高峰", "非高峰"], rows, left=2)
    else:
        print("（没有 ERROR）")
    obs = db.execute("SELECT ob, SUM(conns) FROM sb_min WHERE ts >= ? GROUP BY ob ORDER BY 2 DESC LIMIT 8",
                     (since,)).fetchall()
    if obs:
        print("新开连接最多的出站：" + "  ".join("%s %d" % (o, n) for o, n in obs))
    via = defaultdict(int)
    for e in e2e:
        via[e[3] or "?"] += 1
    if via:
        print("代理探测走的出站：" + "  ".join("%s %d" % (o, n) for o, n in sorted(via.items(), key=lambda x: -x[1])))

    # ---- ⑥ 最差的 15 分钟
    print()
    print("⑥ 最差的 15 分钟（按 H2 断流 + 代理探测失败×20 排序）")
    M = defaultdict(lambda: [0, 0, 0])
    for e in errs:
        if e[2].startswith("h2"):
            M[e[0] // 60][0] += 1
    for e in e2e:
        M[e[0] // 60][2] += 1
        if not e[1]:
            M[e[0] // 60][1] += 1
    rows = []
    for m, v in sorted(M.items(), key=lambda x: -(x[1][0] + 20 * x[1][1]))[:15]:
        if v[0] + v[1] == 0:
            break
        rt = near_run(m * 60 + 30)
        rr, rx = sysline(rt)
        rows.append([when(m * 60, tz), v[0], "%d/%d" % (v[1], v[2])]
                    + [loss_at(rt, i) for i in insts] + [rr, rx, "是" if (run_at.get(rt) or (0, 0, 0))[2] else ""])
    if rows:
        table(["分钟", "H2断流", "探测失败", *[letters[i] + "丢%" for i in insts], "重传%", "收", "cfst测速中"], rows)
    else:
        print("（没有）")


def status():
    cfg = load_cfg()
    db, tz = open_ro(cfg)[:2]
    now = int(time.time())
    r = db.execute("SELECT ts, dur, sb_lines, note FROM run ORDER BY ts DESC LIMIT 1").fetchone()
    if not r:
        print("还没有采集记录")
        return
    print("最后一轮：%s（%d 秒前），耗时 %.1fs，读了 %d 行 sing-box 日志" %
          (when(r[0], tz, "%m-%d %H:%M:%S"), now - r[0], r[1] or 0, r[2] or 0))
    print("最近一小时：%d 轮；问题：%s" % (db.execute("SELECT COUNT(*) FROM run WHERE ts >= ?", (now - 3600,)).fetchone()[0],
                                        r[3] or "无"))
    for t in PRUNE:
        n, lo = db.execute("SELECT COUNT(*), MIN(ts) FROM %s" % t).fetchone()
        print("  %-7s %8d 行  最早 %s" % (t, n, when(lo, tz) if lo else "-"))
    print("数据库：%s（%.1f MB）" % (DB, os.path.getsize(DB) / 1e6))


def sql(q):
    db = open_ro(load_cfg())[0]
    cur = db.execute(q)
    if cur.description:
        print("\t".join(d[0] for d in cur.description))
    for row in cur:
        print("\t".join("" if v is None else str(v) for v in row))


def main(argv):
    cmd = argv[1] if len(argv) > 1 else ""
    if cmd == "collect":
        collect()
    elif cmd == "report":
        report(float(argv[2]) if len(argv) > 2 else 5)
    elif cmd == "status":
        status()
    elif cmd == "sql" and len(argv) > 2:
        sql(argv[2])
    else:
        print(__doc__.strip())
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
