"""netwatch 的离线测试：解析函数 + 一轮完整的 collect → report（假的 ss / journal / 握手，临时目录，不联网）。
  python3 -m unittest discover -s cfst-ddns/tests -p 'test_*.py'
"""
import io
import os
import sys
import time
import sqlite3
import tempfile
import unittest
from contextlib import redirect_stdout
from types import SimpleNamespace
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import netwatch as nw  # noqa: E402

SS = """0      0      192.168.1.10:51000      203.0.113.7:443
\t cubic wscale:7,7 rto:240 rtt:38.5/4.2 mss:1448 cwnd:10 segs_out:1200 segs_in:900 data_segs_out:1100 retrans:0/15 lost:0
0      0      [::ffff:192.168.1.10]:51002      [::ffff:203.0.113.7]:443
\t cubic rtt:41.0/3.0 segs_out:300 retrans:1/4
0      0      192.168.1.10:40000      198.51.100.9:443
\t cubic rtt:10.0/1.0 segs_out:50
"""


class Parsers(unittest.TestCase):
    def test_dur(self):
        self.assertAlmostEqual(nw.dur_s("45.27s"), 45.27)
        self.assertAlmostEqual(nw.dur_s("749ms"), 0.749)
        self.assertAlmostEqual(nw.dur_s("1m5.2s"), 65.2)
        self.assertAlmostEqual(nw.dur_s("1h2m"), 3720)
        self.assertAlmostEqual(nw.dur_s("120µs"), 0)

    def test_kind(self):
        self.assertEqual(nw.kind_of("stream error: stream ID 5; INTERNAL_ERROR; received from peer"), "h2_internal")
        self.assertEqual(nw.kind_of("stream error: stream ID 5; CANCEL"), "h2")
        self.assertEqual(nw.kind_of("read: connection reset by peer"), "tcp_reset")
        self.assertEqual(nw.kind_of("dial tcp: i/o timeout"), "timeout")
        self.assertEqual(nw.kind_of("unexpected EOF"), "eof")
        self.assertEqual(nw.kind_of("something else"), "other")

    def test_peak(self):
        p = nw.peak_fn("19-24")
        self.assertTrue(p(19) and p(23))
        self.assertFalse(p(18) or p(0))
        p = nw.peak_fn("22-2")
        self.assertTrue(p(23) and p(1))
        self.assertFalse(p(2))
        self.assertIsNone(nw.peak_fn(""))

    def test_journal_line(self):
        self.assertEqual(nw.journal_line("1765000000.123456 box sing-box[42]: +0800 2026-12-10 21:30:05 ERROR x: y\n"),
                         (1765000000, "+0800 2026-12-10 21:30:05 ERROR x: y"))
        self.assertIsNone(nw.journal_line("-- Boot abc --"))
        self.assertIsNone(nw.journal_line("-- No entries --"))

    def test_sb_file_ts(self):
        self.assertEqual(nw.sb_file_ts("+0800 2026-12-10 21:30:05 INFO x", None, 7), 1796909405)
        self.assertEqual(nw.sb_file_ts("no timestamp", None, 7), 7)

    def test_parser(self):
        p = nw.SbParser("www.gstatic.com", {"99": ("OLD", 100)})
        t = 1765000000
        p.feed(t, "+0800 2026-12-10 21:30:05 INFO [111 0ms] inbound/mixed[DEFAULT-IN]: inbound connection to www.gstatic.com:443")
        p.feed(t, "INFO [111 0ms] outbound/selector[🌏 Proxy]: outbound connection to www.gstatic.com:443")
        p.feed(t, "INFO [111 1ms] outbound/vless[XCFD]: outbound connection to www.gstatic.com:443")
        p.feed(t, "INFO [222 0ms] outbound/vless[XT]: outbound connection to a.example:443")
        p.feed(t + 50, "ERROR [222 45.27s] inbound/tun[TUN-IN]: process connection: stream error: stream ID 3; INTERNAL_ERROR")
        p.feed(t + 50, "ERROR [99 1m2s] connection: read: connection reset by peer")
        p.feed(t + 50, "DEBUG outbound/vless[XT]: xmux: breaker tripped, new-transport backoff 100ms")
        p.feed(t + 50, "DEBUG outbound/vless[XT]: xmux: evicted connection (cause=failing, pool=0)")
        p.feed(t + 50, "ERROR [222 45.3s] connection: v2ray-xhttp: upload stream ended by server")
        p.feed(t + 51, "INFO [333 0ms] router: found something ERROR-free")
        p.feed(t + 52, "\x1b[31mERROR\x1b[0m [444 2s] connection: dial tcp: i/o timeout")
        self.assertEqual(p.ob["111"][0], "XCFD")            # 分组（selector）不覆盖真正的出站
        self.assertEqual(p.e2e_outbound(t), "XCFD")
        self.assertEqual(p.errs[0], (t + 50, "XT", "h2_internal", 45.27))
        self.assertEqual(p.errs[1][1:3], ("OLD", "tcp_reset"))   # 上一轮记下的连接 ID
        self.assertEqual(p.errs[2][1:3], ("?", "timeout"))
        self.assertEqual(len(p.errs), 3)                      # 上行结束算事件、不算错误；INFO 行里的 ERROR 字样不算
        self.assertEqual([e[2] for e in p.evs], ["breaker", "evict:failing", "upend"])
        self.assertEqual(p.evs[2][1], "XT")
        self.assertEqual(p.mins[(t // 60 * 60, "XCFD")], 1)
        self.assertNotIn((t // 60 * 60, "🌏 Proxy"), p.mins)
        self.assertEqual(p.lines, 11)
        self.assertEqual({"111", "222"}, p.dirty)

    def test_ss_and_delta(self):
        s = nw.parse_ss(SS)
        self.assertEqual(len(s), 3)
        a = s["192.168.1.10:51000>203.0.113.7:443"]
        self.assertEqual((a["ip"], a["port"], a["segs"], a["retr"], a["rtt"]), ("203.0.113.7", "443", 1200, 15, 38.5))
        self.assertEqual(s["[::ffff:192.168.1.10]:51002>[::ffff:203.0.113.7]:443"]["ip"], "203.0.113.7")
        self.assertEqual(s["192.168.1.10:40000>198.51.100.9:443"]["retr"], 0)
        prev = {"192.168.1.10:51000>203.0.113.7:443": ("203.0.113.7", 1000, 10),
                "192.168.1.10:49999>203.0.113.7:443": ("203.0.113.7", 10, 0)}
        d = nw.sock_delta(s, prev, "203.0.113.7")
        self.assertEqual((d["n"], d["new"], d["gone"], d["segs"], d["retr"]), (2, 1, 1, 200 + 300, 5 + 4))
        self.assertEqual(d["rtt_max"], 41.0)

    def test_proc(self):
        snmp = ("Tcp: RtoAlgorithm RtoMin RtoMax MaxConn ActiveOpens PassiveOpens AttemptFails EstabResets CurrEstab "
                "InSegs OutSegs RetransSegs InErrs OutRsts InCsumErrors\nTcp: 1 200 120000 -1 10 5 0 0 3 1000 2000 7 0 1 0\n")
        self.assertEqual(nw.parse_snmp(snmp), (7, 2000))
        route = "Iface\tDestination\tGateway\tFlags\tRefCnt\tUse\tMetric\tMask\nutun11\t0000001E\t00000000\t0001\t0\t0\t0\tFCFFFFFF\n" \
                "eth0\t00000000\t0101A8C0\t0003\t0\t0\t0\t00000000\n"
        self.assertEqual(nw.default_iface(route), "eth0")
        dev = "Inter-|...\n face |bytes\n  eth0: 5000 10 0 0 0 0 0 0 7000 12 0 0 0 0 0 0\n"
        self.assertEqual(nw.parse_netdev(dev, "eth0"), (5000, 7000))


class CollectReport(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        sd = self.tmp.name
        os.makedirs(os.path.join(sd, "cf"))
        os.makedirs(os.path.join(sd, ".shared"))
        with open(os.path.join(sd, "cf", "state"), "w") as f:
            f.write("BASE_IP=203.0.113.7\nBASE_LAT=40\n")
        with open(os.path.join(sd, "cf", "top.csv"), "w") as f:
            f.write("# 1765000000 pool 1 download\n203.0.113.7,SJC,40,0,30,pool,3,30,5\n"
                    "198.51.100.9,HKG,30,0.1,5,pool,2,5,5\n192.0.2.1,LAX,60,0,20,pool,1,20,5\n192.0.2.2,NRT,70,0,10,pool,1,10,5\n")
        with open(os.path.join(sd, "cf", "colo.cache"), "w") as f:
            f.write("203.0.113.7,SJC,1765000000\n")
        self.patches = [
            mock.patch.object(nw, "SD", sd),
            mock.patch.object(nw, "DB", os.path.join(sd, "netwatch.db")),
            mock.patch.object(nw, "CURSOR", os.path.join(sd, "netwatch.cursor")),
            mock.patch.object(nw, "ENV_FILE", os.path.join(sd, "no.env")),
            mock.patch.dict(os.environ, {"NETWATCH_SB": "sing-box", "NETWATCH_PROXY": "", "NETWATCH_ALT": "2",
                                         "NETWATCH_PINGS": "4", "PEAK_HOURS": "0-24", "TIMEZONE": "Asia/Taipei"}),
            mock.patch.object(nw, "tcp_ping", lambda ip, n: [40.0, 41.0, 950.0] if ip == "203.0.113.7" else [30.0] * n),
            mock.patch.object(nw.subprocess, "run", lambda *a, **k: SimpleNamespace(stdout=SS, returncode=0)),
            mock.patch.object(nw, "cfst_busy", lambda: 0),
        ]
        for p in self.patches:
            p.start()

    def tearDown(self):
        for p in reversed(self.patches):
            p.stop()
        self.tmp.cleanup()

    def journal(self, lines):
        def fake(unit, parser, last_ts, notes):
            for ts, msg in lines:
                parser.feed(ts, msg)
            return None
        return mock.patch.object(nw, "read_journal", fake)

    def test_collect_twice_then_report(self):
        now = int(time.time())
        lines = [(now - 30, "INFO [7 0ms] outbound/vless[XT]: outbound connection to a.example:443")]
        lines += [(now - 20, "ERROR [7 47.5s] connection: stream error: stream ID %d; INTERNAL_ERROR" % i) for i in range(6)]
        lines += [(now - 20, "ERROR [8 47s] connection: v2ray-xhttp: upload stream ended by server")]
        with self.journal(lines):
            with mock.patch.object(nw.time, "time", lambda: now + 0.0):
                nw.collect()
        with self.journal([(now + 1, "DEBUG outbound/vless[XT]: xmux: breaker tripped, new-transport backoff 100ms")]):
            with mock.patch.object(nw.time, "time", lambda: now + 60.0):
                nw.collect()
        db = sqlite3.connect(nw.DB)
        probes = db.execute("SELECT inst, ip, colo, cur, sent, ok, slow FROM probe ORDER BY ts, cur DESC, ip").fetchall()
        self.assertEqual(len(probes), 6)                      # 当前 IP + 2 个备选，两轮
        self.assertEqual(probes[0], ("cf", "203.0.113.7", "SJC", 1, 4, 3, 1))
        self.assertEqual({p[1] for p in probes if not p[3]}, {"198.51.100.9", "192.0.2.1"})
        self.assertEqual(db.execute("SELECT COUNT(*), MIN(ob) FROM sb_err").fetchone(), (6, "XT"))
        self.assertEqual(db.execute("SELECT ev FROM sb_ev ORDER BY ts").fetchall(), [("upend",), ("breaker",)])
        socks = db.execute("SELECT n, new, gone, segs, retr FROM sock ORDER BY ts").fetchall()
        self.assertEqual(socks, [(2, 2, 0, 1500, 19), (2, 0, 0, 0, 0)])
        runs = db.execute("SELECT dt, retr IS NOT NULL FROM run ORDER BY ts").fetchall()
        self.assertEqual(runs[0][0], None)
        self.assertEqual(runs[1][0], 60)
        self.assertEqual(db.execute("SELECT COUNT(*) FROM conn").fetchone()[0], 1)
        db.close()
        out = io.StringIO()
        with redirect_stdout(out):
            nw.report(1)
            nw.status()
            nw.sql("SELECT lt(ts), lh(ts), ld(ts), pk(ts) FROM run")
        text = out.getvalue()
        self.assertIn("集体断线（同一秒 ≥5 条 H2 流一起断）共 1 次：同一秒上行也被服务端结束的 1 次", text)
        self.assertIn("SJC", text)
        self.assertNotIn("203.0.113.7", text.split("lt(ts)")[0])   # 报告里不出现 IP


if __name__ == "__main__":
    unittest.main()
