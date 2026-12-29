"""Reopen an APFS share, its Undo and its Trash after the device number changes."""
import contextlib
import os
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile

test = runpy.run_path(str(Path(__file__).with_name("slug-ssh-check.py")))
ask, job, locate, version = (test[name] for name in ("ask", "job", "locate", "version"))


@contextlib.contextmanager
def mounted(image, mount):
    mount.mkdir(exist_ok=True)
    subprocess.run(["hdiutil", "attach", "-nobrowse", "-owners", "on", "-mountpoint", mount, image], check=True)
    try:
        yield
    finally:
        subprocess.run(["hdiutil", "detach", mount], check=True)


def exercise(stage, release):
    mount = stage / "mounted"
    root = mount / "photos"
    install = stage / "private"
    disk, spacer = [stage / (name + ".sparseimage") for name in ("photos", "other")]
    for image in (disk, spacer):
        subprocess.run(["hdiutil", "create", "-type", "SPARSE", "-size", "128m", "-fs", "APFS",
                        "-volname", "SlugTest", image], check=True)

    def setup():
        subprocess.run([release / "slug-server", "setup", "--no-pair", "--root", root, "--install", install], check=True)
        return (install / "photo-id").read_text().strip()

    @contextlib.contextmanager
    def session(pin):
        with subprocess.Popen([install / "launch-macos.sh"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              env={**os.environ, "SSH_ORIGINAL_COMMAND": "slug-server"}) as proc:
            hello = ask(proc, "hello", **test["greeting"])["hello"]["_0"]
            assert hello["writable"] and hello["root"] == pin
            try:
                yield proc
            finally:
                proc.stdin.close()
                proc.wait(timeout=10)

    with mounted(disk, mount):
        root.mkdir()
        device = root.stat().st_dev
        pin = setup()
        for name in ("A.jpg", "B.jpg"):
            (root / name).write_bytes(test["jpeg"])
        with session(pin) as proc:
            patch = {k: {"unchanged": {}} for k in ("label", "headline", "creator", "credit", "copyright", "keywords", "rating")}
            patch["caption"] = {"set": {"_0": "Keep this caption"}}
            saved = job(proc, "save", ids=[locate(proc, "A.jpg")["id"]], patch=patch, policy="sidecar",
                        order=["XMP Sidecar", "Developed Image", "RAW"])
            trash = job(proc, "beginTrash", targets=[version(locate(proc, "B.jpg"))])
            assert not (root / "B.jpg").exists() and b"Keep this caption" in (root / "A.jpg.xmp").read_bytes()

    with mounted(spacer, stage / "spacer"), mounted(disk, mount):
        assert root.stat().st_dev != device, "Device number stayed the same. No remount coverage."
        assert setup() == pin
        with session(pin) as proc:
            job(proc, "restoreTrash", previous=trash["job"])
            row = locate(proc, "A.jpg")  # Reissue the live rows after reconnect, as the Contact Sheet does.
            assert row["files"] == next(iter(saved["photos"].values()))["files"]
            job(proc, "undo", previous=saved["job"])
        assert not (root / "A.jpg.xmp").exists()
        assert all((root / name).read_bytes() == test["jpeg"] for name in ("A.jpg", "B.jpg"))
        print(f"APFS device changed {device} -> {root.stat().st_dev}. Restored Trash and undid the caption.")


if __name__ == "__main__":
    if sys.platform != "darwin" or not __debug__:
        raise SystemExit("Run on a Mac with Python assertions enabled.")
    with tempfile.TemporaryDirectory(dir=os.environ["SLUG_TEST_ROOT"]) as stage:
        exercise(Path(stage).resolve(), Path(sys.argv[1]).resolve())
