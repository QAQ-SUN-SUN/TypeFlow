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

    def publish_platform(self, platform):
        target = release.platform_tag(platform, self.tag)
        self.tags[target] = self.sha
        self.item.update(tag_name=target, draft=False, prerelease=False, assets=[])
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            for name in (*release.PACKAGES[platform], release.GUIDE):
                (folder / name).write_bytes(name.encode())
            job = dict(tag=self.tag, sha=self.sha, dll={"tsf_dll_sha256": "e" * 64, "tsf_x86_dll_sha256": "f" * 64})
            release.metadata(folder, self.item, job, platform)
            for name in (*release.PACKAGES[platform], release.GUIDE, *release.META):
                self.put(name, (folder / name).read_bytes())

    def test_published_manifests_feed_host_at_different_versions(self):
        module = Path(__file__).resolve().parents[1] / "server/update_manager.py"
        host_spec = importlib.util.spec_from_file_location("update_manager", module)
        host = importlib.util.module_from_spec(host_spec)
        host_spec.loader.exec_module(host)
        versions = {"ios": "0.9.0", "server": "0.8.9", "macos": "0.9.1", "windows": "0.9.2"}
        rows, manifests = [], {}
        for index, (platform, version) in enumerate(versions.items()):
            self.tag, self.sha = "v" + version, str(index) * 40
            self.publish_platform(platform)
            tag = self.item["tag_name"]
            for asset in self.item["assets"]:
                url = f"https://github.com/{release.REPO}/releases/download/{tag}/{asset['name']}"
                asset["browser_download_url"] = url
                if asset["name"] == release.META[0]:
                    manifests[url] = json.loads(self.files[f"{release.API}/assets/{asset['id']}"])
            rows.append(dict(self.item, body="notes " + tag, tarball_url="source/" + tag))

        def fetch(url, headers, timeout):
            return rows if url.startswith("https://api.github.com/") else manifests[url]

        manager = host.UpdateManager(http_get_json=fetch)
        for index, (platform, version) in enumerate(versions.items()):
            with self.subTest(platform=platform):
                tag = release.platform_tag(platform, "v" + version)
                result = manager.check_update(platform, "0.8.0")
                self.assertTrue(result["has_update"])
                self.assertEqual(result["latest_version"], version)
                self.assertEqual(result["release_tag"], tag)
                self.assertEqual(result["release_notes"], "notes " + tag)
                self.assertEqual(result["commit_sha"], str(index) * 40)
                if platform == "server":
                    self.assertEqual(result["download_url"], "source/" + tag)
                else:
                    package = release.PACKAGES[platform][0]
                    self.assertTrue(result["download_url"].endswith(f"/{tag}/{package}"))
                    self.assertEqual(result["sha256"], hashlib.sha256(package.encode()).hexdigest())
                if platform == "windows":
                    tsf = result["assets"]["tsf_package"]
                    self.assertEqual(tsf["tsf_dll_sha256"], "e" * 64)
                    self.assertEqual(tsf["tsf_x86_dll_sha256"], "f" * 64)

    def test_verifies_each_platform_without_other_releases(self):
        for platform in release.PACKAGES:
            with self.subTest(platform=platform):
                self.publish_platform(platform)
                result = check.inspect(self.tag, self.sha, platform)
                self.assertEqual(result["status"], "verified")
                self.assertEqual(result["tag"], release.platform_tag(platform, self.tag))
                self.assertEqual(result["visible_assets"], len(release.PACKAGES[platform]) + 3)
                self.assertEqual(result["source_sha"], self.sha)
                self.item["assets"].pop()
                with self.assertRaisesRegex(ValueError, "assets"):
                    check.inspect(self.tag, self.sha, platform)

    def test_platform_draft_and_missing_sibling(self):
        target = release.platform_tag("ios", self.tag)
        job = dict(tag=self.tag, sha=self.sha, platform="ios")
        self.item.update(tag_name=target, assets=[], body=release.PLATFORM_PREFIX + json.dumps(job))
        self.assertEqual(check.inspect(self.tag, platform="ios")["status"], "platform_draft")
        self.assertEqual(check.inspect(self.tag, platform="macos")["status"], "not_visible")
        self.item["target_commitish"] = "e" * 40
        with self.assertRaisesRegex(ValueError, "draft"):
            check.inspect(self.tag, platform="ios")

    def test_platform_commit_and_tag_integrity(self):
        self.publish_platform("server")
        target = self.item["tag_name"]
        self.tags[target] = "f" * 40
        with self.assertRaisesRegex(ValueError, "disagree"):
            check.inspect(self.tag, self.sha, "server")
        self.tags[target] = self.sha
        with patch.object(release, "remote_tags", side_effect=[self.tags, self.tags, self.tags, {}]):
            with self.assertRaisesRegex(ValueError, "moved"):
                check.inspect(self.tag, self.sha, "server")
        endpoint = f"{release.API}/assets/{self.item['assets'][-2]['id']}"
        original = json.loads(self.files[endpoint])
        for field, value in (("platform", "windows"), ("release_tag", self.tag),
                             ("commit_sha", "d" * 40), ("platforms", {"server": {}, "ios": {}})):
            with self.subTest(field=field):
                self.put(release.META[0], json.dumps({**original, field: value}).encode())
                lines = [a["digest"][7:] + "  " + a["name"] for a in self.item["assets"]
                         if a["name"] != release.META[1]]
                self.put(release.META[1], "\n".join(lines).encode())
                with self.assertRaisesRegex(ValueError, "Manifest"):
                    check.inspect(self.tag, self.sha, "server")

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
