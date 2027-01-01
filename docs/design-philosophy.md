# Slug: Design Philosophy

The photographer using Slug: is usually on deadline and concentrating hard, making hundreds of quick judgments in a row while ingesting, culling, handing photos to an editor, captioning and delivering to a client. Every interruption, delay or surprise breaks that concentration and costs more than the seconds it takes. The photographs are also the photographer's livelihood. Some mistakes, such as a caption on the wrong photo or a delivery missing twelve images, are found only after they can no longer be fixed. So the app has to be fast and quiet, and it also has to be exact and dependable.

## A philosophy of interaction

**The photographer should be able to look without choosing, choose without judging and edit one photograph as they browse.**

Each square on the Contact Sheet represents **one photograph**. It can be a RAW or a Developed Image, with any Sidecars that belong to it. A known RAW and JPEG pair shares a square. A separately developed TIFF has its own square, even if the names match. The same photo keeps its identity in every view.

**Each visual cue keeps its meaning across views.**

| What I want to know | What tells me |
| --- | --- |
| Which window am I working in? | **Contrast** brings the active window forward. The quieter window keeps my place. |
| Where will my next keystroke go? | The pane or field with **keyboard focus** receives it. |
| Which photo am I looking at? | Corners frame the **focused image** among the thumbnails. |
| Which photos have I chosen to work on? | Gray backgrounds show **selection**, my temporary working set. It can be empty. |
| Which tags, ratings and colors am I seeing? | The toolbar shows the state of those **filters**. |
| Which photos do I want to consider together? | **Tags** put candidates on the Light Table. |
| How strongly do I prefer this photo? | **Stars** rank it. Zero means unrated. |
| Which category or stage does it belong to? | A **color label** records a meaning I choose. |

**Selection belongs to the task. Tags, stars and colors belong to the photograph.** These marks are saved. An unselected photo can be tagged, have five stars and carry a blue label. Changing one decision should leave the others alone.

**Filters control what I see. Marks record what I’ve decided about a photograph.** Each toolbar filter toggles with one click. Fill alone shows its state. A solid symbol means included. An outline means excluded. Clicking a tag, star or color in the toolbar never changes a photograph’s marks. I can edit those marks in Details or directly on the photograph.

**Scrolling preserves selection. Filtering narrows it.** When a photograph is filtered out, it leaves the selection. Clearing the filter brings the photograph back without selecting it again.

**Keyboard focus determines where my keystrokes go.** When I move into Caption, the field takes keyboard focus and the focused image stays the same. Return starts a new line. Escape leaves the current task first. On the Contact Sheet with nothing to close, it clears my selection and keeps my place.

**I can look up a command and change my mind. My next action should work the first time.** The Command Bar takes keyboard focus while I search. I keep control of the window. If I click a photograph, Slug: follows that click. Only a decision about my work should require me to stop and answer.

**Equivalent gestures produce the same result.** On the Contact Sheet and Light Table, a single click moves focus just like the arrow keys. The corners move and my selection stays exactly as I left it. Space and ⌘-click toggle selection. Return and a double-click open the photo for inspection.

**Navigation and inspection preserve selection.** I can browse, zoom in or inspect a photograph outside the selected group. When I return, my selection is exactly as I left it, even if it was empty.

**Finish the edit before moving on.** Direct edits to one photo save automatically. I can move freely between fields in a batch edit or paste. When I leave, I see how many photos will change and have two choices. **Apply** is the default. Return confirms it and I continue once the save succeeds. **Discard** continues without saving. If a save fails, I stay with the photos and the work I need to fix.

**Views change how I look.** The Contact Sheet gives me an overview of a folder. In Preview I inspect and work on one photograph at a time. My selection stays on the Contact Sheet. Compare holds a reference still while I work on the candidate. The Light Table brings tagged photos together so I can arrange and narrow the set. The filmstrip lets me browse without disturbing my choices. Details tells me about the photograph. Hover tells me about its files.

**Keep the photographs constant.** When I switch between Contact Sheet and Preview, the inactive window softens its controls and markings. I can still see where I was and what I chose. The photographs keep their color and brightness on either display.

**Every action has a visible target.** I should know what the next key will affect before I press it. The [interaction reference](design-reference.md#one-meaning-for-each-cue) describes how to make that promise visible and test it.

## How a command works

**Do exactly what the photographer asked. Leave everything else alone.**

Every command has two steps.

### 1. Understand

Keep the photographs, files, fields, order and destination the photographer chose. Remember decisions already made. Ask only for a choice or value the command needs.

**Export always uses the selection.** Every destination requires at least one selected photograph.

**Among thumbnails, I edit my selection. With nothing selected, I edit the focused image. When inspecting one photograph, I edit that photograph.** This holds for tags, stars, colors, captions and pasted metadata. When I edit a group, Details tells me how many photos will change.

I can click or arrow through photos on the Contact Sheet or Light Table and caption each one without selecting it. Once I select A, I can click C while finishing A’s caption. Ordinary browsing keeps my choices. When I’ve selected just one thumbnail, Save & Next moves my selection and focus to the next editable photo.

With A and B selected and C focused, rating from the thumbnails changes A and B. Open C for inspection and only C receives the rating. Export still uses A and B. In Compare the reference stays pinned while I edit the candidate.

File commands such as Rename and Move to Trash require a selection among thumbnails. During inspection they act on that photograph alone. A menu opened on a specific photo names the photo or group it will affect.

Where a drag begins determines what was selected.

- **From Finder — operate on the explicitly dragged files.**
- **From Slug: — operate on the photograph and its companions.**

The photographer chooses fields as well as files. Ingest writes every checked field, including defaults. Unchecked fields stay as they are.

### 2. Execute

Show the intended change immediately so the photographer can keep working. Within each queue, finish commands in the order they were accepted, one at a time. Independent workers can continue.

If the photographer finishes a caption and immediately chooses Rename or Export, save the caption first.

Use the file as it is when the command runs. Time spent waiting in a queue is no reason to check it again.

**Trust the worker. Verify only what the underlying operation cannot reliably report. Prove everything else through testing.**

If work fails or is interrupted, establish what changed. Preserve completed work and keep unfinished edits available for correction. Say what remains and offer one Undo for the changes that can safely be reversed.

## Principles in order of priority

Most decisions involve no conflict. When one does, an agreed order keeps the app consistent, so the outcome does not depend on whoever argues hardest.

1. **Protect the photographs and the archive.** Lost time can be made up. A damaged archive often cannot be repaired.
2. **Do what was commanded.** If the photographer cannot believe the app, they have to check its work, and that costs more than any speed gained.
3. **Make changes reversible wherever possible.** Undo is what lets the app act without asking for confirmation.
4. **Protect attention and place.** If the selection moves unexpectedly, the next keystroke can land on the wrong photo.
5. **Minimize the time and effort of the whole assignment.** Remember decisions. Automate whatever the photographer has already decided, and nothing they have not.
6. **Teach through the interface.** A feature nobody finds saves no time, but teaching must never slow down an experienced photographer.
7. **Keep the interface visually quiet.** Quiet exists to serve clarity, so when an icon is ambiguous, use a word.

Two architectural decisions support all seven priorities. Define each command once. Separate the interface from the worker.

Schedule pressure is a reason to build less. It is never a reason to put a lower priority ahead of a higher one.

## Making a hard decision

Ask four questions when designing a command.

- **What did the photographer ask for?** Which photographs, files or fields did they choose?
- **What information does this action need?** Has the photographer already supplied it?
- **What should change?** What must stay exactly as it is?
- **What counts as success?** Does the operation already tell us enough?

When priorities conflict, use their order to decide.

1. Describe the situation in the photographer's terms. What are they doing? How often? What can go wrong when they are interrupted, when something fails or when the action repeats hundreds of times?
2. Look for a design that satisfies both priorities. Undo can eliminate a confirmation. A remembered decision can eliminate a prompt. Report an error without taking focus. Put a hint in the Command Bar. Show a rating immediately while the worker saves it.
3. **Decide at the highest level where the options actually differ.** The higher priority wins only if you can name how an option would cause harm. Then choose the option that costs the lower priorities least.
4. Measure the whole assignment. Count keystrokes, pointer trips, interruptions, repeated decisions and time spent waiting. From the moment a command is issued, measure separately how soon the photographer can keep working and when the work finishes.
5. Ask whether the same result is possible with less code, fewer steps or fewer interruptions. Write down the decision and the priority that settled it.

Suppose new photos arrive from a tethered camera while the photographer is captioning. Jumping to each new frame could send a caption or rating to the wrong photo, violating priorities 2 and 4. Adding the frames quietly, with a count and a key that jumps to the newest, keeps the photographer's place and teaches the shortcut.

## 1. Protect the photographs and the archive

**A photo is what the photographer selects, edits and delivers.** Files have roles. A RAW holds camera data. A Developed Image holds a rendering made by a camera or an application. A Sidecar carries metadata or adjustments for one photo. Name a specific format when it changes what the photographer can do.

Give each developed image its own identity unless a known pairing makes it part of one photo. Matching names alone do not justify sharing edits. Establish which photo owns each sidecar before reading, writing or moving it. If the owner is uncertain, leave the file alone.

Writing metadata must preserve image data and unrelated metadata. Changing a rating leaves the caption, credit, subject codes and image untouched.

Imports, moves and renames follow the photographer's naming and folder rules. When the photographer moves or renames a photograph, keep its companions with it. Respect explicit choices about which parts to copy or deliver.

A Contact Sheet represents a folder. What the folder can hold is independent of what the Contact Sheet can show. Accept any files dragged from Finder and follow Finder’s rules for moving or copying them. A lone XMP goes into the folder even though it has no thumbnail of its own.

Follow the open standards for XMP, IPTC and Exif. Accommodate other apps without breaking those standards. Keep metadata in the files or standard sidecars so the photos stay useful even if Slug: is no longer installed.

### Start each session from the files

**The photograph’s files are the source of truth for its metadata.** In each new session, read the photograph’s images and sidecars in the photographer’s chosen order. Never restore unsaved metadata or resume an earlier session’s writes.

Metadata drafts and pending saves live in memory for the current session only. On Quit, let pending saves finish. If any edit remains unsaved or unconfirmed, warn the photographer and give them a chance to stay and fix it before quitting.

## 2. Do what was commanded

The photographer must be able to issue a command and move on. A command applies to exactly the photos, fields and destinations targeted when it was issued, even if the selection, filter or sort changes a moment later.

What counts as completion depends on the request. A successful rename is enough. Opening a photograph in another application is complete when that application accepts the handoff. A backup promises an exact copy, so the worker compares checksums. For an upload, the worker needs confirmation for each photograph.

**Success means completing the whole request.** If 499 of 500 files copy and the last one fails, the job failed. If the photographer stopped it, report it as stopped. If a connection drops before the last upload is acknowledged, say that its outcome is unknown.

On failure or Stop, start no new work in that job. Safely complete or interrupt operations already underway. Keep completed changes. Discard only the job’s own unpublished temporary files when safe.

Use the results already recorded. Investigate only what remains uncertain. Report what succeeded, what failed, what is unknown and what never started. Never retry, skip ahead, resume or reverse changes on the app's own initiative.

## 3. Make changes reversible wherever possible

Undo lets the photographer work fast without fear, but only if they can predict what it will do. Follow macOS conventions. One reversible command is one Undo step, and the Edit menu names it. When the scope is clear, move the photos to Trash immediately and offer Undo.

Undo puts back each original value on the original photos, whatever is selected now. Redo reapplies exactly what was undone to those same photos. Both preserve the photographer's place.

Slug: must recognize its own changes. If the photographer rates a photo and then moves it to Trash, the first Undo restores the photo and the second restores its previous rating. Redo must work just as reliably, however many times the photographer repeats the sequence.

Trust the worker’s record of what it restored. A change in file status alone should never strand the photographer halfway through Undo or Redo. Check for conflicts where Slug: could overwrite a file or discard an edit. If there is a conflict, preserve the work and explain what stopped the command.

After a failed or stopped job, offer one Undo for the completed changes that can safely be reversed. Undo and Redo follow the same execution and failure rules as the original command. Commands that cannot be undone, such as sending an email, say so before they run.

## 4. Protect attention and place

Concentration is the photographer's scarcest resource, and their hands often run a keystroke ahead of their eyes. Background work, new photos, finished jobs and errors never change the focused image, selection, keyboard focus, scroll position or unfinished text.

Report an error in Activity as soon as it is known. Keep it visible until acknowledged. A single failed command calls for one acknowledgment, with the individual file results available for inspection. Interrupt only when the photographer needs to make a decision, such as whether to share a link to an incomplete gallery.

With Auto-advance enabled, a rating or tag advances immediately using the order visible at the keystroke. A later save, refresh or failure must never advance again or pull focus back.

## 5. Minimize the time and effort of the whole assignment

Ingesting, culling, handing off, captioning and delivering can all be done from the keyboard. Provide natural pointer and trackpad interactions wherever useful. Tab follows the fields photographers use most, in the order they fill them in. It skips setup controls. Preload the photos the photographer is likely to look at next, so the screen is ready before they are.

Remember decisions where the photographer makes them. Creator details and preferences apply across jobs. A slug and an ordinary template are enough to carry an assignment across cards and reuse a client’s conventions. Do not build client or assignment databases. A correction to an individual photograph belongs to that photograph.

The more specific choice wins without changing the general default. When filling in a form, a missing value can inherit a default. A deliberate blank stays blank. When reading a photograph, use the photographer’s chosen priority order for each field.

During Ingest, the checkmark is the instruction to write. Suppose Creator Details fills in Credit. Leaving it checked replaces an existing credit or a deliberate blank on the ingested copy. Unchecking it preserves the incoming value.

Fill in what the photographer has authorized from templates, variables and embedded date, time and GPS data. Never guess.

**Metadata is optional unless required by the chosen operation.**

Slug: maintains no client-specific list of required fields. If a command needs missing metadata, explain which photographs are affected, what is missing and why it is needed. Preserve the photographer’s setup so they can correct it and continue.

A missing caption shouldn’t prevent a photograph from being exported. A missing Job ID should pause the export if the destination folder name depends on it.

The photographer initiates delivery. Keep the plugin API general. Client-specific delivery automation is outside the product. A template, folder or previous delivery grants no permission to send.

## 6. Teach through the interface

A clean interface hides things, and photographers on deadline do not read manuals. The Command Bar does the teaching. First it guides setup, then it teaches shortcuts for commands the photographer runs by name or from a menu. Later it suggests customizations based on what they actually do.

Every command is discoverable through the Command Bar. Searching for a command by name puts it first. The Command Bar understands terms from other photo apps, such as “pick,” “flag” and “collection,” and maps them to the corresponding Slug: commands.

Follow macOS conventions for menu placement. Contextual menus make clear whether a command applies to the clicked photo or the selection. Files and folders drag, drop and rename the way they do in Finder. Every gesture or hidden feature is explained somewhere the photographer will come across it.

## 7. Keep the interface visually quiet

Show only what the current decision needs. Keep secondary functions readily accessible without cluttering the primary workflow. Avoid confirmations for actions that can be undone and success messages that have to be dismissed.

**Hover explains what’s under the pointer and leaves it alone.** On a thumbnail, show which files belong to the photo, how much space they take and anything that changes what the photographer can do with them. Leave the photograph’s metadata in Details. Hover never moves focus, changes selection or touches the files.

Every actionable icon has a clear tooltip explaining its function and showing any assigned shortcut. Simplicity must never cost clarity. Where an × could mean “close this popover,” use a labeled **Stop** button to stop the job.

## Architectural requirements

### Define each command once

If the menu, the shortcut, the button and the Command Bar each decided what a command meant, they would drift apart and the app would become unpredictable.

Each command defines what it acts on, when it is available, what it changes, what counts as success and how to undo it. Every way of issuing that command uses the same definition. The interface presents it. The worker executes it. Neither adds its own rules.

One engine reads metadata and one engine writes it. The command names the fields and required destinations. The writer alone reports what reached each file and whether the save succeeded. Every part of Slug: uses that result.

Let photographers arrange the supported fields. Do not build custom metadata field editors.

Implement each rule once. Correct it at its source and remove superseded code. Extend the shared system whenever possible. Document the technical reason for any departure.

### Separate the interface from the worker

The interface captures the photographer’s choices and remains ready for the next command while the worker is busy. The worker uses those choices even if the photographer moves on or closes the window.

If the photographer rates a frame four stars and immediately changes it to five, show five at once. The worker saves four and then five. Completion of the first save must never put four stars back on screen.

Track pending work internally. A successful save needs no message or field label. Report a failed or uncertain save without taking focus. Preserve unfinished text and show what the file actually contains when known.

The activity queue shows what is pending, running, done, stopped and failed. The worker does not depend on the Mac interface, so it could later run remotely using the same rules.

### Slug Server

**Generate previews beside the photographs. Remember them on the Mac.**

The photographer can start with an unfamiliar folder. Work begins when they open it. Serve the photographs they can see first, then the few they are likely to inspect next. Use idle time to finish the open Contact Sheet. Leave the rest of the archive alone. End the worker when the session and its accepted work are settled.

**Losing a cache should cost only time.** The photographs and their sidecars hold the photographer’s decisions. Each Mac can forget every thumbnail without losing a single rating.

**Protect the next keystroke.** Keep focus, selection and unfinished text with the photographer. Distance cannot change which photo an instruction affects. A late preview or confirmation must never undo a newer decision.

**Account for every edit.** When a connection breaks, ask the worker what reached disk. Preserve the difference between a verified change, a failure and an unknown result. Never repeat an edit just because its reply was lost.

### Keep safeguards proportionate

**What mistake by Slug: does this check prevent?** Keep the simplest protection where that mistake could happen. Trust the operating system and the worker to perform their responsibilities. Remove duplicate checks.

Don’t add checks or tests for the possibility that another app might edit a file while a command waits in the queue. Protect an unfinished draft or a later edit that Undo could erase.

### Test the software

Test the result the photographer expects. Exercise the supported formats, including RAW files and sidecars, and real failures such as a card pulled out or a dropped network connection.

Prove in tests that rating a photograph preserves its caption and image data. Repeating that comparison on every keystroke adds unnecessary work. If a test requires the wrong behavior, correct the test alongside the code.

The [design reference](design-reference.md) includes worked decisions, implementation details and tests for these principles.

**The photographer should be able to give an instruction, trust Slug: to carry it out and move on.**
