"""Exercise the publisher without contacting GitHub or signing a release."""
import io
import json
from pathlib import Path
import runpy
import subprocess
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch


publish = runpy.run_path(str(Path(__file__).resolve().parents[1] / "publish-release.py"))["publish"]


class DraftVisibilityTests(unittest.TestCase):
    def setUp(self):
        self.args = SimpleNamespace(tag="v1.0.1", target="target", notes_file=None, prerelease=False, draft=True)
        self.release = dict(tag_name=self.args.tag, target_commitish=self.args.target, draft=True, prerelease=False,
                            id=1, assets=[], html_url="https://example.org/releases/1")
        self.gh = Mock()
        self.clock = Mock()
        self.messages = io.StringIO()

    def run_publisher(self, *responses):
        self.gh.side_effect = [json.dumps([r]) if isinstance(r, list) else r for r in responses]
        with patch.dict(publish.__globals__, gh=self.gh, time=self.clock), \
                patch("sys.stderr", self.messages), patch("sys.stdout", io.StringIO()):
            publish(self.args, {}, Path("."))

    def creations(self):
        return sum(call.args[:2] == ("release", "create") for call in self.gh.call_args_list)

    def test_delayed_listing_then_resume(self):
        self.run_publisher([], "created", [], [], [self.release])
        self.assertEqual(self.creations(), 1)
        self.assertEqual([c.args[0] for c in self.clock.sleep.call_args_list], [1, 2])
        self.assertEqual(self.messages.getvalue().count("Checking again"), 2)
        self.run_publisher([self.release])
        self.assertEqual(self.creations(), 1)

    def test_missing_draft_stops(self):
        with self.assertRaisesRegex(ValueError, "No second draft"):
            self.run_publisher([], "created", [], [], [], [])
        self.assertEqual(self.creations(), 1)
        self.assertEqual([c.args[0] for c in self.clock.sleep.call_args_list], [1, 2, 4])

    def test_api_or_create_error_is_final(self):
        failure = subprocess.CalledProcessError(1, "gh")
        for calls in ([failure], [[], failure], [[], "created", failure]):
            with self.subTest(calls=len(calls)), self.assertRaises(subprocess.CalledProcessError):
                self.run_publisher(*calls)
        self.clock.sleep.assert_not_called()

    def test_conflicting_releases_stop_immediately(self):
        for releases, message in (([self.release] * 2, "More than one"),
                                  ([dict(self.release, draft=False)], "already public"),
                                  ([dict(self.release, target_commitish="different")], "tag target"),
                                  ([dict(self.release, prerelease=True)], "prerelease setting")):
            with self.subTest(message=message), self.assertRaisesRegex(ValueError, message):
                self.run_publisher([], "created", releases)
        self.clock.sleep.assert_not_called()


if __name__ == "__main__":
    unittest.main()
