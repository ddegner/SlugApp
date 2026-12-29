"""Use the same framed commands for Mac, rootless Podman and loopback SSH tests."""
import json
import os
from pathlib import Path
import runpy
import struct
import subprocess

greeting = runpy.run_path(str(Path(__file__).with_name("release.py")))["greeting"]


def invocation(worker, photos, state=None, shared=None):
    args, folder = [worker], photos
    if str(worker).startswith("sha256:"):
        folder = "/Photos"
        args = ["podman", "--remote=false", "run", "--rm", "-i", "--pull=never", "--network=none", "--read-only",
                "--cap-drop=ALL", "--security-opt=no-new-privileges", "--userns=keep-id", "--group-add=keep-groups",
                f"--user={os.getuid()}:{os.getgid()}", "--tmpfs=/tmp:mode=1777",
                "--mount", f"type=bind,source={photos},target=/Photos,bind-nonrecursive"]
        if state is not None:
            args += ["--mount", f"type=bind,source={state},target=/receipts,bind-nonrecursive"]
            state = "/receipts"
        if shared is not None:
            args += ["--env", f"SLUG_SHARED_ARCHIVE={int(shared)}"]
        args.append(worker.removeprefix("sha256:"))
    return args, folder, state


def folder_id(worker, photos):
    args, folder, _ = invocation(worker, photos)
    return subprocess.check_output([*args, "--folder-id", folder], text=True, stdin=subprocess.DEVNULL).strip()


def worker_command(worker, photos, state, *, shared=None):
    args, folder, receipts = invocation(worker, photos, state, shared)
    return [*args, folder, folder_id(worker, photos), receipts]


def emit(proc, command):
    """Separate sending from reading so interruption tests can drop replies."""
    body = json.dumps(command).encode()
    proc.stdin.write(struct.pack(">I", len(body)) + body)
    proc.stdin.flush()


def exchange(proc, command):
    emit(proc, command)
    header = proc.stdout.read(4)
    if len(header) != 4:
        raise EOFError("Worker disconnected before replying")
    size, = struct.unpack(">I", header)
    if not 0 < size <= 32 << 20:
        raise ValueError("Invalid reply length")
    data = proc.stdout.read(size)
    if len(data) != size:
        raise EOFError("Incomplete worker reply")
    return json.loads(data), size


def request(proc, command):
    return exchange(proc, command)[0]


def ask(proc, command, **values):
    return request(proc, {command: values})


def checked(proc, command):
    reply = request(proc, command)
    if "failure" in reply:
        raise ValueError(reply)
    return reply
