"""Fetch the four public, pinned qualification inputs into a fresh disposable run."""
import hashlib
import json
from pathlib import Path
import subprocess
import sys

manifest = json.loads((Path(__file__).parents[1] / "compatibility/fixture-sources.json").read_bytes())
root = Path(sys.argv[1])
root.mkdir(mode=0o700)
for name in ["04_Sony.ARW", "05_Ricoh.DNG", "03_Canon.CR3", "02_Nikon.NEF"]:
    info = manifest[name]
    path = root / name
    if info["license"] != "CC0-1.0" or not info["source"].startswith("https://raw.pixls.us/"):
        raise ValueError(name)
    subprocess.run(["curl", "--proto", "=https", "--fail", "--silent", "--show-error",
                    "--location", "--retry", "2", "--max-time", "120",
                    "--output", str(path), info["source"]], check=True)
    if hashlib.sha256(path.read_bytes()).hexdigest() != info["sha256"]:
        path.unlink()
        raise ValueError("Fixture checksum mismatch for " + name)
    print(name, "verified", flush=True)
