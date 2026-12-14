"""Run with python3 -m unittest discover -s Examples/ExportExtensions/LocalFolder."""

import fcntl
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
import uuid


EXAMPLE = Path(__file__).resolve().parent


class LocalFolderPerformerTests(unittest.TestCase):
    def setUp(self):
        workspace = tempfile.TemporaryDirectory()
        self.addCleanup(workspace.cleanup)
        self.root = Path(workspace.name).resolve()
        self.job = self.root / "job"
        self.job.mkdir()
        self.output = self.root / "Chosen Folder"
        self.output.mkdir()
        self.manifest = self.job / "manifest.json"
        self.result = self.job / "result.json"
        self.job_id = str(uuid.uuid4())
        self.document = {
            "protocolVersion": 1,
            "jobID": self.job_id.upper(),
            "extensionIdentifier": "org.framereview.local-folder",
            "destination": str(self.output),
            "options": {},
            "captures": [],
        }

    def prepare(self, *files):
        identifier = str(uuid.uuid4()).upper()
        directory = self.job / "files" / identifier
        directory.mkdir(parents=True)
        entries = []
        for name, kind, content in files:
            (directory / name).write_bytes(content)
            entries.append({"path": f"files/{identifier}/{name}", "kind": kind, "byteCount": len(content)})
        self.document["captures"].append({"id": identifier, "files": entries})
        return identifier, directory, self.output / self.job_id / identifier.lower()

    def invoke(self, success=True):
        self.manifest.write_text(json.dumps(self.document), encoding="utf-8")
        process = subprocess.run(
            [sys.executable, str(EXAMPLE / "export.py"), str(self.manifest), str(self.result)],
            cwd=self.root, capture_output=True, text=True, timeout=10, check=False,
        )
        if success:
            self.assertEqual(process.returncode, 0, process.stderr)
            result = json.loads(self.result.read_text(encoding="utf-8"))
            for key in ("protocolVersion", "jobID", "extensionIdentifier"):
                self.assertEqual(result[key], self.document[key])
            return result["captures"]
        self.assertEqual(process.returncode, 1, process.stderr)
        return process.stderr

    def test_flat_output_uses_resolved_destination_once(self):
        self.document["protocolVersion"] = 2
        self.prepare(("Frame.ARW", "raw", b"RAW"), ("Frame.xmp", "xmp", b"XMP"))
        self.assertEqual([r["status"] for r in self.invoke()], ["accepted"])
        self.assertEqual({f.name: f.read_bytes() for f in self.output.iterdir()}, {"Frame.ARW": b"RAW", "Frame.xmp": b"XMP"})
        self.invoke(success=False)

    def test_flat_output_stops_before_any_write_on_collision(self):
        self.document["protocolVersion"] = 2
        self.prepare(("First.jpg", "raster", b"jpg"))
        self.prepare(("Last.xmp", "xmp", b"xmp"))
        (self.output / "LAST.xmp").write_bytes(b"old")
        self.assertEqual([r["status"] for r in self.invoke()], ["failed", "failed"])
        self.assertEqual({f.name: f.read_bytes() for f in self.output.iterdir()}, {"LAST.xmp": b"old"})

    def test_descriptor_matches_contract(self):
        descriptor = json.loads((EXAMPLE / "extension.json").read_text(encoding="utf-8"))
        self.assertEqual(descriptor, {
            "protocolVersion": 2,
            "identifier": self.document["extensionIdentifier"],
            "displayName": "Local Folder",
            "destinationKind": "folder",
            "destinationLabel": "Folder",
            "defaultFileTypes": ["jpeg"],
            "acceptedFileKinds": ["raw", "raster", "xmp", "adjustment", "audio"],
            "options": [],
        })

    @unittest.skipUnless(sys.platform == "darwin", "The native launcher uses macOS developer tools.")
    def test_native_launcher_uses_system_python_with_no_path_lookup(self):
        developer_tools = subprocess.run(["/usr/bin/xcode-select", "-p"], capture_output=True, timeout=10, check=False)
        if developer_tools.returncode != 0:
            self.skipTest("Xcode or the Command Line Tools are required for /usr/bin/python3.")
        identifier, _, destination = self.prepare(("Frame With Spaces.jpg", "raster", b"JPEG"))
        self.manifest.write_text(json.dumps(self.document), encoding="utf-8")
        process = subprocess.run(
            [str(EXAMPLE / "export"), str(self.manifest), str(self.result)],
            env=dict(os.environ, PATH="/nonexistent"), cwd=self.root, capture_output=True,
            text=True, timeout=10, check=False,
        )
        self.assertEqual(process.returncode, 0, process.stderr)
        receipt = json.loads(self.result.read_text(encoding="utf-8"))
        self.assertEqual(receipt["captures"][0]["id"], identifier)
        self.assertEqual(receipt["captures"][0]["status"], "accepted")
        self.assertEqual((destination / "Frame With Spaces.jpg").read_bytes(), b"JPEG")

    def test_repeated_process_keeps_all_verified_outputs(self):
        files = (
            ("20261104_Slug 001.ARW", "raw", b"raw" * 500_000),
            ("20261104_Slug 001.jpg", "raster", b"JPEG"),
            ("20261104_Slug 001.xmp", "xmp", b"XMP caption"),
            ("20261104_Slug 001.acr", "adjustment", b"adjustment"),
            ("20261104_Slug 001.wav", "audio", b""),
        )
        identifier, prepared, destination = self.prepare(*files)
        expected = [{"id": identifier, "status": "accepted",
                     "outputIdentifier": f"{self.job_id}/{identifier.lower()}"}]
        self.assertEqual(self.invoke(), expected)
        published = {name: (destination / name).stat() for name, _, _ in files}
        self.assertEqual(self.invoke(), expected)
        for name, _, content in files:
            output = destination / name
            self.assertEqual(output.read_bytes(), content)
            self.assertEqual((prepared / name).read_bytes(), content)
            self.assertEqual(output.stat().st_ino, published[name].st_ino)
            self.assertEqual(output.stat().st_mtime_ns, published[name].st_mtime_ns)
            self.assertNotEqual(output.stat().st_ino, (prepared / name).stat().st_ino)
        self.assertEqual({path.name for path in destination.iterdir()}, set(published))

    def test_partial_conflict_leaves_existing_bytes_and_can_finish_on_repeat(self):
        first, _, first_output = self.prepare(("Frame One.jpg", "raster", b"FIRST"))
        second, _, second_output = self.prepare(
            ("Frame Two.arw", "raw", b"RAW"), ("Frame Two.xmp", "xmp", b"NEW"),
        )
        third, _, third_output = self.prepare(("Frame Three.jpg", "raster", b"THIRD"))
        second_output.mkdir(parents=True)
        conflict = second_output / "Frame Two.xmp"
        conflict.write_bytes(b"OLD")  # A same-size mismatch needs a content check.
        outcomes = self.invoke()
        self.assertEqual([(item["id"], item["status"]) for item in outcomes],
                         [(first, "accepted"), (second, "failed"), (third, "pending")])
        self.assertIn("Frame Two.xmp", outcomes[1]["message"])
        self.assertEqual(conflict.read_bytes(), b"OLD")
        self.assertEqual((first_output / "Frame One.jpg").read_bytes(), b"FIRST")
        finished_raw = second_output / "Frame Two.arw"
        self.assertEqual(finished_raw.read_bytes(), b"RAW")
        self.assertFalse(third_output.exists())
        self.assertEqual({path.name for path in second_output.iterdir()}, {"Frame Two.arw", "Frame Two.xmp"})
        raw_inode = finished_raw.stat().st_ino
        conflict.unlink()
        self.assertEqual([item["status"] for item in self.invoke()], ["accepted", "accepted", "accepted"])
        self.assertEqual(conflict.read_bytes(), b"NEW")
        self.assertEqual(finished_raw.stat().st_ino, raw_inode)

    def test_moved_delivery_is_not_recreated_while_a_failed_capture_is_retried(self):
        first, first_prepared, first_output = self.prepare(("One.jpg", "raster", b"FIRST"))
        second, _, second_output = self.prepare(("Two.jpg", "raster", b"SECOND"))
        second_output.mkdir(parents=True)
        conflict = second_output / "Two.jpg"
        conflict.write_bytes(b"CONFLICT")
        first_result = self.invoke()
        self.assertEqual([(item["id"], item["status"]) for item in first_result], [(first, "accepted"), (second, "failed")])

        moved = self.root / "Moved Delivery"
        first_output.rename(moved)
        shutil.rmtree(first_prepared)
        conflict.unlink()
        repeated = self.invoke()

        self.assertEqual(repeated[0], first_result[0])
        self.assertEqual(repeated[1]["status"], "accepted")
        self.assertFalse(first_output.exists())
        self.assertEqual((moved / "One.jpg").read_bytes(), b"FIRST")
        self.assertEqual(conflict.read_bytes(), b"SECOND")

    def test_completed_receipt_survives_reclaimed_staging_and_removed_delivery(self):
        _, _, destination = self.prepare(("One.jpg", "raster", b"FIRST"))
        accepted = self.invoke()
        self.assertEqual(accepted[0]["status"], "accepted")
        shutil.rmtree(self.job / "files")
        shutil.rmtree(destination)

        self.assertEqual(self.invoke(), accepted)
        self.assertFalse(destination.exists())
        self.assertFalse((self.job / "files").exists())

    def test_destination_open_failure_keeps_preceding_accepted_receipt(self):
        first, _, first_output = self.prepare(("One.jpg", "raster", b"FIRST"))
        second, _, second_output = self.prepare(("Two.jpg", "raster", b"SECOND"))
        second_output.mkdir(parents=True)
        (second_output / "Two.jpg").write_bytes(b"CONFLICT")
        initial = self.invoke()
        self.assertEqual([(item["id"], item["status"]) for item in initial], [(first, "accepted"), (second, "failed")])
        moved = self.root / "Unplugged Destination"
        self.output.rename(moved)

        repeated = self.invoke()

        self.assertEqual(repeated[0], initial[0])
        self.assertEqual((repeated[1]["id"], repeated[1]["status"]), (second, "failed"))
        self.assertIn(str(self.output), repeated[1]["message"])
        self.assertEqual((moved / first_output.relative_to(self.output) / "One.jpg").read_bytes(), b"FIRST")
        self.assertFalse(self.output.exists())

    def test_malformed_previous_receipt_blocks_all_output(self):
        first, _, _ = self.prepare(("One.jpg", "raster", b"FIRST"))
        second, _, _ = self.prepare(("Two.jpg", "raster", b"SECOND"))
        receipt = {key: self.document[key] for key in ("protocolVersion", "jobID", "extensionIdentifier")}
        accepted = {"id": first, "status": "accepted", "outputIdentifier": f"{self.job_id}/{first.lower()}"}
        receipt["captures"] = [accepted]
        variants = [
            dict(receipt, protocolVersion=True),
            dict(receipt, jobID=str(uuid.uuid4())),
            dict(receipt, extensionIdentifier="org.example.other"),
            dict(receipt, captures=[accepted, {"id": first.lower(), "status": "failed"}]),
            dict(receipt, captures=[accepted, {"id": str(uuid.uuid4()), "status": "pending"}]),
            dict(receipt, captures=[accepted, {"id": second, "status": "unknown"}]),
            dict(receipt, captures=[accepted, {"id": second, "status": "pending", "message": 1}]),
            dict(receipt, captures=[dict(accepted, outputIdentifier="../different")]),
        ]
        for invalid in variants:
            with self.subTest(receipt=invalid):
                bytes_before = json.dumps(invalid).encode("utf-8")
                self.result.write_bytes(bytes_before)
                self.assertIn("result", self.invoke(success=False))
                self.assertEqual(self.result.read_bytes(), bytes_before)
                self.assertEqual(list(self.output.iterdir()), [])

    def test_stop_before_first_capture_reports_pending_without_writing_destination(self):
        first, _, _ = self.prepare(("One.jpg", "raster", b"FIRST"))
        second, _, _ = self.prepare(("Two.jpg", "raster", b"SECOND"))
        (self.job / "stop").touch()

        self.assertEqual(self.invoke(), [{"id": first, "status": "pending"}, {"id": second, "status": "pending"}])
        self.assertEqual(list(self.output.iterdir()), [])

    def test_stop_retains_accepted_receipts_when_repeating_a_partial_job(self):
        first, _, first_output = self.prepare(("One.jpg", "raster", b"FIRST"))
        second, _, second_output = self.prepare(("Two.jpg", "raster", b"SECOND"))
        second_output.mkdir(parents=True)
        conflict = second_output / "Two.jpg"
        conflict.write_bytes(b"CONFLICT")
        initial = self.invoke()
        self.assertEqual([(item["id"], item["status"]) for item in initial], [(first, "accepted"), (second, "failed")])
        first_inode = (first_output / "One.jpg").stat().st_ino
        (self.job / "stop").touch()

        self.assertEqual(self.invoke(), [initial[0], {"id": second, "status": "pending"}])
        self.assertEqual((first_output / "One.jpg").stat().st_ino, first_inode)
        self.assertEqual(conflict.read_bytes(), b"CONFLICT")

    def test_symlink_cannot_grant_access_to_unprepared_or_existing_destination_file(self):
        _, prepared, first_output = self.prepare(("One.jpg", "raster", b"PRIVATE"))
        _, _, second_output = self.prepare(("Two.jpg", "raster", b"PRIVATE"))
        outside = self.root / "Private.jpg"
        outside.write_bytes(b"PRIVATE")
        (prepared / "One.jpg").unlink()
        (prepared / "One.jpg").symlink_to(outside)
        second_output.mkdir(parents=True)
        (second_output / "Two.jpg").symlink_to(outside)
        self.assertEqual([item["status"] for item in self.invoke()], ["failed", "pending"])
        self.assertFalse((first_output / "One.jpg").exists())
        self.assertTrue((second_output / "Two.jpg").is_symlink())
        self.assertEqual(outside.read_bytes(), b"PRIVATE")

    def test_unsupported_version_and_traversal_fail_before_any_writes(self):
        self.prepare(("One.jpg", "raster", b"JPEG"))
        identifier, _, _ = self.prepare(("Two.jpg", "raster", b"JPEG"))
        self.document["protocolVersion"] = 3
        self.assertIn("v1 or v2 Local Folder manifest", self.invoke(success=False))
        self.document["protocolVersion"] = 1
        self.document["captures"][1]["files"][0]["path"] = f"files/{identifier}/../Two.jpg"
        self.assertIn("Prepared paths", self.invoke(success=False))
        self.assertFalse(self.result.exists())
        self.assertEqual(list(self.output.iterdir()), [])

    def test_unrelated_result_file_is_not_overwritten(self):
        self.prepare(("One.jpg", "raster", b"JPEG"))
        self.result.write_text('{"other":"data"}', encoding="utf-8")
        self.assertIn("already holds another file", self.invoke(success=False))
        self.assertEqual(self.result.read_text(encoding="utf-8"), '{"other":"data"}')
        self.assertEqual(list(self.output.iterdir()), [])

    def test_a_second_runner_for_the_same_job_is_refused(self):
        self.prepare(("One.jpg", "raster", b"JPEG"))
        descriptor = os.open(self.job, os.O_RDONLY | os.O_DIRECTORY)
        try:
            fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.assertIn("already running", self.invoke(success=False))
        finally:
            os.close(descriptor)
        self.assertFalse(self.result.exists())
        self.assertEqual(list(self.output.iterdir()), [])

    def test_symlink_destination_root_is_not_used(self):
        self.prepare(("One.jpg", "raster", b"JPEG"))
        alias = self.root / "Unapproved Alias"
        alias.symlink_to(self.output, target_is_directory=True)
        self.document["destination"] = str(alias) + "/"
        self.assertEqual([item["status"] for item in self.invoke()], ["failed"])
        self.assertEqual(list(self.output.iterdir()), [])


if __name__ == "__main__":
    unittest.main()
