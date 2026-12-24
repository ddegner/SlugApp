# One writer result for metadata saves

Keep **Save & Next** immediate. **A save succeeds when the writer verifies the requested metadata in every required file.** The [writer reports that result once](design-philosophy.md#define-each-command-once) and every part of Slug: uses it. The refactor removed **1,047 net production lines** compared with the working tree that already contained the six fixes.

**Accepted and implemented.** The interface remains independent of the ordered action queue. Verification ends at each required file. Unfinished metadata lives in memory until Quit, and the next session starts from the files. All 31 file-level cases in the original 17 methods passed in repeated runs.

**Verification on December 24, 2026.** The [additional tests](../Tests/FrameReviewAppTests/MetadataBackgroundWritesTests.swift) cover a failed retry, reopening after a partial save and a JPEG headline that preserves the inherited caption. All 21 generated JPEG and DNG combinations passed the mode matrix. Of 99 model and native groups, 97 passed. The photo-copy naming and Finder drop Undo and Redo failures also occurred before the refactor. XCTest timed out enabling UI automation before any of the five UI cases ran. Real camera fixtures were unavailable.

The original plan and estimates follow.

## In scope

- **Separate the UI from execution.** The editor shows new values immediately. The [existing queue](../Sources/FrameReviewApp/Metadata/MetadataSaveCoordinator.swift) runs commands one at a time in acceptance order, even after focus changes or a tab closes.
- **Use one result per command.** Cover direct edits, marks, paste, batch edits, templates, paired JPEG imports, explicit embedding and retries. Retain the original ID, photos, fields, clears and destinations.
- **Keep unfinished edits in memory.** On Quit, finish pending saves and warn about unsaved or unconfirmed work.
- **[Start each session from the files](design-philosophy.md#start-each-session-from-the-files).** Read images and sidecars in the chosen order. Keep the Log, preferences, saved templates and recovery for Ingest and file transfers intact.

A crash between the XMP and JPEG writes can leave different captions with no reminder on relaunch. Slug: reads the files as they stand.

## How a save works

| Moment | Interface | Queue and writer |
| --- | --- | --- |
| A direct caption is submitted. | Save & Next moves focus immediately. | Reserve the command and Undo position before waiting. |
| XMP finishes first. | Show progress without replacing newer typing. | Keep the command running until the JPEG finishes. |
| The JPEG fails. | Preview withholds that JPEG. For a paste, Apply keeps the tab and paste open. | Report a partial save. Undo covers the XMP change. |
| The photographer presses ⌘S again after a direct edit. | With no new typing, retry the outstanding image edit. | Use a new command ID. Check the original files and XMP version. Leave verified files alone. |
| The photographer types a credit instead. | The new credit can autosave. | Write only the credit. Preserve the failed caption and its warning. |

### One decision about success

Extend [`MetadataBatch.Result`](../Sources/FrameReviewCore/MetadataBatch.swift) and reuse [`OperationOutcome`](../Sources/FrameReviewCore/FileJob.swift). The [capture writer](../Sources/FrameReviewCore/CaptureMetadataWriter.swift) supplies the facts. The batch worker combines them once, including for a single photo. Keep the existing queue and types. No new service, queue or persistent store is needed.

- **File.** Record the URL and outcome in target order. The choices are verified, failed, uncertain or unattempted. An unchanged file counts when the writer confirms it meets the request.
- **Photo.** Keep its identity, field changes and required file outcomes. As soon as every required destination verifies, the photo is saved. Refreshing the editor cannot change that verdict.
- **Command.** Finish exactly once. A rejected plan leaves files unattempted. Untag All can legitimately find no targets. A Stop ends the job as Stopped and keeps every verified photo saved and available for Undo.

### Where verification ends

Apply [Keep safeguards proportionate](design-philosophy.md#keep-safeguards-proportionate). [XMPStore](../Sources/FrameReviewCore/XMPStore.swift) already checks whether a higher priority source would hide an edit. Its image writer compares the published packet with the intended values and verifies the fields in that image. No additional Slug error was identified that requires reading all sources together again after success.

Remove the extra combined read from the save path. Update just the verified fields on the existing editor baseline. For example, a new JPEG headline must leave a caption inherited from XMP visible. Preserve explicit clears, the sidecar version, current image identity and newer typing. Use the usual display read when needed. A display problem cannot hold the queue, block Apply, create a retry or trigger a Quit warning for a verified save.

## Implementation order

### 1. Protect the working behavior

Start from the working tree containing the six fixes, including [`MetadataCommitTests.swift`](../Tests/FrameReviewAppTests/MetadataCommitTests.swift). Ensure it stays in the normal test target. Record a baseline for its **17 methods and 31 cases** and for the production files in scope. Keep unrelated working changes separate.

**Check the fixtures.** Pause real writes at controlled points. Keep the independent XML reader, exact field checks, byte comparisons and untouched neighbor checks.

### 2. Have the writer return the complete result

Keep the ordered destinations on the write plan. Pass the command ID directly to the worker so it does not depend on a disk journal. Replace `Outcome.files(in:)` and its guesses from `attempted` and `affectedFile` with actual file outcomes. Route [Embed Saved Metadata](../Sources/FrameReviewCore/SavedMetadataEmbedding.swift) and explicit retry through the same result.

For image writes, carry forward the verified snapshot already returned by `embedImageXMP`. Remove the post-write call to `readVerifiedImageOnlySave` and the `ReadbackFailure` branch. Keep the original source and version checks for an empty `verifyImageOnly` plan, where no file was written. Use the existing plan validation for those checks.

**Check the worker without a window.** Cover unchanged destinations, a rejected plan, failure on the second file, uncertain publication and Stop before and after publication. Every required file must appear once. A file whose own write could not be verified stays uncertain. Later untouched photos stay unattempted.

### 3. Make the queue deliver that result once

Give every exit path, including a preparation failure, one place to finish the command. Store its result once on `PendingMetadataEdit`. The queue finishes the Undo record before releasing the next command. The UI observes progress and the result. Remove `writeFailed`, `leftUnwritten` and duplicate verdicts in [single saves](../Sources/FrameReviewApp/Metadata/WorkspaceMetadata.swift), [batches](../Sources/FrameReviewApp/Metadata/WorkspaceBatchTemplate.swift) and embedding.

Use one session record of unresolved outcomes per photo, file and field. Derive [mark warnings](../Sources/FrameReviewApp/Review/ReviewMarksStore.swift) and embedding issues from it. Retain the original write instructions only where retry needs them. A successful correction or Undo clears only the matching fields and file versions.

- [Apply](../Sources/FrameReviewApp/Metadata/WorkspaceSelectionMetadata.swift) awaits its exact command. A newer draft survives an older completion.
- [Preview](../Sources/FrameReviewApp/Preview/PreviewFileDrag.swift) waits only for edits to its image. Check that file’s outcome, unresolved earlier edits and current identity. [Delivery](../Sources/FrameReviewApp/Transfers/WorkspaceHandoff.swift) still checks all required outputs.
- [Undo](../Sources/FrameReviewApp/Review/WorkspaceUndo.swift) keeps its existing change recorder and temporary storage for large jobs. A Log error cannot turn a verified write into a retry.

**Check all six regressions**, Preview after the queue drains, a failed retry and Undo of a partial save. Confirm unrelated failures remain visible.

### 4. Protect Quit before removing draft storage

Keep the existing Apply or Discard decision for a paste or batch. In [Quit preparation](../Sources/FrameReviewApp/AppShell/Workspace.swift), drain valid autosaves and accepted writes. Then check for unfinished text and unresolved saves, even when there is no active task, the original tab is closed or the XMP draft looks clean. Never retry a failed field on Quit.

Propose one warning that identifies what was saved and what remains at risk. **Keep Working** is the safe default and preserves the session. **Quit Anyway** closes without further writes. A clean Quit stays silent.

**Check both choices** with an incomplete keyword, a failed rating and a JPEG failure after XMP success. Confirm an unrelated valid edit reached disk before the warning. Confirm Keep Working allows correction and a later clean Quit.

### 5. Remove metadata recovery across launches

Remove the persistence paths together once their live consumers use the writer result.

- Remove metadata draft loading, checkpoints, restoration flags and startup waits from the [draft store](../Sources/FrameReviewApp/Metadata/MetadataDraftStore.swift), [workspace storage](../Sources/FrameReviewApp/AppShell/WorkspaceStore.swift) and [startup](../Sources/FrameReviewApp/AppShell/WorkspaceStartup.swift). Keep the live edit session, field ownership, autosave timer and conflict checks.
- Remove metadata batch manifests, individual write journals, launch inspection and the waits they impose on editing and handoff. Keep pending image edits in memory for retry and same-session checks of an uncertain sidecar. Keep the read used by Undo even if its current name mentions recovery.
- Ignore older metadata recovery files without deleting them. Keep historical Log entries independent of current file state. Update the [user guide](guide.md) and replace the earlier combined-read rule in the [design reference](design-reference.md#account-for-every-operation) alongside the implementation.

**Check a fresh launch.** Confirm a save creates no new draft or recovery records. Open and read the original photo in a new workspace. Include old records, a failed save and an outside edit between sessions. Verify the editor shows the current file values, no prior draft or retry returns, and opening the folder leaves all bytes unchanged.

## Permanent regression checks

Keep all six groups in [the existing file tests](../Tests/FrameReviewAppTests/MetadataCommitTests.swift). Preserve the standalone JPEG, sidecar-only and paired cases wherever they run today. The paired fixtures exercise JPEG and XMP writing. Actual RAW embedding has its own compatibility tests.

| Original bug | Evidence required after the change |
| --- | --- |
| 1. A repeated caption is lost. | Queue A → AB → A, restore AB during the third write and press Save & Next. Focus moves immediately. Every required file ends with AB. |
| 2. A caption correction restores an older mark. | Interleave two captions with Tag then Untag or Red then Blue. Reopen every output and verify the final caption and last mark. Preserve an intentional label clear. |
| 3. Explicit Tag skips a destination. | Start with a local tag, XMP-only tag or failed JPEG. Explicit Tag must leave both XMP and JPEG tagged. |
| 4. A failed write suppresses a different edit. | Fail a rating, then save a caption. Fail a JPEG caption, then save a credit. Read back the new fields separately and verify the failed field was never retried. |
| 5. Apply closes after only XMP succeeds. | Fail the JPEG during a paste. Keep the tab and paste. A successful second Apply closes it, writes the JPEG and leaves the saved XMP bytes unchanged. |
| 6. Preview receives a stale JPEG. | Fail the JPEG during handoff. The launcher receives nothing, including on a second attempt after the queue drains. After explicit correction, read the caption from the actual URL handed off. |

**Preserve the evidence in the six regressions.** Keep both pauses in the queued-clear test. Verify the pending clear in memory, the temporary caption on disk and the final clear on disk. Replace journal-empty assertions with proof that the matching issue and retry are gone. Exercise the Quit warning explicitly in the two failure cases. Keep the checks for replaced files, two failed corrections, sidecar-only edits and untouched photos.

**Separate cancellation from verification.** In [XMPStoreTests](../Tests/FrameReviewCoreTests/XMPStoreTests.swift), the current test cancels the task after the first verified file. Expect the first photo saved, the job stopped, the second photo untouched and only the first change in Undo. Keep both disk reads. Separately prove a normal save completes without a combined read.

**Test the display independently.** In [capture tests](../Tests/FrameReviewCoreTests/CaptureMetadataWritingTests.swift) and the [mode matrix](../tools/compatibility/MetadataModeMatrix.swift), reopen the photo through the ordinary reader to check source priority, unchanged fields and explicit clears. Keep the [JPEG fault probe](../tools/compatibility/JPEGPublisherFaultProbe.swift) working when removing any journal callbacks it uses.

## Verification before release

1. Run the file suite after each step and repeat it in fresh processes. Compare the case list with the baseline. Keep the file, Stop and Undo assertions in [core tests](../Tests/FrameReviewCoreTests/XMPStoreTests.swift) when replacing obsolete recovery expectations.
2. Run the [model and UI checks](../tools/qualification/README.md), including Save & Next focus, paste, Undo, Redo and 20 consecutive caption saves. Run camera fixtures when available. Report missing fixtures and any automation timeout separately from passes.
3. Compare failures with the starting tree. Earlier checks reproduced failures in photo-copy naming and Finder drop Undo and Redo on the unchanged revision. Recheck the baseline before attributing a failure. Verify both app and RAW service versions on a build.
4. Report actual production lines added, removed and moved. Review every remaining decision about success. It must trace to the writer’s result.

## Estimated reduction in production code

Most savings come from removing metadata recovery and stored drafts. Sharing the writer’s verdict alone saves about 20–60 lines.

| Area | Existing lines to replace | Estimated replacement |
| --- | ---: | ---: |
| Shared result for current saves, Apply, Preview, Undo and the Log | 194 | 133–176 |
| [Batch records](../Sources/FrameReviewCore/XMPStore.swift) and [batch inspection](../Sources/FrameReviewApp/Metadata/WorkspaceBatchTemplate.swift) | 242 | 25–45 |
| [Individual write records](../Sources/FrameReviewCore/CaptureMetadataWriter.swift) and their callers | 208 | 40–70 |
| [Checking prior writes](../Sources/FrameReviewApp/Metadata/WorkspaceEmbeddedMetadata.swift) and waiting for those checks | 242 | 20–45 |
| [Draft storage](../Sources/FrameReviewApp/Metadata/MetadataDraftStore.swift), restoration and Quit handling | 168 | 20–40 |
| **Total** | **1,054** | **238–376** |

The audit counted distinct blocks in 23 Swift files. Replacement sizes include the proposed Quit warning. No extra savings are claimed for removing the combined read until the editor changes can be measured. Exclude tests, documentation, unrelated edits and code that simply moves. Preserve verified behavior even if the final reduction is smaller.
