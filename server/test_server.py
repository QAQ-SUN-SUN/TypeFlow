#!/usr/bin/env python3
"""Unit and end-to-end tests for TypeFlow Host Server."""

import io
import json
import os
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
import uuid
from concurrent.futures import ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from unittest import mock

import lexicon_sync
import learning_engine
import typeflow_server as srv
import transform_log
import user_memory


class TypeFlowServerTests(unittest.TestCase):
    def test_parse_candidates_convert_multi_and_period_guard(self):
        opts = {"suppress_trailing_period": True, "enable_multi_candidates": True}
        raw = "1. 你好世界。\n2. 拟好世界。\n你好世界"
        res = srv.parse_candidates(raw, "nihao shijie", "convert", opts)
        self.assertEqual(res, ["你好世界", "拟好世界"])

    def test_parse_candidates_polish_preserves_multiline(self):
        opts = {"suppress_trailing_period": True, "enable_multi_candidates": True}
        raw = "第一段内容。\n第二段内容。"
        res = srv.parse_candidates(raw, "第一段\n第二段", "polish", opts)
        self.assertEqual(res, ["第一段内容。\n第二段内容"])

    def test_build_upstream_requests_all_three_providers(self):
        p_openai = {"id": "o", "provider": "openai", "base_url": "https://api.example.com/v1", "api_key": "k", "model": "gemini-2.5-flash", "disable_thinking": True}
        req_o = srv.build_upstream_request(p_openai, "sys", "nihao")
        self.assertEqual(req_o.full_url, "https://api.example.com/v1/chat/completions")
        body_o = json.loads(req_o.data.decode("utf-8"))
        self.assertEqual(body_o["reasoning_effort"], "none")

        p_gemini = {"id": "g", "provider": "gemini", "base_url": "https://generativelanguage.googleapis.com/v1beta/openai", "api_key": "gk", "model": "gemini-2.5-flash", "disable_thinking": True}
        req_g = srv.build_upstream_request(p_gemini, "sys", "nihao")
        self.assertEqual(req_g.full_url, "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse")
        self.assertEqual(req_g.get_header("X-goog-api-key"), "gk")
        body_g = json.loads(req_g.data.decode("utf-8"))
        self.assertEqual(body_g["generationConfig"]["thinkingConfig"]["thinkingBudget"], 0)

        p_vertex3 = {"id": "v3", "provider": "gemini", "base_url": "https://aiplatform.googleapis.com/v1/publishers/google", "api_key": "vk", "model": "gemini-3.5-flash-lite", "disable_thinking": True}
        req_v3 = srv.build_upstream_request(p_vertex3, "sys", "nihao")
        self.assertEqual(req_v3.full_url, "https://aiplatform.googleapis.com/v1/publishers/google/models/gemini-3.5-flash-lite:streamGenerateContent?alt=sse")
        body_v3 = json.loads(req_v3.data.decode("utf-8"))
        self.assertEqual(body_v3["generationConfig"]["thinkingConfig"]["thinkingBudget"], 0)

        p_anth = {"id": "a", "provider": "anthropic", "base_url": "https://api.anthropic.com/v1", "api_key": "ak", "model": "claude-3-5-haiku-latest"}
        req_a = srv.build_upstream_request(p_anth, "sys", "nihao")
        self.assertEqual(req_a.full_url, "https://api.anthropic.com/v1/messages")
        self.assertEqual(req_a.get_header("X-api-key"), "ak")

    def test_end_to_end_http_and_sse_streaming(self):
        with tempfile.TemporaryDirectory() as td:
            cfg_path = Path(td) / "config.json"
            cfg_path.write_text(json.dumps({
                "host": "127.0.0.1",
                "port": 0,
                "access_token": "secret-token",
                "active_profile_id": "p1",
                "profiles": [
                    {"id": "p1", "name": "Mock Gemini", "provider": "gemini", "base_url": "https://x", "api_key": "secret-key", "model": "gemini-2.5-flash", "proxy": "direct"},
                    {"id": "p2", "name": "Mock DeepSeek", "provider": "openai", "base_url": "https://y", "api_key": "", "model": "deepseek-chat", "proxy": "http://user:pass@127.0.0.1:7890"},
                ],
            }), encoding="utf-8")

            state = srv.ServerState(cfg_path)

            upstream_calls = []
            def fake_streamer(profile, sys_prompt, text):
                upstream_calls.append(text)
                yield "测试"
                yield "成功。\n"
                yield "测验成功"

            httpd = ThreadingHTTPServer(("127.0.0.1", 0), srv.make_handler(state, upstream_streamer=fake_streamer))
            port = httpd.server_address[1]
            t = threading.Thread(target=httpd.serve_forever, daemon=True)
            t.start()
            try:
                # 1. Health check (no auth required)
                with urllib.request.urlopen(f"http://127.0.0.1:{port}/health") as r:
                    health = json.loads(r.read().decode("utf-8"))
                    self.assertTrue(health["ok"])
                    self.assertEqual(health["profile_count"], 2)

                # 2. Profiles without token -> 401
                with self.assertRaises(urllib.error.HTTPError) as ctx:
                    urllib.request.urlopen(f"http://127.0.0.1:{port}/v1/profiles")
                self.assertEqual(ctx.exception.code, 401)

                # 3. Profiles with token -> does NOT leak api_key
                req = urllib.request.Request(
                    f"http://127.0.0.1:{port}/v1/profiles",
                    headers={"Authorization": "Bearer secret-token"},
                )
                with urllib.request.urlopen(req) as r:
                    data = json.loads(r.read().decode("utf-8"))
                    self.assertEqual(len(data["profiles"]), 2)
                    self.assertNotIn("api_key", data["profiles"][0])
                    self.assertNotIn("proxy", data["profiles"][1])
                    self.assertEqual(data["profiles"][0]["proxy_mode"], "direct")
                    self.assertEqual(data["profiles"][1]["proxy_mode"], "custom")
                    self.assertTrue(data["profiles"][0]["configured"])
                    self.assertFalse(data["profiles"][1]["configured"])

                # 4. SSE /v1/transform
                treq = urllib.request.Request(
                    f"http://127.0.0.1:{port}/v1/transform",
                    data=json.dumps({"text": "ceshi chenggong", "action": "convert"}).encode("utf-8"),
                    headers={
                        "Authorization": "Bearer secret-token",
                        "Content-Type": "application/json",
                    },
                    method="POST",
                )
                events = []
                with urllib.request.urlopen(treq) as r:
                    for raw in r:
                        line = raw.decode("utf-8").strip()
                        if line.startswith("data:"):
                            events.append(json.loads(line[5:].strip()))
                self.assertTrue(any(e["type"] == "delta" for e in events))
                done = [e for e in events if e["type"] == "done"]
                self.assertEqual(len(done), 1)
                self.assertEqual(done[0]["candidates"], ["测试成功", "测验成功"])
                with urllib.request.urlopen(treq) as cached:
                    self.assertIn(b'"done"', cached.read())
                self.assertEqual(upstream_calls, ["ceshi chenggong"])
                treq.data = json.dumps({"text": "123456"}).encode()
                with self.assertRaises(urllib.error.HTTPError) as blocked:
                    urllib.request.urlopen(treq)
                self.assertEqual(blocked.exception.code, 422)
                self.assertEqual(upstream_calls, ["ceshi chenggong"])
            finally:
                httpd.shutdown()
                httpd.server_close()

    def test_concurrent_conversions_share_one_upstream_stream(self):
        from concurrent.futures import ThreadPoolExecutor

        state = mock.Mock(config={}, logger=None, memory=None)
        state.resolve_profile.return_value = {"id": "test", "model": "offline"}
        calls = []
        waiter_arrived = threading.Event()

        class ObservedFuture(srv.Future):
            def result(self, timeout=None):
                waiter_arrived.set()
                return super().result(timeout=timeout)

        def upstream(profile, prompt, text):
            calls.append(text)
            if not waiter_arrived.wait(3):
                raise AssertionError("second request did not join the open stream")
            yield "你好"

        with mock.patch.object(srv, "Future", ObservedFuture):
            with ThreadingHTTPServer(("127.0.0.1", 0), srv.make_handler(state, upstream)) as httpd:
                threading.Thread(target=httpd.serve_forever, daemon=True).start()
                try:
                    def convert():
                        req = urllib.request.Request(
                            f"http://127.0.0.1:{httpd.server_port}/v1/transform",
                            data=json.dumps({"text": "nihao"}).encode(),
                            headers={"Content-Type": "application/json"})
                        with urllib.request.urlopen(req, timeout=5) as response:
                            return response.read()
                    with ThreadPoolExecutor(max_workers=2) as pool:
                        pending = [pool.submit(convert) for _ in range(2)]
                        for request in pending:
                            self.assertIn(b'"done"', request.result())
                    self.assertEqual(calls, ["nihao"])
                finally:
                    httpd.shutdown()

    def test_build_upstream_opener_proxy_modes(self):
        def get_proxy_handler(opener):
            for h in opener.handlers:
                if isinstance(h, urllib.request.ProxyHandler):
                    return h
            return None

        # direct / none / False -> no active ProxyHandler (bypasses system/env proxies)
        for val in ("direct", "DIRECT", "none", "off", False):
            opener = srv.build_upstream_opener({"id": "g", "proxy": val})
            ph = get_proxy_handler(opener)
            self.assertTrue(ph is None or ph.proxies == {})
            self.assertEqual(srv.normalize_proxy_mode({"proxy": val}), "direct")

        # custom HTTP proxy URL
        opener = srv.build_upstream_opener({"id": "o", "proxy": "http://127.0.0.1:7890"})
        ph = get_proxy_handler(opener)
        self.assertEqual(ph.proxies, {"http": "http://127.0.0.1:7890", "https": "http://127.0.0.1:7890"})
        self.assertEqual(srv.normalize_proxy_mode({"proxy": "http://127.0.0.1:7890"}), "custom")

        # dict proxy config
        opener = srv.build_upstream_opener({"id": "d", "proxy": {"https": "http://127.0.0.1:8080"}})
        ph = get_proxy_handler(opener)
        self.assertEqual(ph.proxies, {"https": "http://127.0.0.1:8080"})

        # system / omitted
        self.assertEqual(srv.normalize_proxy_mode({}), "system")
        self.assertEqual(srv.normalize_proxy_mode({"proxy": "system"}), "system")

        # unsupported scheme raises UpstreamError(400)
        with self.assertRaises(srv.UpstreamError) as ctx:
            srv.build_upstream_opener({"id": "bad", "proxy": "socks5://127.0.0.1:1080"})
        self.assertEqual(ctx.exception.status_code, 400)

    def test_stream_upstream_direct_bypasses_env_proxy(self):
        class MockGeminiHandler(BaseHTTPRequestHandler):
            def log_message(self, format, *args):
                pass

            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0") or "0")
                if length:
                    self.rfile.read(length)
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream; charset=utf-8")
                self.end_headers()
                payload = json.dumps({
                    "candidates": [{"content": {"parts": [{"text": "直连成功"}]}}]
                }, ensure_ascii=False)
                self.wfile.write(f"data: {payload}\n\n".encode("utf-8"))
                self.wfile.flush()

        httpd = ThreadingHTTPServer(("127.0.0.1", 0), MockGeminiHandler)
        port = httpd.server_address[1]
        t = threading.Thread(target=httpd.serve_forever, daemon=True)
        t.start()
        try:
            profile = {
                "id": "gemini-vps-direct",
                "provider": "gemini",
                "base_url": f"http://127.0.0.1:{port}/v1beta",
                "api_key": "test-key",
                "model": "gemini-2.5-flash",
                "proxy": "direct",
            }
            # Even with broken HTTP_PROXY / HTTPS_PROXY env vars, direct mode must bypass them.
            with mock.patch.dict(os.environ, {
                "HTTP_PROXY": "http://127.0.0.1:1",
                "HTTPS_PROXY": "http://127.0.0.1:1",
                "http_proxy": "http://127.0.0.1:1",
                "https_proxy": "http://127.0.0.1:1",
                "NO_PROXY": "",
                "no_proxy": "",
            }):
                chunks = list(srv.stream_upstream(profile, "sys", "zhilian chenggong", timeout=5))
            self.assertEqual(chunks, ["直连成功"])
        finally:
            httpd.shutdown()
            httpd.server_close()


    def test_build_system_prompt_typo_colloquial_and_long_sentence(self):
        prompt_default = srv.build_system_prompt("convert", {})
        self.assertIn("连击重键", prompt_default)
        self.assertIn("漏键/邻键误触", prompt_default)
        self.assertIn("相邻字母颠倒", prompt_default)
        self.assertIn("模糊音", prompt_default)
        self.assertIn("全拼简拼混打", prompt_default)
        self.assertIn("绝不擅自改写用户语气", prompt_default)
        self.assertIn("绝不强行改写成书面语", prompt_default)
        self.assertIn("后续最多 2 行", prompt_default)

        prompt_formal = srv.build_system_prompt("convert", {"preserve_colloquial": False})
        self.assertNotIn("绝不强行改写成书面语", prompt_formal)
        self.assertIn("规整的书面中文表达", prompt_formal)

        long_input = "jintianwomxianzaiquchifanranhoukandianying"
        prompt_long = srv.build_system_prompt("convert", {"enable_multi_candidates": True}, user_text=long_input)
        self.assertIn("后续最多 1 行", prompt_long)

        prompt_polish_colloq = srv.build_system_prompt("polish", {"preserve_colloquial": True})
        self.assertIn("口语风格", prompt_polish_colloq)

    def test_config_preserve_colloquial_default_and_request_override(self):
        with tempfile.TemporaryDirectory() as td:
            cfg_path = Path(td) / "config.json"
            # Legacy config without preserve_colloquial should default to True
            cfg_path.write_text(json.dumps({
                "host": "127.0.0.1",
                "port": 0,
                "access_token": "",
                "active_profile_id": "p1",
                "profiles": [
                    {"id": "p1", "name": "Mock", "provider": "openai", "base_url": "https://x", "api_key": "k", "model": "m"},
                ],
            }), encoding="utf-8")

            state = srv.ServerState(cfg_path)
            captured_prompts = []

            def fake_streamer(profile, sys_prompt, text):
                captured_prompts.append(sys_prompt)
                yield "绝了"

            httpd = ThreadingHTTPServer(("127.0.0.1", 0), srv.make_handler(state, upstream_streamer=fake_streamer))
            port = httpd.server_address[1]
            t = threading.Thread(target=httpd.serve_forever, daemon=True)
            t.start()
            try:
                # 1. Legacy config default -> preserve_colloquial=True
                req1 = urllib.request.Request(
                    f"http://127.0.0.1:{port}/v1/transform",
                    data=json.dumps({"text": "juele", "action": "convert"}).encode("utf-8"),
                    headers={"Content-Type": "application/json"},
                    method="POST",
                )
                with urllib.request.urlopen(req1) as r:
                    r.read()
                self.assertIn("绝不强行改写成书面语", captured_prompts[-1])

                # 2. Request option overrides config -> preserve_colloquial=False
                req2 = urllib.request.Request(
                    f"http://127.0.0.1:{port}/v1/transform",
                    data=json.dumps({
                        "text": "juele",
                        "action": "convert",
                        "options": {"preserve_colloquial": False},
                    }).encode("utf-8"),
                    headers={"Content-Type": "application/json"},
                    method="POST",
                )
                with urllib.request.urlopen(req2) as r:
                    r.read()
                self.assertNotIn("绝不强行改写成书面语", captured_prompts[-1])
            finally:
                httpd.shutdown()
                httpd.server_close()
                state.close()

    def test_quality_flags_detection(self):
        opts = {"suppress_trailing_period": True, "protected_terms": ["Python"]}
        # Clean conversion
        self.assertEqual(
            transform_log.evaluate_quality_flags("convert", "nihaoshijie", "你好世界", ["你好世界"], opts),
            [],
        )
        # Format violation (list prefix + trailing period)
        flags_fmt = transform_log.evaluate_quality_flags("convert", "nihao", "1. 你好。", ["你好"], opts)
        self.assertIn("format_violation", flags_fmt)
        # Unconverted pinyin
        flags_py = transform_log.evaluate_quality_flags("convert", "jintianhajimi", "今天hajimi", ["今天hajimi"], opts)
        self.assertIn("unconverted_pinyin", flags_py)
        # Protected term should not trigger unconverted_pinyin
        flags_ok = transform_log.evaluate_quality_flags("convert", "python", "Python", ["Python"], opts)
        self.assertNotIn("unconverted_pinyin", flags_ok)
        # Length anomaly (truncation & bloat)
        flags_trunc = transform_log.evaluate_quality_flags("convert", "womxianzaiquchifan", "我", ["我"], opts)
        self.assertIn("length_anomaly", flags_trunc)
        flags_bloat = transform_log.evaluate_quality_flags("convert", "nihaoa", "你" * 30, ["你" * 30], opts)
        self.assertIn("length_anomaly", flags_bloat)

    def test_logging_feedback_stats_logs_and_chinese_path(self):
        with tempfile.TemporaryDirectory() as td:
            # Directory with Chinese characters and spaces
            cfg_dir = Path(td) / "主机 配置 目录"
            cfg_dir.mkdir(parents=True, exist_ok=True)
            cfg_path = cfg_dir / "config.json"
            cfg_path.write_text(json.dumps({
                "host": "127.0.0.1",
                "port": 0,
                "access_token": "tok123",
                "active_profile_id": "p1",
                "profiles": [
                    {"id": "p1", "name": "Fast", "provider": "openai", "base_url": "https://x", "api_key": "k", "model": "m1"},
                ],
            }), encoding="utf-8")

            state = srv.ServerState(cfg_path)
            responses = iter([
                "你好世界",
                "今天哈吉米\n今天哈基米",
                "1. 错位结果。",
                "取消测试",
                "网络诊断",
                "今天天气很好",
            ])

            def fake_streamer(profile, sys_prompt, text):
                yield next(responses)

            httpd = ThreadingHTTPServer(("127.0.0.1", 0), srv.make_handler(state, upstream_streamer=fake_streamer))
            port = httpd.server_address[1]
            t = threading.Thread(target=httpd.serve_forever, daemon=True)
            t.start()
            headers = {"Authorization": "Bearer tok123", "Content-Type": "application/json"}

            def do_transform(text: str, client: str = "win-tsf", **extra) -> dict:
                req = urllib.request.Request(
                    f"http://127.0.0.1:{port}/v1/transform",
                    data=json.dumps({"text": text, "action": "convert", "client": client, **extra}).encode("utf-8"),
                    headers=headers,
                    method="POST",
                )
                done_evt = {}
                with urllib.request.urlopen(req) as r:
                    for raw in r:
                        line = raw.decode("utf-8").strip()
                        if line.startswith("data:"):
                            evt = json.loads(line[5:].strip())
                            if evt.get("type") == "done":
                                done_evt = evt
                return done_evt

            def do_feedback(req_id: str, **fields) -> None:
                req = urllib.request.Request(
                    f"http://127.0.0.1:{port}/v1/feedback",
                    data=json.dumps({"request_id": req_id, **fields}).encode("utf-8"),
                    headers=headers,
                    method="POST",
                )
                with urllib.request.urlopen(req) as r:
                    body = json.loads(r.read().decode("utf-8"))
                    self.assertTrue(body["ok"])

            try:
                # Auth check on new endpoints
                for ep in ("/v1/stats", "/v1/logs"):
                    with self.assertRaises(urllib.error.HTTPError) as ctx:
                        urllib.request.urlopen(f"http://127.0.0.1:{port}{ep}")
                    self.assertEqual(ctx.exception.code, 401)

                d1 = do_transform("nihao", app_category="chat")
                d2 = do_transform("jintianhajimiyouzaimoyu", app_category="document")
                d3 = do_transform("cuoweijieguo", app_category="example.exe")
                d4 = do_transform("quxiaoceshi")
                probe = do_transform("wangluozhenduan", client="win-diagnostics")

                mac_probe = do_transform("jin tian tian qi hen hao", client="macos-diagnostics")
                ios_probe = do_transform("jin tian tian qi hen hao", client="ios-diagnostics")
                for d in (d1, d2, d3, d4, probe, mac_probe, ios_probe):
                    self.assertTrue(d.get("request_id", "").startswith("tf_"))

                timing1 = {"request_sent_ms": 15, "first_token_ms": 70, "committed_ms": 100}
                timing2 = {"request_sent_ms": 0, "first_token_ms": 160, "committed_ms": 205}
                do_feedback(d1["request_id"], timing=timing1)
                do_feedback(d1["request_id"], outcome="accepted_first", selected_index=0)
                do_feedback(d2["request_id"], outcome="accepted_other", selected_index=1)
                do_feedback(d2["request_id"], timing=timing2)
                do_feedback(d2["request_id"], timing=timing2)
                do_feedback(d3["request_id"], outcome="reverted", selected_index=0, timing=timing1)
                do_feedback(d4["request_id"], outcome="cancelled", selected_index=0)
                for fields in (
                    {},
                    {"timing": {**timing1, "request_sent_ms": True}},
                    {"timing": {**timing1, "committed_ms": 65}},
                    {"timing": {"request_sent_ms": 0}},
                ):
                    with self.subTest(fields=fields):
                        with self.assertRaises(urllib.error.HTTPError) as ctx:
                            do_feedback(d4["request_id"], **fields)
                        self.assertEqual(ctx.exception.code, 400)
                state.logger.flush()

                # Stats check: decided = 3 (1 first, 1 other, 1 reverted; cancelled excluded)
                req_stats = urllib.request.Request(f"http://127.0.0.1:{port}/v1/stats?days=7", headers={"Authorization": "Bearer tok123"})
                with urllib.request.urlopen(req_stats) as r:
                    stats = json.loads(r.read().decode("utf-8"))
                self.assertEqual(stats["total_transforms"], 4)
                self.assertEqual(stats["total_decided"], 3)
                self.assertAlmostEqual(stats["top1_accuracy"], round(1 / 3, 4))
                self.assertAlmostEqual(stats["topk_accuracy"], round(2 / 3, 4))
                self.assertAlmostEqual(stats["revert_rate"], round(1 / 3, 4))
                self.assertEqual(stats["quality_flagged_count"], 1)
                self.assertIn("p1", stats["by_profile"])
                self.assertIn("short_1_8", stats["by_length_bucket"])
                self.assertIn("long_21_plus", stats["by_length_bucket"])
                self.assertEqual(stats["by_model"]["m1"]["total_transforms"], 4)
                self.assertEqual(stats["by_app_category"]["unknown"]["total_transforms"], 2)
                self.assertEqual(stats["by_app_category"]["chat"]["accepted_first"], 1)
                self.assertEqual(stats["by_app_category"]["document"]["accepted_other"], 1)
                self.assertEqual(stats["client_timing"], {
                    "sample_count": 3,
                    "trigger_to_request": {"p50_ms": 15, "p95_ms": 15},
                    "request_to_first_token": {"p50_ms": 55, "p95_ms": 160},
                    "first_token_to_commit": {"p50_ms": 30, "p95_ms": 45},
                    "trigger_to_commit": {"p50_ms": 100, "p95_ms": 205},
                })

                # Logs check (only_failed=true should return d2 and d3)
                req_logs = urllib.request.Request(
                    f"http://127.0.0.1:{port}/v1/logs?limit=10&only_failed=true",
                    headers={"Authorization": "Bearer tok123"},
                )
                with urllib.request.urlopen(req_logs) as r:
                    logs_data = json.loads(r.read().decode("utf-8"))
                failed_ids = {item["request_id"] for item in logs_data["logs"]}
                self.assertEqual(failed_ids, {d2["request_id"], d3["request_id"]})
                self.assertNotIn("example.exe", state.logger.log_path.read_text(encoding="utf-8"))

                # DELETE /v1/logs clears records
                req_del = urllib.request.Request(
                    f"http://127.0.0.1:{port}/v1/logs",
                    headers={"Authorization": "Bearer tok123"},
                    method="DELETE",
                )
                with urllib.request.urlopen(req_del) as r:
                    self.assertTrue(json.loads(r.read().decode("utf-8"))["ok"])

                req_logs2 = urllib.request.Request(
                    f"http://127.0.0.1:{port}/v1/logs?limit=10",
                    headers={"Authorization": "Bearer tok123"},
                )
                with urllib.request.urlopen(req_logs2) as r:
                    self.assertEqual(json.loads(r.read().decode("utf-8"))["count"], 0)
            finally:
                httpd.shutdown()
                httpd.server_close()
                state.close()

    def test_latency_stats_include_historical_transforms_and_timing_only_feedback(self):
        with tempfile.TemporaryDirectory() as td:
            on_feedback = mock.Mock()
            logger = transform_log.TransformLogger(Path(td), dict, on_feedback=on_feedback)
            self.addCleanup(logger.close)
            now = int(time.time())
            records = [
                {"event": "transform", "ts": now, "request_id": "legacy-0", "first_token_ms": 0, "total_ms": 50},
                {"event": "transform", "ts": now, "request_id": "legacy-1", "first_token_ms": 110, "total_ms": 220},
                {"event": "transform", "ts": now, "request_id": "legacy-2", "first_token_ms": 220, "total_ms": 440},
                {"event": "transform", "ts": now - 8 * 86400, "request_id": "old", "first_token_ms": 999, "total_ms": 999},
            ]
            logger.log_path.parent.mkdir()
            logger.log_path.write_text("".join(json.dumps(record) + "\n" for record in records), encoding="utf-8")
            logger.enqueue_feedback({
                "request_id": "legacy-1",
                "timing": {"request_sent_ms": 0, "first_token_ms": 300, "committed_ms": 400},
            })
            logger.flush()

            stats = logger.get_stats()
            self.assertEqual(stats["total_transforms"], 3)
            self.assertEqual(stats["pending"], 3)
            self.assertEqual(stats["avg_first_token_ms"], 110)
            self.assertEqual(stats["p50_first_token_ms"], 110)
            self.assertEqual(stats["p95_first_token_ms"], 220)
            self.assertEqual(stats["p50_total_ms"], 220)
            self.assertEqual(stats["p95_total_ms"], 440)
            self.assertEqual(stats["by_model"]["unknown"]["total_transforms"], 3)
            self.assertEqual(stats["by_app_category"]["unknown"]["p95_total_ms"], 440)
            self.assertEqual(stats["client_timing"]["sample_count"], 1)
            self.assertEqual(stats["client_timing"]["trigger_to_request"]["p50_ms"], 0)
            on_feedback.assert_not_called()

    def test_transform_isolated_from_log_io_failure(self):
        with tempfile.TemporaryDirectory() as td:
            cfg_path = Path(td) / "config.json"
            # Create a regular file named "logs" so mkdir("logs") raises FileExistsError/OSError
            (Path(td) / "logs").write_text("blocker", encoding="utf-8")
            cfg_path.write_text(json.dumps({
                "host": "127.0.0.1",
                "port": 0,
                "access_token": "",
                "active_profile_id": "p1",
                "profiles": [
                    {"id": "p1", "name": "Mock", "provider": "openai", "base_url": "https://x", "api_key": "k", "model": "m"},
                ],
            }), encoding="utf-8")

            state = srv.ServerState(cfg_path)
            httpd = ThreadingHTTPServer(
                ("127.0.0.1", 0),
                srv.make_handler(state, upstream_streamer=lambda p, s, t: iter(["正常输出"])),
            )
            port = httpd.server_address[1]
            t = threading.Thread(target=httpd.serve_forever, daemon=True)
            t.start()
            try:
                req = urllib.request.Request(
                    f"http://127.0.0.1:{port}/v1/transform",
                    data=json.dumps({"text": "zhengchangshuchu", "action": "convert"}).encode("utf-8"),
                    headers={"Content-Type": "application/json"},
                    method="POST",
                )
                events = []
                with urllib.request.urlopen(req) as r:
                    for raw in r:
                        line = raw.decode("utf-8").strip()
                        if line.startswith("data:"):
                            events.append(json.loads(line[5:].strip()))
                done = [e for e in events if e.get("type") == "done"]
                self.assertEqual(len(done), 1)
                self.assertEqual(done[0]["candidates"], ["正常输出"])
                state.logger.flush()
            finally:
                httpd.shutdown()
                httpd.server_close()
                state.close()

    def test_word_level_diff_extraction_and_anti_poisoning(self):
        # Single-char homophone inside long sentence -> expands to local 3-char word, NOT whole sentence
        diffs = user_memory.extract_word_diffs(
            "今天哈吉米又在摸鱼",
            "今天哈基米又在摸鱼",
            original_input="jintianhajimiyouzaimoyu",
        )
        self.assertEqual(len(diffs), 1)
        wrong, term, py = diffs[0]
        self.assertEqual(wrong, "哈吉米")
        self.assertEqual(term, "哈基米")
        self.assertTrue("haji" in py or "hajimi" in py)

        # Whole long sentence rewrite (> 8 chars) should be rejected (never store whole sentence)
        long_diffs = user_memory.extract_word_diffs(
            "完全不同的一段很长的测试句子用来验证不会整句入库",
            "彻底改写的另一段特别长的说明文字确保拒绝保存",
            original_input="chedigaixie",
        )
        self.assertEqual(long_diffs, [])

    def test_memory_corrupted_file_backups_and_falls_back(self):
        with tempfile.TemporaryDirectory() as td:
            data_dir = Path(td)
            mem_file = data_dir / "user_memory.json"
            mem_file.write_text("{broken json!!!", encoding="utf-8")
            store = user_memory.UserMemoryStore(data_dir, lambda: {})
            self.assertEqual(store.get_all(), {"pinned": [], "learned": []})
            bak = data_dir / "user_memory.json.bak"
            self.assertTrue(bak.exists())
            self.assertEqual(bak.read_text(encoding="utf-8"), "{broken json!!!")

    def test_memory_crud_feedback_learning_promote_and_topk_injection(self):
        with tempfile.TemporaryDirectory() as td:
            cfg_path = Path(td) / "config.json"
            cfg_path.write_text(json.dumps({
                "host": "127.0.0.1",
                "port": 0,
                "access_token": "memtok",
                "memory": {
                    "enabled": True,
                    "min_hits_to_inject": 2,
                    "max_inject_items": 8,
                    "auto_complete_pinyin": True,
                },
                "active_profile_id": "p1",
                "profiles": [
                    {"id": "p1", "name": "Mock", "provider": "openai", "base_url": "https://x", "api_key": "k", "model": "m"},
                ],
            }), encoding="utf-8")

            completed_event = threading.Event()

            def fake_completer(term: str) -> str:
                completed_event.set()
                return "bengbuzhu" if term == "绷不住" else ""

            state = srv.ServerState(cfg_path, pinyin_completer=fake_completer)
            captured_prompts = []

            def fake_streamer(profile, sys_prompt, text):
                captured_prompts.append(sys_prompt)
                yield "今天哈基米又在摸鱼"

            httpd = ThreadingHTTPServer(("127.0.0.1", 0), srv.make_handler(state, upstream_streamer=fake_streamer))
            port = httpd.server_address[1]
            t = threading.Thread(target=httpd.serve_forever, daemon=True)
            t.start()
            auth_h = {"Authorization": "Bearer memtok", "Content-Type": "application/json"}

            try:
                # 1. Auth required on /v1/memory
                with self.assertRaises(urllib.error.HTTPError) as ctx:
                    urllib.request.urlopen(f"http://127.0.0.1:{port}/v1/memory")
                self.assertEqual(ctx.exception.code, 401)

                # 2. Add pinned entry without pinyin -> triggers async pinyin completion
                req_add = urllib.request.Request(
                    f"http://127.0.0.1:{port}/v1/memory",
                    data=json.dumps({"term": "绷不住", "note": "常用口语"}).encode("utf-8"),
                    headers=auth_h,
                    method="POST",
                )
                with urllib.request.urlopen(req_add) as r:
                    self.assertEqual(r.status, 201)
                    added = json.loads(r.read().decode("utf-8"))["item"]
                self.assertTrue(completed_event.wait(timeout=2.0))
                # Wait briefly for lock save
                for _ in range(20):
                    all_mem = state.memory.get_all()
                    if all_mem["pinned"] and all_mem["pinned"][0].get("pinyin") == "bengbuzhu":
                        break
                    threading.Event().wait(0.02)
                self.assertEqual(state.memory.get_all()["pinned"][0]["pinyin"], "bengbuzhu")

                # 3. Unrelated input -> +0 token zero injection
                req_t0 = urllib.request.Request(
                    f"http://127.0.0.1:{port}/v1/transform",
                    data=json.dumps({"text": "nihaoshijie", "action": "convert"}).encode("utf-8"),
                    headers=auth_h,
                    method="POST",
                )
                with urllib.request.urlopen(req_t0) as r:
                    r.read()
                self.assertNotIn("用户个人词库", captured_prompts[-1])

                # 4. Feedback accepted_other learns "哈基米" (hits=1 < min_hits=2 -> not injected yet)
                for idx in (1, 1, 2):
                    req_fb = urllib.request.Request(
                        f"http://127.0.0.1:{port}/v1/feedback",
                        data=json.dumps({
                            "request_id": f"tf_test_{idx}",
                            "outcome": "accepted_other",
                            "selected_index": 1,
                            "original": "jintianhajimiyouzaimoyu",
                            "rejected": "今天哈吉米又在摸鱼",
                            "accepted": "今天哈基米又在摸鱼",
                        }).encode("utf-8"),
                        headers=auth_h,
                        method="POST",
                    )
                    with urllib.request.urlopen(req_fb) as r:
                        self.assertTrue(json.loads(r.read().decode("utf-8"))["ok"])
                state.logger.flush()

                req_get = urllib.request.Request(f"http://127.0.0.1:{port}/v1/memory", headers={"Authorization": "Bearer memtok"})
                with urllib.request.urlopen(req_get) as r:
                    mem_data = json.loads(r.read().decode("utf-8"))
                self.assertEqual(len(mem_data["learned"]), 1)
                learned_item = mem_data["learned"][0]
                self.assertEqual(learned_item["term"], "哈基米")
                self.assertEqual(learned_item["wrong"], "哈吉米")
                self.assertEqual(learned_item["hits"], 2)

                # 5. Matching input injects learned term + logs injected_memory
                req_t1 = urllib.request.Request(
                    f"http://127.0.0.1:{port}/v1/transform",
                    data=json.dumps({"text": "jintianhajimi", "action": "convert"}).encode("utf-8"),
                    headers=auth_h,
                    method="POST",
                )
                with urllib.request.urlopen(req_t1) as r:
                    r.read()
                self.assertIn("用户个人词库", captured_prompts[-1])
                self.assertIn("哈基米", captured_prompts[-1])
                state.logger.flush()
                logs = state.logger.get_logs(limit=5)
                self.assertEqual(logs[0]["injected_memory"], ["哈基米"])

                # 6. Initials (声母简拼) matching: "bbz" matches pinned "绷不住" (bengbuzhu)
                matched_abbr = state.memory.match_top_k("zhende bbz le")
                self.assertTrue(any(m["term"] == "绷不住" for m in matched_abbr))

                # 7. Promote learned -> pinned
                req_prom = urllib.request.Request(
                    f"http://127.0.0.1:{port}/v1/memory",
                    data=json.dumps({"promote_id": learned_item["id"]}).encode("utf-8"),
                    headers=auth_h,
                    method="POST",
                )
                with urllib.request.urlopen(req_prom) as r:
                    promoted = json.loads(r.read().decode("utf-8"))["item"]
                self.assertEqual(promoted["term"], "哈基米")
                self.assertEqual(len(state.memory.get_all()["learned"]), 0)

                # 8. Delete pinned entry
                req_del = urllib.request.Request(
                    f"http://127.0.0.1:{port}/v1/memory/{added['id']}",
                    headers={"Authorization": "Bearer memtok"},
                    method="DELETE",
                )
                with urllib.request.urlopen(req_del) as r:
                    self.assertTrue(json.loads(r.read().decode("utf-8"))["ok"])
            finally:
                httpd.shutdown()
                httpd.server_close()
                state.close()

    def test_update_manager_semver_and_all_platforms(self):
        import update_manager

        self.assertEqual(update_manager.compare_versions("0.4.0", "0.3.9"), 1)
        self.assertEqual(update_manager.compare_versions("v0.4.0", "0.4.0"), 0)
        self.assertEqual(update_manager.compare_versions("0.4.0-beta.1", "0.4.0"), -1)

        fake_release = {
            "tag_name": "v0.5.0",
            "html_url": "https://github.com/QAQ-SUN-SUN/TypeFlow/releases/tag/v0.5.0",
            "body": "Release notes for v0.5.0",
            "published_at": "2026-12-09T10:00:00Z",
            "prerelease": False,
            "tarball_url": "https://api.github.com/repos/QAQ-SUN-SUN/TypeFlow/tarball/v0.5.0",
            "assets": [
                {"name": "TypeFlow.exe", "browser_download_url": "https://example.com/TypeFlow.exe", "size": 1000},
                {"name": "TypeFlow-Windows-TSF-x64.zip", "browser_download_url": "https://example.com/TypeFlow-Windows-TSF-x64.zip", "size": 500},
                {"name": "TypeFlow-macOS-universal.dmg", "browser_download_url": "https://example.com/TypeFlow-macOS-universal.dmg", "size": 2000},
                {"name": "TypeFlow-iOS-unsigned.ipa", "browser_download_url": "https://example.com/TypeFlow-iOS-unsigned.ipa", "size": 3000},
                {"name": "update-manifest.json", "browser_download_url": "https://example.com/update-manifest.json", "size": 200},
            ],
        }
        fake_manifest = {
            "latest_version": "0.5.0",
            "min_supported_version": "0.2.0",
            "mandatory": False,
            "platforms": {
                "windows": {
                    "assets": {
                        "app_exe": {"sha256": "aaa111"},
                        "tsf_package": {"sha256": "bbb222", "tsf_dll_sha256": "ccc333",
                                        "tsf_x86_dll_sha256": "ddd444"},
                    }
                },
                "macos": {"sparkle_appcast_url": "https://example.com/appcast.xml"},
                "ios": {"altstore_source_url": "https://example.com/altstore.json"},
            },
        }

        calls = []

        def fake_fetcher(url, headers, timeout):
            calls.append(url)
            if url.endswith("update-manifest.json"):
                return fake_manifest
            return [fake_release]

        mgr = update_manager.UpdateManager(config={}, http_get_json=fake_fetcher)

        win = mgr.check_update("windows", current_version="0.3.0", arch="x64")
        self.assertTrue(win["has_update"])
        self.assertFalse(win["mandatory"])
        self.assertEqual(win["download_url"], "https://example.com/TypeFlow.exe")
        self.assertEqual(win["sha256"], "aaa111")
        self.assertEqual(win["assets"]["tsf_package"]["tsf_dll_sha256"], "ccc333")
        self.assertEqual(win["assets"]["tsf_package"]["tsf_x86_dll_sha256"], "ddd444")

        # Below min_supported_version => mandatory=True
        win_old = mgr.check_update("windows", current_version="0.1.0", arch="x64")
        self.assertTrue(win_old["mandatory"])

        # macOS & iOS reserved interfaces
        mac = mgr.check_update("macos", current_version="0.4.0", arch="arm64")
        self.assertEqual(mac["install_strategy"], "macos-dmg-or-sparkle")
        self.assertEqual(mac["download_url"], "https://example.com/TypeFlow-macOS-universal.dmg")
        self.assertEqual(mac["sparkle_appcast_url"], "https://example.com/appcast.xml")

        ios = mgr.check_update("ios", current_version="0.5.0", arch="arm64")
        self.assertFalse(ios["has_update"])
        self.assertEqual(ios["install_strategy"], "ios-sideload-ipa")
        self.assertEqual(ios["download_url"], "https://example.com/TypeFlow-iOS-unsigned.ipa")
        self.assertEqual(ios["altstore_source_url"], "https://example.com/altstore.json")

        # Cache should avoid duplicate GitHub fetches
        self.assertEqual(len(calls), 2)

        with self.assertRaises(ValueError):
            mgr.check_update("android", current_version="0.1.0")

    def test_updates_http_endpoints_auth_and_routing(self):
        import update_manager

        with tempfile.TemporaryDirectory() as td:
            cfg_path = Path(td) / "config.json"
            cfg_path.write_text(json.dumps({
                "access_token": "updtok",
                "active_profile_id": "p1",
                "profiles": [{"id": "p1", "name": "P1", "provider": "openai", "base_url": "http://127.0.0.1:9", "api_key": "k", "model": "m"}],
            }), encoding="utf-8")

            state = srv.ServerState(cfg_path)
            fake_release = {
                "tag_name": "v0.6.0",
                "html_url": "https://github.com/QAQ-SUN-SUN/TypeFlow/releases/tag/v0.6.0",
                "body": "v0.6.0",
                "published_at": "2026-12-09T12:00:00Z",
                "prerelease": False,
                "tarball_url": "https://example.com/v0.6.0.tar.gz",
                "assets": [
                    {
                        "id": 987654,
                        "name": "TypeFlow.exe",
                        "url": "https://api.github.com/repos/QAQ-SUN-SUN/TypeFlow/releases/assets/987654",
                        "browser_download_url": "https://example.com/TypeFlow.exe",
                        "size": 1234,
                    },
                ],
            }
            state.updater = update_manager.UpdateManager(
                config={"updates": {"github_token": "ghp_test_token"}},
                http_get_json=lambda url, h, t: [fake_release],
            )
            for platform in ("macos", "ios"):
                missing = state.updater.check_update(platform, current_version="0.0.1")
                self.assertFalse(missing["has_update"])
                self.assertFalse(missing["mandatory"])
                self.assertFalse(missing["download_url"])
            import io
            state.updater.open_asset_download = lambda aid: (io.BytesIO(b"binary-exe-payload"), 18, "application/octet-stream")

            handler_cls = srv.make_handler(state, upstream_streamer=lambda p, s, u: iter(["ok"]))
            httpd = ThreadingHTTPServer(("127.0.0.1", 0), handler_cls)
            port = httpd.server_address[1]
            t = threading.Thread(target=httpd.serve_forever, daemon=True)
            t.start()
            try:
                # 1. Unauthorized check returns 401
                with self.assertRaises(urllib.error.HTTPError) as ctx:
                    urllib.request.urlopen(f"http://127.0.0.1:{port}/v1/updates/check?platform=windows&current_version=0.2.0")
                self.assertEqual(ctx.exception.code, 401)

                # 2. Authorized check returns 200 and rewrites private asset URL to host proxy
                req = urllib.request.Request(
                    f"http://127.0.0.1:{port}/v1/updates/check?platform=windows&current_version=0.2.0",
                    headers={"Authorization": "Bearer updtok"},
                )
                with urllib.request.urlopen(req) as r:
                    data = json.loads(r.read().decode("utf-8"))
                self.assertTrue(data["has_update"])
                self.assertEqual(data["latest_version"], "0.6.0")
                self.assertTrue(data["download_url"].endswith("/v1/updates/download/987654"))

                # 2b. Proxy download endpoint streams asset with host auth
                req_dl = urllib.request.Request(
                    data["download_url"],
                    headers={"Authorization": "Bearer updtok"},
                )
                with urllib.request.urlopen(req_dl) as r:
                    self.assertEqual(r.read(), b"binary-exe-payload")

                # 3. Manifest endpoint returns all 4 platforms
                req_m = urllib.request.Request(
                    f"http://127.0.0.1:{port}/v1/updates/manifest",
                    headers={"Authorization": "Bearer updtok"},
                )
                with urllib.request.urlopen(req_m) as r:
                    manifest = json.loads(r.read().decode("utf-8"))
                for plat in ("windows", "macos", "ios", "server"):
                    self.assertIn(plat, manifest["platforms"])

                # 4. Unsupported platform returns 400
                req_bad = urllib.request.Request(
                    f"http://127.0.0.1:{port}/v1/updates/check?platform=unknown",
                    headers={"Authorization": "Bearer updtok"},
                )
                with self.assertRaises(urllib.error.HTTPError) as ctx2:
                    urllib.request.urlopen(req_bad)
                self.assertEqual(ctx2.exception.code, 400)

                # 5. Remote server self-update trigger (202 + throttle + 403 when disabled)
                triggered_cmds = []
                state.updater._update_runner = lambda cmd: triggered_cmds.append(cmd)
                req_trig = urllib.request.Request(
                    f"http://127.0.0.1:{port}/v1/updates/trigger-server-update",
                    data=json.dumps({"reason": "github-actions-push"}).encode("utf-8"),
                    headers={"Authorization": "Bearer updtok", "Content-Type": "application/json"},
                    method="POST",
                )
                with urllib.request.urlopen(req_trig) as r:
                    self.assertEqual(r.status, 202)
                    t1 = json.loads(r.read().decode("utf-8"))
                self.assertTrue(t1["triggered"])
                self.assertEqual(len(triggered_cmds), 1)
                self.assertEqual(triggered_cmds[0][-1], "typeflow-auto-update.service")

                # Immediate second call is throttled
                with urllib.request.urlopen(req_trig) as r:
                    t2 = json.loads(r.read().decode("utf-8"))
                self.assertTrue(t2["throttled"])
                self.assertEqual(len(triggered_cmds), 1)

                # Disabled remote trigger returns 403
                state.updater.update_config({"updates": {"allow_remote_trigger": False}})
                with self.assertRaises(urllib.error.HTTPError) as ctx3:
                    urllib.request.urlopen(req_trig)
                self.assertEqual(ctx3.exception.code, 403)
            finally:
                httpd.shutdown()
                httpd.server_close()
                state.close()

    def test_lexicon_sync_incremental_tombstones_and_rime_export(self) -> None:
        self.assertEqual(lexicon_sync.format_rime_pinyin("hajimi", "哈基米"), "ha ji mi")
        self.assertEqual(lexicon_sync.format_rime_pinyin("ha ji mi", "哈基米"), "ha ji mi")
        self.assertEqual(lexicon_sync.format_rime_pinyin("", "TypeFlow"), "typeflow")

        with tempfile.TemporaryDirectory() as tmp:
            cfg_path = Path(tmp) / "config.json"
            cfg_path.write_text(
                json.dumps({
                    "access_token": "lextok",
                    "active_profile_id": "mock",
                    "profiles": [{"id": "mock", "provider": "openai", "base_url": "http://127.0.0.1:9999/v1", "model": "m"}],
                }),
                encoding="utf-8",
            )
            state = srv.ServerState(cfg_path, pinyin_completer=lambda t: "")
            httpd = ThreadingHTTPServer(("127.0.0.1", 0), srv.make_handler(state))
            port = httpd.server_address[1]
            t = threading.Thread(target=httpd.serve_forever, daemon=True)
            t.start()
            auth = {"Authorization": "Bearer lextok", "Content-Type": "application/json"}
            try:
                # 1. Device A pushes 2 terms
                push_req = urllib.request.Request(
                    f"http://127.0.0.1:{port}/v1/lexicon/sync",
                    data=json.dumps({
                        "device_id": "win-desktop",
                        "base_version": 0,
                        "upserts": [
                            {"term": "哈基米", "pinyin": "hajimi", "weight": 300, "source": "user_commit"},
                            {"term": "TypeFlow", "pinyin": "typeflow", "weight": 500, "source": "pinned"},
                        ],
                    }).encode("utf-8"),
                    headers=auth,
                    method="POST",
                )
                with urllib.request.urlopen(push_req) as r:
                    p1 = json.loads(r.read().decode("utf-8"))
                self.assertTrue(p1["ok"])
                self.assertEqual(p1["applied_upserts"], 2)
                v1 = p1["version"]
                self.assertGreaterEqual(v1, 2)

                # 2. Device B pulls full snapshot
                pull_full = urllib.request.Request(
                    f"http://127.0.0.1:{port}/v1/lexicon/sync?since=0",
                    headers={"Authorization": "Bearer lextok"},
                )
                with urllib.request.urlopen(pull_full) as r:
                    snap = json.loads(r.read().decode("utf-8"))
                self.assertTrue(snap["full_sync"])
                self.assertEqual(snap["version"], v1)
                terms = {e["term"]: e for e in snap["entries"]}
                self.assertEqual(terms["哈基米"]["pinyin"], "ha ji mi")
                self.assertEqual(terms["TypeFlow"]["pinyin"], "typeflow")
                hajimi_id = terms["哈基米"]["id"]

                # 3. Export Rime dictionary format
                rime_req = urllib.request.Request(
                    f"http://127.0.0.1:{port}/v1/lexicon/sync?format=rime",
                    headers={"Authorization": "Bearer lextok"},
                )
                with urllib.request.urlopen(rime_req) as r:
                    self.assertEqual(r.headers.get("X-TypeFlow-Lexicon-Version"), str(v1))
                    yaml_body = r.read().decode("utf-8")
                self.assertIn("name: typeflow_user", yaml_body)
                self.assertIn("哈基米\tha ji mi\t300", yaml_body)
                self.assertIn("TypeFlow\ttypeflow\t500", yaml_body)

                # 4. Delete entry via settings endpoint -> tombstone propagates on incremental pull
                del_req = urllib.request.Request(
                    f"http://127.0.0.1:{port}/v1/lexicon/entries/{hajimi_id}",
                    headers={"Authorization": "Bearer lextok"},
                    method="DELETE",
                )
                with urllib.request.urlopen(del_req) as r:
                    del_res = json.loads(r.read().decode("utf-8"))
                self.assertTrue(del_res["ok"])

                pull_inc = urllib.request.Request(
                    f"http://127.0.0.1:{port}/v1/lexicon/sync?since={v1}",
                    headers={"Authorization": "Bearer lextok"},
                )
                with urllib.request.urlopen(pull_inc) as r:
                    delta = json.loads(r.read().decode("utf-8"))
                self.assertFalse(delta["full_sync"])
                self.assertIn(hajimi_id, delta["deleted_ids"])
                self.assertIn("哈基米", delta["deleted_terms"])

                # 5. Stale offline device upsert older than tombstone must not resurrect deleted term
                stale_req = urllib.request.Request(
                    f"http://127.0.0.1:{port}/v1/lexicon/sync",
                    data=json.dumps({
                        "device_id": "offline-iphone",
                        "base_version": v1,
                        "upserts": [
                            {"term": "哈基米", "pinyin": "hajimi", "weight": 300, "updated_at": 1},
                        ],
                    }).encode("utf-8"),
                    headers=auth,
                    method="POST",
                )
                with urllib.request.urlopen(stale_req) as r:
                    stale_res = json.loads(r.read().decode("utf-8"))
                self.assertEqual(stale_res["applied_upserts"], 0)
                self.assertIn("哈基米", stale_res["changes_since_base"]["deleted_terms"])
            finally:
                httpd.shutdown()
                httpd.server_close()
                state.close()

    def test_auto_learning_promotes_to_synced_lexicon_and_deletable(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            cfg_path = Path(tmp) / "config.json"
            cfg_path.write_text(
                json.dumps({
                    "access_token": "",
                    "memory": {"enabled": True, "auto_sync_enabled": True, "auto_sync_min_hits": 2},
                    "active_profile_id": "mock",
                    "profiles": [{"id": "mock", "provider": "openai", "base_url": "http://127.0.0.1:9999/v1", "model": "m"}],
                }),
                encoding="utf-8",
            )
            state = srv.ServerState(cfg_path, pinyin_completer=lambda t: "")
            try:
                fb = {
                    "outcome": "accepted_other",
                    "original": "hajimi",
                    "rejected": "哈吉米",
                    "accepted": "哈基米",
                    "ts": 1700000001,
                }
                # First hit: learned in user_memory, not yet auto-synced (min_hits=2)
                state.memory.learn_from_feedback(fb)
                self.assertEqual(state.lexicon.list_entries()["count"], 0)

                # Second hit: auto-promoted into cross-device synced lexicon
                state.memory.learn_from_feedback({**fb, "ts": 1700000002})
                listed = state.lexicon.list_entries()
                self.assertEqual(listed["count"], 1)
                entry = listed["entries"][0]
                self.assertEqual(entry["term"], "哈基米")
                self.assertEqual(entry["pinyin"], "ha ji mi")
                self.assertEqual(entry["source"], "ai_learned")

                # Can be deleted cleanly
                deleted = state.lexicon.delete_entry(entry["id"])
                self.assertIsNotNone(deleted)
                self.assertEqual(state.lexicon.list_entries()["count"], 0)
            finally:
                state.close()

    def test_memory_to_lexicon_bridge_http_and_rime_export(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            cfg_path = Path(tmp) / "config.json"
            cfg_path.write_text(
                json.dumps({
                    "access_token": "bridgetok",
                    "memory": {
                        "enabled": True,
                        "auto_complete_pinyin": True,
                        "auto_sync_enabled": True,
                        "auto_sync_min_hits": 2,
                    },
                    "active_profile_id": "mock",
                    "profiles": [{"id": "mock", "provider": "openai", "base_url": "http://127.0.0.1:9999/v1", "model": "m"}],
                }),
                encoding="utf-8",
            )
            completed_events = {
                "绷不住": threading.Event(),
                "星彩": threading.Event(),
            }

            def fake_completer(term: str) -> str:
                mapping = {
                    "绷不住": "bengbuzhu",
                    "星彩": "xingcai",
                }
                if term in completed_events:
                    completed_events[term].set()
                return mapping.get(term, "")

            state = srv.ServerState(cfg_path, pinyin_completer=fake_completer)
            httpd = ThreadingHTTPServer(("127.0.0.1", 0), srv.make_handler(state))
            port = httpd.server_address[1]
            t = threading.Thread(target=httpd.serve_forever, daemon=True)
            t.start()
            auth_json = {"Authorization": "Bearer bridgetok", "Content-Type": "application/json"}
            auth_only = {"Authorization": "Bearer bridgetok"}

            def get_rime_dict() -> str:
                req = urllib.request.Request(
                    f"http://127.0.0.1:{port}/v1/lexicon/sync?format=rime",
                    headers=auth_only,
                )
                with urllib.request.urlopen(req) as r:
                    return r.read().decode("utf-8")

            try:
                # 1. POST /v1/memory (pinned with explicit pinyin) -> synced to lexicon + Rime export
                req_pin1 = urllib.request.Request(
                    f"http://127.0.0.1:{port}/v1/memory",
                    data=json.dumps({"term": "哈基米", "pinyin": "hajimi", "note": "常用词"}).encode("utf-8"),
                    headers=auth_json,
                    method="POST",
                )
                with urllib.request.urlopen(req_pin1) as r:
                    self.assertEqual(r.status, 201)
                rime_1 = get_rime_dict()
                self.assertIn("哈基米\tha ji mi\t500", rime_1)

                # 2. POST /v1/memory (pinned without pinyin) -> async completion updates lexicon + Rime export
                req_pin2 = urllib.request.Request(
                    f"http://127.0.0.1:{port}/v1/memory",
                    data=json.dumps({"term": "绷不住", "note": "无拼音自动补全"}).encode("utf-8"),
                    headers=auth_json,
                    method="POST",
                )
                with urllib.request.urlopen(req_pin2) as r:
                    self.assertEqual(r.status, 201)
                self.assertTrue(completed_events["绷不住"].wait(timeout=2.0))
                for _ in range(30):
                    if "绷不住\tbeng bu zhu\t500" in get_rime_dict():
                        break
                    threading.Event().wait(0.02)
                self.assertIn("绷不住\tbeng bu zhu\t500", get_rime_dict())

                # 3. POST /v1/feedback (accepted_other) -> hits=1 not synced yet, hits=2 auto-synced to lexicon
                fb_payload = {
                    "request_id": "tf_bridge_1",
                    "outcome": "accepted_other",
                    "selected_index": 1,
                    "original": "lanmeiwei",
                    "rejected": "蓝莓味",
                    "accepted": "蓝梅味",
                }
                for idx in range(2):
                    req_fb = urllib.request.Request(
                        f"http://127.0.0.1:{port}/v1/feedback",
                        data=json.dumps({**fb_payload, "request_id": f"tf_bridge_{idx}"}).encode("utf-8"),
                        headers=auth_json,
                        method="POST",
                    )
                    with urllib.request.urlopen(req_fb) as r:
                        self.assertTrue(json.loads(r.read().decode("utf-8"))["ok"])
                    state.logger.flush()
                    if idx == 0:
                        self.assertNotIn("蓝梅味", get_rime_dict())

                entries = {e["term"]: e for e in state.lexicon.list_entries()["entries"]}
                self.assertIn("蓝梅味", entries)
                self.assertEqual(entries["蓝梅味"]["source"], "ai_learned")
                self.assertIn("蓝梅味\tlan mei wei\t200", get_rime_dict())

                # 4. Promote learned -> pinned (also triggers async pinyin completion if learned had no pinyin)
                state.memory.learn_from_feedback({
                    "outcome": "accepted_other",
                    "original": "",
                    "rejected": "大肥猫",
                    "accepted": "星彩猫",
                    "ts": 1700000010,
                })
                learned_list = state.memory.get_all()["learned"]
                target_learned = [x for x in learned_list if x["term"] == "星彩"][0]
                req_prom = urllib.request.Request(
                    f"http://127.0.0.1:{port}/v1/memory",
                    data=json.dumps({"promote_id": target_learned["id"]}).encode("utf-8"),
                    headers=auth_json,
                    method="POST",
                )
                with urllib.request.urlopen(req_prom) as r:
                    self.assertEqual(r.status, 200)
                self.assertTrue(completed_events["星彩"].wait(timeout=2.0))
                for _ in range(30):
                    if "星彩\txing cai\t500" in get_rime_dict():
                        break
                    threading.Event().wait(0.02)
                self.assertIn("星彩\txing cai\t500", get_rime_dict())
                entries2 = {e["term"]: e for e in state.lexicon.list_entries()["entries"]}
                self.assertEqual(entries2["星彩"]["source"], "pinned")
            finally:
                httpd.shutdown()
                httpd.server_close()
                state.close()

    def test_upstream_keepalive_pool_reuses_connection_and_retries_stale(self) -> None:
        from http.server import HTTPServer

        request_count = {"n": 0}
        close_after_second = {"enabled": False}

        class KeepAliveSSEHandler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, format, *args):
                pass

            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0") or "0")
                if length > 0:
                    self.rfile.read(length)
                request_count["n"] += 1
                payload = (
                    f'data: {{"choices":[{{"delta":{{"content":"ok-{request_count["n"]}"}}}}]}}\n\n'
                    "data: [DONE]\n\n"
                ).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream; charset=utf-8")
                self.send_header("Content-Length", str(len(payload)))
                self.send_header("Connection", "keep-alive")
                self.end_headers()
                self.wfile.write(payload)
                self.wfile.flush()
                if close_after_second["enabled"] and request_count["n"] == 2:
                    self.close_connection = True

        upstream_srv = HTTPServer(("127.0.0.1", 0), KeepAliveSSEHandler)
        uport = upstream_srv.server_address[1]
        t = threading.Thread(target=upstream_srv.serve_forever, daemon=True)
        t.start()

        pool = srv.UpstreamConnectionPool(max_per_host=2, idle_ttl=30.0)
        profile = {
            "id": "local-ka",
            "provider": "openai",
            "base_url": f"http://127.0.0.1:{uport}/v1",
            "model": "test-model",
            "proxy": "direct",
        }
        try:
            req1 = srv.build_upstream_request(profile, "sys", "hi")
            out1 = "".join(srv._stream_upstream_via_pool(req1, "openai", 5, pool=pool))
            self.assertEqual(out1, "ok-1")
            self.assertEqual(pool.created_count, 1)
            self.assertEqual(pool.reused_count, 0)

            close_after_second["enabled"] = True
            req2 = srv.build_upstream_request(profile, "sys", "hi2")
            out2 = "".join(srv._stream_upstream_via_pool(req2, "openai", 5, pool=pool))
            self.assertEqual(out2, "ok-2")
            self.assertEqual(pool.created_count, 1)
            self.assertEqual(pool.reused_count, 1)

            time.sleep(0.05)

            req3 = srv.build_upstream_request(profile, "sys", "hi3")
            out3 = "".join(srv._stream_upstream_via_pool(req3, "openai", 5, pool=pool))
            self.assertEqual(out3, "ok-3")
            self.assertEqual(pool.retry_count, 1)
        finally:
            pool.close_all()
            upstream_srv.shutdown()
            upstream_srv.server_close()


class TestPrivacyRedactorAndLearning(unittest.TestCase):
    def test_event_receipts_survive_restarts_concurrency_and_failed_save(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            store = learning_engine.ContinuousLearningStore(Path(tmpdir))
            event_id = str(uuid.uuid4()).upper()
            event = dict(type="commit", event_id=event_id, code="da", text="打", rank=2,
                         prev_text="准备", app_category="private-app.exe")
            with mock.patch("transform_log.atomic_write_text", side_effect=OSError):
                with self.assertRaises(OSError):
                    store.ingest_events([event])
            with ThreadPoolExecutor(max_workers=4) as pool:
                results = list(pool.map(lambda _: store.ingest_events([event, event], "pc"), range(6)))
            self.assertEqual(sum(res["accepted"] for res in results), 1)
            self.assertTrue(all(res["acked_ids"] == [event_id] for res in results))
            self.assertEqual(len({res["bundle_version"] for res in results}), 1)
            self.assertNotIn("private-app", store.file_path.read_text(encoding="utf-8"))

            second = dict(event, event_id=str(uuid.uuid4()))
            store = learning_engine.ContinuousLearningStore(Path(tmpdir))
            result = store.ingest_events([dict(event, event_id=event_id.lower()), second], "mac")
            self.assertEqual(result["accepted"], 1)
            self.assertEqual(result["acked_ids"], [event_id.lower(), second["event_id"]])
            store = learning_engine.ContinuousLearningStore(Path(tmpdir))
            replay = store.ingest_events([event, second])
            self.assertEqual(replay["acked_ids"], [event_id, second["event_id"]])
            self.assertEqual(replay["accepted"], 0)
            self.assertEqual(replay["bundle_version"], result["bundle_version"])
            overview = store.overview()
            self.assertEqual({d["id"] for d in overview["devices"]}, {"pc", "mac"})
            self.assertEqual({row["kind"]: row["count"] for row in overview["items"]}, {"word": 2, "context": 2})
            self.assertEqual(next(row for row in overview["items"] if row["kind"] == "context")["previous"], "准备")

    def test_ack_excludes_sensitive_invalid_and_explicit_ai_first(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            store = learning_engine.ContinuousLearningStore(Path(tmpdir))
            ai = dict(type="ai_fix", raw_code="hajimi", accepted="哈基米", event_id=str(uuid.uuid4()))
            events = [
                dict(ai, event_id="bad"), dict(ai, event_id=None), dict(ai, outcome="accepted_first"),
                dict(ai, outcome="cancelled"), dict(ai, accepted="13800138000"),
                dict(ai, type="commit"), dict(ai, type="future_event"),
                dict(ai, type="trim_commit", original_text="词语", original_code="ci yu", kept_text="语"),
            ]
            result = store.ingest_events(events, "ignored")
            self.assertEqual(result["acked_ids"], [])
            self.assertEqual(result["dropped_sensitive"], 1)
            self.assertEqual(result["dropped_invalid"], len(events) - 1)
            self.assertFalse(store.file_path.exists())
            result = store.ingest_events([dict(ai, outcome="accepted_other"), ai,
                                          {"type": "ai_fix", "raw_code": "hajimi", "accepted": "哈基米"}])
            self.assertEqual(result["acked_ids"], [ai["event_id"]])
            self.assertEqual(result["accepted"], 2)
            item, = store.overview()["items"]
            self.assertEqual((item["kind"], item["code"], item["count"]), ("typo", "hajimi", 3))

    def test_bundle_revision_tracks_legacy_learning_lexicon_and_feedback(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            root = Path(tmpdir)
            config = root / "config.json"
            config.write_text("{}", encoding="utf-8")
            (root / "learning_state.json").write_text('{"version": 51}', encoding="utf-8")
            state = srv.ServerState(config)
            try:
                upgraded = state.learning.export_bundle(since=51)
                self.assertGreater(upgraded["version"], 51)
                self.assertTrue(state.learning.export_bundle(upgraded["version"])["not_modified"])
                state.lexicon.upsert_entry("同步", "tongbu")
                lex = state.learning.export_bundle(upgraded["version"])
                self.assertGreater(lex["version"], upgraded["version"])
                self.assertIn("同步\ttong bu", lex["rime_user_dict_yaml"])
                self.assertIn(f'version: "v{lex["version"]}"', lex["rime_user_dict_yaml"])
                self.assertEqual(state.learning.ingest_events([])["bundle_version"], lex["version"])
                state.lexicon.delete_entry("同步")
                deleted = state.learning.export_bundle(lex["version"])
                self.assertGreater(deleted["version"], lex["version"])
                self.assertNotIn("同步", deleted["rime_user_dict_yaml"])
                fb = dict(outcome="accepted_other", original="hajimi", rejected="哈吉米", accepted="哈基米")
                for key in ("first", "first", "second"):
                    state.memory.learn_from_feedback(dict(fb, request_id=key))
                synced = state.learning.export_bundle(deleted["version"])
                self.assertGreater(synced["version"], deleted["version"])
                self.assertIn("哈基米\tha ji mi", synced["rime_user_dict_yaml"])
                self.assertNotIn("feedback_receipts", state.memory.get_all())
            finally:
                state.close()
            state = srv.ServerState(config)
            try:
                for key in ("first", "second"):
                    self.assertEqual(state.memory.learn_from_feedback(dict(fb, request_id=key)), [])
                self.assertEqual(state.memory.get_all()["learned"][0]["hits"], 2)
                self.assertTrue(state.learning.export_bundle(synced["version"])["not_modified"])
            finally:
                state.close()

    def test_whole_word_ignores_ai_and_preserves_pins_until_unblock_or_expiry(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            config = Path(tmpdir) / "config.json"
            config.write_text("{}", encoding="utf-8")
            state = srv.ServerState(config)
            try:
                state.memory.add_pinned("哈基米", "hajimi")
                state.memory.add_pinned("米饭", "mifan")
                fb = dict(outcome="accepted_other", original="hajimi", rejected="哈吉米", accepted="哈基米")
                state.memory.learn_from_feedback(fb)
                state.learning.ingest_events([dict(type="explicit", op="pin", code="hajimi", text="哈基米")])
                before = state.memory.get_all()
                deletion = dict(type="delete_entry", text="哈基米", event_id=str(uuid.uuid4()))
                result = state.learning.ingest_events([deletion])
                bundle = state.learning.export_bundle()
                self.assertEqual(bundle["version"], result["bundle_version"])
                self.assertNotIn("哈基米", bundle["rime_user_dict_yaml"])
                self.assertNotIn("hajimi", bundle["unigram_boost"])
                self.assertEqual(state.memory.match_top_k("hajimi"), [])
                self.assertEqual(state.memory.match_top_k("hajimifan", k=1)[0]["term"], "米饭")
                state.memory.learn_from_feedback(dict(fb, request_id="while-blocked"))
                self.assertEqual(state.memory.get_all(), before)
                block, = state.learning.overview()["items"]
                self.assertEqual(block["kind"], "blocked")
                self.assertEqual(block["expires_at"] - block["last_ts"], 90 * 86400)
                self.assertTrue(state.learning.unblock_item("", "哈基米"))
                self.assertFalse(state.learning.unblock_item("", "哈基米"))
                replay = state.learning.ingest_events([deletion])
                self.assertEqual(replay["acked_ids"], [deletion["event_id"]])
                restored = state.learning.export_bundle(bundle["version"])
                self.assertEqual(restored["deleted_ids"], [])
                self.assertIn("hajimi", restored["unigram_boost"])
                self.assertIn("哈基米", state.lexicon.export_rime_dict()[1])
                self.assertEqual(state.memory.match_top_k("hajimi")[0]["_source"], "pinned")
                state.learning.block_item("hajimi", "哈基米")
                state.learning.block_item("", "哈基米")
                state.learning.unblock_item("", "哈基米")
                self.assertNotIn("哈基米", state.lexicon.export_rime_dict()[1])
                with mock.patch("learning_engine.time.time", return_value=time.time() + 91 * 86400):
                    self.assertEqual(state.learning.export_bundle()["deleted_ids"], [])
                    self.assertIn("哈基米", state.lexicon.export_rime_dict()[1])
                state.learning.block_item("", "新词")
                pinned = state.memory.add_pinned("新词", "xinci")
                self.assertNotIn("新词", state.lexicon.export_rime_dict()[1])
                state.learning.unblock_item("", "新词")
                self.assertIn("新词\txin ci", state.lexicon.export_rime_dict()[1])
                state.learning.block_item("", "新词")
                state.memory.delete_entry(pinned["id"])
                state.lexicon.delete_entry("新词", device_id="host-memory")
                state.learning.unblock_item("", "新词")
                self.assertNotIn("新词", state.lexicon.export_rime_dict()[1])
            finally:
                state.close()

    def test_privacy_redactor_blocks_sensitive_and_allows_normal(self):
        import privacy_redactor

        sensitive_cases = [
            ("482910", "", "otp"),
            ("A9F2K8", "您的验证码是", "otp"),
            ("6222021001112223338", "", "bank_card"),
            ("11010519491231002X", "", "cn_id_card"),
            ("13800138000", "", "phone"),
            ("user@example.com", "", "email"),
            ("sk-1234567890abcdefghijklmnop", "", "api_key"),
            ("AQ.Ab8RN6LDfe2O4kI3tddvsdWeboQB8Bjq", "", "api_key"),
            ("tf_ad02b1f0daa1d682de16e12dba798728", "", "api_key"),
            ("Tr0ub4dor&3!xYz", "", "secret"),
            ("北京市朝阳区望京街道12号楼3单元501室", "", "address"),
        ]
        for text, ctx, expected_cat in sensitive_cases:
            flagged, cat = privacy_redactor.is_sensitive(text, context_hint=ctx)
            self.assertTrue(flagged, f"Expected sensitive for {text!r}")
            self.assertEqual(cat, expected_cat, f"Unexpected category for {text!r}: {cat}")

        normal_cases = [
            ("打", "准备"),
            ("主机地址", "配置"),
            ("哈基米", ""),
            ("TypeFlow", ""),
            ("zhujidizhu", ""),
        ]
        for text, ctx in normal_cases:
            flagged, cat = privacy_redactor.is_sensitive(text, context_hint=ctx)
            self.assertFalse(flagged, f"False positive for {text!r}: {cat}")

    def test_multi_retype_learns_only_changed_spans(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            store = learning_engine.ContinuousLearningStore(Path(tmpdir))
            event = {
                "type": "multi_retype",
                "drafts": [
                    {"text": "请打开主机地朱查看配置", "code": "qing da kai zhu ji di zhu cha kan pei zhi"},
                    {"text": "请打开主机地纸查看配置", "code": "qing da kai zhu ji di zhi cha kan pei zhi"},
                    {"text": "明天上午参加会议", "code": "ming tian shang wu can jia hui yi"},
                ],
                "final_text": "请打开主机地址查看配置",
                "final_code": "qing da kai zhu ji di zhi cha kan pei zhi",
            }
            first = store.ingest_events([event])
            self.assertEqual(first["accepted"], 1)
            self.assertEqual(store.export_bundle()["stats"]["unigram_count"], 1)
            self.assertEqual(store.export_bundle()["stats"]["typo_count"], 1)
            # Personal learning now exports immediately on first occurrence with gradient score
            first_bundle = store.export_bundle()
            self.assertEqual(set(first_bundle["unigram_boost"]), {"zhi"})
            self.assertEqual(first_bundle["unigram_boost"]["zhi"][0][0], "址")
            store.ingest_events([event])
            bundle = store.export_bundle()
            self.assertEqual(set(bundle["unigram_boost"]), {"zhi"})
            self.assertEqual(bundle["unigram_boost"]["zhi"][0][0], "址")
            self.assertGreater(bundle["unigram_boost"]["zhi"][0][1], first_bundle["unigram_boost"]["zhi"][0][1])
            self.assertIn("址\tzhu\t", bundle["rime_user_dict_yaml"])
            self.assertNotIn(event["final_text"], bundle["rime_user_dict_yaml"])
            invalid = dict(event, drafts=[event["drafts"][0], {"text": "拼音对不上", "code": "shi"}])
            self.assertEqual(store.ingest_events([invalid])["bundle_version"], bundle["version"])

    def test_new_learning_events_recheck_nested_privacy(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            store = learning_engine.ContinuousLearningStore(
                Path(tmpdir), config_getter=lambda: {"sensitive_terms": ["内部项目", "privatecode"]},
            )
            common = {
                "type": "multi_retype", "final_text": "请查看文件",
                "final_code": "qing cha kan wen jian", "drafts": [],
            }
            events = [
                dict(common, drafts=[{"text": "内部项目", "code": "nei bu xiang mu"}]),
                dict(common, drafts=[{"text": "请查看问题", "code": "privatecode"}]),
                dict(common, final_text="北京市朝阳区望京路8号楼2单元301室"),
                dict(common, final_code="sk-1234567890abcdefghijklmnop"),
                {"type": "delete_entry", "text": "13800138000"},
                {"type": "delete_entry", "text": "普通词", "code": "privatecode"},
            ]
            result = store.ingest_events(events)
            self.assertEqual(result["dropped_sensitive"], len(events))
            self.assertEqual(result["bundle_version"], 0)
            self.assertFalse(store.file_path.exists())

    def test_tombstones_expire_and_version_the_expiry(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            store = learning_engine.ContinuousLearningStore(Path(tmpdir))
            deleted_at = int(time.time())
            store.ingest_events([{"type": "delete_entry", "text": "误词", "ts": deleted_at}])
            version = store.export_bundle()["version"]
            with mock.patch("learning_engine.time.time", return_value=deleted_at + 90 * 86400):
                bundle = store.export_bundle(since=version)
                self.assertGreater(bundle["version"], version)
                self.assertEqual(bundle["tombstones"], [])
                result = store.ingest_events([{"type": "commit", "code": "wuci", "text": "误词", "rank": 2}] * 2)
                self.assertEqual(result["accepted"], 2)
                self.assertIn("wuci", store.export_bundle()["unigram_boost"])

    def test_learning_events_http_bundle_and_tombstone(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            cfg_path = Path(tmpdir) / "config.json"
            cfg_path.write_text(
                json.dumps(
                    {
                        "host": "127.0.0.1",
                        "port": 0,
                        "access_token": "tok_learn",
                        "active_profile_id": "p1",
                        "profiles": [
                            {
                                "id": "p1",
                                "name": "Test",
                                "provider": "openai",
                                "base_url": "http://127.0.0.1:9/v1",
                                "model": "m",
                                "api_key": "",
                            }
                        ],
                    }
                ),
                encoding="utf-8",
            )
            state = srv.ServerState(cfg_path)
            handler_cls = srv.make_handler(state)
            httpd = srv.ThreadingHTTPServer(("127.0.0.1", 0), handler_cls)
            port = httpd.server_address[1]
            th = threading.Thread(target=httpd.serve_forever, daemon=True)
            th.start()

            def req(method: str, path: str, body=None, authorized=True):
                data = json.dumps(body).encode("utf-8") if body is not None else None
                headers = {"Authorization": "Bearer tok_learn"} if authorized else {}
                if data is not None:
                    headers["Content-Type"] = "application/json"
                r = urllib.request.Request(
                    f"http://127.0.0.1:{port}{path}", data=data, headers=headers, method=method
                )
                try:
                    with urllib.request.urlopen(r, timeout=5) as resp:
                        return resp.status, json.loads(resp.read().decode("utf-8"))
                except urllib.error.HTTPError as e:
                    raw = e.read().decode("utf-8")
                    return e.code, (json.loads(raw) if raw else {})

            try:
                for method, path in (("GET", "/v1/learning/overview"), ("POST", "/v1/learning/unblock")):
                    self.assertEqual(req(method, path, authorized=False)[0], 401)
                state.config["logging"] = {"enabled": False}
                state.config["sensitive_terms"] = ["私密术语"]
                feedback = dict(request_id="fb_1", outcome="accepted_other", original="hajimi",
                                accepted="哈基米", rejected="哈吉米")
                timing = dict(request_sent_ms=1, first_token_ms=2, committed_ms=3)
                self.assertEqual(req("POST", "/v1/feedback", dict(request_id="fb_1", timing=timing))[0], 200)
                self.assertEqual(req("POST", "/v1/feedback", dict(feedback, accepted="私密术语"))[0], 422)
                for _ in range(2):
                    self.assertEqual(req("POST", "/v1/feedback", feedback)[0], 200)
                self.assertEqual(state.memory.get_all()["learned"][0]["hits"], 1)
                self.assertFalse(state.logger.log_path.exists())
                status, res = req(
                    "POST",
                    "/v1/learning/events",
                    {
                        "device_id": "mac-test",
                        "events": [
                            # 1. Selection preference: da -> 打 (rank=2 twice)
                            {"type": "commit", "code": "da", "text": "打", "rank": 2, "top1": "大", "prev_text": "准备"},
                            {"type": "commit", "code": "da", "text": "打", "rank": 2, "top1": "大", "prev_text": "准备"},
                            # 2. Context bigram: 主机 -> 地址 (twice)
                            {"type": "commit", "code": "dizhi", "text": "地址", "rank": 1, "prev_text": "主机"},
                            {"type": "commit", "code": "dizhi", "text": "地址", "rank": 1, "prev_text": "主机"},
                            # 3. Retype typo: zhujidizhu -> zhujidizhi (主机地址, twice)
                            {"type": "retype", "abandoned_code": "zhujidizhu", "final_code": "zhujidizhi", "final_text": "主机地址"},
                            {"type": "retype", "abandoned_code": "zhujidizhu", "final_code": "zhujidizhi", "final_text": "主机地址"},
                            *[{"type": "multi_retype", "drafts": ["zhujidizhunihao", "completelyunrelated"],
                               "final_code": "zhu ji di zhi ni hao", "final_text": "主机地址你好"}] * 2,
                            {"type": "multi_retype", "drafts": ["123456"], "final_code": "ni hao", "final_text": "你好"},
                            # 3b. Trim-commit ("以词定字"): ciyu (词语) -> backspace 语 -> 词 (twice)
                            {"type": "trim_commit", "original_code": "ciyu", "original_text": "词语", "kept_text": "词", "deleted_count": 1},
                            {"type": "trim_commit", "original_code": "ciyu", "original_text": "词语", "kept_text": "词", "deleted_count": 1},
                            # 4. Sensitive events (must be dropped!)
                            {"type": "commit", "code": "123456", "text": "123456", "rank": 1, "prev_text": "验证码"},
                            {"type": "commit", "code": "key", "text": "sk-1234567890abcdefghijklmnop", "rank": 1},
                            {"type": "commit", "code": "addr", "text": "北京市朝阳区望京路8号楼2单元301室", "rank": 1},
                        ],
                    },
                )
                self.assertEqual(status, 200)
                self.assertEqual(res["accepted"], 10)
                self.assertEqual(res["dropped_sensitive"], 4)
                ver = res["bundle_version"]
                self.assertGreater(ver, 0)

                # Pull bundle
                status, bundle = req("GET", "/v1/learning/bundle?since=0")
                self.assertEqual(status, 200)
                self.assertEqual(bundle["version"], ver)
                self.assertIn("da", bundle["unigram_boost"])
                self.assertEqual(bundle["unigram_boost"]["da"][0][0], "打")
                self.assertIn("ci", bundle["unigram_boost"])
                self.assertEqual(bundle["unigram_boost"]["ci"][0][0], "词")
                self.assertIn("词\tci\t", bundle["rime_user_dict_yaml"])
                self.assertIn("主机", bundle["context_bigrams"])
                self.assertEqual(bundle["context_bigrams"]["主机"][0][0], "地址")
                self.assertIn("址\tzhu\t", bundle["rime_user_dict_yaml"])
                self.assertIn("主机地址\tzhujidizhu", bundle["rime_user_dict_yaml"])
                self.assertNotIn("123456", bundle["rime_user_dict_yaml"])
                self.assertNotIn("望京路", bundle["rime_user_dict_yaml"])

                # Pull with same version -> 304 Not Modified
                status304, _ = req("GET", f"/v1/learning/bundle?since={ver}")
                self.assertEqual(status304, 304)

                # Block item -> tombstone prevents re-learning
                q = urllib.parse.urlencode({"code": "da", "text": "打"})
                with mock.patch("sys.stderr", new_callable=io.StringIO) as log:
                    status_del, _ = req("DELETE", f"/v1/learning/item?{q}")
                    self.assertNotIn("text=", log.getvalue())
                    self.assertNotIn("code=da", log.getvalue())
                self.assertEqual(status_del, 200)

                req(
                    "POST",
                    "/v1/learning/events",
                    {
                        "device_id": "mac-test",
                        "events": [
                            {"type": "commit", "code": "da", "text": "打", "rank": 2, "top1": "大"},
                            {"type": "commit", "code": "da", "text": "打", "rank": 2, "top1": "大"},
                        ],
                    },
                )
                _, bundle2 = req("GET", "/v1/learning/bundle?since=0")
                self.assertNotIn("da", bundle2["unigram_boost"])
                self.assertIn("da\t打", bundle2["deleted_ids"])

                # Candidate shortcut deletes the term under every code and removes it from the
                # separate synced lexicon, including when it has never been synced before.
                when = int(time.time())
                delete = {"type": "delete_entry", "text": "地址", "ts": when}
                status, ack = req("POST", "/v1/learning/events", {"events": [
                    delete, {"type": "delete_entry", "text": "误词", "ts": when},
                    {"type": "commit", "code": "dz", "text": "地址", "rank": 2, "prev_text": "主机"},
                    {"type": "commit", "code": "dz", "text": "地址", "rank": 2, "prev_text": "主机"},
                    {"type": "explicit", "op": "pin", "code": "dizhi", "text": "地址"},
                ]})
                self.assertEqual(status, 200)
                self.assertTrue(ack["supports_delete_entry"])
                status, delta = req("GET", f"/v1/learning/bundle?since={bundle2['version']}")
                self.assertEqual(status, 200)
                self.assertIn({"id": "地址", "deleted_at": when}, delta["tombstones"])
                self.assertNotIn("dz", delta["unigram_boost"])
                self.assertNotIn("主机", delta["context_bigrams"])
                self.assertNotIn("\n地址\t", delta["rime_user_dict_yaml"])
                _, lexicon_ack = req("POST", "/v1/lexicon/sync", {
                    "device_id": "offline", "upserts": [
                        {"term": "地址", "pinyin": "di zhi"},
                        {"term": "误词", "pinyin": "wu ci"},
                    ],
                })
                self.assertEqual(lexicon_ack["applied_upserts"], 0)
                _, entries = req("GET", "/v1/lexicon/entries")
                self.assertTrue({"地址", "误词"}.isdisjoint(e["term"] for e in entries["entries"]))
                _, repeated = req("POST", "/v1/learning/events", {"events": [delete]})
                self.assertEqual(repeated["bundle_version"], delta["version"])

                trim = {
                    "type": "trim_commit", "original_code": "ci yu", "original_text": "词语",
                    "kept_text": "语", "edge": "last",
                }
                req("POST", "/v1/learning/events", {"events": [trim, trim]})
                _, bundle3 = req("GET", "/v1/learning/bundle")
                self.assertEqual(bundle3["unigram_boost"]["yu"][0][0], "语")
                status, overview = req("GET", "/v1/learning/overview")
                self.assertEqual(status, 200)
                self.assertIn("mac-test", [d["id"] for d in overview["devices"]])
                self.assertEqual({item["kind"] for item in overview["items"]}, {"word", "context", "typo", "blocked"})
                blocks = {item["text"]: item["code"] for item in overview["items"] if item["kind"] == "blocked"}
                self.assertEqual(blocks, {"地址": "", "误词": "", "打": "da"})
                self.assertEqual(req("POST", "/v1/learning/unblock", {"text": []})[0], 400)
                self.assertEqual(req("POST", "/v1/learning/unblock", {"code": "", "text": "地址"}),
                                 (200, {"ok": True, "unblocked": True}))
                status, released = req("GET", f"/v1/learning/bundle?since={bundle3['version']}")
                self.assertEqual(status, 200)
                self.assertNotIn("地址", released["deleted_ids"])
                self.assertNotIn("\n地址\t", released["rime_user_dict_yaml"])
                commits = [dict(type="commit", text="地址", code="dizhi", rank=2,
                                event_id=str(uuid.uuid4())) for _ in range(2)]
                _, ack = req("POST", "/v1/learning/events", {"events": commits})
                self.assertEqual(ack["acked_ids"], [item["event_id"] for item in commits])
                _, relearned = req("GET", f"/v1/learning/bundle?since={released['version']}")
                self.assertIn("地址\tdi zhi", relearned["rime_user_dict_yaml"])
                self.assertEqual(relearned["version"], ack["bundle_version"])
            finally:
                httpd.shutdown()
                httpd.server_close()
                state.close()

    def test_learning_immediate_export_and_spaced_rime_dict(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            store = learning_engine.ContinuousLearningStore(Path(tmpdir))
            res = store.ingest_events([
                {"type": "commit", "code": "gongneng", "text": "功能", "rank": 2, "prev_text": "这个"},
                {"type": "retype", "abandoned_code": "tubioa", "final_code": "tubiao", "final_text": "图标"},
            ])
            self.assertEqual(res["accepted"], 2)
            bundle = store.export_bundle()
            self.assertIn("gongneng", bundle["unigram_boost"])
            self.assertEqual(bundle["unigram_boost"]["gongneng"][0][0], "功能")
            self.assertIn("这个", bundle["context_bigrams"])
            self.assertEqual(bundle["context_bigrams"]["这个"][0][0], "功能")
            # Multi-char unigram exported to Rime dictionary must use space-separated syllables and strong weight
            self.assertIn("功能\tgong neng\t", bundle["rime_user_dict_yaml"])
            self.assertNotIn("功能\tgongneng\t", bundle["rime_user_dict_yaml"])
            self.assertIn("图标\ttubioa\t", bundle["rime_user_dict_yaml"])

    def test_clipboard_sync_http_e2ee_crud_and_dedup(self):
        import base64
        with tempfile.TemporaryDirectory() as tmpdir:
            cfg_path = Path(tmpdir) / "config.json"
            cfg_path.write_text(json.dumps({
                "access_token": "cb-secret-token",
                "profiles": [],
            }), encoding="utf-8")
            state = srv.ServerState(cfg_path)
            handler = srv.make_handler(state)
            httpd = srv.ThreadingHTTPServer(("127.0.0.1", 0), handler)
            port = httpd.server_address[1]
            t = threading.Thread(target=httpd.serve_forever, daemon=True)
            t.start()

            def req(method, path, body=None):
                data = json.dumps(body).encode("utf-8") if body is not None else None
                r = urllib.request.Request(
                    f"http://127.0.0.1:{port}{path}",
                    data=data,
                    method=method,
                    headers={
                        "Authorization": "Bearer cb-secret-token",
                        "Content-Type": "application/json",
                    },
                )
                try:
                    with urllib.request.urlopen(r, timeout=5) as resp:
                        return resp.status, json.loads(resp.read().decode("utf-8"))
                except urllib.error.HTTPError as e:
                    return e.code, json.loads(e.read().decode("utf-8"))

            try:
                # 1. Plaintext uploads must be rejected (strict E2EE enc_v=1 required)
                st, rej = req("POST", "/v1/clipboard", {"text": "plaintext-not-allowed", "device_id": "mac-1"})
                self.assertEqual(st, 400)
                self.assertIn("error", rej)

                # Invalid short ciphertext (< 28 bytes for 12B nonce + 16B GCM tag) must be rejected
                st, _ = req("POST", "/v1/clipboard", {
                    "enc_v": 1,
                    "ciphertext": base64.b64encode(b"short").decode("ascii"),
                    "hash": "a" * 64,
                })
                self.assertEqual(st, 400)

                # 2. Valid E2EE ciphertext push & cross-device pull (no plaintext stored on disk)
                ct1 = base64.b64encode(b"N" * 12 + b"opaque-encrypted-otp-482910" + b"T" * 16).decode("ascii")
                h1 = "1" * 64
                st, pushed = req("POST", "/v1/clipboard", {
                    "enc_v": 1,
                    "ciphertext": ct1,
                    "hash": h1,
                    "device_id": "mac-1",
                    "device_name": "MacBook",
                })
                self.assertEqual(st, 200)
                self.assertEqual(pushed["item"]["enc_v"], 1)
                self.assertEqual(pushed["item"]["ciphertext"], ct1)
                self.assertNotIn("text", pushed["item"])
                self.assertNotIn("preview", pushed["item"])
                item_id = pushed["item"]["id"]
                ver1 = pushed["version"]

                disk_raw = (Path(tmpdir) / "clipboard_sync.json").read_text(encoding="utf-8")
                self.assertIn(ct1, disk_raw)
                self.assertNotIn('"text"', disk_raw)

                st, unchanged = req("GET", f"/v1/clipboard?since={ver1}")
                self.assertEqual(st, 200)
                self.assertTrue(unchanged["not_modified"])

                # 3. Push second item, then re-push first HMAC hash -> deduplicates and moves to top
                ct2 = base64.b64encode(b"M" * 12 + b"second-encrypted-blob" + b"G" * 16).decode("ascii")
                req("POST", "/v1/clipboard", {"enc_v": 1, "ciphertext": ct2, "hash": "2" * 64, "device_id": "win-1", "device_name": "Windows"})
                ct1_re = base64.b64encode(b"R" * 12 + b"re-encrypted-same-content" + b"Q" * 16).decode("ascii")
                st, repushed = req("POST", "/v1/clipboard", {
                    "enc_v": 1,
                    "ciphertext": ct1_re,
                    "hash": h1,
                    "device_id": "ios-1",
                    "device_name": "iPhone",
                })
                self.assertEqual(st, 200)
                self.assertEqual(repushed["item"]["id"], item_id)
                st, listed = req("GET", "/v1/clipboard?since=0")
                self.assertEqual(len(listed["items"]), 2)
                self.assertEqual(listed["items"][0]["id"], item_id)
                self.assertEqual(listed["items"][0]["ciphertext"], ct1_re)
                self.assertEqual(listed["items"][0]["device_name"], "iPhone")

                # 4. Delete single item & clear all
                st, deleted = req("DELETE", f"/v1/clipboard/{item_id}")
                self.assertEqual(st, 200)
                self.assertEqual(deleted["deleted_id"], item_id)
                st, listed2 = req("GET", "/v1/clipboard?since=0")
                self.assertEqual(len(listed2["items"]), 1)

                st, cleared = req("DELETE", "/v1/clipboard")
                self.assertEqual(st, 200)
                self.assertEqual(cleared["cleared"], 1)
                st, listed3 = req("GET", "/v1/clipboard?since=0")
                self.assertEqual(listed3["items"], [])
            finally:
                httpd.shutdown()
                httpd.server_close()
                state.close()


if __name__ == "__main__":
    unittest.main()
