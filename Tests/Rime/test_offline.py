"""Exercise the offline schema with fixtures or a complete macOS build (--mac-bundle)."""
import argparse
from ctypes.util import find_library
from pathlib import Path
import shutil
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
shim = root / "Sources/CRimeShim"
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--mac-bundle", type=Path, help="Path to the built TypeFlow.app")
args = parser.parse_args()
with tempfile.TemporaryDirectory() as tmp:
    work = Path(tmp)
    binary = work / "offline"
    subprocess.run(["cc", "-I", shim / "include", shim / "rime_shim.c", root / "Tests/Rime/offline.c",
                    "-ldl", "-o", binary], check=True)
    if args.mac_bundle:
        contents = args.mac_bundle.resolve() / "Contents"
        library = contents / "Frameworks/librime.1.dylib"
        shared = contents / "Resources/rime"
        # Keep the full dictionaries in shared data, just as the app does on first launch.
        for source in [shared / "default.custom.yaml", *shared.glob("typeflow*.yaml")]:
            shutil.copy(source, work)
        subprocess.run([binary, library, shared, work, "--redeploy"],
                       input="nihao 你好\nd 的\nw 我\n" * 1000, text=True, encoding="utf8", check=True)
        raise SystemExit(0)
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
