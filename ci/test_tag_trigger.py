"""Local repositories and synthetic releases only. No network or cloud account required."""
from contextlib import ExitStack
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import mac_worker
import release
import watch_tags
import windows_queue
from test_offline_build import request


class TagTriggerTest(unittest.TestCase):
    def setUp(self):
        stack = ExitStack()
        self.addCleanup(stack.close)
        self.root = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        self.path = self.root / "state.json"

    def test_offline_new_tags_only_once(self):
        remote = {"v0.1.0": "a" * 40}
        with patch.object(watch_tags, "remote_tags", return_value=remote), \
                patch.object(watch_tags, "releases", return_value={"v1.0.0"}), \
                patch.object(watch_tags, "enqueue") as queue:
            watch_tags.poll(self.path, init=True)
            remote.update({"v1.0.0": "b" * 40, "v1.1.0": "c" * 40})
            watch_tags.poll(self.path, init=True)
            original = self.path.read_bytes()
            watch_tags.poll(self.path, dry_run=True)
            self.assertEqual(original, self.path.read_bytes())
            queue.assert_not_called()
            watch_tags.poll(self.path)
            watch_tags.poll(self.path)
            remote["v1.1.0"] = "d" * 40
            watch_tags.poll(self.path)
            queue.assert_called_once_with("v1.1.0", tagged_sha="c" * 40, publish=True)

    def test_retries_bounded_and_retarget_blocked(self):
        remote = {}
        with patch.object(watch_tags, "remote_tags", return_value=remote), \
                patch.object(watch_tags, "releases", return_value=set()), \
                patch.object(watch_tags, "enqueue", side_effect=RuntimeError) as queue, \
                patch.object(watch_tags.traceback, "print_exc"), patch.object(watch_tags.time, "time") as clock:
            watch_tags.poll(self.path, init=True)
            remote["v1.1.1"] = "a" * 40
            for i in range(3):
                clock.return_value = 3700 * i
                with self.assertRaises(RuntimeError):
                    watch_tags.poll(self.path)
                watch_tags.poll(self.path)
            clock.return_value = 50000
            watch_tags.poll(self.path)
            self.assertEqual(queue.call_count, 3)
            remote["v1.1.1"] = "e" * 40
            with self.assertRaises(ValueError):
                watch_tags.poll(self.path, retry="v1.1.1")
            remote["v1.1.1"] = "a" * 40
            queue.side_effect = None
            watch_tags.poll(self.path, retry="v1.1.1")
            self.assertEqual(json.loads(self.path.read_text())["v1.1.1"]["status"], "queued")

    def test_real_git_push_and_delayed_build(self):
        # Use a real local Git remote so peeling and ancestry are not simulated.
        remote = self.root / "remote.git"
        clone = self.root / "worker"
        clone.mkdir()

        def git(*args):
            return subprocess.check_output(["git", "-c", "user.name=CI", "-c", "user.email=ci@example.invalid",
                                            "-c", "commit.gpgSign=false", "-c", "tag.gpgSign=false", *args],
                                           cwd=self.root, text=True).strip()

        git("init", "-q", "--bare", "-b", "main", str(remote))
        git("init", "-q", "-b", "main")
        git("init", "-q", str(clone))
        git("commit", "-qm", "release", "--allow-empty")
        sha = git("rev-parse", "HEAD")
        git("tag", "-a", "v1.2.3", "-m", "test")
        git("tag", "v1.2.4")
        git("tag", "v1.2.3-preview")
        git("commit", "-qm", "later", "--allow-empty")
        git("switch", "-qc", "pr")
        git("commit", "-qm", "unmerged", "--allow-empty")
        other = git("rev-parse", "HEAD")
        git("tag", "v1.2.5")
        git("push", "-q", str(remote), "main", "--tags")
        for name in release.WIN:
            (self.root / name).write_bytes(b"fake")
        with patch.object(release, "URL", str(remote)), patch.object(windows_queue, "URL", str(remote)), \
                patch.object(windows_queue, "ROOT", clone), patch.object(windows_queue, "releases", return_value=set()), \
                patch.object(windows_queue, "prepare", return_value=(self.root, {})) as build, \
                patch.object(windows_queue, "check") as check, patch.object(windows_queue, "gh", return_value="") as gh:
            self.assertEqual(release.remote_tags(), {"v1.2.3": sha, "v1.2.4": sha, "v1.2.5": other})
            with self.assertRaises(subprocess.CalledProcessError):
                windows_queue.enqueue("v1.2.5", tagged_sha=other, publish=True)
            with self.assertRaises(ValueError):
                windows_queue.enqueue("v1.2.4", publish=False)
            build.assert_not_called()
            windows_queue.enqueue("v1.2.3", tagged_sha=sha, publish=True)
            build.assert_called_once_with("v1.2.3", sha)
            check.assert_called_once_with(sha)
            args = gh.call_args.args
            self.assertIn("--verify-tag", args)
            self.assertIn("--draft", args)
            body = json.loads(args[args.index("--notes") + 1].removeprefix(release.PREFIX))
            self.assertTrue(body["from_tag"] and body["publish"])
            self.assertEqual(body["sha"], sha)

    def test_mac_rechecks_existing_tag_before_publishing(self):
        draft = request(True)
        job = dict(release.parse_request(draft), from_tag=True)
        draft["body"] = release.PREFIX + json.dumps(job)
        self.assertEqual(release.parse_request(draft), job)
        with patch.object(release, "remote_tags", return_value={job["tag"]: job["sha"]}):
            release.verify_job_tag(job)
        for changed in ({}, {job["tag"]: "0" * 40}):
            with patch.object(release, "remote_tags", return_value=changed), \
                    patch.object(mac_worker, "run"), patch.object(mac_worker, "compile_apple") as build:
                with self.assertRaises(ValueError):
                    mac_worker.process(draft, job["sha"])
                build.assert_not_called()

    def test_changed_tag_stops_before_cloud_or_release(self):
        sha = "a" * 40
        tag = "v1.2.3"
        for change_after_build in (True, False):
            snapshots = [{tag: sha}, {}, {}] if change_after_build else [{tag: sha}, {tag: sha}, {}]
            with patch.object(release, "remote_tags", side_effect=snapshots), \
                    patch.object(windows_queue, "fetch_main", return_value=sha), \
                    patch.object(windows_queue, "releases", return_value=set()), \
                    patch.object(windows_queue.subprocess, "run"), \
                    patch.object(windows_queue, "prepare", return_value=(self.root, {})), \
                    patch.object(windows_queue, "digest", return_value="b" * 64), \
                    patch.object(windows_queue, "check") as check, patch.object(windows_queue, "gh") as gh:
                with self.assertRaises(ValueError):
                    windows_queue.enqueue(tag, tagged_sha=sha, publish=True)
                self.assertEqual(check.call_count, int(not change_after_build))
                gh.assert_not_called()


if __name__ == "__main__":
    unittest.main()
