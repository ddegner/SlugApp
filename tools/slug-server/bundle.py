"""Make the same source archive on both hosts, without local paths, owners or extended attributes."""
import argparse
import gzip
import hashlib
from pathlib import Path
import runpy
import tarfile


def archive(destination, files):
    with destination.open("xb") as output, gzip.GzipFile(fileobj=output, mode="wb", filename="", mtime=0) as stream, \
            tarfile.open(mode="w|", fileobj=stream) as tar:
        for name, path in sorted(files.items()):
            if path.is_symlink() or not path.is_file():
                raise ValueError(f"Missing file or link in server distribution ({name}).")
            info = tarfile.TarInfo(name)
            info.mode = 0o755 if path.stat().st_mode & 0o111 else 0o644
            info.size = path.stat().st_size
            with path.open("rb") as content:
                tar.addfile(info, content)


def bundle(root, destination):
    sources = runpy.run_path(str(root / "tools/slug-server/source-id.py"))["sources"]
    tools = ["tools/slug-server/" + name for name in (
        "Dockerfile", "README.md", "build.sh", "bundle.py", "bundle.sh", "check-shared-archive.py",
        "check-writer.py", "launch-linux.sh", "launch-macos.sh", "release.py", "slug-library", "source-id.py", "storage-report.py", "test-client.py")]
    tools += ["tools/with-build-lock", "docs/slug-server.md", "docs/slug-server-operations.md", "docs/development.md",
              "tools/qualification/slug-remount-check.py", "tools/qualification/slug-ssh-check.py", "tools/qualification/slug-install-check.py", "tools/qualification/slug-camera-fixtures.py", "tools/qualification/slug-wire-smoke.py",
              "tools/qualification/slug-server-metrics.py", "tools/qualification/slug-metadata-compare.py",
              "tools/qualification/slug-library-check.py",
              "tools/compatibility/fixture-sources.json"]
    files = {path: root / path for path in sources(root, tools)}
    archive(destination, files)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", type=Path)
    args = parser.parse_args()
    bundle(Path(__file__).resolve().parents[2], args.destination)
    print(hashlib.sha256(args.destination.read_bytes()).hexdigest(), args.destination, sep="  ")
