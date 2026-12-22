#!/usr/bin/env python3
"""Read back a completed SimulatedAssignmentTests run without using Slug's readers."""
import argparse
from collections import Counter
import hashlib
import json
from pathlib import Path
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


def check(root, fixtures, interrupted_run):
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
    transfers = [event["context"]["transfer"] for event in log
                 if event["workflow"] == "Ingest" and event["step"] in ("Done", "Failed")]
    transfer, = transfers
    assert transfer["primary"] == {"completed": primary_count, "total": 1500}
    assert transfer["backup"] == {"completed": backup_count, "total": 1500}
    sources = [(root / "Card A", names[:750]), (root / "Card B", names[750:]), (backup, names[:backup_count])]
    if interrupted_run:
        sources.append((desk, names[:primary_count]))
    for folder, expected in sources:
        assert set(folder.iterdir()) == {folder / name for name in expected}, folder
        for name in expected:
            assert digest(folder / name) == originals[name], folder / name
    summary = {"distinctImages": len(originals), "identicalCardImages": len(names),
               "identicalWorkingImages": primary_count, "identicalBackupImages": backup_count}
    if interrupted_run:
        steps = Counter(entry["step"] for entry in log)
        assert steps["Metadata · verified"] == 30 and steps["Metadata · failed"] == 1
        assert steps["Metadata · unattempted"] == 29 and steps["Undid"] == 1
        assert not (root / "Delivery").exists()
        return dict(summary, captionsUndone=30, failed=1, unattempted=29)
    work = {}
    for name in names:
        photo = desk / ("Regatta_" + name if name in selected else name)
        assert digest(photo) == originals[name], photo
        work[name] = photo
    sidecars = {work[name].with_suffix(".xmp") for name in selected}
    assert set(desk.iterdir()) == set(work.values()) | sidecars, "Unexpected working files"

    delivery = root / "Delivery"
    interrupted = root / "Interrupted"
    outputs = [delivery / work[name].name for name in selected]
    assert set(delivery.iterdir()) == set(outputs)
    assert {f.name: digest(f) for f in interrupted.iterdir()} == {f.name: digest(f) for f in outputs[:31]}
    tags = metadata([*(fixtures / name for name in selected), *sorted(sidecars), *outputs])
    for name, jpeg in zip(selected, outputs):
        title = {"Frame_000001.jpg": "Corrected finish", "Frame_001476.jpg": "Final finish"}.get(name, "Harbor regatta")
        caption = f"{title} — Montréal, {name}"
        for file in (work[name].with_suffix(".xmp"), jpeg):
            assert tags[file]["XMP-xmp:Rating"] == 5, file
            assert tags[file]["XMP-dc:Description"] == caption, file
            assert tags[file]["XMP-photoshop:Credit"] == "Assignment Desk", file
        assert tags[jpeg]["IPTC:Caption-Abstract"] == caption, jpeg
        assert tags[jpeg]["IPTC:Credit"] == "Assignment Desk", jpeg
        assert tags[jpeg]["File:ImageDataHash"] == tags[fixtures / name]["File:ImageDataHash"], jpeg

    records = [json.loads(f.read_text()) for f in (history / "Export/Records").glob("*.json")]
    assert sorted(r["manifest"]["destination"] for r in records) == ["Delivery", "Interrupted"]
    for record in records:
        job = record["manifest"]
        count = 60 if job["destination"] == "Delivery" else 30
        assert record["runnerReturned"] and len(job["captures"]) == len(outputs)
        accepted = {}
        for capture, output in zip(job["captures"], outputs):
            file, = capture["files"]
            assert Path(file["path"]).name == output.name
            if len(accepted) < count:
                accepted[capture["id"]] = output.name
        assert len(record["outcomes"]) == count
        assert {r["id"]: r["outputIdentifier"] for r in record["outcomes"] if r["status"] == "accepted"} == accepted
    assert any(entry.get("affectedPath") == "Interrupted" and "30 uncertain" in entry["message"] for entry in log)
    return dict(summary, verifiedSidecars=len(sidecars), verifiedJPEGs=len(outputs),
                lostAcknowledgement={"received": 31, "confirmed": 30, "uncertain": 30})


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("fixtures", type=Path)
    parser.add_argument("--interrupted", action="store_true", help="Check the separate disk-full run")
    args = parser.parse_args()
    if not __debug__:
        parser.error("Run with assertions enabled")
    print(json.dumps(check(args.output, args.fixtures, args.interrupted), indent=2))
