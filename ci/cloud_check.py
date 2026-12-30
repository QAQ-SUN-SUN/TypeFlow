"""Run the Linux gate on a committed snapshot. Never upload the working directory."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
CLOUD = "gcloud.cmd" if os.name == "nt" else "gcloud"
SOURCES = ["server/*.py", "Sources/CRimeShim/*.c", "Sources/CRimeShim/include/*.h",
           "Sources/CRimeShim/include/module.modulemap", "Tests/Rime/*.py", "Tests/Rime/*.c",
           "rime/*.yaml"]


def archive(commit, target, *, repo=ROOT):
    subprocess.run(["git", "archive", "-o", target, commit, "--", *SOURCES], cwd=repo, check=True)


def check(commit, *, repo=ROOT, settings=None):
    if settings is None:
        config = ROOT / "build/ci-settings.json"
        defaults = json.loads(config.read_text(encoding="utf-8-sig")) if config.exists() else {}
        project = os.getenv("TYPEFLOW_GCP_PROJECT") or defaults.get("project")
        bucket = os.getenv("TYPEFLOW_CI_BUCKET") or defaults.get("bucket")
    else:
        project, bucket = settings["project"], settings["bucket"]
    if not project or not bucket or not bucket.startswith("gs://"):
        raise ValueError("Configure TYPEFLOW_GCP_PROJECT and TYPEFLOW_CI_BUCKET first")
    print(f"Cloud Build: {commit} -> {project}, {bucket}/source", flush=True)
    with tempfile.TemporaryDirectory() as directory:
        source = Path(directory) / "tests.tar.gz"
        archive(commit, source, repo=repo)
        subprocess.run([
            CLOUD, "builds", "submit", source, "--project", project,
            "--config", Path(__file__).with_name("cloudbuild.yaml"), "--region", "us-central1",
            "--service-account", f"projects/{project}/serviceAccounts/typeflow-ci@{project}.iam.gserviceaccount.com",
            "--gcs-source-staging-dir", bucket.rstrip("/") + "/source",
            "--suppress-logs", "--quiet",
        ], check=True)


if __name__ == "__main__":
    revision = sys.argv[1] if len(sys.argv) > 1 else "HEAD"
    sha = subprocess.check_output(["git", "rev-parse", "--verify", "--end-of-options",
                                   revision + "^{commit}"], cwd=ROOT, text=True).strip()
    print("Testing", sha, flush=True)
    check(sha)
