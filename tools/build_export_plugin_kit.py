"""Build a distributable Frame Review kit from the same assets the Mac app uses."""
import argparse
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[1]
EXAMPLES = ROOT / "Examples/ExportExtensions"
RESOURCES = ROOT / "Sources/FrameReviewCore/Resources"
sys.path.insert(0, str(EXAMPLES))
from validate import BATCH, FILES, KEY, KINDS, PHOTO, TYPES, validate

SCHEMA = "https://json-schema.org/draft/2020-12/schema"
TEXT = {"type": "string", "minLength": 1}
VERSION = {"enum": [1, 2]}
ID = {"type": "string", "pattern": KEY}
UUID = {"type": "string", "format": "uuid"}
HTTPS_LINK = {"type": "string", "format": "uri", "pattern": "^https://"}


def array(items, **extra):
    return {"type": "array", "items": items, **extra}


def obj(properties, required="", **extra):
    return {"type": "object", "properties": properties, "required": required.split(), **extra}


def schemas():
    common = dict(protocolVersion=VERSION, identifier=ID, displayName=TEXT)
    preset = dict(name=TEXT, files={"enum": FILES}, mixedValues={"enum": ["ask", "separate"]}, client={"type": "string"})
    application = obj(dict(preset, mode={"enum": ["openInPlace", "moveAndOpen"]}),
                      "name files", additionalProperties=False)
    catalog = obj(dict(preset, location={"const": "currentFolder"}, catalogName=TEXT,
                       behavior={"enum": ["addOrCreate", "ask"]}),
                  "name files location catalogName behavior", additionalProperties=False)
    website = obj(dict(name=TEXT, url=HTTPS_LINK), "name url", additionalProperties=False)
    options = obj(dict(key=ID, label=TEXT, kind={"enum": ["text", "boolean", "choice", "subfolder"]},
                       choices=array(TEXT, minItems=1, maxItems=128, uniqueItems=True),
                       noShareValue=TEXT, required={"type": "boolean"}, allowsVariables={"type": "boolean"},
                       defaultValue={"type": ["string", "boolean"]}), "key label kind")
    script = obj(dict(common, type={"const": "executable"}, destinationLabel=TEXT,
                      destinationKind={"enum": ["text", "folder"]},
                      requestedFields=array({"enum": BATCH + PHOTO}, uniqueItems=True),
                      acceptedFileKinds=array({"enum": KINDS}, minItems=1, uniqueItems=True),
                      fileTypes=array({"enum": list(TYPES)}, minItems=1, uniqueItems=True),
                      defaultFileTypes=array({"enum": list(TYPES)}, minItems=1, uniqueItems=True),
                      directDestination=TEXT, options=array(options, maxItems=64), supportsRetry={"type": "boolean"},
                      providesShareURL={"type": "boolean"}),
                 "protocolVersion identifier displayName destinationLabel acceptedFileKinds options")
    native = [obj(dict(common, protocolVersion={"const": 2}, type={"const": "nativeAction"},
                       action={"const": action}, presets=array(entry, minItems=1, maxItems=32)),
                  "protocolVersion identifier displayName type action presets", additionalProperties=False)
              for action, entry in [("openInApplication", application),
                                    ("captureOneCatalog", catalog),
                                    ("openWebsite", website)]]
    identity = dict(protocolVersion=VERSION, jobID=UUID, extensionIdentifier=ID)
    file = obj(dict(path=TEXT, kind={"enum": KINDS}, byteCount={"type": "integer", "minimum": 0}), "path kind byteCount")
    capture = obj(dict(id=UUID, files=array(file, minItems=1, maxItems=16),
                       metadata=obj({key: array({"type": "string"}) for key in PHOTO}, additionalProperties=False)), "id files")
    manifest = obj(dict(identity, batchID=UUID, destination=TEXT, options={"type": "object",
                   "additionalProperties": {"type": ["string", "boolean"]}},
                   context=obj({key: TEXT for key in BATCH}, additionalProperties=False),
                   captures=array(capture, minItems=1, maxItems=50000)),
                   "protocolVersion jobID extensionIdentifier destination options captures")
    outcome = obj(dict(id=UUID, status={"enum": ["accepted", "failed", "pending"]},
                       outputIdentifier={"type": "string"}, message={"type": "string"}), "id status")
    receipt = obj(dict(identity, captures=array(outcome), shareURL=HTTPS_LINK,
                       shareURLs=array(HTTPS_LINK, minItems=1, uniqueItems=True), galleryURL=HTTPS_LINK, catalogPath=TEXT, outputIssue=TEXT,
                       values={"type": "object", "maxProperties": 64, "propertyNames": ID,
                               "additionalProperties": {"type": "string"}}),
                  "protocolVersion jobID extensionIdentifier captures")
    return {"extension": {"oneOf": [script] + native}, "manifest": manifest, "result": receipt}


def dump(path, data):
    path.parent.mkdir(exist_ok=True, parents=True)
    path.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")


def pack(folder, destination):
    with zipfile.ZipFile(destination, "w", compression=zipfile.ZIP_DEFLATED) as archive:
        for file in sorted(folder.rglob("*")):
            if file.is_file():
                archive.write(file, file.relative_to(folder.parent))


def build(output):
    output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as temporary:
        kit = Path(temporary) / "Export Plugin Kit"
        kit.mkdir()
        native_packages = ("OpenInApplication", "CaptureOne", "OpenWebsite")
        for name in native_packages:
            shutil.copytree(RESOURCES / "ExportPlugins" / name, kit / name)
        for name in ("LocalFolder", "Transmit", "WPMediaUploader", "Nextcloud", "SFTP"):
            shutil.copytree(EXAMPLES / name, kit / name,
                            ignore=shutil.ignore_patterns("Build", "__pycache__", "*.pyc", ".DS_Store", "profile.json"))
        subprocess.run([EXAMPLES / "Nextcloud/build.sh", kit / "Nextcloud"], check=True)
        subprocess.run([EXAMPLES / "SFTP/build.sh", kit / "SFTP"], check=True)
        guide = (RESOURCES / "ExportPluginGuide.md").read_text()
        (kit / "Plugin Guide.md").write_text(guide)
        (kit / "AGENTS.md").write_text(
            "Read Plugin Guide.md first. Work in a new package directory with a unique identifier. "
            "Use native actions when possible. Keep secrets out of the kit. Test with disposable files. "
            "Validate the package and obtain authorization before any real delivery.\n")
        shutil.copy2(EXAMPLES / "validate.py", kit / "validate.py")
        shutil.copy2(RESOURCES / "ExportFields.json", kit / "ExportFields.json")
        _, script, job, result = [json.loads(s) for s in re.findall(r"\x60{3}json\n(.*?)\n\x60{3}", guide, re.S)]
        dump(kit / "ExampleUploader/extension.json", script)
        program = kit / "ExampleUploader/export"
        program.write_text(re.search(r"\x60{3}python\n(.*?)\n\x60{3}", guide, re.S).group(1) + "\n")
        program.chmod(0o755)
        sample = kit / "Sample Jobs/Dry Run"
        dump(sample / "manifest.json", job)
        file = sample / job["captures"][0]["files"][0]["path"]
        file.parent.mkdir(parents=True)
        file.write_bytes(b"test")
        dump(kit / "Sample Jobs/Example success.json", result)
        for name, schema in schemas().items():
            dump(kit / f"Schemas/{name}.schema.json", {"$schema": SCHEMA, **schema})
        tests = kit / "Tests"
        tests.mkdir()
        for test in ("test_kit.py", "test_transmit.py", "test_nextcloud.py"):
            shutil.copy2(EXAMPLES / test, tests / test)
        shutil.copy2(EXAMPLES / "README.md", kit / "Start Here.md")
        for name in (*native_packages, "ExampleUploader", "LocalFolder", "WPMediaUploader", "Transmit", "Nextcloud", "SFTP"):
            validate(kit / name)
        for name in (*native_packages, "WPMediaUploader", "Transmit", "Nextcloud", "SFTP"):
            pack(kit / name, output / (name + ".zip"))
        pack(kit, output / "Export-Plugin-Kit.zip")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    build(parser.parse_args().directory)
