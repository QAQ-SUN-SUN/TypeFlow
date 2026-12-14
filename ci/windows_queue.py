"""Prepare a local Windows package or request a pinned, multi-platform release."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import zipfile

from cloud_check import CLOUD, ROOT, check
from release import (API, GUIDE, REPO, URL, WIN, TAG, PREFIX, digest, gh, parse_request,
                     platform_tag, publish_platform, release_list, remote_tags, verify_tag)


def cmake():
    exe = shutil.which("cmake")
    if exe:
        return exe
    vs = Path(os.environ["ProgramFiles(x86)"]) / "Microsoft Visual Studio"
    return next(vs.glob("*/BuildTools/Common7/IDE/CommonExtensions/Microsoft/CMake/CMake/bin/cmake.exe"))


def build(work, output, tag):
    env = dict(os.environ, TYPEFLOW_LEARNING_FIXTURES=str(work / "fixtures"))
    env.pop("TYPEFLOW_RIME_RUNTIME", None)
    local_sdk = Path(os.environ["LOCALAPPDATA"]) / "Microsoft/dotnet"
    if list((local_sdk / "sdk").glob("8.*")):
        env["PATH"] = str(local_sdk) + os.pathsep + env["PATH"]
        env["DOTNET_ROOT"] = str(local_sdk)

    def run(*args):
        subprocess.run(args, cwd=work, check=True, env=env)

    run(sys.executable, "Tests/Learning/desktop_contract.py", "--output", env["TYPEFLOW_LEARNING_FIXTURES"])
    run(shutil.which("dotnet", path=env["PATH"]), "run", "--project", "Tests/WindowsPrivacy",
        "--configuration", "Release")
    ps = ["powershell.exe", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "RemoteSigned", "-File"]
    run(*ps, "windows/scripts/build_windows.ps1", "-SelfContained", "-ReleaseTag", tag)
    dist = work / "windows/dist"
    tsf = work / "windows/tsf"
    output.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(dist / WIN[0], output / WIN[0])
    if (work / "windows/scripts/build_tsf.ps1").is_file():
        run(*ps, "windows/scripts/build_tsf.ps1")
        run(*ps, "Tests/WindowsTsf/Package.ps1")
        shutil.copyfile(tsf / "dist" / WIN[1], output / WIN[1])
    else:
        run(cmake(), "-S", tsf, "-B", tsf / "build", "-A", "x64")
        run(cmake(), "--build", tsf / "build", "--config", "Release")
        with zipfile.ZipFile(output / WIN[1], "w", zipfile.ZIP_DEFLATED) as package:
            for file in [tsf / "build/Release/TypeFlowTSF.dll", tsf / "scripts/install_tsf.ps1",
                         tsf / "scripts/uninstall_tsf.ps1"]:
                package.write(file, file.name)
    with zipfile.ZipFile(output / WIN[1]) as tsf_zip, zipfile.ZipFile(
            output / WIN[2], "w", zipfile.ZIP_DEFLATED) as package:
        package.write(output / WIN[0], WIN[0])
        for file in (dist / "rime").rglob("*"):
            if file.is_file():
                package.write(file, file.relative_to(dist))
        for name in tsf_zip.namelist():
            package.writestr(name, tsf_zip.read(name))
        hashes = {"tsf_dll_sha256": hashlib.sha256(tsf_zip.read("TypeFlowTSF.dll")).hexdigest()}
        if "x86/TypeFlowTSF.dll" in tsf_zip.namelist():
            hashes["tsf_x86_dll_sha256"] = hashlib.sha256(tsf_zip.read("x86/TypeFlowTSF.dll")).hexdigest()
    return hashes


def releases():
    pages = json.loads(gh("api", "--paginate", "--slurp", API + "?per_page=100"))
    return {r["tag_name"] for page in pages for r in page}


def fetch_main():
    ref = "refs/typeflow/queue-main"
    subprocess.run(["git", "fetch", "--no-tags", URL, "refs/heads/main:" + ref],
                   cwd=ROOT, check=True, timeout=300)
    return subprocess.check_output(["git", "rev-parse", ref], cwd=ROOT, text=True).strip()


def prepare(tag, sha, output=None):
    output = output or ROOT / "build/offline" / tag / sha
    with tempfile.TemporaryDirectory() as folder:
        work = Path(folder)
        source = work / "snapshot.zip"
        subprocess.run(["git", "archive", "-o", source, sha], cwd=ROOT, check=True)
        with zipfile.ZipFile(source) as archive:
            archive.extractall(work)
        hashes = build(work, output, tag)
        shutil.copyfile(work / "使用说明.md", output / GUIDE)
    print("Windows packages:", output, flush=True)
    return output, hashes


def checked_main(tag, sha):
    verify_tag(tag, sha)
    tip = fetch_main()
    subprocess.run(["git", "merge-base", "--is-ancestor", sha, tip], cwd=ROOT, check=True)


def guide(folder, sha):
    folder.mkdir(parents=True, exist_ok=True)
    (folder / GUIDE).write_bytes(subprocess.check_output(["git", "show", sha + ":使用说明.md"], cwd=ROOT))


def resume_windows(tag):
    drafts = [r for r in release_list() if r["tag_name"] == tag]
    if len(drafts) != 1:
        raise ValueError("Expected one existing draft")
    job = parse_request(drafts[0])
    if not job or not job.get("from_tag") or not job["publish"]:
        raise ValueError("Expected an authorized tag-triggered Windows draft")
    sha = job["sha"]
    checked_main(tag, sha)
    folder = ROOT / "build/offline" / tag / sha
    guide(folder, sha)
    publish_platform("windows", tag, sha, folder, legacy=drafts[0])


def server_ready(tag, sha):
    marker = ROOT / "build/offline" / tag / sha / "server/linux-gate"
    config = ROOT / "build/ci-settings.json"
    try:
        if marker.exists() and marker.read_text() == sha:
            return True
        settings = json.loads(config.read_text(encoding="utf-8-sig")) if config.exists() else {}
        project = os.getenv("TYPEFLOW_GCP_PROJECT") or settings.get("project")
        bucket = os.getenv("TYPEFLOW_CI_BUCKET") or settings.get("bucket")
        return bool(shutil.which(CLOUD) and project and re.fullmatch("gs://[a-z0-9.-]+", bucket or ""))
    except (OSError, ValueError, TypeError, AttributeError):
        return False


def run_platform(platform, tag, sha, *, retry=False):
    folder = ROOT / "build/offline" / tag / sha / platform
    verify_tag(tag, sha)
    if platform == "windows":
        # Keep non-reproducible native packages across interrupted uploads.
        cache = folder / "packages.json"
        if not cache.exists():
            _, dll = prepare(tag, sha, folder)
            package = dict(dll=dll, hashes={name: digest(folder / name) for name in (*WIN, GUIDE)})
            cache.write_text(json.dumps(package), encoding="utf-8")
        package = json.loads(cache.read_text(encoding="utf-8"))
        if package["hashes"] != {name: digest(folder / name) for name in (*WIN, GUIDE)}:
            raise ValueError("Cached Windows build changed")
        publish_platform(platform, tag, sha, folder, dll=package["dll"])
    elif platform == "server":
        guide(folder, sha)
        # A timeout may still leave a billable job running. Never automatically resubmit.
        marker = folder / "linux-gate"
        if not marker.exists() or marker.read_text() != sha:
            if marker.exists() and not retry:
                raise ValueError("Inspect the prior Cloud Build before explicitly retrying server")
            verify_tag(tag, sha)
            target = platform_tag(platform, tag)
            if target in remote_tags(target) or target in {item["tag_name"] for item in release_list()}:
                raise ValueError("Existing server tag or draft. Inspect prior Linux gate before resubmitting.")
            marker.write_text("started")
            check(sha)
            marker.write_text(sha)
        publish_platform(platform, tag, sha, folder)
    else:
        raise ValueError("Unknown Windows worker platform")


def enqueue(tag, *, publish, vps=False):
    """Legacy, untagged manual request only."""
    if not TAG.fullmatch(tag):
        raise ValueError("Expected vX.Y.Z")
    verify_tag(tag)
    if tag in releases():
        raise ValueError("Release or draft already exists: " + tag)
    sha = fetch_main()
    output, hashes = prepare(tag, sha)
    verify_tag(tag)
    if vps:
        statuses = json.loads(gh("api", f"repos/{REPO}/commits/{sha}/status"))["statuses"]
        if not any(s["context"] == "typeflow/vps-linux" and s["state"] == "success"
                   for s in statuses):
            raise ValueError("No successful VPS status for " + sha)
    else:
        check(sha)
    request = dict(sha=sha, tag=tag, publish=publish, dll=hashes, from_tag=False,
                   windows={name: digest(output / name) for name in WIN})
    verify_tag(tag)
    if tag in releases():
        raise ValueError("A release appeared during the build: " + tag)
    print(gh("release", "create", tag, "--repo", REPO, "--target", sha, "--draft",
             "--title", "TypeFlow " + tag, "--notes", PREFIX + json.dumps(request),
             *(output / name for name in WIN)))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("tag", help="vX.Y.Z")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--resume-windows", action="store_true", help="publish a pinned, authorized v1 tag draft")
    mode.add_argument("--queue", action="store_true", help="test main in GCP and create a draft")
    parser.add_argument("--publish", action="store_true", help="let the Mac publish after validation")
    parser.add_argument("--vps", action="store_true", help="require successful VPS status instead of Cloud Build")
    args = parser.parse_args()
    if not TAG.fullmatch(args.tag) or ((args.publish or args.vps) and not args.queue):
        parser.error("Expected vX.Y.Z. --publish and --vps require --queue.")
    if args.resume_windows:
        resume_windows(args.tag)
    elif args.queue:
        enqueue(args.tag, publish=args.publish, vps=args.vps)
    else:
        sha = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip()
        prepare(args.tag, sha)


if __name__ == "__main__":
    main()
