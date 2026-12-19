"""Validate Frame Review plugin declarations locally without executing them."""
import argparse
import json
import os
from pathlib import Path
import re
from urllib.parse import urlsplit

HERE = Path(__file__).resolve().parent
catalog = HERE / "ExportFields.json"
if not catalog.exists():
    catalog = HERE.parents[1] / "Sources/FrameReviewCore/Resources/ExportFields.json"
FIELDS = json.loads(catalog.read_text())
BATCH, PHOTO = FIELDS["context"], FIELDS["photo"]
FILES = "primaryOriginal jpegOnly rawOnly allImageOriginals".split()
KINDS = "raw raster xmp adjustment audio".split()
TYPES = dict(jpeg="raster", otherRaster="raster", raw="raw", xmp="xmp", adjustment="adjustment", audio="audio")
VARIABLES = "folder parentfolder client jobid capturedate datesort city state country creator event date".split()
KEY = r"^[A-Za-z0-9_.-]{1,128}$"


def check(ok, message):
    if not ok:
        raise ValueError(message)


def valid_text(value, *, blank=False, limit=4096):
    return isinstance(value, str) and "\0" not in value and len(value.encode()) <= limit and (blank or bool(value.strip()))


def validate(directory):
    declaration = directory / "extension.json"
    check(not directory.is_symlink() and not declaration.is_symlink() and declaration.is_file(), "Expected a regular extension.json")
    doc = json.loads(declaration.read_text())
    version = doc.get("protocolVersion")
    check(type(version) is int and version in (1, 2), "Unsupported protocol")
    check(re.fullmatch(KEY, doc["identifier"]) and valid_text(doc["displayName"]), "Invalid identifier or name")
    script = directory / "export"
    kind = doc.get("type", "executable")
    if kind == "nativeAction":
        check(version == 2 and not os.path.lexists(script), "Native packages need protocol 2 and no export script")
        action = doc["action"]
        check(action in ("captureOneCatalog", "openInApplication", "openWebsite"), "Unknown native action")
        presets = doc["presets"]
        check(isinstance(presets, list) and all(valid_text(item["name"], limit=256) for item in presets), "Invalid preset name")
        names = [preset["name"].strip().casefold() for preset in presets]
        check(1 <= len(names) <= 32 and all(names) and len(names) == len(set(names)), "Invalid or duplicate preset")
        for preset in presets:
            if action == "openWebsite":
                check(set(preset) == {"name", "url"}, "Website presets need a name and an upload URL")
                url = preset["url"]
                check(valid_text(url) and not re.search(r"\s|%(?![0-9a-fA-F]{2})", url), "Enter a valid HTTPS upload URL")
                parts = urlsplit(url)
                check(parts.scheme == "https" and parts.hostname and parts.username is None and parts.password is None,
                      "Enter a valid HTTPS upload URL")
                continue
            check(preset["files"] in FILES and preset.get("mixedValues", "ask") in ("ask", "separate"), "Invalid file or grouping setting")
            check(isinstance(preset.get("client", ""), str), "Invalid client")
            if action == "captureOneCatalog":
                check("mode" not in preset, "Catalogs cannot move originals")
                check(preset["location"] == "currentFolder" and preset["behavior"] in ("ask", "addOrCreate"), "Invalid catalog settings")
                name = preset["catalogName"].strip()
                if name.lower().endswith(".cocatalog"):
                    name = name[:-len(".cocatalog")].strip()
                for variable in VARIABLES:
                    name = name.replace("{" + variable + "}", "x")
                check(name and len((name + ".cocatalog").encode()) <= 255 and not name.startswith(".") and not re.search(r"[{}:/\x00-\x1f]", name), "Invalid catalog pattern")
            else:
                check(set(preset) <= {"name", "files", "mode", "mixedValues", "client"}, "Invalid application preset")
                check(preset.get("mode", "openInPlace") in ("openInPlace", "moveAndOpen"), "Invalid application mode")
    else:
        check(kind == "executable" and script.is_file() and os.access(script, os.X_OK) and not script.is_symlink(), "Expected an executable export file")
        check(valid_text(doc["destinationLabel"]) and doc.get("destinationKind", "text") in ("text", "folder"), "Invalid destination")
        check(isinstance(doc.get("supportsRetry", False), bool), "Invalid supportsRetry")
        check(isinstance(doc.get("providesShareURL", False), bool) and
              (version == 2 or not doc.get("providesShareURL")), "Required links need protocol 2")
        check(isinstance(doc["options"], list), "Expected a list of options")
        for key, allowed in [("requestedFields", BATCH + PHOTO if version == 2 else []), ("acceptedFileKinds", KINDS)]:
            values = doc.get(key, [])
            check(isinstance(values, list) and len(values) == len(set(values)) and set(values).issubset(allowed), "Check " + key)
        check(doc["acceptedFileKinds"], "Missing file kinds")
        if "directDestination" in doc:
            root = doc["directDestination"]
            check(version == 2 and doc.get("destinationKind", "text") == "text" and valid_text(root) and
                  root.startswith("/") and not set("{}").intersection(root) and
                  not set(root.split("/")).intersection(["..", "."]), "Invalid direct destination")
        available = [t for t, k in TYPES.items() if k in doc["acceptedFileKinds"]]
        for key in ("fileTypes", "defaultFileTypes"):
            if key in doc:
                values = doc[key]
                check(version == 2 and isinstance(values, list) and values and len(set(values)) == len(values)
                      and set(values).issubset(available), "Invalid " + key)
                if key == "fileTypes":
                    check({TYPES[t] for t in values} == set(doc["acceptedFileKinds"]), "Mismatched file types")
                    available = values
        seen = set()
        has_folder = has_share = False
        for field in doc["options"]:
            name = field["key"]
            check(len(seen) < 64 and re.fullmatch(KEY, name) and valid_text(field["label"]) and name not in seen, "Invalid option key or label")
            seen.add(name)
            check(field["kind"] in ("text", "boolean", "choice", "subfolder"), "Invalid option kind")
            if field["kind"] == "subfolder":
                check(version == 2 and not has_folder and not field.get("required") and
                      doc.get("destinationKind", "text") == "text" and "directDestination" not in doc, "Invalid subfolder option")
                has_folder = True
            if "noShareValue" in field:
                check(doc.get("providesShareURL") and not has_share and field["kind"] == "choice" and
                      field.get("required") and field["noShareValue"] in field["choices"], "Invalid sharing choice")
                has_share = True
            for flag in ("required", "allowsVariables"):
                check(isinstance(field.get(flag, False), bool), "Expected a boolean for " + flag)
            if field.get("allowsVariables"):
                check(version == 2 and field["kind"] == "text", "Only protocol 2 text options support variables")
            choices = field.get("choices", [])
            check(isinstance(choices, list) and (not choices or field["kind"] == "choice"), "Unexpected choices")
            if field["kind"] == "choice":
                check(1 <= len(choices) <= 128 and len(set(choices)) == len(choices) and all(valid_text(s) for s in choices), "Invalid choices")
                check(field.get("defaultValue", choices[0]) in choices, "Invalid choice default")
            if "defaultValue" in field:
                value = field["defaultValue"]
                if field["kind"] == "boolean":
                    check(isinstance(value, bool), "Invalid boolean default")
                else:
                    check(valid_text(value, blank=not field.get("required")), "Invalid text default")
    return doc["identifier"]


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directories", nargs="+", type=Path)
    args = parser.parse_args()
    for item in args.directories:
        try:
            print(validate(item), "OK")
        except (TypeError, KeyError, ValueError, AttributeError, OSError) as error:
            parser.error(f"{item}: {error}")
