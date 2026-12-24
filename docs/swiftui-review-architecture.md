# Review architecture

**Implementation guide.** This document maps the [design manifesto](design-philosophy.md) and [code responsibilities](design-reference.md#code) to the Mac app.

The review interface remains SwiftUI: the photo viewport, zoom and pan, filmstrip, Details, toolbars, and scenes. AppKit supplies the collection grid, folder outline, editable text responders, window registration, and original-file/file-promise drag boundaries.

## State and command flow

```mermaid
flowchart LR
    Input[Native or SwiftUI key event] --> Router[ReviewKeyRouter]
    Router --> Commands[ReviewCommandAction]
    Commands --> Tab[ReviewTab: selection and projection]
    Tab --> Loader[PreviewLoader]
    Loader --> Media[MediaPipeline]
    Media --> View[SwiftUI viewport]
    View --> Ack[Display acknowledgment]
    Pixel[Independent screen capture] -. observes .-> View
    Marks[ReviewMarksStore entries] --> View
    Drafts[MetadataDraftStore sessions] --> Details[SwiftUI Details sections]
```

`ReviewKeyRouter` is a pure policy layer. Adapters supply normalized keys and explicit context; command execution still passes through the workflow's admission checks. `ReviewFocusCoordinator` belongs to one window and associates real native responders with stable metadata field identities. The displayed field model supplies Tab order, including structured IPTC members. Native responders determine actual ownership.

`ReviewTab` owns a folder's projection, selection, current frame, and pinned reference. Accepted navigation publishes to the preview loader synchronously. Decode work carries frozen capture, lease, request revision, and navigation generation. Old views and obsolete completions cannot replace a newer committed target. Continuous gesture state belongs to `PreviewTransform`; cancelling an idle transform does not publish another viewport update.

The display observer hosts a Core Animation sublayer for the candidate at Fit. A cached single-photo step can replace those pixels without waiting for two windows to update their controls. Its serial queue owns only the pixel writes. SwiftUI owns the viewport, zoomed image, gestures and reference. The display link checks the layer commit time and presentation generation before a mark can apply. Screen recordings independently measure when the correct pixels appear.

`ReviewMarksStore.entry(for:)` returns a stable observable object. Unknown ratings remain distinct from a verified zero, and unknown labels remain distinct from an explicit clear. Reads and writes have separate state. Overlapping reads retain loading state until all their owners finish.

[`MetadataDraftStore.session(for:)`](../Sources/FrameReviewApp/Metadata/MetadataDraftStore.swift) returns a stable edit session shared by inspectors for the same capture. The draft stays with its photo when focus moves. Follow the [stored state rules](design-reference.md#keep-work-independent-of-presentation) for what survives a relaunch and the [job rules](design-reference.md#stop-at-the-first-failure) for interrupted saves.

The caption editor prepares the next and previous editable photos in the visible shortlist. [Save & Next and Previous](save-and-next.md) start the source write and advance independently of verification in all seven modes. The handoff rechecks the active tab, source draft, current selection and on-disk revisions. The focused reader checks the folder lease, focus, revision and write generation before publishing a draft. An outstanding clipboard read keeps the requested snapshot without blocking navigation. Pasted metadata still requires verification. Undo keeps the submitted edit open through any required embedding. On failure the draft stays with the source photo and the Log control signals the issue without moving focus back.

[`MetadataSaveCoordinator`](../Sources/FrameReviewApp/Metadata/MetadataSaveCoordinator.swift) runs marks and other metadata commands in [acceptance order](design-reference.md#keep-work-independent-of-presentation), even across different photos. Each command keeps its targets through verification and Undo recording. A later label failure leaves a verified group rating available to Undo.

`FolderTabsStore`, `TransferCoordinator`, `CaptionTemplateLibrary`, `CaptureOneDelivery`, and `ExportWorkflow` own feature state. `Workspace` composes these services and coordinates operations that cross selection, metadata, and delivery boundaries. Read-only snapshot forwarding supports the remaining projection and persistence callers.

`FolderAccess` publishes recent, favorite, and browse folders separately. Grant changes read the latest saved bookmarks. `FolderBrowserState` owns back and forward history, visit snapshots, and eviction order. The workspace excludes active tabs and pending edits before applying the limit of 16 inactive contexts.

`ReviewSessionStore` persists up to 48 folder sessions in write order. Closing a tab or quitting flushes pending changes. Provisional Ingest tabs stay out of the saved sessions. `ReviewFolderMonitor` handles volume notifications in order and polls visible windows only while the app is active.

Each live tab captures a filesystem event ID before its scan. `ReviewFolderWatch` opens and closes the stream on a dedicated utility executor and replays changes since that ID. Replacing the watch cancels delivery immediately. The worker holds the folder lease until the native stream has closed.

`ReviewActivityState` owns job outcomes, expiry, issues and acknowledgments. The closed footer observes the issue count separately from the details. The inspector observes whether a selection is empty, single or multiple before it asks for the visible IDs. Navigation within a single selection can update the title, photo actions and frame position independently.

## Transfer behavior

`IngestVolumeDiscovery` combines a single inventory per open draft with ordered mount, rename and unmount events. One background probe classifies both listed and newly connected volumes. A card can open setup once per mount if the preference and current editing state allow it. Dismissing the window suppresses duplicate notifications until eject. Disconnecting invalidates pending access for that card, even when its replacement has the same path. Starting a transfer always requires an explicit action.

`TransferCoordinator` keeps one active draft. Replacing it cancels pending checks. Each draft pairs its review with the settings used to prepare it. Editing invalidates that review in one step. Once accepted, the journal owns the job independently of its setup window.

Copy and Rename freeze the selected captures in visible order when setup opens. Filters exclude hidden selections. Select All reuses the visible array. Changing the selection in another window cannot alter the open draft.

| Workflow | What the draft owns | When work starts |
| --- | --- | --- |
| Ingest | Source inventory, destination checks, location choices, incremental history, and sequence counters | Start checks the sources and destinations again. The next numbers are saved after launch. |
| Copy | Selected captures, component choices, destination, and metadata policy | Copy proceeds directly for a clean plan. Conflicts return to review. |
| Rename | Original selection, prefix, starting number, and exact filename for inline edits | Batch Rename requires review. Inline edits keep their single-file behavior. |

`TransferNaming` expands saved patterns and validates each path component. `FilenameSequence` formats one number per capture across all companions. For compatibility, Copy subfolders and Rename prefixes use compact dates. Ingest keeps its capture-date aliases, folder number, and optional daily counters. Copy and Rename use the same template choices for the picker, checkmark, and Save or Update action.

Batch Template routes both field menus through `CaptionTemplate.setBatchRule`. Explicitly clearing a field also removes its GPS request. Metadata writes distinguish sidecar publication, verification without changes, and required image embedding.

## Job execution and receipts

The [job rules](design-reference.md#jobs) define completion, stopping, reporting and Undo for every workflow.

[`WorkspaceStartup`](../Sources/FrameReviewApp/AppShell/WorkspaceStartup.swift) loads workspace state, review sessions, shortcut assignments, handoff receipts and the transfer journal on a background task before presenting editable views. Each store retains its own read failure so a failed read cannot cause a checkpoint to overwrite the original data.

Job progress counts verified outputs. A two-destination copy of 220 files requires 440 verified outputs. The same activity presentation drives Contact Sheet and Preview. Each stoppable row has a labeled **Stop** button. The × on a reported failure acknowledges that issue and retains its Job Log entry. Closing either popover has no effect on job execution.

At the first failure or stop request, do not start another item in the affected job. Settle in-flight writes and preserve published changes. Discard only unpublished temporary data owned by the operation. The photographer can use Undo for recorded, reversible changes after Slug verifies that the affected files still match their receipts. Metadata Undo can store large records in bounded, session-local temporary files.

An accepted macOS Open request completes an application handoff. The receiving app or plugin owns subsequent processing. Record each reported group outcome, distinguish unconfirmed groups from unsent groups and never resubmit a handoff automatically.

## Source groups

| Group | Responsibility |
| --- | --- |
| `AppShell` | Scenes, composition, commands, settings, window routing, persisted workspace DTOs |
| `Review` | Folder projection, input policy, logical focus, collection grid, marks, drag adapters |
| `Preview` | SwiftUI viewport, transforms, loading, filmstrip, Compare, display acknowledgment |
| `Metadata` | Drafts, inspectors, fields, templates, metadata writes and save results |
| `Folders` | Folder access, outline, tabs, pull-down folder drawer |
| `Transfers` | Ingest, copy, export, catalog delivery, journals, progress and recovery |

`FrameReviewApp` imports `FrameReviewCore`, which uses `FrameReviewMetadata` and its Adobe bridge. Source grouping is independent of persistence names and command identities.

## Keyboard and presentation behavior

Escape first belongs to composition, completion or an active dialog. When leaving metadata, follow the [keyboard rules](design-reference.md#keep-the-keyboard-with-the-work) to resolve a pending batch edit or paste before returning focus to the photo. Details stays open. Escape remains contextual and is excluded from saved shortcut files.

Each review window starts in Folders when visible. Tab moves from the outline to photo navigation and through the editable Details fields in display order, then wraps. Shift-Tab reverses that order. Hiding a pane transfers focus only when that pane owns the responder. Ownership is checked before conditional content disappears. Arrow keys and type-ahead move the folder highlight. Return and mouse clicks open the chosen folder through the shared browser.

The Preview session moves the filmstrip with the current target. The strip keeps visible tiles and one neighbor at each edge. Pointer scrolling preserves the leading tile until the next navigation. Repeated Fit moves suspend offscreen requests and reuse thumbnails from the same file revision. Single steps retain ordinary prefetch and Details behavior.

Filmstrip selection and loading start on release. For a click on a different photo, only scrolling to the center waits for the system double-click interval. This keeps the filename under the pointer for inline renaming. Keyboard navigation to a different photo cancels the pending scroll. A press cannot replay after a newer navigation, capture replacement, lease change, modal, or window deactivation. The native original-file drag adapter retains its five-point threshold and freezes the original batch membership.

Pulling down at the top of the Contact Sheet reveals a SwiftUI drawer spanning the photo section, with an Up One Folder icon and subfolder icons. The drawer has its own listing lifecycle and keeps the native collection host alive while opening and closing.

The histogram owns its own thumbnail request and result. It shares the Fit settling interval with camera facts. The active Details editor stays bound to the current capture while these readouts wait. Collapsed Metadata skips field layout. Expanded Metadata shares its layout with camera fact selection.

Hidden Details panes and hidden/minimized window inspectors are unmounted. Drafts, saves, conflicts, customization, and departure decisions live outside inspector presentation. Four stable layout slots keep the filmstrip in its own slot when Details disappears.

## Isolation and measurement

Production uses the existing defaults store. `Workspace` accepts an injected `UserDefaults`; scenes and hosting boundaries propagate that store. Tests use disposable support directories and defaults suites. The UI test host has a separate application identity and creates a new suite and support root per launch.

`FRAME_REVIEW_TRACE=YES` enables correlated receipt, routing, commit, decode, acceptance, submission, and display-link milestones. A display-link acknowledgment is not proof of visible pixels. ScreenCaptureKit qualification independently matches displayed pixels against settled fixture photos. Normal Release comparisons leave tracing disabled and retain the 512 MiB decode budget.

Memory pressure cancels speculative subscribers and trims decoded caching while keeping foreground requests and displayed image references. Header dimensions have a small bounded cache keyed by the frozen file revision; they do not imply decoded original pixels are available.
