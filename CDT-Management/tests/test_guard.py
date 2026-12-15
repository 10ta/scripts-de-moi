"""cdt-guard 本地测试：起一个假的阿里云 API（ALI_ENDPOINT_OVERRIDE）和假的 Sonde，不需要真实账号。

运行：python3 -m unittest discover CDT-Management/tests
"""
import importlib.util
import json
import os
import tempfile
import threading
import unittest
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("cdt_guard", os.path.join(HERE, "..", "cdt_guard.py"))
guard = importlib.util.module_from_spec(spec)
spec.loader.exec_module(guard)


def instance(status="Running"):
    return {"Instances": {"Instance": [{
        "Status": status, "InstanceName": "test", "InstanceChargeType": "PostPaid",
        "PublicIpAddress": {"IpAddress": []}, "EipAddress": {}, "SecurityGroupIds": {"SecurityGroupId": ["sg-1"]},
        "InternetMaxBandwidthOut": 100}]}}


def traffic(gb):
    return {"TrafficDetails": [{"BusinessRegionId": "cn-hongkong", "Traffic": gb * guard.GIB}]} if gb is not None \
        else {"TrafficDetails": []}


class FakeAliyun(BaseHTTPRequestHandler):
    """按 Action 返回 server.responses 里的内容；值是 int 时当作 HTTP 状态码返回错误"""

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        if self.path.endswith("/ingest"):
            self.server.ingest.append(json.loads(body))
            return self._send(200, {})
        action = urllib.parse.parse_qs(body.decode())["Action"][0]
        self.server.calls.append(action)
        r = self.server.responses.get(action, {})
        if isinstance(r, int):
            return self._send(r, {"Code": f"HTTP{r}", "Message": "fake error"})
        self._send(200, r)

    def do_GET(self):  # 假的 Komari：/api/recent/<uuid>
        self.server.calls.append("komari")
        r = self.server.komari
        if isinstance(r, int):
            return self._send(r, {"status": "error", "message": "fake"})
        self._send(200, {"status": "success", "data": r})

    def _send(self, code, obj):
        b = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def log_message(self, *a):
        pass


class GuardTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.srv = ThreadingHTTPServer(("127.0.0.1", 0), FakeAliyun)
        threading.Thread(target=cls.srv.serve_forever, daemon=True).start()
        cls.base = f"http://127.0.0.1:{cls.srv.server_address[1]}"

    @classmethod
    def tearDownClass(cls):
        cls.srv.shutdown()

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.srv.calls, self.srv.ingest, self.srv.responses, self.srv.komari = [], [], {}, []
        self.cfg = guard.Config({
            "ALI_AK": "ak", "ALI_SK": "sk", "ALI_REGION": "cn-hongkong", "ALI_INSTANCE_ID": "i-1",
            "STATE_DIR": self.tmp.name, "ALI_ENDPOINT_OVERRIDE": self.base,
            "SONDE_URL": self.base, "SONDE_TOKEN": "t", "GUARD_KEEPALIVE": "1"})
        guard.time.sleep = lambda s: None  # 重试间隔不真等

    def tearDown(self):
        self.tmp.cleanup()

    def state(self, **kw):
        if kw:
            guard.save_state(self.cfg, kw)
        return guard.load_state(self.cfg)

    def test_empty_reading_mid_month_keeps_fuse(self):
        """熔断中、同一个月里读数突然为空：不能解除熔断，也不能开机"""
        self.state(locked=True, lock_cycle=guard.bill_cycle(), used_gb=199.5)
        self.srv.responses = {"ListCdtInternetTraffic": traffic(None), "DescribeInstances": instance("Stopped")}
        self.assertEqual(guard.check(self.cfg), 0)
        self.assertNotIn("StartInstance", self.srv.calls)
        self.assertTrue(self.state()["locked"])

    def test_new_month_releases_fuse_and_starts(self):
        """换月后流量归零：解除熔断并开机"""
        self.state(locked=True, lock_cycle="2000-01", used_gb=199.5)
        self.srv.responses = {"ListCdtInternetTraffic": traffic(0.2), "DescribeInstances": instance("Stopped")}
        guard.check(self.cfg)
        self.assertIn("StartInstance", self.srv.calls)
        st = self.state()
        self.assertFalse(st["locked"])
        self.assertNotIn("lock_cycle", st)

    def test_over_limit_stops_and_records_cycle(self):
        self.srv.responses = {"ListCdtInternetTraffic": traffic(199.2), "DescribeInstances": instance("Running")}
        guard.check(self.cfg)
        self.assertIn("StopInstance", self.srv.calls)
        st = self.state()
        self.assertTrue(st["locked"])
        self.assertEqual(st["lock_cycle"], guard.bill_cycle())

    def test_stop_is_sent_once_on_server_error(self):
        """会改状态的操作不重试"""
        self.srv.responses = {"ListCdtInternetTraffic": traffic(199.2), "DescribeInstances": instance("Running"),
                              "StopInstance": 503}
        guard.check(self.cfg)
        self.assertEqual(self.srv.calls.count("StopInstance"), 1)

    def test_query_failure_is_counted(self):
        self.srv.responses = {"ListCdtInternetTraffic": 503}
        self.assertEqual(guard.check(self.cfg), 1)
        self.assertEqual(self.srv.calls.count("ListCdtInternetTraffic"), 3)  # 查询类重试 3 次
        self.assertEqual(self.state()["fail"], 1)

    def test_sonde_heartbeat(self):
        """状态没变时第二轮不上报；状态变了马上上报"""
        self.srv.responses = {"ListCdtInternetTraffic": traffic(10), "DescribeInstances": instance("Running")}
        guard.check(self.cfg)
        guard.check(self.cfg)
        self.assertEqual(len(self.srv.ingest), 1)
        self.assertEqual(self.srv.ingest[0]["interval"], guard.SONDE_HEARTBEAT)
        self.srv.responses["ListCdtInternetTraffic"] = traffic(199.5)  # 触发熔断 → locked 变化
        guard.check(self.cfg)
        self.assertEqual(len(self.srv.ingest), 2)

    # ── Komari 实时流量 ──
    def komari_cfg(self, **extra):
        env = {"ALI_AK": "ak", "ALI_SK": "sk", "ALI_REGION": "cn-hongkong", "ALI_INSTANCE_ID": "i-1",
               "STATE_DIR": self.tmp.name, "ALI_ENDPOINT_OVERRIDE": self.base, "GUARD_KEEPALIVE": "1",
               "KOMARI_URL": self.base, "KOMARI_UUID": "u1",
               "GUARD_REQUEST_FILE": os.path.join(self.tmp.name, "req.json"), **extra}
        return guard.Config(env)

    @staticmethod
    def report(gb, ts=1794835200.0):
        stamp = guard.datetime.fromtimestamp(ts, guard.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.123456789Z")
        return [{"network": {"totalUp": int(gb * guard.GIB)}, "updated_at": stamp}]

    def run_at(self, cfg, now, komari_gb, cdt_gb, status="Running"):
        """在固定的「现在」跑一轮 check；Komari 上报时间 = now - 60（算作新鲜）"""
        guard.time.time = lambda: now
        try:
            self.srv.komari = self.report(komari_gb, now - 60)
            self.srv.responses = {"ListCdtInternetTraffic": traffic(cdt_gb), "DescribeInstances": instance(status)}
            guard.check(cfg)
        finally:
            guard.time.time = __import__("time").time
        return self.state()

    def test_komari_ahead_of_cdt_triggers_fuse(self):
        """这次事故：CDT 还显示 140GB，Komari 之后又跑了 71GB —— 按实时估算熔断关机，之后不再开机"""
        cfg = self.komari_cfg()
        t0 = 1794835200.0  # 2026-11-16
        st = self.run_at(cfg, t0, 500, 140.5)  # 第一次接入：以 CDT 为起点，不用开机以来的 totalUp
        self.assertNotIn("StopInstance", self.srv.calls)
        self.assertAlmostEqual(st["used_gb"], 140.5, places=1)
        st = self.run_at(cfg, t0 + 7200, 571, 140.5)  # 2 小时 71GB，没超过 100Mbps 的上限
        self.assertIn("StopInstance", self.srv.calls)
        self.assertTrue(st["locked"])
        self.assertAlmostEqual(st["used_gb"], 211.5, places=1)
        self.assertAlmostEqual(st["cdt_gb"], 140.5, places=1)
        self.assertTrue(st["komari_fresh"])
        self.srv.calls.clear()
        self.run_at(cfg, t0 + 7500, 571, 140.5, "Stopped")
        self.assertNotIn("StartInstance", self.srv.calls)

    def test_komari_first_reading_since_boot_does_not_fuse(self):
        """agent 不按月轮换时 totalUp 是开机以来的总量（含上个月）：不能直接当本月用量"""
        st = self.run_at(self.komari_cfg(), 1794835200.0, 900, 20)
        self.assertNotIn("StopInstance", self.srv.calls)
        self.assertAlmostEqual(st["used_gb"], 20, places=1)

    def test_cdt_catch_up_does_not_spike_rate(self):
        """CDT 一次补上一大批：估算跟着抬到 CDT，但速率按 Komari 增量算，不会因此预测熔断"""
        cfg = self.komari_cfg()
        t0 = 1794835200.0
        self.run_at(cfg, t0, 100, 10)
        st = self.run_at(cfg, t0 + 600, 101, 185)
        self.assertNotIn("StopInstance", self.srv.calls)
        self.assertAlmostEqual(st["used_gb"], 185, places=1)
        self.assertAlmostEqual(st["rate_gbh"], 6, places=1)

    def test_cdt_lag_estimate(self):
        cfg = self.komari_cfg()
        t0 = 1794835200.0
        for i in range(7):  # 每 10 分钟 1GB，CDT 一直停在起点
            st = self.run_at(cfg, t0 + 600 * i, 100 + i, 10)
        self.assertAlmostEqual(st["used_gb"], 16, places=1)
        self.assertEqual(st["cdt_lag_min"], 60)
        self.assertIn("CDT 滞后约 60 分钟", guard.format_report(st))

    def test_komari_error_falls_back_to_cdt(self):
        """Komari 读不到：不动作、不当成 0，照常按 CDT 判断"""
        cfg = self.komari_cfg()
        self.srv.komari = 500
        self.srv.responses = {"ListCdtInternetTraffic": traffic(50), "DescribeInstances": instance("Running")}
        self.assertEqual(guard.check(cfg), 0)
        self.assertNotIn("StopInstance", self.srv.calls)
        st = self.state()
        self.assertEqual(st["komari_fail"], 1)
        self.assertAlmostEqual(st["used_gb"], 50, places=1)

    def test_komari_track(self):
        kt = lambda st, raw, ts, cycle, cdt, bw=0: guard.komari_track(st, raw, ts, cycle, cdt, bw)[0]
        st = {}
        self.assertEqual(kt(st, 500.0, 0, "2026-11", 140.0), 140.0)   # 第一次接入：以 CDT 为起点
        self.assertEqual(kt(st, 510.0, 600, "2026-11", 140.0), 150.0)  # CDT 没动：加 Komari 增量
        self.assertEqual(kt(st, 512.0, 1200, "2026-11", 160.0), 160.0)  # CDT 补上来超过估算：抬到 CDT
        self.assertEqual(kt(st, 3.0, 1800, "2026-11", 160.0), 163.0)   # agent 重启计数归零：读数就是增量
        self.assertEqual(st["komari"]["real"], 15.0)                   # 纯 Komari 累计不含 CDT 的抬升
        # 多台实例共用一个池：CDT 里有别的实例的流量，本机最近的流量叠加上去
        self.assertEqual(kt(st, 8.0, 2400, "2026-11", 163.0), 168.0)
        # 增量超过带宽能跑出的量（100Mbps × 10 分钟 ≈ 8.7GB）：本轮不计
        got = guard.komari_track(st, 60.0, 3000, "2026-11", 163.0, 100)
        self.assertEqual(got, (168.0, True))
        self.assertEqual(st["komari"]["skipped"], 1)
        self.assertEqual(kt(st, 61.0, 3600, "2026-11", 163.0, 100), 169.0)  # 之后按新基准继续累计

        # 换月：CDT 还显示上个月的总量，不能带进新月份；看到 CDT 归零后才和它取大
        st = {"komari": {"cycle": "2026-11", "gb": 199.0, "raw": 300.0, "ts": 0, "cdt": 199.0}}
        self.assertEqual(kt(st, 301.0, 300, "2026-12", 199.0), 0.0)     # agent 还没轮换：从 0 起
        self.assertEqual(kt(st, 302.0, 600, "2026-12", 199.0), 1.0)
        self.assertEqual(kt(st, 303.0, 900, "2026-12", 0.5), 2.0)
        self.assertEqual(kt(st, 303.0, 1200, "2026-12", 3.0), 3.0)      # CDT 已归零过，之后照常取大
        self.assertEqual(kt(st, 1.0, 1500, "2026-12", 3.0), 4.0)        # agent 轮换：读数就是增量
        st2 = {"komari": {"cycle": "2026-11", "gb": 200.0, "raw": 200.0, "ts": 0, "cdt": 195.0}}
        self.assertEqual(kt(st2, 2.0, 300, "2026-12", 195.0), 2.0)      # 换月前 agent 已轮换：读数就是本月的

    def test_cdt_lag_min(self):
        kh = [[0, 0.0], [600, 1.0], [1200, 2.0], [1800, 3.0]]
        self.assertEqual(guard.cdt_lag_min(kh, 2400, 4.0, 2.0), 20)
        self.assertIsNone(guard.cdt_lag_min(kh, 2400, 4.0, 0.3))   # 领先太少：算不出
        self.assertIsNone(guard.cdt_lag_min(kh, 2400, 4.0, 10.0))  # 超出历史范围

    def test_parse_ts(self):
        self.assertEqual(guard._parse_ts("2026-11-16T12:00:00.123456789Z"), 1794830400.0)
        self.assertEqual(guard._parse_ts("2026-11-16T20:00:00+08:00"), 1794830400.0)
        self.assertIsNone(guard._parse_ts("bad"))

    # ── 保活宽限 / Telegram 暂停 ──
    def test_keepalive_waits_grace_then_starts(self):
        """不明原因停机：先提醒、不开机；宽限期过了才开机"""
        self.srv.responses = {"ListCdtInternetTraffic": traffic(10), "DescribeInstances": instance("Stopped")}
        guard.check(self.cfg)
        self.assertNotIn("StartInstance", self.srv.calls)
        st = self.state()
        self.assertTrue(st["grace_told"])
        st["stopped_seen"] -= self.cfg.grace * 60 + 1
        guard.save_state(self.cfg, st)
        guard.check(self.cfg)
        self.assertIn("StartInstance", self.srv.calls)

    def test_telegram_hold_request_blocks_start(self):
        cfg = self.komari_cfg(KOMARI_URL="")
        with open(cfg.request_file, "w") as f:
            json.dump({"hold": True, "ts": 1e12}, f)  # 比任何本地 hold/release 都新
        self.state(stopped_seen=0)  # 宽限期早就过了
        self.srv.responses = {"ListCdtInternetTraffic": traffic(10), "DescribeInstances": instance("Stopped")}
        guard.check(cfg)
        self.assertNotIn("StartInstance", self.srv.calls)
        self.assertTrue(self.state()["hold"])
        guard.save_state(cfg, {**self.state(), "hold": False, "hold_ts": 2e12})  # 之后本地 release 更新：请求不再覆盖
        guard.check(cfg)
        self.assertIn("StartInstance", self.srv.calls)

    def test_redact_ipv6(self):
        self.assertNotIn("2606:4700", guard._redact("connect to 2606:4700:4700::1111 failed"))


if __name__ == "__main__":
    unittest.main()
