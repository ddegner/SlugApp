"""Prepare the GitHub target's private build inputs and sign its update feed."""
import hashlib
from pathlib import Path
import plistlib
import subprocess
import tempfile
from urllib.parse import quote
import xml.etree.ElementTree as ET


ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / "Build" / "Sparkle"
# From https://github.com/sparkle-project/Sparkle/blob/2.11.1/Package.swift
VERSION = "2.11.1"
CHECKSUM = "a2117a9371eae8058cee212525e16c0613b553ab068e66e70642e3b0a3ef9628"
ACCOUNT = "com.degner.framereview.github"
REPOSITORY = "ddegner/SlugApp"
RELEASES = f"https://github.com/{REPOSITORY}/releases"
FEED = "appcast.xml"
SETTINGS = {
    "SUFeedURL": f"{RELEASES}/latest/download/{FEED}",
    "SUPublicEDKey": "0OKRDe0r69xPXrS/PkLoC/2W5EVoZiYIyDM+aqKD+PA=",
    "SUEnableInstallerLauncherService": True,
    "SUEnableAutomaticChecks": True,
    "SUScheduledCheckInterval": 86400,
    "SUAutomaticallyUpdate": True,
    "SUVerifyUpdateBeforeExtraction": True,
    "SURequireSignedFeed": True,
    "SURequireFeedBundleIdentifier": True,
    "SUSignedFeedFailureExpirationInterval": 0,
    "SUAllowsPackageUpdates": False,
}
LOOKUP = "com.apple.security.temporary-exception.mach-lookup.global-name"


def installer_services(identifier):
    return [f"{identifier}-spks", f"{identifier}-spki"]


def prepare():
    BUILD.mkdir(parents=True, exist_ok=True)
    archive = BUILD / f"Sparkle-{VERSION}.zip"
    if not archive.exists():
        url = f"https://github.com/sparkle-project/Sparkle/releases/download/{VERSION}/Sparkle-for-Swift-Package-Manager.zip"
        with tempfile.TemporaryDirectory(dir=BUILD) as directory:
            download = Path(directory) / archive.name
            subprocess.run(["/usr/bin/curl", "--fail", "--location", "--proto", "=https", "--retry", "2",
                            "--output", download, url], check=True)
            download.replace(archive)
    if hashlib.sha256(archive.read_bytes()).hexdigest() != CHECKSUM:
        raise ValueError(f"Invalid Sparkle {VERSION} checksum. Discard {archive} and try again.")

    subprocess.run(["/usr/bin/ditto", "-x", "-k", archive, BUILD], check=True)
    (BUILD / "LICENSE").replace(BUILD / "Sparkle-LICENSE.txt")
    # Derive both files from the common inputs. The Store target always uses the originals.
    for name, additions in [
        ("FrameReview-Info.plist", SETTINGS),
        ("FrameReview.entitlements", {LOOKUP: installer_services("$(PRODUCT_BUNDLE_IDENTIFIER)")}),
    ]:
        base = plistlib.loads((ROOT / "Config" / name).read_bytes())
        (BUILD / name).write_bytes(plistlib.dumps({**base, **additions}))


def verify_github_app(app):
    contents = app / "Contents"
    info = plistlib.loads((contents / "Info.plist").read_bytes())
    if any(info.get(key) != value for key, value in SETTINGS.items()):
        raise ValueError("Expected a SlugGitHub build with the configured update feed and signing key.")
    framework = contents / "Frameworks/Sparkle.framework"
    version = plistlib.loads((framework / "Resources/Info.plist").read_bytes())
    if version["CFBundleShortVersionString"] != VERSION or not (framework / "XPCServices/Installer.xpc").is_dir():
        raise ValueError(f"Expected Sparkle {VERSION} and its installer.")
    entitlements = plistlib.loads(subprocess.check_output(["/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", app]))
    if entitlements.get(LOOKUP) != installer_services(info["CFBundleIdentifier"]):
        raise ValueError("The GitHub build lacks the sandbox permissions for installing updates.")
    return info


def release_signer():
    tools = BUILD / "bin"
    public = subprocess.check_output([tools / "generate_keys", "--account", ACCOUNT, "-p"], text=True).strip()
    if public != SETTINGS["SUPublicEDKey"]:
        raise ValueError("The Slug update key in Keychain does not match the GitHub app.")
    return [tools / "sign_update", "--account", ACCOUNT]


def write_appcast(archive, tag, info, signer, prerelease=False):
    # Keep the feed reproducible for resumed uploads. Never use /latest for the signed
    # enclosure, since another release can go live between the check and the download.
    signature = subprocess.check_output([*signer, "-p", archive], text=True).strip()
    rss = ET.Element("rss", {"version": "2.0", "xmlns:sparkle": "http://www.andymatuschak.org/xml-namespaces/sparkle"})
    channel = ET.SubElement(rss, "channel")
    ET.SubElement(channel, "title").text = info["CFBundleDisplayName"]
    ET.SubElement(channel, "sparkle:bundleIdentifier").text = info["CFBundleIdentifier"]
    item = ET.SubElement(channel, "item")
    ET.SubElement(item, "title").text = f"Version {info['CFBundleShortVersionString']}"
    ET.SubElement(item, "sparkle:version").text = info["CFBundleVersion"]
    ET.SubElement(item, "sparkle:shortVersionString").text = info["CFBundleShortVersionString"]
    ET.SubElement(item, "sparkle:minimumSystemVersion").text = info["LSMinimumSystemVersion"]
    if prerelease:
        ET.SubElement(item, "sparkle:channel").text = "beta"
    ET.SubElement(item, "enclosure", {
        "url": f"{RELEASES}/download/{quote(tag, safe='')}/{archive.name}",
        "length": str(archive.stat().st_size),
        "type": "application/octet-stream",
        "sparkle:edSignature": signature,
    })
    feed = archive.with_name(FEED)
    ET.indent(rss)
    ET.ElementTree(rss).write(feed, encoding="utf-8", xml_declaration=True)
    subprocess.run([*signer, feed], check=True)
    return feed


if __name__ == "__main__":
    prepare()
