# Slug: Design Reference

**Current specification.** The [design philosophy](design-philosophy.md) sets the priorities. This reference describes how Slug: should behave, which part of the code owns each decision and how to test it. The [verification records](verification.md) document what has been tested.

[Decisions](#decisions) · [Interface](#interface) · [Interaction](#interaction) · [Targets](#targets) · [Metadata](#metadata) · [Jobs](#jobs) · [Code](#code) · [Verification](#verification)

## Decisions

### How a command runs

Follow [How a command works](design-philosophy.md#how-a-command-works). Use the [four questions](design-philosophy.md#making-a-hard-decision) when designing a command. They add no steps to the interface.

```mermaid
flowchart LR
    A[Understand] --> B[Execute]
```

**Understand.** Resolve the command once in its originating view. Keep the targets, field choices, order and destination as the photographer chooses them. Ask only for a missing decision or a [value the operation needs](#when-a-command-needs-metadata).

**Execute.** A selection change can finish immediately. For queued work, show the intended change immediately and let the worker run the accepted request in order. Trust the result. The worker [checks only what the operation cannot reliably report](#define-exactly-where-responsibility-ends). If work stops, use the recorded results to establish what changed and offer one safe Undo.

Move and Open completes the move before asking macOS to open the files. If opening fails, report the error and leave the completed move available to Undo. Every Export requires a photo selection. A website preset opens its saved HTTPS address. This handoff needs no photo preparation, upload or transfer slot.

The [action inventory](../output/Slug-Action-Rules.html) and [one-page flowchart](../output/pdf/Slug-Action-Flow.pdf) document an earlier design. The manifesto and this reference govern current decisions.

### Questions for review

Start with the photographer's task, the alternatives and the specific way each might fail. Include leaving the current behavior alone. Ask these questions in the order of the [seven priorities](design-philosophy.md#principles-in-order-of-priority). The first real difference decides between the options. Look for a design that avoids the conflict before accepting a cost.

| Priority | Question to answer | Evidence |
| --- | --- | --- |
| 1. [Protect the photographs and the archive](design-philosophy.md#1-protect-the-photographs-and-the-archive) | Which parts of the photograph does Slug: actually write? | [File and metadata checks](#protect-the-archive) |
| 2. [Do what was commanded](design-philosophy.md#2-do-what-was-commanded) | Which files and fields were requested? What counts as completion at each destination? | [Targets](#targets) and [outcomes](#account-for-every-operation) |
| 3. [Make changes reversible wherever possible](design-philosophy.md#3-make-changes-reversible-wherever-possible) | What would Undo restore after a partial failure or an outside edit? | [History and conflict checks](#undo-and-redo) |
| 4. [Protect attention and place](design-philosophy.md#4-protect-attention-and-place) | Where will the next keystroke land if a file arrives, a filter changes or a save fails? | [Focus and navigation checks](#keep-the-keyboard-with-the-work) |
| 5. [Minimize the time and effort of the whole assignment](design-philosophy.md#5-minimize-the-time-and-effort-of-the-whole-assignment) | How often is this repeated? Has the photographer already answered the question? | [Defaults](#remember-decisions-at-four-levels) and [measurements](#measure-a-whole-assignment) |
| 6. [Teach through the interface](design-philosophy.md#6-teach-through-the-interface) | How does someone from another application find the command or learn a hidden gesture? | [Find Commands](#teach-the-app-through-find-commands) |
| 7. [Keep the interface visually quiet](design-philosophy.md#7-keep-the-interface-visually-quiet) | What could disappear without hiding a consequence, removing a useful choice or making a control ambiguous? | [Window and control choices](#decide-what-belongs-in-view) |

### Worked decisions

**New photographs arrive while the photographer captions frame 112.** Selecting frame 140 on arrival could direct the next edit to the wrong file (priorities 2 and 4). Adding frames silently and showing an arrival count both preserve the current photo. The count saves a scan of the grid (5). Show the count and the key for jumping to the newest frame (6). The extra indicator is justified despite the cost in space (7). Test with a text selection and an unfinished caption.

**A template will change 800 photographs.** A photographer who thought ten were selected could apply it to the wrong group (2). Display “Apply template to 800 photos” and the checked fields before Apply. Record the same scope in the activity queue. Verify that one Undo restores all 800 individual values (3). A second confirmation based solely on crossing a count threshold interrupts ordinary work (5). Resolve real conflicts, such as a hidden field about to be cleared, before Apply.

**Rapid ratings expose a slow writer.** Writing a sidecar directly from the grid would bypass the selected embedding rules, verification and history (1–3). Keep immediate feedback in the UI. Measure the time to display the rating separately from the write backlog. Improve the shared writer and test rapid corrections through both the keyboard and the menu. See [Code](#code).

**A connection drops during a delivery of 200 photos.** The server confirmed 150. The connection failed during upload 151 and 49 never started. Report the job as **Failed**. Show 150 done, 0 failed, 1 uncertain and 49 unattempted (2). The connection failed before the result of upload 151 was known. Keep the confirmed uploads. Inspect the uncertain destination before offering another send. Leave caption entry alone (4). If the photographer asks to share the gallery, explain that 50 photographs are unconfirmed and leave the link unsent until the photographer decides. See [Stop at the first failure](#stop-at-the-first-failure).

For each significant feature change, [record the governing principle, expected behavior and regression test](development.md#reviewing-a-feature-change). For a new design decision, also describe the task, options and concrete risk that settled it. If the same priorities lead to incompatible answers, record the unresolved case and revise the philosophy explicitly.

## Interface

### One meaning for each cue

Use the [philosophy of interaction](design-philosophy.md#a-philosophy-of-interaction) as the standard for reviewing every view. The photographer should be able to point to the current photo, name the selected photos and predict the next command's target independently.

| Cue | Meaning | What stays put |
| --- | --- | --- |
| Full contrast | Which window is active | Switching windows preserves photograph color, brightness, marks, current photo and selection. |
| Active pane or insertion point | Where the next keystroke goes | Moving into Details preserves the current photo and selection. |
| Four corners | Current photo, selected or unselected | Browsing moves the corners without choosing photos. |
| Gray background | Selected for work in this view | Looking at a photo leaves the chosen group intact. |
| Tag symbol on a photo | Tagged for the Light Table | Untagging takes it off the table and preserves the photo, stars and color label. |
| Stars | Preference from one to five, with zero unrated | Rating a photo does not tag it or queue it for delivery. |
| Color swatch | Category or workflow stage | Applying a label never runs a file operation. |

**Show the active window.** Use full contrast in the active Contact Sheet or Preview. In the other window, soften the corners, selection gray, marks, filenames, toolbar and pane controls. Keep each cue legible and use a smaller change with Increase Contrast. Restore full contrast immediately on activation. Tabbing within a window keeps its contrast steady. Keep image pixels unchanged in the grid, filmstrip, Preview, Compare and Light Table. Keep progress and warnings visible in both windows.

**Keep the same gestures familiar.** Tab moves between work areas. With a thumbnail grid active, arrows browse, Space selects or deselects the current photo, Return inspects and Escape steps back from inspection. The filmstrip only navigates. T tags the [target photos](#targets) if any are untagged and untags them if all are tagged. An editor owns text input while it has keyboard focus. Display the configured shortcuts wherever they are taught.

**Put each answer in one place.** Hover identifies files and exceptions. Details describes the photograph. Filters decide what appears. Sorting decides its order. Progress shows work underway. The Log records what happened. A filter or sort never writes a mark.

**Check the complete sequence.** Start with three untagged photos in an unfiltered folder and Auto-advance off. Select A and B. Move the corners to C. Space twice should leave A and B selected and C current. Return should open C. Rate and tag C, then return to the sheet. C alone should have the new marks, C should be on the Light Table and Export should still offer A and B. Repeat with no selection. Inspection still works and Export stays unavailable.

The [interaction review](interaction-review.md) compares this standard with current behavior. It records exceptions and proposed changes separately from the rules below.

### Decide what belongs in view

**Keep critical choices visible and frequent actions close at hand.** A photographer may change the backup destination once a month but must be able to check it on every card. Rating a frame should take one key. Set the slug, naming rule and caption template on the first card. For each subsequent card in the assignment, select the source, check the destinations and press Start.

| Frequency | Design the shortest path for this task |
| --- | --- |
| Per frame | Navigate, inspect focus, tag, rate and label with the photo in view. Keep Fit, 100% and marks available with Details closed. |
| Per card | Show source, primary destination, backup, naming example and Start together. Show enough of the path to distinguish two folders with the same name. |
| Per assignment | Keep the slug, template, caption and relevant overrides editable. Show the resolved name and distinguish a provisional example from a validated path. |
| Reusable choices | Save naming rules, metadata templates and export destinations. **E** opens Export with no destination selected. A [destination shortcut](export-extensions.md) selects a row. Press Return to confirm the selection. For a saved website, open only its validated HTTPS address. Opening the page needs no file preparation or transfer slot. |
| During setup | Keep Creator Details, Edit Layout, pattern editors and shortcut configuration accessible without putting them in the routine Tab sequence. |

Use compact native Mac controls, aligned labels, resizable panes and Finder gestures. Keep the current photo visible during resizing. Keep field positions stable between photos and let Caption grow. Leave Preview clear for inspection. Zoom to Eye centers an eye at 100%.

Use text to identify a control, explain a consequence or resolve a problem. Remove redundant counts and instructions. Put the remedy beside the problem. Offer **Clear Filters** when filters hide every photo. If Start is blocked, reveal and focus the first invalid field. Use Undo for safely reversible actions. Reserve confirmations for consequential actions that cannot be undone. Name the action, its scope and the irreversible effect.

**Reuse decisions and disable empty commands.** When adding an [Ingest destination](../Sources/FrameReviewApp/Transfers/IngestDestinations.swift), reuse the saved name and position for the same folder. Refresh access and check it if a slot is free. Ask for a name only for a new folder. Disable **Reset Set** when a shortcut set already matches its base. Disable **Clear Log** when the entire log is empty. If filters hide entries, clearing still affects the entire log and requires confirmation.

During culling, keep the photograph, marks and focus controls in view. During captioning, keep the photograph and the fields the photographer has chosen visible. A successful save leaves the edited value in place. Keep verification details in the Log. When a full-resolution image is still loading, identify the lower-resolution preview so the photographer knows whether it can be used to judge focus.

### Choose the window by the task

- **Change the current view** when the photographer is still making the same decision. Compare adds a pinned reference to Preview. The arrows change the candidate.
- **Link windows** when seeing both helps. Contact Sheet shows order and relationships. Preview supports inspection of one frame. Both follow the same folder, current photo and selection, even on separate displays.
- **Use an independent window** when the work has its own inputs or lifetime. Ingest needs sources and destinations. The Log can show yesterday’s job while the photographer works on today’s photos.

## Interaction

### Keep the keyboard with the work

Tab follows the photographer’s working sequence. Shift-Tab reverses it. Examples use the default shortcuts. Skip hidden, collapsed and unavailable fields, disclosure buttons and occasional setup controls. Use **Option-Tab** and **Shift-Option-Tab** for the Mac key view loop in Review and Ingest. Preserve text composition, menus, keyboard navigation and VoiceOver. Make focus visible. Test the entire routine workflow with the keyboard. Provide natural pointer and trackpad interactions for selecting, comparing, arranging and customizing. Support Finder-style drag and drop, including drags to other apps and renaming in place.

| Context | Keyboard behavior |
| --- | --- |
| Contact Sheet and Preview | Cycle from Folders to photos to visible editable Details fields, including Batch Edit, in displayed order. Start in Folders when visible. Arrows and typing highlight a folder. Return opens it once. With photos focused, **I** focuses Caption. |
| Ingest | Move through Sources → Destinations → Slug → Template → assignment fields. Arrows highlight a row. Space toggles it. The option to open setup on card insertion appears only in **Settings → Review → Ingest**. Transfers require **Start**. |
| Text editing | The active field handles typing, selection, Undo and Redo. Return starts a new line in Caption. Other fields keep their native Return behavior. Composition, completion and dialogs take precedence. Escape returns to the photo after resolving any batch edit or paste. |
| Paste Metadata | Focus **Apply** when a paste opens ready to write. Return or keypad Enter applies it, even immediately after **⇧⌘V**. After a click on a checkbox or field selection icon, focus Apply if enabled. Typing keeps focus in the editor. |

**Contact Sheet focus and selection.** Four rounded corners frame the current photo and its filename, even when the photo is unselected. Use a soft white stroke in dark mode and dark gray in light mode. A gray background marks selected tiles and joins adjacent selections. Zoom leaves the selection unchanged. One current exception under review is that the corners follow the zoom target until zoom ends.

**Space** toggles the current thumbnail once per press in Contact Sheet and the Light Table overview. Keep the current photo, keyboard focus, the range anchor and every other photo’s selection unchanged. With **Show Selected** active in Contact Sheet, keep the deselected photo in place until another photo becomes current or the filter changes so a second press can select it again. The Light Table keeps every tagged photo visible. Its corners and gray backgrounds have the same meanings as on the sheet.

**Escape** clears the selection only when the Contact Sheet grid has keyboard focus and there is nothing to dismiss. A field, dialog, drag, folder shelf, Activity or Find gets the first press. Holding Escape never performs the next action. **Edit → Deselect Photos** (⌘D by default) and Escape use the same command. Clear the gray backgrounds and range anchor. Keep the corners on the current photo, even in **Show Selected**, so the next mark can apply to that photo.

**Return** or **keypad Enter** inspects the photo inside the corners. Contact Sheet opens single-photo Preview. The Light Table opens the current photo at 100% and Escape restores the arrangement. Preserve the full selection, including an empty selection. With no current photo, leave the view alone.

**Resolve a batch edit or paste before leaving.** Move freely between fields. **Apply** and **Save Metadata** (⌘S by default) write the checked fields immediately without asking for confirmation. If the photographer leaves while that save is running, wait quietly for the result.

Ask only when the photographer leaves with unapplied changes. This includes leaving the editor, browsing, inspecting, changing the selection, switching review windows or folders, closing or quitting. Keep the original targets and the requested destination together. Show one [decision](../Sources/FrameReviewApp/Metadata/MetadataDeparturePrompt.swift) in the originating window.

- Offer only **Apply** and **Discard**. Make **Apply to 2 Photos** the default, using the actual count. For one photo, also name the file in the message. Return confirms Apply only once the dialog is visible.
- **Discard** drops the proposed changes and continues without writing. Escape never discards an edit. If Apply is unavailable, explain why and let Escape return to the original edit for correction.
- Continue the requested action once, after a successful save or Discard. On failure, stay with the original photos and retain the edit for correction. Direct edits to one photo still autosave. Reusable templates keep their own controls.

**Keep a paste on the same photo.** A tag, star rating or color label saves independently. Leave the proposed fields and checks in place. Apply may follow a queued mark immediately. Carry forward the metadata version only when Slug made the intervening change. [Project the filters](../Sources/FrameReviewApp/Metadata/WorkspaceSelectionMetadata.swift) with the current photo included even if it is unselected. Ask before a mark or filter takes the photographer away from that photo or changes the editing selection. Keep quiet if both stay in place.

**Auto-advance.** When enabled, always advance immediately after a rating or tag. Use the order visible at the keystroke. Identify both the marked photo and its successor before a filter or sort can change the order. A later save, refresh or failure must never advance again or move focus back.

**Save & Next.** Pressing **⌘]** on frame 37 submits its draft and immediately focuses the same field on the next eligible frame. If frame 37 fails to save, keep its draft and report the failure. Leave the cursor and new text on frame 38 untouched. Save & Previous (**⌘[**) follows the same rule in reverse.

**Background changes.** Preserve the current photograph, selection, scroll position, keyboard focus, insertion point and uncommitted text. With Auto-advance off, let the photographer finish inspecting a frame that their edit has just filtered out. Apply the filter when they move on. With Auto-advance on, the move at the keystroke takes precedence. Neither the next file arrival nor a background refresh may cause a second move.

If a file changes in another app during captioning, keep the draft and its source version. At submission, identify the conflict and show the current and proposed values. Preserve the newer file while the photographer decides.

### Teach the app through Find Commands

Open the Command Bar, [Find Commands](command-search.md), at launch with the search field focused. **⌘K** toggles it by default. Offer **Enter Creator Details** until configured, then lead with **Open Folder** and **Ingest**.

- Search by task, shortcut, menu name, destination, application, protocol and familiar terms from other software. Rank exact command titles ahead of partial matches across all results. *Export Photos* should find the general Export window before Photoshop or PhotoShelter. Lightroom’s *Loupe* and Capture One’s *Viewer* find **Preview**. *Show picks* finds **Show Tagged**. Never map *Reject* to **Move to Trash**.
- Teach hidden actions directly. A search for *reorder fields* should explain that dragging field names in Details changes their order. Surface the parent folder, field layout, hidden fields and shortcut settings. Opening an export preset selects it for review. Sending requires a separate action.
- Show the active shortcut wherever it is taught, including results, menus, hover help and the printable guide. Offer shortcut editing on right-click where configurable. Explain why an unavailable action is disabled.
- After the welcome, rotate one relevant hint at a time in the empty search field. For example, “Drag across star filters to change several at once.” Hide it on the first keystroke. Keep search timing, ranking and Return behavior predictable.

Every command needs a search result in the appropriate context. Accept task phrases such as *fix the capture time* and terms such as *flag* or *collection* where an equivalent exists. Show the name used in Slug:. If there is no equivalent, explain the available action and its scope. Never substitute a destructive action for a familiar term.

After setup, teach the active shortcut for actions repeatedly chosen by name. Later, suggest a shortcut or a reusable sequence when it would save repeated work. Suggestions belong in the resting Command Bar and must leave focus alone. A suggestion never changes preferences or authorizes a delivery.

Follow macOS conventions for menu placement. Give each actionable icon a tooltip naming the action and any assigned shortcut. Explain every gesture and modifier-key variation in the related search entry, menu or tooltip. The photographer should be able to find the explanation while doing the task.

The Command Bar shows the highlighted result’s menu or control path and its active shortcut when available. Opening a control reveals it without changing its value or submitting the window. Preserve unfinished setup when returning to an open window. Carry the chosen command and its targets through dismissal. A change of focus cannot redirect or cancel an accepted Export. A change of selection leaves application commands such as Log and Settings available.

## Targets

**Resolve the target in the window where the command began.** Keyboard focus routes input. The current photo identifies the frame under inspection. Selection identifies the photographs the photographer chose. Tags determine Light Table membership. A filter changes which photos appear. A sort changes their order.

The table retains the existing rules for filtering, Copy Photos and Print. The [interaction review](interaction-review.md#protect-the-command-target) proposes changes to those rules.

| Command or view | Target |
| --- | --- |
| Contact Sheet marks | Use the selected photos in the current results. With none selected, tag, rate or label the photo inside the corners. With neither a selection nor a current photo, disable marks. Keyboard, toolbar, Details and Command Bar use the same rule. |
| Contact Sheet metadata | With nothing selected, edit or paste into the current photo without selecting it. Direct edits autosave. A paste still needs Apply. With two or more selected photos, Details edits the selected group even when the corners move elsewhere. |
| Contact Sheet selection | Scrolling preserves selection. Filtering a photo out removes it from the selection and clears its range anchor. If Preview holds it on screen, do this when the photographer moves away. Preserve independent Light Table picks. |
| Preview and Compare marks | Only the displayed candidate. Protect the pinned reference and any frame that has yet to appear. Rating one photo leaves an explicit export selection intact. |
| Light Table marks | The selection on the table, or the single photo being inspected. The table contains the folder’s tagged photos independently of Contact Sheet filters. |
| Context menu | Opening the menu preserves the current selection. Respect the clicked photo and the stated scope. A selected photo can represent its group. A click on an unselected photo must never redirect an action to an unrelated group. |
| Filmstrip | Navigate without changing selection or its anchor. Preserve an empty selection, a single photo or a group through Preview, Compare, auto-advance and window changes. |
| Select All and Deselect Photos | Use the results of the window that received the command, including when the other window is empty. Disable both while the filmstrip has focus. Preserve native text selection in a field. Name broader actions explicitly. **Untag All** includes filtered photos in the active folder. |
| Copy and Reveal in Finder | Use the selection in Contact Sheet and Light Table. Use the displayed candidate in Preview and Compare. Copy offers Finder all companion files and text editors one primary filename per capture in display order. A later clipboard change takes precedence. |
| Export | Use the selected photographs in the originating view, in display order. Require at least one selected photograph for every destination, including websites. Focus and a pinned reference never add, remove or substitute a photograph. In a context menu on an unselected photo, keep Export unavailable. Preserve the chosen selection through Command Bar dismissal and setup. |
| Rename and Move to Trash | Require a selection among thumbnails. When inspecting B, act on B alone even if B belongs to a larger selection. An explicit context menu on an unselected thumbnail acts on that photo alone. |
| Copy Photos and Print | In Preview and Compare, use the selection if it includes the displayed candidate. Otherwise use that candidate alone. Keep the chosen targets in order through setup. |
| Drag from Slug: | A selected thumbnail represents the group. The Preview filename represents the displayed capture alone. Resolve current companions at the drop inside Slug: and before giving URLs to another app. |
| Drag from Finder | Keep the exact ordered files for both Copy and Move. A folder dropped on a Contact Sheet opens it. A file drop into the open folder can include any regular file. Display only recognized photo groups. |
| Folder copy or Duplicate Folder | Wait for earlier saves under the source. Verify the whole tree, including empty directories, hidden files and non-photo files. Reject links or unsupported entries before publishing the folder. |
| Batch Edit | Follow the originating selection while preparing the edit. Show the affected count. Freeze the actual members and field decisions at Apply. |

For a new export, name the count from the same selection the command will use. With A and B selected and C current, **Export 2 Selected Photos…** applies in either window. If Export opens on eight photos and the photographer selects eight different photos, Export still refers to the original eight. Use the eight original targets when the job runs.

**From Finder.** Follow [Finder's conventions](https://support.apple.com/guide/mac-help/mh26885/mac). Move on the same volume when offered. Copy between volumes. Option requests Copy and Command requests Move. Respect the source's offered operations and reject an unavailable explicit choice. The [drop planner](../Sources/FrameReviewCore/PhotoDropPlan.swift) groups the explicit files off the main thread. Never enumerate neighbors to enlarge the source list. A Move leaves files already at the destination in place. Copy staged files without removing any originals. Check for unsafe associations at the destination. Resolve actual naming conflicts before writing. Retain the files' names, bytes, permissions, Finder metadata and resource forks. Use the exact file locations for Undo and Redo. Leave marks and drafts with any remaining photograph. Older jobs without an explicit file scope retain their original meaning.

**From Slug:** Clipboard Copy, drag, Duplicate, Rename, Move, Move and Open, Copy Photos and photo Trash keep the ordered photographs fixed. Resolve matching XMP and ACR files once earlier saves finish. Honor explicit component choices. Check the complete group and destination for replaced originals, missing confirmed members, ambiguity and unexpected collisions. Copy the planned files once. A finished copy needs no further scan of the source folder. Keep a single stem across renamed companions. Verify every destination before retiring any source.

**Move to Trash.** With a clear photo scope, act immediately and offer Undo. Ask only for an unresolved choice, such as the disposition of a draft. Check the entire group before the first change. Record real macOS Trash locations. Never fall back to permanent deletion. Folder commands act on the complete directory, including hidden items and other files.

Resolve an “all” command to stable capture and file identities at the moment of submission. A list position or a live filter cannot identify those files later. Subsequent arrivals require their own command or an explicit rule covering future arrivals. Pass the resolved identifiers to the worker. Keep an association with the originating command through a rename.

## Metadata

### Remember decisions at four levels

| Level | Example | Effect of an override |
| --- | --- | --- |
| Application | Creator Details, copyright pattern, preferred editor, shortcuts and metadata settings | Supplies defaults wherever they apply. A client template must respect the configured read and write rules. |
| Client conventions | An ordinary template for credit, usage terms and naming, plus a separately chosen destination | Editing a template affects future uses. Updating existing photographs requires a command. |
| Assignment | Slug, event, location, working folders, caption template and an approved camera clock offset | Reuse these decisions on subsequent cards. Resolve the slug in both the filename and folder patterns. |
| Photograph | Individual caption, credit correction, names, tag, color or rating | An override on one photograph leaves the assignment, client and application values alone. |

When filling in a form, use the most specific applicable decision. A missing value permits inheritance. An explicit clear prevents it, even when GPS or another automatic source could supply a value. Resetting an override permits inheritance again. An unreadable source is unknown. The checked fields determine what the command writes. The order used to read metadata already stored in files is defined [below](#make-the-edit-portable-and-explicit).

**Example.** A client's template specifies a credit. An assignment overrides it. One photograph has a corrected credit and a second has been deliberately cleared. A third inherits the assignment credit. Changing the template must leave all three saved photographs alone. Test this across save, close and reopen.

Resolve variables per capture. Fill a missing location from GPS only if enabled. Never borrow the previous photo's location. If the camera time conflicts with the location and no offset has been set, flag the disagreement.

Keep the existing slug and template choices across cards. These four levels describe decisions made through the existing settings, templates, slug and photo edits. A delivery preset can prepare a destination or a link. Sending requires an explicit command. Display the scope before submission. A template or previous send grants no authority to send again.

A protocol 2 plugin can request the Ingest slug and template name. Pass each value only with a saved field grant and matching, verified file revisions that agree on it. Keep these choices separate from the destination’s client text and IPTC job identifier. An unavailable value is omitted.

### When a command needs metadata

**Metadata is optional unless required by the chosen operation.**

Slug: maintains no client-specific list of required fields. If a command needs missing metadata, explain which photographs are affected, what is missing and why it is needed. Preserve the photographer’s setup so they can correct it and continue.

A blank caption needs no warning. Permission to share a field with a plugin leaves that field optional unless the operation needs it.

Suppose the destination is `Editorial/{jobid}` and two selected photos lack a Job ID. Pause before sending any photographs. Keep the selection, destination and options intact.

> IMG_0142.jpg and IMG_0147.jpg are missing Job ID. Enter a Job ID to name the destination folder, or change the folder pattern.

Use a Job ID supplied here for this export only. Leave the original metadata alone.

### Make the edit portable and explicit

Cull in place. Opening, selecting or filtering a photo leaves its files where they are. Each Contact Sheet thumbnail represents one **Photo**. Use **RAW**, **Developed Image** and **XMP Sidecar** in Metadata settings. A JPEG from a camera and a TIFF from an editor are both developed images. Format-specific actions such as importing metadata from a paired JPEG still name the format.

**Show files and exceptions on hover.** Contact Sheet, Light Table and the Preview filmstrip share [one layout](../Sources/FrameReviewApp/Review/PhotoToolTip.swift). Lead with the formats and total size. Give each file its full, case-preserved name and emphasize the extension. For a group, show the file count and align each size beside its name. Include the relative folder when browsing subfolders.

Separate restrictions and current save problems from the file list. Explain the consequence. A TIFF protected by Content Credentials names the XMP Sidecar that the first save will create. Count that sidecar only once it exists. The [hover panel](../Sources/FrameReviewApp/Review/PhotoHoverSurface.swift) uses the current folder scan and save status, takes no focus and lets clicks and keystrokes pass through.

[CaptureGroup](../Sources/FrameReviewMetadata/CaptureGroup.swift) assigns files to photos. [PhotoLibrary](../Sources/FrameReviewCore/PhotoLibrary.swift) uses those assignments for scans, refreshes and publication checks. An unambiguous RAW and same-name camera JPEG form one photo. A developed image can stand alone. Each additional developed image can be current or selected independently and has its own marks, captions, history and companions.

| Files sharing a name | Photos and default metadata destinations |
|---|---|
| `Frame.NEF` | One photo. Save to `Frame.xmp`. |
| `Frame.NEF`, `Frame.jpg` | One photo. Save to `Frame.xmp` and embed in the JPEG. |
| `Frame.jpg`, `Frame.tif` | Two photos. Embed separately. Leave an unassigned `Frame.xmp` alone. |
| `Frame.NEF`, `Frame.tif` | Two photos. The RAW owns `Frame.xmp`. The TIFF owns its embedded metadata. |
| `Frame.NEF`, `Frame.jpg`, `Frame.tif`, `Frame.HEIC` | Three photos. Keep XMP and ACR with the camera pair. The TIFF and HEIC each own their metadata. |

**Give each sidecar one owner.** A developed image’s dedicated XMP keeps its entire filename, including the extension. An existing `Frame.jpg.xmp` identifies an independent JPEG. Preserve an existing unambiguous stem-only XMP for a lone photo when there is no dedicated sidecar. Resolve conflicting pairings or a voice memo with no clear owner before operating on the files. Carry only the chosen photo’s companions through copy, move, rename, export, Trash and Undo. Renaming `Frame.TIFF` to `Proof.TIFF` also renames `Frame.TIFF.xmp` to `Proof.TIFF.xmp`. Respect explicit file choices. Copy Photos preserves the chosen bytes.

**Choose storage by capability.** [CaptureProjectionTargets](../Sources/FrameReviewCore/CaptureProjectionTargets.swift) resolves the selected destinations for each photo. XMP Sidecar and Developed Image are on by default. Embed in standalone JPEGs and ordinary classic TIFFs up to 512 MiB. Synchronize edited fields to an existing owned XMP when enabled. Do not create a redundant XMP. A TIFF with Content Credentials always uses its own `Frame.tif.xmp`, including beside a JPEG. Leave the protected original unchanged. Developed formats without an embedding writer, such as HEIC and PNG, use their own XMP. For images requiring a sidecar, read its fields first even under a custom order so saved edits and explicit clears remain visible. Missing fields can still come from the original.

Use one metadata pipeline for tags, ratings, colors, captions, templates, pastes, Ingest and embedding. “Rate five” writes a mark. “Show five stars” changes a filter. “Sort by rating” changes display order.

- **Read each field independently.** The default order is **XMP Sidecar → Developed Image → RAW**. Only consult files belonging to this photo. A missing field falls through. An explicit clear ends the search. An unreadable value is unknown. Never convert it to zero, false or blank.
- **Write the requested fields.** For a fresh rating, tag or label, use the file opened by the writer and record the previous value for Undo. The Contact Sheet’s cached marks are for display. A draft, a reviewed edit and Undo depend on earlier values. Keep those values with that work. If a draft conflicts with the saved text, preserve both. A prepared replacement belongs only to the file it was built from.
- **Choose write destinations independently of read order.** Write only the requested fields to all required destinations for that capture. Preserve unrelated metadata, image data and camera settings. Validate existing IPTC subject codes only when editing those codes. Check that a higher-priority source will not mask the edit on the next read.
- **Apply the RAW setting to supported formats.** With XMP and RAW selected, save the sidecar and embed in supported RAW formats. Leave other RAW originals alone. Without XMP, a requested RAW write requires a writer for that format.
- **Reject an unsupported required write before publication.** If a required writer rejects a malformed or unsupported layout, stop before writing any file. The photographer can choose a separate sidecar-only operation.

### Protect the archive

- Preserve the original image data byte for byte during metadata writes. Preserve unknown fields, other applications' private data and unrelated language variants. Update linked representations of the edited fields only. A rating leaves an existing disagreement between an IPTC caption and an XMP caption untouched. Only an explicit request to embed saved fields can synchronize them all.
- Read recognized variations from other applications. Where conventions conflict with an open standard, follow the standard. In compatibility tests, reopen the saved photograph and any required sidecar with an independent reader. A portable caption, keyword, rating or credit must remain available outside the app's database.
- Check the complete naming plan for collisions, including companion files. Use only a collision rule chosen by the photographer and report its effect. If the plan cannot be resolved safely, stop before writing. A move or rename must account for each companion's actual location.

### Separate visibility, intent and defaults

Use one field library with independent layouts for Details, Batch Edit, Paste Metadata and Ingest. Default fields appear in the form. Extended fields remain available under a disclosure. Hidden fields stay out of the form. Creator Details has shown and hidden lists.

**Placement determines what the photographer sees. A checkmark determines what the job writes.** Collapsing Extended keeps its checked fields active. In Paste Metadata, keep every checked Extended field visible and in Tab order. Show each editor once. If a template or paste would change a Hidden field, require an explicit choice to include or omit that change before Apply.

| Situation | Rule |
| --- | --- |
| One photo | Autosave direct edits. Write a suggested credit only when the photographer accepts or edits it. Preserve an unsaved draft against its original file version. |
| A group | Preserve mixed values until explicitly replaced or cleared. Editing a field checks it. Apply writes checked fields only. Show the affected count. |
| Copy Metadata | **⇧⌘C** takes a snapshot of all editorial fields, including valid edits. Leave tags, ratings and colors alone. Choose fields at paste time. |
| Paste Metadata | **⇧⌘V** stages a [draft](../Sources/FrameReviewApp/Metadata/EditorialMetadataDraft.swift) in Details for one photo or a selection. Start the first paste unchecked. Gray out unchecked fields and keep them editable. Editing checks a field. Unchecking preserves its proposed value. Mark checked blanks **Will clear**. Enable **Apply** only with at least one checked field, valid values and all hidden changes resolved. An untouched paste with nothing checked can be dismissed quietly. |
| Choose fields | Use three [icon buttons](../Sources/FrameReviewApp/Metadata/SelectionMetadataInspector.swift) with tooltips. **Check All** includes blanks. **Check Populated Fields** replaces the checks using current values, including typed edits. Both include collapsed Extended fields and skip Hidden fields. Automatic checks treat whitespace alone as empty. **Uncheck All** removes every check. Keep Copy, Paste and Undo in the menus and keyboard shortcuts. Label the footer buttons **Discard** and **Apply** for any photo count. Keep the count in the departure dialog. |
| Repeat paste | Remember field names from the last applied paste. Each [new copy](../Sources/FrameReviewApp/Metadata/WorkspaceEditorialClipboard.swift) automatically unchecks blank fields, even when copying the same photo again. Checking a blank explicitly clears that field and can repeat only with that copy. Discard and ordinary batch edits leave remembered choices unchanged. |
| Ingest and templates | Restore the last assignment. Fill unspecified values from Creator Details. Loading a template replaces assignment field rules. Later manual edits take precedence. Resolve variables per capture. Use GPS for missing locations when enabled and available. Save only checked rules to a template. Change shared defaults only in Settings. |
| Writing during Ingest | Apply every checked field to the ingested copy. A checked default replaces an existing value or a deliberate blank in the incoming file. A checked blank clears the field. An unchecked field preserves the incoming value. Leave the source files untouched. |

## Jobs

A **command** is the photographer's request, however it was issued. Its **scope** identifies the photos, files, fields and destinations involved. A **job** carries out a command that needs background work. Its **operations** are individual changes or transfers. One job can fail even when many of its operations succeeded.

Ingest and Export can run together in either order when their files and destinations are independent. Ingest releases verified destination groups as each becomes ready to review. A plugin export reserves the source groups and the entire chosen output folder until it settles, even after the picker closes. A journal count by itself cannot establish which files are still in use.

Show the eligible count and exclusions for Copy Photos and Export before acceptance. Every accepted output is required. A byte copy needs the selected files and byte comparison. A transformation also needs its metadata inputs, settings and preservation checks. Limit export checks to the files, naming and grouping values, disclosed metadata and embedding decisions used. Check unresolved writes that affect the result. A verified correction clears the failed fields. Changing tabs, refreshing the inspector or editing an unrelated field cannot clear a failure. An accepted job keeps its original scope after the tab closes. A newer clipboard change wins over a delayed gallery link.

### One command has one outcome

Process each queue in acceptance order. A command finishes, fails or stops before the next starts. Keep accepting edits and showing them immediately. Single and batch metadata edits use the same queue, even across different photos. If a caption is waiting for its autosave timer, submit it immediately when the photographer chooses Rename or Export for that photo. The next command uses the saved result. Independent workers still protect files already in use. A later command that relies on a failed result cannot treat it as complete.

Applying a caption to twelve photos is one job. If eleven verify and the twelfth fails, report a failed job with eleven verified changes. Offer Undo for the eleven changes if their file versions still match.

**Understand.** Keep the chosen targets, order, changes and destinations. Assign one job ID at acceptance and use it for progress, the Log and the result. Reserve the command’s place in Undo when applicable. Waiting in the queue requires no extra file snapshot or comparison.

**Execute.** At the front of the queue, open the inputs and check the requirements of the requested operation. Resolve real obstacles such as missing companions, permission problems, unsupported writes and naming collisions before changing files. Keep the information needed for Undo. Stage changes where possible. Before removing an original, establish that its destination copy is complete.

Report one result for the command. Count a metadata edit as complete when all required writes for that photo succeed. Count each required copy at each destination separately. Keep individual file and group results under the job so the photographer can account for the whole request.

Closing a tab dismisses an unanswered confirmation. Accepted saves and embedding jobs retain their file access, keep their place in Undo and continue after the tab closes. Keep their photos reserved until the work settles. Use Stop to interrupt embedding.

**Folder operations.** Copy, Duplicate, Move, Rename, Trash, Undo and Redo use the [folder worker](../Sources/FrameReviewCore/FolderJob.swift). Record the ordered targets before starting, then record the proof for each folder before changing its public name. Finder supplies the actual Trash path. When it is unknown, leave the outcome uncertain. After interruption, inspect the recorded parents, identities and copied tree. Never infer success from a matching name. Only verified receipts enter one Undo step. Keep recovery evidence until the Log records the outcome.

### Account for every operation

Use these outcomes for each requested change at each destination. Use the worker’s existing results and receipts. If work is interrupted, inspect only unresolved operations. A failure after a file was written can leave that file in place.

| Outcome | Evidence | Example |
| --- | --- | --- |
| Verified | The worker established completion using the result required by the command. | macOS returned the Trash location, or a destination copy matched the source. |
| Failed | A known error prevented the requested result or a check proved it incorrect. | The destination rejected a write, or a copy failed its checksum. Record any file actually present. |
| Uncertain | Work began but the result cannot be established. | A network volume disconnected before readback. |
| Unattempted | The operation never started. | The job stopped before copying the next file. |

Count every requested operation once. If an attempted write leaves no reliable evidence of success or failure, mark it uncertain. Report the cause of the job failure separately from these counts. A failed preflight may leave every operation unattempted.

**Feedback and verification.** Display the intended edit immediately. The editor keeps unfinished text. The metadata writer reports one result for the command, including the outcome for each required file. A late result must never replace a newer edit. Omit per-field source labels and save confirmations. If verification fails, show the known file contents separately from the draft. If readback is impossible, identify the current state as unknown.

### Stop at the first failure

**Stop scheduling work for the affected job. Finish or safely interrupt each operation already in progress. Preserve published changes.** A failure and an explicit Stop follow the same rule for copies, metadata edits, embedding, renames, moves, Trash, Undo and Redo. Record Failed and Stopped separately. Neither is success.

- Keep published files and metadata in place, including individual members of incomplete captures. Discard only private, unpublished temporary files the job can safely identify. Retain unresolved drafts.
- Protect later edits and replacement files. Block dependent work whose inputs are uncertain. Let unrelated jobs continue. Record the actual results of operations still in progress when the stop was requested.
- Never retry, skip ahead, automatically reverse changes or continue an interrupted job on reconnect or relaunch. Keep recorded results available in the Log. A new attempt requires a new command. A fresh Copy Photos request may count an existing file only after independently verifying it against the new request.

Report and log a failure as soon as it is known, then update the same job as outstanding operations settle. For a card with 500 files the summary might read “Card removed. 212 done, 1 uncertain, 287 unattempted.” Let the photographer inspect the files in each outcome. A new command on a subset must show its exact targets and revalidate their current state. If an action depends on the missing result, show the conflict at that action. Examples include ejecting a card before its backup verifies, sharing an incomplete gallery and quitting with unverified work.

**Interrupted Ingest.** Record a deliberate Stop as Stopped and a known error as Failed. If the app closed before recording either outcome, report Interrupted. Keep the original job and its acknowledgment across launches. Release folder restrictions for complete, verified captures and untouched destinations. Protect split companions, changed files and uncertain outputs until their state can be established.

**Continuing a stopped Ingest.** In Contact Sheet and Preview, open Activity and click **Stop**. When the worker has stopped with work remaining, the same row offers **Continue**. Keep that choice across launches until another Ingest starts. Opening or canceling setup, copying photos and renaming files leave it available. The Log shows results and can reconnect folders. Only **Continue** starts another attempt with the original plan.

Use the recorded captures, names, numbers, prepared metadata and original working and backup folders. Check the sources, folder identities and every existing output before writing. Reuse exact matches and restore missing files. A changed file or unavailable folder blocks the attempt. Record each attempt separately. Undo applies only to files that attempt published. Release a split capture’s protection only after verifying the same sources and companions at the same destination and role.

**New Incremental Ingest.** Apply the current settings even in a previously used folder. Skip successfully ingested captures by their source receipts across destinations. For the remaining captures, reuse exact files, fill missing companions and reserve one common numbered suffix across destinations when a name conflicts.

**Metadata commands.** Direct edits, marks, Batch Edit, Paste Metadata, templates and paired JPEG imports share one [queue](../Sources/FrameReviewApp/Metadata/MetadataSaveCoordinator.swift), [batch worker](../Sources/FrameReviewCore/MetadataBatch.swift) and [capture writer](../Sources/FrameReviewCore/CaptureMetadataWriter.swift). Validate a separate preview at Apply. An edit planned inside the queue goes directly to the writer’s publication checks.

The editor owns fields still being typed. Submission gives the command its own ID, fields, clears, photos and destination settings. Each completion advances the verified values while preserving later edits. Repeating an earlier caption is a new edit. A caption correction leaves tags and colors alone. Explicit Tag and Untag ask the writer to check every selected destination, even when the current display already agrees.

**Partial saves.** If a direct edit reaches XMP but fails to reach the JPEG, another field can still autosave when the files are safe to use. With no new typing, **Save Metadata** (⌘S) can retry the outstanding image edit in this session. Use the recorded fields and remaining images, check the sidecar version and original files, and leave verified destinations alone. Never retry as a side effect of navigation, Quit or relaunch.

Apply continues a pending departure only when the whole requested save succeeds. Open in Preview waits for accepted changes to the image it will open. A sidecar-only edit can proceed independently. A failed or unconfirmed image write blocks the handoff until corrected.

If the sidecar saves and the JPEG fails, keep the sidecar in Undo. If the JPEG was exchanged but cannot be checked, identify that file as uncertain. Once the writer verifies the requested fields in every required file, the save has succeeded. Update those fields on the editor’s existing baseline, preserving values inherited from other sources and any newer typing. A later display read cannot change the save result.

**[Start each session from the files](design-philosophy.md#start-each-session-from-the-files).** Closing a tab keeps accepted saves running. On Quit, submit valid pending edits and wait for the queue to finish. If any metadata remains unsaved or unconfirmed, warn before quitting and let the photographer return to the work. Keep unfinished text and pending writes in memory for this session only. On relaunch, read the images and sidecars normally. A past Log entry can explain what happened but cannot supply a field value or trigger a write.

**Embed Saved Metadata.** The [embedding worker](../Sources/FrameReviewCore/SavedMetadataEmbedding.swift) checks a selection for unsupported members before publishing any image. For a single image the writer can check and render in one pass. A verified image resolves only the outstanding fields supplied by the saved sidecar. Stop during the last exchange still means Stopped.

**Rename and Copy Photos.** Reserve the job ID and Undo position on submission, before waiting for earlier edits. An inline filename is the complete instruction. Resolve companions after those edits and run the same file worker as a reviewed rename. Opening Ingest in the meantime leaves both commands intact.

**Export.** Reserve the chosen files while earlier saves settle, including when opening originals in another application. The [export worker](../Sources/FrameReviewCore/ExportBatch.swift) prepares every destination before sending the first group. Use the parent ID for progress, Stop, the Log and the result. Keep each plugin receipt under its own identifier. Copy links automatically only after the whole command succeeds and only if the clipboard is unchanged.

**Quit during Move and Open.** Offer **Keep Working** and **Finish and Quit**. Continue the original command in either case. Finish and Quit waits for the verified move and one macOS Open acknowledgment for the full selection. Keep the app open on failure or uncertainty and report where the files are.

### Undo and Redo

- [Metadata Undo and Redo](../Sources/FrameReviewCore/MetadataHistoryReplay.swift) check the recorded changes and return verified receipts in their original order. A Stop during the final write preserves its receipt for the inverse command.
- Undo and Redo belong to the current session. Start each launch with empty history. Keep the results of interrupted jobs in the Log.
- Stop before the first change leaves the command available if its inputs remain valid. After a partial Undo, offer Redo only for verified changes. Apply the same rule in reverse after a partial Redo. For an interrupted rename, inspect both paths and identities. Undo may reunite verified members with their unchanged siblings. Stop if a member changed or a new companion would be orphaned. Never offer Redo that would split the repaired group. Account for each member in the Log.

- Name the command in the Edit menu, for example **Undo Apply Caption Template**. Keep text editing history local to the active field. Order submitted commands by acceptance, even when jobs finish out of order.
- Remove an Export destination, delete a saved metadata template or load over an unfinished template immediately. Each command gets one named Undo and Redo in its window. Restore the destination’s settings and position, the template’s identity and rules, or the draft’s values, checks, origin and Revert baseline. Preserve other presets and later edits. Loading a template never writes a photo.
- Record the original identities, individual prior values, resulting versions and destinations. Undoing a template that replaced 50 different captions restores all 50 distinct captions in one step. Redo reapplies exactly the changes that were undone to the same photos.
- The file worker checks the whole group before moving any member. A rename, Trash or restore of the same file can proceed when the directory, file identity, size and modification time still match and the destination is free. Ignore a change in status time (ctime) alone for these moves. When a copy could displace an edit, use its recorded checksum to resolve a ctime difference, including one that preceded a later metadata edit. Keep the ordinary checks for a new command.
- Offer one explicit Undo for safely reversible, verified changes from a failed or stopped job. Exclude uncertain and unattempted changes. If Undo would overwrite a later edit or a replacement at the same path, stop and report the conflict. Never overwrite the later change.
- Execute Undo and Redo through the same worker with the original command’s completion, failure, Stop and reporting rules. When Slug: restores a file, carry the confirmed identity change through the affected history entries, including paths that Review and transfers spell differently. Keep the original metadata digest for the writer to check at replay. A failed Undo must account for changes already reversed before a subsequent history command can run. Never retry a failed history command automatically.
- Refresh affected filters while preserving the photographer's place. Showing affected photos is a separate action. Identify irreversible effects before submission. Removing a remote publication, if supported, requires a separate command and cannot retract copies already received.

### Define exactly where responsibility ends

**Trust the worker. Verify only what the underlying operation cannot reliably report. Prove everything else through testing.** The interface consumes the result once. After a failure or interruption, investigate only what remains uncertain.

| Operation | Evidence of completion |
| --- | --- |
| Copy Photos and unmodified Ingest copies | Compare the source and destination checksums. A direct byte-for-byte comparison also establishes equality. Check every file at every required destination. |
| Metadata edit or Ingest with an intentional edit | Confirm the requested writes at each required output. Read back edited fields where the write result alone cannot establish success. Test preservation of unrelated metadata and image data across formats. |
| Move, rename or Trash | Trust a successful filesystem operation. Record the resulting locations for Undo, including the actual Trash paths. Never replace an unexpected file. A move that copies between volumes must establish the copy is complete before removing its source. |
| Direct upload | Require a receipt for each requested upload and verify any promised content checks. A lost acknowledgment leaves the outcome uncertain until it can be checked. |
| Open in Application | A successful macOS Open request for the full set completes the handoff. The receiving app owns subsequent processing. |
| Plugin, catalog or grouped export | The plugin or receiver owns downstream delivery. Preserve its receipts for individual items or groups and the exact scope each covers. Distinguish accepted, failed, unconfirmed and unsent groups. Stop sending on failure or uncertainty. Never replay or reverse a handoff automatically. |
| Print and PDF | Record the print segments accepted by macOS. For a locally saved PDF, reopen it and verify the requested pages. If Stop arrives during the last handoff, retain the receipt and report Stopped. |

Close Print Layout when macOS accepts every segment or Slug verifies the saved PDF. Cancel, Stop and errors leave the layout open for review. The next Print command after closing uses the current selection and the remembered layout settings.

For a [strip on a roll](photo-printing.md#the-roll-case), Print Layout sets the width and length. Offer paper size and orientation in the macOS panel only for sheets. A saved sheet size can otherwise replace the strip length. Check the paper dimensions and printable bounds before handoff. A short strip can be wider than it is long, so AppKit may call it landscape.

For a Phomemo M04S strip, [PrintNative](../Sources/FrameReviewApp/Printing/PrintNative.swift) fills in missing driver options after the panel closes. Request Photo rendering at the approved paper size with scaling and trailing trim off. Keep explicit printer choices. M04S Print controls the dither, tone and feed. Leave other queues, sheet layouts, PDF output and system defaults alone.

### Show progress and failure in one place

A background problem belongs to Activity even when both review windows are closed. Update one issue per failed command, with file details underneath. One acknowledgment covers that issue. Keep unacknowledged issues across reopening and Log compaction. Acknowledging a problem does not retry a handoff, stop work or change a receipt.

When Ingest starts, close setup and open the confirmed primary output in a Contact Sheet tab. Let the photographer review each capture as soon as its required primary files verify, even while the backup runs. Later arrivals preserve the current photo, selection and focus. Finishing the job must never switch back to the destination tab.

Use the same compact status bar indicator in Contact Sheet and Preview. Show Ingest immediately. Suppress flashes from brief work. Use indeterminate progress while totals are unknown. For 220 files going to two destinations, 132 verified primary copies and 88 verified backup copies give **220 of 440 copied (50%)**. Label the units and the current phase. The activity queue distinguishes pending, running, stopping, stopped, successful and failed jobs. A job that has failed must no longer look like a transfer progressing toward completion. Show the [individual outcomes](#account-for-every-operation) on inspection.

- **Progress** opens a compact popover with active and queued jobs, the current step and separate destination counts. When a job can stop safely, give its row a **Stop** button. Name the job in hover help and VoiceOver. Disable the button while stopping. For a stopped Ingest, offer **Continue** here only. Closing the popover leaves the job running.
- **Failure** plays one macOS alert per failed job. Flag the Log in yellow with the unresolved count. One click shows the newest failure, operation, file, destination, failed step, cause and resulting state. **Show in Log** opens the job. Keep the warning across launches until the photographer clicks its **×**. Label this action “Acknowledge” for VoiceOver and hover help. Keep the files and Log entry intact.
- **Completion** plays one quiet chime for a fully successful Ingest. Other successes and user-requested stops stay silent. Progress, warnings and completion must never interrupt typing or move focus.

## Code

### Give each decision one owner

Keep the dependency direction `FrameReviewApp → FrameReviewCore → FrameReviewMetadata → CAdobeXMP`. Decide where code belongs by the question it answers.

| Question | Owner | Boundary |
| --- | --- | --- |
| Where does this input go? | Window, responder and focus coordinator in `FrameReviewApp` | SwiftUI presents the workspace and forms. Use AppKit for native responder behavior, the reusable grid, folder outline and drag operations. A view can disappear without losing a draft or canceling an accepted job. |
| Which photos does this command affect? | Review state and the shared command resolver in `FrameReviewApp` | Derive the title, availability, disabled reason, scope and action from the originating context. Menus, contextual menus, toolbars, inspectors, shortcuts and Find Commands all use that decision. |
| What changes in the metadata? | `FrameReviewMetadata` and the Adobe bridge | Resolve fields and produce or validate bytes from explicit inputs. Keep windows, file access, scheduling and publication outside the metadata engine. |
| Can this operation proceed, and what happened? | `FrameReviewCore` and the workflow coordinator | Own ordering, access checks, file versions, staging, publication, verification and receipts. Apply the shared stop policy. Let format writers and destination adapters supply the checks specific to their output. |

To add **Rate Five** to a contextual menu, connect the menu item to the existing command. That command already defines the targets, metadata writes, progress reporting and Undo. A new file format needs a reader, a writer and verification tests. It inherits the same job rules. A future [server worker](slug-architecture-plan.md#future-worker-decision) can return metadata and previews at the requested size while preserving the same targeting, writing and verification rules.

### Extend shared behavior

Include drag and drop, automation and plugin entry points in the command system. With the same originating context, each route must agree on availability, disabled reason, targets, requested changes and Undo. Layout preferences arrange the existing metadata fields. Copy, move, rename and Trash each have one implementation shared by their callers.

Before adding a second implementation or making the worker depend on the interface, document the missing capability, why the shared system cannot be extended, which decisions would now be duplicated and how tests will keep them consistent. A shorter implementation schedule alone does not justify an exception.

### Keep work independent of presentation

- **Keep state with its owner.** Store view layout, folder state, per-photo drafts, pending edits, verified file versions and job records separately. Use stable identities. Observe only the photo, field or job that changed. Keep rebuildable caches separate from durable records.
- **Keep the main thread available.** Handle input, focus and presentation there. Move startup reads, scans, decoding, metadata operations, copies, verification, PDF processing and shortcut guide generation off it. A view submits a command and observes progress. It must never start a second write because it reappeared.
- **Reuse folder access.** Share one folder reference across the sidebar, Recents and history for each opening. Renew stale bookmarks. Check the limit of 16 inactive folders before looking for eviction candidates. Inspect pending work without creating drafts or marks. Keep folders with unfinished edits, writes or recovery work.
- **Run queued commands in order.** Keep acceptance order even when consecutive entries target different photographs. Let the queue advance after each command settles. File reservations still matter across separate workers. An unrelated clipboard read must never delay a caption. When a caption is followed by a rename, the rename uses the verified version produced by the caption command. An uncertain write blocks that rename. Imports and uploads of unrelated files can continue.
- **Prioritize the current photo.** Display the first usable rendition of the correct frame and refine it in place. Preload adjacent frames and captions in the current sort order, favoring the direction of travel. Defer thumbnail rebuilding. Cancel obsolete requests and reject late results for a different capture, revision or navigation request. Bound memory and disk use. Release speculative work first under pressure.
- **Keep Preview aligned with the current frame.** On each move, the main image, filmstrip indicator, marking shortcuts and edits follow the same photo. Preserve the Contact Sheet and Light Table selection. While moving quickly in Fit, give visible thumbnails priority and let the histogram and camera facts wait until movement stops. Keep the editor in place. Show only the current photo’s verified values or its own unsaved draft.
- **Share prepared metadata.** With Metadata expanded in Fit, prepare the next and previous visible photos once the current draft is ready. Pause this background work alongside camera details during continuous movement. While captioning, use the two Save & Next or Previous destinations instead. Keep at most two unclaimed reads in memory. Reuse the same work when the two paths overlap. A prediction never creates a draft or changes a mark. Keep the last two requested camera readouts for backtracking. Camera facts stay off the speculative read path. Check the folder grant, read priority, capture, write generation and files before using a result. An outside edit or a pending save takes priority over speed. Writes and their verification always use the files.
- **Keep captions readable while browsing.** During Fit navigation, defer an uncached metadata read only when the same navigation shortcut auto-repeats less than 70 ms apart. Each new photo supersedes the previous request. Release, a click, another command or 70 ms without a repeat lets the current photo load. Single taps, slower repeats, prepared caption reads and Save & Next stay immediate. Protecting place takes priority over speed. Check the current photo, file revision and pending writes again after waiting.
- **Keep the camera rendering in view.** Thumbnails and Fit use the paired JPEG by default, then the camera preview in a lone RAW. Respect the paired JPEG preference and the photographer’s crop. While stepping, keep a suitable camera JPEG at its native size from 1,281 through 2,048 pixels on the long edge. Otherwise use the bounded 1,280-pixel decode. Refine Fit from the same source when movement stops. Zoom requests original pixels, using the RAW in a pair. Returning to Fit restores the camera rendering. Keep these cache entries distinct so a preview can never stand in for original pixels.
- **Prepare Zoom to Eye for the current photo.** Warm Vision once in the background after the Contact Sheet opens. When Fit settles in Preview or Compare, look for an eye on the current photo only. Use the primary preview because a paired JPEG can have a different crop. Release a separate analysis preview after use. Keep only the current result, including “No eye found”. The command can use matching work in progress or start immediately. Only the command may zoom, report a result or request original pixels. Cancel obsolete preparation and ignore a late result after navigation, a file revision, a folder change or a new interaction.
- **Share the execution path.** Reuse the command resolver and the metadata writer. Derive progress, Stop and Undo from the worker’s recorded outcomes. Stop before starting the next item on failure or uncertainty. Use one progress model for background jobs. Keep journals for operations that require recovery. The Log explains the results to the photographer. Reserve bounded temporary disk space for large Undo records when memory is insufficient.
- **Protect stored state.** Preserve unreadable state before recovery. Restore preferences, shortcuts and saved review settings without restarting file changes. Keep local review state separate from portable IPTC/XMP. Never use it to restore unsaved metadata or rebuild a previous save.

Test the worker without a window. Provide a resolved request and file versions, close the originating view and verify the same files, receipts, history and error reports. Reopening the view must observe the existing job without submitting it again. A future remote worker must accept the same request and return evidence at the same level of detail.

## Verification

**Test the photographer’s expected result.** Follow a change all the way to the affected files. Record the previous behavior, the expected result and the evidence. Use disposable originals and an isolated test workspace. Correct tests that require obsolete behavior. Avoid checks and tests for speculative outside edits while a command waits in the queue.

### Measure a whole assignment

Compare alternatives on the same files, hardware, settings and destinations. A useful trial is a two-card assignment of 1,500 photographs with 60 selects, captions for one client and a verified delivery. Include a correction and a delivery interruption. Record the result of a normal run separately from a failure run.

- Count keystrokes, pointer actions, trips between keyboard and pointer, interruptions, repeated decisions, waits and corrections. Break them down per frame, per card, per assignment and in total. Include the time spent reorganizing files or checking the result afterward.
- **Time to continue** runs from input until the next useful decision is possible. For culling, the correct photo must be visible. For captioning, the next field must accept the first character. A spinner appearing does not end either interval.
- **Time to completion** runs from the same input until the whole request is complete, including any verification built into that operation. When the next step depends on a verified backup or delivery, that wait also affects time to continue. For an external handoff, measure only through confirmed acceptance.
- Record a baseline, target and measured result for repeated actions, including median and 95th percentile. Compare equivalent outcomes. An apparent saving that comes from omitted verification fails the higher priority. Include extra passes caused by a faster but incomplete workflow.

### Regression cases

| Test | Evidence to collect |
| --- | --- |
| Queue order | Pause verification of a queued edit and submit a second edit on different photographs. The new value appears immediately. The second edit stays queued until the first settles. Confirm the same order in Undo. Type a caption and immediately rename or export. Confirm the saved caption travels with the photo. |
| File scope | Drag a JPEG beside a RAW and XMP from Finder, then from Slug:. Expect one file, then the complete photograph. Drop a PDF, video, text, JPEG and XMP together. Verify five files on disk and one photograph. An XMP alone creates no thumbnail. Exercise same-volume and cross-volume transfers, Option and Command, then Undo and Redo. |
| Scope of a change | Set a rating on a photo with a caption and a label. Give XMP and IPTC different captions. Verify the new rating, both original captions and the unchanged label, then the restored packet after Undo. Check that a finished PDF or staged export uses the prepared output. |
| Printing | [Cancel](../Tests/FrameReviewUITests/PrintLayoutUITests.swift) in the native panel and confirm the layout stays open. Save a PDF, check that Print Layout closes and reopen it with a different selection. With 110 × 150 mm in Last Used Settings, check that [short and long strips](../Tests/FrameReviewAppTests/PrintLayoutTests.swift) retain their approved lengths and all four borders. Reject swapped dimensions, a substituted length or margins that clip a photo. Test the M04S defaults and an explicit override. Check several gray tones and measure both side borders on a physical proof. |
| Repetition | Compare first and subsequent cards. Count keys, clicks, disclosures, pointer switches and waits separately per frame, card and assignment. Check a narrow window, keyboard-only operation and VoiceOver. |
| Finder and clipboard | Open a JPEG, both members of a pair, and photos across two folders. Exercise an existing filter and cancelled folder access. Check paste into Finder and a text editor, including a delayed save and a newer clipboard change. |
| Selection | Compare light and dark appearances with Increase Contrast. Move the corners within and outside a selection and with nothing selected. Press Space twice with two photos selected and verify that only the current photo’s gray background changes. Repeat with Show Selected active. Select A, move the corners to B and press Return. Verify that Preview opens B and that closing it leaves B current and only A selected. Verify the corners and gray backgrounds after scrolling, sorting, filtering and zooming. Check keyboard focus separately. |
| Contact Sheet edits | With nothing selected, arrow to B, press T, 4 and ⌘1, then arrow to C before the writes finish. Reopen the files. Only B should be tagged, rated four stars and labeled red. Selection stays empty and Rename, Trash and Export stay unavailable. Try a direct caption and a paste on C. Select A and B, move the corners to C and verify T changes A and B alone. |
| Deselect Photos | With A and B selected, open Find or Activity. Escape closes it and leaves A and B selected. Move the corners to C and press Escape. Verify both gray backgrounds disappear, C stays current and T changes C alone. Repeat with ⌘D. Under Show Selected, deselect the group and verify the current photo stays visible. |
| Window contrast | With A and B selected and C current, alternate between Contact Sheet and Preview using the keyboard and pointer. Verify that the contrast follows the active window, including with the windows on separate displays, and that Export names two photos. Check corners, filenames, marks and selections on newly scrolled tiles as well. Compare image pixels before and after switching. Repeat with Increase Contrast. |
| Metadata files | Run the [file-level regressions](../Tests/FrameReviewAppTests/MetadataCommitTests.swift). Pause publication, repeat caption and mark commands, and fail individual writes. Reopen the JPEG and XMP separately. Check exact final values, explicit clears, untouched neighbors, the bytes kept after failure and the image handed to Preview. |
| Metadata across launches | Quit during a delayed save and verify the files before exit. Fail the JPEG after XMP succeeds. Check the warning and the option to stay. After quitting, change a field outside Slug: and reopen the photo. Verify the current files supply the values, no draft returns and neither file changes on launch. |
| Explicit Apply and Save Metadata | [Paste to one or two photos](../Tests/FrameReviewAppTests/BatchTemplateReviewTests.swift). Try clicking Apply, pressing Return or keypad Enter, and pressing ⌘S immediately. Select another photo during the write. Verify one save, no dialog and one move after success. Verify the destination photo is unchanged. Return in Caption must still insert a newline. |
| Choosing paste fields | [Check All, Check Populated Fields and Uncheck All](../Tests/FrameReviewUITests/ReviewInteractionUITests.swift). Verify unchecked values are gray and editable. [Collapse Extended Metadata](../Tests/FrameReviewAppTests/MetadataSidebarTests.swift) and Tab through checked fields once each. [Reopen the written XMP](../Tests/FrameReviewAppTests/BatchTemplateReviewTests.swift) and confirm a blank Copyright preserves each photo’s copyright unless explicitly checked. Repeat the clear, then copy again and verify the blank starts unchecked. |
| Mark or filter during a paste | [Stage a paste](../Tests/FrameReviewAppTests/CaptionAdvanceTests.swift) on a selected or unselected photo. Keep it visible through Find, clear filters, tag, label and rate it. Press ⌘S while a mark is saving. Reopen the photo and verify the marks and checked fields. Repeat with an outside edit, a filter that hides the photo and Auto-advance enabled. |
| Saved choices | Rechoose a named Ingest folder and check its name, order and the two-destination limit. Duplicate a shortcut set and change a binding. Reset becomes available only after the change. Filter the Log to zero matches and compare Clear Log with a genuinely empty log. |
| Undo setup changes | [Remove an Export row](../Tests/FrameReviewAppTests/ExportWorkflowTests.swift), [delete a template or load over a draft](../Tests/FrameReviewAppTests/CaptionTemplateLibraryTests.swift). Verify immediate execution, one ⌘Z, one ⇧⌘Z and unchanged photos. Repeat deletion in Ingest. Check for preserved unrelated presets, name conflicts and newer edits. |
| Finish an edit | Select A and B with C current. Edit a caption and Tab between fields without a prompt. Request inspection of C. Verify the dialog offers only Apply and Discard. Discard opens C with files unchanged. Return in the dialog applies only checked fields to A and B, then opens C. With invalid input, verify Escape returns to the edit without changing files. Repeat with an arrow, keypad Enter, a single-photo paste, collapsed Details, the Light Table and a window switch. Test a slow or failed save and ⌘S. Check that Return still inserts a line in Caption and opens a folder in Folders. |
| Targeting | Invoke the same action from each entry point. Try a pinned reference, a changing filter, a frame still loading and two equal-size selections with different members. Verify the affected files and prove the others stayed unchanged. |
| Selection and focus | Select A and B and inspect C. Rating, Rename and Trash each act on C alone. Repeat while inspecting B and expect B alone. Export uses A and B in both cases. With no selection, Preview and Compare cannot start a new export, including a website preset. Changing focus or selection after opening Export leaves the original targets intact. |
| Auto-advance | Rate or tag a frame in a filtered or rating-sorted view. Delay the write, then fail it. Verify one immediate move to the next frame in the original visible order and no subsequent focus change. |
| Responsiveness | During a two-destination Ingest, navigate 100 frames forward and 100 back. Repeat with rapid ratings. Measure median and 95th-percentile times from keypress to correct pixels, Save & Next to the first character in the next field, and submission to verified save. Require zero lost, duplicated or misdirected inputs. |
| Photo ownership | Scan a RAW + JPEG pair alongside a TIFF, HEIC and PNG with the same stem. Verify independent edits, explicit clears and Undo across refresh and reopen. Mix ordinary and credentialed TIFFs in one batch. Verify the protected original and unassigned files remain byte-for-byte unchanged. Copy and rename each photo with its own sidecar. |
| Thumbnail help | [Check the panel](../Tests/FrameReviewAppTests/PhotoToolTipTests.swift) in both appearances, including long filenames, sizes and screen edges. [Hover over a pair and a protected TIFF](../Tests/FrameReviewAppTests/FolderRefreshTests.swift) before and after the first save. Verify the file count, total size and current warnings after tile reuse. Focus and selection stay put. |
| File integrity | Independently reopen supported singles and RAW+JPEG pairs under each write configuration. Verify requested fields, explicit clears, preserved image data and unrelated metadata. Check the caption and credit in a delivered JPEG without its sidecar. |
| Failure and Undo | Interrupt a batch, disconnect the backup, change a sidecar externally and replace an original path. Exercise Undo and Redo after changing selection in the same session. Reopen the app, compare the files with the Log and check that nothing resumed and history is empty. Check that a failed save leaves the next caption and its insertion point intact. |

### Additional checks for the seven priorities

| Test | Evidence to collect |
| --- | --- |
| Cross-application files | Include each supported RAW family, standalone images and pairs, sidecars, embedded metadata, files previously written by other apps, unknown fields, long captions, non-Latin text and language alternatives. Compare independently before and after saving. |
| Interrupted work | Test read-only media, a full disk, card removal during a copy, loss of a network volume during verification, a dropped upload acknowledgment and an explicit Stop. Check each outcome, the persistent warning on failure, behavior on reconnect and the absence of automatic retries. |
| Folder interruption | Stop immediately before and after publication. Reopen with a replaced parent, a substituted link or an edited file. In a three-folder drop, fail the second and verify the first is reversible and the third untouched. Check Activity and Log against disk. |
| Undo and Redo | Replace distinct captions with a single value, then change the selection. Verify each original value after Undo and the intended values after Redo. Rate a photograph, move it to Trash and undo twice. Check that the photo and its prior rating return. Redo both commands. Repeat with an outside edit, a partially verified job and an interruption during Undo itself. |
| File history | Repeat Undo and Redo for Finder copies and moves, renames, and a duplicate with a rating saved to its existing sidecar. Compare the files and bytes after each step. Change only file status and repeat. Check that an occupied restore path and a changed copy with the same size and modification date both stop replay without losing either file. |
| Place and ordering | Type during arrivals. Caption, rename and export the same file while a separate job is active. Keep an unfinished caption open. Check insertion point, draft, selection, scroll position, file versions and dependency order. |
| Required metadata | Export a photo without a caption. Use a folder pattern requiring Job ID on a mixed selection. Check that the prompt names only the affected photos and explains why Job ID is needed. Supply the value and finish with the same settings. Confirm that the original metadata stayed unchanged. |
| Defaults | Test a field inherited from each level, an explicit clear, removal of the override, unknown source data, missing GPS and a changed client template. Ingest photos with a missing, populated or deliberately blank credit. Compare checked and unchecked Credit on the reopened copies. Confirm the sources and shared defaults stayed unchanged. |
| Discovery and clarity | Search in another app's vocabulary. Find a gesture, modifier and custom shortcut from the relevant control. Verify labels and VoiceOver distinguish stopping a job, dismissing the popover and acknowledging a failure. |

Use the [window examples](window-design-principles.md), [review architecture](swiftui-review-architecture.md), [benchmark method](benchmark-method.md), [Save & Next measurements](save-and-next.md), [file compatibility matrix](jpeg-raw-compatibility.md) and [qualification procedures](../tools/qualification/README.md) for implementation and test details. Record skipped tests and unverified behavior explicitly.
