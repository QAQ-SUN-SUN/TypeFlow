#!/usr/bin/env python3
"""Unit and end-to-end tests for TypeFlow Host Server."""

import json
import tempfile
import threading
import unittest
import urllib.error
import urllib.request
from http.server import ThreadingHTTPServer
from pathlib import Path

import typeflow_server as srv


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
                    {"id": "p1", "name": "Mock Gemini", "provider": "gemini", "base_url": "https://x", "api_key": "secret-key", "model": "gemini-2.5-flash"},
                    {"id": "p2", "name": "Mock DeepSeek", "provider": "openai", "base_url": "https://y", "api_key": "", "model": "deepseek-chat"},
                ],
            }), encoding="utf-8")

            state = srv.ServerState(cfg_path)

            def fake_streamer(profile, sys_prompt, text):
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


if __name__ == "__main__":
    unittest.main()
