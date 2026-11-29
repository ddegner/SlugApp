# Frame Review download and support

Frame Review is a Mac app for reviewing photo folders, captioning selects, and making verified copies. It requires an Apple silicon Mac with macOS 27.0 or later.

## Download and install

1. Download the ZIP and its SHA-256 file from [Frame Review releases](https://github.com/ddegner/FrameReview/releases). Private builds require access to the release repository.
2. Save both files in the same folder and run `shasum -a 256 -c <checksum-file>` in that folder, replacing `<checksum-file>` with the downloaded SHA-256 filename.
3. Unzip the archive, drag Frame Review into Applications, and open it there.
4. To upgrade, quit Frame Review and replace the app in Applications. Use **Open Folder** again if macOS asks you to renew access to a folder.

## Work with files

- Open a photo folder from Finder or choose **File → Open Folder**. Review mounted formats macOS can read. Choose writable APFS for metadata edits, renaming, and Copy Photos or Ingest destinations. Ingest can read from an exFAT camera card.
- Captions save automatically for a single photo. Batch changes use an explicit **Save**. Frame Review saves XMP and also embeds supported fields in JPEGs by default. You can set JPEG and supported RAW embedding in **Settings → Review → Metadata**.
- Online location lookup is optional. If you enable it and configure Geoapify, Ingest can send photo GPS coordinates and request information to Geoapify to fill in missing cities. Review those settings and the provider’s policy before enabling it. [Location lookup and privacy](offline-location-packs.md)

## If an operation stops

Open **Window → Log** from either review window. Select the job to see the affected file, destination, and count of verified results.

- For a caption, use **Retry Save** in Details after addressing the issue. Log can show a pending image embedding and offer **Retry Embedding** when the original files still match.
- For Copy Photos, start again from the original selection. For an interrupted Ingest with files in the previous destination, review a fresh Ingest plan in an empty job folder.
- For a failed Auto Ingest, use **Start Manual Ingest** in **Settings → Auto Ingest**. After the issue is resolved, choose **Re-enable for Next Mount**.
- For an export with an unknown result, use **Check Result** and inspect the destination before resending. The helper may already have delivered some files.
- For an interrupted rename, use **Finish Rename** in Log when the original folder is available.

For a support report, include the app version and build, macOS version, operation, source and destination filesystem types, and the relevant Log message. Remove private paths and captions before sharing a report. Use the same channel that provided your build.

## Candidate changes

- Metadata and transfer jobs stop at the first unexpected write failure. Verified results stay available and Log shows what needs attention.
- Reopening a folder checks interrupted metadata writes. An explicit retry can complete a verified remaining embed.
- Auto Ingest waits for a manual attempt after a failed or interrupted run. Export warns before resending to a destination with an outstanding result or a failed delivery.
- Preview checks that the candidate photo is ready before applying a rating, color, or tag. Closing Preview returns the Contact Sheet to the last displayed photo during a pending navigation step.
