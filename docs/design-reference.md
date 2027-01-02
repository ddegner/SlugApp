# Slug: Design Reference

**Local and remote photographs behave the same way unless a difference is documented here.** Each task describes what the photographer can do, what changes and what must stay put. A server folder opens in the ordinary Contact Sheet with the same controls. Differences in access, transfer and recovery appear with the action they affect.

[Design philosophy](design-philosophy.md) · [Verification checklist](verification-checklist.md) · [Photographer’s guide](guide.md)

| I want to… | Start here |
| --- | --- |
| Find a shoot | [Open and browse folders](#open-and-browse-folders) · [Subfolders](#include-subfolders) · [Returning to a shoot](#return-to-a-folder) |
| Cull and inspect | [Review photographs](#review-photographs) · [Targets](#targets) · [Inspect a photo](#inspect-a-photo) · [Sort](#sort-photographs) |
| Caption and edit | [Metadata](#metadata) · [Save & Next](#caption-photographs) · [Batch edits and pastes](#batch-edits-and-pastes) · [File ownership](#make-the-edit-portable-and-explicit) |
| Bring files in or organize them | [Ingest and organize files](#ingest-and-organize-files) · [Copy and download](#copy-and-download) · [Rename and move](#rename-move-and-trash) |
| Deliver a selection | [Export, print and deliver](#export-print-and-deliver) · [Printing](#printing) |
| Check work or recover | [Jobs](#jobs) · [Stop and failure](#stop-at-the-first-failure) · [Undo and Redo](#undo-and-redo) · [Quit](#quit-and-update) |
| Set up Slug | [Interface](#interface) · [Keyboard](#keep-the-keyboard-with-the-work) · [Command Bar](#teach-the-app-through-the-command-bar) · [Slug Server](#slug-server) |

## Open and browse folders

**Start with an empty Contact Sheet.** On an ordinary launch, leave the last folder closed unless the photographer enabled **Settings → Review → Browsing → Reopen the last folder on launch**. The choice applies at the next launch. Keep sidebar locations and each folder’s review position either way. A folder or photo opened from Finder takes precedence.

**Open With from Finder.** End a filename search and clear filters if needed to reveal the requested photos. If a newer edit or dialog blocks selection, leave it in place and explain how to retry.

### Browse the sidebar

Folders, Favorites and Remote share one outline. Align their roots and indent each child one level. Up and Down visit each visible folder and each section’s **+** in display order, including collapsed sections. Typing matches folder names only. Return or keypad Enter activates the highlighted item once, just like clicking it.

**Distinguish browsing from opening a folder.** In Contact Sheet and Preview, show the open folder in semibold on a neutral gray background. When Folders has keyboard focus in the active window, show the folder icons in their normal colors and use the system selection color for the folder or + button that Return will activate. On a section header, highlight only the + button. When the open folder has keyboard focus, keep the semibold name. Moving the highlight leaves the open folder and its photos in place. If the photographer presses an arrow after the folder opens, a delayed update for that folder must preserve the newer highlight in that window. When focus leaves the sidebar, remove the keyboard highlight and return the icons to gray except on hover.

**Open a folder.** Opening another folder while waiting replaces the previous choice, even when switching between a local and a server folder. Only the latest choice can change the Contact Sheet, add a history entry or move keyboard focus. Highlighting a different row moves only the highlight. Keep accepted edits with their original photos.

From the Contact Sheet, keep the keyboard in Folders until a photo is visible. In Preview, leave it in Folders.

When the first photos appear, restore the photographer’s place or focus the first visible photo. Leave selection alone. The first arrow key should work while the scan, thumbnails and metadata are still arriving. If the photographer moves elsewhere during the wait, keep the keyboard there. If the initial listing finishes with no visible photos, keep focus in Folders. A later arrival, branch expansion or refresh leaves focus where it is.

**Local access.** Desktop and Documents start as Favorites. Reuse permission for the folder or an enclosing folder. Otherwise ask when the photographer clicks the name or disclosure arrow. Name the folder and the action. **Allow Access** remembers permission with that Favorite and finishes the gesture. Reuse it while macOS accepts it, even with empty Recents and reopening turned off. Cancel preserves the current view.

Click the disclosure arrow or press Right Arrow to expand in place, leaving Recents and the sheet alone. Opening a child leaves the Favorite unchanged. Reconnect to the original folder or a confirmed move. Explain a mismatch.

### Server shortcuts

Keep Remote visible before [pairing](#slug-server). Its **+** and **File → Add Server Folder…** open the same picker. Confirm the account, live root and selected path before saving. Browsing or dismissing the picker leaves the current review, pairing and selection alone. Different shortcuts on one server may open different subfolders.

**File → Open Slug Server…** opens the active or first saved folder, or presents the picker if none is saved. The path bar and parent navigation stop at the shortcut root. Right-click a sidebar row for download, save destinations, refresh, retrying write access or disconnect. Removing a shortcut changes only the sidebar.

**Copy Full Folder Path** uses the clicked row or path component, or the open folder when invoked by keyboard. A server path starts at the share root and can be pasted into the picker for that account. Omit shortcut names, account details and host filesystem paths.

Remember expanded branches in both windows, across local browsing and later visits. Collapsing a parent keeps the choices below it. Restore them from live folders after connection. Expanding a branch leaves the active photos, folder updates and copy destination alone.

### Include subfolders

Start with the open folder’s own photographs. **Include Subfolders** is the same choice through File, the Command Bar, the sidebar or the path menu. Keep the current folder as the starting point. Preserve selection and focus on surviving photos. Enlarging the scope creates no arrivals.

Group each photograph with companions in its own directory. Distinguish matching names by relative folder. Show the relative folder in file help. Export that part of a source path only with permission to disclose original paths.

**Server folders.** Remember the choice on this Mac for the server, archive and folder, including read-only reviews. Include visible directories on the shared volume without following links. Show the expanded set once the listing succeeds. Stopping in Activity or a refused scan returns to the open folder with an explanation. Keep the reviewed scope for pending edits. Suspend Undo or Redo of nested edits while subfolders are hidden.

### Return to a folder

Pull down above the first row or use **Show Folder Shelf** to browse the parent and children. Use the current listing. Closing the shelf preserves selection. Open only a child that still belongs to the same folder. **Open Parent Folder** goes up one level, within the shortcut on a server.

Commit visits, Back and Forward only after a successful open. Refresh and reconnect preserve Forward. A new visit clears it. Returning during a save restores the view without redirecting the save. Ignore late thumbnails, file details and updates for a previous visit. Keep issued actions in order through any change of folder.

Remember up to 48 reviews on this Mac for each source so remote shoots cannot displace local ones. Restore sort, filters, position, focused image, reference and **Show Selected** membership against the fresh listing. Wait for the marks needed to resolve that position. A replacement with the same name cannot inherit the old photo’s place, draft or selection. Follow a confirmed edit or move. After a folder moves in Finder, confirm every image behind a pending draft at its new location. Preserve unacknowledged arrivals through Rename, Undo and Redo.

**Server folders.** Two shortcuts to the same folder on the same account share a saved review. Keep credentials and host paths out of it. Switching shortcuts or disconnecting clears Back and Forward. Remembering a view never authorizes connecting at launch. A failed open leaves the previous folder available. See [connection and recovery](#slug-server).

### Arrivals, refresh and folder information

Keep the current tab, sort, filters, selection, focus, pinned reference, scroll position and unfinished text. Count a new arrival once. Changes to a file at an existing path leave the count alone. A later arrival stays out of an earlier command. **Jump to Newest Photo** and the arrival count focus the same visible newcomer without selecting it.

When a companion changes, update the photo’s metadata and previews. Keep the draft with the version it belongs to. If the target has changed, preserve text for copying and block the write. Keep selection, marks, pin and any pending drag, copy or rename with the surviving primary image when grouping changes. Drop obsolete read errors and retain unresolved writes. A replacement JPEG in a pair cannot inherit an unfinished edit. If a new RAW takes over a TIFF’s XMP, keep the text with the TIFF and stop autosave until the original companions are available. A TIFF with its own dedicated XMP can continue saving.

**Server folders.** Watch the open folder, including empty directories in the chosen scope, for additions, moves and in-place changes. A move must appear once. Recheck the focused image, pinned reference and draft targets first. Folder checks may pause during a save, download or recovery. **Refresh** and **Recheck Folder** remain available. Leave inactive folders alone.

**Get Info** describes the open folder or the folder clicked in the sidebar or path. It never navigates or changes the selection. Show the path, access, modification date, creation date when available and totals for files, bytes and subfolders. For a connected server, count each visible regular file on the same volume once and exclude links. Closing the sheet stops that scan.

## Review photographs

### One meaning for each cue

Use the [philosophy of interaction](design-philosophy.md#a-philosophy-of-interaction) as the standard for reviewing every view. The photographer should be able to point to the focused image, name the selected photos and predict the next command's target independently.

| Cue | Meaning | What stays put |
| --- | --- | --- |
| Full contrast | Which window is active | Switching windows preserves photograph color, brightness, marks, focused image and selection. |
| Active pane or insertion point | Where the next keystroke goes | Moving into Details preserves the focused image and selection. |
| Neutral corners | Focused image, selected or unselected | Browsing moves the corners without choosing photos. Switching windows changes their contrast in place. |
| Blue corners | Temporary Contact Sheet zoom target | Zooming preserves the focused image and selection. |
| Gray background | Selected for work in this view | Looking at a photo leaves the chosen group intact. |
| Toolbar or status bar filter | Solid includes a choice. An outline leaves it off. | One click toggles the filter. The photo’s saved marks stay intact. |
| Tag symbol on a photo | Tagged for the Light Table | Untagging takes it off the table and preserves the photo, stars and color label. |
| Stars | Preference from one to five, with zero unrated | Rating a photo does not tag it or queue it for delivery. |
| Color swatch | Category or workflow stage | Applying a label never runs a file operation. |

Four rounded corners frame the focused image and filename, even when it is unselected. Use soft white in dark mode and dark gray in light mode. Join the gray backgrounds of adjacent selections. During a pinch or keyboard zoom, show blue corners around the zoom target. Restore the neutral corners when zoom settles.

Preserve the unique suffix and extension of adjacent filenames with a common stem. Keep one rating style per thumbnail size. Use the same label descriptions in the sheet, filmstrip and Light Table. VoiceOver distinguishes custom text such as **Custom label “None”** from **No color label**.

### Targets

Resolve the target in the window where the command began. Keyboard focus routes input. The focused image is the photo the photographer is looking at. Selection identifies the photos they’ve chosen. Keep the targets through setup even if they move on. Buttons, menus, shortcuts, on-photo controls, the Command Bar, drag and drop, automation and plugins must agree on availability, targets, effects and Undo in the same context. Explain the actual reason when a command is unavailable.

| Command | Among thumbnails | Inspecting one photograph |
| --- | --- | --- |
| Tag, rate, label, caption, paste, embed or import from a paired JPEG | Use this view’s selection in display order. With none selected, use the focused image and leave selection empty. With neither, disable the edit. | Edit the displayed photo alone, including the candidate in Compare. Protect the pinned reference. |
| Rename, Move to Trash, Copy, Reveal, Copy Photos, Download, Copy on Server, Print, Duplicate, Open in macOS Preview | Require a selection in this view’s results. | Use the inspected photograph alone, regardless of selection. |
| Export and explicit Batch Template | Use the selection in the originating results. | Keep that selection. Neither focus nor a reference can substitute for it. |
| Select All and Deselect Photos | Use this window’s results. Leave picks outside them alone, even if the other window is empty. | Disable both during Preview, Compare and Light Table inspection, including the filmstrip. Text fields keep native selection. |

**For example,** select A and B and focus C. Rating from the sheet changes A and B. Inspect C and rate it there. Only C changes. Export still offers A and B. With an empty selection, C can still be rated and Export stays unavailable.

**Context menus.** Opening a menu preserves selection. Name the photo or group the action will affect. A selected thumbnail can represent the group. On an unselected thumbnail, Rename and Trash act on that photo alone and Export stays unavailable. A filmstrip file action uses the clicked photo. Offer Batch Template in the photo menu only on the Contact Sheet and Light Table. Preview opens the named photo even when absent from the Light Table. An explicit Paste on the visible Compare reference opens that photo in single Preview. Cancel the paste if the photographer has since navigated away.

### Interaction

**Single-click a thumbnail** on the Contact Sheet or Light Table to move the corners to that photo. A click, an accessibility press and an arrow key all use the same browsing command. Keep the selection and its range anchor intact, even when clicking a selected photo or starting with nothing selected. If A and B are selected, clicking C leaves A and B as the targets for edits and Export. With nothing selected, edits follow C and Export stays unavailable.

**Space** and **⌘-click** on the focused image each toggle its selection once. Preserve the focused image, the range anchor and every other photo’s selection. Space also preserves keyboard focus. With **Show Selected** active in Contact Sheet, keep the deselected photo in place until the focused image changes or the filter changes so a second toggle can select it again. The Light Table keeps every tagged photo visible. Its corners and gray backgrounds have the same meanings as on the sheet.

**Shift-arrow** in the Contact Sheet or Light Table overview adds a range from the focused photo through the destination in display order. Reversing direction adjusts only that range. Moving focus with a click or plain arrow ends the range and keeps every selected photo. The next Shift-arrow starts at the new focus, leaving skipped photos untouched. Browsing preserves the anchor for **Shift-click**.

**Escape** clears the selection only when the Contact Sheet grid has keyboard focus and there is nothing to dismiss. A field, dialog, drag, folder shelf, Activity or Find gets the first press. Holding Escape never performs the next action. **Edit → Deselect Photos** (⌘D by default) and Escape use the same command. Clear the gray backgrounds and range anchor. Keep the corners on the focused image, even in **Show Selected**, so the next mark can apply to that photo.

Deselect clears the range anchor even if Space already deselected the anchor photo. If the window becomes too small to show the grid, reveal the most recently focused photo when space returns. Preserve selection.

**Return** or **keypad Enter** inspects the focused image. Contact Sheet opens the focused image in single-photo Preview. **Window → Preview** also uses focus when creating a window. If Preview is already open, that menu command raises it in its current layout. The Light Table opens the focused image at 100% and Escape restores the arrangement. Preserve the full selection, including an empty selection. With no focused image, leave the view alone.

**Double-click a thumbnail** to focus on that image and inspect it just as Return would. On the Light Table, center inspection on the clicked point. Neither click changes the selection or its range anchor. If leaving a pending edit requires a decision, keep the intended action through Apply or Discard. Double-clicking the filename on the Contact Sheet still starts inline rename.

Escape from Preview returns to the Contact Sheet with focus and selection intact, even from a rating or color control. The main image, filmstrip, mark shortcuts and Details must agree on the displayed candidate. An early marking command gives feedback and queues nothing.

**Filmstrip.** Frame only the focused image with white corners outlined in dark, inside the photo area above thumbnails and marks, in both strip positions. Give filenames their own line, emphasize the current name and preserve frame numbers at narrow widths. Browsing never shows or changes selection or its anchor.

### Mark, filter and arrange

**T** toggles the tag on one photo. For a group, tag all the photos if any are untagged. If all are tagged, untag them all. Read an unknown tag before deciding. Follow the last accepted tag decision even while it saves or if that save fails. Explicit Tag and Untag check every selected destination, even if the displayed value already agrees.

Two quick presses on the same photos restore their starting tags only when they were all tagged or all untagged. With A tagged and B untagged, the first press tags both and the second untags both. To restore the original mix after the first press, use **Undo**.

Applying **Black** writes `Trash` to XMP. Display both `Black` and `Trash` as Black. Preserve the spelling on unrelated edits. Read a legacy label until explicitly cleared.

**Filter from the toolbar or status bar.** Contact Sheet and Preview share the same filter controls. Tags, zero and stars stay neutral in both appearances. Fill shows which filters are on. Keep the controls quiet at rest and restore contrast and swatch color when a control has focus or the pointer is over it in the active window. Outline swatches so Black stays visible on a dark photo. The Contact Sheet, filmstrip and Light Table use the same label text for VoiceOver.

The tag and crossed-out tag filter for Tagged and Untagged. Click one to restrict the view, the other to switch, or the active one again to clear that restriction. Both are outlines when neither tag filter is active. Rating and color filters stay as they were. Five solid stars in the toolbar include all five ratings. Five stars on a photograph record a five-star rating. Keep **Show Selected** in the filter menu and Find Commands. Keep marking actions out of both toolbar customization palettes.

**Scrolling preserves selection. Filtering narrows it.** When a photo leaves the Contact Sheet results, remove it from selection and clear its range anchor. While Preview holds a newly filtered photo on screen, wait until the photographer moves away. Clearing the filter brings it back unselected. Preserve independent Light Table picks. Changing a filter or sort never writes a mark.

**Auto-advance.** When enabled, always advance immediately after a rating or tag. Use the order visible at the keystroke, including the Light Table order during inspection. Identify both the marked photo and its successor before a filter or sort can change the order. A later save, refresh or failure must never advance again or move focus back.

With Auto-advance off, let the photographer finish inspecting the photo before applying a filter triggered by a new mark. Neither an arrival nor a refresh can cause a second move.

**Light Table.** Tags determine membership independently of sheet filters. **Remove from Light Table** untags the single named candidate with Undo. **Untag Entire Folder** includes filtered photos. Count queued changes and treat a verified absent tag as untagged unless a local pick applies. Withhold the count if any tag is unreadable or stale. On a server, stop before writing if any tag is unreadable or more than 2,000 photos are tagged. Otherwise submit just the tagged photos as one edit.

**Arrange photographs.** The Contact Sheet and Light Table share the arrangement on this Mac, even with read-only server access. Moving candidates changes only their slots. Reset Light Table Rows or Columns clears grouping. Append arrivals and keep them through Undo and Redo. A replacement gets a new place. A confirmed rewrite of the same photo preserves its slot, including after reconnecting.

### Sort photographs

Sort by filename, modification time, capture time, rating, color or a custom preset. Allow reversing the order. Keep focus and selection while the order changes. Sort from folder information when it suffices. If a preset needs marks, crops or editorial fields, wait for the missing facts. Keep unreadable values unknown. A malformed crop must leave a readable caption available. Recompute after Refresh, edits and Undo. Changing read priority updates both loaded and pending fields. Ignore old results. If editing the active preset makes it unavailable, return to filename order and explain why.

**Capture Time** and custom expressions follow the primary image. Use the original camera time with offset and fractional seconds, then creation time if available, then modification time. Built-in camera presets follow the paired JPEG when present and respect orientation for Width and Height.

**Server folders.** Resolve `{folder}`, `{folderpath}` and `{path}` from the shared directory and primary filename. The root is `/` even for a deeper shortcut. Never expose the host path. Camera sorts must work without transferring originals or requesting previews. Keep sorting the remaining photos when a field read fails. A different sort or disconnect cancels unfinished work.

### Inspect a photo

**Fit** favors the paired camera JPEG or HIF by default, then the camera preview in a lone RAW. Respect the paired-preview preference and the photographer’s crop. Use the primary when the preference is off. Keep a usable image in view while it sharpens. If refinement fails, keep the image and report the problem. A failure in one tile must leave the others available.

**100%** uses the same zoom as the Preview footer. Show original pixels from the primary, including the RAW in a pair. Use the verified dimensions. Clearly identify a preview shown in place of original pixels. Keep the selection and return to the chosen camera rendering in Fit. In Compare, put the reference beside or above the candidate. Keep it pinned while the candidate changes. Let the photographer link zoom and pan.

**Zoom to Eye** centers an eye at 100% in the focused image in Preview or Compare. Look for an eye in the primary preview once Fit settles, since the paired JPEG can have a different crop. Preparation alone never zooms, reports a result or downloads an original. Only the command may do that. If no eye is found, say so. Moving on, changing the file or starting another interaction cancels any pending jump.

**Read while browsing.** Keep captions available on single steps and Save & Next. During continuous rapid movement in Fit, let the current photo settle before loading missing fields. Give the focused and visible photos priority. Show only that photo’s values or draft. A visible mark cannot make an unread caption editable.

**Camera details.** When requested, show available dimensions, orientation, camera, lens, serial number, exposure and original EXIF clock. An editorial date cannot stand in for capture time. While moving quickly, let camera facts and the histogram wait. When movement settles or memory becomes available, resume for the current photo if Details is visible, or when it reopens. Keep the editor in place.

### Thumbnails and image quality

**Show the current photograph first.** Give the current Preview and blank visible tiles priority, starting with the focused tile. Then improve visible images, prepare nearby thumbnails and likely next photos in the direction of travel, and use idle time to finish the open Contact Sheet. Include what is visible on the Light Table even if hidden by a sheet filter. Never wait for a whole page before showing a usable photo.

A blank tile can briefly show the chosen JPEG or supported Sony HIF’s small camera preview. Require the same current photo, orientation, crop and framing. Trim only confirmed padding. A slight tone difference is acceptable. Skip this step for a RAW source, a missing preview or uncertain framing. During fast scrolling, refine occupied tiles when movement eases. Never replace sharper pixels with a temporary image. A placeholder cannot satisfy a finished thumbnail, Fit, detail or print request.

Show each photograph upright once, including reflections. Respect a valid orientation on the camera JPEG itself, even when it says upright. Otherwise use the parent’s orientation. Preserve original bytes. Use oriented dimensions for layout. A deliberate turn on a printed page is separate.

For a Sony HIF, match the primary’s color, brightness, framing and orientation as it sharpens. A linked thumbnail may be lighter. On a Mac, use the primary for the finished HIF. Show a failure if the image is empty. On a Linux server, supported Sony ILCE-7RM5 SDR photos can use a verified linked image with its original range, padding removed and aspect preserved. Use the full HIF for larger views or if the linked image is unusable.

Finish thumbnails only for the current sheet. Reconsider the visible area after scrolling. Follow changes of folder, filter or size. Skip planned Ingest slots, pause under memory pressure and stop when the sheet hides. Leave other folders alone. Showing a photo must never create a draft or change a mark.

### Viewing photos on a server

**Browse without downloading originals.** Generate previews beside the photos and remember them on the Mac. Begin with the open folder. Fit, thumbnails, nearby photos, bounded previews and eye detection use previews. A Mac server supplies finished Fit from the full developed image. If the preferred member fails, try the other member of the pair. When a Linux server has no usable camera preview, try rendering the RAW within supported limits. With an earlier app or server, use normal thumbnails directly.

A blank view can use another size of the same current photo while it waits. Only the focused thumbnail can borrow a large Fit image. If it gains focus, show the available Fit immediately. Keep scroll position and selection. Do not delay a usable image to save a download. Keep completed previews when another request fails. Reuse a saved preview only while connected to the right account, archive, folder and unchanged source.

**Refine after a pause.** In single-photo Fit, show the best available image immediately. Use full Fit when already available. Otherwise show a browsing image and sharpen it after a brief pause if the display needs more detail. Fit uses previews up to 2,048 pixels on the long edge. Moving on cancels the upgrade. Go straight to full Fit if the first image is unavailable. Compare and explicit zoom take effect immediately.

**Inspect the original on demand.** Only explicit inspection at 100% or more can transfer an original during review. Linked Compare can request both panes. A primary larger than 512 MiB stays on the server. Keep a labeled preview when original detail is unavailable. An edit confined to a sidecar leaves the transfer valid. Replacing the primary invalidates the old pixels.

Cancel when the last viewer leaves. Remove temporary originals after use, cancellation or failure. Keep originals available for inspection only during this session. Refreshing or disconnecting ends that access. Ignore results for another folder, file version or interaction.

**Read failures.** In Issues and Log, group remote read failures under one issue per folder visit with each relative path and cause in the Log. Refreshing an unchanged failure preserves acknowledgment. Keep file errors out of Details and Batch Template. Show progress as filters and the Light Table receive the remaining marks.

## Metadata

### Caption photographs

Use [the same targets](#targets) for Details, autosave and commands. Autosave a direct edit after a brief pause in typing or when leaving the field. Allow a custom XMP Label on one photo. Leave it out of group edits and editorial pastes. On one editable photo, offer Creator Details for empty fields once loaded. Accepting a suggestion autosaves just that field. Preserve explicit clears and newer values. Omit the filename heading for one photo. Include the edited photo’s filename in the VoiceOver label, even when the corners frame another photo.

**Save & Next** (⌘]) saves the photo being edited in Details and immediately puts the cursor in the same field on the next eligible photo in display order. ⌘[ goes back. At either end, save in place.

Among thumbnails, advance from the sole selected photo and move selection, range anchor and focus together. Keep an empty selection empty and preserve picks outside the results. A group uses Apply. During inspection, preserve selection. Follow the visible shortlist when it includes the inspected photo and several photos are selected. Skip the pinned reference.

If frame 37 fails to save, keep its draft and report the failure. Leave the cursor and new text on frame 38 untouched. Preserve typing after an autosave starts.

**Keep typing through a save.** Save the submitted fields and clears to the original photographs and destinations. Leave later typing in place. Repeating an earlier caption is a new edit. A caption correction leaves tags and colors alone. Accept a caption immediately while a mark saves on the same photo. Save the caption after the mark is verified. Only Slug’s own verified changes can carry an edit forward to a newer version.

If a file changes in another app during captioning, keep the draft and its source version. At submission, identify the conflict and show the current and proposed values. Preserve the newer file while the photographer decides.

A writable, identifiable photograph can accept another edit while waiting for a read or rename. Protect removals, conflicting outputs, ambiguous companions, Undo and unresolved writes. Recheck a reviewed edit if the files or settings change. A file with the same name cannot take the original’s place.

**On a server,** keep failed edits available to copy by filename until discarded. Allow up to 2,000 photos per edit, including mark changes. Block marks and Apply for selections containing unreadable photos. Keep unaffected photos editable. A lost connection hides the photographs and retains the draft and selection in this session. Reconnect to the same shared folder and match the surviving photos before resuming. If a draft loses its target, block Apply and retain the text for copying.

### Batch edits and pastes

**Apply and keep working.** Follow the originating selection while preparing a batch edit. Show the affected count. **Apply** and **Save Metadata** (⌘S by default) submit a batch edit or paste once, without confirmation. Write only checked fields, including deliberate clears. Keep the exact photos and destinations chosen at that moment. Let the photographer browse, inspect and type while the save runs.

**Ask only when leaving with unapplied changes.** Move freely between fields. Keep the edit open while Details still targets the same photos, including when the sole selected photo is deselected but keeps focus. Closing the other review window leaves the visible editor in place. Ask once in the originating window before leaving the editor, changing targets, inspecting, switching review windows or folders, closing or quitting. Settings, panel controls and Reset Layout follow this rule when hiding Details.

- Offer only **Apply** and **Discard**. Make **Apply to 2 Photos** the default, using the actual count. For one photo, also name the file in the message. Return confirms Apply only once the dialog is visible.
- **Discard** drops the proposed changes and continues without writing. Escape never discards an edit. If Apply is unavailable, explain why and let Escape return to the original edit for correction.
- Once Slug accepts the edit, continue the requested action immediately and exactly once. Leaving during the save never prompts for that edit again. If Slug cannot accept the edit, explain why and keep it open for correction.
- Keep the actual requested photos through the decision. Compare and Pin keep both frames. Select All keeps the original results. Follow verified edits. A new arrival or replacement with the same name cannot take a target’s place.

**If the save later fails or remains unconfirmed,** report it and keep the unresolved fields and checks with the original photos for correction. Preserve verified changes, the current view, selection, keyboard focus and newer text. Only work that [depends on the save](#partial-saves) needs its result. [Quit](#quit-and-update) still waits for accepted saves.

**Keep a paste on the same photo.** A tag, star rating or color label saves independently. Leave the proposed fields and checks in place. Apply may follow a mark immediately. Count the focused image when deciding whether a filter would hide it, even if unselected. Ask before a mark or filter takes the photographer away from that photo or changes the editing selection. Keep quiet if both stay in place.

**Copy between folders.** Copy Metadata includes the complete ordered byline. Replacing Creator replaces that byline. Editing just the first name keeps the coauthors. A read-only connection can copy from a loaded photo. If the server cannot supply the full byline, withhold remote metadata clipboard actions. An accepted copy keeps its original values through a later edit or change in read priority.

**Batch Template.** Keep the template selector above a direct group edit. Reject a template or import that would replace a checked correction. At Apply, keep the selection in display order, the template, sequence, date, read priority and destinations together. Check variables and hidden fields before saving. Check the last sequence number before starting, and ignore the counter if the template omits it. The photographer can load, edit and submit another template while the first runs. Completing the first leaves those changes intact.

On a server, require write access for templates, embedding and paired JPEG imports. The same selection limit applies. Resolve variables without downloading originals. Use the Mac’s offline place data and optional city lookup. Keep credentials on the Mac. Report unresolved locations. Check every required destination before the first write. Stop between photographs. An interrupted append must never run a second time just to find out whether it succeeded.

**Import from a paired JPEG.** Compare stored JPEG fields with the RAW and Sidecar in the chosen read order. Exclude the JPEG from the destination comparison. Show before and after values, including coauthors and translations. Fill Missing Fields respects deliberate clears. Overwrite from JPEG uses only populated fields. A successful XMP save cannot hide an outstanding RAW difference. Preserve the JPEG as an input, even when Developed is enabled for saves. Recheck the reviewed files and settings on approval.

**Embed Saved Metadata.** Use saved sidecar fields for the chosen image format among the editing targets. Offer eligible JPEG, TIFF, DNG, ARW, CR3 and NEF files. Keep the sidecar and the other member of a pair unchanged. Ignore missing or empty sidecars. If a sidecar save is underway, wait for its verified result, including the first save on a photo. Check the entire selection for unsupported destinations before replacing the first image. Only verified fields supplied by the sidecar resolve an earlier failure.

### Separate visibility, intent and defaults

Contact Sheet and Preview use the same Details pane. Keep tag, color and stars in that order with Marks open or closed. Read pinned Photo Info from the same values as expanded Photo Info, including a pending edit to a server photo.

Use regular field labels, aligned checkboxes and inputs that fill the column. Use the same column widths and spacing for direct edits, Batch Edit, Paste Metadata and Batch Template. Keep the Template menu in place when switching editors. Show the selection count above the fields for group edits and Batch Template. Batch Edit and Paste use **Discard** and **Apply**. Batch Template uses **Revert** and **Apply** because the template can be reused.

Use one field library with independent layouts for Details, Batch Edit, Paste Metadata and Ingest. Default fields appear in the form. Extended fields remain available under a disclosure. Hidden fields stay out of the form. Creator Details has shown and hidden lists.

**Placement determines what the photographer sees. A checkmark determines what the job writes.** Collapsing Extended keeps its checked fields active. In Paste Metadata, keep every checked Extended field visible and in Tab order. Show each editor once. If a template or paste would change a Hidden field, require an explicit choice to include or omit that change before Apply.

| Situation | Rule |
| --- | --- |
| One photo | Autosave direct edits. Write a suggested credit only when the photographer accepts or edits it. Preserve an unsaved draft against its original file version. |
| A group | A blank and a populated field are mixed. A field awaiting its first read stays pending. Preserve mixed values until explicitly replaced or cleared. Editing a field checks it. Apply writes checked fields only. Show the affected count. |
| Copy Metadata | **⇧⌘C** uses the focused image at the keystroke, even while Details is updating. It takes a snapshot of all editorial fields, including valid edits to the focused image and checked edits from the active batch. Omit unchecked proposals, tags, ratings and colors. Choose fields at paste time. |
| Paste Metadata | **⇧⌘V** stages a draft in Details for one photo or a selection. Use the same eligibility check for the same targets in Details, keyboard shortcuts, menus and command search. Recheck the targets when the command runs. Preserve any unfinished edit. Start the first paste unchecked. Gray out unchecked fields and keep them editable. Editing checks a field. Unchecking preserves its proposed value. Name the checked blanks together in the **Will clear** warning in the status bar. Enable **Apply** only with at least one checked field, valid values and all hidden changes resolved. An untouched paste with nothing checked can be dismissed quietly. |
| Choose fields | Use three icon buttons with tooltips. **Check All** includes blanks. **Check Populated Fields** replaces the checks using current values, including typed edits. Both include collapsed Extended fields and skip Hidden fields. Automatic checks treat whitespace alone as empty. **Uncheck All** removes every check. Keep Copy, Paste and Undo in the menus and keyboard shortcuts. Label the footer buttons **Discard** and **Apply** for any photo count. Show the group count in Details and repeat it in the departure dialog. |
| Repeat paste | Remember the submitted checks only after the entire paste succeeds. Each new copy automatically unchecks blank fields, even when copying the same photo again. Checking a blank explicitly clears that field and can repeat only with that copy. Discard and ordinary batch edits leave remembered choices unchanged. |
| Creator Details | **Save Details** makes each populated field a shared default. Empty and whitespace-only fields supply no value. Erasing a value removes the default and leaves existing photo metadata alone. Apply the same rule when opening older settings, regardless of previous checks. |
| Ingest and templates | Restore the last assignment. Fill unspecified values from Creator Details. Loading a template replaces assignment field rules. Later manual edits take precedence. Resolve variables per capture. Use GPS for missing locations when enabled and available. Save only checked rules to a template. Change shared defaults only in Settings. |
| Writing during Ingest | Apply every checked field to the ingested copy. A checked default replaces an existing value or a deliberate blank in the incoming file. A checked blank clears the field. An unchecked field preserves the incoming value. Leave the source files untouched. |

### Remember decisions at four levels

| Level | Example | Effect of an override |
| --- | --- | --- |
| Application | Creator Details, copyright pattern, preferred editor, shortcuts and metadata settings | Supplies defaults wherever they apply. A client template must respect the configured read and write rules. |
| Client conventions | An ordinary template for credit, usage terms and naming, plus a separately chosen destination | Editing a template affects future uses. Updating existing photographs requires a command. |
| Assignment | Slug, event, location, working folders, caption template and an approved camera clock offset | Reuse these decisions on subsequent cards. Resolve the slug in both the filename and folder patterns. |
| Photograph | Individual caption, credit correction, names, tag, color or rating | An override on one photograph leaves the assignment, client and application values alone. |

When filling in a form, use the most specific applicable decision. A missing value permits inheritance. An explicit clear prevents it, even when GPS or another automatic source could supply a value. Resetting an override permits inheritance again. An unreadable source is unknown. The checked fields determine what the command writes. The order used to read metadata already stored in files is defined [below](#make-the-edit-portable-and-explicit).

**Example.** A client's template specifies a credit. An assignment overrides it. One photograph has a corrected credit and a second has been deliberately cleared. A third inherits the assignment credit. Changing the template must leave all three saved photographs alone.

Resolve variables per capture. Fill a missing location from GPS only if enabled and the existing place can be checked. A readable XMP city can still be displayed when the image’s legacy IPTC cannot be checked. Never borrow the previous photo's location. If the camera time conflicts with the location and no offset has been set, flag the disagreement.

Keep the slug and template choices across cards. Use the primary camera clock, then the companion, then the file date. Report unresolved location fields.

### When a command needs metadata

**Metadata is optional unless required by the chosen operation.**

Slug: maintains no client-specific list of required fields. If a command needs missing metadata, explain which photographs are affected, what is missing and why it is needed. Preserve the photographer’s setup so they can correct it and continue.

A blank caption needs no warning. Permission to share a field with a plugin leaves that field optional unless the operation needs it.

Suppose the destination is `Editorial/{jobid}` and two selected photos lack a Job ID. Pause before sending any photographs. Keep the selection, destination and options intact.

> IMG_0142.jpg and IMG_0147.jpg are missing Job ID. Enter a Job ID to name the destination folder, or change the folder pattern.

Use a Job ID supplied here for this export only. Leave the original metadata alone.

### Make the edit portable and explicit

**Cull in place.** Opening, selecting or filtering a photo leaves its files where they are. Each Contact Sheet thumbnail represents one photograph. Name the files consistently in Settings, messages, menus and thumbnail help. Use **RAW** for camera raw files such as ARW, NEF and CR3, **Developed** for rendered images such as JPEG, TIFF and HIF, and **Sidecar** for XMP. ACR adjustments travel with the photo but cannot receive edits. A WAV voice memo is an audio companion. Name the format when a command applies only to that format.

**Hover explains what’s under the pointer and leaves it alone.** Show files and restrictions here. Leave the photograph’s metadata in Details. Contact Sheet, Light Table and the Preview filmstrip share one layout. Lead with the file roles and total size. Name adjustment and audio companions separately. Give each file its full, case-preserved name and emphasize the extension. For a group, show the file count and align each size beside its name. Include the relative folder when browsing subfolders.

Separate restrictions from the file list. Show save problems in the status bar. Explain the consequence. A TIFF protected by Content Credentials names the Sidecar that the first save will create. Count that sidecar only once it exists. The hover panel lets clicks and keystrokes pass through. Hover never moves focus, changes selection or touches the files.

In one folder, a single RAW and one same-stem camera JPEG or HIF form one photo. Keep the RAW as the primary image and use one sequence number during Ingest and Rename. A dedicated XMP such as `Frame.HIF.xmp` makes its image independent. If both JPEG and HIF could pair with the RAW, show the images separately and block edits until ownership is clear. A developed image can stand alone. Each additional developed image can be current or selected independently and has its own marks, captions, history and companions.

| Files sharing a name | Photos and default metadata destinations |
|---|---|
| `Frame.NEF` | One photo. Save to `Frame.xmp`. |
| `Frame.NEF`, `Frame.jpg` | One photo. Save to `Frame.xmp` and embed in the JPEG. |
| `Frame.ARW`, `Frame.HIF` | One photo. Save to `Frame.xmp` and leave both images unchanged by default. |
| `Frame.ARW`, `Frame.HIF`, `Frame.HIF.xmp` | Two photos. The RAW uses `Frame.xmp`. The HIF keeps its dedicated XMP. |
| `Frame.jpg`, `Frame.tif` | Two photos. Embed separately. Leave an unassigned `Frame.xmp` alone. |
| `Frame.NEF`, `Frame.tif` | Two photos. The RAW owns `Frame.xmp`. The TIFF owns its embedded metadata. |
| `Frame.NEF`, `Frame.jpg`, `Frame.tif`, `Frame.HEIC` | Three photos. Keep XMP and ACR with the camera pair. The TIFF and HEIC each own their metadata. |

**Give each sidecar one owner.** A developed image’s dedicated XMP keeps its entire filename, including the extension. An existing `Frame.jpg.xmp` identifies an independent JPEG. Even a RAW named `Frame.jpg.NEF` cannot read or overwrite it. If the RAW needs that path, stop before writing. Preserve an existing unambiguous stem-only XMP for a lone photo when there is no dedicated sidecar.

**Keep the photograph together.** Carry only the chosen photo’s companions through copy, move, rename, export, Trash and Undo. Renaming `Frame.TIFF` to `Proof.TIFF` also renames `Frame.TIFF.xmp` to `Proof.TIFF.xmp`. Resolve conflicting pairs or a voice memo with no clear owner first. Check every selected photo sharing a stem and all proposed destinations together. A new image must not detach another photo’s XMP or make its ACR ambiguous.

### Where edits are saved

Sidecar and Developed are on by default. Embed in standalone JPEGs up to 128 MiB and ordinary classic TIFFs up to 512 MiB. Larger images use an owned XMP sidecar. Synchronize edited fields to an existing owned XMP when enabled. Do not create a redundant XMP. A TIFF with Content Credentials always uses its own `Frame.tif.xmp`, including beside a JPEG. Leave the protected original unchanged. Developed formats without direct saves, such as HEIC and PNG, use their own XMP. For images requiring a sidecar, read its fields first even under a custom order so saved edits and explicit clears remain visible. Missing fields can still come from the original.

**Explain save choices in Settings.** Under **Save changes to**, show RAW, Developed and Sidecar on the left, in that order. List all recognized file extensions on the right. Explain which files support direct saves separately. Keep at least one destination selected. Show at most one inline warning for the current choices. If a higher-priority file could hide an edit, explain that first. Check both pairs and single images. **Read saved files first** moves the selected destinations ahead of the others while preserving the order within each group. It never selects a new destination. When read priority is aligned but the only destination excludes some photos, explain which photos need another destination. Keep the controls independent. An archive folder can override the destinations for the session or return to **Use Metadata Settings**.

- **Read each field independently.** The default order is Sidecar → Developed → RAW. Read only files belonging to this photograph. A missing field falls through. An explicit clear ends the search. An unreadable value is unknown. Never turn it into zero, false or blank. Use a numeric Photo Mechanic Color Class only if no source supplies a label or clear. Keep display fallbacks out of literal edits.
- **Show the last readable mark** while accepting updates to other fields. Attribute a failed read to the right photo. During a save, sort by the displayed mark and keep the photo in the results. Recheck the order on completion. A save can succeed even when another source has priority for display. Show the same value as on reopen.
- **Write only the requested fields** to all required destinations. Verify each one. Check existing IPTC subject codes only when editing those codes. For a new mark, use the current file value for Undo. Drafts, reviewed edits and Undo retain the values they depend on.
- **Apply RAW to supported formats.** With Sidecar and RAW selected, save the sidecar and embed in supported camera raw formats. Leave other RAW files alone. Without Sidecar, the RAW format must support direct saves.
- **Stop before writing any file** if a required destination has a malformed or unsupported layout. The photographer can choose a separate sidecar-only operation.

Read embedded Sony XMP even when another editor has moved it. An empty slot has no packet. Malformed metadata stays unreadable. A readable photo can receive a sidecar tag even when direct RAW embedding is unsupported. Recognize a single DJI camera subject in an embedded DNG. Preserve the vendor data in a sidecar edit. Block ambiguous subjects and unsupported embedding.

In JPEG Review, read metadata stored across several descriptions of one clearly identified photograph, including older Adobe XMP with an unprefixed image identifier. Keep auxiliary descriptions with their own subject. If the image subject is ambiguous, report unreadable metadata for that JPEG and keep the folder usable. Accept a single zero byte that aligns a complete legacy IPTC resource. If the IPTC cannot be read, show independently readable XMP and identify the IPTC problem on that photo. Preserve the JPEG while browsing. Embedded edits still require a qualified layout.

### Protect the archive

- Preserve the original image data byte for byte during metadata writes. Preserve unknown fields, other applications' private data and unrelated language variants. Update linked representations of the edited fields only. A rating leaves an existing disagreement between an IPTC caption and an XMP caption untouched. Only an explicit request to embed saved fields can synchronize them all.
- Read recognized variations from other applications. Where conventions conflict with an open standard, follow the standard. A portable caption, keyword, rating or credit must remain available to other applications.
- Check the complete naming plan for collisions, including companion files. Use only a collision rule chosen by the photographer and report its effect. If the plan cannot be resolved safely, stop before writing. A move or rename must account for each companion's actual location.

## Ingest and organize files

### Ingest

Ingest uses local sources and destinations. [Dropping files into a server folder](#clipboard-drag-and-drop) copies them without applying an Ingest recipe.

Reuse the [assignment and field choices](#remember-decisions-at-four-levels) across cards. When adding a destination, reuse the saved name and position for the same folder. Refresh access and check it if a slot is free. Ask for a name only for a new folder. Confirm companions even when copying an unchanged XMP. Leave the card alone.

Close setup when Ingest starts and open the confirmed primary output in a Contact Sheet tab. Give each planned photo its own place. Show each photo as soon as its required primary files verify, even while the backup runs. A second photo with the same stem needn’t wait. Keep focus and selection as photos arrive. Finishing the job must never switch back to the destination tab.

**Interrupted Ingest.** Record a deliberate Stop as Stopped and a known error as Failed. If Slug closed before either outcome was known, report Interrupted. Keep the job and its acknowledgment across launches. Release complete, verified captures and untouched destinations. Protect split companions, changed files and uncertain outputs. Keep a split destination out of edits and handoffs until a fresh transfer verifies the same sources and companions at the same destination and role.

**Continue.** Stop in Activity in either window. Once stopped with work remaining, the same row offers Continue until another Ingest starts, even across launches. Opening or canceling setup, copying and renaming leave it available. The Log shows results. Reconnect is available for unfinished rename groups or the latest stopped Ingest with work remaining and no failures. Recheck eligibility on return from the folder picker. Only Continue starts another attempt with the original plan.

Use the recorded captures, names, numbers, prepared metadata and original working and backup folders. Check the sources, folder identities and every existing output before writing. Reuse exact matches and restore missing files. A changed file or unavailable folder blocks the attempt. Record each attempt separately. Undo applies only to files that attempt published.

**New Incremental Ingest.** Apply the current settings even in a previously used folder. Skip successfully ingested captures by their verified sources across destinations. If an earlier version split a RAW and HIF, count them as one completed photo only when the same job verified both groups and every source still matches. Preserve the previous filenames and history. For the remaining captures, reuse exact files, fill missing companions and reserve one common numbered suffix across destinations when a name conflicts.

### Copy and download

**Copy Photos** (⌘Y by default) uses [the same file targets](#targets) in local and server folders. With A and B selected and C focused, ⌘Y offers to copy A and B in display order. Inspect C and the same shortcut offers C alone, leaving A and B selected. Keep those targets through setup, even if the photographer moves on.

Show the eligible count and exclusions before acceptance. Keep the chosen order and file types. Count only photos with a matching image. Resolve current companions after earlier saves, keeping the chosen JPEG embedding setting if an XMP arrives. Include an owned ACR with Both files, even for a standalone JPEG. Omit it for Developed or JPEG alone. A plain copy preserves the chosen bytes.

Check the names and [file ownership](#make-the-edit-portable-and-explicit) together for each destination. Refuse a layout that would merge two photographs. When numbering resolves a conflict, use one unused stem for the whole photo. Stop if an arrival reassigned a chosen companion. Check every file at every destination.

**Copy on Server** requires write access and accepts up to 2,000 photos. Use Copy Photos targets, patterns and the file choices below. Browse destinations within the same shortcut without disturbing the source view. Remember parents separately for each account, archive and shortcut. Check the entire selection and refuse overwrites before copying. Copy on the server without a download. Stop between photos. Undo sets aside verified outputs only. Redo checks their identities and destination names.

**Download to the Mac.** In a server folder, the Copy Photos shortcut opens the download choices, even with read-only access. Label the command **Download Selected…** among thumbnails and **Download Photo…** during inspection. Use the same targets and labels in File, the sidebar, both toolbars and the Command Bar. Keep the Include Companions default in effect when invoked.

- With Include Companions on, start at All with sidecars and audio. Otherwise start at Primary file alone. Changes in the picker apply to this download only. Offer All, Developed Image, JPEG, RAW and Primary file. Primary means the RAW in a pair or the single image. Count photos and disable empty choices.
- Carry XMP and audio only when requested for a matching photo. Include adjustments with All, Primary file or RAW. Keep original names and bytes. Never fetch excluded files or download a sidecar alone.
- Choose a Mac parent. Offer the built-in and saved Copy Photos patterns and an option to open the result. A current-folder template uses the selected parent. Applying a Copy Photos template preserves the companion choice. Use the same date and time zone for preview and creation. Start with the open server folder’s name as the slug. Check that the pattern produces a single valid name. A blank pattern saves directly to the chosen folder.
- Offer **Keep Subfolders**, initially checked, when the selection extends below the open folder. Check all names and companion conflicts before transferring from subfolders or into a named subfolder. Flattening two identical names must stop before downloading either. A plain download to the chosen folder stops at the first occupied file and keeps earlier copies.
- Save or update a download template only on request after full success. Remember the approved Mac parent, pattern, type, companions, applicable subfolder choice and whether to open the result. Recompute a default slug and keep a custom one. If the parent is unavailable, require a new choice. Leave local copy presets and sidebar defaults alone.

For either server copy, show progress and Stop in Activity. Keep completed photos after Stop, a conflict or a dropped connection. Preserve source focus and selection. Open the destination only on request after full success, including nested results when applicable.

### Clipboard, drag and drop

**Copy and Reveal in Finder** use the [file targets](#targets). Work with the originals in a local folder. Give Finder the original files and companions. Give text editors one primary filename per photo in display order. Reveal the primary files. A later clipboard change takes precedence. For server photos, Copy and **Download and Reveal in Finder…** ask where to keep the files on the Mac, even with read-only access. Wait for earlier saves, verify each group and preserve existing files.

**From Slug.** A selected Contact Sheet or Light Table thumbnail represents the group. Dragging a Preview filename, image or filmstrip thumbnail takes only that photo and its companions. Resolve companions at the drop within Slug or before handing files to another app. For a drag out of a server folder offer copies. Settle the list at pickup and download only the files requested, when requested. Never expose server or temporary file addresses.

**From Finder.** A folder dropped on the Contact Sheet opens locally. A file drop can include any regular file, including a lone XMP or document. Show only recognized photo groups. Keep the exact ordered files, without adding neighbors. Move on the same volume when offered. Copy between volumes. Option requests Copy and Command requests Move. Reject a choice the source doesn’t offer. Leave files already at a Move destination in place.

Check associations and naming conflicts before writing. After Keep Both or Replace, protect unfinished drafts and checked pastes on every affected file. Preserve names, bytes, permissions, Finder metadata and resource forks. Undo and Redo use the actual locations. If Finder moves just the RAW, its surviving JPEG keeps its marks. A separate TIFF keeps its own marks even in a closed folder.

**Into a server folder.** Offer Copy on a writable connection that supports uploads. Accept up to 2,000 photographs or individual files per upload. Never overwrite existing files. Refuse an explicit move or a destination that has changed. Check all names, companions and sources before saving a complete group. Verify the contents and preserve names and modification times with private permissions. Remove unfinished temporary copies on Stop or disconnect. Keep completed groups reversible. Within one shortcut, use Copy on Server or Duplicate.

### Rename, move and Trash

**Rename.** An inline filename is the complete instruction. Show the accepted name immediately in the sheet, Preview, Light Table and file details. A second rename can follow the first, including a change back. Give each its own Stop and Undo. Follow verified names through case-only changes, later edits and changes to sorting or filtering. Keep only confirmed names after a partial rename.

Check the whole photo, including dedicated sidecars, before changing any member. If a JPEG gained its own XMP before Rename, leave the RAW in place too. Use the same rules for inline editing, menus and shortcuts. For a move, verify every destination and recheck every source before retiring the first file. Follow the same photographs through Rename, Move, Duplicate and Undo even if their grouping changes.

**Move to Trash.** Once the targets and any edit decision are clear, take the photos out of both views immediately and advance once. Accept the next Trash command while the first runs. Handle each in order with its own Stop and Undo. Check the whole group before the first change. On failure or Stop, return untouched photos without replacing later navigation or selection. Refresh after any moved or uncertain member. Offer Undo for verified moves. On the Mac, use the actual Trash locations. Never fall back to permanent deletion.

**Folders.** Use the clicked sidebar row or path component, or the open folder for a keyboard or Command Bar action. Account for the entire directory, including hidden items, non-photo files and empty directories. Wait for earlier saves below the source, even in closed tabs. Reject links and unsupported entries before copying or duplicating. Verify the complete tree. Protect unresolved changes in that tree while leaving other folders available.

**On a server,** require write access to rename, duplicate, move or trash. Use the photo’s own directory under Include Subfolders. Keep whole photos together. Allow up to 2,000 photographs per Rename, Duplicate or Trash command. Stop between photos. Protect the shortcut root. Move a folder to a different parent inside the shortcut, outside its own tree. Refuse special files, links, nested mounts, Capture One settings and catalogs. Duplicate omits private recovery files. Keep custom shortcut names through confirmed moves. Preserve selection after moving an ancestor only when the original photos are confirmed.

**Server Trash** keeps whole groups and directories privately on the same volume with their original names. Slug never purges them. List batches for the open folder across sessions, even with read-only access. A stopped restore leaves the remaining groups listed. Restore to the original parent. Refuse partial groups, changed companions and occupied names. Open the parent when the active folder goes to Trash. A shortcut into Trash stays unavailable until restored.

## Export, print and deliver

### Export a selection

**Export always requires a selection,** even for a website. Show the count from the originating view. With A and B selected and C focused, offer **Export 2 Selected Photos…**. If the photographer picks two different photos while setup is open, the command still refers to A and B. Keep the original display order. Show eligible photos and exclusions, then hold the matching subset and destinations at submission.

A delivery preset can prepare a destination or a link. Sending requires an explicit command. Display the scope before submission. A template or previous send grants no authority to send again.

Share the Ingest slug or template name with a plugin only with a saved grant for that field and verified files that agree on its value. Keep them separate from the destination’s client text and IPTC Job ID. Omit unavailable values.

**Prepare all destinations before sending the first group.** Include earlier verified edits and exclude later ones. Check the actual files and the values needed for naming, grouping, disclosure and embedding. An exported JPEG may need its own XMP even when no sidecar is delivered. Keep private inputs out of the delivery. For a local folder, check the exact outgoing names and their companions against one another and existing neighbors. A renamed dedicated XMP retains the image extension.

Keep editing during preparation. Release originals for later writes as soon as private copies are ready for every group. Protect the output folder through completion. Give the command one progress report, Stop and Log entry, with individual results under each ordered destination. Copy links automatically only after full success if the clipboard is unchanged.

**From a server,** allow saved destinations and file choices even with read-only access when the server can check the export. Use share-relative paths, server folder names and the original clock fallback. Check photographs and companions before and after transfer. Accept only verified changes to the same photos in the original session. Stop on a changed source, failed edit or lost connection. Retrieve only delivery files and required inputs. Discard temporary inputs before launching an extension or on failure.

### Open in another application

**Open in macOS Preview** uses the [file targets](#targets). Prefer the developed image of a pair and omit sidecars and audio. Keep the approved order. Wait for earlier edits to those images. Open the whole set together. Local files open in place. Never transfer an unapplied change or silently substitute another image.

On a server, ask where to keep local copies, including with read-only access. Verify each copy, preserve existing files and keep completed copies after Stop or failure. Report how many were saved and where. Changes in Apple’s Preview affect those copies only.

**Editors and catalogs** need stable local paths. For server photos choose a folder or use the filing preset’s folder and subfolders. Check all names and companions before saving. Keep the complete group for Save and Open and open only requested images. For other handoffs keep the images and applicable sidecars. Never replace existing files or remove server originals. Keep saved copies after launch failure.

**Move and Open** completes the move before asking macOS to open the files. Report a failed Open and keep the verified move available to Undo. **Open Website** opens its saved HTTPS address without transferring photos.

### Printing

Take the selected thumbnails in display order or the single photo under inspection. Keep those photos, filenames, order and paired-image preference through layout and printing. A paired JPEG can appear under the RAW filename. Save pending edits first. Follow verified changes and renames. Report a replacement, changed folder or delivery error in Print Layout.

Show **Preview unavailable** for a missing layout preview. Keep the current image if only a sharper preview fails. Printing remains available, but every requested page needs its approved originals. Explain the first blocking issue.

Apply the page range before rendering. Never send incomplete artwork to macOS. Let the photographer stop through the final handoff. Record each accepted segment. Close Print Layout only when macOS accepts all segments or Slug verifies the PDF. Keep the layout open after cancellation, Stop or an error. The next print uses the current selection and remembered settings.

**On a server,** keep the folder connected through printing. Read-only folders can print. Use oriented dimensions and server previews for layout when possible. Retrieve only the approved images on the requested pages, one at a time. Keep their order and labels. Leave unrelated images, sidecars and audio on the server. Remove each temporary original after use, even on Stop or failure.

**Rolls.** Set strip width and length in Print Layout. Offer paper size and orientation in the macOS panel only for sheets. Verify the printable area. For Phomemo M04S strips, honor explicit choices. Default to Photo rendering at the approved size with scaling and trailing trim off. M04S Print controls dither, tone and feed. Leave other queues, sheets, PDFs and system defaults alone.

### Define exactly where responsibility ends

Trust a reliable result from the operation. Verify what it cannot establish. After an interruption, investigate only what remains uncertain.

| Operation | Evidence of completion |
| --- | --- |
| Copy Photos and unmodified Ingest copies | Compare the source and destination checksums. A direct byte-for-byte comparison also establishes equality. Check every file at every required destination. |
| Metadata edit or Ingest with an intentional edit | Confirm the requested writes at each required output. Read back edited fields where the write result alone cannot establish success. |
| Move, rename or Trash | Trust a successful filesystem operation. Record the resulting locations for Undo, including the actual Trash paths. Never replace an unexpected file. A move that copies between volumes must establish the copy is complete before removing its source. |
| Direct upload | Require a receipt for each requested upload and verify any promised content checks. A lost acknowledgment leaves the outcome uncertain until it can be checked. |
| Open in Application | A successful macOS Open request for the full set completes the handoff. The receiving app owns subsequent processing. |
| Plugin, catalog or grouped export | The plugin or receiver owns downstream delivery. Preserve its receipts for individual items or groups and the exact scope each covers. Distinguish accepted, failed, unconfirmed and unsent groups. Stop sending on failure or uncertainty. Never replay or reverse a handoff automatically. |
| Print and PDF | Record the print segments accepted by macOS. For a locally saved PDF, reopen it and verify the requested pages. If Stop arrives during the last handoff, retain the receipt and report Stopped. |

Keep the whole Export and each group’s result through Quit or interruption. Preserve confirmed results after Stop. A missing or damaged receipt calls for investigation. It cannot establish that a group was unsent. Report that problem separately and continue checking unrelated commands. Acknowledging the problem silences that occurrence only. Recovery never sends a group or changes the clipboard.

For grouped Capture One handoffs, preserve catalog order. Distinguish preparation from an import awaiting confirmation. Keep verified imports and protect dispatched originals while a catalog is unreachable. A confirmed failure before dispatch releases that request.

## Jobs

### One command has one outcome

Follow [How a command works](design-philosophy.md#how-a-command-works). Ask only for a missing decision or a [value the operation needs](#when-a-command-needs-metadata).

**Accept the instruction immediately.** Keep the photographer’s targets, order, field changes, policy and destination. Show the intended result when the instruction is complete. Checking a preview, typing a proposed name or leaving a paste decision open does not authorize the file change. Reserve the history position at acceptance. Do not move focus back when a job finishes.

An “all” command includes the photographs present at submission. Later arrivals need their own command or an explicit rule covering future arrivals. Closing a tab dismisses an unanswered confirmation. Accepted work keeps its original files, settings, destinations and place in Undo when the photographer changes folders, closes a tab or opens another window.

**Execute in order.** If a photographer rates a frame four stars and immediately changes it to five, show five at once. Save four and then five. Completing the first save must never put four stars back on screen. Stopping the last edit leaves the preceding edit in place.

Submit pending edits on the chosen photos first. A caption followed by Rename and Export delivers the verified caption under the verified name. A correction after Export can appear immediately and waits its turn to change the original. It cannot change the outgoing copy. The same ordering applies to a clipboard copy, drag pickup, internal drop, folder copy and print. An upload takes its place at drop. Stop frees that place even if Finder hasn’t supplied the files yet.

Use the file as it is when the command runs. Respect a draft, reviewed version or earlier edit that Undo could erase. Resolve real obstacles such as missing companions, permission problems, unsupported writes and naming collisions before changing files. Stop a delivery that needed a failed save or rename. An edit can still follow a photo that demonstrably stayed put.

**Keep independent work available.** Ingest and Export can run together on independent files and destinations. While A waits for a read, B remains available. If an A+B batch follows that read, a later edit to B waits for the batch. Use the same order through a change of folder or a slow connection. Keep browsing, viewing details and typing during long saves. Finishing an earlier command never takes the photographer back.

Report one result for the command. Count a metadata edit as complete when all required writes for that photo succeed. Count each required copy at each destination separately. Keep individual file and group results under the job so the photographer can account for the whole request.

Applying a caption to twelve photos is one job. If eleven verify and the twelfth fails, report a failed job with eleven verified changes. Offer Undo for the eleven changes if their file versions still match.

### Account for every operation

Use these outcomes for each requested change at each destination. A failure after a file was written can leave that file in place.

| Outcome | Evidence | Example |
| --- | --- | --- |
| Verified | The operation met its [completion requirement](#define-exactly-where-responsibility-ends). | macOS returned the Trash location, or a destination copy matched the source. |
| Failed | A known error prevented the requested result or a check proved it incorrect. | The destination rejected a write, or a copy failed its checksum. Record any file actually present. |
| Uncertain | Work began but the result cannot be established. | A network volume disconnected before readback. |
| Unattempted | The operation never started. | The job stopped before copying the next file. |

Count every requested operation once. If an attempted write leaves no reliable evidence of success or failure, mark it uncertain. Report the cause of the job failure separately from these counts. A failed preflight may leave every operation unattempted. For example, if Embed Saved Metadata rejects one of two JPEGs before writing either, report the job as Failed, name the problem file and count both writes as unattempted.

### Stop at the first failure

**Start no further work on the affected job.** Finish or safely interrupt each operation already in progress. A failure and an explicit Stop follow the same rule for copies, metadata edits, embedding, renames, moves, Trash, Undo and Redo. Record Failed and Stopped separately. Neither is success.

- Keep published files and metadata in place, including individual members of incomplete captures. Discard only private, unpublished temporary files the job can safely identify. Retain unresolved drafts.
- Protect later edits and replacement files. Block dependent work whose inputs are uncertain. Let unrelated jobs continue. Record the actual results of operations still in progress when the stop was requested.
- Never retry, skip ahead, automatically reverse changes or continue an interrupted job on reconnect or relaunch. Keep recorded results available in the Log. A new attempt requires a new command. A fresh Copy Photos request may count an existing file only after independently verifying it against the new request.

Report and log a failure as soon as it is known, then update the same job as outstanding operations settle. For a card with 500 files the summary might read “Card removed. 212 done, 1 uncertain, 287 unattempted.” Let the photographer inspect the files in each outcome. A new command on a subset must show its exact targets and revalidate their current state. If an action depends on the missing result, show the conflict at that action. Examples include ejecting a card before its backup verifies, sharing an incomplete gallery and quitting with unverified work.

Stop during the last operation still means Stopped. Keep all confirmed changes and receipts. A failed Stop request still prevents the next group from starting. Explain what remains unconfirmed.

**Lost server reply.** Check the original job on the same account, shared folder and server before allowing another dependent change. Do this even after relaunch. Preserve verified results and protect any uncertain file. Report saved, unchanged, partially saved, failed, uncertain and unattempted photos separately. Never send the change again automatically. Allow local work and Quit once submitted text is safe. Retain genuinely unsent drafts until applied or discarded.

### Partial saves

**Keep the result for each field on each file.** If the Sidecar saves and embedding fails, keep the verified edit available to Undo. Show known file contents separately from the draft. Label unreadable values unknown. Use the normal read order and preserve newer typing. A successful rating cannot clear a failed Creator edit. A later display read cannot change a verified save result.

**Block only what depends on the failure.** Another field can autosave when the files are safe to use. Opening a JPEG waits for a change to that JPEG. A sidecar-only edit can proceed independently. A RAW-only copy or export can proceed past a failed JPEG write if neither the destination nor the naming rules need it. Move and Open depends on every file it moves.

**Retry only on request.** With no pending draft or paste, Save Metadata (⌘S) can retry the outstanding image edit on the focused photo in this session. This includes marks and individual photos from a batch. Use the recorded fields and remaining images only when the originals and Sidecar still match and no newer job has taken over those fields. Leave verified destinations alone. Offer this in the Log only for that exact retry.

After an interrupted sidecar write, **Check Result** can confirm the original files and exact XMP version even after the tab closes. Checking writes nothing. A newer sidecar or uncertain image write leaves the file visible without offering a stale retry. Undo of a repair or Redo of a partial save restores the outstanding fields. Navigation, history, Quit and relaunch never start a retry.

### Undo and Redo

**One step per command.** Start each session with empty history. Name the command in Edit and the Command Bar, for example **Undo Apply Caption Template**. Keep text history in the active field, including a one-photo paste. Order submitted commands by acceptance, even when they finish out of order. Undoing 50 different captions restores all 50 individual values. Redo reapplies exactly the changes that were undone to the same photos.

**Protect subsequent work.** Check the complete set of photographs, companions, destinations and affected folders before the first change. Protect pending edits and checked pastes in every tab. A replacement, even with identical bytes, cannot stand for the original. A change in file status alone should not strand a reversal. Follow verified moves, renames and reversals. Stop and report a conflict before overwriting a later edit. Leave unrelated photos available.

**After failure or Stop,** offer one explicit Undo for safely reversible, verified changes. Exclude uncertain or unattempted work. Stop before the first change leaves the command available if still valid. After partial Undo offer Redo only for verified changes. Account for them before the next history command. Use the same completion, reporting and Stop rules in both directions.

Restore a mark with its image, never a sidecar alone. If a TIFF returns before a same-name RAW, restore only the TIFF’s mark. Undo may reunite verified members with unchanged companions after an interrupted rename or Trash. Refuse a reversal that would split a repaired group or orphan a new companion. Keep arrivals and later marks intact.

Remove an Export destination, delete a saved metadata template or load over an unfinished template immediately. Each command gets one named Undo and Redo in its window. Restore the destination’s settings and position, the template’s identity and rules, or the draft’s values, checks, origin and Revert baseline. Preserve other presets and later edits. Loading a template never writes a photo.

**Browsing preserves Undo and Redo.** Keep each step with its original photos and folders for the session. Switching folders, closing a tab or opening a copy’s destination leaves the history intact. After **Copy on Server** opens the destination, Undo can still set aside the verified copies and Redo can restore them. Keep the photographer in the current view.

**On a server,** keep history through a disconnect. If a file change cannot be undone or redone, explain why and keep that step in place. Never skip to an older step. After reconnecting, wait for the photographer to ask again. Require write access to the same archive under the original account. Check the original folders, files and any [unconfirmed result](#stop-at-the-first-failure) before making changes. Local arrangements work with read-only access.

Bind an Undo requested during a save to that job alone. If it fails without verified changes or does nothing, leave the older step untouched. Complete one reversal at a time. A layout change made during a save comes back first.

Refresh affected filters while preserving the photographer's place. Showing affected photos is a separate action. Identify irreversible effects before submission. Removing a remote publication, if supported, requires a separate command and cannot retract copies already received.

### Show progress and failure in one place

Show warnings in the status bar’s **Status Messages** area only. Use the photo or selection each window is editing. Show the active warning ahead of temporary feedback, even when Status Messages is hidden or the Light Table has no other status controls. Restore the saved layout when the warning clears. Clicking the text opens file details and recovery actions. Apply recovery to the photo or selection that raised the warning, even if the other window has focus. Keep the field, its position and keyboard focus steady when a warning arrives. Progress shows pending work. A checked blank still clears its field and hidden changes still require a decision.

A background problem belongs to Activity even when both review windows are closed. Update one issue per failed command, with file details underneath. One acknowledgment covers that issue. Keep unacknowledged issues across reopening and Log compaction. Acknowledging a problem does not retry a handoff, stop work or change a receipt.

Use the same compact status bar indicator in Contact Sheet and Preview. Show Ingest immediately. Suppress flashes from brief work. Use indeterminate progress while totals are unknown. For 220 files going to two destinations, 132 verified primary copies and 88 verified backup copies give **220 of 440 copied (50%)**. Label the units and the current phase. The activity queue distinguishes pending, running, stopping, stopped, successful and failed jobs. A job that has failed must no longer look like a transfer progressing toward completion. Show the [individual outcomes](#account-for-every-operation) on inspection. Activity and the Log use the same job status for live counts and Stop eligibility. Move and Open cannot reactivate a previous transfer.

- **Progress** opens a compact popover with active and queued jobs, the current step and separate destination counts. When a job can stop safely, give its row a **Stop** button. Name the job in hover help and VoiceOver. Disable the button while stopping. For a stopped Ingest, offer **Continue** here only. Closing the popover leaves the job running.
- **Failure** plays one macOS alert per failed job. Flag the Log in yellow with the unresolved count. One click shows the newest failure, operation, file, destination, failed step, cause and resulting state. **Show in Log** opens the job. Keep the warning across launches until the photographer clicks its **×**. Label this action “Acknowledge” for VoiceOver and hover help. Keep the files and Log entry intact.
- **Completion** plays one quiet chime for a fully successful Ingest. Other successes and user-requested stops stay silent. Progress, warnings and completion must never interrupt typing or move focus.

### Quit and update

**Quit.** Submit valid pending edits and wait for accepted saves. Warn separately about any unsaved or unconfirmed metadata and allow a return to the work. If local workspace, review or arrangement changes cannot be saved, offer Keep Working and Quit Anyway.

- During Batch Template or Move and Open, offer Keep Working and Finish and Quit. Both let the original command finish. For Move and Open, wait for the verified move and one macOS Open acknowledgment for the full set. Stay open on failure or uncertainty and report where the files are.
- While printing, offer Keep Working and Stop and Quit. Cancel an open settings panel without starting a print. Wait for a handoff already underway and preserve its receipt.
- On relaunch, start from the files. Restore preferences, shortcuts and saved reviews. Preserve unreadable settings before recovery. Unfinished text and pending writes belong to the previous session. A Log entry can explain what happened. It cannot supply a field value or trigger a write.

**Updates on Quit.** Only the GitHub build checks GitHub at launch and daily while running. Download stable updates in the background by default. Show status and the automatic download switch in **Settings → Review → Software Update**. **Check for Updates…** in the app menu or Command Bar opens that same section and checks without committing to a download. A manual download applies to the exact version and build shown. If this Mac has a saved Slug Server account, offer an upgrade that changes the major or minor version only after explaining that the server needs a matching upgrade. Leave server installations alone.

Verify the signed update and wait for the app to exit. Never request an immediate quit or relaunch. While preparing an update or with one ready, offer Keep Working and Finish and Quit during Export. Wait for the final receipt and Log entry even if the update becomes ready during Quit. Keep the usual save, transfer and cancellation choices. Turning off automatic checks leaves a prepared update in place. The Mac App Store build uses only App Store updates.

## Interface

### Choose the window by the task

- **Change the current view** when the photographer is still making the same decision. Compare adds a pinned reference to Preview. The arrows change the candidate.
- **Link windows** when seeing both helps. Contact Sheet shows order and relationships. Preview follows the same folder and focused image, even on another display. The Contact Sheet keeps the selection. Preview and Compare have no selection of their own.
- **Use an independent window** when the work has its own inputs or lifetime. Ingest needs sources and destinations. The Log can show yesterday’s job while the photographer works on today’s photos.

**Show the active window.** Use a flat toolbar with the standard macOS window corners and rounded control groups. Keep the toolbar distinct from the sidebars without casting a shadow on the photographs. In dark mode, keep the charcoal toolbar slightly lighter than the solid sidebars and Contact Sheet. Preview and its filmstrip share a deeper gray. Keep those surfaces steady and soften the controls when inactive. In light mode, keep the toolbar slightly darker than the softly shaded sidebars. The active Contact Sheet is white. Soften whites to neutral gray when the window loses focus, including in fields and utility windows. Leave warnings and progress legible in either window. Use a smaller change with Increase Contrast.

**Show where the keyboard works.** On the Contact Sheet, Light Table and Preview filmstrip, corners frame the focused image. Soften corners, selection gray, marks and filenames when the window is inactive or Folders has keyboard focus. Moving between panes leaves the sheet background alone. Tabbing into Caption keeps the corners at full strength and shows the insertion point and focus ring. Show the system selection color on the active keyboard row. Retain the selection in gray when focus moves away.

**Keep photographs constant.** Changing the active window, pane or photo must preserve the brightness and color of the image in the grid, during zoom, in the filmstrip, Preview, Compare, Light Table and on print paper. Keep toolbar shadows off the sheet and Preview. Give transparent pixels a stable backing. Apply focus effects only to controls, marks and surrounding surfaces.

### Decide what belongs in view

**Keep critical choices visible and frequent actions close at hand.** A photographer may change the backup destination once a month but must be able to check it on every card. Rating a frame should take one key. Set the slug, naming rule and caption template on the first card. For each subsequent card in the assignment, select the source, check the destinations and press Start.

| Frequency | Design the shortest path for this task |
| --- | --- |
| Per frame | Navigate, inspect focus, tag, rate and label with the photo in view. Keep Fit, 100% and marks available with Details closed. |
| Per card | Show source, primary destination, backup, naming example and Start together. Show enough of the path to distinguish two folders with the same name. |
| Per assignment | Keep the slug, template, caption and relevant overrides editable. Show the resolved name and distinguish a provisional example from a validated path. |
| Reusable choices | Save naming rules, metadata templates and export destinations. **E** opens Export with no destination selected. A [destination shortcut](export-extensions.md) selects a row. Press Return to confirm the selection. For a saved website, open only its validated HTTPS address. |
| During setup | Keep Creator Details, Edit Layout, pattern editors and shortcut configuration accessible without putting them in the routine Tab sequence. |

Use compact native Mac controls, aligned labels, resizable panes and Finder gestures. Keep the focused image visible during resizing. Keep field positions stable between photos and let Caption grow. Leave Preview clear for inspection.

Use text to identify a control, explain a consequence or resolve a problem. Remove redundant counts and instructions. Put the remedy beside the problem. Offer **Clear Filters** when filters hide every photo. If Start is blocked, reveal and focus the first invalid field. Use Undo for safely reversible actions. Reserve confirmations for consequential actions that cannot be undone. Name the action, its scope and the irreversible effect.

When captioning, keep the photograph and the chosen fields visible. A successful save leaves the edited value in place. Keep verification details in the Log. Disable Clear Log when the entire Log is empty. If filters hide entries, clearing still affects the entire Log and requires confirmation.

**Customize the status bar.** Start with **Progress** and **Folder Path** on the left. **Status Messages** and **Issues and Log** go on the right. Control-click the bar to show or hide individual items or choose **Show All Filters**. **View → Customize Status Bar…** opens a checklist above the live bar. Drag rows above the divider to align them left or below it to align them right. Changes apply immediately to this window. Keep warnings visible while editing. **Restore Defaults** resets only this window’s status bar.

**Tag Filter**, **Rating Filter** and **Color Label Filter** start hidden in both status bars, including saved layouts. Showing, hiding or moving a control preserves the current filters and the toolbar layout. A filter change in either bar updates both. Preserve the rating and color gestures when the toolbar is hidden. When a group no longer fits, show a button that opens the same controls and bring them back inline when space permits.

### Keep the keyboard with the work

Tab follows the photographer’s working sequence. Shift-Tab reverses it. Examples use the default shortcuts. Skip hidden, collapsed and unavailable fields, disclosure buttons and occasional setup controls. Use **Option-Tab** and **Shift-Option-Tab** for the Mac key view loop in Review and Ingest. Preserve text composition, menus, keyboard navigation and VoiceOver. Make focus visible. Provide natural pointer and trackpad interactions for selecting, comparing, arranging and customizing. Support Finder-style drag and drop, including drags to other apps and renaming in place.

| Context | Keyboard behavior |
| --- | --- |
| Contact Sheet and Preview | Cycle from Folders to photos to visible editable Details fields, including Batch Edit, in displayed order. Start in Folders when visible with navigable rows. Skip empty or closed Folders. While Find Commands is open, leave Tab to its controls. Follow the [sidebar rules](#browse-the-sidebar) when opening a folder. With photos focused, **I** focuses Caption. |
| Ingest | Move through Sources → Destinations → Slug → Template → assignment fields. Arrows highlight a row without changing checkmarks or announcing the row as selected. Space toggles it. The option to open setup on card insertion appears only in **Settings → Review → Ingest**. Transfers require **Start**. |
| Text editing | The active field handles typing, selection, Undo and Redo. Return starts a new line in Caption. Other fields keep their native Return behavior. Composition, completion and dialogs take precedence. Escape returns to the photo after resolving any batch edit or paste. |
| Paste Metadata | Focus **Apply** when a paste opens ready to write. Return or keypad Enter applies it, even immediately after **⇧⌘V**. After a click on a checkbox or field selection icon, focus Apply if enabled. Typing keeps focus in the editor. |

### Teach the app through the Command Bar

Open the Command Bar, [Find Commands](command-search.md), at launch with the search field focused. **⌘K** toggles it by default. Offer **Enter Creator Details** until configured, then lead with **Open Folder** and **Ingest**.

**Keep the window usable.** Present Find Commands inside the active Contact Sheet or Preview window, centered below the toolbar. Use the same interaction rules at launch. Keep the photographs at full brightness. Moving, resizing or tiling the window keeps the query and highlight in place.

- Focus the field as soon as it appears. Typing, Select All, copy, paste and text Undo stay in the query. Up and Down move the highlight. Return or a click runs an enabled result once, with the original targets.
- Escape, the assigned shortcut and the close button dismiss search in one step and restore the previous pane or field, including the insertion point. Leave selection, scroll position and unfinished edits alone. Text composition, shortcut recording and nested views get Escape first.
- An outside click closes search and reaches its original target once. With A and B selected and Export highlighted, clicking C focuses C and keeps A and B selected. Switching windows or apps dismisses search without pulling focus back.
- Other menu commands and their shortcuts retain their normal behavior. **⌘Q** and Quit from the app menu take the ordinary Quit path, including save, transfer, export and cancellation decisions. Dismissing search never executes the highlighted result.
- Search by task, shortcut, menu name, destination, application, protocol and familiar terms from other software. Rank exact command titles ahead of partial matches across all results. *Export Photos* should find the general Export window before Photoshop or PhotoShelter. Lightroom’s *Loupe* and Capture One’s *Viewer* find **Preview**. *Show picks* finds **Show Tagged**. Never map *Reject* to **Move to Trash**.
- Teach hidden actions directly. A search for *reorder fields* should explain that dragging field names in Details changes their order. Surface the parent folder, field layout, hidden fields and shortcut settings. Opening an export preset selects it for review. Sending requires a separate action.
- Show the active shortcut wherever it is taught, including results, menus, hover help and the printable guide. Offer shortcut editing on right-click where configurable. Explain why an unavailable action is disabled.
- After the welcome, rotate one relevant hint at a time in the empty search field. For example, “Drag across star filters to change several at once.” Hide it on the first keystroke. Keep search timing, ranking and Return behavior predictable.
- When nothing matches, Return alone stays in Find Commands. **Report Bug** offers the Log’s copy actions. **Copy Errors** copies retained errors across all jobs, newest first. **Copy Full Log** includes the app and macOS versions and all retained entries. **Open GitHub Issue** works with or without copying. Keep search text and diagnostics out of the link. Back or Escape restores the search.
- Hide file paths in both Report Bug copies before writing to the clipboard. Replace source, destination, backup and verified paths with `[path]`. Hide filenames repeated in messages and hide the entire text field when a path’s boundaries are unclear. Keep job IDs, failure codes and counts. Leave the clipboard alone if there are no errors to copy or redaction fails. Preserve the original paths in **Window → Log**, its copies and saved files.

Every command needs a search result in the appropriate context. Accept task phrases such as *fix the capture time* and terms such as *flag* or *collection* where an equivalent exists. Show the name used in Slug:. If there is no equivalent, explain the available action and its scope. Never substitute a destructive action for a familiar term.

After setup, teach the active shortcut for actions repeatedly chosen by name. Later, suggest a shortcut or a reusable sequence when it would save repeated work. Suggestions belong in the resting Command Bar and must leave focus alone. A suggestion never changes preferences or authorizes a delivery.

Follow macOS conventions for menu placement. Give each actionable icon a tooltip naming the action and any assigned shortcut. Explain every gesture and modifier-key variation in the related search entry, menu or tooltip. The photographer should be able to find the explanation while doing the task.

The Command Bar shows the highlighted result’s menu or control path and its active shortcut when available. Opening a control reveals it without changing its value or submitting the window. Preserve unfinished setup when returning to an open window. Carry the chosen command and its targets through dismissal. A change of focus cannot redirect or cancel an accepted Export. A change of selection leaves application commands such as Log and Settings available.

### Settings

**Keep Settings navigation in place.** Searching for *settings* in the Command Bar puts **Settings** first. Like Command-Comma, it opens the last pane used in this session. A named pane opens directly. Escape closes Settings and leaves the photo selection intact. An open dialog or shortcut recording gets Escape first.

The five panes share a window width so the toolbar stays put when switching tabs. Let the height fit each task. Use the same grouped form margins, headings and separators throughout. Put explanations and data credits below the controls they describe. In Creator Details, use the same Metadata inputs and spacing as the Details sidebar for one photo, with plain labels above the inputs and no checkboxes. Place the Edit Fields pencil at the right of the **Default Fields** heading. Keep that header and **Save Details** visible while the fields scroll. The pencil opens the shared layout editor on Creator Details and leaves the draft intact. Keep the shortcut set, search and file actions visible while scrolling commands.

Disable Reset Set when a shortcut set already matches its base.

### Location data

**Show what each location source adds.** In Location Data, use one fixed example for all three sources. Natural Earth supplies Massachusetts, USA. A match inside one Overture Maps city boundary adds **Cambridge**. Indent Geoapify under the city source. It can fill a missing city with a high-confidence online match only when offline lookup found none. Showing the example never reads a photo or sends coordinates.

**Fill missing place names from photo GPS on ingest** uses each photo’s own coordinates. In **Add Country…**, offer a manual choice and **Use My Location**. With permission, suggest the Mac’s current country using the bundled boundaries. A manual choice takes priority over a late location fix. Never send the Mac’s coordinates to the map provider or apply them to photographs.

**Download and Install** fetches the selected country’s city boundaries from Overture. Use the current release’s named land localities. Validate the completed pack and its country before publishing it. Stop, missing coverage and download failures leave existing packs intact. Keep prepared packs available by file and HTTPS link.

Keep country packs and key setup behind their controls. Turning off GPS collapses the sources and preserves the saved setup. A Command Bar link can reveal a hidden control without changing a preference. For first-time online setup, label the project key **Geoapify API key for reverse geocoding** and identify who receives the GPS coordinates before **Enable**. Keep the switch off until the photographer chooses Enable and the key saves successfully. Cancelling or saving a key separately leaves online lookup off.

## Slug Server

A server folder requires a live connection. Use the [usual folder controls](#open-and-browse-folders), [photo targets](#targets), [save choices](#where-edits-are-saved) and [job results](#jobs). Connecting adds no second set of review commands.

### Set up and pair

**Approve the share on the host.** Choose a folder and its volume. Never accept an unrelated replacement at the same path. Keep the installation, receipts and reversible changes outside the photographs. Report local folder permissions separately from live server access. Administer the share on the host. Photo access grants no general command or filesystem access.

**One Linux library** can cover several registered drives with one pairing and sidebar root. Keep the catalog read-only. Browse ordinary folders on each approved drive. A missing or replaced volume leaves the others usable. Keep destinations, history and recovery on their original drive. Never redirect a write to a different volume.

**Pair a Mac.** Exchange one setup line with the address, SSH port, account, verified host key and approved root, then one client public key. Show the pasted details as a read-only summary. Keep the fingerprint and FileVault guidance visible at minimum window size. Compare both fingerprints out of band. Distinguish shares under the same account by folder. Support manual setup, IPv6 and existing port 22 profiles. Keep trust separate by account and port. Authorize only Slug for that client. A repeat pairing leaves the original grant and unrelated entries alone.

### Connections and access

**Keep a healthy connection available** when switching shortcuts, opening a local folder or visiting another account. Only the active shortcut supplies photo actions and upload targets. Confirm the listing on return. A declined command leaves a healthy connection available. Disconnect works from the server root even during local review. Close the live tree in both windows and keep the shortcut. Reconnect to current folders. Quit closes connections.

**One session can write** to a share or library. Let other photographers review in read-only mode. Keep an idle review connected. When a connection drops, finish accepted work safely and release write access for the next photographer. The active read-only Contact Sheet automatically checks for write access. Keep Retry Write Access available. Enable changes only after a confirmed grant. Preserve selection, history and connection. Never replay an edit on handoff.

**Shared Linux archives.** New uploads and sidecars belong to the archive account. In shared archive mode, editing another owner’s file requires read and write access. Check every existing member that would change before writing the first one. Honor the selected save destinations. A sidecar-only save can leave a protected original alone. Browsing never changes ownership.

A replacement belongs to the archive account. Preserve the prior owner’s level of access. Undo restores the prior bytes and keeps shared ownership. Preserve existing access lists, restricted permissions, groups and user attributes on migrated files through Save, Undo and Redo. If access cannot be preserved, leave the file in place and name it in Activity. Preserve modification time and capture fields. A Linux replacement can change creation time. Never use that change as a capture date.

### Forget or revoke access

**Forget Server.** Use File → Add Server Folder or search for pairing or forgetting in the Command Bar to open the same dialog. Disconnect and resolve outstanding receipts first. Name the folder and confirm removing that account’s keys, trust settings, profile, shortcuts and saved previews and listings. Keep local previews, downloaded copies, other accounts and the archive.

**Revoke a lost Mac on the host.** Identify one grant by unique name or fingerprint. Let the current request finish and refuse the next. Unshare disables access and removes the installation’s managed keys even with the archive disconnected. Sharing again requires new pairings.

### Compatibility and updates

**Match the first two version numbers.** From 0.2.0 onward either computer can receive a patch first. For example, 0.2.7 and 0.2.0 work in either order. All patches in the series must understand the same commands and recovery records. Refuse unrecognized or incompatible versions before opening the archive. Show both versions and which computer needs an update. Keep shortcuts and outstanding jobs.

**Update while idle.** Use verified, signed releases for this host. **Check** flags potential shell access, privileged Docker access and Mac Remote Login permissions. **Status** reports the public update advisory unless offline. Update single folders manually. For a Linux library the operator can enable daily checks for a newer stable build in the same compatible series. Explain when the Mac apps need a coordinated upgrade.

Refuse an update while clients are connected, a writer is active or a save remains unfinished. Confirm all registered drives and keep a verified previous release for rollback. Check the installed programs and every mounted volume after activation. If a check fails, restore and verify the prior release. Preserve the approved folder, pairings, photographs and recovery records.

See [installing Slug Server](slug-server.md) for host requirements, qualification and rollback.

## Worked decisions

**New photographs arrive while the photographer captions frame 112.** Selecting frame 140 on arrival could direct the next edit to the wrong file (priorities 2 and 4). Adding frames silently and showing an arrival count both preserve the focused image. The count saves a scan of the grid (5). Show the count and the key for jumping to the newest frame (6). The extra indicator is justified despite the cost in space (7).

**A template will change 800 photographs.** A photographer who thought ten were selected could apply it to the wrong group (2). Display “Apply template to 800 photos” and the checked fields before Apply. Record the same scope in the activity queue. One Undo restores all 800 individual values (3). A second confirmation based solely on crossing a count threshold interrupts ordinary work (5). Resolve real conflicts, such as a hidden field about to be cleared, before Apply.

**A connection drops during a delivery of 200 photos.** The server confirmed 150. The connection failed during upload 151 and 49 never started. Report the job as **Failed**. Show 150 done, 0 failed, 1 uncertain and 49 unattempted (2). The connection failed before the result of upload 151 was known. Keep the confirmed uploads. Inspect the uncertain destination before offering another send. Leave caption entry alone (4). If the photographer asks to share the gallery, explain that 50 photographs are unconfirmed and leave the link unsent until the photographer decides. See [Stop at the first failure](#stop-at-the-first-failure).
