"""Verify automatic writer handoff with real worker processes and open SSH-style pipes."""
import argparse
from contextlib import ExitStack
import json
import runpy
import os
from pathlib import Path
import struct
import subprocess
import tempfile
import time

greeting = runpy.run_path(str(Path(__file__).resolve().parents[1] / "slug-server/release.py"))["greeting"]


def call(process, command):
    message = json.dumps(command).encode()
    process.stdin.write(struct.pack(">I", len(message)) + message)
    process.stdin.flush()
    size, = struct.unpack(">I", process.stdout.read(4))
    assert 0 < size <= 32 << 20
    reply = json.loads(process.stdout.read(size))
    assert "failure" not in reply, reply
    return reply


def check(base, worker):
    photos, state = base / "Photos", base / "receipts"
    photos.mkdir(mode=0o700)
    state.mkdir(mode=0o700)
    pin = f"{photos.stat().st_dev}:{photos.stat().st_ino}"
    if worker.startswith("sha256:"):
        args = ["docker", "run", "--rm", "-i", "--pull=never", "--network=none", "--read-only",
                "--cap-drop=ALL", "--security-opt=no-new-privileges", f"--user={os.getuid()}:{os.getgid()}",
                "--tmpfs=/tmp", "--mount", f"type=bind,source={photos},target=/Photos",
                "--mount", f"type=bind,source={state},target=/receipts", worker, "/Photos", pin, "/receipts"]
    else:
        args = [worker, photos, pin, state]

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
    parser.add_argument("worker", help="slug-server executable path or local Docker image ID")
    args = parser.parse_args()
    if not __debug__:
        raise SystemExit("Run with Python assertions enabled.")
    with tempfile.TemporaryDirectory(dir=os.environ["SLUG_TEST_ROOT"]) as stage:
        check(Path(stage), args.worker)
