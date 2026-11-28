#!/usr/bin/env python3
"""Build Frame Review location data from public boundary and settlement data."""

import argparse
from array import array
from contextlib import closing
import hashlib
import io
import json
from pathlib import Path
import re
import sqlite3
import struct
import sys
from urllib.request import urlopen
import zipfile
import zlib


SCALE = 1_000_000
FULL_TURN = 360 * SCALE
APPLICATION_ID = 0x4652504C  # FRPL
SCHEMA_VERSION = 1
NATURAL_EARTH_RELEASE = "5.1.1"
NATURAL_EARTH_REVISION = "9380cca83db5f9aef52d5e762765100745f84b27"
OVERTURE_RELEASE = "2026-11-18.0"
NATURAL_EARTH = {
    "country": ("admin_0_countries", "ce1ac7036499a0edd641fbc093cd209a98f96a49d2eca8480aaacad35138a7f6"),
    "region": ("admin_1_states_provinces", "efc59726337323058f9446210adc96673179cd344e053666ee3d28cb58ba2b05"),
    "dispute": ("admin_0_disputed_areas", "a250c1cf8ab68898399928a1fa1d5c242eb4de6335cb51a7f7a7f12a9f3c8438"),
}
NATURAL_EARTH_CITY_FILES = {
    "shp": "c613fb222b623b33abeaa2da835c05ee7c000bf0e573aeca399d4a32ba3b529b",
    "shx": "cdbad984f9e40948f2b77c87f73319477775d7bc95d47112455abea30ad39757",
    "dbf": "c0a90eedc6a653ffee72eff7c010749bd0e076c58bfaf379174dd99382d7eac6",
}
NATURAL_EARTH_CREDIT = "Natural Earth (public domain), naturalearthdata.com"
OVERTURE_CREDIT = (
    "© OpenStreetMap contributors, Overture Maps Foundation. ODbL 1.0. "
    "Includes geoBoundaries, Esri Community Maps and LINZ data (CC BY 4.0). "
    "https://docs.overturemaps.org/attribution/"
)


def polygons(geometry):
    if geometry["type"] == "Polygon":
        return (geometry["coordinates"],)
    if geometry["type"] == "MultiPolygon":
        return geometry["coordinates"]
    return ()


def points(ring, anchor):
    result = []
    previous = anchor
    for longitude, latitude in ring:
        x, y = round(longitude * SCALE), round(latitude * SCALE)
        if previous is not None:
            x += round((previous - x) / FULL_TURN) * FULL_TURN
        previous = x
        if not result or result[-1] != (x, y):
            result.append((x, y))
    if result and result[-1] == result[0]:
        result.pop()
    return result


def encode(polygon):
    exterior = points(polygon[0], None)
    if len(exterior) < 3:
        return None
    if abs(exterior[0][0] - exterior[-1][0]) > FULL_TURN // 2:
        # A fully polar ring uses the source geometry's explicit seam at ±180°.
        rings = [[(round(x * SCALE), round(y * SCALE)) for x, y in ring] for ring in polygon]
    else:
        rings = [exterior] + [points(ring, exterior[0][0]) for ring in polygon[1:]]
    rings = [ring for ring in rings if len(ring) >= 3]
    payload = array("i", [len(rings)])
    for ring in rings:
        payload.append(len(ring))
        last_x = last_y = 0
        for x, y in ring:
            payload.extend((x - last_x, y - last_y))
            last_x, last_y = x, y
    if sys.byteorder != "little":
        payload.byteswap()
    raw = payload.tobytes()
    exterior = rings[0]
    x, y = zip(*exterior)
    bounds = tuple(value / SCALE for value in (min(x), max(x), min(y), max(y)))
    return bounds, struct.pack("<I", len(raw)) + zlib.compress(raw, 9)


def insert(connection, kind, code, feature, name, geometry):
    for polygon in polygons(geometry):
        if not polygon:
            continue
        geometry_data = encode(polygon)
        if geometry_data is None:
            continue
        bounds, payload = geometry_data
        cursor = connection.execute(
            "INSERT INTO places(kind,country,feature,name,geometry) VALUES(?,?,?,?,?)",
            (kind, code, feature, name, payload),
        )
        connection.execute("INSERT INTO bounds VALUES(?,?,?,?,?)", (cursor.lastrowid, *bounds))


def checked_download(path, url, checksum):
    if path.is_file():
        payload = path.read_bytes()
    else:
        with urlopen(url, timeout=90) as response:
            payload = response.read()
    if hashlib.sha256(payload).hexdigest() != checksum:
        raise ValueError(f"Natural Earth source checksum changed: {path}")
    if not path.is_file():
        path.write_bytes(payload)
    return payload


def natural_records(source, cache, label):
    import shapefile

    filename, checksum = NATURAL_EARTH[source]
    basename = f"ne_10m_{filename}"
    archive = checked_download(
        cache / f"{label}.zip", f"https://naciscdn.org/naturalearth/10m/cultural/{basename}.zip", checksum
    )
    with zipfile.ZipFile(io.BytesIO(archive)) as source_zip:
        streams = {suffix: io.BytesIO(source_zip.read(f"{basename}.{suffix}")) for suffix in ("shp", "shx", "dbf")}
        with shapefile.Reader(**streams, encoding="utf-8") as reader:
            for item in reader.iterShapeRecords():
                yield item.record.as_dict(), item.shape.__geo_interface__


def country_code(value):
    return value if isinstance(value, str) and re.fullmatch(r"[A-Z]{2}", value) else ""


def natural_earth_country_code(record):
    return country_code(record["ISO_A2"]) or country_code(record["ISO_A2_EH"])


def natural_earth(connection, cache):
    cache.mkdir(parents=True, exist_ok=True)
    adm0_codes = {}
    for record, geometry in natural_records("country", cache, "countries"):
        code = natural_earth_country_code(record)
        adm0_codes[record["ADM0_A3"]] = code
        name = record["NAME_EN"] or record["NAME_LONG"]
        if name:
            insert(connection, "country", code, str(record["NE_ID"]), name, geometry)
    for record, geometry in natural_records("region", cache, "regions"):
        code = adm0_codes.get(record["adm0_a3"]) or country_code(record["iso_a2"])
        name = record["name_en"] or record["name"]
        feature = str(record["ne_id"])
        if code == "FR" and record["region"] and record["region_cod"].strip():
            # Natural Earth subdivides metropolitan France into departments; use their parent region.
            name, feature = record["region"], record["region_cod"].strip()
        if code and name:
            insert(connection, "region", code, feature, name, geometry)
    for record, geometry in natural_records("dispute", cache, "disputes"):
        insert(connection, "dispute", "", str(record["NE_ID"]), "", geometry)


def generate_city_points(args):
    import shapefile

    cache = args.cache
    cache.mkdir(parents=True, exist_ok=True)
    country_codes = {
        record["ADM0_A3"]: natural_earth_country_code(record)
        for record, _ in natural_records("country", cache, "countries")
    }
    source = (
        "https://raw.githubusercontent.com/nvkelso/natural-earth-vector/"
        f"{NATURAL_EARTH_REVISION}/10m_cultural/ne_10m_populated_places_simple"
    )
    streams = {
        suffix: io.BytesIO(checked_download(
            cache / f"populated-places-{NATURAL_EARTH_RELEASE}.{suffix}", f"{source}.{suffix}", checksum
        ))
        for suffix, checksum in NATURAL_EARTH_CITY_FILES.items()
    }
    rows = set()
    with shapefile.Reader(**streams, encoding="utf-8") as reader:
        for item in reader.iterShapeRecords():
            record = item.record.as_dict()
            kind = record["featurecla"].lower()
            if kind != "populated place" and "capital" not in kind:
                continue
            # Align with the boundary lookup, including its treatment of overseas territories.
            code = country_codes.get(record["adm0_a3"]) or country_code(record["iso_a2"])
            name = record["name"].strip()
            longitude, latitude = item.shape.points[0]
            if code and name and -180 <= longitude <= 180 and -90 <= latitude <= 90:
                if any(character in name for character in "\t\r\n"):
                    raise ValueError(f"Invalid city name delimiter: {name!r}")
                rows.add((code, name, latitude, longitude))
    if not rows:
        raise ValueError("No named settlements. City data was not created.")

    target = args.output.resolve()
    target.parent.mkdir(parents=True, exist_ok=True)
    temporary = target.with_suffix(target.suffix + ".building")
    output = temporary.open("x", encoding="utf-8", newline="\n")
    try:
        with output:
            for code, name, latitude, longitude in sorted(rows):
                output.write(f"{code}\t{name}\t{latitude:.7f}\t{longitude:.7f}\n")
        temporary.replace(target)
    except BaseException:
        temporary.unlink(missing_ok=True)
        raise
    print(f"{target}: {len(rows):,} settlements, {target.stat().st_size:,} bytes")


def overture(connection, code, release, source, extension_directory):
    import duckdb

    url = source or (
        "s3://overturemaps-us-west-2/release/"
        f"{release}/theme=divisions/type=division_area/*.parquet"
    )
    config = {"extension_directory": str(extension_directory.resolve())} if extension_directory else {}
    with duckdb.connect(config=config) as duck:
        if url.startswith("s3://"):
            duck.execute("INSTALL httpfs")
            duck.execute("LOAD httpfs")
            duck.execute("SET s3_region='us-west-2'")
        duck.execute("INSTALL spatial")
        duck.execute("LOAD spatial")
        dataset = duck.execute(
            """
            SELECT division_id, names.primary, ST_AsGeoJSON(geometry)
            FROM read_parquet(?, hive_partitioning=true)
            WHERE country = ? AND subtype = 'locality' AND is_land = true
              AND names.primary IS NOT NULL AND geometry IS NOT NULL
            """,
            [url, code],
        )
        while rows := dataset.fetchmany(256):
            for feature, name, geojson in rows:
                insert(connection, "city", code, feature, name, json.loads(geojson))


def generate(args):
    target = args.output.resolve()
    temporary = target.with_suffix(target.suffix + ".building")
    if temporary.exists():
        raise ValueError(f"Another build is in progress or left {temporary}")
    target.parent.mkdir(parents=True, exist_ok=True)
    try:
        with closing(sqlite3.connect(temporary)) as connection:
            connection.executescript(
                f"PRAGMA application_id={APPLICATION_ID}; PRAGMA user_version={SCHEMA_VERSION}; "
                "CREATE TABLE manifest(country TEXT NOT NULL, release TEXT NOT NULL, attribution TEXT NOT NULL); "
                "CREATE TABLE places(id INTEGER PRIMARY KEY,kind TEXT NOT NULL,country TEXT NOT NULL,"
                "feature TEXT NOT NULL,name TEXT NOT NULL,geometry BLOB NOT NULL); "
                "CREATE VIRTUAL TABLE bounds USING rtree(id,min_lon,max_lon,min_lat,max_lat);"
            )
            if args.source == "natural-earth":
                manifest = "", NATURAL_EARTH_RELEASE, NATURAL_EARTH_CREDIT
                natural_earth(connection, args.cache)
            else:
                manifest = args.country, args.release, OVERTURE_CREDIT
                overture(connection, args.country, args.release, args.parquet, args.extension_directory)
            if connection.execute("SELECT count(*) FROM places").fetchone()[0] == 0:
                raise ValueError("No covered geometry. A pack was not created.")
            connection.execute("INSERT INTO manifest VALUES(?,?,?)", manifest)
            connection.commit()
        temporary.replace(target)
    except BaseException:
        temporary.unlink(missing_ok=True)
        raise
    print(f"{target}: {target.stat().st_size:,} bytes")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest="source", required=True)
    world = subparsers.add_parser("natural-earth", help="worldwide country and region data")
    world.add_argument("--cache", type=Path, default=Path("Build/OfflinePlaces"))
    world.add_argument("output", type=Path)
    cities = subparsers.add_parser("natural-earth-cities", help="worldwide populated-place points")
    cities.add_argument("--cache", type=Path, default=Path("Build/OfflinePlaces"))
    cities.add_argument("output", type=Path)
    country = subparsers.add_parser("overture", help="city polygons for one country")
    country.add_argument("country", type=str.upper)
    country.add_argument("output", type=Path)
    country.add_argument("--release", default=OVERTURE_RELEASE)
    country.add_argument("--parquet", help="use a downloaded division_area GeoParquet extract")
    country.add_argument("--extension-directory", type=Path, help="use a local DuckDB extension cache")
    args = parser.parse_args()
    if args.source == "overture" and not country_code(args.country):
        parser.error("country must be a two-letter ISO code")
    if args.source == "overture" and not re.fullmatch(r"\d{4}-\d{2}-\d{2}\.\d+", args.release):
        parser.error("release must be an Overture release such as " + OVERTURE_RELEASE)
    if args.source == "natural-earth-cities":
        generate_city_points(args)
    else:
        generate(args)


if __name__ == "__main__":
    main()
