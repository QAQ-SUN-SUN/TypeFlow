"""Private draft protocol shared by the Windows producer and Mac consumer."""
import hashlib
import json
import re
import subprocess

REPO = "QAQ-SUN-SUN/TypeFlow"
URL = f"https://github.com/{REPO}.git"
API = "repos/" + REPO + "/releases"
WIN = ("TypeFlow.exe", "TypeFlow-Windows-TSF-x64.zip", "TypeFlow-Windows-x64.zip")
APPLE = ("TypeFlow-macOS-universal.zip", "TypeFlow-iOS-unsigned.ipa")
GUIDE = "TypeFlow-User-Guide-zh.md"
META = ("update-manifest.json", "SHA256SUMS.txt")
TAG = re.compile(r"v[0-9]+\.[0-9]+\.[0-9]+")
PREFIX = "TypeFlow offline build v1\n"


def gh(*args):
    return subprocess.check_output(["gh", *args], encoding="utf-8")


def digest(path):
    checksum = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1048576), b""):
            checksum.update(block)
    return checksum.hexdigest()


def remote_tags():
    """Prefer the peeled commit of annotated tags over the tag object itself."""
    lines = subprocess.check_output(["git", "ls-remote", "--tags", URL, "refs/tags/v*"],
                                    encoding="utf-8", timeout=90)
    refs = {}
    for line in lines.splitlines():
        oid, ref = line.split("\t", 1)
        refs[ref.removeprefix("refs/tags/")] = oid
    return {name: refs.get(name + "^{}", oid) for name, oid in refs.items() if TAG.fullmatch(name)}


def verify_tag(tag, expected=None):
    # A manual request reserves a new name. A tag-triggered one must keep its original commit.
    if remote_tags().get(tag) != expected:
        raise ValueError(f"Unexpected remote tag {tag}, expected {expected or 'unused name'}")


def verify_job_tag(job):
    verify_tag(job["tag"], job["sha"] if job.get("from_tag") else None)


def parse_request(draft):
    body = (draft.get("body") or "").replace("\r\n", "\n")
    if not draft["draft"] or not body.startswith(PREFIX):
        return None
    job = json.loads(body[len(PREFIX):])
    if (not TAG.fullmatch(job["tag"]) or draft["tag_name"] != job["tag"]
            or not re.fullmatch("[a-f0-9]{40}", job["sha"])
            or type(job.get("from_tag", False)) is not bool
            or (not job.get("from_tag") and draft["target_commitish"] != job["sha"])
            or type(job["publish"]) is not bool
            or set(job["windows"]) != set(WIN)
            or set(job["dll"]) not in ({"tsf_dll_sha256"}, {"tsf_dll_sha256", "tsf_x86_dll_sha256"})
            or not all(re.fullmatch("[a-f0-9]{64}", h) for h in job["dll"].values())):
        raise ValueError("Invalid release request")
    for name in WIN:
        verify(draft, name, job["windows"][name])
    return job


def verify(draft, name, expected):
    asset = next((a for a in draft["assets"] if a["name"] == name), None)
    if not asset or asset["state"] != "uploaded" or asset["digest"] != "sha256:" + expected:
        raise ValueError("Missing or changed asset: " + name)
    return asset


def metadata(folder, draft, job):
    tag = job["tag"]

    def asset(name):
        sha = job["windows"][name] if name in WIN else digest(folder / name)
        size = verify(draft, name, sha)["size"] if name in WIN else (folder / name).stat().st_size
        return dict(name=name, url=f"https://github.com/{REPO}/releases/download/{tag}/{name}",
                    sha256=sha, size=size)

    manifest = dict(schema_version=1, repo=REPO, latest_version=tag[1:], release_tag=tag,
                    published_at=draft["created_at"], mandatory=False, min_supported_version="0.1.0",
                    platforms={
                        "windows": dict(install_strategy="windows-self-replace",
                                        assets=dict(app_exe=asset(WIN[0]),
                                                    tsf_package=dict(asset(WIN[1]), **job["dll"]))),
                        "macos": dict(install_strategy="macos-next-launch", sparkle_appcast_url=None,
                                      assets=dict(app_package=asset(APPLE[0]))),
                        "ios": dict(install_strategy="ios-sideload-ipa", altstore_source_url=None,
                                    assets=dict(ipa=asset(APPLE[1]))),
                        "server": dict(install_strategy="server-systemd-script", branch="main"),
                    })
    (folder / META[0]).write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    sums = dict(job["windows"])
    sums.update({name: digest(folder / name) for name in (*APPLE, GUIDE, META[0])})
    (folder / META[1]).write_text("".join(f"{sha}  {name}\n" for name, sha in sorted(sums.items())),
                                  encoding="utf-8")
