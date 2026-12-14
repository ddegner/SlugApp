#!/usr/bin/env python3
"""Export prepared captures to an existing local folder using the Frame Review protocol."""

import argparse
from contextlib import contextmanager
from dataclasses import dataclass
import fcntl
import json
import os
from pathlib import Path
import stat
import sys
import unicodedata
import uuid


VERSION = 1
IDENTIFIER = "org.framereview.local-folder"
FILE_KINDS = {"raw", "raster", "xmp", "adjustment", "audio"}
MANIFEST_LIMIT = 32 * 1024 * 1024
CAPTURE_LIMIT = 50_000
FILE_LIMIT = 16
TEXT_LIMIT = 4_096
CHUNK_SIZE = 1024 * 1024
READ_FLAGS = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
DIRECTORY_FLAGS = READ_FLAGS | os.O_DIRECTORY
WRITE_FLAGS = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW


class ExportStopped(Exception):
    """A job-local cooperative stop was requested."""


@dataclass(frozen=True)
class PreparedFile:
    name: str
    byte_count: int


@dataclass(frozen=True)
class Capture:
    identifier: str
    files: list[PreparedFile]


@dataclass(frozen=True)
class Manifest:
    job_id: str
    destination: str
    captures: list[Capture]
    version: int

    def receipt(self, captures):
        return {
            "protocolVersion": self.version,
            "jobID": self.job_id,
            "extensionIdentifier": IDENTIFIER,
            "captures": captures,
        }


def unique_json_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"Repeated JSON key: {key}")
        result[key] = value
    return result


def read_json(directory, name):
    with open_regular(directory, name) as (stream, info):
        if info.st_size > MANIFEST_LIMIT:
            raise ValueError("Protocol file is too large.")
        data = stream.read(MANIFEST_LIMIT + 1)
    if len(data) > MANIFEST_LIMIT:
        raise ValueError("Protocol file is too large.")
    return json.loads(data.decode("utf-8"), object_pairs_hook=unique_json_object)


def canonical_uuid(value):
    if not isinstance(value, str) or len(value) != 36:
        raise ValueError("Expected a UUID.")
    canonical = str(uuid.UUID(value))
    if value.lower() != canonical:
        raise ValueError("Expected a hyphenated UUID.")
    return canonical


def valid_leaf(name):
    return (bool(name) and name not in (".", "..") and ":" not in name and "\0" not in name
            and len(name.encode("utf-8")) <= 255)


def parse_manifest(document):
    if (not isinstance(document, dict) or type(document.get("protocolVersion")) is not int
            or document["protocolVersion"] not in (VERSION, 2) or document.get("extensionIdentifier") != IDENTIFIER):
        raise ValueError("Expected a v1 or v2 Local Folder manifest.")
    job_id = document.get("jobID")
    canonical_uuid(job_id)
    destination = document.get("destination")
    if (not isinstance(destination, str) or not os.path.isabs(destination)
            or "\0" in destination or ".." in Path(destination).parts):
        raise ValueError("The destination must be an absolute folder path.")
    if document.get("options") != {}:
        raise ValueError("Local Folder takes no options.")
    entries = document.get("captures")
    if not isinstance(entries, list) or not 1 <= len(entries) <= CAPTURE_LIMIT:
        raise ValueError("The manifest has an invalid capture count.")

    captures = []
    identifiers = set()
    for entry in entries:
        if not isinstance(entry, dict):
            raise ValueError("Invalid capture entry.")
        capture_id = entry.get("id")
        canonical_id = canonical_uuid(capture_id)
        if canonical_id in identifiers:
            raise ValueError("Repeated capture ID.")
        identifiers.add(canonical_id)
        files = entry.get("files")
        if not isinstance(files, list) or not 1 <= len(files) <= FILE_LIMIT:
            raise ValueError("The capture has an invalid file count.")
        prepared = []
        names = set()
        for file in files:
            if not isinstance(file, dict) or not isinstance(file.get("path"), str):
                raise ValueError("Invalid prepared file entry.")
            parts = file["path"].split("/")
            if len(parts) != 3 or parts[:2] != ["files", capture_id] or not valid_leaf(parts[2]):
                raise ValueError("Prepared paths must be files/<capture ID>/<filename>.")
            name = parts[2]
            name_key = unicodedata.normalize("NFC", name.casefold())
            if name_key in names:
                raise ValueError("Repeated output filename in one capture.")
            names.add(name_key)
            kind = file.get("kind")
            byte_count = file.get("byteCount")
            if not isinstance(kind, str) or kind not in FILE_KINDS:
                raise ValueError("Unsupported file kind.")
            if type(byte_count) is not int or not 0 <= byte_count <= 2**63 - 1:
                raise ValueError("Invalid prepared file size.")
            prepared.append(PreparedFile(name, byte_count))
        captures.append(Capture(capture_id, prepared))
    return Manifest(job_id, str(Path(destination)), captures, document["protocolVersion"])


@contextmanager
def open_directory(path, parent=None):
    descriptor = os.open(path, DIRECTORY_FLAGS, dir_fd=parent)
    try:
        yield descriptor
    finally:
        os.close(descriptor)


@contextmanager
def create_directory(parent, name):
    try:
        os.mkdir(name, mode=0o700, dir_fd=parent)
    except FileExistsError:
        pass
    with open_directory(name, parent) as descriptor:
        yield descriptor


@contextmanager
def open_regular(directory, name):
    with os.fdopen(os.open(name, READ_FLAGS, dir_fd=directory), "rb") as stream:
        info = os.fstat(stream.fileno())
        if not stat.S_ISREG(info.st_mode):
            raise ValueError(f"{name} is not a regular file.")
        yield stream, info


def revision(info):
    return (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns)


def check_revision(directory, name, expected):
    current = os.stat(name, dir_fd=directory, follow_symlinks=False)
    if not stat.S_ISREG(current.st_mode) or revision(current) != revision(expected):
        raise ValueError(f"{name} changed during export.")


def check_directory(parent, name, descriptor):
    current = os.stat(name, dir_fd=parent, follow_symlinks=False)
    opened = os.fstat(descriptor)
    if not stat.S_ISDIR(current.st_mode) or (current.st_dev, current.st_ino) != (opened.st_dev, opened.st_ino):
        raise ValueError("An export folder changed during export.")


def check_stop(job_directory):
    try:
        marker = os.stat("stop", dir_fd=job_directory, follow_symlinks=False)
    except FileNotFoundError:
        return
    if stat.S_ISREG(marker.st_mode):
        raise ExportStopped


def verify_existing(source, destination, name, byte_count, job_directory):
    with open_regular(destination, name) as (existing, info):
        if info.st_size != byte_count:
            raise ValueError(f"Different file already exists: {name}")
        source.seek(0)
        remaining = byte_count
        while remaining:
            check_stop(job_directory)
            reference = source.read(min(remaining, CHUNK_SIZE))
            if not reference or existing.read(len(reference)) != reference:
                raise ValueError(f"Different file already exists: {name}")
            remaining -= len(reference)
        if existing.read(1):
            raise ValueError(f"Different file already exists: {name}")
        check_revision(destination, name, info)


@contextmanager
def temporary_file(directory):
    name = f".frame-review-{uuid.uuid4()}.partial"
    descriptor = os.open(name, WRITE_FLAGS, mode=0o600, dir_fd=directory)
    with os.fdopen(descriptor, "wb") as stream:
        opened = os.fstat(stream.fileno())
        try:
            yield name, stream
        finally:
            try:
                current = os.stat(name, dir_fd=directory, follow_symlinks=False)
            except FileNotFoundError:
                pass
            else:
                if (current.st_dev, current.st_ino) != (opened.st_dev, opened.st_ino):
                    raise ValueError(f"Temporary file changed during export: {name}")
                os.unlink(name, dir_fd=directory)


def copy_file(prepared, destination, file, job_directory, *, exclusive=False):
    check_stop(job_directory)
    name, byte_count = file.name, file.byte_count
    with open_regular(prepared, name) as (source, info):
        if info.st_size != byte_count:
            raise ValueError(f"Prepared file size changed: {name}")
        if not exclusive:
            try:
                verify_existing(source, destination, name, byte_count, job_directory)
            except FileNotFoundError:
                pass
            else:
                check_revision(prepared, name, info)
                return
        source.seek(0)
        with temporary_file(destination) as (temporary, output):
            remaining = byte_count
            while remaining:
                check_stop(job_directory)
                data = source.read(min(remaining, CHUNK_SIZE))
                if not data:
                    raise ValueError(f"Prepared file ended early: {name}")
                output.write(data)
                remaining -= len(data)
            if source.read(1):
                raise ValueError(f"Prepared file grew: {name}")
            output.flush()
            os.fsync(output.fileno())
            check_revision(prepared, name, info)
            check_stop(job_directory)
            try:
                # A new link publishes the finished copy and fails if its name is occupied.
                os.link(temporary, name, src_dir_fd=destination, dst_dir_fd=destination, follow_symlinks=False)
            except FileExistsError:
                if exclusive:
                    raise
            verify_existing(source, destination, name, byte_count, job_directory)
        check_revision(prepared, name, info)


def perform_capture(capture, prepared_root, destination_job, job_name, job_directory):
    capture_name = canonical_uuid(capture.identifier)
    with open_directory(capture.identifier, prepared_root) as prepared:
        with create_directory(destination_job, capture_name) as destination:
            for file in capture.files:
                copy_file(prepared, destination, file, job_directory)
            os.fsync(destination)
            check_directory(destination_job, capture_name, destination)
        check_directory(prepared_root, capture.identifier, prepared)
    return {"id": capture.identifier, "status": "accepted", "outputIdentifier": f"{job_name}/{capture_name}"}


def failure(capture, error):
    return {"id": capture.identifier, "status": "failed", "message": str(error)[:512]}


def perform(manifest, job_directory, already_accepted):
    job_name = canonical_uuid(manifest.job_id)
    outcomes = dict(already_accepted)
    remaining = [capture for capture in manifest.captures if capture.identifier not in outcomes]
    if not remaining:
        return manifest.receipt([outcomes[capture.identifier] for capture in manifest.captures])

    try:
        check_stop(job_directory)
        with open_directory("files", job_directory) as prepared:
            with open_directory(manifest.destination) as destination:
                with create_directory(destination, job_name) as destination_job:
                    synced_job_link = False
                    for capture in remaining:
                        check_stop(job_directory)
                        try:
                            outcome = perform_capture(capture, prepared, destination_job, job_name, job_directory)
                            os.fsync(destination_job)
                            if not synced_job_link:
                                os.fsync(destination)
                                synced_job_link = True
                            check_directory(destination, job_name, destination_job)
                            check_directory(None, manifest.destination, destination)
                        except (OSError, ValueError) as error:
                            outcomes[capture.identifier] = failure(capture, error)
                            break
                        outcomes[capture.identifier] = outcome
    except (ExportStopped, KeyboardInterrupt):
        pass
    except (OSError, ValueError) as error:
        for capture in remaining:
            if capture.identifier not in outcomes:
                outcomes[capture.identifier] = failure(capture, error)
                break
    for capture in remaining:
        outcomes.setdefault(capture.identifier, {"id": capture.identifier, "status": "pending"})
    return manifest.receipt([outcomes[capture.identifier] for capture in manifest.captures])


def perform_flat(manifest, job_directory):
    """The host has already resolved the protocol 2 destination and filenames."""
    outcomes = []
    active = False
    try:
        with open_directory("files", job_directory) as prepared_root, open_directory(manifest.destination) as destination:
            def key(name):
                return unicodedata.normalize("NFC", name.casefold())

            occupied = set(map(key, os.listdir(destination)))
            for capture in manifest.captures:
                check_stop(job_directory)
                with open_directory(capture.identifier, prepared_root) as prepared:
                    for file in capture.files:
                        if key(file.name) in occupied:
                            raise ValueError(f"Filename already in use: {file.name}")
                        occupied.add(key(file.name))
                        with open_regular(prepared, file.name) as (_, info):
                            if info.st_size != file.byte_count:
                                raise ValueError(f"File size changed: {file.name}")
            for capture in manifest.captures:
                check_stop(job_directory)
                check_directory(None, manifest.destination, destination)
                with open_directory(capture.identifier, prepared_root) as prepared:
                    active = True
                    for file in capture.files:
                        copy_file(prepared, destination, file, job_directory, exclusive=True)
                    os.fsync(destination)
                    check_directory(None, manifest.destination, destination)
                    check_directory(prepared_root, capture.identifier, prepared)
                outcomes.append(dict(id=capture.identifier, status="accepted", outputIdentifier=capture.files[0].name))
                active = False
    except (ExportStopped, KeyboardInterrupt, OSError, ValueError) as error:
        for capture in manifest.captures[len(outcomes):]:
            outcomes.append(dict(id=capture.identifier, status="pending" if active else "failed",
                                 message=str(error)[:512] or "Stopped."))
            active = False
    return manifest.receipt(outcomes)


def valid_receipt_text(value):
    return value is None or (isinstance(value, str) and "\0" not in value and len(value.encode("utf-8")) <= TEXT_LIMIT)


def existing_receipt(directory, name, manifest):
    try:
        previous = os.stat(name, dir_fd=directory, follow_symlinks=False)
        receipt = read_json(directory, name)
    except FileNotFoundError:
        return None, {}
    job_name = canonical_uuid(manifest.job_id)
    if (not isinstance(receipt, dict) or type(receipt.get("protocolVersion")) is not int
            or receipt["protocolVersion"] != VERSION or receipt.get("extensionIdentifier") != IDENTIFIER
            or not isinstance(receipt.get("captures"), list) or not isinstance(receipt.get("jobID"), str)
            or receipt["jobID"].lower() != job_name):
        raise ValueError("The result path already holds another file.")
    check_revision(directory, name, previous)
    expected = {canonical_uuid(capture.identifier): capture.identifier for capture in manifest.captures}
    if len(receipt["captures"]) > len(expected):
        raise ValueError("The existing result has too many captures.")
    accepted = {}
    seen = set()
    for outcome in receipt["captures"]:
        if not isinstance(outcome, dict) or not isinstance(outcome.get("id"), str):
            raise ValueError("The existing result has an invalid capture.")
        identifier = canonical_uuid(outcome["id"])
        status = outcome.get("status")
        output = outcome.get("outputIdentifier")
        if (identifier not in expected or identifier in seen or status not in ("accepted", "failed", "pending")
                or not valid_receipt_text(output) or not valid_receipt_text(outcome.get("message"))):
            raise ValueError("The existing result has an invalid capture.")
        seen.add(identifier)
        if status == "accepted":
            if output != f"{job_name}/{identifier}":
                raise ValueError("The existing result has an invalid accepted capture.")
            accepted[expected[identifier]] = {key: outcome[key] for key in ("id", "status", "outputIdentifier", "message")
                                              if key in outcome}
    return previous, accepted


def publish_receipt(directory, name, receipt, previous):
    data = json.dumps(receipt, ensure_ascii=True).encode("utf-8") + b"\n"
    if len(data) > MANIFEST_LIMIT:
        raise ValueError("Protocol file is too large.")
    with temporary_file(directory) as (temporary, stream):
        stream.write(data)
        stream.flush()
        os.fsync(stream.fileno())
        if previous is not None:
            check_revision(directory, name, previous)
            os.replace(temporary, name, src_dir_fd=directory, dst_dir_fd=directory)
        else:
            os.link(temporary, name, src_dir_fd=directory, dst_dir_fd=directory, follow_symlinks=False)
    os.fsync(directory)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("manifest", type=Path)
    parser.add_argument("result", type=Path)
    arguments = parser.parse_args()
    manifest_path, result_path = arguments.manifest, arguments.result
    try:
        if (not manifest_path.is_absolute() or not result_path.is_absolute() or ".." in manifest_path.parts
                or manifest_path.parent != result_path.parent or manifest_path.name == result_path.name
                or "stop" in (manifest_path.name, result_path.name)):
            raise ValueError("Use two distinct absolute protocol file paths in the same job folder.")
        with open_directory(manifest_path.parent) as directory:
            try:
                fcntl.flock(directory, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError as error:
                raise ValueError("This export job is already running.") from error
            manifest = parse_manifest(read_json(directory, manifest_path.name))
            if manifest.version == 2:
                publish_receipt(directory, result_path.name, manifest.receipt([]), None)
                previous = os.stat(result_path.name, dir_fd=directory, follow_symlinks=False)
                receipt = perform_flat(manifest, directory)
            else:
                previous, already_accepted = existing_receipt(directory, result_path.name, manifest)
                receipt = perform(manifest, directory, already_accepted)
            check_directory(None, manifest_path.parent, directory)
            publish_receipt(directory, result_path.name, receipt, previous)
    except (OSError, ValueError, RecursionError) as error:
        print(f"Local Folder: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
