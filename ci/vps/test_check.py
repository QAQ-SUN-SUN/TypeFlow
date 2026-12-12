"""Controller regression tests with synthetic files, no GitHub or systemd access."""
import io
import subprocess
import tarfile
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
from zipfile import ZipFile

import check


class ControllerTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.state = state = Path(tmp.name)
        self.enterContext(patch.multiple(
            check, STATE=state, SOURCE=state / "source", RUNS=state / "runs",
            LATEST=state / "latest", LOG=state / "worker.log",
        ))
        self.sha = "1" * 40
        self.worker_fails = self.bad_config = self.fail_report = self.symlink = False
        self.starts = 0
        self.reports = []
        self.enterContext(patch.object(check, "run", side_effect=self.command))

    def command(self, *args, **kwargs):
        if args[:2] == ("git", "ls-remote"):
            return f"{self.sha}\trefs/heads/main"
        if args[:2] == ("git", "clone"):
            return
        if args[0] == "git" and args[3] == "rev-parse":
            return self.sha
        if args[0] == "git" and args[3] == "archive":
            with tarfile.open(args[5], "w") as tar:
                for name in check.FILES | {"config.json", "test_private.py"}:
                    entry = tarfile.TarInfo("server/" + name)
                    if self.symlink:
                        entry.type = tarfile.SYMTYPE
                        entry.linkname = "/etc/passwd"
                    data = b'{"profiles":[]}' if not self.bad_config else b'{"access_token":"fixture"}'
                    entry.size = len(data)
                    tar.addfile(entry, io.BytesIO(data))
            return
        if args[0] == "systemctl":
            self.starts += 1
            check.LOG.write_text("Ran 1 test in 0.1s\n")
            if self.worker_fails:
                raise subprocess.CalledProcessError(1, args)
            return
        if args[0] == "gh":
            if self.fail_report:
                raise subprocess.TimeoutExpired(args, 25)
            self.reports.append(next(x for x in args if x.startswith("state=")))
            return
        if args[0] == "sha256sum":
            return subprocess.check_output(args, **kwargs)
        self.fail(f"Unexpected command {args[0]}")

    def test_skip_and_retry_status(self):
        self.fail_report = True
        self.assertFalse(check.main())
        self.fail_report = False
        self.assertTrue(check.main())
        self.assertTrue(check.main())
        self.assertEqual(self.starts, 1)
        self.assertEqual(self.reports, ["state=success"])
        with ZipFile(next(check.LATEST.glob("*.zip"))) as bundle:
            self.assertEqual(set(bundle.namelist()), {"server/" + f for f in check.FILES})

    def test_failure_and_manual_retest(self):
        self.worker_fails = True
        self.assertFalse(check.main())
        self.assertFalse(check.main())
        self.assertEqual(self.starts, 1)
        self.assertFalse(list(check.LATEST.glob("*.zip")))
        self.worker_fails = False
        (self.state / "retest").touch()
        self.assertTrue(check.main())
        self.assertEqual(self.reports, ["state=failure", "state=success"])

    def test_invalid_config_and_retention(self):
        self.bad_config = True
        for i in range(7):
            self.sha = str(i) * 40
            self.assertFalse(check.main())
        self.assertEqual(len(list(check.RUNS.iterdir())), 5)
        self.assertEqual(self.reports, ["state=failure"] * 7)
        self.assertFalse(list(check.RUNS.rglob("*.zip")))

    def test_reject_links_before_start(self):
        self.symlink = True
        with self.assertRaises(ValueError):
            check.main()
        self.assertEqual(self.starts, 0)
        self.assertFalse(self.reports)
