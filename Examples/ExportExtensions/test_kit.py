"""Run inside the extracted kit or build a fresh kit from the repository."""
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


class KitTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        if Path(__file__).parent.name == "Tests":
            self.kit = Path(__file__).resolve().parents[1]
        else:
            builder = Path(__file__).resolve().parents[2] / "tools/build_export_plugin_kit.py"
            subprocess.run([sys.executable, "-B", builder, self.root], check=True)
            subprocess.run(["/usr/bin/ditto", "-x", "-k", self.root / "Export-Plugin-Kit.zip", self.root], check=True)
            self.kit = self.root / "Export Plugin Kit"

    def test_packages_and_invalid_declaration(self):
        validator = [sys.executable, "-B", self.kit / "validate.py"]
        subprocess.run(validator + ["OpenInApplication", "OpenWebsite", "ExampleUploader", "CaptureOne",
                                    "LocalFolder", "Transmit", "WPMediaUploader", "Nextcloud", "SFTP"],
                       cwd=self.kit, check=True)
        website = self.root / "Website"
        shutil.copytree(self.kit / "OpenWebsite", website)
        declaration = website / "extension.json"
        browser_package = json.loads(declaration.read_text())
        browser_package["presets"][0]["url"] = "file:///tmp/submit"
        declaration.write_text(json.dumps(browser_package))
        self.assertNotEqual(subprocess.run(validator + [website], capture_output=True).returncode, 0)
        altered = self.root / "Altered"
        shutil.copytree(self.kit / "CaptureOne", altered)
        (altered / "export").write_text("unused")
        result = subprocess.run(validator + [altered], capture_output=True)
        self.assertNotEqual(result.returncode, 0)
        for schema in ("extension", "manifest", "result"):
            self.assertIn("$schema", json.loads((self.kit / "Schemas" / (schema + ".schema.json")).read_text()))

    def test_application_modes_require_a_user_chosen_folder(self):
        package = self.root / "ApplicationTest"
        shutil.copytree(self.kit / "OpenInApplication", package)
        declaration = package / "extension.json"
        original = json.loads(declaration.read_text())
        self.assertEqual([preset["mode"] for preset in original["presets"]], ["openInPlace", "moveAndOpen"])
        for change in ({"mode": "unrecognized"}, {"folder": "/tmp"}, {"app": "Any.app"}):
            with self.subTest(change=change):
                preset = dict(original["presets"][1], **change)
                declaration.write_text(json.dumps(dict(original, presets=[preset])))
                result = subprocess.run([sys.executable, "-B", self.kit / "validate.py", declaration.parent], capture_output=True)
                self.assertNotEqual(result.returncode, 0)

    def test_bad_options_and_metadata_requests_are_rejected(self):
        package = self.root / "Delivery"
        shutil.copytree(self.kit / "ExampleUploader", package)
        declaration = package / "extension.json"
        original = json.loads(declaration.read_text())
        for change in ({"requestedFields": ["folder", "folder"]},
                       {"requestedFields": ["unknown"]},
                       {"requestedFields": ["folder"], "protocolVersion": 1},
                       {"options": [{"key": "album", "label": "Album", "kind": "text", "required": "true"}]},
                       {"options": [{"key": "album", "label": "Album", "kind": "text", "required": True, "defaultValue": " "}]}):
            with self.subTest(change=change):
                declaration.write_text(json.dumps(dict(original, **change)))
                result = subprocess.run([sys.executable, "-B", self.kit / "validate.py", package], capture_output=True)
                self.assertNotEqual(result.returncode, 0)

    def test_dry_run(self):
        job = self.root / "Example"
        shutil.copytree(self.kit / "Sample Jobs/Dry Run", job)
        out = job / "result.json"
        command = [self.kit / "ExampleUploader/export", job / "manifest.json", out]
        subprocess.run(command, cwd=job, check=True, timeout=15)
        result = json.loads(out.read_text())
        self.assertEqual(result["protocolVersion"], 2)
        self.assertEqual(result["captures"][0]["status"], "pending")
        self.assertNotIn("shareURL", result)
        self.assertNotEqual(subprocess.run(command, cwd=job, capture_output=True).returncode, 0)
        self.assertEqual(json.loads(out.read_text()), result)
