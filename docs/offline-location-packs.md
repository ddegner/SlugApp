# Offline location data

Slug: includes a coarse worldwide country and region dataset built from Natural Earth 5.1.1. Its published boundary archives are checked by SHA-256 during the build. The database is about 13 MB. The map scale and the source's geographic coverage determine accuracy.

In **Ingest** and **Batch Template**, **City**, **State/Province**, and **Country** each have a checkbox and a globe. Turn on **Settings → Location Data → Fill missing place names from photo GPS on ingest** to use GPS.

The pane shows one example. Natural Earth supplies Massachusetts, USA. With the United States city pack installed, a point inside Cambridge’s boundaries can also fill **City** with Cambridge. If no city matches offline, optional online lookup can still find one. Turning GPS off preserves installed packs and online settings.

Ingest previews missing values automatically when it finds coordinates. Batch Template checks the selected photos when you apply a GPS rule. A saved template keeps each explicit choice in both windows.

* Uncheck a field to leave it unchanged.
* Click the globe or check an empty field to fill missing values from each photo’s GPS. A green globe means GPS is on. Ingest previews matches in gray and shows a count such as **2 of 3 photos** for partial coverage.
* Type to apply one value to every photo. Switching the globe on and back off restores your typed value in the current draft.
* Deleting your text leaves the existing location alone. To erase a location on every photo, right-click the field and choose **Clear**.

Optional city packs use named land polygons from Overture Maps' divisions theme. An exact city match requires one saved locality containing the coordinate. Ingest uses exact offline city matches and high-confidence online matches to populate city examples. The offline lookup runs locally.

## Optional online city suggestions

In **Settings → Location Data**, turn on the **Geoapify** switch. Paste a key from [your Geoapify project](https://myprojects.geoapify.com/) into **Geoapify API key for reverse geocoding** and choose **Enable**. An existing project key works. The **Reverse geocoding API** option on Geoapify’s site lets you try the same service Slug: uses. Choose **Key…** to replace or remove a saved key.

With the **City** globe on, Slug: can send coordinates to Geoapify for photos that still need a city. A high-confidence match can fill a missing city, with its attribution saved alongside it in XMP. Only coordinates and API request information go to Geoapify.

Ingest keeps high-confidence city matches in memory for 30 minutes. It can reuse a match for another GPS point within a quarter mile of the original query in the same country and region. An uncertain or empty result leaves the nearby photo eligible for its own lookup. Exact offline matches take priority. [Geoapify reverse geocoding](https://apidocs.geoapify.com/docs/geocoding/reverse-geocoding/) · [Geoapify privacy policy](https://www.geoapify.com/privacy-policy/)

## Install a city pack

1. Open **Settings → Location Data** and click **Add Country…** beside Overture Maps. If you already have packs, this button shows the country or the number installed.
2. Choose a country or click **Use My Location**. With permission, Slug: suggests the country this Mac is in each time you open the picker. You can change it for a trip or assignment. Slug: checks the Mac’s location locally and uses only the photo’s own GPS for metadata.
3. Click **Download and Install**. Slug: checks the latest Overture release, downloads the relevant city boundaries and installs them for offline use. Large countries can require several hundred MB. **Cancel Download** leaves your existing packs in place. Coverage varies by country.

If your build includes a prepared pack, choose **Install**. You can also choose **From Download Link…** and paste a direct HTTPS link to a Slug: `.sqlite` file, or use **Import File…** for a pack on disk.

Overture distributes the source data as GeoParquet. Slug: city packs are SQLite files built from that source. The app shows the country, release, file size and attribution for each installed pack. Replacing a country pack affects future lookups.

## Prepare city packs for distribution

The following steps are only for people preparing packs to share. Slug: includes the reader it needs for **Download and Install**. [Rebuild the bundled reader](../tools/build_overture_reader.sh) with Node when updating its dependencies. Run `SLUG_TEST_OVERTURE=1 tools/qualification/run-tests.sh --filter LocationPackTests` to check the current release with a small live download for Andorra.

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
