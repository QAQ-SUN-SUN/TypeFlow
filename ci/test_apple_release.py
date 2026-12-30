"""Apple scheduling, cache and recovery tests. All GitHub operations are synthetic."""
from contextlib import ExitStack
import json
from pathlib import Path
import tempfile
import threading
import unittest
from unittest.mock import patch

import install_mac
import mac_worker as worker
import release
from test_offline_build import request


class AppleReleaseTest(unittest.TestCase):
    def setUp(self):
        stack = ExitStack()
        self.addCleanup(stack.close)
        self.home = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        self.sha = "a" * 40
        self.tag = "v1.2.3"
        self.tags = {}
        stack.enter_context(patch.object(worker, "HOME", self.home))
        stack.enter_context(patch.object(release, "remote_tags", return_value=self.tags))
        stack.enter_context(patch.object(worker, "notify"))
        stack.enter_context(patch.object(worker.traceback, "print_exc"))
        self.run = stack.enter_context(patch.object(worker, "run"))
        self.publish = stack.enter_context(patch.object(release, "publish_platform"))

        self.config = self.home / "build/ci-settings.json"
        self.settings = {"project": "test-project", "bucket": "gs://test-bucket"}
        self.gate = self.home / f"server-{self.tag}-{self.sha}/linux-gate"
        self.check = stack.enter_context(patch.object(worker.cloud_check, "check"))
        self.show = stack.enter_context(patch.object(worker.subprocess, "check_output", return_value=b"pinned"))
        self.releases = stack.enter_context(patch.object(release, "release_list", return_value=[]))
        self.which = stack.enter_context(patch.object(worker.shutil, "which", return_value="/bin/gcloud"))

    def configure(self):
        self.config.parent.mkdir(exist_ok=True)
        self.config.write_text(json.dumps(self.settings))

    def state(self):
        return json.loads((self.home / "apple-tags.json").read_text())[self.tag]

    def new(self):
        worker.initialize_tags()
        self.tags[self.tag] = self.sha

    def test_server_migration_does_not_requeue_apple_history(self):
        self.configure()
        self.tags[self.tag] = self.sha
        old = dict(sha=self.sha, macos=dict(status="published"), ios=dict(status="published"))
        worker.save_tags({self.tag: old})
        worker.initialize_tags()
        worker.poll(self.sha, self.tags, [])
        self.assertEqual(self.state(), dict(old, server=dict(status="baseline")))
        self.check.assert_not_called()
        self.publish.assert_not_called()

    def test_invalid_or_missing_server_settings_leave_apple_independent(self):
        self.new()
        self.config.parent.mkdir()
        with patch.object(worker, "compile_apple"):
            for text in ("{", "[]", '{"project": "test-project", "bucket": "gs://test/path"}'):
                self.config.write_text(text)
                worker.poll(self.sha, self.tags, [])
            self.configure()
            self.which.return_value = None
            worker.poll(self.sha, self.tags, [])
            self.assertEqual(self.state()["server"], {"status": "waiting"})
            self.check.assert_not_called()
            self.assertCountEqual([c.args[0] for c in self.publish.call_args_list], ["ios", "macos"])
            self.which.return_value = "/bin/gcloud"
            worker.poll(self.sha, self.tags, [])
        self.check.assert_called_once_with(self.sha, repo=self.home / "main.git", settings=self.settings)
        self.show.assert_called_once_with(["git", "show", self.sha + ":使用说明.md"], cwd=self.home / "main.git")
        self.assertEqual(self.gate.read_text(), self.sha)
        self.assertEqual((self.gate.parent / release.GUIDE).read_bytes(), b"pinned")
        self.assertEqual(self.state()["server"]["status"], "published")

    def test_server_timeout_does_not_block_apple_or_repeat_charge(self):
        self.new()
        self.configure()
        apple = threading.Barrier(3)
        def fail(*args, **kwargs):
            apple.wait(5)
            raise TimeoutError
        self.check.side_effect = fail
        with patch.object(worker, "compile_apple", side_effect=lambda *args: apple.wait(5)):
            worker.poll(self.sha, self.tags, [])
        self.assertEqual(self.state()["server"]["status"], "failed")
        self.assertCountEqual([c.args[0] for c in self.publish.call_args_list], ["macos", "ios"])
        self.assertEqual(self.gate.read_text(), "started")
        with patch.object(worker.time, "time", return_value=10**10):
            worker.poll(self.sha, self.tags, [])
        self.assertEqual(self.check.call_count, 1)
        self.check.side_effect = None
        worker.poll(self.sha, self.tags, [], ("server", self.tag))
        self.assertEqual(self.check.call_count, 2)
        self.assertEqual(self.state()["server"]["status"], "published")

    def test_server_upload_retry_reuses_successful_gate(self):
        self.new()
        self.configure()
        self.publish.side_effect = ConnectionError
        with self.assertRaises(ConnectionError):
            worker.build_platform("server", self.tag, self.sha, self.sha)
        self.publish.side_effect = None
        self.which.return_value = None
        worker.build_platform("server", self.tag, self.sha, self.sha)
        self.assertEqual(self.check.call_count, 1)
        self.assertEqual(self.publish.call_count, 2)

    def test_existing_server_draft_or_tag_blocks_cloud_without_gate(self):
        self.new()
        self.configure()
        target = "server-" + self.tag
        self.releases.return_value = [dict(tag_name=target, draft=True)]
        with self.assertRaises(ValueError):
            worker.build_platform("server", self.tag, self.sha, self.sha)
        self.releases.return_value = []
        self.tags[target] = self.sha
        with self.assertRaises(ValueError):
            worker.build_platform("server", self.tag, self.sha, self.sha)
        self.check.assert_not_called()
        self.publish.assert_not_called()

    def test_server_rechecks_source_tag_after_cloud_success(self):
        self.new()
        self.configure()
        self.check.side_effect = lambda *args, **kwargs: self.tags.clear()
        with self.assertRaises(ValueError):
            worker.build_platform("server", self.tag, self.sha, self.sha)
        self.publish.assert_not_called()

    def test_installer_copies_reviewed_gate_and_preserves_valid_config(self):
        source = self.home / "checkout"
        ci = source / "ci"
        ci.mkdir(parents=True)
        for name in ("mac_worker.py", "release.py", "cloud_check.py", "cloudbuild.yaml"):
            (ci / name).write_text(name)
        settings = source / "build/ci-settings.json"
        settings.parent.mkdir()
        settings.write_text(json.dumps(dict(self.settings, ignored=True)))
        install_mac.install_files(ci, self.home)
        settings.write_text("{}")
        install_mac.install_files(ci, self.home)
        self.assertEqual(json.loads(self.config.read_text()), self.settings)
        self.assertEqual((self.home / "cloudbuild.yaml").read_text(), "cloudbuild.yaml")
        self.assertEqual((self.home / "cloud_check.py").read_text(), "cloud_check.py")

    def test_baseline_survives_reinstall_and_can_backfill_one_platform(self):
        self.tags[self.tag] = self.sha
        worker.initialize_tags()
        windows = [dict(tag_name=self.tag, draft=False, body="TypeFlow windows v1.2.3")]
        with patch.object(worker, "compile_apple"):
            worker.poll(self.sha, self.tags, windows)
            self.publish.assert_not_called()
            worker.poll(self.sha, self.tags, windows, ("ios", self.tag))
            worker.initialize_tags()
            worker.poll(self.sha, self.tags, windows)
        self.publish.assert_called_once_with("ios", self.tag, self.sha, self.home / f"ios-{self.tag}-{self.sha}")
        self.assertEqual(self.state()["macos"]["status"], "baseline")
        self.tags[self.tag] = "f" * 40
        with self.assertRaises(ValueError):
            worker.poll(self.sha, self.tags, windows, ("macos", self.tag))

    def test_backfill_rejects_existing_combined_or_platform_packages(self):
        self.tags[self.tag] = self.sha
        worker.initialize_tags()
        for tag in (self.tag, "ios-" + self.tag):
            item = dict(tag_name=tag, draft=False, assets=[dict(name=release.APPLE[1])])
            with self.assertRaises(ValueError):
                worker.poll(self.sha, self.tags, [item], ("ios", self.tag))
        self.publish.assert_not_called()

    def test_windows_published_first_and_macos_fails_after_ios_is_live(self):
        self.new()
        live = threading.Event()
        observed = []

        def compile_one(sha, tag, folder, platform):
            if platform == "macos":
                observed.append(live.wait(3))
                raise RuntimeError("Mac build failed")
        self.publish.side_effect = lambda *args: live.set()
        with patch.object(worker, "compile_apple", side_effect=compile_one):
            worker.poll(self.sha, self.tags, [dict(tag_name=self.tag, draft=False, assets=[])])
        self.assertEqual(self.state()["ios"]["status"], "published")
        self.assertEqual(self.state()["macos"]["status"], "failed")
        self.assertEqual(observed, [True])
        with patch.object(worker, "compile_apple") as build:
            worker.poll(self.sha, self.tags, [])
            build.assert_not_called()
            worker.poll(self.sha, self.tags, [], ("macos", self.tag))
            build.assert_called_once()
        self.assertEqual([c.args[0] for c in self.publish.call_args_list], ["ios", "macos"])

    def test_windows_draft_does_not_hold_apple_builds(self):
        self.new()
        windows = dict(tag_name=self.tag, draft=True,
                       body=release.PLATFORM_PREFIX + json.dumps(
                           dict(platform="windows", tag=self.tag, sha=self.sha)))
        with patch.object(worker, "compile_apple"):
            worker.poll(self.sha, self.tags, [windows])
        self.assertEqual({c.args[0] for c in self.publish.call_args_list}, {"ios", "macos"})

    def test_interrupted_upload_does_not_repeat_published_platform(self):
        self.new()
        self.publish.side_effect = ConnectionError("lost reply")
        with patch.object(worker, "compile_apple"):
            worker.poll(self.sha, self.tags, [])
            self.publish.side_effect = None
            self.publish.reset_mock()
            releases = [dict(tag_name="macos-" + self.tag, draft=False),
                        dict(tag_name="ios-" + self.tag, draft=True, body=release.PLATFORM_PREFIX)]
            with patch.object(worker.time, "time", return_value=10**10):
                worker.poll(self.sha, self.tags, releases)
        self.assertEqual(self.state()["macos"]["status"], "existing")
        self.assertEqual(self.state()["ios"]["status"], "published")
        self.assertEqual(self.publish.call_count, 1)

    def test_legacy_queue_and_combined_release_are_not_automatically_republished(self):
        self.new()
        draft = request(True)
        job = dict(release.parse_request(draft), from_tag=True)
        draft["body"] = release.PREFIX + json.dumps(job)
        with patch.object(worker, "compile_apple") as build:
            worker.process(draft, self.sha)
            worker.poll(self.sha, self.tags, [draft])
            worker.poll(self.sha, self.tags, [dict(tag_name=self.tag, draft=False,
                                                   assets=[dict(name=release.APPLE[0])])])
            build.assert_not_called()

    def test_recheck_after_build_stops_on_tag_move(self):
        self.new()
        with patch.object(worker, "compile_apple", side_effect=lambda *args: self.tags.clear()):
            with self.assertRaises(ValueError):
                worker.build_platform("ios", self.tag, self.sha, self.sha)
        self.publish.assert_not_called()
        self.assertEqual(sum(call.args[1] == "merge-base" for call in self.run.call_args_list), 2)

    def test_ipa_needs_no_desktop_tooling_and_cache_tamper_is_rejected(self):
        folder = self.home / "ios"
        def fake(*args, **kwargs):
            if args[0] == "bash":
                self.assertEqual(args[1], "ios/scripts/build_unsigned_ipa.sh")
                tree = kwargs["cwd"]
                (tree / "ios/dist").mkdir(parents=True)
                (tree / "ios/dist" / release.APPLE[1]).write_bytes(b"ipa")
                (tree / "使用说明.md").write_bytes(b"guide")
        self.run.side_effect = fake
        worker.compile_apple(self.sha, self.tag, folder, "ios")
        self.assertFalse(any(c.args[0] == "swift" for c in self.run.call_args_list))
        self.run.reset_mock()
        worker.compile_apple(self.sha, self.tag, folder, "ios")
        (folder / release.APPLE[1]).write_bytes(b"changed")
        with self.assertRaises(ValueError):
            worker.compile_apple(self.sha, self.tag, folder, "ios")
        self.run.assert_not_called()
