import json
import sqlite3
from contextlib import closing
import tempfile
import unittest
from pathlib import Path

from scripts import learning_archive as archive
from learning_engine import ContinuousLearningStore
from lexicon_sync import LexiconSyncStore
from user_memory import UserMemoryStore


class LearningArchiveTests(unittest.TestCase):
    def test_roundtrip_and_reset_keep_original_and_exclude_secrets(self):
        with tempfile.TemporaryDirectory() as root:
            directory = Path(root)
            (directory / "config.json").write_text("DO_NOT_EXPORT", encoding="utf-8")
            (directory / "logs").mkdir()
            (directory / "logs/transforms.jsonl").write_text("DO_NOT_EXPORT", encoding="utf-8")
            lexicon = LexiconSyncStore(directory)
            lexicon.upsert_entry("词语", "ciyu")
            learning = ContinuousLearningStore(directory)
            event = {"type": "commit", "code": "da", "text": "打", "rank": 2}
            learning.ingest_events([event, event])
            with closing(sqlite3.connect(directory / archive.RECEIPTS)) as db, db:
                db.execute("CREATE TABLE IF NOT EXISTS receipts (id TEXT PRIMARY KEY) WITHOUT ROWID")
                db.execute("INSERT INTO receipts VALUES (?)", ("e:" + "a" * 32,))
                db.execute("INSERT INTO receipts VALUES (?)", ("f:" + "b" * 64,))
            UserMemoryStore(directory, lambda: {}).add_pinned("你好", "nihao")
            path = directory / "export.tflearn"
            archive.backup(directory, path)
            self.assertNotIn("DO_NOT_EXPORT", path.read_text(encoding="utf-8"))
            with self.assertRaises(FileExistsError):
                archive.backup(directory, path)
            lexicon.upsert_entry("后来", "houlai")
            current = archive.read_directory(directory)
            new = directory / "restored"
            archive.prepare(directory, new, path)
            self.assertEqual(archive.read_directory(new)[archive.RECEIPTS], current[archive.RECEIPTS])
            self.assertIn("打", ContinuousLearningStore(new).export_bundle()["rime_user_dict_yaml"])
            version, words = LexiconSyncStore(new).export_rime_dict()
            self.assertGreater(version, current[archive.LEXICON]["version"])
            self.assertIn("词语", words)
            self.assertNotIn("后来", words)
            self.assertEqual(UserMemoryStore(new, lambda: {}).get_all()["pinned"][0]["term"], "你好")
            empty = directory / "reset"
            archive.prepare(directory, empty, None)
            self.assertFalse((empty / archive.RECEIPTS).exists())
            self.assertEqual(ContinuousLearningStore(empty).export_bundle()["unigram_boost"], {})
            self.assertEqual(UserMemoryStore(empty, lambda: {}).get_all()["pinned"], [])
            with self.assertRaises(FileExistsError):
                archive.prepare(directory, new, None)
            self.assertEqual(current, archive.read_directory(directory))

    def test_reject_corrupt_or_unexpected_files_before_creation(self):
        with tempfile.TemporaryDirectory() as root:
            directory = Path(root)
            path = directory / "export.tflearn"
            output = directory / "new"
            for files in ({"../config.json": {}}, {"user_memory.json": {"learned": "bad"}},
                          {"user_memory.json": {"pinned": []}}):
                path.write_text(json.dumps({"format": archive.FORMAT, "files": files, "sha256": "wrong"}))
                with self.assertRaises(ValueError):
                    archive.prepare(directory, output, path)
                self.assertFalse(output.exists())
