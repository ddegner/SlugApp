# Save & Next on the Mac

**Historical measurements.** The December 16 tests included draft checkpoints. See the current [Save & Next behavior](design-reference.md#keep-the-keyboard-with-the-work) and [rules for stored state](design-reference.md#keep-work-independent-of-presentation).

## What changed

When the caption field receives focus, the editor looks up the next and previous editable photos using the same visible shortlist and eligibility rules as Command–] and Command–[. It keeps up to two private metadata reads. Existing drafts stay in the editor. Thumbnail and Fit lookahead continue independently.

Before using a read, the app checks the image and any known paired JPEG for file changes and checks for a new, removed or changed XMP sidecar. These checks run off the main thread. A mismatch discards the stale result and requests a folder refresh. The checks use file revisions, including identity, size and timestamps. Publication still performs its own grouping, content and version checks.

The editor rechecks the active folder, source draft and live shortlist before advancing. Prepared results apply only to the same capture, lease and write generation. A ready caption can receive focus in the same navigation update, subject to window and responder checks. Other fields and slower reads retain the existing focus restoration path.

All seven caption save modes now follow the same navigation path. The original draft, save task and Undo record stay attached to the source. Moving on does not mark a save complete. A failed write keeps the draft with the original photo, sounds the error alert and flags the Log icon without taking focus from the next edit. Paste and multi-photo Apply keep their existing workflows.

## How the approaches compared

The pilot compared the original behavior, removing a focus delay, starting a read without waiting, briefly allowing the read to finish, combining those two scheduling changes, and assigning focus in the navigation update when ready. In two repeat Sidecar + JPEG runs, starting a read alone gave median focus times of 249 and 256 ms against 256 and 253 ms originally. With the direct focus change and a short allowance for the read, those times fell to 232 and 230 ms.

For image-only saves, starting the read after verification left a median 505 ms to focus in RAW-only mode against 487 ms originally in three paired runs. Reading during embedding reduced the work after verification. The final approach also prepares both directions during editing and lets the user continue before verification finishes.

## Measurement

The [caption benchmark](../tools/qualification/README.md) ran in isolated Release test hosts on an Apple silicon Mac running macOS 27.2.1. The control used the pre-optimization behavior with the same test-only completion recording. Each trial opened a fresh copy of a 2,000-photo folder, issued 20 Command–] shortcuts and typed into 19 successive destinations. Tests used generated JPEGs and disposable copies of one Sony ARW for the first 21 RAW frames. This measures a warm local workflow with repeated camera data.

Each pair alternated build order across three trials per build. The figures below use the median of the three run medians and the median of their nearest-rank 95th percentiles. Focus requires both the expected Preview title and an empty focused caption. Typing includes observing the first character through Accessibility. Save completion includes verification of requested destinations and history handling. Independent ExifTool checks run after timing.

## Results on 16 December 2026

Each cell shows the control followed by the revised build. Each row includes 60 saves and 57 first characters per build. The sequence starts with the first shortcut and ends once frame 21 has focus and all writes have completed.

| Save mode | Median focus (ms) | Median first character (ms) | Change | First character p95 (ms) | 20-photo sequence (s) |
| --- | ---: | ---: | ---: | ---: | ---: |
| Sidecar | 192 → 176 | 257 → 249 | −3.4% | 289 → 265 | 5.53 → 5.25 |
| Sidecar + JPEG | 225 → 209 | 297 → 282 | −5.1% | 332 → 304 | 6.25 → 5.91 |
| Sidecar + RAW | 215 → 181 | 296 → 254 | −14.5% | 347 → 294 | 6.40 → 5.88 |
| RAW only | 464 → 186 | 533 → 253 | −52.5% | 594 → 318 | 11.32 → 5.72 |

The two combined modes and RAW only accepted the next character sooner in every pair. Sidecar-only typing improved in two pairs and was slower in the other. The small overall difference there may be hard to notice. Percentages use unrounded measurements.

Background completion has a cost. Median time from a shortcut to the host reporting the save complete rose from 304 to 513 ms for RAW only, 295 to 334 ms for Sidecar + RAW, and 29 to 120 ms for sidecars alone. Sidecar + JPEG went from 220 to 211 ms. These times include main-thread history handling and queueing. The RAW-only sequence still finished about 5.6 seconds sooner because editing and writing overlapped. The final write finished a median 0.14 seconds after focus reached frame 21 in that mode.

The control executable SHA-256 was `2909fddcbb69a4d5ac34be9ae1f47aacd2ec86e769198bb9886494c87376e811`. The revised host was `1c1ff14467bb6cf648c62ee72156154587845a8104edb0e3a695e36ec25cb3a7`.

## Correctness and recovery

The 24 comparison runs covered 480 caption saves. One additional launch timed out waiting for the Preview key window before the first edit. A fresh launch completed that run. No measured save was retried.

Six additional 20-save runs covered JPEG only, RAW + JPEG and Sidecar + RAW + JPEG, plus RAW only on Canon CR3, Nikon NEF and Pentax DNG. Across the comparison and additional runs, ExifTool found the expected caption in all 900 requested files, including 540 on the revised build. All image-only trials on the revised host advanced before the corresponding completion record. The Nikon trial had the longest remaining wait after reaching frame 21, about 1.14 seconds. The additional trials check correctness on specific camera samples. They are single runs without matched timing controls.

In separate JPEG-only and Sony RAW-only tests, a conflicting XMP file appeared between typing and the save shortcut. The revised Release host kept the second caption focused with the newly typed text, showed one current issue in each window’s Log control and preserved the bytes of both the first image and the outside XMP file. The [automated tests](../Tests/FrameReviewAppTests/CaptionAdvanceTests.swift) also block publication, inject an error, check the sound callback count and file path, and reload both drafts from the local checkpoint.

The Mac Release build and six native UI tests passed. The targeted automated run passed 363 tests and skipped seven for optional media fixtures or a second volume. One JPEG folder-watch check missed its deadline during an earlier concurrent build. It passed in isolation and in the repeated app suites with compilation idle. The regular Release app excluded the test host’s mode and completion-log settings.
