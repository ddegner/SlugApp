#!/usr/bin/env python3
"""Verify and publish the matching Slug app and server archives with checksums."""

import argparse
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import plistlib
import runpy
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import zipfile


REPOSITORY = "ddegner/SlugApp"
SERVER = Path(__file__).resolve().parent / "slug-server"
RELEASE = runpy.run_path(str(SERVER / "release.py"))
BUNDLE = runpy.run_path(str(SERVER / "bundle.py"))
SERVER_NAME = "Slug-Server.tar.gz"
# GitHub's /releases/latest/download/ link in README.md needs the same name on every release.
ARCHIVE_NAME = "Slug-macOS-arm64.zip"
DEVELOPER_ID = (
    '=anchor apple generic and identifier "com.degner.framereview"'
    ' and certificate 1[field.1.2.840.113635.100.6.2.6] exists'
    ' and certificate leaf[field.1.2.840.113635.100.6.1.13] exists'
    ' and certificate leaf[subject.OU] = "Q26G342EEL"'
)


def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as binary:
        for chunk in iter(lambda: binary.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def verify_versions(app):
    helpers = list((app / "Contents/XPCServices").glob("*.xpc"))
    if len(helpers) != 1:
        raise ValueError("Expected the embedded RAW preview service.")
    for path in (app, *helpers):
        info = plistlib.loads((path / "Contents/Info.plist").read_bytes())
        if (info.get("CFBundleShortVersionString"), info.get("CFBundleVersion")) != (
                RELEASE["version"], str(RELEASE["build"])):
            raise ValueError(f"{path.name} differs from the server release.")


def verify_distribution(archive):
    # Use ditto so verification sees the bundle and stapled ticket as a Mac user will.
    with tempfile.TemporaryDirectory(prefix="slug-distribution-check-") as directory:
        extracted = Path(directory).resolve()
        with zipfile.ZipFile(archive) as package:
            roots = set()
            for entry in package.infolist():
                member = PurePosixPath(entry.filename)
                if not member.parts or member.is_absolute() or ".." in member.parts:
                    raise ValueError(f"Invalid archive path ({entry.filename}).")
                roots.add(member.parts[0])
                if stat.S_ISLNK(entry.external_attr >> 16):
                    target = (extracted / member.parent / os.fsdecode(package.read(entry))).resolve()
                    if not target.is_relative_to(extracted):
                        raise ValueError(f"Archive symlink leaves the distribution folder ({entry.filename}).")

        bundles = roots - {"__MACOSX", ".DS_Store"}
        if len(bundles) != 1 or not next(iter(bundles)).endswith(".app"):
            raise ValueError("The release ZIP must contain one app bundle at its top level.")
        app = extracted / next(iter(bundles))
        subprocess.run(["/usr/bin/ditto", "-x", "-k", archive, extracted], check=True)
        if app.is_symlink() or not app.is_dir():
            raise ValueError("The release ZIP must contain the app bundle itself.")
        subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", app], check=True)
        subprocess.run(["/usr/bin/codesign", "--verify", "--strict", "-R", DEVELOPER_ID, app], check=True)
        verify_versions(app)
        subprocess.run(["/usr/bin/xcrun", "stapler", "validate", app], check=True)
        subprocess.run(["/usr/bin/syspolicy_check", "distribution", app], check=True)


def archive_and_checksum(archive):
    checksum = archive.with_name(archive.name + ".sha256")
    archive_digest = sha256(archive)
    checksum.write_text(f"{archive_digest}  {archive.name}\n", encoding="ascii")
    return {archive: archive_digest, checksum: sha256(checksum)}


def prepare_server(worker, image, source_id, directory):
    if not re.fullmatch(r"sha256:[a-f0-9]{64}", image):
        raise ValueError("Expected the qualified Docker image ID.")
    fingerprint = subprocess.check_output([sys.executable, "-IB", SERVER / "source-id.py"], text=True).split()[0]
    if fingerprint != source_id:
        raise ValueError("Worker sources differ from the qualified release.")
    requirement = DEVELOPER_ID.replace("com.degner.framereview", "com.degner.slug-server")
    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", "-R", requirement, worker], check=True)
    subprocess.run(["/usr/bin/lipo", worker, "-verify_arch", "arm64"], check=True)
    if subprocess.check_output([worker, "--version"], text=True).strip() != RELEASE["version"]:
        raise ValueError("The signed macOS worker has a different version.")
    if subprocess.check_output([worker, "--build"], text=True).strip() != str(RELEASE["build"]):
        raise ValueError("The signed macOS worker has a different build.")
    source = directory / "linux-source.tar.gz"
    BUNDLE["bundle"](RELEASE["root"], source)
    parts = {name: SERVER / name for name in ("README.md", "launch-linux.sh", "launch-macos.sh", "storage-report.py")}
    parts.update({"slug-server": worker, source.name: source})
    manifest = directory / "release.json"
    manifest.write_text(json.dumps({
        "version": RELEASE["version"], "build": RELEASE["build"],
        "source_sha256": fingerprint, "qualified_image": image, "worker_sha256": sha256(worker),
        "linux_source_sha256": sha256(source)
    }, indent=2, sort_keys=True) + "\n")
    parts[manifest.name] = manifest
    sums = directory / "SHA256SUMS"
    sums.write_text("".join(f"{sha256(file)}  {name}\n" for name, file in sorted(parts.items())))
    parts[sums.name] = sums
    archive = directory / SERVER_NAME
    BUNDLE["archive"](archive, parts)
    return archive_and_checksum(archive)


def prepare_assets(source, tag, directory, worker, image, source_id):
    if tag.startswith("-"):
        raise ValueError("A release tag cannot start with a hyphen.")
    if not re.search(r"[A-Za-z0-9_]", tag):
        raise ValueError("The release tag needs a name that can be used in a filename.")

    archive = directory / ARCHIVE_NAME
    shutil.copyfile(source, archive)
    verify_distribution(archive)
    assets = archive_and_checksum(archive)
    assets.update(prepare_server(worker, image, source_id, directory))
    return assets


def gh(*arguments, cwd=None, request=None):
    result = subprocess.run(
        ["gh", *arguments],
        input=json.dumps(request) if request is not None else None,
        cwd=cwd,
        check=True,
        text=True,
        stdout=subprocess.PIPE,
    )
    return result.stdout


def find_release(tag):
    pages = json.loads(gh("api", "--paginate", "--slurp", f"repos/{REPOSITORY}/releases?per_page=100"))
    matches = [release for page in pages for release in page if release["tag_name"] == tag]
    if len(matches) > 1:
        raise ValueError(f"More than one GitHub release uses {tag}.")
    return matches[0] if matches else None


def create_draft(args):
    command = [
        "release", "create", args.tag, "--repo", REPOSITORY,
        "--title", f"Slug: {args.tag}", "--draft",
    ]
    if args.target:
        command.extend(["--target", args.target])
    else:
        command.append("--verify-tag")
    if args.notes_file:
        command.extend(["--notes-file", str(args.notes_file)])
    else:
        command.extend(["--notes", ""])
    if args.prerelease:
        command.append("--prerelease")
    gh(*command)
    release = find_release(args.tag)
    if release is None or not release["draft"]:
        raise ValueError(f"Could not find the new GitHub draft for {args.tag}.")
    return release


def missing_assets(release, expected):
    uploaded = {asset["name"]: asset for asset in release["assets"]}
    expected_names = {path.name for path in expected}
    extra_archives = [
        name for name in uploaded
        if name.lower().endswith((".zip", ".zip.sha256", ".tar.gz", ".tar.gz.sha256")) and name not in expected_names
    ]
    if extra_archives:
        raise ValueError(f"Release has a different archive or checksum file ({', '.join(extra_archives)}).")

    missing = []
    for path, digest in expected.items():
        asset = uploaded.get(path.name)
        if asset is None:
            missing.append(path)
            continue
        if asset["state"] != "uploaded" or asset["size"] != path.stat().st_size:
            raise ValueError(f"GitHub already has an incomplete or different {path.name}.")
        remote_digest = asset.get("digest")
        if not remote_digest:
            with tempfile.TemporaryDirectory(prefix="slug-release-check-") as directory:
                local_copy = Path(directory) / path.name
                gh("release", "download", release["tag_name"], "--repo", REPOSITORY,
                   "--pattern", path.name, "--output", str(local_copy))
                remote_digest = "sha256:" + sha256(local_copy)
        if remote_digest != f"sha256:{digest}":
            raise ValueError(f"GitHub already has a different {path.name}.")
    return missing


def publish(args, expected, directory):
    release = find_release(args.tag)
    if release is None:
        release = create_draft(args)
    if release["prerelease"] != args.prerelease:
        raise ValueError(f"The existing GitHub release for {args.tag} has a different prerelease setting.")
    if args.target and release["target_commitish"] != args.target:
        raise ValueError(f"The existing GitHub release for {args.tag} has a different tag target.")

    # Keep previously shared versioned downloads working and verify them on reruns.
    filename_tag = re.sub(r"[^A-Za-z0-9._-]+", "-", args.tag).strip(".-")
    original = directory / f"Slug-{filename_tag}-macOS-arm64.zip"
    if any(asset["name"] == original.name for asset in release["assets"]):
        os.link(directory / ARCHIVE_NAME, original)
        expected.update(archive_and_checksum(original))

    release_endpoint = f"repos/{REPOSITORY}/releases/{release['id']}"
    missing = missing_assets(release, expected)
    if missing:
        if not release["draft"]:
            raise ValueError(f"The published release for {args.tag} is missing one or more files.")
        gh("release", "upload", args.tag, "--repo", REPOSITORY,
           *(path.name for path in missing), cwd=directory)
        release = json.loads(gh("api", release_endpoint))
        if release["tag_name"] != args.tag or missing_assets(release, expected):
            raise ValueError("GitHub did not return both uploaded release files.")

    if release["draft"] and not args.draft:
        release = json.loads(gh("api", "--method", "PATCH", release_endpoint, "--input", "-",
                                request={"draft": False}))
        if release["tag_name"] != args.tag or release["draft"] or missing_assets(release, expected):
            raise ValueError("Could not verify the published GitHub release.")

    status = "Draft ready" if release["draft"] else "Published"
    print(f"{status} at {release['html_url']}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("tag", help="GitHub release tag, for example v0.1.17")
    parser.add_argument("archive", type=Path, help="Final ZIP containing the signed, notarized and stapled app")
    parser.add_argument("--server-worker", required=True, type=Path, help="Signed macOS slug-server binary")
    parser.add_argument("--server-image", required=True, help="Qualified Docker image ID including sha256 prefix")
    parser.add_argument("--server-source-id", required=True, help="Qualified worker source SHA-256")
    parser.add_argument("--notes-file", type=Path, help="Release notes")
    parser.add_argument("--prerelease", action="store_true", help="Mark a new release as a prerelease")
    parser.add_argument("--draft", action="store_true", help="Upload and verify the files in a draft")
    parser.add_argument("--target", help="Commit or branch to tag when the release tag does not already exist")
    parser.add_argument("--prepare-only", type=Path, metavar="DIRECTORY",
                        help="Write both archives and checksums locally without contacting GitHub")
    args = parser.parse_args()

    try:
        with tempfile.TemporaryDirectory(prefix="slug-release-") as directory:
            staging = Path(directory)
            expected = prepare_assets(args.archive, args.tag, staging, args.server_worker.resolve(),
                                      args.server_image, args.server_source_id)
            if args.prepare_only:
                args.prepare_only.mkdir(parents=True, exist_ok=True)
                destinations = [args.prepare_only / path.name for path in expected]
                if any(path.exists() for path in destinations):
                    raise ValueError(f"A release file already exists in {args.prepare_only}.")
                for source, destination in zip(expected, destinations):
                    with source.open("rb") as original, destination.open("xb") as output:
                        shutil.copyfileobj(original, output)
                    print(destination)
            else:
                publish(args, expected, staging)
    except subprocess.CalledProcessError as error:
        parser.exit(1, f"{Path(error.cmd[0]).name} failed with exit code {error.returncode}.\n")
    except (OSError, ValueError, zipfile.BadZipFile) as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    main()
