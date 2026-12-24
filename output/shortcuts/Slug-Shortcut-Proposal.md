# Slug: proposed keyboard shortcuts

**⌘K finds commands.** G opens the Contact Sheet, R opens Preview and N opens the Light Table. The Light Table shows every tagged photo in the folder. F2 shows the current selection in the Contact Sheet.

Use one key to review a photo. Add Shift for a related action. Use Command for files, panels and tools. On the number row, Option switches from stars to colors.

[US Letter](../pdf/Slug-Shortcut-Proposal-US-Letter.pdf) · [A4](../pdf/Slug-Shortcut-Proposal-A4.pdf) · [110 mm roll](../pdf/Slug-Shortcut-Proposal.pdf) · [Importable set](Slug-Photo-Review.shortcuts.json)

In **Settings → Keyboard Shortcuts**, import the JSON file, select **Slug: Photo Review Proposal** and choose **Use Set**. Select your original set and choose **Use Set** to switch back.

## Additional shortcut for photo review

| Keys | Proposed behavior |
| :--- | :--- |
| `K` | Also open Find Commands when the grid, photo or filmstrip has focus. Keep ⌘K available while editing. In a text field, K still types a letter. |

The shortcut editor stores one key combination per command and requires Command or Control for Find Commands. The preset uses ⌘K. Adding K for photo review would require an app change.

## Preset coverage

In this set, R opens Preview, ⌘R renames, ⇧Z zooms to an eye and ⌘Y copies photos. The four Export shortcuts follow the order of your saved destinations. Starting with version 0.1.16, H and V work in both Preview and the Contact Sheet.

## Find, switch views and open photos

| Keys | Action |
| :--- | :--- |
| `⌘K` | Find Commands |
| `G` | Contact Sheet (grid) |
| `R` | Preview |
| `N` | Light Table |
| `H` | Compare horizontally, side by side |
| `V` | Compare vertically, one above the other |
| `⌘O` | Open Folder |
| `⌘G` | Ingest |
| `⌘F` | Find by Filename |

## Review photos

| Keys | Action |
| :--- | :--- |
| `T` | Tag or untag |
| `←` | Previous Photo |
| `→` | Next Photo |
| `⌘D` | Deselect Photos |
| `O` | Single Photo |
| `Z` | Switch between Fit and 100% |
| `⇧Z` | Zoom to Eye |
| `⌘+` | Zoom In |
| `⌘−` | Zoom Out |
| `L` | Link Zoom and Pan |
| `P` | Pin Reference |

## Light Table

| Keys | Action |
| :--- | :--- |
| `⇧N` | Light Table on Second Display |
| `⇧H` | Light Table Rows |
| `⇧V` | Light Table Columns |
| `/` | Untag the focused, selected photo |
| `⇧⌘U` | Untag every photo in the folder |

## Contact Sheet filters

F1 keeps filename, star and color filters in place. ⇧F clears them.

| Keys | Action |
| :--- | :--- |
| `F1` | All Photos |
| `F2` | Show Selected |
| `F3` | Show Tagged |
| `F4` | Show Untagged |
| `⇧F` | Clear Filters |

## Stars

Add Shift to include or exclude that category in the Contact Sheet.

| Stars | Set | Toggle in filter |
| :--- | :--- | :--- |
| Unrated | `0` | `⇧0` |
| 1 star | `1` | `⇧1` |
| 2 stars | `2` | `⇧2` |
| 3 stars | `3` | `⇧3` |
| 4 stars | `4` | `⇧4` |
| 5 stars | `5` | `⇧5` |

## Color labels

Add Shift to include or exclude that category in the Contact Sheet.

| Color labels | Set | Toggle in filter |
| :--- | :--- | :--- |
| No color | `⌥0` | `⌥⇧0` |
| Red | `⌥1` | `⌥⇧1` |
| Orange | `⌥2` | `⌥⇧2` |
| Yellow | `⌥3` | `⌥⇧3` |
| Green | `⌥4` | `⌥⇧4` |
| Blue | `⌥5` | `⌥⇧5` |
| Pink | `⌥6` | `⌥⇧6` |
| Purple | `⌥7` | `⌥⇧7` |
| Trash label (leaves files in place) | `⌥8` | `⌥⇧8` |

## Panels and keyboard settings

| Keys | Action |
| :--- | :--- |
| `⌘I` | Toggle Details Drawer |
| `⇧⌘I` | Toggle Folders Drawer |
| `⌘L` | Show/Hide Filmstrip |
| `⇧⌘L` | Show/Hide Preview Panels |
| `⇧⌘K` | Keyboard Shortcuts |

## Caption and reuse metadata

Tab advances to the next field. Both bracket shortcuts keep the same field active.

| Keys | Action |
| :--- | :--- |
| `I` | Edit Caption |
| `⌘]` | Save and go to the next photo |
| `⌘[` | Save and go to the previous photo |
| `⌘S` | Save Metadata |
| `⇧⌘C` | Copy Metadata |
| `⇧⌘V` | Paste Metadata |
| `⇧I` | Batch Template |

## Files and folders

| Keys | Action |
| :--- | :--- |
| `⌘R` | Rename Selection |
| `⌘Y` | Copy photos to a folder |
| `E` | Open Export |
| `⇧E` | Select Export destination 1 |
| `⌘E` | Select Export destination 2 |
| `⇧⌘E` | Select Export destination 3 |
| `⌃⌘E` | Select Export destination 4 |
| `⌘P` | Print |
| `⇧⌘R` | Reveal Photo in Finder |
| `⌘Delete` | Move to Trash |
| `⌘/` | Recheck Folder |
| `⇧⌘[` | Back to the previous folder |
| `⇧⌘]` | Forward to the next folder |
| `⌘J` | Log |

## Find commands by name

Each phrase brings the listed command to the top of Find Commands. Availability depends on the active view, folder and selection.

| Type after ⌘K | Command |
| :--- | :--- |
| `actual size` | 100% |
| `close folder` | Close Folder |
| `embed ARW` | Embed Saved Metadata in Sony ARW |
| `embed CR3` | Embed Saved Metadata in Canon CR3 |
| `embed DNG` | Embed Saved Metadata in DNG |
| `embed JPEG` | Embed Saved Metadata in JPEG |
| `embed NEF` | Embed Saved Metadata in Nikon NEF |
| `embed TIFF` | Embed Saved Metadata in TIFF |
| `favorite folder` | Add or Remove Folder from Favorites |
| `filmstrip at bottom` | Filmstrip at Bottom |
| `filmstrip on left` | Filmstrip on Left |
| `fit` | Fit |
| `import paired metadata` | Import Metadata from Paired JPEG |
| `include subfolders` | Include Subfolders |
| `make arrangement` | Make Arrangement |
| `manage sorts` | Edit Custom Sorts |
| `reconnect folder` | Reconnect Folder |
| `reset layout` | Reset Layout |
| `reset light table` | Reset Light Table Groups |
| `reverse order` | Reverse Order |
| `show all colors` | Show All Colors |
| `show all ratings` | Show All Ratings |
| `sort by arrangement` | Sort by Arrangement |
| `sort by capture time` | Sort by Capture Time |
| `sort by color` | Sort by Color Label |
| `sort by modified` | Sort by Modification Time |
| `sort by name` | Sort by Filename |
| `sort by rating` | Sort by Rating |
| `system preview` | Open in macOS Preview |
| `tag photos` | Tag Selected in View |
| `untag selected` | Untag Selected in View |
