"""Offline update discovery across independent and historical GitHub releases."""
import unittest

from update_manager import UpdateManager


EXE = "TypeFlow.exe"
MAC = "TypeFlow-macOS-universal.zip"
IPA = "TypeFlow-iOS-unsigned.ipa"


def release(tag, *names, **flags):
    return dict(tag_name=tag, html_url="page/" + tag, body="notes " + tag,
                tarball_url="source/" + tag,
                assets=[dict(name=name, id=i, browser_download_url=f"{tag}/{name}",
                             digest="sha256:" + "a" * 64) for i, name in enumerate(names, 1)],
                **flags)


class PlatformDiscoveryTests(unittest.TestCase):
    def test_each_platform_selects_highest_valid_version_across_pages(self):
        first = [release("v1.1.1", EXE), release("macos-v1.9.0", MAC),
                 release("ios-v3.0.0", IPA, prerelease=True),
                 release("server-v4.0.0", draft=True), release("ios-v5.0.0", MAC),
                 release("server-v3.0.0-beta.1"), release("v4.0.0", "tsf.zip")]
        first += [release("invalid")] * (100 - len(first))
        second = [release("macos-v1.10.0", MAC, EXE), release("v2.0.0", EXE),
                  release("server-v1.3.0"), release("v1.0.0", EXE, MAC, IPA)]
        calls = []

        def fetch(url, headers, timeout):
            calls.append(url)
            return first if url.endswith("page=1") else second

        manager = UpdateManager(http_get_json=fetch)
        for platform, tag, version, name in [
                ("windows", "v2.0.0", "2.0.0", EXE),
                ("macos", "macos-v1.10.0", "1.10.0", MAC),
                ("ios", "v1.0.0", "1.0.0", IPA),
                ("server", "server-v1.3.0", "1.3.0", None)]:
            data = manager.check_update(platform, "0.9.0")
            self.assertTrue(data["has_update"])
            self.assertEqual(data["latest_version"], version)
            self.assertEqual(data["release_tag"], tag)
            self.assertEqual(data["release_url"], "page/" + tag)
            self.assertEqual(data["release_notes"], "notes " + tag)
            self.assertEqual(data["download_url"], f"{tag}/{name}" if name else "source/" + tag)
            if name:
                self.assertEqual(data["sha256"], "a" * 64)
        self.assertEqual(len(calls), 2)
        self.assertEqual(manager.check_update("ios", channel="beta")["latest_version"], "3.0.0")
        self.assertEqual(manager.check_update("ios")["latest_version"], "1.0.0")
        self.assertEqual(len(calls), 4)
        self.assertEqual(manager.get_manifest(force=True)["platforms"]["server"]["latest_version"], "1.3.0")
        self.assertEqual(len(calls), 6)

    def test_windows_tarball_is_not_a_server_release(self):
        releases = [release("v8.0.0", EXE)]
        manager = UpdateManager(http_get_json=lambda *args: releases)
        for platform in ("server", "ios", "macos"):
            data = manager.check_update(platform, "0.0.1")
            self.assertFalse(data["has_update"])
            self.assertFalse(data["mandatory"])
            self.assertFalse(data["latest_version"])
            self.assertFalse(data["release_tag"])
        releases.append(release("v1.0.0", EXE, MAC, IPA))
        self.assertEqual(manager.check_update("server", force=True)["release_tag"], "v1.0.0")

    def test_private_manifest_and_missing_asset(self):
        tag = "macos-v3.0.0"
        rows = [release(tag, MAC, "update-manifest.json"), release("macos-v4.0.0", "update-manifest.json")]
        for row in rows:
            row["assets"][-1]["url"] = "api/" + row["tag_name"]

        def fetch(url, headers, timeout):
            if url.startswith("api/"):
                self.assertEqual(headers["Accept"], "application/octet-stream")
                return dict(platform="macos", commit_sha="b" * 40, mandatory=True,
                            platforms={"macos": {"assets": {"app_package": {"url": "missing"}}}})
            return rows

        manager = UpdateManager({"updates": {"github_token": "test"}}, http_get_json=fetch)
        data = manager.check_update("macos", "1.0.0", proxy_base_url="https://host")
        self.assertEqual(data["release_tag"], tag)
        self.assertTrue(data["mandatory"])
        self.assertEqual(data["commit_sha"], "b" * 40)
        self.assertEqual(data["download_url"], "https://host/v1/updates/download/1")
        self.assertEqual(manager.check_update("macos")["download_url"], f"{tag}/{MAC}")

    def test_custom_manifest_global_and_platform_versions(self):
        data = dict(source="mirror", latest_version="2.0.0", platforms={
            "windows": {"download_url": "app"},
            "macos": {"latest_version": "1.0.0", "download_url": "mac", "release_tag": "macos-v1.0.0"}})
        manager = UpdateManager({"updates": {"manifest_url": "custom"}}, http_get_json=lambda *args: data)
        self.assertTrue(manager.check_update("windows", "1.5.0")["has_update"])
        self.assertFalse(manager.check_update("macos", "1.5.0")["has_update"])
        self.assertFalse(manager.check_update("server", "1.0.0")["has_update"])
        data["platform"] = "windows"
        data["platforms"]["windows"] = {"assets": {"app_exe": {"url": "exe", "sha256": "b" * 64}}}
        win = manager.check_update("windows", "1.0.0", force=True)
        self.assertEqual(win["download_url"], "exe")
        self.assertEqual(win["sha256"], "b" * 64)
        self.assertFalse(manager.check_update("server", "1.0.0", force=True)["has_update"])

    def test_invalid_platform_metadata_does_not_block_other_releases(self):
        rows = [release("ios-v3.0.0", IPA, "update-manifest.json"),
                release("macos-v3.0.0", MAC),
                release("ios-v2.0.0", IPA),
                release("v4.0.0", EXE, "update-manifest.json"),
                release("v1.0.0", EXE)]

        def fetch(url, headers, timeout):
            if url.startswith("ios-v"):
                return {"platform": "macos"}
            if url.startswith("v4.0.0"):
                return {"platform": "windows", "platforms": {"windows": {}}}
            return rows

        manager = UpdateManager(http_get_json=fetch)
        self.assertEqual(manager.check_update("ios")["latest_version"], "2.0.0")
        self.assertEqual(manager.check_update("macos")["latest_version"], "3.0.0")
        self.assertEqual(manager.check_update("windows")["latest_version"], "1.0.0")
