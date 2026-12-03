# Export extensions

Select frames in Contact Sheet and choose **Review → Export Photos**. Choose an installed exporter and its destination, then review the frame and file counts before starting. The selection is checked again at Start. A format the exporter cannot read is excluded from the displayed file count. If a selected capture has no supported image, choose an exporter that accepts it or revise the selection.

Frame Review prepares independent copies of the approved files and their supported companions. The source folder grant stays with Frame Review. Preparation verifies the image and companion revisions. Changes discovered during staging stop the job before dispatch. The helper receives the paths of the job manifest and result file. The manifest contains opaque job and capture IDs, the selected destination, and relative paths to prepared copies.

Open **Window → Log** and choose an export from the Job menu to read its saved receipt after relaunching. **Recent Exports** in Export setup opens the same Log filtered to Export. **Check Result** reconciles the saved record with the helper’s latest receipt without running the exporter again. Frame Review gives accepted captures credit only when it reads a matching receipt. Omitted captures remain pending, as do captures without a valid receipt. A later receipt cannot erase a capture that was already accepted. Frame Review keeps the deliverable status tied to that job and leaves a new export as an explicit action.

After a failure or interruption, use **Check Result** in Log and inspect the destination. The helper may have written files before its last receipt. To send photos again, start a new export from the originals. Each subsequent export gets its own job ID and manifest. When the previous attempt at the same destination may have started and remains incomplete, Frame Review asks for confirmation before resending the full selection.

## Install an exporter

Put each exporter in its own folder under `~/Library/Application Scripts/com.degner.framereview/Frame Review Exporters`. Use `extension.json` for its declaration and an executable file named `export` as the entry point. The signed app reads that folder. Install helpers from sources you trust, since macOS runs user-installed Unix scripts under your account outside Frame Review’s App Sandbox. [Apple’s NSUserUnixTask documentation](https://developer.apple.com/documentation/foundation/nsuserunixtask)

The independently runnable Local Folder example includes installation commands and tests. It writes to an existing folder with hard-link support. macOS may ask for access when an installed helper opens a protected destination such as Documents. [Local Folder exporter](../Examples/ExportExtensions/LocalFolder/README.md)

## Version 1 declaration and files

| Key | Meaning |
|---|---|
| `protocolVersion` | Integer `1` |
| `identifier` | Stable extension identifier |
| `displayName` | Name shown in Export |
| `destinationLabel` | Label for the folder or destination text field |
| `destinationKind` | `folder` uses a native folder picker. `text` passes an exact nonempty string and is the default. |
| `supportsRetry` | Optional Boolean accepted for compatibility with existing exporters. Frame Review starts a new job for each export. |
| `acceptedFileKinds` | Subset of `raw`, `raster`, `xmp`, `adjustment`, and `audio` |
| `options` | Ordered list of declarations with `key`, `label`, and `kind`. Add `required` and `defaultValue` where applicable. `choice` also needs `choices`. |

An option is `text`, `boolean`, or `choice`. The manifest stores answers as JSON strings and booleans. Service authentication belongs to the exporter.

The executable receives two arguments, the absolute paths to `manifest.json` and `result.json`. Each prepared file entry includes `path`, `kind`, and `byteCount`. Resolve `path` inside the job directory as `files/<capture UUID>/<filename>` and preserve the capture directory’s spelling. A result repeats `protocolVersion`, `jobID`, and `extensionIdentifier`, with at most one entry per manifest capture ID. Use `accepted`, `failed`, or `pending` as the status. `outputIdentifier` and `message` are optional. Write the result atomically. A successful process exit is separate from delivery. [Example manifest](../Examples/ExportExtensions/LocalFolder/README.md)

**Stop** cancels preparation or writes a regular `stop` marker for the active helper. Check the marker during work, report any completed captures, and leave unresolved captures pending. The Local Folder example checks between files and while copying, stops at the first failed capture, and leaves later captures pending. The script controls when it returns, so the stop request may take time. Quitting during an export shows a warning. **Keep Working** leaves the export running. **Quit Anyway** requests Stop and quits without waiting for the helper to return. **Check Result** in Log can read a later receipt for the original job. A completed job can release its prepared copies once the runner has returned.

Use the job and capture IDs as idempotency keys within a job. Carry accepted results forward unchanged when updating its receipt. The Local Folder example verifies existing destination files before giving them credit.

Store generated state and caches outside the installed package, including Python bytecode caches.
