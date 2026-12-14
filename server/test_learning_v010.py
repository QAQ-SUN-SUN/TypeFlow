import json
import tempfile
import time
import unittest
import uuid
from pathlib import Path
from threading import Thread
from unittest import mock
from urllib.error import HTTPError
from urllib.request import ProxyHandler, Request, build_opener

import privacy_redactor
import typeflow_server as host
from learning_engine import ContinuousLearningStore
from lexicon_sync import LexiconSyncStore


def _commit(code, text, prev_text="", rank=1, **extra):
    ev = {
        "type": "commit",
        "code": code,
        "text": text,
        "prev_text": prev_text,
        "rank": rank,
        "event_id": str(uuid.uuid4()),
    }
    ev.update(extra)
    return ev


class LearningV010Tests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.config = {}
        self.lexicon = LexiconSyncStore(self.root)
        self.store = ContinuousLearningStore(
            self.root,
            config_getter=lambda: self.config,
            on_lexicon_upsert=self.lexicon.upsert_entry,
            lexicon_exporter=self.lexicon.export_rime_dict,
            on_lexicon_block=self.lexicon.block_learning_term,
            on_lexicon_unblock=self.lexicon.reconcile_learning_block,
            lexicon_revision=self.lexicon.revision,
            on_lexicon_reset=self.lexicon.reset_learning_term,
        )

    def test_1_speculative_derived_phrase_and_promotion(self):
        events = [_commit("zhuji", "主机")] + [_commit("dizhi", "地址", "主机") for _ in range(3)]
        self.store.ingest_events(events)
        bundle = self.store.export_bundle()
        self.assertEqual(bundle["unigram_boost"]["zhujidizhi"], [["主机地址", 0.4]])
        self.assertEqual(bundle["speculative_unigrams"]["zhujidizhi"], ["主机地址"])

        # Actively committing the derived phrase promotes it out of speculative
        self.store.ingest_events([_commit("zhujidizhi", "主机地址", rank=2)])
        promoted = self.store.export_bundle(bundle["version"])
        self.assertEqual(promoted["unigram_boost"]["zhujidizhi"], [["主机地址", 1.5]])
        self.assertNotIn("zhujidizhi", promoted["speculative_unigrams"])

    def test_2_misselect_rollback_demotion_boost_and_dedup(self):
        self.store.ingest_events([
            _commit("da", "大", prev_text="准备", rank=2),
            _commit("da", "大", prev_text="准备", rank=2),
        ])
        before = self.store.export_bundle()
        self.assertEqual(before["unigram_boost"]["da"], [["大", 3.0]])
        self.assertEqual(before["context_bigrams"]["准备"][0][0], "大")

        mis_id = str(uuid.uuid4())
        mis_ev = {
            "type": "misselect",
            "code": "da",
            "wrong_text": "大",
            "right_text": "打",
            "wrong_rank": 2,
            "right_rank": 3,
            "prev_text": "准备",
            "event_id": mis_id,
        }
        res1 = self.store.ingest_events([mis_ev])
        self.assertEqual(res1["accepted"], 1)
        self.assertEqual(res1["acked_ids"], [mis_id])

        # Re-uploading the same event_id must NOT double-penalize
        res2 = self.store.ingest_events([mis_ev])
        self.assertEqual(res2["accepted"], 0)
        self.assertEqual(res2["acked_ids"], [mis_id])

        bundle = self.store.export_bundle()
        unigrams = dict(bundle["unigram_boost"]["da"])
        self.assertAlmostEqual(unigrams["大"], 1.5, places=2)
        self.assertAlmostEqual(unigrams["打"], 2.0, places=2)
        self.assertEqual(bundle["demoted_unigrams"]["da"], [["大", 1.2]])
        self.assertNotIn("大", dict(bundle["short_term_unigrams"].get("da", [])))
        self.assertIn("打", dict(bundle["short_term_unigrams"]["da"]))
        bigrams = dict(bundle["context_bigrams"]["准备"])
        self.assertAlmostEqual(bigrams["大"], 1.2, places=2)
        self.assertAlmostEqual(bigrams["打"], 1.0, places=2)

    def test_3_homophone_competition_lowers_top1_and_respects_pin(self):
        # Give "大" an initial boost
        self.store.ingest_events([_commit("da", "大", rank=2)])
        self.assertEqual(self.store.export_bundle()["unigram_boost"]["da"][0], ["大", 1.5])

        # User repeatedly picks "打" at rank 2 while "大" was top1
        for _ in range(3):
            self.store.ingest_events([_commit("da", "打", rank=2, top1="大")])
        bundle = self.store.export_bundle()
        scores = dict(bundle["unigram_boost"]["da"])
        self.assertLess(scores["大"], 0.6)  # 1.5 - 3*0.35 = 0.45
        self.assertGreater(scores["打"], 4.0)
        self.assertIn("da", bundle["demoted_unigrams"])
        self.assertEqual(bundle["demoted_unigrams"]["da"][0][0], "大")
        self.assertAlmostEqual(bundle["demoted_unigrams"]["da"][0][1], 0.8, places=2)

        # Pinned top1 must NOT be demoted by homophone skips
        self.store.pin_item("sh", "上海")
        for _ in range(4):
            self.store.ingest_events([_commit("sh", "生活", rank=2, top1="上海")])
        bundle2 = self.store.export_bundle()
        self.assertNotIn("sh", bundle2["demoted_unigrams"])
        self.assertEqual(bundle2["pinned_unigrams"]["sh"], "上海")

    def test_4_explicit_controls_store_and_http_endpoint(self):
        # Store-level pin / unpin / demote / reset / block_context
        self.assertTrue(self.store.pin_item("cs", "测试"))
        b1 = self.store.export_bundle()
        self.assertEqual(b1["pinned_unigrams"]["cs"], "测试")
        ov1 = self.store.overview()
        word_rows = [r for r in ov1["items"] if r["kind"] == "word" and r["code"] == "cs" and r["text"] == "测试"]
        self.assertEqual(len(word_rows), 1)
        self.assertTrue(word_rows[0]["pinned"])

        self.assertTrue(self.store.unpin_item("cs", "测试"))
        b2 = self.store.export_bundle(b1["version"])
        self.assertNotIn("cs", b2["pinned_unigrams"])
        self.assertIn("pin\tcs", b2["reset_stamps"])

        self.store.ingest_events([_commit("cs", "测试", rank=2)])
        self.assertTrue(self.store.demote_item("cs", "测试"))
        b3 = self.store.export_bundle(b2["version"])
        self.assertEqual(b3["demoted_unigrams"]["cs"], [["测试", 3.0]])
        ov3 = self.store.overview()
        self.assertTrue(any(r["kind"] == "demoted" and r["text"] == "测试" for r in ov3["items"]))

        self.assertTrue(self.store.reset_item("cs", "测试"))
        b4 = self.store.export_bundle(b3["version"])
        self.assertNotIn("cs", b4["unigram_boost"])
        self.assertNotIn("cs", b4["demoted_unigrams"])
        self.assertNotIn("cs\t测试", b4["deleted_ids"])

        # HTTP endpoint POST /v1/learning/control
        with tempfile.TemporaryDirectory() as tmp:
            cfg = Path(tmp) / "config.json"
            token = uuid.uuid4().hex
            cfg.write_text(json.dumps({"access_token": token, "profiles": [], "logging": {"enabled": False}}))
            state = host.ServerState(cfg, pinyin_completer=lambda _: "")
            server = host.ThreadingHTTPServer(("127.0.0.1", 0), host.make_handler(state))
            thread = Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                opener = build_opener(ProxyHandler({}))

                def call(path, body=None, auth=True):
                    headers = {"Content-Type": "application/json"}
                    if auth:
                        headers["Authorization"] = "Bearer " + token
                    req = Request(
                        f"http://127.0.0.1:{server.server_port}/v1/{path}",
                        data=json.dumps(body).encode() if body is not None else None,
                        headers=headers,
                        method="POST" if body is not None else "GET",
                    )
                    with opener.open(req, timeout=5) as resp:
                        return json.load(resp)

                with self.assertRaises(HTTPError) as ctx:
                    call("learning/control", {"op": "pin", "code": "kj", "text": "快捷"}, auth=False)
                self.assertEqual(ctx.exception.code, 401)

                r_pin = call("learning/control", {"op": "pin", "code": "kj", "text": "快捷"})
                self.assertTrue(r_pin["ok"] and r_pin["changed"])
                self.assertEqual(call("learning/bundle")["pinned_unigrams"]["kj"], "快捷")

                r_unpin = call("learning/control", {"op": "unpin", "code": "kj"})
                self.assertTrue(r_unpin["ok"])
                self.assertNotIn("kj", call("learning/bundle")["pinned_unigrams"])

                r_demote = call("learning/control", {"op": "demote", "code": "kj", "text": "快捷"})
                self.assertTrue(r_demote["ok"])
                self.assertIn("kj", call("learning/bundle")["demoted_unigrams"])

                r_reset = call("learning/control", {"op": "reset", "code": "kj", "text": "快捷"})
                self.assertTrue(r_reset["ok"])
                self.assertNotIn("kj", call("learning/bundle")["demoted_unigrams"])

                r_ctx = call("learning/control", {"op": "block_context", "prev_text": "打开", "text": "设置"})
                self.assertTrue(r_ctx["ok"])
                self.assertIn("ctx\t打开\t设置", call("learning/bundle")["deleted_ids"])
            finally:
                server.shutdown()
                server.server_close()
                thread.join()
                state.close()

    def test_5_cross_device_stale_events_cannot_resurrect_reset_or_unpin(self):
        now = time.time()
        self.store.pin_item("xm", "项目", now=now - 100)
        self.store.unpin_item("xm", "项目", now=now - 50)

        # Offline device uploads stale pin & commit from before unpin/reset
        stale_pin_id = str(uuid.uuid4())
        stale_commit_id = str(uuid.uuid4())
        res = self.store.ingest_events([
            {"type": "explicit", "op": "pin", "code": "xm", "text": "项目", "ts": now - 80, "event_id": stale_pin_id},
            _commit("xm", "项目", rank=2, ts=now - 80, event_id=stale_commit_id),
        ])
        self.assertEqual(set(res["acked_ids"]), {stale_pin_id, stale_commit_id})
        bundle = self.store.export_bundle()
        self.assertNotIn("xm", bundle["pinned_unigrams"])
        self.assertNotIn("xm", bundle["unigram_boost"])

        # Newer post-reset commit MUST work normally
        self.store.ingest_events([_commit("xm", "项目", rank=2, ts=now - 10)])
        after = self.store.export_bundle(bundle["version"])
        self.assertEqual(after["unigram_boost"]["xm"][0][0], "项目")

    def test_6_short_term_24h_vs_long_term_30d_decay(self):
        base_ts = time.time()
        with mock.patch("learning_engine.time.time", return_value=base_ts):
            self.store.ingest_events([_commit("rw", "任务", rank=2, ts=base_ts)])
            b0 = self.store.export_bundle()
            self.assertAlmostEqual(b0["unigram_boost"]["rw"][0][1], 1.5, places=2)
            self.assertAlmostEqual(b0["short_term_unigrams"]["rw"][0][1], 1.2, places=2)

        # After 48 hours: short-term decays by 0.25x (1.2 -> 0.3 < 0.5 threshold -> gone),
        # while long-term (30d half-life) barely decays (~1.43)
        with mock.patch("learning_engine.time.time", return_value=base_ts + 2 * 86400):
            b2 = self.store.export_bundle()
            self.assertNotIn("rw", b2["short_term_unigrams"])
            self.assertGreater(b2["unigram_boost"]["rw"][0][1], 1.35)

    def test_7_multi_word_context_ngrams_and_block_context_isolation(self):
        self.store.ingest_events([
            _commit("pz", "配置", prev_text="系统", prev_context="打开系统", rank=2),
            _commit("sz", "设置", prev_text="系统", prev_words=["打开", "系统"], rank=2),
        ])
        b1 = self.store.export_bundle()
        ngrams = dict(b1["context_ngrams"]["打开系统"])
        self.assertEqual(ngrams["配置"], 1.0)
        self.assertEqual(ngrams["设置"], 1.0)

        # Block only the context pairing (打开系统 -> 配置), NOT 配置 globally
        self.assertTrue(self.store.block_context("打开系统", "配置"))
        b2 = self.store.export_bundle(b1["version"])
        self.assertNotIn("配置", dict(b2["context_ngrams"]["打开系统"]))
        self.assertIn("设置", dict(b2["context_ngrams"]["打开系统"]))
        # Unigram for 配置 remains intact
        self.assertEqual(b2["unigram_boost"]["pz"][0][0], "配置")

    def test_8_app_category_scene_unigrams_and_privacy_filtering(self):
        res = self.store.ingest_events([
            _commit("dm", "代码", rank=2, app_category="code"),
            _commit("lt", "聊天", rank=2, app_category="chat"),
            _commit("mm", "密码词", rank=2, app_category="password"),
            _commit("yh", "银行词", rank=2, app_category="banking"),
            _commit("wz", "未知词", rank=2, app_category="unknown_cat"),
        ])
        self.assertEqual(res["dropped_sensitive"], 2)
        self.assertEqual(res["accepted"], 3)
        bundle = self.store.export_bundle()
        self.assertEqual(bundle["scene_unigrams"]["code"]["dm"][0][0], "代码")
        self.assertEqual(bundle["scene_unigrams"]["chat"]["lt"][0][0], "聊天")
        self.assertNotIn("password", bundle["scene_unigrams"])
        self.assertNotIn("banking", bundle["scene_unigrams"])
        self.assertNotIn("unknown_cat", bundle["scene_unigrams"])

        # Verify privacy_redactor inspects new fields
        self.assertTrue(privacy_redactor.is_event_sensitive({"wrong_text": "13800138000"})[0])
        self.assertTrue(privacy_redactor.is_event_sensitive({"right_text": "user@example.com"})[0])
        self.assertTrue(privacy_redactor.is_event_sensitive({"prev_context": "sk-1234567890abcdef1234"})[0])
        self.assertTrue(privacy_redactor.is_event_sensitive({"previous": "13800138000"})[0])
        self.assertTrue(privacy_redactor.is_event_sensitive({"prev_words": ["朝阳区", "幸福花园"], "text": "3号楼"})[0])

    def test_9_mixed_cjk_english_learning_and_short_ascii_anti_hijack(self):
        # Short ASCII codes (<= 3 chars) must NOT auto-promote pure ASCII text
        self.store.ingest_events([
            _commit("tf", "TF", rank=2),
            _commit("ai", "AI", rank=2),
            _commit("go", "Go", rank=2),
        ])
        b1 = self.store.export_bundle()
        for code in ("tf", "ai", "go"):
            self.assertNotIn(code, b1["unigram_boost"])
            self.assertNotIn(code, b1["mixed_terms"])

        # Mixed CJK+ASCII and longer brand terms (>= 4 char code) DO learn cleanly
        self.store.ingest_events([
            _commit("aishurufa", "AI输入法", rank=2),
            _commit("typeflow", "TypeFlow", rank=2),
        ])
        # Explicit pin with space in mixed term works even for 4-char shortcut
        self.assertTrue(self.store.pin_item("tbgh", "同步 GitHub"))
        b2 = self.store.export_bundle(b1["version"])
        self.assertEqual(b2["mixed_terms"]["aishurufa"][0][0], "AI输入法")
        self.assertEqual(b2["mixed_terms"]["typeflow"][0][0], "TypeFlow")
        self.assertEqual(b2["mixed_terms"]["tbgh"][0][0], "同步 GitHub")
        self.assertEqual(b2["pinned_unigrams"]["tbgh"], "同步 GitHub")
        self.assertIn("同步 GitHub\ttbgh\t", b2["rime_user_dict_yaml"])


if __name__ == "__main__":
    unittest.main()
