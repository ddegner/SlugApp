#!/usr/bin/env python3
"""Score native event-to-visible-pixel samples against each run's settled photo templates."""
import argparse
import json
import math
from bisect import bisect_left
from collections import defaultdict
from functools import cache
from statistics import median


def percentile(values, fraction):
    return sorted(values)[max(0, math.ceil(len(values) * fraction) - 1)] if values else None


def summarize(path):
    with open(path) as stream:
        data = json.load(stream)
    encoded = data["templates"]
    # Swift's JSONEncoder can encode integer-key dictionaries as either objects or alternating arrays.
    templates = ({int(key): value for key, value in encoded.items()} if isinstance(encoded, dict)
                 else dict(zip(encoded[::2], encoded[1::2])))
    frames = data["frames"]
    if not templates or len({bytes(p) for p in templates.values()}) != len(templates):
        raise ValueError(f"{path}: calibration photos must have distinct pixels")
    times = [frame["time"] for frame in frames]
    if times != sorted(times):
        raise ValueError(f"{path}: out-of-order display times")

    @cache
    def identify(pixels):
        distances = {key: sum(abs(a - b) for a, b in zip(template, pixels))
                     for key, template in templates.items() if len(template) == len(pixels)}
        if not distances:
            return None
        nearest = min(distances.values())
        matches = [key for key, distance in distances.items() if distance == nearest]
        return matches[0] if len(matches) == 1 and nearest <= 4 * len(pixels) else None

    phases = defaultdict(list)
    missing = defaultdict(list)
    lost = defaultdict(list)
    blank = defaultdict(list)
    gaps = [(b["time"] - a["time"]) / 1e6 for a, b in zip(frames, frames[1:])]
    for index, event in enumerate(data["inputs"]):
        finish = data["inputs"][index + 1]["time"] if index + 1 < len(data["inputs"]) else math.inf
        if event["phase"] == "cold":
            finish = min(finish, data.get("calibrationStarted", math.inf))
        first = bisect_left(times, event["time"])
        previous = identify(bytes(frames[first - 1]["pixels"])) if first else None
        accepted = None
        for frame in frames[first:bisect_left(times, finish)]:
            pixels = bytes(frame["pixels"])
            current = identify(pixels)
            if current is None and max(pixels) - min(pixels) <= 12:
                blank[event["phase"]].append(event["target"])
            if accepted is None and current == event["target"] and previous != current:
                accepted = (frame["time"] - event["time"]) / 1e6
            elif accepted is not None and current != event["target"] and previous == event["target"]:
                lost[event["phase"]].append(event["target"])
            previous = current
        if accepted is None:
            missing[event["phase"]].append(event["target"])
        else:
            phases[event["phase"]].append(accepted)
    return {
        "source": path,
        "windowSize": data["windowSize"],
        "firstViewportAXMS": data.get("firstViewportAXMS"),
        "captureGapMedianMS": median(gaps) if gaps else None,
        "captureGapP95MS": percentile(gaps, .95),
        "peakResidentMiB": max(data["residentSamples"], default=0) / 1024 ** 2,
        "phases": {phase: {"correct": len(phases[phase]), "missing": missing[phase],
                           "lostAfterMatch": lost[phase], "blankFrames": blank[phase],
                           "medianMS": median(phases[phase]) if phases[phase] else None,
                           "p95MS": percentile(phases[phase], .95)}
                   for phase in dict.fromkeys(event["phase"] for event in data["inputs"])},
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("inputs", nargs="+")
    parser.add_argument("--output")
    arguments = parser.parse_args()
    result = [summarize(path) for path in arguments.inputs]
    output = json.dumps(result, indent=2)
    if arguments.output:
        with open(arguments.output, "w") as stream:
            stream.write(output + "\n")
    else:
        print(output)
