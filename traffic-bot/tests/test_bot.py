"""traffic-bot 本地测试：不联网，查询函数和外部接口都换成假的。

需要 bot 的依赖，用部署时的 venv 运行：
  /opt/traffic-bot/venv/bin/python -m unittest discover traffic-bot/tests
"""
import asyncio
import importlib.util
import os
import time
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("bot", os.path.join(HERE, "..", "bot.py"))
bot = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bot)


def section(name):
    return lambda: bot.Section([bot.Metric(f"k:{name}", name, 10, "p", "1 / 10")])


def slow():
    time.sleep(1.5)
    return bot.Section()


class CollectTest(unittest.TestCase):
    def setUp(self):
        bot._cache.update(ts=0.0, data=[])
        bot._cache_lock = None

    def test_slow_provider_times_out_without_blocking_others(self):
        providers = [(lambda: True, section("A"), "A", ("G", "a")),
                     (lambda: True, slow, "Slow", ("G", "s"))]
        async def timed():  # 在事件循环里计时：asyncio.run 退出时还会等超时那个线程跑完，那段不算
            t0 = time.monotonic()
            res = await bot.collect_sections(max_age=0)
            return res, time.monotonic() - t0

        with mock.patch.object(bot, "PROVIDERS", providers), mock.patch.object(bot, "PROVIDER_TIMEOUT_SEC", 0.3):
            secs, took = asyncio.run(timed())
        self.assertLess(took, 1.0)
        self.assertEqual(secs[0].metrics[0].label, "A")
        self.assertIn("查询超时", secs[1].error)
        self.assertEqual(secs[1].name, "Slow")


class AlertStateTest(unittest.TestCase):
    def test_stale_keys_are_pruned(self):
        state = {"gone": {"period": "2026-09", "level": 80, "seen": "2026-09-01"},
                 "recent": {"period": "2026-10", "level": 0, "seen": "2026-10-30"}}
        m = bot.Metric("k", "K", 96, "2026-11", "96 / 100")
        msgs = bot.evaluate_alerts([m], state, today="2026-11-01")
        self.assertEqual(len(msgs), 1)  # 第一次越过 95%
        self.assertNotIn("gone", state)
        self.assertIn("recent", state)
        self.assertEqual(state["k"], {"period": "2026-11", "level": 95, "seen": "2026-11-01"})
        self.assertEqual(bot.evaluate_alerts([m], state, today="2026-11-01"), [])  # 同一档不重复推


class CloudflareFallbackTest(unittest.TestCase):
    def setUp(self):
        bot._no_cpu.clear()

    def test_missing_field_is_remembered(self):
        calls = []

        def fake(template, **params):
            calls.append(params["fields"])
            if "cpuTimeUs" in params["fields"]:
                raise bot.CFError('Cannot query field "cpuTimeUs"')
            return {"viewer": {"accounts": [{"ds": [{"sum": {"requests": 5}}]}]}}

        with mock.patch.object(bot, "cf_graphql", fake):
            self.assertEqual(bot.cf_invocations("q", "ds")[1], False)
            bot.cf_invocations("q", "ds")
        self.assertEqual(calls, ["requests cpuTimeUs", "requests", "requests"])

    def test_network_error_is_not_remembered(self):
        with mock.patch.object(bot, "cf_graphql", side_effect=bot.CFError("网络错误 ConnectTimeout")):
            with self.assertRaises(bot.CFError):
                bot.cf_invocations("q", "ds")
        self.assertNotIn("ds", bot._no_cpu)


class CacheTest(unittest.TestCase):
    def test_cached_calls_once_within_ttl(self):
        bot._slow_cache.clear()
        fn = mock.Mock(return_value=42)
        self.assertEqual(bot.cached("x", fn), 42)
        self.assertEqual(bot.cached("x", fn), 42)
        fn.assert_called_once()


class AliyunCdtTest(unittest.TestCase):
    def setUp(self):
        import json, tempfile
        self.tmp = tempfile.TemporaryDirectory()
        self.state = os.path.join(self.tmp.name, "state.json")
        self.req = os.path.join(self.tmp.name, "cdt-request.json")
        self.json = json

    def tearDown(self):
        self.tmp.cleanup()

    def test_shows_realtime_vs_cdt(self):
        st = {"used_gb": 211.0, "cdt_gb": 140.5, "komari_gb": 211.0, "quota_gb": 200, "limit_gb": 199,
              "cls": "international", "mode": "stop", "locked": True, "status": "Stopped", "name": "hk",
              "updated": time.time(), "cdt_lag_min": 250}
        with open(self.state, "w") as f:
            self.json.dump(st, f)
        with mock.patch.object(bot, "CDT_STATE_PATH", self.state):
            sec = bot.get_aliyun_data()
        text = "\n".join(sec.notes) + sec.rich[0].top[0]
        self.assertIn("Komari", text)
        self.assertIn("滞后", text)
        self.assertIn("约 4.2 小时", text)
        self.assertIn("流量熔断", text)

    def test_hold_command_writes_request(self):
        upd = mock.MagicMock()
        upd.effective_chat.id = 1
        upd.message.reply_text = mock.AsyncMock()
        ctx = mock.MagicMock(args=["hold"])
        with mock.patch.object(bot, "CDT_REQUEST_PATH", self.req), mock.patch.object(bot, "ALLOWED_CHAT_IDS", {1}):
            asyncio.run(bot.aliyun_command(upd, ctx))
        with open(self.req) as f:
            req = self.json.load(f)
        self.assertTrue(req["hold"])
        self.assertGreater(req["ts"], 0)


class SondeTest(unittest.TestCase):
    def test_payload_is_scrubbed_and_has_no_html(self):
        sec = bot.Section([bot.Metric("k", "K", 50, "p", "5 / 10", limit=10, unit="GB")],
                          name="X", group="G", notes=["host a.example.com"])
        with mock.patch.object(bot, "SONDE_URL", "https://sonde.test"), mock.patch.object(bot, "SONDE_TOKEN", "t"), \
                mock.patch.object(bot.requests, "post") as post:
            post.return_value.status_code = 200
            bot.sonde_report([sec])
        card = post.call_args.kwargs["json"]["data"]["providers"][0]
        self.assertNotIn("html", card)
        self.assertEqual(card["notes"], ["host ***"])


class RichReportTest(unittest.TestCase):
    def sections(self, pct):
        from datetime import datetime, timedelta, timezone
        reset = datetime.now(timezone.utc) + timedelta(days=3)
        m = bot.Metric("bwh", "BWH 流量", pct, "p", "x", table=f"{pct * 20:.0f}GB / 2000GB", short="BWH 流量", reset=reset)
        ok = bot.Section([m], name="BWH", rich=[bot.Rich("🖥", "BWH", "剩 1GB", kv=[("已用", "1GB")])])
        bad = bot.Section(error="❌ 查询失败：连不上 10.1.2.3 / api.example.com", name="Oracle Cloud")
        empty = bot.Section(empty=True, name="Lightsail")
        return [ok, bad, empty]

    def test_hot_metric_is_marked_and_opened(self):
        doc = bot.build_rich(self.sections(96), "🔔 定时播报")
        self.assertIn("2 项需要关注", doc)  # 越线一项 + 查询失败一项
        self.assertIn("<mark><b>96.0%</b></mark>", doc)
        self.assertIn("<details open><summary>🖥 <b>BWH</b>", doc)
        self.assertIn("1920 GB / 2000 GB", doc)  # 数字和单位之间有空格
        self.assertIn("无资源：Lightsail", doc)

    def test_quiet_report_has_no_highlight(self):
        doc = bot.build_rich(self.sections(10)[:1], "🔔 定时播报")
        self.assertIn("✅ <b>全部正常</b>", doc)
        self.assertNotIn("<mark>", doc)
        self.assertNotIn("<details open>", doc)

    def fake_bot(self, fail=False):
        b = mock.MagicMock()
        b.do_api_request = mock.AsyncMock(side_effect=bot.BadRequest("unsupported") if fail else None)
        b.send_message = mock.AsyncMock()
        return b

    def test_rich_is_scrubbed(self):
        b = self.fake_bot()
        asyncio.run(bot.send_report(b, 1, self.sections(10), "📊 用量报告"))
        endpoint, = b.do_api_request.call_args.args
        doc = b.do_api_request.call_args.kwargs["api_kwargs"]["rich_message"]["html"]
        self.assertEqual(endpoint, "sendRichMessage")
        self.assertNotIn("10.1.2.3", doc)
        self.assertNotIn("example.com", doc)
        self.assertRegex(doc, r"\d\d-\d\d \d\d:\d\d")  # 时间只到分钟，不会被 IPv6 规则误伤
        b.send_message.assert_not_called()

    def test_falls_back_to_plain_text(self):
        b, msg = self.fake_bot(fail=True), mock.MagicMock()
        msg.edit_text = mock.AsyncMock()
        asyncio.run(bot.send_report(b, 1, self.sections(96), "📊 用量报告"))
        text = b.send_message.call_args.kwargs["text"]
        self.assertNotRegex(text, r"<[a-z/]")
        self.assertIn("1920 GB / 2000 GB  96.0%", text)
        self.assertNotIn("10.1.2.3", text)
        asyncio.run(bot.send_report(b, 1, self.sections(96), "📊 用量报告", placeholder=msg))  # 原地改占位消息
        msg.edit_text.assert_called_once_with(text)
        b.send_message.assert_called_once()

    def test_chunks_keep_all_lines_under_limit(self):
        lines = [f"line {i}" for i in range(2000)]
        chunks = bot.chunk_text("\n".join(lines))
        self.assertTrue(all(len(c) <= 4096 for c in chunks))
        self.assertEqual("".join(chunks).split(), "\n".join(lines).split())


class ScrubTest(unittest.TestCase):
    def test_ipv6_forms_are_hidden_but_times_are_kept(self):
        for ip in ("2001:db8::1", "fe80::1", "::1", "2001:db8::", "2001:db8:1:2::5", "2001:db8:1:2:3:4:5:6",
                   "2606:4700::/32", "1.2.3.4", "10.0.0.0/8"):
            self.assertEqual(bot.scrub(f"连不上 {ip}。"), "连不上 ***。", ip)
            self.assertEqual(bot.scrub(f"[{ip}]:443"), "[***]:443", ip)
        self.assertNotIn("1.2.3", bot.scrub("::ffff:1.2.3.4"))
        for keep in ("Oct.27 22:59:59", "12-14 08:07", "std::string", "a: b"):
            self.assertEqual(bot.scrub(keep), keep)


if __name__ == "__main__":
    unittest.main()
