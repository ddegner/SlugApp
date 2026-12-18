# Slug: export plugin kit

Unzip the kit and read **Plugin Guide.md**, or give the folder to an agent and describe the destination. The examples are independent. Install only the package you want.

| Folder | Purpose |
|---|---|
| CaptureOne | Two editable catalog presets for referenced originals |
| OpenInApplication | Open photos in place or move them to a folder and open them in a chosen app |
| OpenWebsite | Visura and PhotoShelter links for uploads completed in your browser |
| WPMediaUploader | Hands full-resolution JPEGs to WP Media Uploader for review |
| SFTP | Uploads directly to an SSH server using a password or private key |
| Transmit | Sends selected files to a saved Transmit 5 SFTP favorite or a subfolder |
| Nextcloud | Delivers files in Outgoing with optional folder or individual links |
| LocalFolder | Writes copies to the chosen folder or a variable subfolder |
| ExampleUploader | Protocol 2 dry run with a pending receipt and no network activity |

## Add a preset

1. In Slug: select photos and press **E**. Choose **… → Open Plugins Folder**. If needed, create **Frame Review Exporters** inside the application scripts folder that opens.
2. Put a reviewed package folder there. Its extension.json must be immediately inside that folder. Executable packages run under your account outside the app sandbox.
3. Choose **… → Reload Plugins**, then **+** and the package name. Save a preset. Duplicate it to change one client's settings. Save again after reviewing a changed declaration.
4. Use ↑ and ↓ to select a destination and Return to use it. Choose **Window → Log** for delivery receipts.

The Capture One package uses **Primary Original**. It chooses either `{folder}` or `{folder} Selects` in the current folder and creates the exact catalog if needed. Prefer **Ask Every Time** for a manual chooser. To divide a selection by assignment, set Catalog to `{jobid} Selects` and Mixed values to **Separate Destinations**.

## Open in Application

Choose **+ → Open in Application…** and select an app. Give the preset a name, choose **Open in Place** or **Move and Open** and choose which images the app should open. The built-in plugin is ready to use. The optional OpenInApplication package provides editable examples of both actions.

For **Move and Open**, choose a writable APFS folder. Enable **Subfolder** to use a pattern such as `{folder} Selects`. Slug: moves each matching photo with its paired image and companions. Only the chosen images open. Existing names block the move. Use **+ → Duplicate Destination…** to make another preset for the same app.

## Open Website

The Visura and PhotoShelter presets are built into Slug:. In Export, choose **+ → Open Website → Custom Website…** to save another upload page. The editable OpenWebsite package uses a name and an HTTPS URL for each preset. Complete the upload in the browser.

## WP Media Uploader

Choose **+ → WP Media Uploader → WP Media Uploader** and select WP Media Uploader.app. Save with **JPEG Only**. Choose a site and complete the upload in the uploader. Slug: does not render RAW files.

## Files and names

For SFTP, Transmit, Nextcloud and Local Folder, choose any combination of **JPEG**, **RAW** and **XMP** per preset. JPEG is the default. Every selected photo needs at least one matching file. Enable **Rename files** for a pattern such as `{client}_{sequence}`. Companions share the same stem. Original files remain unchanged.

## SFTP

Choose the **SFTP** starter and press Return to set up the first destination. Use **+ → SFTP** for another server. Open **Window → Log** to review confirmed deliveries and any issues. [SFTP setup and build instructions](SFTP/README.md)

## Nextcloud

Install the built Nextcloud folder. Choose **+ → Nextcloud · Public Link**. Set **Folder in Outgoing** to `{folder}`, enter the HTTPS server origin and the account's Nextcloud user ID, then choose **Sharing** and, for links, **Copy link automatically**. The account needs a private, writable, shareable Outgoing folder. Use Nextcloud 29 or newer at the server root with public WebDAV enabled.

The first export opens Nextcloud's sign-in page. Grant access in your browser. The plugin stores its app password in Keychain. To connect before exporting, run the built helper with `export --connect https://cloud.example.org USER_ID` using its full path. A revoked app password can be removed from Keychain under Frame Review Nextcloud.

With **Folder in Outgoing** enabled, each export creates a fresh folder. A name collision adds a number. New presets default to private. Choose a public link with no expiry or a 30-day link to share the new folder. Files may contain embedded location data. Anyone with the link can view and download the contents, including files you add there later. Revoke the link in Nextcloud when done.

Turning off **Folder in Outgoing** resets sharing to private. Existing names block a direct upload. Choosing a public link in this mode creates a link for each new file and leaves the parent private. **Copy Links** copies one verified link per line.

**Window → Log** shows the actual folder and **Copy Link** for a single shared delivery. If the link is unconfirmed, inspect sharing in Nextcloud before starting another export. A share may exist even if its confirmation never reached the app.

The Swift source and a small libcurl wrapper are included. From the source tree, build with `Examples/ExportExtensions/Nextcloud/build.sh Build/NextcloudPlugin`. Sign the resulting executable with a stable identity for Keychain access across updates. Keep the separately installed, optional email helper outside exporter packages.

## Transmit SFTP

Create a saved SFTP server in Transmit 5, including its initial remote folder. Choose **+ → Transmit SFTP** in the app. Enter the exact, unique favorite name. Optionally pin the server by its Transmit identifier. If you duplicate the preset for a different server, replace or clear the old identifier. Leave credentials in Transmit. The plugin expects Transmit.app in Applications and macOS Command Line Tools.

Enable **Subfolder** for one folder such as `{folder}` inside the favorite. The plugin opens the exact named folder or creates it if missing.

Return starts a real transfer. macOS may ask for permission to control Transmit. The plugin opens a separate window and sends each prepared file once. It checks for duplicate names in the batch and the destination listing before sending. Keep the remote pane open and in the destination folder. If a conflict arises while sending, Transmit asks how to handle it. A stop takes effect between photos. Check the transfer window for any unconfirmed delivery.

macOS can block Transmit from reading the app’s private storage. The plugin copies only the validated files into a separate temporary folder accessible to your account. It preserves their filenames and contents and removes the copies when Transmit returns. Allow enough temporary space for the batch.

The tests use a stand-in for the Transmit handlers and never connect to a server. When Transmit is installed, a compile check also verifies that the upload command uses Transmit’s own duplicate-file option. Only use a server the photographer has authorized for live testing.

## Verify the kit

From the extracted kit folder run these commands with macOS Command Line Tools installed.

```sh
python3 -B validate.py CaptureOne OpenInApplication OpenWebsite LocalFolder ExampleUploader WPMediaUploader Transmit Nextcloud SFTP
python3 -B -m unittest discover -s Tests
python3 -B -m unittest discover -s LocalFolder
```

The tests copy the dry run to a temporary directory and check the receipt. Its four-byte test file is only a protocol fixture. **Example success.json** illustrates a completed delivery. Keep it separate from real results.

In the Slug: source checkout run `python3 -B tools/build_export_plugin_kit.py Build/ExportKit` to package these examples with the app's current native declarations, validation tools and JSON schemas.
