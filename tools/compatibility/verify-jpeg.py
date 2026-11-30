#!/usr/bin/env python3
"""Check an ordinary JPEG metadata save with Pillow and ExifTool."""

import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import xml.etree.ElementTree as ET

from PIL import Image


FRAME_MARKERS = set(range(0xc0, 0xd0)) - {0xc4, 0xc8, 0xcc}
ICC_IDENTIFIER = b"ICC_PROFILE\0"
XMP_IDENTIFIER = b"http://ns.adobe.com/xap/1.0/\0"
PHOTOSHOP_IDENTIFIER = b"Photoshop 3.0\0"
IPTC_RESOURCE = 0x0404
IPTC_DIGEST_RESOURCE = 0x0425
EDITED_IPTC_DATASETS = {(2, 25), (2, 120)}


def jpeg_markers(data):
    assert data[:2] == b"\xff\xd8"
    offset = 2
    scanning = False
    while offset < len(data):
        if scanning:
            offset = data.index(0xff, offset)
        start = offset
        assert data[offset] == 0xff
        while data[offset] == 0xff:
            offset += 1
        marker = data[offset]
        offset += 1
        if scanning and marker == 0:
            continue
        if scanning and 0xd0 <= marker <= 0xd7:
            yield marker, start, offset, offset
            continue
        if marker == 0xd9:
            assert offset == len(data)
            return
        size = int.from_bytes(data[offset:offset + 2], "big")
        end = offset + size
        assert size >= 2 and end <= len(data)
        yield marker, start, offset + 2, end
        scanning = marker == 0xda
        offset = end
    raise ValueError("Missing end of image")


def image_bytes(data):
    kept = bytearray(data[:2])
    for marker, start, payload_start, end in jpeg_markers(data):
        if marker == 0xda:
            return bytes(kept) + data[start:]
        payload = data[payload_start:end]
        writable = (marker == 0xe1 and payload.startswith(XMP_IDENTIFIER)
                    or marker == 0xed and payload.startswith(PHOTOSHOP_IDENTIFIER))
        if not writable:
            kept.extend(data[start:end])
    raise ValueError("Missing start of scan")


def jpeg_layout(data):
    layout = {"adobeTransform": None, "restartIntervals": [], "restartMarkers": 0, "scanComponents": []}
    icc_parts = []
    for marker, _, start, end in jpeg_markers(data):
        payload = data[start:end]
        if marker in FRAME_MARKERS:
            count = payload[5]
            assert "startOfFrame" not in layout and len(payload) == 6 + 3 * count
            layout.update({
                "startOfFrame": f"SOF{marker - 0xc0}", "precision": payload[0],
                "height": int.from_bytes(payload[1:3], "big"), "width": int.from_bytes(payload[3:5], "big"),
                "components": [{"id": code, "sampling": [sample >> 4, sample & 15]}
                               for code, sample in zip(payload[6::3], payload[7::3], strict=True)],
            })
        elif marker == 0xee and payload.startswith(b"Adobe"):
            assert len(payload) >= 12 and layout["adobeTransform"] is None
            layout["adobeTransform"] = payload[11]
            if len(payload) > 12:
                layout["adobeAPP14TrailingBytes"] = len(payload) - 12
        elif marker == 0xe2 and payload.startswith(ICC_IDENTIFIER):
            assert len(payload) > len(ICC_IDENTIFIER) + 2
            sequence, total = payload[len(ICC_IDENTIFIER):len(ICC_IDENTIFIER) + 2]
            icc_parts.append((sequence, total, payload[len(ICC_IDENTIFIER) + 2:]))
        elif marker == 0xdd:
            assert len(payload) == 2
            layout["restartIntervals"].append(int.from_bytes(payload, "big"))
        elif marker == 0xda:
            assert len(payload) == 4 + 2 * payload[0]
            layout["scanComponents"].append(list(payload[1:1 + 2 * payload[0]:2]))
        elif 0xd0 <= marker <= 0xd7:
            layout["restartMarkers"] += 1
    assert "startOfFrame" in layout and layout["scanComponents"]
    if icc_parts:
        assert {total for _, total, _ in icc_parts} == {len(icc_parts)}
        assert sorted(sequence for sequence, _, _ in icc_parts) == list(range(1, len(icc_parts) + 1))
        profile = b"".join(part for _, _, part in sorted(icc_parts))
        assert profile[36:40] == b"acsp" and int.from_bytes(profile[:4], "big") == len(profile)
        layout["iccProfile"] = {"app2Sequence": [sequence for sequence, _, _ in icc_parts], "bytes": len(profile),
                                "sha256": hashlib.sha256(profile).hexdigest()}
    return layout


def decoded_image_hashes(path):
    with Image.open(path) as image:
        image.load()
        profile = image.info.get("icc_profile")
        return {"decodedPixelSHA256": hashlib.sha256(image.tobytes()).hexdigest(),
                "iccSHA256": hashlib.sha256(profile).hexdigest() if profile is not None else None}


def metadata(path):
    return json.loads(subprocess.check_output([
        "exiftool", "-j", "-n", "-G1", "-s", "-EXIF:Orientation", "-EXIF:DateTimeOriginal",
        "-EXIF:OffsetTimeOriginal", "-IPTC:Urgency", "-IPTC:Keywords", "-IPTC:Caption-Abstract",
        "-XMP-dc:Description", "-XMP-xmp:Rating", str(path),
    ]))[0]


def has_explicit_empty_subject(path):
    packet = subprocess.check_output(["exiftool", "-b", "-XMP", str(path)])
    namespaces = {"dc": "http://purl.org/dc/elements/1.1/",
                  "rdf": "http://www.w3.org/1999/02/22-rdf-syntax-ns#"}
    try:
        root = ET.fromstring(packet)
    except ET.ParseError:
        if not packet.endswith(b"\0"):
            raise
        root = ET.fromstring(packet.rstrip(b"\0"))
    if any(f"{{{namespaces['dc']}}}subject" in element.attrib for element in root.iter()):
        return False
    subjects = root.findall(".//dc:subject", namespaces)
    if len(subjects) != 1 or len(subjects[0]) != 1:
        return False
    bag = subjects[0].find("rdf:Bag", namespaces)
    return bag is not None and len(bag) == 0 and not (bag.text or "").strip()


def photoshop_resources(jpeg):
    segments = []
    for marker, _, start, end in jpeg_markers(jpeg):
        payload = jpeg[start:end]
        if marker != 0xed or not payload.startswith(PHOTOSHOP_IDENTIFIER):
            continue
        resources = []
        offset = len(PHOTOSHOP_IDENTIFIER)
        while offset < len(payload):
            assert len(payload) - offset >= 12 and payload[offset:offset + 4] == b"8BIM", "Invalid Photoshop resource"
            resource_id = int.from_bytes(payload[offset + 4:offset + 6], "big")
            name_size = 1 + payload[offset + 6]
            length_at = offset + 6 + name_size + name_size % 2
            assert length_at + 4 <= len(payload), "Invalid Photoshop resource name"
            size = int.from_bytes(payload[length_at:length_at + 4], "big")
            value_at = length_at + 4
            value_end = value_at + size
            resource_end = value_end + size % 2
            assert resource_end <= len(payload), "Truncated Photoshop resource"
            resources.append((resource_id, payload[offset:length_at], payload[value_at:value_end],
                              payload[value_end:resource_end]))
            offset = resource_end
        segments.append(resources)
    return segments


def unedited_iim(data):
    records = []
    offset = 0
    while offset < len(data):
        assert len(data) - offset >= 5 and data[offset] == 0x1c, "Invalid IPTC dataset"
        start = offset
        dataset_id = (data[offset + 1], data[offset + 2])
        size = int.from_bytes(data[offset + 3:offset + 5], "big")
        offset += 5
        if size & 0x8000:
            count = size & 0x7fff
            assert 1 <= count <= 4 and offset + count <= len(data), "Invalid extended IPTC length"
            size = int.from_bytes(data[offset:offset + count], "big")
            offset += count
        offset += size
        assert offset <= len(data), "Truncated IPTC dataset"
        if dataset_id not in EDITED_IPTC_DATASETS:
            records.append(data[start:offset])
    return records


def verify_photoshop(before, after):
    left, right = photoshop_resources(before), photoshop_resources(after)

    def iptc(segments):
        packets = [value for segment in segments for resource_id, _, value, _ in segment
                   if resource_id == IPTC_RESOURCE and value]
        assert len(packets) <= 1, "Competing Photoshop IPTC resources"
        return packets[0] if packets else b""

    old_iptc, new_iptc = iptc(left), iptc(right)
    records = unedited_iim(old_iptc)
    assert records == unedited_iim(new_iptc), "Unrelated IPTC datasets changed"
    old_digest = hashlib.md5(old_iptc).digest()
    new_digest = hashlib.md5(new_iptc).digest()
    protected_count = 0
    for old_segment, new_segment in zip(left, right, strict=True):
        for old, new in zip(old_segment, new_segment, strict=True):
            resource_id, header, value, padding = old
            assert (resource_id, header) == new[:2], "Photoshop resource identity changed"
            if resource_id == IPTC_RESOURCE and value != new[2]:
                continue
            if resource_id == IPTC_DIGEST_RESOURCE and value == old_digest:
                assert (new_digest, padding) == new[2:], "Photoshop IPTC digest does not match the edit"
                continue
            assert old == new, f"Protected Photoshop resource {resource_id:#06x} changed"
            protected_count += 1
    return {"uneditedIPTCDatasets": len(records), "unchangedPhotoshopResources": protected_count}


def verify(before, after):
    left, right = metadata(before), metadata(after)
    immutable = ("IFD0:Orientation", "ExifIFD:DateTimeOriginal", "ExifIFD:OffsetTimeOriginal", "IPTC:Urgency")
    assert all(left.get(key) == right.get(key) for key in immutable)
    assert right["XMP-xmp:Rating"] == 4
    assert right["XMP-dc:Description"] == "Frame Review compatibility receipt"
    if "IPTC:Caption-Abstract" in left or "IPTC:Caption-Abstract" in right:
        assert right["IPTC:Caption-Abstract"] == right["XMP-dc:Description"]
    assert "IPTC:Keywords" not in right and has_explicit_empty_subject(after)
    return {"fixture": before.name, **verify_image_preservation(before, after),
            "verifiedPhotoshop": verify_photoshop(before.read_bytes(), after.read_bytes()),
            "verifiedEditorialTags": {"xmpDescription": right["XMP-dc:Description"],
                                      "iptcCaption": right.get("IPTC:Caption-Abstract"),
                                      "xmpRating": right["XMP-xmp:Rating"], "keywordsExplicitlyCleared": True},
            "verifiedUnchangedTags": {key: right[key] for key in immutable if key in right}}


def verify_image_preservation(before, after):
    decoded = decoded_image_hashes(before)
    assert decoded == decoded_image_hashes(after)
    before_bytes, after_bytes = before.read_bytes(), after.read_bytes()
    code_stream = image_bytes(before_bytes)
    assert code_stream == image_bytes(after_bytes)
    layout = jpeg_layout(before_bytes)
    assert layout == jpeg_layout(after_bytes)
    def xmp_padding(data):
        for marker, _, start, end in jpeg_markers(data):
            if marker == 0xe1 and data[start:end].startswith(XMP_IDENTIFIER):
                packet = data[start + len(XMP_IDENTIFIER):end]
                return len(packet) - len(packet.rstrip(b"\0"))
        return None

    if (padding := xmp_padding(before_bytes)) is not None:
        assert padding == xmp_padding(after_bytes), "JPEG's standard XMP padding changed"
    if profile := layout.get("iccProfile"):
        assert profile["sha256"] == decoded["iccSHA256"]
    return {**decoded,
            "unmodifiedJPEGBytesSHA256": hashlib.sha256(code_stream).hexdigest(),
            "jpegLayout": layout}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("before", type=Path)
    parser.add_argument("after", type=Path, nargs="?")
    parser.add_argument("--inspect", action="store_true", help="Inspect encoding markers in one standalone JPEG")
    args = parser.parse_args()
    if args.inspect == (args.after is not None):
        parser.error("Provide before/after files for verification or one file with --inspect")
    result = jpeg_layout(args.before.read_bytes()) if args.inspect else verify(args.before, args.after)
    print(json.dumps(result, sort_keys=True))
