"""Require evidence of every listed camera test in one full or several grouped Swift Testing logs."""
import argparse
import json
import re
from pathlib import Path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("log", nargs="+", type=Path)
    args = parser.parse_args()
    manifest = json.loads(Path(__file__).with_name("required-camera-tests.json").read_text())
    log = "\n".join(path.read_text(errors="replace") for path in args.log)
    missing = []
    if not manifest or not re.search(r"Test run with .* passed after ", log) or "recorded an issue" in log:
        missing.append("A successful test run is required")
    for variable, tests in manifest.items():
        for name in tests:
            if not re.search(rf"Test {re.escape(name)}\(\) passed after ", log):
                missing.append(f"{name} ({variable})")
    if missing:
        raise SystemExit("Incomplete camera coverage\n" + "\n".join(missing))
    print(f"Verified {sum(map(len, manifest.values()))} required camera tests")


if __name__ == "__main__":
    main()
