# Command search

See [Teach the app through the Command Bar](design-reference.md#teach-the-app-through-the-command-bar) for the design rules. Search for *pinch*, *reorder fields* or *star filters* to see gesture instructions. Select an instruction to open the shared reference in Help.

Click **⌘** in the Contact Sheet or Preview toolbar, choose **Edit → Find Commands…**, or press **⌘K** in a built-in shortcut set. Press **⌘F** to find photos by filename. If you customized your toolbar, you can add **Find Commands** from Customize Toolbar.

Find Commands stays inside the window as you move or resize it. Escape or the Find Commands shortcut closes search and puts the keyboard back where you were. Click a photo or another control to use it immediately. Switching windows or apps closes search, too. You can quit with **⌘Q** even while a result is highlighted.

Start typing as soon as the palette opens. The gray text in the search field welcomes you on your first visit. Later it offers a question or tip for the current view. It disappears on the first keystroke and returns unchanged when you clear the field. Slug: remembers the welcome, each view’s place in the tip list and how many shortcut card suggestions remain on this Mac.

Command tips use the name shown in the results and your current shortcut. With the default keys, one reads “Two landscapes? Compare Vertically (V)”. If you clear the shortcut, the tip keeps the name. Gesture tips cover actions such as pinching to zoom, dragging field names to reorder them and double-clicking the toolbar title to rename a file or folder.

At launch, **Enter Creator Details** opens **Settings → Creator Details**. Fill in the defaults you want and choose **Save Details**. Slug: ignores blank fields. In Ingest and Batch Template, you can edit or uncheck a default for one job under **Extended Metadata**. Loading a template can replace those values. The setup command appears first until you save a value. After that, **Open Folder** and **Ingest** lead the list. You can still search for **Creator Details** at any time.

Type *print shortcuts* or choose **Help → Print keyboard shortcuts** to open a new US Letter card in macOS Preview. Press **⌘P** in Preview to print. Slug: suggests the card the first two times Find Commands opens, including at launch. The suggestion stops as soon as you open the PDF.

The card shows your active shortcut set and the first four destinations in Export, in order. Unassigned keys and empty destinations read *not set*. If star or color keys don’t form a range, the card shows an example followed by *etc.* Choose **Help → Keyboard Shortcuts** for the full list. After editing a key or moving a destination, open the card again for an updated copy.

Search for **plugins** and choose **Customize or create export plugins with AI** to open the [plugin source and examples on GitHub](https://github.com/ddegner/SlugApp/tree/main/Examples/ExportExtensions). The same command is in **Help** and **Export Options**. In Export Options, **Copy Plugin Instructions for an Agent** copies the guide if you want to share it with an AI assistant.

Slug: suggests up to four available commands based on your current view, selection, tags and filters. Local counts of commands used in menus and search help rank suggestions. Slug: keeps no search text and leaves your shortcut assignments intact. Type a task, a shortcut, or a name from another app to search the full command list. The key beside a command comes from your active set. The path below the results follows the highlighted row. Hover over a command to see familiar names.

Search for a setting or a control in a window. Press Return to reveal the control. Slug: keeps existing drafts and leaves changes and confirmation up to you.

When a search has no matches, click **Suggest Feature** to start an Ideas discussion on GitHub or **Report Bug** to prepare a GitHub issue. You can also select a row with the arrow keys and press Return. Return alone stays in the search.

In **Report Bug**, choose **Copy Errors** or **Copy Full Log** if you want to include details. Both replace file paths with `[path]`. Choose **Open GitHub Issue** with or without copying. The link contains no search text or log data. Paste with **⌘V** and check for other private details before posting. Press Escape to return to your search.

Try *collection* to learn how to group photos with tags, or *fix the capture time* to see how to handle a camera clock error before Ingest. Neither query changes a file. Search for *Option-Tab* to find the keyboard route to setup controls.

| Try typing | Result | Effect |
| --- | --- | --- |
| *auto advance* | Auto-advance after rating or tagging | Show the checkbox in **Settings → Review**. |
| *xmp sidecar* | Sidecar | Show **Settings → Metadata → Save changes to**. |
| *incremental ingest* | Incremental Ingest | Show the checkbox in Ingest without starting a transfer. |
| *files to copy* | Files to copy | Show the file choices in Copy Photos. |
| *duplicate folder* | Duplicate Folder | Copy the current folder using the same checks as the sidebar command. |
| *get folder info* | Get Folder Info | Inspect the open folder without changing the selected photo. |
| *open recent* | Open Recent | Choose a recent folder. Same-named folders show their paths. |
| *sort by lens* | Sort by Lens | Use the saved sort by its current name. |
| *latest arrival* | Jump to Newest Photo | Move to the most recent new photo in view. You can assign a shortcut. |
| *settings* | Settings | Reopen the last Settings pane, just like Command-Comma. Press Escape to close the window. |
| *metadata settings* | Metadata Settings | Go directly to the metadata pane. |
| *show picks* | Show Tagged | Filter the view to tagged photos. |
| *compare picks* | Light Table | Bring the folder’s tagged photos together. |
| *check focus* | Zoom to Eye | Inspect an eye in Preview. |
| *open export window* | Export Photos… | Open Export with no destination selected. |
| *primary export* | Export to First Destination… | Open Export with the first saved preset selected. |
| *secondary export* | Export to Second Destination… | Open Export with the second saved preset selected. |
| *rate five* | Set 5 Stars | Change the rating. |
| *show five stars* | Toggle 5-Star Filter | Turn the five-star category on or off alongside the other active ratings. |
| *sort by stars* | Sort by Rating | Change the order of photos. |

Use ↑ and ↓ to choose a result and Return to run it. Escape closes the search. You can look up a command while it is unavailable, such as **Pin Reference** before opening Compare. Running a command uses the same selection, availability, confirmation, and undo behavior as the menu action.

Right-click a result with an editable shortcut and choose **Change Keyboard Shortcut…**. Saving a shortcut while using a built-in set creates and activates an editable copy. A key already assigned in the same context requires an explicit **Replace Shortcut**. Use Settings → Keyboard Shortcuts to clear a binding, manage sets, or move them between Macs.

## Terms verified against the other apps

| Words someone might remember | Result in Slug: | How it works here |
| --- | --- | --- |
| **Loupe View**, **Grid View** in [Lightroom Classic](https://helpx.adobe.com/lightroom-classic/desktop/viewing-photos/view-photos.html), **Viewer** and **Image Browser** in [Capture One’s Viewer guide](https://support.captureone.com/hc/en-us/articles/360002468897-The-Viewer-overview) and [Browser guide](https://support.captureone.com/hc/en-us/articles/360002469797-The-Browser-modes) | **Preview**, **Contact Sheet** | Preview is the large-photo window. Contact Sheet is the thumbnail grid. |
| **Compare View**, **Link Focus**, **Survey View** in [Lightroom Classic](https://helpx.adobe.com/lightroom-classic/desktop/viewing-photos/browse-compare-photos.html) | **Compare Horizontally**, **Link Zoom and Pan**, **Light Table** | Compare shows two photos in Preview. Light Table gathers the folder’s tagged photos. Lightroom Survey gathers the selected photos. |
| **Set as Compare Variant** in [Capture One](https://support.captureone.com/hc/en-us/articles/360002481017-Compare-Variant-Pro-Studio) | **Pin Reference** | In Compare, keep one photo in place while you step through candidates. |
| **Flag as Pick**, **Unflag**, **Show Picks** in [Lightroom Classic](https://helpx.adobe.com/lightroom-classic/desktop/organize-photos-in-lightroom-classic/flag-label-rate-photos.html) | **Tag**, **Untag**, **Show Tagged** | The first two change a tag. **Show Tagged** filters the view. The Lightroom shortcut set assigns the explicit tag and untag actions **P** and **U**. |
| **IPTC Stationery Pad**, **Metadata (IPTC) Template**, **IPTC Info** in [Camera Bits’ template guide](https://docs.camerabits.com/support/solutions/articles/48001252566-using-the-metadata-iptc-template) and [legacy dialog guide](https://docs.camerabits.com/support/solutions/articles/48000341506-the-classic-metadata-info-and-template-dialogs) | **Batch Template…**, **Toggle Details Drawer** | Use Batch Template to apply selected IPTC fields to a set. Details shows the photo’s editable metadata. |
| **Rescan** in [Camera Bits](https://docs.camerabits.com/support/solutions/articles/48001282952-view-menu) | **Recheck Folder** | Look for files or metadata that changed on disk. |
| **Get Photos From Camera**, **Batch Rename** in [Bridge’s import guide](https://helpx.adobe.com/bridge/desktop/organize-and-find-files/organize-files-and-folders/import-photos.html) and [rename guide](https://helpx.adobe.com/bridge/desktop/organize-and-find-files/tag-and-find-files/batch-rename-files.html) | **Ingest…**, **Rename Selection…** | Ingest opens card-copy setup. Rename opens naming and review for the current selection. |
| **Open With** in [Capture One](https://support.captureone.com/hc/en-us/articles/36474788637725-How-Open-With-and-Edit-With-work-in-Capture-One), **Edit in Default Editor** in [Camera Bits](https://docs.camerabits.com/support/solutions/articles/48001252603-keyboard-shortcuts-macos) | **Export Photos** | Choose an editor or another saved destination. |
| **Fit on Screen**, **Actual Pixels** in [Photoshop](https://helpx.adobe.com/photoshop/desktop/get-started/learn-the-basics/zoom-images.html) | **Fit**, **100%** | Choose the requested zoom in Preview. The Photoshop shortcut set assigns **⌘0** and **⌘1** to these actions. |
| **Focus Mode**, **Show photos in subfolders** in [Ingest](https://ingestphotoapp.com/guide/browsing/) | **Show/Hide Preview Panels**, **Include Subfolders** | Hide the panes around the photo or include nested photos in the current folder view. |

Some familiar names carry different effects. Lightroom’s **Reject** is a flag, while **Move to Trash** is a file operation. Capture One’s **Edit With** can create a rendered variant, and its **Focus Mask** marks sharp areas across the image. The catalog leaves those terms without an equivalent. [Lightroom flags](https://helpx.adobe.com/lightroom-classic/desktop/organize-photos-in-lightroom-classic/flag-label-rate-photos.html) · [Capture One editor handoff](https://support.captureone.com/hc/en-us/articles/36474788637725-How-Open-With-and-Edit-With-work-in-Capture-One) · [Capture One Focus Mask](https://support.captureone.com/hc/en-us/articles/360002473597-The-Focus-Mask)

## Maintaining the vocabulary

See [ideas for teaching through the palette](command-palette-ideas.md) and the [current questions and tips](../Sources/FrameReviewApp/AppShell/CommandPalettePrompt.swift).

Add phrases and named equivalents to [the shared vocabulary](../Sources/FrameReviewApp/AppShell/CommandVocabulary.swift) after checking what the action does and which photos it affects. Keep native menu titles and key assignments in their existing catalogs. Settings and Keyboard Shortcuts Help use the same search terms.

To test discovery, ask photographers to bring in pictures from a card, see their keepers together, check sharpness, caption a group, find five-star photos and deliver a selection. Avoid naming commands. Record their first phrases and which row they expected. Add supported phrases to [the ranking tests](../Tests/FrameReviewAppTests/CommandSearchTests.swift). Aim for at least 90% first and all within the first three results. Track unsupported operations separately.
