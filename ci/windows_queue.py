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
from release import API, REPO, WIN, TAG, PREFIX, digest, gh, reject_tag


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


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("tag", help="vX.Y.Z")
    parser.add_argument("--queue", action="store_true", help="test main in GCP and create a draft")
    parser.add_argument("--publish", action="store_true", help="let the Mac publish after validation")
    parser.add_argument("--vps", action="store_true", help="require successful VPS status instead of Cloud Build")
    args = parser.parse_args()
    if not TAG.fullmatch(args.tag) or ((args.publish or args.vps) and not args.queue):
        parser.error("Expected vX.Y.Z. --publish and --vps require --queue.")
    os.chdir(ROOT)
    if args.queue:
        subprocess.run(["git", "fetch", "--no-tags", f"https://github.com/{REPO}.git",
                        "refs/heads/main:refs/typeflow/queue-main"], check=True)
        reject_tag(args.tag)
        releases = json.loads(gh("api", "--paginate", "--slurp", API + "?per_page=100"))
        if any(r["tag_name"] == args.tag for page in releases for r in page):
            raise ValueError("Release or draft already exists: " + args.tag)
    ref = "refs/typeflow/queue-main" if args.queue else "HEAD"
    sha = subprocess.check_output(["git", "rev-parse", ref], text=True).strip()
    output = ROOT / "build/offline" / args.tag / sha
    with tempfile.TemporaryDirectory() as folder:
        work = Path(folder)
        source = work / "snapshot.zip"
        subprocess.run(["git", "archive", "-o", source, sha], check=True)
        with zipfile.ZipFile(source) as archive:
            archive.extractall(work)
        hashes = build(work, output, args.tag)
    print("Windows packages:", output, flush=True)
    if args.queue:
        if args.vps:
            statuses = json.loads(gh("api", f"repos/{REPO}/commits/{sha}/status"))["statuses"]
            if not any(s["context"] == "typeflow/vps-linux" and s["state"] == "success"
                       for s in statuses):
                raise ValueError("No successful VPS status for " + sha)
        else:
            check(sha)
        request = dict(sha=sha, tag=args.tag, publish=args.publish, dll=hashes,
                       windows={name: digest(output / name) for name in WIN})
        print(gh("release", "create", args.tag, "--repo", REPO, "--target", sha, "--draft",
                 "--title", "TypeFlow " + args.tag, "--notes", PREFIX + json.dumps(request),
                 *(output / name for name in WIN)))


if __name__ == "__main__":
    main()
