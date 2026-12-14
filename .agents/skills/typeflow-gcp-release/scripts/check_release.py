"""Read-only GitHub inspection for TypeFlow's offline release protocol."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[4] / "ci"))
import release as protocol

FILES = (*protocol.WIN, *protocol.APPLE, protocol.GUIDE, *protocol.META)


def api(endpoint, *options):
    return subprocess.check_output(
        ["gh", "api", "--hostname", "github.com", "--method", "GET", endpoint, *options],
        timeout=90,
    )


def read_metadata(asset):
    if not 0 < asset["size"] <= 1024 * 1024:
        raise ValueError("Unexpected metadata size")
    raw = api(f"{protocol.API}/assets/{int(asset['id'])}", "-H", "Accept: application/octet-stream")
    if len(raw) != asset["size"] or asset["digest"] != "sha256:" + hashlib.sha256(raw).hexdigest():
        raise ValueError("Metadata digest mismatch: " + asset["name"])
    return raw


def verify_assets(tag, assets, platform=None, expected_sha=None):
    target = protocol.platform_tag(platform, tag) if platform else tag
    files = (*protocol.PACKAGES[platform], protocol.GUIDE, *protocol.META) if platform else FILES
    by_name = {a["name"]: a for a in assets}
    if len(assets) != len(files) or set(by_name) != set(files):
        if platform:
            raise ValueError(f"Unexpected {platform} release assets")
        raise ValueError("Expected the eight TypeFlow release assets")
    for a in assets:
        if a["state"] != "uploaded" or a["size"] <= 0 or not re.fullmatch(
                r"sha256:[0-9a-f]{64}", a.get("digest") or ""):
            raise ValueError("Incomplete upload or missing GitHub SHA-256: " + a["name"])
    manifest_name, sums_name = protocol.META
    lines = read_metadata(by_name[sums_name]).decode("utf-8").splitlines()
    expected = [by_name[name]["digest"][7:] + "  " + name for name in files if name != sums_name]
    if sorted(lines) != sorted(expected):
        raise ValueError("SHA256SUMS.txt does not match GitHub digests")
    manifest = json.loads(read_metadata(by_name[manifest_name]))
    if (manifest["schema_version"], manifest["repo"], manifest["release_tag"],
            manifest["latest_version"]) != (1, protocol.REPO, target, tag[1:]):
        raise ValueError("Manifest version or repository mismatch")
    if platform:
        if (manifest.get("platform") != platform or manifest.get("commit_sha") != expected_sha
                or set(manifest["platforms"]) != {platform}):
            raise ValueError("Manifest platform or commit mismatch")
        if platform == "server":
            server = manifest["platforms"]["server"]
            if (server.get("commit_sha"), server.get("branch"), server.get("install_strategy")) != (
                    expected_sha, "main", "server-systemd-script"):
                raise ValueError("Manifest server update mismatch")
        if platform == "windows":
            tsf = manifest["platforms"]["windows"]["assets"]["tsf_package"]
            for key in ("tsf_dll_sha256", "tsf_x86_dll_sha256"):
                if key == "tsf_x86_dll_sha256" and key not in tsf:
                    continue
                if not re.fullmatch("[a-f0-9]{64}", tsf.get(key, "")):
                    raise ValueError("Manifest TSF digest mismatch")
    for owner, key, name in (
        ("windows", "app_exe", protocol.WIN[0]), ("windows", "tsf_package", protocol.WIN[1]),
        ("macos", "app_package", protocol.APPLE[0]), ("ios", "ipa", protocol.APPLE[1]),
    ):
        if platform and platform != owner:
            continue
        data = manifest["platforms"][owner]["assets"][key]
        url = f"https://github.com/{protocol.REPO}/releases/download/{target}/{name}"
        if (data["name"], data["url"], data["size"], data["sha256"]) != (
                name, url, by_name[name]["size"], by_name[name]["digest"][7:]):
            raise ValueError("Manifest mismatch: " + name)


def inspect(tag, expected_sha=None, platform=None):
    target = protocol.platform_tag(platform, tag) if platform else tag
    pages = json.loads(api(protocol.API + "?per_page=100", "--paginate", "--slurp"))
    matches = [r for page in pages for r in page if r["tag_name"] == target]
    source_sha = protocol.remote_tags().get(tag)
    sha = source_sha if target == tag else protocol.remote_tags(target).get(target)
    if sha and sha != source_sha:
        raise ValueError("Platform tag and source tag disagree")
    if len(matches) > 1:
        raise ValueError("Multiple releases or drafts for this tag")
    item = matches[0] if matches else None
    result = dict(tag=target, remote_sha=sha, visible_assets=len(item["assets"]) if item else 0)
    if platform:
        result.update(platform=platform, source_tag=tag, source_sha=source_sha)
    if not item:
        result["status"] = "tag_only" if sha else "not_visible"
    elif item["draft"]:
        result["status"] = "draft"
        body = (item.get("body") or "").replace("\r\n", "\n")
        if body.startswith(protocol.PLATFORM_PREFIX):
            draft = json.loads(body[len(protocol.PLATFORM_PREFIX):])
            owner = platform or "windows"
            if (not source_sha or draft != dict(platform=owner, tag=tag, sha=source_sha)
                    or item.get("target_commitish") != source_sha or item.get("prerelease")):
                raise ValueError("Platform draft and source tag disagree")
            result.update(status="platform_draft", platform=owner, queued_sha=source_sha)
        job = protocol.parse_request(item)
        if job:
            if sha != (job["sha"] if job.get("from_tag") else None):
                raise ValueError("Draft and remote tag disagree")
            result.update(status="queued", queued_sha=job["sha"], auto_publish=job["publish"])
    else:
        result["status"] = "prerelease" if item["prerelease"] else "published"
    if expected_sha:
        if result["status"] != "published" or sha != expected_sha:
            raise ValueError("Expected a published stable release at the supplied commit")
        verify_assets(tag, item["assets"], platform, expected_sha)
        if (protocol.remote_tags().get(tag) != expected_sha
                or (target != tag and protocol.remote_tags(target).get(target) != expected_sha)):
            raise ValueError("Tag moved during verification")
        result["status"] = "verified"
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("tag", help="vX.Y.Z")
    parser.add_argument("--platform", choices=protocol.PACKAGES, help="Inspect one independent release")
    parser.add_argument("--verify-sha", help="Require the expected full commit SHA and verify release metadata")
    args = parser.parse_args()
    if not protocol.TAG.fullmatch(args.tag) or (
        args.verify_sha is not None and not re.fullmatch("[a-f0-9]{40}", args.verify_sha)
    ):
        parser.error("Expected vX.Y.Z and, if specified, a full lowercase commit SHA")
    try:
        print(json.dumps(inspect(args.tag, args.verify_sha, args.platform)))
    except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError) as exc:
        parser.exit(1, f"Verification failed: {exc}\n")


if __name__ == "__main__":
    main()
