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
import tarfile
import time
import zipfile


SPARKLE = runpy.run_path(str(Path(__file__).with_name("sparkle.py")))
REPOSITORY = SPARKLE["REPOSITORY"]
SERVER = Path(__file__).resolve().parent / "slug-server"
RELEASE = runpy.run_path(str(SERVER / "release.py"))
BUNDLE = runpy.run_path(str(SERVER / "bundle.py"))
SERVER_NAME = "Slug-Server.pkg"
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
        return SPARKLE["verify_github_app"](app)


def archive_and_checksum(archive):
    checksum = archive.with_name(archive.name + ".sha256")
    archive_digest = sha256(archive)
    checksum.write_text(f"{archive_digest}  {archive.name}\n", encoding="ascii")
    return {archive: archive_digest, checksum: sha256(checksum)}


def verify_server_files(folder, names):
    files = {name: folder / name for name in [*names, "SHA256SUMS", "SHA256SUMS.sig"]}
    if any(path.is_symlink() or not path.is_file() for path in files.values()):
        raise ValueError("A server release file is missing or is a link.")
    expected = "".join(f"{sha256(files[name])}  {name}\n" for name in names)
    if files["SHA256SUMS"].read_bytes() != expected.encode("ascii"):
        raise ValueError("Invalid server checksums.")
    source = subprocess.check_output([sys.executable, "-IB", SERVER / "source-id.py"], text=True).split()[0]
    if files["source-id"].read_text().strip() != source:
        raise ValueError("Server sources differ from the qualified release.")
    for name in names:
        if (name.startswith("launch-") or name == "slug-library") and sha256(files[name]) != sha256(SERVER / name):
            raise ValueError("The packaged launcher differs from this checkout.")
    return files


def verify_mac_server(folder):
    files = verify_server_files(folder, ["slug-server", "slug-server-worker", "launch-macos.sh", "source-id"])
    for name, suffix in (("SHA256SUMS", ".manifest"), ("slug-server", ".admin"), ("slug-server-worker", "")):
        requirement = DEVELOPER_ID.replace("com.degner.framereview", "com.degner.slug-server" + suffix)
        args = ["/usr/bin/codesign", "--verify", "--strict", "-R", requirement]
        if name == "SHA256SUMS":
            args += ["--detached", files["SHA256SUMS.sig"]]
        subprocess.run([*args, files[name]], check=True)
        if name == "SHA256SUMS":
            continue
        subprocess.run(["/usr/bin/lipo", files[name], "-verify_arch", "arm64"], check=True)
        expected = ("Slug: Server " if name == "slug-server" else "") + RELEASE["version"]
        if (subprocess.check_output([files[name], "--version"], text=True).strip() != expected or
                subprocess.check_output([files[name], "--build"], text=True).strip() != str(RELEASE["build"])):
            raise ValueError(f"The signed {name} belongs to a different release.")


def verify_linux_server(folder, arch, signers):
    files = verify_server_files(folder, ["slug-server", "worker.oci", "image-id", "launch-linux.sh", "slug-library", "source-id"])
    subprocess.run(["ssh-keygen", "-Y", "verify", "-f", signers, "-I", "slug-server", "-n", "slug-server-release",
                    "-s", files["SHA256SUMS.sig"]], input=files["SHA256SUMS"].read_bytes(), check=True)
    with files["slug-server"].open("rb") as stream:
        header = stream.read(20)
    if (not header.startswith(b"\x7fELF\x02\x01") or int.from_bytes(header[18:20], "little") !=
            {"arm64": 183, "amd64": 62}[arch]):
        raise ValueError(f"Expected a Linux {arch} administration command.")
    with tarfile.open(files["worker.oci"]) as image:
        def read_json(name):
            entry = image.getmember(name)
            if not entry.isfile() or entry.size > 4 << 20:
                raise ValueError(f"Invalid OCI image metadata at {name}.")
            data = image.extractfile(entry).read()
            if name.startswith("blobs/") and hashlib.sha256(data).hexdigest() != name.split("/")[-1]:
                raise ValueError("Mismatched OCI metadata digest.")
            return json.loads(data)

        def blob(digest):
            if not re.fullmatch(r"sha256:[a-f0-9]{64}", digest):
                raise ValueError("Invalid OCI digest.")
            return read_json("blobs/sha256/" + digest[7:])

        manifest, = read_json("index.json")["manifests"]
        pin = blob(manifest["digest"])["config"]["digest"]
        config = blob(pin)
        if (pin != files["image-id"].read_text().strip() or config["os"] != "linux" or
                config["architecture"] != arch or config["config"]["Entrypoint"] != ["/usr/local/bin/slug-server"]):
            raise ValueError(f"Expected the pinned Linux {arch} worker.")
    return files


def prepare_server(args, directory):
    package = directory / SERVER_NAME
    shutil.copyfile(args.server_pkg, package)
    signature = subprocess.check_output(["pkgutil", "--check-signature", package], text=True)
    if not re.search(r"Developer ID Installer: .+ \(Q26G342EEL\)", signature):
        raise ValueError("Expected the Slug Developer ID Installer.")
    subprocess.run(["xcrun", "stapler", "validate", package], check=True)
    subprocess.run(["spctl", "--assess", "--type", "install", package], check=True)
    expanded = directory / "expanded"
    subprocess.run(["pkgutil", "--expand-full", package, expanded], check=True)
    verify_mac_server(expanded / "Payload")
    assets = archive_and_checksum(package)
    for arch, folder in (("amd64", args.linux_amd64), ("arm64", args.linux_arm64)):
        files = verify_linux_server(folder, arch, args.linux_signers)
        archive = directory / f"Slug-Server-linux-{arch}.tar.gz"
        BUNDLE["archive"](archive, files)
        assets.update(archive_and_checksum(archive))
    source = directory / "Slug-Server-source.tar.gz"
    BUNDLE["bundle"](RELEASE["root"], source)
    assets.update(archive_and_checksum(source))
    advisory = directory / "Slug-Server-version.json"
    advisory.write_text(json.dumps(RELEASE["greeting"]) + "\n")
    assets[advisory] = sha256(advisory)
    return assets


def prepare_assets(args, directory):
    source, tag = args.archive, args.tag
    if tag.startswith("-"):
        raise ValueError("A release tag cannot start with a hyphen.")
    if not re.search(r"[A-Za-z0-9_]", tag):
        raise ValueError("The release tag needs a name that can be used in a filename.")

    archive = directory / ARCHIVE_NAME
    shutil.copyfile(source, archive)
    info = verify_distribution(archive)
    assets = archive_and_checksum(archive)
    feed = SPARKLE["write_appcast"](archive, tag, info, SPARKLE["release_signer"](), args.prerelease)
    assets[feed] = sha256(feed)
    assets.update(prepare_server(args, directory))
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
    # A successful create can precede the draft appearing in the release list.
    # Only repeat the read, and only when the list actually omitted this tag.
    release = find_release(args.tag)
    for delay in (1, 2, 4):
        if release is not None:
            break
        print(f"GitHub accepted the draft for {args.tag} but it isn't listed yet. "
              f"Checking again in {delay}s.", file=sys.stderr, flush=True)
        time.sleep(delay)
        release = find_release(args.tag)
    if release is None:
        raise ValueError(f"GitHub accepted {args.tag} but the draft is still missing from the list. "
                         "Check Releases before resuming. No second draft was requested.")
    if not release["draft"]:
        raise ValueError(f"The new release for {args.tag} is already public.")
    return release


def missing_assets(release, expected):
    uploaded = {asset["name"]: asset for asset in release["assets"]}
    expected_names = {path.name for path in expected}
    extra_archives = [
        name for name in uploaded
        if name.lower().endswith((".zip", ".zip.sha256", ".tar.gz", ".tar.gz.sha256", ".pkg", ".pkg.sha256")) and name not in expected_names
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
            raise ValueError("GitHub did not return all expected release files.")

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
    parser.add_argument("--server-pkg", required=True, type=Path, help="Notarized and stapled Slug Server installer")
    parser.add_argument("--linux-amd64", required=True, type=Path, help="Signed Intel Linux host release directory")
    parser.add_argument("--linux-arm64", required=True, type=Path, help="Signed ARM Linux host release directory")
    parser.add_argument("--linux-signers", required=True, type=Path, help="Independently trusted OpenSSH allowed_signers")
    parser.add_argument("--notes-file", type=Path, help="Release notes")
    parser.add_argument("--prerelease", action="store_true", help="Mark a new release as a prerelease")
    parser.add_argument("--draft", action="store_true", help="Upload and verify the files in a draft")
    parser.add_argument("--target", help="Commit or branch to tag when the release tag does not already exist")
    parser.add_argument("--prepare-only", type=Path, metavar="DIRECTORY",
                        help="Write all artifacts and checksums locally without contacting GitHub")
    args = parser.parse_args()

    try:
        with tempfile.TemporaryDirectory(prefix="slug-release-") as directory:
            staging = Path(directory)
            expected = prepare_assets(args, staging)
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
    except (OSError, ValueError, KeyError, tarfile.TarError, zipfile.BadZipFile) as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    main()
