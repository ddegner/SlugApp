"""Exercise the real Mac runners without compiling Slug."""
from pathlib import Path
import select
import subprocess
import tempfile
import unittest


RUNNERS = Path(__file__).resolve().parent


class BuildLockTests(unittest.TestCase):
    def test_builds_wait_across_disposable_roots(self):
        with tempfile.TemporaryDirectory(prefix="Slug-Build-Check.", dir="/private/tmp") as directory:
            stage = Path(directory)
            env = dict(HOME=directory, TMPDIR=directory, PATH=f"{stage}:/usr/bin:/bin:/usr/sbin:/sbin")
            swift = stage / "swift"
            swift.write_text("""#!/bin/bash
echo "$TMPDIR"
read -r outcome
touch "$FINISHED"
if [[ "$outcome" == stop ]]; then kill -TERM "$$"; fi
exit "$outcome"
""")
            xcode = stage / "xcodebuild"
            xcode.write_text('#!/bin/bash\n[[ -f "$FINISHED" ]] || exit 1\necho "$TMPDIR"\n')
            for command in (swift, xcode):
                command.chmod(0o700)

            for outcome, status in (("0", 0), ("23", 23), ("stop", 143)):
                env["FINISHED"] = str(stage / outcome)
                with self.subTest(outcome=outcome), subprocess.Popen(
                    [RUNNERS / "run-tests.sh"], env=env, text=True,
                    stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                ) as first:
                    swift_root = Path(first.stdout.readline().strip())
                    self.assertTrue(swift_root.name.startswith("Slug-Tests."))
                    with subprocess.Popen(
                        [RUNNERS / "run-ui-tests.sh"], env=env, text=True,
                        stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                    ) as second:
                        # The waiting message proves the UI runner reached the lock.
                        # Release the first command even if the second skipped the lock.
                        ready, _, _ = select.select([second.stdout], [], [], 10)
                        message = second.stdout.readline() if ready else ""
                        first.communicate(outcome + "\n", timeout=10)
                        output, _ = second.communicate(timeout=10)
                        self.assertIn("Waiting for another Slug build", message)
                        self.assertEqual(first.returncode, status)
                        self.assertEqual(second.returncode, 0, output)
                        ui_root = Path(output.strip())
                        self.assertTrue(ui_root.name.startswith("Slug-UI."))
                        self.assertFalse(swift_root.exists())
                        self.assertFalse(ui_root.exists())


if __name__ == "__main__":
    unittest.main()
