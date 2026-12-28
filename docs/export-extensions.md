# Export extensions

Select photos and press **E** or choose **File → Export Photos**. Export opens with no destination selected. Use ↑ or ↓ to choose a row, Return to use it or Escape to cancel. If Export is already open, bringing it forward keeps your choice and the original photos.

In every built-in shortcut set, these keys select a row whether Export is open or closed. Press Return to confirm.

| Shortcut | Row | New list | What happens on Return |
|---|---|---|---|
| ⇧E | 1 | Capture One | Choose a catalog for your originals. |
| ⌘E | 2 | Adobe Photoshop | Open primary originals in place. |
| ⇧⌘E | 3 | SFTP | Set up the destination on first use. After setup, start an export. |
| ⌃⌘E | 4 | WordPress | Open existing JPEGs in WP Media Uploader. Complete the upload in the app. |

Saved lists keep their order. Choose **… → Move Destination Up** or **Move Destination Down** to reassign the shortcuts. A shortcut for a missing row leaves the selection empty. If Photoshop or WP Media Uploader is missing, its row offers **Choose Application…**.

The list uses installed application icons. For a website, Slug: requests `/favicon.ico` from its HTTPS origin without cookies or credentials. The request omits the saved path, query and fragment. A globe appears when the site has no usable icon.

**+** adds a destination. Choose **Open in Application…**, **Capture One Catalog…**, **Open Website** or an installed plugin. Each named destination saves its own settings. The pencil edits one preset. **−** removes only that preset.

To reuse a destination, select its row and choose **+ → Duplicate Destination…**. Give the copy a new name, check its app or client folder and change any options. Save to add it to the picker. Cancel discards the copy. Editing or removing the copy leaves the first preset intact.

## Export from a server folder

Use the same selection, shortcuts and presets in a [connected remote folder](slug-server.md#export-selected-photos). Editors and Capture One need permanent copies. Choose a folder on the Mac, or use the preset’s configured folder and subfolders. Slug labels **Move and Open** as **Save and Open** for a server source. The same preset still moves files when you use it in a local folder.

For extensions, the Mac downloads the inputs needed for file choices, naming and metadata. The selection stays fixed while earlier saves finish. Slug checks the whole photo group before and after transfer. If you enable folder paths or original paths, the extension sees paths relative to the share, such as /Finals/01.jpg. Local ingest history is unavailable for server photos.

## Built-in plugins

| Plugin | Example preset | What happens on Return |
|---|---|---|
| Open in Application | Photoshop · Retouch | Opens RAW originals in Photoshop with **RAW Only**. |
| Open in Application | WordPress | Hands existing full-resolution JPEGs to WP Media Uploader. Complete the upload there. |
| Capture One Catalog | Client A · Selects | Uses the matching catalog or creates it in the review folder when **Add or Create** is selected. |
| Open Website | Visura, PhotoShelter | Opens the preset’s upload page in your default browser. |

**Open in Application** lets you choose any installed app that accepts the selected format. Choose a compatible installed app from the menu, or use **Other Application…** to locate one. To add an app, choose **+ → Open in Application…**, select the app, name the destination and choose the images to open. The picker shows how many photos match the requested files. Check this count before starting. Wait for pending saves that affect the handoff. A website preset opens its URL directly.

- **Open in Place** is the default for existing and new presets. It sends the original paths and leaves the files where they are. WP Media Uploader defaults to **JPEG Only**. Use JPEG embedding if the receiving app needs a caption inside the file.
- **Move and Open** requires a writable APFS folder. Choose **Move to** and optionally set **Subfolder** to a pattern such as `{folder} Selects` or `{client}/{jobid}`. Slug: keeps filenames, paired originals, XMP, adjustments and audio together. For instance, **JPEG Only** moves a RAW and JPEG pair with its companions, opens only the JPEG and excludes RAW-only captures before you start.

The move checks all groups for conflicts before copying. It verifies the copies before putting the source files in the Trash. Existing files are never replaced. A failed copy leaves the originals in place and any completed copies at the destination. A successful move supports **Edit → Undo** while the files are unchanged. If the app cannot open a moved photo, the files stay in the destination. Opening a photo in another app does not confirm an upload.

**Capture One Catalog** keeps originals in place. Set **Catalog action** to **Add or Create** for automatic imports. Return looks for the exact name, adds only missing originals and checks the catalog against their paths. If the name is occupied, ambiguous or awaiting verification, check **Window → Log** and the folder. Close any same-named catalog in another folder. Choose **Ask Every Time** to see the catalog chooser.

To add more catalog presets, install the [Capture One package](../Sources/FrameReviewCore/Resources/ExportPlugins/CaptureOne/extension.json) and choose **+ → Capture One**. For a folder called `Harbor`, the package’s **Capture One** preset uses `Harbor.cocatalog` and **Capture One Selects** uses `Harbor Selects.cocatalog`.

Both plugins save **Primary Original** (RAW in a pair), **RAW Only**, **JPEG Only** or **All Image Originals** per destination. The last choice passes both images in a pair. RAW Only and JPEG Only show how many photos match before you submit. Every accepted photo must reach the destination. These plugins do not render JPEGs from RAW files.

### Open Website

Select **Visura** or **PhotoShelter** in Export and press Return. In Visura, create a Project from your dashboard. The PhotoShelter preset opens **My Lightboxes**. [Visura Site Builder Guide](https://support.visura.co/site-builder-guide) · [PhotoShelter Lightboxes](https://get.photoshelter.com/profile/lightboxes)

Use the pencil to edit a preset’s **Upload URL**, or choose **+ → Open Website → Custom Website…** for another site. Slug: opens the saved URL and you complete the upload in the browser.

## SFTP

Install **SFTP** from the export kit and choose **+ → SFTP**. Save a server, username, remote folder and SSH host key fingerprint. Use a password or a private key and optionally remember the credential in Keychain. **Window → Log** shows confirmed deliveries and details for stopped or failed transfers. [SFTP setup](../Examples/ExportExtensions/SFTP/README.md)

## SFTP and WordPress

The SFTP starter uses the [SFTP plugin](../Examples/ExportExtensions/SFTP/extension.json) if installed, or [Transmit SFTP](../Examples/ExportExtensions/Transmit/extension.json) otherwise. With neither installed, choose **Setup Guide…**, follow the [installation instructions](../Examples/ExportExtensions/README.md) and choose **… → Reload Plugins**. Save a destination before sending files. A saved SFTP destination always uses the plugin you configured.

The kit includes [WP Media Uploader](../Examples/ExportExtensions/WPMediaUploader/extension.json) and [Transmit SFTP](../Examples/ExportExtensions/Transmit/extension.json). The former uses an application bookmark and sends existing full-resolution JPEGs to the uploader. Complete the web upload in that app.

The Transmit plugin takes the exact name of a saved SFTP server and an optional favorite ID. Transmit owns the connection and credentials. A separate window shows the transfer to the favorite’s initial folder or a named subfolder. Enable **Subfolder** and choose a pattern such as `{client} {folder}` to open or create that folder. The plugin checks the batch and existing filenames first. It stops on an unexpected response or a change of folder. It records only uploads confirmed by Transmit. See the [setup instructions](../Examples/ExportExtensions/README.md) for duplicating a preset.

## Nextcloud deliveries

Install the [Nextcloud package](../Examples/ExportExtensions/README.md#nextcloud) and save **Outgoing + Link** with **Folder in Outgoing** set to `{folder}`. Choose **Anyone with link, no expiry** under **Sharing**. Press **E**, choose the preset and press Return. On first use grant access in your browser. The plugin checks your account, creates a fresh folder, uploads the staged files and verifies the recipient's view of the folder. This link lets anyone who has it view and download the photos until you revoke it in Nextcloud. Choose a 30-day link in Edit Destination if needed.

New Nextcloud presets default to **No public link**. Disabling the subfolder resets sharing to private. You can still choose to share individual files in that mode. Existing names block the upload. The Outgoing folder itself stays private.

With **Copy link automatically** on, the footer confirms the copy. For one folder, choose **Draft Email…** from the footer or **Window → Log** when the optional local iCloud draft action is installed. Enter a recipient, edit the text and choose **Save to iCloud Drafts**. Review and send it yourself. For multiple groups, each link appears on its own line on the clipboard. Open the Log to draft a separate message for one group.

## Installed plugins

* A plugin can have multiple presets. For example, create “Dropbox · Client 1” and “Dropbox · Client 2” with different folders and settings using the same installed Dropbox plugin. Cloud and FTP services require their own plugins. Keep passwords and tokens out of preset fields.
* Leave **Rename files** off to keep filenames. Otherwise enter a stem such as `Final_{sequence}`, `{original}_print` or `{date}_{sequence}`. The date is local to the export and the sequence starts at 0001. The same stem applies to the image and its companions. The picker shows the first resulting name when renaming. Only the prepared copies are renamed.
* Select **JPEG**, **RAW**, **XMP** or a combination for each upload preset. Each capture contributes the available matching files. If any capture has no match, the batch stops before upload.

## Names and mixed assignments

Use the braces menu while editing a preset. Type a catalog name such as `{folder} Selects` or a remote destination such as `{client}/{jobid}`. A protocol 2 plugin with a folder picker can use a **Subfolder** under that folder. A text option can also accept variables when the plugin declares support.

| Variable | Value |
|---|---|
| `{folder}`, `{parentfolder}` | Current review folder name or its parent |
| `{client}` | Client saved in the preset |
| `{jobid}`, `{event}`, `{creator}` | Saved Job Identifier, event or creator |
| `{city}`, `{state}`, `{country}` | Saved place |
| `{capturedate}`, `{datesort}` | Capture date as YYYY-MM-DD or YYYYMMDD |
| `{date}` | Local export day |
| `{original}`, `{sequence}` | Original stem or sequence number, for filenames only |

Slug: waits for metadata saves and checks every selected photo. **Ask Once** lets you enter a common value for this export or split the photos. **Separate Destinations** groups by the resulting destination and variable text options. Missing values can be filled in once. Different filenames alone never split a job. Slug: checks the groups before sending them in order. An uncertain delivery or a stop request halts the remaining groups. Each job has its own receipt.

## Plugin deliveries

Slug: prepares independent copies of only the selected file types. The source folder grant stays with the app. Preparation verifies the files and metadata used for output, naming, grouping, disclosure and embedding. Recheck these inputs before dispatch. A change to an unused sidecar has no bearing on an originals-only transfer. A changed input stops dispatch. The helper receives the paths of the job manifest and result file. The manifest contains opaque job and capture IDs, the selected destination, and relative paths to prepared copies.

One press of Return initiates one delivery per resolved destination. The helper checks access, input files and naming conflicts before its first write. It submits each file once and writes a final receipt before exiting. Slug: records that receipt, releases owned staging files after the helper exits and never resumes or replays an earlier job.

Open **Window → Log** or **… → Recent Exports** to see confirmed deliveries and failures. A missing or incomplete receipt leaves affected photos unconfirmed. A new export always starts with the current selection and preset.

## Install an exporter

In the Export window, choose **… → Copy Plugin Instructions for an Agent** and paste the instructions into your agent along with the service you want. The [bundled guide](../Sources/FrameReviewCore/Resources/ExportPluginGuide.md) includes a working dry run, sample data and a test checklist. For example, “Build a Nextcloud plugin for full-resolution JPEGs. Let me choose a remote folder per client and optionally return one read-only link. Test with a fake server first.”

Use **… → Open Plugins Folder…**. On first use, create **Frame Review Exporters** in the application scripts folder that opens. Move a complete package in or out and choose **… → Reload Plugins**. Use **+** to make the first preset. Missing plugins leave their presets visible but unavailable. After a declaration changes, review the settings with the pencil and save again.

Put each exporter in its own folder under `~/Library/Application Scripts/com.degner.framereview/Frame Review Exporters`. A native action package contains only `extension.json` and invokes a built-in action. A script package adds an executable file named `export`. The signed app reads that folder. Install helpers from sources you trust, since macOS runs user-installed Unix scripts under your account outside the app’s App Sandbox. [Apple’s NSUserUnixTask documentation](https://developer.apple.com/documentation/foundation/nsuserunixtask)

The independently runnable Local Folder example includes installation commands and tests. It writes to an existing folder with hard-link support. macOS may ask for access when an installed helper opens a protected destination such as Documents. [Local Folder exporter](../Examples/ExportExtensions/LocalFolder/README.md)

## Protocol 2

Set `providesShareURL` to true on an executable that promises a verified share URL. This enables the preset's clipboard setting. The host copies the complete set of links only on a successful live export. Report a failed link check through `outputIssue` and preserve accepted photos. An interrupted delivery or missing link never triggers another transfer.

Under **Share metadata**, enable only the requested fields that the preset should send. Structured metadata starts off, including GPS coordinates and original paths. This controls the JSON. Chosen names, embedded metadata and approved sidecars can also convey information. Select only trusted scripts.

Set `protocolVersion` to `2` and list fields in `requestedFields`. The manifest can include batch-level strings in `context`, arrays of strings in each capture’s `metadata`, and a shared `batchID` for split jobs. A text option can set `allowsVariables` to true. The script receives resolved values. A receipt can return `galleryURL`, `catalogPath` and named string `values` alongside `shareURL` and per-photo results. Use HTTPS for links. The provider plugin creates any authorized links. Slug: makes validated results available in the Log.

See the [plugin kit instructions](../Examples/ExportExtensions/README.md) for the package builder, example jobs, JSON schemas, validator and tests. The [agent guide](../Sources/FrameReviewCore/Resources/ExportPluginGuide.md) lists the supported fields. Protocol 1 packages still use their original format.

In protocol 2, fileTypes narrows the file kinds, defaultFileTypes sets the initial checkboxes, and a subfolder option accepts a resolved child name for a remote profile. A fixed directDestination can instead identify a remote root. A required sharing choice can specify noShareValue for private delivery. Return shareURLs for one verified link per file, in manifest order, or shareURL for one link.

## Version 1 declaration and files

| Key | Meaning |
|---|---|
| `protocolVersion` | Integer `1` |
| `identifier` | Stable extension identifier |
| `displayName` | Name shown in Export |
| `destinationLabel` | Label for the folder or destination text field |
| `destinationKind` | `folder` uses a native folder picker. `text` passes an exact nonempty string and is the default. |
| `supportsRetry` | Optional Boolean accepted for compatibility with existing exporters. Slug: starts a new job for each export. |
| `acceptedFileKinds` | Subset of `raw`, `raster`, `xmp`, `adjustment`, and `audio` |
| `options` | Ordered list of declarations with `key`, `label`, and `kind`. Add `required` and `defaultValue` where applicable. `choice` also needs `choices`. |

An option is `text`, `boolean`, or `choice`. The manifest stores answers as JSON strings and booleans. Service authentication belongs to the exporter.

The executable receives two arguments, the absolute paths to `manifest.json` and `result.json`. Each prepared file entry includes `path`, `kind`, and `byteCount`. Resolve `path` inside the job directory as `files/<capture UUID>/<filename>` and preserve the capture directory’s spelling. A result repeats `protocolVersion`, `jobID`, and `extensionIdentifier`, with at most one entry per manifest capture ID. Use `accepted`, `failed`, or `pending` as the status. `outputIdentifier` and `message` are optional. Write the result atomically. A successful process exit is separate from delivery. [Example manifest](../Examples/ExportExtensions/LocalFolder/README.md)

A result may also include one top-level `shareURL` for the batch. Provide a verified HTTPS URL without embedded credentials. The **Copy Link** button appears in **Window → Log** once every capture is accepted. An invalid link leaves confirmed deliveries intact. Return the link in the final receipt before the helper exits.

**Stop** cancels preparation or writes a regular `stop` marker for the active helper. Check the marker during work, report any completed captures, and leave unresolved captures pending. The Local Folder example checks between files and while copying, stops at the first failed capture, and marks unsent captures as failed. The script controls when it returns, so the stop request may take time. Quitting during an export shows a warning. **Keep Working** leaves the export running. **Quit Anyway** requests Stop and quits without waiting for the helper to return. Quitting before the helper exits can leave the delivery unconfirmed.

Use the job and capture IDs as idempotency keys within a job. Carry accepted results forward unchanged when updating its receipt. Local Folder checks for collisions before publishing copies.

Store generated state and caches outside the installed package, including Python bytecode caches.
