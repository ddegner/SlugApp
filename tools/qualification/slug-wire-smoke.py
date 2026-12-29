"""Exercise the stdio worker as a separate process with disposable photos only."""
import base64
import hashlib
import json
import runpy
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import time
import uuid

greeting = runpy.run_path(str(Path(__file__).resolve().parents[1] / "slug-server/release.py"))["greeting"]

def emit(proc, request):
    value = json.dumps(request).encode()
    proc.stdin.write(struct.pack(">I", len(value)) + value)
    proc.stdin.flush()

def request(proc, command):
    emit(proc, command)
    header = proc.stdout.read(4)
    assert len(header) == 4, "unexpected EOF"
    n, = struct.unpack(">I", header)
    assert 0 < n <= 32 * 1024 * 1024
    return json.loads(proc.stdout.read(n))

def connect():
    state = root.stat()
    worker = subprocess.Popen([sys.argv[1], str(root), f"{state.st_dev}:{state.st_ino}", str(receipts)],
                               stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    response = request(worker, {"hello": greeting})
    assert response["hello"]["_0"]["build"] == greeting["build"], response
    assert response["hello"]["_0"]["writable"], response
    assert response["hello"]["_0"]["cameraInfo"], response
    assert response["hello"]["_0"]["folderChanges"], response
    assert response["hello"]["_0"]["folderJobs"], response
    assert response["hello"]["_0"]["uploadFiles"], response
    assert response["hello"]["_0"]["savedMetadata"], response
    assert response["hello"]["_0"]["batchTemplates"], response
    assert response["hello"]["_0"]["exportSources"], response
    assert response["hello"]["_0"]["folderInfo"], response
    assert response["hello"]["_0"]["subfolders"], response
    assert response["hello"]["_0"]["copyPhotos"], response
    assert response["hello"]["_0"]["duplicatePhotos"] and response["hello"]["_0"]["renamePhotos"], response
    return worker

def close(proc):
    proc.stdin.close()
    try:
        proc.wait(timeout=10)
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait()
        proc.stdout.close()

with tempfile.TemporaryDirectory(prefix="slug-probe-", dir=os.environ.get("SLUG_TEST_ROOT")) as run:
    root = Path(run) / "Photos"
    receipts = Path(run) / "Receipts"
    root.mkdir(mode=0o700)
    receipts.mkdir(mode=0o700)
    jpg = Path(sys.argv[2]).read_bytes()
    for name in ("A.jpg", "B.jpg", "C.jpg"):
        (root / name).write_bytes(jpg)
    (root / "Broken.jpg").write_bytes(b"invalid")
    worker = connect()
    job = str(uuid.uuid4())
    try:
        start = time.monotonic()
        listing = request(worker, {"list": {"path": []}})["folder"]["_0"]
        photos = {row["files"][0]["name"]: row for row in listing["photos"]}
        ids = [row["id"] for row in photos.values()]
        previews = request(worker, {"previews": {"ids": ids, "size": 384}})["previews"]["_0"]
        assert len(previews) == 3 and photos["Broken.jpg"]["id"] not in previews
        print("First three thumbnails", round(1000 * (time.monotonic() - start), 1), "ms",
              sum(len(base64.b64decode(x)) for x in previews.values()), "bytes")
        query = {"path": [], "stop": False}
        while True:
            info = request(worker, {"folderInfo": query})["folderInfo"]["_0"]
            if not info.get("next"):
                break
            query["next"] = info["next"]
        assert info["files"] == 4 and info["folders"] == 0 and info["bytes"] == 3 * len(jpg) + len(b"invalid")
        print("Verified folder size and counts before reusing the issued photo IDs.")
        camera = request(worker, {"camera": {"ids": ids, "preferJPEG": False}})["camera"]["_0"]
        assert camera[photos["A.jpg"]["id"]]["width"] > 0
        assert camera[photos["Broken.jpg"]["id"]] == {}
        assert "unchanged" in request(worker, {"list": {"path": [], "known": listing["revision"]}})
        watch = {"watch": {"path": [], "priority": [photos["A.jpg"]["id"]]}}
        assert "unchanged" in request(worker, watch)
        arrival = root / "Z.jpg"
        arrival.write_bytes(jpg)
        added = request(worker, watch)["changes"]["_0"]
        entry, = added["updates"]
        assert not added["removed"] and entry["photo"]["files"][0]["name"] == arrival.name
        with arrival.open("ab") as file:
            file.write(b"x")
        revised = request(worker, watch)["changes"]["_0"]
        assert revised["removed"] == [entry["photo"]["id"]]
        assert revised["updates"][0]["photo"]["files"][0]["bytes"] == len(jpg) + 1
        arrival.unlink()
        removed = request(worker, watch)["changes"]["_0"]
        assert removed["removed"] == [revised["updates"][0]["photo"]["id"]] and not removed["updates"]
        assert "unchanged" in request(worker, watch)
        print("Observed arrival, in-place edit and removal without resending unrelated rows.")
        for name in ("A.jpg", "B.jpg"):
            photo = photos[name]
            chunk = request(worker, {"download": {"id": photo["id"], "name": name, "offset": 0,
                                                  "revision": photo["files"][0]["revision"]}})["chunk"]
            assert chunk["end"] and base64.b64decode(chunk["_0"]) == jpg
        # The client deliberately loses the response after the worker accepted C.
        emit(worker, {"save": {"job": job, "ids": [photos["C.jpg"]["id"]], "policy": "sidecar",
                     "patch": {"rating": {"set": {"_0": 4}}, "label": {"unchanged": {}},
                               "headline": {"unchanged": {}}, "caption": {"unchanged": {}},
                               "creator": {"unchanged": {}}, "credit": {"unchanged": {}},
                               "copyright": {"unchanged": {}}, "keywords": {"unchanged": {}}},
                     "order": ["XMP Sidecar", "Developed Image", "RAW"]}})
        worker.stdout.close()
    finally:
        close(worker)
    worker = connect()
    try:
        outcome = request(worker, {"outcome": {"job": job}})
        assert outcome["result"]["_0"]["saved"] == ["C.jpg.xmp"], outcome
        request(worker, {"list": {"path": []}})
        undo = request(worker, {"undo": {"job": str(uuid.uuid4()), "previous": job}})
        assert undo["result"]["_0"]["saved"] == ["C.jpg.xmp"], undo
        assert not list(root.glob("*.xmp"))
        print("Reconciled interrupted save. Undo verified. A and B downloaded unchanged.")

        # Exercise the optional ordered byline over the same v1 stream as
        # the legacy save above, then verify the worker's serialized reply.
        rows = request(worker, {"list": {"path": []}})["folder"]["_0"]["photos"]
        source, = [row for row in rows if row["files"][0]["name"] == "C.jpg"]
        byline = ["Alex One", "Dana Two"]
        job = str(uuid.uuid4())
        patch = {field: {"unchanged": {}} for field in
                 ("rating", "label", "headline", "caption", "creator", "credit", "copyright", "keywords")}
        order = ["XMP Sidecar", "Developed Image", "RAW"]
        saved = request(worker, {"save": {"job": job, "ids": [source["id"]], "policy": "sidecar",
                                           "patch": patch, "order": order, "pasteCreators": byline}})["result"]["_0"]
        assert saved["complete"] and not saved["failures"], saved
        updated = saved["photos"][source["id"]]["id"]
        metadata = request(worker, {"fields": {"ids": [updated], "order": order}})["fields"]["_0"][updated]
        assert metadata["creators"] == byline and metadata["values"]["creator"] == byline[0], metadata
        reversed_save = request(worker, {"undo": {"job": str(uuid.uuid4()), "previous": job}})["result"]["_0"]
        assert reversed_save["complete"] and not reversed_save["failures"] and not list(root.glob("*.xmp"))
        print("Ordered byline round trip and Undo verified.")

        # Identically named photos in different branches keep their own IDs,
        # bytes, captions and receipts. Include enough rows for a continuation.
        nested = root / "Day #1 %"
        nested.mkdir()
        for i in range(520):
            (nested / f"shot-{i:04d}.jpg").write_bytes(jpg)
        (nested / "A.jpg").write_bytes(jpg + b"nested")
        rows, pages, query = [], 0, {"path": []}
        while True:
            page = request(worker, {"listTree": query})["treePage"]
            pages += 1
            rows.extend(page["_0"]["photos"])
            if not page.get("next"):
                break
            query["next"] = page["next"]
        assert len(rows) == 525 and pages >= 2
        targets = [r for r in rows if r["files"][0]["name"] == "A.jpg"]
        assert len(targets) == 2 and targets[1]["subfolder"] == [nested.name] and targets[0]["id"] != targets[1]["id"]
        photo = targets[1]
        chunk = request(worker, {"download": {"id": photo["id"], "name": "A.jpg", "offset": 0,
                                              "revision": photo["files"][0]["revision"]}})["chunk"]
        assert chunk["end"] and base64.b64decode(chunk["_0"]) == jpg + b"nested"
        job = str(uuid.uuid4())
        nested_patch = {key: {"unchanged": {}} for key in
                        ("rating", "label", "headline", "creator", "credit", "copyright", "keywords")}
        nested_patch["caption"] = {"set": {"_0": "Nested photo"}}
        saved = request(worker, {"save": {"job": job, "ids": [photo["id"]], "policy": "sidecar",
                                         "patch": nested_patch, "order": order}})["result"]["_0"]
        assert saved["saved"] == [nested.name + "/A.jpg.xmp"]
        assert (nested / "A.jpg.xmp").exists() and not (root / "A.jpg.xmp").exists()
        undone = request(worker, {"undo": {"job": str(uuid.uuid4()), "previous": job}})["result"]["_0"]
        assert undone["complete"] and not undone["failures"] and not (nested / "A.jpg.xmp").exists()
        request(worker, {"list": {"path": []}})
        assert "failure" in request(worker, {"download": {"id": photo["id"], "name": "A.jpg", "offset": 0,
                                                         "revision": photo["files"][0]["revision"]}})
        assert photo["id"] not in request(worker, {"fields": {"ids": [photo["id"]], "order": order}})["fields"]["_0"]
        print(f"Verified {len(rows)} photos in {pages} pages, nested bytes, caption, Undo and return to a flat listing.")

        # After a lost reply the Mac has only a saved order and the worker's
        # receipt. Check that each rewrite identifies both image revisions.
        rows = request(worker, {"list": {"path": []}})["folder"]["_0"]["photos"]
        source, = [row for row in rows if row["files"][0]["name"] == "C.jpg"]
        job = str(uuid.uuid4())
        patch["rating"] = {"set": {"_0": 3}}
        saved = request(worker, {"save": {"job": job, "ids": [source["id"]], "policy": "jpeg",
                                           "patch": patch, "order": order}})["result"]["_0"]
        assert saved["complete"] and not saved["failures"], saved
        after = saved["photos"][source["id"]]
        revisions = {source["files"][0]["revision"]: after["files"][0]["revision"]}
        outcome = request(worker, {"outcome": {"job": job}})["result"]["_0"]
        assert outcome["targets"][source["id"]]["replacedImages"] == revisions
        reverse = request(worker, {"undo": {"job": str(uuid.uuid4()), "previous": job}})["result"]["_0"]
        assert reverse["complete"] and not reverse["failures"], reverse
        restored = reverse["photos"][after["id"]]
        revisions = {after["files"][0]["revision"]: restored["files"][0]["revision"]}
        assert reverse["targets"][after["id"]]["replacedImages"] == revisions
        print("Verified JPEG revision changes in the saved receipt and Undo.")
    finally:
        close(worker)

    # Drop a real multi-photo save reply. Only the confirmed prefix may be
    # undone, and a repeated job ID must never continue the interrupted save.
    worker = connect()
    job = str(uuid.uuid4()).upper()
    try:
        rows = request(worker, {"list": {"path": [nested.name]}})["folder"]["_0"]["photos"]
        ids = [row["id"] for row in rows[:35]]
        save = {"save": {"job": job, "ids": ids, "policy": "sidecar", "order": order,
                         "patch": nested_patch, "reportProgress": True}}
        emit(worker, save)
        worker.stdout.close()
    finally:
        close(worker)
    worker = connect()
    try:
        request(worker, {"list": {"path": [nested.name]}})
        result = request(worker, {"outcome": {"job": job}})["result"]["_0"]
        count = len(result["saved"])
        assert 0 < count < len(ids) and result["complete"] and result["stopped"] and not result.get("uncertain"), result
        assert [result["targets"][i]["state"] for i in ids] == ["saved"] * count + ["unattempted"] * (len(ids) - count)
        saved = {path.name: path.read_bytes() for path in nested.glob("*.xmp")}
        assert set(saved) == set(result["saved"]) and all(b"Nested photo" in data for data in saved.values())
        assert request(worker, save)["result"]["_0"] == result
        assert {path.name: path.read_bytes() for path in nested.glob("*.xmp")} == saved
        previous = job
        for expected in ({}, saved, {}):
            current = str(uuid.uuid4()).upper()
            result = request(worker, {"undo": {"job": current, "previous": previous}})["result"]["_0"]
            assert result["complete"] and not result["failures"] and set(result["saved"]) == set(saved)
            assert {path.name: path.read_bytes() for path in nested.glob("*.xmp")} == expected
            previous = current
        print(f"Lost Save reply recovered {count} verified photos. Undo, Redo and final Undo verified.")
    finally:
        close(worker)

    # Lose the first publication reply, then query a *new* process. The Mac
    # must be able to undo the verified photo without repeating an append.
    worker = connect()
    job = str(uuid.uuid4())
    try:
        rows = request(worker, {"list": {"path": []}})["folder"]["_0"]["photos"]
        pair = sorted((p for p in rows if p["files"][0]["name"] in ("A.jpg", "B.jpg")),
                      key=lambda row: row["files"][0]["name"])
        targets = [{"id": row["id"], "revision": "/".join(f["revision"] for f in row["files"])} for row in pair]
        assert "ok" in request(worker, {"checkExport": {"targets": targets}})
        facts = request(worker, {"templateFacts": {"targets": targets, "captureDate": True, "place": True,
                                                     "gps": False, "order": order}})["templateFacts"]["_0"]
        assert set(facts) == {row["id"] for row in pair}
        assert all("coordinate" not in info["place"] for info in facts.values())
        patch = {field: {"unchanged": {}} for field in
                 ("rating", "label", "headline", "creator", "credit", "copyright", "keywords")}
        patch.update(caption={"set": {"_0": "Desk {sequence}"}}, captionPlacement="append",
                     templateVariableStyle="frameReview")
        entries = [{"target": target, "skipped": False, "variables": {"sequence": f"{i:05d}"}}
                   for i, target in enumerate(targets, 8)]
        template = {"entries": entries, "policy": "sidecar", "order": order, "authored": patch}
        progress = request(worker, {"beginTemplate": {"job": job, "template": template}})["templateProgress"]["_0"]
        assert progress["checked"] == 2 and progress["verified"] == 0 and not list(root.glob("*.xmp"))
        emit(worker, {"continueTemplate": {"progress": progress, "stop": False}})
        worker.stdout.close()
    finally:
        close(worker)
    worker = connect()
    try:
        request(worker, {"list": {"path": []}})
        result = request(worker, {"outcome": {"job": job}})["result"]["_0"]
        assert result["complete"] and result["stopped"] and result["saved"] == ["A.jpg.xmp"], result
        assert result["targets"][pair[1]["id"]]["state"] == "unattempted"
        updated = result["photos"][pair[0]["id"]]["id"]
        metadata = request(worker, {"fields": {"ids": [updated], "order": order}})["fields"]["_0"][updated]
        assert metadata["values"]["caption"].endswith("Desk 00008")
        undo = request(worker, {"undo": {"job": str(uuid.uuid4()), "previous": job}})["result"]["_0"]
        assert undo["complete"] and not undo["failures"] and not list(root.glob("*.xmp")), undo
        print("Batch Template recovered one numbered photo after a lost reply. Undo restored the selection.")
    finally:
        close(worker)

    # Optional fault injection on a disposable copy of the pinned Sony sample.
    # Stop after the sidecar. The RAW intent may race the kill signal.
    if len(sys.argv) == 4:
        raw = root / "Pair.ARW"
        original = Path(sys.argv[3]).read_bytes()
        raw.write_bytes(original)
        worker = connect()
        job = str(uuid.uuid4()).upper()
        try:
            rows = request(worker, {"list": {"path": []}})["folder"]["_0"]["photos"]
            photo, = [row for row in rows if row["files"][0]["name"] == raw.name]
            patch = {field: {"unchanged": {}} for field in
                     ("rating", "label", "headline", "creator", "credit", "copyright", "keywords")}
            patch["caption"] = {"set": {"_0": "Interrupted companion test"}}
            emit(worker, {"save": {"job": job, "ids": [photo["id"]], "policy": "sidecarAndRAW",
                                  "patch": patch, "order": ["XMP Sidecar", "Developed Image", "RAW"]}})
            record = receipts / (job + ".json")
            deadline = time.monotonic() + 30
            while time.monotonic() < deadline:
                if record.exists():
                    state = json.loads(record.read_bytes())["result"]
                    if state["saved"] == ["Pair.xmp"] and not state["complete"]:
                        worker.kill()
                        break
                    if state["complete"]:
                        raise RuntimeError("Missed the companion interruption window. Repeat the probe.")
                time.sleep(0.0005)
            else:
                raise RuntimeError("No partial receipt appeared")
        finally:
            close(worker)
        worker = connect()
        try:
            result = request(worker, {"outcome": {"job": job}})["result"]["_0"]
            assert not result["complete"], result
            assert result["saved"] == ["Pair.xmp"] and photo["id"] in result["photos"], result
            sidecar = raw.with_suffix(".xmp")
            before = sidecar.read_bytes()
            assert raw.read_bytes() == original
            request(worker, {"list": {"path": []}})
            response = request(worker, {"undo": {"job": str(uuid.uuid4()), "previous": job}})
            status = result["targets"][photo["id"]]["state"]
            if result.get("uncertain") is None:
                assert status == "partial"
                undo = response["result"]["_0"]
                assert undo["complete"] and not undo["failures"] and undo["saved"] == ["Pair.xmp"], undo
                assert not sidecar.exists()
                print("Interrupted between companion writes. Only the verified XMP was undone. RAW unchanged.")
            else:
                assert status == "uncertain" and result["uncertain"] == raw.name, result
                assert "failure" in response and sidecar.read_bytes() == before
                # Keep the uncertain pair intact. Continue on a fresh disposable copy.
                held = root / "Interrupted"
                held.mkdir()
                sidecar.rename(held / sidecar.name)
                raw.rename(held / raw.name)
                raw.write_bytes(original)
                print("Interrupted after RAW intent. Undo refused. Both files preserved.")
            assert raw.read_bytes() == original

            # A source preference must survive transport and change the
            # rendered pixels when both members of the pair can be decoded.
            raw.with_suffix(".jpg").write_bytes(jpg)
            rows = request(worker, {"list": {"path": []}})["folder"]["_0"]["photos"]
            pair, = [row for row in rows if row["files"][0]["name"] == raw.name]
            def preview(primary):
                args = {"ids": [pair["id"]], "size": 2048, "preferPrimary": primary}
                return request(worker, {"previews": args})["previews"]["_0"][pair["id"]]
            assert preview(True) != preview(False)
            print("RAW and paired JPEG returned distinct previews.")
            def facts(prefer_jpeg):
                args = {"ids": [pair["id"]], "preferJPEG": prefer_jpeg}
                return request(worker, {"camera": args})["camera"]["_0"][pair["id"]]
            original_facts = facts(False)
            assert original_facts["width"] == 6000 and original_facts["height"] == 4000
            assert original_facts["clock"]["original"] == "2018:03:13 16:38:13"
            assert facts(True) == camera[photos["A.jpg"]["id"]]
            print("RAW clock and dimensions verified. Paired JPEG matched the standalone file.")

            def version(row):
                return {"id": row["id"], "revision": "/".join(f["revision"] for f in row["files"])}

            prepare = str(uuid.uuid4())
            patch["caption"] = {"set": {"_0": "Photo desk"}}
            sidecar = request(worker, {"save": {"job": prepare, "ids": [pair["id"]], "policy": "sidecar",
                                                "patch": patch, "order": order, "pasteCreators": byline}})["result"]["_0"]
            assert sidecar["saved"] == ["Pair.xmp"], sidecar
            stored = raw.with_suffix(".xmp").read_bytes()
            job = str(uuid.uuid4())
            target = version(sidecar["photos"][pair["id"]])
            embedded = request(worker, {"writeMetadata": {"job": job, "targets": [target],
                                "operation": {"embed": {"_0": "JPEG"}}}})["result"]["_0"]
            assert embedded["saved"] == ["Pair.jpg"] and raw.with_suffix(".xmp").read_bytes() == stored
            edited_jpeg = raw.with_suffix(".jpg").read_bytes()
            assert edited_jpeg != jpg and raw.read_bytes() == original
            for previous in (job, prepare):
                undo = request(worker, {"undo": {"job": str(uuid.uuid4()), "previous": previous}})["result"]["_0"]
                assert undo["complete"] and not undo["failures"], undo
            assert raw.with_suffix(".jpg").read_bytes() == jpg and not raw.with_suffix(".xmp").exists()

            # Return the edited JPEG as an import source. The preview cannot
            # create a sidecar and approving the import must leave both images alone.
            raw.with_suffix(".jpg").write_bytes(edited_jpeg)
            rows = request(worker, {"list": {"path": []}})["folder"]["_0"]["photos"]
            pair, = [row for row in rows if row["files"][0]["name"] == raw.name]
            targets = [version(pair)]
            options = {"mode": "Overwrite from JPEG", "policy": "sidecarAndJPEG", "order": order}
            preview = request(worker, {"reviewJPEG": {"targets": targets, "options": options}})["jpegReview"]["_0"]
            values = {change["field"]: change["after"] for change in preview[pair["id"]]}
            assert values["Caption"] == "Photo desk" and values["Byline"] == ", ".join(byline), values
            assert not raw.with_suffix(".xmp").exists()
            job = str(uuid.uuid4())
            imported = request(worker, {"writeMetadata": {"job": job, "targets": targets,
                                "operation": {"importJPEG": {"_0": options}}}})["result"]["_0"]
            assert imported["saved"] == ["Pair.xmp"] and raw.with_suffix(".xmp").is_file(), imported
            assert raw.with_suffix(".jpg").read_bytes() == edited_jpeg and raw.read_bytes() == original
            undo = request(worker, {"undo": {"job": str(uuid.uuid4()), "previous": job}})["result"]["_0"]
            assert undo["saved"] == ["Pair.xmp"] and not raw.with_suffix(".xmp").exists(), undo
            print("Manual embedding, reviewed JPEG import, byline and separate Undo verified.")

            # Copy a real RAW pair without a single download command. Simulate
            # losing the last reply and use only the persisted job ID to recover.
            rows = request(worker, {"list": {"path": []}})["folder"]["_0"]["photos"]
            pair, = [row for row in rows if row["files"][0]["name"] == raw.name]
            files = {raw.name: original, "Pair.jpg": edited_jpeg}
            choice = request(worker, {"copyParent": {"path": []}})["copyParent"]["_0"]
            job = str(uuid.uuid4())
            plan = {"parent": choice["token"], "subfolder": "Selects", "keepSubfolders": True,
                    "items": [{"photo": version(pair), "names": list(files)}]}
            cursor = request(worker, {"beginCopy": {"job": job, "plan": plan}})["copyProgress"]["_0"]
            emit(worker, {"continueCopy": {"progress": cursor, "stop": False}})
            close(worker)
            for step, removed in enumerate((False, True, False)):
                worker = connect()
                request(worker, {"list": {"path": []}})
                result = request(worker, {"outcome": {"job": job}})["result"]["_0"]
                assert result["complete"] and not result["failures"] and len(result["saved"]) == 2, result
                assert result["copy"] == {"destination": ["Selects"], "removed": removed}, result
                for name, data in files.items():
                    assert (root / name).read_bytes() == data
                    output = root / "Selects" / name
                    if removed:
                        assert not output.exists()
                    else:
                        assert output.read_bytes() == data
                if step < 2:
                    previous, job = job, str(uuid.uuid4())
                    cursor = request(worker, {"undo": {"job": job, "previous": previous}})["copyProgress"]["_0"]
                    result = request(worker, {"continueCopy": {"progress": cursor, "stop": False}})["result"]["_0"]
                    assert result["complete"] and not result["failures"], result
                    close(worker)
            print("Verified worker-only copy, lost reply, Undo and Redo across restarts", sum(map(len, files.values())), "bytes.")

            def file_job(command):
                reply = request(worker, command)
                while "copyProgress" in reply:
                    reply = request(worker, {"continueCopy": {"progress": reply["copyProgress"]["_0"], "stop": False}})
                result = reply["result"]["_0"]
                assert result["complete"] and not result["failures"], result
                return result

            def locate(name):
                listing = request(worker, {"list": {"path": []}})["folder"]["_0"]
                row, = [p for p in listing["photos"] if p["files"][0]["name"] == name]
                return row

            duplicate = str(uuid.uuid4())
            duplicate_result = file_job({"beginDuplicate": {"job": duplicate, "targets": [version(locate(raw.name))]}})
            assert duplicate_result["copy"]["purpose"] == "duplicate"
            copied = locate("Pair copy" + raw.suffix)
            for name, data in files.items():
                assert (root / ("Pair copy" + Path(name).suffix)).read_bytes() == data
            rename = str(uuid.uuid4())
            start = request(worker, {"beginRename": {"job": rename, "targets": [
                {"photo": version(copied), "stem": "Delivered"}]}})["copyProgress"]["_0"]
            emit(worker, {"continueCopy": {"progress": start, "stop": False}})
            close(worker)
            worker = connect()
            moved = locate("Delivered" + raw.suffix)
            result = request(worker, {"outcome": {"job": rename}})["result"]["_0"]
            assert result["copy"]["purpose"] == "rename" and result["photos"][copied["id"]] == moved, result
            for name, data in files.items():
                assert (root / ("Delivered" + Path(name).suffix)).read_bytes() == data
                assert (root / name).read_bytes() == data
            undo = file_job({"undo": {"job": str(uuid.uuid4()), "previous": rename}})
            assert len(undo["saved"]) == 2
            restored = locate("Pair copy" + raw.suffix)
            assert len(restored["files"]) == 2
            undone = file_job({"undo": {"job": str(uuid.uuid4()), "previous": duplicate}})
            assert len(undone["saved"]) == 2
            for name, data in files.items():
                assert not (root / ("Pair copy" + Path(name).suffix)).exists()
                assert (root / name).read_bytes() == data
            print("Duplicated a Sony pair, recovered a lost Rename reply after restart and undid both operations.")

            removal = str(uuid.uuid4())
            trash = file_job({"beginTrash": {"job": removal, "targets": [version(locate(raw.name))]}})
            assert trash["copy"]["purpose"] == "trash" and set(trash["saved"]) == set(files)
            for name, data in files.items():
                assert not (root / name).exists()
                assert (root / (".slug-trash-" + removal.upper()) / name).read_bytes() == data
            close(worker)
            worker = connect()
            batches = request(worker, {"listTrash": {}})["trashBatches"]["_0"]
            assert len(batches) == 1 and batches[0]["id"].lower() == removal and batches[0]["files"] == len(files)
            back = file_job({"restoreTrash": {"job": str(uuid.uuid4()), "previous": removal}})
            assert back["copy"]["purpose"] == "restore" and set(back["saved"]) == set(files)
            assert not request(worker, {"listTrash": {}})["trashBatches"]["_0"]
            for name, data in files.items():
                assert (root / name).read_bytes() == data
            print("Recovered a complete Server Trash batch across worker restarts.", sum(map(len, files.values())), "bytes.")

            def folder_command(path, operation):
                return {"beginFolder": {"job": str(uuid.uuid4()), "source": path, "base": [], "operation": operation}}

            # Disconnect after staging one file. Only a complete folder may be
            # published, and the next session must know what reached disk.
            request(worker, {"list": {"path": []}})
            command = folder_command(["Selects"], {"duplicate": {}})
            cursor = request(worker, command)["copyProgress"]["_0"]
            reply = request(worker, {"continueCopy": {"progress": cursor, "stop": False}})
            assert "copyProgress" in reply and any(root.glob(".slug-folder-*")), reply
            close(worker)
            assert not (root / "Selects copy").exists() and not any(root.glob(".slug-folder-*"))
            worker = connect()
            stopped = request(worker, {"outcome": {"job": cursor["job"]}})["result"]["_0"]
            assert stopped["complete"] and stopped["stopped"] and not stopped["saved"], stopped
            print("Disconnected during Duplicate Folder. No staged or visible copy remained.")

            source = root / "Selects"
            (source / "Archive" / "Empty").mkdir(parents=True)
            (source / ".index").write_bytes(b"keep")
            request(worker, {"list": {"path": []}})
            duplicated = file_job(folder_command(["Selects"], {"duplicate": {}}))
            assert duplicated["folder"]["destination"] == ["Selects copy"]
            duplicate = root / "Selects copy"
            assert (duplicate / ".index").read_bytes() == b"keep"
            assert (duplicate / "Archive" / "Empty").is_dir()
            for name, data in files.items():
                assert (duplicate / name).read_bytes() == data
            request(worker, {"list": {"path": ["Selects copy", "Archive"]}})
            command = folder_command(["Selects copy"], {"rename": {"_0": "Finals"}})
            prepared = request(worker, command)["copyProgress"]["_0"]
            emit(worker, {"continueCopy": {"progress": prepared, "stop": False}})
            close(worker)
            worker = connect()
            renamed = request(worker, {"outcome": {"job": command["beginFolder"]["job"]}})["result"]["_0"]
            assert renamed["folder"]["opened"] == ["Finals", "Archive"] and renamed["complete"]
            request(worker, {"list": {"path": []}})
            parent = request(worker, {"copyParent": {"path": ["Selects"]}})["copyParent"]["_0"]
            move = file_job(folder_command(["Finals"], {"move": {"parent": parent["token"]}}))
            assert move["folder"]["destination"] == ["Selects", "Finals"]
            request(worker, {"list": {"path": ["Selects"]}})
            parked = file_job(folder_command(["Selects", "Finals"], {"trash": {}}))
            assert not (source / "Finals").exists()
            close(worker)
            worker = connect()
            request(worker, {"list": {"path": ["Selects"]}})
            batches = request(worker, {"listTrashWithFolders": {}})["trashBatches"]["_0"]
            assert any(b["id"] == parked["job"] and b["directory"] for b in batches)
            file_job({"restoreTrash": {"job": str(uuid.uuid4()), "previous": parked["job"]}})
            for name, data in files.items():
                assert (source / "Finals" / name).read_bytes() == data
                assert (source / name).read_bytes() == data
            assert (source / "Finals" / ".index").read_bytes() == b"keep"
            assert (source / "Finals" / "Archive" / "Empty").is_dir()
            print("Verified Duplicate Folder, a lost Rename reply, Move, Trash and Restore across worker restarts.")

            # A download proves nothing about the upload direction. Send
            # the real pair in bounded blocks through the worker protocol.
            inbox = root / "Inbox"
            inbox.mkdir()
            upload = {"Incoming" + raw.suffix: original, "Incoming.jpg": edited_jpeg}
            manifest = [{"name": name, "bytes": len(data), "modifiedNanoseconds": 1700000000123456000}
                        for name, data in upload.items()]

            def begin_incoming():
                request(worker, {"list": {"path": []}})
                command = {"beginUpload": {"job": str(uuid.uuid4()), "destination": ["Inbox"], "groups": [manifest]}}
                return request(worker, command)["copyProgress"]["_0"]

            def block(cursor, member, offset, data):
                checksum = base64.b64encode(hashlib.sha256(data).digest()).decode()
                reply = request(worker, {"uploadChunk": {"progress": cursor, "member": member, "offset": offset,
                                                          "data": base64.b64encode(data).decode(), "checksum": checksum}})
                assert "ok" in reply, reply

            size = 1024 * 1024
            cursor = begin_incoming()
            block(cursor, 0, 0, original[:size])
            close(worker)
            worker = connect()
            stopped = request(worker, {"outcome": {"job": cursor["job"]}})["result"]["_0"]
            assert stopped["complete"] and stopped["stopped"] and not stopped["saved"], stopped
            assert not list(inbox.iterdir())
            cursor = begin_incoming()
            for index, data in enumerate(upload.values()):
                for offset in range(0, len(data), size):
                    block(cursor, index, offset, data[offset:offset + size])
            assert all(p.name.startswith(".") for p in inbox.iterdir())
            emit(worker, {"continueCopy": {"progress": cursor, "stop": False}})
            close(worker)
            worker = connect()
            saved = request(worker, {"outcome": {"job": cursor["job"]}})["result"]["_0"]
            assert saved["complete"] and not saved["failures"] and len(saved["saved"]) == 2, saved
            request(worker, {"list": {"path": []}})
            assert sorted(p.name for p in inbox.iterdir()) == sorted(upload)
            for name, data in upload.items():
                assert (inbox / name).read_bytes() == data
            removed = file_job({"undo": {"job": str(uuid.uuid4()), "previous": cursor["job"]}})
            assert not any((inbox / name).exists() for name in upload)
            file_job({"undo": {"job": str(uuid.uuid4()), "previous": removed["job"]}})
            for name, data in upload.items():
                assert (inbox / name).read_bytes() == data
            print("Verified interrupted upload, lost final reply, Undo and Redo.", sum(map(len, upload.values())), "bytes.")


        finally:
            close(worker)
