"""Exercise the skill against the release producer's own metadata, without network access."""
import hashlib
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import release
from test_offline_build import request

SCRIPT = Path(__file__).resolve().parents[1] / ".agents/skills/typeflow-gcp-release/scripts/check_release.py"
spec = importlib.util.spec_from_file_location("check_release", SCRIPT)
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)


class ReleaseInspectionTest(unittest.TestCase):
    def setUp(self):
        self.item = request(True)
        self.tag, self.sha = self.item["tag_name"], self.item["target_commitish"]
        self.tags = {self.tag: self.sha}
        self.pages = [[], [self.item]]
        self.files = {}
        self.calls = []
        for replacement in (patch.object(release, "remote_tags", return_value=self.tags),
                            patch.object(check, "api", side_effect=self.api)):
            replacement.start()
            self.addCleanup(replacement.stop)

    def api(self, path, *options):
        self.calls.append(path)
        if path == release.API + "?per_page=100":
            self.assertIn("--paginate", options)
            self.assertIn("--slurp", options)
            return json.dumps(self.pages).encode()
        return self.files[path]

    def put(self, name, data):
        rows = self.item["assets"]
        row = next((a for a in rows if a["name"] == name), None)
        if row is None:
            row = dict(id=len(rows) + 1, name=name, state="uploaded")
            rows.append(row)
        row.update(size=len(data), digest="sha256:" + hashlib.sha256(data).hexdigest())
        self.files[f"{release.API}/assets/{row['id']}"] = data

    def publish(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            for name in (*release.APPLE, release.GUIDE):
                (folder / name).write_bytes(name.encode())
            release.metadata(folder, self.item, release.parse_request(self.item))
            for name in (*release.APPLE, release.GUIDE, *release.META):
                path = folder / name
                self.put(path.name, path.read_bytes())
        self.item.update(draft=False, prerelease=False)

    def test_distinguishes_unseen_tag_and_draft(self):
        self.pages = [[]]
        self.tags.clear()
        self.assertEqual(check.inspect(self.tag)["status"], "not_visible")
        self.tags[self.tag] = self.sha
        self.assertEqual(check.inspect(self.tag)["status"], "tag_only")
        self.item["body"] = "manual draft"
        self.pages.append([self.item])
        self.assertEqual(check.inspect(self.tag)["status"], "draft")
        with self.assertRaises(ValueError):
            check.inspect(self.tag, self.sha)

    def test_checks_queue_and_moved_tag(self):
        job = dict(release.parse_request(self.item), from_tag=True)
        self.item["body"] = release.PREFIX + json.dumps(job)
        result = check.inspect(self.tag)
        self.assertEqual((result["status"], result["queued_sha"]), ("queued", self.sha))
        self.assertTrue(result["auto_publish"])
        self.tags[self.tag] = "f" * 40
        with self.assertRaises(ValueError):
            check.inspect(self.tag)

    def test_manual_queue_and_duplicate_release(self):
        self.tags.clear()
        self.item = request(False)
        self.pages = [[self.item]]
        self.assertFalse(check.inspect(self.tag)["auto_publish"])
        self.pages.append([self.item])
        with self.assertRaises(ValueError):
            check.inspect(self.tag)

    def test_verifies_only_metadata_and_rechecks_tag(self):
        self.publish()
        self.assertEqual(check.inspect(self.tag, self.sha)["status"], "verified")
        self.assertEqual(len(self.calls), 3)
        with patch.object(release, "remote_tags", side_effect=[self.tags, {}]):
            with self.assertRaisesRegex(ValueError, "moved"):
                check.inspect(self.tag, self.sha)

    def test_wrong_sha_prerelease_and_incomplete_release(self):
        self.publish()
        with self.assertRaises(ValueError):
            check.inspect(self.tag, "f" * 40)
        self.item["prerelease"] = True
        with self.assertRaises(ValueError):
            check.inspect(self.tag, self.sha)
        self.item["prerelease"] = False
        self.item["assets"].pop()
        self.assertEqual(check.inspect(self.tag)["status"], "published")
        with self.assertRaisesRegex(ValueError, "eight"):
            check.inspect(self.tag, self.sha)

    def test_corrupt_metadata_or_changed_binary(self):
        self.publish()
        endpoint = f"{release.API}/assets/{self.item['assets'][-1]['id']}"
        original = self.files[endpoint]
        self.files[endpoint] = b"tampered"
        with self.assertRaisesRegex(ValueError, "digest"):
            check.inspect(self.tag, self.sha)
        self.files[endpoint] = original
        self.item["assets"][0]["digest"] = "sha256:" + "e" * 64
        with self.assertRaisesRegex(ValueError, "SHA256SUMS"):
            check.inspect(self.tag, self.sha)

    def test_manifest_must_match_even_with_valid_checksums(self):
        self.publish()
        invalid = dict(schema_version=1, repo="other", release_tag=self.tag, latest_version=self.tag[1:])
        self.put(release.META[0], json.dumps(invalid).encode())
        lines = [a["digest"][7:] + "  " + a["name"] for a in self.item["assets"]
                 if a["name"] != release.META[1]]
        self.put(release.META[1], "\n".join(lines).encode())
        with self.assertRaisesRegex(ValueError, "Manifest"):
            check.inspect(self.tag, self.sha)


if __name__ == "__main__":
    unittest.main()
