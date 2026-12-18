# Slug: Design Philosophy

The photographer using Slug: is usually on deadline and concentrating hard, making hundreds of quick judgments in a row while ingesting, culling, handing photos to an editor, captioning and delivering to a client. Every interruption, delay or surprise breaks that concentration and costs more than the seconds it takes. The photographs are also the photographer's livelihood. Some mistakes, such as a caption on the wrong photo or a delivery missing twelve images, are found only after they can no longer be fixed. So the app has to be fast and quiet, and it also has to be exact and dependable.

## Principles in order of priority

Most decisions involve no conflict. When one does, an agreed order keeps the app consistent, so the outcome does not depend on whoever argues hardest.

1. **Protect the photographs and the archive.** Lost time can be made up. A damaged archive often cannot be repaired.
2. **Do what was commanded, and verify it.** If the photographer cannot believe the app, they have to check its work, and that costs more than any speed gained.
3. **Make changes reversible wherever possible.** Undo is what lets the app act without asking for confirmation.
4. **Protect attention and place.** If the selection moves unexpectedly, the next keystroke can land on the wrong photo.
5. **Minimize the time and effort of the whole assignment.** Remember decisions. Automate whatever the photographer has already decided, and nothing they have not.
6. **Teach through the interface.** A feature nobody finds saves no time, but teaching must never slow down an experienced photographer.
7. **Keep the interface visually quiet.** Quiet exists to serve clarity, so when an icon is ambiguous, use a word.

Implementing each rule once and separating the interface from the worker are architectural requirements that support all seven priorities. Departures require a written technical justification.

Schedule pressure is a reason to build less. It is never a reason to put a lower priority ahead of a higher one.

## Making a hard decision

1. Describe the situation in the photographer's terms. What are they doing? How often? What can go wrong when they are interrupted, when something fails or when the action repeats hundreds of times?
2. Look for a design that satisfies both priorities. Undo can eliminate a confirmation. A remembered decision can eliminate a prompt. Report an error without taking focus. Put a hint in the Command Bar. Acknowledge a command immediately and verify it afterward.
3. **Decide at the highest level where the options actually differ.** The higher priority wins only if you can name how an option would cause harm. Then choose the option that costs the lower priorities least.
4. Measure the whole assignment. Count keystrokes, pointer trips, interruptions, repeated decisions and time spent waiting. From the moment a command is issued, measure separately how soon the photographer can keep working and when the result is verified.
5. Write down the decision and the priority that settled it.

Suppose new photos arrive from a tethered camera while the photographer is captioning. Jumping to each new frame could send a caption or rating to the wrong photo, violating priorities 2 and 4. Adding the frames quietly, with a count and a key that jumps to the newest, keeps the photographer's place and teaches the shortcut.

## 1. Protect the photographs and the archive

Writing metadata must preserve image data and unrelated metadata. Imports, moves and renames follow the photographer's naming and folder rules. Move and rename paired files and sidecars together.

Follow the open standards for XMP, IPTC and Exif. Accommodate other apps without breaking those standards. Keep metadata in the files or standard sidecars so the photos stay useful even if Slug: is no longer installed.

Test every command across the formats it supports, including RAW files and sidecars, and against failures such as a card pulled out or a dropped network connection.

## 2. Do what was commanded, and verify it

The photographer must be able to issue a command and move on. A command applies to exactly the photos, fields and destinations targeted when it was issued, even if the selection, filter or sort changes a moment later.

The worker reads back the result. It checks the intended changes, verifies that unrelated metadata and image data stayed intact, compares checksums for exact copies and checks the server's acknowledgment of each upload. Once a handoff is confirmed, the receiving app or plugin is responsible for subsequent work.

**Success requires verification of the whole request.** If 499 of 500 files copy and the last one fails, the job failed. If the photographer stopped it, report it as stopped.

On failure or Stop, start no new work in that job. Safely complete or interrupt operations already underway. Discard only the job's own unpublished temporary files when safe. Keep what was already published and any unfinished drafts.

Report and log errors immediately without taking focus. Report each change as verified, failed, uncertain or unattempted. Never retry, skip ahead, resume or reverse changes on the app's own initiative.

## 3. Make changes reversible wherever possible

Undo lets the photographer work fast without fear, but only if they can predict what it will do. Follow macOS conventions. One reversible command is one Undo step, and the Edit menu names it.

Undo puts back each original value on the original photos, whatever is selected now. Redo reapplies exactly what was undone to those same photos. Both preserve the photographer's place. If another app has changed a value since, leave it alone and explain the conflict.

After a failed or stopped job, offer an explicit Undo for the verified changes that can safely be reversed. Undo and Redo follow the same verification and failure rules as the original command. Commands that cannot be undone, such as sending an email, say so before they run.

## 4. Protect attention and place

Concentration is the photographer's scarcest resource, and their hands often run a keystroke ahead of their eyes. Background work, new photos, finished jobs and errors never change the current photo, selection, focus, scroll position or unfinished text.

An error goes into the activity queue and stays visible until acknowledged. It interrupts only when the photographer is about to act on something it affects, such as sending a gallery link to an incomplete gallery.

With Auto-advance enabled, a rating or tag advances immediately using the order visible at the keystroke. A later save, refresh or failure must never advance again or pull focus back.

## 5. Minimize the time and effort of the whole assignment

Ingesting, culling, handing off, captioning and delivering can all be done from the keyboard. Provide natural pointer and trackpad interactions wherever useful. Tab follows the fields photographers use most, in the order they fill them in. It skips setup controls. Preload the photos the photographer is likely to look at next, so the screen is ready before they are.

Retyping the same credit, copyright and location wastes time and invites typos that end up in a client's archive. Remember decisions at four levels.

- **Application.** Creator details, copyright, metadata preferences and keyboard shortcuts.
- **Client.** Required fields, caption formats, naming conventions and delivery destinations.
- **Assignment.** Slug, event, location, working folders and assignment templates.
- **Photograph.** Rating, tag, color, caption and individual corrections.

The more specific level wins without changing the general default. A missing value can inherit a default. A deliberate blank stays blank. Show where each automatic value came from.

Fill in what you can from templates, variables and embedded date, time and GPS data. The slug can supply the filename and folder name. GPS can supply a location used in the caption. If a required location is missing, mark it incomplete. Never guess.

Offer handoffs that open the editor, upload to servers and prepare an email with a share link. Nothing is sent to a client without the photographer's command or a standing instruction they set up.

## 6. Teach through the interface

A clean interface hides things, and photographers on deadline do not read manuals. The Command Bar does the teaching. First it guides setup, then it teaches shortcuts for commands the photographer runs by name or from a menu. Later it suggests customizations based on what they actually do.

Every command is discoverable through the Command Bar. It understands terms from other photo apps, such as “pick,” “flag” and “collection,” and maps them to the corresponding Slug: commands.

Follow macOS conventions for menu placement. Contextual menus act on whatever was clicked. Files and folders drag, drop and rename the way they do in Finder. Every gesture or hidden feature is explained somewhere the photographer will come across it.

## 7. Keep the interface visually quiet

Show only what the current decision needs. Keep secondary functions readily accessible without cluttering the primary workflow. Avoid confirmations for actions that can be undone and success messages that have to be dismissed.

Every actionable icon has a clear tooltip explaining its function and showing any assigned shortcut. Simplicity must never cost clarity. Where an × could mean “close this popover,” use a labeled **Stop** button to stop the job.

## Architectural requirements

### Implement each rule once

If the menu, the shortcut, the button and the Command Bar each had their own code, they would drift apart and the app would become unpredictable. One engine reads metadata and one engine writes it, and custom fields reach those engines the same way standard fields do.

Every way of issuing a command shares one system for targeting, availability, execution, verification, error reporting and Undo. Extend the shared system whenever possible.

### Separate the interface from the worker

The interface shows the intended result at once so the photographer can keep going. It marks the change as pending until the worker verifies it. If verification fails, show what the file actually contains when known. Preserve unfinished text and identify any uncertainty.

The activity queue shows what is pending, running, done, stopped and failed. Operations on the same file run in the order requested, and independent work can run at the same time. The worker does not depend on the Mac interface, so it could later run remotely using the same rules.

The [design reference](design-reference.md) includes worked decisions, implementation details and tests for these principles.
