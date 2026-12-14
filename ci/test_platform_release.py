"""Offline checks for split drafts, publication and cloud retries."""
from contextlib import ExitStack
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import release
from test_offline_build import asset, request
import windows_queue


class PlatformReleaseTest(unittest.TestCase):
    tag = "v1.2.3"
    sha = "a" * 40
    dll = {"tsf_dll_sha256": "b" * 64}

    def setUp(self):
        stack = ExitStack()
        self.addCleanup(stack.close)
        self.folder = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        for name in (*release.WIN, *release.APPLE, release.GUIDE):
            (self.folder / name).write_bytes(name.encode())
        self.tags = {self.tag: self.sha}
        self.items = {}
        self.published = {}
        self.uploads = []
        self.interrupt = False
        stack.enter_context(patch.object(release, "remote_tags", return_value=self.tags))
        stack.enter_context(patch.object(release, "gh", side_effect=self.github))
        stack.enter_context(patch.object(windows_queue, "ROOT", self.folder))
        stack.enter_context(patch.object(windows_queue, "remote_tags", return_value=self.tags))

    def github(self, *args):
        if args[:2] == ("api", "--paginate"):
            return json.dumps([list(self.items.values())])
        if args[:2] == ("release", "upload"):
            draft = self.items[args[2]]
            self.assertTrue(draft["draft"])
            for path in args[3:-2]:
                self.uploads.append(path.name)
                draft["assets"].append(dict(asset(path.name, release.digest(path)), size=path.stat().st_size))
                if self.interrupt:
                    self.interrupt = False
                    raise RuntimeError("lost connection")
            return ""
        fields = dict(a.split("=", 1) for a in args if isinstance(a, str) and "=" in a)
        if "POST" in args:
            self.assertEqual(fields["draft"], "true")
            tag = fields["tag_name"]
            self.assertNotIn(tag, self.items)
            self.items[tag] = dict(fields, id=len(self.items) + 1, draft=True, assets=[], created_at="2026-01-01")
            return json.dumps(self.items[tag])
        draft = next(r for r in self.items.values() if args[1] == release.API + "/" + str(r["id"]))
        if "PATCH" in args:
            self.assertEqual(fields["draft"], "false")
            tag = draft["tag_name"]
            draft.update(draft=False, body=fields["body"])
            self.tags.setdefault(tag, self.sha)
            self.published[tag] = fields["make_latest"]
        return json.dumps(draft)

    def publish(self, platform="windows"):
        return release.publish_platform(platform, self.tag, self.sha, self.folder, dll=self.dll)

    def test_platforms_publish_in_any_order(self):
        for platform in ("ios", "windows", "macos", "server"):
            current = self.publish(platform)
            target = release.platform_tag(platform, self.tag)
            self.assertEqual(self.published[target], "true" if platform == "windows" else "false")
            names = set(release.PACKAGES[platform] + (release.GUIDE,) + release.META)
            self.assertEqual({a["name"] for a in current["assets"]}, names)
            manifest = json.loads((self.folder / release.META[0]).read_text())
            self.assertEqual(list(manifest["platforms"]), [platform])
            self.assertEqual(manifest["platform"], platform)
            self.assertEqual(manifest["commit_sha"], self.sha)
            self.assertEqual(manifest["release_tag"], target)
            self.assertEqual(manifest["latest_version"], self.tag[1:])
            for row in manifest["platforms"][platform].get("assets", {}).values():
                self.assertTrue(row["url"].endswith("/" + target + "/" + row["name"]))
            sums = (self.folder / release.META[1]).read_text().splitlines()
            self.assertEqual(sums, [release.digest(self.folder / n) + "  " + n
                                    for n in sorted(names - {release.META[1]})])
            with self.assertRaises(ValueError):
                self.publish(platform)

    def test_latest_stays_on_newer_windows(self):
        self.items["v1.10.0"] = dict(id=123, tag_name="v1.10.0", draft=False)
        self.publish()
        self.assertEqual(self.published[self.tag], "false")

    def test_resume_never_overwrites(self):
        self.interrupt = True
        with self.assertRaises(RuntimeError):
            self.publish()
        first = self.items[self.tag]["assets"][0]
        old = first.copy()
        for change in (dict(size=0), dict(digest="sha256:" + "0" * 64)):
            first.update(change)
            with self.assertRaises(ValueError):
                self.publish()
            first.update(old)
        self.publish()
        self.assertEqual(len(self.uploads), len(set(self.uploads)))

    def test_ref_conflict_and_unrelated_draft(self):
        self.tags["ios-" + self.tag] = "0" * 40
        with self.assertRaises(ValueError):
            self.publish("ios")
        self.items[self.tag] = request(True)
        with self.assertRaises(ValueError):
            self.publish()
        self.assertFalse(self.uploads)

    def test_resume_authorized_legacy_only(self):
        old = request(True)
        self.items[self.tag] = old
        job = release.parse_request(old)
        with patch.object(windows_queue, "checked_main") as main, \
                patch.object(windows_queue.subprocess, "check_output", return_value=b"pinned") as show:
            with self.assertRaises(ValueError):
                windows_queue.resume_windows(self.tag)
            old["body"] = release.PREFIX + json.dumps(dict(job, from_tag=True))
            windows_queue.resume_windows(self.tag)
            main.assert_called_once_with(self.tag, self.sha)
            self.assertEqual(show.call_args.args[0][-1], self.sha + ":使用说明.md")
            self.assertEqual(set(self.uploads), {release.GUIDE, *release.META})
            self.assertEqual(self.published[self.tag], "true")

    def test_existing_server_draft_without_local_gate_does_not_rebill(self):
        target = "server-" + self.tag
        self.items[target] = dict(tag_name=target, draft=True)
        with patch.object(windows_queue, "check") as check, \
                patch.object(windows_queue.subprocess, "check_output", return_value=b"guide"):
            with self.assertRaises(ValueError):
                windows_queue.run_platform("server", self.tag, self.sha)
            check.assert_not_called()

    def test_cached_windows_build_survives_interrupted_upload(self):
        def prepare(tag, sha, output):
            output.mkdir(parents=True)
            for name in (*release.WIN, release.GUIDE):
                (output / name).write_bytes(name.encode())
            return output, self.dll

        with patch.object(windows_queue, "prepare", side_effect=prepare) as build, \
                patch.object(windows_queue, "check") as check:
            self.interrupt = True
            with self.assertRaises(RuntimeError):
                windows_queue.run_platform("windows", self.tag, self.sha)
            windows_queue.run_platform("windows", self.tag, self.sha, retry=True)
            build.assert_called_once()
            check.assert_not_called()
            self.assertEqual(self.published[self.tag], "true")

    def test_no_duplicate_cloud_after_failed_publish(self):
        with patch.object(windows_queue, "check") as check, \
                patch.object(windows_queue.subprocess, "check_output", return_value=b"guide"):
            self.interrupt = True
            with self.assertRaises(RuntimeError):
                windows_queue.run_platform("server", self.tag, self.sha)
            windows_queue.run_platform("server", self.tag, self.sha, retry=True)
            check.assert_called_once_with(self.sha)

    def test_no_automatic_cloud_retry_on_timeout(self):
        with patch.object(windows_queue, "check", side_effect=TimeoutError) as check, \
                patch.object(windows_queue.subprocess, "check_output", return_value=b"guide"):
            with self.assertRaises(TimeoutError):
                windows_queue.run_platform("server", self.tag, self.sha)
            with self.assertRaises(ValueError):
                windows_queue.run_platform("server", self.tag, self.sha)
            check.assert_called_once_with(self.sha)
            check.side_effect = None
            windows_queue.run_platform("server", self.tag, self.sha, retry=True)
            self.assertEqual(check.call_count, 2)


if __name__ == "__main__":
    unittest.main()
