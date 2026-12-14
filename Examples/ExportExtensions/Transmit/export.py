"""Submit one batch of selected files to an existing SFTP favorite in Transmit."""
import ctypes
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import threading
import unicodedata
import uuid

IDENTIFIER = "org.framereview.transmit-sftp"
SCRIPT = Path(__file__).resolve().with_name("transfer.applescript")
MESSAGES = {
    "launch": "Could not start the installed copy of Transmit in Applications.",
    "timeout": "Transmit did not reply in time. Check its window for a prompt.",
    "permission": "Allow automation of Transmit in System Settings.",
    "favorite": "Check the name, ID and SFTP protocol of the Transmit favorite.",
    "connection": "Transmit could not confirm the connection and initial folder.",
    "collision": "A filename already exists in Transmit. No photos sent.",
    "changed": "The Transmit connection or folder changed.",
    "stopped": "Stopped before sending this photo.",
    "handoff": "Could not prepare temporary files for Transmit. Check available disk space. No photos sent.",
    "error": "Check the Transmit window for the connection error.",
}


EXTENSIONS = {
    "raster": {"jpg", "jpeg", "jpe", "jfif"},
    "raw": {"arw", "cr2", "cr3", "crw", "dng", "nef", "nrw", "raf", "orf", "rw2", "pef", "sr2", "srf", "srw", "x3f", "3fr", "iiq", "mos"},
    "xmp": {"xmp"},
}


def valid_name(name):
    return (bool(name) and name == name.strip() and not name.startswith(".") and not name.endswith(".")
            and len(name.encode()) <= 255 and not any(c in "/\\:" or unicodedata.category(c) == "Cc" for c in name))


def prepared(root, job):
    options = job["options"]
    favorite = job["destination"]
    pin = options.get("favoriteID", "")
    subfolder = options.get("subfolder", "")
    if (not favorite.strip() or set(options) - {"favoriteID", "subfolder"} or
            ("subfolder" in options and not valid_name(subfolder)) or
            (pin and str(uuid.UUID(pin)).lower() != pin.lower())):
        raise ValueError("Invalid favorite")
    names = set()
    paths = []
    for capture in job["captures"]:
        cid = capture["id"]
        if str(uuid.UUID(cid)).upper() != cid.upper() or not 1 <= len(capture["files"]) <= 16:
            raise ValueError("Invalid capture")
        for item in capture["files"]:
            path = root / item["path"]
            key = unicodedata.normalize("NFC", path.name).casefold()
            if (not valid_name(path.name) or path.suffix[1:].lower() not in EXTENSIONS.get(item["kind"], set())
                    or item["path"] != f"files/{cid}/{path.name}" or path.resolve(strict=True) != path
                    or not path.is_file() or not item["byteCount"] or path.stat().st_size != item["byteCount"] or key in names):
                raise ValueError("Invalid file or duplicate filename")
            if item["kind"] == "raster":
                with path.open("rb") as image:
                    if image.read(3) != b"\xff\xd8\xff":
                        raise ValueError("Expected a JPEG")
            names.add(key)
            paths.append(str(path))
    return favorite, pin, paths, subfolder


def check_permission(pid):
    """Ask macOS once before sending any Apple event, on a worker thread."""
    ae = ctypes.CDLL("/System/Library/Frameworks/CoreServices.framework/CoreServices")
    ae.AECreateDesc.argtypes = [ctypes.c_uint32, ctypes.c_void_p, ctypes.c_long, ctypes.c_void_p]
    ae.AEDeterminePermissionToAutomateTarget.argtypes = [
        ctypes.c_void_p, ctypes.c_uint32, ctypes.c_uint32, ctypes.c_bool]
    ae.AEDisposeDesc.argtypes = [ctypes.c_void_p]
    desc = ctypes.create_string_buffer(32)
    target = ctypes.c_int32(pid)
    wildcard = int.from_bytes(b"****", "big")
    status = ae.AECreateDesc(int.from_bytes(b"kpid", "big"), ctypes.byref(target), ctypes.sizeof(target), desc)
    if status:
        return status
    try:
        return ae.AEDeterminePermissionToAutomateTarget(desc, wildcard, wildcard, True)
    finally:
        ae.AEDisposeDesc(desc)


def authorize(stop, pid, permission=check_permission):
    outcome = []
    worker = threading.Thread(target=lambda: outcome.append(permission(pid)), daemon=True)
    worker.start()
    for _ in range(600):
        if stop.exists():
            return "stopped"
        worker.join(timeout=0.25)
        if not worker.is_alive():
            return "ready" if outcome == [0] else "permission"
    return "permission"


def handoff(directory, paths, stop):
    # Transmit cannot read another app's protected container. Only expose the
    # validated image bytes in a private, short-lived directory outside it.
    copies = []
    for source in map(Path, paths):
        if stop.exists():
            return []
        copy = directory / source.name
        with source.open("rb") as src, copy.open("xb") as dst:
            os.fchmod(dst.fileno(), 0o600)
            shutil.copyfileobj(src, dst, length=1024 * 1024)
            if dst.tell() != os.fstat(src.fileno()).st_size:
                raise OSError("Incomplete handoff")
        copies.append(str(copy))
    return copies


def deliver_copies(deliver, favorite, pin, paths, stop, subfolder):
    # An inherited TMPDIR can itself be inside Frame Review's container.
    preparing = True
    try:
        with tempfile.TemporaryDirectory(prefix="FrameReview-Transmit-", dir="/tmp") as tmp:
            copies = handoff(Path(tmp).resolve(), paths, stop)
            if not copies or stop.exists():
                yield "stopped"
                return
            preparing = False
            yield from deliver(favorite, pin, copies, stop, subfolder)
    except OSError:
        yield "handoff" if preparing else "error"


def transmit(favorite, pin, paths, stop, subfolder):
    # The launch-only path does not read a favorite or connect to a server.
    run = ["/usr/bin/osascript", str(SCRIPT)]
    ready = subprocess.run(run + ["prepare", str(stop)], capture_output=True, text=True)
    pid = ready.stdout.strip()
    if ready.returncode or not pid.isdigit():
        yield "stopped" if stop.exists() else "launch"
        return
    status = authorize(stop, int(pid))
    if status != "ready":
        yield status
        return
    # JSON on stdin avoids argument length limits and shell or AppleScript interpolation.
    with subprocess.Popen(run + ["deliver", pid, favorite, pin, str(stop), subfolder],
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as proc:
        proc.stdin.write(json.dumps(paths).encode("utf-8"))
        proc.stdin.close()
        for line in proc.stdout:
            yield line.decode("utf-8", errors="replace").strip()
        if proc.wait():
            yield "error"


def save(result, receipt):
    with tempfile.NamedTemporaryFile("w", dir=result.parent, delete=False) as out:
        json.dump(receipt, out)
        out.flush()
        os.fsync(out.fileno())
    os.replace(out.name, result)


def export(manifest, result, deliver=transmit):
    root = manifest.parent.resolve()
    if (manifest.name != "manifest.json" or manifest.is_symlink() or
            result.parent.resolve() != root or result.name != "result.json"):
        raise ValueError("Unexpected job paths")
    job = json.loads(manifest.read_bytes())
    identity = dict(protocolVersion=2, jobID=job["jobID"], extensionIdentifier=IDENTIFIER)
    ids = [capture["id"] for capture in job["captures"]]
    if (not ids or len(ids) != len(set(ids)) or str(uuid.UUID(job["jobID"])).upper() != root.name.upper()
            or any(job.get(key) != value for key, value in identity.items())):
        raise ValueError("Unexpected job")
    receipt = dict(identity, captures=[])
    # Claim the result before any interaction with Transmit. A job can run only once.
    with result.open("x") as out:
        json.dump(receipt, out)
    stop = root / "stop"
    if stop.exists():
        return
    try:
        favorite, pin, paths, subfolder = prepared(root, job)
    except (OSError, ValueError, KeyError, TypeError, AttributeError, RuntimeError):
        receipt["captures"] = [dict(id=cid, status="failed",
                                    message="Check file types, unique filenames, folder name and favorite ID.")
                               for cid in ids]
        save(result, receipt)
        return

    sending = False
    terminal = "error"
    completed = member = 0
    try:
        for event in deliver_copies(deliver, favorite, pin, paths, stop, subfolder):
            index = len(receipt["captures"])
            if event == "sending" and not sending and index < len(ids):
                sending = True
            elif event == "accepted" and sending:
                member += 1
                completed += 1
                if member == len(job["captures"][index]["files"]):
                    receipt["captures"].append(dict(id=ids[index], status="accepted",
                                                    outputIdentifier=Path(paths[completed - member]).name))
                    save(result, receipt)
                    member = 0
                sending = False
            else:
                terminal = event
                break
    except OSError:
        terminal = "error"
    index = len(receipt["captures"])
    if index == len(ids):
        return
    message = MESSAGES.get(terminal)
    if terminal.startswith("error ") and terminal[6:].lstrip("-").isdigit():
        message = f"Transmit returned AppleScript error {terminal[6:]}."
    if stop.exists() and not sending:
        message = MESSAGES["stopped"]
    if sending or member or not message:
        detail = f"{message} " if terminal.startswith("error ") and message else ""
        receipt["captures"].append(dict(id=ids[index], status="pending",
                                        message=detail + "Transmit did not confirm this upload. Check the transfer window."))
        index += 1
    for cid in ids[index:]:
        receipt["captures"].append(dict(id=cid, status="failed",
                                        message=message or "Stopped before sending this photo."))
    save(result, receipt)


if __name__ == "__main__":
    export(*map(Path, sys.argv[1:]))
