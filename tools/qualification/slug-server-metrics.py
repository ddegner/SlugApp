"""Measure previews, metadata or folder changes on disposable photos."""
import argparse
import json
import runpy
import os
from pathlib import Path
import shutil
import statistics
import struct
import subprocess
import tempfile
import time
import threading
import uuid

greeting = runpy.run_path(str(Path(__file__).resolve().parents[1] / "slug-server/release.py"))["greeting"]

def ask(command):
    request = json.dumps(command).encode()
    worker.stdin.write(struct.pack(">I", len(request)) + request)
    worker.stdin.flush()
    n, = struct.unpack(">I", worker.stdout.read(4))
    assert 0 < n <= 32 * 1024 * 1024
    response = json.loads(worker.stdout.read(n))
    if "failure" in response:
        raise RuntimeError(response)
    return response, n

def measure(name, command, count):
    samples = []
    for _ in range(count):
        start = time.perf_counter()
        reply, size = ask(command)
        samples.append((time.perf_counter()-start)*1000)
    print(f"{name}: {statistics.median(samples):.1f} ms median, {size:,} reply bytes, {count} runs")
    if "unchanged" in reply:
        return None
    return next(iter(reply.values()))["_0"]

def measure_tree():
    photos = []
    query = {"path": []}
    count = size = 0
    while True:
        reply, length = ask({"listTree": query})
        page = reply["treePage"]
        rows = page["_0"]["photos"]
        assert len(rows) <= 512
        count += 1
        size += length
        photos.extend(rows)
        if not page.get("next"):
            break
        query["next"] = page["next"]
    assert len({tuple(p["subfolder"]) for p in photos}) == 12
    print(f"12 pairs in subfolders: {size:,} reply bytes in {count} page{'s' if count != 1 else ''}")
    return photos

def measure_pairs(subfolders):
    if subfolders:
        photos = measure_tree()
    else:
        listing = measure("12 pairs", {"list": {"path": []}}, 1)
        photos = listing["photos"]
    ids = [p["id"] for p in photos]
    assert len(ids) == len(set(ids)) == 12 and all(len(photo["files"]) == 2 for photo in photos)
    assert set(measure("first thumbnails", {"previews": {"ids": ids, "size": 384}}, 1)) == set(ids)
    assert measure("Fit", {"previews": {"ids": ids[:1], "size": 2048}}, 3)
    fields = measure("metadata", {"fields": {"ids": ids, "order": ["XMP Sidecar", "Developed Image", "RAW"]}}, 7)
    assert set(fields) == set(ids) and all("problem" not in f for f in fields.values())
    if subfolders:
        assert measure("idle across subfolders", {"watch": {"path": [], "priority": ids[:1]}}, 5) is None
    else:
        assert measure("unchanged listing", {"list": {"path": [], "known": listing["revision"]}}, 5) is None

def measure_info(photos, jpeg):
    query = {"path": [], "stop": False}
    start = measure("Get Info first page", {"folderInfo": query}, 1)
    assert "ok" in ask({"folderInfo": {**query, "next": start["next"], "stop": True}})[0]

    info, size = ask({"folderInfo": query})
    page = info["folderInfo"]["_0"]
    assert page.get("next")
    ids = [photo["id"] for photo in photos[:12]]
    tiles = measure("thumbnails during Get Info", {"previews": {"ids": ids, "size": 384}}, 1)
    fields = measure("metadata during Get Info", {"fields": {
        "ids": ids, "order": ["XMP Sidecar", "Developed Image", "RAW"]}}, 1)
    assert set(tiles) == set(fields) == set(ids)
    assert all("problem" not in value for value in fields.values())

    pages = 1
    while page.get("next"):
        info, count = ask({"folderInfo": {**query, "next": page["next"]}})
        page = info["folderInfo"]["_0"]
        size += count
        pages += 1
    assert page["files"] == len(photos) and page["folders"] == 0
    assert page["bytes"] == len(photos) * jpeg.stat().st_size
    print(f"Get Info: {pages} replies, {size:,} reply bytes for {page['files']:,} files")

def measure_folder(root, jpeg, folder_info):
    listing = measure("initial listing", {"list": {"path": []}}, 1)
    photos = listing["photos"]
    assert len(photos) == 2000
    priority = [p["id"] for p in photos[:2]]
    check = {"watch": {"path": [], "priority": priority}}
    assert measure("idle", check, 16) is None
    if folder_info:
        measure_info(photos, jpeg)
        assert "unchanged" in ask(check)[0]

    shutil.copyfile(jpeg, root / "new.jpg")
    added = measure("arrival", check, 1)
    assert len(added["updates"]) == 1 and not added["removed"]
    assert "unchanged" in ask(check)[0]
    with (root / "p0001.jpg").open("ab") as stream:
        stream.write(b"1")
    revised = measure("focused in-place update", check, 1)
    assert len(revised["updates"]) == 1 and revised["removed"] == priority[1:]
    (root / "p1999.jpg").unlink()
    removed = measure("removal", check, 1)
    assert removed["removed"] == [photos[-1]["id"]] and not removed["updates"]
    assert measure("idle again", check, 8) is None

def measure_batch(count):
    listing = ask({"list": {"path": []}})[0]["folder"]["_0"]
    ids = [row["id"] for row in listing["photos"]]
    assert len(ids) == count
    job = str(uuid.uuid4()).upper()
    patch = {field: {"unchanged": {}} for field in
             ("rating", "label", "headline", "creator", "credit", "copyright", "keywords")}
    patch["caption"] = {"set": {"_0": "Qualification caption"}}
    command = {"save": {"job": job, "ids": ids, "policy": "sidecar", "patch": patch,
                        "order": ["XMP Sidecar", "Developed Image", "RAW"]}}
    if args.progress:
        command["save"]["reportProgress"] = True
    # Keep a read handle across compaction so we can count every byte written
    # to both files without a diagnostic command in the shipping worker.
    finished = threading.Event()
    handles = []

    def observe():
        while not finished.is_set():
            try:
                handles.append((journal / (job + ".progress")).open("rb"))
                return
            except FileNotFoundError:
                finished.wait(0.0005)

    def timed(request, expected):
        start = last = time.perf_counter()
        response = ask(request)[0]
        verified = checked = 0
        intervals = []
        while "templateProgress" in response:
            cursor = response["templateProgress"]["_0"]
            assert args.progress and cursor["job"] == expected
            assert verified <= cursor["verified"] < count and checked <= cursor["checked"] <= count
            assert verified < cursor["verified"] or checked < cursor["checked"]
            verified, checked = cursor["verified"], cursor["checked"]
            now = time.perf_counter()
            intervals.append(now - last)
            last = now
            response = ask({"continueTemplate": {"progress": cursor, "stop": False}})[0]
        end = time.perf_counter()
        intervals.append(end - last)
        return response["result"]["_0"], end - start, intervals

    def report_intervals(intervals):
        if args.progress:
            print(f"{len(intervals)} replies, median {statistics.median(intervals)*1000:.1f} ms, "
                  f"longest {max(intervals)*1000:.1f} ms", flush=True)

    observer = threading.Thread(target=observe)
    observer.start()
    try:
        result, elapsed, intervals = timed(command, job)
    finally:
        finished.set()
        observer.join()
    assert result["job"] == job and result["complete"] and not result["failures"] and not result.get("uncertain")
    assert len(set(result["saved"])) == count and all(result["targets"][key]["state"] == "saved" for key in ids)
    assert handles, "No incremental log observed"
    with handles.pop() as stream:
        written = os.fstat(stream.fileno()).st_size + (journal / (job + ".json")).stat().st_size
    assert not (journal / (job + ".progress")).exists()
    assert len(list(root.glob("*.xmp"))) == count
    print(f"{count} photos, Save {elapsed:.3f} s, {written:,} journal bytes, {written/count:.1f} per photo", flush=True)
    report_intervals(intervals)
    undo = str(uuid.uuid4()).upper()
    request = {"job": undo, "previous": job}
    if args.progress:
        request["reportProgress"] = True
    inverse, elapsed, intervals = timed({"undo": request}, undo)
    assert inverse["job"] == undo and inverse["complete"] and not inverse["failures"] and not inverse.get("uncertain")
    assert set(inverse["saved"]) == set(result["saved"]) and len(inverse["saved"]) == count
    original = args.jpeg.read_bytes()
    assert len(list(root.iterdir())) == count and all((root / f"p{i:04d}.jpg").read_bytes() == original for i in range(count))
    print(f"{count} photos, Undo {elapsed:.3f} s, original bytes verified", flush=True)
    report_intervals(intervals)
    return written/count


parser = argparse.ArgumentParser(description=__doc__)
mode = parser.add_mutually_exclusive_group()
mode.add_argument("--batches", action="store_true", help="time caption saves and verify Undo through 2,000 photos")
parser.add_argument("--progress", action="store_true", help="use the app's progress requests with --batches")
mode.add_argument("--watch", action="store_true", help="check changes to 2,000 copies of a small JPEG")
mode.add_argument("--subfolders", action="store_true", help="put 12 same-named RAW and JPEG pairs in separate folders")
parser.add_argument("worker")
parser.add_argument("jpeg", type=Path)
parser.add_argument("compare", nargs="*")
args = parser.parse_args()
if args.progress and not args.batches:
    parser.error("--progress requires --batches")

for binary in [args.worker, *args.compare]:
    samples = []
    for count in ([50, 100, 200, 500, 2000] if args.batches else [2000]):
        with tempfile.TemporaryDirectory(prefix="slug-timing-", dir=os.environ.get("SLUG_TEST_ROOT")) as run:
            root, journal = Path(run) / "Photos", Path(run) / "Journal"
            root.mkdir(mode=0o700)
            journal.mkdir(mode=0o700)
            if args.watch or args.batches:
                for index in range(count):
                    shutil.copyfile(args.jpeg, root / f"p{index:04d}.jpg")
            else:
                for index in range(12):
                    folder = root
                    stem = f"Test{index:03d}"
                    if args.subfolders:
                        folder = root / stem
                        folder.mkdir()
                        stem = "Photo"
                    shutil.copyfile(os.environ["FRAME_REVIEW_TEST_SONY_ARW"], folder / (stem + ".ARW"))
                    shutil.copyfile(args.jpeg, folder / (stem + ".jpg"))
            st = root.stat()
            print(Path(binary).parent.name, flush=True)
            with subprocess.Popen([binary, str(root), f"{st.st_dev}:{st.st_ino}", str(journal)],
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as worker:
                try:
                    hello, _ = ask({"hello": greeting})
                    if args.batches:
                        samples.append(measure_batch(count))
                    elif args.watch:
                        assert hello["hello"]["_0"].get("folderChanges"), "Worker lacks folder monitoring"
                        measure_folder(root, args.jpeg, hello["hello"]["_0"].get("folderInfo"))
                    else:
                        measure_pairs(args.subfolders)
                finally:
                    worker.stdin.close()
    if samples:
        assert max(samples) < 1.2 * min(samples), "Journal bytes per photo grew with the batch"
