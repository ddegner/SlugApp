"""Run with python3 -m unittest discover -s Examples/ExportExtensions/LocalFolder."""

import fcntl
import json
import os
from pathlib import Path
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

    def test_descriptor_matches_contract(self):
        descriptor = json.loads((EXAMPLE / "extension.json").read_text(encoding="utf-8"))
        self.assertEqual(descriptor, {
            "protocolVersion": 1,
            "identifier": self.document["extensionIdentifier"],
            "displayName": "Local Folder",
            "destinationLabel": "Folder",
            "acceptedFileKinds": ["raw", "raster", "xmp", "adjustment", "audio"],
            "options": [],
        })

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
        second_output.mkdir(parents=True)
        conflict = second_output / "Frame Two.xmp"
        conflict.write_bytes(b"OLD")  # A same-size mismatch needs a content check.
        outcomes = self.invoke()
        self.assertEqual([(item["id"], item["status"]) for item in outcomes],
                         [(first, "accepted"), (second, "failed")])
        self.assertIn("Frame Two.xmp", outcomes[1]["message"])
        self.assertEqual(conflict.read_bytes(), b"OLD")
        self.assertEqual((first_output / "Frame One.jpg").read_bytes(), b"FIRST")
        finished_raw = second_output / "Frame Two.arw"
        self.assertEqual(finished_raw.read_bytes(), b"RAW")
        raw_inode = finished_raw.stat().st_ino
        conflict.unlink()
        self.assertEqual([item["status"] for item in self.invoke()], ["accepted", "accepted"])
        self.assertEqual(conflict.read_bytes(), b"NEW")
        self.assertEqual(finished_raw.stat().st_ino, raw_inode)

    def test_symlink_cannot_grant_access_to_unprepared_or_existing_destination_file(self):
        _, prepared, first_output = self.prepare(("One.jpg", "raster", b"PRIVATE"))
        _, _, second_output = self.prepare(("Two.jpg", "raster", b"PRIVATE"))
        outside = self.root / "Private.jpg"
        outside.write_bytes(b"PRIVATE")
        (prepared / "One.jpg").unlink()
        (prepared / "One.jpg").symlink_to(outside)
        second_output.mkdir(parents=True)
        (second_output / "Two.jpg").symlink_to(outside)
        self.assertEqual([item["status"] for item in self.invoke()], ["failed", "failed"])
        self.assertFalse((first_output / "One.jpg").exists())
        self.assertTrue((second_output / "Two.jpg").is_symlink())
        self.assertEqual(outside.read_bytes(), b"PRIVATE")

    def test_unsupported_version_and_traversal_fail_before_any_writes(self):
        self.prepare(("One.jpg", "raster", b"JPEG"))
        identifier, _, _ = self.prepare(("Two.jpg", "raster", b"JPEG"))
        self.document["protocolVersion"] = 2
        self.assertIn("v1 Local Folder manifest", self.invoke(success=False))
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
