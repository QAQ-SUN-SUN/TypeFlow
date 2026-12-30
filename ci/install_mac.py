"""Install the reviewed worker under the current user, or unload it without deleting builds."""
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys

from mac_worker import HOME, URL, initialize_tags, server_settings

LABEL = "local.typeflow.build"
PLIST = Path.home() / "Library/LaunchAgents" / (LABEL + ".plist")


def config():
    return {
        "Label": LABEL,
        "ProgramArguments": ["/usr/bin/caffeinate", "-i", sys.executable, "-u", str(HOME / "mac_worker.py")],
        "EnvironmentVariables": {"PATH": os.environ["PATH"], "GIT_TERMINAL_PROMPT": "0",
                                 "GH_PROMPT_DISABLED": "1", "GH_HOST": "github.com",
                                 "CLOUDSDK_CORE_DISABLE_PROMPTS": "1"},
        "RunAtLoad": True,
        "StartCalendarInterval": [{"Minute": minute} for minute in range(0, 60, 5)],
        "StandardOutPath": str(HOME / "worker.log"),
        "StandardErrorPath": str(HOME / "worker.log"),
        "WorkingDirectory": str(HOME),
    }


def install_files(ci, home):
    for name in ("mac_worker.py", "release.py", "cloud_check.py", "cloudbuild.yaml"):
        shutil.copyfile(ci / name, home / name)
    target = home / "build/ci-settings.json"
    settings = server_settings(ci.parent / "build/ci-settings.json")
    if settings:
        target.parent.mkdir(parents=True, exist_ok=True)
        temp = target.with_suffix(".tmp")
        temp.write_text(json.dumps(settings) + "\n", encoding="utf-8")
        temp.replace(target)
    if not server_settings(target) or not shutil.which("gcloud"):
        print("Warning: Server builds will wait for gcloud and valid settings at", target)


def main():
    if sys.platform != "darwin" or sys.version_info < (3, 9):
        sys.exit("Requires macOS and Python 3.9+")
    if sys.argv[1:] not in ([], ["--uninstall"]):
        sys.exit("Usage: python3 ci/install_mac.py [--uninstall]")
    domain = f"gui/{os.getuid()}"
    if not sys.argv[1:]:
        for command in (["gh", "auth", "status", "--hostname", "github.com"],
                        ["git", "ls-remote", "--exit-code", URL, "refs/heads/main"]):
            subprocess.run(command, check=True, stdout=subprocess.DEVNULL)
        for command in (["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], ["xcodegen", "--version"]):
            try:
                subprocess.run(command, check=True, stdout=subprocess.DEVNULL)
            except (OSError, subprocess.CalledProcessError):
                print("Warning: iOS builds require", command[0], "and the iPhoneOS SDK")
        HOME.mkdir(mode=0o700, parents=True, exist_ok=True)
        initialize_tags()
    if PLIST.exists():
        subprocess.run(["launchctl", "bootout", domain, PLIST], check=False)
        PLIST.unlink()
    if sys.argv[1:]:
        return
    install_files(Path(__file__).resolve().parent, HOME)
    PLIST.parent.mkdir(parents=True, exist_ok=True)
    PLIST.write_bytes(plistlib.dumps(config()))
    subprocess.run(["launchctl", "bootstrap", domain, PLIST], check=True)
    print("Installed. Log:", HOME / "worker.log")


if __name__ == "__main__":
    main()
