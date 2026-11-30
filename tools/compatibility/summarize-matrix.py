#!/usr/bin/env python3
"""Render baseline and candidate fixture receipts as a compatibility matrix."""

import argparse
import json
from pathlib import Path


def load_receipts(path):
    return {row["fixture"]: row for row in map(json.loads, path.read_text().splitlines())}


def check_discovery(row):
    if row.get("discovery") == "absent":
        return "Absent"
    return "Pass" if row.get("ingestDiscovery") else "Review only"


def check_decode(value):
    if value is None:
        return "N/A"
    if value.startswith(("raster ", "renderedRAW ", "embeddedRAW ")):
        return value.split(" ", 1)[1]
    return "Unavailable"


def check_embedding(row):
    if row.get("embedding") is True:
        return "Embedded"
    if row.get("saveError"):
        return "Save failed"
    if row.get("sha256After") != row.get("sha256Before"):
        return "Changed without verified readback"
    if row.get("embedding") == "sidecar only":
        return "XMP-only policy" if row.get("savePolicy") == "sidecar" else "Sidecar only"
    refusal = row.get("embeddingRefusal", "")
    if "awaiting release qualification" in refusal:
        return "Gate closed"
    if refusal:
        return "Refused safely" if row.get("sidecar") else "Refused"
    return "Skipped"


def check_ingest(row):
    if row.get("verifiedIngest"):
        return f"{len(row['verifiedIngest'])} verified"
    if row.get("ingestError"):
        return "Failed"
    return "Discovery only" if row.get("ingestDiscovery") else "Skipped"


def check_candidate(row):
    if row is None:
        return ["Pending"] * 8
    return [
        check_discovery(row),
        *[check_decode(row.get(key)) for key in ("thumbnail", "fit", "detail")],
        "Read" if "metadata" in row else "Unreadable" if "metadataError" in row else "Skipped",
        "Saved" if row.get("sidecar") else "Input kept" if row.get("fixtureSidecar") else "Skipped",
        check_embedding(row),
        check_ingest(row),
    ]


def describe(entry):
    camera = entry.get("camera", "")
    mode = entry.get("mode", "")
    if mode and mode.casefold() not in camera.casefold():
        return f"{camera}, {mode}" if camera else mode
    return camera or entry.get("layout", "")


def render_group(fixtures, baseline, candidate, qualified):
    headings = ["Fixture", "Layout or camera mode", "Baseline discovery", "Baseline embed", "Discovery",
                "Thumbnail", "Fit", "RAW Detail", "Metadata", "Sidecar", "Default embed", "Ingest"]
    if qualified is not None:
        headings.append("JPEG qualification embed")
    print("| " + " | ".join(headings) + " |")
    print("| " + " | ".join(["---"] * len(headings)) + " |")
    for name, entry in fixtures:
        before, after = baseline.get(name), candidate.get(name)
        source = entry["source"]
        label = f"[{name}]({source})" if source.startswith("https://") else name
        values = [label, describe(entry)]
        values.extend([check_discovery(before), check_embedding(before)] if before else ["Pending"] * 2)
        values.extend(check_candidate(after))
        if qualified is not None:
            result = qualified.get(name)
            values.append(check_embedding(result) if result else "Pending")
        print("| " + " | ".join(values) + " |")
    print()


def render(manifest, baseline, candidate, qualified):
    fixtures = [(name, entry) for name, entry in sorted(manifest.items()) if Path(name).suffix != ".xmp"]
    jpeg = [(name, entry) for name, entry in fixtures if entry["checks"]["discovery"] == "raster"]
    raw = sorted(
        ((name, entry) for name, entry in fixtures if entry["checks"]["discovery"] == "raw"),
        key=lambda fixture: (Path(fixture[0]).suffix.casefold(), fixture[1]["camera"].casefold(), fixture[0]),
    )
    print("# JPEG and RAW fixture results\n")
    print(f"{len(fixtures)} fixtures cover {len(jpeg)} JPEG or MPO cases and {len(raw)} RAW files. Discovery checks "
          "both review and recursive Ingest scanning. Dimensions indicate a successful decode. A metadata read can "
          "return an empty packet. The default embedding profile has existing writers enabled and opts in to RAW "
          "embedding. Rows marked XMP-only policy used the sidecar-only save setting to verify reading and sidecar "
          "saves on those layouts. Verified Ingest counts include both the image and the XMP sidecar.\n")
    if qualified is not None:
        print("The JPEG qualification column reports the same edit with the three JPEG test flags enabled. The Pixel "
              "row shows the multi-field edit. See the qualification report for the separate rating-only write. "
              "[Qualification report](jpeg-raw-compatibility.md#signed-jpeg-qualification-candidate)\n")
    print("## JPEG and MPO\n")
    render_group(jpeg, baseline, candidate, qualified)
    print("## RAW\n")
    print("The Swift candidate writers for standard Canon CR2, OM System ORF, and Pentax PEF passed independent "
          "readback. Those rows use sidecars under the default profile while manufacturer reopen checks are pending.\n")
    render_group(raw, baseline, candidate, None)
    print("[Fixture sources, licenses, SHA-256 hashes, and expected results](../tools/compatibility/fixture-sources.json)\n")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("manifest", type=Path)
    parser.add_argument("baseline", type=Path)
    parser.add_argument("candidate", type=Path)
    parser.add_argument("--jpeg-qualified", type=Path)
    args = parser.parse_args()
    qualified = load_receipts(args.jpeg_qualified) if args.jpeg_qualified else None
    render(json.loads(args.manifest.read_text()), load_receipts(args.baseline), load_receipts(args.candidate), qualified)
