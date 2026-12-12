"""Root-owned poller. Never import or execute checkout files on the host."""
import hashlib
import json
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
from datetime import datetime, timezone
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo

REPO = "QAQ-SUN-SUN/TypeFlow"
REMOTE = f"https://github.com/{REPO}.git"
STATE = Path("/var/lib/typeflow-ci")
SOURCE = STATE / "source"
RUNS = STATE / "runs"
LATEST = STATE / "latest"
LOG = STATE / "worker.log"
FILES = {
    "typeflow_server.py", "learning_engine.py", "lexicon_sync.py", "privacy_redactor.py",
    "transform_log.py", "update_manager.py", "user_memory.py", "scripts/learning_archive.py",
    "config.example.json",
}


def run(*args, timeout=45, cwd=None):
    # Do not put credentials or remote diagnostics in the journal.
    return subprocess.run(args, cwd=cwd, check=True, timeout=timeout, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, text=True).stdout.strip()


def export(sha):
    with tempfile.TemporaryDirectory(dir=STATE, prefix="fetch-") as tmp:
        repo = Path(tmp) / "git"
        run("git", "clone", "--bare", "--depth=1", "--single-branch", "--branch=main",
            "--no-tags", REMOTE, repo, timeout=90)
        if run("git", "-C", repo, "rev-parse", "refs/heads/main") != sha:
            raise RuntimeError("main moved during fetch")
        archive = Path(tmp) / "source.tar"
        run("git", "-C", repo, "archive", "-o", archive, sha, "server", "rime",
            "Sources/CRimeShim", "Tests/Rime", "Tests/Learning")
        SOURCE.mkdir(mode=0o755)
        SOURCE.chmod(0o755)
        with tarfile.open(archive, "r:") as tar:
            for member in tar:
                if member.isdir():
                    continue
                path = Path(member.name)
                if not member.isfile() or path.is_absolute() or ".." in path.parts:
                    raise ValueError("Unexpected archive entry")
                if path.parts[0] == "server" and not (
                    path.suffix == ".py" or path == Path("server/config.example.json")
                ):
                    continue
                target = SOURCE / path
                target.parent.mkdir(parents=True, exist_ok=True)
                with target.open("xb") as out:
                    shutil.copyfileobj(tar.extractfile(member), out)
                target.chmod(0o444)
        for directory in SOURCE.rglob("*"):
            if directory.is_dir():
                directory.chmod(0o755)


def package(out, sha):
    server = SOURCE / "server"
    modules = {p.name for p in server.glob("*.py") if not p.name.startswith("test_")}
    if modules != {f for f in FILES if f.endswith(".py") and "/" not in f}:
        raise ValueError("Review the runtime module list")
    config = json.loads((server / "config.example.json").read_text())
    if config.get("access_token") or config.get("updates", {}).get("github_token") or any(
        profile.get("api_key") for profile in config["profiles"]
    ):
        raise ValueError("Example config has credentials")
    path = out / f"TypeFlow-host-{sha}.zip"
    files = {"server/" + name: (server / name).read_bytes() for name in sorted(FILES)}
    with ZipFile(path, "x", compression=ZIP_DEFLATED) as bundle:
        for name, data in files.items():
            # Fixed ZIP timestamps keep repeated builds of a commit byte-identical.
            entry = ZipInfo(name)
            entry.external_attr = 0o100644 << 16
            bundle.writestr(entry, data, compress_type=ZIP_DEFLATED)
    with ZipFile(path) as bundle:
        if bundle.namelist() != list(files) or any(bundle.read(k) != v for k, v in files.items()):
            raise ValueError("Package verification failed")
    digest = hashlib.sha256(path.read_bytes()).hexdigest()
    (out / "SHA256SUMS").write_text(f"{digest}  {path.name}\n")
    run("sha256sum", "--check", "SHA256SUMS", cwd=out)


def report(out, sha, result):
    if not (out / "reported").exists():
        try:
            run("gh", "api", "--silent", "--method", "POST", f"repos/{REPO}/statuses/{sha}",
                "-f", "context=typeflow/vps-linux", "-f", f"state={result}",
                "-f", "description=Linux host, offline Rime, learning contract and source ZIP",
                timeout=25)
        except subprocess.SubprocessError:
            print("GitHub status delivery failed, will retry on next poll")
            return False
        (out / "reported").touch()
        print(f"Reported {sha} {result}")
    return True


def main():
    RUNS.mkdir(exist_ok=True)
    for tmp in STATE.glob("fetch-*"):
        shutil.rmtree(tmp)
    shutil.rmtree(SOURCE, ignore_errors=True)
    LOG.unlink(missing_ok=True)
    previous = None
    if LATEST.exists():
        previous, result = (LATEST / "result").read_text().split()
        delivered = report(LATEST, previous, result)

    sha, ref = run("git", "ls-remote", "--exit-code", REMOTE, "refs/heads/main").split()
    if ref != "refs/heads/main" or not re.fullmatch("[0-9a-f]{40}", sha):
        raise ValueError("Invalid main ref")
    force = STATE / "retest"
    if previous == sha and not force.exists():
        print(f"Unchanged {sha}, last result {result}")
        return delivered and result == "success"

    print(f"Checking {sha}")
    try:
        export(sha)
    except Exception:
        shutil.rmtree(SOURCE, ignore_errors=True)
        raise
    force.unlink(missing_ok=True)
    out = RUNS / (datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%S.%fZ-") + sha)
    out.mkdir()
    result = "failure"
    try:
        run("systemctl", "start", "typeflow-ci-worker.service", timeout=330)
        if not re.search(rb"(?m)^Ran [1-9]\d* tests? in ", LOG.read_bytes()):
            raise RuntimeError("Missing unittest result")
        package(out, sha)
        result = "success"
    except Exception as error:
        print(f"Test or packaging failure: {error}")
        for path in out.iterdir():
            path.unlink()
    finally:
        if LOG.exists():
            LOG.rename(out / "worker.log")
        shutil.rmtree(SOURCE)
    (out / "result").write_text(f"{sha} {result}\n")
    link = STATE / "latest.new"
    link.unlink(missing_ok=True)
    link.symlink_to(out)
    link.replace(LATEST)
    previous_runs = sorted((p for p in RUNS.iterdir() if p != out), reverse=True)
    for old in previous_runs[4:]:
        shutil.rmtree(old)
    print(f"Finished {sha} {result}")
    return report(out, sha, result) and result == "success"


if __name__ == "__main__":
    sys.exit(0 if main() else 1)
