#!/usr/bin/env python3
"""Generate baseline MPF, stereo MPO, and pinned libultrahdr reference fixtures."""

import argparse
import hashlib
import json
from pathlib import Path
import shutil
import struct
import subprocess


PARIS_SHA256 = "c95592f9bbe4c84395db3b1d89b55f0419d289d5dea9fcfe2d988a620596ad64"
LIBULTRAHDR_SHA256 = "aa8d193bb887c348c419780511dd03b374f4e07af8812b6d3f80c8537cf1ef2c"
PIXEL_SHA256 = "b52c5f4b9f7c8e831ebe78c3338d6ed1b9a4d3aa4b6c30be7a1851294e094403"
APPLE_LEGACY_SHA256 = "2e4310a0dd37a98678e057e25d936bbc4f936bb6fe17380c0ce99e58ecaa603b"


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def without_xmp(jpeg):
    assert jpeg[:2] == b"\xff\xd8"
    result = bytearray(jpeg[:2])
    start = 2
    while start < len(jpeg):
        assert jpeg[start] == 0xff
        marker = jpeg[start + 1]
        if marker == 0xda:
            return bytes(result + jpeg[start:])
        size = int.from_bytes(jpeg[start + 2:start + 4], "big")
        end = start + 2 + size
        assert size >= 2 and end <= len(jpeg)
        if marker != 0xe1:
            result.extend(jpeg[start:end])
        start = end
    raise ValueError("Missing JPEG start of scan")


def multi_picture(primary, auxiliary, image_type):
    # The two MP Entry records follow a three-entry TIFF directory.
    directory = bytes.fromhex("0003 b000000700000004 30313030 b00100040000000100000002 b00200070000002000000032 00000000")
    header = b"MPF\0MM" + struct.pack(">HI", 42, 8) + directory
    primary_size = len(primary) + 4 + len(header) + 32
    entries = struct.pack(">IIIHH", 0x20030000, primary_size, 0, 0, 0)
    entries += struct.pack(">IIIHH", image_type, len(auxiliary), primary_size - 10, 0, 0)
    payload = header + entries
    return primary[:2] + b"\xff\xe2" + struct.pack(">H", len(payload) + 2) + payload + primary[2:] + auxiliary


def write_hdr_intent(path):
    width = height = 96
    with path.open("wb") as output:
        for y in range(height):
            for x in range(width):
                red = 100 + 880 * x // (width - 1)
                green = 100 + 880 * y // (height - 1)
                blue = 100 + 880 * (x + y) // (width + height - 2)
                output.write(struct.pack("<I", red | (green << 10) | (blue << 20) | (3 << 30)))


def generate(args):
    references = ((args.paris, PARIS_SHA256), (args.pixel, PIXEL_SHA256), (args.apple_legacy, APPLE_LEGACY_SHA256),
                  (args.libultrahdr, LIBULTRAHDR_SHA256))
    for path, expected in references:
        if sha256(path) != expected:
            raise ValueError(f"Unexpected SHA-256 for {path}")
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=False)
    shutil.copyfile(args.paris, output / "paris_extended_xmp.jpg")
    shutil.copyfile(args.pixel, output / "pixel-01.jpg")
    shutil.copyfile(args.apple_legacy, output / "apple_gainmap_old.jpg")
    paris = args.paris.read_bytes()
    baseline = without_xmp(paris)
    (output / "clean-mpf.jpg").write_bytes(multi_picture(baseline, baseline, 0x010001))
    (output / "clean-mpf-extended.jpg").write_bytes(multi_picture(paris, baseline, 0x010001))
    (output / "stereo.mpo").write_bytes(multi_picture(baseline, baseline, 0x020002))

    source = output / "libultrahdr-2.0.2"
    subprocess.run(["tar", "-xzf", str(args.libultrahdr.resolve()), "-C", str(output)], check=True)
    intent = output / "hdr-intent-rgba1010102.raw"
    write_hdr_intent(intent)
    for variant, xmp, iso in (("xmp", "ON", "OFF"), ("dual", "ON", "ON"), ("iso-only", "OFF", "ON")):
        build = output / f"ultrahdr-{variant}"
        configure = ["cmake", "-S", str(source), "-B", str(build), "-DCMAKE_BUILD_TYPE=Release",
                     f"-DUHDR_WRITE_XMP={xmp}", f"-DUHDR_WRITE_ISO={iso}", "-DUHDR_BUILD_TESTS=OFF",
                     "-DUHDR_BUILD_BENCHMARK=OFF"]
        if args.cmake_prefix:
            configure.append(f"-DCMAKE_PREFIX_PATH={args.cmake_prefix}")
        subprocess.run(configure, check=True)
        subprocess.run(["cmake", "--build", str(build), "--parallel", "5"], check=True)
        subprocess.run([str(build / "ultrahdr_app"), "-m", "0", "-p", str(intent), "-w", "96", "-h", "96",
                        "-a", "5", "-t", "1", "-R", "1", "-s", "2", "-M", "0",
                        "-z", str(output / f"android-{variant}.jpg")], check=True)

    fixtures = sorted((*output.glob("*.jpg"), *output.glob("*.mpo")))
    (output / "advanced-jpeg-sha256.json").write_text(json.dumps({file.name: sha256(file) for file in fixtures}, indent=2) + "\n")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--paris", required=True, type=Path, help="libavif v1.3.0 paris_extended_xmp.jpg")
    parser.add_argument("--pixel", required=True, type=Path, help="Pinned Ultra_HDR_Samples_Originals_01.jpg")
    parser.add_argument("--apple-legacy", required=True, type=Path,
                        help="libavif at 44a9df9b2d367021ac1d110b8f0cfa94f7569401 apple_gainmap_old.jpg")
    parser.add_argument("--libultrahdr", required=True, type=Path, help="Pinned libultrahdr v2.0.2 tarball")
    parser.add_argument("--cmake-prefix", help="Optional CMake search prefix for the system JPEG library")
    generate(parser.parse_args())
