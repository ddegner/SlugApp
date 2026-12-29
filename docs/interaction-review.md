# Slug: interaction review

**Review and proposals.** Each completed change is marked **implemented**. The remaining suggestions are proposals. The [design reference](design-reference.md#targets) specifies current command targets.

**Can I tell what my next key will change?** That is the test for the [interaction philosophy](design-philosophy.md#a-philosophy-of-interaction). The Contact Sheet already gives two good answers. Corners identify the focused image. Gray backgrounds show what I chose. The biggest surprises come when a command uses a third rule that I cannot see.

This review compares the [design reference](design-reference.md#one-meaning-for-each-cue), application source, tests and guide. I also checked the open Contact Sheet visually and through macOS accessibility information. The other views still need a hands-on walkthrough.

## What the open Contact Sheet showed

The grid had keyboard focus. The fourth photo was the focused image. All six photos were unselected. That distinction worked. Three things were harder to read.

- **Which version is this? (implemented)** When adjacent photos in a folder share a stem (such as a JPEG and a TIFF), [PhotoTileFilename](../Sources/FrameReviewApp/Review/ReviewPhotoTileOverlay.swift) shortens the middle while preserving the unique suffix and extension (such as `…0218_AtEdge.jpg` and `…0218_AtEdge.tif`). Hover keeps the full file list.
- **What is the rating? (implemented)** [PhotoTileOverlay](../Sources/FrameReviewApp/Review/ReviewPhotoTileOverlay.swift) chooses one rating style (`★★★` or `3★`) per thumbnail width rather than varying by filename length.
- **Why is Find Commands unavailable? (implemented)** [ReviewCommandActions](../Sources/FrameReviewApp/AppShell/ReviewCommandActions.swift) reports the actual window or palette condition for Find Commands and reserves `"Select a photo in this view."` for commands that require a selection.

## One sequence exposes the problem

Select A and B. Focus on C. Open C in Preview, then browse back to B. Leave filters and Auto-advance off. Use the main commands with the photos active.

| Command at the time of review | Contact Sheet on C | Preview on C | Preview on B |
| --- | --- | --- | --- |
| Tag, rate, label, rename or move to Trash | A and B | C | B |
| Clipboard Copy or Reveal in Finder | A and B | C | B |
| Copy Photos, Print or Open in macOS Preview | A and B | C | A and B |
| Edit metadata in Details with both selected | A and B | A and B | A and B |
| Export | A and B | A and B | A and B |

**Preview and Compare (implemented).** The table records the original behavior. [Inspection now follows one photo](design-reference.md#targets). [Caption edits and paste](../Tests/FrameReviewAppTests/SurveyTests.swift) and [Copy Photos and Print](../Tests/FrameReviewAppTests/CopyPhotosTests.swift) apply to C, then B. Export keeps A and B.

**Returning to one photo on the Contact Sheet (implemented).** With the grid focused and nothing to close, press Escape or use **Deselect Photos** (⌘D). The gray backgrounds disappear and the corners stay on C. T, stars, colors and metadata edits now affect C alone. There’s no need to select C first.

## Protect the command target

### 1. Return follows focus (implemented)

With A and B selected and C as the focused image, Return requests inspection of C. If A and B have pending edits, the [dialog](../Sources/FrameReviewApp/Metadata/MetadataDeparturePrompt.swift) offers two choices. A second Return confirms **Apply to 2 Photos** and opens C after the save succeeds. **Discard** opens C without writing. In Caption, Return still starts a new line.

The [edit tests](../Tests/FrameReviewAppTests/BatchTemplateReviewTests.swift) verify the default button, the original files and the destination after each choice. Invalid input blocks Apply. The [window tests](../Tests/FrameReviewAppTests/ReviewWindowTests.swift) cover both visible and collapsed Details.

### 2. Details follows the displayed candidate in Preview and Compare (implemented)

In Preview and Compare, [Details](../Sources/FrameReviewApp/Metadata/WorkspaceSelectionMetadata.swift) follows the same candidate as the mark shortcuts. Select two or more photos on the Contact Sheet or Light Table to edit a group.

**Details target on the Contact Sheet (implemented).** Details follows `editingTarget` in both windows, showing the selected photo’s filename and marks when A is selected and C is focused, matching **T**.

### 3. Copy and Print follow inspection in Preview and Compare (implemented)

The [file command rules](../Sources/FrameReviewApp/Review/ReviewPhotoDrag.swift) resolve the displayed candidate once for Copy Photos, Print, Reveal and Open in macOS Preview, including during single-photo Light Table inspection. Start group work on the Contact Sheet or Light Table overview.

### 4. Filtering narrows the selection (implemented)

Select A and B. Scrolling past B keeps it selected. [Filtering B out of the Contact Sheet](../Sources/FrameReviewApp/Review/ReviewTab.swift#L715) removes it from the shared selection, even if it remains visible on the Light Table. The [regression test](../Tests/FrameReviewAppTests/SurveyTests.swift#L684) verifies that rating affects only the remaining selection and clearing the filter leaves B unselected. An already opened Export keeps its original list.

## Make movement predictable

### 5. Preview entry points (implemented)

When Preview is closed, `showPreview` opens the focused image via `openPreview`, matching Return and double-click. When Preview is already open, `showPreview` raises the window with its layout intact.

**Thumbnail clicks (implemented).** [A single click](design-reference.md#keep-the-keyboard-with-the-work) moves focus like the arrows. A double-click inspects the photo. Both preserve the selection. The [pointer tests](../Tests/FrameReviewAppTests/ThumbnailClickTests.swift) cover the sheet, arrangements and the Light Table.

### 6. Keyboard focus visibility and empty Folders (implemented)

[ReviewFocusCoordinator](../Sources/FrameReviewApp/Review/ReviewFocusCoordinator.swift) skips an empty or closed Folders sidebar when there are no navigable rows, and [handleReviewTab](../Sources/FrameReviewApp/Review/ReviewWindowKeyMonitor.swift) yields Tab while Find Commands is active.

**Window focus (implemented).** [Corner contrast](design-reference.md#one-meaning-for-each-cue) follows the active window. The corners stay in place when Tab moves into Details. The insertion point identifies the field receiving input. The [window tests](../Tests/FrameReviewAppTests/ReviewWindowTests.swift) cover activation and Increase Contrast.

### 7. Light Table navigation (implemented) and filmstrip selection

The [Light Table](../Sources/FrameReviewApp/Preview/SurveyCanvas.swift) now uses corners and gray like the sheet. Clicks and arrows browse, Space toggles one choice, Return inspects it and Escape returns to the arrangement. The [keyboard tests](../Tests/FrameReviewAppTests/SurveyTests.swift) check that inspection waits for a decision on a pending edit to two other photos.

**Filmstrip (implemented).** The [filmstrip](../Sources/FrameReviewApp/Preview/PreviewFilmstrip.swift) shows the focused image and saved marks. Selection stays visible on the sheet.

### 8. Focused image and zoom target (implemented)

With A and B selected and B as the focused image, [⌘-clicking B and pressing Space](../Tests/FrameReviewAppTests/SurveyTests.swift) both leave the corners on B. During zoom the [temporary blue corners](design-reference.md#one-meaning-for-each-cue) identify the zoom target. The [zoom tests](../Tests/FrameReviewAppTests/ReviewWindowTests.swift) check that B remains the focused image and the neutral corners return when zoom ends.

## Make the controls teach the rules

**Toolbar filters (implemented).** The [toolbar](design-reference.md#one-meaning-for-each-cue) shows and toggles filters in one click. Solid symbols indicate inclusion and outlines indicate exclusion. Tagged and Untagged have separate controls. Show Selected stays in the menu and Find Commands. The [toolbar tests](../Tests/FrameReviewAppTests/ReviewWindowTests.swift) cover both windows and saved layouts.

| What collided | Correction (implemented) |
| --- | --- |
| Untag All included filtered photos; the table’s × removed one tag while the filmstrip’s × meant rejected. | Named **Untag Entire Folder** with the known tagged count and Undo. The Light Table hover control uses `tag.slash` with **Untag This Photo**. |
| The black label was named Trash, colliding with **Move to Trash**, and custom `"None"` text read as “None label.” | Built-in swatch is named **Black** while preserving legacy `"Trash"` XMP reads. VoiceOver distinguishes **Custom label “None”** from **No color label** and announces **Color Label Filter**. |
| Ingest announced the keyboard cursor row as selected via `.isSelected`. | [IngestChoiceList](../Sources/FrameReviewApp/Transfers/IngestChoiceList.swift) keeps checkbox state separate from cursor navigation and announces the current row via hint. |
| Guide and command text previously referred to Untag All and the table’s × button. | Updated [guide.md](guide.md) and [design-reference.md](design-reference.md) to match current targets and labels. |

## Keep what already works

- **One photo can have several files.** [Thumbnail hover](../Sources/FrameReviewApp/Review/PhotoToolTip.swift#L39) lists actual members, full names, sizes and restrictions. A future XMP Sidecar for a protected TIFF belongs in the explanation. Count it only once it exists. Keep format choices explicit in [Copy Photos](../Sources/FrameReviewApp/Transfers/CopyPhotoOptionsView.swift#L38).
- **Inspection preserves choices.** Keep the [pinned reference separate from the candidate](../Sources/FrameReviewApp/Preview/PreviewView.swift#L501), [filmstrip browsing](../Sources/FrameReviewApp/Review/PhotoContextMenu.swift#L39) and [Export’s fixed selection](../Tests/FrameReviewAppTests/ReviewWindowTests.swift#L1210). Keep [file-type exclusions visible](../Sources/FrameReviewApp/Transfers/ExportWindow.swift#L57).
- **Progress and history answer different questions.** Keep [running work](../Sources/FrameReviewApp/AppShell/ReviewActivityControls.swift#L125) separate from [issues and the Log](../Sources/FrameReviewApp/AppShell/ReviewIssuesPopover.swift#L93). Acknowledging an issue retains its record.

## How to check the next design

Start with the [A, B and C sequence](design-reference.md#one-meaning-for-each-cue). Repeat with no selection, a pinned reference, two windows, a pending paste and a filter hiding B. Before each shortcut or click, name the active pane, focused image, chosen group and expected target. Compare that prediction with the actual photos and files affected. Repeat with a delayed or failed save. A result arriving later must leave the photographer’s new place and draft intact.
