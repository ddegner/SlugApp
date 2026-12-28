# Normal and remote folders in Slug:

**Feature matrix · Implementation review · 28 December 2026**

Of the **75 features** below, 71 are available remotely (95%), 2 have **Limited** support and 2 marked **No** are intentionally local. Among the 73 features in scope for remote folders, **71 are available (97%)**. These counts describe implementation. They assume the Mac and worker are updated together.

**What changed** · Remote support rose from 68 to 71 of 75 rows with [photo commands](slug-server.md#rename-duplicate-and-restore-photos), [folder commands](slug-server.md#organize-folders-on-the-server) and [file drops into a writable server folder](slug-server.md#drop-files-into-a-server-folder). The [latest checks](verification.md#server-uploads--28-december-2026) used disposable files and a worker on macOS. Linux and live SSH remain unverified for these changes.

## Progress by feature area

Each row in the detailed matrix counts once. A feature counts as available when you can complete the task remotely under the conditions in its row. The percentage excludes limited features.

| Area | Available | Limited | Unavailable | Total |
| --- | ---: | ---: | ---: | ---: |
| [Folders](#folders) | 11 | 0 | 1 | 12 |
| [Review](#review) | 15 | 1 | 0 | 16 |
| [Culling and sorting](#culling-and-sorting) | 12 | 0 | 0 | 12 |
| [Metadata](#metadata) | 16 | 0 | 0 | 16 |
| [Files and delivery](#files-and-delivery) | 11 | 0 | 1 | 12 |
| [Recovery](#recovery) | 6 | 1 | 0 | 7 |
| **Total** | **71** | **2** | **2** | **75** |

[See which code is shared](#where-the-code-is-shared), [three more places to reuse existing code](#where-more-code-could-be-shared) and [the development priorities](slug-server-handoff.md).

**Still limited** · Standalone RAW previews depend on the worker’s decoder. Undo and Redo cover the open folder.

**Local by design** · Ingest uses local sources and destinations. Reviewing a server folder requires a live connection. The cache speeds up connected reviews.

## Using the two folder types

You can cull, compare, inspect at 100%, rate, apply caption templates, print and export from either folder. Choose **File → Include Subfolders** to review a whole shoot on one Contact Sheet. Press **E** to send a remote selection to a destination. Use **File → Copy on Server…** for another folder in the same shortcut. To save copies on the Mac, drag photos to Finder or choose **File → Download Selected…**.

- A **normal folder** opens through macOS. This includes a card, external drive or network share mounted in Finder. The tables assume a writable local APFS folder. Slug can browse and copy from other readable volumes.
- A **remote folder** opens through **Remote** in the sidebar or **File → Open Slug Server…**. The tables assume a live connection with write access. A second session can browse, print, export and download while the first holds write access.

**What preloads?** Both folder types prepare nearby thumbnails and up to 36 Fit previews ahead and five behind, even with subfolders included. Preloading never transfers originals. Slug pauses speculative image requests when macOS signals memory pressure. In a [separate worker test](verification.md#download-templates-and-stop--28-december-2026), two RAW and JPEG pairs needed four preview requests in total. Opening the prefetched photos reused all four images.

- Remote folders load editable fields for up to 12 photos at first, then prioritize visible photos and the one in focus. With Details open, Slug prepares the next and previous photos’ fields. In Caption it follows your shortlist. Field reads pause during saves.
- [Copy on Server](verification.md#copy-on-server--28-december-2026), [Duplicate, Rename and Trash](verification.md#server-photo-operations--28-december-2026) and [Upload Files](verification.md#server-uploads--28-december-2026) kept preloads for unaffected photos. In three 24-photo tests, the next thumbnail, Fit preview and two neighboring metadata records needed no repeat requests after the changes.
- Camera details load when you pause with those fields visible or choose a sort that needs them.
- In a [test with 12 RAW and JPEG pairs](verification.md#remote-subfolders--28-december-2026), both folder layouts used about 821 KB for 12 thumbnails, 1.4 KB for editable fields and 1.42 MB for one Fit preview. [Adding captions and other fields](verification.md#remote-finder-and-folder-info--28-december-2026) raised the metadata to 5.3 KB. Actual sizes vary.

**What happens at 100%?** Slug retrieves the primary file for the photo you inspect and decodes it on the Mac. In a RAW and JPEG pair that means the RAW. Linked Compare can fetch both photos. The Mac deletes its temporary copies after decoding and can reuse the pixels in memory. Choose Fit to return to the server preview.

**When do I need a normal folder?** Use one to work offline or run Ingest. You can organize both photos and folders on the server. To change a shortcut’s own folder, open its parent through a broader authorized shortcut. To make a copy on the same server, use **Copy on Server…**. Drag files from Finder onto the remote Contact Sheet to upload them. For a Mac copy, use **Download Selected…**. Renaming the downloaded copy leaves the server file unchanged.

[Folders](#folders) · [Review](#review) · [Culling and sorting](#culling-and-sorting) · [Metadata](#metadata) · [Files and delivery](#files-and-delivery) · [Recovery](#recovery) · [Code reuse](#where-the-code-is-shared) · [Evidence](#evidence)

## Folders

| Feature | Normal folder | Remote folder |
| --- | --- | --- |
| Open a folder | Open Folder, Open Recent, Finder or sidebar | Pair a server over SSH and use Add Server Folder or a saved shortcut |
| Save marks and metadata in place | Requires writable local APFS | Requires the server’s single writer and a supported writable volume. The worker checks for APFS on macOS or Btrfs or ext4 on Linux |
| Save a sidebar location | Folders and Favorites | Named shortcuts under Remote, including several subfolders on one server |
| Remove a shortcut | Leaves files in place | Leaves files, the paired account and other shortcuts in place |
| Close Folder | Closes the current folder and its navigation history | Disconnects the session and returns to the previous local folder if one was open |
| Browse subfolders and ancestors | Sidebar, path and pull-down folder drawer | Same three controls within the shortcut. Pull down at the top of the Contact Sheet to see subfolders and **Up One Folder**. The shortcut’s root is the highest level |
| Back and Forward | Folder history in both directions | Back and Forward remember visits within the current shortcut. Open Parent Folder goes up one level |
| Include Subfolders on one Contact Sheet | Yes | [Yes](slug-server.md#include-subfolders), even with read-only access. Slug remembers the choice for each folder on this Mac |
| Detect new or changed files | Folder monitoring and Recheck Folder | Checks the open folder every three seconds between operations. Prioritizes the focused photo and checks other files in batches, including subfolders when enabled. Refresh or Recheck Folder requests a full listing |
| Jump to Newest Photo | Menu command and clickable arrival count | Same command and count for automatic arrivals and manual refreshes |
| Reopen with the same sort, filters and focus | Yes, for up to 48 local folders. Show Selected also restores its membership | Yes. This Mac remembers up to 48 remote folders. Show Selected, focus and the reference follow matching photos when you reopen the folder |
| Work without a server connection | Yes, while macOS can access the files | **No**. The Mac caches listings and previews but needs a live connection to display them |

## Review

| Feature | Normal folder | Remote folder |
| --- | --- | --- |
| Contact Sheet, thumbnail sizing, Folders and Details | Yes | Yes |
| Group known RAW + JPEG or HIF pairs and their sidecars | Yes | Yes |
| Hover for filenames, sizes and access warnings | Yes | Yes |
| Browse with arrows, toggle with Space or ⌘-click, select ranges, select all or deselect | Yes | Yes |
| Open Preview with Return or a double-click and keep the selection | Yes | Yes |
| Preload thumbnails while scrolling | Favors the direction of travel. The limit varies from 24 to 120 nearby requests with thumbnail size | Same scheduling. Visible photos take priority over background requests |
| Preload Fit previews | Up to 36 ahead and 5 behind, adapting to direction | Same lookahead, using server previews and the Mac’s cache |
| Filmstrip, panel visibility and layout controls | Yes | Yes |
| Compare side by side or stacked, pin a reference and link zoom and pan | Yes | Yes. Linked 100% inspection requests the original for each pane |
| Choose the preview source for a pair | Can prefer the paired image for Fit and request the primary for detail | Same Fit preference. The worker tries the other member if needed. At 100%, Slug requests the RAW |
| Fit, zoom, pan and inspect at 100% | Can load original pixels when decoding allows | Yes. Fit uses up to 2,048 pixels. At 100% and above, Slug loads the original when the Mac can decode it and the file fits the 512 MiB limit. **Preview pixels only** identifies a fallback |
| Preview a standalone RAW | Depends on the Mac’s decoder and the camera file | **Limited** in Fit by the host decoder. Linux needs an embedded JPEG. At 100%, the Mac can decode a supported RAW even without a server preview |
| Zoom to Eye | Yes, with a detectable eye | Yes, in Preview or Compare when the eye is detectable in the server preview |
| Histogram | Based on a thumbnail | Based on a server thumbnail |
| Photo Info | File size, dimensions, camera, lens, capture time and exposure when available | The same fields when present in supported camera headers. File size is immediate. Camera details load once you pause on a photo with those fields visible |
| Find Commands, shortcuts and custom layouts | Yes | Yes, subject to the command limits below |

## Culling and sorting

| Feature | Normal folder | Remote folder |
| --- | --- | --- |
| Tag or untag, rate 0–5 and set or clear color labels | Yes | Yes, with write access |
| Auto-advance after rating or tagging during inspection | Yes | Yes |
| Find by filename and filter by selection, tags, stars or colors | Yes | Yes. Slug reads any remaining marks as needed |
| Sort by filename, modification time, rating or color, and reverse the order | Yes | Yes |
| Sort by capture time | Uses the original camera clock, then file creation or modification time | Same order of preference. Linux uses modification time when the camera clock is missing |
| Custom sorts | Choose, edit and apply presets | All ten built-in presets and both custom keys work. File and folder paths begin at the server’s shared root (`/`) |
| Make, reorder and save an Arrangement | Yes | Yes, even with read-only access. Slug saves the order on this Mac for the shared folder |
| Light Table, rows or columns, inspection and second display | Yes | Yes, subject to preview limits |
| Show tagged photos hidden by Contact Sheet filters | Yes | Yes, including thumbnails and inspection on the Light Table |
| Drag to group or reorder Light Table photos | Yes. Order changes save to Arrangement | Yes. Reordering changes only the tagged slots in the Arrangement. Reset Light Table Rows or Reset Light Table Columns clears the grouping |
| Remove a Light Table candidate | Untag, use the hover button or run the removal command | Same choices with write access. Remove from Light Table untags one photo and supports Undo |
| Untag Entire Folder, including hidden photos | Yes | Checks all tags, then clears up to 2,000 tagged photos in one undoable edit. Stops before writing if any tag is unreadable or the limit is exceeded |

## Metadata

| Feature | Normal folder | Remote folder |
| --- | --- | --- |
| Edit one photo in Details | Caption, headline, keywords, credit and other editorial fields | Same editorial fields, once the target’s metadata has loaded |
| Edit Caption, Save Metadata and single-photo autosave | Yes. Autosaves after 450 ms of inactivity or when leaving the editor | Yes, with the same timing |
| Preload metadata | Reads nearby photos while browsing in Fit. In Caption, prepares the next and previous edit targets | Loads up to 12 photos initially, then the active and visible photos. Prepares up to two neighbors when Details is visible. Filters and sorts can request the remaining fields. Camera facts load separately on demand |
| Save & Next or Save & Previous | Follows the selection when captioning a shortlist, skips the Compare reference and stops at either end | Same navigation. Keeps the new caption separate while the server confirms earlier edits |
| Edit a selection in Details | Mixed values, checked fields, explicit clears, Apply or Discard | Same controls. The worker accepts up to **2,000 photos per edit**, including mark changes |
| Change an edit target | Among thumbnails, edit the selection or, if empty, the focused photo. In Preview, edit the inspected photo. In Compare, edit the candidate | Same rules. A batch awaits Apply or Discard before you change targets |
| Rearrange Details fields and show extended metadata | Yes | Yes |
| Use suggested Creator Details in empty fields | Single photos and selections | Same choices once the fields load. A single photo autosaves after you accept a suggestion |
| Type a custom XMP Label on one photo | Yes, with the field displayed | Yes, with the field displayed. Batch edits exclude Label |
| Choose metadata read priority | Six orders among XMP Sidecar, Developed Image and RAW | Same six. Changing the order refreshes loaded and pending fields and updates the active sort |
| Choose where edits are saved | Seven combinations of XMP Sidecar, Developed Image and RAW in Settings | Same seven. Right-click the active Remote folder for a session-specific **Save to** choice |
| Embed an edit as it is saved | Eligible JPEG, TIFF, DNG, ARW, CR3 and NEF files | Same formats, subject to the worker’s file and size checks |
| Run Embed Saved Metadata separately | Yes, for eligible saved metadata | Yes. Choose JPEG, TIFF, DNG, ARW, CR3 or NEF. Slug checks the selection first and keeps the XMP sidecar |
| Import Metadata from Paired JPEG | Preview the differences and choose Fill Missing Fields or Overwrite from JPEG | Yes, for pairs with readable metadata. Choose an XMP sidecar, a supported RAW or both. The JPEG stays unchanged |
| Copy and Paste Metadata between photos | Yes, with field review | Yes, including between folder types. Copy from a loaded photo even in read-only mode. Review checked fields before Apply. Requires a worker that supplies the full byline |
| Batch Template, saved or imported templates, variables and GPS-based location fill | Yes, in visible selection order | Yes, up to 2,000 photos per job. The server reads the photos and saves the changes. The Mac handles location lookup. Stop and Undo are available |

## Files and delivery

| Feature | Normal folder | Remote folder |
| --- | --- | --- |
| Copy originals to another folder | **Copy Photos** uses selected thumbnails or the photo under inspection | [Copy on Server](slug-server.md#copy-on-server) uses the same targets within the shortcut. **Download Selected** always sends the Contact Sheet selection to the Mac, including from Preview |
| Choose files to copy | All, Developed Image, JPEG or RAW. Shows the count of matching photos | Same choices and counts, plus Primary file. Choose whether to include sidecars and audio |
| Choose where copies go | Current folder or another supported destination, with presets and subfolder patterns. Can open a new Contact Sheet on completion | Choose a folder within the same server shortcut or [download to your Mac](slug-server.md#download-selected-photos). Both support templates, folder patterns and keeping or flattening subfolders. Open the destination in the server sheet or open Mac copies in a new sheet |
| Ingest from a card or folder, including a second destination | Yes, with eligible destinations | **No**. A server folder cannot be an Ingest source or destination |
| Rename, duplicate or trash photos with companions | Yes. Removed photos go to macOS Trash | [Yes](slug-server.md#rename-duplicate-and-restore-photos). Rename and Duplicate keep the full group together. Server Trash stores files beside their originals in private folders and uses server space until cleaned up. Restore by batch from the folder where you issued the command |
| Rename, duplicate, move or trash folders | Yes, with filesystem and parent-folder permissions | [Yes](slug-server.md#organize-folders-on-the-server), for folders inside a writable shortcut. Move uses a destination picker. Restore a trashed folder from its parent. Removing a sidebar shortcut leaves the files in place |
| Copy Full Folder Path | Copies the Mac path | Copies the path from the share’s root. Paste it into Add Server Folder for the same server |
| Get Info for a folder or reveal photos in Finder | Get Info, Open Folder in Finder and Reveal in Finder for the originals | [Get Info](slug-server.md#finder-and-folder-info) shows details for a connected folder. **Download and Reveal in Finder…** selects the saved copies of the primary files on the Mac. The server folder itself stays in Slug |
| Drag files into or out of Slug, or copy photos to the clipboard | Copy or move using Finder conventions | [Yes](slug-server.md#drop-files-into-a-server-folder). Drag files in to copy them. Mac originals stay put. Drag photos out to Finder or another app that accepts file promises. **⌘C** saves copies where you choose and puts the files and filenames on the clipboard |
| Open in macOS Preview | Opens the chosen images in place | Yes, including with read-only access. Choose where to save local copies. Edits in Preview stay on the Mac. Both commands prefer the developed image in a pair |
| Export a selection to an editor, Capture One, SFTP, WordPress or an extension | Yes | [Yes](slug-server.md#export-selected-photos), including read-only shares. Extensions get the chosen files and approved fields. Editors and catalogs use saved Mac copies. Server originals stay in place |
| Print photos, a contact sheet or a strip | Print Layout and the macOS Print panel, including Save as PDF | Same layouts, including PDF, even in a read-only session. Keep the folder connected through printing |

**Which photos will change?** Select A and B, then inspect C. A rating or direct caption edit changes only C in both folder types. **Batch Template** still applies to A and B. Print, Open in macOS Preview, clipboard Copy and Reveal in Finder also use C alone. Return to the thumbnails to use A and B. **Export** sends A and B in both folders. **Copy Photos** and **Copy on Server** copy C. **Download Selected** copies A and B to the Mac. If A is a RAW and JPEG pair and B is a lone RAW, choosing **JPEG** with **Include sidecars and audio** off downloads only A’s JPEG.

The File menu, optional toolbar button and Find Commands call this **Download Selected…** in a remote folder. You can also search for **Copy Photos** or use its shortcut. Selecting only a Light Table photo hidden from the Contact Sheet leaves Download disabled. Right-click the active folder under **Remote** to set the default. **Include Companions** starts each download with all images, sidecars and audio. Turn it off to start with just the primary file, the RAW in a pair. You can change either choice for one download. Leave **Keep subfolders** on to save Day 1/Photo.jpg and Day 2/Photo.jpg together without a filename conflict.

**Can I reuse a destination?** Yes. **Copy on Server** saves server templates for this shortcut. Slug checks the destination and copies the files on the server without transferring originals to your Mac. Download Selected accepts Copy Photos templates and the same **{date}** and **{slug}** variables. A template that uses the current folder locally uses the parent you choose on the Mac for a download. Check **Save as download template** to reuse that parent and your download settings. **Open in new Contact Sheet** adds the local copies without moving you away from the server selection.

## Recovery

| Feature | Normal folder | Remote folder |
| --- | --- | --- |
| Regain write access | Restore permissions or move the work to writable local APFS | Choose **Retry Write Access** after the other writer leaves |
| Undo and Redo | Workspace history for reversible file operations, arrangements and metadata edits | **Limited** to the open folder. Includes verified edits, copies, folder operations, photo renames, Trash, Restore, template loads, arrangements and Light Table grouping. Undo hides copies and duplicates for Redo and keeps their disk space in use. Server Trash also has a separate Restore list across sessions. Read-only sessions can undo layout changes |
| Check a failed save | Details, Activity and Log | Details and Activity distinguish saved, partial, failed, uncertain and unattempted work |
| Reconnect after losing access | Reconnect the volume or reauthorize the folder | Reconnect to the same archive. Slug retains the selection and draft in memory and checks which photos still match |
| Leave with unsent text | Finish the edit or resolve the unsaved work before quitting | Save or discard the draft. If its target changed, copy the text before discarding it. Slug blocks Apply to the replacement photo |
| Recover a submitted edit after losing its reply | Check the affected files and any reported write problem | Slug checks the recorded job on reconnect, even after relaunch. It never resends the edit automatically. A confirmed result can restore Undo |
| Handle a copy conflict or interruption | Copy Photos stops on a conflict and preserves completed work | Both commands stop on a conflict and preserve completed files. Use **Stop** in Activity. A server copy finishes the current photo. A Mac download removes its incomplete file. Neither opens the destination after a stop |

## Where the code is shared

**Does Swift map Mac commands to Linux?** No. Swift compiles shared source for the selected host. [Foundation](https://github.com/swiftlang/swift-foundation) provides common APIs for data, dates, URLs and JSON. Slug defines each remote command in [SlugWire](../Sources/SlugWire/SlugWire.swift) and implements it in the [worker](../Sources/SlugWorker/SlugWorker.swift). A Mac command that uses Finder, AppKit or a local file URL needs an explicit remote path.

The [package](../Package.swift) shares 39 Swift files in FrameReviewMetadata and four in SlugWire between the Mac app and worker. At this review, the protocol has 31 commands. Several features can use the same command. Upload, Copy, Duplicate, Rename, Trash and Restore all advance with `continueCopy` and can recover a lost reply with `outcome`. These counts describe code organization. They don’t measure engineering effort.

For example, a normal folder uses [macOS Trash](../Sources/FrameReviewCore/FileLocationReceipt.swift). A server folder uses [private recovery storage](../Sources/SlugWorker/ServerTrash.swift) on either host. The same worker asks for an exclusive move. Its [platform code](../Sources/CSlugPlatform/SlugPlatform.c) calls `renameatx_np` with `RENAME_EXCL` on macOS and `renameat2` with `RENAME_NOREPLACE` on Linux. This prevents a restore from replacing an occupied filename.

### What Slug already reuses

| Work | Shared code | What changes remotely |
| --- | --- | --- |
| Browse and preload | [Review tab](../Sources/FrameReviewApp/Review/ReviewTab.swift), [Fit lookahead](../Sources/FrameReviewApp/Preview/PreviewLookahead.swift) and [media cache](../Sources/FrameReviewCore/MediaPipeline.swift) | The worker supplies previews. The Mac prioritizes nearby fields and checks revisions |
| Read and edit metadata | [Camera headers](../Sources/FrameReviewMetadata/CameraHeader.swift), [XMP rules](../Sources/FrameReviewMetadata/MetadataRules.swift), [template evaluation](../Sources/FrameReviewMetadata/TemplateResolution.swift) and [paired JPEG comparison](../Sources/FrameReviewMetadata/PairedJPEGMetadata.swift) | The worker reads and verifies the actual files. The Mac handles drafts and selections |
| Duplicate and rename | [Local file planning](../Sources/FrameReviewCore/FileOperationPlanning.swift) and [worker planning](../Sources/SlugWorker/ServerCopyJob.swift) both use [capture grouping, naming and ownership](../Sources/FrameReviewMetadata/CaptureGroup.swift). [Server Rename](../Sources/FrameReviewApp/Server/ServerFileActions.swift) uses the Mac’s Rename recipe | The worker checks the owning folder and every companion before publishing |
| Drop files | [Native drop handling](../Sources/FrameReviewApp/Review/ReviewNativePhotoDrop.swift), [photo grouping](../Sources/FrameReviewCore/PhotoDropPlan.swift) and [source file versions](../Sources/FrameReviewCore/FileOperationStorage.swift) are shared | A [Mac reader](../Sources/FrameReviewCore/RemoteUpload.swift) sends checked blocks. The [worker](../Sources/SlugWorker/ServerUploadJob.swift) verifies the bytes and records Undo. Inside a shortcut the existing server copy command handles the drag |
| Organize folders | The [same Rename dialog](../Sources/FrameReviewApp/Folders/FolderActionDialogs.swift), [destination browser](../Sources/FrameReviewApp/Server/ServerCopySheet.swift) and [copy naming rules](../Sources/FrameReviewMetadata/CaptureGroup.swift) serve existing commands | [Server folder jobs](../Sources/SlugWorker/ServerFolderJob.swift) verify the source and destination, follow open subfolders and preserve private receipts |
| Stop, Undo and recovery | [Review history](../Sources/FrameReviewApp/Review/ReviewUndoHistory.swift) orders actions. The [same worker job](../Sources/SlugWorker/ServerCopyJob.swift) handles Copy, Duplicate, Rename, Trash and Restore | [Worker receipts](../Sources/SlugWorker/Journal.swift) record what changed so a lost reply can be checked without repeating a write |
| Export and print | [Export staging](../Sources/FrameReviewCore/RemoteExportStage.swift) supplies local files to existing destinations. [Server printing](../Sources/FrameReviewApp/Server/ServerPrinting.swift) uses the ordinary photo layouts | Slug retrieves the required images before handing them to a Mac app or printer |

### Where earlier code now shares one rule

| Commands | Shared decision | Regression test |
| --- | --- | --- |
| [Download Selected](../Sources/FrameReviewApp/Server/ServerDownloadPicker.swift) and [Copy on Server](../Sources/FrameReviewApp/Server/ServerCopy.swift) | Both use the same five file choices and [RemoteDownload](../Sources/FrameReviewCore/SlugClient.swift) to pick the images, sidecars and audio. Each destination keeps its own permission checks. | [Compare counts, photo IDs and filenames](../Tests/FrameReviewAppTests/ServerDownloadTests.swift) for all five choices with companions on and off |
| [Local](../Sources/FrameReviewApp/Metadata/WorkspaceBatchTemplate.swift) and [remote](../Sources/FrameReviewApp/Server/ServerBatchTemplate.swift) Batch Template | Both check the first and last numbers before using the same five-digit counter. A template without a sequence ignores the counter. | [Start at zero, a negative value or the largest possible number](../Tests/FrameReviewAppTests/ServerBatchTemplateTests.swift) |
| [Local Details](../Sources/FrameReviewApp/Metadata/WorkspaceSelectionMetadata.swift), [remote Details](../Sources/FrameReviewApp/Server/ServerReview.swift) and [metadata paste](../Sources/FrameReviewApp/Metadata/EditorialMetadataDraft.swift) | A loaded field can be empty or have a value. Different values across photos appear as mixed. Each source keeps track of pending reads and unsaved edits. | [Check a missing field, a pending read and a late change with an active draft](../Tests/FrameReviewAppTests/ServerCaptionTests.swift) |

### Where more code could be shared

These are opportunities in the existing code. None would change the feature count.

| Earlier work | What could be shared | What must stay separate |
| --- | --- | --- |
| [Local export](../Sources/FrameReviewApp/Transfers/NativeExportPlugins.swift) and [remote export](../Sources/FrameReviewApp/Server/ServerApplicationExport.swift) to Capture One | Once the files are on the Mac, both paths can use one function to start a group of catalogs or open the catalog chooser | Local export can use originals. Remote export first saves [verified copies](../Tests/FrameReviewAppTests/ServerExportTests.swift) and replaces each group’s remote references with those copies |
| [Paste Metadata](../Sources/FrameReviewApp/Server/ServerReview.swift), [embedding and paired JPEG import](../Sources/FrameReviewApp/Server/ServerSavedMetadata.swift) | The server commands repeat the same 2,000-photo limit and check that each photo still matches its row and can be edited | [Paste](../Tests/FrameReviewAppTests/ServerClipboardTests.swift) needs the current byline. [JPEG import](../Tests/FrameReviewAppTests/ServerSavedMetadataTests.swift) needs the reviewed file versions and metadata settings |
| [Local folder navigation](../Sources/FrameReviewApp/Folders/WorkspaceFolderBrowser.swift), [server navigation](../Sources/FrameReviewApp/Server/ServerReview.swift) and [saved order updates](../Sources/FrameReviewApp/Review/WorkspaceArrangement.swift) | A single ReviewTab method could cancel an outstanding request for the saved order and clear its loading state | A folder change stops other reads. A [verified save](../Tests/FrameReviewAppTests/ServerArrangementTests.swift) keeps the existing order and updates the affected photo’s identity |

### Limits in the remote workflow

| Feature | Existing code | Current limit |
| --- | --- | --- |
| Standalone RAW Fit previews | [Worker preview selection](../Sources/SlugWorker/Rendering.swift) and the Mac’s original-pixel decoder | The Linux [preview reader](../Sources/CSlugPlatform/SlugPlatform.c) currently expects a JPEG thumbnail in the RAW. Files without one need another decoding path |
| Undo across folders | [Ordered history](../Sources/FrameReviewApp/Review/ReviewUndoHistory.swift) and [worker receipts](../Sources/SlugWorker/Journal.swift) | Changing folders ends the current Undo history. Keep that scope during the planned refactor |

## Evidence

This review follows the [design philosophy](design-philosophy.md#slug-server) and [server reference](design-reference.md#slug-server). It compares the [photographer’s guide](guide.md) and [server guide](slug-server.md) with the [command list](../Sources/FrameReviewApp/AppShell/ShortcutCatalog.swift), [command availability](../Sources/FrameReviewApp/AppShell/ReviewCommandActions.swift) and [server operations](../Sources/SlugWire/SlugWire.swift). The [change summary](slug-server.md#change-summary) links each improvement to its governing principle and regression tests.

The comparison includes [incoming transfers](verification.md#server-uploads--28-december-2026), [server folder operations](verification.md#server-folder-operations--28-december-2026), [server photo operations](verification.md#server-photo-operations--28-december-2026), [Copy on Server](verification.md#copy-on-server--28-december-2026), [download templates and Stop](verification.md#download-templates-and-stop--28-december-2026), [Include Subfolders](verification.md#remote-subfolders--28-december-2026), [Finder and folder info](verification.md#remote-finder-and-folder-info--28-december-2026), [remote export](verification.md#remote-export--28-december-2026), [Batch Template and interrupted jobs](verification.md#remote-batch-template--28-december-2026), [macOS Preview and the folder drawer](verification.md#remote-preview-handoff-and-folder-drawer--28-december-2026), [remote printing](verification.md#remote-printing--28-december-2026), [100% inspection](verification.md#remote-original-pixels--28-december-2026), [download choices](verification.md#remote-download-choices--28-december-2026), [embedding and paired JPEG imports](verification.md#remote-embedding-and-paired-jpeg-import--28-december-2026), [remote arrangements and review positions](verification.md#remote-arrangements-and-review-positions--28-december-2026) and [Mac regression tests and measured traffic](verification.md#remote-arrivals-preloading-and-paths--28-december-2026). The [session tests](../Tests/FrameReviewAppTests/ServerSessionTests.swift) use a local worker with disposable photographs. A [separate worker check](../tools/qualification/slug-wire-smoke.py) compared two downloads byte for byte, confirmed distinct RAW and JPEG previews, preserved the order of two creators after a paste, checked JPEG revisions on save and Undo, recovered a lost save reply and verified Undo after an interrupted sidecar and RAW edit. The RAW file stayed unchanged. This review did not exercise a live SSH connection.

| Area | Implementation and checks |
| --- | --- |
| Folder operations | [Mac menu and destination](../Sources/FrameReviewApp/Server/ServerFolderActions.swift), [shortcut handling](../Sources/FrameReviewApp/Server/ServerFolder.swift), [Mac tests](../Tests/FrameReviewAppTests/ServerFolderActionTests.swift) and [worker tests](../Tests/SlugWorkerTests/ServerFolderJobTests.swift) |
| Rename, Duplicate, Trash and Restore | [Mac actions](../Sources/FrameReviewApp/Server/ServerFileActions.swift), [restore list](../Sources/FrameReviewApp/Server/ServerTrashBrowser.swift), [Mac regression tests](../Tests/FrameReviewAppTests/ServerFileActionTests.swift) and [worker tests](../Tests/SlugWorkerTests/ServerPhotoJobTests.swift) |
| Access and navigation | [Review tab](../Sources/FrameReviewApp/Review/ReviewTab.swift), [sidebar](../Sources/FrameReviewApp/Folders/FolderSidebarView.swift), [pull-down folder drawer](../Sources/FrameReviewApp/Folders/ContactSheetFolderDrawer.swift), [scroll and accessibility tests](../Tests/FrameReviewAppTests/ReviewWindowTests.swift), [server paths](../Sources/FrameReviewApp/Server/ServerFolder.swift), [host volume checks](../Sources/CSlugPlatform/SlugPlatform.c), [folder scope tests](../Tests/FrameReviewAppTests/FolderScopeTests.swift), [remote navigation and folder-wide tag tests](../Tests/FrameReviewAppTests/ServerFolderTests.swift) and [session tests](../Tests/FrameReviewAppTests/ServerSessionTests.swift) |
| Include Subfolders | [Worker scan](../Sources/SlugWorker/DirectoryTree.swift), [listing checks](../Sources/SlugWire/RemoteFolderChanges.swift), [worker tests](../Tests/SlugWorkerTests/DirectoryTreeTests.swift) and [app tests](../Tests/FrameReviewAppTests/ServerSubfolderTests.swift) |
| Arrivals and file changes | [Worker checks](../Sources/SlugWorker/Directory.swift), [incremental replies](../Sources/SlugWire/RemoteFolderChanges.swift), [worker tests](../Tests/SlugWorkerTests/FolderChangesTests.swift) and [review tests](../Tests/FrameReviewAppTests/ServerMonitoringTests.swift) |
| Review and culling | [Preview controls](../Sources/FrameReviewApp/Preview/PreviewView.swift), [server image requests](../Sources/FrameReviewApp/Server/ServerReview.swift), [inspection transfers](../Sources/FrameReviewApp/Server/ServerSession.swift), [Preview and Compare tests](../Tests/FrameReviewAppTests/ServerInspectionTests.swift), [worker rendering](../Sources/SlugWorker/Rendering.swift), [camera facts](../Sources/FrameReviewApp/Metadata/CaptureInfo.swift), [mark routing](../Sources/FrameReviewApp/Review/ReviewPhotoSource.swift) and [cache tests](../Tests/FrameReviewCoreTests/MediaPipelineTests.swift) |
| Preloading and caption navigation | [Grid prefetch](../Sources/FrameReviewApp/Review/ReviewGrid.swift), [directional Preview requests](../Sources/FrameReviewApp/Preview/PreviewLookahead.swift), [neighbor selection](../Sources/FrameReviewApp/Metadata/CaptionNeighborReads.swift), [paired preview and cache tests](../Tests/FrameReviewAppTests/ServerPreviewTests.swift) and [remote caption tests](../Tests/FrameReviewAppTests/ServerCaptionTests.swift) |
| Camera details and Capture Time | [Header reader](../Sources/FrameReviewMetadata/CameraHeader.swift), [on-demand reads and sort batches](../Sources/FrameReviewApp/Server/ServerCameraReads.swift), [photo and sort tests](../Tests/FrameReviewAppTests/ServerCameraTests.swift) and [RAW pair tests](../Tests/SlugWorkerTests/SlugWorkerTests.swift). See [camera sample results](verification.md#remote-camera-details-and-sorting--28-december-2026) |
| Sorting and Light Table | [Sort selection](../Sources/FrameReviewApp/Review/WorkspaceCustomSort.swift), [filter changes](../Sources/FrameReviewApp/AppShell/Workspace.swift), [photo ordering](../Sources/FrameReviewApp/Review/ReviewProjection.swift), [arrangements](../Sources/FrameReviewApp/Review/WorkspaceArrangement.swift), [local sort tests](../Tests/FrameReviewAppTests/CustomSortWorkflowTests.swift), [remote sort tests](../Tests/FrameReviewAppTests/ServerSortTests.swift) and [remote arrangement and reopening tests](../Tests/FrameReviewAppTests/ServerArrangementTests.swift) |
| Batch Template | [Editor](../Sources/FrameReviewApp/Metadata/BatchTemplateSession.swift), [remote job](../Sources/FrameReviewApp/Server/ServerBatchTemplate.swift), [worker](../Sources/SlugWorker/TemplateRendering.swift), [selection and recovery tests](../Tests/FrameReviewAppTests/ServerBatchTemplateTests.swift) and [publication tests](../Tests/SlugWorkerTests/BatchTemplateTests.swift) |
| Saved metadata and paired JPEGs | [Shared import rules](../Sources/FrameReviewMetadata/PairedJPEGMetadata.swift), [shared embedding and verification](../Sources/FrameReviewMetadata/MetadataRenderer.swift), [Mac commands](../Sources/FrameReviewApp/Server/ServerSavedMetadata.swift), [review window tests](../Tests/FrameReviewAppTests/ServerSavedMetadataTests.swift) and [file checks](../Tests/SlugWorkerTests/SavedMetadataTests.swift) |
| Metadata | [Remote clipboard tests](../Tests/FrameReviewAppTests/ServerClipboardTests.swift), [Details](../Sources/FrameReviewApp/Metadata/MetadataInspector.swift), [selection editor](../Sources/FrameReviewApp/Metadata/SelectionMetadataInspector.swift), [save policies](../Sources/FrameReviewMetadata/MetadataWritePolicy.swift), [worker edit limits](../Sources/SlugWorker/SlugWorker.swift) and [worker editing tests](../Tests/SlugWorkerTests/RemoteEditingTests.swift) |
| Finder and folder info | [Copy and Reveal](../Sources/FrameReviewApp/Server/ServerFinderHandoff.swift), [file promises](../Sources/FrameReviewApp/Server/ServerPhotoDrag.swift), [Get Info](../Sources/FrameReviewApp/Server/ServerFolderInfo.swift), [worker scan](../Sources/SlugWorker/FolderSizeScan.swift), [app tests](../Tests/FrameReviewAppTests/ServerFinderTests.swift) and [worker tests](../Tests/SlugWorkerTests/FolderInfoTests.swift) |
| Export | [Selection and downloads](../Sources/FrameReviewApp/Server/ServerExport.swift), [file checks](../Sources/FrameReviewCore/RemoteExportStage.swift), [app and catalog copies](../Sources/FrameReviewApp/Server/ServerApplicationExport.swift), [shared export workflow](../Sources/FrameReviewApp/Transfers/ExportWorkflow.swift) and [remote export tests](../Tests/FrameReviewAppTests/ServerExportTests.swift) |
| Printing | [Command and layout](../Sources/FrameReviewApp/Printing/PrintLayoutModel.swift), [remote sources](../Sources/FrameReviewApp/Server/ServerPrinting.swift), [PDF renderer](../Sources/FrameReviewCore/PrintPhotoPDF.swift), [remote print tests](../Tests/FrameReviewAppTests/ServerPrintingTests.swift) and [local layout tests](../Tests/FrameReviewAppTests/PrintLayoutTests.swift) |
| Open in macOS Preview | [Local command](../Sources/FrameReviewApp/Preview/PreviewFileDrag.swift), [server image selection](../Sources/FrameReviewApp/Server/ServerImageRequest.swift), [local copies](../Sources/FrameReviewApp/Server/ServerPreviewHandoff.swift) and [handoff tests](../Tests/FrameReviewAppTests/ServerSystemPreviewTests.swift) |
| Copy on Server | [Commands and templates](../Sources/FrameReviewApp/Server/ServerCopy.swift), [destination sheet](../Sources/FrameReviewApp/Server/ServerCopySheet.swift), [worker](../Sources/SlugWorker/ServerCopyJob.swift), [file checks](../Sources/SlugWorker/DirectoryCopy.swift), [session tests](../Tests/FrameReviewAppTests/ServerCopyTests.swift) and [worker tests](../Tests/SlugWorkerTests/ServerCopyTests.swift) |
| Download destinations | [Shared Copy Photos templates](../Sources/FrameReviewApp/Transfers/TransferTemplates.swift), [download templates](../Sources/FrameReviewApp/Server/ServerDownloadTemplates.swift), [picker and progress](../Sources/FrameReviewApp/Server/ServerDownloadPicker.swift) and [destination tests](../Tests/FrameReviewAppTests/ServerDownloadTemplateTests.swift) |
| Files, delivery and recovery | [File targets](../Sources/FrameReviewApp/Review/ReviewPhotoDrag.swift), [Copy Photos](../Sources/FrameReviewApp/Transfers/CopyPhotos.swift), [server actions](../Sources/FrameReviewApp/Server/ServerControls.swift), [download choices](../Sources/FrameReviewApp/Server/ServerDownloadPicker.swift), [download client](../Sources/FrameReviewCore/SlugClient.swift), [file selection and transfer tests](../Tests/FrameReviewAppTests/ServerDownloadTests.swift), [remote target tests](../Tests/FrameReviewAppTests/ServerReviewTests.swift) and [recorded transfer checks](verification.md#slug-server-edit-recovery--27-december-2026) |
