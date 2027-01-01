# Slug: Design Philosophy

The photographer using Slug: is usually on deadline and concentrating hard, making hundreds of quick judgments in a row while ingesting, culling, handing photos to an editor, captioning and delivering to a client. Every interruption, delay or surprise breaks that concentration and costs more than the seconds it takes. The photographs are also the photographer's livelihood. Some mistakes, such as a caption on the wrong photo or a delivery missing twelve images, are found only after they can no longer be fixed. So the app has to be fast and quiet, and it also has to be exact and dependable.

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
2. Look for a design that satisfies both priorities. Undo can eliminate a confirmation. A remembered decision can eliminate a prompt. Report an error without taking focus.
3. **Decide at the highest level where the options actually differ.** The higher priority wins only if you can name how an option would cause harm. Then choose the option that costs the lower priorities least.
4. Measure the whole assignment. Count keystrokes, pointer trips, interruptions, repeated decisions and time spent waiting. From the moment a command is issued, measure separately how soon the photographer can keep working and when the work finishes.
5. Ask whether the same result is possible with less code, fewer steps or fewer interruptions. Write down the decision and the priority that settled it.

Suppose new photos arrive from a tethered camera while the photographer is captioning. Jumping to each new frame could send a caption or rating to the wrong photo. [Adding the frames quietly](design-reference.md#worked-decisions) keeps the photographer's place.

## A philosophy of interaction

**The photographer should be able to look without choosing, choose without judging and edit one photograph as they browse.**

**Every action has a visible target.** I should know what the next key will affect before I press it. Keyboard focus determines where my keystrokes go. The focused image is the photograph I’m looking at. My selection is the set of photographs I’ve chosen to work on. It can be empty.

**Navigation and inspection preserve selection.** I can browse, zoom in or inspect a photograph outside the selected group. When I return, my selection is exactly as I left it, even if it was empty.

**Selection belongs to the task. Tags, stars and colors belong to the photograph.** Changing one decision should leave the others alone.

**Filters control what I see. Marks record what I’ve decided about a photograph.** Scrolling preserves selection. Filtering narrows it.

Each visual cue keeps its meaning across views. Equivalent gestures produce the same result. When I switch windows, I can still see where I was and what I chose. The photographs keep their color and brightness on either display.

I can look up a command and change my mind. My next action should work the first time. Only a decision about my work should require me to stop and answer.

## How a command works

**Do exactly what the photographer asked. Leave everything else alone.**

### 1. Understand

Keep the photographs, files, fields, order and destination the photographer chose. Remember decisions already made. Ask only for a choice or value the command needs.

Among thumbnails, I edit my selection. With nothing selected, I edit the focused image. When inspecting one photograph, I edit that photograph. Export always uses the selection.

### 2. Execute

Show the intended change immediately so the photographer can keep working. Carry out their instructions in the order they gave them. Independent work can run at the same time.

What counts as completion depends on the request. If work fails or is interrupted, establish what changed. Preserve completed work and keep unfinished edits available for correction.

## 1. Protect the photographs and the archive

**A photo is what the photographer selects, edits and delivers.** The same photo keeps its identity in every view. Matching names alone do not justify sharing edits. Establish which photo owns each sidecar before reading, writing or moving it. If the owner is uncertain, leave the file alone.

Writing metadata must preserve image data and unrelated metadata. Changing a rating leaves the caption, credit, subject codes and image untouched.

Imports, moves and renames follow the photographer's naming and folder rules. When the photographer moves or renames a photograph, keep its companions with it. Respect explicit choices about which parts to copy or deliver.

Follow the open standards for XMP, IPTC and Exif. Accommodate other apps without breaking those standards. Keep metadata in the files or standard sidecars so the photos stay useful even if Slug: is no longer installed.

### Start each session from the files

**The photograph’s files are the source of truth for its metadata.** Read the images and sidecars in the photographer’s chosen order.

## 2. Do what was commanded

The photographer must be able to issue a command and move on. A command applies to exactly the photos, fields and destinations targeted when it was issued, even if the selection, filter or sort changes a moment later.

**Success means completing the whole request.** If 499 of 500 files copy and the last one fails, the job failed. If the photographer stopped it, report it as stopped. If a connection drops before the last upload is acknowledged, say that its outcome is unknown.

On failure or Stop, start no new work in that job. Report what succeeded, what failed, what is unknown and what never started. Never retry, skip ahead, resume or reverse changes on the app’s own initiative.

## 3. Make changes reversible wherever possible

Undo lets the photographer work fast without fear, but only if they can predict what it will do. One reversible command is one Undo step.

Undo puts back each original value on the original photos, whatever is selected now. Redo reapplies exactly what was undone to those same photos. Both preserve the photographer's place.

Check for conflicts where Slug: could overwrite a file or discard an edit. If there is a conflict, preserve the work and explain what stopped the command.

After a failed or stopped job, offer one Undo for the completed changes that can safely be reversed. Undo and Redo follow the same execution and failure rules as the original command. Commands that cannot be undone, such as sending an email, say so before they run.

## 4. Protect attention and place

Concentration is the photographer's scarcest resource, and their hands often run a keystroke ahead of their eyes. Background work, new photos, finished jobs and errors never change the focused image, selection, keyboard focus, scroll position or unfinished text.

Report an error as soon as it is known. Keep it visible until acknowledged. Interrupt only when the photographer needs to make a decision, such as whether to share a link to an incomplete gallery.

## 5. Minimize the time and effort of the whole assignment

Ingesting, culling, handing off, captioning and delivering can all be done from the keyboard. Provide natural pointer and trackpad interactions wherever useful.

Retyping the same credit, copyright and location wastes time and invites typos that end up in a client's archive. Remember decisions where the photographer makes them. A correction to an individual photograph belongs to that photograph.

The more specific choice wins without changing the general default. When filling in a form, a missing value can inherit a default. A deliberate blank stays blank.

Fill in what the photographer has authorized from templates, variables and embedded date, time and GPS data. Never guess.

**Metadata is optional unless required by the chosen operation.** If a command needs missing metadata, explain which photographs are affected, what is missing and why it is needed. Preserve the photographer’s setup so they can correct it and continue.

The photographer initiates delivery. A template, folder or previous delivery grants no permission to send.

## 6. Teach through the interface

A clean interface hides things, and photographers on deadline do not read manuals. The Command Bar does the teaching. What it teaches changes over time, from setup to shortcuts to customizations based on what the photographer actually does.

Every command is discoverable through the Command Bar. Use terms photographers already know. Every gesture or hidden feature is explained somewhere the photographer will come across it.

## 7. Keep the interface visually quiet

Show only what the current decision needs. Keep secondary functions readily accessible without cluttering the primary workflow. Simplicity must never cost clarity.

Avoid confirmations for actions that can be undone and success messages that have to be dismissed.

## Architectural requirements

### Define each command once

If the menu, the shortcut, the button and the Command Bar each decided what a command meant, they would drift apart and the app would become unpredictable.

Each command defines what it acts on, when it is available, what it changes, what counts as success and how to undo it. Every way of issuing that command uses the same definition. The interface presents it. The worker executes it. Neither adds its own rules.

One engine reads metadata and one engine writes it. The writer alone reports what reached each file and whether the save succeeded. Every part of Slug: uses that result.

Implement each rule once. Correct it at its source and remove superseded code. Extend the shared system whenever possible. Document the technical reason for any departure.

### Separate the interface from the worker

The interface captures the photographer’s choices and remains ready for the next command while the worker is busy. The worker uses those choices even if the photographer moves on or closes the window.

A late result must never replace a newer edit. Report a failed or uncertain save without taking focus. Preserve unfinished text and show what the file actually contains when known.

### Slug Server

**The photographer can start with an unfamiliar folder.** Serve the photographs they can see first. Leave the rest of the archive alone.

**Losing a cache should cost only time.** The photographs and their sidecars hold the photographer’s decisions.

**Protect the next keystroke.** Distance cannot change which photo an instruction affects. A late preview or confirmation must never undo a newer decision.

**Account for every edit.** Preserve the difference between a verified change, a failure and an unknown result. Never repeat an edit just because its reply was lost.

### Keep safeguards proportionate

**What mistake by Slug: does this check prevent?** Keep the simplest protection where that mistake could happen. Remove duplicate checks.

Trust the operating system and the worker to perform their responsibilities. Verify only what the underlying operation cannot reliably report. Prove everything else through testing.

### Test the software

Test the result the photographer expects. Exercise the supported formats, including RAW files and sidecars, and real failures such as a card pulled out or a dropped network connection.

If a test requires the wrong behavior, correct the test alongside the code.

The [design reference](design-reference.md) describes how Slug: should work, and the [verification checklist](verification-checklist.md) explains how to test that behavior.

**The photographer should be able to give an instruction, trust Slug: to carry it out and move on.**
