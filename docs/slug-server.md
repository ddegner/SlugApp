# Slug Server

## Open a server folder

1. In the Contact Sheet sidebar, click **+** beside **Remote**. You can also choose **File → Add Server Folder…** or use the arrow keys to highlight **Remote** and press Return.
2. Choose a paired server. Slug checks the live connection and lists the folders it shares. Click a subfolder or enter a path relative to the shared folder and click **Browse**. Use `/` for the shared folder itself.
3. Choose a sidebar name and click **Add Folder**. If the folder is already saved, **Open Folder** takes you there. You can also right-click a subfolder and choose **Add to Remote**.

For a server with several drives, add `/` once to see them together. Each drive opens like a folder. You can also save a shortcut straight to a shoot. Open a drive before including subfolders or using Get Info. A copy or move within the server must stay on one drive. An offline drive remains listed, so you can try it again after it is mounted.

A shortcut opens directly at the chosen folder. Its path in both windows starts there. Right-click a sidebar row or a folder in the path bar and choose **Copy Full Folder Path**. The copy starts at the share’s root. You can paste it into **Add Server Folder** for the same server. **Remove from Sidebar** forgets only the shortcut. The files, paired account and other shortcuts stay intact. **File → Open Slug Server…** opens the current or first saved location, or offers to add one if the list is empty.

## Add another server

1. Have the owner follow the [one-page setup guide](../tools/slug-server/README.md) and send you the complete `slug-server-v1` line over a trusted channel.
2. Click **+** beside **Remote** and choose **New Slug Server… → Paste Server Details**. Compare the host fingerprint with the owner. For manual setup enter the host or IPv6 address, SSH port (usually 22), account and verified Ed25519 public host key.
3. Click **Create Client Key**, then **Copy Client Public Key**. Paste that one line back into setup. Compare the Mac fingerprint in Slug with the one shown in setup before granting access. The private key stays on this Mac. Turn on FileVault to protect it.
4. Once the owner authorizes the key, click **Browse**, choose a folder and click **Add Folder**.

### Forget a server

Verify pending edits, then disconnect the server. Choose **File → Add Server Folder…**, choose the account and click **Forget Server…**. You can also search for “forget server” in the Command Bar. Confirming removes this Mac’s client key, host pin, shortcuts and cached previews for that pairing. Older server caches with no account labels clear together. Your downloaded files, remote photos and other pairings stay in place.

For a lost laptop have the owner [revoke its name or fingerprint](slug-server-operations.md#manage-a-share) immediately. Removing a shortcut or forgetting a pairing on this Mac cannot revoke a copy of the key elsewhere.

## Review and edit

Start in a test folder with copies of a few photographs, including a RAW and JPEG pair. **File → Recheck Folder** refreshes an open listing.

Click a thumbnail or use the arrows to browse. Use Space or ⌘-click to select and Return to inspect. In Details, type a caption, headline, credit, keywords or another editorial field. Slug saves a single photograph after a short pause or when you leave the editor. For a selection, check the fields you want to change and use **Apply** or **Discard**. The selection stays on the Contact Sheet while you edit the photograph in Preview.

**Do I need to wait for a save?** Keep browsing, type the next caption or give another command. For example, caption a photo, rename it and export it. Slug uses the new name and saved caption for that export. You can open another folder while this work finishes. If you leave a batch edit or paste before applying it, choose **Apply** or **Discard**. After **Apply** or **⌘S**, you can keep working immediately. Activity shows each queued command. Leave the connection open until the work finishes.

**Can I stop a long save?** Open Activity and choose **Stop** beside **Saving metadata**. Slug keeps the photographs already saved and reports how far it got. **Undo** reverses the verified changes together. If the connection drops, reconnect to check the result before applying any edits again.

**Can I review a RAW without a JPEG?** Yes, when the host supports the camera file. On Linux the worker tries the camera preview first. If it is missing, damaged or too small, the worker can render the RAW for Fit. The result may look different from the camera JPEG and take longer to appear. Only the preview travels to the Mac. In a pair, Slug still tries your preferred image first.

**What preloads while I browse?** Slug prepares nearby thumbnails as you scroll. In Fit it can look up to 36 photos ahead and five behind, following your direction. The server sends previews. The Mac caches them without downloading originals. Slug also requests editable fields for up to 12 photos on opening a folder. Focused and visible photos take priority as you move. With Details open, the next and previous photos on your captioning shortlist can be ready before you press an arrow. Background field requests pause for saves. Camera details load separately when you pause with them visible or use a sort that needs them.

**To open photos in Apple’s Preview app**, select thumbnails or inspect a single photo. Choose **File → Open in macOS Preview…**, pick a folder on this Mac and click **Save & Open**. Slug downloads one full image per photo and opens the set together. In a pair, Preview gets the developed image. Sidecars and audio stay on the server. You can do this with read-only access.

The copies are yours to keep. Edits in Preview stay on this Mac. If a file with the same name already exists or you click **Stop** during the download, Slug keeps the completed copies and leaves Preview closed for that set. Choose an empty folder to retry the whole set.

**To print**, select photos on the Contact Sheet or Light Table and press **⌘P**. During inspection, **Print…** uses just the displayed photo. In Compare it uses the candidate. Choose Prints, Contact Sheet or Strip in [Print Layout](photo-printing.md). The macOS Print panel also offers **Save as PDF**. Read-only access is enough.

Keep the server folder connected until printing finishes. JPEG layouts usually need only headers and previews. For RAWs or images without a usable header, the Mac retrieves the chosen image to measure it, keeps a small preview for the layout and removes the temporary original. For output the Mac retrieves the originals for the pages you choose, one image at a time. A RAW measured for layout transfers again at this step. For a pair, the paired-image preference at the time you open Print Layout decides which image to use.

**To check focus**, choose **100%** in Preview or Compare. Slug keeps the preview visible while the Mac retrieves the primary image, the RAW in a pair. A linked comparison can retrieve both originals. Each file may be up to 512 MiB. Stepping to another photo at 100% requests that photo’s original. Use **Fit** to browse with smaller previews again.

Wait for **Loading original from server…** to clear before judging sharpness. **Preview pixels only** means Slug could not show the original at full resolution. The Mac removes its temporary copy after decoding. Use **⌘Y** if you want to keep the files.

**To browse subfolders**, pull down at the top of the Contact Sheet. Click a folder to enter it or **Up One Folder** to return to its parent. The drawer updates as subfolders appear or disappear. Press Escape to close it and keep your selection. At the shortcut’s root there’s no Up button.

Back and Forward revisit folders inside the current shortcut. **Open Parent Folder** goes up one level. Switching shortcuts or disconnecting clears Back and Forward. On this Mac, Slug remembers the sort, filters and position of up to 48 remote folders. When you return, Show Selected, focus and the pinned reference use photos that still match the saved review. Two shortcuts to the same folder share these settings.

Choose **Make Arrangement** to save your own order on this Mac, even with read-only access. Drag photos on the Contact Sheet or arrange tagged photos on the Light Table. Photos outside the Light Table keep their places. **Reset Light Table Rows** or **Reset Light Table Columns** clears grouping. Undo and Redo follow the order of your edits and layout changes across local and server folders. Switching folders and disconnecting preserve this history until you quit. To reverse a server file change after disconnecting, reconnect to the same archive with the original account and write access. Then choose Undo or Redo again.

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

Use **Edit → Undo** or **Redo** from any folder in this session. To recover a trashed folder later, open its parent, choose **File → Server Trash…** and select **Restore** for the folder. A read-only session can inspect the list. If someone has put a new folder at the old path, Slug leaves it intact. Undo also refuses to hide a duplicate whose contents have changed.

Folder changes require write access. Check Activity for an explanation if Slug finds an unfamiliar link, a mounted volume, a special file, Capture One settings or a catalog. Work stays on the server. Changing a folder does not download the photographs.

## Rename, duplicate and restore photos

Use a writable connection. In the Contact Sheet, select the photos to change. In Preview or Compare, inspect one photo to work on just that photo. These commands keep the complete photo together, including both images of a RAW and JPEG pair, XMP, adjustment and audio files. The Download Selected file choices have no effect here. Each command accepts up to 2,000 photos.

- **Rename** uses the same name and sequence controls as a normal folder. You can also edit one filename in place. Slug keeps the extensions, including compound endings such as `.jpg.xmp`.
- **Duplicate Photos** puts the copy beside the original. For example, if `Lake copy.xmp` already exists, Slug can choose `Lake copy 2` for the whole photo. Use [Copy on Server](#copy-on-server) to choose a different folder or specific files.
- **Move to Server Trash** removes the selected photos from view immediately. Keep reviewing while the worker finishes. Use **Stop** in Activity to leave the rest in place. If a photo cannot move, check Activity and the refreshed folder.

Use **Edit → Undo** for the last change. **Redo** applies the change again. To restore an older batch, open the folder where you ran the command and choose **File → Server Trash…**. Check the time, count and example filenames, then choose **Restore** for the batch. A move made with Include Subfolders keeps the original subfolder for each photo. If you stop a restore, reopen Server Trash to restore the remaining photos. A read-only connection can view the list.

**Where are the files?** Each source folder gets a private hidden directory named `.slug-trash-<job ID>` for that batch. Files keep their names and take up space on the server. Finder’s Trash on your Mac stays empty of these files. Slug has no automatic purge. Keep the worker’s receipts with the archive to preserve the Restore list. Empty directories can remain after a restore.

The worker checks the whole selection before making changes. It refuses ambiguous companions, changed sources and name conflicts. It also refuses Rename and Move to Server Trash in folders containing Capture One settings or a catalog. Restore never overwrites an existing file. If Slug cannot confirm the outcome, check the original and private folders on the server before retrying.

## Copy on Server

Choose **File → Copy on Server…** to copy up to 2,000 photos within the connected shortcut. Select thumbnails on the Contact Sheet or Light Table, or inspect one photo to copy just that photo. Press **⌘Y** to download the same photos to your Mac.

1. Choose the parent folder. Click a subfolder to enter it, or use the arrow to go up. Slug starts in the folder you’re reviewing.
2. Keep **Edit**, enter a folder name, or use **Templates** to reuse a Copy Photos pattern such as **{date}_{slug}**. Clear the name to copy directly into another folder. Check the destination shown above the buttons.
3. Choose which files to copy. **All** keeps paired images together. **Primary file** picks the RAW in a pair. **Include Sidecar files and audio** and **Keep subfolders** work as they do for downloads.
4. Choose **Copy**. The server checks the photos and destination names, copies and verifies the files, and leaves the originals in place. The files stay on the server throughout.

Check **Save as server template** to remember this parent, folder pattern, file choices and completion setting for this shortcut. A Mac template contributes its pattern and options. The destination always stays inside the server shortcut. To remove a saved destination, choose **Templates → Delete Template**.

**Stop** in Activity takes effect between photos. The files already copied stay in place. A conflict stops the job without overwriting the existing file. Slug may leave empty destination folders. If the connection drops, reconnect to check the receipt before starting another copy.

Use **Undo** and **Redo** from the source, the destination or another folder. Undo hides the verified copies in their destination folders so Redo can restore them. They still occupy disk space. Slug refuses to undo a copy someone has changed. **Open destination in Contact Sheet** opens the destination after a successful copy. Undo and Redo leave that folder open.

This command requires write access. You can still download photos with a read-only connection. You can assign a separate shortcut to Copy on Server in Settings.

## Download selected photos

Press **⌘Y** to copy photos to your Mac, even with read-only access. Among thumbnails, **File → Download Selected…** uses the selection in the current view. In Preview, Compare or Light Table inspection, **File → Download Photo…** downloads only the displayed photo. Your selection stays put. Choose a destination and check **Files to download**. The number beside each option counts matching photographs. Choices with no matches are disabled.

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

## Prepare a host

Follow the [one-page setup guide](../tools/slug-server/README.md). Use a private folder of copies first. Keep the installation and receipts outside the photos. Match the first two version numbers on the Mac and the host. To move to 0.3 from an earlier installation, follow [Changing from device numbers](slug-server-operations.md#changing-from-device-numbers) before updating either computer.

### Shared archive ownership

If an imported archive names users or groups that the Linux container cannot see, the installed Slug Server preserves their access when saving files owned by the serving account. This also applies to existing XMP sidecars. If a save reports that access permissions could not be preserved, check the named file and the Linux server installation. Keep the existing permissions intact.

On Linux, ordinary saves use the serving account’s own files. With `--shared-archive` for a particular pairing, Slug can also replace an existing image or sidecar if the account can read and write that file and create and exchange files in its folder. A writable folder alone is insufficient. Choose **Save to → XMP Sidecar** to leave a protected image intact.

A successful replacement belongs to the serving account. Slug keeps the previous owner’s access through a named ACL entry, preserves user attributes and retains group access. If rootless Podman cannot represent the owners or permissions, the save can be refused. Test [shared access](../tools/qualification/README.md#slug-server) on copies before relying on it. Undo restores the previous contents under the serving account. New uploads and new sidecars begin private to that account.

## Pair a Mac

See [Add another server](#add-another-server). The owner can close Terminal after pairing. Each connection starts a worker. To add another computer use [pair](slug-server-operations.md#manage-a-share).

## Verification and removal

Check a preview and save and undo a caption on a copy over SSH. The [operator guide](slug-server-operations.md) covers access checks, security updates, rollback and recovery. Keep the hidden Trash folders and receipts in your backups. Use **Restore** on the intended batch. A partially completed move may still need the original files.

See the [developer checks](../tools/qualification/README.md#slug-server) and [change summary](slug-server-changes.md) for regression coverage.
