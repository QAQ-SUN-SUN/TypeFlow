import hashlib
import json
from pathlib import Path
import plistlib
import tarfile
import tempfile
import unittest
import xml.etree.ElementTree as ET
from unittest.mock import patch

import cloud_check
import install_mac
import mac_worker
import release


def asset(name, sha):
    return dict(name=name, digest="sha256:" + sha, size=10, state="uploaded")


def request(publish=False):
    job = dict(sha="a" * 40, tag="v1.2.3", publish=publish,
               dll={"tsf_dll_sha256": "b" * 64}, windows={name: "c" * 64 for name in release.WIN})
    return dict(id=101, draft=True, tag_name=job["tag"], created_at="2026-01-01T00:00:00Z",
                target_commitish=job["sha"], body=release.PREFIX + json.dumps(job),
                assets=[asset(k, v) for k, v in job["windows"].items()])


class OfflineTest(unittest.TestCase):
    def test_mac_input_switcher_icons(self):
        root = Path(__file__).resolve().parents[1]
        resources = root / "Resources"
        info = plistlib.loads((resources / "Info.plist").read_bytes())
        build = (root / "scripts/build_and_install.sh").read_text()
        self.assertIs(info["TISIconIsTemplate"], True)
        template = info["tsInputMethodIconFileKey"]
        self.assertTrue(template.endswith("Template.tiff"))
        tiff = (resources / template).read_bytes()
        self.assertIn(tiff[:4], (b"II*\0", b"MM\0*"))
        app_icon = info["CFBundleIconFile"]
        self.assertEqual((resources / app_icon).read_bytes()[:4], b"icns")
        selected = info["tsInputMethodAlternateIconFileKey"]
        self.assertNotEqual(selected, template)
        self.assertEqual((resources / selected).read_bytes()[:4], tiff[:4])
        self.assertEqual(info["TISIconLabels"]["Primary"], "TF")
        for name in (template, selected, "TypeFlowTemplate.pdf", app_icon):
            self.assertIn("Resources/" + name, build)

    def test_desktop_development_versions_match(self):
        root = Path(__file__).resolve().parents[1]
        info = plistlib.loads((root / "Resources/Info.plist").read_bytes())
        mac = info["CFBundleShortVersionString"]
        windows = ET.parse(root / "windows/TypeFlow.csproj").findtext("./PropertyGroup/Version")
        self.assertEqual(mac, windows)
        self.assertRegex(mac, r"^\d+\.\d+\.\d+$")
        self.assertIn('?? "' + mac + '"', (root / "Sources/TypeFlow/UpdateClient.swift").read_text())
        self.assertIn(': "' + windows + '"', (root / "windows/Core/UpdateManager.cs").read_text())
        self.assertIn("Print :CFBundleShortVersionString", (root / "scripts/package_macos.sh").read_text())

        project = (root / "ios/project.yml").read_text()
        self.assertIn(f'MARKETING_VERSION: "{mac}"', project)
        self.assertIn(f'CURRENT_PROJECT_VERSION: "{info["CFBundleVersion"]}"', project)
        self.assertIn(f'?? "{mac}"', (root / "ios/Shared/UpdateClient.swift").read_text())
        self.assertIn(f'SERVER_VERSION = "{mac}"', (root / "server/update_manager.py").read_text())
        for target in ("TypeFlowApp", "TypeFlowKeyboard"):
            bundle = plistlib.loads((root / "ios" / target / "Info.plist").read_bytes())
            self.assertEqual(bundle["CFBundleShortVersionString"], "$(MARKETING_VERSION)")
            self.assertEqual(bundle["CFBundleVersion"], "$(CURRENT_PROJECT_VERSION)")

    def test_source_archive(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "src.tar.gz"
            cloud_check.archive("HEAD", path)
            with tarfile.open(path) as source:
                files = [f.name for f in source if f.isfile()]
            for name in ("server/scripts/learning_archive.py", "Sources/CRimeShim/include/rime_shim.h",
                         "server/test_server.py", "Tests/Rime/test_offline.py", "rime/typeflow_pinyin.schema.yaml"):
                self.assertIn(name, files)
            self.assertTrue(all(f.endswith((".py", ".c", ".h", ".yaml", ".modulemap")) for f in files))
            self.assertNotIn("server/config.json", files)

    def test_cloud_gate_archives_only_pinned_sources_from_bare_cache(self):
        settings = dict(project="test-project", bucket="gs://test-bucket")
        sha = "a" * 40
        cache = Path("main.git")
        with patch.object(cloud_check.subprocess, "run") as run:
            cloud_check.check(sha, repo=cache, settings=settings)
        archive, submit = run.call_args_list
        self.assertEqual(archive.kwargs, dict(cwd=cache, check=True))
        self.assertEqual(archive.args[0][:3], ["git", "archive", "-o"])
        self.assertEqual(archive.args[0][4:], [sha, "--", *cloud_check.SOURCES])
        command = submit.args[0]
        self.assertEqual(command[:4], [cloud_check.CLOUD, "builds", "submit", archive.args[0][3]])
        self.assertEqual(command[command.index("--config") + 1], Path(cloud_check.__file__).with_name("cloudbuild.yaml"))
        self.assertIn("gs://test-bucket/source", command)
        self.assertIn("test-project", command)
        self.assertTrue(submit.kwargs["check"])

    def test_launch_agent(self):
        plist = plistlib.loads(plistlib.dumps(install_mac.config()))
        self.assertTrue(plist["RunAtLoad"])
        self.assertEqual([i["Minute"] for i in plist["StartCalendarInterval"]], list(range(0, 60, 5)))
        self.assertIn("-i", plist["ProgramArguments"])

    def test_only_pinned_drafts(self):
        draft = request()
        for key, invalid in [("draft", False), ("body", "unrelated")]:
            self.assertIsNone(release.parse_request(dict(draft, **{key: invalid})))
        for key, invalid in [("tag_name", "v1.2.4"), ("target_commitish", "main"), ("assets", [])]:
            with self.assertRaises(ValueError):
                release.parse_request(dict(draft, **{key: invalid}))
        draft["assets"][0]["digest"] = "sha256:" + "0" * 64
        with self.assertRaises(ValueError):
            release.parse_request(draft)

    def test_main_only_and_cache(self):
        draft = request()
        with patch.object(mac_worker, "run", side_effect=ValueError("not on main")), \
                patch.object(mac_worker, "compile_apple") as build:
            with self.assertRaises(ValueError):
                mac_worker.process(draft, "0" * 40)
            build.assert_not_called()
        with tempfile.TemporaryDirectory() as tmp, patch.object(mac_worker, "run") as run:
            for name in (*release.APPLE, release.GUIDE):
                (Path(tmp) / name).write_bytes(b"test")
            mac_worker.compile_apple("a" * 40, "v1.2.3", Path(tmp))
            run.assert_not_called()

    def test_upload_recovery_and_publish_opt_in(self):
        for publish in (False, True):
            draft = request(publish)
            job = release.parse_request(draft)
            with tempfile.TemporaryDirectory() as tmp:
                folder = Path(tmp)
                for name in (*release.APPLE, release.GUIDE):
                    (folder / name).write_bytes(name.encode())
                first = release.APPLE[0]
                draft["assets"].append(asset(first, release.digest(folder / first)))
                patches = []

                def fake(*args):
                    if args[:2] == ("release", "upload"):
                        self.assertNotIn(folder / first, args)
                        for path in args[3:-2]:
                            draft["assets"].append(asset(path.name, release.digest(path)))
                    elif "PATCH" in args:
                        patches.append(args)
                    return json.dumps(draft)

                with patch.object(mac_worker, "gh", fake), patch.object(mac_worker, "verify_job_tag"), \
                        patch.object(mac_worker, "notify"):
                    mac_worker.finish(draft, job, folder)
                self.assertEqual(len(patches), 1)
                self.assertEqual("draft=false" in patches[0], publish)
                manifest = json.loads((folder / release.META[0]).read_text())
                self.assertEqual(manifest["platforms"]["ios"]["assets"]["ipa"]["sha256"],
                                 hashlib.sha256(release.APPLE[1].encode()).hexdigest())
                self.assertEqual(len((folder / release.META[1]).read_text().splitlines()), 7)

    def test_changed_asset_blocks_publish(self):
        draft = request(True)
        draft["assets"].append(asset(release.APPLE[0], "0" * 64))
        with tempfile.TemporaryDirectory() as tmp, patch.object(mac_worker, "gh", return_value=json.dumps(draft)) as gh:
            for name in (*release.APPLE, release.GUIDE):
                (Path(tmp) / name).write_text("changed")
            with self.assertRaises(ValueError):
                mac_worker.finish(draft, release.parse_request(draft), Path(tmp))
            self.assertEqual(gh.call_count, 1)


if __name__ == "__main__":
    unittest.main()
