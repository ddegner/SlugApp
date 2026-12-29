# Slug Server

## Open a server folder

1. In the Contact Sheet sidebar, click **+** beside **Remote**. You can also choose **File → Add Server Folder…** or use the arrow keys to highlight **Remote** and press Return.
2. Choose a paired server. Slug checks the live connection and lists the folders it shares. Click a subfolder or enter a path relative to the shared folder and click **Browse**. Use `/` for the shared folder itself.
3. Choose a sidebar name and click **Add Folder**. If the folder is already saved, **Open Folder** takes you there. You can also right-click a subfolder and choose **Add to Remote**.

A shortcut opens directly at the chosen folder. Its path in both windows starts there. Right-click a sidebar row or a folder in the path bar and choose **Copy Full Folder Path**. The copy starts at the share’s root. You can paste it into **Add Server Folder** for the same server. **Remove from Sidebar** forgets only the shortcut. The files, paired account and other shortcuts stay intact. **File → Open Slug Server…** opens the current or first saved location, or offers to add one if the list is empty.

## Add another server

1. Ask the administrator to [set up Slug Server](#prepare-a-host) for the folder you want to share. SSH starts the worker when you connect.
2. Click **+** beside **Remote** and choose **New Slug Server…** from the Server menu. Enter the host name, SSH account and verified public host key supplied by the administrator. The host key starts with `ssh-ed25519`.
3. Click **Create Client Key**. Slug tries the connection. If the Mac needs authorization, use **Copy Client Public Key** to give the administrator this Mac’s public key. The private key stays on this Mac.
4. Once the administrator authorizes that public key for the restricted Slug command, click **Browse**. Choose a shared folder and click **Add Folder**.

## Review and edit

Start in a test folder with copies of a few photographs, including a RAW and JPEG pair. **File → Recheck Folder** refreshes an open listing.

Click a thumbnail or use the arrows to browse. Use Space or ⌘-click to select and Return to inspect. In Details, type a caption, headline, credit, keywords or another editorial field. Slug saves a single photograph after a short pause or when you leave the editor. For a selection, check the fields you want to change and use **Apply** or **Discard**. The selection stays on the Contact Sheet while you edit the photograph in Preview.

**Do I need to wait for a save?** Keep browsing, type the next caption or give another command. For example, caption a photo, rename it and export it. Slug uses the new name and saved caption for that export. You can open another folder while this work finishes. If a batch edit or paste is still open, choose **Apply** or **Discard** first. Activity shows each queued command. Leave the connection open until the work finishes.

**Can I stop a long save?** Open Activity and choose **Stop** beside **Saving metadata**. Slug keeps the photographs already saved and reports how far it got. **Undo** reverses the verified changes together. If the connection drops, reconnect to check the result before applying any edits again.

**Can I review a RAW without a JPEG?** Yes, when the host supports the camera file. On Linux the worker tries the camera preview first. If it is missing, damaged or too small, the worker can render the RAW for Fit. The result may look different from the camera JPEG and take longer to appear. Only the preview travels to the Mac. In a pair, Slug still tries your preferred image first.

**What preloads while I browse?** Slug prepares nearby thumbnails as you scroll. In Fit it can look up to 36 photos ahead and five behind, following your direction. The server sends previews. The Mac caches them without downloading originals. Slug also requests editable fields for up to 12 photos on opening a folder. Focused and visible photos take priority as you move. With Details open, the next and previous photos on your captioning shortlist can be ready before you press an arrow. Background field requests pause for saves. Camera details load separately when you pause with them visible or use a sort that needs them.

**To open photos in Apple’s Preview app**, select thumbnails or inspect a single photo. Choose **File → Open in macOS Preview…**, pick a folder on this Mac and click **Save & Open**. Slug downloads one full image per photo and opens the set together. In a pair, Preview gets the developed image. Sidecars and audio stay on the server. You can do this with read-only access.

The copies are yours to keep. Edits in Preview stay on this Mac. If a file with the same name already exists or you click **Stop** during the download, Slug keeps the completed copies and leaves Preview closed for that set. Choose an empty folder to retry the whole set.

**To print**, select photos on the Contact Sheet or Light Table and press **⌘P**. During inspection, **Print…** uses just the displayed photo. In Compare it uses the candidate. Choose Prints, Contact Sheet or Strip in [Print Layout](photo-printing.md). The macOS Print panel also offers **Save as PDF**. Read-only access is enough.

Keep the server folder connected until printing finishes. JPEG layouts usually need only headers and previews. For RAWs or images without a usable header, the Mac retrieves the chosen image to measure it, keeps a small preview for the layout and removes the temporary original. For output the Mac retrieves the originals for the pages you choose, one image at a time. A RAW measured for layout transfers again at this step. For a pair, the paired-image preference at the time you open Print Layout decides which image to use.

**To check focus**, choose **100%** in Preview or Compare. Slug keeps the preview visible while the Mac retrieves the primary image, the RAW in a pair. A linked comparison can retrieve both originals. Each file may be up to 512 MiB. Stepping to another photo at 100% requests that photo’s original. Use **Fit** to browse with smaller previews again.

Wait for **Loading original from server…** to clear before judging sharpness. **Preview pixels only** means Slug could not show the original at full resolution. The Mac removes its temporary copy after decoding. Use **Download Selected…** if you want to keep the files.

**To browse subfolders**, pull down at the top of the Contact Sheet. Click a folder to enter it or **Up One Folder** to return to its parent. The drawer updates as subfolders appear or disappear. Press Escape to close it and keep your selection. At the shortcut’s root there’s no Up button.

Back and Forward revisit folders inside the current shortcut. **Open Parent Folder** goes up one level. Switching shortcuts or disconnecting clears Back and Forward. On this Mac, Slug remembers the sort, filters and position of up to 48 remote folders. When you return, Show Selected, focus and the pinned reference use photos that still match the saved review. Two shortcuts to the same folder share these settings.

Choose **Make Arrangement** to save your own order on this Mac, even with read-only access. Drag photos on the Contact Sheet or arrange tagged photos on the Light Table. Photos outside the Light Table keep their places. **Reset Light Table Rows** or **Reset Light Table Columns** clears grouping. Undo and Redo follow the order of your edits and layout changes in this folder. Switching folders clears this history.

**Untag Entire Folder** checks hidden photos too. It stops before changing anything if a tag cannot be read or more than 2,000 photos are tagged.

With Details open, Slug prepares nearby metadata as you browse. In Caption, use **Save & Next** or **Save & Previous** to keep typing while the server finishes the previous photo. At either end Slug saves without wrapping around. If an earlier save fails, copy the text shown with its filename in Details before discarding that draft. You can also type a custom XMP Label on one photo when the field is visible.

Use **Copy Metadata** on a photo whose fields have loaded, even in a read-only session. Choose **Paste Metadata** on one or more writable photos in either kind of folder. Review the checked fields in Details and choose **Apply**. A checked blank clears a field. Checking Creator brings over the full byline. Review marks stay with the destination. Update the worker alongside the Mac for byline, preview source, camera, crop, embedding, paired JPEG import and Batch Template support.

**To caption a group**, select the photos and choose **Metadata → Batch Template…**. Use a saved template or open a template file. Check **Apply to N Frames**. In Preview and Compare, the template still uses the selection. Slug numbers the photos in the order you see them when you click Apply. The choices under **Save changes to** determine which files change.

If you ask Slug to fill missing places from GPS, the Mac uses your Location Data settings. It checks offline packs first and can use your configured city lookup. The worker reads the files on the server. Applying the template never downloads originals.

You can keep browsing during the job. **Stop** leaves finished photos saved. **Undo** restores those changes together. If the connection drops, reconnect to see which changes finished before applying anything again.

**To copy saved XMP into an image**, finish any pending edits. Choose **Metadata → Embed Saved Metadata** and the format to update. For example, choosing JPEG on a RAW and JPEG pair embeds the saved sidecar fields in the JPEG. The sidecar and RAW remain unchanged.

**To bring metadata back from a paired JPEG**, right-click the remote folder and choose **Save changes to**. Choose **Sidecar**, **RAW** or both. Direct saves require a supported RAW format. Then choose **Metadata → Import Metadata from Paired JPEG…**. **Fill Missing Fields** keeps existing values and intentional clears. **Overwrite from JPEG** replaces fields supplied by the JPEG. Review the differences and click **Import Metadata**. Slug leaves the JPEG unchanged.

Both commands use the selection or focused photo on the Contact Sheet, the inspected photo in Preview and the candidate in Compare. They require write access and support Undo. Slug reads and updates the files on the server.

Right-click the active folder in **Remote** for **Save changes to**, **Include Companions**, **Refresh**, **Retry Write Access** when read-only, or **Disconnect**. Opening a local folder or another server keeps your connection and expanded folders in place. To release the connection while you work locally, right-click the server in **Remote** and choose **Disconnect**.

Only one session can write to a share at a time. If a Mac disappears from the network, the server releases its lock after a minute without traffic while waiting for the Mac. A save in progress finishes first. The active read-only Contact Sheet checks again every three seconds and enables tagging when it gets the lock. No edits are repeated. A connected Mac keeps its lock even when you pause to review photos. If you want to hand off to another Mac immediately, choose **Disconnect** on the first one.

Use the disclosure triangle to browse subfolders in either window. Expanding a connected folder leaves your Contact Sheet in place. Slug remembers which branches you expanded and shows them when you connect again.

The [folder feature matrix](folder-feature-matrix.md) compares the two ways of working. The Light Table includes tagged photos even when sheet filters hide them. New photos appear without moving you away from your caption. Click the arrival count or use **Jump to Newest Photo** to see the latest one.

Slug checks the open folder about every three seconds. With **Include Subfolders** on, it checks those folders in rotation too. It prioritizes the focused photo and checks other files in batches, so an in-place change elsewhere in a large shoot can take longer to appear. Checks pause during saves and downloads. Use **Refresh** or **Recheck Folder** for an immediate full scan. If an edit target changes, copy the draft before discarding it.

**Photo Info** shows the camera, lens, exposure, dimensions and recorded time when the file supplies them. The worker reads the camera header after you pause on a photo with those fields visible. File size comes from the listing. Slug keeps the two most recent camera readouts when you step back.

**Capture Time** uses the camera’s original clock, including its time zone and fractional seconds when recorded. If that clock is missing, Slug uses the file’s creation time when available or its modification time. All ten built-in sort presets are available. In a RAW and JPEG pair, built-in camera presets use the JPEG. Photo Info, Capture Time and custom expressions use the RAW. Custom sorts use paths within the share. For `/Day Two/Frame.jpg`, `{folder}` means `Day Two`, `{folderpath}` means `/Day Two` and `{path}` includes `Frame.jpg`. The root folder is `/`.

A live connection is required. A submitted edit may already be saved if its reply is lost. You may return to local work or quit once Slug has recorded it. On reconnect Slug checks the job on the original server before it offers Undo. An edit that the server confirms keeps the photo in your arrangement and in Show Selected. A draft you have not submitted still needs to be saved or discarded. If a target changed, copy the draft in Details, discard it and check the photograph before starting a new edit.

See [keeping Slug and Slug Server in step](slug-server-maintenance.md) for the shared-code plan, update strategy and a comparison of metadata libraries.

## Include subfolders

Choose **File → Include Subfolders** to review a shoot spread across several folders on one Contact Sheet. It works with read-only access. This Mac remembers the choice for each server folder. Opening a triangle in the sidebar still just shows the folders beneath it.

Slug keeps your selection and focus on photos that stay in view. Photos brought into view by the switch don’t count as arrivals. Nearby thumbnails, Fit previews and editable fields load as you browse. Files with the same name in different folders stay separate. A rating, caption or Undo goes back to the folder that owns the photo. If you hide subfolders, include them again to undo an edit there.

To interrupt a long scan, click **Stop** beside **Reading subfolders** in Activity. Slug returns to the open folder. If a subfolder can’t be read, Slug explains the problem and shows just the open folder. During recovery of a pending edit, Slug keeps the original folder choice until it can verify the save.

## Finder and folder info

**Get Info** works on a connected server folder. Control-click the folder in the sidebar or path to see its location, session access and modification date. Slug also shows the creation date when available. Size, file count and subfolder count cover the visible folder tree, including non-photo files. The server skips hidden items, links and other volumes. Close the sheet to stop counting. Your place on the Contact Sheet stays the same. Finder can show downloaded photos. To browse the server folder itself, use Slug.

You can take copies even with read-only access. Select thumbnails, or inspect one photo to work with just that photo. Leave the folder connected until the copies finish.

- Press **⌘C**, choose a folder on your Mac and click **Save & Copy**. Paste in Finder to copy the files and their companions. Paste in a text field for one filename per photo. If you copy something else during the download, the files stay in the folder you chose and your newer clipboard wins.
- Choose **File → Download and Reveal in Finder…**, choose a folder and click **Save & Reveal**. Finder selects the primary files next to their companions. For a RAW and JPEG pair it selects the RAW.
- Drag to Finder or another app that accepts file promises. Slug starts the download when the receiving app requests files. Cancelling before then transfers no originals.

Choose a destination with room for the original filenames. Slug keeps existing files in place. Changes to downloaded copies stay on the Mac. To take just JPEGs or leave out sidecars, use [Download Selected](#download-selected-photos).

## Drop files into a server folder

With write access, drag files from Finder onto the remote Contact Sheet or a folder in the active **Remote** shortcut. Slug copies them to that folder. The originals stay on the Mac. Holding **Command** to request a move disables the drop. Dropping a Finder folder on the Contact Sheet opens the folder.

- **From Finder**, drag exactly the files you want. For example, drag only the JPEG to leave its RAW and XMP on the Mac. Include a sidecar by dragging it too. Documents, movies and lone sidecars can be copied even when the Contact Sheet has no thumbnail for them.
- **From Slug**, drag a photo to include its paired image and companions. Inside the same server shortcut, the worker copies the files directly. Dropping photos back into their own folder duplicates them.
- **Before copying**, Slug checks all names. If an existing file would be replaced or a sidecar would change owners, the upload stops. Choose a different name or destination and try again. Use visible filenames and regular files. Each upload accepts up to 2,000 photos or individual files.

Watch **Upload Files** in Activity. The worker checks each block and waits for the whole photo before making it visible. Choose **Stop** to leave completed groups in place and discard the unfinished upload. Use **Edit → Undo** to remove the verified copies, or **Redo** to put them back. After a disconnect, reopen the same server folder so Slug can check the receipt. Check any unconfirmed files before trying again.

## Export selected photos

Select the photos and press **E**. Choose a [saved destination](export-extensions.md) and check the matching count. If you select A and B and inspect C in Preview, Export still sends A and B. You can export from a read-only share.

- For an extension such as Local Folder or SFTP, Slug prepares the requested files on the Mac. A JPEG-only delivery can skip the paired RAW. A caption, date or location used for naming or sharing may require other files. The extension receives only the file types and fields you approved.
- For an editor, WordPress or Capture One, choose where to keep the copies on the Mac. Capture One looks for catalogs in that folder. A **Move and Open** preset becomes **Save and Open** and copies the whole photo group into its configured folders. Server originals stay in place. Edits to these copies stay on the Mac.
- An **Open Website** destination opens its saved address without downloading photographs.

Keep the connection open during the download. Slug waits for earlier saves and checks for changes to the selected files and their companions. **Stop** cancels preparation. Choose a different folder if names conflict with existing files. Copies already saved for an app remain available if the app fails to open.

## Organize folders on the server

On a writable connection, Control-click a folder in **Remote** or a component in the path bar. The command applies to the clicked folder. In Find Commands, the same commands act on the open folder. You can also assign shortcuts in Settings. A shortcut protects its top folder. To change that folder, open an authorized shortcut to its parent. **Remove from Sidebar** only forgets a shortcut.

- **Rename…** changes the folder name in place. The open Contact Sheet follows an enclosing folder if you rename it. Saved shortcuts keep their custom names.
- **Duplicate** creates a sibling such as `Day 1 copy` or `Day 1 copy 2`. It includes ordinary files, hidden files and empty subfolders. The worker skips its own private recovery folders and parked copies. It verifies the complete copy before it appears. Choose **Stop** in Activity to cancel before publication.
- **Move Folder…** opens the destination picker. Select a different parent inside this shortcut and check the resulting path. Slug keeps the folder name. It prevents moving a folder inside itself and leaves other folders with the same name intact.
- **Move Folder to Server Trash** keeps the folder and its contents in private storage beside the original location. If you were inside the folder, Slug opens its parent. The folder continues to use space on the server. Shortcuts into that folder stay unavailable until the original batch is restored.

Use **Edit → Undo** or **Redo** before leaving the sheet. To recover a trashed folder later, open its parent, choose **File → Server Trash…** and select **Restore** for the folder. A read-only session can inspect the list. If someone has put a new folder at the old path, Slug leaves it intact. Undo also refuses to hide a duplicate whose contents have changed.

Folder changes require write access. Check Activity for an explanation if Slug finds an unfamiliar link, a mounted volume, a special file, Capture One settings or a catalog. Work stays on the server. Changing a folder does not download the photographs.

## Rename, duplicate and restore photos

Use a writable connection. In the Contact Sheet, select the photos to change. In Preview or Compare, inspect one photo to work on just that photo. These commands keep the complete photo together, including both images of a RAW and JPEG pair, XMP, adjustment and audio files. The Download Selected file choices have no effect here. Each command accepts up to 2,000 photos.

- **Rename** uses the same name and sequence controls as a normal folder. You can also edit one filename in place. Slug keeps the extensions, including compound endings such as `.jpg.xmp`.
- **Duplicate Photos** puts the copy beside the original. For example, if `Lake copy.xmp` already exists, Slug can choose `Lake copy 2` for the whole photo. Use [Copy on Server](#copy-on-server) to choose a different folder or specific files.
- **Move to Server Trash** removes the selected photos from view immediately. Keep reviewing while the worker finishes. Use **Stop** in Activity to leave the rest in place. If a photo cannot move, check Activity and the refreshed folder.

Use **Edit → Undo** for the last change. **Redo** applies the change again. After leaving the folder or reconnecting, reopen the folder where you ran the command and choose **File → Server Trash…**. Check the time, count and example filenames, then choose **Restore** for the batch. A move made with Include Subfolders keeps the original subfolder for each photo. If you stop a restore, reopen Server Trash to restore the remaining photos. A read-only connection can view the list.

**Where are the files?** Each source folder gets a private hidden directory named `.slug-trash-<job ID>` for that batch. Files keep their names and take up space on the server. Finder’s Trash on your Mac stays empty of these files. Slug has no automatic purge. Keep the worker’s receipts with the archive to preserve the Restore list. Empty directories can remain after a restore.

The worker checks the whole selection before making changes. It refuses ambiguous companions, changed sources and name conflicts. It also refuses Rename and Move to Server Trash in folders containing Capture One settings or a catalog. Restore never overwrites an existing file. If Slug cannot confirm the outcome, check the original and private folders on the server before retrying.

## Copy on Server

Choose **File → Copy on Server…** to copy up to 2,000 photos within the connected shortcut. In the Contact Sheet, select the thumbnails to copy. In Preview or Compare, the command copies the photo you’re inspecting. **Download Selected…** still copies the selected thumbnails to your Mac.

1. Choose the parent folder. Click a subfolder to enter it, or use the arrow to go up. Slug starts in the folder you’re reviewing.
2. Keep **Edit**, enter a folder name, or use **Templates** to reuse a Copy Photos pattern such as **{date}_{slug}**. Clear the name to copy directly into another folder. Check the destination shown above the buttons.
3. Choose which files to copy. **All** keeps paired images together. **Primary file** picks the RAW in a pair. **Include Sidecar files and audio** and **Keep subfolders** work as they do for downloads.
4. Choose **Copy**. The server checks the photos and destination names, copies and verifies the files, and leaves the originals in place. The files stay on the server throughout.

Check **Save as server template** to remember this parent, folder pattern, file choices and completion setting for this shortcut. A Mac template contributes its pattern and options. The destination always stays inside the server shortcut. To remove a saved destination, choose **Templates → Delete Template**.

**Stop** in Activity takes effect between photos. The files already copied stay in place. A conflict stops the job without overwriting the existing file. Slug may leave empty destination folders. If the connection drops, reconnect to check the receipt before starting another copy.

Stay in the source folder to use **Undo** and **Redo**. Undo hides the verified copies in their destination folders so Redo can restore them. They still occupy disk space. Slug refuses to undo a copy someone has changed. Choosing **Open destination in Contact Sheet** leaves the source folder and clears its Undo history. The destination opens only after a successful copy.

This command requires write access. You can still use **Download Selected…** with a read-only connection. The default **⌘Y** shortcut stays with Download Selected. You can assign a separate shortcut to Copy on Server in Settings.

## Download selected photos

Choose **File → Download Selected…** to copy the Contact Sheet selection to your Mac, even while inspecting another photo or working read-only. Choose a destination and check **Files to download**. The number beside each option counts matching photographs. Choices with no matches are disabled.

Leave **Subfolder** blank to save directly in the folder you select. For a named folder, enter a name or use the braces button to insert **Date** or **Slug**. For example, **{date}_{slug}_Picks** gives **20261228_Tour_Picks** on 28 December 2026 when the server folder is **20261103_Tour**. Slug shows the result as you type. You can change the slug before downloading.

Choose **Templates** for the same built-in patterns and saved Copy Photos templates you use locally. A template that normally uses the current folder keeps the parent you select on the Mac. A template for a specific Mac folder takes you there if it’s available. If you can’t reconnect the saved parent, choose **Templates → Use Selected Folder** to use another one.

- **All** includes both images in a pair.
- **Primary file** takes the RAW in a pair and the single image in an unpaired photo.
- **Developed** includes JPEGs, HIFs, TIFFs and other rendered files.
- **Developed (JPEG only)** takes JPEGs and **RAW** takes camera raw files.

Leave **Include Sidecar files and audio** on to bring along XMP and audio for matching photos. RAW adjustments travel with **RAW**, **Primary file** or **All**. For just the JPEGs, choose **Developed (JPEG only)** and turn the checkbox off.

If the selection includes photos from other levels, **Keep subfolders** starts checked. For example, a photo in Day 2/Evening goes into Day 2/Evening under the destination. Clear the checkbox to put all the files together. Slug checks for duplicate names and companion conflicts before starting a download from subfolders.

By default, **Include Companions** in the sidebar starts the picker at **All** with the checkbox on. Turn that sidebar setting off to start at **Primary file** with the checkbox off. Your changes leave that sidebar setting alone.

Check **Save as download template** to remember the Mac parent, folder pattern, file choices and completion settings after a successful download. Saving the same parent and pattern updates the download template. The Copy Photos templates stay unchanged. Choose **Templates → Delete Download Template** to remove a saved download choice.

**Open in new Contact Sheet** opens the finished copies in a local sheet while keeping your server selection in place. When the copies include subfolders, the local sheet includes them too. To interrupt a transfer, choose **Stop** beside **Downloading photos** in Activity. A conflict or interruption leaves completed files in place, removes the incomplete file and skips opening the sheet.

## How it works

The Mac launches the worker over an authenticated SSH connection. One worker can edit at a time. A second connection can read. The worker lists the open folder by default. With **Include Subfolders** on, it sends the combined listing in pages of up to 512 photos. Only the finished listing becomes the Contact Sheet. The worker renders requested images in either view. Get Info counts files in subfolders in short batches. It never needs a permanent preview library. The Mac shares its normal memory and disk limits with remote previews. Clearing this cache removes no originals, edits or save receipts.

The server uses the same capture grouping and image metadata renderer as Slug. The **Save changes to** menu offers seven combinations of RAW, Developed and Sidecar. Choose **Use Metadata Settings** to follow the Mac’s preferences again. The worker sends Fit previews up to 2,048 pixels. For pairs, the worker follows the paired-image preference for Fit and falls back to the other file if needed. **Zoom to Eye** detects an eye in the server preview and requests original pixels when it zooms. A small embedded preview can limit detection. Thumbnails, Fit lookahead and eye detection use previews only. Some cameras or file layouts cannot be written safely. A refusal appears in Activity. An image replacement on Linux may change its filesystem creation time. Capture metadata and image modification times are preserved.

Camera reads use the [shared header reader](../Sources/FrameReviewMetadata/CameraHeader.swift) for JPEG, TIFF and TIFF-based RAW files, Canon CR3, Fujifilm RAF and HEIF images. The worker checks the listed revision and reads specific byte ranges. A missing field stays blank. For camera-dependent sorts it accepts up to 12 photos per request, allowing visible photos and saves to use the connection between batches.

## Change summary

| Governing principle | Expected behavior | Regression test |
| --- | --- | --- |
| Protect the archive | Undo and Redo check the folder, each photo and every companion before changing a batch. A verified restoration remains valid after reconnect. | [Worker identity](../Tests/SlugWorkerTests/HistoryParityTests.swift), [replaced subfolder](../Tests/SlugWorkerTests/DirectoryTreeTests.swift) and [Mac history](../Tests/FrameReviewAppTests/ServerHistoryIdentityTests.swift) |
| Keep shared rules together | A Red JPEG or a deliberate clear wins over a numeric Color Class. Owners, destinations and read priority agree across all seven save policies. | [Reader comparisons](../Tests/FrameReviewAppTests/ServerHistoryIdentityTests.swift) and [four cameras](../Tests/SlugWorkerTests/SlugWorkerTests.swift) |
| Account for every edit | Retain changed bytes within each host’s budget. Recover verified files from an interrupted log and identify any pending file. | [Torn records](../Tests/SlugWorkerTests/HistoryParityTests.swift), [worker interruption](../tools/qualification/slug-wire-smoke.py) and [batch growth](../tools/qualification/slug-server-metrics.py) |
| Define each command once | Searching for Move to Server Trash and Move Folder to Server Trash puts the correct action first. Local shortcuts stay the same. | [Command search](../Tests/FrameReviewAppTests/CommandSearchTests.swift) |
| Protect the archive | Accept different patches and refuse a mismatched release before listing. Preserve files and receipts through rollback. | [Connection tests](../Tests/FrameReviewCoreTests/ServerChannelTests.swift) and [disposable installation](../tools/qualification/slug-install-check.py) |
| [Protect the next keystroke](design-philosophy.md#slug-server) | Send previews and metadata together over one connection. Show visible marks before finishing a large selection and keep saves in order. | [Delayed and lost replies](../Tests/FrameReviewCoreTests/ServerChannelTests.swift), [1,063 photos](../Tests/FrameReviewAppTests/ServerSessionTests.swift) and [mixed worker results](../Tests/SlugWorkerTests/SlugWorkerTests.swift) |
| [Protect the photographs](design-philosophy.md#1-protect-the-photographs-and-the-archive) | Read Sony tags after an editor moves the metadata directory. Keep RAW embedding restrictions. Report unreadable files together in Issues and Log. | [Relocated Sony metadata and rejected writes](../Tests/SlugWorkerTests/SlugWorkerTests.swift) and [error grouping and acknowledgment](../Tests/FrameReviewAppTests/ServerBatchTemplateTests.swift) |
| [Protect the photographs and the archive](design-philosophy.md#1-protect-the-photographs-and-the-archive) | Release a stalled writer between commands. Restore tagging on one active sheet without interrupting a save or losing the selection. | [Stalled pipes](../Tests/SlugWorkerTests/WorkerTransportTests.swift), [competing processes](../tools/slug-server/check-writer.py) and [tagging after handoff](../Tests/FrameReviewAppTests/ServerMonitoringTests.swift) |
| [Protect the photographs](design-philosophy.md#1-protect-the-photographs-and-the-archive) | Match the chosen photo members and reject a flattened destination that would merge independent photos. | [Compare Download Selected and Export with and without a dedicated JPEG sidecar](../Tests/FrameReviewAppTests/ServerExportTests.swift) |
| [Protect the next keystroke](design-philosophy.md#slug-server) | Keep the active tab, selection and prepared images during updates. Discard replies from an earlier session. | [Monitoring and preload checks](../Tests/FrameReviewAppTests/ServerMonitoringTests.swift) and [Get Info cancellation](../Tests/FrameReviewAppTests/ServerFinderTests.swift) |
| [Account for every edit](design-philosophy.md#slug-server) | After a folder operation loses its reply, use one receipt to recover the location and one Undo. | [Reopen after moving the current folder to Trash](../Tests/FrameReviewAppTests/ServerFolderActionTests.swift) |
| [Generate previews beside the photographs](design-philosophy.md#slug-server) | Use the camera rendering where possible and develop a supported RAW on Linux when needed. Leave 100% inspection on the Mac. | [Linux decoder and paired-image cases](../Tests/SlugWorkerTests/LinuxPreviewTests.swift) and [Mac inspection](../Tests/FrameReviewAppTests/ServerInspectionTests.swift) |
| [Do what was commanded](design-philosophy.md#2-do-what-was-commanded) | A Finder drop copies only the explicit files. A Slug drag includes companions. Keep Mac originals, folder choice and prepared previews intact. | [Native drop, file scope and preload checks](../Tests/FrameReviewAppTests/ServerUploadTests.swift) |
| [Protect the photographs and the archive](design-philosophy.md#1-protect-the-photographs-and-the-archive) | Verify each block and check all names before publication. A refused transfer keeps existing files intact. | [Worker checks for corrupt, incomplete and conflicting uploads](../Tests/SlugWorkerTests/ServerUploadTests.swift) |
| [Account for every edit](design-philosophy.md#slug-server) | Preserve verified uploads through Stop and a lost reply. Recover the receipt once and reverse the recorded files. | [Stop and relaunch](../Tests/FrameReviewAppTests/ServerUploadTests.swift) and [wire checks](../tools/qualification/slug-wire-smoke.py) |
| [Define each command once](design-philosophy.md#define-each-command-once) | Match the image and companion choices in Download Selected and Copy on Server. | [All five choices with and without companions](../Tests/FrameReviewAppTests/ServerDownloadTests.swift) |
| [Do what was commanded](design-philosophy.md#2-do-what-was-commanded) | Check the range for every numbered Batch Template before writing. Ignore the starting number for an unnumbered template. | [Sequence limits and formatting](../Tests/FrameReviewAppTests/ServerBatchTemplateTests.swift) |
| [Protect the next keystroke](design-philosophy.md#slug-server) | Show empty, identical and mixed fields consistently. Keep a late reply from covering an active draft. | [Selection and draft checks](../Tests/FrameReviewAppTests/ServerCaptionTests.swift) |
| [Do what was commanded](design-philosophy.md#2-do-what-was-commanded) | A folder menu changes the clicked folder. A keyboard command changes the open one. A shortcut’s root stays protected. | [Targeting, Move and write access](../Tests/FrameReviewAppTests/ServerFolderActionTests.swift) |
| [Protect the photographs and the archive](design-philosophy.md#1-protect-the-photographs-and-the-archive) | Keep hidden files, non-photo files and empty directories in the duplicate. Verify every staged copy and refuse replaced folders, links, cycles and occupied names. | [Folder inventory, Stop and conflicts](../Tests/SlugWorkerTests/ServerFolderJobTests.swift) |
| [Make changes reversible wherever possible](design-philosophy.md#3-make-changes-reversible-wherever-possible) | Restore a trashed folder after a restart. Preserve shortcut labels and keep them bound to the original folder. | [Shortcut and history tests](../Tests/FrameReviewAppTests/ServerFolderActionTests.swift) and [worker restarts](../tools/qualification/slug-wire-smoke.py) |
| [Every action has a visible target](design-philosophy.md#a-philosophy-of-interaction) | Duplicate the inspected photo or selected thumbnails beside their originals with one free stem for all companions. | [Target and Stop checks](../Tests/FrameReviewAppTests/ServerFileActionTests.swift) and [duplicate naming](../Tests/SlugWorkerTests/ServerPhotoJobTests.swift) |
| [Define each command once](design-philosophy.md#define-each-command-once) | Use the standard Rename recipe and preserve focus, filenames, marks and Undo through a verified rename. | [Rename and mixed history](../Tests/FrameReviewAppTests/ServerFileActionTests.swift) and [lost reply](../tools/qualification/slug-wire-smoke.py) |
| [Protect the photographs and the archive](design-philosophy.md#1-protect-the-photographs-and-the-archive) | Move complete photos to private server storage and restore them after reconnecting. Refuse replacements and preserve unrelated files. | [Restore and conflict checks](../Tests/SlugWorkerTests/ServerPhotoJobTests.swift) and [queue and reconnect checks](../Tests/FrameReviewAppTests/ServerFileActionTests.swift) |
| [Every action has a visible target](design-philosophy.md#a-philosophy-of-interaction) | Copy the inspected photo or the selected thumbnails within the shortcut. Keep Download Selected tied to the grid. | [Selection, presets and nested results](../Tests/FrameReviewAppTests/ServerCopyTests.swift) |
| [Protect the photographs and the archive](design-philosophy.md#1-protect-the-photographs-and-the-archive) | Verify server copies, stop between photos and undo only files that still match the worker receipt. | [Worker preflight and reversal](../Tests/SlugWorkerTests/ServerCopyTests.swift) and [restart checks](../tools/qualification/slug-wire-smoke.py) |
| [Define each command once](design-philosophy.md#define-each-command-once) | Use Copy Photos folder variables and templates for Download Selected. Keep the Mac parent and file choices explicit. Open a new sheet only after all requested copies finish. | [Template, naming and completion tests](../Tests/FrameReviewAppTests/ServerDownloadTemplateTests.swift) |
| [Protect the photographs and the archive](design-philosophy.md#1-protect-the-photographs-and-the-archive) | Stop between files or during a transfer. Preserve finished copies and refuse a replaced destination. | [Stop, conflicts and folder replacement](../Tests/FrameReviewAppTests/ServerDownloadTemplateTests.swift) and [file selection and cleanup](../Tests/FrameReviewAppTests/ServerDownloadTests.swift) |
| [Protect attention and place](design-philosophy.md#4-protect-attention-and-place) | Include subfolders on one sheet, keep the focused photo and preload nearby rows. Stop a scan to return to the open folder. Count only subsequent arrivals. | [Scope, preloading, Stop and read-only access](../Tests/FrameReviewAppTests/ServerSubfolderTests.swift) |
| [Protect the photographs and the archive](design-philosophy.md#1-protect-the-photographs-and-the-archive) | Keep same-named photos separate through review, saving, recovery, Undo and download. Reject changed directories and conflicting destination names. | [Worker ownership, moves and paging](../Tests/SlugWorkerTests/DirectoryTreeTests.swift), [recovery and downloads](../Tests/FrameReviewAppTests/ServerSubfolderTests.swift) and [export paths](../Tests/FrameReviewAppTests/ServerExportTests.swift) |
| [Do what was commanded](design-philosophy.md#2-do-what-was-commanded) | Copy or reveal the selected or inspected photos with their companions after preceding saves. Fetch dragged files only when requested. Preserve a newer clipboard and existing files. | [Clipboard, reveal, drag, conflicts and Stop](../Tests/FrameReviewAppTests/ServerFinderTests.swift) |
| [Protect attention and place](design-philosophy.md#4-protect-attention-and-place) | Get Info counts the chosen folder without changing the open folder, focus or selection. Closing the sheet stops the scan. | [Folder choice and dismissal](../Tests/FrameReviewAppTests/ServerFinderTests.swift) and [counting, boundaries and cancellation](../Tests/SlugWorkerTests/FolderInfoTests.swift) |
| [Do what was commanded](design-philosophy.md#2-do-what-was-commanded) | Export the approved selection after verified edits. Give extensions only approved files and fields. Keep editor and catalog copies on the Mac and server originals in place. | [Selection, disclosure, saved copies and Stop](../Tests/FrameReviewAppTests/ServerExportTests.swift) and [worker revision checks](../Tests/SlugWorkerTests/RemoteEditingTests.swift) |
| [Do what was commanded](design-philosophy.md#2-do-what-was-commanded) | Apply one template to the visible selection in its accepted order. Check every photo first, respect location settings and keep verified changes undoable after Stop or a lost reply. | [Selection, location and recovery](../Tests/FrameReviewAppTests/ServerBatchTemplateTests.swift) and [worker checks](../Tests/SlugWorkerTests/BatchTemplateTests.swift) |
| [Protect attention and place](design-philosophy.md#4-protect-attention-and-place) | Use the same pull-down folder drawer on both Contact Sheets. Stay inside the shortcut and preserve the review on return. | [Window tests](../Tests/FrameReviewAppTests/ReviewWindowTests.swift) cover scrolling and accessibility. [Navigation tests](../Tests/FrameReviewAppTests/ServerFolderTests.swift) check live folder changes, stale buttons, pending work and the return visit. |
| [Protect the photographs and the archive](design-philosophy.md#1-protect-the-photographs-and-the-archive) | Open one verified local copy per selected or inspected photo in macOS Preview. Preserve completed work after Stop, a conflict or an application error. | [Preview handoff tests](../Tests/FrameReviewAppTests/ServerSystemPreviewTests.swift) cover the four views, read-only access, earlier edits, replaced sources and copies, companion choice and partial downloads. |
| [Do what was commanded](design-philosophy.md#2-do-what-was-commanded) | Print the selected thumbnails or the inspected candidate with the approved labels, order and image choice. Wait for earlier edits and leave the server files alone. | [Remote print tests](../Tests/FrameReviewAppTests/ServerPrintingTests.swift) check read-only access, all four review views, RAW and JPEG sources, verified edits, a changed file, cancellation and the saved PDF. |
| [Serve visible photos first](design-philosophy.md#slug-server) | Keep Fit and its neighbors lightweight. At 100%, show the primary image at native resolution when possible and identify any fallback. | [Inspection tests](../Tests/FrameReviewAppTests/ServerInspectionTests.swift) check Preview and Compare, orientation, linked zoom, shared transfers, ratings saved during a transfer, Fit restoration, cancellation, cache lifetime and RAW pixels after cleanup. |
| [Protect the photographs and the archive](design-philosophy.md#1-protect-the-photographs-and-the-archive) | Respect the choice of image and companions. Keep the original names and leave existing files alone. | [Download tests](../Tests/FrameReviewAppTests/ServerDownloadTests.swift) check a mixed selection, photo counts, original bytes, a conflict, cancellation and cleanup after an interrupted transfer. |
| [Do what was commanded](design-philosophy.md#2-do-what-was-commanded) | Embed a saved sidecar into only the requested format. Detect an unsupported image before changing the first photo. | [Worker tests](../Tests/SlugWorkerTests/SavedMetadataTests.swift) compare image and sidecar bytes on all six formats, exercise a protected file and restore the originals with Undo. |
| [Every action has a visible target](design-philosophy.md#a-philosophy-of-interaction) | Show what each paired JPEG would change. Keep the JPEG untouched and reject a changed selection or companion. | [Review tests](../Tests/FrameReviewAppTests/ServerSavedMetadataTests.swift) exercise both windows and a 33-pair review. The [worker check](../tools/qualification/slug-wire-smoke.py) verifies a byline, approval and Undo over the wire. |
| [Protect attention and place](design-philosophy.md#4-protect-attention-and-place) | Keep the next keyboard highlight when the shared sidebar finishes updating after Return. | [Folder navigation tests](../Tests/FrameReviewAppTests/FolderSidebarNavigationTests.swift) press Left immediately after opening a child and check the parent highlight after the scan in both windows. |
| [Protect attention and place](design-philosophy.md#4-protect-attention-and-place) | Reopen a server folder on this Mac with the same filters, order and position. Drop a replaced photo from Show Selected and Compare. | [Reopening tests](../Tests/FrameReviewAppTests/ServerArrangementTests.swift) verify identity across launches and distinguish accounts, archives and paths. [Session tests](../Tests/FrameReviewAppTests/ServerSessionTests.swift) check two shortcuts to one folder and a missing save receipt. |
| [Make changes reversible](design-philosophy.md#3-make-changes-reversible-wherever-possible) | Reorder the sheet or Light Table even in a read-only session. Undo the last change first, including a move made while an edit is saving. | [Arrangement tests](../Tests/FrameReviewAppTests/ServerArrangementTests.swift) cover grouping, arrivals, delayed writes and lost replies. The [worker check](../tools/qualification/slug-wire-smoke.py) verifies JPEG revisions on save and Undo. |
| [Do what was commanded](design-philosophy.md#2-do-what-was-commanded) | Copy the requested folder’s path from the shared root. Keep the original path when the shortcut has a different name. | [Session tests](../Tests/FrameReviewAppTests/ServerSessionTests.swift) verify the path round trip on a named shortcut and at the root. |
| [Protect the next keystroke](design-philosophy.md#slug-server) | Add arrivals quietly, keep the same edit target and preserve prepared reads. Block a pending save if the files changed. | [Monitoring tests](../Tests/FrameReviewAppTests/ServerMonitoringTests.swift) |
| [Serve visible photos first](design-philosophy.md#slug-server) | Check the focused group and a bounded part of the open folder. Send only changes. | [Directory tests](../Tests/SlugWorkerTests/FolderChangesTests.swift) and [wire test](../tools/qualification/slug-wire-smoke.py) |
| [Protect attention and place](design-philosophy.md#4-protect-attention-and-place) | Jump to Newest Photo after Refresh keeps the selection. The menu and footer share the same 100% command. | [Arrival test](../Tests/FrameReviewAppTests/ServerSessionTests.swift) checks focus, selection and arrival count. [Zoom test](../Tests/FrameReviewAppTests/ServerReviewTests.swift) checks which window receives the command. |
| [Make changes reversible](design-philosophy.md#3-make-changes-reversible-wherever-possible) | Tagged photos load on the Light Table through a sheet filter. Remove from Light Table untags one candidate. Undo restores it. | [Session tests](../Tests/FrameReviewAppTests/ServerSessionTests.swift) load both preview sizes, check read-only access and verify the tags of both selected photos on the worker. |
| [Protect attention and place](design-philosophy.md#4-protect-attention-and-place) | Revisit remote folders within the shortcut, preserving the review position across successful visits. | [Folder tests](../Tests/FrameReviewAppTests/ServerFolderTests.swift) cover siblings, the parent, a failed visit, delayed tags and Show Selected. |
| [Do what was commanded](design-philosophy.md#2-do-what-was-commanded) | Check hidden tags before clearing the tagged set as a single reversible edit. | [Folder tests](../Tests/FrameReviewAppTests/ServerFolderTests.swift) verify untagged files stay untouched, an unreadable tag stops the command and Undo restores the marks. |
| [Every action has a visible target](design-philosophy.md#a-philosophy-of-interaction) | Copy editorial fields with coauthors intact and apply only reviewed changes to the chosen photos. | [Clipboard tests](../Tests/FrameReviewAppTests/ServerClipboardTests.swift) cover a rating in flight, read-only copying, changed targets, batch review, sidecars, embedded JPEGs and Undo. |
| [Protect attention and place](design-philosophy.md#4-protect-attention-and-place) | Let Zoom to Eye use a matching prepared result for the focused remote photo. Ignore stale results. | [Eye preparation tests](../Tests/FrameReviewAppTests/ServerPreviewTests.swift) refresh the listing during analysis. [Command tests](../Tests/FrameReviewAppTests/ServerReviewTests.swift) check window routing. |
| [Protect the next keystroke](design-philosophy.md#slug-server) | Reuse prepared previews from the requested member of a pair while loading visible marks. | [Preview tests](../Tests/FrameReviewAppTests/ServerPreviewTests.swift) check two concurrent sources, cache reuse, eviction and disconnect. |
| [Protect the next keystroke](design-philosophy.md#slug-server) | Preload the next and previous edit targets after visible work. Only a requested read can change marks or enable editing. | [Remote caption tests](../Tests/FrameReviewAppTests/ServerCaptionTests.swift) change a shortlist, claim a read in flight and switch read priority. |
| [Every action has a visible target](design-philosophy.md#a-philosophy-of-interaction) | Save and advance without losing the next keystroke. Keep a failed edit with its original photo. Allow a custom Label on one photo. | [Remote caption tests](../Tests/FrameReviewAppTests/ServerCaptionTests.swift) cover keyboard focus, selections, Compare, the Light Table, delayed replies, failures, reconnect and Label Undo. |
| [Serve visible photos first](design-philosophy.md#slug-server) | Wait for the photo to settle before reading camera details. Request the rest of the folder only for a sort that needs those facts. | [Inspector and sort tests](../Tests/FrameReviewAppTests/ServerCameraTests.swift) and [camera files](../Tests/SlugWorkerTests/SlugWorkerTests.swift) |
| [Do what was commanded](design-philosophy.md#2-do-what-was-commanded) | Sort by the original clock, follow the correct member of a pair and honor crop priority. | [Camera and crop tests](../Tests/FrameReviewAppTests/ServerCameraTests.swift) and [worker checks](../Tests/SlugWorkerTests/RemoteEditingTests.swift) |
| [Do what was commanded](design-philosophy.md#2-do-what-was-commanded) | Apply both sort keys, including paths from the shared root. Explain unavailable criteria. A change of read priority updates the whole sort without moving focus or selection. | [Sort tests](../Tests/FrameReviewAppTests/ServerSortTests.swift) check the shared root, nested paths, paired files, delayed and refused batches, a change of read priority, reverse order and disconnect. [Session tests](../Tests/FrameReviewAppTests/ServerSessionTests.swift) recheck caption order after saving and Undo. |
| [Finish the edit](design-philosophy.md#a-philosophy-of-interaction) | Use a Creator Details suggestion on one photo. Autosave changes that field alone, preserving an explicit clear and other photos. | [Suggestion tests](../Tests/FrameReviewAppTests/ServerCreatorSuggestionTests.swift) check stale values and explicit clears. [Session tests](../Tests/FrameReviewAppTests/ServerSessionTests.swift) check the inspected photo and Undo. |
| [Define each command once](design-philosophy.md#define-each-command-once) | The sidebar, File menu, toolbars and Find Commands offer Download Selected for the Contact Sheet selection. | [Presentation tests](../Tests/FrameReviewAppTests/ServerDownloadPresentationTests.swift) check both windows and the Copy Photos shortcut. [Session tests](../Tests/FrameReviewAppTests/ServerSessionTests.swift) check a selection visible only on the Light Table and preserve the chosen order and companion setting while opening the picker. |
| [Protect attention and place](design-philosophy.md#slug-server) | The **Remote** header stays visible. A saved shortcut opens at its own folder. There is no additional server toolbar. | [Sidebar navigation](../Tests/FrameReviewAppTests/FolderSidebarNavigationTests.swift) reaches **+** by keyboard. [Session tests](../Tests/FrameReviewAppTests/ServerSessionTests.swift) check persistence, duplicate shortcuts, parent navigation and safe removal. |
| [Finish the edit](design-philosophy.md#a-philosophy-of-interaction) | Details uses the single-photo quiet interval and the selection editor’s checked fields and departure prompt. A late save reply cannot erase newer typing. | [Session tests](../Tests/FrameReviewAppTests/ServerSessionTests.swift) check several metadata fields, typing while saving, a rating after typing and Apply or Discard. |
| [Protect the archive](design-philosophy.md#principles-in-order-of-priority) | A connection can open one approved folder. A replaced file, link or missing volume stops an edit. | [Folder and file checks](../Tests/SlugWorkerTests/SlugWorkerTests.swift) exercise links, stale captions, changed roots and a failed write. |
| [Protect attention and place](design-philosophy.md#slug-server) | Opening C for inspection leaves A and B selected. Rating C changes C alone. Download retrieves A and B. | [Remote targets](../Tests/FrameReviewAppTests/ServerReviewTests.swift) checks the editing targets, access indicators, path and companion list. [The transfer check](../tools/qualification/slug-wire-smoke.py) compares the selected files byte for byte. |
| [Losing a cache should cost only time](design-philosophy.md#slug-server) | An unchanged, connected folder reuses the Mac’s images. Cached photos disappear from view when the connection drops. | [Cache isolation](../Tests/FrameReviewCoreTests/MediaPipelineTests.swift) checks revisions, hosts, sizes and offline access. |
| [Account for every edit](design-philosophy.md#slug-server) | After an interrupted reply, look up the recorded outcome before allowing Undo. Never repeat the edit automatically. | [Worker checks](../Tests/SlugWorkerTests/SlugWorkerTests.swift) cover a competing writer, consecutive ratings, Undo, Redo and four cameras across seven save modes. |
| [Protect the next keystroke](design-philosophy.md#slug-server) | A replacement never inherits a rejected caption. An early toggle reads the existing tag. Ratings follow verified rewrites and Undo. | [Session tests](../Tests/FrameReviewAppTests/ServerSessionTests.swift) run the real worker through controlled delays, refusals and lost replies. |
| [Serve visible photos first](design-philosophy.md#slug-server) | Visible tiles request their fields. Filters complete the remaining reads. A delayed tile does not disconnect the session. Fit uses the requested size. | [Worker regressions](../Tests/SlugWorkerTests/RemoteEditingTests.swift) cover stale preview batches, a JPEG with an embedded thumbnail, all six read priorities, oversized TIFFs, membership refresh and the writer lock. |
| [Account for every edit](design-philosophy.md#slug-server) | A batch reports skipped targets. A verified pending job can be recovered after Quit without repeating the edit. | [Session tests](../Tests/FrameReviewAppTests/ServerSessionTests.swift) check a three-photo partial result, relaunch and Undo, and verify only one save was submitted. The [process interruption test](../tools/qualification/slug-wire-smoke.py) stops a worker after its first verified companion and checks the receipt and Undo. |

## Prepare a host

**Match the first two numbers.** Starting with 0.2.0, Slug: 0.2.7 and Slug: Server 0.2.0 work together. Either computer can receive fixes first. Moving from 0.2.x to 0.3.x requires updating both. For the first move from 0.1.x, update the host and all its Macs together. Keep your shortcuts and keys.

Use the [same host command](../tools/slug-server/README.md#prepare-one-share) on Mac and Linux. From a trusted source build, run `slug-server setup` on the computer holding the photographs. Choose a folder and a separate private installation. Setup installs and checks the worker, shows the host details and asks for the Mac’s public key. You can pair another Mac later with `pair`. The owner can close Terminal after setup.

The [installation and recovery guide](../tools/slug-server/README.md) ships in Slug-Server.tar.gz with the signed Mac worker, both launchers, the Linux source bundle, checksums, a release manifest and a read-only storage report. Verify the package before pairing. Follow the coordinated upgrade and rollback steps there. Keep unresolved jobs with the release that created them until you have checked every affected photograph.

Use an ordinary account and one private photo directory. Keep programs, configuration and receipts outside the shared directory. Do not point the worker at a volume root or a directory that belongs to another service. Use a trusted SSH host key and a unique client identity. Limit the SSH key to the fixed launch command with OpenSSH's `restrict` option. Do not forward user input to a shell.

### Linux

Use [the source bundle script](../tools/slug-server/bundle.sh) to package the Swift worker, Adobe XMP core, tests and build instructions. Transfer the archive privately, verify its SHA-256 on the host, and extract into an empty staging directory. Run `python3 -IB tools/slug-server/source-id.py` in the checkout and the extracted tree to compare the package, portable source and worker tests independently of tar timestamps. Use `--files` to identify differences. The archive hash covers the build and launch scripts too. The [Dockerfile](../tools/slug-server/Dockerfile) builds the worker with Swift, Expat, libcrypto, LibRaw, libvips and the HEVC decoder for HIF files. Rebuild both images when these dependencies change. Run these commands in that directory.

```sh
docker build --target builder -f tools/slug-server/Dockerfile -t slug-worker-check .
docker build -f tools/slug-server/Dockerfile -t slug-worker .
```

Before enabling writes, run the camera tests below on the actual mounted volume. For a manual installation only, use an empty, owner-only install directory. Copy [launch-linux.sh](../tools/slug-server/launch-linux.sh) into it. Set `PHOTO_ROOT` to the canonical absolute path of the approved directory. Record its identity while the correct volume is mounted.

```sh
umask 077
mkdir -m 700 receipts
printf '%s\n' "$PHOTO_ROOT" > photo-root
stat -c '%d:%i' "$PHOTO_ROOT" > photo-id
docker image inspect --format '{{.Id}}' slug-worker > image-id
```

The launcher pins the root and the built image. Only the photo directory and receipt directory are writable mounts. The container uses the operator's ordinary UID and GID and has no network. The SSH account must be able to run the configured container engine. Never grant Docker access to the client key. Quote the full launcher path within the forced command, especially when it contains spaces. On remount, verify the volume and folder again if the device number changes.

### Shared archive ownership

Use one ordinary file owner for all workers serving the same archive. Each client keeps its own restricted SSH key. The SSH login can differ from the worker's file owner. New Slug uploads and new XMP sidecars belong to the worker and start private to that account. Local Ingest and files copied by other programs keep their own ownership rules.

To allow edits to other users' files on Linux, pass `--shared-archive` during pairing or add it to the operator's fixed [launcher](../tools/slug-server/launch-linux.sh) command. Custom container launchers can pass `--env SLUG_SHARED_ARCHIVE=1` to Docker. Leave it off for owner-only saves. The worker runs without elevated capabilities. Keep the worker identity stable across sessions.

The worker needs read and write access to each file being replaced and permission to create and exchange files in its folder. A photographer can grant access to an individual file through its group or a named access control list (ACL) entry. A writable folder alone does not authorize replacing the original. Choose **Save to → XMP Sidecar** to leave a protected original unchanged. An existing sidecar must itself be writable.

The first successful replacement takes the shared archive owner. It retains the previous owner's access as a named ACL entry, preserves user attributes and keeps the original group's access even when the worker cannot retain that group as the owning group. Undo restores the previous file contents under the shared owner. Slug leaves unedited files alone.

The Linux build uses `libacl1-dev` and the runtime uses `libacl1`. Run the [two-user check](../tools/slug-server/check-shared-archive.py) on a test volume with POSIX ACL support and the `acl` utilities installed. Set `SLUG_TEST_ROOT` to a private disposable directory outside the photographs. As an ordinary Docker operator, run `python3 -IB tools/slug-server/check-shared-archive.py "$(cat image-id)" /path/to/sample.jpg`. It runs an isolated worker as a second user and cleans up its temporary copies.

### macOS worker

Use the signed Apple silicon worker with [launch-macos.sh](../tools/slug-server/launch-macos.sh) on APFS. The launcher verifies the pinned executable, photo directory identity and owner-only receipt directory. A client Mac needs only the app. To qualify a build from source, run `swift build -c release --product slug-server-worker` in the full checkout and use the disposable build instructions in [development](development.md#build-and-test).

## Pair a Mac

Choose **File → Add Server Folder… → New Slug Server…**. Enter the host, account and verified Ed25519 public key. Choose **Create Client Key**. Give the public key to the owner for `setup` or `pair`. After approval, choose **Browse** and check a preview. A successful local worker check alone cannot confirm the SSH connection.

For command-line pairing, the signed Slug executable supports `--slug-pair HOST USER ED25519_PUBLIC_KEY_BASE64`. Obtain the server key from a trusted administrator and verify its fingerprint independently. Run pairing on the client Mac. It prints only the new client public key. Repeating the same pairing returns the same key. It will refuse to replace a different profile.

Give the owner only that public key for the restricted Slug command. Run the same Slug executable with `--slug-check` to verify the host, release, folder and write access. Test that an unrelated SSH command is refused. Never copy the private key to another machine.

## Verification and removal

Use a temporary run directory on the test filesystem. Run [the pinned fixture fetcher](../tools/qualification/slug-camera-fixtures.py) with a new output directory under that run. Use the four [camera environment variables](../tools/qualification/README.md#automated-checks) for the Sony, Ricoh, Canon and Nikon files. Set both `TMPDIR` and `SLUG_TEST_ROOT` to the same private writable directory on the test filesystem. Docker’s default temporary directory may be on a different filesystem. Run `/usr/local/bin/slug-tests` inside the builder image with network disabled, fixtures mounted read-only and the run directory mounted read-write. On a Mac, use `tools/qualification/run-tests.sh --filter SlugWorkerTests`. A skipped camera test leaves qualification incomplete.

Check the clock, lens and dimensions against the corresponding originals. The Nikon Z 6 sample should report 6048 × 4024, the Sony and Ricoh samples 6000 × 4000 and the Canon sample 6720 × 4480. For a Fujifilm RAF, compare the RAW dimensions with the smaller embedded JPEG. The worker reads Nikon’s CropArea and Fujifilm’s RawImageCroppedSize when present. [ExifTool’s Nikon definitions](https://github.com/exiftool/exiftool/blob/master/lib/Image/ExifTool/Nikon.pm#L2129-L2134) and [Fujifilm definitions](https://github.com/exiftool/exiftool/blob/master/lib/Image/ExifTool/FujiFilm.pm#L1306-L1319) document the field order.

Check folder containment, stale files, all seven destinations, competing sessions, interrupted replies and Undo. Check cold and warm browsing, select A and B, inspect and rate C, download the selection and undo the rating. Verify the bytes in the copied files. Remove disposable test inputs and builds on both success and failure.

With `SLUG_TEST_ROOT` set to the temporary directory, run `python3 -IB tools/slug-server/check-writer.py WORKER`. Supply the built executable path on the Mac or the pinned local Docker image ID on Linux. The check keeps the writer’s input pipe open with no traffic for one minute. A second session must remain read-only until the writer exits, then gain write access on the same connection. A third session that only pings must stay read-only.

Use [revoke or unshare](../tools/slug-server/README.md#manage-the-share) to remove access. For a manual installation, remove only the Slug authorized key and close its active session. Preserve unresolved receipts and all photographs. To roll back, restore the previous signed app and previous worker image reference if one existed. Recheck the root identity before reconnecting.
