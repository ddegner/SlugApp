#!/usr/bin/env python3
"""Score native event-to-visible-pixel samples against each run's settled photo templates."""
import argparse
import json
import math
from collections import defaultdict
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
    phases = defaultdict(list)
    missing = defaultdict(list)
    gaps = [(b["time"] - a["time"]) / 1e6 for a, b in zip(frames, frames[1:])]
    for index, event in enumerate(data["inputs"]):
        finish = data["inputs"][index + 1]["time"] if index + 1 < len(data["inputs"]) else math.inf
        template = templates.get(event["target"])
        if template is None:
            missing[event["phase"]].append(event["target"])
            continue
        accepted = None
        for frame in frames:
            if frame["time"] < event["time"] or frame["time"] >= finish:
                continue
            pixels = frame["pixels"]
            difference = sum(abs(a - b) for a, b in zip(template, pixels)) / len(template)
            if difference <= 4:
                # Reject a match if a different photo is closer; black/unchanged frames cannot count.
                nearest = min(templates, key=lambda key: sum(abs(a - b) for a, b in zip(templates[key], pixels)))
                if nearest == event["target"]:
                    accepted = (frame["time"] - event["time"]) / 1e6
                    break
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
