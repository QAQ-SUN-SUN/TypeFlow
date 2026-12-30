"""Poll the TypeFlow release tags from an isolated, per-user Windows installation."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
import time
import traceback

from cloud_check import ROOT
from release import APPLE, PLATFORM_PREFIX, release_list, remote_tags
from windows_queue import checked_main, run_platform

STATE = ROOT / "build/tag-state.json"
LOG = ROOT / "build/tag-worker.log"
MAX_TRIES = 3
PLATFORMS = ("windows",)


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
        if platform not in PLATFORMS:
            raise ValueError("Only Windows retries are handled on Windows")
        record = state.get(retry)
        if (not record or record.get(platform, {}).get("status") not in ("failed", "running")
                or tags.get(retry) != record["sha"]):
            raise ValueError("Retry requires a failed platform and unchanged tag")
        record[platform].update(attempts=0, after=0)

    pending = []
    for tag, sha in sorted(tags.items(), key=lambda item: tuple(map(int, item[0][1:].split(".")))):
        if retry and tag != retry:
            continue
        record = state.setdefault(tag, dict(sha=sha, windows=dict(status="new")))
        if record["sha"] != sha:
            print("Ignoring retargeted version", tag)
            continue
        # v1 records, including failed/running jobs, need explicit review on upgrade.
        if "status" in record:
            continue
        task = record["windows"]
        if (task["status"] not in ("published", "existing")
                and task.get("attempts", 0) < MAX_TRIES and task.get("after", 0) <= time.time()):
            pending.append(tag)
    if not dry_run:
        save(path, state)
    items = release_list() if pending else []
    failed = False
    for tag in pending:
        record = state[tag]
        sha = record["sha"]
        task = record["windows"]
        if any(r["tag_name"] == tag and (
                not r["draft"] or not (r.get("body") or "").startswith(PLATFORM_PREFIX.rstrip())
                or any(a["name"] in APPLE for a in r.get("assets", []))) for r in items):
            task.update(status="existing")
            if not dry_run:
                save(path, state)
            continue
        print("Pending:", tag, "windows", flush=True)
        if dry_run:
            continue
        task.update(status="running", attempts=task.get("attempts", 0) + 1, after=time.time() + 3600)
        save(path, state)
        try:
            checked_main(tag, sha)
            run_platform("windows", tag, sha, retry=bool(retry))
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
        parser.error("--retry TAG requires --platform windows")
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
