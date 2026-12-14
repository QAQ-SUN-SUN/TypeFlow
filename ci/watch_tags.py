"""Poll the TypeFlow release tags from an isolated, per-user Windows installation."""
import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
import json
import os
from pathlib import Path
import subprocess
import sys
import time
import traceback

from cloud_check import ROOT
from release import APPLE, PLATFORM_PREFIX, platform_tag, release_list, remote_tags
from windows_queue import checked_main, run_platform, server_ready

STATE = ROOT / "build/tag-state.json"
LOG = ROOT / "build/tag-worker.log"
MAX_TRIES = 3
PLATFORMS = ("windows", "server")


def save(path, state):
    temp = path.with_suffix(".tmp")
    temp.write_text(json.dumps(state, indent=2) + "\n", encoding="utf-8")
    temp.replace(path)


def poll(path, *, init=False, dry_run=False, retry=None, platform=None):
    tags = remote_tags()
    if not path.exists():
        if not init:
            raise RuntimeError("Missing baseline. Run the Windows installer first.")
        # Never submit releases that predate this installation.
        save(path, {tag: dict(sha=sha, status="baseline") for tag, sha in tags.items()})
    state = json.loads(path.read_text(encoding="utf-8"))
    if init:
        print(f"Tracking {len(state)} known versions")
        return
    if retry:
        record = state.get(retry)
        if (not record or record.get(platform, {}).get("status") not in ("failed", "running")
                or tags.get(retry) != record["sha"]):
            raise ValueError("Retry requires a failed platform and unchanged tag")
        if platform == "server" and not server_ready(retry, record["sha"]):
            raise ValueError("Server retry requires gcloud and valid CI settings")
        record[platform].update(attempts=0, after=0)

    pending = {}
    for tag, sha in sorted(tags.items(), key=lambda item: tuple(map(int, item[0][1:].split(".")))):
        if retry and tag != retry:
            continue
        record = state.setdefault(tag, dict(sha=sha, windows=dict(status="new"), server=dict(status="new")))
        if record["sha"] != sha:
            print("Ignoring retargeted version", tag)
            continue
        # v1 records, including failed/running jobs, need explicit review on upgrade.
        if "status" in record:
            continue
        for name in PLATFORMS:
            task = record[name]
            if ((not retry or name == platform) and task["status"] not in ("published", "existing")
                    and task.get("attempts", 0) < MAX_TRIES and task.get("after", 0) <= time.time()):
                pending.setdefault(tag, []).append(name)
    if not dry_run:
        save(path, state)
    items = release_list() if pending else []
    failed = False
    for tag, names in pending.items():
        record = state[tag]
        sha = record["sha"]
        # A legacy combined release covers both platforms, including manual publication.
        combined = any(r["tag_name"] == tag and (
            (r["draft"] and not (r.get("body") or "").startswith(PLATFORM_PREFIX.rstrip()))
            or any(a["name"] in APPLE for a in r.get("assets", []))) for r in items)
        jobs = []
        for name in names:
            target = platform_tag(name, tag)
            if combined or any(r["tag_name"] == target and not r["draft"] for r in items):
                record[name].update(status="existing")
            elif name == "server" and not server_ready(tag, sha):
                print("Waiting for gcloud and valid CI settings:", tag)
            else:
                jobs.append(name)
        print("Pending:", tag, jobs, flush=True)
        if dry_run:
            continue
        for name in jobs:
            task = record[name]
            task.update(status="running", attempts=task.get("attempts", 0) + 1, after=time.time() + 3600)
        save(path, state)
        if not jobs:
            continue
        try:
            checked_main(tag, sha)
        except Exception:
            traceback.print_exc()
            failed = True
            for name in jobs:
                record[name].update(status="failed")
            save(path, state)
            continue
        with ThreadPoolExecutor(max_workers=2) as pool:
            futures = {pool.submit(run_platform, name, tag, sha, retry=bool(retry)): name for name in jobs}
            for future in as_completed(futures):
                task = record[futures[future]]
                try:
                    future.result()
                    task.update(status="published")
                except Exception:
                    traceback.print_exc()
                    failed = True
                    task.update(status="failed", after=time.time() + 3600)
                save(path, state)
    if failed:
        raise RuntimeError("One or more releases failed. See tag-worker.log")


def scheduled():
    # pythonw keeps scheduled polls invisible. Give the CLI tools real output handles.
    python = Path(sys.executable).with_name("python.exe")
    if LOG.exists() and LOG.stat().st_size > 5_000_000:
        LOG.replace(LOG.with_suffix(".previous.log"))
    with LOG.open("a", encoding="utf-8") as log:
        print(time.strftime("%Y-%m-%d %H:%M:%S"), file=log, flush=True)
        return subprocess.call([python, "-X", "utf8", "-u", __file__], cwd=ROOT, stdin=subprocess.DEVNULL,
                               stdout=log, stderr=subprocess.STDOUT, creationflags=subprocess.CREATE_NO_WINDOW)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--init", action="store_true")
    mode.add_argument("--dry-run", action="store_true")
    mode.add_argument("--scheduled", action="store_true")
    mode.add_argument("--retry", metavar="TAG")
    parser.add_argument("--platform", choices=PLATFORMS)
    args = parser.parse_args()
    if bool(args.retry) != bool(args.platform):
        parser.error("--retry TAG requires --platform windows|server")
    os.environ.update(GIT_TERMINAL_PROMPT="0", GCM_INTERACTIVE="never", GH_PROMPT_DISABLED="1",
                      GH_HOST="github.com", CLOUDSDK_CORE_DISABLE_PROMPTS="1")
    if args.scheduled:
        sys.exit(scheduled())
    import msvcrt
    with STATE.with_suffix(".lock").open("a+b") as lock:
        msvcrt.locking(lock.fileno(), msvcrt.LK_NBLCK, 1)
        poll(STATE, init=args.init, dry_run=args.dry_run, retry=args.retry, platform=args.platform)


if __name__ == "__main__":
    main()
