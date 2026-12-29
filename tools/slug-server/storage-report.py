"""Report apparent recovery bytes without reading photo data or removing anything."""
import argparse
import json
import os
from pathlib import Path
import re
import stat

UUID = r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}"
record = re.compile(UUID + r"\.(json|trash|progress)")
hidden = re.compile(r"\.slug-(trash|undo|folder)-" + UUID)


def report(root, receipts):
    totals = {name: {"files": 0, "bytes": 0} for name in
              ("receipts", "trash_receipts", "in_progress", "trash", "undo", "folder")}
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    skipped = 0

    def scan(fd, device, category=None, records=False):
        nonlocal skipped
        with os.scandir(fd) as entries:
            for entry in entries:
                info = entry.stat(follow_symlinks=False)
                if stat.S_ISLNK(info.st_mode) or info.st_dev != device:
                    skipped += 1
                    continue
                group = category
                if records:
                    match = record.fullmatch(entry.name)
                    if not match:
                        continue
                    group = {"json": "receipts", "trash": "trash_receipts", "progress": "in_progress"}[match[1]]
                elif not group:
                    match = hidden.fullmatch(entry.name)
                    group = match[1] if match else None
                if group and stat.S_ISREG(info.st_mode):
                    totals[group]["files"] += 1
                    totals[group]["bytes"] += info.st_size
                elif not records and stat.S_ISDIR(info.st_mode):
                    child = os.open(entry.name, flags, dir_fd=fd)
                    try:
                        opened = os.fstat(child)
                        if not os.path.samestat(info, opened):
                            raise OSError("Folder changed during scan. Run the report again.")
                        scan(child, device, group)
                    finally:
                        os.close(child)

    for path in (receipts, root):
        fd = os.open(path, flags)
        try:
            scan(fd, os.fstat(fd).st_dev, records=path == receipts)
        finally:
            os.close(fd)
    return {"storage": totals, "skipped_links_or_other_volumes": skipped}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("photos", type=Path)
    parser.add_argument("receipts", type=Path)
    args = parser.parse_args()
    if args.receipts.resolve().is_relative_to(args.photos.resolve()):
        parser.error("Keep the receipt directory outside the shared folder.")
    print(json.dumps(report(args.photos, args.receipts), indent=2))
