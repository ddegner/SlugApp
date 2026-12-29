"""Check both Slug products and a signed update with a disposable signer."""
import base64
import os
from pathlib import Path
import plistlib
import runpy
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET


ROOT = Path(__file__).resolve().parents[2]
PUBLISH = runpy.run_path(str(ROOT / "tools/publish-release.py"))
SPARKLE = PUBLISH["SPARKLE"]
NAMESPACE = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"


def check_products(store, github):
    for app in (store, github):
        PUBLISH["verify_versions"](app)
        subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)
        contents = app / "Contents"
        binary = contents / "MacOS/FrameReview"
        libraries = subprocess.check_output(["otool", "-L", binary])
        assert (b"@rpath/Sparkle.framework/" in libraries) == (app == github)
        assert (b"Check for Updates" in binary.read_bytes()) == (app == github)
    assert not any("sparkle" in path.name.lower() for path in store.rglob("*"))
    info = plistlib.loads((store / "Contents/Info.plist").read_bytes())
    assert not any(key.startswith("SU") for key in info)
    entitlements = subprocess.check_output(["codesign", "-d", "--entitlements", "-", "--xml", store])
    assert SPARKLE["LOOKUP"] not in plistlib.loads(entitlements)
    assert (github / "Contents/Resources/Sparkle-LICENSE.txt").is_file()
    return SPARKLE["verify_github_app"](github)


def check_feed(stage, github, info):
    key = stage / "key"
    key.write_bytes(base64.b64encode(os.urandom(32)))
    signer = [SPARKLE["BUILD"] / "bin/sign_update", "--ed-key-file", key]
    archive = stage / PUBLISH["ARCHIVE_NAME"]
    subprocess.run(["ditto", "-c", "-k", "--keepParent", github, archive], check=True)
    tag = "v" + info["CFBundleShortVersionString"]
    write = SPARKLE["write_appcast"]
    feed = write(archive, tag, info, signer)
    original = feed.read_bytes()
    assert write(archive, tag, info, signer).read_bytes() == original
    subprocess.run([*signer, "--verify", feed], check=True)
    channel = ET.parse(feed).find("channel")
    assert channel.findtext(NAMESPACE + "bundleIdentifier") == info["CFBundleIdentifier"]
    item = channel.find("item")
    assert item.findtext(NAMESPACE + "version") == info["CFBundleVersion"]
    assert item.findtext(NAMESPACE + "shortVersionString") == info["CFBundleShortVersionString"]
    assert item.findtext(NAMESPACE + "minimumSystemVersion") == info["LSMinimumSystemVersion"]
    assert item.find(NAMESPACE + "channel") is None
    enclosure = item.find("enclosure")
    assert enclosure.get("url") == f"https://github.com/ddegner/SlugApp/releases/download/{tag}/{archive.name}"
    assert int(enclosure.get("length")) == archive.stat().st_size
    signature = enclosure.attrib[NAMESPACE + "edSignature"]
    subprocess.run([*signer, "--verify", archive, signature], check=True)
    # Change the signed fields themselves. Sparkle ignores text after its XML signature.
    feed.write_bytes(original.replace(b"github.com", b"other.test"))
    assert subprocess.run([*signer, "--verify", feed], capture_output=True).returncode != 0
    write(archive, "v1.0-beta.1", info, signer, prerelease=True)
    assert ET.parse(feed).findtext(f"channel/item/{NAMESPACE}channel") == "beta"
    with archive.open("ab") as stream:
        stream.write(b"changed")
    assert subprocess.run([*signer, "--verify", archive, signature], capture_output=True).returncode != 0


def check_driver(stage, info):
    # Run the callbacks synchronously in a private host. Never launch or update an installed app.
    framework = SPARKLE["BUILD"] / "Sparkle.xcframework/macos-arm64_x86_64"
    bundle = stage / "Test.app/Contents"
    binary = bundle / "MacOS/GitHubUpdateTests"
    binary.parent.mkdir(parents=True)
    info = dict(info, CFBundleIdentifier="org.example.slug." + stage.name, CFBundleExecutable=binary.name)
    (bundle / "Info.plist").write_bytes(plistlib.dumps(info))
    subprocess.run(["swiftc", "-parse-as-library", "-swift-version", "6", "-module-cache-path", stage / "modules",
                    "-F", framework, "-Xlinker", "-rpath", "-Xlinker", framework,
                    ROOT / "Sources/SlugGitHub/GitHubUpdates.swift", ROOT / "tools/qualification/GitHubUpdateTests.swift",
                    "-o", binary], check=True)
    subprocess.run([binary], check=True, env=dict(os.environ, HOME=str(stage), CFFIXED_USER_HOME=str(stage)))


if __name__ == "__main__":
    store, github = map(Path, sys.argv[1:])
    with tempfile.TemporaryDirectory(prefix="Slug-Updates-") as directory:
        stage = Path(directory)
        info = check_products(store, github)
        check_feed(stage, github, info)
        check_driver(stage, info)
    print("Verified the App Store and GitHub apps, signed feed and update archive.")
