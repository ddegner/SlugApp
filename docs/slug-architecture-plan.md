# Slug: architecture plan for the Mac app

**Mac implementation · 16 December 2026 · baseline `c9cb975`**

**Historical plan.** This document records the Mac refactor, its measurements and a proposal for a future worker. The [design manifesto](design-philosophy.md) governs new decisions. See the [source](../Sources) for the current implementation and the design reference for [command targets](design-reference.md#targets) and [job recovery](design-reference.md#jobs).

The Mac app now has a shared command path and one metadata target for the editor and transfers. The Contact Sheet and Light Table can select two groups of the same size with different members. Save and Embed use the photos in the originating view. Filtering drops newly hidden photos. The default remains Sidecar + JPEG.

## Implementation and checks

- [Selection tests](../Tests/FrameReviewAppTests/SurveyTests.swift) cover overlapping groups, a dirty draft, exact saved sidecars, stale targets and two directions of Embed confirmation. [Command actions](../Sources/FrameReviewApp/AppShell/ReviewCommandActions.swift) provide availability, presentation and execution. [Context menus](../Sources/FrameReviewApp/Review/PhotoContextMenu.swift) retain explicit clicked targets. New command IDs start unassigned. Existing keyboard bindings survive migration.
- [FrameReviewMetadata](../Sources/FrameReviewMetadata) uses Foundation, CryptoKit and the existing Adobe bridge. The [package](../Package.swift) gives the app its existing Core API through [type aliases](../Sources/FrameReviewCore/MetadataTypes.swift). The engine owns the packet, template, grouping, compatibility, rendering and verification rules. [Core](../Sources/FrameReviewCore/XMPStore.swift) supplies file access and Mac readback, then publishes the result. CR2, ORF and PEF retain their qualification gates.
- [MetadataSaveCoordinator](../Sources/FrameReviewApp/Metadata/MetadataSaveCoordinator.swift) tracks pending work, schedules autosaves and retains exchange identities while scans arrive. [Undo and Redo](../Sources/FrameReviewApp/Review/WorkspaceUndo.swift) promote cached pixels only after the verified revision matches. [FileOperations](../Sources/FrameReviewCore/FileOperations.swift) remains one actor, with separate files for plans, execution, verification, history, recovery, storage, jobs and the journal. The original six forms of saved data were reopened using disposable fixtures, including an interrupted batch and pending Ingest.
- [Qualification](../tools/qualification/README.md) checks test discovery and required camera coverage. The [mode matrix](jpeg-raw-compatibility.md#save-mode-matrix) matched the original Release output for all 63 cases on a generated JPEG, Sony A7 III ARW, Nikon Z 6 NEF, Canon EOS R CR3 and Pentax K10D DNG. All nine expected refusals preserved their inputs. A second Nikon and a Ricoh GR III DNG matched too. ExifTool independently confirmed caption and rating for the five initial files and their sidecars. Interrupted RAW intent recovery passed on all four pinned originals. Staging denial, cancellation and replacement before exchange reported no publication. Replacement after exchange reported uncertainty.
- The Mac checks below cover this extraction. Additional camera variants, special JPEG fixtures and multiple physical volumes have separate qualification requirements. No server, Linux target or transport was added.

### Metadata edits, December 17

**Historical implementation.** The scheduling and readback described below reflect the December 17 build. See the current [command order](design-reference.md#one-command-has-one-outcome) and [metadata save criteria](design-reference.md#stop-at-the-first-failure).

A command captures its target photos, read order and destinations before work can suspend. The coordinator keeps accepted edits in order for each photo, including repeated corrections and overlapping groups. Ordinary group ratings and colors can proceed on other photos while one photo is busy. A group toggle needs the current tags to decide whether it sets or clears the group. A destination conflict requires preflight before publishing changes. Caption typing retains the existing 450 ms debounce.

The photo views read the latest displayed marks. Filters use resolved tags so a speculative badge cannot move the selection. The progress popup uses the same set of photo IDs in either window, including accepted reads, active writes and scheduled autosaves. Undo takes its place at acceptance and publishes a receipt after verification. The UI does no file I/O on this path.

The first source that owns each field supplies its value. An explicit clear owns the field. Lightweight and full mark reads use the same resolver. A save checks the proposed fields against higher priority sources and verifies each requested image independently. The final image-only check uses the capture’s original read order after every target finishes. New transfers persist the selected order and reader version. See the [review and measurement log](antigravity-review.md#metadata-consistency-review-december-17-2026).

### Mac validation record

On macOS 27.2.1, the 92 model and workflow groups reported 1,351 Swift Testing passes and 205 XCTest passes. The run recorded 40 Swift Testing skips and 12 XCTest skips. After retrieving the pinned samples, the skipped RAW intent recovery test passed separately with all four cases. Both folder-change tests that missed deadlines during compilation passed in the full run and in three isolated repeats with the same timeouts.

After the last toolbar and Apply changes, 171 focused tests and the normal Release build passed. All seven final native workflows passed in the isolated Release host. They exercised keyboard Save & Next and Previous, pasting to one or several photos, saved caption Undo and Redo in both windows, a shared selection, Copy and Rename. An earlier native pass caught Escape leaving a shortcut conflict open. The corrected case passed on rerun. The entire native UI suite was not run. These checks do not constitute a VoiceOver session or full camera certification.

The original and final Release binaries ran the same [matched photo copy workload](../Sources/FrameReviewBenchmark/main.swift) in three alternating pairs. Median time to transfer 3,000 files increased from 918 to 943 ms (+2.7%). Median throughput fell from 3,266 to 3,181 files/s (−2.6%). The 63-case save-mode process, including in-place RAW writes, peaked at 213.6 MiB before and 212.7 MiB after (−0.4%). This process measurement includes file reads and validation.

### Release timings for 2,000 generated photos

Three alternating pairs used fresh test host sessions and 1,160 × 800 windows. The table compares medians across the three runs of each build. Each latency percentile uses the nearest-rank observation within a run. Save & Next includes independent sidecar readback and restored field focus. Peak memory is the highest resident size sampled during Preview navigation in each run.

| Measure | Original | Refactored | Change |
| --- | ---: | ---: | ---: |
| First grid photo visible | 871.7 ms | 862.8 ms | −1.0% |
| Warm Preview p95 | 26.2 ms | 25.0 ms | −4.2% |
| Save & Next p95 | 304.8 ms | 230.8 ms | −24.3% |
| Sampled peak memory | 1,239 MiB | 1,277 MiB | +3.0% |

The accepted runs verified all 240 warm Preview targets and 120 caption saves. The first generator reused patterns, so those timings were discarded. One additional calibration attempt had duplicate frames and was rerun. The roughly 1 ms Preview difference is below the 16.7 ms median capture interval. Rapid held-key events coalesced, so this comparison establishes no held-key throughput result. No prolonged soak was performed.

Release host SHA-256 digests identify the original `1d3ee5f5175a527135a649708c997957a464e4c827f2313e8b68aef179561933` and refactored `c0161356f259af14ba2bcc40f0bc20792e151292c67f84c48b92e8665930e8b3` executables.

The [Save & Next follow-up](save-and-next.md) measures typing and save completion separately. Its timings use the refactored app as the starting point and a new benchmark protocol.

## Three decisions and their owners

| Decision | Owner | Result |
| --- | --- | --- |
| Which photographs does this command affect? | `FrameReviewApp` uses `ReviewTab` and the originating window | A command with a title, checkmark, availability, disabled reason and action. A workflow gets the exact ordered targets when it commits to them. |
| What should change in each photograph? | One new Swift target, `FrameReviewMetadata`, using the existing `CAdobeXMP` target | A resolved edit, compatible destinations, rendered bytes or a bounded edit, and checks for the result. |
| Can we safely apply the edit and prove what happened? | `FrameReviewCore` on macOS, with the app coordinating user actions and existing journals | File and folder identity checks, native readback, publication, receipts, Undo and recovery. |

The dependency direction is `FrameReviewApp → FrameReviewCore → FrameReviewMetadata → CAdobeXMP`. The app keeps importing Core. Both the editor and transfers use the same implementation of each writer. The engine accepts values and bytes. It cannot open a path, replace an original, run an actor queue or decide which window is active.

Keep the AppKit grid, preview pipeline, native keyboard handling and current window layout. This round excludes Linux builds and trials, a server process, SSH, remote browsing and a general filesystem interface.

## Findings on the original revision

The original checkout contained 82,528 lines in 273 Swift source files. `XMPStore.swift` has 6,389 lines and `FileOperations.swift` has 5,797. Of the 52 files extending `Workspace`, 23 are in Transfers and 8 in Metadata. Success means each decision has one owner. A lower file count alone would tell us little.

| Finding | Evidence and decision |
| --- | --- |
| Embed can prepare the other window's photos | **Reproduced at the command boundary on Mac.** The sheet selected A and B. With Light Table active, an explicit Contact Sheet `.embedJPEG` command [prepared A and C](../Sources/FrameReviewApp/Metadata/WorkspaceEmbeddedMetadata.swift). With the roles reversed, the Light Table command prepared A and B. Both counts were two. The test stopped at the confirmation request. It did not exercise a native click or publish an edit. |
| Light Table's inspector can choose another photo | **Reproduced on Mac.** The sheet focused A and Light Table focused C. [InspectorPresentationSnapshot](../Sources/FrameReviewApp/Metadata/ContactSheetInspectorPresentation.swift) chose A. [MetadataInspector](../Sources/FrameReviewApp/Metadata/MetadataInspector.swift) also obtains its group scope from the globally active window. Fix both paths. |
| A sheet filter can interrupt an unchanged Light Table draft | **Reproduced on Mac.** The sheet selected A and B, Light Table selected A and C. Narrowing the sheet to A registered a departure prompt for a dirty A and C draft. After the filter, A and C were still selected on Light Table. [selectionMetadataScopeChanges](../Sources/FrameReviewApp/Metadata/WorkspaceSelectionMetadata.swift) compares sheet membership on both sides. |
| Commands have inconsistent rules | Only Light Table in the 14-action `PhotoContextActions` list directly uses the shared resolver. Several other actions already share lower-level execution. Save has several entry points with different checks. Consolidate the decisions and keep the existing writers. Window overrides already use `isChecked` for filmstrip position, panels and linked zoom. |
| Other window issues need a native test | `PreviewView` hides the footer and toolbar in Light Table. The tag handler already handles Light Table selection. Preview and Compare share the sheet's visible index, and `surveyHasFocus` preserves some window context. Treat the frame counter as preventive cleanup. Test Batch Template and Move and Open as their utility windows take focus. |
| Adobe belongs with the JPEG codec | `JPEGExtendedXMP` uses merge and compact, and `JPEGXMP` uses package. A standalone Mac test linked the current Debug bridge with Expat and the C++ runtime, without direct Apple framework links. Package → merge → compact retained a 76,000-byte field and distinct default and French titles. Preserve the vendored translation patch, limits, entity restrictions and notices. |
| XML behavior affects stored metadata | A Mac probe found zero child nodes for a single space in `rdf:li`, while whitespace-preserving serialization retained that space. A newly added prefixed rating attribute resolved correctly on this Mac. Keep regression cases for both. The [Swift Foundation project](https://github.com/swiftlang/swift-corelibs-foundation) describes compatibility with the separate non-Darwin implementation as best effort. Linux behavior remains untested. |

These are baseline observations from temporary Mac programs. The links point to the corresponding code after the refactor.

## Stage 1 · Establish a trustworthy baseline

- Capture all three reproductions alongside `SurveyTests.commandsUseTheSelectionInTheirOwnWindow`. Create disposable JPEGs named `A-portrait`, `B-portrait` and `C`. Tag A and C, filter the sheet by `portrait`, then choose C on Light Table to check Details. Select all on the sheet and Command-click C on Light Table to build the two overlapping groups. Exercise Embed in both directions. With a dirty Light Table headline, narrow the sheet filter to `A-portrait` and verify no departure. Then filter out A and verify that a genuine membership change still protects the draft.
- Initialize AppKit on the main actor before creating `NSHostingMenu` in the isolated Survey test. Run it alone, then in the native suite. Check other menu tests individually before changing their setup.
- Audit fixture guards, empty parameter lists and loops that can run zero assertions. Report absent optional files as skipped locally. In qualification, require a manifest of expected cases and compare it with executed results. A missing required camera or an unexecuted writer leaves qualification incomplete. Track optional second-volume coverage separately.
- Save sanitized, pre-refactor examples of `Transfers.sqlite`, `BatchUndo` property lists, `MetadataWrites/*.json`, `MetadataDrafts.json`, preferences and shortcut sets. Test opening old data, writing it back, resuming interrupted jobs, restoring Undo and exercising SQLite summary triggers and reservation queries against actual `FileJobItem` JSON keys.
- Record baseline Release measurements before changing either path. Align the older selection note in `docs/implementation-plan.md` with the README and tests. Document the existing Sidecar + JPEG default. Keep unrelated historical link and shortcut cleanup separate.

**Exit check** — Each new failure has a reproducible case. Test reports distinguish passed, skipped and missing coverage. The pre-change files and measurements are available for comparison.

## Stage 2 · Make each view agree with its commands

### Fix the three reproduced failures

Keep one selection in `ReviewTab`. Derive focus, ordered visible IDs and selection scope for a specific review window and mode. Feed that same information to the inspector snapshot, editable draft, group loader, save, discard and departure checks. Keep one draft for the same tab, lease and member IDs, with the editing window recorded separately. Background inspectors must never acquire a different window's dirty draft by becoming visible.

Use the same projection logic for predicting a change and applying it. Start with the proposed selection. Remove photos that were visible on the sheet and just became hidden. Preserve a separate Light Table pick already outside the sheet filter. Intersect the result with the editing view's projected membership, including proposed tag changes for Light Table. Compare that set with the dirty session's actual IDs. A sort alone must leave the draft intact. Replacing only the right side of the current comparison with `activeReviewMode` would still compare two different views.

Carry the originating mode through `canEmbedMetadata`, `requestMetadataEmbedding` and `embedMetadata`. Derive eligibility, the confirmation list and final validation from the same scope. Include the folder lease and expected file revisions. Apply the same rule to paired JPEG import and editorial copy and paste. Recheck the original view even if the confirmation now owns keyboard focus.

### Finish the resolver that already exists

Extend `ReviewCommandAction` and `ReviewCommandState` with a derived `ReviewCommandContext`. Use the originating window, mode, tab, lease, focus and optional clicked or pinned photo. Compute counts and availability cheaply. Materialize large ordered selections only when needed. Preserve window and metadata-editor overrides, text editing, input composition and the check that the displayed Preview frame is ready to mark.

| Command | Target rule |
| --- | --- |
| Rating, tag and color | Use the [marking scope for the originating view](design-reference.md#targets). Preserve explicit groups for file commands. |
| T in Contact Sheet or Light Table | Toggle the sheet's visible selection or untag the selected Light Table frames. |
| T in Preview or Compare | Only the displayed candidate. Keep the pinned reference protected. |
| Photo context actions | Preserve explicit scope. A selected photo can represent its visible group, an unselected click can target one photo, and Copy Metadata reads the clicked photo. Preserve the distinction between revealing the focused photo and revealing a contextual group. Opening Light Table keeps selection intact. |
| Untag All | Every tagged photo in the active folder, including filtered photos. |

Route the menu, toolbar, keys, Find Commands, all photo context actions and inspector controls through that decision. Start with Save and Apply across the inspector button, editor shortcut override, `ReviewCommandActions` and `ReviewKeyExecution`. Cover single drafts, paste, groups and navigation. Test invalid keywords, ambiguous companions, pending writes, read-only folders, transfer reservations and mixed marks. Keep workflow admission checks at execution. Distinguish opening Batch Template from applying it to writable targets.

Use one disabled reason in existing Find Commands results, hover help and accessibility descriptions. Keep the normal layout unchanged. Reuse the 108 existing command IDs. Give fixed actions such as paired JPEG import, Capture One, macOS Preview and Light Table layout or reset a searchable entry where applicable. Leave new shortcuts unassigned. Pass saved sort presets as parameters so user-created names never become persisted command IDs.

**Target lifetime** — Keep `FrozenMenuTarget` and validate it after prompts. Preserve the command's originating mode and targets across Find Commands dismissal. Batch Template follows the last active review window until Apply, then freezes the displayed selection. Copy, Rename and Export keep their existing setup snapshots. Move and Open rechecks the frozen files, folder, destination and reservations after suspension. Reject stale requests. Only verified writes by the same workflow may advance expected companion revisions.

**Exit check** — Exercise the A/B versus A/C case through each applicable surface, including keyboard and right-click. Assert the exact files affected, title, checkmark, reason, Undo group and unchanged bystanders. Test utility focus, stale menus, same-count substitutions, closed windows and a save in progress.

## Stage 3 · Separate Mac dependencies inside Core first

Make each change independently testable before changing module ownership. Prefer ordinary functions and value types. Introduce a small interface only where there are genuinely different inputs.

| Concern | Change |
| --- | --- |
| File access | Let codecs read `Data` or a bounded `RandomAccessByteSource` with a length and range read. Core owns `CaptureMetadataFile`, descriptor lifetime, cancellation, short reads and before/after identity checks. A borrowed reader must never escape the operation. Keep JPEG marker scanning efficient and isolate its Darwin import. |
| Capture identity and grouping | Pass member IDs, file kind, extension and ordering facts to the engine. Move pairing, primary choice, ambiguity and target eligibility together. Keep enumeration, filesystem name matching, URL identity, `PhotoFile`, `PhotoCapture` and leases in Core. Test duplicate companions, mixed case, Unicode, order, and standalone images. |
| Host metadata | Move the 29 ImageIO IPTC keys to a Mac mapping. Feed the engine typed field values, capture time, locale, time zone and the existing `CaptureTemplatePlace` value. Keep GPS acquisition, native crop fallback and decoding on Mac. Map codec errors to existing `XMPStoreError` behavior at the boundary. |
| XML and digests | Confine XML nodes to `XMPPacket` and internal XML helpers. Replace direct `packet.document` access in Extended XMP, HDR, crop and XMP template import with operations that return values. Test literal blank categories, namespace lookup before and after serialization, XPath unions, language alternatives, padding and rejection of external entities. Isolate JPEG's required MD5 behavior and retain the current implementation on Mac. File SHA-256 and Undo budgets stay in Core. |
| Verification | The engine validates container structure, protected bytes, field precedence and expected values. Core supplies the effective values seen by the versioned Mac reader, including ImageIO where applicable. Preserve preflight on rendered files, staged checks, post-publication readback and interrupted-write checks at their existing points. |

**Exit check** — Compare byte-backed and borrowed reads, including cancellation and truncation. A structurally valid image that would show the wrong edited values must still fail. Exercise existing sidecars that override image-only edits.

## Stage 4 · Create the target and prove it on Sony ARW

1. Add `FrameReviewMetadata` and `FrameReviewMetadataTests` to `Package.swift`. Move the metadata values, rules, grouping, packet implementation and required TIFF helpers in dependency order. Keep temporary Core forwarding functions small and delete each superseded implementation. Move `AdobeJPEGXMP` with its existing C++ dependency. Remove Core's direct bridge dependency once its last caller moves.
2. Use `package` for internal collaboration between the two package modules. Keep the public Core API usable by the native app and `FrameReviewUITestHost`, using public aliases only for public value types. Both native targets link Core in `SlugApp.xcodeproj`. Swift's [package access rules](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0386-package-access-modifier.md) depend on the build's package identity. Verify both Xcode schemes independently of SwiftPM.
3. Keep the current Mac Adobe configuration for the move. Test any removal of framework links separately in Debug and Release. Defer Unix flags, Expat setup for Linux and Linux test discovery until platform work begins.
4. Update `tools/qualification/run-model-tests.py` so discovery and execution include the new suite and flag unmatched tests. Update the manual link instructions for `FixtureMatrix.swift` and `JPEGPublisherFaultProbe.swift`. The probe **reads** compile-time qualification flags. Preserve test-only visibility in the module owning those flags. Verify ordinary and qualification builds separately.
5. Move `SonyARWXMPLayout` and its edit and verification rules first among RAW writers. Preserve the streamed Ingest path with buffers of at most 1 MiB each and the existing in-place path with full buffers and byte-delta Undo. Both use the same edit logic.

**Exit check** — Run `swift build --target FrameReviewMetadata`, the new tests, Core and app suites, the `FrameReview` Release build and the `FrameReviewUITests` scheme. Run both compatibility tools. On disposable real ARW copies, compare the same resolved edit through editor and Ingest, including odd-length alignment, packet placement, unchanged image data, effective readback, source hashes, cancellation, Undo and peak memory. Resolve any unexplained divergence before moving the next writer.

## Stage 5 · Move all remaining writers and qualify the seven modes

Move JPEG including existing IPTC, Extended XMP, MPF and HDR rules, then DNG, Canon CR3 and Nikon NEF, then the gated CR2, ORF and PEF paths. Retain all model, layout and build restrictions. Finish template expansion and import. Resolve variables, appends, languages and dates once per capture. Preserve `MetadataProjectionRecipe`, reader versions and the existing sidecar, verify-only and image-embedding plans for replay.

| Save mode | XMP sidecar | Supported RAW | JPEG |
| --- | :---: | :---: | :---: |
| Sidecar | ✓ | | |
| Sidecar + JPEG (default) | ✓ | | ✓ |
| Sidecar + RAW | ✓ | ✓ | |
| Sidecar + RAW + JPEG | ✓ | ✓ | ✓ |
| JPEG | | | ✓ |
| RAW | | ✓ | |
| RAW + JPEG | | ✓ | ✓ |

Checks indicate requested destinations on an eligible pair. Run each mode on disposable real singles and pairs where applicable, plus expected refusals and no-ops for missing or unsupported members. Preserve existing sidecars during image-only saves. Compare against the pre-move implementation and independent readers. Verify the edited fields, unrelated metadata, compressed image or RAW payload, companion membership, unchanged originals and ability to undo and recover. Include ordinary and protected JPEGs, malformed packets, unsupported cameras, insufficient space in a slot and outside edits between member writes.

**Exit check** — Report each mode by fixture, workflow and expected outcome. The earlier targeted tests included real Sony and Nikon samples and synthetic DNG and CR3 cases. They leave real-file qualification open. A missing fixture cannot count as a pass. Reopen the Stage 1 journals and drafts and verify recovery, including an interrupted pair and an older reader version.

## Stage 6 · Simplify Mac coordination without changing publication

These safeguards apply from the first change. Keep the final cleanup in independent changes so a regression can be isolated.

- **Publication.** Keep fresh planning, journal callbacks and sidecar application in one uninterrupted `isolated XMPStore` turn. Preserve the batch recorder path. Core keeps pinned directories, APFS and permission checks, manifest protection, file versions, link checks and cancellation. Sync and reread the stage, check its digest and run any required `verifyStaged` before exchange. Retain the pre-exchange callback, exclusive create or swap, displaced-version check, verified swap-back, final readback and directory sync. Preserve uncertain outputs and report their state. An interrupted job remains stopped.
- **Save coordination.** Extract a focused `@MainActor MetadataSaveCoordinator` for write generations, pending marks, autosave scheduling, embedding receipts, refresh suppression, recovery and quit drainage. Keep the focused reader, rating reader, sidecar writer, embedding writer and image queue independent. Preserve per-item observation, immediate write registration, the single yield before Save & Next advances, the 65 ms background inspector delay and synchronous preview cache lookup.
- **Preview and Undo.** Retain the staged file identity from `willExchange` through folder-event reconciliation and verified cache promotion. `WorkspaceUndo` updates file revisions but omits that hook. Measure decodes and check displayed pixels during Undo and Redo. Reuse cached pixels only for a proven metadata-only exchange with matching revisions. Keep normal invalidation for every uncertain case.
- **Transfers.** Split planning, execution, verification and receipt inspection inside the same mutating `FileOperations` actor. Keep the history reader separate. Use one [stop and Undo policy](design-reference.md#stop-at-the-first-failure) for file transfers and metadata edits.

**Exit check** — Inject conflicts, interrupted writes, failed sync, quit during save, rapid edits and delayed folder events. Check final bytes, pending receipts, reservations, Undo and visible pixels. Follow the [Mac performance protocol](../tools/qualification/README.md) with at least three alternating Release pairs on 2,000 photos. Report first visible grid, warm Preview and Save & Next p95, peak memory and transfer throughput in absolute units and percentages. For this refactor, use a 5% threshold to investigate repeatable regressions beyond measurement noise. Measure in-place RAW memory directly.

## Future worker decision

The Mac refactor ends when the shared command path, single set of writers, persisted-data checks, Mac compatibility matrix and performance checks pass. Later, qualify the same target and Adobe bridge on Linux, compare XML and effective reads against Mac fixtures, and prove safe replacement and recovery on the actual server filesystem. The first remote experiment should edit and verify a disposable real Sony ARW before investing in browsing. Keep all seven modes and the same camera restrictions as a requirement for the first SSH release.
