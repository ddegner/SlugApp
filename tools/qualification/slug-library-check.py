"""Qualify a signed Linux Slug library in a private, disposable test root."""
import argparse
import base64
import contextlib
import hashlib
import io
import json
import os
from pathlib import Path
import re
import runpy
import shutil
import subprocess
import tarfile
import tempfile
import uuid
from unittest.mock import patch

tool = Path(__file__).resolve().parents[1] / "slug-server/slug-library"
library = runpy.run_path(str(tool))
refused = library["Refused"]


def expect(error, call, *args):
    try:
        call(*args)
    except error:
        return
    raise AssertionError(f"Expected {error}")


def rules(stage):
    policy = library["automatic"]
    old = dict(version="0.5.0", build=87)
    for new, build, result in (("0.5.1", 88, "install"), ("0.5.0", 88, "install"),
                               ("0.5.1", 86, "current"), ("0.4.9", 99, "current"),
                               ("0.6.0", 88, "coordinate"), ("1.0.0", 100, "coordinate")):
        assert policy(old, dict(version=new, build=build)) == result
    for new in ("0.5.1-beta", "00.5.1", "../0.5.1", "0.5", "0.5.1\n"):
        expect(refused, policy, old, dict(version=new, build=88))
    archive = stage / "bad.tar.gz"
    for name, kind in (("../escape", tarfile.REGTYPE), ("slug-server", tarfile.SYMTYPE),
                       ("slug-library", tarfile.LNKTYPE), ("/outside", tarfile.REGTYPE)):
        with tarfile.open(archive, "w:gz") as stream:
            entry = tarfile.TarInfo(name)
            entry.type = kind
            entry.size = 1
            stream.addfile(entry, io.BytesIO(b"x"))
        expect(refused, library["unpack"], archive, stage)
    assert not (stage / "escape").exists()
    example = {"result": {"_0": {"copy": {"destination": []}, "folder": {"source": ["a"], "opened": ["b"]},
                                  "photos": {"id": {"relativeFolder": ["nested"]}}}}}
    out = library["with_drive"]("A", example)["result"]["_0"]
    assert out["copy"]["destination"] == ["A"] and out["folder"]["source"] == ["A", "a"]
    assert out["photos"]["id"]["relativeFolder"] == ["nested"]
    print("Release policy, archive rejection and path translation passed.", flush=True)


def ask(proc, command, **kwargs):
    library["send"](proc.stdin, {command: kwargs})
    return library["read_frame"](proc.stdout)


def delivery(connect, sample, drive):
    files = {"Delivered.jpg": sample.read_bytes(), "Delivered.jpg.xmp": b'<x:xmpmeta xmlns:x="adobe:ns:meta/"/>'}
    job = str(uuid.uuid4())
    destination = ["Second"]
    group = [dict(name=name, bytes=len(data), modifiedNanoseconds=1700000000123456000)
             for name, data in files.items()]
    with connect() as writer:
        assert "folder" in ask(writer, "list", path=destination)
        reply = ask(writer, "beginUpload", job=job, destination=destination, groups=[group])
        cursor = reply["copyProgress"]["_0"]
        for index, data in enumerate(files.values()):
            for offset in range(0, len(data), 1 << 20):
                part = data[offset:offset + (1 << 20)]
                assert "ok" in ask(writer, "uploadChunk", progress=cursor, member=index, offset=offset,
                                   data=base64.b64encode(part).decode(),
                                   checksum=base64.b64encode(hashlib.sha256(part).digest()).decode())
        while "copyProgress" in reply:
            reply = ask(writer, "continueCopy", progress=reply["copyProgress"]["_0"], stop=False)
        result = reply["result"]["_0"]
        assert result["complete"] and not result["failures"] and result["copy"]["destination"] == destination
    with connect() as reopened:
        receipt = ask(reopened, "outcome", job=job)["result"]["_0"]
        assert receipt == result
        photo, = ask(reopened, "list", path=destination)["folder"]["_0"]["photos"]
        assert ask(reopened, "previews", ids=[photo["id"]], size=384)["previews"]["_0"][photo["id"]]
        assert {item["name"] for item in photo["files"]} == set(files)
        for item in photo["files"]:
            name = item["name"]
            received = bytearray()
            while True:
                chunk = ask(reopened, "download", id=photo["id"], name=name, revision=item["revision"],
                            offset=len(received))["chunk"]
                received.extend(base64.b64decode(chunk["_0"]))
                if chunk["end"]:
                    break
                assert chunk["_0"] and len(received) < len(files[name])
            assert received == files[name] == (drive / name).read_bytes()
    print("Upload, reconnect, receipt recovery, preview and matching JPEG and sidecar bytes passed.", flush=True)


def check(stage, release, sample):
    env = dict(os.environ, SSH_ORIGINAL_COMMAND="slug-server")
    a, b, base = stage / "A", stage / "B", stage / "Library Server"
    a.mkdir()
    b.mkdir()
    (b / "Non-year folder").mkdir()
    (a / "Photo.jpg").write_bytes(sample.read_bytes())
    g = library["report"](release / "slug-server")
    run = library["run"]
    run(tool, "setup", "--install", base, "--from", release, "--drive", "First=" + str(a))
    app = base / "server/bin/slug-library"
    run(app, "add-drive", "--install", base, "--drive", "Second=" + str(b))
    expect(subprocess.CalledProcessError, run, app, "add-drive", "--install", base, "--drive", "Duplicate=" + str(a))

    def require_idle():
        with library["idle"](base):
            pass

    @contextlib.contextmanager
    def connect(writable=True):
        with subprocess.Popen([app, "serve", "--shared-archive"], env=env, stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE) as proc:
            response = ask(proc, "hello", **g)["hello"]["_0"]
            assert response["writable"] == writable
            assert response["root"] == (base / "server/photo-id").read_text().strip()
            try:
                yield proc
            finally:
                proc.stdin.close()
                proc.wait(timeout=40)

    with connect() as owner:
        expect(BlockingIOError, require_idle)
        assert ask(owner, "list", path=[])["folder"]["_0"]["children"] == ["First", "Second"]
        assert "failure" in ask(owner, "list", path=[".."])
        assert "failure" in ask(owner, "beginUpload", destination=[], groups=[], job=str(uuid.uuid4()))
        with connect(False) as reader:
            assert ask(reader, "folderChildren", path=["First"])["folderChildren"]["path"] == ["First"]
            row, = ask(owner, "list", path=["First"])["folder"]["_0"]["photos"]
            assert "failure" in ask(owner, "copyParent", path=["Second"])
            assert ask(owner, "folderChildren", path=["Second"])["folderChildren"]["names"] == ["Non-year folder"]
            assert ask(owner, "previews", ids=[row["id"]], size=384)["previews"]["_0"][row["id"]]
            visit = str(uuid.uuid4())
            page = ask(owner, "visit", id=visit, request={"listTree": {"path": ["Second"]}})
            assert page["treePage"]["_0"]["path"] == ["Second"], page
            assert "ok" in ask(owner, "releaseVisit", id=visit)
            assert "unchanged" in ask(owner, "watch", path=["First"], priority=[])
            patch = {field: {"unchanged": {}} for field in
                     ("rating", "label", "headline", "creator", "credit", "copyright", "keywords")}
            patch["caption"] = {"set": {"_0": "Testing a library"}}
            job = str(uuid.uuid4())
            response = ask(owner, "save", job=job, ids=[row["id"]], policy="sidecarAndJPEG",
                           patch=patch, order=["XMP Sidecar", "Developed Image", "RAW"])
            assert "result" in response and response["result"]["_0"]["saved"], response
            assert "result" in ask(owner, "outcome", job=job)
            result = ask(owner, "undo", job=str(uuid.uuid4()), previous=job)
            assert not result["result"]["_0"]["failures"] and result["result"]["_0"]["saved"], result
            assert (a / "Photo.jpg").read_bytes() == sample.read_bytes()
            assert list(b.iterdir()) == [b / "Non-year folder"]
    delivery(connect, sample, b)
    require_idle()
    pending = base / "drives/Second/receipts" / (str(uuid.uuid4()) + ".progress")
    pending.touch()
    expect(refused, require_idle)
    pending.unlink()
    b.rename(stage / "original")
    b.mkdir()
    with connect() as owner:
        assert "failure" in ask(owner, "list", path=["Second"])
        assert ask(owner, "list", path=["First"])["folder"]["_0"]["photos"]
        b.rmdir()
        (stage / "original").rename(b)
        assert "folder" in ask(owner, "list", path=["Second"])
    run(app, "check", "--install", base)
    if (release / "slug-library").exists():
        # Exercise the actual managed entry, including the catalog worker's live grant.
        key, directory = stage / "client", stage / "ssh"
        directory.mkdir(mode=0o700)
        auth = directory / "authorized_keys"
        cli = base / "server/bin/slug-server"
        run("ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", key)
        run(cli, "pair", "--install", base / "server", "--authorized-keys", auth,
            "--key", key.with_suffix(".pub"), "--name", "Library test")
        match = re.fullmatch(r'''restrict,command="'(.+)' --client ([A-F0-9-]{36})" ssh-ed25519 \S+ slug-server Library test\n''',
                             auth.read_text())
        assert match and Path(match[1]) == app
        with subprocess.Popen([app, "--client", match[2]], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as proc:
            assert "hello" in ask(proc, "hello", **g)
            assert "folder" in ask(proc, "list", path=["Second"])
            run(cli, "revoke", "--install", base / "server", "--name", "Library test")
            expect(EOFError, ask, proc, "ping")
        assert not auth.read_text().strip()
        # A repeated release must leave the installed programs identical.
        before = {p.name: hashlib.sha256(p.read_bytes()).digest() for p in (base / "server/bin").iterdir()}
        run(app, "update", "--install", base, "--from", release)
        assert before == {p.name: hashlib.sha256(p.read_bytes()).digest() for p in (base / "server/bin").iterdir()}
    print("Library setup, writer exclusion, preview, Save, Undo, busy checks and remount passed.", flush=True)


def upgrade(stage, old, new, coordinated=None):
    """Replay a pair of previously signed patch releases, replacing only the HTTP transport."""
    a, b, base = stage / "a", stage / "b", stage / "private"
    a.mkdir()
    b.mkdir()
    before, after = [library["verified"](p, True) for p in (old, new)]
    assert library["automatic"](before, after) == "install"
    library["run"](tool, "setup", "--install", base, "--from", old,
                   "--drive", f"One={a}", "--drive", f"Two={b}")
    admin = base / "server/bin/slug-server"
    app = base / "server/bin/slug-library"
    sentinel = b / "keep.txt"
    sentinel.write_bytes(b"preserve this")
    identities = {p: p.read_bytes() for p in base.glob("drives/*/photo-id")}
    receipt = base / "drives/One/receipts" / (str(uuid.uuid4()) + ".json")
    receipt.write_bytes(b"preserve this receipt")

    def pins(start, end, release):
        return dict(current=library["release_name"](start), target=library["release_name"](end),
                    source_id=(release / "source-id").read_text().strip())

    def explicit(source, start, end, *flags, success=True):
        args = [app, "update", "--install", base, "--from", source, *flags]
        for key, value in pins(start, end, source).items():
            args += ["--" + key.replace("_", "-"), value]
        result = subprocess.run(args, text=True, capture_output=True, timeout=180)
        assert (result.returncode == 0) == success, (result.stdout, result.stderr)
        return result.stdout if success else result.stderr

    def fetch(name, destination, limit):
        if name == "version.json":
            destination.write_text(json.dumps(after))
        else:
            assert name in ("linux-amd64.tar.gz", "linux-arm64.tar.gz")
            with tarfile.open(destination, "w:gz", compresslevel=1) as out:
                for file in new.iterdir():
                    out.add(file, file.name)

    do_update = library["update"]
    requested = pins(before, after, new)
    for key in requested:
        expect(refused, lambda: do_update(base, new, **{**requested, key: "wrong"}))
    admin_bytes = admin.read_bytes()
    admin.write_bytes(b"invalid installed CLI")
    try:
        expect(refused, lambda: do_update(base, new, **requested))
    finally:
        admin.write_bytes(admin_bytes)
    bad = stage / "bad-release"
    shutil.copytree(new, bad)
    (bad / "SHA256SUMS.sig").write_bytes((old / "SHA256SUMS.sig").read_bytes())
    expect(subprocess.CalledProcessError, lambda: do_update(base, bad, **requested))
    (bad / "SHA256SUMS.sig").write_bytes((new / "SHA256SUMS.sig").read_bytes())
    (bad / "source-id").write_text("0" * 64 + "\n")
    expect(refused, lambda: do_update(base, bad, **requested))
    assert "Preflight complete" in explicit(new, before, after, "--check-only")
    assert library["report"](admin) == before and len(list((base / "releases").iterdir())) == 1
    print("Rejected wrong source, versions, signature and altered file. Preflight left the installation intact.", flush=True)
    with patch.dict(do_update.__globals__, fetch=fetch):
        with subprocess.Popen([app, "serve"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              env=dict(os.environ, SSH_ORIGINAL_COMMAND="slug-server")) as proc:
            assert "hello" in ask(proc, "hello", **before)
            expect(BlockingIOError, do_update, base)
            assert "busy" in explicit(new, before, after, success=False)
            assert "folder" in ask(proc, "list", path=["Two"])
            proc.stdin.close()
            proc.wait(timeout=30)
        pending = base / "drives/One/receipts" / (str(uuid.uuid4()) + ".progress")
        pending.touch()
        expect(refused, do_update, base)
        assert "recovery" in explicit(new, before, after, success=False)
        pending.unlink()
        assert library["report"](admin) == before
        print("Busy and unfinished libraries deferred activation.", flush=True)
        do_update(base)
        assert library["report"](admin) == after
        print("Signed patch activated after disconnect.", flush=True)
        if coordinated:
            next_build = library["verified"](coordinated, True)
            assert library["automatic"](after, next_build) == "coordinate"
            expect(refused, do_update, base, coordinated)
            explicit(coordinated, after, next_build)
            assert library["report"](admin) == next_build
            explicit(base / "releases" / library["release_name"](after), next_build, after, "--rollback")
            assert library["report"](admin) == after
            print("Explicit cross-series upgrade and rollback passed.", flush=True)
        retained = base / "releases" / library["release_name"](before)
        rollback = dict(**pins(after, before, retained), rollback=True)
        expect(refused, lambda: do_update(base, old, **rollback))
        expect(refused, do_update, base, retained)
        # Inject a failure after switching programs, then check automatic restoration.
        check = library["check"]
        def fail_postflight(path, expected):
            if expected == before:
                raise refused("Simulated postflight failure")
            check(path, expected)
        with patch.dict(do_update.__globals__, check=fail_postflight):
            expect(refused, lambda: do_update(base, retained, **rollback))
        assert library["report"](admin) == after
        print("Failed postflight restored the working patch.", flush=True)
        explicit(retained, after, before, "--rollback")
        assert library["report"](admin) == before
        assert all(p.read_bytes() == value for p, value in identities.items())
        assert sentinel.read_bytes() == b"preserve this"
        assert receipt.read_bytes() == b"preserve this receipt"
        print("Rollback, drive pins and original bytes verified.", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("release", type=Path, nargs="?")
    parser.add_argument("sample", type=Path, nargs="?")
    parser.add_argument("--upgrade", type=Path, nargs=2)
    parser.add_argument("--coordinated", type=Path, help="Also exercise an explicit upgrade to a different release series")
    args = parser.parse_args()
    if not __debug__:
        raise SystemExit("Run with Python assertions enabled.")
    with tempfile.TemporaryDirectory(dir=os.environ["SLUG_TEST_ROOT"]) as tmp:
        rules(Path(tmp))
        if args.release:
            check(Path(tmp), args.release, args.sample)
        if args.upgrade:
            upgrade(Path(tmp), *args.upgrade, args.coordinated)

