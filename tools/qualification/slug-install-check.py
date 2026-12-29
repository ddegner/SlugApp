"""Clean install, forced command, upgrade and rollback in a disposable share."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import runpy
import shutil
import struct
import subprocess
import sys
import tempfile
import uuid

tools = Path(__file__).resolve().parents[1] / "slug-server"
release = runpy.run_path(str(tools / "release.py"))
greeting = release["greeting"]
linux = sys.platform == "linux"


def ask(proc, command, **values):
    request = json.dumps({command: values}).encode()
    proc.stdin.write(struct.pack(">I", len(request)) + request)
    proc.stdin.flush()
    size, = struct.unpack(">I", proc.stdout.read(4))
    assert 0 < size <= 32 * 1024 * 1024
    return json.loads(proc.stdout.read(size))


def test(stage, current, previous, sample, other_patch, admin):
    root, install = stage / "Test photos", stage / "Private installation"
    state = install / "receipts"
    root.mkdir(mode=0o700)
    identity = f"{root.stat().st_dev}:{root.stat().st_ino}"

    def cli(*arguments, succeeds=True, answers=""):
        run = subprocess.run([admin, *arguments], input=answers, capture_output=True, text=True)
        assert (run.returncode == 0) == succeeds, (arguments, run.stdout, run.stderr)
        return run.stdout

    if admin:
        assert greeting["version"] in cli("--version")
        assert str(greeting["build"]) == cli("--build").strip()
        cli("setup", "--root", root, "--install", root / "private", succeeds=False)
        assert not list(root.iterdir())
        assert identity in cli("share", "--root", root, "--install", install)
        assert identity in cli("status", "--install", install)
        assert all(path.stat().st_mode & 0o777 == 0o700 for path in (install, state))
        cli("check", "--install", install, succeeds=False)
    else:
        install.mkdir(mode=0o700)
        state.mkdir(mode=0o700)
        (install / "photo-root").write_text(str(root) + "\n")
        (install / "photo-id").write_text(identity + "\n")
    photo = root / "A.jpg"
    shutil.copyfile(sample, photo)
    old_bytes = photo.read_bytes()
    script = "launch-linux.sh" if linux else "launch-macos.sh"
    launcher = install / script
    shutil.copyfile(tools / script, launcher)
    launcher.chmod(0o700)
    env = {**os.environ, "SSH_ORIGINAL_COMMAND": "slug-server"}

    def pin(worker):
        if linux:
            (install / "image-id").write_text(worker + "\n")
        else:
            executable = install / "slug-server"
            if executable.exists():
                executable.unlink()
            shutil.copy(worker, executable)
            (install / "worker.sha256").write_text(hashlib.sha256(executable.read_bytes()).hexdigest() + "\n")

    def session():
        return subprocess.Popen([launcher], stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env)

    def old_check():
        with session() as proc:
            assert "hello" in ask(proc, "hello", version=1)
            assert len(ask(proc, "list", path=[])["folder"]["_0"]["photos"]) == 1

    if previous:
        pin(previous)
        old_check()
        with session() as proc:
            # A legacy worker can close at decode time before returning a refusal.
            try:
                assert "failure" in ask(proc, "hello", **greeting)
            except struct.error:
                assert proc.wait(timeout=10) != 0
    pin(current)
    if admin:
        cli("check", "--install", install)
        pin_file = install / ("image-id" if linux else "worker.sha256")
        valid = pin_file.read_bytes()
        pin_file.write_bytes(b"invalid\n")
        cli("check", "--install", install, succeeds=False)
        pin_file.write_bytes(valid)
    for command in ("other", "slug-server setup", "slug-server status", "slug-server check"):
        assert subprocess.run([launcher], env={**env, "SSH_ORIGINAL_COMMAND": command}, input=b"").returncode == 64
    (install / "photo-id").write_text("0:0\n")
    assert subprocess.run([launcher], env=env, input=b"").returncode != 0
    if admin:
        cli("setup", "--install", install, "--root", root, succeeds=False)
        assert (install / "photo-id").read_text() == "0:0\n"
    (install / "photo-id").write_text(identity + "\n")
    major, minor, patch = map(int, greeting["version"].split("."))
    for wrong in ({"version": 1}, {"build": greeting["build"]}, {**greeting, "version": "bad"},
                  {**greeting, "version": f"{major}.{minor + 1}.0"},
                  {**greeting, "version": f"{major + 1}.{minor}.0"}):
        with session() as proc:
            reason = ask(proc, "hello", **wrong)["failure"]["_0"]
            if str(wrong.get("version", "")).count(".") == 2:
                assert wrong["version"] in reason and greeting["version"] in reason
            assert proc.wait(timeout=10) != 0
    with session() as proc:
        hello = ask(proc, "hello", version=f"{major}.{minor}.{patch + 1}", build=greeting["build"] + 1)["hello"]["_0"]
        assert hello["writable"] and hello["version"] == greeting["version"]
        assert len(ask(proc, "list", path=[])["folder"]["_0"]["photos"]) == 1
    with session() as proc:
        hello = ask(proc, "hello", **greeting)["hello"]["_0"]
        assert hello["writable"] and all(hello[key] == value for key, value in greeting.items())
        row, = ask(proc, "list", path=[])["folder"]["_0"]["photos"]
        patch = {k: {"unchanged": {}} for k in ("label", "headline", "creator", "credit", "copyright", "keywords", "rating")}
        patch["caption"] = {"set": {"_0": "Test caption"}}
        saved = ask(proc, "save", job=str(uuid.uuid4()), ids=[row["id"]], patch=patch, policy="sidecar",
                    order=["XMP Sidecar", "Developed Image", "RAW"])["result"]["_0"]
        assert saved["complete"] and saved["saved"] == ["A.jpg.xmp"] and not saved["failures"]
    if admin:
        before = {p: p.read_bytes() for p in state.iterdir() if p.is_file()}
        assert identity in cli("setup", "--root", root, "--install", install)
        assert before and before == {p: p.read_bytes() for p in state.iterdir() if p.is_file()}
        print("Verified share, status, launcher checks and repeated setup with a live receipt.")
    if other_patch:
        pin(other_patch)
    with session() as proc:
        hello = ask(proc, "hello", **greeting)["hello"]["_0"]
        if other_patch:
            assert hello["version"] != greeting["version"]
            assert hello["version"].rsplit(".", 1)[0] == f"{major}.{minor}"
            print("Checking Undo from", greeting["version"], "with", hello["version"])
        ask(proc, "list", path=[])
        undone = ask(proc, "undo", job=str(uuid.uuid4()), previous=saved["job"])["result"]["_0"]
        assert undone["complete"] and undone["saved"] == saved["saved"] and not undone["failures"]
    assert photo.read_bytes() == old_bytes and not photo.with_suffix(".jpg.xmp").exists()
    receipts = {p.name: p.read_bytes() for p in state.iterdir() if p.is_file()}
    if previous:
        pin(previous)
        old_check()
        assert receipts == {p.name: p.read_bytes() for p in state.iterdir() if p.is_file()}
        assert photo.read_bytes() == old_bytes
        print("Previous worker browsed the same share before upgrade and after rollback.")
    folder = root / (".slug-undo-" + str(uuid.uuid4()))
    folder.mkdir()
    (folder / "copy.jpg").write_bytes(old_bytes)
    (folder / "alias").symlink_to(photo)
    result = runpy.run_path(str(tools / "storage-report.py"))["report"](root, state)
    assert result["storage"]["undo"] == {"files": 1, "bytes": len(old_bytes)}
    assert result["storage"]["receipts"]["files"] == 2
    assert result["skipped_links_or_other_volumes"] == 1
    assert (folder / "copy.jpg").read_bytes() == old_bytes
    print("Verified forced command, root pin, mismatches, reconnect, Undo and storage report.")


parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("worker", help="Absolute executable path on macOS or pinned Docker image ID on Linux")
parser.add_argument("jpeg", type=Path)
parser.add_argument("--previous", help="Previous protocol 1 release to verify upgrade and rollback")
parser.add_argument("--other-patch", help="Another worker from this minor release to reconnect and Undo")
parser.add_argument("--admin", help="Path to the host slug-server CLI for guided setup and checks")
args = parser.parse_args()
with tempfile.TemporaryDirectory(prefix="install-", dir=os.environ["SLUG_TEST_ROOT"]) as directory:
    test(Path(directory).resolve(), args.worker, args.previous, args.jpeg, args.other_patch, args.admin)
