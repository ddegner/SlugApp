"""Compare two writers on copies of the four pinned camera samples. Originals stay read-only."""
from contextlib import contextmanager
import hashlib
import json
import runpy
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import uuid

greeting = runpy.run_path(str(Path(__file__).resolve().parents[1] / "slug-server/release.py"))["greeting"]

worker, exiftool, samples = map(Path, sys.argv[1:])
manifest = json.loads((Path(__file__).parents[1] / "compatibility/fixture-sources.json").read_bytes())
caption = "Café by the sea"
rating = 4
order = ["XMP Sidecar", "Developed Image", "RAW"]


def exif(*args):
    return subprocess.check_output([str(exiftool.resolve()), "-config", "", *args], timeout=45)


def read(path):
    record, = json.loads(exif("-json", "-n", "-api", "ImageHashType=SHA256", "-ImageDataHash",
                              "-ExifIFD:DateTimeOriginal", "-XMP-dc:Description", "-XMP-xmp:Rating", path))
    return record


def request(proc, name, **payload):
    data = json.dumps({name: payload}).encode()
    proc.stdin.write(struct.pack(">I", len(data)) + data)
    proc.stdin.flush()
    length, = struct.unpack(">I", proc.stdout.read(4))
    if not 0 < length <= 32 * 1024 * 1024:
        raise ValueError("Invalid reply length")
    reply = json.loads(proc.stdout.read(length))
    if "failure" in reply:
        raise ValueError(reply)
    return next(iter(reply.values()))["_0"]


@contextmanager
def exercise(folder, receipts, path, original, policy="raw"):
    root = folder.stat()
    with subprocess.Popen([worker, folder, f"{root.st_dev}:{root.st_ino}", receipts],
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as proc:
        try:
            hello = request(proc, "hello", **greeting)
            assert hello["writable"]
            photo, = request(proc, "list", path=[])["photos"]
            patch = {key: {"unchanged": {}} for key in
                     ("label", "headline", "keywords", "creator", "credit", "copyright")}
            patch.update(rating={"set": {"_0": rating}}, caption={"set": {"_0": caption}})
            expected = {path.name} if policy == "raw" else {path.with_suffix(".xmp").name, path.with_suffix(".jpg").name}
            result = request(proc, "save", job=str(uuid.uuid4()), ids=[photo["id"]], policy=policy,
                             patch=patch, order=order)
            assert result["complete"] and set(result["saved"]) == expected and not result["failures"], result
            yield path
            undone = request(proc, "undo", job=str(uuid.uuid4()), previous=result["job"])
            assert not undone["failures"] and path.read_bytes() == original
        finally:
            proc.stdin.close()


def compare(source, output, writer, original, before, packet, notes):
    after = read(output)
    assert after["Description"] == caption and after["Rating"] == rating, after
    assert before["ImageDataHash"] == after["ImageDataHash"]
    assert before["DateTimeOriginal"] == after["DateTimeOriginal"]
    data = output.read_bytes()
    offset = original.find(packet) if packet else -1
    fixed = None
    if offset >= 0 and original.count(packet) == 1:
        end = offset + len(packet)
        fixed = data[:offset] == original[:offset] and data[end:] == original[end:]
    note = original.find(notes) if notes else -1
    print(json.dumps(dict(camera=source.name, writer=writer, size_change=len(data)-len(original),
                          original_packet_bytes=len(packet), unchanged_outside_original_packet=fixed,
                          original_maker_note_retained=(notes in data if note >= 0 else None),
                          original_maker_note_same_position=(data.find(notes) == note if note >= 0 else None),
                          image_hash_and_capture_time_match=True)), flush=True)


print("ExifTool", exif("-ver").decode().strip())
for name in ["02_Nikon.NEF", "03_Canon.CR3", "04_Sony.ARW", "05_Ricoh.DNG"]:
    source = samples / name
    original = source.read_bytes()
    if hashlib.sha256(original).hexdigest() != manifest[name]["sha256"]:
        raise ValueError("Unrecognized camera sample")
    before = read(source)
    packet = exif("-b", "-XMP", source)
    # ExifTool's default builds a new, self-contained MakerNote for export.
    notes = exif("-api", "MakerNotes=2", "-b", "-MakerNotes", source)
    with tempfile.TemporaryDirectory(prefix="slug-compare-", dir=os.environ.get("SLUG_TEST_ROOT")) as run:
        photos, receipts = Path(run) / "Photos", Path(run) / "Receipts"
        photos.mkdir(mode=0o700)
        receipts.mkdir(mode=0o700)
        path = photos / name
        shutil.copyfile(source, path)
        with exercise(photos, receipts, path, original) as changed:
            compare(source, changed, "Slug", original, before, packet, notes)
        if path.suffix == ".ARW":
            jpeg = path.with_suffix(".jpg")
            sidecar = path.with_suffix(".xmp")
            # Use a fresh local copy of the camera preview for the paired test.
            preview = exif("-b", "-PreviewImage", source)
            assert preview.startswith(b"\xff\xd8")
            jpeg.write_bytes(preview)
            with exercise(photos, receipts, path, original, "sidecarAndJPEG"):
                records = json.loads(exif("-j", "-G1", "-XMP-dc:Description", "-IPTC:Caption-Abstract",
                                          "-XMP-xmp:Rating", jpeg, sidecar))
                assert len(records) == 2 and all(row["XMP-dc:Description"] == caption and
                                                 row["XMP-xmp:Rating"] == rating for row in records)
                assert records[0]["IPTC:Caption-Abstract"] == caption
                assert path.read_bytes() == original
            assert not sidecar.exists() and jpeg.read_bytes() == preview
            print("Paired XMP, JPEG IPTC, untouched RAW and Undo verified", flush=True)
        print(name, "Slug Undo restored original bytes", flush=True)
        other = Path(run) / name
        shutil.copyfile(source, other)
        exif("-P", "-overwrite_original", f"-XMP-dc:Description-x-default={caption}",
             f"-XMP-xmp:Rating={rating}", other)
        compare(source, other, "ExifTool", original, before, packet, notes)
