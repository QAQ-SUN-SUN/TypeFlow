"""Prepare a local Windows package or request a pinned, multi-platform release."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import zipfile

from cloud_check import ROOT, check
from release import API, REPO, URL, WIN, TAG, PREFIX, digest, gh, verify_tag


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


def prepare(tag, sha):
    output = ROOT / "build/offline" / tag / sha
    with tempfile.TemporaryDirectory() as folder:
        work = Path(folder)
        source = work / "snapshot.zip"
        subprocess.run(["git", "archive", "-o", source, sha], cwd=ROOT, check=True)
        with zipfile.ZipFile(source) as archive:
            archive.extractall(work)
        hashes = build(work, output, tag)
    print("Windows packages:", output, flush=True)
    return output, hashes


def enqueue(tag, *, publish, vps=False, tagged_sha=None):
    if not TAG.fullmatch(tag):
        raise ValueError("Expected vX.Y.Z")
    verify_tag(tag, tagged_sha)
    if tag in releases():
        raise ValueError("Release or draft already exists: " + tag)
    tip = fetch_main()
    sha = tagged_sha or tip
    if tagged_sha:
        subprocess.run(["git", "merge-base", "--is-ancestor", sha, tip], cwd=ROOT, check=True)
    output, hashes = prepare(tag, sha)
    verify_tag(tag, tagged_sha)
    if vps:
        statuses = json.loads(gh("api", f"repos/{REPO}/commits/{sha}/status"))["statuses"]
        if not any(s["context"] == "typeflow/vps-linux" and s["state"] == "success"
                   for s in statuses):
            raise ValueError("No successful VPS status for " + sha)
    else:
        check(sha)
    request = dict(sha=sha, tag=tag, publish=publish, dll=hashes, from_tag=bool(tagged_sha),
                   windows={name: digest(output / name) for name in WIN})
    verify_tag(tag, tagged_sha)
    if tag in releases():
        raise ValueError("A release appeared during the build: " + tag)
    print(gh("release", "create", tag, "--repo", REPO, "--target", sha, "--draft",
             *(["--verify-tag"] if tagged_sha else []),
             "--title", "TypeFlow " + tag, "--notes", PREFIX + json.dumps(request),
             *(output / name for name in WIN)))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("tag", help="vX.Y.Z")
    parser.add_argument("--queue", action="store_true", help="test main in GCP and create a draft")
    parser.add_argument("--publish", action="store_true", help="let the Mac publish after validation")
    parser.add_argument("--vps", action="store_true", help="require successful VPS status instead of Cloud Build")
    args = parser.parse_args()
    if not TAG.fullmatch(args.tag) or ((args.publish or args.vps) and not args.queue):
        parser.error("Expected vX.Y.Z. --publish and --vps require --queue.")
    if args.queue:
        enqueue(args.tag, publish=args.publish, vps=args.vps)
    else:
        sha = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip()
        prepare(args.tag, sha)


if __name__ == "__main__":
    main()
