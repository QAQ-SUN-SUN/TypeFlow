import tempfile
import time
import unittest
import uuid
from pathlib import Path
from unittest import mock

from learning_engine import ContinuousLearningStore
from lexicon_sync import LexiconSyncStore, learned_pinyin


def commit(code, text, previous="", rank=1):
    return dict(type="commit", code=code, text=text, prev_text=previous, rank=rank, event_id=str(uuid.uuid4()))


class PersonalReadingTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.config = {}
        self.lexicon = LexiconSyncStore(self.root)
        self.reopen()

    def reopen(self):
        self.store = ContinuousLearningStore(
            self.root, config_getter=lambda: self.config, on_lexicon_upsert=self.lexicon.upsert_entry,
            lexicon_exporter=self.lexicon.export_rime_dict, lexicon_revision=self.lexicon.revision,
        )

    def learn_pair(self, count=3):
        events = [commit("zhuji", "主机")] + [commit("dizhi", "地址", "主机") for _ in range(count)]
        self.store.ingest_events(events)
        return events

    def test_only_aligned_full_readings_promote(self):
        self.assertEqual(learned_pinyin("西安", "xian"), "xi an")
        self.assertFalse(learned_pinyin("你好啊", "nihao"))
        self.assertFalse(learned_pinyin("你好", "bionghao"))
        self.assertEqual(learned_pinyin("一二三四五六七", "yiersansiwuliuqi"), "yi er san si wu liu qi")
        for code, text in (("wangchuqi", "王楚淇"), ("wcq", "王楚淇"), ("wangcq", "王楚淇"),
                           ("wchuqi", "王楚淇"), ("xian", "西安"), ("nihao", "你好啊")):
            self.store.ingest_events([commit(code, text, rank=2) for _ in range(3)])
        bundle = self.store.export_bundle()
        for code in ("wcq", "wangcq", "wchuqi"):
            self.assertEqual(bundle["unigram_boost"][code][0][0], "王楚淇")
        for yaml in (bundle["rime_user_dict_yaml"], self.lexicon.export_rime_dict()[1]):
            self.assertIn("王楚淇\twang chu qi\t", yaml)
            self.assertEqual(yaml.count("王楚淇\t"), 1)
            self.assertIn("西安\txi an\t", yaml)
            self.assertNotIn("你好啊", yaml)

    def test_manual_and_pinned_readings_survive_automatic_updates(self):
        for source, term in (("client_sync", "重庆"), ("pinned", "重情")):
            self.lexicon.upsert_entry(term, "chong qing", source=source)
            before = self.lexicon.export_rime_dict()
            self.store.ingest_events([commit("zhongqing", term, rank=2) for _ in range(3)])
            self.assertEqual(self.lexicon.export_rime_dict(), before)
            self.assertNotIn(term + "\tzhong qing", self.store.export_bundle()["rime_user_dict_yaml"])
        self.store.ingest_events([dict(type="explicit", op="pin", text="手动", code="sd")])
        self.assertIn("手动\tsd\t", self.store.export_bundle()["rime_user_dict_yaml"])

    def test_pair_replay_export_only_and_decay(self):
        events = self.learn_pair(2)
        self.assertEqual(self.store.ingest_events(events)["accepted"], 0)
        self.assertNotIn("zhujidizhi", self.store.export_bundle()["unigram_boost"])
        self.store.ingest_events([commit("dz", "地址", "主机")])
        bundle = self.store.export_bundle()
        self.assertEqual(bundle["unigram_boost"]["zhujidizhi"], [["主机地址", 0.4]])
        self.assertNotIn("主机地址", bundle["rime_user_dict_yaml"])
        self.assertNotIn("主机地址", self.store.file_path.read_text())
        self.assertEqual(bundle["stats"]["unigram_count"], 3)
        self.reopen()
        self.assertTrue(self.store.export_bundle(bundle["version"])["not_modified"])
        with mock.patch("learning_engine.time.time", return_value=time.time() + 11 * 86400):
            expired = self.store.export_bundle(bundle["version"])
            self.assertGreater(expired["version"], bundle["version"])
            self.assertNotIn("zhujidizhi", expired["unigram_boost"])
            self.assertTrue(self.store.export_bundle(expired["version"])["not_modified"])

    def test_old_frequent_pair_expires_and_legacy_clients_refresh(self):
        self.learn_pair(8)
        legacy = self.store.ingest_events([])["bundle_version"]
        self.reopen()
        upgraded = self.store.export_bundle()
        self.assertGreater(upgraded["version"], legacy)
        self.assertIn("zhujidizhi", self.store.export_bundle(legacy)["unigram_boost"])
        with mock.patch("learning_engine.time.time", return_value=time.time() + 31 * 86400):
            self.assertNotIn("zhujidizhi", self.store.export_bundle(upgraded["version"])["unigram_boost"])

    def test_unknown_ambiguous_and_explicit_readings(self):
        self.store.ingest_events([commit("dz", "地址", "主机") for _ in range(3)])
        self.assertNotIn("zhujidizhi", self.store.export_bundle()["unigram_boost"])
        self.store.ingest_events([commit("zhuji", "主机"), commit("dizhi", "地址"), commit("dezhi", "地址")])
        self.assertNotIn("zhujidizhi", self.store.export_bundle()["unigram_boost"])
        self.store.block_item("dezhi", "地址")
        self.assertIn("zhujidizhi", self.store.export_bundle()["unigram_boost"])
        self.store.ingest_events([commit("zjdz", "主机地址", rank=2), commit("zhujidz", "主机地址")])
        self.reopen()
        rows = self.store.export_bundle()["unigram_boost"]
        self.assertEqual(rows["zhujidizhi"], [["主机地址", 0.4]])
        self.assertEqual(rows["zjdz"][0][1], 1.5)
        self.assertEqual(rows["zhujidz"][0][1], 0.5)
        self.store.ingest_events([commit("zhujidizhi", "主机地址", rank=2)])
        self.assertEqual(self.store.export_bundle()["unigram_boost"]["zhujidizhi"], [["主机地址", 1.5]])

    def test_sensitive_terms_and_codes_retract_existing_suggestions(self):
        self.learn_pair()
        bundle = self.store.export_bundle()
        self.config["sensitive_terms"] = ["主机地址"]
        hidden = self.store.export_bundle(bundle["version"])
        self.assertNotIn("zhujidizhi", hidden["unigram_boost"])
        self.assertEqual(self.store.ingest_events([commit("dizhi", "地址", "主机")])["dropped_sensitive"], 1)
        for term in ("主机", "dizhi", "zhujidizhi"):
            self.config["sensitive_terms"] = [term]
            self.assertNotIn("zhujidizhi", self.store.export_bundle()["unigram_boost"])
        self.config.clear()
        self.assertIn("zhujidizhi", self.store.export_bundle(hidden["version"])["unigram_boost"])

    def test_blocks_and_unblock_do_not_restore_old_pairs(self):
        self.learn_pair()
        self.store.block_item("other", "主机地址")
        self.assertIn("zhujidizhi", self.store.export_bundle()["unigram_boost"])
        self.store.block_item("zhujidizhi", "主机地址")
        self.assertNotIn("zhujidizhi", self.store.export_bundle()["unigram_boost"])
        self.store.unblock_item("zhujidizhi", "主机地址")
        self.store.block_item("", "主机地址")
        self.learn_pair()
        self.store.unblock_item("", "主机地址")
        self.reopen()
        self.assertNotIn("zhujidizhi", self.store.export_bundle()["unigram_boost"])
        self.learn_pair()
        self.store.block_item("", "主机")
        self.assertNotIn("zhujidizhi", self.store.export_bundle()["unigram_boost"])

    def test_no_recursion_or_displacement(self):
        self.learn_pair()
        self.store.ingest_events([commit("bu", "簿", "主机地址") for _ in range(3)])
        self.assertNotIn("zhujidizhibu", self.store.export_bundle()["unigram_boost"])
        terms = ["主机地" + suffix for suffix in "质指止纸只知直制"]
        self.store.ingest_events([commit("zhujidizhi", term) for term in terms])
        rows = self.store.export_bundle()["unigram_boost"]["zhujidizhi"]
        self.assertEqual({row[0] for row in rows}, set(terms))
