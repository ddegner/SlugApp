"""Verify automatic writer handoff with real worker processes and open SSH-style pipes."""
import argparse
from contextlib import ExitStack
import runpy
import os
from pathlib import Path
import subprocess
import tempfile
import time

client = runpy.run_path(str(Path(__file__).with_name("test-client.py")))
greeting = client["greeting"]
call = client["checked"]


def check(base, worker):
    photos, state = base / "Photos", base / "receipts"
    photos.mkdir(mode=0o700)
    state.mkdir(mode=0o700)
    args = client["worker_command"](worker, photos, state)

    with ExitStack() as stack:
        def connect(writable):
            process = stack.enter_context(subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                                           stderr=subprocess.PIPE))
            hello = call(process, {"hello": greeting})["hello"]["_0"]
            assert hello["writable"] is writable, hello
            call(process, {"list": {"path": []}})
            return process

        owner = connect(True)
        start = time.monotonic()
        waiting = connect(False)
        parked = connect(False)
        watch = {"watch": {"path": [], "priority": [], "requestWriteAccess": True}}
        # Simulate a broken network without ever closing the writer's stdin.
        while owner.poll() is None:
            elapsed = time.monotonic() - start
            assert elapsed < 75, "Silent writer did not exit"
            assert "ok" in call(parked, {"ping": {}})
            if elapsed < 55:
                assert "unchanged" in call(waiting, watch)
            else:
                assert "ok" in call(waiting, {"ping": {}})
            time.sleep(2)
        elapsed = time.monotonic() - start
        assert elapsed >= 59 and b"timed out" in owner.stderr.read(), elapsed
        assert "unchanged" in call(parked, {"watch": {"path": [], "priority": []}})
        assert "writeAccess" in call(waiting, watch)
        assert "unchanged" in call(parked, watch)
        connect(False)
        print(f"Silent writer expired after {elapsed:.1f}s. Exactly one waiting session acquired write access.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("worker", help="slug-server executable path or local rootless Podman image ID")
    args = parser.parse_args()
    if not __debug__:
        raise SystemExit("Run with Python assertions enabled.")
    with tempfile.TemporaryDirectory(dir=os.environ["SLUG_TEST_ROOT"]) as stage:
        check(Path(stage), args.worker)
