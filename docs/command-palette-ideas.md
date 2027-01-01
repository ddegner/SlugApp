# Teaching through Find Commands

**Proposals.** The ideas below build on the [current prompts](#current-prompts). Use the [design reference](design-reference.md#teach-the-app-through-the-command-bar) for the rules and [command search](command-search.md) for the existing controls.

Keep one useful line in the gray placeholder. Typing hides it immediately. Clearing the search restores it, and reopening the palette advances the [rotation](../Sources/FrameReviewApp/AppShell/CommandPalettePrompt.swift).

## Small changes to consider next

| Priority | When it helps | Example | Work involved |
| --- | --- | --- | --- |
| 1 | Filters hide every photo in the Contact Sheet | “Missing photos? Clear Filters” | Give the existing tip priority when `filtersHideAll` is true. |
| 2 | Several photos are selected in the Contact Sheet | “Stars will apply to all 12 selected photos.” | Use the actual visible selection count already available to suggestions. |
| 3 | Two photos are selected | “Two landscapes? Compare Vertically (V)” | Reuse the Compare tip in the Contact Sheet for a pair. |
| 4 | A photographer is learning to caption a batch | “Try {city} in a caption template.” | Add one line to the Contact Sheet rotation. |

The first three could reuse the [context gathered for suggestions](../Sources/FrameReviewApp/AppShell/CommandSuggestionContext.swift) when the palette opens. Leave the result order, active shortcuts and Return behavior alone.

## Current prompts

Command tips show the same name and assigned key as the result. These examples use the default set. Custom keys follow the active set, and an unassigned command shows its name alone.

| View | Command example | Gesture example |
| --- | --- | --- |
| Getting started | Photos in a folder? Open Folder… (⌘O) | Tip: Drag and drop to reorder almost anything. |
| Contact Sheet | Edited elsewhere? Recheck Folder (⌘/) | Double-click the folder title to rename it. |
| Preview | Nailed the focus? Zoom to Eye (⌥⌘E) | Try this: Double-click a filename to rename it. |
| Compare | Which is sharper? Link Zoom and Pan (L) | Hint: Pinch to zoom in and out. |
| Light Table | Prefer columns? Light Table Columns | Hover at the lower right of a photo to reveal ×. |

[Customize or create export plugins with AI](https://github.com/ddegner/SlugApp/tree/main/Examples/ExportExtensions) opens the source folder on GitHub. Find it in the palette, Help or Export Options.

## Lower priority

Defer spelling correction, extra controls for menu paths, guidance for every disabled command and preferences for tip frequency. Keep [command search](command-search.md) usable immediately without storing search history.
