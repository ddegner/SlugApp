# Slug: interaction review

**Review and proposals.** Each completed change is marked **implemented**. The remaining suggestions are proposals. The [design reference](design-reference.md#targets) specifies current command targets.

**Can I tell what my next key will change?** That is the test for the [interaction philosophy](design-philosophy.md#a-philosophy-of-interaction). The Contact Sheet already gives two good answers. Corners show where I am. Gray shows what I chose. The biggest surprises come when a command uses a third rule that I cannot see.

This review compares the [design reference](design-reference.md#one-meaning-for-each-cue), application source, tests and guide. I also checked the open Contact Sheet visually and through macOS accessibility information. The other views still need a hands-on walkthrough.

## What the open Contact Sheet showed

The grid had keyboard focus. The fourth photo had white corners. All six photos were unselected. That distinction worked. Three things were harder to read.

- **Which version is this?** An adjacent JPEG and TIFF showed the same name because the [caption drops the extension first](../Sources/FrameReviewApp/Review/ReviewPhotoTileOverlay.swift#L20). When names would collide, shorten the middle and keep the unique suffix and extension, such as `…0218_AtEdge.jpg` and `…0218_AtEdge.tif`. Keep the full file list on hover.
- **What is the rating?** All six photos had three stars. The sheet mixed ★★★ and 3★ [according to filename length](../Sources/FrameReviewApp/Review/ReviewPhotoTileOverlay.swift#L197). Five filled stars above them meant every rating was visible. Choose one rating style per thumbnail size and give the toolbar filters a visible **Show** label.
- **Why is Find Commands unavailable?** Its toolbar help said “Select a photo in this view.” The [availability check](../Sources/FrameReviewApp/AppShell/ReviewCommandActions.swift#L349) depends on the active window and command palette. A [generic fallback](../Sources/FrameReviewApp/AppShell/ReviewCommandActions.swift#L329) can suggest selection. Explain the actual condition. Reserve selection advice for actions that require it.

## One sequence exposes the problem

Select A and B. Move the corners to C. Open C in Preview, then browse back to B. Leave filters and Auto-advance off. Use the main commands with the photos active.

| Command at the time of review | Contact Sheet on C | Preview on C | Preview on B |
| --- | --- | --- | --- |
| Tag, rate, label, rename or move to Trash | A and B | C | B |
| Clipboard Copy or Reveal in Finder | A and B | C | B |
| Copy Photos, Print or Open in macOS Preview | A and B | C | A and B |
| Edit metadata in Details with both selected | A and B | A and B | A and B |
| Export | A and B | A and B | A and B |

I can be **looking at C, rating C and captioning A and B**. Moving one step to B can double the print job. The selection never changed. Keep the first two rows and Export. Make the other two choices explicit.

**Returning to one photo on the Contact Sheet (implemented).** With the grid focused and nothing to close, press Escape or use **Deselect Photos** (⌘D). The gray backgrounds disappear and the corners stay on C. T, stars, colors and metadata edits now affect C alone. There’s no need to select C first.

## Protect the command target

### 1. Return follows focus (implemented)

With A and B selected and C current, Return requests inspection of C. If A and B have pending edits, the [dialog](../Sources/FrameReviewApp/Metadata/MetadataDeparturePrompt.swift) offers two choices. A second Return confirms **Apply to 2 Photos** and opens C after the save succeeds. **Discard** opens C without writing. In Caption, Return still starts a new line.

The [edit tests](../Tests/FrameReviewAppTests/BatchTemplateReviewTests.swift) verify the default button, the original files and the destination after each choice. Invalid input blocks Apply. The [window tests](../Tests/FrameReviewAppTests/ReviewWindowTests.swift) cover both visible and collapsed Details.

### 2. Details can describe the wrong subject for inspection

[Two or more selected photos in the results](../Sources/FrameReviewApp/Metadata/WorkspaceSelectionMetadata.swift#L144) switch [Details to batch editing](../Sources/FrameReviewApp/Metadata/MetadataInspector.swift#L75), even in Preview and Compare. The batch count helps, but the displayed candidate can disappear from Details while its [mark shortcuts](../Sources/FrameReviewApp/Review/ReviewTab.swift#L194) still apply to it.

The reverse happens on the sheet. With just A selected and C current, [Details disables C’s mark buttons](../Sources/FrameReviewApp/Metadata/InspectorSections.swift#L50) while T still targets A.

**Proposal.** During single-photo inspection, default Details to the candidate and show its filename. Offer **Edit 2 Selected** alongside it. Show the count on Apply and resolve any pending edit before changing subjects. Keep direct batch editing in the grids. When Details shows C and the grid commands target A, name A in the command help.

### 3. Copy and Print change scope when I cross a selection boundary

The [file command rules](../Sources/FrameReviewApp/Review/ReviewPhotoDrag.swift#L242) expand [Copy Photos](../Sources/FrameReviewApp/Transfers/WorkspaceHandoff.swift#L20), [Print](../Sources/FrameReviewApp/Printing/PrintLayoutModel.swift#L347) and [Open in macOS Preview](../Sources/FrameReviewApp/AppShell/ReviewCommandActions.swift#L385) when the candidate is selected. During single-photo Light Table inspection, even clipboard Copy and Reveal can still use the table selection. [Copy Photos help](../Sources/FrameReviewApp/AppShell/ReviewToolbar.swift#L556) promises the selection.

**Proposal.** Default to the inspected photo in all three inspection views. Keep group work one command away with **Copy 2 Selected** and **Print 2 Selected**. Use the same resolved targets for the title, enabled state, command and setup window. Keep [Export selection-only](../Sources/FrameReviewApp/AppShell/ReviewCommandActions.swift#L553), including its safeguard on an unselected photo’s context menu.

### 4. Filtering can undo a choice

[Filtering B out](../Sources/FrameReviewApp/Review/ReviewTab.swift#L614) can remove it from the shared selection even while B is still visible on the Light Table. [A test requires this](../Tests/FrameReviewAppTests/SurveyTests.swift#L108). The safeguard is valuable. A photographer should never unknowingly deliver hidden photos.

**Proposed rule.** Remember the chosen photos across filters. Show **1 selected here · 1 hidden** when needed. Commands use only selected photos in the active results, including photos scrolled offscreen. Clearing the filter restores B to the visible selection. An already opened Export keeps its original list. Keep **Show Selected** reversible with a second Space before moving away.

## Make movement predictable

### 5. Preview has two starting points

With only A selected and C current, [Return opens C while the Preview menu can open A](../Tests/FrameReviewAppTests/ReviewWindowTests.swift#L917). [An existing Preview window](../Sources/FrameReviewApp/AppShell/Workspace.swift#L1549) can instead come forward in Compare. [Double-click](../Sources/FrameReviewApp/Review/ReviewGrid.swift#L1139) goes through selection before opening.

**Proposal.** Make **Inspect Current Photo** consistent across Return, the toolbar and Find Commands. Double-click should inspect the clicked photo and preserve the prior group. Keep plain click for choosing. Reserve **Show Preview Window** for raising a window with its layout intact. Keep **Open in macOS Preview** distinct.

### 6. The keyboard can be hard to locate

[Folders can receive focus](../Sources/FrameReviewApp/Review/ReviewFocusCoordinator.swift#L157) without a navigable row. Its [row shading](../Sources/FrameReviewApp/Folders/FolderSidebarView.swift#L449) depends on a highlighted row. The [grid](../Sources/FrameReviewApp/Review/ReviewGridSurface.swift#L73) uses a thin pane outline. An empty sidebar is a particular visibility risk.

**Proposal.** Keep the Command Bar or editor in control while active. Otherwise skip empty and closed Folders when photos are available. Use one quiet outline around the active pane, including the filmstrip. Keep the corners on the current photo when Tab moves into Details. Check forward and reverse Tab in both windows.

### 7. Light Table navigation (implemented) and filmstrip selection

The [Light Table](../Sources/FrameReviewApp/Preview/SurveyCanvas.swift) now uses corners and gray like the sheet. Arrows browse, Space toggles one choice, Return inspects it and Escape returns to the arrangement. The [keyboard tests](../Tests/FrameReviewAppTests/SurveyTests.swift) check that inspection waits for a decision on a pending edit to two other photos.

**Remaining proposal.** Keep the [filmstrip](../Sources/FrameReviewApp/Preview/PreviewFilmstrip.swift) for navigation and show selection membership there passively. Announce it independently of the current photo and its saved marks.

### 8. Corners sometimes follow something else

⌘-clicking B out of A and B can move the corners to A on the [sheet](../Sources/FrameReviewApp/Review/ReviewTab.swift#L690) and [table](../Sources/FrameReviewApp/Review/ReviewTab.swift#L221). Space leaves them on B. During a pinch, the [zoom overlay](../Sources/FrameReviewApp/Review/ContactSheetMounts.swift#L59) gives corners to the [photo under the pointer](../Sources/FrameReviewApp/Review/ReviewGrid.swift#L776).

**Proposal.** Keep B current after either toggle while it remains visible. Anchor zoom under the pointer without moving the current-photo cue. If C scrolls out of view, let its corners go with it.

## Make the controls teach the rules

| What collides | Proposed correction |
| --- | --- |
| The [tag filter](../Sources/FrameReviewApp/AppShell/WorkspaceView.swift#L635) and [Tag action](../Sources/FrameReviewApp/AppShell/ReviewToolbar.swift#L609) share the same symbols. Selected and Untagged can both look like an empty tag. | Give filters a visible **Show** group with the actual scope. Use **Tag 2 Photos** and **Set Rating** for changes. Carry the same verbs into menus, Find Commands and spoken labels. |
| [Untag All](../Sources/FrameReviewApp/AppShell/ReviewCommandActions.swift#L482) includes filtered photos. The table’s [× removes one tag](../Sources/FrameReviewApp/Preview/SurveyCanvas.swift#L81). The filmstrip’s [× means rejected](../Sources/FrameReviewApp/Preview/PreviewFilmstrip.swift#L490). | Name **Untag Entire Folder**, show the affected count when known and retain Undo. Use a tag removal symbol and **Untag This Photo** for one. Reserve the rejection mark for a rejected rating. |
| The [black label is named Trash](../Sources/FrameReviewApp/Review/ReviewModels.swift#L20). **Move to Trash** is a file operation. The open sheet also showed gray swatches described as “None label” alongside photos with “No color label.” | Call the built-in swatch **Black**. Distinguish [custom text](../Sources/FrameReviewApp/Review/ReviewModels.swift#L105) such as **Custom label “None”** from an absent label. Preserve existing metadata. Use **Color Label** consistently, including the filter’s spoken name. |
| Ingest separates the cursor from checked rows visually, but [announces the cursor as selected](../Sources/FrameReviewApp/Transfers/IngestChoiceList.swift#L122). | Announce the current row and its checked state separately. Verify that arrows leave the chosen sources and destinations intact and Space toggles just one. |
| At the time of review, the [guide](guide.md#choosing-photos) called the tag a checkmark and grouped Export, Rename and Trash under the Copy Photos rule. | Check the guide, shortcut help and [command titles](../Sources/FrameReviewApp/AppShell/ShortcutCatalog.swift#L469) against the [current targets](design-reference.md#targets), active view and shortcut preset. |

## Keep what already works

- **One photo can have several files.** [Thumbnail hover](../Sources/FrameReviewApp/Review/PhotoToolTip.swift#L39) lists actual members, full names, sizes and restrictions. A future XMP Sidecar for a protected TIFF belongs in the explanation. Count it only once it exists. Keep format choices explicit in [Copy Photos](../Sources/FrameReviewApp/Transfers/CopyPhotoOptionsView.swift#L38).
- **Inspection preserves choices.** Keep the [pinned reference separate from the candidate](../Sources/FrameReviewApp/Preview/PreviewView.swift#L501), [filmstrip browsing](../Sources/FrameReviewApp/Review/PhotoContextMenu.swift#L39) and [Export’s fixed selection](../Tests/FrameReviewAppTests/ReviewWindowTests.swift#L1210). Keep [file-type exclusions visible](../Sources/FrameReviewApp/Transfers/ExportWindow.swift#L57).
- **Progress and history answer different questions.** Keep [running work](../Sources/FrameReviewApp/AppShell/ReviewActivityControls.swift#L125) separate from [issues and the Log](../Sources/FrameReviewApp/AppShell/ReviewIssuesPopover.swift#L93). Acknowledging an issue retains its record.

## How to check the next design

Start with the [A, B and C sequence](design-reference.md#one-meaning-for-each-cue). Repeat with no selection, a pinned reference, two windows, a pending paste and a filter hiding B. Before each shortcut or click, name the active pane, current photo, chosen group and expected target. Compare that prediction with the actual photos and files affected. Repeat with a delayed or failed save. A result arriving later must leave the photographer’s new place and draft intact.
