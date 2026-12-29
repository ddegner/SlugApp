# Download and support for Slug:

Slug: is a Mac app for reviewing photo folders, captioning selects, and making verified copies. It requires an Apple silicon Mac with macOS 27.0 or later.

## Download and install

1. Download the ZIP and its SHA-256 file from [Releases](https://github.com/ddegner/SlugApp/releases). Private builds require access to the release repository.
2. Save both files in the same folder and run `shasum -a 256 -c <checksum-file>` in that folder, replacing `<checksum-file>` with the downloaded SHA-256 filename.
3. Unzip the archive, drag **Slug:** into Applications, and open it there.
4. To upgrade, quit the app and replace it in Applications. Use **Open Folder** again if macOS asks you to renew access to a folder.

## Work with files

- Open a photo folder from Finder or choose **File → Open Folder**. Review mounted formats macOS can read. Choose writable APFS for metadata edits, renaming, and Copy Photos or Ingest destinations. Ingest can read from an exFAT camera card.
- Captions save automatically for a single photo. Batch changes use an explicit **Save**. Slug: saves XMP and also embeds supported fields in JPEGs by default. You can set JPEG and supported RAW embedding in **Settings → Review → Metadata**.
- Online location lookup is optional. If you enable it and configure Geoapify, Ingest can send photo GPS coordinates and request information to Geoapify to fill in missing cities. Review those settings and the provider’s policy before enabling it. [Location lookup and privacy](offline-location-packs.md)

## If an operation stops

Open **Window → Log** from either review window. Select the job to see the affected file, destination, and count of verified results.

- For a caption, use **Retry Save** in Details after addressing the issue. Log can show a pending image embedding and offer **Retry Embedding** when the original files still match.
- For Copy Photos, start again from the original selection. For an interrupted Ingest with files in the previous destination, review a fresh Ingest plan in an empty job folder.
- For an export with an unknown result, use **Check Result** and inspect the destination before resending. The helper may already have delivered some files.
- For an interrupted rename, use **Finish Rename** in Log when the original folder is available.

## Report a bug

Press **⌘K**, type *report bug* and choose **Report Bug**. **Copy Errors** copies just the errors in the log, newest first. **Copy Full Log** includes the app version, macOS version and all retained entries.

Both options replace file paths with `[path]`. If Slug: can’t tell where a path ends, it hides the whole message. Copies made directly from **Window → Log** retain the original paths.

Choose **Open GitHub Issue** or use the channel that provided your build. Describe what you were doing when the problem occurred. If you paste a log with **⌘V**, check it for other private details before posting.

## Candidate changes

- Metadata and transfer jobs stop at the first unexpected write failure. Verified results stay available and Log shows what needs attention.
- Reopening a folder checks interrupted metadata writes. An explicit retry can complete a verified remaining embed.
- Export warns before resending to a destination with an outstanding result or a failed delivery.
- Preview checks that the candidate photo is ready before applying a rating, color, or tag. Closing Preview returns the Contact Sheet to the last displayed photo during a pending navigation step.
