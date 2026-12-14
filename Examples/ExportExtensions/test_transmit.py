"""Local Transmit tests. The simulated bridge has no application or server access."""
import importlib.util
import json
from pathlib import Path
from unittest.mock import Mock, patch
import shutil
import subprocess
import tempfile
import unittest
import uuid

base = Path(__file__).resolve().parent
package = (base.parent if base.name == "Tests" else base) / "Transmit"
spec = importlib.util.spec_from_file_location("transmit", package / "export.py")
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


def identifier():
    return str(uuid.uuid4()).upper()


class TransmitTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve() / identifier()
        self.root.mkdir()
        self.manifest = self.root / "manifest.json"
        self.result = self.root / "result.json"
        self.paths = []
        self.job = dict(protocolVersion=2, jobID=self.root.name, extensionIdentifier=module.IDENTIFIER,
                        destination="Fixture", options={}, captures=[])
        for name in ["Photo 1.jpg", "ñ $' &.JPG", "Three.jpeg"]:
            cid = identifier()
            path = Path("files") / cid / name
            local = self.root / path
            local.parent.mkdir(parents=True)
            local.write_bytes(b"\xff\xd8\xfffixture")
            self.paths.append(local)
            item = dict(path=str(path), kind="raster", byteCount=local.stat().st_size)
            self.job["captures"].append(dict(id=cid, files=[item]))
        self.manifest.write_text(json.dumps(self.job))

    def statuses(self):
        return [item["status"] for item in json.loads(self.result.read_bytes())["captures"]]

    def simulate(self, *events):
        calls = []
        handoffs = []

        def send(name, pin, paths, stop, subfolder):
            self.assertEqual(subfolder, self.job["options"].get("subfolder", ""))
            calls.append((name, pin))
            self.assertEqual(len(paths), len(self.paths))
            for copy, source in zip(map(Path, paths), self.paths):
                self.assertEqual(copy.parent.parent, Path("/tmp").resolve())
                self.assertEqual(copy.parent.stat().st_mode & 0o777, 0o700)
                self.assertEqual(copy.stat().st_mode & 0o777, 0o600)
                self.assertFalse(copy.samefile(source))
                self.assertEqual(copy.name, source.name)
                self.assertEqual(copy.read_bytes(), source.read_bytes())
                handoffs.append(copy.parent)
            yield from events

        self.manifest.write_text(json.dumps(self.job))
        module.export(self.manifest, self.result, send)
        self.assertTrue(all(not path.exists() for path in handoffs))
        return calls

    def test_favorite_pin_and_no_second_submission(self):
        pin = self.job["options"]["favoriteID"] = identifier()
        self.assertEqual(self.simulate("sending", "accepted", "sending", "accepted", "sending", "accepted", "done"),
                         [("Fixture", pin)])
        self.assertEqual(self.statuses(), ["accepted"] * 3)
        with self.assertRaises(FileExistsError):
            self.simulate()

    def add_members(self):
        self.job["options"]["subfolder"] = "Client A & B"
        for index, (ext, kind) in enumerate([(".ARW", "raw"), (".xmp", "xmp")], 1):
            path = self.paths[0].with_suffix(ext)
            path.write_bytes(kind.encode())
            self.paths.insert(index, path)
            self.job["captures"][0]["files"].append(dict(path=str(path.relative_to(self.root)),
                                                       kind=kind, byteCount=path.stat().st_size))

    def test_mixed_files_counted_as_one_capture(self):
        self.add_members()
        self.assertEqual(self.simulate(*(["sending", "accepted"] * 5 + ["done"])), [("Fixture", "")])
        self.assertEqual(self.statuses(), ["accepted"] * 3)

    def test_partial_capture_never_accepted(self):
        self.add_members()
        self.simulate("sending", "accepted", "stopped")
        self.assertEqual(self.statuses(), ["pending", "failed", "failed"])

    def test_unsafe_folder_never_connects(self):
        self.job["options"]["subfolder"] = "../other"
        self.assertEqual(self.simulate(), [])

    def test_preflight_entire_batch(self):
        self.paths[-1].unlink()
        self.assertEqual(self.simulate(), [])
        self.assertEqual(self.statuses(), ["failed"] * 3)

    def test_disallow_non_jpeg(self):
        self.paths[-1].write_bytes(b"non jpeg!!")
        self.assertEqual(self.simulate(), [])

    def test_duplicate_filenames(self):
        changed = self.paths[-1].rename(self.paths[-1].with_name("PHOTO 1.JPG"))
        self.job["captures"][-1]["files"][0]["path"] = str(changed.relative_to(self.root))
        self.assertEqual(self.simulate(), [])

    def test_stop_before_launch(self):
        (self.root / "stop").touch()
        self.assertEqual(self.simulate(), [])
        self.assertEqual(self.statuses(), [])

    def test_no_optimistic_receipt(self):
        self.simulate("sending", "accepted", "sending", "uncertain")
        self.assertEqual(self.statuses(), ["accepted", "pending", "failed"])

    def test_handoff_failure_does_not_contact_transmit(self):
        copies = []
        def fail(src, dst, length):
            copies.append(Path(dst.name))
            raise OSError("No space")

        with patch.object(module.shutil, "copyfileobj", side_effect=fail):
            self.assertEqual(self.simulate(), [])
        self.assertEqual(self.statuses(), ["failed"] * 3)
        self.assertIn("No photos sent", self.result.read_text())
        self.assertFalse(copies[0].parent.exists())

    def test_script_error_includes_code_for_single_photo(self):
        self.paths = self.paths[:1]
        self.job["captures"] = self.job["captures"][:1]
        self.simulate("sending", "error -1700")
        self.assertEqual(self.statuses(), ["pending"])
        self.assertIn("-1700", self.result.read_text())

    def test_unexpected_exit_after_send(self):
        self.simulate("sending")
        self.assertEqual(self.statuses(), ["pending", "failed", "failed"])

    def test_no_match(self):
        self.simulate("favorite")
        self.assertEqual(self.statuses(), ["failed"] * 3)

    def test_collision_in_remote_listing(self):
        self.simulate("collision")
        self.assertEqual(self.statuses(), ["failed"] * 3)

    def test_permission_check(self):
        stop = self.root / "stop"
        for code, state in [(0, "ready"), (-1743, "permission"), (-1744, "permission"), (-600, "permission")]:
            result = Mock(return_value=code)
            self.assertEqual(module.authorize(stop, 42, result), state)
            result.assert_called_once_with(42)

    @unittest.skipUnless(Path("/Applications/Transmit.app").is_dir() and shutil.which("osacompile"),
                         "Requires Transmit's local scripting dictionary")
    def test_compiled_upload_uses_transmit_conflict_mode(self):
        # Both constants decompile to 'ask'. Compile the actual bridge without running it.
        compiled = self.root / "transfer.scpt"
        subprocess.run(["/usr/bin/osacompile", "-o", compiled, module.SCRIPT], check=True, timeout=15)
        data = compiled.read_bytes()
        self.assertFalse(b"savoask " in data, "Cocoa's save option causes Transmit error -1700")
        self.assertTrue(b"resuaTRN" in data, "Expected Transmit's ask-on-duplicate option")

    def test_local_bridge(self):
        # Only use the input reader, status writer and control flow of the production script.
        # Replace both application handlers before invoking the disposable copy.
        copy = self.root / "offline"
        shutil.copytree(package, copy)
        script = copy / "transfer.applescript"
        source = script.read_text()
        fake = '''on readyForLookup(stopPath)
    return "42"
end readyForLookup
on openTarget(favName, pinnedID, leafNames, childName)
    if favName is not "Fixture" or item 1 of leafNames is not "Photo 1.jpg" then return "invalid"
    return {leafNames}
end openTarget
on sendImage(sessionInfo, filePath)
    if filePath does not start with "/private/tmp/FrameReview-Transmit-" then return "invalid"
    if not (current application's NSFileManager's defaultManager()'s isReadableFileAtPath:filePath) as boolean then return "invalid"
    my signalProgress("sending")
    return "accepted"
end sendImage

'''
        source = source[:source.index("on readyForLookup")] + fake + source[source.index("on signalProgress"):]
        self.assertNotIn("tell application", source)
        self.assertNotIn("Transmit.app", source)
        self.assertNotIn("launchApplication", source)
        script.write_text(source)
        bridge = copy / "export.py"
        code = bridge.read_text()
        code = code[:code.index("def check_permission")] + "def check_permission(pid):\n    return 0 if pid == 42 else -600\n\n" + code[code.index("def authorize"):]
        self.assertNotIn("AEDeterminePermissionToAutomateTarget", code)
        bridge.write_text(code)
        subprocess.run([copy / "export", self.manifest, self.result], timeout=15, check=True)
        self.assertEqual(self.statuses(), ["accepted"] * 3)
        self.assertEqual([row["outputIdentifier"] for row in json.loads(self.result.read_bytes())["captures"]],
                         [path.name for path in self.paths])
