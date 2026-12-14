"""Local repositories and synthetic releases only. No network or cloud account required."""
from contextlib import ExitStack
import json
from pathlib import Path
import subprocess
import tempfile
import threading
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
        self.ready = stack.enter_context(patch.object(watch_tags, "server_ready", return_value=True))

    def test_offline_new_tags_only_once(self):
        remote = {"v0.1.0": "a" * 40}
        with patch.object(watch_tags, "remote_tags", return_value=remote), \
                patch.object(watch_tags, "release_list", return_value=[dict(tag_name="v1.0.0", draft=True, body=release.PREFIX)]), \
                patch.object(watch_tags, "checked_main"), \
                patch.object(watch_tags, "run_platform") as queue:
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
            self.assertEqual(queue.call_count, 2)
            for platform in watch_tags.PLATFORMS:
                queue.assert_any_call(platform, "v1.1.0", "c" * 40, retry=False)

    def test_retries_bounded_and_retarget_blocked(self):
        remote = {}
        with patch.object(watch_tags, "remote_tags", return_value=remote), \
                patch.object(watch_tags, "release_list", return_value=[]), \
                patch.object(watch_tags, "checked_main"), \
                patch.object(watch_tags, "run_platform", side_effect=RuntimeError) as queue, \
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
            self.assertEqual(queue.call_count, 6)
            remote["v1.1.1"] = "e" * 40
            with self.assertRaises(ValueError):
                watch_tags.poll(self.path, retry="v1.1.1", platform="server")
            remote["v1.1.1"] = "a" * 40
            queue.side_effect = None
            watch_tags.poll(self.path, retry="v1.1.1", platform="server")
            state = json.loads(self.path.read_text())["v1.1.1"]
            self.assertEqual(state["server"]["status"], "published")
            self.assertEqual(state["windows"]["status"], "failed")

    def test_independent_parallel_tasks_and_legacy_state(self):
        barrier = threading.Barrier(2)

        def build(platform, tag, sha, retry):
            barrier.wait(timeout=3)
            if platform == "windows":
                raise RuntimeError("native build failed")

        old = {f"v1.0.{i}": dict(status=status, sha="a" * 40) for i, status in
               enumerate(("queued", "running", "existing", "baseline", "failed"))}
        self.path.write_text(json.dumps(old))
        tags = {tag: row["sha"] for tag, row in old.items()}
        tags["v2.0.0"] = "b" * 40
        with patch.object(watch_tags, "remote_tags", return_value=tags), \
                patch.object(watch_tags, "release_list", return_value=[]), \
                patch.object(watch_tags, "checked_main"), patch.object(watch_tags.traceback, "print_exc"), \
                patch.object(watch_tags, "run_platform", side_effect=build) as run:
            with self.assertRaises(RuntimeError):
                watch_tags.poll(self.path)
            self.assertEqual(run.call_count, 2)
            state = json.loads(self.path.read_text())
            current = state.pop("v2.0.0")
            self.assertEqual(old, state)
            self.assertEqual(current["server"]["status"], "published")
            self.assertEqual(current["windows"]["status"], "failed")
            run.side_effect = None
            watch_tags.poll(self.path, retry="v2.0.0", platform="windows")
            self.assertEqual(run.call_count, 3)
            run.assert_called_with("windows", "v2.0.0", "b" * 40, retry=True)

    def test_missing_cloud_config_only_defers_server(self):
        self.path.write_text("{}")
        tag = "v1.0.0"
        tags = {tag: "b" * 40}
        with patch.object(watch_tags, "remote_tags", return_value=tags), \
                patch.object(watch_tags, "release_list", return_value=[]), \
                patch.object(watch_tags, "checked_main"), patch.object(watch_tags, "run_platform") as run:
            self.ready.return_value = False
            watch_tags.poll(self.path)
            run.assert_called_once_with("windows", tag, tags[tag], retry=False)
            self.assertEqual(json.loads(self.path.read_text())[tag]["server"], {"status": "new"})
            self.ready.return_value = True
            watch_tags.poll(self.path)
            run.assert_called_with("server", tag, tags[tag], retry=False)
            self.assertEqual(run.call_count, 2)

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
                patch.object(windows_queue, "ROOT", clone):
            self.assertEqual(release.remote_tags(), {"v1.2.3": sha, "v1.2.4": sha, "v1.2.5": other})
            self.assertEqual(release.remote_tags("v1.2.3"), {"v1.2.3": sha})
            with self.assertRaises(subprocess.CalledProcessError):
                windows_queue.checked_main("v1.2.5", other)
            with self.assertRaises(ValueError):
                windows_queue.enqueue("v1.2.4", publish=False)
            windows_queue.checked_main("v1.2.3", sha)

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
        with patch.object(release, "remote_tags", side_effect=[{tag: sha}, {}]), \
                patch.object(windows_queue, "ROOT", self.root), patch.object(windows_queue, "guide"), \
                patch.object(windows_queue, "check") as check, patch.object(windows_queue, "gh") as gh:
            with self.assertRaises(ValueError):
                windows_queue.run_platform("server", tag, sha)
            check.assert_not_called()
            gh.assert_not_called()


if __name__ == "__main__":
    unittest.main()
