#!/usr/bin/env python3
"""Compare JPEG codestreams and MPF previews, and decode Ultra HDR independently."""

import argparse
import hashlib
import json
from pathlib import Path
import struct
import subprocess
import tempfile


XMP = b"http://ns.adobe.com/xap/1.0/\0"
EXTENDED = b"http://ns.adobe.com/xmp/extension/\0"
ISO = b"urn:iso:std:iso:ts:21496:-1\0"


def segments(jpeg):
    assert jpeg[:2] == b"\xff\xd8"
    offset = 2
    while offset < len(jpeg):
        start = offset
        assert jpeg[offset] == 0xff
        while jpeg[offset] == 0xff:
            offset += 1
        marker = jpeg[offset]
        offset += 1
        if marker == 0xda:
            yield marker, start, offset, len(jpeg)
            return
        length = int.from_bytes(jpeg[offset:offset + 2], "big")
        end = offset + length
        assert length >= 2 and end <= len(jpeg)
        yield marker, start, offset + 2, end
        offset = end
    raise ValueError("Missing JPEG start of scan")


def split_mpf(jpeg):
    for marker, _, payload, _ in segments(jpeg):
        if marker != 0xe2 or not jpeg[payload:].startswith(b"MPF\0"):
            continue
        base = payload + 4
        byte_order = {b"MM": ">", b"II": "<"}[jpeg[base:base + 2]]

        def read(format_string, relative):
            return struct.unpack_from(byte_order + format_string, jpeg, base + relative)

        directory, = read("I", 4)
        count, = read("H", directory)
        table_count, table = next((length, value) for tag, _, length, value in
                                  (read("HHII", directory + 2 + 12 * index) for index in range(count))
                                  if tag == 0xb002)
        assert table_count == 32
        _, declared_primary, _, _, _ = read("IIIHH", table)
        _, auxiliary_length, auxiliary_offset, _, _ = read("IIIHH", table + 16)
        boundary = base + auxiliary_offset
        assert boundary + auxiliary_length == len(jpeg)
        assert jpeg[boundary - 2:boundary + 2] == b"\xff\xd9\xff\xd8"
        assert jpeg[-2:] == b"\xff\xd9"
        primary = bytearray(jpeg[:boundary])
        for address in (base + table + 4, base + table + 24):
            primary[address:address + 4] = b"\0" * 4
        return bytes(primary), jpeg[boundary:], declared_primary, boundary
    return jpeg, None, len(jpeg), len(jpeg)


def unedited_primary_bytes(jpeg):
    result = bytearray(jpeg[:2])
    for marker, start, payload, end in segments(jpeg):
        if marker != 0xe1 or not jpeg[payload:end].startswith((XMP, EXTENDED)):
            result.extend(jpeg[start:end])
    return bytes(result)


def without_iso(jpeg):
    _, auxiliary, _, boundary = split_mpf(jpeg)
    assert auxiliary is not None
    data = bytearray(jpeg)
    for image, start in ((jpeg[:boundary], 0), (auxiliary, boundary)):
        matching = [payload for marker, _, payload, end in segments(image)
                    if marker == 0xe2 and image[payload:end].startswith(ISO)]
        assert len(matching) == 1
        # Hide only the identifier from the independent decoder. The MPF offsets and XMP lengths stay valid.
        data[start + matching[0]] = ord("U")
    return bytes(data)


def decode(executable, data, directory):
    image = directory / "decode.jpg"
    image.write_bytes(data)
    probe = subprocess.check_output([executable, "-m", "1", "-P", "-j", str(image)], text=True)
    assert "Ultra HDR Image: Yes" in probe
    hashes = {}
    for name, transfer, layout in (("sdr", "3", "3"), ("hdr", "1", "5")):
        output = directory / f"{name}.raw"
        subprocess.run([executable, "-m", "1", "-j", str(image), "-o", transfer, "-O", layout, "-u", "0", "-z", str(output)],
                       stdout=subprocess.DEVNULL, check=True)
        assert output.stat().st_size > 0
        hashes[name] = hashlib.sha256(output.read_bytes()).hexdigest()
    return {"gainMapProperties": probe.split("GainMap Metadata:", maxsplit=1)[1].strip().splitlines(), "pixelSHA256": hashes}


def verify(before, after, decoder, representation):
    original = before.read_bytes()
    edited = after.read_bytes()
    original_primary, original_aux, original_length, original_boundary = split_mpf(original)
    edited_primary, edited_aux, edited_length, edited_boundary = split_mpf(edited)
    unchanged = unedited_primary_bytes(original_primary)
    assert unchanged == unedited_primary_bytes(edited_primary)
    assert original_aux == edited_aux
    assert edited_length == edited_boundary
    rating = subprocess.check_output(["exiftool", "-s3", "-XMP-xmp:Rating", str(after)], text=True).strip()
    assert rating == "4"
    result = {"fixture": before.name, "unmodifiedPrimarySHA256": hashlib.sha256(unchanged).hexdigest(),
              "primaryLength": [original_length, edited_length], "primaryBoundary": [original_boundary, edited_boundary]}
    if original_aux is not None:
        result["unchangedAuxiliarySHA256"] = hashlib.sha256(original_aux).hexdigest()
    if representation is not None:
        with tempfile.TemporaryDirectory() as temp:
            directory = Path(temp)
            left, right = decode(decoder, original, directory), decode(decoder, edited, directory)
            assert left == right
            result[representation] = right
            if representation == "iso":
                left, right = decode(decoder, without_iso(original), directory), decode(decoder, without_iso(edited), directory)
                assert left == right
                result["xmp"] = right
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("before", type=Path)
    parser.add_argument("after", type=Path)
    parser.add_argument("--decoder", type=Path, help="Pinned libultrahdr v2.0.2 ultrahdr_app")
    parser.add_argument("--representation", choices=["iso", "xmp"])
    args = parser.parse_args()
    if (args.decoder is None) != (args.representation is None):
        parser.error("HDR decoding requires --decoder and --representation together")
    print(json.dumps(verify(args.before, args.after, args.decoder, args.representation), sort_keys=True))
