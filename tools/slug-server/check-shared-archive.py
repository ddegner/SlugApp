"""Exercise the Linux worker as a different UID on a disposable Btrfs or ext4 folder."""
import argparse
import runpy
import os
from pathlib import Path
import subprocess
import tempfile
import uuid

client = runpy.run_path(str(Path(__file__).with_name("test-client.py")))
greeting = client["greeting"]
call = client["checked"]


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
        # In Podman's rootless parent namespace UID 0 is the serving
        # account. IDs 2 and 3 are separate mapped owners, never host root.
        unshare = ["podman", "--remote=false", "unshare"]
        target.chmod(0o600 if isinstance(access, str) else access)
        if access == "unmapped":
            # Host UID 0 is outside this rootless namespace. Refuse a save
            # if copying the ACL would turn it into a different user's grant.
            subprocess.run(["setfacl", "-m", "u:0:r--", target], check=True)
        else:
            subprocess.run([*unshare, "chown", "2:2", target], check=True)
        if access == "acl":
            subprocess.run([*unshare, "setfacl", "-m", "u:0:rw-,u:3:r-x,m::rw-", target], check=True)
        original = target.stat()
        assert (original.st_uid == os.getuid()) == (access == "unmapped")
        original_acl = subprocess.check_output(["getfacl", "-ncp", target])
        receipts = Path(stage) / "receipts"
        receipts.mkdir(mode=0o700, exist_ok=True)
        args = client["worker_command"](image, root, receipts, shared=shared)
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
                assert target.stat().st_uid == os.getuid() and target.read_bytes() != before
                assert os.access(target, os.R_OK | os.W_OK)
                acl = subprocess.check_output([*unshare, "getfacl", "-ncp", target], text=True)
                assert "user:2:rw-" in acl, acl
                if access == "acl":
                    assert "user:3:r--" in acl and "other::---" in acl, acl
                undo = call(worker, {"undo": {"job": str(uuid.uuid4()), "previous": job}})["result"]["_0"]
                assert undo["saved"] == [target.name] and not undo["failures"], undo
                assert target.stat().st_uid == os.getuid() and os.access(target, os.R_OK | os.W_OK)
            else:
                assert result["failures"] and not result["saved"] and not result.get("uncertain"), result
                if access == "unmapped":
                    # This direct invocation has no host ACL channel.
                    reason, = result["failures"]
                    assert target.name in reason and "access permissions" in reason and "RemoteError(" not in reason, reason
                assert target.stat().st_ino == original.st_ino and target.stat().st_uid == original.st_uid
                assert subprocess.check_output(["getfacl", "-ncp", target]) == original_acl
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
                                            (0o666, True, True), ("acl", True, True), ("unmapped", True, False)]:
                exercise(stage, args.image, data, policy, access, shared, allowed)
