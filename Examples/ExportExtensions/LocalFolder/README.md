# Local Folder export reference

This standalone Python 3 program exercises the Frame Review export protocol. It uses only the standard library and runs without Frame Review.

Run `python3 export.py /absolute/job/manifest.json /absolute/job/result.json`. Put both protocol files in the same job folder. Use a separate existing folder as the destination. The test suite creates disposable jobs and exercises the executable in separate processes.

```sh
python3 -B -m unittest discover -s Examples/ExportExtensions/LocalFolder -v
```

`extension.json` declares the protocol version, stable extension identifier, display name, destination kind and label, accepted file kinds, and options. Local Folder takes an absolute folder path and no additional options.

## Install for a signed Frame Review test

Run these commands from the repository root in Terminal. The bundle identifier is `com.degner.framereview` for the standard signed app.

```sh
exporter_dir="$HOME/Library/Application Scripts/com.degner.framereview/Frame Review Exporters/LocalFolder"
mkdir -p "$exporter_dir"
install -m 755 Examples/ExportExtensions/LocalFolder/export "$exporter_dir/"
install -m 644 Examples/ExportExtensions/LocalFolder/extension.json Examples/ExportExtensions/LocalFolder/export.py "$exporter_dir/"
```

The `export` launcher uses `/usr/bin/python3` in isolated mode. On macOS this requires an active Xcode or Command Line Tools installation. Verify it in Terminal with `/usr/bin/python3 --version`. The launcher uses its installed `export.py` and the standard library independently of the login shell's `PATH`. The signed runner checks the installed folder, descriptor and launcher again immediately before starting. Install helpers you trust, including any code or interpreter they load themselves.

For signed QA, use disposable staged files and a disposable destination. Confirm that the helper receives only the absolute `manifest.json` and `result.json` paths, and read the receipt after the runner returns. Confirm that a changed launcher or descriptor requires reopening Export and that both original and staged input bytes stay intact.

The manifest uses job-scoped UUIDs and paths relative to the job folder. The capture directory uses the exact spelling of the UUID in the manifest. The copies beneath it should already have been prepared and verified by the caller.

```json
{
  "protocolVersion": 2,
  "jobID": "A0F285FF-4959-4FDE-ADCB-922B14854397",
  "extensionIdentifier": "org.framereview.local-folder",
  "destination": "/absolute/output",
  "options": {},
  "captures": [
    {
      "id": "34B36154-339C-4016-A951-F08A5B8C989E",
      "files": [
        {"path": "files/34B36154-339C-4016-A951-F08A5B8C989E/Frame.JPG", "kind": "raster", "byteCount": 4096},
        {"path": "files/34B36154-339C-4016-A951-F08A5B8C989E/Frame.xmp", "kind": "xmp", "byteCount": 512}
      ]
    }
  ]
}
```

The result repeats `protocolVersion`, `jobID`, and `extensionIdentifier`. Each entry in `captures` gives the ID and an `accepted`, `failed`, or `pending` status. An accepted entry supplies the destination-relative `outputIdentifier`. A failed entry can include a concise `message`.

The protocol 2 helper writes directly to the resolved destination, including any subfolder created by Frame Review. Choose the files and optional renaming pattern in the preset. The destination filesystem must support hard links. All filenames and sizes are checked first. A name collision stops delivery. Each verified copy is published exclusively.

A regular file named `stop` in the job directory stops work between chunks. Read the receipt to distinguish completed captures from partial ones. The helper claims the result file before copying and refuses a second invocation. The legacy v1 layout is retained for older manifests only.
