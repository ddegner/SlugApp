"""Run the exact starter that the app copies to the clipboard, using disposable files."""
import json
from pathlib import Path
import re
import subprocess
import tempfile
import unittest


class PluginGuideTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        guide = (Path(__file__).resolve().parents[2] / "Sources/FrameReviewCore/Resources/ExportPluginGuide.md").read_text()
        native, descriptor, self.job, _ = [json.loads(part) for part in re.findall(r"```json\n(.*?)\n```", guide, re.S)]
        self.assertEqual(native["action"], "captureOneCatalog")
        self.assertEqual(descriptor["identifier"], self.job["extensionIdentifier"])
        self.export = self.root / "export"
        self.export.write_text(re.search(r"```python\n(.*?)\n```", guide, re.S).group(1) + "\n")
        self.export.chmod(0o755)
        self.manifest = self.root / "manifest.json"
        self.result = self.root / "result.json"
        self.manifest.write_text(json.dumps(self.job))
        self.photo = self.root / self.job["captures"][0]["files"][0]["path"]
        self.photo.parent.mkdir(parents=True)
        self.photo.write_bytes(b"test")

    def run_plugin(self, success=True):
        process = subprocess.run([self.export, self.manifest, self.result], cwd=self.root,
                                 capture_output=True, timeout=15)
        self.assertEqual(process.returncode == 0, success, process.stderr)
        return json.loads(self.result.read_text())

    def test_starter_does_not_claim_an_upload_or_replace_a_receipt(self):
        receipt = self.run_plugin()
        self.assertEqual(receipt["jobID"], self.job["jobID"])
        self.assertEqual(receipt["captures"][0]["status"], "pending")
        self.assertEqual(receipt, self.run_plugin(success=False))
        self.assertEqual(self.photo.read_bytes(), b"test")

    def test_bad_size(self):
        self.photo.write_bytes(b"changed")
        self.assertEqual(self.run_plugin()["captures"][0]["status"], "failed")

    def test_stop(self):
        (self.root / "stop").touch()
        self.assertEqual(self.run_plugin()["captures"], [])
