# Export extensions

Select frames in Contact Sheet and choose **Review → Export Photos**. Choose an installed exporter and its destination, then review the frame and file counts before starting. The selection is checked again at Start. A format the exporter cannot read is excluded from the displayed file count. If a selected capture has no supported image, choose an exporter that accepts it or revise the selection.

Frame Review prepares independent copies of the approved files and their supported companions. The source folder grant stays with Frame Review. Preparation verifies the image and companion revisions. Changes discovered during staging stop the job before dispatch. The helper receives the paths of the job manifest and result file. The manifest contains opaque job and capture IDs, the selected destination, and relative paths to prepared copies.

Open **Window → Log** and choose an export from the Job menu to read its saved receipt after relaunching. **Recent Exports** in Export setup opens the same Log filtered to Export. **Check Result** reconciles the saved record with the helper’s latest receipt. Frame Review gives accepted captures credit only when it reads a matching receipt. Omitted captures remain pending, as do captures without a valid receipt. A later receipt cannot erase a capture that was already accepted. Frame Review keeps the deliverable status tied to that job and leaves a new export as an explicit action.

For an exporter that supports retry, **Retry Unfinished** runs the same job against its saved destination after the previous helper returns. Frame Review checks the exporter, staged files and accepted receipts before launching it again. The exporter uses the existing receipt to skip accepted captures. For a folder export, the saved folder authorization must still resolve to the original directory. A remounted volume can be reused when its UUID and the folder’s identity and path still match. If a later receipt rewrites or omits an accepted entry, Frame Review keeps the previous results and prepared copies until a corrected receipt is checked.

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
| `supportsRetry` | Optional Boolean. Set `true` only when the exporter can resume the same job safely as described below. |
| `acceptedFileKinds` | Subset of `raw`, `raster`, `xmp`, `adjustment`, and `audio` |
| `options` | Ordered list of declarations with `key`, `label`, and `kind`. Add `required` and `defaultValue` where applicable. `choice` also needs `choices`. |

An option is `text`, `boolean`, or `choice`. The manifest stores answers as JSON strings and booleans. Service authentication belongs to the exporter.

The executable receives two arguments, the absolute paths to `manifest.json` and `result.json`. Each prepared file entry includes `path`, `kind`, and `byteCount`. Resolve `path` inside the job directory as `files/<capture UUID>/<filename>` and preserve the capture directory’s spelling. A result repeats `protocolVersion`, `jobID`, and `extensionIdentifier`, with at most one entry per manifest capture ID. Use `accepted`, `failed`, or `pending` as the status. `outputIdentifier` and `message` are optional. Write the result atomically. A successful process exit is separate from delivery. [Example manifest](../Examples/ExportExtensions/LocalFolder/README.md)

**Stop** cancels preparation or writes a regular `stop` marker for the active helper. Check the marker during work, report any completed captures, and leave unresolved captures pending. The Local Folder example checks between files and while copying. The script controls when it returns, so the stop request may take time. Quitting during an export shows a warning. **Keep Working** leaves the export running. **Quit Anyway** requests Stop and quits without waiting for the helper to return. Start a new export after reopening Frame Review if the previous one was interrupted. **Check Result** in Log can read a later receipt for the original job. A completed job can release its prepared copies once the runner has returned.

An exporter that declares retry support receives the same manifest and result paths on every attempt. Read and validate the previous result before writing, skip every accepted capture, and carry its accepted result forward unchanged. Use the job and capture IDs as a stable idempotency key for unfinished work. For a service, this also covers a previous request that committed before its receipt reached Frame Review. Refuse to resume if the previous result is unreadable or the prior delivery cannot be resolved safely. Serialize independent invocations for the same job. The Local Folder example uses an exclusive lock on the job directory and verifies any already published files for unfinished captures before recording acceptance.

Keep the installed package and its helper files unchanged for the lifetime of a retryable job. Store generated state and caches outside the package, including Python bytecode caches. Frame Review checks up to 1,024 members across eight levels of nested folders and disregards regular `.DS_Store` files created by Finder. Packages with symbolic links, unsupported file types, or contents that exceed those limits can still start a new export.
