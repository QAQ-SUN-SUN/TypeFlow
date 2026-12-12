"""Single-user LaunchAgent. Only build commits reachable from the fixed upstream main."""
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import time
import traceback

from release import (API, APPLE, GUIDE, META, REPO, URL, WIN, digest, gh, metadata,
                     parse_request, verify, verify_job_tag)

HOME = Path.home() / "Library/Application Support/TypeFlowBuild"
ICE = "31ab2d1b4d0b12e94ec7346d9994998c4b02ff25"


def run(*args, cwd=HOME, **kwargs):
    subprocess.run(args, cwd=cwd, check=True, **kwargs)


def notify(message):
    subprocess.run(["osascript", "-e", f'display notification "{message}" with title "TypeFlow"'])


def compile_apple(sha, tag, folder):
    if all((folder / name).is_file() for name in (*APPLE, GUIDE)):
        return
    with tempfile.TemporaryDirectory(dir=HOME) as temp:
        root = Path(temp)
        tree = root / "src"
        run("git", "clone", "-q", "--no-checkout", HOME / "main.git", tree)
        run("git", "checkout", "-q", "--detach", sha, cwd=tree)
        if not tag:
            info = plistlib.loads((tree / "Resources/Info.plist").read_bytes())
            tag = "v" + info["CFBundleShortVersionString"]
        fixtures = root / "fixtures"
        run("python3", "Tests/Learning/desktop_contract.py", "--output", fixtures, cwd=tree)
        run("swift", "test", cwd=tree, env=dict(os.environ, TYPEFLOW_LEARNING_FIXTURES=str(fixtures)))
        ice = tree / "build/vendor/rime-ice"
        ice.mkdir(parents=True)
        run("git", "init", "-q", cwd=ice)
        run("git", "fetch", "-q", "--depth=1", "https://github.com/iDvel/rime-ice.git", ICE, cwd=ice)
        run("git", "checkout", "-q", "--detach", ICE, cwd=ice)
        run("bash", "scripts/package_macos.sh", tag, cwd=tree)
        run("bash", "ios/scripts/build_unsigned_ipa.sh", cwd=tree,
            env=dict(os.environ, TYPEFLOW_RELEASE_TAG=tag))
        result = root / "packages"
        result.mkdir()
        (tree / "build" / APPLE[0]).rename(result / APPLE[0])
        (tree / "ios/dist" / APPLE[1]).rename(result / APPLE[1])
        shutil.copyfile(tree / "使用说明.md", result / GUIDE)
        result.rename(folder)
    notify("Apple packages built for " + sha[:10])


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
    compile_apple(sha, tag, folder)
    if job:
        finish(draft, job, folder)
        if sha == tip:
            (HOME / "released-main").write_text(tip)
    else:
        for previous in HOME.glob("dev-" + "[0-9a-f]" * 40):
            if previous != folder and previous.is_dir() and not previous.is_symlink():
                shutil.rmtree(previous)


def main():
    import fcntl
    HOME.mkdir(mode=0o700, parents=True, exist_ok=True)
    with (HOME / "worker.lock").open("w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        cache = HOME / "main.git"
        if not cache.exists():
            run("git", "init", "--bare", "-q", "-b", "main", cache)
        run("git", "fetch", "-q", "--no-tags", URL, "+refs/heads/main:refs/heads/main", cwd=cache)
        tip = subprocess.check_output(["git", "rev-parse", "refs/heads/main"], cwd=cache, text=True).strip()
        pages = json.loads(gh("api", "--paginate", "--slurp", API + "?per_page=100"))
        drafts = [r for page in pages for r in page if r["draft"]]
        released = HOME / "released-main"
        for draft in [*reversed(drafts), None]:
            if not draft and released.exists() and released.read_text() == tip:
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
