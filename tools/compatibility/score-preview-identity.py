#!/usr/bin/env python3
"""Check synthetic Preview identity on the left three columns of the 8×6 probe.

Run on signed native benchmark receipts. The original score remains the source
for whole-region appearance. This check distinguishes a presented fixture
from appearance variations outside the stable identity patch.
"""

import argparse
import importlib.util
import json
from pathlib import Path


def load_scorer(path):
    spec = importlib.util.spec_from_file_location("native_preview_score", path)
    scorer = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(scorer)
    return scorer


def select_identity_pixels(vector):
    if len(vector) != 8 * 6 * 3:
        raise ValueError("Expected 144 RGB channels from the 8×6 probe")
    return [channel for row in range(6) for channel in vector[row * 24:row * 24 + 9]]


def score(scorer, recording, reference_path, archived_reference=None):
    pixel_path = recording / "pixels.jsonl"
    raw, config, frames, times = scorer.pixel_score.load(pixel_path)
    reference = json.loads(reference_path.read_text())
    reference_capture = archived_reference or Path(reference["capture"])
    reference_config = scorer.pixel_score.one(scorer.pixel_score.read_rows(reference_capture), "configuration")
    geometry_fields = ("bundle", "displayID", "captureMode", "sourceRectPoints", "windowRectPoints")
    if any(reference_config.get(field) != config.get(field) for field in geometry_fields):
        raise ValueError("The independent calibration must match the measured geometry")
    if reference_capture.resolve() == pixel_path.resolve():
        raise ValueError("Preview identity requires a separate calibration run")
    reference_executable = (reference_capture.parent / "app-executable.sha256").read_text().split()[0]
    measured_executable = (recording / "app-executable.sha256").read_text().split()[0]
    if reference_executable != measured_executable:
        raise ValueError("Calibration and measurement must use the same signed executable")
    if (config["columns"], config["rows"], len(reference["vectors"])) != (8, 6, 41):
        raise ValueError("Expected 41 independent synthetic JPEG identities at 8×6 probe geometry")
    inputs, keys, ordered = scorer.tagged_inputs(raw, recording / "keys.jsonl", config["pid"], config["bundle"])

    frames = [{**frame, "rgb": select_identity_pixels(frame["rgb"])} for frame in frames]
    reference["vectors"] = [select_identity_pixels(vector) for vector in reference["vectors"]]
    result = scorer.make_score(config, frames, times, reference, inputs, keys, ordered, 3, None)
    result["identityProbe"] = {"columns": [0, 1, 2], "rows": list(range(6)), "rgbTolerance": 3}
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("native_scorer", type=Path, help="Existing score-native.py")
    parser.add_argument("recording", type=Path, help="Recorded Preview trial directory")
    parser.add_argument("reference", type=Path, help="Independent settled Preview vectors.json")
    parser.add_argument("--reference-capture", type=Path, help="Relocated calibration pixels.jsonl")
    args = parser.parse_args()
    scorer = load_scorer(args.native_scorer)
    print(json.dumps(score(scorer, args.recording, args.reference, args.reference_capture), indent=2))
