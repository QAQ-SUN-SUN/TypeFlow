"""Single-user LaunchAgent. Only build commits reachable from the fixed upstream main."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import threading
import time
import traceback

import release
from release import (API, APPLE, GUIDE, META, REPO, URL, WIN, digest, gh, metadata,
                     parse_request, verify, verify_job_tag)

HOME = Path.home() / "Library/Application Support/TypeFlowBuild"
ICE = "31ab2d1b4d0b12e94ec7346d9994998c4b02ff25"


def run(*args, cwd=HOME, **kwargs):
    subprocess.run(args, cwd=cwd, check=True, **kwargs)


def notify(message):
    subprocess.run(["osascript", "-e", f'display notification "{message}" with title "TypeFlow"'])


PACKAGES = dict(zip(("macos", "ios"), APPLE))


def compile_apple(sha, tag, folder, platform=None):
    names = (PACKAGES[platform],) if platform else APPLE
    def hashes(path):
        return {name: digest(path / name) for name in (*names, GUIDE)}

    if platform and folder.exists():
        if json.loads((folder / "packages.json").read_text()) != hashes(folder):
            raise ValueError("Cached Apple build changed")
        return
    if not platform and all((folder / name).is_file() for name in (*names, GUIDE)):
        return
    with tempfile.TemporaryDirectory(dir=HOME) as temp:
        root = Path(temp)
        tree = root / "src"
        run("git", "clone", "-q", "--no-checkout", HOME / "main.git", tree)
        run("git", "checkout", "-q", "--detach", sha, cwd=tree)
        if not tag:
            info = plistlib.loads((tree / "Resources/Info.plist").read_bytes())
            tag = "v" + info["CFBundleShortVersionString"]
        if APPLE[0] in names:
            fixtures = root / "fixtures"
            run("python3", "Tests/Learning/desktop_contract.py", "--output", fixtures, cwd=tree)
            run("swift", "test", cwd=tree, env=dict(os.environ, TYPEFLOW_LEARNING_FIXTURES=str(fixtures)))
            ice = tree / "build/vendor/rime-ice"
            ice.mkdir(parents=True)
            run("git", "init", "-q", cwd=ice)
            run("git", "fetch", "-q", "--depth=1", "https://github.com/iDvel/rime-ice.git", ICE, cwd=ice)
            run("git", "checkout", "-q", "--detach", ICE, cwd=ice)
            run("bash", "scripts/package_macos.sh", tag, cwd=tree)
        if APPLE[1] in names:
            run("bash", "ios/scripts/build_unsigned_ipa.sh", cwd=tree,
                env=dict(os.environ, TYPEFLOW_RELEASE_TAG=tag))
        result = root / "packages"
        result.mkdir()
        for name in names:
            source = tree / ("build" if name == APPLE[0] else "ios/dist") / name
            source.rename(result / name)
        shutil.copyfile(tree / "使用说明.md", result / GUIDE)
        if platform:
            (result / "packages.json").write_text(json.dumps(hashes(result)))
        result.rename(folder)
    notify((platform or "Apple") + " built for " + sha[:10])


def finish(draft, job, folder):
    tag = job["tag"]
    endpoint = API + "/" + str(draft["id"])
    metadata(folder, draft, job)
    names = (*APPLE, GUIDE, *META)
    current = json.loads(gh("api", endpoint))
    if parse_request(current) != job:
        raise ValueError("Draft changed during build")
    missing = []
    for name in names:
        if any(a["name"] == name for a in current["assets"]):
            verify(current, name, digest(folder / name))
        else:
            missing.append(folder / name)
    if missing:
        verify_job_tag(job)
        gh("release", "upload", tag, *missing, "--repo", REPO)
    current = json.loads(gh("api", endpoint))
    if parse_request(current) != job or {a["name"] for a in current["assets"]} != set(WIN + names):
        raise ValueError("Unexpected release contents")
    for name in names:
        verify(current, name, digest(folder / name))
    verify_job_tag(job)
    fields = ["-f", "body=TypeFlow " + tag + " (" + job["sha"] + ")"]
    if job["publish"]:
        fields += ["-F", "draft=false"]
    gh("api", endpoint, "-X", "PATCH", *fields)
    notify(tag + (" published" if job["publish"] else " draft ready"))


def process(draft, tip):
    job = parse_request(draft) if draft else None
    if draft and not job:
        return
    sha, tag = (job["sha"], job["tag"]) if job else (tip, "")
    folder = HOME / ((tag or "dev") + "-" + sha)
    if job:
        run("git", "merge-base", "--is-ancestor", sha, tip, cwd=HOME / "main.git")
        verify_job_tag(job)
        if job.get("from_tag"):
            print("Ignoring legacy automatic draft", tag)
            return
    compile_apple(sha, tag, folder)
    if job:
        finish(draft, job, folder)
        if sha == tip:
            (HOME / "released-main").write_text(tip)
    else:
        for previous in HOME.glob("dev-" + "[0-9a-f]" * 40):
            if previous != folder and previous.is_dir() and not previous.is_symlink():
                shutil.rmtree(previous)


def save_tags(state):
    path = HOME / "apple-tags.json"
    temp = path.with_suffix(".tmp")
    temp.write_text(json.dumps(state, indent=2) + "\n", encoding="utf-8")
    temp.replace(path)


def initialize_tags():
    path = HOME / "apple-tags.json"
    if not path.exists():
        save_tags({tag: dict(sha=sha, **{p: {"status": "baseline"} for p in PACKAGES})
                   for tag, sha in release.remote_tags().items()})


def build_platform(platform, tag, sha, tip):
    cache = HOME / "main.git"
    run("git", "merge-base", "--is-ancestor", sha, tip, cwd=cache)
    release.verify_tag(tag, sha)
    folder = HOME / f"{platform}-{tag}-{sha}"
    compile_apple(sha, tag, folder, platform)
    # Check current upstream history again, using separate refs for concurrent fetches.
    ref = "refs/typeflow/" + platform
    run("git", "fetch", "-q", "--no-tags", "--no-write-fetch-head", URL,
        "+refs/heads/main:" + ref, cwd=cache)
    run("git", "merge-base", "--is-ancestor", sha, ref, cwd=cache)
    release.verify_tag(tag, sha)
    release.publish_platform(platform, tag, sha, folder)


def poll(tip, tags, releases, retry=None):
    state = json.loads((HOME / "apple-tags.json").read_text(encoding="utf-8"))
    # The Windows-only release uses the source tag too. Only a combined release
    # or a legacy queue reservation prevents independent Apple uploads.
    combined = {r["tag_name"] for r in releases if r["tag_name"] in tags
                and any(a["name"] in APPLE for a in r.get("assets", []))}
    legacy = combined | {r["tag_name"] for r in releases if r["draft"]
                         and not (r.get("body") or "").startswith(release.PLATFORM_PREFIX.rstrip())}
    published = {r["tag_name"] for r in releases if not r["draft"]}
    if retry:
        platform, tag = retry
        record = state.get(tag)
        if (not record or record["sha"] != tags.get(tag) or tag in combined
                or release.platform_tag(platform, tag) in published
                or record[platform]["status"] not in ("baseline", "failed", "running")):
            raise ValueError("Expected an unchanged historical or failed platform tag")
    for tag, sha in tags.items():
        if tag not in state and not retry:
            status = "existing" if tag in legacy else "new"
            state[tag] = dict(sha=sha, **{p: {"status": status} for p in PACKAGES})
    save_tags(state)
    lock = threading.Lock()

    def worker(platform):
        for tag in sorted(tags, key=lambda t: tuple(map(int, t[1:].split(".")))):
            if retry and retry != (platform, tag):
                continue
            record = state[tag]
            sha = record["sha"]
            if sha != tags[tag]:
                print("Ignoring retargeted tag", tag, platform)
                continue
            job = record[platform]
            if release.platform_tag(platform, tag) in published:
                if job["status"] not in ("published", "existing"):
                    with lock:
                        job.update(status="existing")
                        save_tags(state)
                continue
            if not retry and (tag in legacy or job["status"] in ("baseline", "existing", "published")
                              or job.get("after", 0) > time.time()):
                continue
            with lock:
                job.update(status="running", after=time.time() + 3600)
                save_tags(state)
            try:
                print("Building", platform, tag, sha, flush=True)
                build_platform(platform, tag, sha, tip)
            except Exception:
                with lock:
                    job.update(status="failed", after=time.time() + 3600)
                    save_tags(state)
                if retry:
                    raise
                traceback.print_exc()
                notify(platform + " build failed. Check worker.log")
            else:
                with lock:
                    job.clear()
                    job.update(status="published")
                    save_tags(state)
                notify(platform + " " + tag + " published")

    if retry:
        worker(platform)
    else:
        with ThreadPoolExecutor(max_workers=2) as pool:
            list(pool.map(worker, PACKAGES))
    return any(record["sha"] == tip and any(record[p]["status"] in ("published", "failed", "running")
                                            for p in PACKAGES) for record in state.values())


def main():
    import fcntl
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--retry", nargs=2, metavar=("PLATFORM", "TAG"))
    args = parser.parse_args()
    retry = tuple(args.retry) if args.retry else None
    if retry and retry[0] not in PACKAGES:
        parser.error("Expected macos or ios")
    HOME.mkdir(mode=0o700, parents=True, exist_ok=True)
    with (HOME / "worker.lock").open("w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        cache = HOME / "main.git"
        if not cache.exists():
            run("git", "init", "--bare", "-q", "-b", "main", cache)
        run("git", "fetch", "-q", "--no-tags", URL, "+refs/heads/main:refs/heads/main", cwd=cache)
        tip = subprocess.check_output(["git", "rev-parse", "refs/heads/main"], cwd=cache, text=True).strip()
        tags = release.remote_tags()
        releases = release.release_list()
        tagged = poll(tip, tags, releases, retry)
        if retry:
            return
        drafts = [r for r in releases if r["draft"]]
        released = HOME / "released-main"
        for draft in [*reversed(drafts), None]:
            if not draft and (tagged or (released.exists() and released.read_text() == tip)):
                break
            key = str(draft["id"]) if draft else tip
            retry = HOME / ("failed-" + key)
            if retry.exists() and time.time() - retry.stat().st_mtime < 3600:
                continue
            try:
                process(draft, tip)
                retry.unlink(missing_ok=True)
            except Exception:
                traceback.print_exc()
                retry.touch()
                notify("Build failed. Check worker.log")


if __name__ == "__main__":
    main()
