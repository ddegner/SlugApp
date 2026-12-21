# Slug: Design Reference

Use the [design philosophy](design-philosophy.md) to decide what Slug: should do. Use this reference to implement and test those decisions. It describes intended behavior. The [verification records](verification.md) document what has been tested.

[Decisions](#decisions) · [Interface](#interface) · [Interaction](#interaction) · [Targets](#targets) · [Metadata](#metadata) · [Jobs](#jobs) · [Code](#code) · [Verification](#verification)

## Decisions

### Questions for review

Start with the photographer's task, the alternatives and the specific way each might fail. Include leaving the current behavior alone. Ask these questions in the order of the [seven priorities](design-philosophy.md#principles-in-order-of-priority). The first real difference decides between the options. Look for a design that avoids the conflict before accepting a cost.

| Priority | Question to answer | Evidence |
| --- | --- | --- |
| 1. [Protect the photographs and the archive](design-philosophy.md#1-protect-the-photographs-and-the-archive) | Could this change pixels, unrelated fields, companion files or the archive's organization? | [File and metadata checks](#protect-the-archive) |
| 2. [Do what was commanded, and verify it](design-philosophy.md#2-do-what-was-commanded-and-verify-it) | Which exact files and fields were requested? What can we prove for each destination? | [Targets](#targets) and [outcomes](#account-for-every-operation) |
| 3. [Make changes reversible wherever possible](design-philosophy.md#3-make-changes-reversible-wherever-possible) | What would Undo restore after a partial failure or an outside edit? | [History and conflict checks](#undo-and-redo) |
| 4. [Protect attention and place](design-philosophy.md#4-protect-attention-and-place) | Where will the next keystroke land if a file arrives, a filter changes or a save fails? | [Focus and navigation checks](#keep-the-keyboard-with-the-work) |
| 5. [Minimize the time and effort of the whole assignment](design-philosophy.md#5-minimize-the-time-and-effort-of-the-whole-assignment) | How often is this repeated? Has the photographer already answered the question? | [Defaults](#remember-decisions-at-four-levels) and [measurements](#measure-a-whole-assignment) |
| 6. [Teach through the interface](design-philosophy.md#6-teach-through-the-interface) | How does someone from another application find the command or learn a hidden gesture? | [Find Commands](#teach-the-app-through-find-commands) |
| 7. [Keep the interface visually quiet](design-philosophy.md#7-keep-the-interface-visually-quiet) | What could disappear without hiding a consequence, removing a useful choice or making a control ambiguous? | [Window and control choices](#decide-what-belongs-in-view) |

### Worked decisions

**New photographs arrive while the photographer captions frame 112.** Selecting frame 140 on arrival could direct the next edit to the wrong file (priorities 2 and 4). Adding frames silently and showing an arrival count both preserve the current photo. The count saves a scan of the grid (5). Show the count and the key for jumping to the newest frame (6). The extra indicator is justified despite the cost in space (7). Test with a text selection and an unfinished caption.

**A template will change 800 photographs.** A photographer who thought ten were selected could apply it to the wrong group (2). Display “Apply template to 800 photos” and the checked fields before Apply. Record the same scope in the activity queue. Verify that one Undo restores all 800 individual values (3). A second confirmation based solely on crossing a count threshold interrupts ordinary work (5). Resolve real conflicts, such as a hidden field about to be cleared, before Apply.

**Rapid ratings expose a slow writer.** Writing a sidecar directly from the grid would bypass the selected embedding rules, verification and history (1–3). Keep immediate feedback in the UI. Measure the time to display the rating separately from the write backlog. Improve the shared writer and test rapid corrections through both the keyboard and the menu. See [Code](#code).

**A connection drops during a delivery of 200 photos.** The server confirmed 150. The connection failed during upload 151 and 49 never started. Report the job as **Failed**. Show 150 verified, 0 failed, 1 uncertain and 49 unattempted (2). The connection failed before the result of upload 151 was known. Keep the confirmed uploads. Inspect the uncertain destination before offering another send. Leave caption entry alone (4). If the photographer asks to share the gallery, explain that 50 photographs are unconfirmed and leave the link unsent until the photographer decides. See [Stop at the first failure](#stop-at-the-first-failure).

For a new decision, record the task, options, concrete risk, deciding priority, chosen behavior and regression test. If the same priorities lead to incompatible answers, record the unresolved case and revise the philosophy explicitly.

## Interface

### Decide what belongs in view

**Keep critical choices visible and frequent actions close at hand.** A photographer may change the backup destination once a month but must be able to check it on every card. Rating a frame should take one key. Set the slug, naming rule and caption template on the first card. For each subsequent card in the assignment, select the source, check the destinations and press Start.

| Frequency | Design the shortest path for this task |
| --- | --- |
| Per frame | Navigate, inspect focus, tag, rate and label with the photo in view. Keep Fit, 100% and marks available with Details closed. |
| Per card | Show source, primary destination, backup, naming example and Start together. Show enough of the path to distinguish two folders with the same name. |
| Per assignment | Keep the slug, template, caption and relevant overrides editable. Show the resolved name and distinguish a provisional example from a validated path. |
| Reusable choices | Save naming rules, metadata templates and export destinations. Select an existing destination and press Return to submit. |
| During setup | Keep Creator Details, Edit Layout, pattern editors and shortcut configuration accessible without putting them in the routine Tab sequence. |

Use compact native Mac controls, aligned labels, resizable panes and Finder gestures. Keep the current photo visible during resizing. Keep field positions stable between photos and let Caption grow. Leave Preview clear for inspection. Zoom to Eye centers an eye at 100%.

Use text to identify a control, explain a consequence or resolve a problem. Remove redundant counts and instructions. Put the remedy beside the problem. Offer **Clear Filters** when filters hide every photo. If Start is blocked, reveal and focus the first invalid field. Use Undo for safely reversible actions. Reserve confirmations for consequential actions that cannot be undone. Name the action, its scope and the irreversible effect.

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
| Ingest | Move through Sources → Destinations → Slug → Template → assignment fields. Arrows highlight a row. Space toggles it. Card insertion may open setup. Only Start begins the transfer. |
| Text editing | The active field handles typing, selection, Undo and Redo. Composition, completion and dialogs handle Escape first. Otherwise Escape from metadata returns to the photo and preserves the draft. |

**Contact Sheet selection.** A gray background joins adjacent selected tiles. Four rounded corners mark the current selected tile, including its filename. Use a single dark gray stroke in light mode and a soft white stroke in dark mode to keep the corners distinct from the selection background. When the current photo is outside the selection, mark only its filename. During zoom, the corners follow the zoom target and return to the current selected tile when zoom ends. Zoom leaves the selection unchanged.

**Auto-advance.** When enabled, always advance immediately after a rating or tag. Use the order visible at the keystroke. Identify both the marked photo and its successor before a filter or sort can change the order. A later save, refresh or failure must never advance again or move focus back.

**Save & Next.** Pressing **⌘]** on frame 37 submits its draft and immediately focuses the same field on the next eligible frame. If frame 37 fails to save, keep its draft and report the failure. Leave the cursor and new text on frame 38 untouched. Save & Previous (**⌘[**) follows the same rule in reverse.

**Background changes.** Preserve the current photograph, selection, scroll position, keyboard focus, insertion point and uncommitted text. With Auto-advance off, let the photographer finish inspecting a frame that their edit has just filtered out. Apply the filter when they move on. With Auto-advance on, the move at the keystroke takes precedence. Neither the next file arrival nor a background refresh may cause a second move.

If a file changes in another app during captioning, keep the draft and its source version. At submission, identify the conflict and show the current and proposed values. Preserve the newer file while the photographer decides.

### Teach the app through Find Commands

Open the Command Bar, [Find Commands](command-search.md), at launch with the search field focused. **⌘K** toggles it by default. Offer **Enter Creator Details** until configured, then lead with **Open Folder** and **Ingest**.

- Search by task, shortcut, menu name, destination, application, protocol and familiar terms from other software. Lightroom’s *Loupe* and Capture One’s *Viewer* find **Preview**. *Show picks* finds **Show Tagged**. Never map *Reject* to **Move to Trash**.
- Teach hidden actions directly. A search for *reorder fields* should explain that dragging field names in Details changes their order. Surface the parent folder, field layout, hidden fields and shortcut settings. Opening an export preset selects it for review. Sending requires a separate action.
- Show the active shortcut wherever it is taught, including results, menus, hover help and the printable guide. Offer shortcut editing on right-click where configurable. Explain why an unavailable action is disabled.
- After the welcome, rotate one relevant hint at a time in the empty search field. For example, “Drag across star filters to change several at once.” Hide it on the first keystroke. Keep search timing, ranking and Return behavior predictable.

Every command needs a search result in the appropriate context. Accept task phrases such as *fix the capture time* and terms such as *flag* or *collection* where an equivalent exists. Show the name used in Slug:. If there is no equivalent, explain the available action and its scope. Never substitute a destructive action for a familiar term.

After setup, teach the active shortcut for actions repeatedly chosen by name. Later, suggest a shortcut or a reusable sequence when it would save repeated work. Suggestions belong in the resting Command Bar and must leave focus alone. A suggestion never changes preferences or authorizes a delivery.

Follow macOS conventions for menu placement. Give each actionable icon a tooltip naming the action and any assigned shortcut. Explain every gesture and modifier-key variation in the related search entry, menu or tooltip. The photographer should be able to find the explanation while doing the task.

The Command Bar shows the highlighted result’s menu or control path and its active shortcut when available. Opening a control reveals it without changing its value or submitting the window. Preserve unfinished setup when returning to an open window.

## Targets

**Resolve the target in the window where the command began.** Keyboard focus routes input. The current photo identifies the frame under inspection. Selection identifies a group. Tags determine Light Table membership. A filter changes which photos appear. A sort changes their order.

| Command or view | Target |
| --- | --- |
| Contact Sheet marks | Selected photos in the current results. Scrolling preserves selection. Filtering a photo out deselects it from those results. |
| Preview and Compare marks | Only the displayed candidate. Protect the pinned reference and any frame that has yet to appear. Rating one photo leaves an explicit export selection intact. |
| Light Table marks | The selection on the table, or the single photo being inspected. The table contains the folder’s tagged photos independently of Contact Sheet filters. |
| Context menu | Opening the menu preserves the current selection. Respect the clicked photo and the stated scope. A selected photo can represent its group. A click on an unselected photo must never redirect an action to an unrelated group. |
| Filmstrip | Navigate without changing selection or its anchor. Preserve an empty selection, a single photo or a group through Preview, Compare, auto-advance and window changes. |
| Select All and Deselect All | Select the current results or clear the selection. Disable both while the filmstrip has focus. Preserve native text selection in a field. Name broader actions explicitly. **Untag All** includes filtered photos in the active folder. |
| Copy and Reveal in Finder | Use the selection in Contact Sheet and Light Table. Use the displayed candidate in Preview and Compare. Copy offers Finder all companion files and text editors one primary filename per capture in display order. A later clipboard change takes precedence. |
| Copy Photos, Rename, Move to Trash, Export and Print | In Preview and Compare, use the selection if it includes the displayed candidate. Otherwise use that candidate alone. Freeze the ordered targets when setup opens. Keep those targets through prompts, including Move and Open. Revalidate their identities before committing. |
| Photo drag | A thumbnail in the selection represents the group. The Preview filename always represents the displayed capture alone. Keep the ordered captures and companions from the start of the drag. Only a verified save to those files can advance the expected version. Check the destination at the drop and recheck every member before publication. |
| Folder copy or Duplicate Folder | Wait for earlier saves under the source. Verify the whole tree, including empty directories, hidden files and non-photo files. Reject links or unsupported entries before publishing the folder. |
| Batch Edit | Follow the originating selection while preparing the edit. Show the affected count. Freeze the actual members and field decisions at Apply. |

If Export opens on eight photos and the photographer selects eight different photos, Export still refers to the original eight. Rechecking the count would miss the change. Recheck the files.

Resolve an “all” command to stable capture and file identities at the moment of submission. A list position or a live filter cannot identify those files later. Subsequent arrivals require their own command or an explicit rule covering future arrivals. Pass the resolved identifiers to the worker. Keep an association with the originating command through a rename.

## Metadata

### Remember decisions at four levels

| Level | Example | Effect of an override |
| --- | --- | --- |
| Application | Creator Details, copyright pattern, preferred editor, shortcuts and metadata settings | Supplies defaults wherever they apply. A client template must respect the configured read and write rules. |
| Client conventions | An ordinary template for credit, usage terms and naming, plus a separately chosen destination | Editing a template affects future uses. Updating existing photographs requires a command. |
| Assignment | Slug, event, location, working folders, caption template and an approved camera clock offset | Reuse these decisions on subsequent cards. Resolve the slug in both the filename and folder patterns. |
| Photograph | Individual caption, credit correction, names, tag, color or rating | An override on one photograph leaves the assignment, client and application values alone. |

For a field that can inherit a value, use the most specific applicable decision. A missing value permits inheritance. An explicit clear prevents it, even when GPS or another automatic source could supply a value. Resetting an override permits inheritance again. An unreadable source is unknown. This order governs defaults when applying a template. The order used to read metadata already stored in files is defined [below](#make-the-edit-portable-and-explicit).

**Example.** A client's template specifies a credit. An assignment overrides it. One photograph has a corrected credit and a second has been deliberately cleared. A third inherits the assignment credit. Changing the template must leave all three saved photographs alone. Test this across save, close and reopen.

Resolve variables per capture. Fill a missing location from GPS only if enabled. Leave missing metadata alone. Never borrow the previous photo's location. If the camera time conflicts with the location and no offset has been set, flag the disagreement.

Keep the existing slug and template choices across cards. These four levels describe decisions made through the existing settings, templates, slug and photo edits. A delivery preset can prepare a destination or a link. Sending requires an explicit command. Display the scope before submission. A template or previous send grants no authority to send again.

A protocol 2 plugin can request the Ingest slug and template name. Pass each value only with a saved field grant and matching, verified file revisions that agree on it. Keep these choices separate from the destination’s client text and IPTC job identifier. An unavailable value is omitted. An unresolved variable in an actual destination path still needs a value before dispatch.

### Make the edit portable and explicit

Cull in place. Opening, selecting or filtering a photo leaves the original where it is. Give each capture one identity across its RAW, paired JPEG and XMP sidecar. Name and move companions together. Resolve ambiguous pairings before any operation that depends on them. Copy Photos preserves the chosen files’ names and contents.

Use one metadata pipeline for tags, ratings, colors, captions, templates, pastes, Ingest and embedding. “Rate five” writes a mark. “Show five stars” changes a filter. “Sort by rating” changes display order.

- **Read each field independently.** The default order is XMP sidecar → JPEG → RAW. A missing field falls through. An explicit clear ends the search. An unreadable value is unknown. Never convert it to zero, false or blank.
- **Choose write destinations independently of read order.** Write only the requested fields to all required destinations for that capture. Preserve unrelated metadata, image data and camera settings. Check that a higher-priority source will not mask the edit on the next read.
- **Reject an unsupported required write before publication.** If JPEG embedding is required, saving an XMP sidecar alone cannot complete the job. A photographer can choose a separate sidecar-only operation.

### Protect the archive

- Preserve the original image data byte for byte during metadata writes. Preserve unknown fields, other applications' private data and unrelated language variants. Change linked representations only where XMP, IPTC or Exif requires them to agree.
- Read recognized variations from other applications. Where conventions conflict with an open standard, follow the standard. Reopen the saved photograph and any required sidecar with an independent reader. A portable caption, keyword, rating or credit must remain available outside the app's database.
- Check the complete naming plan for collisions, including companion files. Use only a collision rule chosen by the photographer and report its effect. If the plan cannot be resolved safely, stop before writing. A move or rename must account for each companion's actual location.

### Separate visibility, intent and defaults

Use one field library with independent layouts for Details, Batch Edit, Paste Metadata and Ingest. Default fields appear in the form. Extended fields remain available under a disclosure. Hidden fields stay out of the form. Creator Details has shown and hidden lists.

**Placement determines what the photographer sees. A checkmark determines what the job writes.** Collapsing Extended keeps its checked fields active. If a template or paste would change a Hidden field, require an explicit choice to include or omit that change before Apply.

| Situation | Rule |
| --- | --- |
| One photo | Autosave direct edits. Write a suggested credit only when the photographer accepts or edits it. Preserve an unsaved draft against its original file version. |
| A group | Preserve mixed values until explicitly replaced or cleared. Editing a field checks it. Apply writes checked fields only. Show the affected count. |
| Paste Metadata | Stage editorial values without tags, ratings or colors. Start the first paste unchecked. A checked blank clears the field. Enable Apply only with at least one checked field, valid values and all hidden changes resolved. |
| Repeat paste | Combine the latest copied values with the field choices from the last applied paste. Discard and ordinary batch edits leave those choices unchanged. When Apply is enabled, press **⇧⌘V**, then **Return**. |
| Ingest and templates | Restore the last assignment. Fill unspecified values from Creator Details. Loading a template replaces assignment field rules. Later manual edits take precedence. Resolve variables per capture. Use GPS for missing locations when enabled and available. Preserve deliberate blanks. Save only checked rules to a template. Change shared defaults only in Settings. |

## Jobs

A **command** is the photographer's request, however it was issued. Its **scope** identifies the photos, files, fields and destinations involved. A **job** carries out one submitted command. Its **operations** are individual changes or transfers. One job can fail even when many of its operations succeeded.

Ingest and Export can run together in either order when their files and destinations are independent. Ingest releases verified destination groups as each becomes ready to review. A plugin export reserves the source groups and the entire chosen output folder until it settles, even after the picker closes. A journal count by itself cannot establish which files are still in use.

### One command has one outcome

Applying a caption to twelve photos is one job. If eleven verify and the twelfth fails, report a failed job with eleven verified changes. Offer Undo for the eleven changes if their file versions still match.

1. **Accept.** Capture the ordered targets, expected file versions, requested changes, destinations and dependencies. Assign a job ID and acceptance order. Reflect the decision immediately and track it as pending.
2. **Validate.** Wait for earlier work on the same files. Check the whole request for missing companions, permission problems, unsupported formats, conflicts and naming collisions. Reserve the information needed for Undo before publishing reversible changes.
3. **Execute and verify.** Stage changes where possible. Record intent, recheck identities immediately before publication, then verify the actual output. Count a metadata edit only when all required writes for that photo verify. Count each required file copy at each destination separately.
4. **Report.** Publish one terminal result for the command. Keep individual file and group results under that job so the photographer can account for the entire request.

**Folder operations.** Copy, Duplicate, Move, Rename, Trash, Undo and Redo use the [folder worker](../Sources/FrameReviewCore/FolderJob.swift). Record the ordered targets before starting, then record the proof for each folder before changing its public name. Finder supplies the actual Trash path. When it is unknown, leave the outcome uncertain. After interruption, inspect the recorded parents, identities and copied tree. Never infer success from a matching name. Only verified receipts enter one Undo step. Keep recovery evidence until the Log records the outcome.

### Account for every operation

Use these outcomes for each requested change at each destination. Preserve the evidence, including the stable identity, version, destination, step reached and receipt when available.

| Outcome | Evidence | Example |
| --- | --- | --- |
| Verified | The required result was checked against the request. | The destination copy matches the source. |
| Failed | A known error prevented the requested result or a check proved it incorrect. | The destination rejected a write, or a copy failed its checksum. Record any file actually present. |
| Uncertain | Work began but the result cannot be established. | A network volume disconnected before readback. |
| Unattempted | The operation never started. | The job stopped before copying the next file. |

Count every requested operation once. If an attempted write leaves no reliable evidence of success or failure, mark it uncertain. Report the cause of the job failure separately from these counts. A failed preflight may leave every operation unattempted.

**Feedback and verification.** Display the intended edit immediately. Track pending and verified values and unsaved drafts separately inside the worker and the workspace. Omit per-field source labels and save confirmations. A late response for an earlier edit must never replace a newer one. If verification fails and the current contents are known, show them separately from any draft. If readback is impossible, identify the current state as unknown. Restore the draft on relaunch without resubmitting it.

### Stop at the first failure

**Stop scheduling work for the affected job. Finish or safely interrupt each operation already in progress. Preserve published changes.** A failure and an explicit Stop follow the same rule for copies, metadata edits, embedding, renames, moves, Trash, Undo and Redo. Record Failed and Stopped separately. Neither is success.

- Keep published files and metadata in place, including individual members of incomplete captures. Discard only private, unpublished temporary files the job can safely identify. Retain unresolved drafts.
- Protect later edits and replacement files. Block dependent work whose inputs are uncertain. Let unrelated jobs continue. Record the actual results of operations still in progress when the stop was requested.
- Never retry, skip ahead, automatically reverse changes or continue an interrupted job on reconnect or relaunch. On relaunch, restore the drafts and make the recorded results available for inspection. A new attempt requires a new command. A fresh Copy Photos request may count an existing file only after independently verifying it against the new request.

Report and log a failure as soon as it is known, then update the same job as outstanding operations settle. For a card with 500 files the summary might read “Card removed. 212 copies verified, 1 uncertain, 287 unattempted.” Let the photographer inspect the files in each outcome. A new command on a subset must show its exact targets and revalidate their current state. If an action depends on the missing result, show the conflict at that action. Examples include ejecting a card before its backup verifies, sharing an incomplete gallery and quitting with unverified work.

**Interrupted Ingest.** Record a deliberate Stop as Stopped and a known error as Failed. If the app closed before recording either outcome, report Interrupted. Keep the original job and its acknowledgment across launches. Release folder restrictions for complete, verified captures and untouched destinations. Protect split companions, changed files and uncertain outputs until their state can be established.

**Interrupted templates.** Check each intended file against the recorded folder identity and file versions. Report the results in the Log before clearing temporary records. A recorded intention alone cannot establish a successful write.

**Quit during Move and Open.** Offer **Keep Working** and **Finish and Quit**. Continue the original command in either case. Finish and Quit waits for the verified move and one macOS Open acknowledgment for the full selection. Keep the app open on failure or uncertainty and report where the files are.

### Undo and Redo

- Undo and Redo belong to the current session. Start each launch with empty history. Keep the results of interrupted jobs in the Log.
- Stop before the first change leaves the command available if its inputs remain valid. After a partial Undo, offer Redo only for verified changes. Apply the same rule in reverse after a partial Redo. For a rename, include a photo only if every member of its capture group verified. Report a split group file by file in the Log.

- Name the command in the Edit menu, for example **Undo Apply Caption Template**. Keep text editing history local to the active field. Order submitted commands by acceptance, even when jobs finish out of order.
- Record the original identities, individual prior values, resulting versions and destinations. Check them again before Undo or Redo. Undoing a template that replaced 50 different captions restores all 50 distinct captions in one step. Redo reapplies exactly the changes that were undone to the same photos.
- Offer one explicit Undo for safely reversible, verified changes from a failed or stopped job. Exclude uncertain and unattempted changes. If another application has edited the file or a replacement occupies its path, stop and report the conflict. Never overwrite the later change.
- Execute Undo and Redo through the same worker. Verify each operation and apply the same failure, Stop and reporting rules. A failed Undo must account for changes already reversed before a subsequent history command can run. Never retry a failed history command automatically.
- Refresh affected filters while preserving the photographer's place. Showing affected photos is a separate action. Identify irreversible effects before submission. Removing a remote publication, if supported, requires a separate command and cannot retract copies already received.

### Define exactly where responsibility ends

| Operation | Evidence of completion |
| --- | --- |
| Copy Photos and unmodified Ingest copies | Compare the source and destination checksums. A direct byte-for-byte comparison also establishes equality. Check every file at every required destination. |
| Metadata edit or Ingest with an intentional edit | Read back the requested fields from every required output. Check preserved image data and unrelated metadata against the source. Verify the edited copy against the planned changes. |
| Move, rename or Trash | Verify identities and actual locations, including those assigned by the Trash. Never replace an unexpected file. |
| Direct upload | Require a receipt for each requested upload and verify any promised content checks. A lost acknowledgment leaves the outcome uncertain until it can be checked. |
| Open in Application | A successful macOS Open request for the full set completes the handoff. The receiving app owns subsequent processing. |
| Plugin, catalog or grouped export | The plugin or receiver owns downstream delivery. Preserve its receipts for individual items or groups and the exact scope each covers. Distinguish accepted, failed, unconfirmed and unsent groups. Stop sending on failure or uncertainty. Never replay or reverse a handoff automatically. |
| Print and PDF | Record the print segments accepted by macOS. For a locally saved PDF, reopen it and verify the requested pages. |

### Show progress and failure in one place

A background problem belongs to Activity even when both review windows are closed. Keep unacknowledged issues across reopening and Log compaction. Acknowledging a problem does not retry a handoff, stop work or change a receipt.

When Ingest starts, close setup and open the confirmed primary output in a Contact Sheet tab. Let the photographer review each capture as soon as its required primary files verify, even while the backup runs. Later arrivals preserve the current photo, selection and focus. Finishing the job must never switch back to the destination tab.

Use the same compact status bar indicator in Contact Sheet and Preview. Show Ingest immediately. Suppress flashes from brief work. Use indeterminate progress while totals are unknown. For 220 files going to two destinations, 132 verified primary copies and 88 verified backup copies give **220 of 440 copies verified (50%)**. Label the units and the current phase. The activity queue distinguishes pending, running, stopping, stopped, successful and failed jobs. A job that has failed must no longer look like a transfer progressing toward completion. Show the [individual outcomes](#account-for-every-operation) on inspection.

- **Progress** opens a compact popover with active and queued jobs, the current step and separate destination counts. When a job can stop safely, give its row a **Stop** button. Name the job in hover help and VoiceOver. Disable the button while stopping. Closing the popover leaves the job running.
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
- **Serialize overlapping work.** Process edits to the same files in acceptance order. Use bounded concurrency for independent files. Copy and Export wait only for saves on their own sources. An unrelated clipboard read must never delay a caption. Recheck identity and revision after a wait. When a caption is followed by a rename, the rename uses the verified version produced by the caption command. An uncertain write blocks that rename. Imports and uploads of unrelated files can continue.
- **Prioritize the current photo.** Display the first usable rendition of the correct frame and refine it in place. Preload adjacent frames and captions in the current sort order, favoring the direction of travel. Defer thumbnail rebuilding. Cancel obsolete requests and reject late results for a different capture, revision or navigation request. Bound memory and disk use. Release speculative work first under pressure.
- **Keep Preview aligned with the current frame.** On each move, the main image, filmstrip indicator, marking shortcuts and edits follow the same photo. Preserve the Contact Sheet and Light Table selection. While moving quickly in Fit, give visible thumbnails priority and let the histogram and camera facts wait until movement stops. Keep the editor in place. Show only the current photo’s verified values or its own unsaved draft.
- **Share prepared metadata.** With Metadata expanded in Fit, prepare the next and previous visible photos once the current draft is ready. Pause this background work alongside camera details during continuous movement. While captioning, use the two Save & Next or Previous destinations instead. Keep at most two unclaimed reads in memory. Reuse the same work when the two paths overlap. A prediction never creates a draft or changes a mark. Keep the last two requested camera readouts for backtracking. Camera facts stay off the speculative read path. Check the folder grant, read priority, capture, write generation and files before using a result. An outside edit or a pending save takes priority over speed. Writes and their verification always use the files.
- **Keep captions readable while browsing.** During Fit navigation, defer an uncached metadata read only when the same navigation shortcut auto-repeats less than 70 ms apart. Each new photo supersedes the previous request. Release, a click, another command or 70 ms without a repeat lets the current photo load. Single taps, slower repeats, prepared caption reads and Save & Next stay immediate. Protecting place takes priority over speed. Check the current photo, file revision and pending writes again after waiting.
- **Keep the camera rendering in view.** Thumbnails and Fit use the paired JPEG by default, then the camera preview in a lone RAW. Respect the paired JPEG preference and the photographer’s crop. While stepping, keep a suitable camera JPEG at its native size from 1,281 through 2,048 pixels on the long edge. Otherwise use the bounded 1,280-pixel decode. Refine Fit from the same source when movement stops. Zoom requests original pixels, using the RAW in a pair. Returning to Fit restores the camera rendering. Keep these cache entries distinct so a preview can never stand in for original pixels.
- **Prepare Zoom to Eye for the current photo.** Warm Vision once in the background after the Contact Sheet opens. When Fit settles in Preview or Compare, look for an eye on the focused photo only. Use the primary preview because a paired JPEG can have a different crop. Release a separate analysis preview after use. Keep only the current result, including “No eye found”. The command can use matching work in progress or start immediately. Only the command may zoom, report a result or request original pixels. Cancel obsolete preparation and ignore a late result after navigation, a file revision, a folder change or a new interaction.
- **Share the execution path.** Reuse the command resolver, metadata writers, [job coordinator](../Sources/FrameReviewCore/JobCoordinator.swift) and existing journals. Use one progress model for all commands. Journals record what the app can prove. The Log explains it to the photographer. Reserve bounded temporary disk space for large Undo records when memory is insufficient.
- **Protect stored state.** Checkpoint drafts with the expected source versions. Preserve unreadable state before recovery. Restore preferences, shortcuts, drafts and receipts without restarting file changes. Keep local review state separate from portable IPTC/XMP.

Test the worker without a window. Provide a resolved request and file versions, close the originating view and verify the same files, receipts, history and error reports. Reopening the view must observe the existing job without submitting it again. A future remote worker must accept the same request and return evidence at the same level of detail.

## Verification

**Review a change by following the photographer’s task all the way to the files.** Record the previous behavior, the expected result and the evidence. Use disposable originals and an isolated test workspace.

### Measure a whole assignment

Compare alternatives on the same files, hardware, settings and destinations. A useful trial is a two-card assignment of 1,500 photographs with 60 selects, captions for one client and a verified delivery. Include a correction and a delivery interruption. Record the result of a normal run separately from a failure run.

- Count keystrokes, pointer actions, trips between keyboard and pointer, interruptions, repeated decisions, waits and corrections. Break them down per frame, per card, per assignment and in total. Include the time spent reorganizing files or checking the result afterward.
- **Time to continue** runs from input until the next useful decision is possible. For culling, the correct photo must be visible. For captioning, the next field must accept the first character. A spinner appearing does not end either interval.
- **Time to completion** runs from the same input until every required result is verified. When the next step depends on a verified backup or delivery, that wait also affects time to continue. For an external handoff, measure only through confirmed acceptance.
- Record a baseline, target and measured result for repeated actions, including median and 95th percentile. Compare equivalent outcomes. An apparent saving that comes from omitted verification fails the higher priority. Include extra passes caused by a faster but incomplete workflow.

### Regression cases

| Test | Evidence to collect |
| --- | --- |
| Repetition | Compare first and subsequent cards. Count keys, clicks, disclosures, pointer switches and waits separately per frame, card and assignment. Check a narrow window, keyboard-only operation and VoiceOver. |
| Finder and clipboard | Open a JPEG, both members of a pair, and photos across two folders. Exercise an existing filter and cancelled folder access. Check paste into Finder and a text editor, including a delayed save and a newer clipboard change. |
| Selection | Compare light and dark appearances with Increase Contrast. Verify joined selection backgrounds, current-frame corners, keyboard focus and native selected items after scrolling, sorting and filtering. |
| Targeting | Invoke the same action from each entry point. Try a pinned reference, a changing filter, a frame still loading and two equal-size selections with different members. Verify the affected files and prove the others stayed unchanged. |
| Auto-advance | Rate or tag a frame in a filtered or rating-sorted view. Delay the write, then fail it. Verify one immediate move to the next frame in the original visible order and no subsequent focus change. |
| Responsiveness | During a two-destination Ingest, navigate 100 frames forward and 100 back. Repeat with rapid ratings. Measure median and 95th-percentile times from keypress to correct pixels, Save & Next to the first character in the next field, and submission to verified save. Require zero lost, duplicated or misdirected inputs. |
| File integrity | Independently reopen supported singles and RAW+JPEG pairs under each write configuration. Verify requested fields, explicit clears, preserved image data and unrelated metadata. Check the caption and credit in a delivered JPEG without its sidecar. |
| Failure and Undo | Interrupt a batch, disconnect the backup, change a sidecar externally and replace an original path. Exercise Undo and Redo after changing selection in the same session. Reopen the app, compare the files with the Log and check that nothing resumed and history is empty. Check that a failed save leaves the next caption and its insertion point intact. |

### Additional checks for the seven priorities

| Test | Evidence to collect |
| --- | --- |
| Cross-application files | Include each supported RAW family, standalone images and pairs, sidecars, embedded metadata, files previously written by other apps, unknown fields, long captions, non-Latin text and language alternatives. Compare independently before and after saving. |
| Interrupted work | Test read-only media, a full disk, card removal during a copy, loss of a network volume during verification, a dropped upload acknowledgment and an explicit Stop. Check each outcome, the persistent warning on failure, behavior on reconnect and the absence of automatic retries. |
| Folder interruption | Stop immediately before and after publication. Reopen with a replaced parent, a substituted link or an edited file. In a three-folder drop, fail the second and verify the first is reversible and the third untouched. Check Activity and Log against disk. |
| Undo and Redo | Replace distinct captions with a single value, then change the selection. Verify each original value after Undo and the intended values after Redo. Repeat with an outside edit, a partially verified job and an interruption during Undo itself. |
| Place and ordering | Type during arrivals. Caption, rename and export the same file while a separate job is active. Change a caption externally before submission. Check insertion point, draft, selection, scroll position, file versions and dependency order. |
| Defaults | Test a field inherited from each level, an explicit clear, removal of the override, unknown source data, missing GPS and a changed client template. Reopen files and verify both the value and which defaults remained unchanged. |
| Discovery and clarity | Search in another app's vocabulary. Find a gesture, modifier and custom shortcut from the relevant control. Verify labels and VoiceOver distinguish stopping a job, dismissing the popover and acknowledging a failure. |

Use the [window examples](window-design-principles.md), [review architecture](swiftui-review-architecture.md), [benchmark method](benchmark-method.md), [Save & Next measurements](save-and-next.md), [file compatibility matrix](jpeg-raw-compatibility.md) and [qualification procedures](../tools/qualification/README.md) for implementation and test details. Record skipped tests and unverified behavior explicitly.
