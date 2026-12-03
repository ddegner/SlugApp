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
  "protocolVersion": 1,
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

Request a cooperative stop by creating a regular file named `stop` in the job folder. Leave the marker in place until the helper exits. The helper checks it while reading and copying. Captures verified before the stop keep their accepted receipts, and unfinished captures stay pending. When running the helper directly, wait for it to exit before removing the marker and repeating the command with the same manifest. The helper can then verify files that were published before the stop and copy missing files for unresolved captures.

In Frame Review, use **Check Result** in **Window → Log** to read the latest receipt for the original job without running the helper again. To send photos again, start a new export from the originals. Each subsequent export gets its own job ID and manifest. Frame Review asks for confirmation before resending the full selection to the same destination when an earlier attempt may have started and remains incomplete.

The program puts each capture under a job and capture ID directory in the chosen destination. It publishes completed files exclusively and reports a differing existing file as a conflict. Retain `result.json` when repeating the helper directly with the same manifest. A validated accepted entry records an earlier delivery, so the helper skips that capture even if the delivery has moved or its prepared files have been reclaimed. The helper verifies existing bytes for unresolved captures before accepting them and preserves accepted entries if the destination is unavailable. It stops before copying if the existing receipt has invalid identity or capture entries. Destination filesystems need hard-link support for publication. Only one process can run a job at a time. Read the receipt for per-capture results even after a successful process exit.
