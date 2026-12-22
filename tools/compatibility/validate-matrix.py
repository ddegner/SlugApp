#!/usr/bin/env python3
"""Verify a complete signed fixture matrix receipt against the source manifest."""

import argparse
from collections import Counter
import json
from math import isclose
from pathlib import Path
import re


def read_rows(path):
    rows = {}
    for line in path.read_text().splitlines():
        row = json.loads(line)
        name = row["fixture"]
        if name in rows:
            raise ValueError(f"Duplicate receipt for {name}")
        rows[name] = row
    return rows


def verify_fixture(name, fixture, row, jpeg_qualified, companion):
    expected = fixture["checks"]
    expected_embedding = expected["embedding"]
    if jpeg_qualified:
        expected_embedding = expected.get("jpegQualifiedEmbedding", expected_embedding)
    failed = []

    def require(ok, stage):
        if not ok:
            failed.append(stage)

    def is_digest(value):
        return isinstance(value, str) and re.fullmatch(r"[0-9a-f]{64}", value) is not None

    require(row.get("sha256Before") == fixture["sha256"], "source SHA-256")
    require(is_digest(row.get("sha256After")), "image SHA-256 after edits")
    require(row.get("discovery") == expected["discovery"], "review discovery")
    require(row.get("ingestDiscovery") == expected["ingestDiscovery"], "recursive discovery")
    require("saveError" not in row, "save completed")
    require(row.get("savePolicy") == expected.get("savePolicy"), "tested save policy")
    if "rawEmbeddingFormat" in expected:
        require(row.get("rawEmbeddingFormat") == expected["rawEmbeddingFormat"], "RAW format policy")

    for step, key in (("thumbnail", "thumbnail"), ("fit", "fit"), ("rawDetail", "detail")):
        if expected[step] == "not applicable":
            require(key not in row, step)
        else:
            rendition = row.get(key, "")
            rendered = rendition.startswith(("raster ", "renderedRAW ", "embeddedRAW "))
            require(key in row and rendered == (expected[step] == "rendered"), step)
            if dimensions := expected.get("renderedDimensions", {}).get(step):
                require(rendered and rendition.split(" ", 1)[1] == dimensions, f"{step} dimensions")

    if expected["metadata"] == "readable":
        require(isinstance(row.get("metadata"), dict) and "metadataError" not in row, "metadata read")
    metadata = row.get("metadata", {})
    for field, value in expected.get("embeddedFields", {}).items():
        require(isinstance(metadata, dict) and field in metadata and metadata[field] == value,
                f"embedded {field}")
    if "captureDate" in expected:
        require(row.get("captureDate") == expected["captureDate"], "capture timestamp and offset")
    if expected["sidecar"] == "provided sidecar preserved":
        require(row.get("fixtureSidecar") is True, "provided sidecar preserved")
    else:
        require(row.get("sidecar") is True, "sidecar readback")

    if expected_embedding == "published":
        require(row.get("embedding") is True and "embeddingRefusal" not in row, "publish and readback")
        require(row.get("sha256After") != row.get("sha256Before"), "published image changed")
    else:
        require(row.get("sha256After") == row.get("sha256Before"), "original unchanged")
        require(row.get("embedding") is not True, "no image publication")
        if "embeddingRefusal" in row:
            require(row.get("refusedBeforePublication") is True, "refusal before publication")
        if expected_embedding == "refused":
            require(bool(row.get("embeddingRefusal")), "expected refusal")
        elif expected_embedding == "sidecar-only":
            require(row.get("embedding") == "sidecar only", "no embedding target")
        elif expected_embedding == "qualification-only":
            require(row.get("embedding") == "sidecar only" or bool(row.get("embeddingRefusal")), "sidecar route")
        else:
            raise ValueError(f"Unknown embedding expectation for {name}: {expected_embedding}")

    reason = expected.get("embeddingRefusalCode")
    if jpeg_qualified:
        reason = expected.get("jpegQualifiedRefusalCode", reason)
    if reason:
        require(row.get("embeddingRefusalCode") == reason, "specific refusal reason")

    ingest = row.get("verifiedIngest", {})
    if expected.get("verifiedIngest"):
        sidecar = str(Path(name).with_suffix(".xmp"))
        expected_members = {name, sidecar}
        require(set(ingest) == expected_members and "ingestError" not in row, "ingest members")
        require(ingest.get(name) == row.get("sha256After"), "ingested image SHA-256")
        require(is_digest(row.get("sha256Sidecar")) and ingest.get(sidecar) == row["sha256Sidecar"],
                "ingested sidecar SHA-256")
        if companion is not None:
            require(ingest.get(sidecar) == companion["sha256"], "provided sidecar SHA-256")
        require(all(is_digest(digest) for digest in ingest.values()), "destination SHA-256")

    camera = row.get("camera", {})
    for field, value in fixture.get("cameraFacts", {}).items():
        if field != "source":
            actual = camera.get(field)
            require(isinstance(actual, (float, int)) and not isinstance(actual, bool)
                    and isclose(actual, value, rel_tol=0.005, abs_tol=0.0001), f"camera {field}")

    return expected_embedding, len(ingest), failed


def validate(manifest, candidate, jpeg_qualified):
    fixtures = {name: fixture for name, fixture in manifest.items() if "checks" in fixture}
    missing = sorted(fixtures.keys() - candidate.keys())
    extra = sorted(candidate.keys() - fixtures.keys())
    failures = {}
    outcomes = Counter()
    verified_files = 0
    for name in sorted(fixtures.keys() & candidate.keys()):
        companion = manifest.get(str(Path(name).with_suffix(".xmp")))
        outcome, files, failed = verify_fixture(name, fixtures[name], candidate[name], jpeg_qualified, companion)
        if failed:
            failures[name] = failed
        else:
            outcomes[outcome] += 1
            verified_files += files
    return {
        "profile": "jpeg-qualified" if jpeg_qualified else "default",
        "images": len(candidate),
        "matchesAllExpectedStages": not (missing or extra or failures),
        "verifiedIngestFiles": verified_files,
        "expectedEmbeddingOutcomes": dict(outcomes),
        "missingFixtures": missing,
        "unexpectedFixtures": extra,
        "failedChecks": failures,
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("manifest", type=Path)
    parser.add_argument("candidate", type=Path)
    parser.add_argument("--jpeg-qualified", action="store_true")
    args = parser.parse_args()
    result = validate(json.loads(args.manifest.read_text()), read_rows(args.candidate), args.jpeg_qualified)
    print(json.dumps(result, indent=2))
    raise SystemExit(not result["matchesAllExpectedStages"])
