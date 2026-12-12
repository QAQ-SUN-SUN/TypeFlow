"""Installed separately from the checkout. All child processes run inside the worker."""
import os
from pathlib import Path
import subprocess
import sys

if os.geteuid() == 0 or os.path.exists("/root/.config/gh") or os.path.exists("/opt/typeflow-host"):
    raise SystemExit("Expected an isolated, unprivileged worker")

interfaces = Path("/proc/net/dev").read_text().splitlines()[2:]
if [line.split(":")[0].strip() for line in interfaces] != ["lo"]:
    raise SystemExit("Expected loopback only")
if os.access("/src", os.W_OK) or os.access("/usr", os.W_OK):
    raise SystemExit("Expected read-only mounts")

# Pass an explicit environment, including no systemd notification or credential variables.
env = dict(PATH="/usr/bin:/bin", HOME="/tmp", LANG="C.UTF-8", PYTHONDONTWRITEBYTECODE="1")
steps = [
    ("host", "-m", "unittest", "discover", "-s", "server", "-p", "test_*.py", "-v"),
    ("rime", "Tests/Rime/test_offline.py"),
    ("learning", "Tests/Learning/desktop_contract.py", "--output", "/tmp/fixtures"),
]
failed = False
for name, *args in steps:
    print(f"BEGIN {name}")
    code = subprocess.run([sys.executable, *args], env=env).returncode
    print(f"END {name} exit={code}")
    failed |= code != 0
sys.exit(int(failed))
