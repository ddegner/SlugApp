"""Identify the exact shared sources and tests used to build a worker on either host."""
import argparse
import hashlib
from pathlib import Path


def sources(root, tools=()):
    paths = ["Package.swift", "Config/Version.xcconfig", "Sources/CSlugBuild", "ThirdParty/AdobeXMPCore", "Sources/FrameReviewMetadata",
             "Sources/SlugWire", "Sources/SlugWorker", "Sources/SlugServer", "Sources/SlugServerAdmin", "Sources/SlugServerCLI",
             "Sources/CSlugPlatform", "Sources/CVips", "Tests/SlugWorkerTests"]
    files = []
    for name in [*paths, *tools]:
        node = root / name
        if not node.exists() or node.is_symlink():
            raise ValueError("Missing source or link at " + name)
        items = [node] if node.is_file() else node.rglob("*")
        for item in items:
            if item.is_symlink():
                raise ValueError("Unexpected link at " + str(item))
            if item.is_file() and item.name != ".DS_Store" and not item.name.startswith("._") and "__pycache__" not in item.parts:
                files.append(item.relative_to(root).as_posix())
    return sorted(files)


def inspect(root, list_files):
    files = sources(root)
    combined = hashlib.sha256()
    for path in files:
        content_id = hashlib.sha256((root / path).read_bytes()).hexdigest()
        line = f"{content_id}  {path}\n"
        if list_files:
            print(line, end="")
        combined.update(line.encode("utf-8"))
    if not list_files:
        print(combined.hexdigest(), len(files), "files")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path, nargs="?", default=Path(__file__).resolve().parents[2])
    parser.add_argument("--files", action="store_true", help="List the individual SHA-256 checksums instead")
    args = parser.parse_args()
    inspect(args.root, args.files)
