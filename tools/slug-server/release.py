"""The same build identifier used by the app, helper and both workers."""
from pathlib import Path

root = Path(__file__).resolve().parents[2]
settings = dict(line.split(" = ", 1) for line in (root / "Config/Version.xcconfig").read_text().splitlines()
                if " = " in line)
version = settings["MARKETING_VERSION"]
build = int(settings["CURRENT_PROJECT_VERSION"])
greeting = {"version": version, "build": build}

if __name__ == "__main__":
    print(build)
