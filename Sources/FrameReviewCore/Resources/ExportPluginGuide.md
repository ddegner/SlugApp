# Build a Slug: export plugin

Use these instructions to create a local, user-installed destination plugin for Slug: on macOS. Follow the photographer’s description of the service. Make one plugin reusable across clients. Slug: saves each destination name, folder or remote target, options and optional filename pattern separately.

## First decide what needs to travel

1. Identify the service, its authentication method, which files it accepts, and the evidence of delivery. Use the built-in Open in Application plugin for original files and Capture One Catalog for referenced catalog imports. Use Open Website for an upload page the photographer visits in their browser. Each supports independent presets. Use + → Duplicate Destination to adapt a preset for another client. Build an installed helper for deliveries that need prepared copies and a receipt.
2. Use the provider’s supported API. Store secrets in Keychain or the provider’s own account store. Refer to a nonsecret profile by name. Destination text, option values, messages and receipts persist on disk. Never put credentials there.
3. Decide whether the photographer requested a share link. Default to no new sharing. For an approved link, verify the exact job folder, effective audience and permissions before returning it. Never return an ancestor folder link, silently broaden access or send invitations.
4. Build and test with temporary files and a fake service first. A request to create a plugin does not authorize a live upload or new share.

## Native action package

Choose this for website links and referenced originals. Create a folder with just extension.json. The host performs the named action. This example supplies both Capture One starters.

```json
{
  "protocolVersion": 2,
  "identifier": "org.example.studio-catalogs",
  "displayName": "Studio Catalogs",
  "type": "nativeAction",
  "action": "captureOneCatalog",
  "presets": [
    {"name": "Shoot", "files": "primaryOriginal", "location": "currentFolder", "catalogName": "{folder}", "behavior": "addOrCreate"},
    {"name": "Selects", "files": "primaryOriginal", "location": "currentFolder", "catalogName": "{folder} Selects", "behavior": "addOrCreate"}
  ]
}
```

Use addOrCreate for an exact catalog match or creation in the current review folder. Use ask for the catalog chooser. Slug: adds the .cocatalog extension. Existing images remain referenced in place and only missing originals are imported. Slug: verifies referenced paths as part of that one import. The Log records the outcome.

For openInApplication, give each preset a name and files. Omit mode or use openInPlace to open the existing originals. Only when the photographer asks to relocate files, use a preset like `{"name":"Retouch Selects","files":"rawOnly","mode":"moveAndOpen"}`. Slug: asks the photographer to choose the app and, for moves, the destination folder. Never include app paths, folder paths, bookmarks or executable code. The photographer can set a variable subfolder, client and mixed values in the editor. A move preserves filenames and keeps each matching photo with its paired image and sidecars. Only the chosen images open. Test with disposable files, including an existing-name conflict.

Both actions accept primaryOriginal, rawOnly, jpegOnly and allImageOriginals. Use jpegOnly and openInPlace for full-resolution JPEG handoff to WP Media Uploader. Opening an application does not verify an upload. Only these two native actions are supported.

## Naming and privacy

- Enter patterns in the preset. Folder names use {folder} and {parentfolder}. Use {client} for a client saved with the preset. Photo fields include {jobid} (IPTC Job Identifier), {city}, {state}, {country}, {event}, {creator}, {capturedate} (YYYY-MM-DD) and {datesort} (YYYYMMDD). {date} is the local export day. Only filenames can use {original} and {sequence}. Slug: supplies the extension.
- Choose mixedValues of ask (default) or separate. The first choice asks once for common values or offers to split. The second groups by resolved destination and templated options. Missing required values can be filled for one export. Filename differences alone never split a job.
- In protocol 2, a remote destination supports patterns, a local folder can have a relative subfolder, and a text option can declare allowsVariables true. The plugin receives final values. Do not interpret them a second time.
- Declare only the requestedFields you need. The photographer enables fields separately for each preset. Unavailable values can be omitted. Read optional context on the job as strings named presetName, folder, parentfolder, folderPath, client, slug or templateName. Slug: only includes slug or templateName for matching verified Ingest files with a common value. An unavailable, mixed or disabled value is omitted. These fields are separate from preset client text and the IPTC jobid. Missing context does not change delivery eligibility. Read optional metadata on each capture as arrays of strings named original, originalPaths, capturedate, jobid, city, state, country, event, creator, caption, headline, keywords, credit, copyright, rating, label or gps. GPS uses one latitude,longitude pair. Path fields and coordinates start disabled. Never require original paths for ordinary delivery.
- A chosen pattern shares its resolved text. Files can contain additional embedded metadata. The field checklist controls the JSON only. Never request or transmit secrets in any of these fields.

For openWebsite, set each preset's name and url. Use an HTTPS upload page. Slug: opens the URL in the default browser. The photographer completes the upload on the site.

## Executable package

Use a normal directory with a stable, unique reverse-domain identifier. Put extension.json and an executable named export at its top level. Install any supporting files inside it. Keep caches, logs, temporary files and mutable state outside this directory. Use absolute interpreter paths. No symlinks. Slug: checks the installed files again before launch.

This starter is a dry run. Save the following two blocks as separate UTF-8 files. Change the same identifier in both and implement deliver for your service. The sample requires /usr/bin/python3 with macOS Command Line Tools. A native executable is also supported.

### extension.json

```json
{
  "protocolVersion": 2,
  "identifier": "org.example.photo-delivery",
  "displayName": "Photo Delivery",
  "type": "executable",
  "requestedFields": ["folder", "caption", "jobid"],
  "destinationKind": "text",
  "destinationLabel": "Remote folder",
  "acceptedFileKinds": ["raster"],
  "fileTypes": ["jpeg"],
  "defaultFileTypes": ["jpeg"],
  "options": [
    {"key": "profile", "label": "Account", "kind": "text", "required": true},
    {"key": "album", "label": "Album", "kind": "text", "allowsVariables": true},
    {"key": "share", "label": "Create view link", "kind": "boolean", "defaultValue": false}
  ]
}
```

Use folder for an existing local directory picked by the user, or text for a nonempty remote path, album or profile identifier. Options accept text, boolean, choice or subfolder. A choice needs a choices array of unique strings. required and defaultValue are optional. Use stable keys containing ASCII letters, digits, dots, hyphens or underscores. Reject unsupported inputs explicitly. Updating a descriptor requires reviewing existing presets.

Declare the files the plugin can actually handle. For a JPEG, RAW and XMP destination use `"acceptedFileKinds": ["raster", "raw", "xmp"]`, `"fileTypes": ["jpeg", "raw", "xmp"]` and `"defaultFileTypes": ["jpeg"]`. Other choices include otherRaster, adjustment and audio. Both jpeg and otherRaster use the manifest kind raster. Check formats before sending. Slug: stages only matching members, including XMP alone when selected. Every capture must have a match. Apply a single receipt status to all its files. Preserve resolution and the prepared filenames. Slug: optionally embeds saved XMP into JPEG copies when XMP is excluded.

For a local folder Slug: resolves the optional subfolder. For a text target such as a saved favorite, add `{"key":"subfolder","kind":"subfolder","label":"Subfolder"}` to options. An absent key means direct delivery. Otherwise require one safe resolved child name. A plugin whose destination already names a child can instead declare `"directDestination": "/Outgoing"` to reserve that exact value for direct delivery.

To make links optional, declare `"providesShareURL": true`. Give a required choice option a `noShareValue` matching its private choice and default to it. Never share an existing parent directory. For direct delivery, share only the new individual files when requested. Verify both the permission and anonymous access before returning links.

### export

```python
#!/usr/bin/python3 -I
import json, os, sys, tempfile
from pathlib import Path

PLUGIN = "org.example.photo-delivery"
manifest, result = map(Path, sys.argv[1:])
root = manifest.parent.resolve()
result = result.parent.resolve() / result.name
job = json.loads(manifest.read_text(encoding="utf-8"))
identity = {"protocolVersion": 2, "jobID": job["jobID"], "extensionIdentifier": PLUGIN}
if result != root / "result.json" or any(job.get(k) != v for k, v in identity.items()):
    raise SystemExit("Wrong plugin or job")
if result.exists():
    raise SystemExit("Existing receipt. Reconcile before repeating a job.")

def deliver(paths, target, options, key, context, metadata):
    # Replace this dry run. Return the remote ID only after verification.
    return None

def save():
    with tempfile.NamedTemporaryFile("w", dir=root, delete=False) as f:
        json.dump(receipt, f)
        f.flush()
        os.fsync(f.fileno())
    os.replace(f.name, result)

receipt = dict(identity, captures=[])
save()
for capture in job["captures"]:
    if (root / "stop").exists():
        break
    cid = capture["id"]
    entry = {"id": cid, "status": "pending"}
    try:
        paths = []
        for item in capture["files"]:
            p = root / item["path"]
            if (p.parent != root / "files" / cid or p.resolve() != p.absolute()
                    or not p.is_file() or p.stat().st_size != item["byteCount"]):
                raise ValueError("Invalid prepared file")
            paths.append(p)
        remote = deliver(paths, job["destination"], job["options"], (job["jobID"], cid),
                         job.get("context", {}), capture.get("metadata", {}))
        if remote is None:
            entry["message"] = "Dry run. No upload."
        else:
            entry.update(status="accepted", outputIdentifier=str(remote))
    except ValueError:
        entry.update(status="failed", message="Invalid input.")
    except Exception:
        entry["message"] = "Delivery uncertain. Check the destination."
    receipt["captures"].append(entry)
    save()
    if entry["status"] != "accepted":
        break
```

## Data contract

Slug: runs export with two arguments, absolute paths to manifest.json and result.json in a job directory. The staged files are independent copies. Use their relative paths exactly, including capitalization. The final filename already includes any rename pattern. Keep related files together. Never look up originals or modify the staged inputs.

Example manifest for a disposable test with a four-byte sample file.

```json
{
  "protocolVersion": 2,
  "jobID": "A0F285FF-4959-4FDE-ADCB-922B14854397",
  "extensionIdentifier": "org.example.photo-delivery",
  "destination": "Client 1/Finals",
  "options": {"profile": "test", "share": false, "album": "Test album"},
  "context": {"folder": "Test album"},
  "captures": [{
    "id": "34B36154-339C-4016-A951-F08A5B8C989E",
    "metadata": {"caption": ["Sample caption"], "jobid": ["Example"]},
    "files": [{"path": "files/34B36154-339C-4016-A951-F08A5B8C989E/Photo.JPG", "kind": "raster", "byteCount": 4}]
  }]
}
```

Example successful result when a link was separately requested and verified.

```json
{
  "protocolVersion": 2,
  "jobID": "A0F285FF-4959-4FDE-ADCB-922B14854397",
  "extensionIdentifier": "org.example.photo-delivery",
  "captures": [{
    "id": "34B36154-339C-4016-A951-F08A5B8C989E",
    "status": "accepted",
    "outputIdentifier": "media-4281"
  }],
  "shareURL": "https://delivery.example/s/client-1",
  "galleryURL": "https://delivery.example/gallery/4281",
  "values": {"galleryID": "4281"}
}
```

## Finish the integration

* One export invokes the helper once per destination group. Before the first write, check all inputs, provider access, the exact target and any existing filenames. Submit each item once. Verify the provider’s response before claiming success. Disable automatic retries for writes. On uncertainty, stop and report what was confirmed. Never queue a second attempt or resume an earlier job.
* Protocol 1 scripts retain their existing contract. Use the same protocolVersion throughout a job. For grouped protocol 2 jobs the optional batchID links siblings. Each group gets its own jobID and result file. Stop on uncertainty. Never resume other groups from within a helper.
* Protocol 2 may return galleryURL for a verified HTTPS gallery, catalogPath for an absolute .cocatalog path and values for up to 64 named text results. Use stable keys. Slug: displays validated outputs only after full acceptance. A bad optional output cannot rescind a confirmed delivery.
* For a destination that always creates a link, declare providesShareURL true in a protocol 2 extension. Slug: offers Copy link automatically in the preset. Return shareURL only after checking the recipient's access. The host copies links once after all groups succeed, one per line. Keep clipboard and email actions out of the plugin.
* If the link cannot be verified, omit shareURL and set outputIssue to a short plain-text explanation. Keep confirmed uploads accepted. Return the actual destination as values.folder when a numbered folder was created. Never include credentials, unverified links or raw server errors in diagnostics.

* Write result.json atomically after every verified capture. Use accepted only for confirmed delivery of its required files. Use failed for a known failure and pending for uncertainty. Missing captures remain pending. Attach an optional outputIdentifier or a concise message of up to 4096 UTF-8 bytes. Preserve accepted entries unchanged when updating the receipt.
* Use the job and capture IDs for idempotency. A new export has new IDs. Define a separate policy for existing remote files. Never overwrite or reimport on an ambiguous timeout. Persist the provider’s remote ID as soon as available.
* Check for a stop marker between files and during large transfers. Finish recording completed work and exit promptly. Do not return while another application still needs the staged files unless it has taken custody of independent copies. Opening an application alone does not confirm delivery.
* Use shareURL for one verified HTTPS link without credentials. For a separate link per file, use shareURLs instead, in manifest capture and file order. Return the complete set of distinct HTTPS links. Write it only after every capture succeeds. Slug: shows Copy Link in the job log for completed batches. If sharing fails, preserve the upload results. Finish the receipt before exiting. Slug: records that final outcome and releases the prepared copies. There is no later result check.
* Test success, missing files, a partial failure, interrupted transfer, stop, duplicate attempts, Unicode names, mixed file types and any link or permission failure. Confirm source files remain unchanged. Never run arbitrary shell expressions assembled from paths or metadata.

## Install and verify

1. For a native package validate the JSON and skip directly to installation. For a script mark export executable with chmod 755. Run it with the two absolute test paths in a temporary directory before installing. Verify JSON, identity, counts and per-file results. A zero exit status alone is insufficient.
2. Put the complete package under ~/Library/Application Scripts/com.degner.framereview/Frame Review Exporters/PhotoDelivery/ for the standard signed app. Create the parent directory if needed. Preserve an existing installation before updating it. Scripts run under the user’s account outside the app’s sandbox. Install only reviewed code.
3. In Slug:, select a test photo, press E, open the ellipsis menu, then Reload Plugins. Use + to create a named destination. The same plugin can serve another client with different settings. Verify the folder and any renamed example. Only perform approved test transfers.
4. Check Window → Log and the actual destination. Report what was installed, how to authenticate, what was tested and what still needs live verification. To uninstall, move only this plugin package out of Frame Review Exporters and reload. Removing a destination in the app leaves the plugin installed.
