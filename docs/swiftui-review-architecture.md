# Review architecture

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

`ReviewMarksStore.entry(for:)` returns a stable observable object. Unknown ratings remain distinct from a verified zero, and unknown labels remain distinct from an explicit clear. Reads and writes have separate state. Overlapping reads retain loading state until all their owners finish.

`MetadataDraftStore.session(for:)` returns a stable edit session shared by inspectors for the same capture. Individual field objects provide narrow observation. The store owns autosave scheduling, draft versions, recovery, and checkpointing. Scheduling handles and canonical draft snapshots are outside Observation. Persistence snapshots are assembled at the saving boundary.

`FolderTabsStore`, `TransferCoordinator`, `CaptionTemplateLibrary`, `CaptureOneDelivery`, and `ExportWorkflow` own feature state. `Workspace` composes these services and coordinates operations that cross selection, metadata, and delivery boundaries. Read-only snapshot forwarding supports the remaining projection and persistence callers.

## Source groups

| Group | Responsibility |
| --- | --- |
| `AppShell` | Scenes, composition, commands, settings, window routing, persisted workspace DTOs |
| `Review` | Folder projection, input policy, logical focus, collection grid, marks, drag adapters |
| `Preview` | SwiftUI viewport, transforms, loading, filmstrip, Compare, display acknowledgment |
| `Metadata` | Drafts, inspectors, fields, templates, metadata writes and recovery |
| `Folders` | Folder access, outline, tabs, pull-down folder drawer |
| `Transfers` | Ingest, copy, export, catalog delivery, journals, progress and recovery |

The module identities remain `FrameReviewApp` and `FrameReviewCore`. Source grouping is independent of persistence names and command identities.

## Keyboard and presentation behavior

Escape first belongs to composition, completion, or an active dialog. An unclaimed Escape from metadata commits the current editor binding and returns focus to the photo, keeping Details open. It does not discard drafts or force a batch save. Escape remains contextual and is not added to saved shortcut files.

Tab and Shift-Tab follow the fields currently displayed, then wrap. Hiding a pane transfers focus only when that pane owns the responder. Ownership is checked before conditional content disappears. Folder arrows and letter navigation stay with the native outline.

Filmstrip selection commits on release without waiting for a double-click timer. A double click adds its contextual action. A press cannot replay after a newer navigation, capture replacement, lease change, modal, or window deactivation. The native original-file drag adapter retains its five-point threshold and freezes the original batch membership.

Pulling down at the top of the Contact Sheet reveals a SwiftUI drawer spanning the photo section, with an Up One Folder icon and subfolder icons. The drawer has its own listing lifecycle and keeps the native collection host alive while opening and closing.

Hidden Details panes and hidden/minimized window inspectors are unmounted. Drafts, saves, conflicts, customization, and departure decisions live outside inspector presentation. Four stable layout slots keep the filmstrip in its own slot when Details disappears.

## Isolation and measurement

Production uses the existing defaults store. `Workspace` accepts an injected `UserDefaults`; scenes and hosting boundaries propagate that store. Tests use disposable support directories and defaults suites. The UI test host has a separate application identity and creates a new suite and support root per launch.

`FRAME_REVIEW_TRACE=YES` enables correlated receipt, routing, commit, decode, acceptance, submission, and display-link milestones. A display-link acknowledgment is not proof of visible pixels. ScreenCaptureKit qualification independently matches displayed pixels against settled fixture photos. Normal Release comparisons leave tracing disabled and retain the 512 MiB decode budget.

Memory pressure cancels speculative subscribers and trims decoded caching while keeping foreground requests and displayed image references. Header dimensions have a small bounded cache keyed by the frozen file revision; they do not imply decoded original pixels are available.
