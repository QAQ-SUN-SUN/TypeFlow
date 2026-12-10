"""Exercise the checked-in schema with small, deterministic offline dictionary fixtures."""
from ctypes.util import find_library
from pathlib import Path
import shutil
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
shim = root / "Sources/CRimeShim"
with tempfile.TemporaryDirectory() as tmp:
    work = Path(tmp)
    binary = work / "offline"
    subprocess.run(["cc", "-I", shim / "include", shim / "rime_shim.c", root / "Tests/Rime/offline.c",
                    "-ldl", "-o", binary], check=True)
    for source in (root / "rime").glob("*.yaml"):
        shutil.copy(source, work)
    # Only dictionaries are fixtures. Production processors, translators and ranking run unmodified.
    for name, rows in [("rime_ice", "大\tda\n词\tci\n方案\tfang an\n反感\tfan gan\n"), ("melt_eng", "Docker\tdocker\n")]:
        (work / f"{name}.dict.yaml").write_text(
            f"---\nname: {name}\nversion: '1'\nsort: original\n...\n{rows}", encoding="utf8")
    (work / "melt_eng.schema.yaml").write_text(
        "schema:\n  schema_id: melt_eng\n  name: melt_eng\n  version: '1'\ntranslator:\n  dictionary: melt_eng\n")
    rows = (work / "typeflow_shortcodes.dict.yaml").read_text(encoding="utf8").split("...\n")[1].splitlines()
    assert len(rows) == 26
    cases = [line.split("\t")[1] + " " + line.split("\t")[0] for line in rows]
    subprocess.run([binary, find_library("rime") or "librime.so.1", "/usr/share/rime-data", work],
                   input="\n".join((cases + ["ci 词", "fang'an 方案", "fan'gan 反感", "docker Docker", "localhost localhost"]) * 100), text=True, encoding="utf8", check=True)
