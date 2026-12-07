# Offline location data

Frame Review includes a coarse worldwide country and region dataset built from Natural Earth 5.1.1. Its published boundary archives are checked by SHA-256 during the build. The database is about 13 MB. The map scale and the source's geographic coverage determine accuracy.

Choosing or switching an Ingest source starts a spot check of up to five randomly selected photos. The globe beside City in Metadata defaults on when GPS is found and off when the check finds none. Gray examples show places found across the shoot. Typing into a location field sets it for the current ingest. Blank fields use each photo's lookup when available.

Optional city packs use named land polygons from Overture Maps' divisions theme. An exact city match requires one saved locality containing the coordinate. Ingest uses exact offline city matches and high-confidence online matches to populate city examples. The offline lookup runs locally.

## Optional online city suggestions

In **Settings → Location Data**, save a Geoapify API key and enable online lookup. With the globe on in Ingest, Frame Review can send coordinates to Geoapify for photos that still need a city. A high-confidence city can fill a missing city during ingest, with its attribution saved alongside it in XMP. Only coordinates and API request information go to Geoapify.

Ingest keeps high-confidence city matches in memory for 30 minutes. It can reuse a match for another GPS point within a quarter mile of the original query in the same country and region. An uncertain or empty result leaves the nearby photo eligible for its own lookup. Exact offline matches take priority. [Geoapify reverse geocoding](https://apidocs.geoapify.com/docs/geocoding/reverse-geocoding/) · [Geoapify privacy policy](https://www.geoapify.com/privacy-policy/)

## Install a city pack

Open **Settings → Location Data → Offline City Data**. Choose a country under **Install Country Pack** if your build includes prepared packs. For a pack hosted separately, choose **From Download Link…** and paste the direct HTTPS link to the Frame Review `.sqlite` file. Frame Review downloads, validates, and installs it in one step. **Import File…** installs a pack you already have on disk.

Overture distributes the source data as GeoParquet. Frame Review city packs are SQLite files built from that source. The app displays the country code, release and attribution. Replacing a country pack affects future lookups.

## Prepare city packs for distribution

Use Python 3.10 or newer in a virtual environment and install `duckdb==1.5.0`. Set aside several minutes to build a country pack. The France example uses DuckDB's `spatial` and `httpfs` extensions.

```sh
python3 -m venv .venv-places
.venv-places/bin/python -m pip install duckdb==1.5.0
.venv-places/bin/python tools/build_offline_places.py overture FR FR.sqlite
```

The pack builder defaults to Overture release `2026-11-18.0`. Use `--release` for a different release with the same division-area schema. To build from a downloaded Overture division-area GeoParquet file, pass `--parquet path/to/division_area.parquet`. The generator prints the installed file size. If your DuckDB extensions are already installed in a separate cache, pass `--extension-directory` to use that directory.

For direct download, serve the generated file over HTTPS. To include packs in a build, place them in `Contents/Resources/Location Packs` in the app bundle before signing, named by their uppercase two-letter country code (for example, `US.sqlite`).

Overture division data is distributed under ODbL 1.0. Retain source notices and attribution when sharing derived packs. The generated pack carries attribution in its manifest. [Overture data and licensing](https://docs.overturemaps.org/attribution/)

Use `pyshp==3.0.3` to reproduce the bundled public-domain boundaries and settlement points.

```sh
.venv-places/bin/python -m pip install pyshp==3.0.3
.venv-places/bin/python tools/build_offline_places.py natural-earth Sources/FrameReviewCore/Resources/NaturalEarth.sqlite
.venv-places/bin/python tools/build_offline_places.py natural-earth-cities Sources/FrameReviewCore/Resources/NaturalEarthCities.tsv
```

[Natural Earth downloads](https://www.naturalearthdata.com/downloads/10m-cultural-vectors/) · [Populated Places](https://www.naturalearthdata.com/downloads/10m-cultural-vectors/10m-populated-places/) · [Natural Earth terms](https://www.naturalearthdata.com/about/terms-of-use/)
