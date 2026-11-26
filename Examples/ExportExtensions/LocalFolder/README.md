# Local Folder export reference

This standalone Python 3 program exercises the proposed Frame Review export protocol. It uses only the standard library and runs without Frame Review. Its integration with the macOS Export window is a separate step.

Run `python3 export.py /absolute/job/manifest.json /absolute/job/result.json`. Put both protocol files in the same job folder. Use a separate existing folder as the destination. The test suite creates disposable jobs and exercises the executable in separate processes.

```sh
python3 -B -m unittest discover -s Examples/ExportExtensions/LocalFolder -v
```

`extension.json` declares the protocol version, stable extension identifier, display name, destination label, accepted file kinds, and options. Local Folder takes an absolute folder path and no additional options.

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

The result repeats `protocolVersion`, `jobID`, and `extensionIdentifier`. Each entry in `captures` gives the ID and an `accepted`, `failed`, or `pending` status. An accepted entry supplies the destination-relative `outputIdentifier`. A failed entry can include a concise `message`. An interrupted CLI run records current and remaining captures as pending when it can finish writing its receipt.

The program puts each capture under a job and capture ID directory in the chosen destination. It publishes completed files exclusively, verifies matching bytes on repeat, and reports a differing existing file as a conflict. Destination filesystems need hard-link support for that publication path. Only one process can run a job at a time. Read the receipt for per-capture results even after a successful process exit.
