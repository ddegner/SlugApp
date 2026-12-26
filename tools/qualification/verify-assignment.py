#!/usr/bin/env python3
"""Read back a completed SimulatedAssignmentTests run without using Slug's readers."""
import argparse
from collections import Counter
import hashlib
import json
from pathlib import Path
import re
import subprocess


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def metadata(files):
    result = subprocess.check_output([
        "exiftool", "-q", "-a", "-G1", "-j", "-n", "-api", "ImageHashType=SHA256",
        "-ImageDataHash", "-XMP:Rating", "-XMP:Description", "-XMP:Credit",
        "-IPTC:Caption-Abstract", "-IPTC:Credit", *files,
    ])
    rows = {Path(row["SourceFile"]): row for row in json.loads(result)}
    assert set(rows) == set(files)
    return rows


def terminal(log, workflow, failed, job_id=None):
    endings = {"Done", "Failed", "Stopped", "Interrupted", "Interrupted Export"}
    matches = [event for event in log if event["workflow"] == workflow and event["step"] in endings
               and (job_id is None or event.get("jobID") == job_id)]
    assert len(matches) == 1, (workflow, job_id, matches)
    event = matches[0]
    expected = ("Failed", "Error") if failed else ("Done", "Info")
    assert event["jobID"] and (event["step"], event["severity"]) == expected, event
    return event


def check_interrupted_captions(log, desk, names, interrupt_at):
    batch = terminal(log, "Batch Metadata", failed=True)
    expected = Counter()
    for index, name in enumerate(names[:60], 1):
        sidecar = desk / (name + ".xmp")
        result = "done" if index < interrupt_at else "failed" if index == interrupt_at else "unattempted"
        severity = "Warning" if index == interrupt_at else "Info"
        expected[batch["jobID"], sidecar.resolve(), "Metadata · " + result, severity] += 1
        if index == interrupt_at:
            assert Path(batch["affectedPath"]).resolve() == sidecar.resolve(), batch
    actual = Counter((entry["jobID"], Path(entry["affectedPath"]).resolve(), entry["step"], entry["severity"])
                     for entry in log if entry["workflow"] == "Batch Metadata" and entry["step"].startswith("Metadata · "))
    assert actual == expected, {"missing": expected - actual, "unexpected": actual - expected}
    assert sum(entry["workflow"] == "Application" and entry["step"] == "Undid" for entry in log) == 1


def check(root, fixtures, interrupted_run, interrupt_at):
    confirmed = interrupt_at - 1
    uncertain = 60 - confirmed
    desk = root / "Primary/Desk"
    backup = Path((root / "backup.txt").read_text()) / "Desk"
    assert desk.stat().st_dev != backup.stat().st_dev, "Backup must be on a separate volume"
    names = [f"Frame_{i:06d}.jpg" for i in range(1, 1501)]
    selected = names[::25]
    originals = {name: digest(fixtures / name) for name in names}
    assert len(set(originals.values())) == len(names), "Generate fixtures with --unique"
    history = root / "Support"
    log = [json.loads(line) for line in (history / "Jobs.log").read_text().splitlines()]
    primary_count, backup_count = (751, 750) if interrupted_run else (1500, 1500)
    ingest = terminal(log, "Ingest", failed=interrupted_run)
    transfer = ingest["context"]["transfer"]
    assert transfer["primary"] == {"completed": primary_count, "total": 1500}
    assert transfer["backup"] == {"completed": backup_count, "total": 1500}
    assert Path(ingest["affectedPath"]).resolve() == desk.resolve(), ingest
    assert Path(transfer["backupPath"]).resolve() == backup.resolve(), transfer
    if interrupted_run:
        assert ingest["context"]["role"] == "backup", ingest
        assert Path(ingest["context"]["sourcePath"]).resolve() == (root / "Card B" / names[750]).resolve(), ingest
    sources = [(root / "Card A", names[:750]), (root / "Card B", names[750:]), (backup, names[:backup_count])]
    if interrupted_run:
        sources.append((desk, names[:primary_count]))
    for folder, expected in sources:
        assert set(folder.iterdir()) == {folder / name for name in expected}, folder
        for name in expected:
            assert digest(folder / name) == originals[name], folder / name
    summary = {"distinctImages": len(originals), "identicalCardImages": len(names),
               "identicalWorkingImages": primary_count, "identicalBackupImages": backup_count}
    records = [json.loads(f.read_text()) for f in (history / "Export/Records").glob("*.json")]
    exports = [entry for entry in log if entry["workflow"] == "Export"]
    if interrupted_run:
        check_interrupted_captions(log, desk, names, interrupt_at)
        assert not records and not exports
        assert not (root / "Delivery").exists() and not (root / "Interrupted").exists()
        return dict(summary, captionsUndone=confirmed, failed=1, unattempted=60 - interrupt_at)
    work = {}
    for name in names:
        photo = desk / ("Regatta_" + name if name in selected else name)
        assert digest(photo) == originals[name], photo
        work[name] = photo
    sidecars = [Path(f"{work[name]}.xmp") for name in selected]
    assert set(desk.iterdir()) == set(work.values()) | set(sidecars), "Unexpected working files"

    delivery = root / "Delivery"
    interrupted = root / "Interrupted"
    outputs = [delivery / work[name].name for name in selected]
    assert set(delivery.iterdir()) == set(outputs)
    assert {f.name: digest(f) for f in interrupted.iterdir()} == {f.name: digest(f) for f in outputs[:interrupt_at]}
    tags = metadata([*(fixtures / name for name in selected), *sidecars, *outputs])
    for name, sidecar, jpeg in zip(selected, sidecars, outputs):
        title = {"Frame_000001.jpg": "Corrected finish", "Frame_001476.jpg": "Final finish"}.get(name, "Harbor regatta")
        caption = f"{title} — Montréal, {name}"
        for file in (sidecar, jpeg):
            assert tags[file]["XMP-xmp:Rating"] == 5, file
            assert tags[file]["XMP-dc:Description"] == caption, file
            assert tags[file]["XMP-photoshop:Credit"] == "Assignment Desk", file
        assert tags[jpeg]["IPTC:Caption-Abstract"] == caption, jpeg
        assert tags[jpeg]["IPTC:Credit"] == "Assignment Desk", jpeg
        assert tags[jpeg]["File:ImageDataHash"] == tags[fixtures / name]["File:ImageDataHash"], jpeg

    assert sorted(r["manifest"]["destination"] for r in records) == ["Delivery", "Interrupted"]
    job_ids = {record["manifest"]["jobID"] for record in records}
    assert len(job_ids) == 2 and {event["jobID"] for event in exports} == job_ids
    assert len({event["id"] for event in exports}) == len(exports), "Duplicate export log entries"
    for record in records:
        job = record["manifest"]
        lost_ack = job["destination"] == "Interrupted"
        count = confirmed if lost_ack else 60
        event = terminal(exports, "Export", failed=lost_ack, job_id=job["jobID"])
        assert event["id"] == job["jobID"] and event["affectedPath"] == job["destination"], event
        # Only the count labels matter. An unrelated warning or a longer number must not satisfy a count.
        counts = re.findall(r"\b(\d+)\s+(exported|failed|uncertain|unattempted)\b", event["message"])
        expected = {"exported": count, "failed": 0, "uncertain": 60 - count, "unattempted": 0}
        assert len(counts) == len(expected) and {key: int(n) for n, key in counts} == expected, event
        assert record.get("openBatch") is None and record.get("batchDecision") is None
        assert record["runnerReturned"] and len(job["captures"]) == len(outputs)
        assert len({photo["id"] for photo in job["captures"]}) == len(outputs)
        accepted = {}
        for capture, output in zip(job["captures"], outputs):
            file, = capture["files"]
            assert Path(file["path"]).name == output.name
            if len(accepted) < count:
                accepted[capture["id"]] = output.name
        assert len(record["outcomes"]) == count
        assert {r["id"]: r["outputIdentifier"] for r in record["outcomes"] if r["status"] == "accepted"} == accepted
    return dict(summary, verifiedSidecars=len(sidecars), verifiedJPEGs=len(outputs),
                lostAcknowledgement={"received": interrupt_at, "confirmed": confirmed, "uncertain": uncertain})


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("fixtures", type=Path)
    parser.add_argument("--interrupted", action="store_true", help="Check the separate disk-full run")
    parser.add_argument("--interrupt-at", type=int, default=31, choices=range(2, 61), metavar="N",
                        help="Expected index of the failed caption or lost delivery acknowledgement")
    args = parser.parse_args()
    if not __debug__:
        parser.error("Run with assertions enabled")
    print(json.dumps(check(args.output, args.fixtures, args.interrupted, args.interrupt_at), indent=2))
