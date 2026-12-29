"""Exercise the Linux worker as a different UID on a disposable Btrfs or ext4 folder."""
import argparse
import json
import runpy
import os
from pathlib import Path
import struct
import subprocess
import tempfile
import uuid

greeting = runpy.run_path(str(Path(__file__).resolve().parents[1] / "slug-server/release.py"))["greeting"]


def call(proc, command):
    data = json.dumps(command).encode()
    proc.stdin.write(struct.pack(">I", len(data)) + data)
    proc.stdin.flush()
    size, = struct.unpack(">I", proc.stdout.read(4))
    assert 0 < size <= 32 << 20
    reply = json.loads(proc.stdout.read(size))
    assert "failure" not in reply, reply
    return reply


def exercise(stage, image, jpeg, policy, access, shared, allowed):
    with tempfile.TemporaryDirectory(dir=stage) as directory:
        root = Path(directory)
        # Only the mount is writable by the worker. Its parent stays private.
        root.chmod(0o777)
        photo = root / "Frame.jpg"
        photo.write_bytes(jpeg)
        target = photo
        if policy == "sidecar":
            target = root / "Frame.jpg.xmp"
            target.write_bytes(b'<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">'
                               b'<rdf:Description rdf:about=""/></rdf:RDF>')
            photo.chmod(0o444)
        before = target.read_bytes()
        os.setxattr(target, "user.slug-test", b"keep")
        if access == "acl":
            target.chmod(0o600)
            # Another named reader has a masked execute permission. Expanding
            # the mask to keep the old owner's rw must not release that bit.
            subprocess.run(["setfacl", "-m", "u:65534:rw-,u:65533:r-x,m::rw-", target], check=True)
        else:
            target.chmod(access)
        original = target.stat()
        state = root.stat()
        args = ["docker", "run", "--rm", "-i", "--pull=never", "--network=none",
                "--read-only", "--cap-drop=ALL", "--security-opt=no-new-privileges",
                "--user=65534:65534", "--tmpfs=/receipts:uid=65534,gid=65534,mode=0700",
                "--tmpfs=/tmp:mode=1777", "--mount", f"type=bind,source={root},target=/Photos",
                "-e", f"SLUG_SHARED_ARCHIVE={int(shared)}", image, "/Photos",
                f"{state.st_dev}:{state.st_ino}", "/receipts"]
        with subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as worker:
            assert call(worker, {"hello": greeting})["hello"]["_0"]["writable"]
            rows = call(worker, {"list": {"path": []}})["folder"]["_0"]["photos"]
            row, = rows
            patch = {f: {"unchanged": {}} for f in ("label", "headline", "creator", "credit", "copyright", "keywords")}
            patch.update(rating={"set": {"_0": 4}}, caption={"set": {"_0": "Shared archive"}})
            job = str(uuid.uuid4())
            result = call(worker, {"save": {"job": job, "ids": [row["id"]], "policy": policy,
                          "patch": patch, "order": ["XMP Sidecar", "Developed Image", "RAW"]}})["result"]["_0"]
            if allowed:
                assert result["saved"] == [target.name] and not result["failures"], result
                assert target.stat().st_uid == 65534 and target.read_bytes() != before
                assert os.access(target, os.R_OK | os.W_OK)
                if access == "acl":
                    acl = subprocess.check_output(["getfacl", "-ncp", target], text=True)
                    assert "user:65533:r--" in acl and "other::---" in acl, acl
                undo = call(worker, {"undo": {"job": str(uuid.uuid4()), "previous": job}})["result"]["_0"]
                assert undo["saved"] == [target.name] and not undo["failures"], undo
                assert target.stat().st_uid == 65534 and os.access(target, os.R_OK | os.W_OK)
            else:
                assert result["failures"] and not result["saved"] and not result.get("uncertain"), result
                assert target.stat().st_ino == original.st_ino and target.stat().st_uid == original.st_uid
            assert target.read_bytes() == before and photo.read_bytes() == jpeg
            assert os.getxattr(target, "user.slug-test") == b"keep"
            assert set(root.iterdir()) == {photo, target}
        print(policy, access, "shared" if shared else "private", "save and Undo" if allowed else "refused")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("image", help="locally built Slug runtime image ID")
    parser.add_argument("sample", type=Path, help="disposable JPEG sample")
    args = parser.parse_args()
    if not __debug__ or not args.image.startswith("sha256:") or os.getuid() in (0, 65534, 65533):
        raise SystemExit("Use a pinned image and an ordinary test account with Python assertions enabled.")
    data = args.sample.read_bytes()
    with tempfile.TemporaryDirectory(dir=os.environ["SLUG_TEST_ROOT"]) as stage:
        for policy in ("jpeg", "sidecar"):
            for access, shared, allowed in [(0o666, False, False), (0o644, True, False),
                                            (0o666, True, True), ("acl", True, True)]:
                exercise(stage, args.image, data, policy, access, shared, allowed)
