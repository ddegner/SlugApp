"""Exercise the host CLI and real forced commands using an isolated loopback sshd."""
import argparse
import base64
import contextlib
import getpass
import hashlib
import os
from pathlib import Path
import re
import runpy
import shutil
import socket
import subprocess
import tempfile
import time
import uuid

repo = Path(__file__).resolve().parents[2]
client = runpy.run_path(str(repo / "tools/slug-server/test-client.py"))
greeting = client["greeting"]
jpeg = base64.b64decode(re.search(r'let jpeg = Data\(base64Encoded: "([^"]+)"',
                      (repo / "Tests/SlugWorkerTests/SlugWorkerTests.swift").read_text())[1])
ask = client["ask"]


def job(proc, command, **args):
    reply = ask(proc, command, job=str(uuid.uuid4()), **args)
    while "copyProgress" in reply:
        reply = ask(proc, "continueCopy", progress=reply["copyProgress"]["_0"], stop=False)
    result = reply["result"]["_0"]
    assert result["complete"] and not result["failures"], result
    return result


def locate(proc, name):
    photos = ask(proc, "list", path=[])["folder"]["_0"]["photos"]
    row, = [p for p in photos if p["files"][0]["name"] == name]
    return row


def version(row):
    return {"id": row["id"], "revision": "/".join(f["revision"] for f in row["files"])}


@contextlib.contextmanager
def daemon(keys, address):
    # StrictModes checks ownership all the way to the user's home directory.
    config = keys / "sshd_config"
    with socket.socket(socket.AF_INET6 if ":" in address else socket.AF_INET) as listener:
        listener.bind((address, 0))
        port = listener.getsockname()[1]
    endpoint = f"[{address}]:{port}" if ":" in address else f"{address}:{port}"
    config.write_text(f"""ListenAddress {endpoint}
HostKey {keys}/host
AuthorizedKeysFile {keys}/authorized_keys
PidFile {keys}/pid
AllowUsers {getpass.getuser()}
AuthenticationMethods publickey
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
UseDNS no
PermitTTY no
DisableForwarding yes
LogLevel ERROR
""")
    subprocess.run(["/usr/sbin/sshd", "-t", "-f", config], check=True)
    process = subprocess.Popen(["/usr/sbin/sshd", "-D", "-e", "-f", config])
    try:
        for _ in range(100):
            if process.poll() is not None:
                raise RuntimeError("Test sshd could not start")
            if (keys / "pid").exists():
                yield port
                return
            time.sleep(0.05)
        raise TimeoutError("Waiting for test sshd")
    finally:
        process.terminate()
        process.wait(timeout=10)


def exercise(release, stage, keys, address):
    photos = stage / "Test photos"
    photos.mkdir(mode=0o700)
    photo = photos / "Test.jpg"
    photo.write_bytes(jpeg)
    # Only the linked camera preview contains pixels. ImageIO needs the primary.
    fixture = repo / "Tests/SlugWorkerTests/Fixtures/LinkedPreview.HIF"
    (photos / "Camera.HIF").write_bytes(fixture.read_bytes())
    (photos / "Camera.ARW").write_bytes(b"Unreadable")
    linux = (release / "worker.oci").is_file()
    if linux:
        (photos / "Portrait.HIF").write_bytes(fixture.with_name("SonyPrimary.HIF").read_bytes())
        (photos / "Portrait.ARW").write_bytes(b"Unreadable")
    install = stage / "Private share"
    records = install / "receipts"
    authorized = keys / "authorized_keys"
    for key in ("host", "first", "second", "other"):
        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", keys / key], check=True)
    untouched = b'# Keep this comment\nrestrict,command="/usr/bin/false" ' + (keys / "other.pub").read_bytes()
    authorized.write_bytes(untouched)
    known = keys / "known_hosts"
    cli = release / "slug-server"

    def run(*args, success=True, answers=""):
        result = subprocess.run([cli, *args], text=True, capture_output=True, input=answers, timeout=60)
        assert (result.returncode == 0) == success, (args[0], result.stdout, result.stderr)
        return result.stdout if success else result.stderr

    host = ["--host-key", keys / "host.pub", "--host", "testhost", "--port", "2222"]
    first = ["--name", "First Mac", "--key", keys / "first.pub"]
    where = ["--install", install]
    public = (keys / "first.pub").read_text()
    invitation = run("setup", "--authorized-keys", authorized, *host, "--name", "First Mac",
        answers=f"{photos}\n{install}\n{public}yes\n")
    host_public = " ".join((keys / "host.pub").read_text().split()[:2])
    root_id = (install / "photo-id").read_text().strip()
    assert f"slug-server-v1 testhost 2222 {getpass.getuser()} {host_public} {root_id}" in invitation.splitlines()
    assert not (install / "launcher.sha256").exists()
    cli = install / "bin/slug-server"
    assert cli.is_file() and authorized.read_bytes().startswith(untouched)
    initial = authorized.read_bytes()
    run("setup", "--root", photos, *where, *host, *first)
    assert authorized.read_bytes() == initial
    run("pair", *where, *host, "--key", keys / "other.pub", success=False)
    run("pair", *where, *host, "--key", public + public, success=False)
    assert authorized.read_bytes() == initial
    run("pair", *where, *host, "--key", keys / "second.pub", "--name", "Second Mac")
    paired = authorized.read_bytes()
    assert paired.startswith(initial)
    check = run("check", *where)
    assert "2 managed" in check and "without a recognized forced command" not in check
    authorized.write_bytes(paired + (keys / "other.pub").read_bytes())
    assert "1 SSH key line(s) without a recognized forced command" in run("check", *where)
    authorized.write_bytes(paired)
    run("revoke", *where, "--name", "Unknown", success=False)
    assert authorized.read_bytes() == paired
    fingerprint = subprocess.check_output(["ssh-keygen", "-lf", keys / "first.pub"], text=True).split()[1]
    print("Installed, repeated setup and paired two independent clients. Unrelated entries preserved.", flush=True)

    with daemon(keys, address) as port:
        known.write_text(f"[{address}]:{port} {host_public}\n")
        def ssh(key, command="slug-server"):
            return ["ssh", "-T", "-F", "/dev/null", "-o", "BatchMode=yes", "-o", "IdentitiesOnly=yes",
                    "-o", "IdentityAgent=none", "-o", "StrictHostKeyChecking=yes", "-o", "UpdateHostKeys=no",
                    "-o", f"UserKnownHostsFile={known}", "-o", "GlobalKnownHostsFile=/dev/null",
                    "-i", keys / key, "-p", str(port), address, command]

        @contextlib.contextmanager
        def connect(key, writable):
            with subprocess.Popen(ssh(key), stdin=subprocess.PIPE, stdout=subprocess.PIPE) as proc:
                hello = ask(proc, "hello", **greeting)["hello"]["_0"]
                assert hello["writable"] is writable and hello["version"] == greeting["version"], hello
                try:
                    yield proc
                finally:
                    proc.stdin.close()
                    proc.wait(timeout=20)

        for command in ("slug-server setup", "slug-server status", "slug-server pair", "echo unwanted"):
            result = subprocess.run(ssh("first", command), input=b"", capture_output=True, timeout=10)
            assert result.returncode == 64 and not result.stdout, (command, result)
        with subprocess.Popen(ssh("first"), stdin=subprocess.PIPE, stdout=subprocess.PIPE) as proc:
            assert "failure" in ask(proc, "hello", version="999.0.0", build=greeting["build"])
            assert proc.wait(timeout=10) != 0
        with connect("first", True) as writer, connect("second", False) as reader:
            assert "2 connected" in run("status", *where, "--offline")
            run("update", *where, "--from", release, success=False)
            row = locate(writer, photo.name)
            rows = ask(reader, "list", path=[])["folder"]["_0"]["photos"]
            assert rows
            camera, = [p for p in rows if {f["name"] for f in p["files"]} == {"Camera.HIF", "Camera.ARW"}]
            key = camera["id"]
            for size in (384, 512, 1280):
                previews = ask(reader, "previews", ids=[key], size=size)["previews"]["_0"]
                if linux:
                    from io import BytesIO
                    from PIL import Image
                    with Image.open(BytesIO(base64.b64decode(previews[key]))) as image:
                        assert image.size == (size * 3 // 4, size)
                        # A range override changes this field to (147, 103, 58).
                        rgb = image.getpixel((image.width // 2, image.height // 2))
                        assert all(abs(x - y) <= 2 for x, y in zip(rgb, (154, 102, 52), strict=True)), rgb
                else:
                    assert key not in previews
            if linux:
                # A portrait can have the right dimensions and still be upside down or mirrored.
                key, = [p["id"] for p in rows if any(f["name"] == "Portrait.HIF" for f in p["files"])]
                data = ask(reader, "previews", ids=[key], size=2048)["previews"]["_0"][key]
                with Image.open(BytesIO(base64.b64decode(data))) as image:
                    assert image.size == (1535, 2048) and image.getexif().get(274, 1) == 1
                    corners = [image.getpixel((image.width * x // 4, image.height * y // 4))
                               for y in (1, 3) for x in (1, 3)]
                    expected = [(112, 206, 192), (240, 220, 123), (145, 22, 4), (102, 85, 197)]
                    for rgb, reference in zip(corners, expected, strict=True):
                        assert all(abs(x - y) <= 3 for x, y in zip(rgb, reference, strict=True)), corners
            print("Verified Sony HIF rendering policy through the packaged worker.", flush=True)
            preview = ask(writer, "previews", ids=[row["id"]], size=384)["previews"]["_0"][row["id"]]
            assert base64.b64decode(preview)
            chunk = ask(writer, "download", id=row["id"], name=photo.name, offset=0,
                        revision=row["files"][0]["revision"])["chunk"]
            assert chunk["end"] and base64.b64decode(chunk["_0"]) == jpeg
            patch = {k: {"unchanged": {}} for k in ("label", "headline", "creator", "credit", "copyright", "keywords", "rating")}
            patch["caption"] = {"set": {"_0": "Save once"}}
            saved = job(writer, "save", ids=[row["id"]], patch=patch, policy="sidecar",
                        order=["XMP Sidecar", "Developed Image", "RAW"])
            assert b"Save once" in (photos / "Test.jpg.xmp").read_bytes()
            run("revoke", *where, "--name", "First Mac")
            run("revoke", *where, "--fingerprint", fingerprint, success=False)
            assert "failure" in ask(writer, "list", path=[])
            writer.wait(timeout=20)
            assert subprocess.run(ssh("first"), input=b"", capture_output=True, timeout=10).returncode == 255
            assert "First Mac" not in authorized.read_text() and "Second Mac" in authorized.read_text()
            assert "writeAccess" in ask(reader, "watch", path=[], priority=[], requestWriteAccess=True)
        print("SSH verified command isolation, preview, download, caption, busy update refusal, revocation and writer handoff.", flush=True)

        evidence = {p.name: p.read_bytes() for p in records.glob("*.json")}
        assert evidence
        newer = stage / "Next release"
        shutil.copytree(release, newer)
        script, = newer.glob("launch-*.sh")
        original = script.read_bytes()

        script.write_bytes(b"#!/bin/bash\nexit 1\n")
        assert "Checksum mismatch" in run("update", *where, "--from", newer, success=False)
        sums = newer / "SHA256SUMS"
        sums.write_text(sums.read_text().replace(hashlib.sha256(original).hexdigest(),
                                                 hashlib.sha256(script.read_bytes()).hexdigest()))
        run("update", *where, "--from", newer, success=False)
        assert (install / script.name).read_bytes() == original
        assert "Verified worker" in run("check", *where)
        assert not list(install.glob(".stage-*"))
        # A valid signed update can repair a locally modified launcher only once idle.
        installed = install / script.name
        modified = original + b"\n# local change\n"
        installed.write_bytes(modified)
        pending = records / (str(uuid.uuid4()) + ".progress")
        pending.write_bytes(b"test unfinished save")
        assert "interrupted save" in run("update", *where, "--from", release, success=False)
        assert pending.read_bytes() == b"test unfinished save" and installed.read_bytes() == modified
        pending.unlink()
        # Fail the final installed CLI probe after the launcher has been switched.
        # The trusted release CLI still runs when the installed one is disabled.
        admin = cli
        cli = release / "slug-server"
        admin.chmod(0o600)
        try:
            run("update", *where, "--from", release, success=False)
            assert installed.read_bytes() == modified and not list(install.glob(".stage-*"))
        finally:
            admin.chmod(0o700)
            cli = admin
        run("update", *where, "--from", release)
        assert installed.read_bytes() == original
        assert evidence == {p.name: p.read_bytes() for p in records.glob("*.json")}
        with connect("second", True) as proc:
            locate(proc, photo.name)
            job(proc, "undo", previous=saved["job"])
            assert not (photos / "Test.jpg.xmp").exists() and photo.read_bytes() == jpeg
            manifest = [{"name": "Upload.jpg", "bytes": len(jpeg), "modifiedNanoseconds": 1700000000123456000}]
            cursor = ask(proc, "beginUpload", job=str(uuid.uuid4()), destination=[], groups=[manifest])["copyProgress"]["_0"]
            assert "ok" in ask(proc, "uploadChunk", progress=cursor, member=0, offset=0,
                               data=base64.b64encode(jpeg).decode(), checksum=base64.b64encode(hashlib.sha256(jpeg).digest()).decode())
            reply = ask(proc, "continueCopy", progress=cursor, stop=False)
            while "copyProgress" in reply:
                reply = ask(proc, "continueCopy", progress=reply["copyProgress"]["_0"], stop=False)
            assert reply["result"]["_0"]["complete"] and (photos / "Upload.jpg").read_bytes() == jpeg
            job(proc, "beginRename", targets=[{"photo": version(locate(proc, "Upload.jpg")), "stem": "Renamed"}])
            trash = job(proc, "beginTrash", targets=[version(locate(proc, "Renamed.jpg"))])
            assert not (photos / "Renamed.jpg").exists()
            job(proc, "restoreTrash", previous=trash["job"])
            assert (photos / "Renamed.jpg").read_bytes() == jpeg
        offline = photos.rename(stage / "Disconnected")
        run("unshare", *where)
        assert authorized.read_bytes() == untouched
        assert subprocess.run(ssh("second"), input=b"", capture_output=True, timeout=10).returncode == 255
        offline.rename(photos)
        run("check", *where, success=False)
        run("share", "--root", photos, *where)
        assert "0 managed" in run("check", *where)
        assert authorized.read_bytes() == untouched
        assert photo.read_bytes() == jpeg and evidence.keys() <= {p.name for p in records.glob("*.json")}
        print("Verified signature rejection, rollback, update, reconnect, Undo, upload, Rename, Trash, Restore and offline unshare.", flush=True)


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("Run with Python assertions enabled.")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("release", type=Path)
    parser.add_argument("--ipv6", action="store_true", help="Use the IPv6 loopback interface.")
    args = parser.parse_args()
    os.umask(0o077)
    with tempfile.TemporaryDirectory(dir=os.environ["SLUG_TEST_ROOT"]) as workspace, \
            tempfile.TemporaryDirectory(prefix=".slug-keys-", dir=os.environ.get("SLUG_SSH_HOME", Path.home())) as keydir:
        exercise(args.release.resolve(), Path(workspace).resolve(), Path(keydir).resolve(),
                 "::1" if args.ipv6 else "127.0.0.1")
