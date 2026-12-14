"""Shared platform publishing and legacy private draft protocol."""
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


def remote_tags(pattern="v*"):
    """Prefer the peeled commit of annotated tags over the tag object itself."""
    lines = subprocess.check_output(["git", "ls-remote", "--tags", URL, "refs/tags/" + pattern,
                                     "refs/tags/" + pattern + "^{}"],
                                    encoding="utf-8", timeout=90)
    refs = {}
    for line in lines.splitlines():
        oid, ref = line.split("\t", 1)
        refs[ref.removeprefix("refs/tags/")] = oid
    return {name: refs.get(name + "^{}", oid) for name, oid in refs.items() if TAG.fullmatch(name) or name == pattern}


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


PLATFORM_PREFIX = "TypeFlow platform build v2\n"
PACKAGES = {"windows": WIN, "macos": APPLE[:1], "ios": APPLE[1:], "server": ()}


def platform_tag(platform, tag):
    if platform not in PACKAGES or not TAG.fullmatch(tag):
        raise ValueError("Invalid release platform or version")
    return tag if platform == "windows" else platform + "-" + tag


def release_list():
    return [r for page in json.loads(gh("api", "--paginate", "--slurp", API + "?per_page=100"))
            for r in page]


def metadata(folder, draft, job, platform=None):
    tag = job["tag"]
    target = platform_tag(platform, tag) if platform else tag
    sums = dict(job.get("windows", {}))
    for name in (*PACKAGES[platform], GUIDE) if platform else (*APPLE, GUIDE):
        if name not in sums:
            sums[name] = digest(folder / name)

    def asset(name):
        size = (verify(draft, name, sums[name])["size"] if name in job.get("windows", {})
                else (folder / name).stat().st_size)
        return dict(name=name, url=f"https://github.com/{REPO}/releases/download/{target}/{name}",
                    sha256=sums[name], size=size)

    platforms = {}
    if platform in (None, "windows"):
        platforms["windows"] = dict(install_strategy="windows-self-replace",
                                    assets=dict(app_exe=asset(WIN[0]),
                                                tsf_package=dict(asset(WIN[1]), **job["dll"])))
    if platform in (None, "macos"):
        platforms["macos"] = dict(install_strategy="macos-next-launch", sparkle_appcast_url=None,
                                  assets=dict(app_package=asset(APPLE[0])))
    if platform in (None, "ios"):
        platforms["ios"] = dict(install_strategy="ios-sideload-ipa", altstore_source_url=None,
                                assets=dict(ipa=asset(APPLE[1])))
    if platform in (None, "server"):
        platforms["server"] = dict(install_strategy="server-systemd-script", branch="main")
        if platform:
            platforms["server"]["commit_sha"] = job["sha"]
    manifest = dict(schema_version=1, repo=REPO, latest_version=tag[1:], release_tag=target,
                    published_at=draft["created_at"], mandatory=False, min_supported_version="0.1.0",
                    platforms=platforms)
    if platform:
        manifest.update(platform=platform, commit_sha=job["sha"])
    (folder / META[0]).write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    sums[META[0]] = digest(folder / META[0])
    (folder / META[1]).write_text("".join(f"{sha}  {name}\n" for name, sha in sorted(sums.items())),
                                  encoding="utf-8")
    sums[META[1]] = digest(folder / META[1])
    return sums


def publish_platform(platform, tag, sha, folder, *, dll=None, legacy=None):
    """Publish exactly one platform. Only our own pinned draft may be resumed."""
    target = platform_tag(platform, tag)
    if not re.fullmatch("[a-f0-9]{40}", sha):
        raise ValueError("Expected full commit SHA")
    job = dict(platform=platform, tag=tag, sha=sha)
    body = PLATFORM_PREFIX + json.dumps(job)
    if legacy is not None:
        old = parse_request(legacy)
        if (platform != "windows" or not old or not old.get("from_tag") or not old["publish"]
                or old["tag"] != tag or old["sha"] != sha):
            raise ValueError("Expected an authorized tag-triggered Windows draft")
        body = legacy["body"]
        job = old
    elif platform == "windows":
        if (set(dll or {}) not in ({"tsf_dll_sha256"}, {"tsf_dll_sha256", "tsf_x86_dll_sha256"})
                or not all(re.fullmatch("[a-f0-9]{64}", h) for h in dll.values())):
            raise ValueError("Missing Windows TSF hashes")
        job["dll"] = dll

    def check_refs():
        verify_tag(tag, sha)
        if target != tag and remote_tags(target).get(target) not in (None, sha):
            raise ValueError("Conflicting platform tag: " + target)

    def validate(item):
        if (item["tag_name"] != target or not item["draft"] or item.get("prerelease")
                or item["body"].replace("\r\n", "\n") != body.replace("\r\n", "\n")
                or (legacy is not None and item["id"] != legacy["id"])
                or (legacy is None and item["target_commitish"] != sha)):
            raise ValueError("Unexpected draft or existing release: " + target)

    check_refs()
    matches = [r for r in release_list() if r["tag_name"] == target]
    if not matches and legacy is None:
        draft = json.loads(gh("api", API, "-X", "POST", "-f", "tag_name=" + target,
                              "-f", "target_commitish=" + sha, "-F", "draft=true",
                              "-f", "name=TypeFlow " + platform + " " + tag, "-f", "body=" + body))
    elif len(matches) == 1:
        draft = matches[0]
    else:
        raise ValueError("Missing or duplicate draft: " + target)
    validate(draft)
    sums = metadata(folder, draft, job, platform)

    def missing(item):
        validate(item)
        names = [a["name"] for a in item["assets"]]
        if len(names) != len(set(names)) or set(names) - sums.keys():
            raise ValueError("Unexpected assets for " + target)
        for name in names:
            size = verify(item, name, sums[name])["size"]
            if size <= 0 or (name not in job.get("windows", {}) and size != (folder / name).stat().st_size):
                raise ValueError("Invalid asset size: " + name)
        return [folder / name for name in sums if name not in names]

    files = missing(draft)
    if any(file.stat().st_size <= 0 for file in files):
        raise ValueError("Empty local asset")
    if files:
        check_refs()
        gh("release", "upload", target, *files, "--repo", REPO)
    endpoint = API + "/" + str(draft["id"])
    if missing(json.loads(gh("api", endpoint))):
        raise ValueError("Incomplete draft: " + target)
    versions = release_list()
    if [r["id"] for r in versions if r["tag_name"] == target] != [draft["id"]]:
        raise ValueError("Conflicting release: " + target)

    def version(name):
        return tuple(map(int, name[1:].split(".")))

    latest = platform == "windows" and not any(
        TAG.fullmatch(r["tag_name"]) and not r["draft"] and not r.get("prerelease")
        and version(r["tag_name"]) >= version(tag) for r in versions)
    check_refs()
    result = json.loads(gh("api", endpoint, "-X", "PATCH", "-F", "draft=false",
                           "-f", "make_latest=" + str(latest).lower(),
                           "-f", f"body=TypeFlow {platform} {tag} ({sha})"))
    if result["draft"] or result["tag_name"] != target or remote_tags(target).get(target) != sha:
        raise ValueError("Check published tag: " + target)
    return result
