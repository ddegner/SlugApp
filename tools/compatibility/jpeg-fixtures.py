#!/usr/bin/env python3
"""Generate the ordinary and malformed JPEGs for the compatibility matrix."""

import argparse
import hashlib
from io import BytesIO
import json
from pathlib import Path
import struct
import subprocess
from tempfile import TemporaryDirectory

from PIL import Image


PROFILES = Path("/System/Library/ColorSync/Profiles")
COLORS = {
    "gray": ("L", "Generic Gray Gamma 2.2 Profile.icc"),
    "rgb": ("RGB", "sRGB Profile.icc"),
    "cmyk": ("CMYK", "Generic CMYK Profile.icc"),
}


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def segment(marker, payload):
    return bytes([0xff, marker]) + struct.pack(">H", len(payload) + 2) + payload


def patterned_rgb(width, height):
    source = Image.new("RGB", (width, height))
    source.putdata([
        ((x * 7 + y * 2) % 256, (x * 3 + y * 5) % 256, (x * 2 + y * 11) % 256)
        for y in range(height) for x in range(width)
    ])
    return source


def add_capture_metadata(path, profile=None):
    arguments = [
        "exiftool", "-overwrite_original", "-EXIF:Orientation#=6", "-EXIF:Make=Frame Review Fixture",
        "-EXIF:DateTimeOriginal=2020:08:20 15:17:12", "-EXIF:OffsetTimeOriginal=-04:00",
        "-IPTC:Caption-Abstract=Original IPTC caption", "-IPTC:Keywords=original keyword",
        "-IPTC:Urgency=3",
    ]
    if profile is not None:
        arguments.append(f"-ICC_Profile<={profile}")
    subprocess.run([*arguments, str(path)], check=True, stdout=subprocess.DEVNULL)


def ordinary_variants(output):
    source = patterned_rgb(203, 131)
    srgb = PROFILES / COLORS["rgb"][1]
    cmyk = PROFILES / COLORS["cmyk"][1]
    samples = (
        ("ycbcr-444-baseline-odd.jpg", "YCbCr 4:4:4 baseline", {"subsampling": "4:4:4"}),
        ("ycbcr-422-progressive-restarts.jpg", "YCbCr 4:2:2 progressive with restart markers",
         {"subsampling": "4:2:2", "progressive": True, "restart_marker_blocks": 5}),
        ("rgb-adobe-baseline-odd.jpg", "Direct RGB baseline with Adobe APP14 transform 0", {"keep_rgb": True}),
    )
    manifest = {}
    for name, layout, options in samples:
        path = output / name
        source.save(path, quality=88, icc_profile=srgb.read_bytes(), **options)
        add_capture_metadata(path)
        manifest[name] = ordinary_variant_entry(path, srgb, layout, f"Pillow {Image.__version__}")

    ppm = BytesIO()
    source.save(ppm, format="PPM")
    path = output / "ycck-adobe-progressive-odd.jpg"
    subprocess.run(["magick", "ppm:-", "-colorspace", "CMYK", "-interlace", "Plane", "-quality", "88", str(path)],
                   input=ppm.getvalue(), check=True)
    add_capture_metadata(path, cmyk)
    magick = subprocess.check_output(["magick", "-version"], text=True).splitlines()[0].removeprefix("Version: ")
    manifest[path.name] = ordinary_variant_entry(path, cmyk, "Four-component Adobe YCCK progressive", magick)

    path = output / "ycbcr-420-sequential-multiscan.jpg"
    with TemporaryDirectory() as scratch:
        scans = Path(scratch) / "sequential.scans"
        scans.write_text("0: 0 63 0 0;\n1: 0 63 0 0;\n2: 0 63 0 0;\n")
        subprocess.run(["cjpeg", "-quality", "88", "-sample", "2x2,1x1,1x1", "-scans", str(scans), "-outfile", str(path)],
                       input=ppm.getvalue(), check=True)
    add_capture_metadata(path, srgb)
    encoder = subprocess.run(["cjpeg", "-version"], capture_output=True, check=True, text=True)
    manifest[path.name] = ordinary_variant_entry(path, srgb, "YCbCr 4:2:0 baseline with three component scans",
                                                 (encoder.stdout or encoder.stderr).strip())
    return manifest


def ordinary_variant_entry(path, profile, layout, encoder):
    return {"sha256": digest(path), "iccProfile": profile.name, "iccSHA256": digest(profile),
            "expectedLayout": layout, "encoder": encoder, "width": 203, "height": 131,
            "expected": "Thumbnail, Fit, original IPTC, capture facts, sidecar, and JPEG embedding"}


def additional_encodings(output, cmyk_profile, turbo_cjpeg):
    source = patterned_rgb(203, 131)
    path = output / "cmyk-multipart-icc.jpg"
    profile = cmyk_profile.read_bytes()
    if len(profile) <= 65519 or profile[16:20] != b"CMYK" or profile[36:40] != b"acsp":
        raise ValueError("Use a CMYK ICC profile large enough to require multiple JPEG APP2 segments")
    source.convert("CMYK").save(path, quality=88, icc_profile=profile)
    add_capture_metadata(path)
    manifest = {path.name: ordinary_variant_entry(path, cmyk_profile, "Baseline CMYK with multi-segment ICC",
                                                   f"Pillow {Image.__version__}")}

    ppm = BytesIO()
    source.save(ppm, format="PPM")
    encoder = subprocess.run([turbo_cjpeg, "-version"], capture_output=True, check=True, text=True)
    version = (encoder.stdout or encoder.stderr).strip()
    srgb = PROFILES / COLORS["rgb"][1]
    gray = PROFILES / COLORS["gray"][1]
    samples = (
        ("huffman-12bit-sequential.jpg", "12-bit extended sequential Huffman", ["-precision", "12"], srgb),
        ("huffman-12bit-gray.jpg", "Grayscale 12-bit extended sequential Huffman", ["-precision", "12", "-grayscale"], gray),
        ("huffman-lossless.jpg", "Eight-bit predictive Huffman lossless", ["-lossless", "1"], srgb),
        ("arithmetic-sequential.jpg", "Eight-bit sequential arithmetic coding", ["-arithmetic"], srgb),
    )
    for name, layout, options, profile in samples:
        path = output / name
        subprocess.run([turbo_cjpeg, *options, "-quality", "88", "-icc", str(profile), "-outfile", str(path)],
                       input=ppm.getvalue(), check=True)
        add_capture_metadata(path)
        entry = ordinary_variant_entry(path, profile, layout, version)
        entry["expected"] = "Discover and save to XMP. Check decoder availability and refuse unqualified embedding."
        manifest[name] = entry
    return manifest


def jfif_aliases(output):
    fixtures = {
        "ordinary.jfif": ((output / "rgb-baseline.jpg").read_bytes(), "Baseline JPEG using the .jfif suffix"),
        "gray-progressive.JFIF": ((output / "gray-progressive.jpg").read_bytes(), "Progressive grayscale JPEG using uppercase .JFIF"),
    }
    png = BytesIO()
    patterned_rgb(32, 24).save(png, format="PNG")
    fixtures["not-jpeg.jfif"] = (png.getvalue(), "PNG with a misleading JPEG suffix. Keep original bytes and save XMP.")
    manifest = {}
    for name, (contents, expected) in fixtures.items():
        path = output / name
        path.write_bytes(contents)
        manifest[name] = {"sha256": digest(path), "expected": expected}
    return manifest


def generate(output, extra_layouts=False, cmyk_profile=None, turbo_cjpeg=None, include_jfif_aliases=False):
    output.mkdir(parents=True, exist_ok=False)
    source = patterned_rgb(192, 128)
    manifest = {}
    for name, (mode, profile_name) in COLORS.items():
        profile = PROFILES / profile_name
        for scan in ("baseline", "progressive"):
            path = output / f"{name}-{scan}.jpg"
            source.convert(mode).save(path, quality=88, progressive=scan == "progressive",
                                      icc_profile=profile.read_bytes())
            add_capture_metadata(path)
            manifest[path.name] = {
                "sha256": digest(path), "iccProfile": profile_name, "iccSHA256": digest(profile),
                "expected": "Thumbnail and Fit; original IPTC and capture facts; sidecar and JPEG embedding",
            }
    baseline = (output / "rgb-baseline.jpg").read_bytes()
    checks = {
        "ordinary.jpe": (baseline, "Same as ordinary RGB baseline JPEG"),
        "invalid-jpe.jpe": (b"not a JPEG", "No decode or image replacement"),
        "malformed-length.jpg": (baseline[:2] + b"\xff\xe1\xff\xff" + baseline[2:],
                                 "Embedding refusal; sidecar if discoverable"),
        "unknown-trailer.jpg": (baseline + b"Unclassified fixture trailer\0",
                                "Readable primary; sidecar-only"),
    }
    xmp = b"http://ns.adobe.com/xap/1.0/\0" + (
        b'<x:xmpmeta xmlns:x="adobe:ns:meta/" xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">'
        b'<rdf:RDF><rdf:Description rdf:about=""/></rdf:RDF></x:xmpmeta>'
    )
    checks["ambiguous-xmp.jpg"] = (baseline[:2] + segment(0xe1, xmp) * 2 + baseline[2:],
                                   "Readable primary; conflicting standard XMP prevents embedding")
    invalid_xmp = b"http://ns.adobe.com/xap/1.0/\0<invalid-xmp />"
    checks["malformed-xmp.jpg"] = (baseline[:2] + segment(0xe1, invalid_xmp) + baseline[2:],
                                   "Readable primary and legacy IPTC, sidecar-only due to unreadable standard XMP")
    for name, (data, expected) in checks.items():
        path = output / name
        path.write_bytes(data)
        manifest[name] = {"sha256": digest(path), "expected": expected}

    path = output / "iptc-declared-latin1.jpg"
    path.write_bytes(baseline)
    subprocess.run([
        "exiftool", "-overwrite_original", "-charset", "iptc=Latin", "-IPTC:CodedCharacterSet=ESC - A",
        "-IPTC:Caption-Abstract=Café près de Noël", "-IPTC:Keywords=Québec", "-IPTC:Keywords=éclairage",
        "-IPTC:By-line=André Faure", str(path),
    ], check=True, stdout=subprocess.DEVNULL)
    manifest[path.name] = {
        "sha256": digest(path),
        "expected": "Read declared ISO-8859-1 caption, keywords and byline. Save editorial replacements in XMP.",
    }
    if extra_layouts:
        manifest.update(ordinary_variants(output))
    if cmyk_profile is not None:
        manifest.update(additional_encodings(output, cmyk_profile, turbo_cjpeg))
    if include_jfif_aliases:
        manifest.update(jfif_aliases(output))
    (output / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--extra-layouts", action="store_true", help="Generate additional JPEGs with Pillow, ImageMagick, and cjpeg")
    parser.add_argument("--large-cmyk-profile", type=Path, help="ICC profile for the multi-segment CMYK JPEG")
    parser.add_argument("--libjpeg-turbo-cjpeg", type=Path, help="libjpeg-turbo 3.2 cjpeg for additional JPEG encodings")
    parser.add_argument("--jfif-aliases", action="store_true", help="Generate JPEG and mislabeled PNG files with the .jfif suffix")
    args = parser.parse_args()
    if (args.large_cmyk_profile is None) != (args.libjpeg_turbo_cjpeg is None):
        parser.error("Provide both --large-cmyk-profile and --libjpeg-turbo-cjpeg for additional encodings")
    generate(args.output, args.extra_layouts, args.large_cmyk_profile, args.libjpeg_turbo_cjpeg, args.jfif_aliases)
